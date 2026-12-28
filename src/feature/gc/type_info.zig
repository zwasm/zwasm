//! GC TypeInfo / StructInfo / ArrayInfo runtime layout per
//! ADR-0116 §3a (Revision 2026-05-27; cycle 19) and the parser
//! side-tables landed at ADR-0121 D2 (cycle 14).
//!
//! Materialisation happens at Instance construction time
//! (`runtime/instance/instantiate.zig`; wiring lands cycle 21+):
//! walk `sections.Types.kinds` / `Types.struct_defs` /
//! `Types.array_defs` → allocate parallel TypeInfo array per
//! Instance arena. The pointer-stable info ptr lives in each
//! heap ObjectHeader's `info` slot so the GC walker can decode
//! object kind + field layout.
//!
//! Field-slot layout: scalar/ref fields get an 8-byte slot; v128
//! fields get a 16-byte slot (D-460, ADR-0192). Offsets are a
//! running sum of per-field sizes. Per-field alignment
//! optimisation (packing i8/i16 tighter) defers to Phase 11.
//!
//! Zone 1 (`src/feature/gc/`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const sections = @import("../../parse/sections.zig");
const type_registry = @import("../../runtime/type_registry.zig");

pub const Error = error{
    /// v128 field declared in a struct/array typedef. Deferred per
    /// ADR-0116 §3a — Phase 11 revisits per-field alignment math.
    UnsupportedFieldSize,
    OutOfMemory,
};

/// Uniform field-slot size for this cut (ADR-0116 §3a). All
/// payload slots are 8 bytes regardless of declared field type.
/// Preserves the 2-byte alignment invariant (§5) trivially and
/// keeps offset compute O(1) without per-field alignment math.
pub const slot_size: u8 = 8;

/// A v128 field occupies a full 16-byte slot (Wasm 3.0 GC×SIMD). Offsets
/// stay a running sum of per-field sizes, so a v128 field shifts later
/// fields by 16 instead of 8 (D-460).
pub const v128_slot_size: u8 = 16;

pub const TypeKind = enum(u8) {
    func,
    struct_,
    array,
};

/// One field of a struct or one element-type triple of an array.
/// Extern-stable so the layout survives Zig version bumps.
pub const FieldInfo = extern struct {
    /// Byte offset of this field within the struct payload (or
    /// 0 for the sole array element-type slot). Multiples of
    /// `slot_size` in this cut.
    offset: u32,
    /// Byte size of the slot (always `slot_size` this cut).
    size: u8,
    /// ValType byte (Wasm 3.0 §5.3.5 encoding). Stored as u8 so
    /// the layout stays extern-stable.
    valtype_byte: u8,
    /// Mutable bit from the spec field-type triple. Read by
    /// struct.set / array.set / array.fill paths.
    mutable: bool,
    /// Reserved for future per-field alignment / kind flags.
    _reserved: u8 = 0,
};

/// Per-type RTT entry (ADR-0116 §3). Cycle-20 cut: depth-0
/// chains only; supertype_chain stays all-zero (sub-typing
/// support lands when recursive-types section parsing
/// materialises).
pub const TypeInfo = extern struct {
    /// Display: typeidx of each ancestor up to depth 7.
    /// `[0]..[depth-1]` are valid; `[depth..7]` are zero.
    supertype_chain: [8]u32,
    /// 0 = top (any / extern / func); chain[depth-1] = self.
    depth: u8,
    kind: TypeKind,
    /// Pad to align field_count to 4 bytes.
    _pad: [2]u8 = .{ 0, 0 },
    /// Number of entries in `fields` (for struct) or 1 (for array).
    field_count: u32,
};

pub const StructInfo = extern struct {
    type_info: *const TypeInfo,
    fields: [*]const FieldInfo,
    /// Total payload size after the GC ObjectHeader. Equal to
    /// `field_count * slot_size` this cut.
    payload_size: u32,
};

pub const ArrayInfo = extern struct {
    type_info: *const TypeInfo,
    /// Single element-type triple. The per-element byte size is
    /// `element.size` (always `slot_size` this cut).
    element: FieldInfo,
};

pub const ObjectKind = enum(u8) {
    struct_,
    array,
};

/// Heap object header. 8 bytes total; preserves the §5 low-bit-0
/// invariant for GcRef storage (header alignment is 8; payload
/// starts at offset 8 which is aligned).
pub const ObjectHeader = extern struct {
    kind: ObjectKind,
    _pad: [3]u8 = .{ 0, 0, 0 },
    /// 32-bit offset into the per-Instance TypeInfo array (NOT a
    /// raw pointer — the resolver in collector_mark_sweep maps
    /// this to `*const TypeInfo`). High bit reserved for mark
    /// phase per ADR-0115 §10.
    info: u32,
};

/// Array variant: 12 bytes (8 header + 4 length).
pub const ArrayHeader = extern struct {
    header: ObjectHeader,
    /// Element count; set at array.new* allocation; read by
    /// array.len + array.get/set/fill for bounds check.
    length: u32,
};

/// Materialised per-Instance GC type metadata. `entries` is
/// indexed by typeidx (mirrors `sections.Types.items.len`).
/// Non-struct/non-array entries have `kind = .func` placeholder
/// + null struct_info / array_info pointers.
///
/// Lifetime is caller-owned — `materialiseGcTypes` takes an
/// `Allocator` and allocates the three slices from it. The
/// Instance's arena allocator is the typical caller; on
/// `Instance.arena.deinit()` everything is released uniformly.
/// No internal arena (the test-only `decodeAndMaterialise`
/// helper provides one for unit-test cleanup convenience).
pub const GcTypeInfos = struct {
    entries: []TypeInfo,
    struct_infos: []?StructInfo,
    array_infos: []?ArrayInfo,
    /// Canonical id per type: the smallest index iso-recursively equal to it
    /// (Wasm 3.0 §3.3, ADR-0126), as `fillCanonicalIds` computes it. Two types
    /// share an id exactly when they are equal. Consulted by
    /// `concreteReachesGti` so `ref.test` on an equal type matches.
    canonical_ids: []const u64,
};

/// Extend a packed (i8/i16) field's stored low bytes to i32 — sign-
/// extend when `signed` (get_s) else zero-extend (get_u). `valtype_byte`
/// is the FieldInfo wire byte (0x78 i8 / 0x77 i16). Returns null for a
/// non-packed byte (the validator rejects get_s/get_u there; callers
/// trap defensively). ADR-0125 B-exec; shared by struct_ops + array_ops.
pub fn extendPackedToI32(stored: i32, valtype_byte: u8, signed: bool) ?i32 {
    const u: u32 = @bitCast(stored);
    return switch (valtype_byte) {
        0x78 => if (signed) @as(i32, @as(i8, @bitCast(@as(u8, @truncate(u))))) else @as(i32, @as(u8, @truncate(u))),
        0x77 => if (signed) @as(i32, @as(i16, @bitCast(@as(u16, @truncate(u))))) else @as(i32, @as(u16, @truncate(u))),
        else => null,
    };
}

/// Compute the heap slot size of a field given its storage type.
/// Slots are 8 bytes uniform (ADR-0116 §3a) — packed i8/i16 occupy a
/// full slot too; their narrow width is the get_s/get_u extension
/// boundary (`StorageType.storageWidth`), not the slot size.
fn fieldSlotSize(storage: sections.StorageType) Error!u8 {
    return switch (storage) {
        .packed_ => slot_size,
        .val => |v| switch (v) {
            // v128 needs the full 16-byte SIMD slot (Wasm 3.0 GC×SIMD: an
            // aggregate field's storagetype may be any valtype). The running
            // offset sum in materialiseGcTypes already tolerates mixed slot
            // sizes; struct/array get/set copy `FieldInfo.size` bytes (D-460).
            .v128 => v128_slot_size,
            .i32, .i64, .f32, .f64, .ref => slot_size,
        },
    };
}

/// Walk parser-side Types and build the per-Instance GC type
/// metadata. Caller-owned allocator; on partial failure mid-walk
/// the per-typeidx allocations are NOT individually freed
/// (caller arena-drops on its own deinit path — Instance arena
/// is the canonical case).
pub fn materialiseGcTypes(alloc: Allocator, types: sections.Types) Error!GcTypeInfos {
    const n = types.items.len;
    const entries = try alloc.alloc(TypeInfo, n);
    const struct_infos = try alloc.alloc(?StructInfo, n);
    const array_infos = try alloc.alloc(?ArrayInfo, n);
    for (struct_infos) |*s| s.* = null;
    for (array_infos) |*a| a.* = null;

    for (entries, 0..) |*entry, i| {
        const kind = types.kinds[i];
        entry.* = .{
            .supertype_chain = @splat(0),
            .depth = 0,
            .kind = switch (kind) {
                .func => .func,
                .structdef => .struct_,
                .arraydef => .array,
            },
            .field_count = 0,
        };
        // RTT (ADR-0116 §3) — build the ancestor-inclusive supertype chain
        // [self, parent, …] from the parsed declared supertypes so
        // ref.test/cast concrete-$idx matching can membership-test it.
        // Single-supertype chains dominate; bound to the 8-entry array.
        {
            var d: u8 = 0;
            var cur: u32 = @intCast(i);
            while (d < entry.supertype_chain.len) {
                entry.supertype_chain[d] = cur;
                d += 1;
                const supers = if (cur < types.supertypes.len) types.supertypes[cur] else &.{};
                if (supers.len == 0) break;
                const parent = supers[0];
                if (parent == cur or parent >= n) break; // cycle / OOB guard
                cur = parent;
            }
            entry.depth = d;
        }
        switch (kind) {
            .func => {},
            .structdef => {
                const sd = types.struct_defs[i].?;
                const fields = try alloc.alloc(FieldInfo, sd.fields.len);
                var offset: u32 = 0;
                for (sd.fields, 0..) |spec_field, fi| {
                    const sz = try fieldSlotSize(spec_field.storage);
                    fields[fi] = .{
                        .offset = offset,
                        .size = sz,
                        .valtype_byte = spec_field.storage.specByte(),
                        .mutable = spec_field.mutable,
                    };
                    offset += sz;
                }
                entry.field_count = @intCast(sd.fields.len);
                struct_infos[i] = .{
                    .type_info = entry,
                    .fields = fields.ptr,
                    .payload_size = offset,
                };
            },
            .arraydef => {
                const ad = types.array_defs[i].?;
                const sz = try fieldSlotSize(ad.element.storage);
                entry.field_count = 1;
                array_infos[i] = .{
                    .type_info = entry,
                    .element = .{
                        .offset = 0,
                        .size = sz,
                        .valtype_byte = ad.element.storage.specByte(),
                        .mutable = ad.element.mutable,
                    },
                };
            },
        }
    }

    const canonical_ids = try alloc.alloc(u64, n);
    try fillCanonicalIds(alloc, &types, canonical_ids);

    return .{
        .entries = entries,
        .struct_infos = struct_infos,
        .array_infos = array_infos,
        .canonical_ids = canonical_ids,
    };
}

/// Wasm 3.0 §3.3 (type equivalence) — `ids[i]` = the smallest index iso-recursively
/// equal to `i` (ADR-0126), so two types share an id exactly when they are
/// interchangeable, across rec-group boundaries, and rec-group-distinct look-alikes
/// stay apart. A group's key names each earlier type by its id
/// (`type_registry.appendGroupKey`), so equal keys mean equal groups. Groups are
/// taken in order of `type_registry.referenceDepth`, which equal groups share and
/// which puts every type a key names in a shallower group; the groups of one depth
/// are sorted by key, and the first group of each run of equal keys gives its
/// indices to the rest. No hashing, so no input degrades it: O(K log n) for keys
/// of K bytes over n groups.
fn fillCanonicalIds(alloc: Allocator, types: *const sections.Types, ids: []u64) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const n: u32 = @intCast(ids.len);
    const ids32 = try a.alloc(u32, n);
    @memset(ids32, type_registry.no_id);
    const depths = try a.alloc(u32, n);

    const Group = struct { start: u32, end: u32, depth: u32, key_off: usize = 0, key_len: usize = 0 };
    var groups: std.ArrayList(Group) = .empty;
    var max_depth: u32 = 0;
    var start: u32 = 0;
    while (start < n) {
        const end = @min(type_registry.groupEnd(types, start), n);
        const d = type_registry.referenceDepth(types, start, end, depths[0..start]);
        @memset(depths[start..end], d);
        try groups.append(a, .{ .start = start, .end = end, .depth = d });
        max_depth = @max(max_depth, d);
        start = end;
    }

    // The groups bucketed by depth, each bucket in index order.
    const bounds = try a.alloc(u32, max_depth + 2);
    @memset(bounds, 0);
    for (groups.items) |g| bounds[g.depth + 1] += 1;
    for (1..bounds.len) |i| bounds[i] += bounds[i - 1];
    const order = try a.alloc(u32, groups.items.len);
    const next = try a.dupe(u32, bounds[0 .. max_depth + 1]);
    for (groups.items, 0..) |g, gi| {
        order[next[g.depth]] = @intCast(gi);
        next[g.depth] += 1;
    }

    var keys: std.ArrayList(u8) = .empty;
    const ByKey = struct {
        groups: []const Group,
        keys: []const u8,
        fn key(c: @This(), gi: u32) []const u8 {
            const g = c.groups[gi];
            return c.keys[g.key_off..][0..g.key_len];
        }
        fn lessThan(c: @This(), x: u32, y: u32) bool {
            return switch (std.mem.order(u8, c.key(x), c.key(y))) {
                .lt => true,
                .gt => false,
                .eq => c.groups[x].start < c.groups[y].start,
            };
        }
    };
    for (0..max_depth + 1) |d| {
        const bucket = order[bounds[d]..bounds[d + 1]];
        keys.clearRetainingCapacity();
        for (bucket) |gi| {
            const g = &groups.items[gi];
            g.key_off = keys.items.len;
            try type_registry.appendGroupKey(&keys, a, types, g.start, g.end, ids32[0..g.start]);
            g.key_len = keys.items.len - g.key_off;
        }
        const ctx: ByKey = .{ .groups = groups.items, .keys = keys.items };
        std.sort.pdq(u32, bucket, ctx, ByKey.lessThan);
        var first: u32 = 0;
        for (bucket, 0..) |gi, k| {
            const g = groups.items[gi];
            if (k == 0 or !std.mem.eql(u8, ctx.key(bucket[k - 1]), ctx.key(gi))) first = g.start;
            for (g.start..g.end) |i| ids32[i] = first + @as(u32, @intCast(i - g.start));
        }
    }
    for (ids, ids32) |*dst, src| dst.* = src;
}

// ============================================================
// Tests
// ============================================================

const testing = std.testing;

/// Test helper: decode types + materialise into a local arena;
/// arena returned for caller-side deinit. The pre-cycle-21
/// `GcTypeInfos.deinit` was inlined into the struct; this
/// helper restores the test-time convenience.
fn decodeAndMaterialise(body: []const u8) !struct {
    arena: std.heap.ArenaAllocator,
    gti: GcTypeInfos,
} {
    var t = try sections.decodeTypes(testing.allocator, body);
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const gti = try materialiseGcTypes(arena.allocator(), t);
    return .{ .arena = arena, .gti = gti };
}

test "extendPackedToI32: i8/i16 sign- vs zero-extend; truncation; non-packed → null (ADR-0125 B-exec)" {
    // i8 (0x78): low byte of 0x1FF is 0xFF → -1 signed, 255 unsigned.
    try testing.expectEqual(@as(?i32, -1), extendPackedToI32(0x1FF, 0x78, true));
    try testing.expectEqual(@as(?i32, 255), extendPackedToI32(0x1FF, 0x78, false));
    // i8 positive: 0x7F stays 127 either way.
    try testing.expectEqual(@as(?i32, 127), extendPackedToI32(0x7F, 0x78, true));
    // i16 (0x77): low 16 of 0x1FFFF is 0xFFFF → -1 signed, 65535 unsigned.
    try testing.expectEqual(@as(?i32, -1), extendPackedToI32(0x1FFFF, 0x77, true));
    try testing.expectEqual(@as(?i32, 65535), extendPackedToI32(0x1FFFF, 0x77, false));
    // Non-packed wire byte (i32 = 0x7F) → null (validator rejects get_s/_u there).
    try testing.expectEqual(@as(?i32, null), extendPackedToI32(42, 0x7F, true));
}

test "materialiseGcTypes: supertype_chain built self-inclusive from declared supers (10.G cycle 151, RTT)" {
    // type0 = struct{} (bare); type1 = sub $0 struct{i32}.
    //   0x02            — 2 types
    //   0x5F 0x00       — type0: structtype, 0 fields (bare → final, no super)
    //   0x50 0x01 0x00  — type1: sub (NoFinal), 1 supertype = $0
    //   0x5F 0x01 0x7F 0x00 — structtype, 1 field i32 const
    const body = [_]u8{ 0x02, 0x5F, 0x00, 0x50, 0x01, 0x00, 0x5F, 0x01, 0x7F, 0x00 };
    var r = try decodeAndMaterialise(&body);
    defer r.arena.deinit();
    // chain(0) = [0] (self only); chain(1) = [1, 0] (self, parent).
    try testing.expectEqual(@as(u8, 1), r.gti.entries[0].depth);
    try testing.expectEqual(@as(u32, 0), r.gti.entries[0].supertype_chain[0]);
    try testing.expectEqual(@as(u8, 2), r.gti.entries[1].depth);
    try testing.expectEqual(@as(u32, 1), r.gti.entries[1].supertype_chain[0]);
    try testing.expectEqual(@as(u32, 0), r.gti.entries[1].supertype_chain[1]);
}

test "materialiseGcTypes: single i32 struct → 1 field offset=0 size=8" {
    // structtype: count=1, 0x5F, field_count=1, valtype=i32(0x7F), mut=0x00.
    const body = [_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x00 };
    var result = try decodeAndMaterialise(&body);
    defer result.arena.deinit();
    const gti = result.gti;

    try testing.expectEqual(@as(usize, 1), gti.entries.len);
    try testing.expectEqual(TypeKind.struct_, gti.entries[0].kind);
    try testing.expectEqual(@as(u32, 1), gti.entries[0].field_count);
    try testing.expect(gti.struct_infos[0] != null);
    const si = gti.struct_infos[0].?;
    try testing.expectEqual(@as(u32, 8), si.payload_size);
    try testing.expectEqual(@as(u32, 0), si.fields[0].offset);
    try testing.expectEqual(slot_size, si.fields[0].size);
    try testing.expectEqual(@as(u8, 0x7F), si.fields[0].valtype_byte);
    try testing.expectEqual(false, si.fields[0].mutable);
}

test "materialiseGcTypes: multi-field struct → offsets 0, 8, 16; payload_size 24" {
    // struct { i32 const, i64 var, f32 const }
    const body = [_]u8{
        0x01, 0x5F,
        0x03, 0x7F,
        0x00, 0x7E,
        0x01, 0x7D,
        0x00,
    };
    var result = try decodeAndMaterialise(&body);
    defer result.arena.deinit();
    const gti = result.gti;

    const si = gti.struct_infos[0].?;
    try testing.expectEqual(@as(u32, 24), si.payload_size);
    try testing.expectEqual(@as(u32, 0), si.fields[0].offset);
    try testing.expectEqual(@as(u32, 8), si.fields[1].offset);
    try testing.expectEqual(@as(u32, 16), si.fields[2].offset);
    try testing.expectEqual(true, si.fields[1].mutable);
    try testing.expectEqual(false, si.fields[2].mutable);
}

test "materialiseGcTypes: array of i32 → element.size=8 offset=0" {
    // arraytype: count=1, 0x5E, valtype=i32, mut=0x01.
    const body = [_]u8{ 0x01, 0x5E, 0x7F, 0x01 };
    var result = try decodeAndMaterialise(&body);
    defer result.arena.deinit();
    const gti = result.gti;

    try testing.expectEqual(TypeKind.array, gti.entries[0].kind);
    try testing.expect(gti.array_infos[0] != null);
    const ai = gti.array_infos[0].?;
    try testing.expectEqual(@as(u32, 0), ai.element.offset);
    try testing.expectEqual(slot_size, ai.element.size);
    try testing.expectEqual(@as(u8, 0x7F), ai.element.valtype_byte);
    try testing.expectEqual(true, ai.element.mutable);
}

test "materialiseGcTypes: mixed func+struct+array preserves kinds" {
    const body = [_]u8{
        0x03,
        0x60, 0x00, 0x00, // () -> ()
        0x5F, 0x01, 0x7F, 0x01, // struct { i32 var }
        0x5E, 0x7E, 0x00, // array of i64 const
    };
    var result = try decodeAndMaterialise(&body);
    defer result.arena.deinit();
    const gti = result.gti;

    try testing.expectEqual(TypeKind.func, gti.entries[0].kind);
    try testing.expectEqual(TypeKind.struct_, gti.entries[1].kind);
    try testing.expectEqual(TypeKind.array, gti.entries[2].kind);
    try testing.expect(gti.struct_infos[1] != null);
    try testing.expect(gti.array_infos[2] != null);
    try testing.expect(gti.struct_infos[0] == null);
    try testing.expect(gti.array_infos[1] == null);
}

test "materialiseGcTypes: v128 field gets a 16-byte slot; following field shifts to offset 16 (D-460)" {
    // struct { (v128 const), (i32 const) } — the v128 occupies slot bytes
    // [0,16); the i32 follows at offset 16 (NOT 8). payload_size = 24.
    const body = [_]u8{ 0x01, 0x5F, 0x02, 0x7B, 0x00, 0x7F, 0x00 };
    var r = try decodeAndMaterialise(&body);
    defer r.arena.deinit();
    const si = r.gti.struct_infos[0].?;
    try testing.expectEqual(@as(u32, 0), si.fields[0].offset);
    try testing.expectEqual(@as(u8, 16), si.fields[0].size);
    try testing.expectEqual(@as(u32, 16), si.fields[1].offset);
    try testing.expectEqual(@as(u8, 8), si.fields[1].size);
    try testing.expectEqual(@as(u32, 24), si.payload_size);
}

test "ObjectHeader layout: 8 bytes; ArrayHeader: 12 bytes" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(ObjectHeader));
    try testing.expectEqual(@as(usize, 12), @sizeOf(ArrayHeader));
}

test "FieldInfo + TypeInfo extern alignment stays stable" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(FieldInfo));
    // TypeInfo: 8*4 supertype + 1 depth + 1 kind + 2 pad + 4 field_count = 40
    try testing.expectEqual(@as(usize, 40), @sizeOf(TypeInfo));
}

/// `canonical_ids` as the pairwise compare defines it: for each type, the
/// first earlier type `sections.canonicalEqual` calls equal. Exact for the
/// small sections the tests below generate (references nest far less than
/// its depth guard).
fn pairwiseCanonicalIds(types: *const sections.Types, out: []u64) void {
    for (out, 0..) |*o, i| {
        var rep: u32 = @intCast(i);
        for (0..i) |j| if (sections.canonicalEqual(types, @intCast(j), @intCast(i))) {
            rep = @intCast(j);
            break;
        };
        o.* = rep;
    }
}

fn appendLeb(buf: *std.ArrayList(u8), v: u32) !void {
    var x = v;
    while (true) {
        const b: u8 = @intCast(x & 0x7f);
        x >>= 7;
        if (x == 0) return buf.append(testing.allocator, b);
        try buf.append(testing.allocator, b | 0x80);
    }
}

/// A concrete reference as a heap type: s33, so an index of 64 or more needs
/// two bytes even below 128.
fn appendRef(buf: *std.ArrayList(u8), nullable: bool, idx: u32) !void {
    try buf.append(testing.allocator, if (nullable) 0x63 else 0x64);
    var x: u32 = idx;
    while (true) {
        const b: u8 = @intCast(x & 0x7f);
        x >>= 7;
        if (x == 0 and b & 0x40 == 0) return buf.append(testing.allocator, b);
        try buf.append(testing.allocator, b | 0x80);
    }
}

/// The ids instantiation gives `body`'s types (`materialiseGcTypes`).
fn canonicalIdsOf(body: []const u8, out: []u64) !void {
    var r = try decodeAndMaterialise(body);
    defer r.arena.deinit();
    try testing.expectEqual(out.len, r.gti.canonical_ids.len);
    @memcpy(out, r.gti.canonical_ids);
}

test "canonical ids: two equal chains get the same ids however deep their references nest" {
    // Twice: c0 = (struct), c_k = (struct (field (ref null c_{k-1}))), 70 levels.
    const levels = 70;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try appendLeb(&body, 2 * levels);
    for (0..2) |chain| for (0..levels) |k| {
        if (k == 0) {
            try body.appendSlice(testing.allocator, &.{ 0x5f, 0x00 });
        } else {
            try body.appendSlice(testing.allocator, &.{ 0x5f, 0x01 });
            try appendRef(&body, true, @intCast(chain * levels + k - 1));
            try body.append(testing.allocator, 0x00);
        }
    };
    var ids: [2 * levels]u64 = undefined;
    try canonicalIdsOf(body.items, &ids);
    for (0..levels) |k| {
        try testing.expectEqual(@as(u64, k), ids[k]);
        try testing.expectEqual(@as(u64, k), ids[levels + k]);
    }
}

test "canonical ids: a chain whose every type names its predecessor twice" {
    // Twice: c0 = (struct), c_k = (struct (field (ref null c_{k-1})) (field (ref null c_{k-1}))).
    const levels = 40;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try appendLeb(&body, 2 * levels);
    for (0..2) |chain| for (0..levels) |k| {
        if (k == 0) {
            try body.appendSlice(testing.allocator, &.{ 0x5f, 0x00 });
        } else {
            try body.appendSlice(testing.allocator, &.{ 0x5f, 0x02 });
            for (0..2) |_| {
                try appendRef(&body, true, @intCast(chain * levels + k - 1));
                try body.append(testing.allocator, 0x00);
            }
        }
    };
    var ids: [2 * levels]u64 = undefined;
    try canonicalIdsOf(body.items, &ids);
    for (0..levels) |k| try testing.expectEqual(@as(u64, k), ids[levels + k]);
}

/// Append one rec group of 1–3 members to `out`, drawn from `seed`. A member
/// is a func, struct or array whose references name its own group or an earlier
/// type, with an earlier supertype of its kind sometimes. Drawn at `orig_start`
/// and placed at `cur_start`: a reference inside the group follows it, one to an
/// earlier type stays, so the same seed at another place gives an equal group.
fn genGroup(seed: u64, orig_start: u32, cur_start: u32, kinds: []u8, out: *std.ArrayList(u8)) !u32 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const size: u32 = 1 + r.uintLessThan(u32, 3);
    const Pick = struct {
        orig_start: u32,
        cur_start: u32,
        fn place(p: @This(), idx: u32) u32 {
            return if (idx < p.orig_start) idx else p.cur_start + (idx - p.orig_start);
        }
        fn val(p: @This(), rr: std.Random, list: *std.ArrayList(u8), orig_end: u32, allow_packed: bool) !void {
            switch (rr.uintLessThan(u8, 4)) {
                0 => try list.append(testing.allocator, if (allow_packed and rr.boolean()) 0x78 else 0x7f),
                1 => try list.appendSlice(testing.allocator, &.{ 0x63, 0x6e }),
                else => {
                    const nullable = rr.boolean();
                    try appendRef(list, nullable, p.place(rr.uintLessThan(u32, orig_end)));
                },
            }
        }
    };
    const pick: Pick = .{ .orig_start = orig_start, .cur_start = cur_start };
    const orig_end = orig_start + size;
    if (size > 1 or r.boolean()) try out.appendSlice(testing.allocator, &.{ 0x4e, @intCast(size) });
    for (0..size) |m| {
        const orig_i = orig_start + @as(u32, @intCast(m));
        const kind = r.uintLessThan(u8, 3);
        kinds[orig_i] = kind;
        kinds[cur_start + m] = kind;
        var super: ?u32 = null;
        if (orig_i > 0 and r.uintLessThan(u8, 3) == 0) {
            const sup = r.uintLessThan(u32, orig_i);
            if (kinds[sup] == kind) super = pick.place(sup);
        }
        const final = super == null and r.boolean();
        if (super != null or !final) {
            try out.append(testing.allocator, if (final) 0x4f else 0x50);
            if (super) |sup| {
                try out.append(testing.allocator, 0x01);
                try appendLeb(out, sup);
            } else try out.append(testing.allocator, 0x00);
        }
        switch (kind) {
            0 => {
                const np = r.uintLessThan(u8, 3);
                const nr = r.uintLessThan(u8, 2);
                try out.appendSlice(testing.allocator, &.{ 0x60, np });
                for (0..np) |_| try pick.val(r, out, orig_end, false);
                try out.append(testing.allocator, nr);
                for (0..nr) |_| try pick.val(r, out, orig_end, false);
            },
            1 => {
                const nf = r.uintLessThan(u8, 3);
                try out.appendSlice(testing.allocator, &.{ 0x5f, nf });
                for (0..nf) |_| {
                    try pick.val(r, out, orig_end, true);
                    try out.append(testing.allocator, @intFromBool(r.boolean()));
                }
            },
            else => {
                try out.append(testing.allocator, 0x5e);
                try pick.val(r, out, orig_end, true);
                try out.append(testing.allocator, @intFromBool(r.boolean()));
            },
        }
    }
    return size;
}

test "canonical ids: the one-pass ids equal the pairwise compare's over generated sections" {
    // Half the groups repeat an earlier one at a new place, so equal types are
    // common; the other half are fresh.
    var equal_types: usize = 0;
    var seed: u64 = 0;
    while (seed < 2000) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var groups: std.ArrayList(u8) = .empty;
        defer groups.deinit(testing.allocator);
        var kinds: [64]u8 = undefined;
        var seeds: [16]struct { seed: u64, start: u32 } = undefined;
        var n_fresh: usize = 0;
        var n: u32 = 0;
        const n_groups = 2 + r.uintLessThan(u32, 10);
        for (0..n_groups) |_| {
            if (n_fresh > 0 and r.boolean()) {
                const g = seeds[r.uintLessThan(usize, n_fresh)];
                n += try genGroup(g.seed, g.start, n, &kinds, &groups);
            } else {
                const g_seed = r.int(u64);
                seeds[n_fresh] = .{ .seed = g_seed, .start = n };
                n_fresh += 1;
                n += try genGroup(g_seed, n, n, &kinds, &groups);
            }
        }
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        try appendLeb(&body, n_groups);
        try body.appendSlice(testing.allocator, groups.items);
        var t = try sections.decodeTypes(testing.allocator, body.items);
        defer t.deinit();
        const got = try testing.allocator.alloc(u64, t.kinds.len);
        defer testing.allocator.free(got);
        const want = try testing.allocator.alloc(u64, t.kinds.len);
        defer testing.allocator.free(want);
        try canonicalIdsOf(body.items, got);
        pairwiseCanonicalIds(&t, want);
        if (!std.mem.eql(u64, got, want)) {
            std.debug.print("seed {d}: one-pass {any}\npairwise {any}\n", .{ seed, got, want });
            return error.TestUnexpectedResult;
        }
        for (want, 0..) |w, i| {
            if (w != i) equal_types += 1;
        }
    }
    // The generator must produce equal types often enough to test them.
    try testing.expect(equal_types > 2000);
}
