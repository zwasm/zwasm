//! WASI host capability table (Phase 4 / §9.4 / 4.2).
//!
//! Holds the pre-instantiation state a `wasi_snapshot_preview1`
//! module needs from its host: argv, environ, fd table (with
//! stdin / stdout / stderr pre-populated at index 0 / 1 / 2),
//! preopens. The §9.4 / 4.3+ syscall handlers consume this
//! struct; the §9.4 / 4.7 import-resolution wires it onto a
//! `Runtime`.
//!
//! No syscall behaviour lives here yet — `Host` is the typed
//! container only (per ROADMAP §P13). The std.process.Init
//! adapter (`Host.initFromProcess`) lands in §9.4 / 4.7
//! alongside the binding integration.
//!
//! Zone 2 (`src/wasi/`) — may import Zone 0 (`util/`) +
//! Zone 1 + Zone 2-self. MUST NOT import Zone 2-other
//! (`interp/`, `jit*/`) or Zone 3 (`c_api/`, `cli/`).

const std = @import("std");

const p1 = @import("preview1.zig");
const p2_sockets = @import("p2_sockets.zig");

const Allocator = std.mem.Allocator;

/// Classification of an entry in `Host.fd_table`. The 0/1/2
/// slots are always `.stdin` / `.stdout` / `.stderr`. `.file` /
/// `.dir` are populated when a guest opens or pre-opens a path.
/// `.closed` marks a freed slot — the table reuses indices
/// rather than shrinking.
pub const FdKind = enum(u8) {
    stdin,
    stdout,
    stderr,
    file,
    dir,
    closed,
};

/// One row of the host's fd table. Placeholder fields for the
/// underlying file handle / preopen path land alongside the
/// §9.4 / 4.4 (`fd_read` / `fd_write`) and §9.4 / 4.5
/// (`path_open`) handlers — this chunk wires the kind +
/// rights only.
pub const OpenFd = struct {
    kind: FdKind,
    rights_base: p1.Rights = 0,
    rights_inheriting: p1.Rights = 0,
    /// `fdstat.fs_flags` — the writable subset of the WASI
    /// snapshot-1 fd flags (FDFLAGS_APPEND / NONBLOCK / SYNC /
    /// DSYNC / RSYNC). Updated via `fd_fdstat_set_flags`; read
    /// out via `fd_fdstat_get`.
    fs_flags: p1.Fdflags = 0,
    /// Host-OS file handle for `.dir` (preopen-root) and
    /// `.file` (post-`path_open`) slots. Null for stdio
    /// kinds. The `.dir` flavour is set by `addPreopen`; the
    /// `.file` flavour is set by `pathOpen` (§9.4 / 4.5
    /// chunk b).
    host_handle: ?std.posix.fd_t = null,
    /// Logical sequential cursor for a `.file` slot, in bytes from the file
    /// start. `fd_read`/`fd_write` use positional IO at this offset and advance
    /// it (Zig 0.16 `std.Io.File` is positional-only — no OS-cursor seek);
    /// `fd_seek` sets it, `fd_tell` reads it. `fd_pread`/`fd_pwrite` take an
    /// explicit offset and do NOT touch it (WASI). One exception: while
    /// `fs_flags` carries FDFLAGS_APPEND, `fd_write` ignores this cursor as a
    /// destination and writes at end-of-file, then leaves the cursor there.
    pos: u64 = 0,

    /// True when this fd carries every bit in `needed`. A preview1 call is
    /// gated by the rights its witx doc comment names; an fd whose
    /// `fs_rights_base` is missing one owes the guest `notcapable`.
    pub fn has(self: *const OpenFd, needed: p1.Rights) bool {
        return self.rights_base & needed == needed;
    }
};

/// One environment-variable entry. Both `key` and `value` are
/// owned by the Host's allocator and freed in `deinit`.
pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

/// One preopen — a host-side directory the guest sees at
/// `guest_path`. The `host_fd` is a host-OS file descriptor
/// pointing at the directory; the §9.4 / 4.5 (`path_open`)
/// handler combines it with guest-supplied relative paths via
/// `openat` to enforce the no-`..`-escape rule. `guest_path`
/// is owned by the Host's allocator.
pub const PreopenEntry = struct {
    host_fd: std.posix.fd_t,
    guest_path: []const u8,
};

/// A preopen REQUEST queued by a config builder that has no io
/// token at config time (the C-API `zwasm_wasi_config_preopen_dir`,
/// ADR-0184). Both paths are owned by the Host's allocator.
/// `materializePendingPreopens` opens `host_path` via `Host.io` at
/// instantiation time and promotes the entry into `preopens`.
pub const PendingPreopen = struct {
    host_path: []const u8,
    guest_path: []const u8,
};

/// Default rights granted to inherited stdio fds. Mirrors the
/// witx `fdflags` defaults a `wasi-libc`-compiled guest expects
/// from a vanilla preopen-style stdin / stdout / stderr.
const STDIO_READ_RIGHTS: p1.Rights = p1.RIGHTS_FD_READ | p1.RIGHTS_POLL_FD_READWRITE;
const STDIO_WRITE_RIGHTS: p1.Rights = p1.RIGHTS_FD_WRITE | p1.RIGHTS_POLL_FD_READWRITE;

/// The network grant as a value, built by `Host.network` after its check. A
/// struct literal also compiles and skips the check; nothing guards that.
/// Holds the host rather than a copy of its `io`, so a stored value reads the
/// `io` current at use.
pub const NetworkIo = struct {
    host: *const Host,

    pub fn io(self: NetworkIo) error{NoHostIo}!std.Io {
        return self.host.io orelse error.NoHostIo;
    }

    /// `address` for `use`: refused in a form `wasi:sockets` calls invalid for
    /// the use, whether or not a check is set, then asked of the host's check.
    pub fn check(self: NetworkIo, use: NetworkUse, address: std.Io.net.IpAddress) error{ NoHostIo, InvalidArgument, AccessDenied }!CheckedAddress {
        return self.ask(use, address, .{ .address = address });
    }

    /// `address` for `http_connect`, as `check` asks it, with the request's
    /// host spelled as `checkName` hands it over.
    pub fn checkHttp(self: NetworkIo, address: std.Io.net.IpAddress, name: std.Io.net.HostName) error{ NoHostIo, InvalidArgument, AccessDenied }!CheckedAddress {
        return self.ask(.http_connect, address, .{ .http = .{ .address = address, .name = checkedName(name) } });
    }

    /// `name` for `name_lookup`, asked of the host's check.
    pub fn checkName(self: NetworkIo, name: std.Io.net.HostName) error{ NoHostIo, AccessDenied }!void {
        _ = try self.io();
        if (self.host.network_check) |c| {
            if (!c.func(c.ctx, .name_lookup, .{ .name = checkedName(name) })) return error.AccessDenied;
        }
    }

    /// The one order an address is asked in: the io, then the form, then the
    /// host's check.
    fn ask(self: NetworkIo, use: NetworkUse, address: std.Io.net.IpAddress, target: NetworkTarget) error{ NoHostIo, InvalidArgument, AccessDenied }!CheckedAddress {
        _ = try self.io();
        try p2_sockets.checkForm(use, address);
        if (self.host.network_check) |c| {
            if (!c.func(c.ctx, use, target)) return error.AccessDenied;
        }
        return mint(address);
    }
};

/// `name` as a check is handed it: without its trailing dot. A `HostName` has
/// passed WASI's validation, so the check never sees a name WASI refuses; it
/// ends in at most one dot and is not a dot alone.
fn checkedName(name: std.Io.net.HostName) []const u8 {
    return if (std.mem.endsWith(u8, name.bytes, ".")) name.bytes[0 .. name.bytes.len - 1] else name.bytes;
}

/// What a network operation is about to do with the address it names
/// (ADR-0238). Adding a member is not a breaking change.
pub const NetworkUse = enum(u8) { tcp_bind, tcp_listen, tcp_connect, tcp_accept, udp_bind, udp_send, udp_receive, http_connect, name_lookup, _ };

/// What `NetworkCheck` is asked about: an address, a name, or for
/// `http_connect` an address with the request's host, spelled as
/// `name_lookup` gets it; an IP-literal host is not looked up and is its
/// own name.
pub const NetworkTarget = union(enum) {
    address: std.Io.net.IpAddress,
    name: []const u8,
    http: struct { address: std.Io.net.IpAddress, name: []const u8 },
};

/// The embedder's check on `Host.network_check` (ADR-0238 point 9):
/// - It runs on the thread running the guest while zwasm holds it (inside a
///   host call, or between a component's async callbacks), and blocks it;
///   `Instance.interrupt` and timeouts are not seen while it runs.
/// - It must not call into zwasm (an instance, a linker, the store): re-entry
///   is forbidden.
/// - It is called after WASI's validation of the address or name. The name is
///   a host copy (at most 254 bytes), valid for the call only; the address is
///   passed by value. A name is ASCII (letters, digits, hyphens, dots) and
///   arrives lower-cased, without the trailing dot a guest may write. The
///   lookup keeps that dot: with it the resolver skips search domains and may
///   not match a hosts-file line, so an allowed name can get a different
///   answer than its dotless spelling gets.
/// - `false` refuses; there is no error path, so a policy that cannot decide
///   returns `false`.
/// - It is asked before an attempt starts; HTTP's per-attempt limit runs only
///   the connect concurrently, never the check.
/// - An allowed name may be queried with the host's search domains appended,
///   by the resolver's rule (`ndots` on Unix), not only a single-label name.
/// - One guest operation can ask more than once: once per address a name
///   resolves to, once per refused peer an accept or a receive drops, and
///   again when the OS bind happens later than the operation that asked for it.
pub const NetworkCheck = struct {
    ctx: ?*anyopaque,
    func: *const fn (?*anyopaque, NetworkUse, NetworkTarget) bool,
};

/// An address `NetworkIo.check` allowed for one use; the functions that reach
/// the OS take this, not an address. A struct literal also compiles and skips
/// the check; nothing guards that.
pub const CheckedAddress = struct { address: std.Io.net.IpAddress };

/// The only constructor of a `CheckedAddress`; only `NetworkIo.ask` calls it.
fn mint(address: std.Io.net.IpAddress) CheckedAddress {
    return .{ .address = address };
}

/// Whether an accepted or received `peer` reaches the guest. Takes the host,
/// not a `NetworkIo`: inbound needs no grant (ADR-0238 point 1). With no check
/// set every peer does, in any form; with one, a peer in a form `checkForm`
/// refuses for `use` is dropped without asking.
pub fn allowsPeer(host: *const Host, use: NetworkUse, peer: std.Io.net.IpAddress) bool {
    const c = host.network_check orelse return true;
    p2_sockets.checkForm(use, peer) catch return false;
    return c.func(c.ctx, use, .{ .address = peer });
}

/// Refuses while a check is set, for a family that does not ask it yet
/// (ADR-0238 point 11). Each later unit of #712 deletes its own calls.
pub fn refuseUnwired(host: *const Host) error{AccessDenied}!void {
    if (host.network_check != null) return error.AccessDenied;
}

pub const Host = struct {
    alloc: Allocator,
    args: [][]const u8 = &.{},
    envs: []EnvEntry = &.{},
    preopens: []PreopenEntry = &.{},
    /// Preopen requests awaiting an io token (ADR-0184); drained
    /// by `materializePendingPreopens` at instantiation.
    pending_preopens: std.ArrayList(PendingPreopen) = .empty,
    /// Directory handles opened BY the Host (pending-preopen
    /// materialization). Closed at `deinit`; handles passed in
    /// via `addPreopen` stay caller-owned and are NOT closed.
    owned_preopen_fds: std.ArrayList(std.posix.fd_t) = .empty,
    fd_table: std.ArrayList(OpenFd) = .empty,
    /// Set by `proc_exit` (`src/wasi/proc.zig`) to the requested
    /// exit code; the dispatch surface checks this after each
    /// host-call to short-circuit further execution and surface
    /// the exit code through the binding's Trap path.
    exit_code: ?u32 = null,
    /// Optional capture buffers for fd 1 / fd 2 (`fd_write`).
    /// When non-null, `fd_write` appends to these instead of
    /// the real host stdio — tests use this to assert on
    /// guest-emitted output. The §9.4 / 4.8 `zwasm run` CLI
    /// wires real stdout / stderr at instantiation by leaving
    /// these null and setting `stdout_writer` / `stderr_writer`
    /// (forthcoming in 4.7/4.8).
    stdout_buffer: ?*std.ArrayList(u8) = null,
    stderr_buffer: ?*std.ArrayList(u8) = null,
    /// Allocator used to GROW the caller-owned `stdout_buffer` / `stderr_buffer`.
    /// When null the Host's own `alloc` is used. An embedder that owns the
    /// capture buffers (e.g. cljw `wasm/run`) sets this to the SAME allocator it
    /// will free / `toOwnedSlice` them with, so the buffer's grow-allocator and
    /// the caller's free-allocator agree (no cross-allocator invalid-free).
    capture_alloc: ?Allocator = null,
    /// Cap on how many bytes each capture buffer may accumulate. `null` =
    /// unbounded, which is what every caller got before this existed and what
    /// they still get by default.
    ///
    /// Capture buffers hold GUEST-CHOSEN volumes of data in HOST memory, and no
    /// other budget bounds them: fuel bounds instructions, and bytes-per-
    /// instruction is entirely the guest's choice. Measured from cljw
    /// (`wasm/run`, its D-349): a guest looping on a 64-byte `fd_write` buffered
    /// 64,000,000 bytes for 1,000,000 fuel — 64 bytes per unit — so under
    /// zwasm's own 1e9 default fuel the host would buffer ~64 GB before the fuel
    /// trap fired.
    ///
    /// The cap is PER BUFFER, so an embedder capping both stdout and stderr
    /// bounds itself at 2x this number.
    max_capture_bytes: ?u64 = null,
    /// Set once a capture buffer hit `max_capture_bytes`. The embedder reports
    /// it; zwasm does not decide what a truncated capture means to the caller.
    capture_truncated: bool = false,
    /// Optional source of bytes for `fd_read` over fd 0 (stdin).
    /// Tests set both; `stdin_pos` is mutated as the guest reads.
    stdin_bytes: ?[]const u8 = null,
    /// When `stdin_bytes` is null, serve the guest's fd 0 from the host
    /// process's own stdin, one read at a time (#257, #508). A byte slice
    /// would have to be read to EOF before the guest runs, which caps the
    /// input and blocks on a pipe that never closes; reading on demand has
    /// neither problem and lets a terminal work interactively. Needs `io`.
    stdin_inherit: bool = false,
    stdin_pos: usize = 0,
    /// Lets a component reach the host's network (`--allow-network`). Off, the
    /// sockets hosts answer socket creation, bind / connect / listen, UDP send
    /// and name lookup with access-denied, and the HTTP hosts a send with
    /// HTTP-request-denied, through `network`. Which addresses it reaches is
    /// `network_check`'s.
    allow_network: bool = false,
    /// Asked with the use and the address or name after `allow_network`
    /// grants an operation; `null` allows every address. Accept, which needs
    /// no grant, asks it whenever it is set. While it is set, UDP (receive
    /// included) is refused: it does not ask it yet.
    network_check: ?NetworkCheck = null,
    /// `std.Io` value the host calls do their I/O through (files,
    /// sockets, name lookup, HTTP). Set by the binding at instance
    /// setup (§9.4 / 4.7+) from the engine's io context; tests pass
    /// `std.testing.io`. When null, fs syscalls return `Errno.nosys`.
    /// A name lookup runs as a concurrent task on it and is refused
    /// when it cannot start one at that moment.
    io: ?std.Io = null,

    /// The only reader of `allow_network`: the `p2_sockets.zig` functions that
    /// open a socket or reach the OS, and `httpExchange`, take the `NetworkIo`
    /// this returns.
    pub fn network(self: *const Host) error{AccessDenied}!NetworkIo {
        if (!self.allow_network) return error.AccessDenied;
        return .{ .host = self };
    }

    /// Construct a Host with stdio fds 0 / 1 / 2 pre-populated.
    /// Callers grow `args` / `envs` / `preopens` via the
    /// respective setters before consuming the table.
    pub fn init(alloc: Allocator) !Host {
        var h: Host = .{ .alloc = alloc };
        try h.fd_table.append(alloc, .{ .kind = .stdin, .rights_base = STDIO_READ_RIGHTS });
        try h.fd_table.append(alloc, .{ .kind = .stdout, .rights_base = STDIO_WRITE_RIGHTS });
        try h.fd_table.append(alloc, .{ .kind = .stderr, .rights_base = STDIO_WRITE_RIGHTS });
        return h;
    }

    pub fn deinit(self: *Host) void {
        for (self.args) |a| self.alloc.free(a);
        self.alloc.free(self.args);
        for (self.envs) |e| {
            self.alloc.free(e.key);
            self.alloc.free(e.value);
        }
        self.alloc.free(self.envs);
        for (self.preopens) |p| self.alloc.free(p.guest_path);
        self.alloc.free(self.preopens);
        for (self.pending_preopens.items) |p| {
            self.alloc.free(p.host_path);
            self.alloc.free(p.guest_path);
        }
        self.pending_preopens.deinit(self.alloc);
        // Host-opened preopen dirs need the io they were opened
        // with; it is always set when owned fds exist (materialize
        // requires it) unless the embedder cleared it afterwards.
        if (self.io) |io| {
            for (self.owned_preopen_fds.items) |fd| {
                const d: std.Io.Dir = .{ .handle = fd };
                d.close(io);
            }
        }
        self.owned_preopen_fds.deinit(self.alloc);
        self.fd_table.deinit(self.alloc);
    }

    /// Queue a preopen request for `materializePendingPreopens`
    /// (ADR-0184 — config builders without an io token). Copies
    /// both paths.
    pub fn addPendingPreopen(self: *Host, host_path: []const u8, guest_path: []const u8) !void {
        const host_copy = try self.alloc.dupe(u8, host_path);
        errdefer self.alloc.free(host_copy);
        const guest_copy = try self.alloc.dupe(u8, guest_path);
        errdefer self.alloc.free(guest_copy);
        try self.pending_preopens.append(self.alloc, .{
            .host_path = host_copy,
            .guest_path = guest_copy,
        });
    }

    /// Open every queued preopen request via `Host.io` and promote
    /// it into `preopens` (ADR-0184; instantiation-time so errors
    /// surface where wasm-c-api reports them). Promotion is
    /// per-entry: on failure the failing request (and any after
    /// it) stays pending and the error propagates — the caller
    /// fails instantiation. No-op when nothing is pending.
    pub fn materializePendingPreopens(self: *Host) !void {
        if (self.pending_preopens.items.len == 0) return;
        const io = self.io orelse return error.NoHostIo;
        while (self.pending_preopens.items.len > 0) {
            const entry = self.pending_preopens.items[0];
            const dir = try std.Io.Dir.cwd().openDir(io, entry.host_path, .{ .iterate = true });
            errdefer dir.close(io);
            try self.owned_preopen_fds.append(self.alloc, dir.handle);
            errdefer _ = self.owned_preopen_fds.pop();
            _ = try self.addPreopen(dir.handle, entry.guest_path);
            self.alloc.free(entry.host_path);
            self.alloc.free(entry.guest_path);
            _ = self.pending_preopens.orderedRemove(0);
        }
    }

    /// Replace the args slice with a deep copy of `src`. Existing
    /// args are released first so this is a "set" semantics, not
    /// an "append".
    pub fn setArgs(self: *Host, src: []const []const u8) !void {
        for (self.args) |a| self.alloc.free(a);
        self.alloc.free(self.args);
        const buf = try self.alloc.alloc([]const u8, src.len);
        errdefer self.alloc.free(buf);
        var copied: usize = 0;
        errdefer for (buf[0..copied]) |a| self.alloc.free(a);
        for (src, 0..) |s, i| {
            buf[i] = try self.alloc.dupe(u8, s);
            copied += 1;
        }
        self.args = buf;
    }

    /// Replace the envs slice. `keys` and `vals` must have the
    /// same length; pairs are stored independently so a future
    /// `environ_get` can write them in any order.
    pub fn setEnvs(self: *Host, keys: []const []const u8, vals: []const []const u8) !void {
        if (keys.len != vals.len) return error.EnvsKeyValueLengthMismatch;
        for (self.envs) |e| {
            self.alloc.free(e.key);
            self.alloc.free(e.value);
        }
        self.alloc.free(self.envs);
        const buf = try self.alloc.alloc(EnvEntry, keys.len);
        errdefer self.alloc.free(buf);
        var copied: usize = 0;
        errdefer for (buf[0..copied]) |e| {
            self.alloc.free(e.key);
            self.alloc.free(e.value);
        };
        for (keys, vals, 0..) |k, v, i| {
            const k_copy = try self.alloc.dupe(u8, k);
            errdefer self.alloc.free(k_copy);
            const v_copy = try self.alloc.dupe(u8, v);
            buf[i] = .{ .key = k_copy, .value = v_copy };
            copied += 1;
        }
        self.envs = buf;
    }

    /// Append a preopen and reserve an fd-table slot for it.
    /// Returns the guest fd (3, 4, …) the preopen now occupies;
    /// the corresponding `OpenFd.kind` is `.dir`.
    pub fn addPreopen(
        self: *Host,
        host_fd: std.posix.fd_t,
        guest_path: []const u8,
    ) !p1.Fd {
        const path_copy = try self.alloc.dupe(u8, guest_path);
        errdefer self.alloc.free(path_copy);
        const new_preopens = try self.alloc.realloc(self.preopens, self.preopens.len + 1);
        new_preopens[self.preopens.len] = .{ .host_fd = host_fd, .guest_path = path_copy };
        self.preopens = new_preopens;
        try self.fd_table.append(self.alloc, .{
            .kind = .dir,
            .rights_base = p1.RIGHTS_DIRECTORY_BASE,
            .rights_inheriting = p1.RIGHTS_DIRECTORY_INHERITING,
            .host_handle = host_fd,
        });
        return @intCast(self.fd_table.items.len - 1);
    }

    /// Resolve a guest fd to its `OpenFd` slot. Returns `null`
    /// for out-of-range fds; callers translate that to
    /// `Errno.badf`. Closed slots return a non-null pointer to
    /// a row whose `kind == .closed` — also a `badf` from the
    /// caller's perspective.
    pub fn translateFd(self: *Host, guest_fd: p1.Fd) ?*OpenFd {
        if (guest_fd >= self.fd_table.items.len) return null;
        return &self.fd_table.items[guest_fd];
    }
};

// ============================================================
// Tests
// ============================================================

/// A `NetworkCheck` for tests: refuses the uses `refuse` names (a rule with a
/// port refuses that port only, one with an address, an IP literal, that
/// address only; a name has neither) and allows the rest, and records each
/// call. A test may change `refuse` between calls.
pub const TestPolicy = struct {
    pub const Rule = struct { use: NetworkUse, port: ?u16 = null, address: ?[]const u8 = null };
    pub const Call = struct { use: NetworkUse, target: NetworkTarget };
    /// What `expectCalls` compares: the use, the address or name, and for
    /// `http_connect` the name it carries. A `null` port matches any port
    /// but 0.
    pub const Want = struct { use: NetworkUse, text: []const u8, port: ?u16 = 0, name: ?[]const u8 = null };

    refuse: []const Rule = &.{},
    /// Every call, recorded or not.
    count: usize = 0,
    calls: [16]Call = undefined,
    names: [16][254]u8 = undefined,

    pub fn check(self: *TestPolicy) NetworkCheck {
        return .{ .ctx = self, .func = decide };
    }

    pub fn recorded(self: *const TestPolicy) []const Call {
        return self.calls[0..@min(self.count, self.calls.len)];
    }

    fn decide(ctx: ?*anyopaque, use: NetworkUse, target: NetworkTarget) bool {
        const self: *TestPolicy = @ptrCast(@alignCast(ctx.?));
        if (self.count < self.calls.len) {
            const i = self.count;
            self.calls[i] = .{ .use = use, .target = switch (target) {
                .address => target,
                .name => |n| .{ .name = self.copyName(i, n) },
                .http => |h| .{ .http = .{ .address = h.address, .name = self.copyName(i, h.name) } },
            } };
        }
        self.count += 1;
        const addr: ?std.Io.net.IpAddress = switch (target) {
            .address => |a| a,
            .http => |h| h.address,
            .name => null,
        };
        const port: ?u16 = if (addr) |a| a.getPort() else null;
        for (self.refuse) |r| {
            if (r.use != use) continue;
            if (r.port != null and r.port != port) continue;
            if (r.address) |text| {
                const a = addr orelse continue;
                const want = std.Io.net.IpAddress.parse(text, a.getPort()) catch @panic("TestPolicy: a rule's address is not an IP literal");
                if (!want.eql(&a)) continue;
            }
            return false;
        }
        return true;
    }

    fn copyName(self: *TestPolicy, i: usize, n: []const u8) []const u8 {
        const len = @min(n.len, self.names[i].len);
        @memcpy(self.names[i][0..len], n[0..len]);
        return self.names[i][0..len];
    }

    /// Fails unless the calls recorded are `want`, in order; prints both.
    pub fn expectCalls(self: *const TestPolicy, want: []const Want) !void {
        const got = self.recorded();
        var ok = got.len == want.len and self.count == got.len;
        if (ok) for (got, want) |g, w| {
            if (!matches(g, w)) ok = false;
        };
        if (ok) return;
        std.debug.print("network check: expected {d} calls, saw {d}\n", .{ want.len, self.count });
        for (want) |w| std.debug.print("  want {t} {s} port {?d} for {?s}\n", .{ w.use, w.text, w.port, w.name });
        for (got) |g| switch (g.target) {
            .address => |a| std.debug.print("  saw  {t} {f}\n", .{ g.use, a }),
            .name => |n| std.debug.print("  saw  {t} name {s}\n", .{ g.use, n }),
            .http => |h| std.debug.print("  saw  {t} {f} for {s}\n", .{ g.use, h.address, h.name }),
        };
        return error.TestExpectedEqual;
    }

    fn matches(g: Call, w: Want) bool {
        if (g.use != w.use) return false;
        const addr = switch (g.target) {
            .address => |a| a,
            .http => |h| if (std.mem.eql(u8, h.name, w.name orelse return false)) h.address else return false,
            .name => |n| return std.mem.eql(u8, n, w.text),
        };
        if (w.port) |p| {
            if (addr.getPort() != p) return false;
        } else if (addr.getPort() == 0) return false;
        const parsed = std.Io.net.IpAddress.parse(w.text, addr.getPort()) catch return false;
        return parsed.eql(&addr);
    }
};

const testing = std.testing;

test "Host.init: stdio fds pre-populated at 0/1/2 with default rights" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();

    try testing.expectEqual(@as(usize, 3), h.fd_table.items.len);
    try testing.expectEqual(FdKind.stdin, h.fd_table.items[0].kind);
    try testing.expectEqual(FdKind.stdout, h.fd_table.items[1].kind);
    try testing.expectEqual(FdKind.stderr, h.fd_table.items[2].kind);
    // Stdio carries POLL_FD_READWRITE alongside its read/write right: a guest
    // that polls stdin/stdout/stderr is the ordinary case, not a privilege.
    try testing.expectEqual(p1.RIGHTS_FD_READ | p1.RIGHTS_POLL_FD_READWRITE, h.fd_table.items[0].rights_base);
    try testing.expectEqual(p1.RIGHTS_FD_WRITE | p1.RIGHTS_POLL_FD_READWRITE, h.fd_table.items[1].rights_base);
}

test "Host.network: refused without the grant, and the value reads the host's current io" {
    var h: Host = .{ .alloc = testing.allocator };
    try testing.expectError(error.AccessDenied, h.network());
    h.allow_network = true;
    const nio = try h.network();
    try testing.expectError(error.NoHostIo, nio.io());
    h.io = testing.io;
    try testing.expectEqual(testing.io.userdata, (try nio.io()).userdata);
}

test "Host.translateFd: stdio resolves; out-of-range returns null" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();

    const slot = h.translateFd(1) orelse return error.MissingStdout;
    try testing.expectEqual(FdKind.stdout, slot.kind);
    try testing.expect(h.translateFd(99) == null);
}

test "Host.setArgs: deep-copies caller-supplied args" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();

    var src_buf: [3][]const u8 = .{ "zwasm", "run", "hello.wasm" };
    try h.setArgs(&src_buf);
    try testing.expectEqual(@as(usize, 3), h.args.len);
    try testing.expectEqualStrings("zwasm", h.args[0]);
    try testing.expectEqualStrings("hello.wasm", h.args[2]);
    // Mutating the source array doesn't leak into the host copy.
    src_buf[0] = "X";
    try testing.expectEqualStrings("zwasm", h.args[0]);
}

test "Host.setEnvs: paired keys + vals deep-copied" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();

    const keys: [2][]const u8 = .{ "PATH", "HOME" };
    const vals: [2][]const u8 = .{ "/usr/bin:/bin", "/root" };
    try h.setEnvs(&keys, &vals);
    try testing.expectEqual(@as(usize, 2), h.envs.len);
    try testing.expectEqualStrings("PATH", h.envs[0].key);
    try testing.expectEqualStrings("/root", h.envs[1].value);
}

test "Host.setEnvs: length mismatch errors out" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();
    const keys: [1][]const u8 = .{"A"};
    const vals: [2][]const u8 = .{ "1", "2" };
    try testing.expectError(error.EnvsKeyValueLengthMismatch, h.setEnvs(&keys, &vals));
}

test "Host.addPreopen: extends fd_table; new slot is .dir at fd 3" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();

    // host_fd is opaque to this layer (4.5 path_open
    // dereferences it). Use a typed-undefined sentinel — fd_t
    // is `c_int` on Mac / Linux but `HANDLE` (`*anyopaque`) on
    // Windows; `undefined` is the only literal that types
    // portably. The test never reads the value back.
    const fake_fd: std.posix.fd_t = undefined;
    const fd = try h.addPreopen(fake_fd, "/sandbox");
    try testing.expectEqual(@as(p1.Fd, 3), fd);
    try testing.expectEqual(@as(usize, 1), h.preopens.len);
    try testing.expectEqualStrings("/sandbox", h.preopens[0].guest_path);

    const slot = h.translateFd(fd) orelse return error.MissingPreopen;
    try testing.expectEqual(FdKind.dir, slot.kind);
    try testing.expect((slot.rights_base & p1.RIGHTS_PATH_OPEN) != 0);
}

test "Host.deinit: leak-clean after addPreopen + setArgs + setEnvs" {
    // testing.allocator is leak-detecting; this test fails the
    // run if any of the dupes leak.
    var h = try Host.init(testing.allocator);

    var args: [2][]const u8 = .{ "zwasm", "hello" };
    try h.setArgs(&args);
    const keys: [1][]const u8 = .{"K"};
    const vals: [1][]const u8 = .{"V"};
    try h.setEnvs(&keys, &vals);
    const fake_fd: std.posix.fd_t = undefined;
    _ = try h.addPreopen(fake_fd, "/p");

    h.deinit();
}

test "Host.addPendingPreopen + materializePendingPreopens: opens via io, promotes (ADR-0184)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();

    var h = try Host.init(testing.allocator);
    defer h.deinit();
    h.io = threaded.io();

    try h.addPendingPreopen(".", "/sandbox");
    try testing.expectEqual(@as(usize, 1), h.pending_preopens.items.len);
    try testing.expectEqual(@as(usize, 0), h.preopens.len);

    try h.materializePendingPreopens();
    try testing.expectEqual(@as(usize, 0), h.pending_preopens.items.len);
    try testing.expectEqual(@as(usize, 1), h.preopens.len);
    try testing.expectEqualStrings("/sandbox", h.preopens[0].guest_path);
    const slot = h.translateFd(3) orelse return error.MissingPreopen;
    try testing.expectEqual(FdKind.dir, slot.kind);
    // Idempotent once drained.
    try h.materializePendingPreopens();
    try testing.expectEqual(@as(usize, 1), h.preopens.len);
}

test "Host.materializePendingPreopens: pending without io errors" {
    var h = try Host.init(testing.allocator);
    defer h.deinit();
    try h.addPendingPreopen(".", "/sandbox");
    try testing.expectError(error.NoHostIo, h.materializePendingPreopens());
}

test "Host.materializePendingPreopens: nonexistent path errors; failed entry stays pending" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try Host.init(testing.allocator);
    defer h.deinit();
    h.io = threaded.io();
    try h.addPendingPreopen("definitely/not/a/real/dir-zwasm", "/x");
    try testing.expectError(error.FileNotFound, h.materializePendingPreopens());
    try testing.expectEqual(@as(usize, 1), h.pending_preopens.items.len);
    try testing.expectEqual(@as(usize, 0), h.preopens.len);
}

test "Host.deinit: leak-clean with un-materialized pending preopens" {
    var h = try Host.init(testing.allocator);
    try h.addPendingPreopen("/tmp", "/t");
    try h.addPendingPreopen("/var", "/v");
    h.deinit();
}

test "NetworkIo.check: io first, then the form, then the host's check" {
    const net = std.Io.net;
    var policy: TestPolicy = .{};
    var host: Host = .{ .alloc = testing.allocator, .allow_network = true, .network_check = policy.check() };
    const nio = try host.network();
    const lo80 = try net.IpAddress.parse("127.0.0.1", 80);
    try testing.expectError(error.NoHostIo, nio.check(.tcp_connect, lo80));
    try policy.expectCalls(&.{});

    host.io = testing.io;
    try testing.expectError(error.InvalidArgument, nio.check(.tcp_connect, try net.IpAddress.parse("::ffff:127.0.0.1", 80)));
    try policy.expectCalls(&.{});
    try testing.expect((try nio.check(.tcp_connect, lo80)).address.eql(&lo80));
    policy.refuse = &.{.{ .use = .tcp_connect, .port = 80 }};
    try testing.expectError(error.AccessDenied, nio.check(.tcp_connect, lo80));
    try policy.expectCalls(&.{ .{ .use = .tcp_connect, .text = "127.0.0.1", .port = 80 }, .{ .use = .tcp_connect, .text = "127.0.0.1", .port = 80 } });

    host.network_check = null;
    try testing.expect((try nio.check(.tcp_connect, lo80)).address.eql(&lo80));
}

test "NetworkIo.checkName: io first, then the host's check" {
    var policy: TestPolicy = .{ .refuse = &.{.{ .use = .name_lookup }} };
    var host: Host = .{ .alloc = testing.allocator, .allow_network = true, .network_check = policy.check() };
    const nio = try host.network();
    const name = try std.Io.net.HostName.init("example.com");
    try testing.expectError(error.NoHostIo, nio.checkName(name));
    try policy.expectCalls(&.{});

    host.io = testing.io;
    try testing.expectError(error.AccessDenied, nio.checkName(name));
    policy.refuse = &.{};
    try nio.checkName(name);
    try policy.expectCalls(&.{ .{ .use = .name_lookup, .text = "example.com" }, .{ .use = .name_lookup, .text = "example.com" } });
}

test "NetworkIo.checkName asks without one trailing dot" {
    var policy: TestPolicy = .{};
    var host: Host = .{ .alloc = testing.allocator, .allow_network = true, .io = testing.io, .network_check = policy.check() };
    const nio = try host.network();
    try nio.checkName(try std.Io.net.HostName.init("example.com."));
    try nio.checkName(try std.Io.net.HostName.init("example.com"));
    try policy.expectCalls(&.{ .{ .use = .name_lookup, .text = "example.com" }, .{ .use = .name_lookup, .text = "example.com" } });
}

test "NetworkIo.checkHttp: io first, then the form, then the host's check, with the name as checkName hands it over (#712)" {
    const net = std.Io.net;
    var policy: TestPolicy = .{};
    var host: Host = .{ .alloc = testing.allocator, .allow_network = true, .network_check = policy.check() };
    const nio = try host.network();
    const lo80 = try net.IpAddress.parse("127.0.0.1", 80);
    const dotted = try net.HostName.init("example.com.");
    try testing.expectError(error.NoHostIo, nio.checkHttp(lo80, dotted));
    try policy.expectCalls(&.{});

    host.io = testing.io;
    try testing.expectError(error.InvalidArgument, nio.checkHttp(try net.IpAddress.parse("0.0.0.0", 80), dotted));
    try policy.expectCalls(&.{});
    try testing.expect((try nio.checkHttp(lo80, dotted)).address.eql(&lo80));
    policy.refuse = &.{.{ .use = .http_connect, .port = 80, .address = null }};
    try testing.expectError(error.AccessDenied, nio.checkHttp(lo80, try net.HostName.init("example.com")));
    try nio.checkName(dotted);
    try policy.expectCalls(&.{
        .{ .use = .http_connect, .text = "127.0.0.1", .port = 80, .name = "example.com" },
        .{ .use = .http_connect, .text = "127.0.0.1", .port = 80, .name = "example.com" },
        .{ .use = .name_lookup, .text = "example.com" },
    });
}

test "allowsPeer: with no check every peer, in any form; with one, refused forms without asking" {
    const net = std.Io.net;
    var host: Host = .{ .alloc = testing.allocator };
    const forms = [_]net.IpAddress{ try net.IpAddress.parse("::ffff:1.2.3.4", 5), try net.IpAddress.parse("::2", 5), try net.IpAddress.parse("0.0.0.0", 68) };
    for (forms) |a| try testing.expect(allowsPeer(&host, .tcp_accept, a));

    var policy: TestPolicy = .{ .refuse = &.{.{ .use = .tcp_accept, .port = 7 }} };
    host.network_check = policy.check();
    for (forms) |a| try testing.expect(!allowsPeer(&host, .tcp_accept, a));
    try policy.expectCalls(&.{});
    try testing.expect(!allowsPeer(&host, .tcp_accept, try net.IpAddress.parse("127.0.0.1", 7)));
    try testing.expect(allowsPeer(&host, .tcp_accept, try net.IpAddress.parse("127.0.0.1", 8)));
    try policy.expectCalls(&.{ .{ .use = .tcp_accept, .text = "127.0.0.1", .port = 7 }, .{ .use = .tcp_accept, .text = "127.0.0.1", .port = 8 } });
}
