//! ADR-0240 — the interpreter debugger's tests over `dispatch.run` and
//! `dispatch.step`. Compiled only with `-Ddebugger` (`src/zwasm.zig`'s test
//! block imports this file when `runtime.debug.enabled`).
//!
//! Zone 2 (`src/interp/`).

const std = @import("std");

const dispatch = @import("dispatch.zig");
const zir = @import("../ir/zir.zig");
const dispatch_table = @import("../ir/dispatch_table.zig");
const runtime = @import("../runtime/runtime.zig");
const trap_trace = @import("trap_trace.zig");

const ZirInstr = zir.ZirInstr;
const ZirOp = zir.ZirOp;
const DispatchTable = dispatch_table.DispatchTable;
const Runtime = runtime.Runtime;
const Trap = runtime.Trap;
const debug = runtime.debug;
const run = dispatch.run;
const step = dispatch.step;
const buildSmokeTable = dispatch.buildSmokeTable;
const testing = std.testing;

fn i32Const(v: i32) ZirInstr {
    return .{ .op = .@"i32.const", .payload = @as(u64, @as(u32, @bitCast(v))), .extra = 0 };
}

const op_nop: ZirInstr = .{ .op = .nop, .payload = 0, .extra = 0 };

/// A function whose instruction `i` sits at module offset `100 * func_idx +
/// 2 * i`, so a `Site` names it.
fn offsetFunc(func_idx: u32, instrs: []const ZirInstr) !zir.ZirFunc {
    var f = zir.ZirFunc.init(func_idx, .{ .params = &.{}, .results = &.{} }, &.{});
    errdefer f.deinit(testing.allocator);
    f.func_start = 100 * func_idx;
    for (instrs, 0..) |in, i| {
        try f.instrs.append(testing.allocator, in);
        try f.src_offsets.append(testing.allocator, @intCast(2 * i));
    }
    return f;
}

/// Run `f` the way `mvp.invoke` does: a frame for it, then `run`.
fn runFunc(rt: *Runtime, table: *const DispatchTable, f: *const zir.ZirFunc) anyerror!void {
    try rt.pushFrame(.{ .sig = f.sig, .locals = &.{}, .operand_base = rt.operand_len, .pc = 0, .func = f });
    defer _ = rt.popFrame();
    try run(rt, table, f.instrs.items);
}

/// What a test's callbacks saw. One at a time: the tests below share it.
const Probe = struct {
    var engine: runtime.Engine = .{ .alloc_ptr = undefined, .alloc_vtable = null };
    // `run` finds the debugger through `rt.instance`, as for an instantiated
    // `Runtime` (`debug.attachedTo`).
    var store: runtime.Store = .{ .engine = &engine };
    var instance: runtime.Instance = .{ .store = &store, .module = null, .runtime = null };
    var token: u64 = 0;
    var sites: [16]debug.Site = undefined;
    var operands_at: [16]u32 = undefined;
    var len: u32 = 0;
    var traps: [4]struct { site: debug.Site, err: anyerror } = undefined;
    var trap_len: u32 = 0;
    var abort_at: ?u32 = null;
    var watched: ?*Runtime = null;
    var inner: ?*const zir.ZirFunc = null;
    var tail_callee: ?*const zir.ZirFunc = null;
    var backtrace: [8]debug.Site = undefined;
    var backtrace_len: u32 = 0;

    fn reset() void {
        engine = .{ .alloc_ptr = undefined, .alloc_vtable = null };
        token = 0;
        len = 0;
        trap_len = 0;
        abort_at = null;
        watched = null;
        inner = null;
        tail_callee = null;
        backtrace_len = 0;
    }

    fn attach() !void {
        token = try debug.attach(&engine, testing.allocator, null, .{ .on_instruction = onInstruction, .on_trap = onTrap });
    }

    fn onInstruction(_: ?*anyopaque, site: debug.Site) debug.Verdict {
        if (len < sites.len) {
            sites[len] = site;
            operands_at[len] = if (watched) |w| w.operand_len else 0;
            len += 1;
        }
        if (abort_at) |n| if (len == n) return .abort;
        return .run;
    }

    fn onTrap(_: ?*anyopaque, site: debug.Site, err: anyerror) void {
        traps[trap_len] = .{ .site = site, .err = err };
        trap_len += 1;
        const d = engine.debugger.?;
        backtrace_len = debug.frameCount(d);
        for (0..backtrace_len) |i| backtrace[i] = debug.frameAt(d, @intCast(i)).?.site();
    }

    fn rtAttach(_: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        try attach();
    }

    fn rtDetach(_: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        debug.detach(&engine, token);
    }

    /// `call`: run `inner` on this `Runtime`, as `mvp.invoke` does.
    fn rtCall(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        const r = Runtime.fromOpaque(opaque_ctx);
        try runFunc(r, r.table.?, inner.?);
    }

    fn rtTailCall(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
        const r = Runtime.fromOpaque(opaque_ctx);
        r.pending_tail_call = tail_callee.?;
        r.currentFrame().done = true;
    }

    fn table() DispatchTable {
        var t = buildSmokeTable();
        t.interp[@backingInt(ZirOp.@"local.get")] = rtAttach;
        t.interp[@backingInt(ZirOp.drop)] = rtDetach;
        t.interp[@backingInt(ZirOp.call)] = rtCall;
        t.interp[@backingInt(ZirOp.return_call)] = rtTailCall;
        return t;
    }

    fn rt() Runtime {
        var r = Runtime.init(testing.allocator);
        r.instance = &instance;
        return r;
    }
};

const op_attach: ZirInstr = .{ .op = .@"local.get", .payload = 0, .extra = 0 };
const op_detach: ZirInstr = .{ .op = .drop, .payload = 0, .extra = 0 };
const op_call: ZirInstr = .{ .op = .call, .payload = 0, .extra = 0 };
const op_tail: ZirInstr = .{ .op = .return_call, .payload = 0, .extra = 0 };

test "debugger: on_instruction is called before the handler of each instruction" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();
    var f = try offsetFunc(1, &.{ i32Const(11), op_nop, i32Const(22) });
    defer f.deinit(testing.allocator);
    Probe.watched = &rt;

    try Probe.attach();
    try runFunc(&rt, &table, &f);

    try testing.expectEqual(@as(u32, 3), Probe.len);
    for (0..3) |i| {
        try testing.expectEqual(debug.Site{ .instance_id = 0, .func_idx = 1, .module_offset = @intCast(100 + 2 * i) }, Probe.sites[i]);
    }
    try testing.expectEqualSlices(u32, &.{ 0, 1, 1 }, Probe.operands_at[0..3]);
    debug.detach(&Probe.engine, Probe.token);
    try testing.expectEqual(@as(?*debug.Debugger, null), Probe.engine.debugger);
}

test "debugger: run with no debugger runs every instruction" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();

    const instrs = [_]ZirInstr{i32Const(5)};
    try run(&rt, &table, &instrs);
    try testing.expectEqual(@as(u32, 1), rt.operand_len);
    try testing.expectEqual(@as(u32, 0), Probe.len);
}

test "debugger: an attach during run is seen from the next run entry" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();
    var inner = try offsetFunc(2, &.{i32Const(2)});
    defer inner.deinit(testing.allocator);
    var outer = try offsetFunc(1, &.{ op_attach, i32Const(1), op_call, i32Const(3) });
    defer outer.deinit(testing.allocator);
    Probe.inner = &inner;

    try runFunc(&rt, &table, &outer);

    // The nested run is hooked; the outer run, before and after it, is not.
    try testing.expectEqual(@as(u32, 1), Probe.len);
    try testing.expectEqual(@as(u32, 2), Probe.sites[0].func_idx);
    try testing.expectEqual(@as(u32, 3), rt.operand_len);

    var next = try offsetFunc(3, &.{i32Const(4)});
    defer next.deinit(testing.allocator);
    try runFunc(&rt, &table, &next);
    try testing.expectEqual(@as(u32, 2), Probe.len);
    debug.detach(&Probe.engine, Probe.token);
}

test "debugger: a detach during run stops the callbacks at once and completes at the outermost exit" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();
    var f = try offsetFunc(1, &.{ i32Const(1), op_detach, i32Const(2) });
    defer f.deinit(testing.allocator);

    try Probe.attach();
    try runFunc(&rt, &table, &f);

    try testing.expectEqual(@as(u32, 2), Probe.len);
    try testing.expectEqual(@as(u32, 2), rt.operand_len);
    // The hooked `run` held the depth, so the detach waited for its exit.
    try testing.expectEqual(@as(?*debug.Debugger, null), Probe.engine.debugger);
    try testing.expectEqual(@as(u32, 0), Probe.engine.debug_depth);
}

test "debugger: a tail call keeps the choice made at run entry" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();
    var callee = try offsetFunc(2, &.{i32Const(2)});
    defer callee.deinit(testing.allocator);
    Probe.tail_callee = &callee;

    // Unhooked entry: the attach before the tail call does not reach the callee.
    var attach_then_tail = try offsetFunc(1, &.{ op_attach, op_tail });
    defer attach_then_tail.deinit(testing.allocator);
    try runFunc(&rt, &table, &attach_then_tail);
    try testing.expectEqual(@as(u32, 0), Probe.len);

    // Hooked entry: the callee is hooked too.
    var tail = try offsetFunc(1, &.{ i32Const(1), op_tail });
    defer tail.deinit(testing.allocator);
    try runFunc(&rt, &table, &tail);
    try testing.expectEqual(@as(u32, 3), Probe.len);
    try testing.expectEqual(@as(u32, 1), Probe.sites[1].func_idx);
    try testing.expectEqual(@as(u32, 2), Probe.sites[2].func_idx);
    debug.detach(&Probe.engine, Probe.token);
}

test "debugger: .abort ends the call with Interrupted before the instruction runs, and stays until the outermost exit" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();
    var inner = try offsetFunc(2, &.{ i32Const(2), i32Const(3) });
    defer inner.deinit(testing.allocator);
    var outer = try offsetFunc(1, &.{ i32Const(1), op_call });
    defer outer.deinit(testing.allocator);
    Probe.inner = &inner;
    Probe.abort_at = 3;

    try Probe.attach();
    trap_trace.currentForTest().len = 0;
    try testing.expectError(Trap.Interrupted, runFunc(&rt, &table, &outer));
    trap_trace.currentForTest().len = 0;

    // The answer for inner's first instruction aborted it: only outer's ran.
    try testing.expectEqual(@as(u32, 3), Probe.len);
    try testing.expectEqual(@as(u32, 1), rt.operand_len);
    // The abort keeps `on_trap` quiet, and the outermost exit cleared it.
    try testing.expectEqual(@as(u32, 0), Probe.trap_len);
    try testing.expect(!Probe.engine.debugger.?.abort);
    debug.detach(&Probe.engine, Probe.token);
}

test "debugger: a frame with no module offset gets no on_instruction, but an abort still ends it" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();

    try Probe.attach();
    const no_offsets = [_]ZirInstr{ i32Const(1), i32Const(2) };
    try run(&rt, &table, &no_offsets);
    try testing.expectEqual(@as(u32, 0), Probe.len);

    Probe.engine.debugger.?.abort = true;
    rt.operand_len = 0;
    try testing.expectError(Trap.Interrupted, run(&rt, &table, &no_offsets));
    try testing.expectEqual(@as(u32, 0), rt.operand_len);
    debug.detach(&Probe.engine, Probe.token);
}

test "debugger: on_trap is called once, at the frame that began the trace, with the frames still there" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    var table = Probe.table();
    table.interp[@backingInt(ZirOp.nop)] = null; // traps Unreachable
    var inner = try offsetFunc(2, &.{ i32Const(2), op_nop });
    defer inner.deinit(testing.allocator);
    var outer = try offsetFunc(1, &.{ i32Const(1), op_call });
    defer outer.deinit(testing.allocator);
    Probe.inner = &inner;

    try Probe.attach();
    trap_trace.currentForTest().len = 0;
    try testing.expectError(Trap.Unreachable, runFunc(&rt, &table, &outer));
    try testing.expectEqual(@as(u32, 2), trap_trace.currentForTest().len);
    trap_trace.currentForTest().len = 0;

    try testing.expectEqual(@as(u32, 1), Probe.trap_len);
    try testing.expectEqual(error.Unreachable, Probe.traps[0].err);
    try testing.expectEqual(debug.Site{ .instance_id = 0, .func_idx = 2, .module_offset = 202 }, Probe.traps[0].site);
    try testing.expectEqual(@as(u32, 2), Probe.backtrace_len);
    try testing.expectEqual(Probe.traps[0].site, Probe.backtrace[0]);
    try testing.expectEqual(debug.Site{ .instance_id = 0, .func_idx = 1, .module_offset = 102 }, Probe.backtrace[1]);
    debug.detach(&Probe.engine, Probe.token);
}

test "debugger: a ProcExit is recorded in the trace and calls no on_trap" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    var table = Probe.table();
    const Exit = struct {
        fn procExit(_: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
            return error.ProcExit;
        }
    };
    table.interp[@backingInt(ZirOp.nop)] = Exit.procExit;
    var f = try offsetFunc(1, &.{op_nop});
    defer f.deinit(testing.allocator);

    try Probe.attach();
    trap_trace.currentForTest().len = 0;
    try testing.expectError(error.ProcExit, runFunc(&rt, &table, &f));
    try testing.expectEqual(@as(u32, 1), trap_trace.currentForTest().len);
    trap_trace.currentForTest().len = 0;
    try testing.expectEqual(@as(u32, 0), Probe.trap_len);
    debug.detach(&Probe.engine, Probe.token);
}

test "debugger: a backtrace across Runtimes A -> B -> A lists each frame once, innermost first" {
    Probe.reset();
    var rt_a = Probe.rt();
    defer rt_a.deinit();
    var rt_b = Probe.rt();
    defer rt_b.deinit();
    var table = Probe.table();
    table.interp[@backingInt(ZirOp.nop)] = null; // traps Unreachable
    var a_inner = try offsetFunc(3, &.{op_nop});
    defer a_inner.deinit(testing.allocator);
    var b_mid = try offsetFunc(2, &.{op_call});
    defer b_mid.deinit(testing.allocator);
    var a_outer = try offsetFunc(1, &.{op_call});
    defer a_outer.deinit(testing.allocator);

    // a_outer --call--> b_mid on rt_b --call--> a_inner on rt_a.
    const Hop = struct {
        var hops: u32 = 0;
        var a: *Runtime = undefined;
        var b: *Runtime = undefined;
        var b_f: *const zir.ZirFunc = undefined;
        var a_f: *const zir.ZirFunc = undefined;
        fn call(opaque_ctx: *dispatch_table.InterpCtx, _: *const ZirInstr) anyerror!void {
            const r = Runtime.fromOpaque(opaque_ctx);
            hops += 1;
            if (hops == 1) return runFunc(b, r.table.?, b_f);
            return runFunc(a, r.table.?, a_f);
        }
    };
    Hop.hops = 0;
    Hop.a = &rt_a;
    Hop.b = &rt_b;
    Hop.b_f = &b_mid;
    Hop.a_f = &a_inner;
    table.interp[@backingInt(ZirOp.call)] = Hop.call;

    try Probe.attach();
    trap_trace.currentForTest().len = 0;
    try testing.expectError(Trap.Unreachable, runFunc(&rt_a, &table, &a_outer));
    trap_trace.currentForTest().len = 0;

    try testing.expectEqual(@as(u32, 3), Probe.backtrace_len);
    try testing.expectEqual(@as(u32, 3), Probe.backtrace[0].func_idx);
    try testing.expectEqual(@as(u32, 2), Probe.backtrace[1].func_idx);
    try testing.expectEqual(@as(u32, 1), Probe.backtrace[2].func_idx);
    try testing.expectEqual(@as(?*debug.Link, null), Probe.engine.debugger.?.chain);
    debug.detach(&Probe.engine, Probe.token);
}

test "step: runs one handler" {
    Probe.reset();
    var rt = Probe.rt();
    defer rt.deinit();
    const table = Probe.table();
    try Probe.attach();
    try step(&rt, &table, &op_nop);
    try testing.expectEqual(@as(u32, 0), Probe.len);
    debug.detach(&Probe.engine, Probe.token);
}
