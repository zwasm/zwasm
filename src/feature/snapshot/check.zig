//! The check that refuses a module whose state a snapshot would not bring
//! back (ADR-0242 D2). A function of the module's bytes alone, so save and
//! restore run the same check, and a file from another build is checked again.
//!
//! Zone 1 (`src/feature/`).

const std = @import("std");

const parser = @import("../../parse/parser.zig");
const sections = @import("../../parse/sections.zig");
const lower = @import("../../ir/lower.zig");
const zir = @import("../../ir/zir.zig");

const Allocator = std.mem.Allocator;

/// One error per row of ADR-0242 D2's table, but the first: a call in
/// progress is a property of the Store, not of the module.
pub const Refusal = error{
    ImportedState,
    MultipleMemories,
    SharedMemory,
    Memory64,
    CustomPageSize,
    MutableTable,
    SegmentDrop,
    RefGlobal,
    GcTypes,
};

/// `InvalidModule`: the bytes do not decode. Bytes a module was compiled
/// from always do.
pub const Error = Refusal || error{ InvalidModule, OutOfMemory };

/// A mutable defined global. With no global imported (`ImportedState`),
/// `index` is both its place in the global section and in the index space.
pub const Global = struct { index: u32, valtype: zir.ValType };

/// What a snapshot of an accepted module holds.
pub const Layout = struct {
    /// In index order; each of a numeric type (`RefGlobal`).
    globals: []const Global,
    /// Memory 0, if the module defines one: its declared maximum in pages.
    memory: ?struct { max_pages: ?u64 },

    pub fn deinit(self: Layout, gpa: Allocator) void {
        gpa.free(self.globals);
    }
};

/// Refuse the module if a snapshot of an instance of it, restored into a
/// fresh instance, could leave state that differs from the saved instance's.
/// Returns the first refusal in section order; the body scan comes last.
pub fn check(gpa: Allocator, module_bytes: []const u8) Error!void {
    const l = try layout(gpa, module_bytes);
    l.deinit(gpa);
}

/// `check`, and on acceptance the layout of the state a snapshot holds.
pub fn layout(gpa: Allocator, module_bytes: []const u8) Error!Layout {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const module = parser.parse(arena, module_bytes) catch |err| return decodeError(err);

    const types: []const zir.FuncType = if (module.find(.type)) |s| blk: {
        const t = sections.decodeTypes(arena, s.body) catch |err| return decodeError(err);
        for (t.kinds) |kind| switch (kind) {
            .func => {},
            .structdef, .arraydef => return error.GcTypes,
        };
        break :blk t.items;
    } else &.{};

    if (module.find(.import)) |s| {
        const imports = sections.decodeImports(arena, s.body) catch |err| return decodeError(err);
        for (imports.items) |it| switch (it.kind) {
            .func => {},
            .table, .memory, .global, .tag => return error.ImportedState,
        };
    }

    var memory: @FieldType(Layout, "memory") = null;
    if (module.find(.memory)) |s| {
        const memories = sections.decodeMemory(arena, s.body) catch |err| return decodeError(err);
        if (memories.items.len > 1) return error.MultipleMemories;
        for (memories.items) |m| {
            if (m.shared) return error.SharedMemory;
            if (m.idx_type == .i64) return error.Memory64;
            if (m.page_size_log2 != 16) return error.CustomPageSize;
            memory = .{ .max_pages = m.max };
        }
    }

    var globals: std.ArrayList(Global) = .empty;
    if (module.find(.global)) |s| {
        const defs = sections.decodeGlobals(arena, s.body) catch |err| return decodeError(err);
        for (defs.items, 0..) |g, i| {
            if (!g.mutable) continue;
            if (g.valtype == .ref) return error.RefGlobal;
            try globals.append(arena, .{ .index = @intCast(i), .valtype = g.valtype });
        }
    }

    if (module.find(.@"export")) |s| {
        const exports = sections.decodeExports(arena, s.body) catch |err| return decodeError(err);
        for (exports.items) |e| {
            if (e.kind == .table) return error.MutableTable;
        }
    }

    // The lowered ops, not the raw bytes: an opcode byte also occurs inside
    // immediates.
    if (module.find(.code)) |code| try scanBodies(arena, if (module.find(.function)) |f| f.body else null, code.body, types);
    return .{ .globals = try gpa.dupe(Global, globals.items), .memory = memory };
}

fn scanBodies(arena: Allocator, function_body: ?[]const u8, code_body: []const u8, types: []const zir.FuncType) Error!void {
    const type_idxs = if (function_body) |b|
        sections.decodeFunctions(arena, b) catch |err| return decodeError(err)
    else
        &.{};
    const codes = sections.decodeCodes(arena, code_body) catch |err| return decodeError(err);
    if (codes.items.len != type_idxs.len) return error.InvalidModule;
    for (codes.items, type_idxs) |entry, type_idx| {
        if (type_idx >= types.len) return error.InvalidModule;
        var func = zir.ZirFunc.init(0, types[type_idx], entry.locals);
        defer func.deinit(arena);
        lower.lowerFunctionBody(arena, entry.body, &func, types, &.{}) catch |err| return decodeError(err);
        // Ops after an unconditional terminator are not lowered (`Lowerer.emit`), and no engine runs them.
        for (func.instrs.items) |ins| switch (ins.op) {
            .@"table.set", .@"table.grow", .@"table.fill", .@"table.copy", .@"table.init" => return error.MutableTable,
            .@"data.drop", .@"elem.drop" => return error.SegmentDrop,
            else => {},
        };
    }
}

/// A decode failure is `InvalidModule`, but for running out of memory and
/// for a memory64 limit in a build without Wasm 3.0.
fn decodeError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Memory64Unsupported => error.Memory64,
        else => error.InvalidModule,
    };
}

const testing = std.testing;

/// One fixture per row of ADR-0242 D2's table; each has that one property.
/// The `.wat` beside each `.wasm` is its source (`wasm-tools parse`).
const refused = [_]struct { name: []const u8, wasm: []const u8, want: Refusal }{
    .{ .name = "import_global", .wasm = @embedFile("testdata/import_global.wasm"), .want = error.ImportedState },
    .{ .name = "import_memory", .wasm = @embedFile("testdata/import_memory.wasm"), .want = error.ImportedState },
    .{ .name = "import_table", .wasm = @embedFile("testdata/import_table.wasm"), .want = error.ImportedState },
    .{ .name = "import_tag", .wasm = @embedFile("testdata/import_tag.wasm"), .want = error.ImportedState },
    .{ .name = "two_memories", .wasm = @embedFile("testdata/two_memories.wasm"), .want = error.MultipleMemories },
    .{ .name = "shared_memory", .wasm = @embedFile("testdata/shared_memory.wasm"), .want = error.SharedMemory },
    .{ .name = "memory64", .wasm = @embedFile("testdata/memory64.wasm"), .want = error.Memory64 },
    .{ .name = "page_size", .wasm = @embedFile("testdata/page_size.wasm"), .want = error.CustomPageSize },
    .{ .name = "table_set", .wasm = @embedFile("testdata/table_set.wasm"), .want = error.MutableTable },
    .{ .name = "table_grow", .wasm = @embedFile("testdata/table_grow.wasm"), .want = error.MutableTable },
    .{ .name = "table_fill", .wasm = @embedFile("testdata/table_fill.wasm"), .want = error.MutableTable },
    .{ .name = "table_copy", .wasm = @embedFile("testdata/table_copy.wasm"), .want = error.MutableTable },
    .{ .name = "table_init", .wasm = @embedFile("testdata/table_init.wasm"), .want = error.MutableTable },
    .{ .name = "export_table", .wasm = @embedFile("testdata/export_table.wasm"), .want = error.MutableTable },
    .{ .name = "data_drop", .wasm = @embedFile("testdata/data_drop.wasm"), .want = error.SegmentDrop },
    .{ .name = "elem_drop", .wasm = @embedFile("testdata/elem_drop.wasm"), .want = error.SegmentDrop },
    .{ .name = "ref_global", .wasm = @embedFile("testdata/ref_global.wasm"), .want = error.RefGlobal },
    .{ .name = "gc_struct", .wasm = @embedFile("testdata/gc_struct.wasm"), .want = error.GcTypes },
    .{ .name = "gc_array", .wasm = @embedFile("testdata/gc_array.wasm"), .want = error.GcTypes },
};

test "snapshot check: each refused fixture gives its row's error" {
    for (refused) |case| {
        check(testing.allocator, case.wasm) catch |err| {
            if (err != case.want) {
                std.debug.print("{s}: got {t}, want {t}\n", .{ case.name, err, case.want });
                return error.TestUnexpectedError;
            }
            continue;
        };
        std.debug.print("{s}: accepted, want {t}\n", .{ case.name, case.want });
        return error.TestExpectedError;
    }
}

test "snapshot check: what D2 does not refuse is accepted" {
    // Active and passive data, an active element segment behind
    // `call_indirect`, a function import, an immutable funcref global, a
    // start function, `0xFC 0x09` / `0x26` bytes inside immediates, and
    // `data.drop` / `elem.drop` / `table.set` after a `return`.
    try check(testing.allocator, @embedFile("testdata/accepted.wasm"));
}

test "snapshot check: bytes that do not decode are InvalidModule" {
    try testing.expectError(error.InvalidModule, check(testing.allocator, "\x00asm\x01\x00\x00\x00\x05\x09"));
    try testing.expectError(error.InvalidModule, check(testing.allocator, "not a module"));
}

test "snapshot check: no leak when a refusal comes from the body scan" {
    try testing.checkAllAllocationFailures(testing.allocator, checkDataDrop, .{});
}

fn checkDataDrop(gpa: Allocator) !void {
    check(gpa, @embedFile("testdata/data_drop.wasm")) catch |err| switch (err) {
        error.SegmentDrop => return,
        else => |e| return e,
    };
    return error.TestExpectedError;
}
