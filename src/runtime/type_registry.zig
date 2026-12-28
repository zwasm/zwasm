//! Keys of rec groups (ADR-0241 Decision 1).
//!
//! Wasm 3.0 §3.3 (`valid/matching.rst`, type equivalence) — two defined types
//! are equal when they sit at the same position of equal rec groups, a
//! reference inside the group compared by position and one outside it by the
//! equality of the types it names. A group's key writes each member's kind,
//! finality, supertype and composite type, with every type reference tagged
//! as a position in the group or as the id of an earlier type. Given ids that
//! are equal exactly for equal earlier types, two groups are equal exactly
//! when their keys are: comparing bytes stands in for the recursive compare.
//!
//! Zone 1 (`src/runtime/`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const sections = @import("../parse/sections.zig");
const zir = @import("../ir/zir.zig");

/// The end of the rec group that starts at `start` (a bare type is a group of
/// one, as `sections.Types.rec_span` records it).
pub fn groupEnd(types: *const sections.Types, start: u32) u32 {
    if (start < types.rec_span.len) {
        std.debug.assert(types.rec_span[start][0] == start);
        return types.rec_span[start][1];
    }
    return start + 1;
}

/// An `ids` entry not given yet. No type gets it: indices stay below it.
pub const no_id: u32 = std.math.maxInt(u32);

/// Append the key of the group `[start, end)` of `types` to `list`. A
/// reference to an earlier type writes `ids[idx]`, so `ids` must hold an id
/// for every earlier type the group names: one still `no_id` trips an assert.
///
/// A reference past the group to a later one, which validation and the
/// `.cwasm` load refuse (ADR-0241 Decision 5), writes its raw index under its
/// own tag: the key stays a function of the section, equal to no key of a
/// valid one.
pub fn appendGroupKey(
    list: *std.ArrayList(u8),
    alloc: Allocator,
    types: *const sections.Types,
    start: u32,
    end: u32,
    ids: []const u32,
) Allocator.Error!void {
    try walkGroup(types, start, end, KeyWriter{ .list = list, .alloc = alloc, .start = start, .end = end, .ids = ids });
}

/// How far the group `[start, end)` reaches into earlier groups: one more than
/// the greatest `depths[idx]` over the earlier types it names, 0 if it names
/// none. Equal groups name equal types, so groups whose earlier types have
/// equal depths when equal get equal depths themselves, and a group's key needs
/// ids only of groups shallower than it. A reference past the group is left out.
pub fn referenceDepth(types: *const sections.Types, start: u32, end: u32, depths: []const u32) u32 {
    var d: DepthOf = .{ .start = start, .depths = depths };
    walkGroup(types, start, end, &d) catch |err| switch (err) {};
    return d.depth;
}

/// Hand `v` each byte, int and type reference of the key of `[start, end)`, in
/// key order: the one definition of what a group's key holds.
fn walkGroup(types: *const sections.Types, start: u32, end: u32, v: anytype) VisitError(@TypeOf(v))!void {
    try v.int(end - start);
    for (start..end) |i| {
        try v.byte(@backingInt(types.kinds[i]));
        try v.byte(@intFromBool(types.finals[i]));
        const supers = types.supertypes[i];
        try v.int(@intCast(supers.len));
        for (supers) |s| try v.typeRef(s);
        switch (types.kinds[i]) {
            .func => {
                const f = types.items[i];
                try v.int(@intCast(f.params.len));
                for (f.params) |p| try walkValType(v, p);
                try v.int(@intCast(f.results.len));
                for (f.results) |r| try walkValType(v, r);
            },
            .structdef => {
                const fields = if (types.struct_defs[i]) |sd| sd.fields else &.{};
                try v.int(@intCast(fields.len));
                for (fields) |f| try walkField(v, f);
            },
            .arraydef => if (types.array_defs[i]) |ad| try walkField(v, ad.element) else try v.byte(tag_absent),
        }
    }
}

fn VisitError(comptime V: type) type {
    const T = switch (@typeInfo(V)) {
        .pointer => |ptr| ptr.child,
        else => V,
    };
    return T.Error;
}

fn walkValType(v: anytype, t: zir.ValType) VisitError(@TypeOf(v))!void {
    switch (t) {
        .i32, .i64, .f32, .f64, .v128 => try v.byte(t.specByte()),
        .ref => |r| {
            try v.byte(if (r.nullable) 0x63 else 0x64);
            switch (r.heap_type) {
                .abstract => |a| {
                    try v.byte(tag_abstract);
                    try v.byte(@backingInt(a));
                },
                .concrete => |idx| try v.typeRef(idx),
            }
        },
    }
}

fn walkField(v: anytype, f: sections.StructFieldType) VisitError(@TypeOf(v))!void {
    try v.byte(@intFromBool(f.mutable));
    switch (f.storage) {
        .packed_ => |p| try v.byte(@backingInt(p)),
        .val => |t| try walkValType(v, t),
    }
}

const tag_in_group = 0;
const tag_earlier = 1;
const tag_abstract = 2;
const tag_later = 3;
const tag_absent = 4;

const KeyWriter = struct {
    const Error = Allocator.Error;

    list: *std.ArrayList(u8),
    alloc: Allocator,
    start: u32,
    end: u32,
    ids: []const u32,

    fn byte(w: KeyWriter, b: u8) Allocator.Error!void {
        try w.list.append(w.alloc, b);
    }

    fn int(w: KeyWriter, v: u32) Allocator.Error!void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        try w.list.appendSlice(w.alloc, &buf);
    }

    fn typeRef(w: KeyWriter, idx: u32) Allocator.Error!void {
        if (idx >= w.start and idx < w.end) {
            try w.byte(tag_in_group);
            try w.int(idx - w.start);
        } else if (idx < w.start) {
            try w.byte(tag_earlier);
            std.debug.assert(w.ids[idx] != no_id);
            try w.int(w.ids[idx]);
        } else {
            try w.byte(tag_later);
            try w.int(idx);
        }
    }
};

const DepthOf = struct {
    const Error = error{};

    start: u32,
    depths: []const u32,
    depth: u32 = 0,

    fn byte(_: *DepthOf, _: u8) Error!void {
        // A depth reads only the references.
    }
    fn int(_: *DepthOf, _: u32) Error!void {
        // As `byte`.
    }
    fn typeRef(d: *DepthOf, idx: u32) Error!void {
        if (idx < d.start) d.depth = @max(d.depth, d.depths[idx] + 1);
    }
};

// ============================================================
// Tests
// ============================================================

const testing = std.testing;

fn keyOf(body: []const u8, start: u32, ids: []const u32) ![]u8 {
    var t = try sections.decodeTypes(testing.allocator, body);
    defer t.deinit();
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(testing.allocator);
    try appendGroupKey(&list, testing.allocator, &t, start, groupEnd(&t, start), ids);
    return list.toOwnedSlice(testing.allocator);
}

test "appendGroupKey: an earlier type is named by its id, a group member by its position" {
    // 0 = (struct); 1 = (struct (field (ref null 0))); 2 = (rec (struct (field (ref null 2))))
    const body = [_]u8{ 0x03, 0x5f, 0x00, 0x5f, 0x01, 0x63, 0x00, 0x00, 0x4e, 0x01, 0x5f, 0x01, 0x63, 0x02, 0x00 };
    const ids = [_]u32{ 0, 1 };
    const k1 = try keyOf(&body, 1, &ids);
    defer testing.allocator.free(k1);
    const k2 = try keyOf(&body, 2, &ids);
    defer testing.allocator.free(k2);
    // Type 1 names id 0; type 2 names position 0 of its own group: one int apart,
    // and the tag keeps them apart.
    try testing.expect(!std.mem.eql(u8, k1, k2));
    // The same reference with another id for type 0 gives another key.
    const k1b = try keyOf(&body, 1, &.{ 7, 1 });
    defer testing.allocator.free(k1b);
    try testing.expect(!std.mem.eql(u8, k1, k1b));
}

test "appendGroupKey: finality, nullability and mutability each change the key" {
    const base = [_]u8{ 0x01, 0x5f, 0x01, 0x63, 0x6e, 0x00 }; // (struct (field (ref null any)))
    const non_null = [_]u8{ 0x01, 0x5f, 0x01, 0x64, 0x6e, 0x00 };
    const mutable = [_]u8{ 0x01, 0x5f, 0x01, 0x63, 0x6e, 0x01 };
    const open = [_]u8{ 0x01, 0x50, 0x00, 0x5f, 0x01, 0x63, 0x6e, 0x00 };
    const kb = try keyOf(&base, 0, &.{});
    defer testing.allocator.free(kb);
    inline for (.{ &non_null, &mutable, &open }) |body| {
        const k = try keyOf(body, 0, &.{});
        defer testing.allocator.free(k);
        try testing.expect(!std.mem.eql(u8, kb, k));
    }
}
