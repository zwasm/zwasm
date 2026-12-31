//! The snapshot file codec, version 1 (ADR-0242 D3): bytes to a `Snapshot`
//! and back, with no knowledge of engines or modules. Little-endian
//! throughout:
//!
//!   magic "\0zsn" | version u32 | module_id [32]u8 | sections | crc32 u32
//!
//! A section is `{ id: u8, len: u64, body }`. Ids 0x01-0x7F are required,
//! in increasing order; 0x80-0xFF are skipped by a reader that does not know
//! them. Section 0x01 holds the mutable defined globals, 0x02 the memory as
//! non-zero regions. The CRC is `std.hash.Crc32` of every byte before it.
//!
//! Zone 1 (`src/feature/snapshot/`); imports `std` only.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const magic = [4]u8{ 0x00, 'z', 's', 'n' };
pub const version: u32 = 1;

/// Raw bits; f32/f64 are never converted (NaN payloads survive).
pub const Value = union(enum) { i32: u32, i64: u64, f32: u32, f64: u64, v128: u128 };
pub const Global = struct { index: u32, value: Value };
/// `bytes` borrows: from linear memory when encoding, from the input when decoding.
pub const Region = struct { offset: u64, bytes: []const u8 };
pub const Memory = struct { index: u32, page_size_log2: u8, byte_len: u64, regions: []const Region };

pub const Snapshot = struct {
    module_id: [32]u8,
    globals: []const Global,
    memory: ?Memory,
};

pub const DecodeError = error{
    BadMagic,
    UnsupportedVersion,
    Truncated,
    BadChecksum,
    BadSection,
    BadValType,
    BadGlobalOrder,
    BadRegion,
    TrailingBytes,
    OutOfMemory,
};

const section_globals: u8 = 0x01;
const section_memory: u8 = 0x02;
const first_skippable: u8 = 0x80;

const header_len = 4 + 4 + 32;
const crc_len = 4;
const section_header_len = 1 + 8;
/// The smallest global entry (index, type, a 4-byte value) and region
/// (offset, len, one byte): what a `count` is checked against.
const min_global_len = 4 + 1 + 4;
const min_region_len = 8 + 8 + 1;

fn typeCode(v: Value) u8 {
    return switch (v) {
        .i32 => 0x7F,
        .i64 => 0x7E,
        .f32 => 0x7D,
        .f64 => 0x7C,
        .v128 => 0x7B,
    };
}

fn valueLen(v: Value) usize {
    return switch (v) {
        .i32, .f32 => 4,
        .i64, .f64 => 8,
        .v128 => 16,
    };
}

fn globalsBodyLen(globals: []const Global) usize {
    var n: usize = 4;
    for (globals) |g| n += 4 + 1 + valueLen(g.value);
    return n;
}

fn memoryBodyLen(m: Memory) usize {
    var n: usize = 4 + 1 + 8 + 4;
    for (m.regions) |r| n += 8 + 8 + r.bytes.len;
    return n;
}

/// Caller owns the result.
pub fn encode(gpa: Allocator, s: Snapshot) Allocator.Error![]u8 {
    // Sized up front, so the file is one allocation and the writes need no
    // error path.
    const globals_len = globalsBodyLen(s.globals);
    const memory_len = if (s.memory) |m| memoryBodyLen(m) else 0;
    var total = header_len + section_header_len + globals_len + crc_len;
    if (s.memory != null) total += section_header_len + memory_len;

    const out = try gpa.alloc(u8, total);
    var w: Writer = .{ .buf = out };
    w.bytes(&magic);
    w.int(u32, version);
    w.bytes(&s.module_id);

    w.int(u8, section_globals);
    w.int(u64, globals_len);
    w.int(u32, @intCast(s.globals.len));
    for (s.globals) |g| {
        w.int(u32, g.index);
        w.int(u8, typeCode(g.value));
        switch (g.value) {
            .i32, .f32 => |x| w.int(u32, x),
            .i64, .f64 => |x| w.int(u64, x),
            .v128 => |x| w.int(u128, x),
        }
    }

    if (s.memory) |m| {
        w.int(u8, section_memory);
        w.int(u64, memory_len);
        w.int(u32, m.index);
        w.int(u8, m.page_size_log2);
        w.int(u64, m.byte_len);
        w.int(u32, @intCast(m.regions.len));
        for (m.regions) |r| {
            w.int(u64, r.offset);
            w.int(u64, r.bytes.len);
            w.bytes(r.bytes);
        }
    }

    w.int(u32, std.hash.Crc32.hash(out[0 .. total - crc_len]));
    std.debug.assert(w.pos == total);
    return out;
}

const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    fn bytes(w: *Writer, b: []const u8) void {
        @memcpy(w.buf[w.pos..][0..b.len], b);
        w.pos += b.len;
    }

    fn int(w: *Writer, comptime T: type, v: T) void {
        std.mem.writeInt(T, w.buf[w.pos..][0..@sizeOf(T)], v, .little);
        w.pos += @sizeOf(T);
    }
};

/// Reads `bytes[pos..end]`; every read checks against `end` first, so no
/// slice is taken past the input whatever a length field says.
const Reader = struct {
    bytes: []const u8,
    pos: usize,
    end: usize,

    fn left(r: *const Reader) usize {
        return r.end - r.pos;
    }

    fn take(r: *Reader, n: u64) DecodeError![]const u8 {
        if (n > r.left()) return error.Truncated;
        const out = r.bytes[r.pos..][0..@intCast(n)];
        r.pos += @intCast(n);
        return out;
    }

    fn int(r: *Reader, comptime T: type) DecodeError!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

pub const Decoded = struct {
    snapshot: Snapshot,

    pub fn deinit(self: *Decoded, gpa: Allocator) void {
        gpa.free(self.snapshot.globals);
        if (self.snapshot.memory) |m| gpa.free(m.regions);
        self.* = undefined;
    }
};

/// The result's `globals` and `regions` arrays are allocated (free with
/// `Decoded.deinit`); every `Region.bytes` points into `bytes`, so `bytes`
/// must outlive the result.
pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!Decoded {
    if (bytes.len < magic.len) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..magic.len], &magic)) return error.BadMagic;
    if (bytes.len < 8) return error.Truncated;
    if (std.mem.readInt(u32, bytes[4..8], .little) != version) return error.UnsupportedVersion;
    if (bytes.len < header_len + crc_len) return error.Truncated;
    const body_end = bytes.len - crc_len;
    const crc = std.mem.readInt(u32, bytes[body_end..][0..crc_len], .little);
    // The CRC first: a damaged file is reported as damaged, not as whatever
    // field the damage landed in.
    if (crc != std.hash.Crc32.hash(bytes[0..body_end])) return error.BadChecksum;

    var s: Snapshot = .{ .module_id = bytes[8..header_len].*, .globals = &.{}, .memory = null };
    var have_globals = false;
    errdefer {
        gpa.free(s.globals);
        if (s.memory) |m| gpa.free(m.regions);
    }

    var r: Reader = .{ .bytes = bytes, .pos = header_len, .end = body_end };
    var last_required: u8 = 0;
    while (r.left() > 0) {
        // Fewer bytes than a section header: nothing accounts for them.
        if (r.left() < section_header_len) return error.TrailingBytes;
        const id = try r.int(u8);
        const len = try r.int(u64);
        // `take` checks `len` against what is left, so the end cannot wrap.
        var sec: Reader = .{ .bytes = bytes, .pos = r.pos, .end = r.pos };
        _ = try r.take(len);
        sec.end = r.pos;

        if (id >= first_skippable) continue;
        if (id <= last_required) return error.BadSection;
        last_required = id;
        switch (id) {
            section_globals => {
                s.globals = try decodeGlobals(gpa, &sec);
                have_globals = true;
            },
            section_memory => s.memory = try decodeMemory(gpa, &sec),
            else => return error.BadSection,
        }
        if (sec.left() != 0) return error.TrailingBytes;
    }
    if (!have_globals) return error.BadSection;
    return .{ .snapshot = s };
}

fn decodeGlobals(gpa: Allocator, r: *Reader) DecodeError![]Global {
    const count = try r.int(u32);
    if (count > r.left() / min_global_len) return error.Truncated;
    const out = try gpa.alloc(Global, count);
    errdefer gpa.free(out);
    for (out, 0..) |*g, i| {
        const index = try r.int(u32);
        if (i > 0 and index <= out[i - 1].index) return error.BadGlobalOrder;
        const value: Value = switch (try r.int(u8)) {
            0x7F => .{ .i32 = try r.int(u32) },
            0x7E => .{ .i64 = try r.int(u64) },
            0x7D => .{ .f32 = try r.int(u32) },
            0x7C => .{ .f64 = try r.int(u64) },
            0x7B => .{ .v128 = try r.int(u128) },
            else => return error.BadValType,
        };
        g.* = .{ .index = index, .value = value };
    }
    return out;
}

fn decodeMemory(gpa: Allocator, r: *Reader) DecodeError!Memory {
    const index = try r.int(u32);
    const page_size_log2 = try r.int(u8);
    const byte_len = try r.int(u64);
    // Not a size a u64 `byte_len` can hold a page of.
    if (page_size_log2 >= 64) return error.BadSection;
    if (byte_len & ((@as(u64, 1) << @intCast(page_size_log2)) - 1) != 0) return error.BadRegion;

    const count = try r.int(u32);
    if (count > r.left() / min_region_len) return error.Truncated;
    const regions = try gpa.alloc(Region, count);
    errdefer gpa.free(regions);
    // Sorted and non-overlapping, so restore can write them in order with
    // no bookkeeping.
    var prev_end: u64 = 0;
    for (regions) |*region| {
        const offset = try r.int(u64);
        const len = try r.int(u64);
        if (len == 0 or offset < prev_end) return error.BadRegion;
        const end = std.math.add(u64, offset, len) catch return error.BadRegion;
        if (end > byte_len) return error.BadRegion;
        region.* = .{ .offset = offset, .bytes = try r.take(len) };
        prev_end = end;
    }
    return .{ .index = index, .page_size_log2 = page_size_log2, .byte_len = byte_len, .regions = regions };
}

/// The shortest run of zero bytes that splits a region in two.
const min_zero_gap = 16;

/// The v1 encoder's cut policy: regions covering every non-zero byte of
/// `mem`, cut where 16 or more zero bytes in a row lie between two non-zero
/// bytes. Slices point into `mem`. Caller frees the returned array.
pub fn regionsOf(gpa: Allocator, mem: []const u8) Allocator.Error![]Region {
    var out: std.ArrayList(Region) = .empty;
    errdefer out.deinit(gpa);
    var start = std.mem.findNone(u8, mem, &.{0}) orelse return out.toOwnedSlice(gpa);
    // Each turn steps over one run of non-zero bytes and the zeros after it;
    // a long enough zero run closes the region.
    var pos = start;
    while (true) {
        const run_end = std.mem.findScalarPos(u8, mem, pos, 0) orelse mem.len;
        const next = std.mem.findNonePos(u8, mem, run_end, &.{0}) orelse {
            try out.append(gpa, .{ .offset = start, .bytes = mem[start..run_end] });
            return out.toOwnedSlice(gpa);
        };
        if (next - run_end >= min_zero_gap) {
            try out.append(gpa, .{ .offset = start, .bytes = mem[start..run_end] });
            start = next;
        }
        pos = next;
    }
}

const testing = std.testing;

/// Appendix B's golden case: module id 0x11 x 32, one i32 global at index 0
/// holding 5, one 64 KiB memory whose only non-zero byte is 5 at address 0.
const golden = hex(
    "007a736e01000000111111111111111111111111111111111111111111111111" ++
        "1111111111111111010d0000000000000001000000000000007f050000000222" ++
        "0000000000000000000000100000010000000000010000000000000000000000" ++
        "01000000000000000592422556",
).*;

fn hex(comptime s: []const u8) *const [s.len / 2]u8 {
    return comptime blk: {
        var out: [s.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, s) catch unreachable;
        const final = out;
        break :blk &final;
    };
}

fn goldenSnapshot() Snapshot {
    const S = struct {
        const globals = [_]Global{.{ .index = 0, .value = .{ .i32 = 5 } }};
        const regions = [_]Region{.{ .offset = 0, .bytes = &.{5} }};
    };
    return .{
        .module_id = @splat(0x11),
        .globals = &S.globals,
        .memory = .{ .index = 0, .page_size_log2 = 16, .byte_len = 65536, .regions = &S.regions },
    };
}

fn expectSameSnapshot(want: Snapshot, got: Snapshot) !void {
    try testing.expectEqualSlices(u8, &want.module_id, &got.module_id);
    try testing.expectEqualSlices(Global, want.globals, got.globals);
    try testing.expectEqual(want.memory == null, got.memory == null);
    const wm = want.memory orelse return;
    const gm = got.memory.?;
    try testing.expectEqual(wm.index, gm.index);
    try testing.expectEqual(wm.page_size_log2, gm.page_size_log2);
    try testing.expectEqual(wm.byte_len, gm.byte_len);
    try testing.expectEqual(wm.regions.len, gm.regions.len);
    for (wm.regions, gm.regions) |a, b| {
        try testing.expectEqual(a.offset, b.offset);
        try testing.expectEqualSlices(u8, a.bytes, b.bytes);
    }
}

/// decode(encode(s)) == s, and encode(decode(b)) == b.
fn expectRoundTrip(s: Snapshot) !void {
    const bytes = try encode(testing.allocator, s);
    defer testing.allocator.free(bytes);
    var d = try decode(testing.allocator, bytes);
    defer d.deinit(testing.allocator);
    try expectSameSnapshot(s, d.snapshot);
    const again = try encode(testing.allocator, d.snapshot);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

test "format: golden case is 109 bytes, byte for byte" {
    const bytes = try encode(testing.allocator, goldenSnapshot());
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &golden, bytes);
    try expectRoundTrip(goldenSnapshot());
}

test "format: round trips" {
    // No globals and no memory.
    try expectRoundTrip(.{ .module_id = @splat(1), .globals = &.{}, .memory = null });

    // All five types; the f32 is a NaN with a payload, the f64 a signalling NaN.
    const globals = [_]Global{
        .{ .index = 1, .value = .{ .i32 = 0xdead_beef } },
        .{ .index = 2, .value = .{ .i64 = 0x0123_4567_89ab_cdef } },
        .{ .index = 4, .value = .{ .f32 = 0x7fc0_1234 } },
        .{ .index = 7, .value = .{ .f64 = 0x7ff0_0000_0000_0001 } },
        .{ .index = 9, .value = .{ .v128 = 0x0f0e0d0c_0b0a0908_07060504_03020100 } },
    };
    try expectRoundTrip(.{ .module_id = @splat(2), .globals = &globals, .memory = null });

    // A memory of length 0.
    try expectRoundTrip(.{
        .module_id = @splat(3),
        .globals = &.{},
        .memory = .{ .index = 0, .page_size_log2 = 16, .byte_len = 0, .regions = &.{} },
    });

    // Regions at offset 0 and ending at byte_len, with zeros inside one.
    const regions = [_]Region{
        .{ .offset = 0, .bytes = &.{ 1, 0, 2 } },
        .{ .offset = 65534, .bytes = &.{ 3, 4 } },
    };
    try expectRoundTrip(.{
        .module_id = @splat(4),
        .globals = &globals,
        .memory = .{ .index = 0, .page_size_log2 = 16, .byte_len = 65536, .regions = &regions },
    });
}

/// Rewrites the CRC, so a test reaches the check after it.
fn fixCrc(b: []u8) void {
    std.mem.writeInt(u32, b[b.len - 4 ..][0..4], std.hash.Crc32.hash(b[0 .. b.len - 4]), .little);
}

/// The golden file with `edit` applied, its CRC rewritten.
fn goldenWith(comptime edit: fn (*[golden.len]u8) void) [golden.len]u8 {
    var b = golden;
    edit(&b);
    fixCrc(&b);
    return b;
}

/// Offsets into `golden`.
const at_globals = header_len;
const at_global_count = at_globals + section_header_len;
const at_global_index = at_global_count + 4;
const at_global_type = at_global_index + 4;
const at_memory = at_globals + section_header_len + 13;
const at_byte_len = at_memory + section_header_len + 4 + 1;
const at_region_count = at_byte_len + 8;
const at_region_offset = at_region_count + 4;
const at_region_len = at_region_offset + 8;

fn expectDecodeError(want: DecodeError, bytes: []const u8) !void {
    try testing.expectError(want, decode(testing.allocator, bytes));
}

/// Builds a file from a header (golden's) and the given section bytes.
fn fileOf(comptime sections: []const u8) [header_len + sections.len + crc_len]u8 {
    var b: [header_len + sections.len + crc_len]u8 = undefined;
    @memcpy(b[0..header_len], golden[0..header_len]);
    @memcpy(b[header_len..][0..sections.len], sections);
    fixCrc(&b);
    return b;
}

const golden_globals = golden[at_globals..at_memory];
const golden_memory = golden[at_memory .. golden.len - crc_len];
const empty_globals = hex("01" ++ "0400000000000000" ++ "00000000");

test "format: header rejections" {
    try expectDecodeError(error.BadMagic, &(golden[0..3].* ++ [_]u8{'x'} ++ golden[4..].*));
    var v2 = golden;
    v2[4] = 2;
    try expectDecodeError(error.UnsupportedVersion, &v2);
    try expectDecodeError(error.Truncated, golden[0..2]);
    try expectDecodeError(error.Truncated, golden[0 .. header_len + 3]);
    var bad_crc = golden;
    bad_crc[golden.len - 1] ^= 1;
    try expectDecodeError(error.BadChecksum, &bad_crc);
    var bad_body = golden;
    bad_body[at_global_type + 1] ^= 1;
    try expectDecodeError(error.BadChecksum, &bad_body);
}

test "format: section rejections" {
    // Out of order, repeated, unknown required, id 0, globals missing.
    try expectDecodeError(error.BadSection, &fileOf(golden_memory ++ golden_globals));
    try expectDecodeError(error.BadSection, &fileOf(golden_globals ++ golden_globals));
    try expectDecodeError(error.BadSection, &fileOf(golden_globals ++ hex("03" ++ "0000000000000000")));
    try expectDecodeError(error.BadSection, &fileOf(hex("00" ++ "0000000000000000") ++ golden_globals));
    try expectDecodeError(error.BadSection, &fileOf(golden_memory));
    try expectDecodeError(error.BadSection, &fileOf(""));
    // A length running past the end, including one that would wrap.
    try expectDecodeError(error.Truncated, &fileOf(hex("01" ++ "0e00000000000000" ++ "00000000")));
    try expectDecodeError(error.Truncated, &fileOf(hex("01" ++ "ffffffffffffffff" ++ "00000000")));
    // Bytes no field accounts for: inside a section, or after the last one.
    try expectDecodeError(error.TrailingBytes, &fileOf(hex("01" ++ "0500000000000000" ++ "00000000ff")));
    try expectDecodeError(error.TrailingBytes, &fileOf(golden_globals ++ hex("0000")));
}

test "format: global rejections" {
    try expectDecodeError(error.BadValType, &goldenWith(struct {
        fn f(b: *[golden.len]u8) void {
            b[at_global_type] = 0x70;
        }
    }.f));
    const two = struct {
        fn of(comptime first: []const u8, comptime second: []const u8) []const u8 {
            return hex("01" ++ "1600000000000000" ++ "02000000" ++
                first ++ "7f" ++ "00000000" ++ second ++ "7f" ++ "00000000");
        }
    };
    try expectDecodeError(error.BadGlobalOrder, &fileOf(two.of("03000000", "03000000")));
    try expectDecodeError(error.BadGlobalOrder, &fileOf(two.of("03000000", "02000000")));
    var ok = try decode(testing.allocator, &fileOf(two.of("02000000", "03000000")));
    ok.deinit(testing.allocator);
    // A value cut short by its section's length.
    try expectDecodeError(error.Truncated, &fileOf(hex("01" ++ "0b00000000000000" ++ "01000000" ++ "00000000" ++ "7f" ++ "0500")));
}

test "format: region rejections" {
    const cases = .{
        // An empty region.
        .{ "0000000000000000", "0000000000000000" },
        // Past byte_len, and an offset + len that wraps.
        .{ "ffff000000000000", "0200000000000000" },
        .{ "ffffffffffffffff", "0200000000000000" },
    };
    inline for (cases) |c| {
        const b = goldenWith(struct {
            fn f(x: *[golden.len]u8) void {
                x[at_region_offset..][0..8].* = hex(c[0]).*;
                x[at_region_len..][0..8].* = hex(c[1]).*;
            }
        }.f);
        try expectDecodeError(error.BadRegion, &b);
    }
    // byte_len not a whole number of pages.
    try expectDecodeError(error.BadRegion, &goldenWith(struct {
        fn f(b: *[golden.len]u8) void {
            b[at_byte_len] = 1;
        }
    }.f));
    // Out of order (overlapping): the second region starts inside the first.
    const mem = "02" ++ "3400000000000000" ++ "00000000" ++ "10" ++ "0000010000000000" ++ "02000000";
    try expectDecodeError(error.BadRegion, &fileOf(empty_globals ++ hex(mem ++
        "0000000000000000" ++ "0200000000000000" ++ "0505" ++
        "0100000000000000" ++ "0100000000000000" ++ "05")));
}

test "format: a count is checked before it is allocated" {
    // Any allocation fails, so a count that reached the allocator would be
    // OutOfMemory, not Truncated.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const globals = fileOf(hex("01" ++ "0400000000000000" ++ "ffffffff"));
    try testing.expectError(error.Truncated, decode(failing.allocator(), &globals));
    const regions = fileOf(empty_globals ++ hex("02" ++ "1100000000000000" ++
        "00000000" ++ "10" ++ "0000000000000000" ++ "ffffffff"));
    try testing.expectError(error.Truncated, decode(failing.allocator(), &regions));
    try testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "format: a skippable section is skipped" {
    const skip = comptime hex("80" ++ "0300000000000000" ++ "abcdef");
    const empty = comptime hex("ff" ++ "0000000000000000");
    inline for (.{
        fileOf(skip ++ golden_globals ++ golden_memory),
        fileOf(golden_globals ++ skip ++ golden_memory),
        fileOf(golden_globals ++ golden_memory ++ empty),
    }) |b| {
        var d = try decode(testing.allocator, &b);
        defer d.deinit(testing.allocator);
        try expectSameSnapshot(goldenSnapshot(), d.snapshot);
    }
}

test "format: no leak when an allocation fails" {
    const S = struct {
        fn run(gpa: Allocator, bytes: []const u8) !void {
            var d = decode(gpa, bytes) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return error.TestUnexpectedError,
            };
            d.deinit(gpa);
        }
        fn regions(gpa: Allocator, mem: []const u8) !void {
            gpa.free(try regionsOf(gpa, mem));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.run, .{@as([]const u8, &golden)});
    try testing.checkAllAllocationFailures(testing.allocator, S.regions, .{@as([]const u8, &([_]u8{1} ++ zeros(20) ++ [_]u8{2}))});
}

/// Decodes and frees; any value or error is fine, a panic is not.
fn decodeAny(bytes: []const u8) void {
    var d = decode(testing.allocator, bytes) catch return;
    d.deinit(testing.allocator);
}

test "format: never panics on a prefix or a flipped byte" {
    const regions = [_]Region{ .{ .offset = 0, .bytes = &.{ 1, 2 } }, .{ .offset = 40, .bytes = &.{3} } };
    const globals = [_]Global{ .{ .index = 0, .value = .{ .v128 = 7 } }, .{ .index = 3, .value = .{ .f32 = 1 } } };
    const rich = try encode(testing.allocator, .{
        .module_id = @splat(9),
        .globals = &globals,
        .memory = .{ .index = 0, .page_size_log2 = 16, .byte_len = 65536, .regions = &regions },
    });
    defer testing.allocator.free(rich);
    const copy = try testing.allocator.alloc(u8, rich.len);
    defer testing.allocator.free(copy);

    for ([_][]const u8{ &golden, rich }) |valid| {
        const b = copy[0..valid.len];
        for (0..valid.len + 1) |n| decodeAny(valid[0..n]);
        for (0..valid.len) |i| {
            for ([_]u8{ 0x01, 0x80, 0xff }) |flip| {
                @memcpy(b, valid);
                b[i] ^= flip;
                decodeAny(b);
                // With the CRC rewritten, the flip reaches the parser.
                if (b.len >= header_len + crc_len) {
                    fixCrc(b);
                    decodeAny(b);
                }
            }
        }
    }
}

fn expectRegions(mem: []const u8, want: []const [2]usize) !void {
    const got = try regionsOf(testing.allocator, mem);
    defer testing.allocator.free(got);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(@as(u64, w[0]), g.offset);
        try testing.expectEqual(w[1], g.bytes.len);
    }
    // Reassembled over zeros, the regions give `mem` back.
    const back = try testing.allocator.alloc(u8, mem.len);
    defer testing.allocator.free(back);
    @memset(back, 0);
    for (got) |r| @memcpy(back[@intCast(r.offset)..][0..r.bytes.len], r.bytes);
    try testing.expectEqualSlices(u8, mem, back);
}

test "format: regionsOf cuts at 16 or more zeros" {
    const zero64 = zeros(64);
    try expectRegions(&zero64, &.{});
    try expectRegions(&.{}, &.{});
    try expectRegions(zero64[0..63] ++ [_]u8{9}, &.{.{ 63, 1 }});
    try expectRegions(&([_]u8{1} ++ zeros(15) ++ [_]u8{2}), &.{.{ 0, 17 }});
    try expectRegions(&([_]u8{1} ++ zeros(16) ++ [_]u8{2}), &.{ .{ 0, 1 }, .{ 17, 1 } });
    try expectRegions(&(zeros(3) ++ [_]u8{ 1, 1 } ++ zeros(20) ++ [_]u8{ 2, 0, 3 } ++ zeros(5)), &.{ .{ 3, 2 }, .{ 25, 3 } });
}

fn zeros(comptime n: usize) [n]u8 {
    return @splat(0);
}
