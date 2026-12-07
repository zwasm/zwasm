// FILE-SIZE-EXEMPT: single TcpSocket state machine (ADR-0180 transitions); a mid-machine split forces an N2 pub-leak of state helpers (investigated 2026-08-12, per ADR-0099)
//! WASI Preview 2 `wasi:sockets` host backing (ADR-0180 Phase 1).
//!
//! The TCP-client subset's OS-facing half: a `TcpSocket` state machine
//! (`wasi:sockets/tcp` documented transitions: unbound → bind-in-progress →
//! bound → connect-in-progress → connected) over `std.Io.net` (the pinned
//! Zig 0.16 stdlib has NO raw `std.posix` socket surface — networking is
//! io-based, the same discipline the WASI fs host already follows via
//! `host.io`). The component trampolines (impl-2) lower WIT records onto
//! this surface; nothing here touches guest memory.
//!
//! DIVERGENCE from the wasmtime shape (noted in ADR-0180): `std.Io.net`'s
//! `connect` is synchronous, so the OS connect executes inside
//! `start-connect` and `finish-connect` returns the cached result — the
//! guest-observable contract (validate at start; establishment failures
//! surface at finish) is preserved without an async runtime. Readiness for
//! the poll(2)-honest pollables still comes from `posix.poll` on the
//! socket handle (`ready`).
//!
//! Phase-2 DIVERGENCE (same root cause): the pinned stdlib has no
//! separate bind/listen steps for stream sockets (`netListenIp` is
//! socket+bind+listen atomically; `IpAddress.bind` is the DATAGRAM path),
//! so `start-bind` only validates + stores the address and the OS bind
//! executes inside `start-listen`. Consequences, both truthful:
//! bind-level failures (address-in-use, ...) surface at `finish-listen`
//! instead of `finish-bind`, and `local-address` of a `bound`-but-not-
//! listening socket reports the REQUESTED port (an ephemeral `:0` stays 0
//! until listen resolves it). A connected socket's endpoints are tracked
//! in explicit `local_addr`/`remote_addr` fields because the stdlib's
//! `Stream.socket.address` means DIFFERENT things per creation path
//! (connect: the getsockname/AFD-BIND-resolved LOCAL endpoint; accept:
//! the accept(2) PEER sockaddr).
//!
//! Zone 2 (`src/wasi/`). `std.Io.net` + `std.posix.poll` only — no new
//! libc surface (`libc_boundary`).

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const net = std.Io.net;
const host_mod = @import("host.zig");
const NetworkIo = host_mod.NetworkIo;
const NetworkUse = host_mod.NetworkUse;
const CheckedAddress = host_mod.CheckedAddress;

/// `wasi:sockets/network` `error-code` — spec-pinned ordinals 0–20
/// (sockets.wit `enum error-code` declaration order).
pub const ErrorCode = enum(u8) {
    unknown = 0,
    access_denied = 1,
    not_supported = 2,
    invalid_argument = 3,
    out_of_memory = 4,
    timeout = 5,
    concurrency_conflict = 6,
    not_in_progress = 7,
    would_block = 8,
    invalid_state = 9,
    new_socket_limit = 10,
    address_not_bindable = 11,
    address_in_use = 12,
    remote_unreachable = 13,
    connection_refused = 14,
    connection_reset = 15,
    connection_aborted = 16,
    datagram_too_large = 17,
    name_unresolvable = 18,
    temporary_resolver_failure = 19,
    permanent_resolver_failure = 20,
};

/// `wasi:sockets/network` `ip-address-family` (enum: ipv4, ipv6).
pub const AddressFamily = enum(u8) { ipv4 = 0, ipv6 = 1 };

/// Map a Zig networking error onto the spec `error-code`. Errors with no
/// spec counterpart fall back to `unknown` (the spec's catch-all).
pub fn errorToCode(err: anyerror) ErrorCode {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.AddressFamilyUnsupported, error.ProtocolUnsupportedByAddressFamily, error.ProtocolUnsupportedBySystem, error.SocketModeUnsupported, error.OptionUnsupported => .not_supported,
        error.InvalidArgument, error.AddressUnavailable => .invalid_argument,
        error.SystemResources, error.OutOfMemory => .out_of_memory,
        error.ConnectionTimedOut, error.Timeout => .timeout,
        error.WouldBlock => .would_block,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => .new_socket_limit,
        error.AddressInUse => .address_in_use,
        error.NetworkUnreachable, error.NetworkDown, error.HostUnreachable => .remote_unreachable,
        error.ConnectionRefused => .connection_refused,
        error.ConnectionResetByPeer => .connection_reset,
        error.ConnectionAborted => .connection_aborted,
        error.MessageTooBig, error.MessageOversize => .datagram_too_large,
        else => .unknown,
    };
}

/// poll(2) interest bits, comptime-gated: `std.posix.POLL` is absent on
/// Windows. The windows values are LOCAL tags only — `afdPollOnce` maps
/// them onto AFD_POLL_* event masks (winsock is unusable on the pinned
/// stdlib's raw NT/AFD socket handles; see the AFD section below).
pub const POLL_IN: i16 = switch (builtin.os.tag) {
    .windows => 0x0001,
    else => posix.POLL.IN,
};
pub const POLL_OUT: i16 = switch (builtin.os.tag) {
    .windows => 0x0004,
    else => posix.POLL.OUT,
};

/// `wasi:sockets/tcp` documented state machine.
pub const TcpState = enum { unbound, bind_started, bound, connect_started, connected, listen_started, listening, closed };

/// Default listen backlog when the guest set none (matches the pinned
/// stdlib's `default_kernel_backlog`).
const default_backlog: u31 = 128;

/// How many refused peers one accept or receive drops before it answers as if
/// nothing was ready (ADR-0238 point 3). The per-round handle cap of
/// `pollBlockedSockets` is the same 64, and two calls clear a full default
/// backlog.
pub const max_refused_per_call: u32 = 64;

/// TCP bind honouring the WIT `bind` contract: TIME_WAIT rebind ok,
/// live-listener rebind rejected with address-in-use.
///
/// POSIX gets `posixBindStream` (raw SO_REUSEADDR **without** SO_REUSEPORT).
/// The pinned stdlib couples SO_REUSEPORT into `reuse_address`, and clearing
/// it after bind is INEFFECTIVE on Linux — the bind bucket caches its
/// `fastreuseport` decision at the first bind, so a later second bind on the
/// live listener still joins the reuseport group and wrongly succeeds
/// (confirmed in `private/spikes/linux-reuseport-bind`). Raw composition never
/// sets SO_REUSEPORT, giving exactly the WIT semantics.
///
/// Windows composes its own AFD bind (`winBindStream`): the stdlib's listen
/// path binds with the AFD REUSE share type even when
/// `reuse_address = false`, which lets a second bind on a live listener
/// wrongly succeed (see the AFD section below).
fn bindStream(c: CheckedAddress) !net.Socket {
    if (builtin.os.tag == .windows) return winBindStream(c);
    return posixBindStream(c);
}

/// The OS listen on a socket `bindStream` bound; `checked` is the `tcp_listen`
/// answer, taken so that no caller listens unasked. On failure the socket
/// stays bound and open, owned by the caller.
fn listenBound(sock: net.Socket, checked: CheckedAddress, backlog: u31) !net.Server {
    if (builtin.os.tag == .windows) {
        try winAfdListen(sock.handle, checked, backlog);
        return .{ .socket = sock, .options = .{ .mode = .stream, .protocol = .tcp } };
    }
    return posixListenBound(sock, checked, backlog);
}

/// The wildcard address of `family`, port 0: what an implicit bind binds.
fn anyAddress(family: AddressFamily) net.IpAddress {
    return switch (family) {
        .ipv4 => .{ .ip4 = net.Ip4Address.parse("0.0.0.0", 0) catch unreachable },
        .ipv6 => .{ .ip6 = net.Ip6Address.parse("::", 0) catch unreachable },
    };
}

/// The std stream connect. The socket is not IPv6-only (std's
/// `ConnectOptions` has no `ip6_only`), and the address is never IPv4-mapped
/// because `NetworkIo.check` refuses that form.
fn connectStream(io: std.Io, c: CheckedAddress) !net.Stream {
    return c.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
}

/// POSIX raw socket + SO_REUSEADDR-only + bind; the port is resolved by
/// `getsockname`. See `bindStream` for why the stdlib `reuse_address` cannot
/// be used. The `posix.system` sites here and in `posixListenBound` /
/// `posixConnectBound` are ADR-0070's phase-C amendment, whose row names them
/// by their earlier names `posixListen` and `rawBoundConnect`. No CLOEXEC: the
/// portable c surface has no SOCK_CLOEXEC, and zwasm never execs.
fn posixBindStream(c: CheckedAddress) !net.Socket {
    const addr = c.address;
    const af: c_uint = switch (addr) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    };
    const fd = posix.system.socket(af, posix.SOCK.STREAM, 0);
    if (posix.errno(fd) != .SUCCESS) return error.SystemResources;
    errdefer _ = posix.system.close(fd);
    const on = std.mem.toBytes(@as(c_int, 1));
    // `wasi:sockets` has IPV6_V6ONLY on every IPv6 socket, not configurable.
    if (af == posix.AF.INET6) try posix.setsockopt(fd, posix.IPPROTO.IPV6, posix.IPV6.V6ONLY, &on);
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &on);
    var storage: std.Io.Threaded.PosixAddress = undefined;
    const len = std.Io.Threaded.addressToPosix(&addr, &storage);
    switch (posix.errno(posix.system.bind(fd, &storage.any, len))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .ACCES => return error.AccessDenied,
        else => return error.Unexpected,
    }
    var resolved: std.Io.Threaded.PosixAddress = undefined;
    var rlen: posix.socklen_t = @sizeOf(std.Io.Threaded.PosixAddress);
    if (posix.errno(posix.system.getsockname(fd, &resolved.any, &rlen)) != .SUCCESS) return error.Unexpected;
    return .{ .handle = fd, .address = std.Io.Threaded.addressFromPosix(&resolved) };
}

/// `listen` on a `posixBindStream` socket, wrapped as a `net.Server` (the fd
/// then plugs into the stdlib accept path, whose `AcceptOptions` is `void`
/// on POSIX).
fn posixListenBound(sock: net.Socket, checked: CheckedAddress, backlog: u31) !net.Server {
    _ = checked;
    switch (posix.errno(posix.system.listen(sock.handle, @intCast(backlog)))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => return error.Unexpected,
    }
    return .{ .socket = sock, .options = {} };
}

/// One live TCP socket: spec state + the `std.Io.net` objects backing it.
/// The OS socket is created lazily by connect, listen or the 0.3 bind
/// (`std.Io.net` has no bare-socket constructor; wasmtime is lazy the same
/// way). The component layer owns the resource handle; this struct owns the
/// OS handle(s).
pub const TcpSocket = struct {
    family: AddressFamily,
    state: TcpState = .unbound,
    /// What `local-address` reports while bound: the address start-bind
    /// stored, then the one the OS bind resolved.
    bound_addr: ?net.IpAddress = null,
    /// The `tcp_bind` answer for the address start-bind stored; the OS bind
    /// takes it (in 0.2 inside start-listen, see the module docstring).
    bind_target: ?CheckedAddress = null,
    /// Set once the connect succeeded (start-connect path).
    stream: ?net.Stream = null,
    /// OS-resolved local endpoint of a connected socket (connect path:
    /// the stdlib-resolved bind address; accept path: the listener's
    /// resolved endpoint).
    local_addr: ?net.IpAddress = null,
    /// Peer endpoint of a connected socket (connect path: the connect
    /// target; accept path: the accept(2) peer sockaddr).
    remote_addr: ?net.IpAddress = null,
    /// Set once the listen succeeded (start-listen path).
    server: ?net.Server = null,
    /// The OS socket a 0.3 `bind` bound, not listening; `listen` moves it to
    /// `server`, `connect` to `stream`.
    bound: ?net.Socket = null,
    /// Establishment failure cached by start-connect, surfaced by
    /// finish-connect (the spec's two-phase contract).
    connect_err: ?anyerror = null,
    /// Bind/listen failure cached by start-listen, surfaced by finish-listen.
    listen_err: ?anyerror = null,
    /// `set-listen-backlog-size` before listen; applied at the OS listen.
    backlog: ?u31 = null,
    /// WASI-0.3 socket-option store (ADR-0205 phase C): the OS socket is
    /// lazy, so options are recorded (with the spec's clamp-permitting
    /// semantics) and read back from here; defaults per common OS defaults.
    opt_keep_alive: bool = false,
    opt_ka_idle_ns: u64 = 7200 * std.time.ns_per_s,
    opt_ka_interval_ns: u64 = 75 * std.time.ns_per_s,
    opt_ka_count: u32 = 9,
    opt_hop_limit: u8 = 64,
    opt_rcvbuf: u64 = 64 * 1024,
    opt_sndbuf: u64 = 64 * 1024,
    /// WASI-0.3 `receive` is single-shot per socket: a second call must
    /// fail invalid-state (official sockets-tcp-receive
    /// test_multiple_receive). Set by the component layer when it mints
    /// the rx stream.
    rx_taken: bool = false,

    /// `tcp-create-socket.create-tcp-socket` — records the family; the OS
    /// socket is created by the first connect/listen. Takes the grant it does
    /// not use, so a caller has to hold one.
    pub fn create(nio: NetworkIo, family: AddressFamily) TcpSocket {
        _ = nio;
        return .{ .family = family };
    }

    pub fn deinit(self: *TcpSocket, io: std.Io) void {
        if (self.stream) |s| s.close(io);
        if (self.server) |*s| s.deinit(io);
        if (self.bound) |s| s.close(io);
        self.stream = null;
        self.server = null;
        self.bound = null;
        self.state = .closed;
    }

    /// `tcp.start-bind`. Validates + stores the address; the OS bind is
    /// deferred to start-listen (Phase-2 DIVERGENCE, module docstring).
    pub fn startBind(self: *TcpSocket, nio: NetworkIo, addr: net.IpAddress) !void {
        // No io is used here; a host without one still fails before the
        // state changes, as every other opener does.
        _ = try nio.io();
        if (self.state != .unbound) return error.InvalidState;
        if (!familyMatches(self.family, addr)) return error.InvalidArgument;
        self.startBindChecked(try nio.check(.tcp_bind, addr));
    }

    fn startBindChecked(self: *TcpSocket, c: CheckedAddress) void {
        self.bind_target = c;
        self.bound_addr = c.address;
        self.state = .bind_started;
    }

    /// `tcp.finish-bind`.
    pub fn finishBind(self: *TcpSocket) !void {
        if (self.state != .bind_started) return error.NotInProgress;
        self.state = .bound;
    }

    /// `tcp.start-listen`. The OS bind and listen execute here; their
    /// failures are cached for finish-listen (the spec's two-phase contract).
    /// A refusal of the check is returned at once and leaves the socket
    /// `.bound`: `tcp_bind` is asked again because the OS bind happens here,
    /// and `tcp_listen` is asked with the address that bind resolved, so it
    /// is the one ask that follows an OS call (the bound socket is closed).
    pub fn startListen(self: *TcpSocket, nio: NetworkIo) !void {
        const io = try nio.io();
        if (self.state != .bound) return error.InvalidState;
        const b = try nio.check(.tcp_bind, self.bind_target.?.address);
        const sock = bindStream(b) catch |err| {
            self.state = .listen_started;
            self.listen_err = err;
            return;
        };
        const l = nio.check(.tcp_listen, sock.address) catch |err| {
            sock.close(io);
            return err;
        };
        self.state = .listen_started;
        self.server = listenBound(sock, l, self.backlog orelse default_backlog) catch |err| {
            sock.close(io);
            self.listen_err = err;
            return;
        };
    }

    /// `tcp.finish-listen` — the cached start-listen result.
    pub fn finishListen(self: *TcpSocket) !void {
        if (self.state != .listen_started) return error.NotInProgress;
        if (self.listen_err) |err| {
            self.state = .closed;
            return err;
        }
        self.state = .listening;
    }

    /// WASI-0.3 one-shot `bind` (ADR-0205 phase C): the OS bind executes now,
    /// without listening, so `get-local-address` reports the port
    /// `getsockname` resolved (the 0.2 path defers the bind to listen).
    pub fn bindNow(self: *TcpSocket, nio: NetworkIo) !void {
        _ = try nio.io();
        if (self.state != .bound) return error.InvalidState;
        self.bound = bindStream(self.bind_target.?) catch |err| {
            self.state = .closed;
            return err;
        };
        self.bound_addr = self.bound.?.address;
    }

    /// WASI-0.3 `listen` on a `bindNow`-bound socket (or an unbound one via
    /// an implicit any-address bind, both asks made before it). A failed OS
    /// listen or a refused check leaves the socket bound.
    pub fn listenNow(self: *TcpSocket, nio: NetworkIo) !void {
        // As in `startBind`: a host without io fails before the state changes.
        _ = try nio.io();
        if (self.state == .listening) return error.AlreadyListening;
        const l = if (self.state == .unbound) blk: {
            const any = anyAddress(self.family);
            const b = try nio.check(.tcp_bind, any);
            const l = try nio.check(.tcp_listen, any);
            self.startBindChecked(b);
            try self.finishBind();
            try self.bindNow(nio);
            break :blk l;
        } else blk: {
            if (self.state != .bound or self.bound == null) return error.InvalidState;
            break :blk try nio.check(.tcp_listen, self.bound_addr.?);
        };
        self.server = try listenBound(self.bound.?, l, self.backlog orelse default_backlog);
        self.bound = null;
        self.state = .listening;
    }

    /// `tcp.set-listen-backlog-size` — stored and applied at the OS listen.
    /// Updating a LIVE listener is optional per spec; truthful not-supported.
    pub fn setListenBacklog(self: *TcpSocket, value: u64) !void {
        if (value == 0) return error.InvalidArgument;
        switch (self.state) {
            .listen_started, .listening => return error.OptionUnsupported,
            .closed => return error.InvalidState,
            .unbound, .bind_started, .bound, .connect_started, .connected => {},
        }
        self.backlog = std.math.cast(u31, value) orelse std.math.maxInt(u31);
    }

    /// `tcp.accept` — non-blocking: `would-block` unless poll(2) reports a
    /// queued connection. On success mints the accepted socket as a fresh
    /// `connected` TcpSocket (the component layer registers the resource
    /// and pairs the streams, same as finish-connect). A peer `host`'s check
    /// refuses is closed and never returned; past `max_refused_per_call` of
    /// them the call answers `would-block`, with peers possibly still queued.
    pub fn accept(self: *TcpSocket, io: std.Io, host: *const host_mod.Host) !TcpSocket {
        if (self.state != .listening) return error.InvalidState;
        const srv = &self.server.?;
        var dropped: u32 = 0;
        while (dropped < max_refused_per_call) : (dropped += 1) {
            if (!try pollOnce(srv.socket.handle, POLL_IN)) return error.WouldBlock;
            const stream = try srv.accept(io);
            if (host_mod.allowsPeer(host, .tcp_accept, stream.socket.address)) return .{
                .family = self.family,
                .state = .connected,
                .stream = stream,
                .local_addr = srv.socket.address,
                .remote_addr = stream.socket.address,
            };
            stream.close(io);
        }
        return error.WouldBlock;
    }

    /// `tcp.remote-address` — the peer endpoint of a connected socket.
    pub fn remoteAddress(self: *TcpSocket) !net.IpAddress {
        if (self.state != .connected) return error.InvalidState;
        return self.remote_addr.?;
    }

    /// `tcp.local-address`. Listening sockets report the RESOLVED address
    /// (ephemeral `:0` becomes the real port); `bound` reports the stored
    /// request; connected sockets the OS-resolved endpoint (module
    /// docstring on the per-path `Stream.socket.address` semantics).
    pub fn localAddress(self: *TcpSocket) !net.IpAddress {
        return switch (self.state) {
            .listening => self.server.?.socket.address,
            .bound => self.bound_addr.?,
            .connected => self.local_addr.?,
            .unbound, .bind_started, .connect_started, .listen_started, .closed => error.InvalidState,
        };
    }

    /// `tcp.start-connect`. The synchronous `std.Io.net` connect executes
    /// here; a failure is cached for finish-connect (see module docstring).
    /// Connecting FROM an explicitly bound socket is `connectFromBound`
    /// (the WASI-0.3 path) — the 0.2 deferred-bind path stays truthful
    /// not-supported.
    pub fn startConnect(self: *TcpSocket, nio: NetworkIo, addr: net.IpAddress) !void {
        const io = try nio.io();
        if (self.state == .bound or self.state == .bind_started) return error.OptionUnsupported;
        if (self.state != .unbound) return error.InvalidState;
        if (!familyMatches(self.family, addr)) return error.InvalidArgument;
        // The implicit bind is asked with the wildcard (ADR-0238 point 3);
        // POSIX binds inside the std connect, Windows binds it below.
        const w = try nio.check(.tcp_bind, anyAddress(self.family));
        const remote = try nio.check(.tcp_connect, addr);
        self.state = .connect_started;
        if (builtin.os.tag == .windows) {
            // Own AFD path: the stdlib windows connect maps no failure
            // statuses (CONNECTION_REFUSED etc. surface as Unexpected).
            const handle = winBoundConnect(self.family, w, remote) catch |err| {
                self.connect_err = err;
                return;
            };
            const local = winAfdGetSockName(handle) catch w.address;
            self.stream = .{ .socket = .{ .handle = handle, .address = local } };
            self.local_addr = local;
            self.remote_addr = addr;
            return;
        }
        self.stream = connectStream(io, remote) catch |err| {
            self.connect_err = err;
            return;
        };
        self.local_addr = self.stream.?.socket.address;
        self.remote_addr = addr;
    }

    /// WASI-0.3 `connect` on an explicitly BOUND socket (official
    /// sockets-tcp-connect test_explicit_bind): the socket `bindNow` bound
    /// connects itself, so its port is never released. A failed connect
    /// closes it, as WASI leaves the socket closed; a refused check is not an
    /// attempt and leaves it bound. `tcp_bind` is not asked again: the bind
    /// that asked it already happened.
    pub fn connectFromBound(self: *TcpSocket, nio: NetworkIo, addr: net.IpAddress) !void {
        const io = try nio.io();
        if (self.state != .bound or self.bound == null) return error.InvalidState;
        if (!familyMatches(self.family, addr)) return error.InvalidArgument;
        const remote = try nio.check(.tcp_connect, addr);
        const sock = self.bound.?;
        self.bound = null;
        self.state = .connect_started;
        (if (builtin.os.tag == .windows)
            winAfdConnect(sock.handle, remote)
        else
            posixConnectBound(sock.handle, remote)) catch |err| {
            sock.close(io);
            self.connect_err = err;
            return;
        };
        self.stream = .{ .socket = sock };
        self.local_addr = sock.address;
        self.remote_addr = addr;
    }

    /// `tcp.finish-connect` — the cached start-connect result.
    pub fn finishConnect(self: *TcpSocket) !void {
        if (self.state != .connect_started) return error.NotInProgress;
        if (self.connect_err) |err| {
            self.state = .closed;
            return err;
        }
        self.state = .connected;
    }

    /// Socket-backed input-stream `read` (one-shot; blocks under the
    /// Threaded io until data arrives — the `blocking-read` contract; the
    /// non-blocking `read` trampoline gates on `ready` first).
    pub fn recv(self: *TcpSocket, io: std.Io, buf: []u8) !usize {
        const stream = self.connectedStream() orelse return error.InvalidState;
        var bufs = [_][]u8{buf};
        return netRead(io, stream.socket.handle, &bufs);
    }

    /// Socket-backed output-stream `write` (one-shot).
    pub fn send(self: *TcpSocket, io: std.Io, bytes: []const u8) !usize {
        const stream = self.connectedStream() orelse return error.InvalidState;
        if (builtin.os.tag == .windows) return winAfdSend(stream.socket.handle, bytes);
        const data = [_][]const u8{bytes};
        return netWrite(io, stream.socket.handle, &data);
    }

    /// Readiness for the poll(2)-honest pollable (ADR-0180): is the
    /// connected socket ready for `interest` (POLL.IN / POLL.OUT) now?
    /// A listening socket's POLL.IN = "a connection is queued for accept".
    pub fn ready(self: *TcpSocket, interest: i16) !bool {
        if (self.state == .listening) return pollOnce(self.server.?.socket.handle, interest);
        const stream = self.connectedStream() orelse return error.InvalidState;
        return pollOnce(stream.socket.handle, interest);
    }

    /// `tcp.shutdown(shutdown-type)` — half/full-close a connected socket.
    pub fn shutdown(self: *TcpSocket, io: std.Io, how: net.ShutdownHow) !void {
        const stream = self.connectedStream() orelse return error.InvalidState;
        try stream.shutdown(io, how);
    }

    fn connectedStream(self: *TcpSocket) ?net.Stream {
        if (self.state != .connected) return null;
        return self.stream;
    }
};

/// One live UDP socket (WASI-0.3 `wasi:sockets` `udp-socket`, ADR-0205 phase
/// C): `IpAddress.bind(mode=.dgram)` backs the bound/implicit-bind states;
/// the WIT `connect` on an UNBOUND socket is a real OS connect (the pinned
/// stdlib's dgram connect resolves the implicit-bind LOCAL address via
/// getsockname — the official udp-connect test expects 127.0.0.1 back, not
/// the wildcard).
pub const UdpSocket = struct {
    family: AddressFamily,
    socket: ?net.Socket = null,
    bound_addr: ?net.IpAddress = null,
    remote: ?net.IpAddress = null,
    /// Socket created by an OS-level dgram connect: sends go through the
    /// connected fd (a sendto WITH an address on it is EISCONN — an
    /// errnoBug panic in the pinned stdlib).
    os_connected: bool = false,
    opt_hop_limit: u8 = 64,
    opt_rcvbuf: u64 = 64 * 1024,
    opt_sndbuf: u64 = 64 * 1024,

    /// Records the family, like `TcpSocket.create`.
    pub fn create(nio: NetworkIo, family: AddressFamily) UdpSocket {
        _ = nio;
        return .{ .family = family };
    }

    pub fn deinit(self: *UdpSocket, io: std.Io) void {
        if (self.socket) |*sock| sock.close(io);
        self.socket = null;
    }

    pub fn bind(self: *UdpSocket, nio: NetworkIo, addr: net.IpAddress) !void {
        const io = try nio.io();
        try host_mod.refuseUnwired(nio.host);
        if (self.socket != null) return error.InvalidState;
        if (!familyMatches(self.family, addr)) return error.InvalidArgument;
        if (builtin.os.tag == .windows) {
            // Own AFD bind: the stdlib swallows the NT address statuses
            // (doc-address bind must surface AddressUnavailable, not io).
            self.socket = try winUdpBind(self.family, addr);
            self.bound_addr = self.socket.?.address;
            return;
        }
        var a = addr;
        self.socket = a.bind(io, .{ .mode = .dgram, .ip6_only = if (a == .ip6) true else null }) catch |e| return e;
        self.bound_addr = a;
    }

    /// The WIT's implicit bind (send-to on an unbound socket).
    pub fn ensureBound(self: *UdpSocket, nio: NetworkIo) !void {
        const io = try nio.io();
        if (self.socket != null) return;
        var any: net.IpAddress = switch (self.family) {
            .ipv4 => .{ .ip4 = net.Ip4Address.parse("0.0.0.0", 0) catch unreachable },
            .ipv6 => .{ .ip6 = net.Ip6Address.parse("::", 0) catch unreachable },
        };
        if (builtin.os.tag == .windows) {
            self.socket = try winUdpBind(self.family, any);
            self.bound_addr = self.socket.?.address;
            return;
        }
        self.socket = any.bind(io, .{ .mode = .dgram, .ip6_only = if (any == .ip6) true else null }) catch |e| return e;
        self.bound_addr = any;
    }

    pub fn connect(self: *UdpSocket, nio: NetworkIo, addr: net.IpAddress) !void {
        const io = try nio.io();
        try host_mod.refuseUnwired(nio.host);
        if (!familyMatches(self.family, addr)) return error.InvalidArgument;
        if (builtin.os.tag == .windows) {
            // AFD dgram connect on the (implicitly) bound handle. The stdlib
            // connect path is unusable here: it sets SO_REUSE_UNICASTPORT,
            // which AFD rejects with INVALID_PARAMETER on datagram sockets.
            try self.ensureBound(nio);
            // `refuseUnwired` above stops a set check before this asks it;
            // the UDP unit of #712 asks `udp_send` / `udp_receive` here.
            try winAfdConnect(self.socket.?.handle, try nio.check(.udp_send, addr));
            // The connect rewrites the local endpoint to the route source
            // (the same getsockname truth the POSIX path observes) — the
            // received-datagram `sender` must equal it.
            self.socket.?.address = try winAfdGetSockName(self.socket.?.handle);
            self.bound_addr = self.socket.?.address;
            self.os_connected = true;
            self.remote = addr;
            return;
        }
        if (self.socket != null and !self.os_connected) {
            // Explicitly bound: the local endpoint is already resolved, so
            // connect stays the WIT's "local socket configuration" filter.
            self.remote = addr;
            return;
        }
        // Unbound, or a re-connect of an OS-connected socket: a fresh OS
        // dgram connect (the pinned stdlib has no connect-existing-fd).
        // Not IPv6-only (std's ConnectOptions has no ip6_only): `disconnect`
        // closes it, so it only exchanges with `addr`, which the callers
        // refuse when mapped.
        std.debug.assert(!isV4MappedV6(addr));
        var a = addr;
        const stream = a.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch |e| return e;
        if (self.socket) |*old| old.close(io);
        self.socket = stream.socket;
        self.bound_addr = stream.socket.address;
        self.os_connected = true;
        self.remote = addr;
    }

    pub fn disconnect(self: *UdpSocket, io: std.Io) !void {
        if (self.remote == null) return error.InvalidState;
        if (self.os_connected) {
            // No AF_UNSPEC dissolve in the pinned stdlib: drop the fd (the
            // socket returns to the unbound state; nothing observable in
            // the WIT contract retains the local port across disconnect).
            if (self.socket) |*sock| sock.close(io);
            self.socket = null;
            self.bound_addr = null;
            self.os_connected = false;
        }
        self.remote = null;
    }

    pub fn sendTo(self: *UdpSocket, nio: NetworkIo, dest: net.IpAddress, bytes: []const u8) !void {
        const io = try nio.io();
        try host_mod.refuseUnwired(nio.host);
        // The UDP length field is 16-bit including its 8-byte header, so a
        // payload over 65507 (v4, incl. the 20-byte IP header) / 65527 (v6)
        // can never be sent — pre-checked because the windows AFD status for
        // it is unmapped (POSIX would say EMSGSIZE, the same error).
        const max_payload: usize = switch (self.family) {
            .ipv4 => 65507,
            .ipv6 => 65527,
        };
        if (bytes.len > max_payload) return error.MessageOversize;
        if (self.os_connected) {
            const data = [_][]const u8{bytes};
            _ = try netWrite(io, self.socket.?.handle, &data);
            return;
        }
        try self.ensureBound(nio);
        try self.socket.?.send(io, &dest, bytes);
    }

    /// POLL.IN readiness: a datagram is queued for `receiveFrom`.
    pub fn readyIn(self: *UdpSocket) !bool {
        const sock = self.socket orelse return error.InvalidState;
        return pollOnce(sock.handle, POLL_IN);
    }

    pub fn receiveFrom(self: *UdpSocket, io: std.Io, buf: []u8) !struct { n: usize, from: net.IpAddress } {
        const sock = self.socket orelse return error.InvalidState;
        const msg = try sock.receive(io, buf);
        return .{ .n = msg.data.len, .from = msg.from };
    }

    pub fn localAddress(self: *UdpSocket) !net.IpAddress {
        const sock = self.socket orelse return error.InvalidState;
        // The bind-resolved address (ephemeral `:0` becomes the real port —
        // `Socket.address` carries the OS-resolved sockaddr).
        return sock.address;
    }

    pub fn remoteAddress(self: *UdpSocket) !net.IpAddress {
        return self.remote orelse error.InvalidState;
    }
};

/// `connect` on a socket `posixBindStream` bound: the pinned `std.Io.net`
/// cannot connect FROM a bound socket. The fd then plugs into the normal
/// `net.Stream` vtable paths (read/write/poll/shutdown/close all take the
/// handle).
fn posixConnectBound(fd: net.Socket.Handle, remote: CheckedAddress) !void {
    var remote_storage: std.Io.Threaded.PosixAddress = undefined;
    const remote_len = std.Io.Threaded.addressToPosix(&remote.address, &remote_storage);
    switch (posix.errno(posix.system.connect(fd, &remote_storage.any, remote_len))) {
        .SUCCESS => {},
        .CONNREFUSED => return error.ConnectionRefused,
        .TIMEDOUT => return error.ConnectionTimedOut,
        .NETUNREACH => return error.NetworkUnreachable,
        .HOSTUNREACH => return error.HostUnreachable,
        .ADDRINUSE => return error.AddressInUse,
        // `package.wit` maps EADDRNOTAVAIL to address-in-use on Linux only:
        // another socket on this address is connected to the same peer.
        .ADDRNOTAVAIL => return if (builtin.os.tag == .linux) error.AddressInUse else error.Unexpected,
        else => return error.Unexpected,
    }
}

/// `resolve-addresses` failure classes, mirroring the ip-name-lookup WIT's
/// own error-code variant (mapped to its ordinals by the component layer).
pub const ResolveError = error{
    InvalidName,
    NameUnresolvable,
    TemporaryResolverFailure,
    PermanentResolverFailure,
    ResolverFailure,
};

/// `wasi:sockets/ip-name-lookup.resolve-addresses` core: IP literals parse
/// locally (the WIT fast path — no external request, no check); a name is
/// asked of `NetworkIo.checkName`, then goes through the pinned stdlib's real
/// resolver (/etc/hosts + resolv.conf DNS on POSIX). v4-mapped v6 results are
/// dropped per the WIT ("never returns IPv4-mapped IPv6 addresses"); an empty
/// post-filter result is name-unresolvable ("never succeeds with 0 results").
/// A name is refused as `ResolverFailure` when the `Io` cannot run the lookup
/// concurrently (`lookupEach`). Every address is appended to `out`, which has
/// no cap: the resolver bounds the count. On an error nothing is appended; an
/// allocation failure answers `OutOfMemory` once the lookup has returned.
/// Completes eagerly (async-eager, ADR-0205 D5) —
/// resolver latency blocks the runtime, the same class as the documented
/// http-send eager path.
pub fn resolveAddresses(nio: NetworkIo, name: []const u8, alloc: std.mem.Allocator, out: *std.ArrayList(net.IpAddress)) (ResolveError || error{ Canceled, NoHostIo, AccessDenied, OutOfMemory })!void {
    const io = try nio.io();
    if (net.IpAddress.parse(name, 0)) |a| {
        return out.append(alloc, a);
    } else |_| {
        // Not a literal — fall through to the resolver.
    }
    // `name` may be guest memory: the check and the lookup both read this
    // lower-cased copy, so the guest cannot change the name between them. The
    // lookup keeps a trailing dot; `checkName` asks without it.
    if (name.len > net.HostName.max_len) return error.InvalidName;
    var copy: [net.HostName.max_len]u8 = undefined;
    const hn = net.HostName.init(std.ascii.lowerString(&copy, name)) catch return error.InvalidName;
    try nio.checkName(hn);
    const start = out.items.len;
    errdefer out.shrinkRetainingCapacity(start);
    // After a failed append the lookup is still drained: `lookupEach` returns
    // only once it has.
    const Kept = struct {
        alloc: std.mem.Allocator,
        out: *std.ArrayList(net.IpAddress),
        oom: bool = false,
        pub fn address(self: *@This(), a: net.IpAddress) void {
            if (self.oom or isV4MappedV6(a)) return;
            self.out.append(self.alloc, a) catch {
                self.oom = true;
            };
        }
    };
    var kept: Kept = .{ .alloc = alloc, .out = out };
    lookupEach(io, hn, 0, &kept) catch |e| return switch (e) {
        error.UnknownHostName, error.NoAddressReturned => error.NameUnresolvable,
        error.NameServerFailure => error.TemporaryResolverFailure,
        error.InvalidDnsARecord, error.InvalidDnsAAAARecord, error.InvalidDnsCnameRecord => error.PermanentResolverFailure,
        error.Canceled => error.Canceled,
        else => error.ResolverFailure,
    };
    if (kept.oom) return error.OutOfMemory;
    if (out.items.len == start) return error.NameUnresolvable;
}

/// `hn.lookup`, each address it yields passed to `sink.address` in the
/// resolver's order. std puts every result into a queue only this caller
/// drains, blocking while it is full, so the lookup must run while the caller
/// drains (#814): it is started with `io.concurrent`, never `io.async`, which
/// may run it inline. Without concurrency it is not started, and the answer is
/// `ConcurrencyUnavailable`. A lookup error wins over the addresses already
/// passed; `Canceled` wins over both when the drain meets the cancel, and one
/// it does not meet stays pending for the caller.
pub fn lookupEach(io: std.Io, hn: net.HostName, port: u16, sink: anytype) (net.HostName.LookupError || std.Io.ConcurrentError)!void {
    var buffer: [32]net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(net.HostName.LookupResult) = .init(&buffer);
    var lookup = try io.concurrent(lookupClosing, .{ hn, io, &queue, .{ .port = port } });
    // The queue is in this frame, so the lookup is drained to its close and
    // awaited before this returns, a cancel included. Not cancel-then-await:
    // a cancel reaches only the lookup's next cancelation point, so a later
    // `putOne` into a full queue would wait on a drain that has stopped.
    var canceled = false;
    while (true) {
        const r = (if (canceled) queue.getOneUncancelable(io) else queue.getOne(io)) catch |e| switch (e) {
            error.Closed => break,
            error.Canceled => {
                canceled = true;
                continue;
            },
        };
        switch (r) {
            .address => |a| sink.address(a),
            .canonical_name => {},
        }
    }
    const result = lookup.await(io);
    if (canceled) return error.Canceled;
    return result;
}

/// `hn.lookup`, then `queue` closed: std has `netLookup` close it, but
/// `lookupEach` drains until it is closed, so an `Io` that does not would hold
/// the call forever.
fn lookupClosing(hn: net.HostName, io: std.Io, queue: *std.Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
    defer queue.close(io);
    return hn.lookup(io, queue, options);
}

/// `::ffff:a.b.c.d`. `wasi:sockets` calls it the wrong address family on
/// every bind, connect and send; `resolveAddresses` drops it from DNS results.
pub fn isV4MappedV6(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => false,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..10], 0) and a.bytes[10] == 0xff and a.bytes[11] == 0xff,
    };
}

/// `::a.b.c.d` other than `::` and `::1`, the deprecated IPv4-compatible
/// form; refused as the wrong address family wherever IPv4-mapped is, as
/// wasmtime does.
pub fn isV4CompatibleV6(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => false,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..12], 0) and std.mem.readInt(u32, a.bytes[12..16], .big) > 1,
    };
}

/// Multicast (`224.0.0.0/4`, `ff00::/8`) or the IPv4 broadcast: not unicast.
pub fn isMulticastOrBroadcast(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| (a.bytes[0] >= 224 and a.bytes[0] <= 239) or std.mem.allEqual(u8, &a.bytes, 255),
        .ip6 => |a| a.bytes[0] == 0xff,
    };
}

/// `0.0.0.0` or `::`.
pub fn isAnyAddr(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| std.mem.allEqual(u8, &a.bytes, 0),
        .ip6 => |a| std.mem.allEqual(u8, &a.bytes, 0),
    };
}

/// The local addresses `tcp-socket.bind` refuses with `invalid-argument`
/// besides the wrong family: not unicast, IPv4-mapped, IPv4-compatible.
pub fn checkTcpBindAddress(addr: net.IpAddress) error{InvalidArgument}!void {
    if (isMulticastOrBroadcast(addr) or isV4MappedV6(addr) or isV4CompatibleV6(addr)) return error.InvalidArgument;
}

/// The remote addresses `tcp-socket.connect` refuses with `invalid-argument`
/// besides the wrong family: those `bind` refuses, the unspecified address,
/// and port 0.
pub fn checkTcpRemoteAddress(addr: net.IpAddress) error{InvalidArgument}!void {
    try checkTcpBindAddress(addr);
    if (isAnyAddr(addr) or addr.getPort() == 0) return error.InvalidArgument;
}

/// The forms `NetworkIo.check` refuses for `use` before the host's check sees
/// the address, all `invalid-argument`: what `wasi:sockets` refuses on bind and
/// connect, the 0.3 UDP send's destination rule (multicast is a valid UDP
/// destination), and for an inbound peer the mapped, compatible and
/// unspecified addresses (a wildcard-bound UDP socket can receive from
/// `0.0.0.0`).
pub fn checkForm(use: NetworkUse, addr: net.IpAddress) error{InvalidArgument}!void {
    switch (use) {
        .tcp_bind, .tcp_listen, .udp_bind => try checkTcpBindAddress(addr),
        .tcp_connect, .http_connect => try checkTcpRemoteAddress(addr),
        .udp_send => if (isAnyAddr(addr) or addr.getPort() == 0 or isV4MappedV6(addr) or isV4CompatibleV6(addr)) return error.InvalidArgument,
        .tcp_accept, .udp_receive => if (isAnyAddr(addr) or isV4MappedV6(addr) or isV4CompatibleV6(addr)) return error.InvalidArgument,
        .name_lookup, _ => {},
    }
}

fn familyMatches(family: AddressFamily, addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => family == .ipv4,
        .ip6 => family == .ipv6,
    };
}

/// `Io.VTable.netRead` / `netWrite` of Zig 0.16, which 0.17 folded into
/// `io.operate`.
pub fn netRead(io: std.Io, handle: net.Socket.Handle, data: [][]u8) !usize {
    return (try (try io.operate(.{ .net_read = .{ .socket_handle = handle, .data = data } })).net_read).data_len;
}

pub fn netWrite(io: std.Io, handle: net.Socket.Handle, data: []const []const u8) !usize {
    return (try io.operate(.{ .net_write = .{ .socket_handle = handle, .data = data } })).net_write;
}

/// One zero-timeout poll(2) on a single socket handle: true iff `interest`
/// (or an error/hup condition, which also unblocks a waiter) is pending.
pub fn pollOnce(handle: net.Socket.Handle, interest: i16) !bool {
    switch (builtin.os.tag) {
        .windows => return afdPollOnce(handle, interest),
        else => {
            var fds = [_]posix.pollfd{.{ .fd = handle, .events = interest, .revents = 0 }};
            const n = try posix.poll(&fds, 0);
            return n > 0 and (fds[0].revents & (interest | posix.POLL.ERR | posix.POLL.HUP)) != 0;
        },
    }
}

// ---- Windows readiness: IOCTL_AFD_POLL (D-319 probes #3/#4) ----
//
// The pinned `std.Io.net` windows backend drives sockets as raw NT/AFD
// handles: winsock is never initialized AND the handles are not
// winsock-registered SOCKETs (WSAPoll fails WSAENOTSOCK even after
// WSAStartup). Readiness therefore uses the NT-native AFD poll ioctl on
// the socket handle itself — the wepoll/libuv/mio approach — with a
// zero timeout (snapshot semantics: STATUS_TIMEOUT/0 handles = not
// ready).

const win = std.os.windows;

const AFD_POLL_RECEIVE: u32 = 0x0001;
const AFD_POLL_SEND: u32 = 0x0004;
const AFD_POLL_DISCONNECT: u32 = 0x0008;
const AFD_POLL_ABORT: u32 = 0x0010;
const AFD_POLL_ACCEPT: u32 = 0x0080;
const AFD_POLL_CONNECT_FAIL: u32 = 0x0100;

const AfdPollHandleInfo = extern struct {
    handle: win.HANDLE,
    events: u32,
    status: win.NTSTATUS,
};

const AfdPollInfo = extern struct {
    timeout: i64,
    number_of_handles: u32,
    exclusive: u32,
    handles: [1]AfdPollHandleInfo,
};

/// IOCTL_AFD_POLL (0x00012024).
const AFD_POLL_CTL: win.CTL_CODE = @bitCast(@as(u32, 0x00012024));

fn afdPollOnce(handle: net.Socket.Handle, interest: i16) !bool {
    if (builtin.os.tag != .windows) unreachable;
    const want: u32 = blk: {
        var w: u32 = 0;
        if (interest & POLL_IN != 0) w |= AFD_POLL_RECEIVE | AFD_POLL_DISCONNECT | AFD_POLL_ABORT | AFD_POLL_ACCEPT | AFD_POLL_CONNECT_FAIL;
        if (interest & POLL_OUT != 0) w |= AFD_POLL_SEND;
        break :blk w;
    };
    var info: AfdPollInfo = .{
        .timeout = 0, // snapshot: expire immediately when nothing is ready
        .number_of_handles = 1,
        .exclusive = 0,
        .handles = .{.{ .handle = handle, .events = want, .status = .SUCCESS }},
    };
    var iosb: win.IO_STATUS_BLOCK = undefined;
    const status = win.ntdll.NtDeviceIoControlFile(
        handle,
        null,
        null,
        null,
        &iosb,
        AFD_POLL_CTL,
        &info,
        @sizeOf(AfdPollInfo),
        &info,
        @sizeOf(AfdPollInfo),
    );
    switch (status) {
        .SUCCESS => {},
        .TIMEOUT => return false, // nothing ready within the zero timeout
        else => {
            // D-319 probe diagnostic: name the NTSTATUS on failure.
            std.log.scoped(.zwasm_sockets).warn("IOCTL_AFD_POLL failed: NTSTATUS=0x{x} (handle=0x{x}, want=0x{x})", .{ @backingInt(status), @intFromPtr(handle), want });
            return error.Unexpected;
        },
    }
    if (info.number_of_handles == 0) return false;
    return (info.handles[0].events & want) != 0;
}

// ---- Windows AFD control plane (bind / listen / dgram connect) ----
//
// Why not the pinned stdlib here: `netListenIpWindows` binds with AFD
// ShareType 1, whose NT semantics are SHARE-REUSE (the zig enum names
// {Unix,Passive,Active} mislead — the numeric values mean
// UNIQUE/REUSE/WILDCARD), so a second bind on a live listener wrongly
// succeeds — breaking the WIT address-in-use contract. And
// `netConnectIpWindows` sets SO_REUSE_UNICASTPORT unconditionally, which
// AFD rejects with INVALID_PARAMETER on datagram sockets. These helpers
// compose the same NT ioctls with a UNIQUE-share bind, no unicast-port
// option, and the address-status mapping the stdlib swallows
// (INVALID_ADDRESS_COMPONENT → AddressUnavailable, the WIT
// address-not-bindable). The produced handles plug into the stdlib data
// plane unchanged (netSend / netReceive / netAccept take the raw handle).

/// AFD BIND ShareType UNIQUE (0): the plain no-REUSEADDR winsock bind —
/// live-port rebind rejected, TIME_WAIT rebind allowed (windows default).
const AFD_SHARE_UNIQUE: win.AFD.BIND_INFO.MODE = @fromBackingInt(@intCast(0));

const WinAfdResult = struct { status: win.NTSTATUS, information: usize };

/// Issue one AFD ioctl, waiting on an NT event when the asynchronous
/// endpoint returns PENDING (the D-319 poll path never PENDs because of its
/// zero timeout; bind/listen/connect/send can).
fn winAfdControl(handle: win.HANDLE, code: win.CTL_CODE, in_buf: []const u8, out_buf: []u8) !WinAfdResult {
    var event: win.HANDLE = undefined;
    if (win.ntdll.NtCreateEvent(
        &event,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .SPECIFIC = .{ .bits = 0x3 } },
        null,
        .Notification,
        .FALSE,
    ) != .SUCCESS) return error.Unexpected;
    defer win.CloseHandle(event);
    var iosb: win.IO_STATUS_BLOCK = undefined;
    var status = win.ntdll.NtDeviceIoControlFile(
        handle,
        event,
        null,
        null,
        &iosb,
        code,
        if (in_buf.len > 0) in_buf.ptr else null,
        @intCast(in_buf.len),
        if (out_buf.len > 0) out_buf.ptr else null,
        @intCast(out_buf.len),
    );
    if (status == .PENDING) {
        _ = win.ntdll.NtWaitForSingleObject(event, .FALSE, null);
        status = iosb.u.Status;
    }
    return .{ .status = status, .information = iosb.Information };
}

/// NtCreateFile on \Device\Afd\Endpoint with the socket open-packet EA —
/// the same endpoint shape the stdlib data plane drives.
fn winOpenSocketAfd(family: AddressFamily, mode: net.Socket.Mode) !win.HANDLE {
    const af: win.LONG = switch (family) {
        .ipv4 => 2, // AF_INET
        .ipv6 => 23, // AF_INET6
    };
    const sock_type: win.LONG = switch (mode) {
        .stream => 1, // SOCK_STREAM
        .dgram => 2, // SOCK_DGRAM
        .seqpacket, .raw, .rdm => return error.Unexpected,
    };
    const proto: win.LONG = switch (mode) {
        .stream => 6, // IPPROTO_TCP
        .dgram => 17, // IPPROTO_UDP
        .seqpacket, .raw, .rdm => return error.Unexpected,
    };
    var handle: win.HANDLE = undefined;
    var iosb: win.IO_STATUS_BLOCK = undefined;
    // No IPV6_V6ONLY here: Windows opens an IPv6 socket IPv6-only by default,
    // which the tests "a TCP listener on [::] refuses an IPv4 connect…" and "a
    // UDP socket on [::] … does not receive from an IPv4 peer" pin.
    return switch (win.ntdll.NtCreateFile(
        &handle,
        .{
            .STANDARD = .{ .RIGHTS = .{ .WRITE_DAC = true }, .SYNCHRONIZE = true },
            .GENERIC = .{ .WRITE = true, .READ = true },
        },
        &.{
            .ObjectName = @constCast(&win.UNICODE_STRING.init(
                win.AFD.DEVICE_NAME ++ .{ '\\', 'E', 'n', 'd', 'p', 'o', 'i', 'n', 't' },
            )),
        },
        &iosb,
        null,
        .{},
        .{ .READ = true, .WRITE = true },
        .OPEN_IF,
        .{ .IO = .ASYNCHRONOUS },
        &win.AFD.OPEN_PACKET.FULL_EA_INFORMATION{ .Value = .{
            .EndpointType = .{
                .CONNECTIONLESS = mode == .dgram,
                .MESSAGEMODE = mode == .dgram,
                .RAW = false,
            },
            .GroupID = 0,
            .AddressFamily = af,
            .SocketType = sock_type,
            .Protocol = proto,
            .TransportDeviceNameLength = 0,
            .TransportDeviceName = undefined,
        } },
        @sizeOf(win.AFD.OPEN_PACKET.FULL_EA_INFORMATION),
    )) {
        .SUCCESS => handle,
        .PROTOCOL_NOT_SUPPORTED, .NO_SUCH_FILE => error.Unexpected,
        else => error.Unexpected,
    };
}

/// IOCTL_AFD_BIND with UNIQUE share, mapping the address statuses to the
/// WIT bind contract. Returns the OS-resolved local address (ephemeral
/// ports resolve here).
fn winAfdBind(handle: win.HANDLE, addr: net.IpAddress) !net.IpAddress {
    const Storage = extern struct { Info: win.AFD.BIND_INFO, Address: std.Io.Threaded.PosixAddress };
    var storage: Storage = .{ .Info = .{ .Mode = AFD_SHARE_UNIQUE }, .Address = undefined };
    const addr_len = std.Io.Threaded.addressToPosix(&addr, &storage.Address);
    const in_bytes = @as([]const u8, @ptrCast(&storage))[0 .. @offsetOf(Storage, "Address") + addr_len];
    const out_bytes = @as([]u8, @ptrCast(&storage.Address))[0..addr_len];
    switch ((try winAfdControl(handle, win.IOCTL.AFD.BIND, in_bytes, out_bytes)).status) {
        .SUCCESS => {},
        .SHARING_VIOLATION, .ADDRESS_ALREADY_EXISTS => return error.AddressInUse,
        .INVALID_ADDRESS_COMPONENT, .INVALID_ADDRESS => return error.AddressUnavailable,
        .ACCESS_DENIED => return error.AccessDenied,
        .INSUFFICIENT_RESOURCES => return error.SystemResources,
        else => return error.Unexpected,
    }
    return std.Io.Threaded.addressFromPosix(&storage.Address);
}

/// IOCTL_AFD_START_LISTEN (the stdlib shape, minus its REUSE-share bind).
fn winAfdListen(handle: win.HANDLE, checked: CheckedAddress, backlog: u31) !void {
    _ = checked;
    const info: win.AFD.LISTEN_INFO = .{
        .UseSAN = .FALSE,
        .MaximumConnectionQueue = backlog,
        .UseDelayedAcceptance = .FALSE,
    };
    switch ((try winAfdControl(handle, win.IOCTL.AFD.START_LISTEN, std.mem.asBytes(&info), &.{})).status) {
        .SUCCESS => {},
        .SHARING_VIOLATION, .ADDRESS_ALREADY_EXISTS => return error.AddressInUse,
        .INSUFFICIENT_RESOURCES => return error.SystemResources,
        else => return error.Unexpected,
    }
}

/// IOCTL_AFD_CONNECT: a stream socket's connect, a datagram socket's default
/// peer. Used in place of the stdlib connect, whose windows path maps no
/// failure status.
fn winAfdConnect(handle: win.HANDLE, c: CheckedAddress) !void {
    const Storage = extern struct { Reserved0: [3]usize = @splat(0), Address: std.Io.Threaded.PosixAddress };
    var storage: Storage = .{ .Address = undefined };
    const addr_len = std.Io.Threaded.addressToPosix(&c.address, &storage.Address);
    const in_bytes = @as([]const u8, @ptrCast(&storage))[0 .. @offsetOf(Storage, "Address") + addr_len];
    switch ((try winAfdControl(handle, win.IOCTL.AFD.CONNECT, in_bytes, &.{})).status) {
        .SUCCESS => {},
        .INVALID_ADDRESS_COMPONENT, .INVALID_ADDRESS => return error.AddressUnavailable,
        .CONNECTION_REFUSED => return error.ConnectionRefused,
        .NETWORK_UNREACHABLE => return error.NetworkUnreachable,
        .HOST_UNREACHABLE => return error.HostUnreachable,
        .INSUFFICIENT_RESOURCES => return error.SystemResources,
        else => return error.Unexpected,
    }
}

/// IOCTL_AFD_GET_ADDRESS (getsockname): the OS-truth local endpoint. The
/// output is a plain sockaddr at offset 0 (NOT the TDI_ADDRESS_INFO shape
/// documentation suggests — verified by byte dump on real Windows:
/// `0200 <port> 7f000001…` for v4, `1700 <port> …` for v6).
fn winAfdGetSockName(handle: win.HANDLE) !net.IpAddress {
    var storage: std.Io.Threaded.PosixAddress = undefined;
    @memset(@as([]u8, @ptrCast(&storage))[0..@sizeOf(std.Io.Threaded.PosixAddress)], 0);
    switch ((try winAfdControl(handle, win.IOCTL.AFD.GET_ADDRESS, &.{}, @as([]u8, @ptrCast(&storage))[0..@sizeOf(std.Io.Threaded.PosixAddress)])).status) {
        .SUCCESS => {},
        else => return error.Unexpected,
    }
    return std.Io.Threaded.addressFromPosix(&storage);
}

/// IOCTL_AFD_SEND for a connected TCP socket. Why not the stdlib netWrite:
/// its windows path maps NO failure statuses, so a send racing the peer's
/// close (STATUS_PIPE_DISCONNECTED etc.) surfaces as error.Unexpected and
/// the guest sees `other` instead of connection-reset (flaked the official
/// sockets-tcp-receive under full-suite load).
fn winAfdSend(handle: win.HANDLE, bytes: []const u8) !usize {
    const wsabuf = [1]win.AFD.WSABUF(.@"const"){.{ .len = @intCast(bytes.len), .buf = bytes.ptr }};
    const info: win.AFD.SEND_INFO = .{
        .BufferArray = &wsabuf,
        .BufferCount = 1,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = .{},
    };
    const r = try winAfdControl(handle, win.IOCTL.AFD.SEND, std.mem.asBytes(&info), &.{});
    return switch (r.status) {
        .SUCCESS => r.information,
        .PIPE_DISCONNECTED, .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .CONNECTION_ABORTED, .LOCAL_DISCONNECT => error.ConnectionAborted,
        .GRACEFUL_DISCONNECT => error.BrokenPipe,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        else => error.Unexpected,
    };
}

/// Windows connect from `local`: fresh AFD stream socket, bind, then the
/// CONNECT ioctl (blocking via the event wait).
fn winBoundConnect(family: AddressFamily, local: CheckedAddress, remote: CheckedAddress) !win.HANDLE {
    const handle = try winOpenSocketAfd(family, .stream);
    errdefer win.CloseHandle(handle);
    _ = try winAfdBind(handle, local.address);
    try winAfdConnect(handle, remote);
    return handle;
}

/// Windows TCP bind with the WIT bind contract (UNIQUE share).
fn winBindStream(c: CheckedAddress) !net.Socket {
    const addr = c.address;
    const handle = try winOpenSocketAfd(switch (addr) {
        .ip4 => .ipv4,
        .ip6 => .ipv6,
    }, .stream);
    errdefer win.CloseHandle(handle);
    const resolved = try winAfdBind(handle, addr);
    return .{ .handle = handle, .address = resolved };
}

/// Windows UDP bind with UNIQUE share + WIT status mapping.
fn winUdpBind(family: AddressFamily, addr: net.IpAddress) !net.Socket {
    const handle = try winOpenSocketAfd(family, .dgram);
    errdefer win.CloseHandle(handle);
    const resolved = try winAfdBind(handle, addr);
    return .{ .handle = handle, .address = resolved };
}

// ============================================================
// Tests
// ============================================================
const testing = std.testing;

/// A host holding the grant, for the tests' `NetworkIo` mints.
fn grantedHost(io: std.Io) host_mod.Host {
    return .{ .alloc = testing.allocator, .allow_network = true, .io = io };
}

/// An `Io` whose `netLookup` queues `answers` addresses, 192.0.2.1 up at the
/// port asked, one `putOne` each as std's does, then closes the queue; or
/// answers `fail` when it is set. `calls` counts the lookups; `done` is set
/// when one has returned. One at a time: the state is global.
pub const TestLookup = struct {
    var base: std.Io = undefined;
    var answers: u8 = 0;
    pub var calls: usize = 0;
    pub var done: std.Io.Event = .unset;
    pub var fail: ?net.HostName.LookupError = null;
    vtable: std.Io.VTable,

    pub fn init(base_io: std.Io, n: u8) TestLookup {
        base = base_io;
        answers = n;
        calls = 0;
        done = .unset;
        fail = null;
        var vtable = base_io.vtable.*;
        vtable.netLookup = netLookup;
        return .{ .vtable = vtable };
    }

    pub fn io(self: *const TestLookup) std.Io {
        return .{ .userdata = base.userdata, .vtable = &self.vtable };
    }

    pub fn nth(i: u8) net.IpAddress {
        return .{ .ip4 = .{ .bytes = .{ 192, 0, 2, i + 1 }, .port = 0 } };
    }

    fn netLookup(_: ?*anyopaque, _: net.HostName, q: *std.Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
        calls += 1;
        defer done.set(base);
        defer q.close(base);
        if (fail) |e| return e;
        for (0..answers) |i| {
            var a = nth(@intCast(i));
            a.setPort(options.port);
            q.putOne(base, .{ .address = a }) catch |e| return switch (e) {
                error.Canceled => error.Canceled,
                error.Closed => unreachable, // only this closes it
            };
        }
    }
};

/// `function(args)`, or null when it has not returned within `bound`: a
/// lookup that never returns fails its test instead of holding the run.
pub fn testWithin(io: std.Io, bound: std.Io.Duration, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !?@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Race = union(enum) {
        done: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        expired: std.Io.Cancelable!void,
    };
    var results: [2]Race = undefined;
    var race: std.Io.Select(Race) = .init(io, &results);
    defer race.cancelDiscard();
    try race.concurrent(.done, function, args);
    try race.concurrent(.expired, std.Io.sleep, .{ io, bound, .awake });
    return switch (try race.await()) {
        .done => |r| r,
        .expired => null,
    };
}

test "tcp client lifecycle: create → connect → echo against a loopback listener" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    // In-test loopback listener on an ephemeral port (the impl-3 e2e host
    // echo server's seed).
    const listen_addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    var server = try listen_addr.listen(io, .{ .mode = .stream, .protocol = .tcp });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try client.finishConnect();
    try testing.expectEqual(TcpState.connected, client.state);

    var conn = try server.accept(io);
    defer conn.close(io);

    // client → server
    try testing.expectEqual(@as(usize, 4), try client.send(io, "ping"));
    var srv_buf: [16]u8 = undefined;
    var srv_bufs = [_][]u8{&srv_buf};
    const got = try netRead(io, conn.socket.handle, &srv_bufs);
    try testing.expectEqualStrings("ping", srv_buf[0..got]);

    // server → client; readiness flips the client's POLL.IN pollable.
    const reply = [_][]const u8{"pong"};
    _ = try netWrite(io, conn.socket.handle, &reply);
    var attempts: u32 = 0;
    while (!(try client.ready(POLL_IN)) and attempts < 500) : (attempts += 1) {
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
    try testing.expect(try client.ready(POLL_IN));
    var cli_buf: [16]u8 = undefined;
    const echoed = try client.recv(io, &cli_buf);
    try testing.expectEqualStrings("pong", cli_buf[0..echoed]);
}

test "tcp state machine: invalid transitions are rejected" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var sock = TcpSocket.create(nio, .ipv4);
    defer sock.deinit(io);
    // finish before start → not-in-progress.
    try testing.expectError(error.NotInProgress, sock.finishBind());
    try testing.expectError(error.NotInProgress, sock.finishConnect());
    // recv/send/ready before connected → invalid-state.
    var buf: [4]u8 = undefined;
    try testing.expectError(error.InvalidState, sock.recv(io, &buf));
    try testing.expectError(error.InvalidState, sock.send(io, "x"));
    try testing.expectError(error.InvalidState, sock.ready(POLL_IN));
    // family mismatch → invalid-argument.
    try testing.expectError(error.InvalidArgument, sock.startConnect(nio, .{ .ip6 = net.Ip6Address.loopback(1) }));
    // bind twice → invalid-state on the second start-bind.
    try sock.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try testing.expectError(error.InvalidState, sock.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) }));
    try sock.finishBind();
    try testing.expectEqual(TcpState.bound, sock.state);
    // bound → connect is Phase-2 scope (std.Io.net has no bound connect).
    try testing.expectError(error.OptionUnsupported, sock.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(1) }));
}

test "tcp connect to a closed port surfaces connection-refused at finish-connect" {
    // D-323: the pinned Zig 0.16 stdlib's windows `netConnectIpWindows` not only
    // mis-maps NTSTATUS 0xC0000236 (CONNECTION_REFUSED) to error.Unexpected, it
    // can ABORT the test runner (ntdll crash through the Threaded-Io connect path
    // on a real loopback connect to a just-closed ephemeral port) — that aborts
    // the entire windows unit-test binary and blocks the Win64 gate. Skip the
    // real-network portion on windows until the pinned stdlib's windows connect is
    // robust; the pure error-code mapping is still asserted below on every host.
    if (builtin.os.tag != .windows) {
        var threaded: std.Io.Threaded = .init(testing.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const host = grantedHost(io);
        const nio = try host.network();

        // Grab an ephemeral port, then close the listener so nothing accepts.
        const listen_addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
        var server = try listen_addr.listen(io, .{ .mode = .stream, .protocol = .tcp });
        const port = server.socket.address.getPort();
        server.deinit(io);

        var sock = TcpSocket.create(nio, .ipv4);
        defer sock.deinit(io);
        try sock.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
        try testing.expectError(error.ConnectionRefused, sock.finishConnect());
    }
    try testing.expectEqual(ErrorCode.connection_refused, errorToCode(error.ConnectionRefused));
}

test "tcp listener lifecycle: bind → listen → accept → echo (ADR-0180 Phase 2)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var listener = TcpSocket.create(nio, .ipv4);
    defer listener.deinit(io);
    try listener.setListenBacklog(8);
    try listener.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try listener.finishBind();
    // bound (pre-listen): local-address reports the REQUESTED port (0 —
    // the deferred-bind DIVERGENCE; resolution happens at listen).
    try testing.expectEqual(@as(u16, 0), (try listener.localAddress()).getPort());
    try listener.startListen(nio);
    try listener.finishListen();
    try testing.expectEqual(TcpState.listening, listener.state);

    // listening: local-address now carries the RESOLVED ephemeral port.
    const local = try listener.localAddress();
    const port = local.getPort();
    try testing.expect(port != 0);

    // No queued connection yet → accept is would-block, readiness false.
    try testing.expect(!(try listener.ready(POLL_IN)));
    try testing.expectError(error.WouldBlock, listener.accept(io, &host));

    // A client connects (kernel backlog completes the handshake).
    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try client.finishConnect();

    var attempts: u32 = 0;
    while (!(try listener.ready(POLL_IN)) and attempts < 500) : (attempts += 1) {
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
    var accepted = try listener.accept(io, &host);
    defer accepted.deinit(io);
    try testing.expectEqual(TcpState.connected, accepted.state);

    // Echo through the accepted socket: client → accepted → client.
    try testing.expectEqual(@as(usize, 4), try client.send(io, "ping"));
    var srv_buf: [16]u8 = undefined;
    const got = try accepted.recv(io, &srv_buf);
    try testing.expectEqualStrings("ping", srv_buf[0..got]);
    try testing.expectEqual(@as(usize, 4), try accepted.send(io, "pong"));
    var cli_buf: [16]u8 = undefined;
    const echoed = try client.recv(io, &cli_buf);
    try testing.expectEqualStrings("pong", cli_buf[0..echoed]);
}

test "tcp connected endpoints: local-address is OS-resolved, remote-address is the peer" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var listener = TcpSocket.create(nio, .ipv4);
    defer listener.deinit(io);
    try listener.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try listener.finishBind();
    try listener.startListen(nio);
    try listener.finishListen();
    const srv_port = (try listener.localAddress()).getPort();

    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(srv_port) });
    try client.finishConnect();

    // Client local endpoint: the OS-resolved ephemeral port (the pinned
    // stdlib resolves it on every connect path: getsockname on POSIX, the
    // AFD BIND output on windows).
    const cli_local = try client.localAddress();
    try testing.expect(cli_local.getPort() != 0);
    try testing.expect(cli_local.getPort() != srv_port);
    // Client remote endpoint: the listener's address.
    try testing.expectEqual(srv_port, (try client.remoteAddress()).getPort());

    var attempts: u32 = 0;
    while (!(try listener.ready(POLL_IN)) and attempts < 500) : (attempts += 1) {
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
    var accepted = try listener.accept(io, &host);
    defer accepted.deinit(io);
    // Accepted remote endpoint: the client's OS-resolved local endpoint.
    try testing.expectEqual(cli_local.getPort(), (try accepted.remoteAddress()).getPort());
    // Accepted local endpoint: the listener's endpoint.
    try testing.expectEqual(srv_port, (try accepted.localAddress()).getPort());
}

test "tcp bind honors the spec's SO_REUSEADDR contract: TIME_WAIT rebind ok, active-listen bind rejected" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    // Establish a connection whose server side actively closes, leaving the
    // listener port's (P, client-port) pair in TIME_WAIT.
    var listener = TcpSocket.create(nio, .ipv4);
    try listener.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try listener.finishBind();
    try listener.bindNow(nio);
    try listener.listenNow(nio);
    const port = (try listener.localAddress()).getPort();

    // While the listener is live: a second bind to the same port must be
    // address-in-use (the REUSEADDR contract must NOT leak SO_REUSEPORT,
    // which would let this bind succeed).
    var squatter = TcpSocket.create(nio, .ipv4);
    defer squatter.deinit(io);
    try squatter.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try squatter.finishBind();
    try testing.expectError(error.AddressInUse, squatter.bindNow(nio));

    var client = TcpSocket.create(nio, .ipv4);
    try client.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try client.finishConnect();
    var attempts: u32 = 0;
    while (!(try listener.ready(POLL_IN)) and attempts < 500) : (attempts += 1) {
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
    var accepted = try listener.accept(io, &host);
    // Server side closes FIRST (the active closer holds TIME_WAIT on P).
    accepted.deinit(io);
    client.deinit(io);
    listener.deinit(io);

    // Immediate rebind of P must succeed per the sockets WIT implementors
    // note (implicit SO_REUSEADDR: bind is not affected by TIME_WAIT).
    var rebind = TcpSocket.create(nio, .ipv4);
    defer rebind.deinit(io);
    try rebind.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try rebind.finishBind();
    try rebind.bindNow(nio);
    try rebind.listenNow(nio);
    try testing.expectEqual(port, (try rebind.localAddress()).getPort());
}

/// The handle a 0.3 `bind` opened, before `listen` or `connect` takes it.
fn boundHandle(sock: *const TcpSocket) net.Socket.Handle {
    return sock.bound.?.handle;
}

test "tcp connect from an explicitly bound socket preserves the bound port" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var listener = TcpSocket.create(nio, .ipv4);
    defer listener.deinit(io);
    try listener.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try listener.finishBind();
    try listener.bindNow(nio);
    try listener.listenNow(nio);
    const srv_port = (try listener.localAddress()).getPort();

    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try client.finishBind();
    try client.bindNow(nio);
    const bound_port = (try client.localAddress()).getPort();
    try testing.expect(bound_port != 0);
    const bound_handle = boundHandle(&client);
    // A mark on the bound socket, which a socket reopened for the connect
    // would not carry: on POSIX a reopened socket can reuse the fd number.
    if (builtin.os.tag != .windows) try posix.setsockopt(bound_handle, posix.SOL.SOCKET, posix.SO.KEEPALIVE, &std.mem.toBytes(@as(c_int, 1)));

    try client.connectFromBound(nio, .{ .ip4 = net.Ip4Address.loopback(srv_port) });
    try client.finishConnect();
    try testing.expectEqual(TcpState.connected, client.state);
    try testing.expectEqual(bound_handle, client.stream.?.socket.handle);
    if (builtin.os.tag != .windows) {
        var keep_alive: c_int = 0;
        var len: posix.socklen_t = @sizeOf(c_int);
        try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.getsockopt(client.stream.?.socket.handle, posix.SOL.SOCKET, posix.SO.KEEPALIVE, std.mem.asBytes(&keep_alive), &len)));
        try testing.expect(keep_alive != 0);
    }
    try testing.expectEqual(bound_port, (try client.localAddress()).getPort());
    try testing.expectEqual(srv_port, (try client.remoteAddress()).getPort());

    var attempts: u32 = 0;
    while (!(try listener.ready(POLL_IN)) and attempts < 500) : (attempts += 1) {
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
    var accepted = try listener.accept(io, &host);
    defer accepted.deinit(io);
    try testing.expectEqual(bound_port, (try accepted.remoteAddress()).getPort());

    // Round-trip: the raw fd plugs into the normal io vtable paths.
    try testing.expectEqual(@as(usize, 4), try client.send(io, "ping"));
    var buf: [8]u8 = undefined;
    const got = try accepted.recv(io, &buf);
    try testing.expectEqualStrings("ping", buf[0..got]);
}

test "a connect to a socket the 0.3 bind bound is not established" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var sock = TcpSocket.create(nio, .ipv4);
    defer sock.deinit(io);
    try sock.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try sock.finishBind();
    try sock.bindNow(nio);
    try expectNotListening(io, .{ .ip4 = net.Ip4Address.loopback((try sock.localAddress()).getPort()) });
}

/// Fails unless a connect to `target`, an IPv4 loopback port that is bound
/// and not listening, is not established, in each OS's own way.
pub fn expectNotListening(io: std.Io, target: net.IpAddress) !void {
    const host = grantedHost(io);
    const nio = try host.network();
    switch (builtin.os.tag) {
        // Linux and Windows answer the SYN with a reset.
        .linux, .windows => {
            var client = TcpSocket.create(nio, .ipv4);
            defer client.deinit(io);
            try client.startConnect(nio, target);
            try testing.expectError(error.ConnectionRefused, client.finishConnect());
        },
        // XNU drops a SYN for a socket that is bound and not listening
        // (`tcp_input`: TCPS_CLOSED goes to `drop`, not `dropwithreset`), so
        // the connect gets no answer. TCP_CONNECTIONTIMEOUT ends it after 1 s.
        .macos => {
            const client = try posixBindStream(try nio.check(.tcp_bind, .{ .ip4 = net.Ip4Address.loopback(0) }));
            defer client.close(io);
            try posix.setsockopt(client.handle, posix.IPPROTO.TCP, posix.TCP.CONNECTIONTIMEOUT, &std.mem.toBytes(@as(c_int, 1)));
            try testing.expectError(error.ConnectionTimedOut, posixConnectBound(client.handle, try nio.check(.tcp_connect, target)));
        },
        else => {},
    }
}

test "deinit closes a socket the 0.3 bind bound" {
    // POSIX only: a closed handle reads back EBADF.
    // SIBLING-AT: src/wasi/p2_sockets.zig "a failed connect from a bound socket closes it and frees its port"
    if (comptime builtin.os.tag == .windows) return;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var sock = TcpSocket.create(nio, .ipv4);
    try sock.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try sock.finishBind();
    try sock.bindNow(nio);
    const handle = boundHandle(&sock);
    sock.deinit(io);
    var sock_type: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    try testing.expectEqual(posix.E.BADF, posix.errno(posix.system.getsockopt(handle, posix.SOL.SOCKET, posix.SO.TYPE, std.mem.asBytes(&sock_type), &len)));
}

test "two TCP sockets bound to one address never both listen" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var a = TcpSocket.create(nio, .ipv4);
    defer a.deinit(io);
    try a.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try a.finishBind();
    try a.bindNow(nio);
    const port = (try a.localAddress()).getPort();

    var b = TcpSocket.create(nio, .ipv4);
    defer b.deinit(io);
    try b.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try b.finishBind();
    if (comptime builtin.os.tag == .linux) {
        // SO_REUSEADDR on both lets two sockets bind one address while
        // neither listens; the second listen is refused.
        try b.bindNow(nio);
        try a.listenNow(nio);
        try testing.expectError(error.AddressInUse, b.listenNow(nio));
        try testing.expectEqual(TcpState.bound, b.state);
    } else {
        // macOS needs SO_REUSEPORT for an exact duplicate; Windows binds
        // with AFD_SHARE_UNIQUE.
        try testing.expectError(error.AddressInUse, b.bindNow(nio));
        try a.listenNow(nio);
    }

    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try client.finishConnect();
    try waitReadable(io, a.server.?.socket.handle);
    var accepted = try a.accept(io, &host);
    defer accepted.deinit(io);
    try testing.expectEqual((try client.localAddress()).getPort(), (try accepted.remoteAddress()).getPort());
}

test "a failed connect from a bound socket closes it and frees its port" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    // A port bound and closed again has no socket: every OS answers a SYN
    // to it with a reset.
    var gone = TcpSocket.create(nio, .ipv4);
    try gone.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try gone.finishBind();
    try gone.bindNow(nio);
    const refused_port = (try gone.localAddress()).getPort();
    gone.deinit(io);

    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try client.finishBind();
    try client.bindNow(nio);
    const port = (try client.localAddress()).getPort();
    const handle = boundHandle(&client);
    try client.connectFromBound(nio, .{ .ip4 = net.Ip4Address.loopback(refused_port) });
    try testing.expectError(error.ConnectionRefused, client.finishConnect());
    try testing.expect(client.bound == null);
    // Linux lets `next` bind and listen beside an open, unlistening socket on
    // the port, so the fd itself is checked.
    if (builtin.os.tag != .windows) {
        var sock_type: c_int = 0;
        var len: posix.socklen_t = @sizeOf(c_int);
        try testing.expectEqual(posix.E.BADF, posix.errno(posix.system.getsockopt(handle, posix.SOL.SOCKET, posix.SO.TYPE, std.mem.asBytes(&sock_type), &len)));
    }

    var next = TcpSocket.create(nio, .ipv4);
    defer next.deinit(io);
    try next.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try next.finishBind();
    try next.bindNow(nio);
    try next.listenNow(nio);
}

test "a second connect to one peer from a shared bound address is address-in-use" {
    // Linux only: macOS and Windows refuse the second bind, so the second
    // connect never happens there.
    // SIBLING-AT: src/wasi/p2_sockets.zig "two TCP sockets bound to one address never both listen"
    if (comptime builtin.os.tag != .linux) return;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var listener = TcpSocket.create(nio, .ipv4);
    defer listener.deinit(io);
    try listener.listenNow(nio);
    const srv_port = (try listener.localAddress()).getPort();

    var a = TcpSocket.create(nio, .ipv4);
    defer a.deinit(io);
    try a.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try a.finishBind();
    try a.bindNow(nio);
    const port = (try a.localAddress()).getPort();

    var b = TcpSocket.create(nio, .ipv4);
    defer b.deinit(io);
    try b.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try b.finishBind();
    try b.bindNow(nio);

    try a.connectFromBound(nio, .{ .ip4 = net.Ip4Address.loopback(srv_port) });
    try a.finishConnect();
    try b.connectFromBound(nio, .{ .ip4 = net.Ip4Address.loopback(srv_port) });
    try testing.expectError(error.AddressInUse, b.finishConnect());
}

test "tcp listenNow on a bound socket fails without the host's io, before the state changes" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var host = grantedHost(io);
    const nio = try host.network();

    var sock = TcpSocket.create(nio, .ipv4);
    defer sock.deinit(io);
    try sock.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try sock.finishBind();
    try sock.bindNow(nio);
    host.io = null;
    try testing.expectError(error.NoHostIo, sock.listenNow(nio));
    try testing.expectEqual(TcpState.bound, sock.state);
}

test "tcp listener state machine: invalid transitions are rejected" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var sock = TcpSocket.create(nio, .ipv4);
    defer sock.deinit(io);
    // listen before bound / finish before start / accept before listening.
    try testing.expectError(error.InvalidState, sock.startListen(nio));
    try testing.expectError(error.NotInProgress, sock.finishListen());
    try testing.expectError(error.InvalidState, sock.accept(io, &host));
    try testing.expectError(error.InvalidState, sock.localAddress());
    // backlog 0 is invalid-argument per spec.
    try testing.expectError(error.InvalidArgument, sock.setListenBacklog(0));

    try sock.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try sock.finishBind();
    try sock.startListen(nio);
    try sock.finishListen();
    // live listener: backlog update is truthful not-supported.
    try testing.expectError(error.OptionUnsupported, sock.setListenBacklog(4));
    // connected-client local-address: the OS-resolved ephemeral endpoint.
    var client = TcpSocket.create(nio, .ipv4);
    defer client.deinit(io);
    try client.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback((try sock.localAddress()).getPort()) });
    try client.finishConnect();
    try testing.expect((try client.localAddress()).getPort() != 0);
}

test "resolveAddresses looks up the lower-cased host copy, its trailing dot kept, that the check was asked about" {
    // A `netLookup` that records the name and answers nothing, so no resolver
    // runs. It leaves the queue open, as a non-std `Io` may (`lookupClosing`).
    const Spy = struct {
        var seen: [net.HostName.max_len]u8 = undefined;
        var seen_len: usize = 0;
        var seen_at: usize = 0;
        fn netLookup(_: ?*anyopaque, hn: net.HostName, _: *std.Io.Queue(net.HostName.LookupResult), _: net.HostName.LookupOptions) net.HostName.LookupError!void {
            @memcpy(seen[0..hn.bytes.len], hn.bytes);
            seen_len = hn.bytes.len;
            seen_at = @intFromPtr(hn.bytes.ptr);
            return error.UnknownHostName;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.netLookup = Spy.netLookup;
    var policy: host_mod.TestPolicy = .{};
    var host: host_mod.Host = .{ .alloc = testing.allocator, .allow_network = true, .io = .{ .userdata = testing.io.userdata, .vtable = &vtable }, .network_check = policy.check() };
    var name = "ZWASM.Example.".*;
    var out: std.ArrayList(net.IpAddress) = .empty;
    try testing.expectError(error.NameUnresolvable, resolveAddresses(try host.network(), &name, testing.allocator, &out));
    try testing.expectEqualStrings("zwasm.example.", Spy.seen[0..Spy.seen_len]);
    const at = @intFromPtr(&name);
    try testing.expect(Spy.seen_at < at or Spy.seen_at >= at + name.len);
    try policy.expectCalls(&.{.{ .use = .name_lookup, .text = "zwasm.example" }});
}

test "resolveAddresses returns all of a name's more than 32 addresses when async has no thread (#814)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const lookup: TestLookup = .init(threaded.io(), 33);
    const host = grantedHost(lookup.io());
    var out: std.ArrayList(net.IpAddress) = .empty;
    defer out.deinit(testing.allocator);
    const r = (try testWithin(threaded.io(), .fromSeconds(10), resolveAddresses, .{ try host.network(), "many.test", testing.allocator, &out })) orelse return error.TestTimedOut;
    try r;
    try testing.expectEqual(33, out.items.len);
    for (out.items, 0..) |a, i| try testing.expect(a.eql(&TestLookup.nth(@intCast(i))));
    try testing.expectEqual(1, TestLookup.calls);
}

test "resolveAddresses, out of memory mid-answer, drains the lookup and appends nothing (#814)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const lookup: TestLookup = .init(threaded.io(), 40);
    const host = grantedHost(lookup.io());
    // The first append allocates; growing the list cannot remap and fails to allocate.
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var out: std.ArrayList(net.IpAddress) = .empty;
    defer out.deinit(failing.allocator());
    // 40 answers fill the 32-slot queue: a drain that stopped at the failure would hold the lookup.
    const r = (try testWithin(threaded.io(), .fromSeconds(10), resolveAddresses, .{ try host.network(), "many.test", failing.allocator(), &out })) orelse return error.TestTimedOut;
    try testing.expectError(error.OutOfMemory, r);
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(0, out.items.len);
    try testing.expect(TestLookup.done.isSet());
    try testing.expectEqual(1, TestLookup.calls);
}

test "resolveAddresses refuses a name, without looking it up, on an Io without concurrency (#814)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const lookup: TestLookup = .init(threaded.io(), 1);
    const host = grantedHost(lookup.io());
    const nio = try host.network();
    var out: std.ArrayList(net.IpAddress) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.ResolverFailure, resolveAddresses(nio, "one.test", testing.allocator, &out));
    try testing.expectEqual(0, TestLookup.calls);
    try resolveAddresses(nio, "192.0.2.7", testing.allocator, &out);
    try testing.expectEqual(1, out.items.len);
    try testing.expectEqual(0, TestLookup.calls);
}

/// A caller of `lookupEach` canceled at its first address. std passes a
/// cancelation point only where a task blocks, so `lookupEach` answers
/// `Canceled` if its drain blocks after the cancel and otherwise returns with
/// the cancel still pending: `lookup` asks for that, so either way it answers
/// `Canceled`, and `error.TestCancelLost` if the cancel was taken and not
/// answered.
const CancelAtFirst = struct {
    io: std.Io,
    /// The cancel waits until the fake lookup has returned.
    after_lookup: bool,
    n: usize = 0,
    first: std.Io.Event = .unset,

    // Holds the caller at its first address until the cancel lands, then
    // re-arms it for the caller's next cancelation point.
    pub fn address(self: *CancelAtFirst, _: net.IpAddress) void {
        self.n += 1;
        if (self.n != 1) return;
        self.first.set(self.io);
        self.io.sleep(.fromSeconds(30), .awake) catch |e| switch (e) {
            error.Canceled => self.io.recancel(),
        };
    }

    fn lookup(self: *CancelAtFirst, lookup_io: std.Io, hn: net.HostName) (net.HostName.LookupError || std.Io.ConcurrentError || error{TestCancelLost})!void {
        try lookupEach(lookup_io, hn, 0, self);
        try self.io.checkCancel();
        return error.TestCancelLost;
    }

    fn run(self: *CancelAtFirst, lookup_io: std.Io) !void {
        var caller = try self.io.concurrent(lookup, .{ self, lookup_io, try net.HostName.init("many.test") });
        errdefer if (caller.cancel(self.io)) {
            // Stopped; this path answers its own error.
        } else |_| {
            // Stopped either way.
        };
        try self.first.wait(self.io);
        if (self.after_lookup) try TestLookup.done.wait(self.io);
        return caller.cancel(self.io);
    }

    fn expect(io: std.Io, answers: u8, after_lookup: bool) !void {
        const fake: TestLookup = .init(io, answers);
        var self: CancelAtFirst = .{ .io = io, .after_lookup = after_lookup };
        const r = (try testWithin(io, .fromSeconds(10), run, .{ &self, fake.io() })) orelse return error.TestTimedOut;
        // A lookup still running writes into a frame that has returned, and
        // `threaded.deinit` would wait on it: stop here, under the test's name.
        if (!TestLookup.done.isSet()) @panic("lookupEach answered before its lookup returned");
        try testing.expectError(error.Canceled, r);
        try testing.expectEqual(answers, self.n);
    }
};

test "lookupEach, canceled while the lookup still produces, drains and awaits it and keeps the cancel (#814)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    // 40 do not fit the queue, so the lookup is still running at the cancel.
    try CancelAtFirst.expect(threaded.io(), 40, false);
}

test "lookupEach, canceled after the lookup returned, drains it and keeps the cancel (#814)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    // 33 fit (one held by the caller, 32 queued), so the lookup returns
    // before the cancel and the drain finds every address queued.
    try CancelAtFirst.expect(threaded.io(), 33, true);
}

test "resolve-addresses core: literals parse locally, invalid names reject, localhost resolves" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();
    var out: std.ArrayList(net.IpAddress) = .empty;
    defer out.deinit(testing.allocator);

    // IP literals: parsed locally, returned as-is (the WIT fast path).
    try resolveAddresses(nio, "192.0.2.7", testing.allocator, &out);
    try testing.expectEqual(1, out.items.len);
    try testing.expectEqual(@as(u8, 192), out.items[0].ip4.bytes[0]);
    out.clearRetainingCapacity();
    try resolveAddresses(nio, "::1", testing.allocator, &out);
    try testing.expectEqual(1, out.items.len);
    try testing.expectEqual(@as(u8, 1), out.items[0].ip6.bytes[15]);
    out.clearRetainingCapacity();

    // Syntactically invalid → invalid-argument class.
    try testing.expectError(error.InvalidName, resolveAddresses(nio, "bad name!", testing.allocator, &out));

    // Real resolution via the hosts file (deterministic on POSIX runners;
    // the windows resolver path is exercised by the same core through the
    // stdlib but "localhost" hosts-file behavior there is not pinned).
    if (builtin.os.tag != .windows) {
        try resolveAddresses(nio, "localhost", testing.allocator, &out);
        try testing.expect(out.items.len >= 1);
        for (out.items) |a| switch (a) {
            .ip4 => |v| try testing.expectEqual(@as(u8, 127), v.bytes[0]),
            .ip6 => |v| try testing.expectEqual(@as(u8, 1), v.bytes[15]),
        };
    }
}

test "errorToCode: spec ordinals pinned" {
    try testing.expectEqual(@as(u8, 8), @backingInt(ErrorCode.would_block));
    try testing.expectEqual(@as(u8, 9), @backingInt(ErrorCode.invalid_state));
    try testing.expectEqual(@as(u8, 12), @backingInt(errorToCode(error.AddressInUse)));
    try testing.expectEqual(@as(u8, 14), @backingInt(errorToCode(error.ConnectionRefused)));
    try testing.expectEqual(@as(u8, 20), @backingInt(ErrorCode.permanent_resolver_failure));
    try testing.expectEqual(ErrorCode.unknown, errorToCode(error.Unexpected));
}

/// `IPV6_V6ONLY` as the OS reports it for `handle` (POSIX).
fn readV6Only(handle: net.Socket.Handle) !bool {
    var value: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    if (posix.errno(posix.system.getsockopt(handle, posix.IPPROTO.IPV6, posix.IPV6.V6ONLY, std.mem.asBytes(&value), &len)) != .SUCCESS) return error.Unexpected;
    return value != 0;
}

/// Whether `handle` reads IPV6_V6ONLY = 1; prints `site` when not.
fn isV6Only(site: []const u8, handle: net.Socket.Handle) !bool {
    if (try readV6Only(handle)) return true;
    std.debug.print("{s}: IPV6_V6ONLY is 0\n", .{site});
    return false;
}

/// Waits up to a second for `handle` to be readable, so a blocking read after
/// it cannot hang the test.
fn waitReadable(io: std.Io, handle: net.Socket.Handle) !void {
    var attempts: u32 = 0;
    while (!(try pollOnce(handle, POLL_IN))) : (attempts += 1) {
        if (attempts == 500) return error.Timeout;
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
}

test "each opener of an IPv6 socket sets IPV6_V6ONLY" {
    // POSIX only: Windows opens IPv6 sockets IPv6-only by default, where a
    // read-back of 1 would pin nothing; the [::] listener and UDP tests do.
    // SIBLING-AT: src/wasi/p2_sockets.zig (the [::] TCP listener / UDP tests)
    if (comptime builtin.os.tag == .windows) return;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();
    // Each socket binds `::`: Linux turns IPV6_V6ONLY on by itself for a
    // socket bound to a specific IPv6 address, which would pin nothing.
    const any: net.IpAddress = .{ .ip6 = net.Ip6Address.unspecified(0) };
    var all_set = true;

    // posixBindStream: every TCP socket but an unbound connect's.
    var tcp = TcpSocket.create(nio, .ipv6);
    defer tcp.deinit(io);
    try tcp.startBind(nio, any);
    try tcp.finishBind();
    try tcp.bindNow(nio);
    if (!try isV6Only("tcp bind", boundHandle(&tcp))) all_set = false;

    // UdpSocket.bind
    var udp = UdpSocket.create(nio, .ipv6);
    defer udp.deinit(io);
    try udp.bind(nio, any);
    if (!try isV6Only("udp bind", udp.socket.?.handle)) all_set = false;

    // UdpSocket.ensureBound
    var implicit = UdpSocket.create(nio, .ipv6);
    defer implicit.deinit(io);
    try implicit.ensureBound(nio);
    if (!try isV6Only("udp implicit bind", implicit.socket.?.handle)) all_set = false;
    try testing.expect(all_set);
}

test "a TCP listener on [::] refuses an IPv4 connect and accepts an IPv6 one" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var listener = TcpSocket.create(nio, .ipv6);
    defer listener.deinit(io);
    try listener.startBind(nio, .{ .ip6 = net.Ip6Address.unspecified(0) });
    try listener.finishBind();
    try listener.startListen(nio);
    try listener.finishListen();
    const port = (try listener.localAddress()).getPort();

    var v4 = TcpSocket.create(nio, .ipv4);
    defer v4.deinit(io);
    try v4.startConnect(nio, .{ .ip4 = net.Ip4Address.loopback(port) });
    try testing.expectError(error.ConnectionRefused, v4.finishConnect());

    var v6 = TcpSocket.create(nio, .ipv6);
    defer v6.deinit(io);
    try v6.startConnect(nio, .{ .ip6 = net.Ip6Address.loopback(port) });
    try v6.finishConnect();
    try waitReadable(io, listener.server.?.socket.handle);
    var accepted = try listener.accept(io, &host);
    defer accepted.deinit(io);
    try testing.expect((try accepted.remoteAddress()) == .ip6);
}

test "a UDP socket on [::], bound explicitly or implicitly, does not receive from an IPv4 peer" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var all_v6 = true;
    for ([_]bool{ true, false }) |explicit| {
        var rx = UdpSocket.create(nio, .ipv6);
        defer rx.deinit(io);
        if (explicit) try rx.bind(nio, .{ .ip6 = net.Ip6Address.unspecified(0) }) else try rx.ensureBound(nio);
        const port = (try rx.localAddress()).getPort();

        // The IPv4 datagram goes first: if it arrived, it would be read first.
        var tx4 = UdpSocket.create(nio, .ipv4);
        defer tx4.deinit(io);
        try tx4.sendTo(nio, .{ .ip4 = net.Ip4Address.loopback(port) }, "v4");
        var tx6 = UdpSocket.create(nio, .ipv6);
        defer tx6.deinit(io);
        try tx6.sendTo(nio, .{ .ip6 = net.Ip6Address.loopback(port) }, "v6");

        try waitReadable(io, rx.socket.?.handle);
        var buf: [8]u8 = undefined;
        const got = try rx.receiveFrom(io, &buf);
        if (!std.mem.eql(u8, "v6", buf[0..got.n])) {
            std.debug.print("{s} bind: first datagram was \"{s}\"\n", .{ if (explicit) "explicit" else "implicit", buf[0..got.n] });
            all_v6 = false;
        }
    }
    try testing.expect(all_v6);
}

test "a UDP socket connected while unbound holds no OS socket after disconnect" {
    // POSIX only: the std-connect socket is not IPv6-only, so it must not
    // outlive the connection. Windows connects the bound AFD handle instead.
    // SIBLING-AT: src/wasi/p2_sockets.zig (the [::] UDP test binds that handle)
    if (comptime builtin.os.tag == .windows) return;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();

    var sock = UdpSocket.create(nio, .ipv6);
    defer sock.deinit(io);
    try sock.connect(nio, .{ .ip6 = net.Ip6Address.loopback(9) });
    try testing.expect(sock.os_connected and sock.socket != null);
    try sock.disconnect(io);
    try testing.expect(sock.socket == null);
    try testing.expect(!sock.os_connected);
}

test "checkForm refuses, for each use, the forms wasi:sockets calls invalid for it" {
    const Row = struct { use: NetworkUse, refused: []const []const u8, accepted: []const u8 };
    const rows = [_]Row{
        .{ .use = .tcp_bind, .refused = &.{ "224.0.0.1:0", "255.255.255.255:0", "[ff02::1]:0", "[::ffff:127.0.0.1]:0", "[::7f00:1]:0" }, .accepted = "0.0.0.0:0" },
        .{ .use = .tcp_listen, .refused = &.{ "224.0.0.1:0", "[::ffff:127.0.0.1]:0" }, .accepted = "[::]:0" },
        .{ .use = .udp_bind, .refused = &.{ "255.255.255.255:0", "[::7f00:1]:0" }, .accepted = "127.0.0.1:0" },
        .{ .use = .tcp_connect, .refused = &.{ "224.0.0.1:80", "[::ffff:127.0.0.1]:80", "[::7f00:1]:80", "0.0.0.0:80", "[::]:80", "127.0.0.1:0" }, .accepted = "127.0.0.1:80" },
        .{ .use = .http_connect, .refused = &.{ "0.0.0.0:80", "127.0.0.1:0" }, .accepted = "[::1]:80" },
        .{ .use = .udp_send, .refused = &.{ "0.0.0.0:53", "127.0.0.1:0", "[::ffff:127.0.0.1]:53", "[::7f00:1]:53" }, .accepted = "224.0.0.1:53" },
        .{ .use = .tcp_accept, .refused = &.{ "0.0.0.0:68", "[::]:5", "[::ffff:1.2.3.4]:5", "[::2]:5" }, .accepted = "127.0.0.1:40000" },
        .{ .use = .udp_receive, .refused = &.{ "0.0.0.0:68", "[::]:5", "[::ffff:1.2.3.4]:5" }, .accepted = "224.0.0.1:0" },
        .{ .use = .name_lookup, .refused = &.{}, .accepted = "0.0.0.0:0" },
    };
    var ok = true;
    for (rows) |row| {
        for (row.refused) |text| {
            if (checkForm(row.use, try net.IpAddress.parseLiteral(text))) |_| {
                std.debug.print("{t} {s}: accepted, want invalid-argument\n", .{ row.use, text });
                ok = false;
            } else |_| {
                // invalid-argument, checkForm's only error: the refusal this row wants.
            }
        }
        checkForm(row.use, try net.IpAddress.parseLiteral(row.accepted)) catch {
            std.debug.print("{t} {s}: refused, want accepted\n", .{ row.use, row.accepted });
            ok = false;
        };
    }
    try testing.expect(ok);
}

test "an accept drops at most max_refused_per_call refused peers, then answers would-block with the rest still queued" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = grantedHost(io);
    const nio = try host.network();
    var listener = TcpSocket.create(nio, .ipv4);
    defer listener.deinit(io);
    try listener.startBind(nio, .{ .ip4 = net.Ip4Address.loopback(0) });
    try listener.finishBind();
    try listener.startListen(nio);
    try listener.finishListen();
    const target: CheckedAddress = .{ .address = try listener.localAddress() };

    // 65 refused peers, then one allowed; the policy refuses each refused
    // peer's own port, read from its local endpoint.
    const n_refused = max_refused_per_call + 1;
    var peers: [n_refused + 1]net.Stream = undefined;
    var rules: [n_refused]host_mod.TestPolicy.Rule = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |p| p.close(io);
    while (opened < peers.len) : (opened += 1) {
        peers[opened] = try connectStream(io, target);
        if (opened < n_refused) rules[opened] = .{ .use = .tcp_accept, .port = peers[opened].socket.address.getPort() };
    }
    var policy: host_mod.TestPolicy = .{ .refuse = &rules };
    var checked = grantedHost(io);
    checked.network_check = policy.check();

    var attempts: u32 = 0;
    while (!(try listener.ready(POLL_IN)) and attempts < 500) : (attempts += 1)
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    try testing.expectError(error.WouldBlock, listener.accept(io, &checked));
    if (policy.count != max_refused_per_call) {
        std.debug.print("first accept: expected {d} checks, saw {d}\n", .{ max_refused_per_call, policy.count });
        return error.TestExpectedEqual;
    }
    try testing.expect(try listener.ready(POLL_IN));
    var accepted = try listener.accept(io, &checked);
    defer accepted.deinit(io);
    try testing.expectEqual(peers[n_refused].socket.address.getPort(), (try accepted.remoteAddress()).getPort());
    try testing.expectEqual(@as(usize, max_refused_per_call + 2), policy.count);
}
