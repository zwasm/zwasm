//! Comptime host-fn adapter generator per ADR-0109 §3.2 +
//! `docs/zig_api_design.md` §3.2.
//!
//! Given a Zig host-fn signature `fn(*Caller, P1, P2, ...) R`,
//! emit a `HostCall { fn_ptr, ctx }` whose `fn_ptr` is invoked
//! from the dispatch loop when the importing module's `call N`
//! reaches the import slot. The thunk pops Wasm args off the
//! interpreter's operand stack, builds the Zig args tuple
//! (including the `*Caller`), invokes the user fn, and pushes
//! results back on the stack — matching Wasm spec §4.4.6 host
//! call semantics.

const std = @import("std");

const _runtime = @import("../runtime/runtime.zig");
const _value = @import("../runtime/value.zig");
const _zir = @import("../ir/zir.zig");
const _caller = @import("caller.zig");

pub const Caller = _caller.Caller;
const RuntimeValue = _value.Value;

pub const Error = error{
    /// The host-fn signature does not begin with `*Caller`.
    MissingCallerParam,
    /// The host-fn signature uses an unsupported Wasm type.
    UnsupportedHostFnType,
};

/// Holds the user's fn pointer typed against its concrete Sig so
/// the per-Sig thunk can `@call` it via this wrapper. Allocated by
/// `Linker.defineFunc`; lifetime tied to the Linker.
pub fn HostFnCtx(comptime Sig: type) type {
    return struct {
        user_fn: *const Sig,
        /// Opaque host context surfaced to the user fn via `Caller.data`
        /// (set by `Linker.defineFuncCtx`; null for `defineFunc`).
        host_data: ?*anyopaque = null,
        err_map: ?HostErrorMap = null,
        /// A canon built-in the Canonical ABI runs while `may_leave` is false
        /// (`resource.rep`, `context.get`, `context.set`): it does not leave
        /// the instance, so `inLowering` does not refuse it.
        stays_in_instance: bool = false,
    };
}

/// Renames the user fn's error before `hostFnError` sees it; null for a facade
/// host fn. Set through `linker.defineFuncCtxMapped` / `defineFuncRawMapped`.
pub const HostErrorMap = *const fn (anyerror) anyerror;

/// How many runs of guest code the host made to lower or lift a value are
/// active on this thread: a `cabi_realloc` or a post-return. Component Model,
/// Canonical ABI: the instance's `may_leave` is false while they run, so a host
/// call made below one of them traps. Per thread because execution is
/// synchronous (no fibers): every guest frame on this thread above a raised
/// counter descends from that run, whatever core instance or component it
/// passes through. Async callbacks and resource destructors are not such runs
/// and keep calling imports.
threadlocal var lowering_depth: u32 = 0;

/// Raise the counter for the guest code the host is about to run; pair with
/// `leaveLowering` on every exit (`defer`).
pub fn enterLowering() void {
    lowering_depth += 1;
}

pub fn leaveLowering() void {
    std.debug.assert(lowering_depth > 0);
    lowering_depth -= 1;
}

/// True while a `cabi_realloc` or a post-return runs on this thread.
pub fn inLowering() bool {
    return lowering_depth != 0;
}

/// Comptime-emitted thunk for a given host-fn signature. Returns
/// the function pointer compatible with `runtime.HostCall.fn_ptr`.
pub fn thunkFor(comptime Sig: type) *const fn (*_runtime.Runtime, *anyopaque) anyerror!void {
    const fn_info = @typeInfo(Sig).@"fn";
    if (fn_info.param_types.len == 0 or (fn_info.param_types[0] orelse return undefined) != *Caller) {
        // Caught at comptime when defineFunc validates; this guard
        // keeps the generated thunk well-formed in any path.
        @compileError("host fn must take *Caller as its first parameter");
    }
    return struct {
        fn t(rt: *_runtime.Runtime, ctx: *anyopaque) anyerror!void {
            const wrapper: *HostFnCtx(Sig) = @ptrCast(@alignCast(ctx));
            if (inLowering() and !wrapper.stays_in_instance) return error.HostTrap;

            // Pop Wasm-typed params in reverse — last pushed is on top.
            // params[0] is *Caller, supplied separately.
            const ArgsT = std.meta.ArgsTuple(Sig);
            var args: ArgsT = undefined;
            comptime var i: comptime_int = fn_info.param_types.len;
            inline while (i > 1) {
                i -= 1;
                const PT = fn_info.param_types[i].?;
                const v = rt.popOperand();
                args[i] = runtimeToZig(PT, v);
            }
            var caller: Caller = .{ .rt = rt, .host_data = wrapper.host_data };
            args[0] = &caller;

            const ret = @call(.auto, wrapper.user_fn, args);

            const Ret = fn_info.return_type.?;
            if (Ret == void) return;
            switch (@typeInfo(Ret)) {
                .error_union => |eu| {
                    const ok = ret catch |err| return hostFnError(if (wrapper.err_map) |m| m(err) else err);
                    try pushResult(rt, eu.payload, ok);
                },
                else => try pushResult(rt, Ret, ret),
            }
        }
    }.t;
}

/// A RUNTIME-arity host fn: receives the popped operands as a `[]const Value`
/// and writes its results into `results`. Unlike the comptime `thunkFor` path
/// (one generated thunk per Zig arity), ONE `rawThunk` serves every arity — the
/// arity travels in `RawHostFnCtx`, not the Zig fn type. This collapses the
/// per-arity cross-component boundary trampolines (D-305).
pub const RawHostFn = *const fn (caller: *Caller, args: []const RuntimeValue, results: []RuntimeValue) anyerror!void;

/// Context for a `rawThunk`-dispatched host fn: the user fn, its opaque host
/// data, and the flattened core arity. Allocated by `Linker.defineFuncRaw`;
/// lifetime tied to the Linker (same contract as `HostFnCtx`).
pub const RawHostFnCtx = struct {
    user_fn: RawHostFn,
    host_data: ?*anyopaque = null,
    err_map: ?HostErrorMap = null,
    n_params: usize,
    n_results: usize,
};

/// Max flattened core words a `defineFuncRaw` host fn may take or return.
/// Cross-component boundary funcs flatten to a small number of i32 words; 32 is
/// well clear of any realistic flat-scalar arity. Asserted in `rawThunk`.
pub const raw_max_words = 32;

/// Runtime-arity thunk: pop `n_params` operands into a Value buffer (reverse —
/// last pushed is on top), invoke the user fn with the args + a results buffer,
/// push the results. The single thunk every `defineFuncRaw` host fn shares.
pub fn rawThunk(rt: *_runtime.Runtime, ctx: *anyopaque) anyerror!void {
    const wrapper: *RawHostFnCtx = @ptrCast(@alignCast(ctx));
    if (inLowering()) return error.HostTrap;
    std.debug.assert(wrapper.n_params <= raw_max_words and wrapper.n_results <= raw_max_words);
    var args_buf: [raw_max_words]RuntimeValue = undefined;
    var results_buf: [raw_max_words]RuntimeValue = undefined;
    var i: usize = wrapper.n_params;
    while (i > 0) {
        i -= 1;
        args_buf[i] = rt.popOperand();
    }
    var caller: Caller = .{ .rt = rt, .host_data = wrapper.host_data };
    wrapper.user_fn(&caller, args_buf[0..wrapper.n_params], results_buf[0..wrapper.n_results]) catch |err|
        return hostFnError(if (wrapper.err_map) |m| m(err) else err);
    for (results_buf[0..wrapper.n_results]) |rv| try rt.pushOperand(rv);
}

/// The names a host fn's error may keep: a guest trap, or a WASI exit's clean unwind.
const HostFnError = _runtime.Trap || error{ProcExit};

/// The error a host fn's failure unwinds the guest with. The user's error set is
/// open, the dispatch loop's is closed (`instance.zig`'s `mapDispatchErr` panics
/// on a name it does not know), so any name outside `HostFnError` becomes `HostTrap`
/// here — what the C `hostFuncThunk` returns for a callback's trap.
fn hostFnError(err: anyerror) HostFnError {
    inline for (@typeInfo(HostFnError).error_set.error_names.?) |e_name| {
        const named = @field(HostFnError, e_name);
        if (err == named) return named;
    }
    return error.HostTrap;
}

fn pushResult(rt: *_runtime.Runtime, comptime Ret: type, ret: Ret) !void {
    if (Ret == void) return;
    switch (@typeInfo(Ret)) {
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |f_name, f_type| {
                try rt.pushOperand(zigToRuntime(f_type, @field(ret, f_name)));
            }
        },
        else => try rt.pushOperand(zigToRuntime(Ret, ret)),
    }
}

fn runtimeToZig(comptime T: type, v: RuntimeValue) T {
    return switch (T) {
        i32 => v.i32,
        u32 => v.u32,
        i64 => v.i64,
        u64 => v.u64,
        f32 => @bitCast(@as(u32, @truncate(v.bits64))),
        f64 => @bitCast(v.bits64),
        else => @compileError("host fn: unsupported param type " ++ @typeName(T)),
    };
}

fn zigToRuntime(comptime T: type, v: T) RuntimeValue {
    return switch (T) {
        i32 => .{ .i32 = v },
        u32 => .{ .u32 = v },
        i64 => .{ .i64 = v },
        u64 => .{ .u64 = v },
        f32 => .{ .bits128 = @as(u128, @bitCast(@as(u32, @bitCast(v)))) },
        f64 => .{ .bits128 = @as(u128, @bitCast(@as(u64, @bitCast(v)))) },
        else => @compileError("host fn: unsupported result type " ++ @typeName(T)),
    };
}

/// Comptime-derived Wasm signature for the user's Zig fn type.
/// Used by the Linker's runtime-side type-match check at
/// `instantiate` time.
pub fn signatureOf(comptime Sig: type) struct { params: []const _zir.ValType, results: []const _zir.ValType } {
    const fn_info = @typeInfo(Sig).@"fn";
    comptime var params_buf: [fn_info.param_types.len]_zir.ValType = undefined;
    comptime var n_params: usize = 0;
    inline for (fn_info.param_types, 0..) |p_type, idx| {
        if (idx == 0) continue; // Skip *Caller.
        const PT = p_type orelse @compileError("host fn: anytype params unsupported");
        params_buf[n_params] = zigTypeToValType(PT);
        n_params += 1;
    }
    const params_final: [n_params]_zir.ValType = params_buf[0..n_params].*;

    const Ret = fn_info.return_type orelse @compileError("host fn: must declare return type (use void)");
    const RetPayload = switch (@typeInfo(Ret)) {
        .error_union => |eu| eu.payload,
        else => Ret,
    };
    const results_final = comptime if (RetPayload == void) blk: {
        const empty: [0]_zir.ValType = .{};
        break :blk empty;
    } else switch (@typeInfo(RetPayload)) {
        .@"struct" => |s| blk: {
            var rs: [s.field_names.len]_zir.ValType = undefined;
            for (s.field_types, 0..) |f_type, idx| rs[idx] = zigTypeToValType(f_type);
            break :blk rs;
        },
        else => blk: {
            const r: [1]_zir.ValType = .{zigTypeToValType(RetPayload)};
            break :blk r;
        },
    };

    return .{
        .params = &params_final,
        .results = &results_final,
    };
}

fn zigTypeToValType(comptime T: type) _zir.ValType {
    return switch (T) {
        i32, u32 => .i32,
        i64, u64 => .i64,
        f32 => .f32,
        f64 => .f64,
        else => @compileError("host fn: type not representable in Wasm: " ++ @typeName(T)),
    };
}
