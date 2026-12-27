//! Tests of the `-Dsnapshot` build (ADR-0242). `core_debugger` (build.zig)
//! runs them.

const std = @import("std");
const zwasm = @import("../zwasm.zig");
const check = @import("../feature/snapshot/check.zig");

const testing = std.testing;
const Engine = zwasm.Engine;

// (module (memory 1) (global (mut i32) (i32.const 0)))
const counter_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01,
    0x7f, 0x01, 0x41, 0x00, 0x0b,
};

test "snapshot: an interpreter instance keeps its module's bytes after the module is deleted, and they pass the check" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(&counter_wasm);
    var inst = try mod.instantiate(.{ .engine = .interp });
    defer inst.deinit();
    mod.deinit();

    try testing.expectEqualSlices(u8, &counter_wasm, inst.handle.module_bytes);
    try check.check(testing.allocator, inst.handle.module_bytes);
}
