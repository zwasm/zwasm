//! `Engine` — native Zig facade entry point per ADR-0109 §3.
//!
//! Owns the user-supplied allocator and threads it through every
//! internal allocation (allocator strict-pass invariant per
//! `docs/zig_api_design.md` §4.1). `compile(bytes)` invokes the
//! native parser at `src/parse/parser.zig` directly, bypassing the
//! `wasm-c-api` surface.
//!
//! Transitional shape (J.2 → J.3):
//!   The c_api Engine + Store are still held internally because the
//!   existing `Instance` veneer in `src/zwasm.zig` consumes a c_api
//!   `*Module`; J.3 lifts `Instance` onto the native surface and
//!   removes the c_api fields here.

const std = @import("std");
const Allocator = std.mem.Allocator;

const _api_instance = @import("../api/instance.zig");
const _vec = @import("../api/vec.zig");
const _parser = @import("../parse/parser.zig");
const _hooks = @import("../runtime/hooks.zig");
const _debug = @import("../runtime/debug.zig");
const _vc = @import("value_conv.zig");
const _zwasm = @import("../zwasm.zig");
const Instance = @import("instance.zig").Instance;

pub const Module = @import("module.zig").Module;

pub const Engine = struct {
    alloc: Allocator,
    // J.2 transition fields — removed when J.3 replaces Instance.
    c_engine: *_api_instance.Engine,
    c_store: *_api_instance.Store,
    // Tracer slice that satisfies the allocator strict-pass invariant
    // even before `compile` is called. Recording-allocator tests rely
    // on `Engine.init` itself touching `alloc.alloc`.
    _alloc_witness: []u8,

    pub const InitOpts = struct {};

    pub const InitError = error{OutOfMemory};

    pub fn init(alloc: Allocator, _: InitOpts) InitError!Engine {
        const witness = try alloc.alloc(u8, 1);
        errdefer alloc.free(witness);
        witness[0] = 0;

        const e = _api_instance.wasm_engine_new() orelse return error.OutOfMemory;
        errdefer _api_instance.wasm_engine_delete(e);
        const s = _api_instance.wasm_store_new(e) orelse return error.OutOfMemory;

        return .{
            .alloc = alloc,
            .c_engine = e,
            .c_store = s,
            ._alloc_witness = witness,
        };
    }

    /// Release the engine, its backing store, and internal allocations.
    /// Modules + instances derived from it must be deinit'd first (reverse
    /// construction order; the `defer` idiom in the examples does this).
    /// An attached debugger is freed first, with no callback (ADR-0240 D2);
    /// a `deinit` from inside a call is misuse.
    pub fn deinit(self: *Engine) void {
        if (comptime _debug.enabled) _debug.release(self.c_engine);
        _api_instance.wasm_store_delete(self.c_store);
        _api_instance.wasm_engine_delete(self.c_engine);
        self.alloc.free(self._alloc_witness);
    }

    /// `ParseFailed` = structural parse rejected the bytes (bad magic /
    /// section frame / malformed body). `ValidateFailed` = the bytes
    /// parsed but the validation pass (`frontendValidate`) rejected them
    /// (type-stack / subtype / index-bounds). The split discharges D-197
    /// — the previous single `ParseFailed` collapsed both, hiding whether
    /// a spec-corpus `compile FAIL` was a parse gap or a validate gap.
    pub const CompileError = error{ ParseFailed, ValidateFailed } || Allocator.Error;

    /// Wasm spec §5.5 — parse magic / version / section sequence.
    /// Body decoding (types, code, imports) happens lazily; only the
    /// header + section frame is validated here.
    pub fn compile(self: *Engine, bytes: []const u8) CompileError!Module {
        // #216 — this surface parses before handing the bytes to
        // `wasm_module_new`, so a PARSE failure returns before reaching the
        // compile funnel there. Raise the same event here rather than dropping
        // the pre-parse: the alternative, deleting it, would collapse
        // `ParseFailed` and `ValidateFailed` back into one error (D-197). The
        // other two outcomes still come from `wasm_module_new`, so each input
        // produces exactly one event on this surface as on the C one.
        var native = _parser.parse(self.alloc, bytes) catch {
            _hooks.emitCompile(self.c_engine, bytes.len, false);
            return error.ParseFailed;
        };
        errdefer native.deinit(self.alloc);

        // J.2 transition: parallel c_api Module so the existing
        // `Instance` veneer continues to operate. J.3 deletes this
        // pair and routes `instantiate` through native pipeline.
        // The outer parse (above) already succeeded, so a null here is a
        // VALIDATION failure (frontendValidate false), not a parse error.
        var bv: _vec.ByteVec = .{ .size = bytes.len, .data = @constCast(bytes.ptr) };
        const c_mod = _api_instance.wasm_module_new(self.c_store, &bv) orelse return error.ValidateFailed;

        return Module{
            .alloc = self.alloc,
            .c_store = self.c_store,
            .c_handle = c_mod,
            .native = native,
        };
    }

    /// #216 / ADR-0231 — the five observability slots. Thin writers onto the
    /// same `runtime.Engine` fields the C registrations set, so the two
    /// surfaces observe one engine and cannot drift. Types, contract and the
    /// event semantics are in `runtime/hooks.zig` and `include/zwasm.h`:
    /// no re-entry, set before first use, borrowed strings.
    pub fn setCompileHook(self: *Engine, f: ?_hooks.CompileFn, user_data: ?*anyopaque) void {
        self.c_engine.hooks.compile = f;
        self.c_engine.hooks.compile_user_data = user_data;
    }

    pub fn setInstantiateHook(self: *Engine, f: ?_hooks.InstantiateFn, user_data: ?*anyopaque) void {
        self.c_engine.hooks.instantiate = f;
        self.c_engine.hooks.instantiate_user_data = user_data;
    }

    pub fn setTrapHook(self: *Engine, f: ?_hooks.TrapFn, user_data: ?*anyopaque) void {
        self.c_engine.hooks.trap = f;
        self.c_engine.hooks.trap_user_data = user_data;
    }

    pub fn setFuelExhaustedHook(self: *Engine, f: ?_hooks.FuelExhaustedFn, user_data: ?*anyopaque) void {
        self.c_engine.hooks.fuel_exhausted = f;
        self.c_engine.hooks.fuel_exhausted_user_data = user_data;
    }

    pub fn setMemoryGrowthHook(self: *Engine, f: ?_hooks.MemoryGrowthFn, user_data: ?*anyopaque) void {
        self.c_engine.hooks.memory_growth = f;
        self.c_engine.hooks.memory_growth_user_data = user_data;
    }

    /// ADR-0240 — the interpreter debugger. Its types are declared in
    /// `runtime/debug.zig`, and SemVer covers them through these methods.
    /// Without `-Ddebugger` the types and methods stay declared and a call to
    /// a method does not compile (D12); each method is an alias for an
    /// `inline fn` stub there, so `std.testing.refAllDecls` still compiles.
    pub const DebugSite = _debug.Site;
    pub const DebugVerdict = _debug.Verdict;
    pub const DebugCallbacks = _debug.Callbacks;
    /// May grow.
    pub const AttachDebuggerError = _debug.AttachError;

    /// Attach a debugger to every interpreter instance of this Engine, from
    /// the next entry into the interpreter on. Returns the session's token;
    /// `error.DebuggerAttached` while another session is attached. Callbacks
    /// run on the guest's thread while the guest is stopped, with less than
    /// 128 KiB of native stack.
    pub const attachDebugger = if (_debug.enabled) attachDebuggerOn else attachDebuggerOff;

    /// End the session `token` names; any other token does nothing. From
    /// inside a call it completes when the outermost call returns, but no
    /// callback begins after this returns.
    pub const detachDebugger = if (_debug.enabled) detachDebuggerOn else detachDebuggerOff;

    // The reads below are for a callback to make, on the guest's thread.
    // Frame 0 is the innermost; frames are counted across instances in call
    // order, and a frame with no module offset is not counted. Their names
    // are not under SemVer (ADR-0240 D7).

    pub const debugFrameCount = if (_debug.enabled) debugFrameCountOn else debugFrameCountOff;
    pub const debugFrame = if (_debug.enabled) debugFrameOn else debugFrameOff;
    /// Local `index` of `frame`: its parameters first, then its declared locals.
    pub const debugLocal = if (_debug.enabled) debugLocalOn else debugLocalOff;
    /// The operand stack of `frame`, bottom first. The interpreter's slots
    /// carry no type: a value of type T is in the low bits.
    pub const debugOperandCount = if (_debug.enabled) debugOperandCountOn else debugOperandCountOff;
    pub const debugOperand = if (_debug.enabled) debugOperandOn else debugOperandOff;
    /// Memory 0 of the instance.
    pub const debugMemory = if (_debug.enabled) debugMemoryOn else debugMemoryOff;
    /// Global `index` in the instance's index space, imports first. Like an
    /// operand, the slot carries no type.
    pub const debugGlobal = if (_debug.enabled) debugGlobalOn else debugGlobalOff;
    /// The bytes the instance's module was made from (ADR-0240 D5).
    pub const debugModuleBytes = if (_debug.enabled) debugModuleBytesOn else debugModuleBytesOff;

    /// An instance a read names: one on the chain, by the id a `DebugSite`
    /// carries, or any interpreter instance the embedder holds.
    pub const DebugInstance = union(enum) {
        id: u64,
        instance: *const Instance,
    };

    fn attachDebuggerOn(self: *Engine, ctx: ?*anyopaque, callbacks: DebugCallbacks) AttachDebuggerError!u64 {
        return _debug.attach(self.c_engine, self.alloc, ctx, callbacks);
    }

    fn detachDebuggerOn(self: *Engine, token: u64) void {
        _debug.detach(self.c_engine, token);
    }

    fn debugFrameCountOn(self: *Engine) u32 {
        const d = self.c_engine.debugger orelse return 0;
        return _debug.frameCount(d);
    }

    fn debugFrameOn(self: *Engine, frame: u32) ?DebugSite {
        const ref = self.debugFrameRef(frame) orelse return null;
        return ref.site();
    }

    fn debugLocalOn(self: *Engine, frame: u32, index: u32) ?_zwasm.Value {
        const ref = self.debugFrameRef(frame) orelse return null;
        const l = ref.local(index) orelse return null;
        return _vc.runtimeToZwasm(l.value, l.type);
    }

    fn debugOperandCountOn(self: *Engine, frame: u32) ?u32 {
        const ref = self.debugFrameRef(frame) orelse return null;
        return @intCast(ref.operands().len);
    }

    fn debugOperandOn(self: *Engine, frame: u32, index: u32) ?u128 {
        const ref = self.debugFrameRef(frame) orelse return null;
        const ops = ref.operands();
        if (index >= ops.len) return null;
        return ops[index].bits128;
    }

    fn debugMemoryOn(self: *Engine, which: DebugInstance) ?[]u8 {
        const rt = self.debugRuntime(which) orelse return null;
        // An imported memory's descriptor is the exporter's, which a grow
        // updates; `rt.memory` is this instance's cached slice of it, which a
        // grow by another instance leaves stale (#832).
        return if (rt.memories.len > 0) rt.memories[0].bytes else rt.memory;
    }

    fn debugGlobalOn(self: *Engine, which: DebugInstance, index: u32) ?u128 {
        const rt = self.debugRuntime(which) orelse return null;
        if (index >= rt.globals.len) return null;
        return rt.globals[index].bits128;
    }

    fn debugModuleBytesOn(self: *Engine, which: DebugInstance) ?[]const u8 {
        return switch (which) {
            .instance => |i| i.handle.module_bytes,
            .id => |id| blk: {
                const rt = self.debugRuntime(which) orelse break :blk null;
                const inst: *const _api_instance.Instance = @ptrCast(@alignCast(rt.instance orelse break :blk null));
                std.debug.assert(inst.id == id);
                break :blk inst.module_bytes;
            },
        };
    }

    fn debugFrameRef(self: *Engine, frame: u32) ?_debug.FrameRef {
        const d = self.c_engine.debugger orelse return null;
        return _debug.frameAt(d, frame);
    }

    fn debugRuntime(self: *Engine, which: DebugInstance) ?*@import("../runtime/runtime.zig").Runtime {
        return switch (which) {
            .instance => |i| i.handle.runtime,
            .id => |id| _debug.runtimeOnChain(self.c_engine.debugger orelse return null, id),
        };
    }

    // The stubs for a build without `-Ddebugger`: an `inline fn` body is
    // analysed only where it is called, so naming the method compiles and
    // calling it fails with this message.
    const off_msg = "zwasm was built without -Ddebugger (ADR-0240)";
    inline fn attachDebuggerOff(_: *Engine, _: ?*anyopaque, _: DebugCallbacks) AttachDebuggerError!u64 {
        @compileError(off_msg);
    }
    inline fn detachDebuggerOff(_: *Engine, _: u64) void {
        @compileError(off_msg);
    }
    inline fn debugFrameCountOff(_: *Engine) u32 {
        @compileError(off_msg);
    }
    inline fn debugFrameOff(_: *Engine, _: u32) ?DebugSite {
        @compileError(off_msg);
    }
    inline fn debugLocalOff(_: *Engine, _: u32, _: u32) ?_zwasm.Value {
        @compileError(off_msg);
    }
    inline fn debugOperandCountOff(_: *Engine, _: u32) ?u32 {
        @compileError(off_msg);
    }
    inline fn debugOperandOff(_: *Engine, _: u32, _: u32) ?u128 {
        @compileError(off_msg);
    }
    inline fn debugMemoryOff(_: *Engine, _: DebugInstance) ?[]u8 {
        @compileError(off_msg);
    }
    inline fn debugGlobalOff(_: *Engine, _: DebugInstance, _: u32) ?u128 {
        @compileError(off_msg);
    }
    inline fn debugModuleBytesOff(_: *Engine, _: DebugInstance) ?[]const u8 {
        @compileError(off_msg);
    }

    /// Convenience factory for a `Linker` bound to this engine's c_store —
    /// `eng.linker()` reads cleaner than `Linker.init(&eng)` and matches
    /// the embedding examples in `docs/zig_api_design.md`. The caller owns
    /// the returned `Linker` (call `.deinit()`).
    pub fn linker(self: *Engine) @import("linker.zig").Linker {
        return @import("linker.zig").Linker.init(self);
    }
};

const testing = std.testing;

test "Engine: every declaration compiles, with or without -Ddebugger (ADR-0240 D12)" {
    // Without the option the debugger's methods are `inline fn` stubs whose
    // body is a `@compileError`; naming them must still compile.
    testing.refAllDecls(Engine);
}

test "Engine.linker(): factory binds a Linker to this engine's c_store" {
    var eng = try Engine.init(testing.allocator, .{});
    defer eng.deinit();
    var lk = eng.linker();
    defer lk.deinit();
    try testing.expectEqual(eng.c_store, lk.c_store);
}
