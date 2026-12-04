// FILE-SIZE-EXEMPT: the P3 async driver + its official-corpus test suite (ADR-0193; compiles only at -Dwasi>=p3); driver and corpus harness share the run loop — a split duplicates fixtures (N4) (investigated 2026-08-12, per ADR-0099)
//! WASI **Preview 3** / Component-Model async runner (D-335 unit D-ηB,
//! ADR-0188). Drives an async-lifted component export through the stackless
//! callback ABI: instantiate (reusing the P2 general engine — async is a
//! property of the *export*, not instantiation), invoke the async task entry
//! once, then run `async.zig:driveScheduler` over a 1-entry `TaskTable`
//! (ADR-0195) re-entering the guest `callback` per delivered event until EXIT.
//! Coexists with the P2 runner; it does NOT replace it. Zone 3 (touches `invoke`).
//!
//! The hard loop logic + the async data model live in `feature/component/
//! async.zig` (Zone 1, ADR-0187); this is the thin engine-wiring layer.

const std = @import("std");

const async_mod = @import("../feature/component/async.zig");
const ctypes = @import("../feature/component/types.zig");
const net = std.Io.net;
const p3http = @import("../wasi/p3_http.zig");
const p2_sockets = @import("../wasi/p2_sockets.zig");
const wasi_host = @import("../wasi/host.zig");
const wasi_p2 = @import("component_wasi_p2.zig");
const wasi_ctx = @import("component_wasi_ctx.zig");

const Allocator = std.mem.Allocator;
const Engine = @import("../zwasm/engine.zig").Engine;
const Module = @import("../zwasm/module.zig").Module;
const Instance = @import("../zwasm/instance.zig").Instance;
const Value = @import("../zwasm.zig").Value;

/// The concrete ctx `driveScheduler` is generic over (ADR-0188/0195): installs
/// the engine seams against a live `Instance` + the per-task async tables.
const P3CallbackCtx = struct {
    inst: *Instance,
    callback_name: []const u8,
    /// The per-task host ctx (owns the stream/set tables + host source/sink
    /// state + the parked-read delivery, ADR-0191).
    wp2: *wasi_p2.WasiP2Ctx,

    /// Re-enter the guest `callback(event_code, p1, p2) -> i32` and return its
    /// packed `CallbackResult` bits.
    pub fn invokeCallback(self: *P3CallbackCtx, event_code: u32, p1: u32, p2: u32) !u32 {
        var args = [_]Value{
            .{ .i32 = @bitCast(event_code) },
            .{ .i32 = @bitCast(p1) },
            .{ .i32 = @bitCast(p2) },
        };
        var results = [_]Value{.{ .i32 = 0 }};
        try self.inst.invoke(self.callback_name, &args, &results);
        return @bitCast(results[0].i32);
    }

    /// The WAIT seam — deliver an event from the named waitable set. First the
    /// host delivers any parked host-source reads (ADR-0191 E2c: the synchronous
    /// "make progress" hook), then poll. An empty poll with no deliverable work
    /// is a single-task deadlock: trap (`error.AsyncDeadlock`), never a silent
    /// NONE (`no_workaround.md`).
    pub fn waitOn(self: *P3CallbackCtx, set_index: u32) !async_mod.EventTuple {
        const set = try self.wp2.sets.get(set_index);
        try self.wp2.deliverParkedReads(set);
        return (try set.poll(&self.wp2.streams)) orelse error.AsyncDeadlock;
    }

    /// Multi-task seam (ADR-0195 step c): re-enter a specific task's callback.
    /// The single-component runner has exactly ONE callback (`callback_name`), so
    /// `funcidx` is ignored here; the cross-component graph runner (c-2b)
    /// dispatches by funcidx across instances.
    pub fn invokeTaskCallback(self: *P3CallbackCtx, funcidx: u32, event_code: u32, p1: u32, p2: u32) !u32 {
        _ = funcidx;
        return self.invokeCallback(event_code, p1, p2);
    }

    /// Non-blocking WAIT seam for `driveScheduler` (ADR-0195 step c): deliver any
    /// parked host-source reads (the synchronous "make progress" hook, ADR-0191
    /// E2c) + fire due timers (ADR-0205 D2), then poll. Returns null when no
    /// event is deliverable — the scheduler decides deadlock across ALL tasks
    /// (vs single-task `waitOn`, which traps directly because its one task IS
    /// the whole program).
    pub fn pollSet(self: *P3CallbackCtx, set_index: u32) !?async_mod.EventTuple {
        const set = try self.wp2.sets.get(set_index);
        try self.wp2.deliverParkedReads(set);
        _ = try self.wp2.fireDueTimers();
        _ = try self.wp2.pollBlockedSockets();
        _ = try self.wp2.pollBlockedUdpReceives();
        _ = try wasi_p2.pollPendingClientSends(self.wp2);
        set.resolveDroppedPeers(&self.wp2.streams, &self.wp2.shared);
        return try set.poll(&self.wp2.streams);
    }

    /// The no-progress seam (ADR-0205 D2): a pass delivered nothing — if a
    /// timer subtask is still armed, sleep until the nearest deadline and fire
    /// it (true = the scheduler retries); no armed timer = genuine deadlock.
    pub fn waitForTimer(self: *P3CallbackCtx) !bool {
        // A ready socket is immediate progress — retry without sleeping.
        if (try self.wp2.pollBlockedSockets()) return true;
        if (try self.wp2.pollBlockedUdpReceives()) return true;
        if (try wasi_p2.pollPendingClientSends(self.wp2)) return true;
        // External-actor seam (official sockets-echo): let the harness act
        // as the remote client while the guest is parked.
        if (self.wp2.external_sock_step) |hook| {
            if (hook(self.wp2.external_sock_ctx.?)) return true;
        }
        // Otherwise, if socket reads are still pending, briefly sleep and
        // retry (poll(2) has no scheduler-integrated wakeup here).
        if (self.wp2.blocked_socket_reads.count() > 0 or self.wp2.blocked_udp_receives.count() > 0) {
            const io = self.wp2.host.io orelse return error.NoHostIo;
            std.Io.sleep(io, std.Io.Duration.fromNanoseconds(std.time.ns_per_ms), .awake) catch |err| switch (err) {
                error.Canceled => {},
            };
            return true;
        }
        // A timer that came due since the pass's poll is progress now.
        const timers = try self.wp2.fireDueTimers();
        if (timers.fired) return true;
        const nearest = timers.nearest orelse return false;
        const now = try self.wp2.monotonicNowNs();
        if (nearest > now) {
            const io = self.wp2.host.io orelse return error.NoHostIo;
            std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(nearest - now)), .awake) catch |err| switch (err) {
                error.Canceled => {}, // an early wake just re-polls
            };
        }
        _ = try self.wp2.fireDueTimers();
        return true;
    }
};

/// Run the first async-lifted export of `bytes` to completion through the
/// stackless callback loop. Mirrors `runWasiP2Main` for the sync case.
pub fn runWasiP3Main(engine: *Engine, alloc: Allocator, bytes: []const u8, host: *wasi_host.Host, opts: Module.InstantiateOpts) anyerror!void {
    var built = try wasi_p2.buildWasiP2Component(engine, alloc, bytes, host, opts);
    defer built.deinit();
    try driveAsyncMain(&built);
}

/// Drive the first async-lifted export of an already-built component through the
/// stackless callback loop. Split from `runWasiP3Main` so tests (and embedders)
/// can inspect the result the guest delivered via `task.return`
/// (`built.ctx.task_return`, ADR-0189 ζ2) after the loop exits.
pub fn driveAsyncMain(built: *wasi_p2.BuiltComponent) anyerror!void {
    return driveAsyncCall(built, firstAsyncLift(built) orelse return error.NoAsyncExport, &.{});
}

/// The first `canon lift` with `opts.is_async`: the task `driveAsyncMain`
/// drives. `zwasm run` (`runWasiMain`) and `serviceHandle` select theirs by
/// name instead.
fn firstAsyncLift(built: *const wasi_p2.BuiltComponent) ?ctypes.Lift {
    for (built.info.canons.items) |c| {
        if (c == .lift and c.lift.opts.is_async) return c.lift;
    }
    return null;
}

/// Drive the async-lifted `lift` with explicit core args (the service world's
/// `handler.handle` takes the request handle; ADR-0205 D-3). Async is an export
/// property (ADR-0188); the lift's `callback` is the loop re-entry.
pub fn driveAsyncCall(built: *wasi_p2.BuiltComponent, lift: ctypes.Lift, args: []const Value) anyerror!void {
    const callback_idx = lift.opts.callback orelse return error.NoAsyncCallback;

    const entry_ref = built.info.resolveCoreFuncExport(lift.core_func) orelse return error.NoRunExport;
    const cb_ref = built.info.resolveCoreFuncExport(callback_idx) orelse return error.NoAsyncCallback;
    const inst = built.guestInstance(entry_ref.instance) orelse return error.NoRunExport;

    // The async tables + host source/sink state live in the component ctx
    // (ADR-0189 ζ2 / ADR-0191 E2c) so the canon builtin trampolines (bound at
    // instantiation), the parked-read delivery, and the loop share them.
    var ctx = P3CallbackCtx{ .inst = inst, .callback_name = cb_ref.name, .wp2 = built.ctx };

    // Invoke the async task entry once; its packed i32 return seeds the loop.
    var results = [_]Value{.{ .i32 = 0 }};
    inst.invoke(entry_ref.name, args, &results) catch |err| {
        if (err == error.ProcExit) return; // wasi:cli/exit clean unwind
        return err;
    };
    const initial: u32 = @bitCast(results[0].i32);
    // Drive via the round-robin scheduler over a 1-entry TaskTable (ADR-0195
    // step c): single-task = the byte-identical 1-entry case (pollSet-returns-null
    // ≡ the old waitOn-traps-AsyncDeadlock for one task). The cross-component
    // graph runner (c-2b) seeds N tasks into the same table.
    var tasks = try async_mod.TaskTable.init(built.ctx.alloc);
    defer tasks.deinit();
    var seed = try async_mod.seedTask(initial);
    seed.callback_funcidx = callback_idx;
    _ = try tasks.add(seed);
    try async_mod.driveScheduler(&ctx, &tasks);
    // Spec (CanonicalABI.md `task.return`; wasmtime task-return-traps.wast): an
    // async-lifted export that declares a result MUST deliver it via task.return
    // before exiting — otherwise it "failed to produce a result" → guest trap.
    if (built.ctx.task_return == null and asyncExportExpectsResult(built, lift.type_index))
        return error.Unreachable;
    // `run: async func() -> result` — an `err` task.return (discriminant 1) is
    // exit code 1 per the wasi:cli command contract (official run-with-err.wasm).
    // Any other result reads the same way; `zwasm run` only drives that shape.
    if (built.ctx.task_return) |tr| {
        if (tr != 0 and built.ctx.host.exit_code == null) built.ctx.host.exit_code = 1;
    }
}

/// True if the async-lifted export (component func type at `type_index`) declares
/// a result valtype — gating the task.return-was-called check above.
fn asyncExportExpectsResult(built: *wasi_p2.BuiltComponent, type_index: u32) bool {
    const info = &built.info;
    if (type_index >= info.type_space.items.len) return false;
    return switch (info.type_space.items[type_index]) {
        .def => |d| switch (info.deftypes.items[d]) {
            .func => |ft| ft.result != null,
            else => false,
        },
        .named => false,
    };
}

/// One request for a `wasi:http/service` component's `handler.handle`
/// (ADR-0205 D-3). `zwasm serve` builds it from the wire; the official lane's
/// harness from a manifest op.
pub const ServiceRequest = struct {
    /// The request-line token; `serviceHandle` refuses one outside
    /// `p3http.Method.known_names` with `error.UnknownMethod`.
    method: []const u8,
    path_with_query: []const u8,
    authority: []const u8,
    headers: []const std.http.Header = &.{},
    body: []const u8 = "",
};

/// What the handler delivered, owned by `built.alloc`. Trailers are not read.
pub const ServiceResponse = struct {
    status: u16,
    headers: []std.http.Header,
    body: []u8,

    pub fn deinit(self: *ServiceResponse, alloc: Allocator) void {
        for (self.headers) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        alloc.free(self.headers);
        alloc.free(self.body);
    }
};

/// The async `handle` lift of a `wasi:http/handler@0.3.x` export: the entry
/// `serviceHandle` drives. Null when the component exports none.
pub fn serviceHandler(alloc: Allocator, info: *const ctypes.TypeInfo) Allocator.Error!?ctypes.Lift {
    const prefix = "wasi:http/handler@";
    for (info.exports.items) |e| {
        if (std.meta.activeTag(e.sort) != .instance or !std.mem.startsWith(u8, e.name, prefix)) continue;
        if (ctypes.parseWasiGen(e.name[prefix.len..]) != .p3) continue;
        const path = try alloc.print("{s}#handle", .{e.name});
        defer alloc.free(path);
        const lift = info.exportedLift(path) orelse continue;
        if (lift.opts.is_async) return lift;
    }
    return null;
}

/// Mint a request resource for `req`, drive `handler.handle` with it to
/// completion, and return the response it delivered with its body read.
/// `error.HandlerFailed` = the handler returned `err`. What earlier requests
/// left that nothing reaches any more is freed first, so one instance serves
/// any number of requests.
pub fn serviceHandle(built: *wasi_p2.BuiltComponent, req: ServiceRequest) !ServiceResponse {
    const ctx = built.ctx;
    const alloc = ctx.alloc;
    const lift = (try serviceHandler(alloc, &built.info)) orelse return error.NoServiceHandler;

    const method: p3http.Method = blk: {
        inline for (p3http.Method.known_names) |k| {
            if (std.mem.eql(u8, req.method, k.name)) break :blk @unionInit(p3http.Method, @tagName(k.tag), {});
        }
        return error.UnknownMethod;
    };

    try wasi_ctx.sweepHttpTables(ctx);
    var body_writable: ?u32 = null;
    defer releaseHostEnds(ctx, body_writable);

    const fields_idx = try ctx.addHttpFields(.{});
    for (req.headers) |h| try ctx.http_fields.items[fields_idx].appendPair(alloc, h.name, h.value);
    ctx.http_fields.items[fields_idx].immutable = true;

    // The body-bytes branch serves the readable end from the stored buffer.
    var contents: ?u32 = null;
    if (req.body.len > 0) {
        const pair = try async_mod.newStreamPair(&ctx.streams, &ctx.shared, null);
        body_writable = pair.writable;
        const shared_id = (try ctx.streams.get(pair.readable)).shared;
        try ctx.host_body_bytes.put(alloc, shared_id, .{ .data = try alloc.dupe(u8, req.body) });
        contents = pair.readable;
    }

    const req_idx = try ctx.addHttpRequest(.{
        .method = method,
        .path_with_query = try alloc.dupe(u8, req.path_with_query),
        .scheme = .http,
        .authority = try alloc.dupe(u8, req.authority),
        .headers_rep = fields_idx,
        .contents_stream = contents,
    });
    const req_handle = try ctx.resources.new(wasi_p2.WasiP2Ctx.HTTP_REQUEST_RT, req_idx);

    ctx.task_return = null;
    ctx.task_return_payload = null;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    var svc = ServiceCapture{ .wp2 = ctx, .capture = &body };
    ctx.external_sock_step = ServiceCapture.step;
    ctx.external_sock_ctx = &svc;
    defer {
        ctx.external_sock_step = null;
        ctx.external_sock_ctx = null;
        if (svc.registered_shared) |sid| _ = ctx.host_capture_sinks.remove(sid);
    }
    try driveAsyncCall(built, lift, &.{.{ .i32 = @bitCast(req_handle) }});

    if (ctx.task_return != 0) return error.HandlerFailed;
    const resp_handle = ctx.task_return_payload orelse return error.HandlerFailed;
    const resp = ctx.http_responses.items[try ctx.resources.rep(wasi_p2.WasiP2Ctx.HTTP_RESPONSE_RT, resp_handle)];

    const pairs = ctx.http_fields.items[resp.headers_rep].entries.items;
    const headers = try alloc.alloc(std.http.Header, pairs.len);
    var filled: usize = 0;
    errdefer {
        for (headers[0..filled]) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        alloc.free(headers);
    }
    for (pairs, headers) |p, *h| {
        const name = try alloc.dupe(u8, p.name);
        errdefer alloc.free(name);
        h.* = .{ .name = name, .value = try alloc.dupe(u8, p.value) };
        filled += 1;
    }
    return .{ .status = resp.status, .headers = headers, .body = try body.toOwnedSlice(alloc) };
}

/// The ends of one request the host holds: its body's writable, and the
/// response `handle` delivered (only an `ok` result carries one). Left held,
/// they would keep the request's slots reachable.
fn releaseHostEnds(ctx: *wasi_p2.WasiP2Ctx, body_writable: ?u32) void {
    if (body_writable) |w| wasi_p2.http3DropTransferredEnd(ctx, w);
    if (ctx.task_return == 0) if (ctx.task_return_payload) |resp_handle| dropHostResponse(ctx, resp_handle);
    ctx.task_return_payload = null;
}

/// The response `handle` delivered is the host's: drop it with the body and
/// trailers ends it still holds, and resolve its future `ok` if the drive
/// ended before `ServiceCapture` did. A lent one stays, and keeps its slots.
fn dropHostResponse(ctx: *wasi_p2.WasiP2Ctx, handle: u32) void {
    const Ctx = wasi_p2.WasiP2Ctx;
    const rep = ctx.resources.rep(Ctx.HTTP_RESPONSE_RT, handle) catch return;
    _ = ctx.resources.drop(Ctx.HTTP_RESPONSE_RT, handle) catch return;
    if (rep >= ctx.http_responses.items.len) return;
    const resp = &ctx.http_responses.items[rep];
    if (resp.contents_stream) |cs| wasi_p2.http3DropTransferredEnd(ctx, cs);
    wasi_p2.http3DropTransferredEnd(ctx, resp.trailers_future);
    resp.contents_stream = null;
    resp.trailers_future = 0;
    // EXEMPT-FALLBACK: destructor — only a parked read whose buffer faults fails, and it loses only its answer (D-568)
    wasi_p2.http3ResolveSent(ctx, resp.sent_readable, &resp.sent_writable, null) catch {};
}

/// The no-progress hook of `serviceHandle`, in two stages. Once the guest
/// delivered its response via task.return, register the capture sink on the
/// response's contents stream — the guest's spawned body writer parks BEFORE
/// the host can know the stream id, so the registration (which drains the
/// parked write) must happen inside the drive. Once the body's writer dropped
/// (or there is no body), the host has the whole response: resolve the future
/// `response.new` returned `ok`, so a handler awaiting it completes.
const ServiceCapture = struct {
    wp2: *wasi_p2.WasiP2Ctx,
    capture: *std.ArrayList(u8),
    registered_shared: ?u32 = null,
    stage: enum { awaiting_response, taking_body, done } = .awaiting_response,

    fn step(ptr: *anyopaque) bool {
        const self: *ServiceCapture = @ptrCast(@alignCast(ptr));
        if (self.stage == .done) return false;
        if (self.wp2.task_return != 0) return false;
        const payload = self.wp2.task_return_payload orelse return false;
        const rep = self.wp2.resources.rep(wasi_p2.WasiP2Ctx.HTTP_RESPONSE_RT, payload) catch return false;
        if (rep >= self.wp2.http_responses.items.len) return false;
        const resp = &self.wp2.http_responses.items[rep];
        if (self.stage == .awaiting_response) {
            // Trailers are not read: release the readable so the guest's parked
            // trailers writer observes DROPPED.
            if (resp.trailers_future != 0) {
                wasi_p2.http3DropTransferredEnd(self.wp2, resp.trailers_future);
                resp.trailers_future = 0;
            }
            if (resp.contents_stream) |cs| {
                const end = self.wp2.streams.get(cs) catch return false;
                wasi_p2.http3RegisterCaptureSink(self.wp2, end.shared, self.capture) catch return false;
                self.registered_shared = end.shared;
                self.stage = .taking_body;
                return true;
            }
        } else {
            const sid = self.registered_shared orelse return false;
            const body_done = switch ((self.wp2.shared.get(sid) catch return false).*) {
                .stream => |st| st.dropped,
                .future, .subtask => true,
            };
            if (!body_done) return false;
        }
        wasi_p2.http3ResolveSent(self.wp2, resp.sent_readable, &resp.sent_writable, null) catch return false;
        self.stage = .done;
        return true;
    }
};

const testing = std.testing;

test "serviceHandle's drive resolves the future response.new returned once it has the whole response, for a read parked before or issued after, a reader that dropped first, and a drive that ended first (#734)" {
    const rig = try @import("component_wasi_p3_http.zig").Http3Rig.create();
    defer rig.destroy();
    const ctx = rig.ctx;
    const mem = try ctx.memory();
    const completed = (async_mod.ReturnCode{ .completed = 0 }).encode();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    ctx.task_return = 0;

    // A body, and a read that parks before the host has it.
    const parked = try rig.newResponse(true);
    const w = ctx.http_responses.items[parked.rep].sent_writable;
    try mem.write(@as(u32, 160), @as(u8, 0xaa));
    try testing.expectEqual((async_mod.ReturnCode{ .blocked = {} }).encode(), try wasi_ctx.p2FutureCopy(rig.copy_caller, parked.sent, 160));
    ctx.task_return_payload = parked.handle;
    var svc: ServiceCapture = .{ .wp2 = ctx, .capture = &body };
    defer if (svc.registered_shared) |sid| {
        _ = ctx.host_capture_sinks.remove(sid);
    };
    try testing.expect(ServiceCapture.step(&svc));
    @memcpy(try mem.sliceAt(256, 2), "hi");
    _ = try wasi_ctx.p2StreamFutureCopy(rig.copy_caller, parked.body.?, 256, 2);
    try testing.expect(!ServiceCapture.step(&svc));
    try testing.expect(!(try ctx.streams.get(parked.sent)).hasPendingEvent());
    try wasi_ctx.p2StreamFutureDrop(rig.copy_caller, parked.body.?);
    try testing.expect(ServiceCapture.step(&svc));
    try testing.expectEqualStrings("hi", body.items);
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 160));
    try testing.expectEqual(completed, (try ctx.streams.get(parked.sent)).takePendingEvent().?.payload);
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(w));
    try testing.expect(!ServiceCapture.step(&svc));

    // No body, and a read issued after.
    const later = try rig.newResponse(false);
    ctx.task_return_payload = later.handle;
    var svc_later: ServiceCapture = .{ .wp2 = ctx, .capture = &body };
    try testing.expect(ServiceCapture.step(&svc_later));
    try mem.write(@as(u32, 192), @as(u8, 0xaa));
    try testing.expectEqual(completed, try wasi_ctx.p2FutureCopy(rig.copy_caller, later.sent, 192));
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 192));

    // The guest dropped the future unread: nothing of it is left.
    const unread = try rig.newResponse(false);
    const unread_w = ctx.http_responses.items[unread.rep].sent_writable;
    try wasi_ctx.p2StreamFutureDrop(rig.copy_caller, unread.sent);
    ctx.task_return_payload = unread.handle;
    var svc_unread: ServiceCapture = .{ .wp2 = ctx, .capture = &body };
    try testing.expect(ServiceCapture.step(&svc_unread));
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(unread.sent));
    try testing.expectError(async_mod.Error.InvalidHandle, ctx.streams.get(unread_w));

    // The drive ended before the body's writer dropped: the host's drop resolves it.
    const ended = try rig.newResponse(true);
    dropHostResponse(ctx, ended.handle);
    try mem.write(@as(u32, 224), @as(u8, 0xaa));
    try testing.expectEqual(completed, try wasi_ctx.p2FutureCopy(rig.copy_caller, ended.sent, 224));
    try testing.expectEqual(@as(u8, 0), try mem.read(u8, 224));
    try testing.expectEqual(@as(u32, 0), ctx.host_sent_futures.count());
}

test "D-335 unit D-ηB: an async-lifted export that returns EXIT runs end-to-end through the P3 runner" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_exit_immediate.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The core task entry returns 0 (EXIT) immediately → the loop terminates
    // without re-entering the callback. No trap, no deadlock.
    try runWasiP3Main(&eng, testing.allocator, bytes, &host, .{});
}

test "D-335 unit D-ηB: a YIELD task entry re-enters the guest callback end-to-end (EXIT after one)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_yield_then_exit.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // run returns YIELD(1) → the loop MUST invoke the guest callback (proving
    // the invokeCallback seam reaches a real Instance); callback returns EXIT(0)
    // → clean termination after exactly one re-entry. A miswired callback would
    // spin forever on YIELD.
    try runWasiP3Main(&eng, testing.allocator, bytes, &host, .{});
}

test "D-335 unit D-ζ2: canon task.return delivers the async task result to the host" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_task_return.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The core entry calls task.return(42) then returns EXIT. Build + drive
    // directly (not runWasiP3Main) so we can inspect the delivered result.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    try testing.expectEqual(@as(?u32, 42), built.ctx.task_return);
}

test "D-335 front②: an async export with a result that EXITs without task.return traps (task-return-traps.wast)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_no_task_return_trap.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The export's lifted type declares `result u32` but the core entry exits
    // without task.return → the runner traps (failed to produce a result).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.Unreachable, driveAsyncMain(&built));
}

test "D-335 unit D-ζ2: canon stream.new mints a stream end pair via the host builtin" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stream_new.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The core entry calls stream.new (was UnsupportedWasiImport pre-ζ2) then
    // EXITs. After the run, the ctx stream table holds the minted readable +
    // writable ends (handles 1 and 2).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    _ = try built.ctx.streams.get(1); // readable end minted
    _ = try built.ctx.streams.get(2); // writable end minted
}

test "D-335 unit D-ζ2: canon stream.drop-{readable,writable} tear down both ends + free the shared" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stream_drop.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The core entry mints a stream then drops both ends. After the run, both
    // end handles are tombstoned (a re-get traps) — the shared was freed at the
    // 2nd drop (no leak; the table's deinit would catch a stuck slot).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    try testing.expectError(async_mod.Error.InvalidHandle, built.ctx.streams.get(1));
    try testing.expectError(async_mod.Error.InvalidHandle, built.ctx.streams.get(2));
}

test "D-335 unit D-ζ2: stream.read with no writer returns BLOCKED (single-task)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stream_read_blocked.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The guest reads a fresh stream with no writer and traps (unreachable) if
    // the read did not return BLOCKED — so a clean run proves the BLOCKED path.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
}

test "waitForTimer retries at once when a timer comes due between the pass and its own clock read" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = threaded.io();
    var wp2 = try wasi_p2.WasiP2Ctx.init(testing.allocator, &host);
    defer wp2.deinit();
    // Deadline 0 is due at any clock read, so `due` fires inside waitForTimer.
    const due = try wp2.streams.add(.{ .kind = .subtask, .side = .readable, .elem_type = null, .subtask_state = .started, .deadline_ns = 0 });
    const far_ns = (try wp2.monotonicNowNs()) + 60 * std.time.ns_per_s;
    const far = try wp2.streams.add(.{ .kind = .subtask, .side = .readable, .elem_type = null, .subtask_state = .started, .deadline_ns = far_ns });
    const set = try wp2.sets.add(async_mod.WaitableSet.init(testing.allocator));
    try (try wp2.sets.get(set)).join(due);
    var ctx: P3CallbackCtx = .{ .inst = undefined, .callback_name = "", .wp2 = &wp2 };

    // With `far` still armed: no sleep until its deadline.
    try testing.expect(try ctx.waitForTimer());
    try testing.expectEqual(@as(?u64, far_ns), (try wp2.streams.get(far)).deadline_ns);
    const ev = (try ctx.pollSet(set)).?;
    try testing.expectEqual(async_mod.EventCode.subtask, ev.code);
    try testing.expectEqual(due, ev.index);

    // The last armed timer coming due is a retry too.
    (try wp2.streams.get(far)).deadline_ns = 0;
    try testing.expect(try ctx.waitForTimer());
    try testing.expectEqual(async_mod.SubtaskState.returned, (try wp2.streams.get(far)).subtask_state);
    // No timer armed: nothing to wait for.
    try testing.expect(!try ctx.waitForTimer());
}

test "ADR-0195 char: a single task that WAITs on a peerless stream read traps AsyncDeadlock" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_deadlock_single.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // Plain (no host peer) stream read → BLOCKED → WAIT(set); nothing ever
    // writes, so `waitOn` polls an empty set → AsyncDeadlock. Pins the exact
    // behaviour the ADR-0195 multi-task scheduler generalises (all-blocked→trap).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.AsyncDeadlock, driveAsyncMain(&built));
}

test "D-335 unit D-ζ2: stream.read after the writer drops returns DROPPED (single-task)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stream_read_dropped.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The guest drops the writable end then reads the readable end; it traps
    // unless the read reports DROPPED — a clean run proves the dropped-peer path.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
}

test "D-335 unit D-ζ2: future.read with no writer returns BLOCKED (single-task)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_future_read_blocked.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // Future analogue of the stream BLOCKED test: exercises the SharedFuture
    // rendezvous (the `.future` arm of end.copy), not the SharedStream path.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
}

test "D-335 / D-337: future.drop-writable before any write traps (CanonicalABI §Future State)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_future_drop_before_write.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // Unlike a stream, a future's readable end never observes DROPPED and its
    // writable end cannot be dropped pre-write — the drop itself traps.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    // The drop traps (canonical guest trap); a clean run would mean the guard
    // is missing and the guest reached its EXIT.
    try testing.expectError(error.Unreachable, driveAsyncMain(&built));
}

test "D-335 / D-445: stream.read with a never-minted handle traps (not host panic)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_bad_handle_read.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // A guest-supplied bad handle is a guest fault: `mapGuestFault` names it
    // `Unreachable`, not `HostTrap` (D-445, #535).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.Unreachable, driveAsyncMain(&built));
}

test "D-335 / D-445: stream.cancel-read with no copy in flight traps (not host panic)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_cancel_no_copy.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // Cancelling an idle end (NotCopying) is illegal op sequencing → guest trap.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.Unreachable, driveAsyncMain(&built));
}

test "D-335 front②: stream.read on a DONE end traps — copy requires IDLE (trap-if-done.wast)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stream_read_after_done_trap.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // 1st read → DROPPED (end → DONE); 2nd read on the DONE end traps (state != IDLE).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.Unreachable, driveAsyncMain(&built));
}

test "D-335 / D-445: waitable.join on a never-minted set handle traps (not host panic)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_bad_set_join.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // A guest-supplied bad set handle is a guest fault → guest trap, not a host panic.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.Unreachable, driveAsyncMain(&built));
}

test "D-335 unit D-ζ2: stream.cancel-read cancels a parked read (single-task)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stream_cancel.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The guest reads (BLOCKED → parks async-copying) then cancel-reads; it
    // traps unless cancel reports CANCELLED count 0 — a clean run proves it.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
}

test "D-335 unit E1: wasi:cli/stdout write-via-stream — a guest stream.write COMPLETES to the host sink" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stdout_write_via_stream.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var capture: std.ArrayList(u8) = .empty;
    defer capture.deinit(testing.allocator);
    host.stdout_buffer = &capture;

    // The guest hands a stream's readable end to stdout.write-via-stream (host
    // becomes the always-ready reader = fd 1 sink), writes "hi\n" → the write
    // COMPLETES and the bytes are marshalled to the host sink. First guest
    // stream.write COMPLETION + element marshalling e2e.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    try testing.expectEqualStrings("hi\n", capture.items);
}

test "D-335 typed marshalling: a stream<u32>.write of 2 elements transfers 8 bytes (elem_size=4)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stdout_write_via_stream_u32.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var capture: std.ArrayList(u8) = .empty;
    defer capture.deinit(testing.allocator);
    host.stdout_buffer = &capture;

    // stream<u32>: the guest writes 2 u32 ELEMENTS (0x11223344, 0x55667788);
    // the host sink must receive 2*4 = 8 BYTES (little-endian), NOT 2. This
    // distinguishes the typed-element marshalling (elem_size=4) from the prior
    // u8/count==bytes assumption (which would transfer only 2 bytes).
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55 }, capture.items);
}

test "a stream write whose byte span does not fit in u32 traps as the access to that span" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/stream_write_count_max.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var capture: std.ArrayList(u8) = .empty;
    defer capture.deinit(testing.allocator);
    host.stdout_buffer = &capture;

    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try testing.expectError(error.OutOfBoundsLoad, driveAsyncMain(&built));
    try testing.expectEqual(@as(usize, 0), capture.items.len);
}

test "D-335 unit E1: wasi:cli/stderr write-via-stream routes a guest stream.write to fd 2" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stderr_write_via_stream.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var cap_err: std.ArrayList(u8) = .empty;
    defer cap_err.deinit(testing.allocator);
    var cap_out: std.ArrayList(u8) = .empty;
    defer cap_out.deinit(testing.allocator);
    host.stderr_buffer = &cap_err;
    host.stdout_buffer = &cap_out;

    // The stderr host sink (fd 2) captures the bytes; stdout stays empty —
    // proving the write-via-stream fd routing is per-interface.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    try testing.expectEqualStrings("er\n", cap_err.items);
    try testing.expectEqualStrings("", cap_out.items);
}

test "D-335 unit E3: wasi:cli/stdin read-via-stream — a guest stream.read COMPLETES from the host source" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stdin_read_via_stream.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.stdin_bytes = "ok"; // the host stream source

    // The guest read-via-streams, reads the host source, and traps unless it
    // sees COMPLETED(2) + bytes "ok" — a clean run proves the read-direction
    // COMPLETION + host→guest element marshalling.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
}

test "D-335 typed marshalling (READ): a stream<u32>.read of 2 elements consumes 8 host bytes (elem_size=4)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_stdin_read_via_stream_u32.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    // 8 host bytes = two little-endian u32 (0x11223344, 0x55667788). The guest
    // reads 2 ELEMENTS → COMPLETED(2) (not 8) + the bytes land verbatim; a clean
    // run proves the read-path host→guest elem_size=4 marshalling.
    host.stdin_bytes = &.{ 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55 };

    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
}

test "D-335 unit E2b: waitable-set.new + waitable.join build a set holding the joined waitable" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_waitable_set.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // The guest mints a stream (readable end handle 1) + a set (handle 1) and
    // joins the readable end. After the run, the set holds that member.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    const set = try built.ctx.sets.get(1);
    try testing.expectEqualSlices(u32, &.{1}, set.elems.items);
}

test "D-335 unit E2c: the WAIT path — a parked read → WAIT(set) → host delivers → callback re-entry" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_wait_path.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.stdin_bytes = "ok"; // the host source delivers these at waitOn

    // Force the host-source read to PARK (ADR-0191 E2c): the guest's read blocks,
    // it returns WAIT(set), the runner's pollSet delivers "ok" → STREAM_READ →
    // re-enters the guest callback (which asserts the bytes) → EXIT. A clean run
    // proves the real driveScheduler WAIT branch end-to-end.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    built.ctx.defer_host_source_reads = true;
    try driveAsyncMain(&built);
}

test "D-335 unit E: write-via-stream's result future resolves to ok (future.read)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/async_future_result.wasm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var capture: std.ArrayList(u8) = .empty;
    defer capture.deinit(testing.allocator);
    host.stdout_buffer = &capture;

    // Guest writes "hi" then future.reads the returned result future; it traps
    // unless the read reports COMPLETED(1) + ok (0) — a clean run proves the
    // host result future resolves.
    var built = try wasi_p2.buildWasiP2Component(&eng, testing.allocator, bytes, &host, .{});
    defer built.deinit();
    try driveAsyncMain(&built);
    try testing.expectEqualStrings("hi", capture.items);
}

// ---- WASI 0.3 (wasm32-wasip3) conformance corpus (front ①, real rust components) ----
// Plain-rust wasip3 components built Mac-host-only via the recipe in flake.nix
// `.#gen-wasip3` (regen: scripts/gen_wasip3_fixtures.sh); the committed `.wasm`
// runs on every host through the edge-runner. Each test mirrors a wasi-testsuite
// `.json` expectation (operations: run / wait exit_code).

test "WASI 0.3 conformance (wasip3): cli-exit → exit code 1 (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-exit.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();

    // std::process::exit(1) → wasi:cli/exit → ProcExit (caught by the runner),
    // host records exit code 1 — matches test/component/wasip3/cli-exit.json.
    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqual(@as(?u32, 1), host.exit_code);
}

test "WASI 0.3 conformance (wasip3): cli-env reads host env (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-env.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    try host.setEnvs(&.{"WASI_TEST"}, &.{"ok"});

    // The guest reads `WASI_TEST` via wasi:cli/environment get-environment and
    // exit(0) iff it equals "ok" — proving the host env list is delivered +
    // decoded. NB: wasi:cli/exit only carries result<ok,err> (no numeric code),
    // so the success signal MUST be exit(0)→host exit_code 0, never a non-zero
    // sentinel (any non-zero rust exit collapses to host exit_code 1).
    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqual(@as(?u32, 0), host.exit_code);
}

test "WASI 0.3 conformance (wasip3): cli-stdout writes to stdout (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-stdout.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var capture: std.ArrayList(u8) = .empty;
    defer capture.deinit(testing.allocator);
    host.stdout_buffer = &capture;

    // `print!("zwasm-wasip3-ok")` → the host stdout capture holds it.
    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqualStrings("zwasm-wasip3-ok", capture.items);
}

test "WASI 0.3 conformance (wasip3): cli-stderr writes to stderr (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-stderr.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    var cap_err: std.ArrayList(u8) = .empty;
    defer cap_err.deinit(testing.allocator);
    host.stderr_buffer = &cap_err;

    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqualStrings("zwasm-wasip3-err", cap_err.items);
}

test "WASI 0.3 conformance (wasip3): cli-args reads argv (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-args.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    try host.setArgs(&.{ "prog", "hello" });

    // Guest reads argv[1] via get-arguments; success signal is exit(0) (the
    // wasi:cli/exit result<_,_> channel — any non-zero rust exit → host code 1).
    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqual(@as(?u32, 0), host.exit_code);
}

test "WASI 0.3 conformance (wasip3): cli-stdin reads stdin (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-stdin.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.stdin_bytes = "hello";

    // Guest reads stdin via wasi:cli/stdin; success (== "hello") = exit(0).
    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqual(@as(?u32, 0), host.exit_code);
}

test "WASI 0.3 conformance (wasip3): cli-clocks reads wall+monotonic clocks (real rust component)" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3/cli-clocks.wasm", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(bytes);

    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(testing.allocator);
    defer host.deinit();
    host.io = io; // wasi:clocks reads the real host clock through std.Io

    // Instant::now() (monotonic) + SystemTime::now().duration_since(UNIX_EPOCH)
    // (wall) must succeed → exit(0); proves wasi:clocks is served to the guest.
    try wasi_p2.runWasiMain(&eng, testing.allocator, bytes, &host, .{});
    try testing.expectEqual(@as(?u32, 0), host.exit_code);
}

// ============================================================
// Official wasi-testsuite conformance (ADR-0205 D3)
// ============================================================
// Fixtures = the upstream-BUILT `prod/testsuite-base` wasm32-wasip3 binaries
// (stripped; provenance + pin in scripts/vendor_wasip3_official.sh), driven by
// the official per-test manifests. The in-process runner flattens the
// operation stream: stdin `write` payloads are pre-supplied, stdout/stderr
// `read` payloads become capture assertions, `wait.exit_code` the exit check —
// faithful for every vendored test (none requires mid-run interactivity).

/// The flattened expectation set of one official manifest (absent manifest =
/// upstream default: run with no I/O, expect exit 0).
/// A manifest socket operation (official sockets-echo): the harness plays
/// the remote client. `connect`/`send` run at the scheduler's no-progress
/// seam (the guest is parked waiting for exactly this actor); `recv` runs
/// after the guest completed (the echoed bytes are buffered on our fd).
const SockOp = struct {
    kind: enum { connect, send, recv },
    payload: []const u8 = "",
};

/// One manifest `request` operation against a `wasi:http/service` world
/// (ADR-0205 D-3): the harness plays the HTTP client, building a request
/// resource and invoking the guest's exported `handler.handle`.
const HttpReqOp = struct {
    method: []const u8,
    path: []const u8,
    body: []const u8 = "",
    /// Extra request headers (manifest JSON object, e.g. {"x-echo": "ping"}).
    headers: ?std.json.Value = null,
    expect_status: u16 = 200,
    /// Expected response headers (manifest JSON object).
    expect_headers: ?std.json.Value = null,
    expect_body: ?[]const u8 = null,
};

const OfficialExpect = struct {
    env_keys: std.ArrayList([]const u8) = .empty,
    env_vals: std.ArrayList([]const u8) = .empty,
    args: std.ArrayList([]const u8) = .empty,
    stdin: std.ArrayList(u8) = .empty,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    assert_stdout: bool = false,
    assert_stderr: bool = false,
    exit_code: u32 = 0,
    /// Legacy flat-manifest "root": the preopen tree name (copied to a fresh
    /// tmp dir per run — the tests mutate it) mapped as guest "/".
    root: ?[]const u8 = null,
    sock_ops: std.ArrayList(SockOp) = .empty,
    /// True for `"world": "wasi:http/service"` manifests: no cli/run export;
    /// the harness drives `handler.handle` per `http_reqs` entry.
    world_service: bool = false,
    http_reqs: std.ArrayList(HttpReqOp) = .empty,
    /// Manifest `servers`: the guest reads each one's address from
    /// `HTTP_SERVER_<NAME>`.
    servers: std.ArrayList(OfficialServer) = .empty,
    /// Owns what the servers' routes point at.
    server_arena: std.heap.ArenaAllocator.State = .{},

    fn deinit(self: *OfficialExpect, alloc: std.mem.Allocator) void {
        self.server_arena.promote(alloc).deinit();
        self.servers.deinit(alloc);
        self.http_reqs.deinit(alloc);
        self.env_keys.deinit(alloc);
        self.env_vals.deinit(alloc);
        self.args.deinit(alloc);
        self.stdin.deinit(alloc);
        self.stdout.deinit(alloc);
        self.stderr.deinit(alloc);
        self.sock_ops.deinit(alloc);
    }
};

fn parseOfficialManifest(alloc: std.mem.Allocator, parsed: *const std.json.Value, out: *OfficialExpect) !void {
    // Legacy flat form ({"root": ..., "exit_code": ...}) coexists with the
    // operations form upstream (test_case.py LEGACY_CONFIG_KEYS).
    if (parsed.object.get("root")) |r| out.root = r.string;
    if (parsed.object.get("exit_code")) |ec| out.exit_code = @intCast(ec.integer);
    if (parsed.object.get("world")) |w| {
        if (std.mem.eql(u8, w.string, "wasi:http/service")) out.world_service = true;
    }
    if (parsed.object.get("servers")) |servers| {
        var arena = out.server_arena.promote(alloc);
        defer out.server_arena = arena.state;
        for (servers.array.items) |sv| try out.servers.append(alloc, try parseOfficialServer(arena.allocator(), sv));
    }
    const ops = parsed.object.get("operations") orelse return;
    for (ops.array.items) |op| {
        const ty = op.object.get("type").?.string;
        if (std.mem.eql(u8, ty, "run")) {
            if (op.object.get("env")) |env| {
                var it = env.object.iterator();
                while (it.next()) |e| {
                    try out.env_keys.append(alloc, e.key_ptr.*);
                    try out.env_vals.append(alloc, e.value_ptr.string);
                }
            }
            if (op.object.get("args")) |args| {
                for (args.array.items) |a| try out.args.append(alloc, a.string);
            }
        } else if (std.mem.eql(u8, ty, "write")) {
            // Only stdin is writable from the runner side.
            try out.stdin.appendSlice(alloc, op.object.get("payload").?.string);
        } else if (std.mem.eql(u8, ty, "read")) {
            const id = op.object.get("id").?.string;
            const payload = op.object.get("payload").?.string;
            if (std.mem.eql(u8, id, "stdout")) {
                try out.stdout.appendSlice(alloc, payload);
                out.assert_stdout = true;
            } else if (std.mem.eql(u8, id, "stderr")) {
                try out.stderr.appendSlice(alloc, payload);
                out.assert_stderr = true;
            }
        } else if (std.mem.eql(u8, ty, "wait")) {
            if (op.object.get("exit_code")) |ec| out.exit_code = @intCast(ec.integer);
        } else if (std.mem.eql(u8, ty, "request")) {
            var rop: HttpReqOp = .{
                .method = op.object.get("method").?.string,
                .path = op.object.get("path").?.string,
            };
            if (op.object.get("body")) |b| rop.body = b.string;
            if (op.object.get("headers")) |h| rop.headers = h;
            if (op.object.get("response")) |resp| {
                if (resp.object.get("status")) |st| rop.expect_status = @intCast(st.integer);
                if (resp.object.get("headers")) |h| rop.expect_headers = h;
                if (resp.object.get("body")) |b| rop.expect_body = b.string;
            }
            try out.http_reqs.append(alloc, rop);
        } else if (std.mem.eql(u8, ty, "kill")) {
            // In-process service driving: nothing to signal.
        } else if (std.mem.eql(u8, ty, "connect")) {
            try out.sock_ops.append(alloc, .{ .kind = .connect });
        } else if (std.mem.eql(u8, ty, "send")) {
            try out.sock_ops.append(alloc, .{ .kind = .send, .payload = op.object.get("payload").?.string });
        } else if (std.mem.eql(u8, ty, "recv")) {
            try out.sock_ops.append(alloc, .{ .kind = .recv, .payload = op.object.get("payload").?.string });
        }
    }
}

const OfficialServer = struct {
    name: []const u8,
    /// `kind: closed`: an address nothing listens on.
    closed: bool = false,
    routes: []const HttpEndpoint.Route = &.{},
};

/// One manifest `servers` entry, per upstream's `Server.from_config`
/// (`test-runner/wasi_test_runner/test_case.py`). `arena` owns the routes.
fn parseOfficialServer(arena: std.mem.Allocator, v: std.json.Value) !OfficialServer {
    const name = v.object.get("name").?.string;
    // The name becomes part of an environment variable (SERVER_NAME_RE).
    if (name.len == 0) return error.InvalidServerName;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidServerName;
    const kind = if (v.object.get("kind")) |k| k.string else "listening";
    if (std.mem.eql(u8, kind, "closed")) {
        if (v.object.get("endpoints") != null) return error.InvalidServer;
        return .{ .name = name, .closed = true };
    }
    if (!std.mem.eql(u8, kind, "listening")) return error.UnknownServerKind;
    var routes: std.ArrayList(HttpEndpoint.Route) = .empty;
    if (v.object.get("endpoints")) |eps| {
        for (eps.array.items) |ep| {
            const mode = if (ep.object.get("mode")) |m| m.string else "static";
            const response = ep.object.get("response");
            const reply: HttpEndpoint.Reply = if (std.mem.eql(u8, mode, "static"))
                .{ .static = try parseEndpointResponse(arena, response orelse .{ .string = "" }) }
            else if (response != null)
                return error.InvalidServer
            else if (std.mem.eql(u8, mode, "echo-body"))
                .echo_body
            else if (std.mem.eql(u8, mode, "echo-headers"))
                .echo_headers
            else
                return error.UnknownEndpointMode;
            try routes.append(arena, .{
                .method = if (ep.object.get("method")) |m| m.string else "GET",
                .path = if (ep.object.get("path")) |p| p.string else "/",
                .reply = reply,
            });
        }
    }
    return .{ .name = name, .routes = routes.items };
}

/// A static endpoint's `response`, per upstream's
/// `EndpointResponse.from_config`: a bare string is a 200 with that body.
fn parseEndpointResponse(arena: std.mem.Allocator, v: std.json.Value) !HttpEndpoint.Static {
    if (v == .string) return .{ .body = v.string };
    var out: HttpEndpoint.Static = .{};
    if (v.object.get("status")) |st| out.status = @intCast(st.integer);
    if (v.object.get("headers")) |h| out.headers = try jsonHeaders(arena, h);
    if (v.object.get("body")) |b| out.body = b.string;
    if (v.object.get("chunks")) |cs| {
        if (v.object.get("body") != null) return error.InvalidServer;
        const chunks = try arena.alloc([]const u8, cs.array.items.len);
        for (chunks, cs.array.items) |*c, item| c.* = item.string;
        out.chunks = chunks;
    }
    if (v.object.get("trailers")) |t| {
        out.trailers = try jsonHeaders(arena, t);
        if (out.trailers.len != 0 and out.chunks == null) return error.InvalidServer;
    }
    return out;
}

fn jsonHeaders(arena: std.mem.Allocator, v: std.json.Value) ![]const std.http.Header {
    const out = try arena.alloc(std.http.Header, v.object.count());
    var it = v.object.iterator();
    for (out) |*h| {
        const e = it.next().?;
        h.* = .{ .name = e.key_ptr.*, .value = e.value_ptr.string };
    }
    return out;
}

test "wasip3_official manifest: a server entry upstream rejects is refused, not run without it" {
    const cases = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "{\"name\":\"main\",\"endpoints\":[{\"mode\":\"echo-query\"}]}", .err = error.UnknownEndpointMode },
        .{ .json = "{\"name\":\"main\",\"endpoints\":[{\"mode\":\"echo-body\",\"response\":\"hi\"}]}", .err = error.InvalidServer },
        .{ .json = "{\"name\":\"main\",\"endpoints\":[{\"response\":{\"body\":\"a\",\"chunks\":[\"b\"]}}]}", .err = error.InvalidServer },
        .{ .json = "{\"name\":\"main\",\"endpoints\":[{\"response\":{\"trailers\":{\"x-t\":\"v\"}}}]}", .err = error.InvalidServer },
        .{ .json = "{\"name\":\"gone\",\"kind\":\"closed\",\"endpoints\":[]}", .err = error.InvalidServer },
        .{ .json = "{\"name\":\"main\",\"kind\":\"reset\"}", .err = error.UnknownServerKind },
        .{ .json = "{\"name\":\"a-b\"}", .err = error.InvalidServerName },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |c| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, c.json, .{});
        defer parsed.deinit();
        try testing.expectError(c.err, parseOfficialServer(arena.allocator(), parsed.value));
    }
}

test "wasip3_official manifest: a server's endpoints become the routes the endpoint serves" {
    const json =
        \\{"name":"main","endpoints":[
        \\  {"path":"/hi","response":"hi"},
        \\  {"method":"POST","path":"/e","mode":"echo-headers"},
        \\  {"path":"/c","response":{"status":201,"headers":{"x-a":"b"},"chunks":["one","two"],"trailers":{"x-t":"v"}}},
        \\  {}
        \\]}
    ;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), json, .{});
    const sv = try parseOfficialServer(arena.allocator(), parsed.value);
    try testing.expect(!sv.closed);
    try testing.expectEqual(4, sv.routes.len);
    try testing.expectEqualStrings("hi", sv.routes[0].reply.static.body);
    try testing.expectEqualStrings("POST", sv.routes[1].method);
    try testing.expectEqual(HttpEndpoint.Reply.echo_headers, sv.routes[1].reply);
    const chunked = sv.routes[2].reply.static;
    try testing.expectEqual(201, chunked.status);
    try testing.expectEqualStrings("x-a", chunked.headers[0].name);
    try testing.expectEqualStrings("two", chunked.chunks.?[1]);
    try testing.expectEqualStrings("v", chunked.trailers[0].value);
    try testing.expectEqualStrings("GET", sv.routes[3].method);
    try testing.expectEqualStrings("/", sv.routes[3].path);
    try testing.expectEqual(200, sv.routes[3].reply.static.status);
    try testing.expectEqualStrings("", sv.routes[3].reply.static.body);

    const closed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), "{\"name\":\"dead\",\"kind\":\"closed\"}", .{});
    try testing.expect((try parseOfficialServer(arena.allocator(), closed.value)).closed);
}

/// The harness-side remote client for `SockOp` manifests. `step` is the
/// `external_sock_step` hook: performs the next in-seam op (connect / send)
/// against the address the guest printed to stdout; `recv` ops stop the
/// in-seam phase (verified post-run by the harness).
const ExternalClient = struct {
    io: std.Io,
    stdout: *std.ArrayList(u8),
    ops: []const SockOp,
    next: usize = 0,
    stream: ?net.Stream = null,

    fn step(ctx_ptr: *anyopaque) bool {
        const self: *ExternalClient = @ptrCast(@alignCast(ctx_ptr));
        if (self.next >= self.ops.len) return false;
        switch (self.ops[self.next].kind) {
            .connect => {
                const addr = self.parseAddrLine() orelse return false; // not printed yet
                self.stream = addr.connect(self.io, .{ .mode = .stream, .protocol = .tcp }) catch return false;
                self.next += 1;
                return true;
            },
            .send => {
                const s = self.stream orelse return false;
                const data = [_][]const u8{self.ops[self.next].payload};
                _ = p2_sockets.netWrite(self.io, s.socket.handle, &data) catch return false;
                self.next += 1;
                return true;
            },
            .recv => return false, // post-run phase (runOfficialWasip3Test)
        }
    }

    /// Parse the LAST complete stdout line as "a.b.c.d:port" (the echo
    /// guest's Display for its bound v4 address).
    fn parseAddrLine(self: *ExternalClient) ?net.IpAddress {
        const text = self.stdout.items;
        const nl = std.mem.findScalarLast(u8, text, '\n') orelse return null;
        const line_start = if (std.mem.findScalarLast(u8, text[0..nl], '\n')) |p| p + 1 else 0;
        const line = text[line_start..nl];
        const colon = std.mem.findScalarLast(u8, line, ':') orelse return null;
        const port = std.fmt.parseInt(u16, line[colon + 1 ..], 10) catch return null;
        const ip4 = net.Ip4Address.parse(line[0..colon], port) catch return null;
        return .{ .ip4 = ip4 };
    }
};

const HttpEndpoint = @import("component_http_echo.zig").HttpEndpoint;

/// Drive the guest's `handler.handle` with one manifest `request` op and
/// assert the response.
fn runServiceRequest(built: *wasi_p2.BuiltComponent, rop: HttpReqOp) !void {
    const alloc = built.ctx.alloc;
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    if (rop.headers) |hs| {
        var it = hs.object.iterator();
        while (it.next()) |e| try headers.append(alloc, .{ .name = e.key_ptr.*, .value = e.value_ptr.string });
    }
    var resp = try serviceHandle(built, .{
        .method = rop.method,
        .path_with_query = rop.path,
        .authority = "localhost",
        .headers = headers.items,
        .body = rop.body,
    });
    defer resp.deinit(alloc);

    try testing.expectEqual(rop.expect_status, resp.status);
    if (rop.expect_headers) |ehs| {
        var it = ehs.object.iterator();
        while (it.next()) |e| {
            const found = for (resp.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, e.key_ptr.*) and std.mem.eql(u8, h.value, e.value_ptr.string)) break true;
            } else false;
            if (!found) {
                std.debug.print("[service] missing response header {s}: {s}\n", .{ e.key_ptr.*, e.value_ptr.string });
                return error.TestUnexpectedResult;
            }
        }
    }
    if (rop.expect_body) |eb| try testing.expectEqualStrings(eb, resp.body);
}

fn liveSlots(slots: anytype) usize {
    var n: usize = 0;
    for (slots) |s| n += @intFromBool(s != null);
    return n;
}

test "serviceHandle: one instance answers request after request without the ctx growing (#688)" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3_official/http-service-echo.wasm", alloc, .limited(8 << 20));
    defer alloc.free(bytes);
    var eng = try Engine.init(alloc, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(alloc);
    defer host.deinit();
    host.io = io;
    var built = try wasi_p2.buildWasiP2Component(&eng, alloc, bytes, &host, .{});
    defer built.deinit();
    const ctx = built.ctx;

    const reqs = [_]ServiceRequest{
        .{ .method = "POST", .path_with_query = "/echo", .authority = "localhost", .body = "hello, echo" },
        .{ .method = "GET", .path_with_query = "/reflect-header", .authority = "localhost", .headers = &.{.{ .name = "x-echo", .value = "ping" }} },
        .{ .method = "GET", .path_with_query = "/whatever", .authority = "localhost" },
    };
    // The host's ends go with each request; the http tables keep one
    // request's slots until the next request frees them for reuse.
    const Held = struct { bodies: usize, handles: usize, ends: usize, shareds: usize };
    const Tables = struct { fields: usize, requests: usize, responses: usize };
    const held = struct {
        fn of(c: *wasi_p2.WasiP2Ctx) Held {
            return .{
                .bodies = c.host_body_bytes.count(),
                .handles = liveSlots(c.resources.slots.items),
                .ends = liveSlots(c.streams.slots.items),
                .shareds = liveSlots(c.shared.slots.items),
            };
        }
    }.of;
    const tables = struct {
        fn of(c: *wasi_p2.WasiP2Ctx) Tables {
            return .{ .fields = c.http_fields.items.len, .requests = c.http_requests.items.len, .responses = c.http_responses.items.len };
        }
    }.of;
    const before = held(ctx);
    var after_first_round: ?Tables = null;
    for (0..3) |_| {
        for (reqs) |r| {
            var resp = try serviceHandle(&built, r);
            defer resp.deinit(alloc);
            try testing.expectEqual(before, held(ctx));
        }
        if (after_first_round) |t| try testing.expectEqual(t, tables(ctx)) else after_first_round = tables(ctx);
    }
}

test "serviceHandle: a handler that awaits the future response.new returned completes, and its response is returned (#734)" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/http_service_await_sent.wasm", alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    var eng = try Engine.init(alloc, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(alloc);
    defer host.deinit();
    host.io = io;
    var built = try wasi_p2.buildWasiP2Component(&eng, alloc, bytes, &host, .{});
    defer built.deinit();

    // Twice on one instance: no end of the first request's future is left.
    const ends = liveSlots(built.ctx.streams.slots.items);
    for (0..2) |_| {
        var resp = try serviceHandle(&built, .{ .method = "GET", .path_with_query = "/", .authority = "localhost" });
        defer resp.deinit(alloc);
        try testing.expectEqual(@as(u16, 200), resp.status);
        try testing.expectEqualStrings("hello", resp.body);
        try testing.expectEqual(ends, liveSlots(built.ctx.streams.slots.items));
    }
}

/// The corpus entry a `test "wasip3-official: <name>"` block covers, taken
/// from the block's own name.
///
/// The reconciliation below reads coverage out of `builtin.test_functions`,
/// i.e. out of the test NAMES. If the name and the argument were two
/// independent strings, a copy/paste slip could run one binary under another
/// one's title: the named binary would count as covered, never run, and the
/// set comparison would still pass. Deriving the argument from the name
/// leaves one value, so there is nothing for them to disagree about.
///
/// `@src().fn_name` inside a test block is `test.<the block's name>`; several
/// blocks append a parenthesised note, which is not part of the file stem.
fn officialCorpusName(comptime src: std.lang.SourceLocation) []const u8 {
    const marker = "test.wasip3-official: ";
    const at = std.mem.find(u8, src.fn_name, marker) orelse
        @compileError("official corpus test must be named `wasip3-official: <corpus stem>`");
    const rest = src.fn_name[at + marker.len ..];
    return if (std.mem.find(u8, rest, " (")) |sp| rest[0..sp] else rest;
}

/// Run one vendored official test end-to-end and assert its manifest.
fn runOfficialWasip3Test(comptime name: []const u8) !void {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3_official/" ++ name ++ ".wasm", alloc, .limited(8 << 20));
    defer alloc.free(bytes);

    var expect: OfficialExpect = .{};
    defer expect.deinit(alloc);
    var manifest_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (manifest_parsed) |*p| p.deinit();
    if (std.Io.Dir.cwd().readFileAlloc(io, "test/component/wasip3_official/" ++ name ++ ".json", alloc, .limited(1 << 20))) |mb| {
        defer alloc.free(mb);
        manifest_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mb, .{});
        try parseOfficialManifest(alloc, &manifest_parsed.?.value, &expect);
    } else |_| {
        // No manifest = upstream default (run, expect exit 0, no I/O asserts).
    }

    var eng = try Engine.init(alloc, .{});
    defer eng.deinit();
    var host = try wasi_host.Host.init(alloc);
    defer host.deinit();
    host.io = io;
    host.allow_network = true;

    // "root" preopen: copy the vendored tree into a fresh tmp dir (the guest
    // mutates it) and map it as guest "/" (the upstream wasmtime adapter's
    // `--dir root::/`).
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    if (expect.root) |root_name| {
        const src_path = try alloc.print("test/component/wasip3_official/{s}", .{root_name});
        defer alloc.free(src_path);
        var src_dir = try std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true });
        defer src_dir.close(io);
        var it = src_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const data = try src_dir.readFileAlloc(io, entry.name, alloc, .limited(1 << 20));
            defer alloc.free(data);
            try tmp.dir.writeFile(io, .{ .sub_path = entry.name, .data = data });
        }
        _ = try host.addPreopen(tmp.dir.handle, "/");
    }

    // argv[0] = the test's own basename (the upstream runner launches by name).
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, name ++ ".wasm");
    try argv.appendSlice(alloc, expect.args.items);
    try host.setArgs(argv.items);
    var endpoints: std.ArrayList(*HttpEndpoint) = .empty;
    defer {
        for (endpoints.items) |ep| ep.stop();
        endpoints.deinit(alloc);
    }
    var server_env = std.heap.ArenaAllocator.init(alloc);
    defer server_env.deinit();
    for (expect.servers.items) |sv| {
        const port = if (sv.closed) try HttpEndpoint.reserveClosedPort(io) else port: {
            try endpoints.ensureUnusedCapacity(alloc, 1);
            const ep = try HttpEndpoint.start(io, sv.routes);
            endpoints.appendAssumeCapacity(ep);
            break :port ep.port;
        };
        const env_alloc = server_env.allocator();
        const key = try env_alloc.print("HTTP_SERVER_{s}", .{sv.name});
        _ = std.ascii.upperString(key, key);
        try expect.env_keys.append(alloc, key);
        try expect.env_vals.append(alloc, try env_alloc.print("127.0.0.1:{d}", .{port}));
    }
    if (expect.env_keys.items.len > 0) try host.setEnvs(expect.env_keys.items, expect.env_vals.items);
    host.stdin_bytes = expect.stdin.items;

    var stdout_cap: std.ArrayList(u8) = .empty;
    defer stdout_cap.deinit(alloc);
    var stderr_cap: std.ArrayList(u8) = .empty;
    defer stderr_cap.deinit(alloc);
    host.stdout_buffer = &stdout_cap;
    host.stderr_buffer = &stderr_cap;

    if (expect.world_service) {
        // Service world: no cli/run export — build once, then drive the
        // exported handler per manifest `request` op (ADR-0205 D-3).
        var built = try wasi_p2.buildWasiP2Component(&eng, alloc, bytes, &host, .{});
        defer built.deinit();
        for (expect.http_reqs.items) |rop| {
            runServiceRequest(&built, rop) catch |err| {
                std.debug.print("[official {s}] service request {s} {s} failed: {t}; guest stderr:\n{s}\n", .{ name, rop.method, rop.path, err, stderr_cap.items });
                return err;
            };
        }
        try testing.expectEqual(@as(?u32, expect.exit_code), host.exit_code orelse 0);
        return;
    }
    if (expect.sock_ops.items.len > 0) {
        // Socket-operations manifest (sockets-echo): the harness is the
        // remote client. Build first so the external-actor seam can be
        // installed on the component ctx, then drive.
        var built = try wasi_p2.buildWasiP2Component(&eng, alloc, bytes, &host, .{});
        defer built.deinit();
        var client = ExternalClient{ .io = io, .stdout = &stdout_cap, .ops = expect.sock_ops.items };
        defer if (client.stream) |s| s.close(io);
        built.ctx.external_sock_step = ExternalClient.step;
        built.ctx.external_sock_ctx = &client;
        driveAsyncMain(&built) catch |err| {
            std.debug.print("[official {s}] runner error {t}; guest stderr:\n{s}\n", .{ name, err, stderr_cap.items });
            return err;
        };
        // Post-run ops: the echoed bytes (and FIN) are buffered on our fd.
        for (expect.sock_ops.items[client.next..]) |op| {
            try testing.expectEqual(@as(@TypeOf(op.kind), .recv), op.kind);
            const s = client.stream orelse return error.TestUnexpectedResult;
            const buf = try alloc.alloc(u8, op.payload.len);
            defer alloc.free(buf);
            var got: usize = 0;
            while (got < buf.len) {
                var bufs = [_][]u8{buf[got..]};
                const n = try p2_sockets.netRead(io, s.socket.handle, &bufs);
                if (n == 0) break;
                got += n;
            }
            try testing.expectEqualStrings(op.payload, buf[0..got]);
        }
    } else wasi_p2.runWasiMain(&eng, alloc, bytes, &host, .{}) catch |err| {
        // Surface the guest's own report (a rust assert panic lands on
        // stderr) — the raw trap code alone is undebuggable.
        std.debug.print("[official {s}] runner error {t}; guest stderr:\n{s}\n", .{ name, err, stderr_cap.items });
        return err;
    };
    try testing.expectEqual(@as(?u32, expect.exit_code), host.exit_code orelse 0);
    if (expect.assert_stdout) try testing.expectEqualStrings(expect.stdout.items, stdout_cap.items);
    if (expect.assert_stderr) try testing.expectEqualStrings(expect.stderr.items, stderr_cap.items);
}

test "wasip3-official: cli-env" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: cli-exit" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: cli-stdio" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: cli-stdio-roundtrip" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: cli-stdout-flush" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: cli-terminal" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: monotonic-clock (async wait-until/wait-for timers)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: multi-clock-wait (20 interleaved wait-until subtasks)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: random (incl. cached insecure-seed)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: wall-clock" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: run-with-err (exit code 1)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}

test "wasip3-official: filesystem-stat" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-io (file via-stream data plane)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-advise" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-dotdot" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-flags-and-type" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-hard-links" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-is-same-object" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-metadata-hash" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-mkdir-rmdir" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-open-errors" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-read-directory" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-rename" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-set-size" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: filesystem-unlink-errors" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}

test "wasip3-official: sockets-tcp-properties (TCP option store)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-udp-properties (UDP option store)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-udp-bind (bind + address validation)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-tcp-bind (REUSEADDR + addrinuse contracts)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-tcp-connect (incl. explicit-bind connect)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-fields (fields resource, RFC 9110 validation)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-request (method/scheme/path/authority validation)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-response (status code + immutable headers)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-service (handler export + body capture)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-service-echo (request body + header reflection)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-service-uri (scheme/authority set by host)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client (client.send against the manifest's echo-body server)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-chunked (a chunked response body, then its trailers)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-headers (request headers as the server received them)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-method (each method reaches its own route)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-path (path and query sent as written)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-path-none (no path-with-query sends /)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-send-errors (refused connection, unresolvable host)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-sent (a send that fails resolves the sent future with an error)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-status (200, 201, 418, 500, and 404 off the routes)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-trailers (request trailers as the server received them)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: http-client-trailer-error (trailers that resolve to an error fail the send)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}

test "wasip3-official: http-request-options (timeouts + immutable child)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-udp-connect" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-udp-send" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-udp-receive" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-tcp-listen" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-tcp-send" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-tcp-receive" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}
test "wasip3-official: sockets-echo (join! interleaved data plane)" {
    try runOfficialWasip3Test(comptime officialCorpusName(@src()));
}

/// The vendored corpus root, relative to the repo root. The test blocks
/// above reach it through `runOfficialWasip3Test`, which builds the same
/// prefix from a comptime name.
const wasip3_official_root = "test/component/wasip3_official";

// ADR-0210 — the denominator behind README's "N/N green on all three
// supported OSes" for the official wasm32-wasip3 corpus.
//
// Every `.wasm` in the corpus does have a `test "wasip3-official: …"` block
// above, but nothing checked that, and the two sides drift in opposite ways:
//
//   corpus -> covered   a newly vendored binary that nobody writes a block
//                       for is simply never run, and the lane stays green
//                       over a corpus it no longer covers.
//   covered -> corpus   a block naming a binary that regen removed fails on
//                       the file read, which is loud — but only once the
//                       block still exists to fail, so it is checked here
//                       too rather than relied on.
//
// The covered set is read from `builtin.test_functions` rather than from a
// second hand-written list: a list would be one more copy of the names,
// and a copy is the thing this test exists to stop.
//
// CAVEAT: `-Dtest-filter` removes tests from `test_functions`, so a filter
// that keeps THIS block while dropping the others reports them all as uncovered.
// This block is deliberately NOT named `wasip3-official: …`, so the obvious
// filter drops this block instead — the harmless direction. No build step
// passes a filter (`test-all` does not), and the failure names itself below.
test "wasip3_official corpus: every vendored binary has a block that runs it" {
    const builtin = @import("builtin");
    const alloc = testing.allocator;

    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // `<module path>.test.wasip3-official: <name>[ (note)]` — the block's own
    // name carries the corpus entry it covers, so it is the source of truth.
    const marker = ".test.wasip3-official: ";
    var covered: std.ArrayList([]const u8) = .empty;
    defer covered.deinit(alloc);
    for (builtin.test_functions) |t| {
        const at = std.mem.find(u8, t.name, marker) orelse continue;
        var name = t.name[at + marker.len ..];
        // Several blocks append a parenthesised note ("(async wait-until/…)").
        if (std.mem.find(u8, name, " (")) |sp| name = name[0..sp];
        try covered.append(alloc, name);
    }

    var root = std.Io.Dir.cwd().openDir(io, wasip3_official_root, .{ .iterate = true }) catch |err| {
        // ADR-0174 — the corpus is committed, so an unopenable root is a path
        // or checkout failure. It must never read as "0 entries, all green".
        std.debug.print(
            "wasip3-official corpus root '{s}' not openable: {t}\n" ++
                "  the corpus is committed — regen with scripts/vendor_wasip3_official.sh\n",
            .{ wasip3_official_root, err },
        );
        return error.TestUnexpectedResult;
    };
    defer root.close(io);

    var vendored: u32 = 0;
    var uncovered: u32 = 0;
    var it = root.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".wasm")) continue;
        vendored += 1;
        const stem = entry.name[0 .. entry.name.len - ".wasm".len];
        var found = false;
        for (covered.items) |c| {
            if (std.mem.eql(u8, c, stem)) found = true;
        }
        if (!found) {
            uncovered += 1;
            std.debug.print(
                "UNCOVERED  {s}/{s}: vendored, but no `test \"wasip3-official: {s}\"` block runs it\n",
                .{ wasip3_official_root, entry.name, stem },
            );
        }
    }

    var absent: u32 = 0;
    for (covered.items) |c| {
        const rel = try alloc.print("{s}.wasm", .{c});
        defer alloc.free(rel);
        root.access(io, rel, .{}) catch {
            absent += 1;
            std.debug.print(
                "ABSENT  a test block covers '{s}', but {s}/{s} is not in the corpus\n",
                .{ c, wasip3_official_root, rel },
            );
        };
    }

    // Always print the count. The claim this lane backs is a NUMBER, and an
    // OK/NG verdict is how a lane running over a fraction of its corpus reads
    // as green (ADR-0174). Same vocabulary as `test/wasi/official_runner.zig`
    // and the wasm-3.0 assert lane.
    std.debug.print(
        "wasip3_official: {d} covered, {d} uncovered, {d} absent, {d} vendored\n",
        .{ covered.items.len, uncovered, absent, vendored },
    );

    if (vendored == 0) {
        // Reachable with an openable-but-empty root, where every check above
        // passes vacuously.
        std.debug.print("the corpus root holds no .wasm — regen with scripts/vendor_wasip3_official.sh\n", .{});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(u32, 0), uncovered);
    try testing.expectEqual(@as(u32, 0), absent);
    try testing.expectEqual(@as(usize, vendored), covered.items.len);
}
