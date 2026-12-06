//! Relaxable AArch64 conditional branches used for targets whose final
//! distance is not known when the branch is emitted.
//!
//! Zone 2 (`src/engine/codegen/arm64/`).

const std = @import("std");
const gpr = @import("gpr.zig");
const inst = @import("inst.zig");
const inst_neon = @import("inst_neon.zig");
const decline_note = @import("../shared/decline_note.zig");

pub const Error = error{ OutOfMemory, UnsupportedOp };

/// Maximum byte displacement for the 3-instruction `ADR + ADD + LDR Q`
/// wide SIMD literal load (12-bit page count << 12 + 16-byte-scaled imm12).
pub const simd_wide_reach_bytes: u64 = (1 << 24) - 16;

/// Sites at or above 90% of `imm19` reach are recorded in `next_selected`
/// so that if a genuine breach triggers re-emission, borderline sites widen
/// together and avoid cascading retries.
pub const imm19_limit_approach_bytes: u64 = (inst.reachBytes(i19) * 9) / 10;

fn spanNearImm19Limit(from: u32, to: u32) bool {
    const distance: u64 = if (to >= from) to - from else from - to;
    return distance >= imm19_limit_approach_bytes;
}

/// Conditional branch or SIMD literal load carried by a relaxable fixup
/// so `patch` / `patchLdrQ` can re-encode either the 1-word `imm19` form
/// or the widened form.
pub const Kind = union(enum) {
    b_cond: inst.Cond,
    cbz_w: inst.Xn,
    cbnz_w: inst.Xn,
    ldr_q: inst_neon.Vn,
};

/// One emitted relaxable branch site. `ordinal` is stable across
/// compile retries for the same ZIR stream; `is_long` records whether
/// this pass emitted the 2-word form.
pub const Fixup = struct {
    byte_offset: u32,
    ordinal: u32,
    is_long: bool,
    kind: Kind,
};

/// Per-attempt branch-relaxation state. `selected` is the sorted list of
/// branch ordinals widened on this pass; any short branch whose target
/// exceeds `imm19` appends its ordinal to `next_selected` and sets
/// `has_real_breach` so the caller retries.
pub const State = struct {
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    selected: []const u32,
    next_selected: *std.ArrayList(u32),
    selected_index: usize = 0,
    total: u32 = 0,
    long_count: u32 = 0,
    has_real_breach: bool = false,

    /// Emit either a 1-word conditional placeholder (when `ordinal` is not
    /// in `selected`) or an inverted short branch over `B 0` (+2 words).
    pub fn emit(self: *State, kind: Kind) Error!Fixup {
        const ordinal = self.total;
        self.total += 1;
        while (self.selected_index < self.selected.len and self.selected[self.selected_index] < ordinal) {
            self.selected_index += 1;
        }
        const is_long = self.selected_index < self.selected.len and self.selected[self.selected_index] == ordinal;
        if (is_long) self.selected_index += 1;
        if (is_long) self.long_count += 1;

        const byte_offset: u32 = @intCast(self.buf.items.len);
        switch (kind) {
            .b_cond => |cond| {
                const word = if (is_long) inst.encBCond(inst.invertCond(cond), 2) else inst.encBCond(cond, 0);
                try gpr.writeU32(self.allocator, self.buf, word);
                if (is_long) try gpr.writeU32(self.allocator, self.buf, inst.encB(0));
            },
            .cbz_w => |rt| {
                const word = if (is_long) inst.encCbnzW(rt, 2) else inst.encCbzW(rt, 0);
                try gpr.writeU32(self.allocator, self.buf, word);
                if (is_long) try gpr.writeU32(self.allocator, self.buf, inst.encB(0));
            },
            .cbnz_w => |rt| {
                const word = if (is_long) inst.encCbzW(rt, 2) else inst.encCbnzW(rt, 0);
                try gpr.writeU32(self.allocator, self.buf, word);
                if (is_long) try gpr.writeU32(self.allocator, self.buf, inst.encB(0));
            },
            .ldr_q => |rt| {
                if (is_long) {
                    try gpr.writeU32(self.allocator, self.buf, inst.encAdr(16, 0));
                    try gpr.writeU32(self.allocator, self.buf, inst.encAddImm12Lsl12(16, 16, 0));
                    try gpr.writeU32(self.allocator, self.buf, inst_neon.encLdrQImm(rt, 16, 0));
                } else {
                    try gpr.writeU32(self.allocator, self.buf, inst_neon.encLdrLiteralQ(rt, 0));
                }
            },
        }
        return .{ .byte_offset = byte_offset, .ordinal = ordinal, .is_long = is_long, .kind = kind };
    }

    /// Patch `fixup` to `target_byte`. Short branches that overflow `imm19`
    /// record a breach in `next_selected` and set `has_real_breach`;
    /// near-limit (>= 90%) and already-long branches also record in
    /// `next_selected` so `next_selected` is the complete retry set.
    pub fn patch(self: *State, fixup: Fixup, target_byte: u32) Error!void {
        const branch_byte = fixup.byte_offset + (if (fixup.is_long) @as(u32, 4) else 0);
        if (!fixup.is_long) {
            const disp = inst.wordDisp(i19, branch_byte, target_byte) orelse {
                self.has_real_breach = true;
                try self.next_selected.append(self.allocator, fixup.ordinal);
                return;
            };
            if (spanNearImm19Limit(branch_byte, target_byte)) {
                try self.next_selected.append(self.allocator, fixup.ordinal);
            }
            const word = switch (fixup.kind) {
                .b_cond => |cond| inst.encBCond(cond, disp),
                .cbz_w => |rt| inst.encCbzW(rt, disp),
                .cbnz_w => |rt| inst.encCbnzW(rt, disp),
                .ldr_q => unreachable,
            };
            std.mem.writeInt(u32, self.buf.items[fixup.byte_offset..][0..4], word, .little);
            return;
        }

        try self.next_selected.append(self.allocator, fixup.ordinal);
        const disp = inst.wordDisp(i26, branch_byte, target_byte) orelse {
            decline_note.set("imm26", .{
                .out_of_reach = .{
                    .distance = if (target_byte >= branch_byte) target_byte - branch_byte else branch_byte - target_byte,
                    .reach = inst.reachBytes(i26) + @as(u64, if (target_byte < branch_byte) 4 else 0),
                },
            });
            return Error.UnsupportedOp;
        };
        std.mem.writeInt(u32, self.buf.items[branch_byte..][0..4], inst.encB(disp), .little);
    }

    /// Patch a relaxable SIMD literal load `fixup` to `target_byte`.
    /// Short loads patch `imm19` (or flag `has_real_breach` on overflow);
    /// long loads patch `ADR X16, #pad` + `ADD X16, X16, #hi12, lsl #12` +
    /// `LDR Q<rt>, [X16, #lo12]` (<= 16 MiB reach, declining past that).
    pub fn patchLdrQ(self: *State, fixup: Fixup, target_byte: u32) Error!void {
        if (!fixup.is_long) {
            const disp = inst.wordDisp(i19, fixup.byte_offset, target_byte) orelse {
                self.has_real_breach = true;
                try self.next_selected.append(self.allocator, fixup.ordinal);
                return;
            };
            if (spanNearImm19Limit(fixup.byte_offset, target_byte)) {
                try self.next_selected.append(self.allocator, fixup.ordinal);
            }
            const orig = std.mem.readInt(u32, self.buf.items[fixup.byte_offset..][0..4], .little);
            const patched = inst_neon.patchLdrLiteralQImm19(orig, disp);
            std.mem.writeInt(u32, self.buf.items[fixup.byte_offset..][0..4], patched, .little);
            return;
        }

        try self.next_selected.append(self.allocator, fixup.ordinal);
        const pad: u32 = (target_byte -% fixup.byte_offset) & 0xF;
        const aligned_pc: u32 = fixup.byte_offset + pad;
        if (target_byte < aligned_pc or (target_byte - aligned_pc) > simd_wide_reach_bytes) {
            decline_note.set("imm24", .{
                .out_of_reach = .{
                    .distance = if (target_byte >= aligned_pc) target_byte - aligned_pc else aligned_pc - target_byte,
                    .reach = simd_wide_reach_bytes,
                },
            });
            return Error.UnsupportedOp;
        }
        const delta: u32 = target_byte - aligned_pc;
        std.debug.assert(delta % 16 == 0);
        const hi12: u12 = @intCast(delta >> 12);
        const lo12: u16 = @intCast(delta & 0xFF0);
        const rt = fixup.kind.ldr_q;
        std.mem.writeInt(u32, self.buf.items[fixup.byte_offset..][0..4], inst.encAdr(16, @intCast(pad)), .little);
        std.mem.writeInt(u32, self.buf.items[fixup.byte_offset + 4 ..][0..4], inst.encAddImm12Lsl12(16, 16, hi12), .little);
        std.mem.writeInt(u32, self.buf.items[fixup.byte_offset + 8 ..][0..4], inst_neon.encLdrQImm(rt, 16, lo12), .little);
    }
};

/// Build the `selected` ordinal list for the next compile pass from
/// `next_selected` (which already contains all widened, overflowing, and
/// daunting ordinals). After three retry passes (`pass == 2`), promote
/// every relaxable site to break cascading `imm19` overflows in one final pass.
pub fn selectNext(
    allocator: std.mem.Allocator,
    selected: *std.ArrayList(u32),
    next_selected: []const u32,
    pass: u8,
    total: u32,
) Error!void {
    selected.clearRetainingCapacity();
    if (pass == 2) {
        try selected.ensureTotalCapacity(allocator, total);
        for (0..total) |ordinal| {
            try selected.append(allocator, @intCast(ordinal));
        }
        return;
    }

    try selected.appendSlice(allocator, next_selected);
    std.mem.sort(u32, selected.items, {}, std.sort.asc(u32));
    var unique: usize = 0;
    for (selected.items) |ordinal| {
        if (unique == 0 or selected.items[unique - 1] != ordinal) {
            selected.items[unique] = ordinal;
            unique += 1;
        }
    }
    selected.items.len = unique;
}

const testing = std.testing;

test "branch_relax: selected conditional emits inverted test and a patched long B" {
    const allocator = testing.allocator;
    const kinds = [_]Kind{
        .{ .b_cond = .eq },
        .{ .cbz_w = 9 },
        .{ .cbnz_w = 9 },
    };
    for (kinds) |kind| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        var next_selected: std.ArrayList(u32) = .empty;
        defer next_selected.deinit(allocator);
        var state: State = .{
            .allocator = allocator,
            .buf = &buf,
            .selected = &.{0},
            .next_selected = &next_selected,
        };

        const fixup = try state.emit(kind);
        const expected_skip = switch (kind) {
            .b_cond => |cond| inst.encBCond(inst.invertCond(cond), 2),
            .cbz_w => |rt| inst.encCbnzW(rt, 2),
            .cbnz_w => |rt| inst.encCbzW(rt, 2),
            .ldr_q => unreachable,
        };
        try testing.expect(fixup.is_long);
        try testing.expectEqual(@as(u32, 1), state.long_count);
        try testing.expectEqual(expected_skip, std.mem.readInt(u32, buf.items[0..4], .little));
        try testing.expectEqual(inst.encB(0), std.mem.readInt(u32, buf.items[4..8], .little));

        try state.patch(fixup, 64);
        const long_disp = inst.wordDisp(i26, 4, 64) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(inst.encB(long_disp), std.mem.readInt(u32, buf.items[4..8], .little));
    }
}

test "branch_relax: daunting sites promote alongside real breach in one retry, and pass 2 promotes all" {
    const allocator = testing.allocator;
    var selected: std.ArrayList(u32) = .empty;
    defer selected.deinit(allocator);
    var next_selected: std.ArrayList(u32) = .empty;
    defer next_selected.deinit(allocator);

    const reach: u32 = @intCast(inst.reachBytes(i19));
    // Targets 0 & 1 are >= 90% (daunting); target 2 overflows imm19.
    const targets = [_]u32{ reach - 4, reach + 4, reach + 12 };

    for (0..2) |pass| {
        next_selected.clearRetainingCapacity();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        var state: State = .{
            .allocator = allocator,
            .buf = &buf,
            .selected = selected.items,
            .next_selected = &next_selected,
        };
        var fixups: [3]Fixup = undefined;
        for (&fixups) |*fixup| {
            fixup.* = try state.emit(.{ .cbnz_w = 9 });
        }

        const selected_bytes: u32 = @intCast(selected.items.len * 4);
        for (fixups, 0..) |fixup, ordinal| {
            try state.patch(fixup, targets[ordinal] + selected_bytes);
            try testing.expectEqual(
                std.mem.indexOfScalar(u32, selected.items, @intCast(ordinal)) != null,
                fixup.is_long,
            );
        }

        if (pass == 0) {
            try testing.expect(state.has_real_breach);
            try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, next_selected.items);
            try selectNext(allocator, &selected, next_selected.items, 0, 3);
        } else {
            try testing.expect(!state.has_real_breach);
            try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, selected.items);
        }
    }

    selected.clearRetainingCapacity();
    try selectNext(allocator, &selected, &.{0}, 2, 3);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, selected.items);
}

test "branch_relax: daunting >=90% sites join next_selected without triggering retry unless a real breach occurs" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var next_selected: std.ArrayList(u32) = .empty;
    defer next_selected.deinit(allocator);

    var state: State = .{
        .allocator = allocator,
        .buf = &buf,
        .selected = &.{},
        .next_selected = &next_selected,
    };
    const f_branch = try state.emit(.{ .cbnz_w = 9 });
    const f_ldr = try state.emit(.{ .ldr_q = 7 });

    const reach: u32 = @intCast(inst.reachBytes(i19));
    try state.patch(f_branch, f_branch.byte_offset + reach);
    try state.patchLdrQ(f_ldr, f_ldr.byte_offset + reach);

    try testing.expect(!state.has_real_breach);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, next_selected.items);
}

test "branch_relax: widened ldr_q patches ADR+ADD+LDR Q within 16 MiB and declines beyond 16 MiB" {
    const allocator = testing.allocator;
    decline_note.clear();
    defer decline_note.clear();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var next_selected: std.ArrayList(u32) = .empty;
    defer next_selected.deinit(allocator);

    // Non-16-aligned site (byte_offset = 4) targeting 16-aligned pool at 0x10_0020.
    try gpr.writeU32(allocator, &buf, 0);
    var state: State = .{
        .allocator = allocator,
        .buf = &buf,
        .selected = &.{0},
        .next_selected = &next_selected,
    };
    const fixup = try state.emit(.{ .ldr_q = 5 });
    try testing.expectEqual(@as(u32, 4), fixup.byte_offset);
    try testing.expect(fixup.is_long);

    const target: u32 = 0x10_0020;
    try state.patchLdrQ(fixup, target);
    // pad = (0x10_0020 - 4) & 0xF = 12; aligned_pc = 16; delta = 0x10_0010 (hi12=0x100, lo12=0x10).
    try testing.expectEqual(inst.encAdr(16, 12), std.mem.readInt(u32, buf.items[4..8], .little));
    try testing.expectEqual(inst.encAddImm12Lsl12(16, 16, 0x100), std.mem.readInt(u32, buf.items[8..12], .little));
    try testing.expectEqual(inst_neon.encLdrQImm(5, 16, 0x10), std.mem.readInt(u32, buf.items[12..16], .little));

    // Past 16 MiB declines with imm24 note.
    try testing.expectError(error.UnsupportedOp, state.patchLdrQ(fixup, 16 + @as(u32, @intCast(simd_wide_reach_bytes)) + 16));
    const note = decline_note.take() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("imm24", note.op);
}

test "branch_relax: long branch beyond imm26 is declined" {
    const allocator = testing.allocator;
    decline_note.clear();
    defer decline_note.clear();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var next_selected: std.ArrayList(u32) = .empty;
    defer next_selected.deinit(allocator);
    var state: State = .{
        .allocator = allocator,
        .buf = &buf,
        .selected = &.{0},
        .next_selected = &next_selected,
    };
    const fixup = try state.emit(.{ .cbnz_w = 9 });
    const target: u32 = @intCast(inst.reachBytes(i26) + 8);

    try testing.expectError(error.UnsupportedOp, state.patch(fixup, target));
    const note = decline_note.take() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("imm26", note.op);
    switch (note.reason) {
        .out_of_reach => |distance| {
            try testing.expectEqual(inst.reachBytes(i26) + 4, distance.distance);
            try testing.expectEqual(inst.reachBytes(i26), distance.reach);
        },
        else => return error.TestUnexpectedResult,
    }
}
