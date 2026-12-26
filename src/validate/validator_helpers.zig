//! Pure file-scope validation helpers extracted from `validator.zig` to keep
//! that file under its size cap (the marker's planned extraction; D-475 table64
//! threading was the cap pressure). These take `zir.*` / `sections.*` / `ValType`
//! and touch NO Validator instance state — a separable sub-language of
//! const-expr typing (§3.4.3), global-init / func-import subtyping (§4.5.10),
//! and type-section subtype validation (ADR-0124). `validator.zig` calls them
//! via `helpers.<fn>` and re-exports each so external callers keep using
//! `validator.<fn>` unchanged.
//!
//! SIBLING-PUB: the `pub` symbols here are consumed only by the sibling
//! `validator.zig` (which re-exports them) + its callers; the pub-ness is an
//! extraction artifact, not a wide public API surface.
const std = @import("std");
const leb128 = @import("../support/leb128.zig");
const zir = @import("../ir/zir.zig");
const sections = @import("../parse/sections.zig");
const gc_subtype = @import("gc_subtype.zig");
const init_expr = @import("../parse/init_expr.zig");
const ValType = zir.ValType;

pub const GlobalEntry = struct {
    valtype: ValType,
    mutable: bool,
};

/// ADR-0124 — does typedef `sub` structurally conform to its declared
/// supertype `sup`? (Same comptype kind; struct width+depth, array
/// element, func param-contravariant/result-covariant.) Used at
/// type-section validation to reject non-conformant `sub`/`sub final`
/// declarations.
pub fn typeDefIsSubtype(sub: u32, sup: u32, types: *const sections.Types) bool {
    if (sub == sup) return true;
    if (sub >= types.kinds.len or sup >= types.kinds.len) return false;
    if (types.kinds[sub] != types.kinds[sup]) return false;
    return switch (types.kinds[sub]) {
        .func => blk: {
            const a = types.items[sub];
            const b = types.items[sup];
            if (a.params.len != b.params.len or a.results.len != b.results.len) break :blk false;
            // params contravariant, results covariant.
            for (a.params, b.params) |ap, bp| if (!gc_subtype.gcValTypeSubtype(bp, ap, types)) break :blk false;
            for (a.results, b.results) |ar, br| if (!gc_subtype.gcValTypeSubtype(ar, br, types)) break :blk false;
            break :blk true;
        },
        .structdef => blk: {
            const a = (types.struct_defs[sub] orelse break :blk false).fields;
            const b = (types.struct_defs[sup] orelse break :blk false).fields;
            if (a.len < b.len) break :blk false; // width
            for (b, 0..) |bf, i| if (!gc_subtype.gcFieldSubtype(a[i], bf, types)) break :blk false; // depth
            break :blk true;
        },
        .arraydef => blk: {
            const a = (types.array_defs[sub] orelse break :blk false).element;
            const b = (types.array_defs[sup] orelse break :blk false).element;
            break :blk gc_subtype.gcFieldSubtype(a, b, types);
        },
    };
}

/// Wasm spec §3.4.3 — infer the result valtype of a *single-instruction*
/// const-expr (global init / offset). Returns null for multi-instruction or
/// unrecognized shapes → caller treats "undeterminable" as "don't reject"
/// (conservative). `ref.func i` → concrete `(ref func_type_indices[i])`
/// (GC-aware); `global.get j` → referenced global's type.
pub fn constExprResultType(
    expr: []const u8,
    global_entries: []const GlobalEntry,
    func_type_indices: []const u32,
) ?ValType {
    if (expr.len < 2) return null;
    var pos: usize = 1;
    const produced: ValType = switch (expr[0]) {
        0x41 => blk: { // i32.const
            _ = leb128.readSleb128(i32, expr, &pos) catch return null;
            break :blk .i32;
        },
        0x42 => blk: { // i64.const
            _ = leb128.readSleb128(i64, expr, &pos) catch return null;
            break :blk .i64;
        },
        0x43 => blk: { // f32.const
            if (pos + 4 > expr.len) return null;
            pos += 4;
            break :blk .f32;
        },
        0x44 => blk: { // f64.const
            if (pos + 8 > expr.len) return null;
            pos += 8;
            break :blk .f64;
        },
        0xD0 => init_expr.readTypedRef(expr, &pos, true) catch return null, // ref.null ht → (ref null ht)
        0xD2 => blk: { // ref.func i → (ref <concrete typeof i>) non-null
            const idx = leb128.readUleb128(u32, expr, &pos) catch return null;
            if (idx >= func_type_indices.len) return null;
            break :blk .{ .ref = .{ .nullable = false, .heap_type = .{ .concrete = func_type_indices[idx] } } };
        },
        0xFD => blk: { // v128.const (only constant SIMD op)
            const sub = leb128.readUleb128(u32, expr, &pos) catch return null;
            if (sub != 0x0C) return null;
            if (pos + 16 > expr.len) return null;
            pos += 16;
            break :blk .v128;
        },
        0x23 => blk: { // global.get j → referenced global's declared type
            const idx = leb128.readUleb128(u32, expr, &pos) catch return null;
            if (idx >= global_entries.len) return null;
            break :blk global_entries[idx].valtype;
        },
        // 0xFB GC ops (struct.new / array.new* / ref.i31 / converts) and any
        // multi-instruction extended-const form: conservative skip.
        else => return null,
    };
    // Require the single producing instruction to be immediately followed
    // by `end` — otherwise it is a multi-instruction expr we don't type.
    if (pos >= expr.len or expr[pos] != 0x0B) return null;
    return produced;
}

/// Wasm spec §3.4.3 — every defined global's init-expr result type must be a
/// subtype of the declared global type (iso-recursive, ADR-0126). Conservative
/// per `constExprResultType`. Closes the `frontendValidate` global-init gap.
pub fn validateGlobalInits(
    defined_globals: []const sections.GlobalDef,
    global_entries: []const GlobalEntry,
    func_type_indices: []const u32,
    types: *const sections.Types,
) bool {
    for (defined_globals) |gd| {
        const produced = constExprResultType(gd.init_expr, global_entries, func_type_indices) orelse continue;
        if (!gc_subtype.gcValTypeSubtype(produced, gd.valtype, types)) return false;
    }
    return true;
}

/// Wasm 3.0 §4.5.10 + §3.3.5.1 — function import-matching: the provided func
/// type must be a SUBTYPE of the declared import type (contravariant params /
/// covariant results), not exact-equal. Same-typespace simplification → D-202.
pub fn funcTypeImportCompatible(
    want: zir.FuncType,
    src: zir.FuncType,
    types: *const sections.Types,
) bool {
    if (want.params.len != src.params.len) return false;
    if (want.results.len != src.results.len) return false;
    // Params contravariant: declared (want) <: provided (src).
    for (want.params, src.params) |wp, sp| {
        if (!gc_subtype.gcValTypeSubtype(wp, sp, types)) return false;
    }
    // Results covariant: provided (src) <: declared (want).
    for (src.results, want.results) |sr, wr| {
        if (!gc_subtype.gcValTypeSubtype(sr, wr, types)) return false;
    }
    return true;
}

/// ADR-0124 — validate a type section: its references are well-founded
/// (`typeReferencesWellFounded`), and for each typedef carrying a declared
/// supertype (`sub` / `sub final`), the supertype is not final (`sub final` /
/// bare comptype can't be extended) and the subtype structurally conforms.
/// Returns false on any violation. `alloc` holds one byte a type while it runs.
pub fn validateTypeSection(alloc: std.mem.Allocator, types: *const sections.Types) std.mem.Allocator.Error!bool {
    if (!try typeReferencesWellFounded(alloc, types)) return false;
    for (types.supertypes, 0..) |supers, i| {
        if (supers.len == 0) continue;
        const s = supers[0];
        if (s < types.finals.len and types.finals[s]) return false; // extending a final type
        if (!typeDefIsSubtype(@intCast(i), s, types)) return false; // structural conformance
    }
    return true;
}

/// The deepest supertype chain a type section may declare; a type with no
/// supertype has depth 0. The core spec leaves the limit to the
/// implementation (`appendix/implementation.rst`); 63 is wasmparser's
/// `MAX_WASM_SUBTYPING_DEPTH` and the JS API's (ADR-0241 Decision 5).
pub const max_subtyping_depth: u32 = 63;

/// Wasm 3.0 §3.2 (valid/types.rst, rectype / subtype) + ADR-0241 Decision 5 —
/// the type section refers only backwards: every type declares at most one
/// supertype, which comes earlier; every concrete reference in a type's
/// definition names a type in its own rec group or an earlier one; and no
/// supertype chain is deeper than `max_subtyping_depth`. Finality and
/// structural conformance are `validateTypeSection`'s.
///
/// The `.cwasm` load runs this on the embedded module, which it does not
/// validate (`engine/codegen/aot/load_compiled.zig`). One pass; `alloc` holds
/// one byte a type (its depth) while it runs.
pub fn typeReferencesWellFounded(alloc: std.mem.Allocator, types: *const sections.Types) std.mem.Allocator.Error!bool {
    const depths = try alloc.alloc(u8, types.supertypes.len);
    defer alloc.free(depths);
    comptime std.debug.assert(max_subtyping_depth < std.math.maxInt(u8));
    for (types.supertypes, 0..) |supers, i| {
        if (supers.len > 1) return false;
        if (supers.len == 1) {
            const s = supers[0];
            if (s >= i) return false;
            // `depths[s]` is set: `s` is earlier and passed.
            if (depths[s] == max_subtyping_depth) return false;
            depths[i] = depths[s] + 1;
        } else depths[i] = 0;
        const group_end: u32 = if (i < types.rec_span.len) types.rec_span[i][1] else @intCast(i + 1);
        switch (types.kinds[i]) {
            .func => {
                for (types.items[i].params) |p| if (!refersBefore(p, group_end)) return false;
                for (types.items[i].results) |r| if (!refersBefore(r, group_end)) return false;
            },
            .structdef => {
                const sd = types.struct_defs[i] orelse return false;
                for (sd.fields) |f| if (!refersBefore(f.storage.operandType(), group_end)) return false;
            },
            .arraydef => {
                const ad = types.array_defs[i] orelse return false;
                if (!refersBefore(ad.element.storage.operandType(), group_end)) return false;
            },
        }
    }
    return true;
}

/// A value type in a type definition names, if anything, a type below
/// `group_end`: one in the definer's own rec group or an earlier one.
fn refersBefore(vt: ValType, group_end: u32) bool {
    return switch (vt) {
        .ref => |r| switch (r.heap_type) {
            .concrete => |idx| idx < group_end,
            .abstract => true,
        },
        .i32, .i64, .f32, .f64, .v128 => true,
    };
}

/// Wasm 3.0 §3.3.13.1 — the verdict of walking a constant expression.
/// `undeterminable` is the conservative arm: the expression holds more
/// operands at once than the walker's fixed stack, so it must not be rejected.
pub const ConstExprVerdict = enum { ok, invalid, undeterminable };

/// Wasm 3.0 §3.3.3 — a field or element type is defaultable when it is
/// numeric, vector, packed, or a NULLABLE reference.
fn storageIsDefaultable(st: sections.StorageType) bool {
    return switch (st) {
        .packed_ => true,
        .val => |v| switch (v) {
            .ref => |r| r.nullable,
            else => true,
        },
    };
}

fn concreteRef(t: u32) ValType {
    return .{ .ref = .{ .nullable = false, .heap_type = .{ .concrete = t } } };
}

/// The globals a constant expression may read, in index order (imports first).
/// The window differs per position because the spec builds the validation
/// context incrementally — reference interpreter `check_module`
/// (`interpreter/valid/valid.ml`) folds the module in the order
/// imports → tags → funcs → memories → tables → globals → datas → elems, so a
/// table's init expr sees only imported globals, a defined global's init sees
/// the globals declared before it, and data/elem offsets see all of them.
pub const ConstExprScope = struct {
    globals: []const GlobalEntry,
    func_type_indices: []const u32,
    types: *const sections.Types,
};

/// Wasm 3.0 §3.3.13.1 — type-check a constant expression against the type its
/// position demands. Mirrors the reference interpreter's `is_const` +
/// `check_const` pair: `is_const` fixes the admissible opcode set (including
/// extended-const's `i32`/`i64` `add`/`sub`/`mul`, and `global.get` only for
/// an IMMUTABLE global), and `check_const` then types the sequence as a block
/// producing exactly `[expected]` — which is where arity, emptiness and
/// subtyping are decided.
pub fn validateConstExpr(
    expr: []const u8,
    expected: ValType,
    scope: ConstExprScope,
) ConstExprVerdict {
    // A fixed stack keeps this allocation-free. Extended-const lets an
    // expression push arbitrarily many operands before folding them
    // (`i32.const` xN followed by `i32.add` xN-1 is valid at any N), so the
    // bound is set far above any shape a producer emits rather than at the
    // arity of a single instruction. Overflow yields `.undeterminable`, never
    // `.invalid` — rejecting there would reject a valid module.
    var stack: [256]ValType = undefined;
    var sp: usize = 0;
    var pos: usize = 0;

    while (pos < expr.len) {
        const op = expr[pos];
        pos += 1;
        switch (op) {
            0x0B => { // end — must be the last byte, leaving exactly [expected]
                if (pos != expr.len) return .invalid;
                if (sp != 1) return .invalid;
                return if (gc_subtype.gcValTypeSubtype(stack[0], expected, scope.types)) .ok else .invalid;
            },
            0x41 => { // i32.const
                _ = leb128.readSleb128(i32, expr, &pos) catch return .invalid;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = .i32;
                sp += 1;
            },
            0x42 => { // i64.const
                _ = leb128.readSleb128(i64, expr, &pos) catch return .invalid;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = .i64;
                sp += 1;
            },
            0x43, 0x44 => { // f32.const / f64.const
                const width: usize = if (op == 0x43) 4 else 8;
                if (pos + width > expr.len) return .invalid;
                pos += width;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = if (op == 0x43) .f32 else .f64;
                sp += 1;
            },
            0xD0 => { // ref.null ht
                const t = init_expr.readTypedRef(expr, &pos, true) catch return .invalid;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = t;
                sp += 1;
            },
            0xD2 => { // ref.func i → non-null (ref <typeof i>)
                const idx = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                if (idx >= scope.func_type_indices.len) return .invalid;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = .{ .ref = .{ .nullable = false, .heap_type = .{ .concrete = scope.func_type_indices[idx] } } };
                sp += 1;
            },
            0x23 => { // global.get j — const only for an immutable global in scope
                const idx = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                if (idx >= scope.globals.len) return .invalid;
                if (scope.globals[idx].mutable) return .invalid;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = scope.globals[idx].valtype;
                sp += 1;
            },
            0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E => { // extended-const i32/i64 add/sub/mul
                const want: std.meta.Tag(ValType) = if (op <= 0x6C) .i32 else .i64;
                if (sp < 2) return .invalid;
                // ValType is a tagged union (ref types carry a payload), so the
                // operand check compares tags, not values.
                if (std.meta.activeTag(stack[sp - 1]) != want) return .invalid;
                if (std.meta.activeTag(stack[sp - 2]) != want) return .invalid;
                sp -= 1; // two operands in, one result out
            },
            0xFD => { // v128.const is the only constant SIMD op
                const sub = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                if (sub != 0x0C) return .invalid;
                if (pos + 16 > expr.len) return .invalid;
                pos += 16;
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = .v128;
                sp += 1;
            },
            // GC + extern-convert const forms, typed as in a function body
            // (§3.3.5.6 / §3.3.5.7): each operand must be a subtype of what
            // the form takes (a packed field takes `i32`), and the result is
            // the concrete `(ref $t)` the constructor builds.
            0xFB => {
                const sub = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                const result: ValType = switch (sub) {
                    0x00, 0x01 => blk: { // struct.new $t / struct.new_default $t
                        const t = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                        if (t >= scope.types.struct_defs.len) return .invalid;
                        const sd = scope.types.struct_defs[t] orelse return .invalid;
                        if (sub == 0x00) {
                            if (sp < sd.fields.len) return .invalid;
                            const base = sp - sd.fields.len;
                            for (sd.fields, 0..) |f, i| {
                                if (!gc_subtype.gcValTypeSubtype(stack[base + i], f.storage.operandType(), scope.types)) return .invalid;
                            }
                            sp = base;
                        } else {
                            for (sd.fields) |f| if (!storageIsDefaultable(f.storage)) return .invalid;
                        }
                        break :blk concreteRef(t);
                    },
                    0x06, 0x07, 0x08 => blk: { // array.new $t / array.new_default $t / array.new_fixed $t N
                        const t = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                        if (t >= scope.types.array_defs.len) return .invalid;
                        const elem = (scope.types.array_defs[t] orelse return .invalid).element.storage;
                        if (sub == 0x08) {
                            const n = leb128.readUleb128(u32, expr, &pos) catch return .invalid;
                            if (sp < n) return .invalid;
                            for (stack[sp - n .. sp]) |v| {
                                if (!gc_subtype.gcValTypeSubtype(v, elem.operandType(), scope.types)) return .invalid;
                            }
                            sp -= n;
                        } else {
                            // The length is on top; `array.new` takes its
                            // initial value beneath it.
                            if (sp < 1 or stack[sp - 1] != .i32) return .invalid;
                            sp -= 1;
                            if (sub == 0x06) {
                                if (sp < 1 or !gc_subtype.gcValTypeSubtype(stack[sp - 1], elem.operandType(), scope.types)) return .invalid;
                                sp -= 1;
                            } else if (!storageIsDefaultable(elem)) return .invalid;
                        }
                        break :blk concreteRef(t);
                    },
                    // any.convert_extern : [(ref null? extern)] -> [(ref null? any)]
                    // extern.convert_any : [(ref null? any)] -> [(ref null? extern)]
                    // — the nullability carries over.
                    0x1A, 0x1B => blk: {
                        const from: zir.AbstractHeapType = if (sub == 0x1A) .extern_ else .any;
                        const to: zir.AbstractHeapType = if (sub == 0x1A) .any else .extern_;
                        if (sp < 1) return .invalid;
                        const v = stack[sp - 1];
                        if (!gc_subtype.gcValTypeSubtype(v, .{ .ref = zir.RefType.abs(from, true) }, scope.types)) return .invalid;
                        sp -= 1;
                        break :blk .{ .ref = zir.RefType.abs(to, v.ref.nullable) };
                    },
                    0x1C => blk: { // ref.i31 : [i32] -> [(ref i31)]
                        if (sp < 1 or stack[sp - 1] != .i32) return .invalid;
                        sp -= 1;
                        break :blk .{ .ref = zir.RefType.abs(.i31, false) };
                    },
                    else => return .invalid, // not in `is_const`
                };
                if (sp >= stack.len) return .undeterminable;
                stack[sp] = result;
                sp += 1;
            },
            else => return .invalid, // not in `is_const`
        }
    }
    return .invalid; // ran off the end without `end`
}
