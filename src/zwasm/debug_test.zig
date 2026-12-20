//! ADR-0240 — the debugger through the Zig facade's `Engine`.

const std = @import("std");
const testing = std.testing;

const zwasm = @import("../zwasm.zig");
const trap_trace = @import("../interp/trap_trace.zig");

const Engine = zwasm.Engine;
const Site = Engine.DebugSite;
const Verdict = Engine.DebugVerdict;

// (module
//   (import "host" "cb" (func $cb))
//   (global $g (mut i32) (i32.const 7))
//   (memory (export "mem") 1)
//   (data (i32.const 16) "hi")
//   (func $add (export "add") (param i32 i32) (result i32)
//     (local i64) local.get 0 local.get 1 i32.add)          ;; i32.add @0x6d
//   (func $boom (export "boom") (result i32)
//     i32.const 5 unreachable)                              ;; unreachable @0x73
//   (func $callhost (export "callhost") (result i32)
//     call $cb i32.const 9)
//   (func $outer (export "outer") (result i32)
//     i32.const 1 call $boom i32.add))                      ;; call @0x80
const main_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0e, 0x03, 0x60, 0x00, 0x00, 0x60, 0x02,
    0x7f, 0x7f, 0x01, 0x7f, 0x60, 0x00, 0x01, 0x7f, 0x02, 0x0b, 0x01, 0x04, 0x68, 0x6f, 0x73, 0x74,
    0x02, 0x63, 0x62, 0x00, 0x00, 0x03, 0x05, 0x04, 0x01, 0x02, 0x02, 0x02, 0x05, 0x03, 0x01, 0x00,
    0x01, 0x06, 0x06, 0x01, 0x7f, 0x01, 0x41, 0x07, 0x0b, 0x07, 0x27, 0x05, 0x03, 0x6d, 0x65, 0x6d,
    0x02, 0x00, 0x03, 0x61, 0x64, 0x64, 0x00, 0x01, 0x04, 0x62, 0x6f, 0x6f, 0x6d, 0x00, 0x02, 0x08,
    0x63, 0x61, 0x6c, 0x6c, 0x68, 0x6f, 0x73, 0x74, 0x00, 0x03, 0x05, 0x6f, 0x75, 0x74, 0x65, 0x72,
    0x00, 0x04, 0x0a, 0x20, 0x04, 0x09, 0x01, 0x01, 0x7e, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b, 0x05,
    0x00, 0x41, 0x05, 0x00, 0x0b, 0x06, 0x00, 0x10, 0x00, 0x41, 0x09, 0x0b, 0x07, 0x00, 0x41, 0x01,
    0x10, 0x02, 0x6a, 0x0b, 0x0b, 0x08, 0x01, 0x00, 0x41, 0x10, 0x0b, 0x02, 0x68, 0x69,
};

// (module (func (export "add") (param i32 i32) (result i32)
//   local.get 0 local.get 1 i32.add))
const plain_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
    0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b,
};

const off_add_i32_add = 0x6d;
const off_boom_unreachable = 0x73;
const off_outer_call = 0x80;

/// One test at a time: the callbacks and the host function share it.
const T = struct {
    var eng: *Engine = undefined;
    var inst: *zwasm.Instance = undefined;
    var token: u64 = 0;
    var calls: u32 = 0;
    var traps: u32 = 0;
    var trap_site: Site = undefined;
    var trap_err: anyerror = error.None;
    var frames: [4]Site = undefined;
    var frame_count: u32 = 0;
    var mode: Mode = .run;
    var seen_add: bool = false;
    var host_results: [2]?anyerror = .{ null, null };
    var inner_result: ?i32 = null;
    var trace_len_after: u32 = 0;
    var new_token: u64 = 0;
    var adds_seen: u32 = 0;
    var calls_after_nested: u32 = 0;
    var inner_err: ?anyerror = null;
    var trap_calls_boom: bool = false;
    var other: *zwasm.Instance = undefined;

    const Mode = enum { run, abort_first, detach_first, detach_and_abort, reattach_after_abort, read_add, call_add, detach_then_call, call_other };

    fn reset(e: *Engine, i: *zwasm.Instance) void {
        eng = e;
        inst = i;
        token = 0;
        calls = 0;
        traps = 0;
        frame_count = 0;
        mode = .run;
        seen_add = false;
        host_results = .{ null, null };
        inner_result = null;
        trace_len_after = 0;
        new_token = 0;
        adds_seen = 0;
        calls_after_nested = 0;
        inner_err = null;
        trap_calls_boom = false;
    }

    /// `add(20, 22)` from inside a callback.
    fn callAdd() void {
        var r: [1]zwasm.Value = undefined;
        inst.invoke("add", &.{ .{ .i32 = 20 }, .{ .i32 = 22 } }, &r) catch |err| {
            inner_err = err;
            return;
        };
        inner_result = r[0].i32;
    }

    const callbacks: Engine.DebugCallbacks = .{ .on_instruction = onInstruction, .on_trap = onTrap };

    fn onInstruction(_: ?*anyopaque, site: Site) Verdict {
        calls += 1;
        if (site.module_offset == off_add_i32_add) adds_seen += 1;
        switch (mode) {
            .run => return .run,
            .abort_first => return .abort,
            .detach_first => {
                eng.detachDebugger(token);
                return .run;
            },
            .detach_and_abort => {
                eng.detachDebugger(token);
                return .abort;
            },
            .reattach_after_abort => {
                eng.detachDebugger(token);
                new_token = eng.attachDebugger(null, callbacks) catch unreachable;
                return .abort;
            },
            .read_add => {
                if (site.module_offset == off_add_i32_add) readAdd(site) catch @panic("read_add");
                return .run;
            },
            .call_add => {
                if (calls == 1) {
                    callAdd();
                    calls_after_nested = calls;
                }
                return .run;
            },
            .detach_then_call => {
                eng.detachDebugger(token);
                callAdd();
                calls_after_nested = calls;
                return .run;
            },
            .call_other => {
                if (calls == 1) {
                    var r: [1]zwasm.Value = undefined;
                    other.invoke("add", &.{ .{ .i32 = 20 }, .{ .i32 = 22 } }, &r) catch |err| {
                        inner_err = err;
                        return .run;
                    };
                    inner_result = r[0].i32;
                    other.invoke("boom", &.{}, &r) catch |err| {
                        inner_err = err;
                    };
                }
                return .run;
            },
        }
    }

    fn readAdd(site: Site) !void {
        seen_add = true;
        try testing.expectEqual(@as(u32, 1), eng.debugFrameCount());
        try testing.expectEqual(site, eng.debugFrame(0).?);
        try testing.expectEqual(zwasm.Value{ .i32 = 2 }, eng.debugLocal(0, 0).?);
        try testing.expectEqual(zwasm.Value{ .i32 = 3 }, eng.debugLocal(0, 1).?);
        try testing.expectEqual(zwasm.Value{ .i64 = 0 }, eng.debugLocal(0, 2).?);
        try testing.expectEqual(@as(?zwasm.Value, null), eng.debugLocal(0, 3));
        try testing.expectEqual(@as(?u32, 2), eng.debugOperandCount(0));
        try testing.expectEqual(@as(u32, 3), @as(u32, @truncate(eng.debugOperand(0, 1).?)));
        try testing.expectEqual(@as(?Site, null), eng.debugFrame(1));
        // The instance on the chain, by the id its site carries.
        const id: Engine.DebugInstance = .{ .id = site.instance_id };
        try testing.expectEqualSlices(u8, &main_wasm, eng.debugModuleBytes(id).?);
        try testing.expectEqualStrings("hi", eng.debugMemory(id).?[16..18]);
        try testing.expectEqual(@as(u32, 7), @as(u32, @truncate(eng.debugGlobal(id, 0).?)));
    }

    fn onTrap(_: ?*anyopaque, site: Site, err: anyerror) void {
        traps += 1;
        trap_site = site;
        trap_err = err;
        frame_count = eng.debugFrameCount();
        for (0..@min(frame_count, frames.len)) |i| frames[i] = eng.debugFrame(@intCast(i)).?;
        // A guest called from inside `on_trap` leaves the failure's trace as it was.
        if (trap_calls_boom) {
            var r: [1]zwasm.Value = undefined;
            inst.invoke("boom", &.{}, &r) catch |e| {
                inner_err = e;
            };
        } else callAdd();
        trace_len_after = trap_trace.currentForTest().len;
    }

    /// `host.cb`: calls `add` twice and swallows what each returns.
    fn hostCb(_: *zwasm.Caller) anyerror!void {
        var r: [1]zwasm.Value = undefined;
        for (&host_results) |*slot| {
            inst.invoke("add", &.{ .{ .i32 = 1 }, .{ .i32 = 1 } }, &r) catch |err| {
                slot.* = err;
                continue;
            };
        }
    }
};

const Fixture = struct {
    eng: Engine,
    linker: zwasm.Linker,
    mod: zwasm.Module,
    inst: zwasm.Instance,

    fn init(self: *Fixture) !void {
        self.eng = try Engine.init(testing.allocator, .{});
        errdefer self.eng.deinit();
        self.linker = self.eng.linker();
        errdefer self.linker.deinit();
        try self.linker.defineFunc("host", "cb", fn (*zwasm.Caller) anyerror!void, T.hostCb);
        self.mod = try self.eng.compile(&main_wasm);
        errdefer self.mod.deinit();
        self.inst = try self.linker.instantiate(&self.mod, .{ .engine = .interp });
        T.reset(&self.eng, &self.inst);
    }

    fn deinit(self: *Fixture) void {
        self.inst.deinit();
        self.mod.deinit();
        self.linker.deinit();
        self.eng.deinit();
    }

    fn add(self: *Fixture, a: i32, b: i32) !i32 {
        var r: [1]zwasm.Value = undefined;
        try self.inst.invoke("add", &.{ .{ .i32 = a }, .{ .i32 = b } }, &r);
        return r[0].i32;
    }

    fn call(self: *Fixture, name: []const u8) !i32 {
        var r: [1]zwasm.Value = undefined;
        try self.inst.invoke(name, &.{}, &r);
        return r[0].i32;
    }
};

test "debugger (facade): attach is refused while attached, and only the session's token detaches" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const eng = &fx.eng;

    const t1 = try eng.attachDebugger(null, T.callbacks);
    try testing.expectError(error.DebuggerAttached, eng.attachDebugger(null, T.callbacks));
    eng.detachDebugger(t1 + 1);
    try testing.expect(eng.c_engine.debugger != null);
    eng.detachDebugger(t1);
    try testing.expect(eng.c_engine.debugger == null);
    eng.detachDebugger(t1);

    const t2 = try eng.attachDebugger(null, T.callbacks);
    try testing.expect(t2 != t1);
    eng.detachDebugger(t1);
    try testing.expect(eng.c_engine.debugger != null);
    eng.detachDebugger(t2);
    try testing.expect(eng.c_engine.debugger == null);
}

test "debugger (facade): Engine.deinit frees an attached debugger" {
    // `testing.allocator` fails the test on a leak.
    var eng = try Engine.init(testing.allocator, .{});
    _ = try eng.attachDebugger(null, T.callbacks);
    eng.deinit();
}

test "debugger (facade): a callback reads the frame's locals and operands and its instance" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);
    defer fx.eng.detachDebugger(T.token);
    T.mode = .read_add;

    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
    try testing.expect(T.seen_add);
    try testing.expect(T.calls >= 3);
    // Outside a call the chain is empty.
    try testing.expectEqual(@as(u32, 0), fx.eng.debugFrameCount());
}

test "debugger (facade): .abort ends the call with Interrupted, and the next call runs" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);
    defer fx.eng.detachDebugger(T.token);

    T.mode = .abort_first;
    try testing.expectError(error.Interrupted, fx.add(2, 3));
    try testing.expectEqual(@as(u32, 1), T.calls);
    try testing.expectEqual(@as(u32, 0), T.traps);

    T.mode = .run;
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
}

test "debugger (facade): the abort is sticky across a host function that swallows it" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const Second = struct {
        fn onInstruction(_: ?*anyopaque, _: Site) Verdict {
            T.calls += 1;
            return if (T.calls == 2) .abort else .run;
        }
    };
    T.token = try fx.eng.attachDebugger(null, .{ .on_instruction = Second.onInstruction, .on_trap = T.onTrap });
    defer fx.eng.detachDebugger(T.token);

    // `callhost`'s `call` runs; `add`'s first instruction aborts. The host
    // function's second `add` and `callhost`'s next instruction abort with
    // no callback.
    try testing.expectError(error.Interrupted, fx.call("callhost"));
    try testing.expectEqual(@as(u32, 2), T.calls);
    try testing.expectEqual(@as(?anyerror, error.Interrupted), T.host_results[0]);
    try testing.expectEqual(@as(?anyerror, error.Interrupted), T.host_results[1]);
    try testing.expectEqual(@as(u32, 0), T.traps);
    // The outermost exit cleared the flag.
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
}

test "debugger (facade): on_trap sees the trapping frame and its callers, once, and may call a guest" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);
    defer fx.eng.detachDebugger(T.token);

    try testing.expectError(error.Unreachable, fx.call("outer"));
    try testing.expectEqual(@as(u32, 1), T.traps);
    try testing.expectEqual(error.Unreachable, T.trap_err);
    try testing.expectEqual(@as(u32, off_boom_unreachable), T.trap_site.module_offset);
    try testing.expectEqual(@as(u32, 2), T.frame_count);
    try testing.expectEqual(T.trap_site, T.frames[0]);
    try testing.expectEqual(@as(u32, off_outer_call), T.frames[1].module_offset);
    try testing.expectEqual(@as(u32, 4), T.frames[1].func_idx);
    // The guest called from `on_trap` ran, called no callback (ADR-0240
    // D6), and the failure's trace still held only the trapping frame
    // afterwards.
    try testing.expectEqual(@as(?i32, 42), T.inner_result);
    try testing.expectEqual(@as(u32, 0), T.adds_seen);
    try testing.expectEqual(@as(u32, 1), T.trace_len_after);
}

test "debugger (facade): a guest called from inside on_instruction calls no callback, and the outer call goes on" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);
    defer fx.eng.detachDebugger(T.token);

    T.mode = .call_add;
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
    try testing.expectEqual(@as(?i32, 42), T.inner_result);
    // The nested `add` ran without a callback; the outer one's went on.
    try testing.expectEqual(@as(u32, 1), T.calls_after_nested);
    try testing.expectEqual(@as(u32, 1), T.adds_seen);
    try testing.expect(T.calls > 1);
}

/// The callbacks of a second Engine's debugger.
const Other = struct {
    var calls: u32 = 0;
    var traps: u32 = 0;

    const callbacks: Engine.DebugCallbacks = .{ .on_instruction = onInstruction, .on_trap = onTrap };

    fn onInstruction(_: ?*anyopaque, _: Site) Verdict {
        calls += 1;
        return .run;
    }

    fn onTrap(_: ?*anyopaque, _: Site, _: anyerror) void {
        traps += 1;
    }
};

test "debugger (facade): a guest of another debugged Engine, called from a callback, calls no callback either" {
    var fb: Fixture = undefined;
    try fb.init();
    defer fb.deinit();
    var fa: Fixture = undefined;
    try fa.init();
    defer fa.deinit();
    Other.calls = 0;
    Other.traps = 0;
    const tb = try fb.eng.attachDebugger(null, Other.callbacks);
    defer fb.eng.detachDebugger(tb);
    T.token = try fa.eng.attachDebugger(null, T.callbacks);
    defer fa.eng.detachDebugger(T.token);

    T.mode = .call_other;
    T.other = &fb.inst;
    try testing.expectEqual(@as(i32, 5), try fa.add(2, 3));
    try testing.expectEqual(@as(?i32, 42), T.inner_result);
    try testing.expectEqual(@as(?anyerror, error.Unreachable), T.inner_err);
    try testing.expectEqual(@as(u32, 0), Other.calls);
    try testing.expectEqual(@as(u32, 0), Other.traps);
    // Called on its own, the other Engine's guest is debugged.
    try testing.expectEqual(@as(i32, 5), try fb.add(2, 3));
    try testing.expect(Other.calls > 0);
}

// (module (memory (export "mem") 1)
//   (func (export "grow") (result i32) i32.const 1 memory.grow))
const exporter32_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03,
    0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x0e, 0x02, 0x03, 0x6d, 0x65, 0x6d, 0x02,
    0x00, 0x04, 0x67, 0x72, 0x6f, 0x77, 0x00, 0x00, 0x0a, 0x08, 0x01, 0x06, 0x00, 0x41, 0x01, 0x40,
    0x00, 0x0b,
};
// (module (import "a" "mem" (memory 1))
//   (func (export "size") (result i32) memory.size))
const importer32_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x02,
    0x0a, 0x01, 0x01, 0x61, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x01, 0x03, 0x02, 0x01, 0x00, 0x07,
    0x08, 0x01, 0x04, 0x73, 0x69, 0x7a, 0x65, 0x00, 0x00, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x3f, 0x00,
    0x0b,
};
// The same two with an i64 memory, which is heap-backed: a grow moves it.
const exporter64_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7e, 0x03,
    0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x04, 0x01, 0x07, 0x0e, 0x02, 0x03, 0x6d, 0x65, 0x6d, 0x02,
    0x00, 0x04, 0x67, 0x72, 0x6f, 0x77, 0x00, 0x00, 0x0a, 0x08, 0x01, 0x06, 0x00, 0x42, 0x01, 0x40,
    0x00, 0x0b,
};
const importer64_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7e, 0x02,
    0x0a, 0x01, 0x01, 0x61, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x04, 0x01, 0x03, 0x02, 0x01, 0x00, 0x07,
    0x08, 0x01, 0x04, 0x73, 0x69, 0x7a, 0x65, 0x00, 0x00, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x3f, 0x00,
    0x0b,
};

/// The memory length a callback reads for the instance it stopped in.
const SharedMemory = struct {
    var eng: *Engine = undefined;
    var len: ?usize = null;

    const callbacks: Engine.DebugCallbacks = .{ .on_instruction = onInstruction };

    fn onInstruction(_: ?*anyopaque, site: Site) Verdict {
        len = (eng.debugMemory(.{ .id = site.instance_id }) orelse return .run).len;
        return .run;
    }
};

fn expectImporterSeesGrow(exporter_wasm: []const u8, importer_wasm: []const u8) !void {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod_a = try eng.compile(exporter_wasm);
    defer mod_a.deinit();
    var inst_a = try mod_a.instantiate(.{ .engine = .interp });
    defer inst_a.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    try lk.defineInstance("a", &inst_a);
    var mod_b = try eng.compile(importer_wasm);
    defer mod_b.deinit();
    var inst_b = try lk.instantiate(&mod_b, .{ .engine = .interp });
    defer inst_b.deinit();

    var r: [1]zwasm.Value = undefined;
    try inst_a.invoke("grow", &.{}, &r);
    SharedMemory.eng = &eng;
    SharedMemory.len = null;
    const token = try eng.attachDebugger(null, SharedMemory.callbacks);
    defer eng.detachDebugger(token);
    try inst_b.invoke("size", &.{}, &r);
    try testing.expectEqual(@as(?usize, 2 * 65536), SharedMemory.len);
}

test "debugger (facade): debugMemory of an importer sees the exporter's grow" {
    try expectImporterSeesGrow(&exporter32_wasm, &importer32_wasm);
    try expectImporterSeesGrow(&exporter64_wasm, &importer64_wasm);
}

test "debugger (facade): a guest called from inside on_trap that fails gets no on_trap, and its error reaches the callback" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);
    defer fx.eng.detachDebugger(T.token);

    T.trap_calls_boom = true;
    try testing.expectError(error.Unreachable, fx.call("outer"));
    try testing.expectEqual(@as(u32, 1), T.traps);
    try testing.expectEqual(@as(?anyerror, error.Unreachable), T.inner_err);
    try testing.expectEqual(@as(u32, off_boom_unreachable), T.trap_site.module_offset);
    try testing.expectEqual(@as(u32, 1), T.trace_len_after);
    // The next call is debugged as before.
    T.trap_calls_boom = false;
    const before = T.calls;
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
    try testing.expect(T.calls > before);
}

test "debugger (facade): a guest called back from a host function stays hooked" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);
    defer fx.eng.detachDebugger(T.token);

    try testing.expectEqual(@as(i32, 9), try fx.call("callhost"));
    try testing.expectEqual(@as(u32, 2), T.adds_seen);
}

test "debugger (facade): a detach from a callback, then a guest call from it: no callback, the debugger is freed at the outermost exit" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);

    T.mode = .detach_then_call;
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
    try testing.expectEqual(@as(?i32, 42), T.inner_result);
    try testing.expectEqual(@as(u32, 1), T.calls);
    try testing.expectEqual(@as(u32, 1), T.calls_after_nested);
    try testing.expect(fx.eng.c_engine.debugger == null);
}

test "debugger (facade): a detach from a callback stops the callbacks and completes at the outermost exit" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);

    T.mode = .detach_first;
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
    try testing.expectEqual(@as(u32, 1), T.calls);
    try testing.expect(fx.eng.c_engine.debugger == null);
}

test "debugger (facade): a detach and .abort from one callback end the call and drop the debugger" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);

    T.mode = .detach_and_abort;
    try testing.expectError(error.Interrupted, fx.add(2, 3));
    try testing.expectEqual(@as(u32, 1), T.calls);
    try testing.expect(fx.eng.c_engine.debugger == null);
}

test "debugger (facade): an attach while detaching reuses the debugger, keeps the abort, and returns a new token" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    T.token = try fx.eng.attachDebugger(null, T.callbacks);

    T.mode = .reattach_after_abort;
    try testing.expectError(error.Interrupted, fx.call("outer"));
    // The new callbacks were not called while the flag was set.
    try testing.expectEqual(@as(u32, 1), T.calls);
    try testing.expectEqual(@as(u32, 0), T.traps);
    try testing.expect(T.new_token != T.token);
    fx.eng.detachDebugger(T.token);
    try testing.expect(fx.eng.c_engine.debugger != null);

    T.mode = .run;
    try testing.expectEqual(@as(i32, 5), try fx.add(2, 3));
    try testing.expect(T.calls > 1);
    fx.eng.detachDebugger(T.new_token);
    try testing.expect(fx.eng.c_engine.debugger == null);
}

test "debugger (facade): an interpreter instance keeps its module's bytes after the module is deleted" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    try lk.defineFunc("host", "cb", fn (*zwasm.Caller) anyerror!void, T.hostCb);
    var mod = try eng.compile(&main_wasm);
    var inst = try lk.instantiate(&mod, .{ .engine = .interp });
    defer inst.deinit();
    mod.deinit();

    const which: Engine.DebugInstance = .{ .instance = &inst };
    try testing.expectEqualSlices(u8, &main_wasm, eng.debugModuleBytes(which).?);
    try testing.expectEqualStrings("hi", eng.debugMemory(which).?[16..18]);
    try testing.expectEqual(@as(u32, 7), @as(u32, @truncate(eng.debugGlobal(which, 0).?)));
    try testing.expectEqual(@as(?u128, null), eng.debugGlobal(which, 1));
}

test "debugger (facade): a JIT-backed instance calls no callback" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(&plain_wasm);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .jit });
    defer inst.deinit();
    T.reset(&eng, &inst);
    T.token = try eng.attachDebugger(null, T.callbacks);
    defer eng.detachDebugger(T.token);

    var r: [1]zwasm.Value = undefined;
    try inst.invoke("add", &.{ .{ .i32 = 2 }, .{ .i32 = 3 } }, &r);
    try testing.expectEqual(@as(i32, 5), r[0].i32);
    try testing.expectEqual(@as(u32, 0), T.calls);
    try testing.expectEqual(@as(u32, 0), eng.c_engine.debug_depth);
}
