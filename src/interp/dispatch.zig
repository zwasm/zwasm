//! The interpreter's dispatch loop: `runFrame` is a `while` over
//! `[]const ZirInstr` indexed by `pc`, calling each op's handler
//! through `DispatchTable.interp`. Per ROADMAP §A12 the dispatcher
//! does not branch on feature flags; an unbound slot is
//! `Trap.Unreachable`.
//!
//! It diverges from wasm3's tail-called handlers (`m3_exec.c`): in
//! Phase 2 the Zig 0.16 toolchain did not guarantee tail-call
//! elimination. #680 holds the measured cost per dispatched
//! instruction and the two layers of change.
//!
//! Zone 2 — may import Zone 0 + 1 + sibling `src/runtime/runtime.zig`.

const std = @import("std");

pub const zir = @import("../ir/zir.zig");
const dispatch_table = @import("../ir/dispatch_table.zig");
const runtime = @import("../runtime/runtime.zig");
const trap_trace = @import("trap_trace.zig");

const ZirInstr = zir.ZirInstr;
const ZirOp = zir.ZirOp;
const DispatchTable = dispatch_table.DispatchTable;
const Runtime = runtime.Runtime;
const Trap = runtime.Trap;

/// Run a single instruction by looking up its handler in `table` and
/// invoking it. An unbound slot returns `Trap.Unreachable` per
/// ROADMAP §A12 — the alternative would be silent passthrough.
pub fn step(
    rt: *Runtime,
    table: *const DispatchTable,
    instr: *const ZirInstr,
) anyerror!void {
    return stepAs(true, rt, table, instr);
}

/// `step`, with the trace work compiled in only when `traced`.
inline fn stepAs(
    comptime traced: bool,
    rt: *Runtime,
    table: *const DispatchTable,
    instr: *const ZirInstr,
) anyerror!void {
    const idx = @backingInt(instr.op);
    if (idx >= dispatch_table.N_OPS) return Trap.Unreachable;
    const handler = table.interp[idx] orelse return Trap.Unreachable;
    if (comptime !traced) return handler(rt.toOpaque(), instr);
    const saved_pc = if (rt.frame_len > 0) rt.currentFrame().pc else 0;
    try handler(rt.toOpaque(), instr);
    if (rt.trace_cb) |cb| {
        cb(rt.trace_ctx.?, .{
            .pc = saved_pc,
            .op = instr.op,
            .operand_top = if (rt.operand_len > 0) rt.operand_buf[rt.operand_len - 1] else null,
            .frame_depth = rt.frame_len,
        });
    }
}

/// `run`'s per-instruction loop over one frame's `instrs`, in two
/// copies: `RunFrame(true)` reports each instruction to
/// `Runtime.trace_cb`, `RunFrame(false)` has no trace work at all.
/// The interpreter's speed moves by up to 13% with where this loop sits
/// against a 64-byte boundary (#541, Zen 3). `noinline` keeps a change
/// to `run` from moving it; `align(64)` keeps a change to code laid
/// out before it from moving it. The handlers move it by up to 12%
/// with their distance from this loop (#548), so both copies and every
/// handler sit in `dispatch_table.text_section`, where only
/// interpreter code lies between them.
fn RunFrame(comptime traced: bool) type {
    return struct {
        noinline fn runFrame(
            rt: *Runtime,
            table: *const DispatchTable,
            f: *runtime.Frame,
            instrs: []const ZirInstr,
        ) align(64) linksection(dispatch_table.text_section) anyerror!void {
            while (f.pc < instrs.len and !f.done) {
                // ADR-0179 #3a: throttled cooperative-interrupt poll so a tight
                // `(loop (br 0))` with no calls is still interruptible. Zero cost
                // when no flag is configured (one predictable optional-unwrap).
                if (rt.interrupt) |flag| {
                    rt.interrupt_tick +%= 1;
                    if (rt.interrupt_tick & runtime.Runtime.INTERRUPT_CHECK_MASK == 0 and
                        flag.load(.monotonic) != 0) return Trap.Interrupted;
                }
                // ADR-0179 #3b: deterministic fuel — exact per-instruction decrement
                // (no throttle, unlike the interrupt poll), trap at exhaustion.
                if (rt.fuel) |*remaining| {
                    if (remaining.* == 0) return Trap.OutOfFuel;
                    remaining.* -= 1;
                }
                const cur = f.pc;
                try stepAs(traced, rt, table, &instrs[cur]);
                if (f.pc == cur) f.pc += 1;
            }
        }
    };
}

/// A `RunFrame` copy's address, for `api/instance.zig`'s test that the
/// loop and the handlers share one section.
pub fn runFrameAddress(comptime traced: bool) usize {
    return @intFromPtr(&RunFrame(traced).runFrame);
}

/// Walk an instruction sequence linearly. The loop tracks `pc`
/// on the **current frame** (`rt.currentFrame().pc`) so control-
/// flow handlers (`br` / `br_if` / `br_table` / `return` / `if`
/// / `else` / `end`) can mutate it directly. If a handler does
/// not change `pc`, the loop advances by 1.
///
/// If no frame is active when `run` is called, an ephemeral frame
/// (empty sig + empty locals) is pushed for the duration. This
/// keeps small handler tests green without forcing every test to
/// stage a full frame.
///
/// `run` reads `rt.trace_cb` once, on entry, and the tail calls it
/// switches to keep that choice. A callback set while `run` is on the
/// stack is seen from the next `run` entry (a non-tail call or a host
/// entry); clearing it stops the events at once.
pub fn run(
    rt: *Runtime,
    table: *const DispatchTable,
    initial_instrs: []const ZirInstr,
) anyerror!void {
    const saved_table = rt.table;
    rt.table = table;
    defer rt.table = saved_table;

    const entry_depth = rt.frame_len;
    const ephemeral = rt.frame_len == 0;
    if (ephemeral) {
        const empty_sig: zir.FuncType = .{ .params = &.{}, .results = &.{} };
        try rt.pushFrame(.{
            .sig = empty_sig,
            .locals = &.{},
            .operand_base = rt.operand_len,
            .pc = 0,
        });
    }
    defer if (ephemeral) {
        _ = rt.popFrame();
    };

    // Trampoline state (10.TC interp trampoline; D-187 discharge).
    // Each tail-call switch allocates fresh callee locals; the
    // PREVIOUS iteration's trampoline alloc is freed at the
    // start of the next switch. The locals for the LAST callee
    // in the chain are freed at exit (defer). The initial
    // frame's locals — alloc'd by the caller of dispatch.run
    // (`Instance.invoke` / `mvp.invoke`) — are NOT touched here;
    // the caller's own defer-free retains ownership.
    var prev_trampoline_locals: ?[]runtime.Value = null;
    defer if (prev_trampoline_locals) |l| rt.alloc.free(l);

    // Each branch catches its own error: one `catch` over the two results
    // would merge them into a value and test it again on every entry.
    if (rt.trace_cb != null)
        runTrampoline(true, rt, table, initial_instrs, &prev_trampoline_locals) catch |err| return leave(rt, entry_depth, err)
    else
        runTrampoline(false, rt, table, initial_instrs, &prev_trampoline_locals) catch |err| return leave(rt, entry_depth, err);
}

/// ADR-0232 D2: the frame `run` owns joins the trap trace as an error
/// leaves. Called before `run`'s defers, while a tail callee's locals are
/// still allocated. At another depth the frame is not this call's (one
/// `run` pushed for itself, or a tail switch that failed after popping).
/// An exception may yet be caught, so it records nothing.
inline fn leave(rt: *Runtime, entry_depth: u32, err: anyerror) anyerror {
    if (err != error.UncaughtException and entry_depth > 0 and rt.frame_len == entry_depth)
        trap_trace.record(rt.currentFrame());
    return err;
}

fn runTrampoline(
    comptime traced: bool,
    rt: *Runtime,
    table: *const DispatchTable,
    initial_instrs: []const ZirInstr,
    prev_trampoline_locals: *?[]runtime.Value,
) anyerror!void {
    var instrs = initial_instrs;
    while (true) {
        const f = rt.currentFrame();
        f.pc = 0;
        f.done = false;
        try RunFrame(traced).runFrame(rt, table, f, instrs);

        const next_callee = rt.pending_tail_call orelse break;
        rt.pending_tail_call = null;

        // Tail-call frame switch: caller already marked done by
        // `returnCallOp` (sig leaves args at top of operand
        // stack: operand_buf[caller.operand_base..operand_len]).
        // Pop caller frame, alloc fresh callee locals, pop args
        // into locals, zero-init declared locals, push callee.
        _ = rt.popFrame();

        const params_len = next_callee.sig.params.len;
        const total = params_len + next_callee.locals.len;
        const new_locals = try rt.alloc.alloc(runtime.Value, total);

        // Pop args in reverse so last param popped first lands at
        // locals[params_len-1]. operand_len underflow guard
        // mirrors `mvp.invoke`'s defensive check.
        var i: usize = params_len;
        while (i > 0) {
            i -= 1;
            if (rt.operand_len == 0) {
                rt.alloc.free(new_locals);
                return error.StackOverflow;
            }
            new_locals[i] = rt.popOperand();
        }
        var j: usize = params_len;
        while (j < total) : (j += 1) new_locals[j] = runtime.Value.zero;

        rt.pushFrame(.{
            .sig = next_callee.sig,
            .locals = new_locals,
            .operand_base = rt.operand_len,
            .pc = 0,
            .func = next_callee,
        }) catch |e| {
            rt.alloc.free(new_locals);
            return @as(anyerror!void, e);
        };

        // Free PREVIOUS iteration's trampoline alloc — that
        // frame just got popped, and the alloc is no longer
        // referenced. The very first switch has nothing to free
        // (the popped frame's locals belong to the caller of
        // dispatch.run, not the trampoline).
        if (prev_trampoline_locals.*) |l| rt.alloc.free(l);
        prev_trampoline_locals.* = new_locals;

        // Switch to the callee's instruction stream — without this
        // the outer loop would re-run the caller's instrs against
        // the new frame and tail-call indefinitely.
        instrs = next_callee.instrs.items;
    }
}

// ============================================================
// Tests
// ============================================================

const testing = std.testing;

const StubHandlers = struct {
    fn nop(_: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        // Test stub — intentionally empty.
    }

    fn pushI32Const(opaque_ctx: *dispatch_table.InterpCtx, instr: *const ZirInstr) anyerror!void {
        const rt = Runtime.fromOpaque(opaque_ctx);
        const v: i32 = @bitCast(@as(u32, @truncate(instr.payload)));
        try rt.pushOperand(.{ .i32 = v });
    }
};

fn buildSmokeTable() DispatchTable {
    var t = DispatchTable.init();
    t.interp[@backingInt(ZirOp.nop)] = StubHandlers.nop;
    t.interp[@backingInt(ZirOp.@"i32.const")] = StubHandlers.pushI32Const;
    return t;
}

test "runFrame stays 64-byte aligned (#541)" {
    inline for (.{ false, true }) |traced| {
        try testing.expectEqual(@as(?usize, 64), @typeInfo(@TypeOf(&RunFrame(traced).runFrame)).pointer.attrs.@"align");
    }
}

test "step: unbound op slot returns Trap.Unreachable" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = DispatchTable.init();
    const instr: ZirInstr = .{ .op = .@"i32.const", .payload = 0, .extra = 0 };
    try testing.expectError(Trap.Unreachable, step(&rt, &table, &instr));
}

test "step: bound i32.const handler pushes the payload" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = buildSmokeTable();

    const instr: ZirInstr = .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(@as(i32, 42)))), .extra = 0 };
    try step(&rt, &table, &instr);

    try testing.expectEqual(@as(u32, 1), rt.operand_len);
    try testing.expectEqual(@as(i32, 42), rt.popOperand().i32);
}

test "run: walks sequence, leaves operand stack with the const sequence" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = buildSmokeTable();

    const instrs = [_]ZirInstr{
        .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(@as(i32, 1)))), .extra = 0 },
        .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(@as(i32, 2)))), .extra = 0 },
        .{ .op = .nop, .payload = 0, .extra = 0 },
        .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(@as(i32, 3)))), .extra = 0 },
    };
    try run(&rt, &table, &instrs);

    try testing.expectEqual(@as(u32, 3), rt.operand_len);
    try testing.expectEqual(@as(i32, 3), rt.popOperand().i32);
    try testing.expectEqual(@as(i32, 2), rt.popOperand().i32);
    try testing.expectEqual(@as(i32, 1), rt.popOperand().i32);
}

const TraceSink = struct {
    events: [16]runtime.TraceEvent = undefined,
    len: u32 = 0,

    fn cb(ctx: *anyopaque, ev: runtime.TraceEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.len < self.events.len) {
            self.events[self.len] = ev;
            self.len += 1;
        }
    }
};

fn i32Const(v: i32) ZirInstr {
    return .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(v))), .extra = 0 };
}

/// Handlers that set or clear the callback, call into a nested `run` the
/// way `mvp.invoke` does, or tail-call the way `mvp.signalTailCall` does.
const TraceSwitch = struct {
    var sink: TraceSink = .{};
    var inner: []const ZirInstr = &.{};
    var tail_callee: ?*const zir.ZirFunc = null;

    fn setCb(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        const rt = Runtime.fromOpaque(opaque_ctx);
        rt.trace_cb = TraceSink.cb;
        rt.trace_ctx = @ptrCast(&sink);
    }

    fn clearCb(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        Runtime.fromOpaque(opaque_ctx).trace_cb = null;
    }

    fn callInner(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        const rt = Runtime.fromOpaque(opaque_ctx);
        try rt.pushFrame(.{
            .sig = .{ .params = &.{}, .results = &.{} },
            .locals = &.{},
            .operand_base = rt.operand_len,
            .pc = 0,
        });
        defer _ = rt.popFrame();
        try run(rt, rt.table.?, inner);
    }

    fn tailCall(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        const rt = Runtime.fromOpaque(opaque_ctx);
        rt.pending_tail_call = tail_callee.?;
        rt.currentFrame().done = true;
    }

    fn table() DispatchTable {
        sink = .{};
        inner = &.{};
        tail_callee = null;
        var t = buildSmokeTable();
        t.interp[@backingInt(ZirOp.nop)] = setCb;
        t.interp[@backingInt(ZirOp.drop)] = clearCb;
        t.interp[@backingInt(ZirOp.call)] = callInner;
        t.interp[@backingInt(ZirOp.return_call)] = tailCall;
        return t;
    }
};

test "trace_cb: receives one event per dispatched instruction" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = buildSmokeTable();

    var sink: TraceSink = .{};
    rt.trace_cb = TraceSink.cb;
    rt.trace_ctx = @ptrCast(&sink);

    const instrs = [_]ZirInstr{
        i32Const(11),
        .{ .op = .nop, .payload = 0, .extra = 0 },
        i32Const(22),
    };
    try run(&rt, &table, &instrs);

    try testing.expectEqual(@as(u32, 3), sink.len);
    try testing.expectEqual(ZirOp.@"i32.const", sink.events[0].op);
    try testing.expectEqual(@as(i32, 11), sink.events[0].operand_top.?.i32);
    try testing.expectEqual(ZirOp.nop, sink.events[1].op);
    try testing.expectEqual(@as(i32, 11), sink.events[1].operand_top.?.i32);
    try testing.expectEqual(ZirOp.@"i32.const", sink.events[2].op);
    try testing.expectEqual(@as(i32, 22), sink.events[2].operand_top.?.i32);
}

test "trace_cb: run with no callback runs every instruction" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = buildSmokeTable();
    // rt.trace_cb left null by default.

    const instrs = [_]ZirInstr{i32Const(5)};
    try run(&rt, &table, &instrs);
    try testing.expectEqual(@as(u32, 1), rt.operand_len);
}

test "trace_cb: a callback set during run is seen from the next run entry" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = TraceSwitch.table();

    const inner = [_]ZirInstr{i32Const(2)};
    TraceSwitch.inner = &inner;
    const outer = [_]ZirInstr{
        .{ .op = .nop, .payload = 0, .extra = 0 },
        i32Const(1),
        .{ .op = .call, .payload = 0, .extra = 0 },
        i32Const(3),
    };
    try run(&rt, &table, &outer);

    // The nested run is traced; the outer run, before and after it, is not.
    try testing.expectEqual(@as(u32, 1), TraceSwitch.sink.len);
    try testing.expectEqual(@as(i32, 2), TraceSwitch.sink.events[0].operand_top.?.i32);
    try testing.expectEqual(@as(u32, 2), TraceSwitch.sink.events[0].frame_depth);

    const next = [_]ZirInstr{i32Const(4)};
    try run(&rt, &table, &next);
    try testing.expectEqual(@as(u32, 2), TraceSwitch.sink.len);
    try testing.expectEqual(@as(i32, 4), TraceSwitch.sink.events[1].operand_top.?.i32);
}

test "trace_cb: a callback cleared during run stops the events at once" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = TraceSwitch.table();
    rt.trace_cb = TraceSink.cb;
    rt.trace_ctx = @ptrCast(&TraceSwitch.sink);

    const instrs = [_]ZirInstr{
        i32Const(1),
        .{ .op = .drop, .payload = 0, .extra = 0 },
        i32Const(2),
    };
    try run(&rt, &table, &instrs);

    try testing.expectEqual(@as(u32, 1), TraceSwitch.sink.len);
    try testing.expectEqual(@as(i32, 1), TraceSwitch.sink.events[0].operand_top.?.i32);
    try testing.expectEqual(@as(u32, 2), rt.operand_len);
}

test "trace_cb: a tail call keeps the choice made at run entry" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    const table = TraceSwitch.table();

    var callee = zir.ZirFunc.init(0, .{ .params = &.{}, .results = &.{} }, &.{});
    defer callee.deinit(testing.allocator);
    try callee.instrs.append(testing.allocator, i32Const(2));
    TraceSwitch.tail_callee = &callee;

    // Untraced entry: the callback set before the tail call does not reach the callee.
    const set_then_tail = [_]ZirInstr{
        .{ .op = .nop, .payload = 0, .extra = 0 },
        .{ .op = .return_call, .payload = 0, .extra = 0 },
    };
    try run(&rt, &table, &set_then_tail);
    try testing.expectEqual(@as(u32, 0), TraceSwitch.sink.len);

    // Traced entry: the callee is traced too.
    const tail = [_]ZirInstr{
        i32Const(1),
        .{ .op = .return_call, .payload = 0, .extra = 0 },
    };
    try run(&rt, &table, &tail);
    try testing.expectEqual(@as(u32, 3), TraceSwitch.sink.len);
    try testing.expectEqual(ZirOp.return_call, TraceSwitch.sink.events[1].op);
    try testing.expectEqual(@as(i32, 2), TraceSwitch.sink.events[2].operand_top.?.i32);
}

test "run: bubbles handler trap and stops iteration" {
    var rt = Runtime.init(testing.allocator);
    defer rt.deinit();
    var t = DispatchTable.init();
    t.interp[@backingInt(ZirOp.@"i32.const")] = StubHandlers.pushI32Const;
    // .nop slot left null → step returns Trap.Unreachable on the second instr.

    const instrs = [_]ZirInstr{
        .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(@as(i32, 7)))), .extra = 0 },
        .{ .op = .nop, .payload = 0, .extra = 0 },
        .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(@as(i32, 99)))), .extra = 0 },
    };
    try testing.expectError(Trap.Unreachable, run(&rt, &t, &instrs));

    // 7 was pushed before the trap; 99 was not reached.
    try testing.expectEqual(@as(u32, 1), rt.operand_len);
    try testing.expectEqual(@as(i32, 7), rt.popOperand().i32);
}
