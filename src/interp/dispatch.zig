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
const debug = runtime.debug;

/// Run a single instruction by looking up its handler in `table` and
/// invoking it. An unbound slot returns `Trap.Unreachable` per
/// ROADMAP §A12 — the alternative would be silent passthrough.
pub fn step(
    rt: *Runtime,
    table: *const DispatchTable,
    instr: *const ZirInstr,
) anyerror!void {
    return stepInline(rt, table, instr);
}

inline fn stepInline(
    rt: *Runtime,
    table: *const DispatchTable,
    instr: *const ZirInstr,
) anyerror!void {
    const idx = @backingInt(instr.op);
    if (idx >= dispatch_table.N_OPS) return Trap.Unreachable;
    const handler = table.interp[idx] orelse return Trap.Unreachable;
    return handler(rt.toOpaque(), instr);
}

/// What the hooked loop passes to the controller.
const Hook = struct { d: *debug.Debugger, instance_id: u64 };

fn HookArg(comptime hooked: bool) type {
    return if (hooked) Hook else void;
}

/// `run`'s per-instruction loop over one frame's `instrs`, in two
/// copies: `RunFrame(true)` asks the attached debugger before each
/// instruction (ADR-0240), `RunFrame(false)` has no debugger work at all.
/// The interpreter's speed moves by up to 13% with where this loop sits
/// against a 64-byte boundary (#541, Zen 3). `noinline` keeps a change
/// to `run` from moving it; `align(64)` keeps a change to code laid
/// out before it from moving it. The handlers move it by up to 12%
/// with their distance from this loop (#548), so both copies and every
/// handler sit in `dispatch_table.text_section`, where only
/// interpreter code lies between them.
fn RunFrame(comptime hooked: bool) type {
    return struct {
        noinline fn runFrame(
            rt: *Runtime,
            table: *const DispatchTable,
            f: *runtime.Frame,
            instrs: []const ZirInstr,
            hook: HookArg(hooked),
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
                if (comptime hooked) {
                    if (debug.atInstruction(hook.d, hook.instance_id, f) == .abort) return Trap.Interrupted;
                }
                try stepInline(rt, table, &instrs[cur]);
                if (f.pc == cur) f.pc += 1;
            }
        }
    };
}

/// A `RunFrame` copy's address, for `api/instance.zig`'s test that the
/// loop and the handlers share one section.
pub fn runFrameAddress(comptime hooked: bool) usize {
    return @intFromPtr(&RunFrame(hooked).runFrame);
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
/// `run` reads the Engine's debugger once, on entry, and the tail calls it
/// switches to keep that choice (ADR-0240 D3): a debugger attached while
/// `run` is on the stack is seen from the next `run` entry.
pub fn run(
    rt: *Runtime,
    table: *const DispatchTable,
    initial_instrs: []const ZirInstr,
) anyerror!void {
    // Tested before anything else, so that without a debugger `run` is the
    // body below and nothing of the hooked path is in its frame. Without
    // `-Ddebugger` there is no test (ADR-0240 D12).
    if (comptime debug.enabled) {
        if (debug.attachedTo(rt)) |d| return runHooked(d, rt, table, initial_instrs);
    }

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
    // The tail-call switches share one locals buffer, allocated
    // at the first switch and replaced when a callee outgrows it
    // (`runTrampoline`); it is freed at exit (defer). The initial
    // frame's locals — alloc'd by the caller of dispatch.run
    // (`Instance.invoke` / `mvp.invoke`) — are NOT touched here;
    // the caller's own defer-free retains ownership.
    var prev_trampoline_locals: ?[]runtime.Value = null;
    defer if (prev_trampoline_locals) |l| rt.unorderedAlloc().free(l);

    runTrampoline(false, rt, table, initial_instrs, &prev_trampoline_locals, {}) catch |err| return leave(rt, entry_depth, err);
}

/// ADR-0240 D4: `run` with a debugger attached. It owns the same table
/// save, ephemeral frame and trampoline state as `run`, in the same order.
/// The link lives in this frame and is on the chain while `on_trap` runs.
/// The depth is counted so that no callback runs at depth 0 (D9); its
/// decrement comes after the link is popped, and the outermost exit may
/// free `d`, which nothing after it reads.
noinline fn runHooked(
    d: *debug.Debugger,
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

    var prev_trampoline_locals: ?[]runtime.Value = null;
    defer if (prev_trampoline_locals) |l| rt.unorderedAlloc().free(l);

    const engine = d.engine;
    debug.enterCall(engine);
    defer debug.exitCall(engine);

    var link: debug.Link = .{ .rt = rt, .entry_depth = entry_depth, .instance_id = debug.instanceId(rt), .prev = d.chain };
    const push = if (d.chain) |top| top.rt != rt else true;
    if (push) d.chain = &link;
    defer if (push) {
        d.chain = link.prev;
    };

    const hook: Hook = .{ .d = d, .instance_id = link.instance_id };
    runTrampoline(true, rt, table, initial_instrs, &prev_trampoline_locals, hook) catch |err| {
        if (owns(rt, entry_depth, err)) {
            const first = trap_trace.isEmpty();
            const f = rt.currentFrame();
            trap_trace.record(f);
            // ADR-0240 D6: once per failure, at the frame that began its trace.
            if (first and !trap_trace.isEmpty() and err != error.ProcExit) debug.atTrap(d, hook.instance_id, f, err);
        }
        return err;
    };
}

/// ADR-0232 D2: the frame `run` owns joins the trap trace as an error
/// leaves. Called before `run`'s defers, while a tail callee's locals are
/// still allocated. At another depth the frame is not this call's (one
/// `run` pushed for itself).
/// An exception may yet be caught, so it records nothing.
inline fn leave(rt: *Runtime, entry_depth: u32, err: anyerror) anyerror {
    if (owns(rt, entry_depth, err)) trap_trace.record(rt.currentFrame());
    return err;
}

inline fn owns(rt: *Runtime, entry_depth: u32, err: anyerror) bool {
    return err != error.UncaughtException and entry_depth > 0 and rt.frame_len == entry_depth;
}

fn runTrampoline(
    comptime hooked: bool,
    rt: *Runtime,
    table: *const DispatchTable,
    initial_instrs: []const ZirInstr,
    prev_trampoline_locals: *?[]runtime.Value,
    hook: HookArg(hooked),
) anyerror!void {
    var instrs = initial_instrs;
    while (true) {
        const f = rt.currentFrame();
        f.pc = 0;
        f.done = false;
        try RunFrame(hooked).runFrame(rt, table, f, instrs, hook);

        const next_callee = rt.pending_tail_call orelse break;
        rt.pending_tail_call = null;

        // Tail-call frame switch: caller already marked done by
        // `returnCallOp` (sig leaves args at top of operand
        // stack: operand_buf[caller.operand_base..operand_len]).
        // Everything that can fail happens before the caller's frame
        // is popped, so a failure leaves the frame count the caller
        // of `run` expects to pop.
        const params_len = next_callee.sig.params.len;
        const total = params_len + next_callee.locals.len;
        if (rt.operand_len < params_len) return error.StackOverflow;

        // One buffer serves every switch of this trampoline: it is
        // reused while the callee fits and replaced, at least doubled,
        // when it does not. It comes from `unorderedAlloc`, not the
        // instance arena: the arena keeps a free that is not its last
        // allocation, and these frees interleave with the frame's.
        const ua = rt.unorderedAlloc();
        const prev = prev_trampoline_locals.*;
        const buf = if (prev) |p| (if (p.len >= total) p else null) else null;
        const owned = buf orelse try ua.alloc(runtime.Value, @max(total, if (prev) |p| p.len * 2 else 0));

        _ = rt.popFrame();
        if (buf == null) {
            // The popped frame may have been using `prev`; nothing
            // reads it after the pop.
            if (prev) |p| ua.free(p);
            prev_trampoline_locals.* = owned;
        }
        const new_locals = owned[0..total];

        // Pop args in reverse so last param popped first lands at
        // locals[params_len-1].
        var i: usize = params_len;
        while (i > 0) {
            i -= 1;
            new_locals[i] = rt.popOperand();
        }
        var j: usize = params_len;
        while (j < total) : (j += 1) new_locals[j] = runtime.Value.zero;

        // Cannot fail: it takes the slot the pop just freed, which is
        // under `max_frame_depth` and already backed.
        rt.pushFrame(.{
            .sig = next_callee.sig,
            .locals = new_locals,
            .operand_base = rt.operand_len,
            .pc = 0,
            .func = next_callee,
        }) catch unreachable;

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

pub fn buildSmokeTable() DispatchTable {
    var t = DispatchTable.init();
    t.interp[@backingInt(ZirOp.nop)] = StubHandlers.nop;
    t.interp[@backingInt(ZirOp.@"i32.const")] = StubHandlers.pushI32Const;
    return t;
}

test "runFrame stays 64-byte aligned (#541)" {
    const copies = if (debug.enabled) .{ false, true } else .{false};
    inline for (copies) |hooked| {
        try testing.expectEqual(@as(?usize, 64), @typeInfo(@TypeOf(&RunFrame(hooked).runFrame)).pointer.attrs.@"align");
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
