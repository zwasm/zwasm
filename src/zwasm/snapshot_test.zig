//! Tests of the `-Dsnapshot` build (ADR-0242). The two forced tiers with
//! `snapshot = true` (`core_debugger`, `core_snapshot`; build.zig) run them.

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

const counter = @embedFile("../feature/snapshot/testdata/counter.wasm");
const counter_wizer = @embedFile("../feature/snapshot/testdata/counter.wizer.wasm");
const EngineKind = @FieldType(zwasm.Module.InstantiateOpts, "engine");

fn nextValue(inst: *zwasm.Instance) !i32 {
    var out = [_]zwasm.Value{.{ .i32 = 0 }};
    try inst.invoke("next", &.{}, &out);
    return out[0].i32;
}

/// The counter after `wizer-initialize`, saved on `save_on`.
fn savedCounter(eng: *Engine, save_on: EngineKind) ![]u8 {
    var mod = try eng.compile(counter);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = save_on });
    defer inst.deinit();
    try inst.invoke("wizer-initialize", &.{}, &.{});
    return inst.saveSnapshot(testing.allocator);
}

test "snapshot: a restored counter agrees with wizer's, saved and restored on either engine (ADR-0242 D10)" {
    const engines = [_]EngineKind{ .interp, .jit };
    for (engines) |save_on| for (engines) |restore_on| {
        var eng = try Engine.init(testing.allocator, .{});
        defer eng.deinit();
        const file = try savedCounter(&eng, save_on);
        defer testing.allocator.free(file);

        var wizer_mod = try eng.compile(counter_wizer);
        defer wizer_mod.deinit();
        var wizer = try wizer_mod.instantiate(.{ .engine = restore_on });
        defer wizer.deinit();
        var mod = try eng.compile(counter);
        defer mod.deinit();
        var inst = try mod.instantiate(.{ .engine = restore_on });
        defer inst.deinit();
        try testing.expectEqual(restore_on, inst.engine());
        try inst.restoreSnapshot(file);

        try testing.expectEqualSlices(u8, wizer.memory().?.slice(), inst.memory().?.slice());
        try testing.expectEqual(wizer.global("count").?.get().i32, inst.global("count").?.get().i32);
        for (0..3) |_| try testing.expectEqual(try nextValue(&wizer), try nextValue(&inst));
    };
}

test "snapshot: restore overwrites an instance that has run, and clears what the file does not hold" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    const file = try savedCounter(&eng, .interp);
    defer testing.allocator.free(file);

    var mod = try eng.compile(counter);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .interp });
    defer inst.deinit();
    for (0..4) |_| _ = try nextValue(&inst);
    try inst.memory().?.write(30000, @as(u8, 0x77));
    try inst.restoreSnapshot(file);
    try testing.expectEqual(@as(u8, 0), try inst.memory().?.read(u8, 30000));
    try testing.expectEqual(@as(i32, 6), try nextValue(&inst));
}

test "snapshot: a refused restore leaves the instance as it was (ADR-0242 D4)" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();

    // A file of two pages.
    var big_mod = try eng.compile(counter);
    defer big_mod.deinit();
    var big = try big_mod.instantiate(.{ .engine = .interp });
    defer big.deinit();
    try big.invoke("wizer-initialize", &.{}, &.{});
    _ = big.memory().?.grow(1).?;
    const two_pages = try big.saveSnapshot(testing.allocator);
    defer testing.allocator.free(two_pages);

    var mod = try eng.compile(counter);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .jit });
    defer inst.deinit();
    _ = try nextValue(&inst);

    inst.setMemoryPagesLimit(1);
    try testing.expectError(error.MemoryLimitExceeded, inst.restoreSnapshot(two_pages));
    inst.setMemoryPagesLimit(null);

    const one_page = try savedCounter(&eng, .interp);
    defer testing.allocator.free(one_page);
    _ = inst.memory().?.grow(2).?;
    try testing.expectError(error.MemoryTooLarge, inst.restoreSnapshot(one_page));

    var other_mod = try eng.compile(counter_wizer);
    defer other_mod.deinit();
    var other = try other_mod.instantiate(.{ .engine = .interp });
    defer other.deinit();
    try testing.expectError(error.ModuleMismatch, other.restoreSnapshot(one_page));

    try testing.expectEqual(@as(u32, 3), inst.memory().?.size());
    try testing.expectEqual(@as(i32, 1), inst.global("count").?.get().i32);
    try testing.expectEqual(@as(i32, 1), try inst.memory().?.read(i32, 0));
}

test "snapshot: save refuses what the check refuses" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(@embedFile("../feature/snapshot/testdata/data_drop.wasm"));
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .interp });
    defer inst.deinit();
    try testing.expectError(error.SegmentDrop, inst.saveSnapshot(testing.allocator));
}

test "snapshot: a host function cannot save an instance of its Engine (ADR-0242 D1)" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var counter_mod = try eng.compile(counter);
    defer counter_mod.deinit();
    var target = try counter_mod.instantiate(.{ .engine = .jit });
    defer target.deinit();

    const H = struct {
        target: *zwasm.Instance,
        got: ?anyerror = null,
        fn cb(caller: *zwasm.Caller) anyerror!void {
            const self = caller.data(@This());
            if (self.target.saveSnapshot(testing.allocator)) |file| {
                testing.allocator.free(file);
            } else |err| self.got = err;
        }
    };
    var h: H = .{ .target = &target };
    var lk = eng.linker();
    defer lk.deinit();
    try lk.defineFuncCtx("env", "cb", &h, fn (*zwasm.Caller) anyerror!void, H.cb);
    var host_mod = try eng.compile(@embedFile("../feature/snapshot/testdata/call_host.wasm"));
    defer host_mod.deinit();
    var host = try lk.instantiate(&host_mod, .{});
    defer host.deinit();
    try host.invoke("go", &.{}, &.{});
    try testing.expectEqual(@as(?anyerror, error.CallInProgress), h.got);
}

test "snapshot: restore refuses memory that is not whole pages or a region outside it, before any write" {
    // The codec refuses both first; restore checks them again only because
    // its writes depend on them, so this test does not reach that copy.
    const format = @import("../feature/snapshot/format.zig");
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(counter);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .interp });
    defer inst.deinit();
    _ = try nextValue(&inst);

    var id: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(counter, &id, .{});
    const globals = [_]format.Global{.{ .index = 0, .value = .{ .i32 = 9 } }};
    const marker: [16]u8 = @splat(0xee);
    const cases = [_]format.Memory{
        // 16 bytes past one page: a byte length that is not whole pages.
        .{ .index = 0, .page_size_log2 = 16, .byte_len = 65536 + 16, .regions = &.{.{ .offset = 65536, .bytes = &marker }} },
        // A region past the end.
        .{ .index = 0, .page_size_log2 = 16, .byte_len = 65536, .regions = &.{.{ .offset = 65530, .bytes = &marker }} },
    };
    for (cases) |m| {
        const file = try format.encode(testing.allocator, .{ .module_id = id, .globals = &globals, .memory = m });
        defer testing.allocator.free(file);
        try testing.expectError(error.BadRegion, inst.restoreSnapshot(file));
        try testing.expectEqual(@as(u32, 1), inst.memory().?.size());
        try testing.expectEqual(@as(i32, 1), inst.global("count").?.get().i32);
    }
}

test "snapshot: the file holds the counter's state as ADR-0242's format lays it out, and survives a trip through the filesystem" {
    const format = @import("../feature/snapshot/format.zig");
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    const file = try savedCounter(&eng, .jit);
    defer testing.allocator.free(file);

    // Header, one i32 global, two one-byte regions, CRC.
    try testing.expectEqual(@as(usize, 40 + 22 + (9 + 17 + 17 + 17) + 4), file.len);
    var d = try format.decode(testing.allocator, file);
    defer d.deinit(testing.allocator);
    var id: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(counter, &id, .{});
    try testing.expectEqualSlices(u8, &id, &d.snapshot.module_id);
    try testing.expectEqualSlices(format.Global, &.{.{ .index = 0, .value = .{ .i32 = 5 } }}, d.snapshot.globals);
    const m = d.snapshot.memory.?;
    try testing.expectEqual(@as(u64, 65536), m.byte_len);
    try testing.expectEqual(@as(usize, 2), m.regions.len);
    try testing.expectEqual(@as(u64, 0), m.regions[0].offset);
    try testing.expectEqualSlices(u8, &.{5}, m.regions[0].bytes);
    try testing.expectEqual(@as(u64, 60000), m.regions[1].offset);
    try testing.expectEqualSlices(u8, &.{0xab}, m.regions[1].bytes);

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "counter.zsn", .data = file });
    const read = try tmp.dir.readFileAlloc(io, "counter.zsn", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(read);

    var mod = try eng.compile(counter);
    defer mod.deinit();
    var inst = try mod.instantiate(.{ .engine = .interp });
    defer inst.deinit();
    _ = try nextValue(&inst);

    // One flipped bit anywhere fails the CRC, and nothing is written.
    read[60] ^= 0x10;
    try testing.expectError(error.BadChecksum, inst.restoreSnapshot(read));
    try testing.expectEqual(@as(i32, 1), inst.global("count").?.get().i32);
    read[60] ^= 0x10;

    try inst.restoreSnapshot(read);
    try testing.expectEqual(@as(u8, 0xab), try inst.memory().?.read(u8, 60000));
    try testing.expectEqual(@as(i32, 6), try nextValue(&inst));
}

test "snapshot: restore refuses a file that lies in the instance's own memory" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    const file = try savedCounter(&eng, .interp);
    defer testing.allocator.free(file);

    for ([_]EngineKind{ .interp, .jit }) |kind| {
        var mod = try eng.compile(counter);
        defer mod.deinit();
        var inst = try mod.instantiate(.{ .engine = kind });
        defer inst.deinit();
        _ = try nextValue(&inst);
        const mem = inst.memory().?.slice();
        @memcpy(mem[1024..][0..file.len], file);
        try testing.expectError(error.FileInMemory, inst.restoreSnapshot(mem[1024..][0..file.len]));
        try testing.expectEqual(@as(i32, 1), inst.global("count").?.get().i32);
        try testing.expectEqual(@as(i32, 2), try nextValue(&inst));
    }
}

test "snapshot: restore clears bytes on both sides of a page boundary and keeps the file's" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    const file = try savedCounter(&eng, .interp);
    defer testing.allocator.free(file);

    for ([_]EngineKind{ .interp, .jit }) |kind| {
        var mod = try eng.compile(counter);
        defer mod.deinit();
        var inst = try mod.instantiate(.{ .engine = kind });
        defer inst.deinit();
        const mem = inst.memory().?.slice();
        // Across a 4 KiB boundary, and at the end of memory.
        @memset(mem[4090..4102], 0xff);
        mem[mem.len - 1] = 0xff;
        try inst.restoreSnapshot(file);
        try testing.expect(std.mem.allEqual(u8, mem[4090..4102], 0));
        try testing.expectEqual(@as(u8, 0), mem[mem.len - 1]);
        try testing.expectEqual(@as(u8, 5), mem[0]);
        try testing.expectEqual(@as(u8, 0xab), mem[60000]);
    }
}

/// The resident set in KiB, from Linux's `/proc/self/status`.
fn residentKib() !u64 {
    var buf: [4096]u8 = undefined;
    const status = try std.Io.Dir.cwd().readFile(testing.io, "/proc/self/status", &buf);
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "VmRSS:")) continue;
        var words = std.mem.tokenizeAny(u8, line["VmRSS:".len..], " \t");
        return std.fmt.parseInt(u64, words.next() orelse return error.NoVmRss, 10);
    }
    return error.NoVmRss;
}

test "snapshot: restoring a large all-zero memory writes only the pages that are not zero" {
    // Linux-pinned (ADR-0122 D3): the resident set is read from
    // `/proc/self/status`. The page-boundary test above checks the clearing
    // itself on every OS.
    if (comptime @import("builtin").os.tag != .linux) return;
    const sparse = @embedFile("../feature/snapshot/testdata/sparse.wasm");
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var mod = try eng.compile(sparse);
    defer mod.deinit();

    for ([_]EngineKind{ .interp, .jit }) |kind| {
        const file = file: {
            var saved = try mod.instantiate(.{ .engine = kind });
            defer saved.deinit();
            try saved.invoke("clear_and_grow", &.{}, &.{});
            break :file try saved.saveSnapshot(testing.allocator);
        };
        defer testing.allocator.free(file);

        // A fresh instance has the data segment's byte; restore grows it to
        // 256 MiB and must clear that byte without writing the rest.
        var inst = try mod.instantiate(.{ .engine = kind });
        defer inst.deinit();
        const before = try residentKib();
        try inst.restoreSnapshot(file);
        const grown = try residentKib() -| before;
        try testing.expectEqual(@as(u8, 0), inst.memory().?.slice()[0]);
        try testing.expectEqual(@as(usize, 4096 * 65536), inst.memory().?.slice().len);
        if (grown > 32 * 1024) {
            std.debug.print("{t}: restore made {d} KiB resident\n", .{ kind, grown });
            return error.TestUnexpectedResult;
        }
    }
}
