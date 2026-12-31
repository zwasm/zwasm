//! Save and restore of an instance's memory 0 and mutable globals between
//! calls (ADR-0242). Reached only from `Instance.saveSnapshot` /
//! `restoreSnapshot`, which a build without `-Dsnapshot` refuses.
//!
//! Both go through the facade's views (`Memory`, `Global`, `value_conv`), so a
//! file saved on one engine restores on the other (D5).

const std = @import("std");

const format = @import("../feature/snapshot/format.zig");
const check = @import("../feature/snapshot/check.zig");
const _api_instance = @import("../api/instance.zig");
const _runtime = @import("../runtime/runtime.zig");
const _runner = @import("../engine/runner.zig");
const _memory = @import("memory.zig");
const _global = @import("global.zig");
const _zwasm = @import("../zwasm.zig");

const Allocator = std.mem.Allocator;
const Instance = @import("instance.zig").Instance;

/// May grow, as the file format may (D7).
pub const SnapshotError = check.Error || error{CallInProgress};

/// May grow. `ModuleMismatch`: the file names another module, or does not
/// describe this one's globals and memory. `FileInMemory`: the bytes lie in
/// the instance's own memory, which restore overwrites and may move.
pub const RestoreError = SnapshotError || format.DecodeError || error{
    FileInMemory,
    ModuleMismatch,
    MemoryTooLarge,
    MemoryLimitExceeded,
};

const page_size_log2 = 16;
const page_size: u64 = 1 << page_size_log2;
/// Pages of a 32-bit memory with 64 KiB pages.
const spec_max_pages: u64 = 1 << 16;

pub fn save(inst: *Instance, gpa: Allocator) SnapshotError![]u8 {
    if (inst.c_store.wasi_call_depth > 0) return error.CallInProgress;
    const bytes = inst.handle.module_bytes;
    const layout = try check.layout(gpa, bytes);
    defer layout.deinit(gpa);

    const globals = try gpa.alloc(format.Global, layout.globals.len);
    defer gpa.free(globals);
    for (layout.globals, globals) |g, *out| {
        out.* = .{ .index = g.index, .value = toFormat(globalView(inst, g).get()) };
    }

    var regions: []format.Region = &.{};
    defer gpa.free(regions);
    var memory: ?format.Memory = null;
    if (layout.memory != null) {
        const mem = memoryView(inst).slice();
        regions = try format.regionsOf(gpa, mem);
        memory = .{ .index = 0, .page_size_log2 = page_size_log2, .byte_len = mem.len, .regions = regions };
    }

    return format.encode(gpa, .{ .module_id = moduleId(bytes), .globals = globals, .memory = memory });
}

pub fn restore(inst: *Instance, bytes: []const u8) RestoreError!void {
    if (inst.c_store.wasi_call_depth > 0) return error.CallInProgress;
    // The decoded regions point into `bytes`.
    const mem = memoryView(inst).slice();
    if (@intFromPtr(bytes.ptr) < @intFromPtr(mem.ptr) + mem.len and
        @intFromPtr(mem.ptr) < @intFromPtr(bytes.ptr) + bytes.len) return error.FileInMemory;
    const gpa = _api_instance.storeAllocator(inst.c_store) orelse return error.OutOfMemory;
    var decoded = try format.decode(gpa, bytes);
    defer decoded.deinit(gpa);
    const s = decoded.snapshot;

    const module_bytes = inst.handle.module_bytes;
    if (!std.mem.eql(u8, &s.module_id, &moduleId(module_bytes))) return error.ModuleMismatch;
    const layout = try check.layout(gpa, module_bytes);
    defer layout.deinit(gpa);

    // Every check before the first write (D4).
    if (s.globals.len != layout.globals.len) return error.ModuleMismatch;
    for (layout.globals, s.globals) |want, got| {
        if (got.index != want.index or !sameType(got.value, want.valtype)) return error.ModuleMismatch;
    }
    if ((s.memory == null) != (layout.memory == null)) return error.ModuleMismatch;
    var grow_pages: u64 = 0;
    if (s.memory) |m| {
        if (m.index != 0 or m.page_size_log2 != page_size_log2) return error.ModuleMismatch;
        // The codec checks these too; the writes below rely on them.
        if (m.byte_len % page_size != 0) return error.BadRegion;
        var end: u64 = 0;
        for (m.regions) |r| {
            const r_end = std.math.add(u64, r.offset, r.bytes.len) catch return error.BadRegion;
            if (r.offset < end or r_end > m.byte_len) return error.BadRegion;
            end = r_end;
        }
        const current = memoryView(inst).slice().len;
        if (current > m.byte_len) return error.MemoryTooLarge;
        const want_pages = m.byte_len / page_size;
        if (want_pages > memoryCapPages(inst, layout.memory.?.max_pages)) return error.MemoryLimitExceeded;
        grow_pages = want_pages - current / page_size;
    }

    // The grow is the one step that can fail and change the instance; a
    // refused grow leaves its size as it was.
    if (grow_pages > 0) {
        _ = memoryView(inst).grow(@intCast(grow_pages)) orelse return error.OutOfMemory;
    }
    if (s.memory) |m| writeMemory(memoryView(inst).slice(), m.regions);
    for (layout.globals, s.globals) |g, saved| {
        globalView(inst, g).set(fromFormat(saved.value)) catch unreachable; // `mutable = true`
    }
}

fn writeMemory(mem: []u8, regions: []const format.Region) void {
    // Clear only the gaps that are not zero already: a read leaves an
    // untouched page uncommitted, a write would not.
    var end: usize = 0;
    for (regions) |r| {
        const at: usize = @intCast(r.offset);
        clearNonZero(mem[end..at]);
        @memcpy(mem[at..][0..r.bytes.len], r.bytes);
        end = at + r.bytes.len;
    }
    clearNonZero(mem[end..]);
}

/// Clears `gap` in chunks of `page_size_min`, each inside one OS page,
/// writing only the chunks that hold a non-zero byte: a large gap with one
/// such byte would otherwise commit all of its pages.
fn clearNonZero(gap: []u8) void {
    const page = std.heap.page_size_min;
    var at: usize = 0;
    while (at < gap.len) {
        const to_boundary = page - (@intFromPtr(gap.ptr) + at) % page;
        const part = gap[at..][0..@min(to_boundary, gap.len - at)];
        if (std.mem.findNone(u8, part, &.{0}) != null) @memset(part, 0);
        at += part.len;
    }
}

/// The lowest of the spec's, the module's and the embedder's caps: the grow
/// that restore makes fails past any of them, and from its failure alone
/// they cannot be told from running out of memory.
fn memoryCapPages(inst: *Instance, declared: ?u64) u64 {
    const host: ?u64 = switch (backing(inst)) {
        .interp => |rt| rt.store_memory_pages_max,
        .jit => |jit| jit.owned.mem_ctx.?.host_max_pages,
    };
    return @min(spec_max_pages, declared orelse spec_max_pages, host orelse spec_max_pages);
}

fn moduleId(module_bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(module_bytes, &out, .{});
    return out;
}

const Backing = union(enum) { interp: *_runtime.Runtime, jit: *_runner.JitInstance };

fn backing(inst: *Instance) Backing {
    if (inst.handle.runtime) |rt| return .{ .interp = rt };
    return .{ .jit = @ptrCast(@alignCast(inst.handle.jit.?)) };
}

/// `Instance.memory` returns null for a memory of 0 pages; restore may grow one.
fn memoryView(inst: *Instance) _memory.Memory {
    return .{ .backing = switch (backing(inst)) {
        .interp => |rt| .{ .interp = rt },
        .jit => |jit| .{ .jit = jit },
    } };
}

fn globalView(inst: *Instance, g: check.Global) _global.Global {
    return .{
        .backing = switch (backing(inst)) {
            .interp => |rt| .{ .interp = rt },
            .jit => |jit| .{ .jit = jit },
        },
        .global_idx = g.index,
        .valtype = g.valtype,
        .mutable = true,
    };
}

fn toFormat(v: _zwasm.Value) format.Value {
    return switch (v) {
        .i32 => |x| .{ .i32 = @bitCast(x) },
        .i64 => |x| .{ .i64 = @bitCast(x) },
        .f32 => |b| .{ .f32 = b },
        .f64 => |b| .{ .f64 = b },
        .v128 => |b| .{ .v128 = b },
        .funcref, .externref => unreachable, // `check` refuses a mutable ref global
    };
}

fn fromFormat(v: format.Value) _zwasm.Value {
    return switch (v) {
        .i32 => |b| .{ .i32 = @bitCast(b) },
        .i64 => |b| .{ .i64 = @bitCast(b) },
        .f32 => |b| .{ .f32 = b },
        .f64 => |b| .{ .f64 = b },
        .v128 => |b| .{ .v128 = b },
    };
}

fn sameType(v: format.Value, t: @import("../ir/zir.zig").ValType) bool {
    return switch (v) {
        .i32 => t == .i32,
        .i64 => t == .i64,
        .f32 => t == .f32,
        .f64 => t == .f64,
        .v128 => t == .v128,
    };
}
