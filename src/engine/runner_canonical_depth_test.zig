//! Concrete-to-concrete type matching between equal types whose references
//! nest more than 64 rec groups deep (Wasm 3.0 §3.3, type equivalence): the
//! front end and `compileWasm` both accept a reference to an equal type with
//! another index, and refuse one that differs only at the innermost level.
//! Discovered by the unit-test loader via `src/zwasm.zig`'s `test {}` block.

const std = @import("std");
const testing = std.testing;

const compileWasm = @import("runner.zig").compileWasm;
const sections = @import("../parse/sections.zig");
const frontendValidate = @import("../runtime/instance/instantiate.zig").frontendValidate;

fn expectRefusedOnBothPaths(bytes: []const u8) !void {
    try testing.expect(!frontendValidate(testing.allocator, bytes));
    var c = compileWasm(testing.allocator, bytes) catch |err| return testing.expectEqual(error.StackTypeMismatch, err);
    c.deinit(testing.allocator);
    return error.TestUnexpectedResult;
}

fn expectAcceptedOnBothPaths(bytes: []const u8) !void {
    try testing.expect(frontendValidate(testing.allocator, bytes));
    var c = try compileWasm(testing.allocator, bytes);
    c.deinit(testing.allocator);
}

const levels = 70;
/// `$c_k` is type `k`, `$d_k` is type `levels + k`.
const c_top = levels - 1;
const d_top = 2 * levels - 1;
/// After the two chains: `(array (mut (ref null $c69)))`, the same over
/// `$d69`, `$p = (sub (struct (field i32)))`,
/// `$q = (sub $p (struct (field i32) (field i32)))`,
/// `$u = (struct (field i32))`, `$f = (func (param (ref null $d69)) (result i32))`,
/// `$main = (func (result i32))`.
const ac = 2 * levels;
const ad = ac + 1;
const p = ad + 1;
const q = p + 1;
const u = q + 1;
const f = u + 1;
const main = f + 1;
const type_count = main + 1;

const Buf = std.ArrayList(u8);

fn leb(b: *Buf, v: u32) !void {
    var x = v;
    while (true) {
        const byte: u8 = @intCast(x & 0x7f);
        x >>= 7;
        if (x == 0) return b.append(testing.allocator, byte);
        try b.append(testing.allocator, byte | 0x80);
    }
}

/// A concrete heap type: s33, so an index of 64 or more takes two bytes.
fn refNull(b: *Buf, idx: u32) !void {
    try b.append(testing.allocator, 0x63);
    var x: u32 = idx;
    while (true) {
        const byte: u8 = @intCast(x & 0x7f);
        x >>= 7;
        if (x == 0 and byte & 0x40 == 0) return b.append(testing.allocator, byte);
        try b.append(testing.allocator, byte | 0x80);
    }
}

fn section(out: *Buf, id: u8, body: []const u8) !void {
    try out.append(testing.allocator, id);
    try leb(out, @intCast(body.len));
    try out.appendSlice(testing.allocator, body);
}

/// The module: the types above, `$f` returning `(ref.is_null (local.get 0))`,
/// and `$main` with one local `(ref null $d69)` and body `main_body`. With
/// `d0_differs`, `$d0` is `(struct (field i32))`, so no `$d_k` equals `$c_k`.
/// The type section's body: the types above, `$d0` as `module` says.
fn typeSection(d0_differs: bool) !Buf {
    var types: Buf = .empty;
    errdefer types.deinit(testing.allocator);
    try leb(&types, type_count);
    for (0..2) |chain| for (0..levels) |k| {
        if (k == 0) {
            if (chain == 1 and d0_differs)
                try types.appendSlice(testing.allocator, &.{ 0x5f, 0x01, 0x7f, 0x00 })
            else
                try types.appendSlice(testing.allocator, &.{ 0x5f, 0x00 });
        } else {
            try types.appendSlice(testing.allocator, &.{ 0x5f, 0x01 });
            try refNull(&types, @intCast(chain * levels + k - 1));
            try types.append(testing.allocator, 0x00);
        }
    };
    for ([_]u32{ c_top, d_top }) |elem| {
        try types.append(testing.allocator, 0x5e);
        try refNull(&types, elem);
        try types.append(testing.allocator, 0x01);
    }
    try types.appendSlice(testing.allocator, &.{ 0x50, 0x00, 0x5f, 0x01, 0x7f, 0x00 }); // $p
    try types.appendSlice(testing.allocator, &.{ 0x50, 0x01 });
    try leb(&types, p);
    try types.appendSlice(testing.allocator, &.{ 0x5f, 0x02, 0x7f, 0x00, 0x7f, 0x00 }); // $q
    try types.appendSlice(testing.allocator, &.{ 0x5f, 0x01, 0x7f, 0x00 }); // $u
    try types.appendSlice(testing.allocator, &.{ 0x60, 0x01 });
    try refNull(&types, d_top);
    try types.appendSlice(testing.allocator, &.{ 0x01, 0x7f }); // $f
    try types.appendSlice(testing.allocator, &.{ 0x60, 0x00, 0x01, 0x7f }); // $main
    return types;
}

fn module(main_body: []const u8, d0_differs: bool) !Buf {
    var types = try typeSection(d0_differs);
    defer types.deinit(testing.allocator);

    var funcs: Buf = .empty;
    defer funcs.deinit(testing.allocator);
    try leb(&funcs, 2);
    try leb(&funcs, f);
    try leb(&funcs, main);

    var f_body: Buf = .empty;
    defer f_body.deinit(testing.allocator);
    try f_body.appendSlice(testing.allocator, &.{ 0x00, 0x20, 0x00, 0xd1, 0x0b });
    var main_fn: Buf = .empty;
    defer main_fn.deinit(testing.allocator);
    try main_fn.appendSlice(testing.allocator, &.{ 0x01, 0x01 });
    try refNull(&main_fn, d_top);
    try main_fn.appendSlice(testing.allocator, main_body);
    try main_fn.append(testing.allocator, 0x0b);
    var code: Buf = .empty;
    defer code.deinit(testing.allocator);
    try leb(&code, 2);
    for ([_][]const u8{ f_body.items, main_fn.items }) |body| {
        try leb(&code, @intCast(body.len));
        try code.appendSlice(testing.allocator, body);
    }

    var out: Buf = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try section(&out, 1, types.items);
    try section(&out, 3, funcs.items);
    try section(&out, 10, code.items);
    return out;
}

/// `struct.new_default $idx`.
fn newDefault(b: *Buf, idx: u32) !void {
    try b.appendSlice(testing.allocator, &.{ 0xfb, 0x01 });
    try leb(b, idx);
}

const Site = enum { struct_get, array_get, local_set, call_arg };

/// `$main`'s body handing a new `$from` (an array of one for `.array_get`) to
/// `site`, which expects `$d69` (`$ad` for `.array_get`).
fn bodyAt(site: Site, from: u32) !Buf {
    var b: Buf = .empty;
    errdefer b.deinit(testing.allocator);
    switch (site) {
        .struct_get => {
            try newDefault(&b, from);
            try b.appendSlice(testing.allocator, &.{ 0xfb, 0x02 });
            try leb(&b, d_top);
            try b.appendSlice(testing.allocator, &.{ 0x00, 0xd1 });
        },
        .array_get => {
            try b.appendSlice(testing.allocator, &.{ 0x41, 0x01, 0xfb, 0x07 });
            try leb(&b, from);
            try b.appendSlice(testing.allocator, &.{ 0x41, 0x00, 0xfb, 0x0b });
            try leb(&b, ad);
            try b.append(testing.allocator, 0xd1);
        },
        .local_set => {
            try newDefault(&b, from);
            try b.appendSlice(testing.allocator, &.{ 0x21, 0x00, 0x20, 0x00, 0xd1 });
        },
        .call_arg => {
            try newDefault(&b, from);
            try b.appendSlice(testing.allocator, &.{ 0x10, 0x00 });
        },
    }
    return b;
}

fn expectAt(site: Site, from: u32, d0_differs: bool, accepted: bool) !void {
    var b = try bodyAt(site, from);
    defer b.deinit(testing.allocator);
    var m = try module(b.items, d0_differs);
    defer m.deinit(testing.allocator);
    if (accepted) try expectAcceptedOnBothPaths(m.items) else try expectRefusedOnBothPaths(m.items);
}

test "deep equal types with different indices match at an accessor, local.set and a call argument" {
    try expectAt(.struct_get, c_top, false, true);
    try expectAt(.array_get, ac, false, true);
    try expectAt(.local_set, c_top, false, true);
    try expectAt(.call_arg, c_top, false, true);
}

test "deep types that differ only at the innermost level do not match" {
    try expectAt(.struct_get, c_top, true, false);
    try expectAt(.array_get, ac, true, false);
    try expectAt(.local_set, c_top, true, false);
    try expectAt(.call_arg, c_top, true, false);
}

test "an accessor refuses an unrelated type and a supertype where the subtype is named" {
    try expectAt(.struct_get, u, false, false);
    try expectAt(.call_arg, u, false, false);
    // `struct.get $q 0` on a new `$p`.
    var b: Buf = .empty;
    defer b.deinit(testing.allocator);
    try newDefault(&b, p);
    try b.appendSlice(testing.allocator, &.{ 0xfb, 0x02 });
    try leb(&b, q);
    try b.appendSlice(testing.allocator, &.{ 0x00, 0x1a, 0x41, 0x00 });
    var m = try module(b.items, false);
    defer m.deinit(testing.allocator);
    try expectRefusedOnBothPaths(m.items);
    // `struct.get $p 0` on a new `$q` is accepted.
    var ok: Buf = .empty;
    defer ok.deinit(testing.allocator);
    try newDefault(&ok, q);
    try ok.appendSlice(testing.allocator, &.{ 0xfb, 0x02 });
    try leb(&ok, p);
    try ok.appendSlice(testing.allocator, &.{ 0x00, 0x1a, 0x41, 0x00 });
    var m_ok = try module(ok.items, false);
    defer m_ok.deinit(testing.allocator);
    try expectAcceptedOnBothPaths(m_ok.items);
}

test "decodeTypes gives every type a canonical id, so canonicalEqual never falls back to the pairwise compare" {
    var body = try typeSection(false);
    defer body.deinit(testing.allocator);
    var t = try sections.decodeTypes(testing.allocator, body.items);
    defer t.deinit();
    try testing.expectEqual(t.kinds.len, t.canonical_ids.len);
    try testing.expect(sections.canonicalEqual(&t, c_top, d_top));
    try testing.expect(!sections.canonicalEqual(&t, c_top, d_top - 1));
    // An empty section has ids too: zero of them for zero types.
    var empty = try sections.decodeTypes(testing.allocator, &.{0x00});
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.canonical_ids.len);
}
