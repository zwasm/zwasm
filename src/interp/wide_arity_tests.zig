//! Interp branches, block ends and returns that carry 16 and 17 values: the
//! values a label or a function keeps are moved down in place, with no cap on
//! how many. Each export folds the values it receives in order, so a value
//! dropped, duplicated or reordered changes the result. The modules are
//! `testdata/wide_arity.wat` and `testdata/wide_arity_v3.wat` (one export per
//! shape and count); the expected results are wasmtime 49's.
//!
//! Shapes, for N = 16 and 17: a `br_if` back to a loop with N params that
//! leaves them as they are; a `br_if` back that rotates them; a `br_table`
//! back to the loop or out of a block with N results; a `br` out of two
//! nested blocks with N results and values below; a block with N results
//! whose `end` is reached by falling through; a function returning N values
//! by `return` and by a `br` to its own label. Wasm 3.0 builds only: a
//! `br_on_null` back to the loop, and a `return_call` of a function of
//! another instance, whose N results the caller returns.

const std = @import("std");
const testing = std.testing;
const zwasm = @import("../zwasm.zig");

const wide_arity_wasm = @embedFile("testdata/wide_arity.wasm");
const wide_arity_v3_wasm = @embedFile("testdata/wide_arity_v3.wasm");

const Case = struct { []const u8, i32 };

fn expectAll(inst: *zwasm.Instance, cases: []const Case) !void {
    for (cases) |c| {
        var res = [_]zwasm.Value{.{ .i32 = 0 }};
        inst.invoke(c[0], &.{}, &res) catch |e| {
            std.debug.print("{s}: {s}\n", .{ c[0], @errorName(e) });
            return e;
        };
        testing.expectEqual(c[1], res[0].i32) catch |e| {
            std.debug.print("{s}\n", .{c[0]});
            return e;
        };
    }
}

test "interp: branches, block ends and returns carry 16 and 17 values in order" {
    var eng = try zwasm.Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(wide_arity_wasm);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .interp });
    defer inst.deinit();
    try expectAll(&inst, &.{
        .{ "loop_br_if_16", 319398880 },
        .{ "loop_rot_16", -1810061368 },
        .{ "loop_br_table_16", 319400880 },
        .{ "block_16", 1584388248 },
        .{ "block_fall_16", -1357268852 },
        .{ "func_16", 2035492480 },
        .{ "func_br_16", -1808370584 },
        .{ "loop_br_if_17", 1850827249 },
        .{ "loop_rot_17", -1582729699 },
        .{ "loop_br_table_17", 1850829249 },
        .{ "block_17", -1884265294 },
        .{ "block_fall_17", 1413630148 },
        .{ "func_17", -784965980 },
        .{ "func_br_17", 314333334 },
    });
}

test "interp: br_on_null and a cross-instance return_call carry 16 and 17 values" {
    // `br_on_null` and `return_call` are Wasm 3.0; a lower `-Dwasm` build
    // refuses the module.
    if (comptime @backingInt(@import("build_options").wasm_level) <
        @backingInt(@TypeOf(@import("build_options").wasm_level).v3_0)) return;
    var eng = try zwasm.Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod_a = try eng.compile(wide_arity_wasm);
    defer mod_a.deinit();
    var inst_a = try mod_a.instantiate(.{ .engine = .interp });
    defer inst_a.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    try lk.defineInstance("a", &inst_a);
    var mod = try eng.compile(wide_arity_v3_wasm);
    defer mod.deinit();
    var inst = try lk.instantiate(&mod, .{ .engine = .interp });
    defer inst.deinit();
    try expectAll(&inst, &.{
        .{ "loop_null_16", 319404880 },
        .{ "loop_null_17", 1850833249 },
        .{ "tail_16", 2035495480 },
        .{ "tail_17", -784962980 },
    });
}
