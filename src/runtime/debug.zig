//! The interpreter debugger's controller (ADR-0240): the `Debugger` an Engine
//! holds while one is attached, the callbacks it calls, the chain of live
//! `Runtime`s a backtrace walks, and the reads a callback makes.
//!
//! `dispatch.run` tests `attachedTo` on entry; when it is set, its
//! hooked copy runs and calls `atInstruction` / `atTrap` here.
//!
//! Zone 1 (`src/runtime/`).

const std = @import("std");
const build_options = @import("build_options");

const runtime = @import("runtime.zig");
const zir = @import("../ir/zir.zig");

const Allocator = std.mem.Allocator;
const Runtime = runtime.Runtime;
const Engine = runtime.Engine;
const Instance = runtime.Instance;
const Frame = runtime.Frame;
const Value = runtime.Value;

/// ADR-0240 D12 — the debugger is compiled in only with `-Ddebugger`. Without
/// it, the fields it adds are `void`, `dispatch.run` has no slot test, and
/// `enterCall` / `exitCall` are empty.
pub const enabled: bool = build_options.debugger;

/// The value of a field the debugger adds, in a build that leaves it out.
pub const off: void = {};

/// Where the guest is: the instance (ADR-0231's id), the function, and the
/// module byte offset of the instruction (ADR-0232).
pub const Site = struct {
    instance_id: u64,
    func_idx: u32,
    module_offset: u32,
};

pub const Verdict = enum { run, abort };

/// Called before the handler of each instruction of the hooked loop.
pub const InstructionFn = *const fn (ctx: ?*anyopaque, site: Site) Verdict;
/// Called once per failure, while its frames still exist (ADR-0240 D6).
pub const TrapFn = *const fn (ctx: ?*anyopaque, site: Site, err: anyerror) void;

/// A null member is not called.
pub const Callbacks = struct {
    on_instruction: ?InstructionFn = null,
    on_trap: ?TrapFn = null,
};

pub const AttachError = error{ DebuggerAttached, OutOfMemory };

/// The debugger attached to the Engine `rt` was instantiated under, read
/// through `rt.instance` the way `Runtime.hookSite` reads the Engine: a slot
/// on `Runtime` would re-pack its auto layout even as `void` (D12). Null for a
/// `Runtime` built outside instantiation.
pub fn attachedTo(rt: *const Runtime) ?*Debugger {
    const ip = rt.instance orelse return null;
    const inst: *const Instance = @ptrCast(@alignCast(ip));
    const store = inst.store orelse return null;
    const engine = store.engine orelse return null;
    return engine.debugger;
}

/// One live hooked `run` that entered a `Runtime` other than the one below
/// it. It lives in the native frame of `dispatch.runHooked`.
pub const Link = struct {
    rt: *Runtime,
    /// `rt.frame_len` at `run`'s entry: the link's frames start at the frame
    /// `run` was entered for.
    entry_depth: u32,
    instance_id: u64,
    prev: ?*Link,

    fn firstFrame(self: *const Link) u32 {
        return self.entry_depth -| 1;
    }
};

pub const Debugger = struct {
    engine: *Engine,
    /// Frees this struct at the outermost exit or at a detach at depth 0.
    alloc: Allocator,
    ctx: ?*anyopaque,
    callbacks: Callbacks,
    /// The token `detach` accepts. Meaningless while `silent`.
    token: u64,
    /// Detaching: the embedder's callbacks are no longer called and no token
    /// matches; the struct is freed at the outermost exit.
    silent: bool = false,
    /// Sticky until the outermost exit (ADR-0240 D8).
    abort: bool = false,
    chain: ?*Link = null,
};

/// ADR-0240 D9's state table, the `attachDebugger` row.
pub fn attach(engine: *Engine, alloc: Allocator, ctx: ?*anyopaque, callbacks: Callbacks) AttachError!u64 {
    const d = if (engine.debugger) |d| blk: {
        if (!d.silent) return error.DebuggerAttached;
        d.silent = false;
        break :blk d;
    } else blk: {
        const d = try alloc.create(Debugger);
        d.* = .{ .engine = engine, .alloc = alloc, .ctx = null, .callbacks = .{}, .token = 0 };
        engine.debugger = d;
        break :blk d;
    };
    d.ctx = ctx;
    d.callbacks = callbacks;
    engine.debug_generation += 1;
    d.token = engine.debug_generation;
    return d.token;
}

/// ADR-0240 D9's state table, the `detachDebugger` rows: only the attached
/// session's token acts.
pub fn detach(engine: *Engine, token: u64) void {
    const d = engine.debugger orelse return;
    if (d.silent or d.token != token) return;
    if (engine.debug_depth == 0) {
        engine.debugger = null;
        d.alloc.destroy(d);
    } else {
        d.silent = true;
    }
}

/// ADR-0240 D2 — `Engine.deinit` frees an attached `Debugger`, whatever its
/// session; no callback is told. Outside a call only: a `deinit` from a
/// callback is misuse.
pub fn release(engine: *Engine) void {
    const d = engine.debugger orelse return;
    std.debug.assert(engine.debug_depth == 0);
    engine.debugger = null;
    d.alloc.destroy(d);
}

/// The four sites that count `Store.wasi_call_depth` and `dispatch.runHooked`
/// count the Engine's depth with this pair (ADR-0240 D9).
pub inline fn enterCall(engine: ?*Engine) void {
    if (comptime !enabled) return;
    if (engine) |e| e.debug_depth += 1;
}

pub inline fn exitCall(engine: ?*Engine) void {
    if (comptime !enabled) return;
    const e = engine orelse return;
    e.debug_depth -= 1;
    if (e.debug_depth == 0 and e.debugger != null) outermostExit(e);
}

noinline fn outermostExit(engine: *Engine) void {
    const d = engine.debugger.?;
    d.abort = false;
    if (d.silent) {
        engine.debugger = null;
        d.alloc.destroy(d);
    }
}

/// ADR-0231's id of the instance `rt` belongs to; 0 for a `Runtime` built
/// outside instantiation.
pub fn instanceId(rt: *const Runtime) u64 {
    const ip = rt.instance orelse return 0;
    const inst: *const Instance = @ptrCast(@alignCast(ip));
    return inst.id;
}

/// The site of `f`'s current instruction, or null for a frame with no module
/// offset (an import's placeholder, the frame `run` pushes for itself).
fn frameSite(f: *const Frame, instance_id: u64) ?Site {
    const func = f.func orelse return null;
    if (f.pc >= func.src_offsets.items.len) return null;
    return .{
        .instance_id = instance_id,
        .func_idx = func.func_idx,
        .module_offset = func.func_start + func.src_offsets.items[f.pc],
    };
}

/// An embedder callback, of any Engine's debugger, is running on this thread.
/// A guest it calls runs hooked but calls no callback (ADR-0240 D6, D7).
threadlocal var in_callback: bool = false;

/// The hooked loop's call before each handler.
pub noinline fn atInstruction(d: *Debugger, instance_id: u64, f: *const Frame) Verdict {
    if (d.abort) return .abort;
    if (d.silent or in_callback) return .run;
    const cb = d.callbacks.on_instruction orelse return .run;
    const site = frameSite(f, instance_id) orelse return .run;
    in_callback = true;
    const v = cb(d.ctx, site);
    in_callback = false;
    if (v == .abort) d.abort = true;
    return v;
}

/// Called by `dispatch.runHooked` when it appended a failure's first trace
/// entry, for `f`, the frame it appended.
pub noinline fn atTrap(d: *Debugger, instance_id: u64, f: *const Frame, err: anyerror) void {
    if (d.abort or d.silent or in_callback) return;
    const cb = d.callbacks.on_trap orelse return;
    const site = frameSite(f, instance_id) orelse return;
    in_callback = true;
    cb(d.ctx, site, err);
    in_callback = false;
}

// ============================================================
// Reads, from inside a callback
// ============================================================

/// A frame with a module offset, on the chain.
pub const FrameRef = struct {
    rt: *Runtime,
    index: u32,
    instance_id: u64,

    pub fn frame(self: FrameRef) *Frame {
        return self.rt.frameAt(self.index);
    }

    pub fn site(self: FrameRef) Site {
        return frameSite(self.frame(), self.instance_id).?;
    }

    /// Local `i` and its type: params first, then declared locals.
    pub fn local(self: FrameRef, i: u32) ?struct { value: Value, type: zir.ValType } {
        const f = self.frame();
        if (i >= f.locals.len) return null;
        const params = f.sig.params;
        const t = if (i < params.len) params[i] else blk: {
            const declared = f.func.?.locals;
            if (i - params.len >= declared.len) return null;
            break :blk declared[i - params.len];
        };
        return .{ .value = f.locals[i], .type = t };
    }

    /// The frame's operand stack: its slots carry no type.
    pub fn operands(self: FrameRef) []const Value {
        const f = self.frame();
        const top = if (self.index + 1 < self.rt.frame_len)
            self.rt.frameAt(self.index + 1).operand_base
        else
            self.rt.operand_len;
        return self.rt.operand_buf[f.operand_base..top];
    }
};

/// The frames on the chain in call order, innermost first. A link's frames
/// end below the first frame of the next link on the same `Runtime`, so a
/// `Runtime` entered twice (A → B → A) lists no frame twice.
pub const FrameIter = struct {
    top: ?*const Link,
    link: ?*const Link,
    /// The next frame index to look at in `link`, plus one (0: link done).
    next: u32,

    pub fn init(d: *const Debugger) FrameIter {
        var it: FrameIter = .{ .top = d.chain, .link = d.chain, .next = 0 };
        if (it.link) |l| it.next = it.endOf(l);
        return it;
    }

    fn endOf(self: *const FrameIter, l: *const Link) u32 {
        var end = l.rt.frame_len;
        var above = self.top;
        while (above) |a| : (above = a.prev) {
            if (a == l) break;
            if (a.rt == l.rt) end = a.firstFrame();
        }
        return end;
    }

    pub fn nextFrame(self: *FrameIter) ?FrameRef {
        while (self.link) |l| {
            while (self.next > l.firstFrame()) {
                self.next -= 1;
                const ref: FrameRef = .{ .rt = l.rt, .index = self.next, .instance_id = l.instance_id };
                if (frameSite(ref.frame(), l.instance_id) != null) return ref;
            }
            self.link = l.prev;
            if (self.link) |p| self.next = self.endOf(p);
        }
        return null;
    }
};

/// Frame `n` of the chain, innermost first.
pub fn frameAt(d: *const Debugger, n: u32) ?FrameRef {
    var it = FrameIter.init(d);
    var i: u32 = 0;
    while (it.nextFrame()) |ref| : (i += 1) {
        if (i == n) return ref;
    }
    return null;
}

pub fn frameCount(d: *const Debugger) u32 {
    var it = FrameIter.init(d);
    var i: u32 = 0;
    while (it.nextFrame() != null) i += 1;
    return i;
}

/// The `Runtime` of the instance `instance_id` names, if it is on the chain.
pub fn runtimeOnChain(d: *const Debugger, instance_id: u64) ?*Runtime {
    var l = d.chain;
    while (l) |link| : (l = link.prev) {
        if (link.instance_id == instance_id) return link.rt;
    }
    return null;
}

// ADR-0240 D12 — without `-Ddebugger` the fields the debugger adds are `void`,
// so a use outside a fence does not compile, and they add no byte: each struct
// has the layout of itself with its zero-bit fields removed.

/// `T` without its zero-bit fields, built from `T`'s own field list.
fn withoutZeroBitFields(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    comptime var names: []const []const u8 = &.{};
    comptime var types: []const type = &.{};
    comptime var attrs: []const std.lang.Type.Struct.FieldAttributes = &.{};
    inline for (info.field_names, info.field_types, info.field_attrs) |n, t, a| {
        if (@sizeOf(t) == 0) continue;
        names = names ++ &[_][]const u8{n};
        types = types ++ &[_]type{t};
        attrs = attrs ++ &[_]std.lang.Type.Struct.FieldAttributes{a};
    }
    return @Struct(info.layout, null, names, types, attrs);
}

fn expectSameLayout(comptime T: type) !void {
    const U = withoutZeroBitFields(T);
    try std.testing.expectEqual(@sizeOf(U), @sizeOf(T));
    try std.testing.expectEqual(@alignOf(U), @alignOf(T));
    inline for (@typeInfo(U).@"struct".field_names) |n| {
        try std.testing.expectEqual(@offsetOf(U, n), @offsetOf(T, n));
    }
}

test "without -Ddebugger, the debugger's fields are void and add no byte (ADR-0240 D12)" {
    if (comptime enabled) return;
    inline for (.{ "debugger", "debug_generation", "debug_depth" }) |n| {
        try std.testing.expect(@FieldType(Engine, n) == void);
    }
    // `-Dsnapshot` keeps the bytes too (ADR-0242 D6).
    if (comptime !@import("instance/instance.zig").keeps_module_bytes)
        try std.testing.expect(@FieldType(Instance, "module_bytes") == void);
    try expectSameLayout(Engine);
    try expectSameLayout(Runtime);
    try expectSameLayout(Instance);
}
