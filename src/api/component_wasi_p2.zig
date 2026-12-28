// FILE-SIZE-EXEMPT: (cap=2560) the WASI-P2 trampoline surface + classifier + component orchestration (ADR-0207 (b), M4-measured 2026-08-12); the P2 fs/sockets sub-split had no positive ADR-0099 condition (spec-closed clusters but shallow <300-LOC net gains), so honest-exempt over metric-split. 2026-11-10 +45 for the drop path's `sent` resolution and response trailers, and the drop-unsent test (#703, #704). 2026-12-01 +35 for the test that a granted host without `io` fails start-connect / start-bind to the embedder (#652). 2026-12-02 +95 for the test that what was opened under the network grant keeps working once it is revoked (#652). 2026-12-05 +142 for the tests that start-bind and start-connect refuse each address form `wasi:sockets` calls invalid, after a missing `io`. 2026-12-05 +175 for the tests that a network check refuses start-bind, start-listen and start-connect, and the peers accept drops (#712).
//! WASI **Preview 2** trampolines + classifier + component orchestration —
//! ADR-0207 (b). The substrate (`WasiP2Ctx`, engines, straddle helpers)
//! lives in `component_wasi_ctx.zig`; the 0.3 layer in
//! `component_wasi_p3_host.zig` and `component_wasi_p3_http.zig`. This file
//! is also the compat surface: external importers keep resolving every
//! historical pub symbol here.

const std = @import("std");

const decode = @import("../feature/component/decode.zig");
const ctypes = @import("../feature/component/types.zig");
const canon = @import("../feature/component/canon.zig");
const wit_type = @import("../feature/component/wit_type.zig");
const cvalidate = @import("../feature/component/validate.zig");
const wasi_host = @import("../wasi/host.zig");
const wasi_fd = @import("../wasi/fd.zig");
const wasi_path = @import("../wasi/path.zig");
const wasi_proc = @import("../wasi/proc.zig");
const wasi_clocks = @import("../wasi/clocks.zig");
const wasi_p1 = @import("../wasi/preview1.zig");
const p2sock = @import("../wasi/p2_sockets.zig");
const p3http = @import("../wasi/p3_http.zig");
const adapter = @import("../wasi/adapter.zig");
const resource_table = @import("../feature/component/resource_table.zig");
const async_mod = @import("../feature/component/async.zig");
const Caller = @import("../zwasm/caller.zig").Caller;

const Allocator = std.mem.Allocator;
const Engine = @import("../zwasm/engine.zig").Engine;
const Module = @import("../zwasm/module.zig").Module;
const Instance = @import("../zwasm/instance.zig").Instance;
const linker_mod = @import("../zwasm/linker.zig");
const Linker = linker_mod.Linker;
const defineMapped = linker_mod.defineFuncCtxMapped;
const defineRawMapped = linker_mod.defineFuncRawMapped;
const Value = @import("../zwasm.zig").Value;
const zir_mod = @import("../ir/zir.zig");
const build_options = @import("build_options");

const ctx_mod = @import("component_wasi_ctx.zig");
const lower_realloc = @import("component_lower_realloc.zig");
const p3h = @import("component_wasi_p3_host.zig");
const p2http = @import("component_wasi_p2_http.zig");
const http3_host = @import("component_wasi_p3_http.zig");

// Substrate re-exports (compat surface, ADR-0207 I1) + local aliases so the
// moved trampoline bodies read unchanged.
pub const WasiP2Ctx = ctx_mod.WasiP2Ctx;
pub const WasiP2Error = ctx_mod.WasiP2Error;
pub const PendingRead = ctx_mod.PendingRead;
pub const PendingWrite = ctx_mod.PendingWrite;
pub const ParkedSockRead = ctx_mod.ParkedSockRead;
pub const TcpTxRole = ctx_mod.TcpTxRole;
pub const ParkedUdpReceive = ctx_mod.ParkedUdpReceive;
pub const HostBodyBytes = ctx_mod.HostBodyBytes;
pub const PendingClientSend = ctx_mod.PendingClientSend;
pub const AsyncBuiltinCtx = ctx_mod.AsyncBuiltinCtx;
pub const ResourceBuiltinCtx = ctx_mod.ResourceBuiltinCtx;
pub const GuestDtor = ctx_mod.GuestDtor;
pub const ContextBuiltinCtx = ctx_mod.ContextBuiltinCtx;
const Memory = ctx_mod.Memory;
const FilestatResult = ctx_mod.FilestatResult;
const ctxMemory = ctx_mod.ctxMemory;
const ctxIo = ctx_mod.ctxIo;
const ctxNetwork = ctx_mod.ctxNetwork;
const ctxTcpSocket = ctx_mod.ctxTcpSocket;
const ctxUdpSocket = ctx_mod.ctxUdpSocket;
const descriptorFilestat = ctx_mod.descriptorFilestat;
const pathFilestat = ctx_mod.pathFilestat;
const decodeIpSocketAddress = ctx_mod.decodeIpSocketAddress;
const writeIpSocketAddressResult = ctx_mod.writeIpSocketAddressResult;
const mapGuestFault = ctx_mod.mapGuestFault;
const p2StdoutWriteViaStream = ctx_mod.p2StdoutWriteViaStream;
const p2StderrWriteViaStream = ctx_mod.p2StderrWriteViaStream;
const p2StdinReadViaStream = ctx_mod.p2StdinReadViaStream;
const p2WaitUntilSync = ctx_mod.p2WaitUntilSync;
const p2WaitForSync = ctx_mod.p2WaitForSync;
const p2GuestResourceNew = ctx_mod.p2GuestResourceNew;
const p2GuestResourceRep = ctx_mod.p2GuestResourceRep;
const p2GuestResourceDrop = ctx_mod.p2GuestResourceDrop;
const p2TaskReturn = ctx_mod.p2TaskReturn;
const p2TaskReturnRaw = ctx_mod.p2TaskReturnRaw;
const p2WaitableSetNew = ctx_mod.p2WaitableSetNew;
const p2WaitableJoin = ctx_mod.p2WaitableJoin;
const p2WaitableSetPoll = ctx_mod.p2WaitableSetPoll;
const p2WaitableSetDrop = ctx_mod.p2WaitableSetDrop;
const p2TaskCancel = ctx_mod.p2TaskCancel;
const p2SubtaskCancel = ctx_mod.p2SubtaskCancel;
const p2SubtaskDrop = ctx_mod.p2SubtaskDrop;
const p2ThreadYield = ctx_mod.p2ThreadYield;
const p2ContextGet32 = ctx_mod.p2ContextGet32;
const p2ContextSet32 = ctx_mod.p2ContextSet32;
const p2ContextGet64 = ctx_mod.p2ContextGet64;
const p2ContextSet64 = ctx_mod.p2ContextSet64;
const p2StreamNew = ctx_mod.p2StreamNew;
const p2FutureNew = ctx_mod.p2FutureNew;
const p2FutureCopy = ctx_mod.p2FutureCopy;
const p2StreamFutureCopy = ctx_mod.p2StreamFutureCopy;
const p2StreamFutureCancel = ctx_mod.p2StreamFutureCancel;
const p2StreamFutureDrop = ctx_mod.p2StreamFutureDrop;

// P3-side pubs (consumed by component_wasi_p3.zig; re-export per ADR-0207 I1).
pub const http3DropTransferredEnd = http3_host.http3DropTransferredEnd;
pub const pollPendingClientSends = http3_host.pollPendingClientSends;
pub const http3RegisterCaptureSink = http3_host.http3RegisterCaptureSink;
pub const http3ResolveSent = http3_host.http3ResolveSent;

pub fn p2GetStdout(caller: *Caller) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    return ctx.resources.new(WasiP2Ctx.OUTPUT_STREAM_RT, 1);
}

/// `wasi:cli/stderr` `get-stderr` → mint an output-stream handle bound to fd 2.
/// The write/drop trampolines are shared (they resolve the fd from the handle).
fn p2GetStderr(caller: *Caller) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    return ctx.resources.new(WasiP2Ctx.OUTPUT_STREAM_RT, 2);
}

/// `wasi:cli/exit` `exit(status: result)` → P1 `proc_exit`. The bare `result`
/// status lowers to a single i32 discriminant (0=ok, 1=err); map it straight to
/// the exit code. `exit` is `noreturn`: after recording the code we return
/// `ProcExit` to unwind the guest invoke, and `runWasiP2Main` treats a set
/// `host.exit_code` as a clean termination (not a failure).
fn p2Exit(caller: *Caller, status: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    _ = wasi_proc.procExit(ctx.host, status);
    return WasiP2Error.ProcExit;
}

/// `wasi:cli/exit@0.3.0` `exit-with-code(status-code: u8)` — the arbitrary-code
/// sibling of `exit` (official 0.3.0 addition). The u8 lowers to an i32; pass
/// it through as the recorded exit code and unwind like `exit`.
fn p2ExitWithCode(caller: *Caller, code: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    _ = wasi_proc.procExit(ctx.host, code & 0xff);
    return WasiP2Error.ProcExit;
}

/// `wasi:clocks/monotonic-clock` `now()` → instant(u64). Returns the host
/// monotonic clock (P1 clock id 1) directly as the lowered `i64` — no guest
/// memory / return area. `now()` is infallible in WIT and the component-run
/// path always has `host.io`, so a clock-read failure is a host-setup bug.
fn p2MonotonicNow(caller: *Caller) WasiP2Error!i64 {
    return @bitCast(try monotonicNs(caller.data(WasiP2Ctx)));
}

fn monotonicNs(ctx: *WasiP2Ctx) WasiP2Error!u64 {
    return wasi_clocks.clockTimeNs(ctx.host, 1) catch
        return WasiP2Error.NoHostIo; // precondition: the component-run path plants host.io
}

/// `wasi:clocks/wall-clock` `now()` → datetime{seconds: u64, nanoseconds: u32}.
/// Splits the host realtime clock (P1 clock id 0) into seconds + sub-second ns
/// and writes the 12-byte record to the return area at `retptr` (seconds @ 0,
/// nanoseconds @ 8). Reuses clockTimeNs; no realloc (the guest supplies retptr).
fn p2WallNow(caller: *Caller, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const ns = wasi_clocks.clockTimeNs(ctx.host, 0) catch
        return WasiP2Error.NoHostIo; // precondition: the component-run path plants host.io
    try mem.write(retptr, @as(u64, ns / std.time.ns_per_s));
    try mem.write(retptr + 8, @as(u32, @intCast(ns % std.time.ns_per_s)));
}

/// `wasi:clocks/system-clock` `now()` → instant{seconds: s64, nanoseconds: u32}
/// (official WASI 0.3.0 — the renamed 0.2 `wall-clock`, reading the same host
/// realtime clock; the record's seconds field became SIGNED). Writes the
/// 12-byte record to the return area at `retptr` (seconds @ 0, ns @ 8).
fn p2SystemNow(caller: *Caller, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const ns = wasi_clocks.clockTimeNsSigned(ctx.host, 0) catch
        return WasiP2Error.NoHostIo; // precondition: the component-run path plants host.io
    const inst = instantFromNs(ns);
    try mem.write(retptr, inst.seconds);
    try mem.write(retptr + 8, inst.nanoseconds);
}

/// Split signed epoch-nanoseconds into the WIT `instant` encoding: FLOORED
/// seconds + a non-negative sub-second remainder (the spec's example — 1 ns
/// before the epoch — is `{-1 seconds, 999_999_999 nanoseconds}`). Seconds
/// beyond the i64 domain clamp (mirrors `clockTimeNs`'s u64 clamp).
fn instantFromNs(ns: i96) struct { seconds: i64, nanoseconds: u32 } {
    const secs = @divFloor(ns, std.time.ns_per_s);
    const min_s: i96 = std.math.minInt(i64);
    const max_s: i96 = std.math.maxInt(i64);
    return .{
        .seconds = @intCast(std.math.clamp(secs, min_s, max_s)),
        .nanoseconds = @intCast(@mod(ns, std.time.ns_per_s)),
    };
}

test "instantFromNs: floored split incl. the WIT pre-epoch example" {
    // The system-clock.wit example: 1 ns before the epoch.
    try std.testing.expectEqual(@as(i64, -1), instantFromNs(-1).seconds);
    try std.testing.expectEqual(@as(u32, 999_999_999), instantFromNs(-1).nanoseconds);
    // Positive path + exact-second boundaries.
    try std.testing.expectEqual(@as(i64, 1), instantFromNs(1_500_000_000).seconds);
    try std.testing.expectEqual(@as(u32, 500_000_000), instantFromNs(1_500_000_000).nanoseconds);
    try std.testing.expectEqual(@as(i64, -2), instantFromNs(-2_000_000_000).seconds);
    try std.testing.expectEqual(@as(u32, 0), instantFromNs(-2_000_000_000).nanoseconds);
}

/// `wasi:clocks/{system,monotonic}-clock` `get-resolution()` → duration(u64)
/// (official WASI 0.3.0): the host clock granularity in ns, returned directly
/// as the lowered `i64`. WIT declares it infallible, so a host that cannot
/// report a resolution surfaces a loud error (never a fabricated value).
fn clockGetResolution(caller: *Caller, clock_id: u32) WasiP2Error!i64 {
    const ctx = caller.data(WasiP2Ctx);
    const ns = wasi_clocks.clockResNs(ctx.host, clock_id) catch |err| switch (err) {
        error.Inval => unreachable, // clock id is hardcoded 0/1 at the call sites
        error.NoSys, error.NotSup, error.Io => return WasiP2Error.NoHostIo,
    };
    return @bitCast(ns);
}

fn p2SystemGetResolution(caller: *Caller) WasiP2Error!i64 {
    return clockGetResolution(caller, 0);
}

fn p2MonotonicGetResolution(caller: *Caller) WasiP2Error!i64 {
    return clockGetResolution(caller, 1);
}

/// `wasi:clocks/wall-clock` `resolution()` (WASI 0.2) -> datetime{seconds:
/// u64, nanoseconds: u32}: the realtime clock's granularity, written to the
/// return area at `retptr` in the same layout as `p2WallNow`.
fn p2WallResolution(caller: *Caller, retptr: u32) WasiP2Error!void {
    const mem = try ctxMemory(caller);
    const ns: u64 = @bitCast(try clockGetResolution(caller, 0));
    try mem.write(retptr, @as(u64, ns / std.time.ns_per_s));
    try mem.write(retptr + 8, @as(u32, @intCast(ns % std.time.ns_per_s)));
}

/// `wasi:cli/stdin` `get-stdin` → mint an input-stream handle bound to fd 0.
fn p2GetStdin(caller: *Caller) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    return ctx.resources.new(WasiP2Ctx.INPUT_STREAM_RT, 0);
}

/// `wasi:io/streams` `[method]input-stream.read(self, len) -> result<list<u8>,
/// stream-error>` (self, len, retptr): read up to `len` bytes from the fd bound
/// to `self` (stdin) into a cabi_realloc'd buffer. Writes the `result` at
/// `retptr`: disc@0 (0=ok / 1=err), and on ok (data_ptr@4, len@8); on EOF the
/// stream is closed → err(stream-error::closed) (err disc@0=1, variant case@4=1).
fn p2InStreamRead(caller: *Caller, self_handle: u32, len: u64, retptr: u32) WasiP2Error!void {
    return inStreamReadImpl(caller, self_handle, len, retptr, false);
}

fn p2InStreamBlockingRead(caller: *Caller, self_handle: u32, len: u64, retptr: u32) WasiP2Error!void {
    return inStreamReadImpl(caller, self_handle, len, retptr, true);
}

fn inStreamReadImpl(caller: *Caller, self_handle: u32, len: u64, retptr: u32, blocking: bool) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const h = try ctx.resources.peek(self_handle);
    if (h.rt == WasiP2Ctx.SOCK_INPUT_STREAM_RT) return sockStreamRead(ctx, mem, h.rep, len, retptr, blocking);
    if (h.rt == WasiP2Ctx.FILE_INPUT_STREAM_RT) return fileStreamRead(ctx, mem, h.rep, len, retptr);
    if (h.rt == WasiP2Ctx.HTTP_BODY_IN_RT) return p2http.bodyInRead(ctx, mem, h.rep, len, retptr);
    if (h.rt != WasiP2Ctx.INPUT_STREAM_RT) return resource_table.Error.TypeMismatch;
    const n: u32 = @intCast(@min(len, std.math.maxInt(u32)));
    // `read` may not wait: nothing queued on an inherited stdin is ok([]).
    // `blocking-read` waits for the first byte or the close.
    const ready = blocking or wasi_fd.stdinReady(ctx.host);
    const data_ptr: u32 = if (n == 0 or !ready) 0 else try ctx.reallocGuest(n, 1);
    const got: u32 = if (n == 0 or !ready) 0 else @intCast(try ctx_mod.readStdinP2(ctx.host, try mem.sliceAt(data_ptr, n)));
    if (got == 0 and n != 0 and ready) {
        try mem.write(retptr, @as(u8, 1)); // err disc
        try mem.write(retptr + 4, @as(u8, 1)); // stream-error::closed (variant case 1)
    } else {
        try mem.write(retptr, @as(u8, 0)); // ok disc
        try mem.write(retptr + 4, data_ptr); // list data ptr
        try mem.write(retptr + 8, got); // list length
    }
}

/// Socket-backed `input-stream.read` / `blocking-read` (ADR-0180): the
/// non-blocking read returns the EMPTY list when poll(2) reports no data
/// (the spec's would-block signal); the blocking variant waits on readiness
/// first. A 0-byte recv after readiness = peer EOF -> stream-error::closed.
fn sockStreamRead(ctx: *WasiP2Ctx, mem: Memory, rep: u32, len: u64, retptr: u32, blocking: bool) WasiP2Error!void {
    const sock = try ctxTcpSocket(ctx, rep);
    const io = try ctxIo(ctx);
    const n: u32 = @intCast(@min(len, std.math.maxInt(u32)));
    const readable = sock.ready(p2sock.POLL_IN) catch false;
    if (!readable) {
        if (!blocking) { // would-block -> ok(empty list)
            try mem.write(retptr, @as(u8, 0));
            try mem.write(retptr + 4, @as(u32, 0));
            try mem.write(retptr + 8, @as(u32, 0));
            return;
        }
        var waited: u32 = 0;
        while (!(sock.ready(p2sock.POLL_IN) catch true) and waited < 30_000) : (waited += 2) {
            io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake) catch break;
        }
    }
    const data_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuest(n, 1);
    const dest = try mem.sliceAt(data_ptr, n);
    const got = sock.recv(io, dest) catch {
        try mem.write(retptr, @as(u8, 1)); // stream-error::closed (typed arm)
        try mem.write(retptr + 4, @as(u8, 1));
        return;
    };
    if (got == 0 and n != 0) { // EOF
        try mem.write(retptr, @as(u8, 1));
        try mem.write(retptr + 4, @as(u8, 1)); // closed
        return;
    }
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, data_ptr);
    try mem.write(retptr + 8, @as(u32, @intCast(got)));
}

/// File-backed `input-stream.read` / `blocking-read` (a file never waits):
/// pread at the stream's position and advance it. EOF and a P1 error both
/// answer stream-error::closed — last-operation-failed needs an error
/// resource, as on the socket path.
fn fileStreamRead(ctx: *WasiP2Ctx, mem: Memory, rep: u32, len: u64, retptr: u32) WasiP2Error!void {
    const n: u32 = @intCast(@min(len, std.math.maxInt(u32)));
    const data_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuest(n, 1);
    const stream = try ctxFileStream(ctx, rep);
    var got: usize = 0;
    const errno = wasi_fd.preadSlice(ctx.host, stream.fd, try mem.sliceAt(data_ptr, n), stream.pos, &got);
    if (errno != .success or (got == 0 and n != 0)) {
        try mem.write(retptr, @as(u8, 1));
        try mem.write(retptr + 4, @as(u8, 1)); // closed
        return;
    }
    stream.pos += got;
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, data_ptr);
    try mem.write(retptr + 8, @as(u32, @intCast(got)));
}

fn ctxFileStream(ctx: *WasiP2Ctx, rep: u32) WasiP2Error!*WasiP2Ctx.FileStream {
    if (rep >= ctx.file_streams.items.len or ctx.file_streams.items[rep].dropped) return WasiP2Error.InvalidHandle;
    return &ctx.file_streams.items[rep];
}

/// `wasi:random/random` `get-random-bytes(len: u64) -> list<u8>`. Allocates
/// `len` bytes via the guest `cabi_realloc` (nested invoke), fills them with
/// secure random, and writes `(data_ptr, len)` to the return area at `retptr`.
/// Mirrors the D2 list-return pattern (p2GetDirectories).
fn p2RandomGetBytes(caller: *Caller, len: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const n: u32 = @intCast(@min(len, std.math.maxInt(u32)));
    const data_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuest(n, 1);
    if (n != 0) {
        const dest = try mem.sliceAt(data_ptr, n);
        if (wasi_clocks.randomFill(ctx.host, dest) != .success)
            return WasiP2Error.NoHostIo; // precondition: the component-run path plants host.io
    }
    try mem.write(retptr, data_ptr); // list data ptr
    try mem.write(retptr + 4, n); // list length
}

/// `wasi:io/streams` `[method]output-stream.blocking-write-and-flush`
/// (self, ptr, len, retptr): write the flat `list<u8>` at `(ptr, len)` to the
/// fd bound to `self`, then store the `result<_, stream-error>` ok-discriminant
/// (0) at `retptr`.
pub fn p2OutStreamWrite(caller: *Caller, self_handle: u32, ptr: u32, len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const bytes = try mem.sliceAt(ptr, len);
    const h = try ctx.resources.peek(self_handle);
    if (h.rt == WasiP2Ctx.SOCK_OUTPUT_STREAM_RT) {
        // Socket-backed stream (ADR-0180): send on the connected socket; any
        // send failure surfaces as stream-error::closed (case 1, payload-free
        // — the lossy-but-typed arm; last-operation-failed needs an error
        // resource, Phase-2 scope).
        const sock = try ctxTcpSocket(ctx, h.rep);
        _ = sock.send(try ctxIo(ctx), bytes) catch {
            try mem.write(retptr, @as(u8, 1));
            try mem.write(retptr + 4, @as(u8, 1)); // stream-error::closed
            return;
        };
        try mem.write(retptr, @as(u8, 0));
        return;
    }
    if (h.rt == WasiP2Ctx.FILE_OUTPUT_STREAM_RT) {
        // pwrite at the stream's position; a failure is closed, as above.
        const stream = try ctxFileStream(ctx, h.rep);
        const errno = if (stream.append)
            wasi_fd.appendSlice(ctx.host, stream.fd, bytes)
        else
            wasi_fd.pwriteSlice(ctx.host, stream.fd, bytes, stream.pos);
        if (errno != .success) {
            try mem.write(retptr, @as(u8, 1));
            try mem.write(retptr + 4, @as(u8, 1)); // stream-error::closed
            return;
        }
        stream.pos += bytes.len;
        try mem.write(retptr, @as(u8, 0));
        return;
    }
    if (h.rt == WasiP2Ctx.HTTP_BODY_OUT_RT) return p2http.bodyOutWrite(ctx, mem, h.rep, bytes, retptr);
    if (h.rt != WasiP2Ctx.OUTPUT_STREAM_RT) return resource_table.Error.TypeMismatch;
    const fd: wasi_p1.Fd = @intCast(h.rep);
    if (wasi_fd.writeSlice(ctx.host, fd, bytes) != .success) return WasiP2Error.WriteFailed;
    try mem.write(retptr, @as(u8, 0));
}

/// The live `TcpSocket` a SOCK_* handle rep (low 24 bits) points at.
pub fn p2OutStreamDrop(caller: *Caller, self_handle: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    _ = try ctx.resources.drop(WasiP2Ctx.OUTPUT_STREAM_RT, self_handle);
}

/// `wasi:filesystem/types` `[method]descriptor.write` (self, buf_ptr, buf_len,
/// offset, retptr): positionally write the flat `list<u8>` at `(buf_ptr,
/// buf_len)` to the fd bound to the `descriptor` handle, then store the
/// `result<filesize, error-code>` (disc 0 = ok, u64 filesize at +8) at `retptr`.
pub fn p2DescriptorWrite(caller: *Caller, self_handle: u32, buf_ptr: u32, buf_len: u32, offset: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    const bytes = try mem.sliceAt(buf_ptr, buf_len);
    const errno = wasi_fd.pwriteSlice(ctx.host, fd, bytes, offset);
    if (errno != .success) {
        try writeP1Err(mem, retptr, 8, errno); // result align 8
        return;
    }
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(retptr + 8, @as(u64, buf_len)); // filesize written
}

/// `wasi:filesystem/types` `[resource-drop]descriptor` (self): drop the handle
/// (closes the underlying fd via P1 `fd_close`).
pub fn p2DescriptorDrop(caller: *Caller, self_handle: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    _ = wasi_fd.fdClose(ctx.host, fd);
    _ = try ctx.resources.drop(WasiP2Ctx.DESCRIPTOR_RT, self_handle);
}

/// Generic classified `canon resource.drop`: drop a handle of ANY host-modeled
/// P2 resource (output-stream / descriptor — both rep = a P1 fd) and close the
/// underlying fd (a noop for stdio per P1 `fd_close`). The language-level drop
/// already named the type; the table's stored type is authoritative, so the
/// host need not resolve which interface's resource was dropped.
fn p2ResourceDrop(caller: *Caller, self_handle: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    // fd-backed resources (stdio/descriptor streams) close their fd; a pollable
    // carries no host fd and a directory-entry-stream or file stream borrows
    // its descriptor's fd (rep = a `dir_streams` / `file_streams` index), so
    // those close no fd.
    if (try ctx.resources.dropAny(self_handle)) |h| {
        switch (h.rt) {
            // Pollables / dir-entry-streams / networks /
            // socket streams / terminals carry no exclusively-owned host fd —
            // only the handle slot is released.
            WasiP2Ctx.POLLABLE_RT, WasiP2Ctx.DIR_STREAM_RT, WasiP2Ctx.NETWORK_RT, WasiP2Ctx.SOCK_POLLABLE_RT, WasiP2Ctx.SOCK_INPUT_STREAM_RT, WasiP2Ctx.SOCK_OUTPUT_STREAM_RT, WasiP2Ctx.TERMINAL_RT, WasiP2Ctx.STDIN_POLLABLE_RT => {},
            // A file stream's entry is free for the next mint.
            WasiP2Ctx.FILE_INPUT_STREAM_RT, WasiP2Ctx.FILE_OUTPUT_STREAM_RT => {
                if (h.rep < ctx.file_streams.items.len) ctx.file_streams.items[h.rep].dropped = true;
            },
            // A clock pollable's entry is free for the next mint.
            WasiP2Ctx.CLOCK_POLLABLE_RT => {
                if (h.rep < ctx.clock_deadlines.items.len) ctx.clock_deadlines.items[h.rep].dropped = true;
            },
            // The tcp-socket handle owns the OS socket.
            WasiP2Ctx.TCP_SOCKET_RT => {
                const sock = ctxTcpSocket(ctx, h.rep) catch return; // slot already gone
                if (sock.state != .closed) sock.deinit(try ctxIo(ctx));
            },
            // The udp-socket handle owns the OS socket (rep = udp_sockets
            // index, NOT a P1 fd — the else-branch fdClose would close an
            // unrelated host fd).
            WasiP2Ctx.UDP_SOCKET3_RT => {
                const sock = ctxUdpSocket(ctx, h.rep) catch return;
                if (sock.socket != null) sock.deinit(try ctxIo(ctx));
            },
            // The fields handle owns its (name, value) pair storage.
            WasiP2Ctx.HTTP_FIELDS_RT => {
                if (h.rep < ctx.http_fields.items.len)
                    ctx.http_fields.items[h.rep].deinit(ctx.alloc);
            },
            // Borrowed views / plain-value resources: handle slot only.
            WasiP2Ctx.HTTP_FIELDS_VIEW_RT, WasiP2Ctx.HTTP_REQOPTS_RT, WasiP2Ctx.HTTP_REQOPTS_VIEW_RT => {},
            // The response owns its headers fields storage + transferred
            // body ends (same writer-task unblock as the request).
            WasiP2Ctx.HTTP_RESPONSE_RT => {
                if (h.rep < ctx.http_responses.items.len) {
                    const resp = &ctx.http_responses.items[h.rep];
                    if (resp.headers_rep < ctx.http_fields.items.len)
                        ctx.http_fields.items[resp.headers_rep].deinit(ctx.alloc);
                    if (resp.trailers_rep) |t| ctx.http_fields.items[t].deinit(ctx.alloc);
                    resp.trailers_rep = null;
                    ctx.p3().drop_transferred_end(ctx, resp.trailers_future);
                    if (resp.contents_stream) |s| ctx.p3().drop_transferred_end(ctx, s);
                    // Untransmitted: its future resolves ok, as an unsent request's `sent`.
                    try ctx.p3().resolve_http_sent(ctx, resp.sent_readable, &resp.sent_writable, null);
                    p2http.releaseResponse(ctx, h.rep);
                }
            },
            // The request owns its uri strings, its headers fields storage,
            // and the TRANSFERRED body ends — dropping the trailers-future
            // readable unblocks the guest's writer task (else its
            // wit_future closure waits forever → AsyncDeadlock).
            WasiP2Ctx.HTTP_REQUEST_RT => {
                if (h.rep < ctx.http_requests.items.len) {
                    const req = &ctx.http_requests.items[h.rep];
                    if (req.headers_rep < ctx.http_fields.items.len)
                        ctx.http_fields.items[req.headers_rep].deinit(ctx.alloc);
                    ctx.p3().drop_transferred_end(ctx, req.trailers_future);
                    if (req.contents_stream) |s| ctx.p3().drop_transferred_end(ctx, s);
                    // Unsent: `sent` resolves ok, as wasmtime's does.
                    try ctx.p3().resolve_http_sent(ctx, req.sent_readable, &req.sent_writable, null);
                    p2http.releaseRequest(ctx, h.rep);
                    req.deinit(ctx.alloc);
                }
            },
            WasiP2Ctx.HTTP2_OUTGOING_BODY_RT, WasiP2Ctx.HTTP2_FUTURE_RESPONSE_RT, WasiP2Ctx.HTTP2_INCOMING_BODY_RT, WasiP2Ctx.HTTP2_FUTURE_TRAILERS_RT, WasiP2Ctx.HTTP_BODY_OUT_RT, WasiP2Ctx.HTTP_BODY_IN_RT => try p2http.dropResource(ctx, h.rt, h.rep),
            else => _ = wasi_fd.fdClose(ctx.host, @intCast(h.rep)),
        }
    }
}

test "D-444 II: p2ResourceDrop(HTTP_REQUEST_RT) — releases transferred ends + owned storage" {
    const Runtime = @import("../runtime/runtime.zig").Runtime;
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    p3h.installP3Hooks(&ctx); // the drop path below reaches P3 via the hooks
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    var caller: Caller = .{ .rt = &rt, .host_data = &ctx };

    // A request carrying transferred body ends + owned headers/uri storage,
    // exactly the state a guest hands over before dropping the resource.
    const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
    const strm = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
    try ctx.host_result_futures.put(ctx.alloc, fut.readable, null);
    try ctx.pending_reads.put(ctx.alloc, strm.readable, .{ .ptr = 0, .cap = 0 });
    var flds: p3http.HttpFields = .{};
    try flds.entries.append(ctx.alloc, .{
        .name = try ctx.alloc.dupe(u8, "x"),
        .value = try ctx.alloc.dupe(u8, "y"),
    });
    const fields_rep = try ctx.addHttpFields(flds);
    const req_rep = try ctx.addHttpRequest(.{
        .path_with_query = try ctx.alloc.dupe(u8, "/probe?q=1"),
        .headers_rep = fields_rep,
        .contents_stream = strm.readable,
        .trailers_future = fut.readable,
    });
    const h = try ctx.resources.new(WasiP2Ctx.HTTP_REQUEST_RT, req_rep);

    try p2ResourceDrop(&caller, h);

    // The trailers-future / contents-stream ends are gone from every side
    // table (the writer-task unblock invariant) and the handle slot is freed.
    try testing.expect(ctx.host_result_futures.get(fut.readable) == null);
    try testing.expect(ctx.pending_reads.get(strm.readable) == null);
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(fut.readable));
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(strm.readable));
    try testing.expectError(resource_table.Error.InvalidHandle, ctx.resources.rep(WasiP2Ctx.HTTP_REQUEST_RT, h));
    // Owned storage (headers pair + uri string) is freed — enforced by the
    // testing allocator's leak check at ctx.deinit.

    // A request with NO transferred ends (trailers_future = 0) drops benignly.
    const h2 = try ctx.resources.new(WasiP2Ctx.HTTP_REQUEST_RT, try ctx.addHttpRequest(.{ .headers_rep = 99 }));
    try p2ResourceDrop(&caller, h2);
}

test "a 0.3 request dropped unsent resolves its sent future ok, and an unread answer goes with its reader (#703)" {
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    p3h.installP3Hooks(&ctx);
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x05\x03\x01\x00\x01\x07\x0a\x01\x06memory\x02\x00");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    var abc: AsyncBuiltinCtx = .{ .ctx = &ctx, .type_index = 0 };
    var copy_caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &abc };
    const mem = try ctx.memory();

    var sent: [2]u32 = undefined;
    for (&sent) |*s| {
        const fut = try async_mod.newFuturePair(&ctx.streams, &ctx.shared, null);
        const req = try ctx.resources.new(WasiP2Ctx.HTTP_REQUEST_RT, try ctx.addHttpRequest(.{ .headers_rep = 99, .sent_readable = fut.readable, .sent_writable = fut.writable }));
        try p2ResourceDrop(&caller, req);
        s.* = fut.readable;
    }
    try mem.write(@as(u32, 64), @as(u8, 0xaa));
    try testing.expectEqual((async_mod.ReturnCode{ .completed = 0 }).encode(), try ctx_mod.p2FutureCopy(&copy_caller, sent[0], 64));
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 64));
    // [1] is never read: its answer leaves with the reader.
    try testing.expectEqual(@as(u32, 1), ctx.host_sent_futures.count());
    try ctx_mod.p2StreamFutureDrop(&copy_caller, sent[1]);
    try testing.expectEqual(@as(u32, 0), ctx.host_sent_futures.count());
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(sent[1]));
}

test "a 0.3 response dropped untransmitted resolves the future response.new returned ok, for a read parked before or issued after (#734)" {
    const testing = std.testing;
    const rig = try http3_host.Http3Rig.create();
    defer rig.destroy();
    const ctx = rig.ctx;
    p3h.installP3Hooks(ctx);
    const mem = try ctx.memory();
    const completed = (async_mod.ReturnCode{ .completed = 0 }).encode();

    const parked = try rig.newResponse(true);
    try mem.write(@as(u32, 64), @as(u8, 0xaa));
    try testing.expectEqual((async_mod.ReturnCode{ .blocked = {} }).encode(), try ctx_mod.p2FutureCopy(rig.copy_caller, parked.sent, 64));
    try p2ResourceDrop(rig.caller, parked.handle);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 64));
    try testing.expectEqual(completed, (try ctx.streams.get(parked.sent)).takePendingEvent().?.payload);

    const later = try rig.newResponse(false);
    const w = ctx.http_responses.items[later.rep].sent_writable;
    try p2ResourceDrop(rig.caller, later.handle);
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(w));
    try mem.write(@as(u32, 96), @as(u8, 0xaa));
    try testing.expectEqual(completed, try ctx_mod.p2FutureCopy(rig.copy_caller, later.sent, 96));
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 96));
    try testing.expectEqual(@as(u32, 0), ctx.host_sent_futures.count());
}

test "0.2 append-via-stream: two append streams on one file each write at the end the other left" {
    const Runtime = @import("../runtime/runtime.zig").Runtime;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "abc" });
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    const dirfd = try host.addPreopen(tmp.dir.handle, "/w");
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    rt.memory = try testing.allocator.alloc(u8, 64);
    const mem = rt.memory;
    var caller: Caller = .{ .rt = &rt, .host_data = &ctx };

    @memcpy(mem[0..7], "log.txt");
    try testing.expectEqual(wasi_p1.Errno.success, wasi_fd.pathOpen(&host, mem, dirfd, 0, 0, 7, 0, wasi_p1.RIGHTS_FD_WRITE | wasi_p1.RIGHTS_FD_SEEK, 0, 0, 8));
    const desc = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, std.mem.readInt(u32, mem[8..12], .little));
    try p2DescriptorAppendViaStream(&caller, desc, 16);
    try p2DescriptorAppendViaStream(&caller, desc, 24);
    const first = std.mem.readInt(u32, mem[20..24], .little);
    const second = std.mem.readInt(u32, mem[28..32], .little);

    @memcpy(mem[32..34], "XY");
    try p2OutStreamWrite(&caller, first, 32, 1, 40);
    try testing.expectEqual(@as(u8, 0), mem[40]);
    try p2OutStreamWrite(&caller, second, 33, 1, 40);
    try testing.expectEqual(@as(u8, 0), mem[40]);
    const got = try tmp.dir.readFileAlloc(io, "log.txt", testing.allocator, .limited(16));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("abcXY", got);
}

test "without the network grant, 0.2 create-tcp-socket and start-listen answer access-denied" {
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = testing.io;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x05\x03\x01\x00\x01\x07\x0a\x01\x06memory\x02\x00");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    const mem = try ctx.memory();
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };

    try p2CreateTcpSocket(&caller, 0, 0);
    try testing.expectEqual(@as(u8, 1), try mem.read(u8, 0));
    try testing.expectEqual(@backingInt(p2sock.ErrorCode.access_denied), try mem.read(u8, 4));
    host.allow_network = true;
    try p2CreateTcpSocket(&caller, 0, 0);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 0));

    // start-bind only records the address; the OS bind is start-listen's, so
    // a grant revoked in between still stops it.
    const tcp = try mem.read(u32, 4);
    const net = try p2InstanceNetwork(&caller);
    try p2TcpStartBind(&caller, tcp, net, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 16);
    try p2TcpFinishBind(&caller, tcp, 16);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
    host.allow_network = false;
    try p2TcpStartListen(&caller, tcp, 16);
    try testing.expectEqual(@as(u8, 1), try mem.read(u8, 16));
    try testing.expectEqual(@backingInt(p2sock.ErrorCode.access_denied), try mem.read(u8, 17));
}

test "after the network grant is revoked, what was opened while it held keeps working on 0.2, and socket drops on 0.2 and 0.3" {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    host.allow_network = true;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    // Two pages of memory and a `cabi_realloc` that answers 1024, for read's list.
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00" ++
        "\x01\x09\x01\x60\x04\x7f\x7f\x7f\x7f\x01\x7f" ++
        "\x03\x02\x01\x00" ++
        "\x05\x03\x01\x00\x02" ++
        "\x07\x19\x02\x06memory\x02\x00\x0ccabi_realloc\x00\x00" ++
        "\x0a\x07\x01\x05\x00\x41\x80\x08\x0b");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    ctx.realloc_instance = &inst;
    p3h.installP3Hooks(&ctx);
    const mem = try ctx.memory();
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    const sockOf = struct {
        fn f(c: *WasiP2Ctx, handle: u32) !*p2sock.TcpSocket {
            return ctxTcpSocket(c, try c.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, handle));
        }
    }.f;
    const waitReadable = struct {
        fn f(sock: *p2sock.TcpSocket, i: std.Io) !void {
            var attempts: u32 = 0;
            while (!(try sock.ready(p2sock.POLL_IN)) and attempts < 500) : (attempts += 1)
                try i.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
        }
    }.f;

    // Under the grant: a listener on 127.0.0.1, a client connected to it, and
    // a bound 0.3 UDP socket (0.2 UDP is a stub; the drop is shared).
    const net = try p2InstanceNetwork(&caller);
    try p2CreateTcpSocket(&caller, 0, 0);
    const listener = try mem.read(u32, 4);
    try p2TcpStartBind(&caller, listener, net, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 16);
    try p2TcpFinishBind(&caller, listener, 16);
    try p2TcpStartListen(&caller, listener, 16);
    try p2TcpFinishListen(&caller, listener, 16);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
    const port = (try (try sockOf(&ctx, listener)).localAddress()).getPort();
    try p2CreateTcpSocket(&caller, 0, 0);
    const client = try mem.read(u32, 4);
    try p2TcpStartConnect(&caller, client, net, 0, port, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 16);
    try p2TcpFinishConnect(&caller, client, 32);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 32));
    const client_out = try mem.read(u32, 40);
    const udp_idx: u32 = @intCast(ctx.udp_sockets.items.len);
    try ctx.udp_sockets.append(ctx.alloc, p2sock.UdpSocket.create(try host.network(), .ipv4));
    try ctx.udp_sockets.items[udp_idx].bind(try host.network(), .{ .ip4 = std.Io.net.Ip4Address.loopback(0) });
    const udp = try ctx.resources.new(WasiP2Ctx.UDP_SOCKET3_RT, udp_idx);

    host.allow_network = false;

    // accept
    try waitReadable(try sockOf(&ctx, listener), io);
    try p2TcpAccept(&caller, listener, 48);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 48));
    const accepted = try mem.read(u32, 52);
    const accepted_in = try mem.read(u32, 56);
    // output-stream.write (client) and input-stream.read (accepted)
    @memcpy(try mem.sliceAt(256, 4), "ping");
    try p2OutStreamWrite(&caller, client_out, 256, 4, 64);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 64));
    try waitReadable(try sockOf(&ctx, accepted), io);
    try p2InStreamRead(&caller, accepted_in, 16, 80);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 80));
    try testing.expectEqualStrings("ping", try mem.sliceAt(try mem.read(u32, 84), try mem.read(u32, 88)));
    // tcp.shutdown(send): the accepted side reads the close
    try p2TcpShutdown(&caller, client, 1, 96);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 96));
    try waitReadable(try sockOf(&ctx, accepted), io);
    try p2InStreamRead(&caller, accepted_in, 16, 80);
    try testing.expectEqualSlices(u8, &.{ 1, 1 }, &.{ try mem.read(u8, 80), try mem.read(u8, 84) }); // err(closed)
    // [resource-drop]tcp-socket and [resource-drop]udp-socket close the OS sockets
    const client_rep = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, client);
    try p2ResourceDrop(&caller, client);
    try testing.expectEqual(p2sock.TcpState.closed, ctx.tcp_sockets.items[client_rep].state);
    try p2ResourceDrop(&caller, udp);
    try testing.expect(ctx.udp_sockets.items[udp_idx].socket == null);
}

test "with the network grant and no Host.io, 0.2 start-connect and start-bind fail to the embedder, not the guest" {
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.allow_network = true;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x05\x03\x01\x00\x01\x07\x0a\x01\x06memory\x02\x00");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    const mem = try ctx.memory();
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };

    // create-tcp-socket reads no io, so it succeeds.
    try p2CreateTcpSocket(&caller, 0, 0);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 0));
    const tcp = try mem.read(u32, 4);
    const net = try p2InstanceNetwork(&caller);
    try mem.write(@as(u32, 16), @as(u8, 0xAA));
    try testing.expectError(error.NoHostIo, p2TcpStartConnect(&caller, tcp, net, 0, 9, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 16));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 16));
    try testing.expectError(error.NoHostIo, p2TcpStartBind(&caller, tcp, net, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 16));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 16));
    // An address `wasi:sockets` calls invalid does not hide the missing io.
    try testing.expectError(error.NoHostIo, p2TcpStartAt(.connect, &caller, tcp, net, try std.Io.net.IpAddress.parse("127.0.0.1", 0), 16));
    try testing.expectError(error.NoHostIo, p2TcpStartAt(.bind, &caller, tcp, net, try std.Io.net.IpAddress.parse("224.0.0.1", 0), 16));
    try testing.expectEqual(@as(u8, 0xAA), try mem.read(u8, 16));
    const sock = try ctxTcpSocket(&ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, tcp));
    try testing.expectEqual(p2sock.TcpState.unbound, sock.state);
}

/// `p2TcpStartBind` or `p2TcpStartConnect` with `addr` lowered to the flat
/// `ip-socket-address` (disc, p0..p10) that `decodeIpSocketAddress` reads.
fn p2TcpStartAt(comptime op: enum { bind, connect }, caller: *Caller, sock: u32, network: u32, addr: std.Io.net.IpAddress, retptr: u32) !void {
    var p: [11]u32 = @splat(0);
    const disc: u32 = switch (addr) {
        .ip4 => |a| blk: {
            p[0] = a.port;
            for (a.bytes, 1..) |b, i| p[i] = b;
            break :blk 0;
        },
        .ip6 => |a| blk: {
            p[0] = a.port;
            p[1] = a.flow;
            for (0..8) |i| p[2 + i] = @as(u32, a.bytes[2 * i]) << 8 | a.bytes[2 * i + 1];
            break :blk 1;
        },
    };
    const f = switch (op) {
        .bind => p2TcpStartBind,
        .connect => p2TcpStartConnect,
    };
    try f(caller, sock, network, disc, p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8], p[9], p[10], retptr);
}

/// One row of an address-form table: the form, its port, and whether the
/// result at `retptr` is `err(invalid-argument)`. Prints the form when not.
fn p2ExpectInvalidArgument(mem: Memory, retptr: u32, form: []const u8, port: u16) !bool {
    const disc = try mem.read(u8, retptr);
    const code = try mem.read(u8, retptr + 1);
    if (disc == 1 and code == @backingInt(p2sock.ErrorCode.invalid_argument)) return true;
    std.debug.print("{s} port {d}: result {d}, code {d}; want err(invalid-argument)\n", .{ form, port, disc, code });
    return false;
}

const AddrForm = struct { text: []const u8, port_zero: bool = false };

/// Runs `body` in the rig of the grant tests above, with the grant held and a
/// Threaded io.
fn withP2SockRig(body: fn (*Caller, *WasiP2Ctx, Memory, u32) anyerror!void) !void {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    host.allow_network = true;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile("\x00asm\x01\x00\x00\x00\x05\x03\x01\x00\x01\x07\x0a\x01\x06memory\x02\x00");
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    ctx.mem_instance = &inst;
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    try body(&caller, &ctx, try ctx.memory(), try p2InstanceNetwork(&caller));
}

test "0.2 start-bind answers invalid-argument for each address form wasi:sockets calls invalid" {
    try withP2SockRig(struct {
        fn body(caller: *Caller, _: *WasiP2Ctx, mem: Memory, net: u32) anyerror!void {
            var all_refused = true;
            for ([_][]const u8{ "::ffff:127.0.0.1", "::7f00:1", "224.0.0.1", "ff02::1", "255.255.255.255" }) |form| {
                const addr = try std.Io.net.IpAddress.parse(form, 0);
                try p2CreateTcpSocket(caller, if (addr == .ip4) 0 else 1, 0);
                try p2TcpStartAt(.bind, caller, try mem.read(u32, 4), net, addr, 16);
                if (!try p2ExpectInvalidArgument(mem, 16, form, 0)) all_refused = false;
            }
            try std.testing.expect(all_refused);
            for ([_][]const u8{ "127.0.0.1", "::1" }) |form| {
                const addr = try std.Io.net.IpAddress.parse(form, 0);
                try p2CreateTcpSocket(caller, if (addr == .ip4) 0 else 1, 0);
                try p2TcpStartAt(.bind, caller, try mem.read(u32, 4), net, addr, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            }
        }
    }.body);
}

test "0.2 start-connect answers invalid-argument for each address form wasi:sockets calls invalid, and none reaches a listener" {
    try withP2SockRig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, net: u32) anyerror!void {

            // A listener per family on loopback; the forms use the IPv4 one's port.
            var listener_reps: [2]u32 = undefined;
            var ports: [2]u16 = undefined;
            for ([_][]const u8{ "127.0.0.1", "::1" }, 0..) |form, i| {
                try p2CreateTcpSocket(caller, @intCast(i), 0);
                const h = try mem.read(u32, 4);
                try p2TcpStartAt(.bind, caller, h, net, try std.Io.net.IpAddress.parse(form, 0), 16);
                try p2TcpFinishBind(caller, h, 16);
                try p2TcpStartListen(caller, h, 16);
                try p2TcpFinishListen(caller, h, 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
                listener_reps[i] = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, h);
                ports[i] = (try (try ctxTcpSocket(ctx, listener_reps[i])).localAddress()).getPort();
            }

            var all_refused = true;
            for ([_]AddrForm{
                .{ .text = "::ffff:127.0.0.1" }, .{ .text = "::7f00:1" },                     .{ .text = "224.0.0.1" },
                .{ .text = "ff02::1" },          .{ .text = "255.255.255.255" },              .{ .text = "0.0.0.0" },
                .{ .text = "::" },               .{ .text = "127.0.0.1", .port_zero = true },
            }) |row| {
                const port: u16 = if (row.port_zero) 0 else ports[0];
                const addr = try std.Io.net.IpAddress.parse(row.text, port);
                try p2CreateTcpSocket(caller, if (addr == .ip4) 0 else 1, 0);
                try p2TcpStartAt(.connect, caller, try mem.read(u32, 4), net, addr, 16);
                if (!try p2ExpectInvalidArgument(mem, 16, row.text, port)) all_refused = false;
            }
            try std.testing.expect(all_refused);
            // A connect completes before start-connect returns, so one that got
            // through would be queued for accept now.
            try std.testing.expect(!try (try ctxTcpSocket(ctx, listener_reps[0])).ready(p2sock.POLL_IN));

            for ([_][]const u8{ "127.0.0.1", "::1" }, 0..) |form, i| {
                try p2CreateTcpSocket(caller, @intCast(i), 0);
                const h = try mem.read(u32, 4);
                try p2TcpStartAt(.connect, caller, h, net, try std.Io.net.IpAddress.parse(form, ports[i]), 16);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
                try p2TcpFinishConnect(caller, h, 32);
                try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 32));
            }
        }
    }.body);
}

test "0.2 descriptor.write / write-via-stream: an offset past the i64 range is invalid / closed" {
    const Runtime = @import("../runtime/runtime.zig").Runtime;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    const dirfd = try host.addPreopen(tmp.dir.handle, "/w");
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    rt.memory = try testing.allocator.alloc(u8, 64);
    const mem = rt.memory;
    var caller: Caller = .{ .rt = &rt, .host_data = &ctx };

    @memcpy(mem[0..5], "f.txt");
    try testing.expectEqual(wasi_p1.Errno.success, wasi_fd.pathOpen(&host, mem, dirfd, 0, 0, 5, wasi_p1.OFLAGS_CREAT, wasi_p1.RIGHTS_FD_WRITE | wasi_p1.RIGHTS_FD_SEEK, 0, 0, 8));
    const desc = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, std.mem.readInt(u32, mem[8..12], .little));

    try p2DescriptorWrite(&caller, desc, 0, 1, std.math.maxInt(u64), 16);
    try testing.expectEqual(@as(u8, 1), mem[16]);
    try testing.expectEqual(@backingInt(adapter.P2ErrorCode.invalid), mem[24]);
    try p2DescriptorWriteViaStream(&caller, desc, std.math.maxInt(u64), 32);
    try p2OutStreamWrite(&caller, std.mem.readInt(u32, mem[36..40], .little), 0, 1, 40);
    try testing.expectEqual(@as(u8, 1), mem[40]); // err
    try testing.expectEqual(@as(u8, 1), mem[44]); // stream-error::closed
}

test "0.2 via-stream: a dropped file stream's entry serves the next mint" {
    const Runtime = @import("../runtime/runtime.zig").Runtime;
    const testing = std.testing;
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    rt.memory = try testing.allocator.alloc(u8, 16);
    var caller: Caller = .{ .rt = &rt, .host_data = &ctx };
    const desc = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, 3);

    try p2DescriptorReadViaStream(&caller, desc, 0, 0);
    const first = std.mem.readInt(u32, rt.memory[4..8], .little);
    try p2ResourceDrop(&caller, first);
    try testing.expectError(WasiP2Error.InvalidHandle, ctxFileStream(&ctx, 0));
    try p2DescriptorWriteViaStream(&caller, desc, 0, 0);
    try testing.expectEqual(@as(usize, 1), ctx.file_streams.items.len);
    _ = try ctxFileStream(&ctx, 0);
}

test "0.2 subscribe-duration: the pollable is not ready before its deadline, and block waits for it (#621)" {
    const Runtime = @import("../runtime/runtime.zig").Runtime;
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    var caller: Caller = .{ .rt = &rt, .host_data = &ctx };

    const start = try monotonicNs(&ctx);
    const p = try p2SubscribeDuration(&caller, 20 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 0), try p2PollableReady(&caller, p));
    try p2PollableBlock(&caller, p);
    try testing.expect(try monotonicNs(&ctx) - start >= 20 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1), try p2PollableReady(&caller, p));
}

test "0.2 subscribe-instant: a past instant is ready at once, and a dropped pollable's entry serves the next mint (#621)" {
    const Runtime = @import("../runtime/runtime.zig").Runtime;
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    var caller: Caller = .{ .rt = &rt, .host_data = &ctx };

    const start = try monotonicNs(&ctx);
    const p = try p2SubscribeInstant(&caller, start - 1);
    try testing.expectEqual(@as(u32, 1), try p2PollableReady(&caller, p));
    try p2PollableBlock(&caller, p);
    try testing.expect(try monotonicNs(&ctx) - start < 200 * std.time.ns_per_ms);

    try p2ResourceDrop(&caller, p);
    _ = try p2SubscribeInstant(&caller, start);
    try testing.expectEqual(@as(usize, 1), ctx.clock_deadlines.items.len);
}

test "0.2 poll: of two clock pollables, only the earlier deadline is reported, at that deadline (#621)" {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/greet_core.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(bytes);
    defer mod.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    var inst = try lk.instantiate(&mod, .{});
    defer inst.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io;
    var ctx = try WasiP2Ctx.init(testing.allocator, &host);
    defer ctx.deinit();
    ctx.realloc_instance = &inst; // poll's list<u32> comes from the guest's cabi_realloc
    ctx.mem_instance = &inst;
    var caller: Caller = .{ .rt = inst.handle.runtime.?, .host_data = &ctx };
    const mem = inst.memory().?;

    const start = try monotonicNs(&ctx);
    try mem.write(@as(u32, 64), try p2SubscribeDuration(&caller, 40 * std.time.ns_per_ms));
    try mem.write(@as(u32, 68), try p2SubscribeDuration(&caller, 10 * std.time.ns_per_ms));
    try p2Poll(&caller, 64, 2, 16);
    const elapsed = try monotonicNs(&ctx) - start;
    try testing.expectEqual(@as(u32, 1), try mem.read(u32, 20));
    try testing.expectEqual(@as(u32, 1), try mem.read(u32, try mem.read(u32, 16)));
    try testing.expect(elapsed >= 10 * std.time.ns_per_ms);
    try testing.expect(elapsed < 200 * std.time.ns_per_ms); // 40 ms is the bound; the rest is room for a lagging CI runner
}

/// True if `inst` exports a function named `name`.
fn instanceExportsFunc(inst: *Instance, name: []const u8) bool {
    for (inst.handle.exports_storage) |e| {
        if (e.kind == .func and std.mem.eql(u8, e.name, name)) return true;
    }
    return false;
}

/// True if `inst` exports a linear memory (the canon-lower-bound memory the
/// host trampolines read/write — `$main` / `$libc`).
fn instanceExportsMemory(inst: *Instance) bool {
    for (inst.handle.exports_storage) |e| {
        if (e.kind == .memory) return true;
    }
    return false;
}

/// The WASI fd of the preopen rooted at host-OS fd `host_fd` (its `.dir`
/// fd-table slot), or null if not found.
fn preopenWasiFd(host: *wasi_host.Host, host_fd: std.posix.fd_t) ?wasi_p1.Fd {
    for (host.fd_table.items, 0..) |slot, i| {
        if (slot.kind == .dir and slot.host_handle == host_fd) return @intCast(i);
    }
    return null;
}

/// `wasi:filesystem/types` `[method]descriptor.open-at` (self, path_flags,
/// path_ptr, path_len, open_flags, descriptor_flags, retptr): open `path`
/// relative to the directory descriptor `self`, mint a descriptor resource for
/// the opened fd, and store `result<own<descriptor>, error-code>` (disc 0 = ok,
/// handle at +4) at `retptr`. P2 open-flags bits map 1:1 onto P1 oflags
/// (create/directory/exclusive/truncate = 0x1/2/4/8). A P1 error becomes
/// `result.err(error-code)` via the D-307 errno map (no trap).
pub fn p2DescriptorOpenAt(caller: *Caller, self_handle: u32, path_flags: u32, path_ptr: u32, path_len: u32, open_flags: u32, descriptor_flags: u32, retptr: u32) WasiP2Error!void {
    _ = path_flags;
    _ = descriptor_flags;
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    const oflags: wasi_p1.Oflags = @intCast(open_flags & 0x000F);
    // The component model has no rights: the preopen IS the sandbox. Ask for
    // everything the target type can carry and let `path_open` clamp against
    // the parent's inheriting set.
    const rights = wasi_p1.rightsForRightlessOpen(oflags);
    // pathOpen writes the opened fd to retptr+4; reuse that slot for the result payload.
    const payload_ptr = std.math.add(u32, retptr, 4) catch return error.OutOfBoundsStore;
    const errno = wasi_fd.pathOpen(ctx.host, mem.slice(), dirfd, 0, path_ptr, path_len, oflags, rights.base, rights.inheriting, 0, payload_ptr);
    if (errno != .success) {
        try writeP1Err(mem, retptr, 4, errno);
        return;
    }
    const opened_fd = try mem.read(u32, payload_ptr);
    const handle = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, opened_fd);
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(payload_ptr, handle); // own<descriptor>
}

/// `wasi:filesystem/preopens` `get-directories` (retptr): build a
/// `list<tuple<own<descriptor>, string>>` of the host's preopened dirs in a
/// freshly `cabi_realloc`'d backing (each entry mints a descriptor resource
/// bound to the preopen's WASI fd), then store `(list_ptr, list_len)` at
/// `retptr`. The list/string allocation is the nested-invoke realloc path.
pub fn p2GetDirectories(caller: *Caller, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const preopens = ctx.host.preopens;
    const n: u32 = @intCast(preopens.len);
    // Each list element is a tuple (descriptor handle i32, str_ptr i32, str_len i32) = 12 bytes.
    const list_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuestArray(n, 12, 4);
    for (preopens, 0..) |p, i| {
        const wfd = preopenWasiFd(ctx.host, p.host_fd) orelse return WasiP2Error.WriteFailed;
        const handle = try ctx.resources.new(WasiP2Ctx.DESCRIPTOR_RT, wfd);
        const path_len: u32 = @intCast(p.guest_path.len);
        const str_ptr = try ctx.reallocGuest(path_len, 1);
        @memcpy(try mem.sliceAt(str_ptr, path_len), p.guest_path);
        const tup = list_ptr + @as(u32, @intCast(i)) * 12;
        try mem.write(tup, handle);
        try mem.write(tup + 4, str_ptr);
        try mem.write(tup + 8, path_len);
    }
    try mem.write(retptr, list_ptr);
    try mem.write(retptr + 4, n);
}

/// `wasi:io/streams` `[method]output-stream.blocking-flush` (self, retptr):
/// store `result<_, stream-error>` ok (disc 0) at `retptr`. The host writes
/// directly to the underlying fd (nothing is buffered at this layer), so a
/// flush is always an immediate success once the handle is valid.
fn p2OutStreamFlush(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const h = try ctx.resources.peek(self_handle); // validate handle (fd or socket stream)
    if (h.rt != WasiP2Ctx.OUTPUT_STREAM_RT and h.rt != WasiP2Ctx.SOCK_OUTPUT_STREAM_RT and h.rt != WasiP2Ctx.FILE_OUTPUT_STREAM_RT and h.rt != WasiP2Ctx.HTTP_BODY_OUT_RT)
        return resource_table.Error.TypeMismatch;
    const mem = try ctxMemory(caller);
    try mem.write(retptr, @as(u8, 0)); // result disc: ok (nothing buffered at this layer)
}

/// `wasi:filesystem/types` `[method]descriptor.sync` (self, retptr): flush the
/// fd to disk via P1 `fd_sync`, then store `result<_, error-code>` at `retptr`
/// (disc 0 = ok; on a P1 error, disc 1 + the D-307 error-code ordinal at +1).
fn p2DescriptorSync(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    const errno = wasi_fd.fdSync(ctx.host, fd);
    if (errno == .success) {
        try mem.write(retptr, @as(u8, 0));
    } else {
        try writeP1Err(mem, retptr, 1, errno);
    }
}

/// Map a P1 `Filetype` onto the P2 `descriptor-type` enum ordinal (the two
/// enums diverge in case order — fifo/socket are P2-only at 4/7).
fn filetypeToDescriptorType(ft: wasi_p1.Filetype) u8 {
    return switch (ft) {
        .unknown => 0,
        .block_device => 1,
        .character_device => 2,
        .directory => 3,
        .regular_file => 6,
        .socket_dgram, .socket_stream => 7,
        .symbolic_link => 5,
        _ => 0,
    };
}

fn p2DescriptorGetType(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    switch (try descriptorFilestat(ctx, mem, fd)) {
        .ok => |fs| {
            try mem.write(retptr, @as(u8, 0)); // result disc: ok
            try mem.write(retptr + 1, filetypeToDescriptorType(fs.filetype));
        },
        .err => |errno| try writeP1Err(mem, retptr, 1, errno),
    }
}

/// `wasi:filesystem/types` `[method]descriptor.stat` (self, retptr): store
/// `result<descriptor-stat, error-code>` at `retptr`. The `descriptor-stat`
/// record (align 8) lands at the result payload offset +8; its canonical layout
/// is `%type@0, link-count@8, size@16` then three `option<datetime>` (24 bytes
/// each: disc@0, datetime{seconds u64@8, nanoseconds u32@16}) at +24/+48/+72.
fn p2DescriptorStat(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeStatResult(mem, retptr, try descriptorFilestat(ctx, mem, fd));
}

/// Store a `result<descriptor-stat, error-code>` at `retptr` (the shared
/// back-half for stat / stat-at; layout per `p2DescriptorStat`'s docstring).
fn writeStatResult(mem: Memory, retptr: u32, r: FilestatResult) WasiP2Error!void {
    switch (r) {
        .ok => |fs| {
            try mem.write(retptr, @as(u8, 0)); // result disc: ok
            const base = retptr + 8; // descriptor-stat align-8 payload
            try mem.write(base, filetypeToDescriptorType(fs.filetype));
            try mem.write(base + 8, @as(u64, fs.nlink));
            try mem.write(base + 16, @as(u64, fs.size));
            // Three Some(datetime) timestamps: access / modification / change.
            inline for (.{ .{ base + 24, fs.atim }, .{ base + 48, fs.mtim }, .{ base + 72, fs.ctim } }) |t| {
                try mem.write(t[0], @as(u8, 1)); // option disc: some
                try mem.write(t[0] + 8, @as(u64, t[1] / std.time.ns_per_s));
                try mem.write(t[0] + 16, @as(u32, @intCast(t[1] % std.time.ns_per_s)));
            }
        },
        .err => |errno| try writeP1Err(mem, retptr, 8, errno),
    }
}

/// `wasi:filesystem/types` `[method]descriptor.stat-at` (self, path_flags,
/// path_ptr, path_len, retptr): stat `path` relative to the directory
/// descriptor `self` via P1 `path_filestat_get`, honouring the P2
/// `path-flags{symlink-follow}` bit (1:1 with P1 lookupflags), then store
/// `result<descriptor-stat, error-code>` at `retptr` (same layout as `stat`).
fn p2DescriptorStatAt(caller: *Caller, self_handle: u32, path_flags: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeStatResult(mem, retptr, try pathFilestat(ctx, mem, dirfd, path_flags, path_ptr, path_len));
}

/// Write the err-arm of a filesystem `result<_, error-code>`: disc 1 at
/// `retptr`, then the D-307 P2 error-code ordinal at `retptr + off` (the
/// payload offset varies with the result's alignment: 1 / 4 / 8 across the
/// descriptor methods).
fn writeP1Err(mem: Memory, retptr: u32, off: u32, errno: wasi_p1.Errno) WasiP2Error!void {
    try mem.write(retptr, @as(u8, 1));
    try mem.write(retptr + off, @backingInt(adapter.errnoToP2ErrorCode(errno)));
}

/// Store a `result<_, error-code>` at `retptr` — disc@0, error-code payload@1
/// (both align 1; the unit ok-arm carries no payload). The shared back-half
/// for the path-mutation `*-at` methods + `sync-data`.
fn writeUnitResult(mem: Memory, retptr: u32, errno: wasi_p1.Errno) WasiP2Error!void {
    if (errno == .success) {
        try mem.write(retptr, @as(u8, 0));
        return;
    }
    try writeP1Err(mem, retptr, 1, errno);
}

/// `wasi:filesystem/types` `[method]descriptor.create-directory-at`
/// (self, path_ptr, path_len, retptr) → P1 `path_create_directory`.
fn p2DescriptorCreateDirectoryAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_path.pathCreateDirectory(ctx.host, mem.slice(), dirfd, path_ptr, path_len));
}

/// `wasi:filesystem/types` `[method]descriptor.remove-directory-at`
/// (self, path_ptr, path_len, retptr) → P1 `path_remove_directory`.
fn p2DescriptorRemoveDirectoryAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_path.pathRemoveDirectory(ctx.host, mem.slice(), dirfd, path_ptr, path_len));
}

/// `wasi:filesystem/types` `[method]descriptor.unlink-file-at`
/// (self, path_ptr, path_len, retptr) → P1 `path_unlink_file`.
fn p2DescriptorUnlinkFileAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_fd.pathUnlinkFile(ctx.host, mem.slice(), dirfd, path_ptr, path_len));
}

/// `wasi:filesystem/types` `[method]descriptor.rename-at` (self, old_ptr,
/// old_len, new_desc, new_ptr, new_len, retptr): rename old (relative to
/// `self`) to new (relative to the borrowed `new_desc` directory descriptor)
/// via P1 `path_rename`.
fn p2DescriptorRenameAt(caller: *Caller, self_handle: u32, old_ptr: u32, old_len: u32, new_desc: u32, new_ptr: u32, new_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const old_dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const new_dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, new_desc));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_path.pathRename(ctx.host, mem.slice(), old_dirfd, old_ptr, old_len, new_dirfd, new_ptr, new_len));
}

/// `wasi:filesystem/types` `[method]descriptor.link-at` (self, old_flags,
/// old_ptr, old_len, new_desc, new_ptr, new_len, retptr): hard-link old
/// (relative to `self`, honouring `path-flags{symlink-follow}` = P1
/// lookupflags bit 0) as new (relative to `new_desc`) via P1 `path_link`.
fn p2DescriptorLinkAt(caller: *Caller, self_handle: u32, old_flags: u32, old_ptr: u32, old_len: u32, new_desc: u32, new_ptr: u32, new_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const old_dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const new_dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, new_desc));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_path.pathLink(ctx.host, mem.slice(), old_dirfd, old_flags, old_ptr, old_len, new_dirfd, new_ptr, new_len));
}

/// `wasi:filesystem/types` `[method]descriptor.symlink-at` (self, old_ptr,
/// old_len, new_ptr, new_len, retptr): create a symlink at new (relative to
/// `self`) pointing at the old-path TEXT via P1 `path_symlink`.
fn p2DescriptorSymlinkAt(caller: *Caller, self_handle: u32, old_ptr: u32, old_len: u32, new_ptr: u32, new_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_path.pathSymlink(ctx.host, mem.slice(), old_ptr, old_len, dirfd, new_ptr, new_len));
}

/// `wasi:filesystem/types` `[method]descriptor.sync-data` (self, retptr) →
/// P1 `fd_datasync`.
fn p2DescriptorSyncData(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeUnitResult(mem, retptr, wasi_fd.fdDatasync(ctx.host, fd));
}

/// `wasi:filesystem/types` `[method]descriptor.readlink-at` (self, path_ptr,
/// path_len, retptr): read the symlink target into a `cabi_realloc`'d buffer
/// via P1 `path_readlink`, then store `result<string, error-code>` at `retptr`
/// (disc@0; ok string ptr@+4 len@+8; err code@+4).
fn p2DescriptorReadlinkAt(caller: *Caller, self_handle: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    const buf_len: u32 = 4096; // symlink-target cap (PATH_MAX class)
    const buf_ptr = try ctx.reallocGuest(buf_len, 1);
    const scratch = try ctx.reallocGuest(4, 4); // P1 bufused out-slot
    const errno = wasi_path.pathReadlink(ctx.host, mem.slice(), dirfd, path_ptr, path_len, buf_ptr, buf_len, scratch);
    if (errno != .success) {
        try writeP1Err(mem, retptr, 4, errno);
        return;
    }
    const used = try mem.read(u32, scratch);
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(retptr + 4, buf_ptr); // string data ptr
    try mem.write(retptr + 8, used); // string length
}

/// `wasi:filesystem/types` `[method]descriptor.read-directory` (self, retptr):
/// mint a directory-entry-stream over the directory descriptor `self` (state =
/// `{fd, cookie 0}` in `ctx.dir_streams`; the handle rep is the state index)
/// and store `result<own<directory-entry-stream>, error-code>` (ok handle@+4)
/// at `retptr`.
fn p2DescriptorReadDirectory(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    const state_index: u32 = @intCast(ctx.dir_streams.items.len);
    ctx.dir_streams.append(ctx.alloc, .{ .fd = fd, .cookie = 0 }) catch return WasiP2Error.OutOfMemory;
    const handle = try ctx.resources.new(WasiP2Ctx.DIR_STREAM_RT, state_index);
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(retptr + 4, handle); // own<directory-entry-stream>
}

/// `wasi:filesystem/types` `[method]descriptor.read-via-stream` /
/// `write-via-stream` (self, offset, retptr) and `append-via-stream` (self,
/// retptr): mint a stream over `self`'s fd that starts at `offset` (append:
/// writes at the file's end as of each write, as O_APPEND does) and store
/// `result<own<stream>, error-code>` (ok handle@+4) at `retptr`.
fn p2DescriptorReadViaStream(caller: *Caller, self_handle: u32, offset: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    return mintFileStream(ctx, try ctxMemory(caller), WasiP2Ctx.FILE_INPUT_STREAM_RT, .{ .fd = fd, .pos = offset }, retptr);
}

fn p2DescriptorWriteViaStream(caller: *Caller, self_handle: u32, offset: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    return mintFileStream(ctx, try ctxMemory(caller), WasiP2Ctx.FILE_OUTPUT_STREAM_RT, .{ .fd = fd, .pos = offset }, retptr);
}

fn p2DescriptorAppendViaStream(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    return mintFileStream(ctx, try ctxMemory(caller), WasiP2Ctx.FILE_OUTPUT_STREAM_RT, .{ .fd = fd, .pos = 0, .append = true }, retptr);
}

fn mintFileStream(ctx: *WasiP2Ctx, mem: Memory, rt: u32, stream: WasiP2Ctx.FileStream, retptr: u32) WasiP2Error!void {
    const index: u32 = for (ctx.file_streams.items, 0..) |s, i| {
        if (s.dropped) {
            ctx.file_streams.items[i] = stream;
            break @intCast(i);
        }
    } else blk: {
        ctx.file_streams.append(ctx.alloc, stream) catch return WasiP2Error.OutOfMemory;
        break :blk @intCast(ctx.file_streams.items.len - 1);
    };
    const handle = try ctx.resources.new(rt, index);
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(retptr + 4, handle);
}

/// `wasi:filesystem/types` `[method]directory-entry-stream.read-directory-entry`
/// (self, retptr): read ONE entry via P1 `fd_readdir` at the stream's cookie,
/// skipping the P1-synthetic `.`/`..` (the P2 stream excludes them), then store
/// `result<option<directory-entry>, error-code>` at `retptr`: disc@0; ok option
/// disc@+4 (0 = stream end); entry record `%type`@+8, name ptr@+12, len@+16
/// (name in a fresh `cabi_realloc` backing); err code@+4.
fn p2DirEntryStreamReadEntry(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const state_index: u32 = @intCast(try ctx.resources.rep(WasiP2Ctx.DIR_STREAM_RT, self_handle));
    if (state_index >= ctx.dir_streams.items.len) return WasiP2Error.InvalidHandle;
    const state = &ctx.dir_streams.items[state_index];
    const mem = try ctxMemory(caller);
    // One dirent header (24 B) + a PATH-class name fits comfortably; P1 packs
    // as many entries as fit, we parse only the first per call.
    const buf_len: u32 = 4096;
    const buf_ptr = try ctx.reallocGuest(buf_len, 8);
    const used_ptr = try ctx.reallocGuest(4, 4);
    while (true) {
        const errno = wasi_fd.fdReaddir(ctx.host, mem.slice(), state.fd, buf_ptr, buf_len, state.cookie, used_ptr);
        if (errno != .success) {
            try writeP1Err(mem, retptr, 4, errno);
            return;
        }
        const used = try mem.read(u32, used_ptr);
        if (used < 24) { // not even one header — stream end
            try mem.write(retptr, @as(u8, 0)); // result disc: ok
            try mem.write(retptr + 4, @as(u8, 0)); // option disc: none
            return;
        }
        const d_next = try mem.read(u64, buf_ptr);
        const d_namlen = try mem.read(u32, buf_ptr + 16);
        const d_type = try mem.read(u8, buf_ptr + 20);
        if (used < 24 + d_namlen) return WasiP2Error.ReadFailed; // the name outgrew the 4 KiB scratch
        state.cookie = d_next;
        const name = try mem.sliceAt(buf_ptr + 24, d_namlen);
        // P1 synthesizes "." / ".."; the P2 stream excludes them.
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const name_ptr = if (d_namlen == 0) 0 else try ctx.reallocGuest(d_namlen, 1);
        if (d_namlen != 0) {
            const dest = try mem.sliceAt(name_ptr, d_namlen);
            // Re-slice the source: reallocGuest may have moved/grown memory.
            const src = try mem.sliceAt(buf_ptr + 24, d_namlen);
            @memcpy(dest, src);
        }
        try mem.write(retptr, @as(u8, 0)); // result disc: ok
        try mem.write(retptr + 4, @as(u8, 1)); // option disc: some
        try mem.write(retptr + 8, filetypeToDescriptorType(@fromBackingInt(@intCast(d_type))));
        try mem.write(retptr + 12, name_ptr); // directory-entry.name ptr
        try mem.write(retptr + 16, d_namlen); // directory-entry.name len
        return;
    }
}

/// `wasi:random/random` `get-random-u64` `() -> u64`: 8 secure-random bytes
/// as the lowered `i64` return (no guest allocation).
fn p2RandomGetU64(caller: *Caller) WasiP2Error!i64 {
    const ctx = caller.data(WasiP2Ctx);
    var buf: [8]u8 = undefined;
    if (wasi_clocks.randomFill(ctx.host, &buf) != .success)
        return WasiP2Error.NoHostIo; // precondition: the component-run path plants host.io
    return @bitCast(std.mem.readInt(u64, &buf, .little));
}

/// `wasi:random/insecure-seed` `insecure-seed` `() -> tuple<u64, u64>`: a
/// 128-bit seed for hashing. The contract permits a non-crypto source, so the
/// host's secure fill over-satisfies it — but the value is morally a VALUE
/// IMPORT ("should return the same values each time it is called"), so the
/// first fill is cached per ctx. The tuple flattens past MAX_FLAT_RESULTS=1 →
/// the two u64 land at `retptr` (+0, +8).
fn p2RandomInsecureSeed(caller: *Caller, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const seed = ctx.insecure_seed orelse blk: {
        var buf: [16]u8 = undefined;
        if (wasi_clocks.randomFill(ctx.host, &buf) != .success)
            return WasiP2Error.NoHostIo; // precondition: the component-run path plants host.io
        const s: [2]u64 = .{ std.mem.readInt(u64, buf[0..8], .little), std.mem.readInt(u64, buf[8..16], .little) };
        ctx.insecure_seed = s;
        break :blk s;
    };
    try mem.write(retptr, seed[0]);
    try mem.write(retptr + 8, seed[1]);
}

/// `wasi:filesystem/types` `[method]descriptor.read` (self, length, offset,
/// retptr): positionally read up to `length` bytes at `offset` into a
/// `cabi_realloc`'d buffer via P1 `fd_pread`, then store `result<tuple<list<u8>,
/// bool>, error-code>` at `retptr` (align 4 → payload@+4): on ok, list
/// (data_ptr@+4, len@+8) + EOF bool@+12; on a P1 error, disc 1 + error-code@+4.
fn p2DescriptorRead(caller: *Caller, self_handle: u32, length: u64, offset: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    const n: u32 = @intCast(@min(length, std.math.maxInt(u32)));
    const data_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuest(n, 1);
    // A single-entry iovec + nread slot in a fresh scratch area (P1 fd_pread is
    // iovec-based; reuse it wholesale rather than duplicate the read loop).
    const scratch = try ctx.reallocGuest(12, 4);
    try mem.write(scratch, data_ptr); // iovec[0].buf
    try mem.write(scratch + 4, n); // iovec[0].buf_len
    const errno = wasi_fd.fdPread(ctx.host, mem.slice(), fd, scratch, 1, offset, scratch + 8);
    if (errno != .success) {
        try writeP1Err(mem, retptr, 4, errno);
        return;
    }
    const nread = try mem.read(u32, scratch + 8);
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(retptr + 4, data_ptr); // tuple.0 list data ptr
    try mem.write(retptr + 8, nread); // tuple.0 list length
    try mem.write(retptr + 12, @as(u8, if (nread < n) 1 else 0)); // tuple.1 eof bool
}

// ---- wasi:io/poll (D3-7) ----
//
// A synchronous host answers a pollable ready at once (POLLABLE_RT, rep
// unused) unless its source can wait: a socket stream (SOCK_POLLABLE_RT,
// ADR-0180) and stdin (STDIN_POLLABLE_RT) answer from the host fd, a clock
// (CLOCK_POLLABLE_RT) from its deadline on the monotonic clock, and `block` /
// `poll` sleep in 2 ms steps until one is ready. Only a socket gives up, after
// 30 s; stdin waits as long as `blocking-read` would, a clock until its deadline.

/// `wasi:io/streams` `subscribe` → mint a pollable handle for `self`'s source;
/// see the readiness rule above.
fn p2Subscribe(caller: *Caller, self_handle: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const h = ctx.resources.peek(self_handle) catch return ctx.resources.new(WasiP2Ctx.POLLABLE_RT, 0);
    if (h.rt == WasiP2Ctx.SOCK_INPUT_STREAM_RT)
        return ctx.resources.new(WasiP2Ctx.SOCK_POLLABLE_RT, (h.rep & 0x00FF_FFFF) | (1 << 24));
    if (h.rt == WasiP2Ctx.SOCK_OUTPUT_STREAM_RT)
        return ctx.resources.new(WasiP2Ctx.SOCK_POLLABLE_RT, (h.rep & 0x00FF_FFFF) | (2 << 24));
    if (h.rt == WasiP2Ctx.INPUT_STREAM_RT) return ctx.resources.new(WasiP2Ctx.STDIN_POLLABLE_RT, 0);
    return ctx.resources.new(WasiP2Ctx.POLLABLE_RT, 0);
}

/// True iff the SOCK_POLLABLE_RT rep's socket is ready for its packed
/// interest (1 = read, 2 = write, 3 = either).
fn sockPollableReady(ctx: *WasiP2Ctx, rep: u32) bool {
    const sock = ctxTcpSocket(ctx, rep) catch return true; // dead handle never blocks a waiter
    const tag = rep >> 24;
    const interest: i16 = switch (tag) {
        1 => p2sock.POLL_IN,
        2 => p2sock.POLL_OUT,
        else => p2sock.POLL_IN | p2sock.POLL_OUT,
    };
    return sock.ready(interest) catch true;
}

/// Whether the pollable `h` is ready now, or null when `h` is not a pollable.
fn pollableReady(ctx: *WasiP2Ctx, h: resource_table.ResourceHandle) WasiP2Error!?bool {
    return switch (h.rt) {
        WasiP2Ctx.POLLABLE_RT => true,
        WasiP2Ctx.SOCK_POLLABLE_RT => sockPollableReady(ctx, h.rep),
        WasiP2Ctx.STDIN_POLLABLE_RT => wasi_fd.stdinReady(ctx.host),
        WasiP2Ctx.CLOCK_POLLABLE_RT => try monotonicNs(ctx) >= ctx.clock_deadlines.items[h.rep].deadline_ns,
        else => null,
    };
}

/// Whether `block` / `poll` give up on `h` after 30 s (see the readiness rule).
fn pollableCapped(h: resource_table.ResourceHandle) bool {
    return h.rt != WasiP2Ctx.STDIN_POLLABLE_RT and h.rt != WasiP2Ctx.CLOCK_POLLABLE_RT;
}

/// `wasi:clocks/monotonic-clock` `subscribe-instant(when: instant)` → pollable.
fn p2SubscribeInstant(caller: *Caller, when: u64) WasiP2Error!u32 {
    return mintClockPollable(caller.data(WasiP2Ctx), when);
}

/// `wasi:clocks/monotonic-clock` `subscribe-duration(when: duration)` → pollable.
fn p2SubscribeDuration(caller: *Caller, when: u64) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    return mintClockPollable(ctx, try monotonicNs(ctx) +| when);
}

fn mintClockPollable(ctx: *WasiP2Ctx, deadline_ns: u64) WasiP2Error!u32 {
    const entry: WasiP2Ctx.ClockDeadline = .{ .deadline_ns = deadline_ns };
    const index: u32 = for (ctx.clock_deadlines.items, 0..) |d, i| {
        if (d.dropped) {
            ctx.clock_deadlines.items[i] = entry;
            break @intCast(i);
        }
    } else blk: {
        ctx.clock_deadlines.append(ctx.alloc, entry) catch return WasiP2Error.OutOfMemory;
        break :blk @intCast(ctx.clock_deadlines.items.len - 1);
    };
    return ctx.resources.new(WasiP2Ctx.CLOCK_POLLABLE_RT, index);
}

/// `wasi:io/poll` `[method]pollable.ready` (self) -> bool.
fn p2PollableReady(caller: *Caller, self_handle: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const h = try ctx.resources.peek(self_handle);
    return @intFromBool(try pollableReady(ctx, h) orelse return resource_table.Error.TypeMismatch);
}

/// `wasi:io/poll` `[method]pollable.block` (self): wait until `self` is ready.
fn p2PollableBlock(caller: *Caller, self_handle: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const h = try ctx.resources.peek(self_handle);
    if (try pollableReady(ctx, h) orelse return resource_table.Error.TypeMismatch) return;
    const io = try ctxIo(ctx);
    const capped = pollableCapped(h);
    var waited: u32 = 0;
    while (!(try pollableReady(ctx, h)).? and (!capped or waited < 30_000)) : (waited +|= 2) {
        io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake) catch break;
    }
}

/// `wasi:io/poll` `poll(in: list<borrow<pollable>>) -> list<u32>` (in_ptr,
/// in_len, retptr): wait until at least one pollable is ready, then return the
/// ready index set as a freshly `cabi_realloc`'d `list<u32>`, writing
/// `(data_ptr, ready_n)` at `retptr`. Each handle must be a pollable.
fn p2Poll(caller: *Caller, in_ptr: u32, in_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const data_ptr: u32 = if (in_len == 0) 0 else try ctx.reallocGuestArray(in_len, 4, 4);
    var waited: u32 = 0;
    while (true) {
        var ready_n: u32 = 0;
        var capped = true;
        var i: u32 = 0;
        while (i < in_len) : (i += 1) {
            const h = try ctx.resources.peek(try mem.readElem(u32, in_ptr, i));
            const is_ready = try pollableReady(ctx, h) orelse return resource_table.Error.TypeMismatch;
            if (!pollableCapped(h)) capped = false;
            if (is_ready) {
                try mem.writeElem(data_ptr, ready_n, i);
                ready_n += 1;
            }
        }
        if (ready_n > 0 or in_len == 0 or (capped and waited >= 30_000)) {
            try mem.write(retptr, data_ptr); // list data ptr
            try mem.write(retptr + 4, ready_n); // list length
            return;
        }
        const io = try ctxIo(ctx);
        io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake) catch break;
        waited +|= 2;
    }
    try mem.write(retptr, data_ptr);
    try mem.write(retptr + 4, @as(u32, 0));
}

// ---- wasi:cli/environment + terminal-* + output-stream.check-write (E2) ----
//
// A sandboxed, always-writable host. get-environment / get-arguments return
// the empty list; initial-cwd returns `none`; get-terminal-* answer from the
// host's stdio fd; check-write reports a large byte permit so the guest
// proceeds to write.

/// Copy `s` into a fresh `cabi_realloc` backing, returning (ptr, len).
fn allocGuestString(ctx: *WasiP2Ctx, mem: Memory, s: []const u8) WasiP2Error!struct { ptr: u32, len: u32 } {
    const n: u32 = @intCast(s.len);
    const ptr: u32 = if (n == 0) 0 else try ctx.reallocGuest(n, 1);
    if (n != 0) {
        const dest = try mem.sliceAt(ptr, n);
        @memcpy(dest, s);
    }
    return .{ .ptr = ptr, .len = n };
}

/// `wasi:cli/environment` `get-arguments` -> `list<string>` of the host argv
/// (set via `Host.setArgs` / CLI trailing args; empty when unset).
fn p2GetArguments(caller: *Caller, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const args = ctx.host.args;
    const n: u32 = @intCast(args.len);
    const list_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuestArray(n, 8, 4);
    for (args, 0..) |arg, i| {
        const str = try allocGuestString(ctx, mem, arg);
        const elem = list_ptr + @as(u32, @intCast(i)) * 8;
        try mem.write(elem, str.ptr);
        try mem.write(elem + 4, str.len);
    }
    try mem.write(retptr, list_ptr);
    try mem.write(retptr + 4, n);
}

/// `wasi:cli/environment` `get-environment` -> `list<tuple<string, string>>`
/// of the host env entries (set via `Host.setEnvs` / `--env`).
fn p2GetEnvironment(caller: *Caller, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const envs = ctx.host.envs;
    const n: u32 = @intCast(envs.len);
    const list_ptr: u32 = if (n == 0) 0 else try ctx.reallocGuestArray(n, 16, 4);
    for (envs, 0..) |e, i| {
        const k = try allocGuestString(ctx, mem, e.key);
        const v = try allocGuestString(ctx, mem, e.value);
        const elem = list_ptr + @as(u32, @intCast(i)) * 16;
        try mem.write(elem, k.ptr);
        try mem.write(elem + 4, k.len);
        try mem.write(elem + 8, v.ptr);
        try mem.write(elem + 12, v.len);
    }
    try mem.write(retptr, list_ptr);
    try mem.write(retptr + 4, n);
}

/// An `option<...>` host query with no value (`initial-cwd`) → `none`: write
/// the option discriminant 0 at `retptr`.
fn p2ReturnNone(caller: *Caller, retptr: u32) WasiP2Error!void {
    const mem = try ctxMemory(caller);
    try mem.write(retptr, @as(u8, 0)); // option disc: none
}

/// `wasi:cli/terminal-std{in,out,err}` `get-terminal-*` (retptr) ->
/// `option<own<terminal-*>>`: `some(handle)` iff the host's stdio fd is a tty
/// by `wasi_fd.stdioIsTty` (the preview1 filetype's predicate), else `none`.
fn p2GetTerminal(comptime kind: wasi_host.FdKind) fn (*Caller, u32) WasiP2Error!void {
    return struct {
        fn f(caller: *Caller, retptr: u32) WasiP2Error!void {
            const ctx = caller.data(WasiP2Ctx);
            const mem = try ctxMemory(caller);
            if (!wasi_fd.stdioIsTty(ctx.host, kind)) return mem.write(retptr, @as(u8, 0)); // none
            const handle = try ctx.resources.new(WasiP2Ctx.TERMINAL_RT, 0);
            try mem.write(retptr, @as(u8, 1)); // some
            try mem.write(retptr + 4, handle);
        }
    }.f;
}

/// `wasi:io/streams` `[method]output-stream.check-write` (self, retptr) ->
/// `result<u64, stream-error>`: an always-writable sync host reports a large
/// permit. Writes disc 0 (ok) + the u64 permit at `retptr+8` (align 8).
fn p2CheckWrite(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const h = try ctx.resources.peek(self_handle);
    const mem = try ctxMemory(caller);
    if (h.rt == WasiP2Ctx.SOCK_OUTPUT_STREAM_RT) {
        // Socket permit is REAL (ADR-0180): writable now -> a page; else 0
        // (the guest subscribes + polls).
        const sock = try ctxTcpSocket(ctx, h.rep);
        const writable = sock.ready(p2sock.POLL_OUT) catch false;
        try mem.write(retptr, @as(u8, 0));
        try mem.write(retptr + 8, @as(u64, if (writable) 4096 else 0));
        return;
    }
    if (h.rt != WasiP2Ctx.OUTPUT_STREAM_RT and h.rt != WasiP2Ctx.FILE_OUTPUT_STREAM_RT and h.rt != WasiP2Ctx.HTTP_BODY_OUT_RT) return resource_table.Error.TypeMismatch;
    try mem.write(retptr, @as(u8, 0)); // result disc: ok
    try mem.write(retptr + 8, @as(u64, 4096)); // bytes the guest may write now
}

// ---- wasi:sockets (ADR-0180 Phase 1) ----

/// `wasi:sockets/instance-network` `instance-network()` -> the network
/// singleton resource (minted with or without the grant).
fn p2InstanceNetwork(caller: *Caller) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    return ctx.resources.new(WasiP2Ctx.NETWORK_RT, 0);
}

/// `wasi:sockets/tcp-create-socket` `create-tcp-socket(address-family)`
/// (family, retptr) -> result<own<tcp-socket>, error-code> (ok handle@+4 /
/// err code@+4).
fn p2CreateTcpSocket(caller: *Caller, family: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const nio = ctxNetwork(ctx) catch |e| return writeSockErr(mem, retptr, 4, e);
    const fam: p2sock.AddressFamily = if (family == 0) .ipv4 else .ipv6;
    const idx: u32 = @intCast(ctx.tcp_sockets.items.len);
    ctx.tcp_sockets.append(ctx.alloc, p2sock.TcpSocket.create(nio, fam)) catch return WasiP2Error.OutOfMemory;
    const handle = try ctx.resources.new(WasiP2Ctx.TCP_SOCKET_RT, idx);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, handle);
}

/// Whether the 0.2 `result<_, error-code>` at `retptr` is `err(code)`. Prints it when not.
fn p2ExpectErr(mem: Memory, retptr: u32, off: u32, code: p2sock.ErrorCode) !void {
    const disc = try mem.read(u8, retptr);
    const got = try mem.read(u8, retptr + off);
    if (disc == 1 and got == @backingInt(code)) return;
    std.debug.print("result {d}, code {d}; want err({t})\n", .{ disc, got, code });
    return error.TestExpectedEqual;
}

fn p2SockOf(ctx: *WasiP2Ctx, handle: u32) !*p2sock.TcpSocket {
    return ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, handle));
}

/// Waits up to 2 s for `sock` to be readable.
fn p2WaitReadable(sock: *p2sock.TcpSocket, io: std.Io) !void {
    var attempts: u32 = 0;
    while (!(try sock.ready(p2sock.POLL_IN))) : (attempts += 1) {
        if (attempts == 1000) return error.Timeout;
        try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_ms }, .awake);
    }
}

test "with a network check set, 0.2 start-bind and start-listen it refuses answer access-denied, and no socket is left bound" {
    try withP2SockRig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, net: u32) anyerror!void {
            const lo0 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .tcp_bind }} };
            ctx.host.network_check = policy.check();

            // start-bind refused: still unbound, so a start-bind it allows succeeds.
            try p2CreateTcpSocket(caller, 0, 0);
            const a = try mem.read(u32, 4);
            try p2TcpStartAt(.bind, caller, a, net, lo0, 16);
            try p2ExpectErr(mem, 16, 1, .access_denied);
            try std.testing.expectEqual(p2sock.TcpState.unbound, (try p2SockOf(ctx, a)).state);
            try policy.expectCalls(&.{.{ .use = .tcp_bind, .text = "127.0.0.1" }});
            policy.refuse = &.{};
            try p2TcpStartAt(.bind, caller, a, net, lo0, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));

            // start-listen asks tcp_bind again before its OS bind; refused there.
            policy = .{};
            try p2CreateTcpSocket(caller, 0, 0);
            const b = try mem.read(u32, 4);
            try p2TcpStartAt(.bind, caller, b, net, lo0, 16);
            try p2TcpFinishBind(caller, b, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            policy.refuse = &.{.{ .use = .tcp_bind }};
            try p2TcpStartListen(caller, b, 16);
            try p2ExpectErr(mem, 16, 1, .access_denied);
            try std.testing.expectEqual(p2sock.TcpState.bound, (try p2SockOf(ctx, b)).state);
            try policy.expectCalls(&.{ .{ .use = .tcp_bind, .text = "127.0.0.1" }, .{ .use = .tcp_bind, .text = "127.0.0.1" } });

            // tcp_listen refused: asked with the port the OS bind resolved,
            // and the socket that bind made is closed in the same call.
            policy = .{ .refuse = &.{.{ .use = .tcp_listen }} };
            try p2CreateTcpSocket(caller, 0, 0);
            const c = try mem.read(u32, 4);
            try p2TcpStartAt(.bind, caller, c, net, lo0, 16);
            try p2TcpFinishBind(caller, c, 16);
            try p2TcpStartListen(caller, c, 16);
            try p2ExpectErr(mem, 16, 1, .access_denied);
            try std.testing.expectEqual(p2sock.TcpState.bound, (try p2SockOf(ctx, c)).state);
            try policy.expectCalls(&.{ .{ .use = .tcp_bind, .text = "127.0.0.1" }, .{ .use = .tcp_bind, .text = "127.0.0.1" }, .{ .use = .tcp_listen, .text = "127.0.0.1", .port = null } });
            const port = policy.recorded()[2].target.address.getPort();
            ctx.host.network_check = null;
            const nio = try ctx.host.network();
            var probe = p2sock.TcpSocket.create(nio, .ipv4);
            defer probe.deinit(ctx.host.io.?);
            try probe.startConnect(nio, try std.Io.net.IpAddress.parse("127.0.0.1", port));
            try std.testing.expectError(error.ConnectionRefused, probe.finishConnect());
        }
    }.body);
}

test "with a network check set, 0.2 start-connect asks tcp_bind with the wildcard, then tcp_connect, and a refusal reaches no listener" {
    try withP2SockRig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, net: u32) anyerror!void {
            try p2CreateTcpSocket(caller, 0, 0);
            const l = try mem.read(u32, 4);
            try p2TcpStartAt(.bind, caller, l, net, try std.Io.net.IpAddress.parse("127.0.0.1", 0), 16);
            try p2TcpFinishBind(caller, l, 16);
            try p2TcpStartListen(caller, l, 16);
            try p2TcpFinishListen(caller, l, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            const port = (try (try p2SockOf(ctx, l)).localAddress()).getPort();
            const target = try std.Io.net.IpAddress.parse("127.0.0.1", port);

            var policy: wasi_host.TestPolicy = .{ .refuse = &.{.{ .use = .tcp_connect }} };
            ctx.host.network_check = policy.check();
            try p2CreateTcpSocket(caller, 0, 0);
            const a = try mem.read(u32, 4);
            try p2TcpStartAt(.connect, caller, a, net, target, 16);
            try p2ExpectErr(mem, 16, 1, .access_denied);
            try std.testing.expectEqual(p2sock.TcpState.unbound, (try p2SockOf(ctx, a)).state);
            try policy.expectCalls(&.{ .{ .use = .tcp_bind, .text = "0.0.0.0" }, .{ .use = .tcp_connect, .text = "127.0.0.1", .port = port } });

            policy = .{ .refuse = &.{.{ .use = .tcp_bind, .port = 0 }} };
            try p2TcpStartAt(.connect, caller, a, net, target, 16);
            try p2ExpectErr(mem, 16, 1, .access_denied);
            try policy.expectCalls(&.{.{ .use = .tcp_bind, .text = "0.0.0.0" }});
            // A connect completes inside start-connect, so one that got
            // through would be queued for accept now.
            try std.testing.expect(!try (try p2SockOf(ctx, l)).ready(p2sock.POLL_IN));
        }
    }.body);
}

test "with a network check set, a 0.2 accept drops the peers it refuses: would-block when it saw only those, else the next allowed one" {
    try withP2SockRig(struct {
        fn body(caller: *Caller, ctx: *WasiP2Ctx, mem: Memory, net: u32) anyerror!void {
            const io = ctx.host.io.?;
            try p2CreateTcpSocket(caller, 0, 0);
            const l = try mem.read(u32, 4);
            try p2TcpStartAt(.bind, caller, l, net, try std.Io.net.IpAddress.parse("127.0.0.1", 0), 16);
            try p2TcpFinishBind(caller, l, 16);
            try p2TcpStartListen(caller, l, 16);
            try p2TcpFinishListen(caller, l, 16);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 16));
            const target = try (try p2SockOf(ctx, l)).localAddress();

            // The peers connect without a check; their own ports pick the refused ones.
            const nio = try ctx.host.network();
            var peers: [3]p2sock.TcpSocket = undefined;
            var opened: usize = 0;
            defer for (peers[0..opened]) |*p| p.deinit(io);
            const connectPeer = struct {
                fn f(ps: []p2sock.TcpSocket, n: *usize, ni: wasi_host.NetworkIo, t: std.Io.net.IpAddress) !u16 {
                    ps[n.*] = p2sock.TcpSocket.create(ni, .ipv4);
                    n.* += 1;
                    try ps[n.* - 1].startConnect(ni, t);
                    try ps[n.* - 1].finishConnect();
                    return (try ps[n.* - 1].localAddress()).getPort();
                }
            }.f;
            var rules: [2]wasi_host.TestPolicy.Rule = undefined;
            var policy: wasi_host.TestPolicy = .{ .refuse = rules[0..1] };

            // Only a refused peer queued: would-block, the listener is no
            // longer ready, and the peer reads the close.
            rules[0] = .{ .use = .tcp_accept, .port = try connectPeer(&peers, &opened, nio, target) };
            ctx.host.network_check = policy.check();
            try p2WaitReadable(try p2SockOf(ctx, l), io);
            try p2TcpAccept(caller, l, 48);
            try p2ExpectErr(mem, 48, 4, .would_block);
            try std.testing.expect(!try (try p2SockOf(ctx, l)).ready(p2sock.POLL_IN));
            try expectPeerClosed(&peers[0], io);

            // A refused peer, then an allowed one: one accept returns the allowed one.
            ctx.host.network_check = null;
            rules[1] = .{ .use = .tcp_accept, .port = try connectPeer(&peers, &opened, nio, target) };
            const allowed = try connectPeer(&peers, &opened, nio, target);
            policy = .{ .refuse = &rules };
            ctx.host.network_check = policy.check();
            try p2WaitReadable(try p2SockOf(ctx, l), io);
            try p2TcpAccept(caller, l, 48);
            try std.testing.expectEqual(@as(u8, 0), try mem.read(u8, 48));
            try std.testing.expectEqual(allowed, (try (try p2SockOf(ctx, try mem.read(u32, 52))).remoteAddress()).getPort());
            try policy.expectCalls(&.{ .{ .use = .tcp_accept, .text = "127.0.0.1", .port = rules[1].port }, .{ .use = .tcp_accept, .text = "127.0.0.1", .port = allowed } });
            try expectPeerClosed(&peers[1], io);
        }

        /// A refused peer reads end of stream, or a reset, within 2 s.
        fn expectPeerClosed(peer: *p2sock.TcpSocket, io: std.Io) !void {
            try p2WaitReadable(peer, io);
            var buf: [8]u8 = undefined;
            const n = peer.recv(io, &buf) catch |e| switch (e) {
                error.ConnectionResetByPeer => return,
                else => return e,
            };
            try std.testing.expectEqual(@as(usize, 0), n);
        }
    }.body);
}

/// Decode the flattened `ip-socket-address` variant (disc + 11 joined flat
/// params; ipv4 uses p0..p4, ipv6 all 11) into a host `IpAddress`.
fn writeSockErr(mem: Memory, retptr: u32, off: u32, e: anyerror) WasiP2Error!void {
    // A host without `io` is the embedder's fault, not an error-code.
    if (e == error.NoHostIo) return WasiP2Error.NoHostIo;
    try mem.write(retptr, @as(u8, 1));
    try mem.write(retptr + off, @backingInt(p2sock.errorToCode(e)));
}

/// Store a `result<_, error-code>` for a sockets op at `retptr` (disc@0,
/// `wasi:sockets/network` error-code@+1).
fn writeSockUnitResult(mem: Memory, retptr: u32, err: ?anyerror) WasiP2Error!void {
    if (err) |e| return writeSockErr(mem, retptr, 1, e);
    try mem.write(retptr, @as(u8, 0));
}

/// `tcp.start-bind` (self, network, addr-disc, p0..p10, retptr) ->
/// result<_, error-code> (err@+1).
fn p2TcpStartBind(caller: *Caller, self: u32, network: u32, disc: u32, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32, p5: u32, p6: u32, p7: u32, p8: u32, p9: u32, p10: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    _ = try ctx.resources.rep(WasiP2Ctx.NETWORK_RT, network);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const nio = ctxNetwork(ctx) catch |e| return writeSockUnitResult(mem, retptr, e);
    const addr = decodeIpSocketAddress(disc, .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10 }) orelse
        return writeSockUnitResult(mem, retptr, error.InvalidArgument);
    // As in the socket methods, a host without io fails to the embedder
    // before the address is judged.
    _ = nio.io() catch |e| return writeSockUnitResult(mem, retptr, e);
    p2sock.checkTcpBindAddress(addr) catch |e| return writeSockUnitResult(mem, retptr, e);
    sock.startBind(nio, addr) catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.finish-bind` (self, retptr) -> result<_, error-code>.
fn p2TcpFinishBind(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    sock.finishBind() catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.start-connect` (same flat shape as start-bind) -> result<_, error-code>.
fn p2TcpStartConnect(caller: *Caller, self: u32, network: u32, disc: u32, p0: u32, p1: u32, p2: u32, p3: u32, p4: u32, p5: u32, p6: u32, p7: u32, p8: u32, p9: u32, p10: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    _ = try ctx.resources.rep(WasiP2Ctx.NETWORK_RT, network);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const nio = ctxNetwork(ctx) catch |e| return writeSockUnitResult(mem, retptr, e);
    const addr = decodeIpSocketAddress(disc, .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10 }) orelse
        return writeSockUnitResult(mem, retptr, error.InvalidArgument);
    // As in the socket methods, a host without io fails to the embedder
    // before the address is judged.
    _ = nio.io() catch |e| return writeSockUnitResult(mem, retptr, e);
    p2sock.checkTcpRemoteAddress(addr) catch |e| return writeSockUnitResult(mem, retptr, e);
    sock.startConnect(nio, addr) catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.finish-connect` (self, retptr) -> result<(own<input-stream>,
/// own<output-stream>), error-code> (ok in@+4 out@+8; err@+4). Mints the
/// socket-backed stream pair on success.
fn p2TcpFinishConnect(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const rep = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self);
    const sock = try ctxTcpSocket(ctx, rep);
    sock.finishConnect() catch |e| return writeSockErr(mem, retptr, 4, e);
    const in_h = try ctx.resources.new(WasiP2Ctx.SOCK_INPUT_STREAM_RT, rep);
    const out_h = try ctx.resources.new(WasiP2Ctx.SOCK_OUTPUT_STREAM_RT, rep);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, in_h);
    try mem.write(retptr + 8, out_h);
}

/// `tcp.subscribe` (self) -> pollable watching the socket for any activity.
fn p2TcpSubscribe(caller: *Caller, self: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const rep = try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self);
    return ctx.resources.new(WasiP2Ctx.SOCK_POLLABLE_RT, (rep & 0x00FF_FFFF) | (3 << 24));
}

/// `tcp.shutdown` (self, how, retptr) -> result<_, error-code>. `how`:
/// 0 = receive, 1 = send, 2 = both (spec `shutdown-type` ordinals).
fn p2TcpShutdown(caller: *Caller, self: u32, how: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const dir: std.Io.net.ShutdownHow = switch (how) {
        0 => .recv,
        1 => .send,
        else => .both,
    };
    sock.shutdown(try ctxIo(ctx), dir) catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.is-listening` (self) -> bool.
fn p2TcpIsListening(caller: *Caller, self: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    return @intFromBool(sock.state == .listening);
}

/// `tcp.start-listen` (self, retptr) -> result<_, error-code>. The OS
/// socket+bind+listen runs here (ADR-0180 Phase-2 defer-bind divergence).
fn p2TcpStartListen(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const nio = ctxNetwork(ctx) catch |e| return writeSockUnitResult(mem, retptr, e);
    sock.startListen(nio) catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.finish-listen` (self, retptr) -> result<_, error-code>.
fn p2TcpFinishListen(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    sock.finishListen() catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.set-listen-backlog-size` (self, value:u64, retptr) ->
/// result<_, error-code>.
fn p2TcpSetListenBacklog(caller: *Caller, self: u32, value: u64, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    sock.setListenBacklog(value) catch |e| return writeSockUnitResult(mem, retptr, e);
    try writeSockUnitResult(mem, retptr, null);
}

/// `tcp.accept` (self, retptr) -> result<tuple<own<tcp-socket>,
/// own<input-stream>, own<output-stream>>, error-code> (ok handles
/// @+4/+8/+12; err@+4). Registers the accepted connection as a fresh
/// connected tcp-socket resource and mints its socket-backed stream pair
/// (the finish-connect shape).
fn p2TcpAccept(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const accepted = sock.accept(try ctxIo(ctx), ctx.host) catch |e| return writeSockErr(mem, retptr, 4, e);
    // NOTE: append AFTER the last `sock` deref — it may move the list.
    const idx: u32 = @intCast(ctx.tcp_sockets.items.len);
    ctx.tcp_sockets.append(ctx.alloc, accepted) catch return WasiP2Error.OutOfMemory;
    const sock_h = try ctx.resources.new(WasiP2Ctx.TCP_SOCKET_RT, idx);
    const in_h = try ctx.resources.new(WasiP2Ctx.SOCK_INPUT_STREAM_RT, idx);
    const out_h = try ctx.resources.new(WasiP2Ctx.SOCK_OUTPUT_STREAM_RT, idx);
    try mem.write(retptr, @as(u8, 0));
    try mem.write(retptr + 4, sock_h);
    try mem.write(retptr + 8, in_h);
    try mem.write(retptr + 12, out_h);
}

/// Store a `result<ip-socket-address, error-code>` at `retptr` per the
/// canonical ABI in-memory layout: result disc@0, payload@+4; the
/// ip-socket-address variant disc@+4, case record@+8 (ipv4: port:u16@8,
/// addr bytes@10..14; ipv6: port:u16@8, flow:u32@12, segments 8*u16
/// @16..32, scope-id:u32@32).
fn p2TcpLocalAddress(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const addr = sock.localAddress() catch |e| return writeSockErr(mem, retptr, 4, e);
    try writeIpSocketAddressResult(mem, retptr, addr);
}

/// `tcp.remote-address` (self, retptr) -> result<ip-socket-address, error-code>.
fn p2TcpRemoteAddress(caller: *Caller, self: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const mem = try ctxMemory(caller);
    const sock = try ctxTcpSocket(ctx, try ctx.resources.rep(WasiP2Ctx.TCP_SOCKET_RT, self));
    const addr = sock.remoteAddress() catch |e| return writeSockErr(mem, retptr, 4, e);
    try writeIpSocketAddressResult(mem, retptr, addr);
}

// -- not-supported stubs (ADR-0180 phased scope): the spec's TYPED signal --
// Each writes result.err(not-supported) at the shape's err-payload offset.

fn sockStubWriteErr(caller: *Caller, retptr: u32, comptime off: u32) WasiP2Error!void {
    const mem = try ctxMemory(caller);
    try mem.write(retptr, @as(u8, 1));
    try mem.write(retptr + off, @backingInt(p2sock.ErrorCode.not_supported));
}

fn p2SockStubUnit2(caller: *Caller, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 1);
}
fn p2SockStubUnit3i(caller: *Caller, _: u32, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 1);
}
fn p2SockStubUnit3l(caller: *Caller, _: u32, _: u64, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 1);
}
fn p2SockStubUnit15(caller: *Caller, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 1);
}
fn p2SockStubVal1(caller: *Caller, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 1);
}
fn p2SockStubVal4(caller: *Caller, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 4);
}
fn p2SockStubVal8(caller: *Caller, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 8);
}
fn p2SockStubVal15_4(caller: *Caller, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 4);
}
fn p2SockStubResolve(caller: *Caller, _: u32, _: u32, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 4);
}
fn p2SockStubRecv(caller: *Caller, _: u32, _: u64, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 4);
}
fn p2SockStubSend(caller: *Caller, _: u32, _: u32, _: u32, retptr: u32) WasiP2Error!void {
    return sockStubWriteErr(caller, retptr, 8);
}
/// `[method]descriptor.get-flags` not-supported stub (rust-std links it; a
/// CLI/TCP guest never calls it) — err(unsupported), the FILESYSTEM
/// error-code ordinal, at payload offset 1.
fn p2FsStubGetFlags(caller: *Caller, _: u32, retptr: u32) WasiP2Error!void {
    const mem = try ctxMemory(caller);
    try mem.write(retptr, @as(u8, 1));
    try mem.write(retptr + 1, @backingInt(adapter.P2ErrorCode.unsupported));
}

/// `wasi:filesystem/types` `filesystem-error-code(err: borrow<error>)` ->
/// option<error-code>, lowered as (err_handle, retptr). This host never
/// creates an `error` resource carrying a filesystem error (stream failures
/// answer `stream-error::closed`), so the honest answer is `none`: option
/// discriminant 0 at `retptr`. The wasi_snapshot_preview1 adapter imports
/// this to translate `last-operation-failed`; without the row an adapted
/// component does not link at all.
fn p2FilesystemErrorCode(caller: *Caller, _: u32, retptr: u32) WasiP2Error!void {
    const mem = try ctxMemory(caller);
    try mem.write(retptr, @as(u8, 0));
}

/// Store a `result<metadata-hash-value{lower: u64, upper: u64}, error-code>`
/// at `retptr` (disc@0, the align-8 record at +8, error-code at +8 on the
/// err arm). The hash itself is `ctx_mod.metadataHash`, the same derivation
/// the 0.3 host writes, so a guest sees one identity per object across gens.
fn writeMetadataHashResult(mem: Memory, retptr: u32, r: FilestatResult) WasiP2Error!void {
    switch (r) {
        .ok => |fs| {
            const hv = ctx_mod.metadataHash(fs);
            try mem.write(retptr, @as(u8, 0));
            try mem.write(retptr + 8, hv[0]);
            try mem.write(retptr + 16, hv[1]);
        },
        .err => |errno| try writeP1Err(mem, retptr, 8, errno),
    }
}

/// `wasi:filesystem/types` `[method]descriptor.metadata-hash` (self, retptr):
/// hash the fd's P1 filestat. wasi-libc's fstat() reads st_ino from this.
fn p2DescriptorMetadataHash(caller: *Caller, self_handle: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const fd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeMetadataHashResult(mem, retptr, try descriptorFilestat(ctx, mem, fd));
}

/// `wasi:filesystem/types` `[method]descriptor.metadata-hash-at` (self,
/// path_flags, path_ptr, path_len, retptr): the path form, via P1
/// `path_filestat_get` with the same symlink-follow bit as `stat-at`.
/// wasi-libc's stat() and readdir() read st_ino / d_ino from this.
fn p2DescriptorMetadataHashAt(caller: *Caller, self_handle: u32, path_flags: u32, path_ptr: u32, path_len: u32, retptr: u32) WasiP2Error!void {
    const ctx = caller.data(WasiP2Ctx);
    const dirfd: wasi_p1.Fd = @intCast(try ctx.resources.rep(WasiP2Ctx.DESCRIPTOR_RT, self_handle));
    const mem = try ctxMemory(caller);
    try writeMetadataHashResult(mem, retptr, try pathFilestat(ctx, mem, dirfd, path_flags, path_ptr, path_len));
}

fn p2SockStubSubscribe(caller: *Caller, _: u32) WasiP2Error!u32 {
    const ctx = caller.data(WasiP2Ctx);
    return ctx.resources.new(WasiP2Ctx.POLLABLE_RT, 0);
}

/// Bind the trampoline for `op` under the core import `name` in namespace
/// `module`. The name is whatever the core module imports; the trampoline is
/// chosen by the classified `op`, not by the name.
fn defineClassifiedFunc(lk: *Linker, module: []const u8, name: []const u8, op: adapter.P2Op, ctx: *WasiP2Ctx) !void {
    switch (op) {
        .cli_get_stdout => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!u32, p2GetStdout, mapGuestFault),
        .cli_get_stderr => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!u32, p2GetStderr, mapGuestFault),
        .cli_stdout_write_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2StdoutWriteViaStream, mapGuestFault),
        .cli_stderr_write_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2StderrWriteViaStream, mapGuestFault),
        .cli_stdin_read_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2StdinReadViaStream, mapGuestFault),
        .out_stream_write, .out_stream_blocking_write_and_flush => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2OutStreamWrite, mapGuestFault),
        // Any classified `canon resource.drop` (classifyCoreExport returns
        // out_stream_drop for all) routes to the generic drop — correct for both
        // output-stream and descriptor handles (both rep = a P1 fd).
        .out_stream_drop, .fs_descriptor_drop, .in_stream_drop => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2ResourceDrop, mapGuestFault),
        .cli_get_stdin => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!u32, p2GetStdin, mapGuestFault),
        .in_stream_read => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2InStreamRead, mapGuestFault),
        .in_stream_blocking_read => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2InStreamBlockingRead, mapGuestFault),
        .fs_descriptor_write => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u64, u32) WasiP2Error!void, p2DescriptorWrite, mapGuestFault),
        .fs_get_directories => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2GetDirectories, mapGuestFault),
        .fs_descriptor_open_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorOpenAt, mapGuestFault),
        .cli_exit => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2Exit, mapGuestFault),
        .cli_exit_with_code => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2ExitWithCode, mapGuestFault),
        // The async wait funcs under a SYNC lower: the call blocks in the host.
        .clocks_wait_until => try defineMapped(lk, module, name, ctx, fn (*Caller, i64) WasiP2Error!void, p2WaitUntilSync, mapGuestFault),
        .clocks_wait_for => try defineMapped(lk, module, name, ctx, fn (*Caller, i64) WasiP2Error!void, p2WaitForSync, mapGuestFault),
        .clocks_monotonic_now => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!i64, p2MonotonicNow, mapGuestFault),
        .clocks_wall_now => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2WallNow, mapGuestFault),
        .clocks_system_now => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2SystemNow, mapGuestFault),
        .clocks_system_get_resolution => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!i64, p2SystemGetResolution, mapGuestFault),
        .clocks_monotonic_get_resolution => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!i64, p2MonotonicGetResolution, mapGuestFault),
        .clocks_wall_resolution => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2WallResolution, mapGuestFault),
        // insecure shares the secure handler: identical signature, and the host's
        // secure fill over-satisfies the insecure contract (no separate RNG state).
        .random_get_bytes, .random_insecure_get_bytes => try defineMapped(lk, module, name, ctx, fn (*Caller, u64, u32) WasiP2Error!void, p2RandomGetBytes, mapGuestFault),
        .out_stream_blocking_flush => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2OutStreamFlush, mapGuestFault),
        .fs_descriptor_read => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u64, u32) WasiP2Error!void, p2DescriptorRead, mapGuestFault),
        .fs_descriptor_sync => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorSync, mapGuestFault),
        .fs_descriptor_stat => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorStat, mapGuestFault),
        .fs_descriptor_get_type => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorGetType, mapGuestFault),
        .poll_pollable_ready => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2PollableReady, mapGuestFault),
        .poll_pollable_block => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2PollableBlock, mapGuestFault),
        .poll_poll => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, p2Poll, mapGuestFault),
        .in_stream_subscribe, .out_stream_subscribe => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2Subscribe, mapGuestFault),
        .clocks_subscribe_instant => try defineMapped(lk, module, name, ctx, fn (*Caller, u64) WasiP2Error!u32, p2SubscribeInstant, mapGuestFault),
        .clocks_subscribe_duration => try defineMapped(lk, module, name, ctx, fn (*Caller, u64) WasiP2Error!u32, p2SubscribeDuration, mapGuestFault),
        .cli_get_environment => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2GetEnvironment, mapGuestFault),
        .cli_get_arguments => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2GetArguments, mapGuestFault),
        .cli_initial_cwd => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2ReturnNone, mapGuestFault),
        .cli_get_terminal_stdin => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2GetTerminal(.stdin), mapGuestFault),
        .cli_get_terminal_stdout => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2GetTerminal(.stdout), mapGuestFault),
        .cli_get_terminal_stderr => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2GetTerminal(.stderr), mapGuestFault),
        .out_stream_check_write => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2CheckWrite, mapGuestFault),
        .random_get_u64, .random_insecure_get_u64 => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!i64, p2RandomGetU64, mapGuestFault),
        .random_insecure_seed => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2RandomInsecureSeed, mapGuestFault),
        .fs_descriptor_stat_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorStatAt, mapGuestFault),
        .fs_descriptor_create_directory_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorCreateDirectoryAt, mapGuestFault),
        .fs_descriptor_remove_directory_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorRemoveDirectoryAt, mapGuestFault),
        .fs_descriptor_unlink_file_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorUnlinkFileAt, mapGuestFault),
        .fs_descriptor_rename_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorRenameAt, mapGuestFault),
        .fs_descriptor_link_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorLinkAt, mapGuestFault),
        .fs_descriptor_symlink_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorSymlinkAt, mapGuestFault),
        .fs_descriptor_sync_data => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorSyncData, mapGuestFault),
        .fs_descriptor_readlink_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorReadlinkAt, mapGuestFault),
        .fs_descriptor_read_directory => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorReadDirectory, mapGuestFault),
        .fs_dir_entry_stream_read => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DirEntryStreamReadEntry, mapGuestFault),
        .fs_dir_entry_stream_drop => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2ResourceDrop, mapGuestFault),
        .io_resource_drop => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2ResourceDrop, mapGuestFault),
        // The wasi:{filesystem,sockets,http}@0.3.0 arms live with the P3 host
        // layer (ADR-0207 registerP3Arms); listing the tags here keeps the
        // switch compile-time exhaustive — a new P3 op fails HERE, loudly.
        .fs3_advise, .fs3_append_via_stream, .fs3_create_directory_at, .fs3_get_flags, .fs3_get_type, .fs3_is_same_object, .fs3_link_at, .fs3_metadata_hash, .fs3_metadata_hash_at, .fs3_open_at, .fs3_read_directory, .fs3_read_via_stream, .fs3_readlink_at, .fs3_remove_directory_at, .fs3_rename_at, .fs3_set_size, .fs3_set_times, .fs3_set_times_at, .fs3_stat, .fs3_stat_at, .fs3_symlink_at, .fs3_sync, .fs3_sync_data, .fs3_unlink_file_at, .fs3_write_via_stream, .http3_client_send, .http3_fields_append, .http3_fields_clone, .http3_fields_copy_all, .http3_fields_delete, .http3_fields_from_list, .http3_fields_get, .http3_fields_get_and_delete, .http3_fields_has, .http3_fields_new, .http3_fields_set, .http3_reqopts_between_bytes_get, .http3_reqopts_between_bytes_set, .http3_reqopts_clone, .http3_reqopts_connect_get, .http3_reqopts_connect_set, .http3_reqopts_first_byte_get, .http3_reqopts_first_byte_set, .http3_reqopts_new, .http3_request_consume_body, .http3_request_get_authority, .http3_request_get_headers, .http3_request_get_method, .http3_request_get_options, .http3_request_get_pwq, .http3_request_get_scheme, .http3_request_new, .http3_request_set_authority, .http3_request_set_method, .http3_request_set_pwq, .http3_request_set_scheme, .http3_response_consume_body, .http3_response_get_headers, .http3_response_get_status, .http3_response_new, .http3_response_set_status, .sock3_resolve_addresses, .sock3_tcp_bind, .sock3_tcp_connect, .sock3_tcp_create, .sock3_tcp_family, .sock3_tcp_hop_get, .sock3_tcp_hop_set, .sock3_tcp_is_listening, .sock3_tcp_ka_count_get, .sock3_tcp_ka_count_set, .sock3_tcp_ka_enabled_get, .sock3_tcp_ka_enabled_set, .sock3_tcp_ka_idle_get, .sock3_tcp_ka_idle_set, .sock3_tcp_ka_interval_get, .sock3_tcp_ka_interval_set, .sock3_tcp_listen, .sock3_tcp_local_addr, .sock3_tcp_rcvbuf_get, .sock3_tcp_rcvbuf_set, .sock3_tcp_receive, .sock3_tcp_remote_addr, .sock3_tcp_send, .sock3_tcp_set_backlog, .sock3_tcp_sndbuf_get, .sock3_tcp_sndbuf_set, .sock3_udp_bind, .sock3_udp_connect, .sock3_udp_create, .sock3_udp_disconnect, .sock3_udp_family, .sock3_udp_hop_get, .sock3_udp_hop_set, .sock3_udp_local_addr, .sock3_udp_rcvbuf_get, .sock3_udp_rcvbuf_set, .sock3_udp_receive, .sock3_udp_remote_addr, .sock3_udp_send, .sock3_udp_sndbuf_get, .sock3_udp_sndbuf_set => {
            if (try p3h.registerP3Arms(lk, module, name, op, ctx)) return;
            return error.UnsupportedWasiImport;
        },
        .http2_fields_from_list, .http2_fields_set, .http2_fields_delete, .http2_fields_append, .http2_outgoing_request_new, .http2_outgoing_request_body, .http2_reqopts_connect_set, .http2_reqopts_first_byte_set, .http2_reqopts_between_bytes_set, .http2_outgoing_body_write, .http2_outgoing_body_finish, .http2_handle, .http2_future_subscribe, .http2_future_response_get, .http2_incoming_response_consume, .http2_incoming_body_stream, .http2_incoming_body_finish, .http2_future_trailers_get, .http2_http_error_code => try p2http.defineHttp2Op(lk, module, name, op, ctx),
        .fs_read_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2DescriptorReadViaStream, mapGuestFault),
        .fs_write_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2DescriptorWriteViaStream, mapGuestFault),
        .fs_append_via_stream => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorAppendViaStream, mapGuestFault),
        .fs_stub_get_flags => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2FsStubGetFlags, mapGuestFault),
        .fs_filesystem_error_code => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2FilesystemErrorCode, mapGuestFault),
        .fs_descriptor_metadata_hash => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2DescriptorMetadataHash, mapGuestFault),
        .fs_descriptor_metadata_hash_at => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32) WasiP2Error!void, p2DescriptorMetadataHashAt, mapGuestFault),
        .sock_instance_network => try defineMapped(lk, module, name, ctx, fn (*Caller) WasiP2Error!u32, p2InstanceNetwork, mapGuestFault),
        .sock_create_tcp => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2CreateTcpSocket, mapGuestFault),
        .sock_tcp_start_bind => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2TcpStartBind, mapGuestFault),
        .sock_tcp_finish_bind => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpFinishBind, mapGuestFault),
        .sock_tcp_start_connect => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2TcpStartConnect, mapGuestFault),
        .sock_tcp_finish_connect => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpFinishConnect, mapGuestFault),
        .sock_tcp_subscribe => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2TcpSubscribe, mapGuestFault),
        .sock_tcp_shutdown => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, p2TcpShutdown, mapGuestFault),
        .sock_tcp_is_listening => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2TcpIsListening, mapGuestFault),
        .sock_tcp_start_listen => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpStartListen, mapGuestFault),
        .sock_tcp_finish_listen => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpFinishListen, mapGuestFault),
        .sock_tcp_accept => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpAccept, mapGuestFault),
        .sock_tcp_local_address => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpLocalAddress, mapGuestFault),
        .sock_tcp_remote_address => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2TcpRemoteAddress, mapGuestFault),
        .sock_tcp_set_backlog => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2TcpSetListenBacklog, mapGuestFault),
        .sock_tcp_drop => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!void, p2ResourceDrop, mapGuestFault),
        .sock_stub_unit2 => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2SockStubUnit2, mapGuestFault),
        .sock_stub_unit3i => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32) WasiP2Error!void, p2SockStubUnit3i, mapGuestFault),
        .sock_stub_unit3l => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2SockStubUnit3l, mapGuestFault),
        .sock_stub_unit15 => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2SockStubUnit15, mapGuestFault),
        .sock_stub_val1 => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2SockStubVal1, mapGuestFault),
        .sock_stub_val4 => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2SockStubVal4, mapGuestFault),
        .sock_stub_val8 => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2SockStubVal8, mapGuestFault),
        .sock_stub_val15_4 => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) WasiP2Error!void, p2SockStubVal15_4, mapGuestFault),
        .sock_stub_resolve => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2SockStubResolve, mapGuestFault),
        .sock_stub_recv => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u64, u32) WasiP2Error!void, p2SockStubRecv, mapGuestFault),
        .sock_stub_send => try defineMapped(lk, module, name, ctx, fn (*Caller, u32, u32, u32, u32) WasiP2Error!void, p2SockStubSend, mapGuestFault),
        .sock_stub_subscribe => try defineMapped(lk, module, name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2SockStubSubscribe, mapGuestFault),
    }
}

/// The Nth `.core_module` section body in a decoded component.
fn nthCoreModule(decoded: *const decode.Component, n: u32) ?[]const u8 {
    var i: u32 = 0;
    for (decoded.sections.items) |sec| {
        if (sec.id != .core_module) continue;
        if (i == n) return sec.body;
        i += 1;
    }
    return null;
}

const CommandEntry = struct { lift: ctypes.Lift, has_result: bool };

/// The command entry under `zwasm run` (ADR-0230): `wasi:cli/run@<gen>#run`
/// by name, the highest generation first, else a top-level func export `run`,
/// whatever else the component lifts. Its own lift says sync or async.
fn commandEntry(alloc: Allocator, info: *const ctypes.TypeInfo) Allocator.Error!?CommandEntry {
    const prefix = "wasi:cli/run@";
    for ([_]ctypes.WasiGen{ .p3, .p2 }) |gen| {
        for (info.exports.items) |e| {
            if (std.meta.activeTag(e.sort) != .instance or !std.mem.startsWith(u8, e.name, prefix)) continue;
            if (ctypes.parseWasiGen(e.name[prefix.len..]) != gen) continue;
            const path = try alloc.print("{s}#run", .{e.name});
            defer alloc.free(path);
            return .{ .lift = info.exportedLift(path) orelse return null, .has_result = true };
        }
    }
    // A top-level `run` stands in for `wasi:cli/run`'s `func() -> result`, so
    // it is the entry only as that or `func()`; any other shape is `--invoke`'s.
    const ft = info.resolveFuncType("run") orelse return null;
    if (ft.params.len != 0) return null;
    if (ft.result) |r| if (!isBareResult(info, r)) return null;
    return .{ .lift = info.exportedLift("run") orelse return null, .has_result = ft.result != null };
}

/// `result` with neither an `ok` nor an `err` payload.
fn isBareResult(info: *const ctypes.TypeInfo, v: ctypes.ValType) bool {
    if (v != .type_index or v.type_index >= info.type_space.items.len) return false;
    return switch (info.type_space.items[v.type_index]) {
        .def => |d| switch (info.deftypes.items[d]) {
            .result => |rt| rt.ok == null and rt.err == null,
            else => false,
        },
        .named => false,
    };
}

// ============================================================
// General component instantiation engine (ADR-0175)
// ============================================================
//
// A component's core-instance index space is built in definition order
// (each `.instantiate`'s `with` args reference earlier instances). A guest
// instance is a real `*Instance`; a synthetic (`.inline_exports`) instance is a
// name→`Def` table where `Def` is a host WASI trampoline, a re-exported guest
// func, or a re-exported guest table. This subsumes the hand-authored fixtures
// (main + libc + host-wasi inline_exports) AND real wit-bindgen output (a
// `$shim` guest module exporting `call_indirect` trampolines + a table, the
// memory-needing lowers materialised as host funcs, and a `$fixup` whose active
// `elem` fills the shim table — built like any other instance).

/// What a synthetic instance's export resolves to when poured into an importer.
const Def = union(enum) {
    host_op: adapter.P2Op,
    guest_func: struct { inst: *Instance, name: []const u8 },
    guest_table: struct { inst: *Instance, name: []const u8 },
    /// A guest memory re-exported by a synthetic instance (wit-component's
    /// `$env` passes main's `memory` to the preview1 adapter).
    guest_memory: struct { inst: *Instance, name: []const u8 },
    /// A synthesized `canon resource.new/drop/rep` builtin for a
    /// GUEST-defined resource (D-322); `type_index` keys the handle table.
    resource_builtin: struct { kind: ResourceBuiltinKind, type_index: u32 },
    /// `canon task.return` (WASI 0.3, ADR-0189 ζ2): the async task's
    /// result-delivery import; the trampoline records the value in
    /// `WasiP2Ctx.task_return`.
    task_return_builtin,
    /// `canon task.return` whose result flattens to >1 core param (e.g. the
    /// http handler's result<own<response>, error-code> = 8): bound via
    /// `defineFuncRaw` with the exact flat signature; the trampoline records
    /// disc + payload.
    task_return_raw: []const zir_mod.ValType,
    /// A `canon stream.*`/`future.*` builtin (WASI 0.3, ADR-0189 ζ2). `op`
    /// selects the trampoline; `type_index` is the stream/future type. Slice 2
    /// wires `stream.new`/`future.new`; the rest are a later slice.
    async_builtin: struct { op: ctypes.StreamFutureOp, type_index: u32, elem_size: u32 = 1 },
    /// A `canon waitable-set.new/join/poll/drop` builtin (WASI 0.3, ADR-0190
    /// E2b + ADR-0205 phase A) on the per-task `WaitableSetTable`. `wait`
    /// stays rejected (stackless: a guest blocks via the callback WAIT return).
    waitable_set_builtin: ctypes.WaitableSetOp,
    /// An ASYNC-lowered host import (`canon lower ... async`, ADR-0205 phase
    /// A): the trampoline returns the packed subtask status. Only ops with a
    /// genuine async host path bind here; the rest are async-EAGER via their
    /// sync trampolines (D5) or rejected until their phase lands.
    host_op_async: adapter.P2Op,
    /// A `canon context.{get,set}` builtin over `WasiP2Ctx.task_context`.
    context_builtin: struct { is_set: bool, slot: ctypes.ContextSlot },
    /// `canon task.cancel` / `subtask.{cancel,drop}` / `thread.yield` (ADR-0205
    /// phase A): linkable; unimplemented ones fail loudly at CALL time.
    async_support_builtin: AsyncSupportOp,
};

const AsyncSupportOp = enum { task_cancel, subtask_cancel, subtask_drop, thread_yield };

/// Per-definition context for a synthesized async builtin (mirrors
/// `ResourceBuiltinCtx`): the heap-stable ctx + the stream/future type index.
const ResourceBuiltinKind = enum { new, drop, rep };

fn isGuestResourceType(info: *const ctypes.TypeInfo, ti: u32) bool {
    if (ti >= info.type_space.items.len) return false;
    return switch (info.type_space.items[ti]) {
        .def => |d| info.deftypes.items[d] == .resource,
        .named => false,
    };
}
/// D-335: lowered byte size of a `stream<T>`/`future<T>`'s element type `T`,
/// for typed multi-byte marshalling. Returns 1 (byte semantics) for a
/// payload-less stream/future, a non-stream `type_index`, or any resolution
/// failure. `arena` (the build's synth_arena) owns any compound CanonType.
fn streamElemByteSize(arena: Allocator, info: *const ctypes.TypeInfo, type_index: u32) u32 {
    const resolved = canon.resolveTypeIndex(arena, info, type_index) catch return 1;
    const payload: ?ctypes.ValType = switch (resolved.dt) {
        .stream => |s| s.payload,
        .future => |f| f.payload,
        else => return 1,
    };
    const p = payload orelse return 1;
    const ct = canon.canonTypeFromDecoded(arena, info, p) catch return 1;
    const sz = canon.sizeOf(ct);
    return if (sz == 0) 1 else @intCast(sz);
}

/// Bind the lowers' realloc (see `component_lower_realloc.zig`) as the
/// trampolines' result allocator, once every core instance is built. A ref
/// that does not land on a guest instance is refused, not skipped.
fn bindLowerRealloc(ctx: *WasiP2Ctx, binding: lower_realloc.Binding, built: []const ?Built) lower_realloc.Error!void {
    const ref = binding.ref orelse return;
    if (ref.instance >= built.len) return lower_realloc.Error.UnsupportedLowerRealloc;
    switch (built[ref.instance] orelse return lower_realloc.Error.UnsupportedLowerRealloc) {
        .guest => |gi| {
            ctx.lower_realloc_instance = gi;
            ctx.lower_realloc_name = ref.name;
        },
        .synthetic => return lower_realloc.Error.UnsupportedLowerRealloc,
    }
}

const SynthExport = struct { name: []const u8, def: Def };
const Built = union(enum) { guest: *Instance, synthetic: []const SynthExport };

/// Resolve one `core:inlineexport` to the `Def` an importer should bind, or
/// null when it is not a host-relevant export (skipped). `built` holds the
/// already-constructed earlier instances (aliases only reference those).
fn synthDef(arena: Allocator, info: *const ctypes.TypeInfo, built: []const ?Built, ex: ctypes.CoreInlineExport) !?Def {
    switch (ex.sort) {
        .func => switch (info.coreFunc(ex.index) orelse return null) {
            .lower => |l| {
                const ref = info.resolveComponentImport(l.func) orelse return null;
                const op = adapter.classifyImport(ref.interface, ref.func, ref.gen) orelse return error.UnsupportedWasiImport;
                if (l.opts.is_async) return .{ .host_op_async = op };
                return .{ .host_op = op };
            },
            .resource_new => |ti| return .{ .resource_builtin = .{ .kind = .new, .type_index = ti } },
            .resource_rep => |ti| return .{ .resource_builtin = .{ .kind = .rep, .type_index = ti } },
            // A drop of a GUEST-defined resource goes through its own handle
            // table (+ dtor); drops of imported host resources keep the
            // generic stream-drop route.
            .resource_drop => |ti| {
                if (isGuestResourceType(info, ti)) return .{ .resource_builtin = .{ .kind = .drop, .type_index = ti } };
                return .{ .host_op = .out_stream_drop };
            },
            // task.return (CM-async) is satisfied by the P3 runner's host
            // builtin (ADR-0189 ζ2); it records the task's delivered result.
            // A result flattening to >1 core param (payload-carrying variants
            // like the http handler's result<own<response>, error-code>)
            // takes the raw-signature route (ADR-0205 D-3).
            .task_return => |tr| {
                if (tr.result) |vt| {
                    var flat_types: std.ArrayList(canon.CoreType) = .empty;
                    const ct = canon.canonTypeFromDecoded(arena, info, vt) catch return .task_return_builtin;
                    canon.flattenType(arena, ct, &flat_types) catch return .task_return_builtin;
                    if (flat_types.items.len > 1) {
                        const params = try arena.alloc(zir_mod.ValType, flat_types.items.len);
                        for (flat_types.items, 0..) |ft, i| params[i] = switch (ft) {
                            .i32 => .i32,
                            .i64 => .i64,
                            .f32 => .f32,
                            .f64 => .f64,
                        };
                        return .{ .task_return_raw = params };
                    }
                }
                return .task_return_builtin;
            },
            // waitable-set.new/join/poll/drop are host-wired (ADR-0190 E2b +
            // ADR-0205 phase A); `wait` is the stackful path (zwasm stackless
            // re-enters via the callback WAIT return, not a guest wait call).
            .waitable_set => |ws| switch (ws.op) {
                .new, .join, .poll, .drop => return .{ .waitable_set_builtin = ws.op },
                .wait => return error.UnsupportedWasiImport,
            },
            .task_cancel => return .{ .async_support_builtin = .task_cancel },
            .subtask_cancel => return .{ .async_support_builtin = .subtask_cancel },
            .subtask_drop => return .{ .async_support_builtin = .subtask_drop },
            .context_get => |cg| return .{ .context_builtin = .{ .is_set = false, .slot = cg } },
            .context_set => |cs| return .{ .context_builtin = .{ .is_set = true, .slot = cs } },
            .thread_yield => return .{ .async_support_builtin = .thread_yield },
            // stream.new/future.new are wired (ADR-0189 ζ2 Slice 2); the rest of
            // the stream/future builtins (read/write/cancel/drop) land in a later
            // slice — fail loudly rather than silently mis-bind until then.
            // all stream/future builtins are now host-satisfied (ADR-0189 ζ2);
            // a guest-to-guest read/write COMPLETION still needs a peer (Unit E).
            // D-335: `type_index` is the `stream<T>`/`future<T>` TYPE; resolve
            // its payload T's lowered byte size for typed multi-byte marshalling
            // (default 1 = payload-less / u8 / unresolvable).
            .stream_future => |sf| return .{ .async_builtin = .{ .op = sf.op, .type_index = sf.type_index, .elem_size = streamElemByteSize(arena, info, sf.type_index) } },
            .alias => |t| switch (t) {
                .core_export => |ce| {
                    const prov = built[ce.instance] orelse return error.ImportUnsatisfied;
                    switch (prov) {
                        .guest => |gi| return .{ .guest_func = .{ .inst = gi, .name = ce.name } },
                        .synthetic => |se| {
                            for (se) |e| if (std.mem.eql(u8, e.name, ce.name)) return e.def;
                            return null;
                        },
                    }
                },
                else => return null,
            },
        },
        .table => {
            const ref = info.resolveCoreTableExport(ex.index) orelse return null;
            const prov = built[ref.instance] orelse return error.ImportUnsatisfied;
            return switch (prov) {
                .guest => |gi| .{ .guest_table = .{ .inst = gi, .name = ref.name } },
                .synthetic => null,
            };
        },
        .memory => {
            const ref = info.resolveCoreMemoryExport(ex.index) orelse return null;
            const prov = built[ref.instance] orelse return error.ImportUnsatisfied;
            return switch (prov) {
                .guest => |gi| .{ .guest_memory = .{ .inst = gi, .name = ref.name } },
                .synthetic => |se| {
                    for (se) |e| if (std.mem.eql(u8, e.name, ref.name)) return e.def;
                    return null;
                },
            };
        },
        else => return null, // global inline exports: not yet needed
    }
}

/// `canon resource.new` for a guest-defined resource: store the rep, mint
/// an OWN handle in the component's guest table.
/// Pour one synthetic export into `lk` under namespace `ns` as import `e.name`.
fn defineSynth(lk: *Linker, ns: []const u8, e: SynthExport, ctx: *WasiP2Ctx) !void {
    switch (e.def) {
        .host_op => |op| try defineClassifiedFunc(lk, ns, e.name, op, ctx),
        .resource_builtin => |rb| {
            const rbc = try ctx.alloc.create(ResourceBuiltinCtx);
            errdefer ctx.alloc.destroy(rbc);
            rbc.* = .{ .ctx = ctx, .type_index = rb.type_index };
            try ctx.rb_ctxs.append(ctx.alloc, rbc);
            switch (rb.kind) {
                .new => try defineMapped(lk, ns, e.name, @ptrCast(rbc), fn (*Caller, u32) WasiP2Error!u32, p2GuestResourceNew, mapGuestFault),
                .drop => try defineMapped(lk, ns, e.name, @ptrCast(rbc), fn (*Caller, u32) WasiP2Error!void, p2GuestResourceDrop, mapGuestFault),
                .rep => try linker_mod.defineInstanceBuiltin(lk, ns, e.name, @ptrCast(rbc), fn (*Caller, u32) WasiP2Error!u32, p2GuestResourceRep, mapGuestFault),
            }
        },
        .task_return_builtin => try defineMapped(lk, ns, e.name, ctx, fn (*Caller, i32) WasiP2Error!void, p2TaskReturn, mapGuestFault),
        .task_return_raw => |params| try defineRawMapped(lk, ns, e.name, @ptrCast(ctx), params, &.{}, p2TaskReturnRaw, mapGuestFault),
        .waitable_set_builtin => |op| switch (op) {
            .new => try defineMapped(lk, ns, e.name, ctx, fn (*Caller) WasiP2Error!u32, p2WaitableSetNew, mapGuestFault),
            .join => try defineMapped(lk, ns, e.name, ctx, fn (*Caller, u32, u32) WasiP2Error!void, p2WaitableJoin, mapGuestFault),
            .poll => try defineMapped(lk, ns, e.name, ctx, fn (*Caller, u32, u32) WasiP2Error!u32, p2WaitableSetPoll, mapGuestFault),
            .drop => try defineMapped(lk, ns, e.name, ctx, fn (*Caller, u32) WasiP2Error!void, p2WaitableSetDrop, mapGuestFault),
            .wait => unreachable, // synthDef rejects it
        },
        .host_op_async => |op| try p3h.defineAsyncLoweredOp(lk, ns, e.name, op, ctx),
        .context_builtin => |cb| {
            if (cb.slot.slot >= 2) return error.UnsupportedWasiImport; // spec ContextLocalStorage bound
            const cbc = try ctx.alloc.create(ContextBuiltinCtx);
            errdefer ctx.alloc.destroy(cbc);
            cbc.* = .{ .ctx = ctx, .slot = cb.slot.slot };
            try ctx.cb_ctxs.append(ctx.alloc, cbc);
            if (cb.is_set) {
                if (cb.slot.is_i64) {
                    try linker_mod.defineInstanceBuiltin(lk, ns, e.name, @ptrCast(cbc), fn (*Caller, i64) WasiP2Error!void, p2ContextSet64, mapGuestFault);
                } else {
                    try linker_mod.defineInstanceBuiltin(lk, ns, e.name, @ptrCast(cbc), fn (*Caller, u32) WasiP2Error!void, p2ContextSet32, mapGuestFault);
                }
            } else {
                if (cb.slot.is_i64) {
                    try linker_mod.defineInstanceBuiltin(lk, ns, e.name, @ptrCast(cbc), fn (*Caller) WasiP2Error!i64, p2ContextGet64, mapGuestFault);
                } else {
                    try linker_mod.defineInstanceBuiltin(lk, ns, e.name, @ptrCast(cbc), fn (*Caller) WasiP2Error!u32, p2ContextGet32, mapGuestFault);
                }
            }
        },
        .async_support_builtin => |op| switch (op) {
            .task_cancel => try defineMapped(lk, ns, e.name, ctx, fn (*Caller) WasiP2Error!void, p2TaskCancel, mapGuestFault),
            .subtask_cancel => try defineMapped(lk, ns, e.name, ctx, fn (*Caller, u32) WasiP2Error!u32, p2SubtaskCancel, mapGuestFault),
            .subtask_drop => try defineMapped(lk, ns, e.name, ctx, fn (*Caller, u32) WasiP2Error!void, p2SubtaskDrop, mapGuestFault),
            .thread_yield => try defineMapped(lk, ns, e.name, ctx, fn (*Caller) WasiP2Error!u32, p2ThreadYield, mapGuestFault),
        },
        .async_builtin => |ab| {
            const abc = try ctx.alloc.create(AsyncBuiltinCtx);
            errdefer ctx.alloc.destroy(abc);
            abc.* = .{ .ctx = ctx, .type_index = ab.type_index, .elem_size = ab.elem_size };
            try ctx.ab_ctxs.append(ctx.alloc, abc);
            switch (ab.op) {
                .stream_new => try defineMapped(lk, ns, e.name, @ptrCast(abc), fn (*Caller) WasiP2Error!u64, p2StreamNew, mapGuestFault),
                .future_new => try defineMapped(lk, ns, e.name, @ptrCast(abc), fn (*Caller) WasiP2Error!u64, p2FutureNew, mapGuestFault),
                .stream_drop_readable, .stream_drop_writable, .future_drop_readable, .future_drop_writable => try defineMapped(lk, ns, e.name, @ptrCast(abc), fn (*Caller, u32) WasiP2Error!void, p2StreamFutureDrop, mapGuestFault),
                .stream_read, .stream_write => try defineMapped(lk, ns, e.name, @ptrCast(abc), fn (*Caller, u32, u32, u32) WasiP2Error!u32, p2StreamFutureCopy, mapGuestFault),
                // future.{read,write} core ABI is (handle, ptr) — no count (a
                // future carries exactly one value; CanonicalABI `future_copy`).
                .future_read, .future_write => try defineMapped(lk, ns, e.name, @ptrCast(abc), fn (*Caller, u32, u32) WasiP2Error!u32, p2FutureCopy, mapGuestFault),
                .stream_cancel_read, .stream_cancel_write, .future_cancel_read, .future_cancel_write => try defineMapped(lk, ns, e.name, @ptrCast(abc), fn (*Caller, u32) WasiP2Error!u32, p2StreamFutureCancel, mapGuestFault),
            }
        },
        .guest_func => |g| try lk.defineCrossModuleFunc(ns, e.name, g.inst, g.name),
        .guest_memory => |g| {
            const rt = g.inst.handle.runtime orelse return error.ImportUnsatisfied;
            for (g.inst.handle.exports_storage) |exp| {
                if (exp.kind == .memory and std.mem.eql(u8, exp.name, g.name)) {
                    // D-199: share the exporter's MemoryInstance so the
                    // importer sees growth.
                    try lk.defineMemoryInstance(ns, e.name, rt.memories[exp.idx]);
                    return;
                }
            }
            return error.ImportUnsatisfied;
        },
        .guest_table => |g| {
            const rt = g.inst.handle.runtime orelse return error.ImportUnsatisfied;
            for (g.inst.handle.exports_storage) |exp| {
                if (exp.kind == .table and std.mem.eql(u8, exp.name, g.name)) {
                    try lk.defineTableInstance(ns, e.name, &rt.tables[exp.idx]);
                    return;
                }
            }
            return error.ImportUnsatisfied;
        },
    }
}

/// A fully-BUILT component instance graph (ADR-0175) with its WASI-P2 host
/// wiring intact — the reusable seam under `runWasiP2Main` and the typed
/// embedder invoke (ADR-0183 F3: real-toolchain components import wasi, so
/// typed calls need the same build the CLI run uses).
/// REQ-5 — the failure set of `BuiltComponent.dropResource`: the resource
/// table's own errors (stale handle / still-borrowed) plus a guest
/// destructor trap.
pub const DropResourceError = resource_table.Error || error{DestructorTrapped};

pub const BuiltComponent = struct {
    alloc: Allocator,
    /// Owned copy of the component bytes — `decoded`, its `info` names, and the
    /// core `modules` slice it, so the build is self-contained vs the caller's
    /// load buffer (REQ-7 / D-326).
    owned_bytes: []const u8,
    decoded: decode.Component,
    info: ctypes.TypeInfo,
    /// Heap-stable: trampolines hold this pointer for the build's lifetime.
    ctx: *WasiP2Ctx,
    modules: std.ArrayList(*Module) = .empty,
    instances: std.ArrayList(*Instance) = .empty,
    linkers: std.ArrayList(*Linker) = .empty,
    synth_arena: std.heap.ArenaAllocator,
    built: []?Built,

    pub fn deinit(self: *BuiltComponent) void {
        const alloc = self.alloc;
        for (self.instances.items) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        for (self.linkers.items) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        for (self.modules.items) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        self.instances.deinit(alloc);
        self.linkers.deinit(alloc);
        self.modules.deinit(alloc);
        alloc.free(self.built);
        self.synth_arena.deinit();
        self.ctx.deinit();
        alloc.destroy(self.ctx);
        self.info.deinit();
        self.decoded.deinit(alloc);
        alloc.free(self.owned_bytes);
    }

    /// REQ-3 (cw CM-API) — introspect a func export's full typed signature
    /// to the `WitType` tree (specialization-preserving + labels). `arena`
    /// owns the tree; names borrow from this build's `TypeInfo`. Mirrors
    /// `ComponentInstance.resolveFuncSig` for the WASI-P2 graph path.
    pub fn resolveFuncSig(self: *const BuiltComponent, arena: Allocator, name: []const u8) wit_type.Error!?wit_type.FuncSig {
        return wit_type.resolveFuncSig(arena, &self.info, name);
    }

    /// REQ-5 (cw CM-API) — host-facing drop of a guest-defined resource
    /// `handle` (typically an `own` handle a host cached from a constructor
    /// result and frees in a finaliser). Removes it from the guest resource
    /// table and, for an `own` handle, runs the resource's declared
    /// destructor over its rep — the same effect as the guest calling
    /// `canon resource.drop`, but driven from the host without knowing the
    /// resource type (the table's stored `rt` selects the destructor).
    /// Traps on a stale/double-drop or a still-borrowed owning handle.
    pub fn dropResource(self: *BuiltComponent, handle: u32) DropResourceError!void {
        const removed = try self.ctx.guest_resources.dropAny(handle);
        if (removed) |h| {
            for (self.ctx.guest_dtors.items) |gd| {
                if (gd.type_index != h.rt) continue;
                var args = [_]Value{.{ .i32 = @bitCast(h.rep) }};
                gd.inst.invoke(gd.name, &args, &.{}) catch return DropResourceError.DestructorTrapped;
                break;
            }
        }
    }

    /// The guest `*Instance` a core-instance index resolved to (null for
    /// synthetic instances / out of range).
    pub fn guestInstance(self: *const BuiltComponent, index: u32) ?*Instance {
        if (index >= self.built.len) return null;
        const b = self.built[index] orelse return null;
        return switch (b) {
            .guest => |gi| gi,
            .synthetic => null,
        };
    }
};

/// Decode + validate + build EVERY core instance of `bytes` in definition
/// order with the WASI-P2 host wiring (the ADR-0175 general engine,
/// extracted from `runWasiP2Main`). Caller owns the result (`deinit`).
/// `opts` is the per-instance budget applied to every guest instance
/// (REQ-4, cw CM-API); pass `.{}` for the default budget.
pub fn buildWasiP2Component(engine: *Engine, alloc: Allocator, bytes: []const u8, host: *wasi_host.Host, opts: Module.InstantiateOpts) anyerror!BuiltComponent {
    // Own the bytes so the build is self-contained (REQ-7 / D-326).
    const owned_bytes = try alloc.dupe(u8, bytes);
    errdefer alloc.free(owned_bytes);

    var decoded = try decode.decode(alloc, owned_bytes);
    errdefer decoded.deinit(alloc);
    var info = try ctypes.decodeTypeInfo(alloc, &decoded);
    errdefer info.deinit();
    try cvalidate.validate(&info); // ADR-0176: reject invalid components pre-instantiate

    const cis = info.core_instances.items;

    const ctx = try alloc.create(WasiP2Ctx);
    errdefer alloc.destroy(ctx);
    ctx.* = try WasiP2Ctx.init(alloc, host);
    errdefer ctx.deinit();
    // ADR-0207: the P3 hook table installs at ctx creation (init itself must
    // not name P3 symbols — the substrate imports no sibling).
    p3h.installP3Hooks(ctx);

    var self: BuiltComponent = .{
        .alloc = alloc,
        .owned_bytes = owned_bytes,
        .decoded = decoded,
        .info = info,
        .ctx = ctx,
        .synth_arena = std.heap.ArenaAllocator.init(alloc),
        .built = try alloc.alloc(?Built, cis.len),
    };
    @memset(self.built, null);
    errdefer {
        // Tear down only what THIS fn built; decoded/info/ctx have their own
        // errdefers above (self.deinit would double-free them on early error).
        for (self.instances.items) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        for (self.linkers.items) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        for (self.modules.items) |p| {
            p.deinit();
            alloc.destroy(p);
        }
        self.instances.deinit(alloc);
        self.linkers.deinit(alloc);
        self.modules.deinit(alloc);
        alloc.free(self.built);
        self.synth_arena.deinit();
    }

    var lower_binding: lower_realloc.Binding = .{};
    for (cis, 0..) |ci, i| {
        self.built[i] = switch (ci) {
            .inline_exports => |exps| blk: {
                const list = try self.synth_arena.allocator().alloc(SynthExport, exps.len);
                var n: usize = 0;
                for (exps) |ex| {
                    try lower_binding.record(&self.info, ex);
                    const def = (try synthDef(self.synth_arena.allocator(), &self.info, self.built, ex)) orelse continue;
                    list[n] = .{ .name = ex.name, .def = def };
                    n += 1;
                }
                break :blk .{ .synthetic = list[0..n] };
            },
            .instantiate => |it| blk: {
                const mb = nthCoreModule(&self.decoded, it.module) orelse return error.NoCoreModule;
                const mod = try alloc.create(Module);
                mod.* = try engine.compile(mb);
                try self.modules.append(alloc, mod);

                const lk = try alloc.create(Linker);
                lk.* = engine.linker();
                try self.linkers.append(alloc, lk);

                // Pour each `with` argument's instance into the linker under
                // its namespace, satisfying this module's imports.
                for (it.args) |arg| {
                    if (arg.instance >= cis.len) return error.ImportUnsatisfied;
                    const provider = self.built[arg.instance] orelse return error.ImportUnsatisfied;
                    switch (provider) {
                        .guest => |gi| try lk.defineInstance(arg.name, gi),
                        .synthetic => |se| for (se) |e| try defineSynth(lk, arg.name, e, ctx),
                    }
                }

                const gi = try alloc.create(Instance);
                gi.* = try lk.instantiate(mod, opts);
                try self.instances.append(alloc, gi);
                // The instance exporting cabi_realloc is the list/string
                // return-area allocator the trampolines call via nested
                // invoke; the memory-exporting instance is the lowers' bound
                // memory.
                if (ctx.realloc_instance == null and instanceExportsFunc(gi, ctx.realloc_name))
                    ctx.realloc_instance = gi;
                if (ctx.mem_instance == null and instanceExportsMemory(gi))
                    ctx.mem_instance = gi;
                break :blk .{ .guest = gi };
            },
        };
    }
    try bindLowerRealloc(ctx, lower_binding, self.built);

    // Resolve guest-resource destructors (D-322): a resource deftype's
    // `dtor` is a core-func index — chase it to the exporting guest
    // instance so `canon resource.drop` can run it on own-handle drops.
    for (info.type_space.items, 0..) |entry, ti| {
        const d = switch (entry) {
            .def => |d| d,
            .named => continue,
        };
        const rt = switch (info.deftypes.items[d]) {
            .resource => |r| r,
            else => continue,
        };
        const dtor_idx = rt.dtor orelse continue;
        const cf = info.coreFunc(dtor_idx) orelse continue;
        switch (cf) {
            .alias => |t| switch (t) {
                .core_export => |ce| {
                    const prov = self.built[ce.instance] orelse continue;
                    switch (prov) {
                        .guest => |gi| try ctx.guest_dtors.append(alloc, .{
                            .type_index = @intCast(ti),
                            .inst = gi,
                            .name = ce.name,
                        }),
                        .synthetic => {},
                    }
                },
                else => {},
            },
            else => {},
        }
    }
    return self;
}

pub fn runWasiP2Main(engine: *Engine, alloc: Allocator, bytes: []const u8, host: *wasi_host.Host, opts: Module.InstantiateOpts) anyerror!void {
    var built = try buildWasiP2Component(engine, alloc, bytes, host, opts);
    defer built.deinit();
    try runWasiP2MainBuilt(&built);
}

/// The post-build half of `runWasiP2Main` (the sync path): invoke the command
/// entry (`commandEntry`); a component without one is `NoRunExport`.
pub fn runWasiP2MainBuilt(built: *BuiltComponent) anyerror!void {
    const entry = (try commandEntry(built.alloc, &built.info)) orelse return error.NoRunExport;
    return runSyncEntry(built, entry);
}

fn runSyncEntry(built: *BuiltComponent, entry: CommandEntry) anyerror!void {
    // Invoked sync, an async lift's packed return would read as its `result`.
    if (entry.lift.opts.is_async) return error.AsyncEntryNeedsWasiP3;
    const run_ref = built.info.resolveCoreFuncExport(entry.lift.core_func) orelse return error.NoRunExport;
    const main_inst = built.guestInstance(run_ref.instance) orelse return error.NoRunExport;
    var results = [_]Value{.{ .i32 = 0 }};
    const n_results: usize = @intFromBool(entry.has_result);
    main_inst.invoke(run_ref.name, &.{}, results[0..n_results]) catch |err| {
        // wasi:cli/exit unwinds with ProcExit after recording host.exit_code —
        // a clean termination, not a failure.
        if (err == error.ProcExit) return;
        return err;
    };
    // `run: func() -> result` — an `err` return (flat discriminant 1) is exit
    // code 1 per the wasi:cli command contract (official run-with-err.wasm).
    if (entry.has_result and results[0].i32 != 0 and built.ctx.host.exit_code == null) built.ctx.host.exit_code = 1;
}

/// The unified WASI-component entry (D-335 Unit F): build once, select the
/// entry (`commandEntry`), then dispatch on its lift — async through the
/// P3 stackless callback loop, sync through `runSyncEntry`. This is the
/// surface the CLI / embedders call so an async P3 component "just runs".
///
/// ADR-0193 P3: the async branch is `comptime build_options.enable_wasi_p3`-gated
/// (relocated here from `component_wasi_p3.zig` so a `wasi_level < .p3` build
/// never references the P3 driver — `component_wasi_p3.zig` is then unimported).
/// At a p2 build an async entry is refused (`AsyncEntryNeedsWasiP3`).
pub fn runWasiMain(engine: *Engine, alloc: Allocator, bytes: []const u8, host: *wasi_host.Host, opts: Module.InstantiateOpts) anyerror!void {
    var built = try buildWasiP2Component(engine, alloc, bytes, host, opts);
    defer built.deinit();
    const entry = (try commandEntry(built.alloc, &built.info)) orelse return error.NoRunExport;
    if (comptime build_options.enable_wasi_p3) {
        if (entry.lift.opts.is_async) return @import("component_wasi_p3.zig").driveAsyncCall(&built, entry.lift, &.{});
    }
    return runSyncEntry(&built, entry);
}
