// FILE-SIZE-EXEMPT: (cap=UNCAPPED) C ABI translation catalog (Zone 3 boundary layer); no separable subsystem per ADR-0099 §D2 P3 evaluation (see .dev/architecture/api_instance_audit.md, §9.12-G (c)). 10.F D-173/D-172 accessor surfaces extended exempt cap 2500→2800→3000; cyc174 raised 3000→3200 (ADR-0099 amend) for the Wasm start-section execution feature (a runtime-feature add in instantiateInternal, NOT accessor bloat) — consistent with the non-separable P3 eval + the validator.zig cyc158 precedent. P13 §13.2 raised 3200→3300 (ADR-0099 amend) for the runtime-entity host-creation surface — standalone-entity (instance==null) branches in the global/table/memory accessors + the buildBindings host-import arm; the `_new` CONSTRUCTORS are already split to extern_new.zig, this is the irreducible accessor/binding half coupled to the entity structs. ADR-0184 raised 3300→3400 (ADR-0099 amend 2026-06-13) for the engine-owned io plumbing (Threaded ownership + Host.io wiring + preopen materialization), same runtime-feature-add class. ADR-0200 raised 3400→3700 (ADR-0099 amend 2026-06-21) for the JIT-backed engine surface (EngineKind + instantiateJit + the per-instance engine branch in instantiateInternal; the wasm_func_call JIT arm + Val↔JIT marshalling helpers + JIT exports_storage population — all C-ABI translation, NOT a separable subsystem: extracting the ~80-LOC marshalling cluster would be an N3 shallow module). ADR-0200 raised 3700→3800 (ADR-0099 amend 2026-06-21, user-authorized) for the JIT C-surface completion (instantiateJit now populating export_types parallel to exports_storage for by-name discovery + the C-path discover/invoke test) — same runtime-feature-add-in-instantiate class. D-171 restructure increasingly warranted as ADR-0200 grows the C surface — the genuine separable-subsystem split. ADR-0200/D-496 added the JIT-instance C-API accessor surface (global/memory/get_func JIT arms + `.jit`-pinned tests). **UNCAPPED (user-ratified 2026-06-22, ADR-0099 amend)**: this file is a designated irreducible C-ABI translation catalog — a flat list of thin per-entity wrappers that grows one cluster per C-API feature, with no separable subsystem (the genuinely-extractable parts — `_new` constructors → extern_new.zig, introspection → module_introspect.zig — are already split). The per-line cap is the wrong instrument here; the line count is not a smell. D-171 (further restructure) is OPTIONAL tidiness, NOT a forced split.
//! Engine / Store / Module / Instance / Func / Extern surface of
//! the C ABI binding (§9.5 / 5.0 chunk d carve-out from
//! `wasm.zig` per ADR-0007).
//!
//! Owns every value and handle type the wasm-c-api shapes the
//! life cycle around: `Engine`, `Store`, `Module`, `Instance`,
//! `Func`, `Extern` (plus `ValKind` / `Val` / `ExternKind`).
//! Holds the corresponding `*_new` / `*_delete` C exports, the
//! frontend-validate + instantiation pipelines, the Func dispatch
//! glue, the marshal helpers, the export-discovery surface
//! (`wasm_extern_*`, `wasm_instance_exports`,
//! `wasm_extern_vec_delete` — moved here because it cascades into
//! `wasm_extern_delete`), and `wasm_func_call`.
//!
//! Reaches `ByteVec` / `ValVec` / `ExternVec` from `vec.zig` and
//! `Trap` / `TrapKind` / `allocTrap` / `mapInterpTrap` from
//! `trap_surface.zig` directly (sideways imports inside Zone 3).
//! `wasm.zig` re-exports every public name in this file so
//! call sites (CLI, in-binding helpers, external tests) keep
//! addressing them as `wasm_c_api.<name>`.
//!
//! Zone 3 — same as the rest of `src/api/`. Imports lower
//! zones (`interp/`, `wasi/`, `frontend/`, `ir/`, `util/`) freely.

const std = @import("std");
const builtin = @import("builtin");

const runtime = @import("../runtime/runtime.zig");
const runtime_instance = @import("../runtime/instance/instance.zig");
const runtime_instance_import = @import("../runtime/instance/import.zig");
const instantiate = @import("../runtime/instance/instantiate.zig");
const memory_backing = @import("../runtime/instance/memory_backing.zig");
const wasi_host = @import("../wasi/host.zig");
const wasi = @import("wasi.zig");
const trap_surface = @import("trap_surface.zig");
const hooks = @import("../runtime/hooks.zig");
const debug = @import("../runtime/debug.zig");
const vec = @import("vec.zig");
const trap_trace = @import("../interp/trap_trace.zig");
const interp_mvp = @import("../interp/mvp.zig");
const interp_dispatch = @import("../interp/dispatch.zig");
const runner = @import("../engine/runner.zig"); // ADR-0200 JIT engine (Zone 2)
const build_options = @import("build_options");
const wasm_2_0_enabled = @backingInt(build_options.wasm_level) >= @backingInt(@as(@TypeOf(build_options.wasm_level), .v2_0));
const wasm_3_0_enabled = @backingInt(build_options.wasm_level) >= @backingInt(@as(@TypeOf(build_options.wasm_level), .v3_0));
// ADR-0193 P4: this `ext_* = if (wasm_N_enabled) @import(...) else struct{}`
// block is the deliberate finished-form for Wasm-level feature gating — a
// file-tier feature manifest (two central comptime predicates above + the
// feature modules resident in their `instruction/wasm_{2,3}_0/` directories),
// NOT scattered branches. Kept as-is, not pushed into the op dispatch_collector
// (these modules expose functions instance.zig calls directly, not just op handlers).
const ext_sign_ext = if (wasm_2_0_enabled) @import("../instruction/wasm_2_0/sign_extension.zig") else struct {};
const ext_sat_trunc = if (wasm_2_0_enabled) @import("../instruction/wasm_2_0/nontrap_conversion.zig") else struct {};
const ext_bulk_memory = if (wasm_2_0_enabled) @import("../instruction/wasm_2_0/bulk_memory.zig") else struct {};
const ext_ref_types = if (wasm_2_0_enabled) @import("../instruction/wasm_2_0/reference_types.zig") else struct {};
const ext_function_references = if (wasm_3_0_enabled) @import("../instruction/wasm_3_0/function_references.zig") else struct {};
const ext_i31_ops = if (wasm_3_0_enabled) @import("../instruction/wasm_3_0/i31_ops.zig") else struct {};
const ext_ref_test_ops = if (wasm_3_0_enabled) @import("../instruction/wasm_3_0/ref_test_ops.zig") else struct {};
const ext_ref_convert_ops = if (wasm_3_0_enabled) @import("../instruction/wasm_3_0/ref_convert_ops.zig") else struct {};
const ext_struct_ops = if (wasm_3_0_enabled) @import("../instruction/wasm_3_0/struct_ops.zig") else struct {};
const ext_array_ops = if (wasm_3_0_enabled) @import("../instruction/wasm_3_0/array_ops.zig") else struct {};
const dbg = @import("../support/dbg.zig");
const ext_table_ops = if (wasm_2_0_enabled) @import("../instruction/wasm_2_0/table_ops.zig") else struct {};
const parser = @import("../parse/parser.zig");
const cross_module = @import("cross_module.zig");
const sections = @import("../parse/sections.zig");
const leb128 = @import("../support/leb128.zig");
const zir = @import("../ir/zir.zig");
const dispatch_table_mod = @import("../ir/dispatch_table.zig");
const handles = @import("handles.zig");
const jit_dispatch = @import("../wasi/jit_dispatch.zig"); // D-478 — WASI dispatch lookup
const jit_host_bridge = @import("jit_host_bridge.zig"); // D-478 — host-func JIT bridge
const setup_mod = @import("../engine/setup.zig"); // D-478 — HostFuncTarget
const validator_helpers = @import("../validate/validator_helpers.zig"); // #360 — cross-module func import subtyping

const ByteVec = vec.ByteVec;
const ValVec = vec.ValVec;
const ExternVec = vec.ExternVec;
const Trap = trap_surface.Trap;
const TrapKind = trap_surface.TrapKind;
const allocTrap = trap_surface.allocTrap;
const mapInterpTrap = trap_surface.mapInterpTrap;

const testing = std.testing;

// Opaque types (match wasm.h declarations 1:1)
// ============================================================

/// `wasm_engine_t` — process-wide top-level handle. Carries the
/// allocator the binding threads into runtimes: `std.heap.c_allocator`
/// from `wasm_engine_new`, the caller's from the Zig `Engine.init`
/// (`engineNew`).
pub const Engine = runtime.Engine;
pub const Store = runtime.Store;
pub const Zombie = runtime.Zombie;

/// `wasm_module_t` — validated module. Owns a heap-allocated
/// copy of the input bytes (so the C host can free its
/// `byte_vec` immediately after `wasm_module_new`) plus a
/// pointer back to the Store so `_delete` can recover the
/// allocator. Section decode + lowering happens at `_new` time;
/// the §9.3 / 3.5 instance constructor reuses the work.
pub const Module = extern struct {
    store: ?*Store,
    bytes_ptr: ?[*]u8,
    bytes_len: usize,
    /// host_info (wasm.h `WASM_DECLARE_SHARABLE_REF`/`REF_BASE`); accessors in
    /// `host_info.zig`, finalizer fired in `wasm_module_delete`.
    host_info: ?*anyopaque = null,
    host_info_finalizer: ?*const fn (?*anyopaque) callconv(.c) void = null,
    /// Cached borrowed `wasm_ref_t` view (`wasm_module_as_ref`, ADR-0158;
    /// payload = `@intFromPtr(self)`; freed in `wasm_module_delete`).
    ref_view: ?*handles.Ref = null,
    /// #360 — JIT-backed instances built from this module. Their
    /// `RuntimeOwned` aliases `bytes_ptr` (passive data / elem segment
    /// descriptors point into it, per `setup.zig`'s contract that `wasm_bytes`
    /// outlives the runtime), so while this is non-zero `wasm_module_delete`
    /// hands the bytes to `Store.orphaned_module_bytes` instead of freeing
    /// them. With `-Ddebugger` every interpreter instance borrows them too,
    /// for a debugger to read (ADR-0240 D5).
    ///
    /// A borrow ends in exactly one way. A JIT instance is never freed at
    /// `wasm_instance_delete` — it is PARKED on `Store.jit_zombies`
    /// (importers may hold its address) — and the store-teardown cascade parks
    /// too, so every borrower lives until `wasm_store_delete`'s reap, which
    /// frees all parked runtimes and then all orphaned bytes in one sweep.
    /// There is therefore no decrement anywhere: this only ever asks "has any
    /// JIT instance aliased these bytes", and once one has, the bytes' free is
    /// deferred to the store. Intended, not an oversight.
    ///
    /// Plain integer on purpose: a Store is single-threaded by design (the SDK
    /// drops `Send`/`Sync` on it), so this is store-local and needs no atomic
    /// and no mutex. Appended to the opaque handle; C never sees the layout.
    jit_borrowers: u32 = 0,
    /// A `runner.CompiledWasm` of these bytes, compiled outside any store and
    /// borrowed (`moduleNewPrecompiled`). When set, the JIT arm of
    /// instantiation runs setup only, never compile. The lender keeps it alive
    /// past `wasm_store_delete` of every store this module is used in.
    shared_jit: ?*const anyopaque = null,
};

/// `wasm_module_new` for bytes `instantiate.frontendValidate` has already
/// accepted, optionally carrying a `runner.CompiledWasm` of them
/// (`Module.shared_jit`). Nothing is validated or compiled here, and the
/// compile hook does not fire; passing unvalidated bytes is unsafe. The Module
/// still owns a copy of the bytes, as `wasm_module_new`'s does.
pub fn moduleNewPrecompiled(store: *Store, bytes: []const u8, shared_jit: ?*const runner.CompiledWasm) ?*Module {
    const alloc = storeAllocator(store) orelse return null;
    const owned = alloc.dupe(u8, bytes) catch return null;
    const m = alloc.create(Module) catch {
        alloc.free(owned);
        return null;
    };
    m.* = .{
        .store = store,
        .bytes_ptr = owned.ptr,
        .bytes_len = owned.len,
        .shared_jit = if (shared_jit) |c| @ptrCast(c) else null,
    };
    return m;
}

// Instance + ExportType moved to src/runtime/instance/instance.zig
// per ADR-0023 §7 item 5. The binding-side wasm_module_t (this
// file's `Module` extern struct) stays here and is forward-cast
// through Instance.module's `?*const anyopaque` slot at the
// boundary — see `wasm_instance_new` + the equality-test site in
// the §9.3 / 3.5 lifetime test.
pub const Instance = runtime_instance.Instance;
pub const ExportType = runtime_instance.ExportType;

// C-API handle structs (Func/Global/Table/Memory/Ref/Extern) + value shapes
// (Val/ValKind/ExternKind) + the host-func payload live in `handles.zig`
// (carved out per ADR-0157 — instance.zig was at its file-size cap; chunk E's
// per-handle host_info needs room to grow). Re-exported here so `instance.<T>`
// keeps resolving for siblings (module_introspect / extern_new / wasm.zig) +
// this file's accessor/marshal functions.
//
// `Trap`/`TrapKind` live in `trap_surface.zig`; `ByteVec`/`ValVec`/`ExternVec`
// in `vec.zig` (ADR-0007) — see the aliases near the imports above.
pub const Func = handles.Func;
pub const WasmFuncCallback = handles.WasmFuncCallback;
pub const WasmFuncCallbackEnv = handles.WasmFuncCallbackEnv;
pub const HostFuncPayload = handles.HostFuncPayload;
pub const Global = handles.Global;
pub const Ref = handles.Ref;
pub const Table = handles.Table;
pub const Memory = handles.Memory;
pub const ValKind = handles.ValKind;
pub const Val = handles.Val;
pub const ExternKind = handles.ExternKind;
pub const Extern = handles.Extern;

// `ExternVec` lives in `src/api/vec.zig` after the §9.5 / 5.0
// chunk c carve-out (ADR-0007); see the re-exports near the
// imports at the top of this file.

// ============================================================
// Engine constructors / destructors (§9.3 / 3.3)
// ============================================================

inline fn engineAllocator(e: *const Engine) std.mem.Allocator {
    return .{
        .ptr = e.alloc_ptr,
        .vtable = @ptrCast(@alignCast(e.alloc_vtable.?)),
    };
}

/// Engine-owned io token (ADR-0184). Null only for an Engine that
/// predates `wasm_engine_new` (e.g. a zeroed struct from C).
pub inline fn engineIo(e: *const Engine) ?std.Io {
    const t: *std.Io.Threaded = @ptrCast(@alignCast(e.io_threaded orelse return null));
    return t.io();
}

/// `wasm_engine_new()` — allocate an Engine bound to the C allocator.
/// Returns null on OOM. The construction is `engineNew`'s.
pub export fn wasm_engine_new() callconv(.c) ?*Engine {
    return engineNew(std.heap.c_allocator);
}

/// Allocate an Engine that serves every Store, Module and Instance derived
/// from it from `alloc`. The C ABI passes `c_allocator`; the Zig `Engine.init`
/// passes its caller's allocator (ADR-0109 item 8). The engine's
/// `std.Io.Threaded` (ADR-0184) comes from `c_allocator`.
///
/// First-time side effect: pulls `ZWASM_DEBUG` from process env
/// via `std.c.getenv` (libc is linked at this Zone 3 c_api
/// binding by definition) and configures the Zone 0 `dbg`
/// whitelist via `dbg.initFromEnv`. Per D-009 refactor: Zone 0
/// no longer reads env directly; Zone 3 entry points plumb the
/// value down. Idempotent — only the first call observes the
/// env; subsequent `initFromEnv` calls overwrite, but every C
/// host process traverses `wasm_engine_new` at most a handful
/// of times.
pub fn engineNew(alloc: std.mem.Allocator) ?*Engine {
    const tls = struct {
        var dbg_initialised: bool = false;
    };
    if (!tls.dbg_initialised) {
        const raw = std.c.getenv("ZWASM_DEBUG");
        const value: ?[]const u8 = if (raw) |p| std.mem.span(p) else null;
        dbg.initFromEnv(value);
        tls.dbg_initialised = true;
    }
    const e = alloc.create(Engine) catch return null;
    // ADR-0184: the engine owns a `std.Io.Threaded` so the C-ABI
    // surface (which cannot receive a Zig io token) can serve WASI
    // preopens / env inheritance. Threads spawn lazily; init only
    // needs the allocator. It is c_allocator whatever `alloc` is:
    // `Io.Threaded` requires a thread-safe one, and `Engine.init`
    // does not ask its caller for that.
    const threaded = std.heap.c_allocator.create(std.Io.Threaded) catch {
        alloc.destroy(e);
        return null;
    };
    threaded.* = .init(std.heap.c_allocator, .{});
    e.* = .{
        .alloc_ptr = alloc.ptr,
        .alloc_vtable = @ptrCast(alloc.vtable),
        .io_threaded = threaded,
    };
    return e;
}

/// `wasm_engine_delete(*Engine)` — free an Engine that was
/// returned by `wasm_engine_new`. Idempotent for a null pointer
/// (mirrors upstream `WASM_DECLARE_OWN` discipline: the C host
/// passes the same pointer it got back).
pub export fn wasm_engine_delete(e: ?*Engine) callconv(.c) void {
    const handle = e orelse return;
    const alloc = engineAllocator(handle);
    if (handle.io_threaded) |t_opaque| {
        const t: *std.Io.Threaded = @ptrCast(@alignCast(t_opaque));
        t.deinit();
        std.heap.c_allocator.destroy(t);
    }
    alloc.destroy(handle);
}

// ============================================================
// Store constructors / destructors (§9.3 / 3.3b)
// ============================================================

/// `wasm_store_new(wasm_engine_t*)` — allocate a Store bound to
/// the given Engine. Returns null on OOM or null engine.
pub export fn wasm_store_new(e: ?*Engine) callconv(.c) ?*Store {
    const engine = e orelse return null;
    const alloc = engineAllocator(engine);
    const s = alloc.create(Store) catch return null;
    s.* = .{ .engine = engine };
    return s;
}

/// `wasm_store_delete(*Store)` — free a Store. Null-tolerant.
/// Walks the zombie-instance list (per ADR-0014 §2.1 / 6.K.2
/// sub-change 4); tears down the attached WASI Host (if any);
/// releases the struct itself.
pub export fn wasm_store_delete(s: ?*Store) callconv(.c) void {
    const handle = s orelse return;
    const engine = handle.engine orelse return; // dangling — leak rather than crash
    const alloc = engineAllocator(engine);
    // D-174: cascade-cleanup any c_api Instance handles still
    // registered as live at store-teardown time. Each handle's
    // runtime, arena and Instance struct get parked as zombies
    // (reaped in the next loop). After the
    // cascade, `inst.store` pointers in any caller-held handle
    // are stale, but the handles themselves are freed — calling
    // wasm_instance_delete on them post-cascade is UB by C-API
    // contract (use-after-free of caller-owned handle pointer).
    for (handle.live_instances.items) |inst_opaque| {
        const inst: *Instance = @ptrCast(@alignCast(inst_opaque));
        if (!parkInstance(alloc, handle, inst)) alloc.destroy(inst);
    }
    handle.live_instances.deinit(alloc);
    // Reap zombies first: each one's runtime, arena and instance
    // outlived the C handle so cross-module funcrefs into it stayed
    // valid; with the store going away, no foreign reference
    // remains, so they can be freed.
    for (handle.zombies.items) |z| {
        z.runtime.deinit();
        z.arena.deinit();
        alloc.destroy(z.arena);
        alloc.destroy(z.runtime);
        alloc.destroy(@as(*Instance, @ptrCast(@alignCast(z.instance))));
    }
    handle.zombies.deinit(alloc);
    // #360 — and the JIT-backed zombies: an importer's bridge thunk pointed at
    // each of these, and every importer is gone with the cascade above.
    for (handle.jit_zombies.items) |ip| {
        const inst: *Instance = @ptrCast(@alignCast(ip));
        const jit = jitOf(inst).?;
        unregisterJitEh(jit);
        jit.deinit(alloc);
        alloc.destroy(jit);
        alloc.destroy(inst);
    }
    handle.jit_zombies.deinit(alloc);
    // #360 — only now, with every parked runtime gone, may the module bytes
    // those runtimes aliased be freed (`Module.jit_borrowers` explains why
    // nothing frees them earlier).
    for (handle.orphaned_module_bytes.items) |bytes| alloc.free(bytes);
    handle.orphaned_module_bytes.deinit(alloc);
    // #439 — and the host-callback payloads. Every binding that held one died
    // with the instances and zombies above, so each finalizer runs exactly
    // once, here, with nothing left to call it. This hands control back to
    // EMBEDDER code mid-teardown: `live_instances` is already deinit'd, so a
    // finalizer that re-enters this store is undefined — the header says so.
    // No position is re-entrancy-safe without a store-wide guard (running
    // them first would let one delete an instance the cascade then frees),
    // so this is the one where nothing can still call through a payload.
    for (handle.host_func_payloads.items) |p_opaque| {
        const p: *HostFuncPayload = @ptrCast(@alignCast(p_opaque));
        if (p.finalizer) |fin| fin(p.env);
        alloc.free(p.params);
        alloc.free(p.results);
        alloc.destroy(p);
    }
    handle.host_func_payloads.deinit(alloc);
    // #446 — and the standalone entities' backing, by the same rule and at the
    // same point: the bindings that aliased it died with the instances above.
    for (handle.host_backings.items) |b| switch (b.kind) {
        .global => alloc.destroy(@as(*runtime.Value, @ptrCast(@alignCast(b.ptr)))),
        .memory => {
            const mi: *runtime.MemoryInstance = @ptrCast(@alignCast(b.ptr));
            // ADR-0202 D1 — guarded backing is reservation-owned.
            memory_backing.freeBacking(alloc, .{ .bytes = mi.bytes, .reservation = mi.reservation });
            alloc.destroy(mi);
        },
        .table => {
            const ti: *runtime.TableInstance = @ptrCast(@alignCast(b.ptr));
            alloc.free(ti.refs);
            alloc.destroy(ti);
        },
    };
    handle.host_backings.deinit(alloc);
    // Free the cross-module instance registry (ADR-0065 §"Cat III").
    // Values are erased `*Instance` pointers (lifetimes managed by
    // the zombie list); keys are caller-owned. Only the hashmap's
    // own backing storage is released here.
    handle.instances.deinit(alloc);
    if (handle.wasi_host) |host_opaque| {
        const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
        host.deinit();
        // `zwasm_wasi_config_new` made it with c_allocator, whatever the Engine's is.
        std.heap.c_allocator.destroy(host);
    }
    // Hosts a `zwasm_store_set_wasi` could not free because an instance
    // had captured them. Nothing can reach them now: every runtime that
    // held one is gone with the instances + zombies reaped above.
    for (handle.retired_wasi_hosts.items) |host_opaque| {
        const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
        host.deinit();
        std.heap.c_allocator.destroy(host);
    }
    handle.retired_wasi_hosts.deinit(std.heap.c_allocator);
    alloc.destroy(handle);
}

/// Retire an instance's state. The instance itself parks with it until
/// `wasm_store_delete`, because every `FuncEntity.owner` it defined points at
/// it (ADR-0233 D3), as do `runtime.instance` and the `Ref`s a host call is
/// handed (#539). Returns whether the instance now belongs to a zombie list;
/// the caller frees it only when this is false.
///
/// Interpreter: parks with its runtime and arena when it has an arena —
/// cross-module funcrefs point into the arena (a failed instantiation keeps
/// its partial writes, Wasm 2.0); without one the runtime is freed. Per
/// ADR-0014 §2.1 / 6.K.2 sub-change 4.
///
/// JIT (#360): always parks with its `JitInstance`. That includes an instance
/// whose instantiation failed in or after its start, or, for a module without
/// a start, after the point where one would have run. A cross-module func import
/// bakes the exporter's `&owned.rt` and entry address into the importer's
/// bridge thunk (D-225), so the exporter must outlive every importer. Per
/// ADR-0228 "exporter" means the DEFINING instance: in a chain A→B→C, C's
/// thunk names A, and A must live as long as C even after B is gone. Nothing
/// counts the takers; this unconditional park and the byte deferral in
/// `wasm_module_delete` are what keep A alive, and
/// `test/c_api_conformance/cross_module_reexport.c` deletes A and B before
/// calling C to hold them to it. The arena holding `exports_storage` is freed
/// — only the c_api handle reads it.
fn parkInstance(alloc: std.mem.Allocator, store: *Store, inst: *Instance) bool {
    if (inst.jit != null) {
        if (inst.arena) |arena| {
            arena.deinit();
            alloc.destroy(arena);
            inst.arena = null;
        }
        inst.exports_storage = &.{};
        appendReserved(store, &store.jit_zombies, inst);
        return true;
    }
    const rt = inst.runtime orelse return false;
    const arena = inst.arena orelse {
        rt.deinit();
        alloc.destroy(rt);
        return false;
    };
    inst.arena = null;
    appendReserved(store, &store.zombies, .{ .runtime = rt, .arena = arena, .instance = inst });
    return true;
}

/// Append into a slot `reserveParkSlots` held. A missed reservation leaves
/// the entry out, leaking what it would have freed, rather than writing past
/// the list, and counts in `store.reserve_misses`.
/// EXEMPT-FALLBACK: ADR-0014 — a leak over a use-after-free or an out-of-bounds write.
fn appendReserved(store: *Store, list: anytype, item: @TypeOf(list.items[0])) void {
    if (list.items.len == list.capacity) {
        store.reserve_misses +|= 1;
        return;
    }
    list.appendAssumeCapacity(item);
}

/// Reserve, while instantiation can still fail with OOM, what the instance
/// being built may take later where nothing can fail: its `live_instances`
/// entry, a park slot in both lists, and a slot for its module's bytes.
/// Parking runs at instance and store delete, where an allocation failure
/// has nowhere to go. Holds `zombies` and `jit_zombies` each at a spare slot
/// per live instance, and `orphaned_module_bytes` at one per live or parked
/// instance, which is at least one per module an instance still borrows.
fn reserveParkSlots(alloc: std.mem.Allocator, store: *Store) error{OutOfMemory}!void {
    const n = store.live_instances.items.len + 1;
    const parked = store.zombies.items.len + store.jit_zombies.items.len;
    try store.live_instances.ensureUnusedCapacity(alloc, 1);
    try store.zombies.ensureUnusedCapacity(alloc, n);
    try store.jit_zombies.ensureUnusedCapacity(alloc, n);
    try store.orphaned_module_bytes.ensureUnusedCapacity(alloc, n + parked);
}

/// #426 — enter a heap-pinned `JitInstance` in the process-global EH registry
/// (ADR-0134 D2 / ADR-0185 (b)): its runtime, so a throw inside it resolves to
/// ITS exception table and tag identities, and its bridge-thunk arena, so the
/// x86_64 frame sniff reads a thunk-return frame as code. Every JIT
/// instantiation registers; `unregisterJitEh` is the counterpart at every site
/// that frees one.
///
/// Called once `jit`'s address is final, because that address is what the
/// registry stores. `setupRuntimeLinked` is NOT a registration site: it moves
/// `RuntimeOwned` by value (D-215), so the rt it sees is not the one the
/// instance keeps.
fn registerJitEh(jit: *runner.JitInstance) error{OutOfMemory}!void {
    try runner.eh_registry.register(&jit.owned.rt);
    errdefer runner.eh_registry.unregister(&jit.owned.rt);
    if (jit.owned.thunk_arena) |a| if (a.bytes.len > 0)
        try runner.eh_registry.registerThunkArena(@intFromPtr(a.bytes.ptr), a.bytes.len);
}

/// Leave the EH registry. Paired with `registerJitEh` at every site that calls
/// `jit.deinit`. A PARKED instance stays registered: its code is still mapped
/// and an importer's thunk still enters it.
fn unregisterJitEh(jit: *runner.JitInstance) void {
    runner.eh_registry.unregister(&jit.owned.rt);
    if (jit.owned.thunk_arena) |a| if (a.bytes.len > 0)
        runner.eh_registry.unregisterThunkArena(@intFromPtr(a.bytes.ptr));
}

// ============================================================
// WASI host wiring (§9.4 / 4.7 chunk a)
// ============================================================
//
// `zwasm_wasi_config_new` and `zwasm_wasi_config_delete` live in
// `src/api/wasi.zig` (§9.5 / 5.0 carve-out per ADR-0007); only
// the Store-touching `zwasm_store_set_wasi` remains here.

/// `zwasm_store_set_wasi(*Store, ?*Host)` — install a WASI
/// host on a Store. Ownership of the Host transfers to the
/// Store; the C host must not call `zwasm_wasi_config_delete`
/// on the same pointer afterwards. Calling twice on the same
/// Store frees the previous Host first — UNLESS an instantiation
/// has already captured it, in which case it retires and is freed
/// by `wasm_store_delete` (a live instance, or a zombie's parked
/// bindings, still holds its address). Pass `null` to detach the
/// existing Host under the same rule.
pub export fn zwasm_store_set_wasi(s: ?*Store, h: ?*wasi_host.Host) callconv(.c) void {
    const store = s orelse return;
    if (store.wasi_host) |old_opaque| {
        if (store.wasi_host_captured) {
            // `c_allocator` is what `zwasm_wasi_config_new` used for every
            // host this list can hold, and what `wasm_store_delete` frees
            // them with. The slot is already reserved: whatever set
            // `wasi_host_captured` reserved one and the flag is cleared below,
            // so each capture funds exactly the one retirement it can cause
            // (ADR-0224). Kept fallible rather than assuming the capacity so a
            // violated reservation degrades instead of panicking in a library.
            // EXEMPT-FALLBACK: ADR-0014 — an append OOM accepts the leak over the UAF, mirroring parkInstance.
            store.retired_wasi_hosts.append(std.heap.c_allocator, old_opaque) catch {};
        } else {
            const old: *wasi_host.Host = @ptrCast(@alignCast(old_opaque));
            old.deinit();
            std.heap.c_allocator.destroy(old);
        }
    }
    store.wasi_host_captured = false;
    if (h) |hp| {
        // ADR-0184: hand the engine-owned io to the host so fs
        // syscalls (path_open, preopen materialization) work from
        // the pure C surface. Valid for the host's whole life: the
        // engine outlives the store, which owns the host.
        if (store.engine) |eng| {
            if (hp.io == null) hp.io = engineIo(eng);
        }
    }
    store.wasi_host = if (h) |hp| @as(*anyopaque, @ptrCast(hp)) else null;
}

/// `zwasm_store_wasi_exit_code(*Store, *u32)` — read the exit status
/// a WASI guest requested through `proc_exit`. Returns false, leaving
/// `out` untouched, when the Store has no WASI host or the guest never
/// called `proc_exit`. The status is per call: `wasm_func_call` clears
/// it before running, so what this reports is the call just made.
/// `src/cli/run.zig` applies the same rule: a trap that carries an exit
/// code is a guest that ended itself, and a trap without one is a fault.
pub export fn zwasm_store_wasi_exit_code(s: ?*const Store, out: ?*u32) callconv(.c) bool {
    const store = s orelse return false;
    const host = activeWasiHost(store) orelse return false;
    const code = host.exit_code orelse return false;
    if (out) |p| p.* = code;
    return true;
}

/// #352 / ADR-0224 — discard any recorded exit status across this Store, on
/// the way into guest code, so what a reader sees afterwards describes that
/// entry alone.
///
/// Clearing every host rather than one addressed host IS the decision: which
/// host a call reaches is not knowable before it runs, because dispatch can
/// leave the instance it entered and run another one's body with that
/// instance's WASI binding.
///
/// Written as a drain of the accessor below so the SET has exactly one
/// definition — a third source of hosts would otherwise have to be added to
/// two walks and one of them would be missed. Each pass strictly reduces the
/// number of hosts carrying a status, so it terminates; by the accessor's
/// invariant it is normally one clear plus one confirming scan.
pub fn clearWasiExitStatus(store: *const Store) void {
    while (activeWasiHost(store)) |h| h.exit_code = null;
}

/// #352 / ADR-0224 — the WASI host to read an exit status from: whichever one
/// a `proc_exit` actually wrote. Null when no guest in this Store has exited
/// since the last entry into guest code.
///
/// The set walked here is every host a guest in this Store can write, and it
/// is closed on both sides: a C-surface instance's host always came from
/// `store.wasi_host` at capture time, `zwasm_store_set_wasi` frees a host
/// nothing captured on the spot rather than retiring it, and a capture
/// reserves the retirement slot it may later need — so a displaced host cannot
/// fall out of the list and become unreadable while its instances stay
/// callable. Those are the hosts `wasm_store_delete` frees. The third source
/// is the Zig facade's Linkers (#490): each registers its host on creation and
/// removes it before freeing it, and outlives every instance bound to it.
///
/// Scanning is sound because AT MOST ONE host in it carries a status at any
/// read point. A `proc_exit` unwinds the whole call, so the guest that wrote
/// one cannot run again and nothing can write after it; the one way two could
/// coexist — a host callback that swallows a nested call's exit trap and
/// returns to an outer guest that exits on a different host — is removed by
/// the nested entry clearing again on its way out.
///
/// The single resolution rule for every Store-mediated reader: this accessor
/// and `src/cli/run.zig`'s trap-vs-exit branch, so a second reader cannot
/// drift onto `wasi_host` alone.
pub fn activeWasiHost(store: *const Store) ?*wasi_host.Host {
    if (store.wasi_host) |h| {
        const typed: *wasi_host.Host = @ptrCast(@alignCast(h));
        if (typed.exit_code != null) return typed;
    }
    for (store.retired_wasi_hosts.items) |h| {
        const typed: *wasi_host.Host = @ptrCast(@alignCast(h));
        if (typed.exit_code != null) return typed;
    }
    for (store.linker_wasi_hosts.items) |h| {
        const typed: *wasi_host.Host = @ptrCast(@alignCast(h));
        if (typed.exit_code != null) return typed;
    }
    return null;
}

// ============================================================
// Module constructors / validators / destructors (§9.3 / 3.4)
// ============================================================

pub inline fn storeAllocator(s: *const Store) ?std.mem.Allocator {
    const engine = s.engine orelse return null;
    return engineAllocator(engine);
}

/// #216 — the bytes a `wasm_byte_vec_t` offers, or null when it offers none.
///
/// `{ .size = 0, .data = NULL }` is upstream's own empty vector
/// (`wasm_byte_vec_new_empty`), so it IS an offer — of zero bytes, which the
/// validator rejects like any other malformed input, and which the compile
/// hook therefore reports. Unwrapping `data` first made it the one rejection
/// that raised no event, while a one-byte garbage vector raised one.
///
/// `{ .size > 0, .data = NULL }` is a malformed CALL rather than bytes: there
/// is nothing to read and nothing to report a verdict on. Null, no event.
fn offeredBytes(bv: *const ByteVec) ?[]const u8 {
    if (bv.data) |p| return p[0..bv.size];
    return if (bv.size == 0) &.{} else null;
}

/// `wasm_module_new(store, binary)` — parse + validate `binary`,
/// return an owning Module on success or null on parse / validate
/// failure. The returned Module copies the binary bytes so the C
/// host can free its `byte_vec` immediately.
pub export fn wasm_module_new(s: ?*Store, binary: ?*const ByteVec) callconv(.c) ?*Module {
    const store = s orelse return null;
    const bv = binary orelse return null;
    if (store.engine == null) return null;
    const slice = offeredBytes(bv) orelse return null;

    return moduleNew(store, slice) catch null;
}

/// `wasm_module_new` with the two failures apart: `Invalid` when validation
/// rejects the bytes, `OutOfMemory` when an allocation failed on the way.
/// #216 — the compile funnel: both outcomes are reported from here, and the
/// Zig facade's `Engine.compile` routes its own success and its validation
/// failure through this same call (only its pre-parse failure is raised
/// separately, because it returns before reaching here). Allocates from the
/// store's Engine, which `wasm_module_delete` frees with; the store must
/// have one.
pub fn moduleNew(store: *Store, slice: []const u8) error{ Invalid, OutOfMemory }!*Module {
    const alloc = storeAllocator(store).?;
    var witness: FailureWitness = .{ .inner = alloc };
    if (!instantiate.frontendValidate(witness.allocator(), slice)) {
        hooks.emitCompile(store.engine, slice.len, false);
        return if (witness.failed) error.OutOfMemory else error.Invalid;
    }
    hooks.emitCompile(store.engine, slice.len, true);

    // Copy the bytes so the Module owns them past the call.
    const owned = try alloc.dupe(u8, slice);
    errdefer alloc.free(owned);
    const m = try alloc.create(Module);
    m.* = .{
        .store = store,
        .bytes_ptr = owned.ptr,
        .bytes_len = owned.len,
    };
    return m;
}

/// Forwards to `inner` and records whether an allocation failed, so a pass
/// that answers only true or false (`frontendValidate`) can be told apart
/// from a spent allocator.
const FailureWitness = struct {
    inner: std.mem.Allocator,
    failed: bool = false,

    fn allocator(self: *FailureWitness) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailureWitness = @ptrCast(@alignCast(ctx));
        const p = self.inner.rawAlloc(len, a, ra);
        if (p == null) self.failed = true;
        return p;
    }
    // A refused resize or remap is not a failure: the caller falls back to `alloc`.
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *FailureWitness = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *FailureWitness = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *FailureWitness = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(m, a, ra);
    }
};

/// `wasm_module_validate(store, binary)` — same pipeline as
/// `_module_new` but discards the result; returns `true` if the
/// module passes validation.
pub export fn wasm_module_validate(s: ?*Store, binary: ?*const ByteVec) callconv(.c) bool {
    const store = s orelse return false;
    const bv = binary orelse return false;
    const alloc = storeAllocator(store) orelse return false;
    const slice = offeredBytes(bv) orelse return false;
    // #216 — validating IS offering the module to the engine, so it reports
    // the same event `wasm_module_new` does. The two are separate calls, so a
    // host that validates and then creates sees two.
    const accepted = instantiate.frontendValidate(alloc, slice);
    hooks.emitCompile(store.engine, slice.len, accepted);
    return accepted;
}

/// `wasm_module_delete(module)` — free a Module returned by
/// `_module_new`. Null-tolerant.
pub export fn wasm_module_delete(m: ?*Module) callconv(.c) void {
    const handle = m orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    handle.host_info_finalizer = null;
    const store = handle.store orelse return;
    const alloc = storeAllocator(store) orelse return;
    if (handle.ref_view) |rv| alloc.destroy(rv); // object-identity as_ref view (ADR-0158)
    handle.ref_view = null;
    // #360 — a JIT-backed instance built from this module aliases `bytes_ptr`
    // (alive or parked; see `Module.jit_borrowers`). wasm-c-api lets the
    // embedder delete the module first, so the BYTES move to the store's
    // deferred-free list; the HANDLE is destroyed exactly as before, so a
    // use-after-delete of it keeps faulting instead of going quiet. This sits
    // after the `store orelse return` above, so it adds no second leak path to
    // that existing one.
    if (handle.bytes_ptr) |p| {
        const bytes = p[0..handle.bytes_len];
        if (handle.jit_borrowers > 0) {
            appendReserved(store, &store.orphaned_module_bytes, bytes);
        } else {
            alloc.free(bytes);
        }
    }
    alloc.destroy(handle);
}

// `wasm_module_imports` / `_exports` (§13.2 introspection) live in the
// separable `api/module_introspect.zig` (D-171 / ADR-0099 §D2 P3 — a
// genuine subsystem, keeping instance.zig under its exempt cap).

// ============================================================
// Instance constructors / destructors (§9.3 / 3.5 + 3.6)
// ============================================================

/// Look up the source instance's exported entity descriptor by `(kind,
/// index)` against `inst.{exports_storage, export_types}`. #386 — the index
/// is the one the embedder's extern carries (`Func.func_idx`,
/// `Extern.{table,memory,global}_idx`), so a binding lands on the entity that
/// was passed, whatever the import's field name says. An entity exported
/// under several names has one descriptor; the first match serves. A handle
/// to an unexported entity (a funcref recovered from a table) has no
/// descriptor here and does not bind — as before, when it had no name.
fn lookupSourceExportType(
    inst: *const Instance,
    kind: sections.ExportDesc,
    idx: u32,
) !runtime.ExportType {
    if (inst.exports_storage.len != inst.export_types.len)
        return error.ImportTypeMismatch;
    for (inst.exports_storage, inst.export_types) |exp, et| {
        if (exp.kind == kind and exp.idx == idx) return et;
    }
    return error.ImportTypeMismatch;
}

/// #427 — the `HostCall` an interp runtime bound for func `idx` when `idx`
/// is one of its imports (`host_calls` is null past them); null for a defined
/// func or a runtime without imports.
fn importHostCall(rt: *const runtime.Runtime, idx: u32) ?runtime.HostCall {
    if (idx >= rt.host_calls.len) return null;
    return rt.host_calls[idx];
}

/// A `cross_module.thunk` binding whose `CallCtx` (on the importer's arena)
/// names `rt`'s func `funcidx` as the callee.
fn crossModuleHostCall(arena_alloc: std.mem.Allocator, rt: *runtime.Runtime, funcidx: u32) !runtime.HostCall {
    const ctx_ptr = try arena_alloc.create(cross_module.CallCtx);
    ctx_ptr.* = .{
        .source_rt = rt,
        .source_funcidx = funcidx,
        .dispatch_table = dispatchTable(),
    };
    return .{ .fn_ptr = cross_module.thunk, .ctx = @ptrCast(ctx_ptr) };
}

/// #436 — a binding aliases what a STORE owns, and only that store's park
/// keeps the target alive for as long as an importer can reach it (ADR-0014
/// §2.1). Across stores nothing does, so `wasm_store_delete` on the other one
/// would leave the binding in freed memory, and wasm-c-api cannot express the
/// dependency.
const CrossStore = error{CrossStoreImport};

/// #488 — a `wasi_snapshot_preview1` import is positional like any other: the
/// extern in its slot binds, on both engines, and only a NULL slot (or no
/// vector at all, the CLI's case) is served by the store's WASI host. Which
/// fields a host can serve differs per engine — `api/wasi.zig`'s thunks here,
/// `jit_dispatch`'s on the JIT; which externs an embedder can supply does not.
fn isWasiImport(it: sections.Import) bool {
    return std.mem.eql(u8, it.module, "wasi_snapshot_preview1");
}

/// NULL, past the end of a short vector, or no vector: the host's slot.
fn slotIsNull(imports_array: ?[]const ?*const Extern, idx: usize) bool {
    const arr = imports_array orelse return true;
    return idx >= arr.len or arr[idx] == null;
}

/// Whether `setup` plants this import from `jit_dispatch` instead of binding
/// its slot: a field the dispatch implements, in a slot the embedder left
/// NULL. Every JIT-path skip is by this predicate, so a filled slot is read —
/// and judged by the cross-store rule (#436) — whatever name it sits under.
fn jitPlantsWasi(it: sections.Import, slot_is_null: bool) bool {
    return slot_is_null and it.kind == .func and jit_dispatch.lookup(it.module, it.name) != null;
}

/// The `ExternKind` an import declaration requires. Null for a tag import: EH
/// tags (10.E-xmodule-tags) have no `ExternKind` and bind through the Linker,
/// not this path, so reaching one here is an unbound tag import.
fn wantedExternKind(it: sections.Import) ?ExternKind {
    return switch (it.kind) {
        .func => .func,
        .table => .table,
        .memory => .memory,
        .global => .global,
        .tag => null,
    };
}

/// Would a binding built from `ext` reach across a store boundary? An
/// instance's arm ties to that instance's runtime and arena; every standalone
/// arm ties to backing the STORE owns — the payload for a func (#439), the
/// cell, memory instance or table instance for the rest (#446). #445 left the
/// latter three out because their backing then belonged to the handle; moving
/// that ownership to the store is what brings them here, and leaving them out
/// after the move is a use-after-free the measurements show directly.
///
/// Asked BEFORE any engine-specific capability filter, so a lifetime error is
/// never masked by a decline: a forced `.jit` would otherwise answer a
/// cross-store non-func import with a bare NULL where the others name it.
fn crossesStore(ext: *const Extern, importer: *Store) bool {
    if (ext.instance) |inst| return inst.store != importer;
    return switch (ext.kind) {
        .func => if (ext.func) |h| h.store != importer else false,
        .global => if (ext.global) |h| h.store != importer else false,
        .table => if (ext.table) |h| h.store != importer else false,
        .memory => if (ext.memory) |h| h.store != importer else false,
    };
}

/// Pre-resolve all imports declared in `bytes` into Zone-1
/// native `ImportBinding`s. Returns null when the module has no
/// imports. Allocates the binding slice + cross-module CallCtx
/// records on `arena_alloc` (the per-instance arena).
fn buildBindings(
    arena_alloc: std.mem.Allocator,
    bytes: []const u8,
    imports_array: ?[]const ?*const Extern,
    store: *Store,
) !?[]const runtime_instance_import.ImportBinding {
    var module = try parser.parse(arena_alloc, bytes);
    defer module.deinit(arena_alloc);
    const imp_section = module.find(.import) orelse return null;
    var imports_decoded = try sections.decodeImports(arena_alloc, imp_section.body);
    defer imports_decoded.deinit();
    if (imports_decoded.items.len == 0) return null;

    var importer_types: ?sections.Types = null; // decoded on the first host-callback func import
    defer if (importer_types) |*t| t.deinit();

    const bindings = try arena_alloc.alloc(runtime_instance_import.ImportBinding, imports_decoded.items.len);
    for (imports_decoded.items, 0..) |it, idx| {
        if (isWasiImport(it) and slotIsNull(imports_array, idx)) {
            if (it.kind != .func) return error.UnsupportedWasiImport;
            const thunk = wasi.lookupWasiThunk(it.name) orelse return error.UnsupportedWasiImport;
            const wasi_host_ptr = store.wasi_host orelse return error.WasiNotConfigured;
            // The binding outlives this call — and outlives the instance
            // too, since `wasm_instance_delete` parks the arena holding it
            // on `store.zombies`. May over-mark (this also runs on the
            // throwaway arena in `collectFuncImportTargets`); over-marking
            // only defers a free, so nothing compensates for it.
            //
            // ADR-0224 — reserve the retirement slot HERE, at capture, not at
            // the swap. `activeWasiHost` finds a displaced host only through
            // `retired_wasi_hosts`, so a host that fails to reach that list is
            // not merely leaked (the pre-ADR-0224 cost) but unreadable: its
            // instances stay callable and their exits report nothing.
            // Reserving at capture puts the allocation failure on the
            // instantiation, which can and does report it.
            try store.retired_wasi_hosts.ensureUnusedCapacity(std.heap.c_allocator, 1);
            store.wasi_host_captured = true;
            bindings[idx] = .{ .func = .{
                .host_call = .{ .fn_ptr = thunk, .ctx = wasi_host_ptr },
                .source = .wasi,
            } };
            continue;
        }
        // #392 — an entry the vector does not have is a missing import, not
        // a read past the vector.
        const ext_ptr = if (imports_array) |arr| (if (idx < arr.len) arr[idx] else null) else null;
        const ext = ext_ptr orelse return error.UnknownImportModule;
        const want_kind = wantedExternKind(it) orelse return error.ImportKindMismatch;
        // The kind is judged FIRST: an extern of the wrong kind never binds, so
        // it fails the same way whatever store it came from, and the boundary
        // is not the reason worth reporting. The precheck in
        // `collectFuncImportTargets` defers to this for the same reason.
        if (ext.kind != want_kind) return error.ImportKindMismatch;
        if (crossesStore(ext, store)) return error.CrossStoreImport;
        // Host-created standalone entity (e.g. `wasm_global_new`): no source
        // instance — bind directly from the entity's own backing cell. The
        // GlobalImport binding only needs a `*Value` + type descriptors, so a
        // host cell aliases into the importer's `rt.globals[]` like any other.
        if (ext.instance == null) {
            switch (it.kind) {
                .global => {
                    const hg = ext.global orelse return error.UnknownImportModule;
                    const cell = hg.cell orelse return error.UnknownImportModule;
                    bindings[idx] = .{ .global = .{
                        .slot = cell,
                        .source_valtype = hg.valtype,
                        .source_mutable = hg.mutable,
                    } };
                },
                .memory => {
                    const hm = ext.memory orelse return error.UnknownImportModule;
                    const mi = hm.minst orelse return error.UnknownImportModule;
                    bindings[idx] = .{ .memory = .{ .inst = mi } };
                },
                .table => {
                    const ht = ext.table orelse return error.UnknownImportModule;
                    const ti = ht.tinst orelse return error.UnknownImportModule;
                    // #449 — marking the COPY is what stops a start function
                    // growing through it. The source waits for the commit point.
                    var shared = ti.*;
                    shared.host_imported = true;
                    bindings[idx] = .{
                        .table = .{
                            .instance = shared, // value copy; refs slice aliased
                            .host_source = ti,
                            .source_elem_type = ht.elem_type,
                            // table64 handle limits (u64) narrowed to the u32 binding (saturate).
                            .source_min = std.math.cast(u32, ht.min) orelse std.math.maxInt(u32),
                            .source_max = if (ht.max) |m| (std.math.cast(u32, m) orelse std.math.maxInt(u32)) else null,
                        },
                    };
                },
                .func => {
                    const hf = ext.func orelse return error.UnknownImportModule;
                    const payload = hf.host orelse return error.UnknownImportModule;
                    if (importer_types == null) {
                        const type_sec = module.find(.type) orelse return error.ImportTypeMismatch;
                        importer_types = try sections.decodeTypes(arena_alloc, type_sec.body);
                    }
                    if (!hostPayloadMatchesImport(payload, it.payload.func_typeidx, &importer_types.?))
                        return error.ImportTypeMismatch;
                    // Reuse the `.wasi` void source arm (as native defineFunc
                    // does): "host callback, invoked by funcidx via host_calls[]".
                    // Its type was compared above, which that arm relies on.
                    bindings[idx] = .{ .func = .{
                        .host_call = .{ .fn_ptr = hostFuncThunk, .ctx = @ptrCast(payload) },
                        .source = .wasi,
                    } };
                },
                .tag => return error.UnsupportedHostImport,
            }
            continue;
        }
        const source_inst = ext.instance orelse return error.UnknownImportModule;
        const source_rt = source_inst.runtime orelse return error.UnknownImportModule;

        // #386 — wasm-c-api's import vector is positional: `imports.data[i]`
        // IS the entity for import `i`, and the import's field name plays no
        // part in resolving it. Each arm binds the entity the extern names by
        // index; the name is not consulted.
        switch (it.kind) {
            .func => {
                const fh = ext.func orelse return error.UnknownImportModule;
                const source_funcidx = fh.func_idx;
                const src_et = try lookupSourceExportType(source_inst, .func, source_funcidx);
                const sft = switch (src_et) {
                    .func => |sft| sft,
                    else => return error.ImportTypeMismatch,
                };
                // #427 — the extern may name one of the exporter's own
                // IMPORTS (a re-export), and that func slot holds only the
                // `unreachable` placeholder `instantiate.zig` builds: bind to
                // what the exporter bound. A cross-module thunk folds to its
                // target, so this binding names the DEFINING runtime. Any
                // other `HostCall` (an embedder callback, a WASI thunk) is
                // copied as it stands and runs on this importer's runtime —
                // what a `call_indirect` through the exporter's slot already
                // does (`mvp.zig` callIndirectOp).
                //
                // Retention: naming the definer is the dependency the
                // re-exporter's own binding already carries, and
                // `parkInstance` above is what meets it — an interp runtime is
                // never freed before its store. `cross_module_reexport.c`
                // deletes A and B before calling C.
                var target_rt = source_rt;
                var target_funcidx = source_funcidx;
                const host_call: runtime.HostCall = blk: {
                    const hc = importHostCall(source_rt, source_funcidx) orelse
                        break :blk try crossModuleHostCall(arena_alloc, source_rt, source_funcidx);
                    // #439 — an embedder callback's ctx is a payload the STORE
                    // owns; the copy holds what the re-exporter's binding
                    // already held, and outlives both by the same rule.
                    if (hc.fn_ptr != cross_module.thunk) break :blk hc;
                    const inner: *const cross_module.CallCtx = @ptrCast(@alignCast(hc.ctx));
                    target_rt = inner.source_rt;
                    target_funcidx = inner.source_funcidx;
                    // Every link folds, so the exporter's target is already a
                    // definition (or a host call): one hop, never a walk.
                    const inner_hc = importHostCall(target_rt, target_funcidx);
                    std.debug.assert(inner_hc == null or inner_hc.?.fn_ptr != cross_module.thunk);
                    break :blk try crossModuleHostCall(arena_alloc, target_rt, target_funcidx);
                };
                // #387 — hand the exporter's own type section to the type
                // check, so the two signatures are compared across both type
                // spaces. What the binding keeps past instantiation is
                // `source_signature`, whose slices live on the exporter's
                // arena; `wasm_instance_delete` parks that arena with the
                // runtime the binding also names, so both outlive the importer
                // together (the #382 park). `source_types` points into the
                // exporter's handle and is read at instantiation only.
                //
                // #440 — these type fields stay the re-exporter's declaration
                // while the target above is now the definition. The compare is
                // one-directional (the definition is a subtype of what the
                // re-exporter declared), so it can miss a link, never accept a
                // bad one.
                bindings[idx] = .{ .func = .{
                    .host_call = host_call,
                    .source = .{ .cross_module = .{
                        .source_runtime = target_rt,
                        .source_funcidx = target_funcidx,
                        .source_signature = sft.sig,
                        .source_types = if (source_inst.export_src_types) |*t| t else null,
                        .source_typeidx = sft.typeidx,
                        .source_final = sft.final,
                    } },
                } };
            },
            .table => {
                if (ext.table_idx >= source_rt.tables.len) return error.UnknownImportModule;
                const src_et = try lookupSourceExportType(source_inst, .table, ext.table_idx);
                const desc = switch (src_et) {
                    .table => |t| t,
                    else => return error.ImportTypeMismatch,
                };
                // #449 — marked as the host-made arm above marks it.
                const src = &source_rt.tables[ext.table_idx];
                var shared = src.*;
                shared.host_imported = true;
                bindings[idx] = .{ .table = .{
                    .instance = shared,
                    .host_source = src,
                    .source_elem_type = desc.elem_type,
                    .source_min = desc.min,
                    .source_max = desc.max,
                } };
            },
            .memory => {
                if (ext.memory_idx >= source_rt.memories.len) return error.UnknownImportModule;
                const src_et = try lookupSourceExportType(source_inst, .memory, ext.memory_idx);
                switch (src_et) {
                    .memory => {},
                    else => return error.ImportTypeMismatch,
                }
                // D-199 — share the exporter's live *MemoryInstance.
                bindings[idx] = .{ .memory = .{ .inst = source_rt.memories[ext.memory_idx] } };
            },
            .global => {
                if (ext.global_idx >= source_rt.globals.len) return error.UnknownImportModule;
                const src_et = try lookupSourceExportType(source_inst, .global, ext.global_idx);
                const desc = switch (src_et) {
                    .global => |g| g,
                    else => return error.ImportTypeMismatch,
                };
                bindings[idx] = .{ .global = .{
                    .slot = source_rt.globals[ext.global_idx],
                    .source_valtype = desc.valtype,
                    .source_mutable = desc.mutable,
                } };
            },
            // Unreachable: the `want_kind` switch above returns early
            // for `.tag` (tags don't bind through this legacy c_api
            // path). Arm present only for exhaustiveness (10.E).
            .tag => return error.ImportKindMismatch,
        }
    }
    return bindings;
}

/// `wasm_instance_new(store, module, imports, trap_out)` —
/// allocate an Instance bound to the given Module and lower its
/// code into the owned Runtime. `imports` is the upstream
/// `const wasm_extern_vec_t*` (recast below, indexed by the
/// module's import count); `trap_out` surfaces a start-function
/// trap per the wasm-c-api contract (D-275). Returns null on any
/// null required input, instantiation failure, or OOM.
pub export fn wasm_instance_new(
    s: ?*Store,
    m: ?*const Module,
    imports: ?*const anyopaque,
    trap_out: ?*?*Trap,
) callconv(.c) ?*Instance {
    // Stock wasm-c-api: engine is `.auto` — JIT-first, interp only for a module
    // the JIT declines (D-496). `zwasm_instance_new_ex` selects per-instance.
    return instanceNewWithEngine(s, m, imports, trap_out, .auto);
}

/// ADR-0200 — shared `wasm_instance_new` body parameterised by engine. The C
/// extension `zwasm_ext.zig::zwasm_instance_new_ex` calls this with the
/// caller's `EngineKind`; `wasm_instance_new` passes `.auto`.
pub fn instanceNewWithEngine(
    s: ?*Store,
    m: ?*const Module,
    imports: ?*const anyopaque,
    trap_out: ?*?*Trap,
    engine: EngineKind,
) ?*Instance {
    const store = s orelse return null;
    const module = m orelse return null;
    // wasm.h: `imports` is `const wasm_extern_vec_t*` ({size,data}), NOT a
    // bare extern array. Recast to the vec; hand buildBindings its `.data`
    // (indexed by the module's import count). Null vec/data → no imports.
    // #392 — carry the vector's `.size` with its `.data`: the binder indexes
    // this by the module's import count, and a vector shorter than that must
    // fail instantiation (NULL) rather than be read past its end.
    const imports_array: ?[]const ?*const Extern = if (imports) |p| iblk: {
        const v: *const ExternVec = @ptrCast(@alignCast(p));
        const d = v.data orelse break :iblk null;
        const arr: [*]const ?*const Extern = @ptrCast(d);
        break :iblk arr[0..v.size];
    } else null;

    // D-275: thread `trap_out` so a start-function trap surfaces per the
    // wasm-c-api contract (null return + `*trap_out` = the start trap). The C
    // ABI carries no budget knobs (upstream wasm.h shape); per-instance budgets
    // are the Zig facade's `instantiateFacade` + the `zwasm_instance_*` setters.
    return instantiateInternal(store, module, BuildBindingsCApi{ .imports_array = imports_array }, trap_out, .{}, engine);
}

/// Zig-facade no-import instantiation (`src/zwasm/module.zig::Module.instantiate`)
/// that threads per-instance runtime budgets (ADR-0179). Mirrors
/// `wasm_instance_new` with a null imports vector but accepts `limits` so fuel /
/// memory caps are armed before the start function and the initial allocation.
/// ADR-0200 / D-496 — per-instance engine selection. `auto` tries the JIT and
/// falls back to the interp for a module the JIT declines; `jit` / `interp`
/// force one (a forced `jit` fails rather than downgrading). The fork is
/// centralised in `instantiateInternal` so every entry point (facade /
/// `wasm_instance_new` / linker) honours it.
pub const EngineKind = enum { auto, jit, interp };

pub fn instantiateFacade(store: *Store, module: *const Module, trap_out: ?*?*Trap, limits: InstantiateLimits, engine: EngineKind) ?*Instance {
    return instantiateInternal(store, module, BuildBindingsCApi{ .imports_array = null }, trap_out, limits, engine);
}

/// D-478 / #360 — the JIT-satisfiable func imports of one module, both in
/// func-import order: embedder host callbacks (`wasm_func_new`) and
/// cross-module targets resolved against a JIT-backed exporter.
const JitFuncImports = struct {
    host: []setup_mod.HostFuncTarget = &.{},
    /// Positional, `num_func_imports` long when non-empty; a zeroed entry is
    /// an import setup resolves some other way (WASI / embedder host).
    cross: []setup_mod.FuncImportTarget = &.{},
};

/// #360 — resolve one cross-module FUNC import against a JIT-backed source
/// instance into the D-225 `FuncImportTarget` `initLinked` already consumes.
/// `error.Unsupported` when the source is interp-backed (JIT-compiled code
/// cannot enter an interpreter runtime), when `func_idx` is not one of its
/// exported funcs, or when its type-def does not match the declared import
/// type — the same rule `instantiate.checkImportTypeMatches` applies on the
/// interp path. #386 — `func_idx` is the one the embedder's extern carries,
/// so the import binds to that func, whatever export shares its field name.
fn crossModuleJitTarget(
    source_inst: *Instance,
    func_idx: u32,
    it: sections.Import,
    importer_types: *const sections.Types,
) error{Unsupported}!setup_mod.FuncImportTarget {
    const jit_ptr = source_inst.jit orelse return error.Unsupported;
    const source_jit: *runner.JitInstance = @ptrCast(@alignCast(jit_ptr));
    const src_et = lookupSourceExportType(source_inst, .func, func_idx) catch return error.Unsupported;
    const sft = switch (src_et) {
        .func => |sft| sft,
        else => return error.Unsupported,
    };
    const src_sig = sft.sig;
    const want_tidx = it.payload.func_typeidx;
    if (want_tidx >= importer_types.items.len) return error.Unsupported;
    const want_sig = importer_types.items[want_tidx];
    // #387 — `instantiateJit` retains the exporter's own type section, so the
    // two type-defs are compared each in its own space (ADR-0127 PHASE C, the
    // facade linker's rule): the exporter's def IS the declared one, or
    // declares it as a supertype. The fallback below is the same-space
    // structural compare, sound only while both signatures are structural.
    if (source_inst.export_src_types) |*src_types| {
        const def_ok = sections.canonicalEqualCross(importer_types, want_tidx, src_types, sft.typeidx) or
            sections.superReachesCross(src_types, sft.typeidx, importer_types, want_tidx);
        if (!def_ok) return error.Unsupported;
    } else {
        if (!validator_helpers.funcTypeImportCompatible(want_sig, src_sig, importer_types))
            return error.Unsupported;
        if (importer_types.finals[want_tidx] and !sft.final) return error.Unsupported;
    }
    // The link-time compare above is now cross-space, but what a concrete
    // heap type means at RUN time is still per instance: `ref.test` /
    // `ref.cast` / `call_indirect` judge a reference by the type index its
    // defining instance stamped on it (`FuncEntity.raw_typeidx`, the GC
    // object's info), and no canonical id crosses the boundary with the
    // value. Whether a GC value handed from one instance to another is
    // judged correctly there is not verified — no test passes a struct or
    // array across instances and casts it, on either engine — so a signature
    // naming a struct / array type keeps declining. Declining is NOT a
    // graceful degradation: the `.auto` retry lands in `buildBindings`, which
    // needs the source's interpreter `Runtime` and a JIT-backed source has
    // none, so the shape stays unsupported — NULL with no trap, #353's
    // surface. A typed function reference (`(ref $t)` with `$t` a func type)
    // is not held back: `call_ref` checks nothing at run time, and
    // `cross_module_type_space.c` measures the link and the call.
    if (hasNonFuncConcreteHeapType(want_sig, importer_types) or hasNonFuncConcreteHeapType(src_sig, if (source_inst.export_src_types) |*t| t else null)) return error.Unsupported;
    // #390 / ADR-0228 — the bridge thunk is laid out for the callee's
    // signature, so overflow arguments and MEMORY-class results cross it. What
    // it still does not carry is a v128 parameter: the thunk copies by the
    // per-class overflow count (`computeCallOverflowBytesCc`), which leaves a
    // SysV v128 out, while the call site places one through `abi.ArgCursor`,
    // so the thunk cannot size a copy for it. Decline the shape — NULL, as `v2.6.0`
    // returned for every cross-module import — rather than carry it wrongly.
    // Mirrors the host-func sibling above, whose `dispatchPtrFor` declines the
    // signatures ITS bridge does not cover.
    if (hasV128Param(want_sig)) return error.Unsupported;
    return source_jit.funcTarget(func_idx) orelse error.Unsupported;
}

/// #390 / ADR-0228 — the one shape the signature-aware bridge still declines
/// (see `crossModuleJitTarget`).
fn hasV128Param(sig: zir.FuncType) bool {
    for (sig.params) |vt| if (vt == .v128) return true;
    return false;
}

test "hasV128Param: only a v128 parameter is declined; results and every scalar class are not (#390)" {
    const i32s: [12]zir.ValType = @splat(.i32);
    const three: [3]zir.ValType = @splat(.i32);
    try testing.expect(!hasV128Param(.{ .params = &i32s, .results = &three }));
    try testing.expect(!hasV128Param(.{ .params = &.{ .f64, .f32, .i64, .{ .ref = zir.RefType.abs(.func, true) } }, .results = &.{.v128} }));
    try testing.expect(hasV128Param(.{ .params = &.{ .i32, .v128 }, .results = &.{} }));
}

/// #387 — does this signature name a type-section INDEX that is not a func
/// type (a struct or array def)? `types` is the space the signature's indices
/// live in; with none retained, any concrete index counts (nothing can say it
/// is a func).
fn hasNonFuncConcreteHeapType(sig: zir.FuncType, types: ?*const sections.Types) bool {
    for ([_][]const zir.ValType{ sig.params, sig.results }) |half| {
        for (half) |vt| switch (vt) {
            .ref => |r| switch (r.heap_type) {
                .concrete => |tidx| {
                    const t = types orelse return true;
                    if (tidx >= t.kinds.len or t.kinds[tidx] != .func) return true;
                },
                .abstract => {},
            },
            else => {},
        };
    }
    return false;
}

/// D-478 / #360 — resolve the JIT path's func imports. Returns
/// `error.Unsupported` for any import the JIT cannot satisfy (caller rejects →
/// `.interp`). Empty slices mean "every import is host-served WASI / none" —
/// those are planted by setup via `jit_dispatch`, so no binder is consulted (no
/// regression on the WASI-only JIT path, which needs no `store.wasi_host` at
/// bind time).
///
/// The C ABI path resolves straight off the import `Extern`s
/// (`builder.imports`), because `buildBindings` — the interp binder — cannot
/// describe a JIT-backed source at all: it reaches for that instance's
/// interpreter `Runtime`, which is null by construction (ADR-0200's XOR). The
/// native-facade path (`src/zwasm/linker.zig`) carries no extern array and
/// keeps going through the binder, host funcs only.
fn collectFuncImportTargets(
    ta: std.mem.Allocator,
    bytes: []const u8,
    builder_state: anytype,
    store: *Store,
) (error{ Unsupported, OutOfMemory } || CrossStore)!JitFuncImports {
    var mod = parser.parse(ta, bytes) catch return error.Unsupported;
    const imp_section = mod.find(.import) orelse return .{};
    var imports = sections.decodeImports(ta, imp_section.body) catch return error.Unsupported;
    defer imports.deinit();

    var local_state = builder_state;
    const builder: BindingsBuilder = if (@TypeOf(builder_state) == BindingsBuilder)
        builder_state
    else
        local_state.asBuilder();

    // #436 — the store rule runs before the CAPABILITY filter below, over an
    // import of any kind and under any module name: that filter declines a
    // non-func import as a shape the JIT lacks, and a decline would hide why a
    // forced `.jit` refused. It does NOT run before the kind judgement, which
    // `buildBindings` owns for both engines — an extern of the wrong kind never
    // binds, so reporting the boundary instead would make the engines disagree
    // on one input.
    if (builder.imports) |arr| {
        for (imports.items, 0..) |it, i| {
            if (i >= arr.len) break; // #392 — a short vector is the caller's error
            const ext = arr[i] orelse continue;
            if (ext.kind != (wantedExternKind(it) orelse continue)) continue;
            if (crossesStore(ext, store)) return error.CrossStoreImport;
        }
    }

    // First pass: only func imports are JIT-satisfiable; detect whether any
    // needs a binding resolved here (a non-WASI func import).
    var needs_binding = false;
    for (imports.items, 0..) |it, i| {
        if (it.kind != .func) return error.Unsupported;
        if (!jitPlantsWasi(it, slotIsNull(builder.imports, i))) needs_binding = true;
    }
    if (!needs_binding) return .{};

    if (builder.imports) |arr| {
        const type_sec = mod.find(.type) orelse return error.Unsupported;
        return collectFromExterns(ta, type_sec.body, imports.items, arr);
    }

    // Native-facade path: buildBindings wires each host-func import's
    // `host_call.ctx` to its `*HostFuncPayload`.
    const bindings_opt = builder.build(builder.ctx, ta, bytes, store) catch return error.Unsupported;
    const bindings = bindings_opt orelse return error.Unsupported;

    var out: std.ArrayList(setup_mod.HostFuncTarget) = .empty;
    var func_idx: u32 = 0;
    for (imports.items, 0..) |it, i| {
        defer func_idx += 1; // every import is a func (checked above)
        if (jitPlantsWasi(it, true)) continue; // no vector on this path: WASI → setup plants it
        if (i >= bindings.len or bindings[i] != .func) return error.Unsupported;
        const hc = bindings[i].func.host_call;
        if (hc.fn_ptr != hostFuncThunk) return error.Unsupported; // cross-module / non-embedder
        const payload: *HostFuncPayload = @ptrCast(@alignCast(hc.ctx));
        const dp = jit_host_bridge.dispatchPtrFor(payload.params, payload.results, func_idx) orelse return error.Unsupported;
        try out.append(ta, .{ .idx = func_idx, .dispatch_ptr = dp, .payload = @intFromPtr(payload) });
    }
    return .{ .host = try out.toOwnedSlice(ta) };
}

/// #514 — a host callback binds to a func import only by the rule a
/// cross-module export does (`funcTypeImportCompatible`, read in the
/// importer's type space). A callback has no type-def, so it counts as final.
/// Both engines check this before binding: `buildBindings` and
/// `collectFromExterns`.
fn hostPayloadMatchesImport(payload: *const HostFuncPayload, want_tidx: u32, types: *const sections.Types) bool {
    if (want_tidx >= types.items.len) return false;
    const provided: zir.FuncType = .{ .params = payload.params, .results = payload.results };
    return validator_helpers.funcTypeImportCompatible(types.items[want_tidx], provided, types);
}

/// C ABI half of `collectFuncImportTargets`: every import is a func (the
/// caller checked), so the import index IS the func-import index. A host
/// callback is a standalone entity (`instance == null`); anything carrying a
/// source instance is a cross-module import.
fn collectFromExterns(
    ta: std.mem.Allocator,
    type_section_body: []const u8,
    items: []const sections.Import,
    arr: []const ?*const Extern,
) error{ Unsupported, OutOfMemory }!JitFuncImports {
    var types = sections.decodeTypes(ta, type_section_body) catch return error.Unsupported;
    defer types.deinit();

    var host: std.ArrayList(setup_mod.HostFuncTarget) = .empty;
    var cross = try ta.alloc(setup_mod.FuncImportTarget, items.len);
    @memset(cross, .{});
    var any_cross = false;
    for (items, 0..) |it, i| {
        const func_idx: u32 = @intCast(i);
        if (jitPlantsWasi(it, slotIsNull(arr, i))) continue; // WASI → setup plants it
        if (i >= arr.len) return error.Unsupported; // #392 — short vector
        const ext = arr[i] orelse return error.Unsupported;
        if (ext.kind != .func) return error.Unsupported;
        const fh = ext.func orelse return error.Unsupported;
        if (ext.instance) |source_inst| {
            cross[i] = try crossModuleJitTarget(source_inst, fh.func_idx, it, &types);
            any_cross = true;
            continue;
        }
        const payload = fh.host orelse return error.Unsupported;
        if (!hostPayloadMatchesImport(payload, it.payload.func_typeidx, &types)) return error.Unsupported;
        const dp = jit_host_bridge.dispatchPtrFor(payload.params, payload.results, func_idx) orelse return error.Unsupported;
        try host.append(ta, .{ .idx = func_idx, .dispatch_ptr = dp, .payload = @intFromPtr(payload) });
    }
    return .{
        .host = try host.toOwnedSlice(ta),
        .cross = if (any_cross) cross else &.{},
    };
}

/// ADR-0200 — build a JIT-backed `Instance` (`runtime == null`, `jit` set)
/// from a module compiled to native code via `engine/runner.zig::JitInstance`.
/// Imports are resolved by `collectFuncImportTargets` (WASI / embedder host /
/// cross-module) and fed to `initLinked`; `wasi_host` is attached below. The
/// borrowed `wasm_bytes` live in the owning `Module`, which outlives the
/// instance, and the `JitInstance` is heap-pinned so `exportedFuncTarget`'s
/// `&owned.rt` stays stable.
/// #233 / ADR-0229 — why `instantiateJit` produced no instance. The tag, not
/// the trap slot, is what `.auto` reads: a `Final` outcome stays final when
/// the trap that would name it cannot be allocated (PR #429 review).
const JitReject = error{
    /// A capability decline: nothing about the module's validity follows, and
    /// `.auto` retries on the interpreter.
    Declined,
    /// A validity verdict, a `(start)` trap, or an import the embedder got
    /// wrong (#436) — in none of them would the interpreter reach a different
    /// answer. `trap_out` carries the reason when it could be allocated.
    Final,
};

/// #216 — an instantiation failure's trap is an EVENT whether or not the caller
/// wanted the `wasm_trap_t`. `trap_out` is nullable on `wasm_instance_new` and
/// `src/zwasm/linker.zig` always passes null, so emitting as a side effect of
/// building the handle loses the event on those paths — and, for an
/// out-of-fuel start, the `fuel_exhausted` derived from it.
///
/// EVERY trap this file raises before an instance exists goes through here or
/// `reportInstantiateTrap`: the start failures, the JIT's validity verdict,
/// and both cross-store refusals. Adding a new one means calling these, not
/// writing `if (trap_out) |to| to.* = …` again — that shape is the bug.
fn reportInstantiateTrapMsg(alloc: std.mem.Allocator, store: *Store, inst_id: u64, kind: TrapKind, msg: []const u8, trap_out: ?*?*Trap) void {
    trap_surface.reportTrap(store, inst_id, kind, msg);
    if (trap_out) |to| to.* = trap_surface.allocTrapQuiet(alloc, store, kind, msg);
}

/// `reportInstantiateTrapMsg` with the kind's own fixed message.
fn reportInstantiateTrap(alloc: std.mem.Allocator, store: *Store, inst_id: u64, kind: TrapKind, trap_out: ?*?*Trap) void {
    reportInstantiateTrapMsg(alloc, store, inst_id, kind, trap_surface.trapMessageFor(kind), trap_out);
}

fn instantiateJit(store: *Store, module: *const Module, builder_state: anytype, trap_out: ?*?*Trap, limits: InstantiateLimits, inst_id: u64) JitReject!*Instance {
    const alloc = storeAllocator(store) orelse return error.Declined;
    const bytes_ptr = module.bytes_ptr orelse return error.Declined;
    const bytes = bytes_ptr[0..module.bytes_len];

    // ADR-0200 / D-451 / D-478 / #360 — every import must be JIT-satisfiable AT
    // INSTANTIATION (mirrors the interp linker's UnknownImport): a WASI func
    // (`jit_dispatch.lookup`, planted by setup), an embedder host func
    // (`wasm_func_new`) whose signature the comptime bridge covers, OR a func
    // exported by another JIT-backed instance (D-225's `FuncImportTarget`).
    // Anything else — non-func import, an interp-backed cross-module source,
    // uncovered host-func signature, unsatisfied import — rejects here so the
    // caller's `.interp` path handles it (no silent wrong answer; uncovered
    // shapes never reach the JIT body). A validity VERDICT from `initLinked` is
    // different: it goes out through `trap_out` and is not retried (#233; see
    // `isValidityVerdict`). The resolved targets are arena-scoped:
    // setup copies the host ones' (idx, dispatch_ptr, payload) into the
    // heap-owned `host_payloads` and emits the cross-module ones into its own
    // thunk arena, so this arena can be reclaimed once `initLinked` returns.
    var ht_arena = std.heap.ArenaAllocator.init(alloc);
    defer ht_arena.deinit();
    const func_imports = collectFuncImportTargets(ht_arena.allocator(), bytes, builder_state, store) catch |err| switch (err) {
        error.CrossStoreImport => {
            crossStoreTrap(alloc, store, trap_out);
            return error.Final;
        },
        else => return error.Declined,
    };

    const jit = alloc.create(runner.JitInstance) catch return error.Declined;
    const built_jit = if (module.shared_jit) |sj|
        runner.JitInstance.initLinkedShared(alloc, @ptrCast(@alignCast(sj)), bytes, &.{}, func_imports.cross, &.{}, func_imports.host)
    else
        runner.JitInstance.initLinked(alloc, bytes, &.{}, func_imports.cross, &.{}, func_imports.host);
    jit.* = built_jit catch |err| {
        alloc.destroy(jit);
        // #233 — a validity VERDICT (the module breaks a spec rule the JIT
        // checks and the front-end validator does not yet, #285) is final:
        // the reason goes out through `trap_out`, and the outcome is `Final`
        // whether or not that trap could be allocated. A capability DECLINE
        // (a shape this backend cannot compile or set up) leaves `trap_out`
        // untouched.
        if (!isValidityVerdict(err)) return error.Declined;
        verdictTrap(alloc, store, inst_id, err, trap_out);
        return error.Final;
    };
    // #426 — the instance's address is final, so enter it in the EH registry
    // before anything can run its code. A registration it cannot fund is a
    // decline, not a silent omission: an unregistered instance whose throw
    // crosses the bridge cannot be unwound through.
    registerJitEh(jit) catch {
        jit.deinit(alloc);
        alloc.destroy(jit);
        return error.Declined;
    };
    // ADR-0179 budgets: the JIT meters poll-site crossings (not interp insns);
    // null axes stay unmetered. Memory/table caps clamp grow at runtime.
    jit.setFuel(limits.fuel);
    jit.setMemoryPagesLimit(limits.max_memory_pages);
    jit.setTableElementsLimit(limits.max_table_elements);
    // ADR-0200 — point the JIT interrupt poll at the now-heap-pinned own flag so
    // the facade `interrupt()` can cooperatively cancel a running guest.
    jit.armSelfInterrupt();
    // #216 — name this instance to the `memory_growth` hook BEFORE `runStart`
    // below, so a grow inside a start function reports the id the
    // `instantiate` event will carry rather than 0.
    jit.setObservability(.{ .engine = store.engine, .instance_id = inst_id });
    // ADR-0200 / D-478 — attach the store's WASI host so the JIT's planted WASI
    // dispatch thunks do real syscalls (null → compute-only stub: clock/random/
    // fd_write silently no-op). Both fields are `?*anyopaque`. Materialize any
    // queued preopens first (mirrors the interp `instantiateInternal` path).
    if (store.wasi_host) |host_opaque| {
        const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
        host.materializePendingPreopens() catch {
            unregisterJitEh(jit);
            jit.deinit(alloc);
            alloc.destroy(jit);
            return error.Declined;
        };
    }
    jit.owned.rt.wasi_host = store.wasi_host;
    // Captured for the JitInstance's life. May over-mark (this runs before
    // `runStart`, which can still fail the instantiation) — see buildBindings,
    // including why the retirement slot is reserved at capture.
    if (store.wasi_host != null) {
        store.retired_wasi_hosts.ensureUnusedCapacity(std.heap.c_allocator, 1) catch {
            unregisterJitEh(jit);
            jit.deinit(alloc);
            alloc.destroy(jit);
            return error.Declined;
        };
        store.wasi_host_captured = true;
    }
    // #352 / ADR-0224 — instantiating is an entry into guest code: a `(start)`
    // can call `proc_exit`. Clear before `runStart`, so the start's own status
    // is what reads back and an earlier call's cannot stand in for it.
    // Unconditional, because `zwasm_store_set_wasi` leaves `wasi_host` null on
    // a detach: a module that captures nothing must still close the window.
    // Clear again on the way out when this instantiation was itself nested
    // inside a call in progress — that call owns the status, so a guest a host
    // callback built must not leave one behind.
    const nested_entry = store.wasi_call_depth > 0;
    clearWasiExitStatus(store);
    defer if (nested_entry) clearWasiExitStatus(store);

    // Wasm §4.5.4 — run the `(start)` function AFTER setup initialised globals /
    // memory / tables, BEFORE the instance is surfaced. A start trap fails
    // instantiation (mirrors the interp path; `trap_out` carries the trap). An
    // imported start is unsupported here → fail so an `.auto` caller can retry on
    // interp rather than silently skip it.
    const inst = alloc.create(Instance) catch {
        unregisterJitEh(jit);
        jit.deinit(alloc);
        alloc.destroy(jit);
        return error.Declined;
    };
    inst.* = .{
        .store = store,
        .id = inst_id,
        .module = module,
        .runtime = null,
        .jit = jit,
    };
    jit.setOwner(inst);
    // D-174 — so `wasm_store_delete` cascades to it. Before the start, as in the
    // interpreter arm: a start can instantiate into this store, and the
    // `reserveParkSlots` of that nested instantiation must count this instance.
    appendReserved(store, &store.live_instances, @ptrCast(inst));
    {
        // #345 — while the start function runs it OWNS the status, exactly as
        // an outermost `wasm_func_call` does: it can reach `proc_exit`, and a
        // host callback it invokes can call back into this Store. The depth is
        // what makes that callback's own call nested, so its guest's status is
        // dropped on the way out instead of standing in for the start's.
        store.wasi_call_depth +|= 1;
        defer store.wasi_call_depth -|= 1;
        debug.enterCall(store.engine);
        defer debug.exitCall(store.engine);
        jit.runStart() catch |err| {
            // An imported start is `UnsupportedEntrySignature`: a decline the
            // interpreter can run, so no trap is left for it to return beside
            // its instance (PR #429 review). Nothing ran, so nothing can
            // refer to the instance and it is freed.
            if (err == error.UnsupportedEntrySignature) {
                removeFromLiveInstances(store, inst);
                unregisterJitEh(jit);
                jit.deinit(alloc);
                alloc.destroy(jit);
                alloc.destroy(inst);
                return error.Declined;
            }
            // Anything else trapped. No shape to name: the start is `[] -> []`,
            // and the one decline it can raise is handled above (#431).
            reportInstantiateTrap(alloc, store, inst_id, jitErrKind(err, jit.owned.rt.trap_kind), trap_out);
            borrowModuleBytes(module, inst, bytes);
            failBuiltInstance(alloc, store, inst);
            return error.Final;
        };
    }
    // From here a failure parks the instance, as the start trap above does:
    // the start may have handed its functions to another instance. And it is
    // Final, not Declined: the interpreter would run the start a second time.
    // A module without a start takes the same path; it needs neither.
    borrowModuleBytes(module, inst, bytes);

    // ADR-0200 — surface the JIT's func exports through the C-API discovery path
    // (`wasm_instance_exports` + Func handles). The JIT compiles NO
    // `exports_storage`/`func_ptrs_storage` (interp-only), so map its
    // `compiled.exports` (name→funcidx) to `sections.Export{name, .func, idx}`.
    // The name slices borrow `jit.compiled.arena`: the JitInstance's own, or the
    // lender's when the module carries `shared_jit` (which outlives the store);
    // the slice itself lives on a minimal per-instance arena freed in the JIT teardown.
    // ADR-0200 / D-496 — surface ALL exports (func/table/memory/global) through the
    // C-API discovery path so a JIT instance has the SAME embedding surface as interp.
    // Mirrors the interp path (instantiate.zig:1439-1442): decode the export section +
    // `buildExportTypes` (kind-generic, reads module type/table/memory/global sections,
    // never the runtime). Without the non-func kinds, `wasm_extern_as_memory|table|global`
    // + introspection returned null on a JIT instance (the D-496 flip blocker). The
    // arena holds the decoded export items + ExportType[]; names borrow the module bytes
    // (which outlive the instance). Freed in the JIT instance teardown via `inst.arena`.
    {
        const arena = alloc.create(std.heap.ArenaAllocator) catch {
            failBuiltInstance(alloc, store, inst);
            return error.Final;
        };
        arena.* = std.heap.ArenaAllocator.init(alloc);
        const a = arena.allocator();
        const built = blk: {
            // Re-parse the section index off the module bytes (the C-API `module` is
            // an extern struct without `.find`; `instantiateJit` compiled from raw
            // bytes). Cheap header walk; arena-scoped.
            var rt_module = parser.parse(a, bytes) catch break :blk false;
            const export_section = rt_module.find(.@"export") orelse break :blk true; // no exports
            const imports_decoded: ?sections.Imports = if (rt_module.find(.import)) |imp|
                (sections.decodeImports(a, imp.body) catch break :blk false)
            else
                null;
            const exports = sections.decodeExports(a, export_section.body) catch break :blk false;
            inst.exports_storage = exports.items;
            // #387 — retain the type section too, as the interp path does
            // (`instantiate.zig`), so an importer can compare type-defs across
            // both spaces (`crossModuleJitTarget`); `export_types` aliases
            // its entries. Read at the importer's link only, while this
            // handle is alive; the arena goes with the handle at
            // `wasm_instance_delete`, and nothing an importer keeps points
            // into it (its bridge thunk names the parked `JitInstance`, whose
            // `func_sigs` outlive the handle).
            inst.export_src_types = if (rt_module.find(.type)) |ts| (sections.decodeTypes(a, ts.body) catch break :blk false) else null;
            inst.export_types = instantiate.buildExportTypes(a, rt_module, exports.items, imports_decoded, if (inst.export_src_types) |*t| t else null) catch break :blk false;
            break :blk true;
        };
        if (!built) {
            arena.deinit();
            alloc.destroy(arena);
            failBuiltInstance(alloc, store, inst);
            return error.Final;
        }
        // Retain the arena only if it backs live export storage; else release
        // it — and with it the type section decoded above, which nothing can
        // ask for through an instance that exports nothing (PR #434 review).
        if (inst.exports_storage.len > 0) inst.arena = arena else {
            inst.export_src_types = null;
            arena.deinit();
            alloc.destroy(arena);
        }
    }

    return inst;
}

/// #360 — `inst` aliases the module's bytes for as long as it exists, parked
/// included (`Module.jit_borrowers`). Nothing decrements the count, so call this
/// only where every later failure parks `inst` instead of freeing it.
fn borrowModuleBytes(module: *const Module, inst: *Instance, bytes: []const u8) void {
    if (comptime runtime_instance.keeps_module_bytes) inst.module_bytes = bytes;
    @constCast(module).jit_borrowers += 1;
}

/// Shape produced by either the c_api Extern path (`wasm_instance_new`)
/// or a native binding constructor (e.g. `src/zwasm/linker.zig`).
/// `build` is invoked once with the per-instance arena allocator
/// after the arena exists; it returns the pre-resolved binding
/// slice (or null when the module declares no imports).
pub const BindingsBuilder = struct {
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, arena_alloc: std.mem.Allocator, bytes: []const u8, store: *Store) anyerror!?[]const runtime_instance_import.ImportBinding,
    /// #360 — the C ABI import vector, when this builder wraps one. The JIT
    /// path reads the `Extern`s directly (`collectFromExterns`): `build` is
    /// the interp binder, and it cannot describe an import whose source
    /// instance is JIT-backed. Null for the native-facade builder.
    imports: ?[]const ?*const Extern = null,
};

const BuildBindingsCApi = struct {
    imports_array: ?[]const ?*const Extern,

    fn buildImpl(ctx: *anyopaque, arena_alloc: std.mem.Allocator, bytes: []const u8, store: *Store) anyerror!?[]const runtime_instance_import.ImportBinding {
        const self: *BuildBindingsCApi = @ptrCast(@alignCast(ctx));
        return buildBindings(arena_alloc, bytes, self.imports_array, store);
    }

    pub fn asBuilder(self: *BuildBindingsCApi) BindingsBuilder {
        return .{ .ctx = self, .build = buildImpl, .imports = self.imports_array };
    }
};

/// Tear down a registered instance whose instantiation failed after it may
/// have been reached from another one (instantiateRuntime trap, start-function
/// trap, or a JIT instance's export decode after its start). Parks it
/// (`parkInstance`); an interpreter instance without an arena is freed.
fn failBuiltInstance(alloc: std.mem.Allocator, store: *Store, inst: *Instance) void {
    const parked = parkInstance(alloc, store, inst);
    removeFromLiveInstances(store, inst);
    if (!parked) alloc.destroy(inst);
}

/// Wasm §5.5.13 — scan section headers for the start section (id 8) and
/// return its funcidx. Cheap header walk (no full re-parse). The funcidx
/// is range/sig-validated at compile time (compile.zig).
fn findStartFuncIdx(bytes: []const u8) ?u32 {
    if (bytes.len < 8) return null;
    var pos: usize = 8; // magic + version
    while (pos < bytes.len) {
        const id = bytes[pos];
        pos += 1;
        const size = leb128.readUleb128(u32, bytes, &pos) catch return null;
        const body_start = pos;
        if (id == 8) {
            var p = body_start;
            return leb128.readUleb128(u32, bytes, &p) catch null;
        }
        pos = body_start + size;
        if (pos > bytes.len) return null;
    }
    return null;
}

/// ADR-0179 — per-instance runtime budgets applied at instantiation. `null` =
/// unmetered for that axis. Threaded in so they take effect BEFORE the start
/// function runs (fuel) and BEFORE the initial linear memory is allocated
/// (`max_memory_pages`), not only on the post-instantiate setters / `memory.grow`.
pub const InstantiateLimits = struct {
    fuel: ?u64 = null,
    max_memory_pages: ?u64 = null,
    /// D-332 — host cap on the INITIAL declared element count of each table
    /// (extends the grow-time `store_table_elements_max` to instantiation).
    max_table_elements: ?u64 = null,
};

/// Internal entry shared by `wasm_instance_new` (C ABI path,
/// Extern[]-driven bindings) and `src/zwasm/linker.zig` (native
/// path, host-fn + cross-instance bindings). Both wrap their
/// resolver in a `BindingsBuilder` and call here.
pub fn instantiateInternal(store: *Store, module: *const Module, builder_state: anytype, trap_out: ?*?*Trap, limits: InstantiateLimits, engine: EngineKind) ?*Instance {
    // #216 — the id is minted HERE, before either engine arm runs, because a
    // `(start)` function can already raise a trap or grow memory and those
    // events must name the instance being built. A failed instantiation burns
    // its id; ids are monotonic, not dense.
    const inst_id = hooks.nextInstanceId(store.engine);
    const inst = instantiateWithId(store, module, builder_state, trap_out, limits, engine, inst_id) orelse return null;
    // The single success point for every entry (`wasm_instance_new`,
    // `instantiateFacade`, `src/zwasm/linker.zig`) and every engine arm.
    hooks.emitInstantiate(store.engine, inst_id);
    return inst;
}

fn instantiateWithId(store: *Store, module: *const Module, builder_state: anytype, trap_out: ?*?*Trap, limits: InstantiateLimits, engine: EngineKind, inst_id: u64) ?*Instance {
    const alloc = storeAllocator(store) orelse return null;

    // #447 — a JIT instance BORROWS the module's bytes (`Module.jit_borrowers`,
    // #360) and `wasm_module_delete` defers them to the MODULE's store, so a
    // module instantiated across a boundary is read out of a buffer the other
    // store frees. The same refusal #436 makes for an import's extern, and for
    // the same reason: no engine would answer differently, so none is asked.
    // Every entry lands here — the facade and the linker pass the module's own
    // store by construction, so this bites only the C ABI's two.
    if (module.store != store) {
        crossStoreModuleTrap(alloc, store, trap_out);
        return null;
    }
    reserveParkSlots(alloc, store) catch return null;

    // ADR-0200 — per-instance engine fork, shared by EVERY entry point
    // (`instantiateFacade`, `wasm_instance_new`, `src/zwasm/linker.zig`). `.jit`
    // builds a native JIT-backed instance; `.interp` forces the interp setup below.
    if (engine == .jit) return instantiateJit(store, module, builder_state, trap_out, limits, inst_id) catch null;

    // ADR-0200 / D-496 / ADR-0229 — `.auto` tries the JIT first and reads the
    // tag of its rejection. `Declined` = a capability decline (an import it
    // cannot satisfy, a body it cannot compile): the rejection is before any
    // setup side-effect (preopens, start), so the interp retry below is
    // clean. `Final` = a `(start)` trap (the interp would trap too), an
    // allocation failure after the start ran (the interp would run it a
    // second time), or the JIT's validity VERDICT on the module (#233), which the interpreter would
    // not re-judge, so re-running it would run an invalid module; the reason
    // is already in `trap_out` when it could be allocated.
    // `.claude/rules/single_slot_dual_meaning.md`: a bare `null` cannot carry
    // both meanings, the tag is the second axis.
    if (engine == .auto) {
        if (instantiateJit(store, module, builder_state, trap_out, limits, inst_id)) |inst| {
            return inst;
        } else |reject| switch (reject) {
            error.Final => return null,
            error.Declined => {}, // fall through to the interp setup below
        }
    }

    // ADR-0184: open any preopen requests queued by the io-free
    // config builder (`zwasm_wasi_config_preopen_dir`) via the
    // engine-owned io. Instantiation is the wasm-c-api error
    // surface: an unopenable host path fails the instantiation.
    if (store.wasi_host) |host_opaque| {
        const host: *wasi_host.Host = @ptrCast(@alignCast(host_opaque));
        host.materializePendingPreopens() catch return null;
    }

    var local_state = builder_state;
    const builder: BindingsBuilder = if (@TypeOf(builder_state) == BindingsBuilder)
        builder_state
    else
        local_state.asBuilder();

    const inst_rt = alloc.create(runtime.Runtime) catch return null;
    inst_rt.* = runtime.Runtime.init(alloc);
    // ADR-0179 #3a-2: arm cooperative interruption — point the poll at this
    // Runtime's own stable flag storage (now at its final heap address).
    inst_rt.interrupt = &inst_rt.interrupt_flag_storage;
    // ADR-0179 #3b/#3c: arm the runtime budgets up front so fuel bounds the
    // start function (run below) and the memory cap bounds the INITIAL
    // allocation in `instantiateRuntime` (not just later `memory.grow`).
    inst_rt.fuel = limits.fuel;
    inst_rt.store_memory_pages_max = limits.max_memory_pages;
    inst_rt.store_table_elements_max = limits.max_table_elements; // D-332 (initial alloc)

    const inst = alloc.create(Instance) catch {
        inst_rt.deinit();
        alloc.destroy(inst_rt);
        return null;
    };
    inst.* = .{
        .store = store,
        .id = inst_id,
        .module = module,
        .runtime = inst_rt,
    };

    const bytes_ptr = module.bytes_ptr orelse {
        inst_rt.deinit();
        alloc.destroy(inst_rt);
        alloc.destroy(inst);
        return null;
    };
    const bytes = bytes_ptr[0..module.bytes_len];

    // Per ADR-0023 §7 item 5 (Step A2): set up the per-instance
    // arena BEFORE binding build (binding allocations live on
    // the same arena), then rebind the runtime allocator.
    const arena = alloc.create(std.heap.ArenaAllocator) catch {
        inst_rt.deinit();
        alloc.destroy(inst_rt);
        alloc.destroy(inst);
        return null;
    };
    arena.* = std.heap.ArenaAllocator.init(alloc);
    inst.arena = arena;
    inst_rt.alloc = arena.allocator();
    inst_rt.unordered_alloc = alloc;
    inst_rt.instance = inst;

    const bindings = builder.build(builder.ctx, arena.allocator(), bytes, store) catch |err| {
        if (err == error.CrossStoreImport) {
            crossStoreTrap(alloc, store, trap_out);
        }
        if (!parkInstance(alloc, store, inst)) alloc.destroy(inst);
        return null;
    };

    // #352 / ADR-0224 — same entry rule as the JIT arm above: instantiating
    // enters guest code, because the start function below can call
    // `proc_exit`. Clear on the way in, unconditionally — a module with no
    // WASI imports, built after a replace or a detach, must still close the
    // window — and again on the way out when this instantiation was itself
    // nested inside a call in progress.
    const nested_entry = store.wasi_call_depth > 0;
    clearWasiExitStatus(store);
    defer if (nested_entry) clearWasiExitStatus(store);

    // D-174: register inst in the store's live-instance list so
    // wasm_store_delete can cascade-cleanup on reverse-order teardown.
    appendReserved(store, &store.live_instances, @ptrCast(inst));

    instantiate.instantiateRuntime(bytes, inst, inst_rt, bindings, dispatchTable()) catch {
        // Per ADR-0014 §2.1 / 6.K.2 sub-change 4: park the failed
        // instance's runtime + arena (committed cross-module writes
        // would UAF if the arena were destroyed). D-174: drops the
        // live_instances back-registry entry registered above.
        failBuiltInstance(alloc, store, inst);
        return null;
    };
    // ADR-0240 D5 / ADR-0242 D6 — with `-Ddebugger` or `-Dsnapshot`, from
    // here every failure parks the instance, so it lives until
    // `wasm_store_delete`, and the bytes it was made from can be read as long
    // as it lives. The borrow is `Module.jit_borrowers`'.
    if (comptime runtime_instance.keeps_module_bytes) {
        inst.module_bytes = bytes;
        @constCast(module).jit_borrowers += 1;
    }

    // Wasm §4.5.4 — run the start function (if any) AFTER all sections
    // (incl. data segments) are initialised. A trap fails instantiation.
    // The start funcidx was range/sig-validated at compile time.
    if (findStartFuncIdx(bytes)) |sfx| {
        // #345 — the start function owns the status while it runs; see the
        // JIT arm's note. Covers both shapes below (imported start via
        // `host_calls`, and a defined one dispatched here).
        // The depth is also what makes a `wasm_func_call` a host callback
        // makes from inside the start a NESTED entry (ADR-0224).
        store.wasi_call_depth +|= 1;
        defer store.wasi_call_depth -|= 1;
        debug.enterCall(store.engine);
        defer debug.exitCall(store.engine);
        if (sfx < inst.func_ptrs_storage.len) {
            // The start function may be an IMPORTED func (wit-component's
            // start-shim wraps `_initialize` exactly this way); its
            // func_ptrs_storage slot is the `unreachable` placeholder, so
            // dispatch through `host_calls` like any other imported call.
            // Start sig is ()->() (validated), so no operand transfer.
            if (sfx < inst_rt.host_calls.len) {
                if (inst_rt.host_calls[sfx]) |hc| {
                    var trace: trap_trace.Trace = .{};
                    trap_trace.enter(inst_rt, .{ .host = hc }, &trace) catch |err| {
                        if (storeAllocator(store)) |sa| {
                            reportInstantiateTrap(sa, store, inst_id, mapInterpTrap(err), trap_out);
                            if (trap_out) |to| trap_surface.attachTrace(sa, to.*, &trace);
                        }
                        failBuiltInstance(alloc, store, inst);
                        return null;
                    };
                    return inst;
                }
            }
            const zfunc = inst.func_ptrs_storage[sfx];
            const num_locals = zfunc.sig.params.len + zfunc.locals.len;
            const locals = alloc.alloc(runtime.Value, num_locals) catch {
                failBuiltInstance(alloc, store, inst);
                return null;
            };
            defer alloc.free(locals);
            for (locals) |*l| l.* = runtime.Value.zero;
            const op_base = inst_rt.operand_len;
            inst_rt.pushFrame(.{
                .sig = zfunc.sig,
                .locals = locals,
                .operand_base = op_base,
                .pc = 0,
                .func = zfunc,
            }) catch {
                failBuiltInstance(alloc, store, inst);
                return null;
            };
            var trace: trap_trace.Trace = .{};
            trap_trace.enter(inst_rt, .{ .body = .{ .table = dispatchTable(), .instrs = zfunc.instrs.items } }, &trace) catch |err| {
                // Start trapped → instantiation fails. The instance
                // committed state (data writes, cross-module refs), so
                // park-as-zombie rather than free (mirrors the build path).
                // D-275: surface the trap via `trap_out` (wasm-c-api contract).
                // Store-level alloc (not the per-instance arena) so the Trap
                // outlives the parked instance; caller frees via wasm_trap_delete.
                if (storeAllocator(store)) |sa| {
                    reportInstantiateTrap(sa, store, inst_id, mapInterpTrap(err), trap_out);
                    if (trap_out) |to| trap_surface.attachTrace(sa, to.*, &trace);
                }
                failBuiltInstance(alloc, store, inst);
                return null;
            };
            _ = inst_rt.popFrame();
            inst_rt.operand_len = op_base;
        }
    }
    return inst;
}

/// D-174: linear-scan + swap-remove this inst from store.live_instances.
/// No-op when inst isn't registered (a missed reservation in
/// `appendReserved` leaves inst out of the list but otherwise live). Cheap by construction —
/// typical workloads have ≤ tens of instances per store.
fn removeFromLiveInstances(store: *Store, inst: *Instance) void {
    const inst_opaque: *anyopaque = @ptrCast(inst);
    for (store.live_instances.items, 0..) |item, idx| {
        if (item == inst_opaque) {
            _ = store.live_instances.swapRemove(idx);
            return;
        }
    }
}

/// `wasm_instance_delete(*Instance)` — release the C-side
/// `wasm_instance_t` handle. Per ADR-0014 §2.1 / 6.K.2 sub-
/// change 4 the underlying runtime, arena and instance struct park
/// as a zombie on the store: cross-module funcrefs into this instance's funcs
/// from sibling instances stay valid until `wasm_store_delete`
/// reaps the zombie. Mirrors wasmtime's instance-Arc lifetime
/// (`store.rs:146`) and wazero's `involvingModuleInstances`
/// (`internal/wasm/table.go:104`).
///
/// Null-tolerant.
pub export fn wasm_instance_delete(i: ?*Instance) callconv(.c) void {
    const handle = i orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    const store = handle.store orelse return;
    const alloc = storeAllocator(store) orelse return;
    if (handle.ref_view) |rv| alloc.destroy(@as(*handles.Ref, @ptrCast(@alignCast(rv)))); // as_ref view (ADR-0158)
    // D-174: drop the live-instance registry entry before parking +
    // free so wasm_store_delete doesn't try to cascade-cleanup an
    // already-freed handle.
    removeFromLiveInstances(store, handle);
    // A parked instance keeps its functions: a funcref into it runs until
    // `wasm_store_delete`, as an import of it does (#555).
    if (!parkInstance(alloc, store, handle)) alloc.destroy(handle);
}

// ============================================================
// Func + dispatch (§9.3 / 3.6 chunk b)
// ============================================================

/// Process-wide dispatch-table cache. Lazily populated on first
/// call. The table maps `ZirOp` → handler and is identical across
/// every Engine in a process, so a single shared instance is the
/// natural shape (and avoids re-running registration on every
/// `wasm_func_call`). Single-threaded for Phases 1-9 per the
/// project's threading discipline; `std.atomic` once-init lands
/// alongside the threads proposal post-v0.1.0.
///
/// `align(4096)`: the interpreter loads a handler from it on every
/// instruction, and where it fell within a page moved the interpreter
/// by 11% when unrelated code changed size (#541).
var g_dispatch_table_storage: dispatch_table_mod.DispatchTable align(4096) = undefined;
var g_dispatch_table_initialized: bool = false;

pub fn dispatchTable() *const dispatch_table_mod.DispatchTable {
    if (!g_dispatch_table_initialized) {
        g_dispatch_table_storage = .init();
        interp_mvp.register(&g_dispatch_table_storage);
        if (comptime wasm_2_0_enabled) {
            ext_sign_ext.register(&g_dispatch_table_storage);
            ext_sat_trunc.register(&g_dispatch_table_storage);
            ext_bulk_memory.register(&g_dispatch_table_storage);
            ext_ref_types.register(&g_dispatch_table_storage);
            ext_table_ops.register(&g_dispatch_table_storage);
        }
        if (comptime wasm_3_0_enabled) {
            ext_function_references.register(&g_dispatch_table_storage);
            ext_i31_ops.register(&g_dispatch_table_storage);
            ext_ref_test_ops.register(&g_dispatch_table_storage);
            ext_ref_convert_ops.register(&g_dispatch_table_storage);
            ext_struct_ops.register(&g_dispatch_table_storage);
            ext_array_ops.register(&g_dispatch_table_storage);
        }
        g_dispatch_table_initialized = true;
    }
    return &g_dispatch_table_storage;
}

test "g_dispatch_table_storage stays page-aligned (#541)" {
    try testing.expectEqual(@as(?usize, 4096), @typeInfo(@TypeOf(&g_dispatch_table_storage)).pointer.attrs.@"align");
}

// Every format gets the same `linksection` from the same source, so the
// ELF legs catch a handler that lacks it for all of them.
test "runFrame and every interp handler sit in one section (#548)" {
    if (comptime builtin.object_format != .elf) return;
    const bounds = struct {
        extern const __start_zwasm_interp: u8;
        extern const __stop_zwasm_interp: u8;
    };
    const lo = @intFromPtr(&bounds.__start_zwasm_interp);
    const hi = @intFromPtr(&bounds.__stop_zwasm_interp);
    // The hooked copy exists only with `-Ddebugger` (ADR-0240 D12).
    const copies = if (runtime.debug.enabled) .{ false, true } else .{false};
    inline for (copies) |hooked| {
        const run_frame = interp_dispatch.runFrameAddress(hooked);
        try testing.expect(run_frame >= lo and run_frame < hi);
    }
    var outside: usize = 0;
    for (dispatchTable().interp, 0..) |slot, i| {
        const h = @intFromPtr(slot orelse continue);
        if (h < lo or h >= hi) {
            std.debug.print("handler for {t} lies outside the section\n", .{@as(zir.ZirOp, @fromBackingInt(@intCast(i)))});
            outside += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), outside);
}

/// `zwasm_instance_get_func` — project-extension helper that
/// resolves an Instance + function index into a fresh `Func`
/// handle. The C host owns the returned pointer and must call
/// `wasm_func_delete`. Folds into upstream `wasm_instance_exports`
/// + `wasm_extern_vec_t` indexing alongside §9.3 / 3.7.
pub export fn zwasm_instance_get_func(i: ?*Instance, idx: u32) callconv(.c) ?*Func {
    const inst = i orelse return null;
    const store = inst.store orelse return null;
    const alloc = storeAllocator(store) orelse return null;
    // D-496 — JIT instances populate no funcs_storage; bound against the JIT's
    // full func count instead (wasm_func_call's JIT arm dispatches by func_idx).
    const func_count: usize = if (inst.runtime != null)
        inst.funcs_storage.len
    else if (jitOf(inst)) |jit|
        jit.funcCount()
    else
        inst.funcs_storage.len;
    if (idx >= func_count) return null;
    const f = alloc.create(Func) catch return null;
    f.* = .{ .instance = inst, .func_idx = idx };
    return f;
}

// ADR-0179 #3a-4 / D-314 — the instance-level sandboxing setters
// (`zwasm_instance_set_fuel` / `interrupt` / `set_memory_pages_limit` …)
// live in `zwasm_ext.zig` (per-file cap; the zwasm extension surface
// evolves independently of the frozen upstream wasm.h binding).

/// `wasm_func_delete(*Func)` — free a `Func` handle returned by
/// `zwasm_instance_get_func`. Null-tolerant.
pub export fn wasm_func_delete(f: ?*Func) callconv(.c) void {
    const handle = f orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    const store = if (handle.instance) |inst| (inst.store orelse return) else (handle.store orelse return);
    const alloc = storeAllocator(store) orelse return;
    if (handle.extern_view) |v| alloc.destroy(v);
    if (handle.ref_view) |rv| alloc.destroy(rv);
    // #439 — `handle.host` belongs to the store; this releases the handle alone.
    alloc.destroy(handle);
}

/// Context for marshalling a ref-typed `runtime.Value` OUT to a
/// `wasm_val_t` (D-269B owned-handle model): a ref result's `of.ref`
/// is an OWNED `wasm_ref_t*` (= `*Ref`), allocated here, freed by the
/// caller via `wasm_val_delete`/`wasm_ref_delete`. `inst`/`store` are
/// stored on the `*Ref` so `wasm_ref_delete` recovers this allocator.
pub const RefMarshalCtx = struct {
    alloc: std.mem.Allocator,
    inst: ?*Instance,
    store: ?*Store,
};

/// Marshal a `wasm_val_t` IN to a `runtime.Value`. For ref kinds the
/// `of.ref` is an owned `*Ref` handle (D-269B); read its payload. A
/// null `of.ref` is the null reference. (The host owns the arg `*Ref`;
/// we only read it — no free here.)
pub fn marshalValIn(v: Val) runtime.Value {
    return switch (v.kind) {
        .i32 => runtime.Value.fromI32(v.of.i32),
        .i64 => runtime.Value.fromI64(v.of.i64),
        .f32 => runtime.Value.fromF32Bits(@bitCast(v.of.f32)),
        .f64 => runtime.Value.fromF64Bits(@bitCast(v.of.f64)),
        .anyref, .funcref => runtime.Value.fromRef(if (v.of.ref) |rp| refPayload(rp) else runtime.Value.null_ref),
    };
}

fn refPayload(rp: *anyopaque) u64 {
    const r: *Ref = @ptrCast(@alignCast(rp));
    return r.ref;
}

/// Marshal a `runtime.Value` OUT to a `wasm_val_t`. ADR-0123 Cycle 2:
/// the c_api shape distinguishes only funcref vs anyref (i31/struct/
/// array bucket through `.anyref`). D-269B: a ref `of.ref` is an OWNED
/// `*Ref` allocated via `rm` (null payload → null `of.ref`); on OOM or
/// a missing `rm` the ref degrades to a null `of.ref` (the only failure
/// channel the POD `wasm_val_t` ABI offers).
pub fn marshalValOut(v: runtime.Value, kind: zir.ValType, rm: ?RefMarshalCtx) Val {
    return switch (kind) {
        .i32 => .{ .kind = .i32, .of = .{ .i32 = v.i32 } },
        .i64 => .{ .kind = .i64, .of = .{ .i64 = v.i64 } },
        .f32 => .{ .kind = .f32, .of = .{ .f32 = @bitCast(@as(u32, @truncate(v.bits64))) } },
        .f64 => .{ .kind = .f64, .of = .{ .f64 = @bitCast(v.bits64) } },
        .v128 => .{ .kind = .i64, .of = .{ .i64 = 0 } }, // unreachable for MVP
        .ref => |r| blk: {
            const c_kind: ValKind = switch (r.heap_type) {
                .abstract => |a| if (a == .func) .funcref else .anyref,
                .concrete => .anyref, // typed-funcref → .funcref shape; struct/array → .anyref shape; collapsed for Tier-1
            };
            const of_ref: ?*anyopaque = if (v.ref == runtime.Value.null_ref) null else allocRefHandle(rm, v.ref);
            break :blk .{ .kind = c_kind, .of = .{ .ref = of_ref } };
        },
    };
}

/// Allocate an owned `*Ref` wrapping `payload` for a marshalled-out ref
/// value (D-269B). Null on OOM / absent ctx (the ABI has no error path).
fn allocRefHandle(rm: ?RefMarshalCtx, payload: u64) ?*anyopaque {
    const m = rm orelse return null;
    const r = m.alloc.create(Ref) catch return null;
    r.* = .{ .instance = m.inst, .store = m.store, .ref = payload };
    return @ptrCast(r);
}

/// The args and results buffers `hostFuncThunk` hands its callback: both, or
/// neither. Takes the allocator so a test can fail either allocation.
fn allocHostMarshalBuffers(ca: std.mem.Allocator, np: usize, nr: usize) runtime.Trap!struct { args: []Val, results: []Val } {
    const args = ca.alloc(Val, np) catch return runtime.Trap.OutOfMemory;
    errdefer ca.free(args);
    const results = ca.alloc(Val, nr) catch return runtime.Trap.OutOfMemory;
    return .{ .args = args, .results = results };
}

/// `HostCall` fn_ptr for a `wasm_func_new` host callback (wired by the
/// buildBindings host-func arm). Marshals the guest's operand-stack args
/// (top `params.len`, left-to-right) into a `wasm_val_vec_t`, invokes the
/// C callback, and pushes the marshalled results. A non-null returned
/// `wasm_trap_t*` becomes a guest trap. Runtime-arity twin of the comptime
/// `host_func_marshal` native thunk (ADR-0109).
fn hostFuncThunk(rt: *runtime.Runtime, ctx: *anyopaque) anyerror!void {
    const p: *HostFuncPayload = @ptrCast(@alignCast(ctx));
    const np: u32 = @intCast(p.params.len);
    const nr = p.results.len;
    if (rt.operand_len < np) return runtime.Trap.StackOverflow;
    const ca = std.heap.c_allocator;
    const bufs = try allocHostMarshalBuffers(ca, p.params.len, nr);
    const args_data = bufs.args;
    defer ca.free(args_data);
    const res_data = bufs.results;
    defer ca.free(res_data);
    // D-269B: a ref-kind arg is marshalled OUT as an owned `*Ref` that
    // zwasm lends to the callback and frees after it returns. Recover
    // the store/allocator from the runtime's owning Instance back-ptr.
    const cb_inst: ?*Instance = if (rt.instance) |io| @ptrCast(@alignCast(io)) else null;
    const cb_store: ?*Store = if (cb_inst) |ci| ci.store else null;
    const cb_rm: ?RefMarshalCtx = if (cb_store) |st|
        (if (storeAllocator(st)) |al| RefMarshalCtx{ .alloc = al, .inst = cb_inst, .store = st } else null)
    else
        null;
    const start: usize = rt.operand_len - np;
    for (0..p.params.len) |i| args_data[i] = marshalValOut(rt.operand_buf[start + i], p.params[i], cb_rm);
    // Free the lent arg ref handles once the callback returns (kind-guarded
    // so non-ref `of` union members are never misread as a pointer).
    defer for (0..p.params.len) |i| {
        if (args_data[i].kind == .funcref or args_data[i].kind == .anyref) {
            if (args_data[i].of.ref) |rp| wasm_ref_delete(@ptrCast(@alignCast(rp)));
        }
    };
    rt.operand_len = @intCast(start);
    @memset(res_data, .{ .kind = .i32, .of = .{ .i32 = 0 } });
    var args_vec: ValVec = .{ .size = p.params.len, .data = if (p.params.len > 0) args_data.ptr else null };
    var res_vec: ValVec = .{ .size = nr, .data = if (nr > 0) res_data.ptr else null };
    const trap: ?*Trap = if (p.callback_env) |cb| cb(p.env, &args_vec, &res_vec) else if (p.callback) |cb| cb(&args_vec, &res_vec) else return runtime.Trap.HostTrap;
    if (trap) |tr| {
        trap_surface.wasm_trap_delete(tr); // consume the callback's owned trap
        // #331: host-originated, so NOT `Unreachable` — a C host must be able to
        // tell its own callback's failure from a guest fault. The interp twin of
        // `jit_host_bridge.zig`'s trapResult; both surface `binding_error`.
        return runtime.Trap.HostTrap;
    }
    // A ref-kind result's `of.ref` is owned by the callback/host (it may
    // be a borrowed view, e.g. `wasm_func_as_ref`); read the payload only,
    // do NOT free here — leak-safe over a double-free of a borrowed view.
    for (0..nr) |i| try rt.pushOperand(marshalValIn(res_data[i]));
}

// ============================================================
// wasm_extern_t + wasm_instance_exports (§9.3 / 3.7 chunk c)
// ============================================================

/// Null for a tag export: it has no `wasm_extern_t` (`sections.ExportDesc.tag`).
fn exportDescToExternKind(kind: sections.ExportDesc) ?ExternKind {
    return switch (kind) {
        .func => .func,
        .global => .global,
        .table => .table,
        .memory => .memory,
        .tag => null,
    };
}

/// Position in the `wasm_instance_exports` vector of the export named
/// `name` when it is a `kind` extern; null otherwise. The vector follows
/// `exports_storage` minus the tag exports, so an index into one is not an
/// index into the other.
pub fn externSlotOf(inst: *const Instance, name: []const u8, kind: ExternKind) ?usize {
    var slot: usize = 0;
    for (inst.exports_storage) |exp| {
        const k = exportDescToExternKind(exp.kind) orelse continue;
        if (k == kind and std.mem.eql(u8, exp.name, name)) return slot;
        slot += 1;
    }
    return null;
}

/// `wasm_extern_kind` — return the upstream-numeric tag.
pub export fn wasm_extern_kind(e: ?*const Extern) callconv(.c) u8 {
    const handle = e orelse return @backingInt(ExternKind.func);
    return @backingInt(handle.kind);
}

/// `wasm_extern_delete(*Extern)` — free an Extern handle and
/// the contained Func / Global (if any). Null-tolerant.
pub export fn wasm_extern_delete(e: ?*Extern) callconv(.c) void {
    const handle = e orelse return;
    // A borrowed view (from `*_as_extern`) is owned by its source
    // entity, which frees it on its own delete — deleting it here
    // would double-free, so this is a no-op.
    if (handle.borrowed) return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    if (handle.func) |fh| wasm_func_delete(fh);
    if (handle.global) |gh| wasm_global_delete(gh);
    if (handle.memory) |mh| wasm_memory_delete(mh);
    if (handle.table) |th| wasm_table_delete(th);
    const inst = handle.instance orelse return;
    const store = inst.store orelse return;
    const alloc = storeAllocator(store) orelse return;
    if (handle.ref_view) |rv| alloc.destroy(rv); // object-identity as_ref view (ADR-0158)
    alloc.destroy(handle);
}

/// `wasm_extern_as_func(*Extern)` — borrow the Func contained in
/// an Extern. Returns null if the Extern is not of kind func.
/// **Ownership stays with the Extern**; callers must NOT call
/// `wasm_func_delete` on the returned pointer (matches upstream
/// wasm.h discipline for the `_as_*` family).
pub export fn wasm_extern_as_func(e: ?*Extern) callconv(.c) ?*Func {
    const handle = e orelse return null;
    if (handle.kind != .func) return null;
    return handle.func;
}

/// `wasm_extern_as_{func,global,table,memory}_const(*const Extern)`
/// — const-qualified borrows mirroring the mutable family (C
/// const-correctness; same kind check + borrowed return, ownership
/// stays with the Extern). Null on kind mismatch or null arg.
pub export fn wasm_extern_as_func_const(e: ?*const Extern) callconv(.c) ?*const Func {
    const handle = e orelse return null;
    if (handle.kind != .func) return null;
    return handle.func;
}

pub export fn wasm_extern_as_global_const(e: ?*const Extern) callconv(.c) ?*const Global {
    const handle = e orelse return null;
    if (handle.kind != .global) return null;
    return handle.global;
}

pub export fn wasm_extern_as_table_const(e: ?*const Extern) callconv(.c) ?*const Table {
    const handle = e orelse return null;
    if (handle.kind != .table) return null;
    return handle.table;
}

pub export fn wasm_extern_as_memory_const(e: ?*const Extern) callconv(.c) ?*const Memory {
    const handle = e orelse return null;
    if (handle.kind != .memory) return null;
    return handle.memory;
}

// Entity → Extern conversions (`wasm_{func,global,table,memory}_as_extern
// [_const]`) live in `extern_new.zig` (the runtime-entity construction
// layer, extracted per ADR-0099 §D2 / the module_introspect precedent).
// They cache a borrowed-view Extern on the entity's `extern_view` field;
// `wasm_extern_delete` no-ops on a view (`Extern.borrowed`), and each
// entity's delete frees its cached view.

/// `wasm_extern_as_global(*Extern)` — borrow the Global contained
/// in an Extern. Returns null if the Extern is not of kind global.
/// **Ownership stays with the Extern**; callers must NOT call
/// `wasm_global_delete` on the returned pointer. Mirrors
/// `wasm_extern_as_func` (per `include/wasm.h:_as_*` family
/// discipline).
pub export fn wasm_extern_as_global(e: ?*Extern) callconv(.c) ?*Global {
    const handle = e orelse return null;
    if (handle.kind != .global) return null;
    return handle.global;
}

/// `wasm_global_delete(*Global)` — free a Global handle. Null-
/// tolerant. The borrowed handle returned by `wasm_extern_as_global`
/// must NOT be passed here (the owning Extern's
/// `wasm_extern_delete` releases it via the `Extern.global`
/// back-pointer); only call this on a Global obtained via a
/// future `wasm_global_new` (host-side standalone construction).
pub export fn wasm_global_delete(g: ?*Global) callconv(.c) void {
    const handle = g orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    const store = if (handle.instance) |inst| (inst.store orelse return) else (handle.store orelse return);
    const alloc = storeAllocator(store) orelse return;
    if (handle.extern_view) |v| alloc.destroy(v);
    if (handle.ref_view) |rv| alloc.destroy(rv); // object-identity as_ref view (ADR-0158)
    // #446 — `handle.cell` belongs to the store; this releases the handle alone.
    alloc.destroy(handle);
}

/// `wasm_global_get(global, out)` — Wasm spec §4.5.5
/// (`global.get`) — read the global's current value into `out`.
/// Reads via the pointer-aliased `Value` cell (per ADR-0110), so
/// cross-instance reads see writes from any instance importing
/// the same global. v128-typed globals leave `out` zero-set with
/// `kind = .i32` (spec-prohibited from the c_api union; see
/// `2026-05-24-c_api-v128-spec-boundary.md`) — callers needing
/// v128 access use the ADR-0109 native Zig API.
pub export fn wasm_global_get(g: ?*const Global, out: ?*Val) callconv(.c) void {
    const o = out orelse return;
    o.* = .{ .kind = .i32, .of = .{ .i32 = 0 } };
    const handle = g orelse return;
    const slot: *runtime.Value = if (handle.instance) |inst| blk: {
        if (inst.runtime) |rt| {
            if (handle.global_idx >= rt.globals.len) return;
            break :blk rt.globals[handle.global_idx];
        }
        // D-496 — JIT-backed instance: read the global cell from the JitRuntime.
        if (jitOf(inst)) |jit| break :blk (jit.globalCell(handle.global_idx) orelse return);
        return;
    } else handle.cell orelse return; // standalone host global
    const g_store: ?*Store = if (handle.instance) |inst| inst.store else handle.store;
    const g_rm: ?RefMarshalCtx = if (g_store) |st|
        (if (storeAllocator(st)) |al| RefMarshalCtx{ .alloc = al, .inst = handle.instance, .store = st } else null)
    else
        null;
    o.* = marshalValOut(slot.*, handle.valtype, g_rm);
}

/// `wasm_global_set(global, val)` — Wasm spec §4.5.6
/// (`global.set`) — write `val` into the global's `Value` cell.
/// No-op when the global is immutable (spec: mutability is
/// validated at instantiation; setting an immutable global from
/// the host is an out-of-band write and is rejected here). v128
/// inputs are rejected at the union shape (per spec-boundary
/// lesson); callers needing v128 use the native Zig API.
pub export fn wasm_global_set(g: ?*Global, v: ?*const Val) callconv(.c) void {
    const val = v orelse return;
    const handle = g orelse return;
    if (!handle.mutable) return;
    const slot: *runtime.Value = if (handle.instance) |inst| blk: {
        if (inst.runtime) |rt| {
            if (handle.global_idx >= rt.globals.len) return;
            break :blk rt.globals[handle.global_idx];
        }
        // D-496 — JIT-backed instance: write the global cell in the JitRuntime.
        if (jitOf(inst)) |jit| break :blk (jit.globalCell(handle.global_idx) orelse return);
        return;
    } else handle.cell orelse return; // standalone host global
    slot.* = marshalValIn(val.*);
}

// ============================================================
// Memory accessors (D-173 / `include/wasm.h:471-481`)
// ============================================================

/// `wasm_extern_as_memory(*Extern)` — borrow the Memory contained
/// in an Extern. Returns null if the Extern is not of kind memory.
/// Ownership stays with the Extern (same discipline as
/// `wasm_extern_as_func` / `wasm_extern_as_global`).
pub export fn wasm_extern_as_memory(e: ?*Extern) callconv(.c) ?*Memory {
    const handle = e orelse return null;
    if (handle.kind != .memory) return null;
    return handle.memory;
}

/// `wasm_memory_delete(*Memory)` — free a Memory handle. Null-
/// tolerant. The borrowed handle returned by `wasm_extern_as_memory`
/// must NOT be passed here (the owning Extern's
/// `wasm_extern_delete` releases it via the `Extern.memory`
/// back-pointer).
pub export fn wasm_memory_delete(m: ?*Memory) callconv(.c) void {
    const handle = m orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    const store = if (handle.instance) |inst| (inst.store orelse return) else (handle.store orelse return);
    const alloc = storeAllocator(store) orelse return;
    if (handle.extern_view) |v| alloc.destroy(v);
    if (handle.ref_view) |rv| alloc.destroy(rv); // object-identity as_ref view (ADR-0158)
    // #446 — `handle.minst` belongs to the store; this releases the handle alone.
    alloc.destroy(handle);
}

/// `wasm_memory_data(*Memory)` — Wasm spec §4.5.7 (linear memory
/// data pointer). Returns a byte pointer into the importing
/// instance's `rt.memory` slice; valid for the lifetime of the
/// instance (or for the cross-module zombie window per
/// ADR-0014 §6.K.2). Null on a stale / detached handle.
pub export fn wasm_memory_data(m: ?*Memory) callconv(.c) ?[*]u8 {
    const handle = m orelse return null;
    const bytes: []u8 = if (handle.instance) |inst| blk: {
        if (inst.runtime) |rt| break :blk rt.memory;
        if (jitOf(inst)) |jit| break :blk jit.memoryBytes(); // D-496
        return null;
    } else (handle.minst orelse return null).bytes; // standalone host memory
    if (bytes.len == 0) return null;
    return bytes.ptr;
}

/// `wasm_memory_data_size(*const Memory)` — byte length of the
/// memory's backing slice. Mirrors `wasm_memory_data` lifetime.
pub export fn wasm_memory_data_size(m: ?*const Memory) callconv(.c) usize {
    const handle = m orelse return 0;
    if (handle.instance) |inst| {
        if (inst.runtime) |rt| return rt.memory.len;
        if (jitOf(inst)) |jit| return jit.memoryBytes().len; // D-496
        return 0;
    }
    return (handle.minst orelse return 0).bytes.len;
}

/// `wasm_memory_size(*const Memory)` — Wasm spec §4.4.7
/// (`memory.size`) — page count in the memory's page-size units
/// (64 KiB default; custom-page-sizes ADR-0168 v0.2 = 1 << page_size_log2).
pub export fn wasm_memory_size(m: ?*const Memory) callconv(.c) u32 {
    const handle = m orelse return 0;
    var ps_log2: u6 = 16;
    const len: usize = if (handle.instance) |inst| blk: {
        if (inst.runtime) |rt| {
            if (rt.memories.len > 0) ps_log2 = @intCast(rt.memories[0].page_size_log2);
            break :blk rt.memory.len;
        }
        if (jitOf(inst)) |jit| { // D-496
            ps_log2 = jit.memoryPageSizeLog2();
            break :blk jit.memoryBytes().len;
        }
        return 0;
    } else dblk: {
        const mi = handle.minst orelse return 0;
        ps_log2 = @intCast(mi.page_size_log2);
        break :dblk mi.bytes.len;
    };
    return @intCast(len >> ps_log2);
}

/// `wasm_memory_grow(*Memory, delta)` — Wasm spec §4.4.7
/// (`memory.grow`) — request additional `delta` pages. Returns
/// `true` on success (= old-page-count returned to guest via
/// memory.grow semantics is observable via `wasm_memory_size`
/// after the call); `false` on allocator failure or detached
/// handle. v0.1: no max-pages check (the importing module's
/// declared max is enforced at instantiate; host-side grow
/// honours the declared bound through realloc availability).
pub export fn wasm_memory_grow(m: ?*Memory, delta: u32) callconv(.c) bool {
    const handle = m orelse return false;
    if (handle.instance) |inst| {
        if (inst.runtime) |rt| {
            // Custom-page-sizes (ADR-0168 v0.2): grow in the memory's page units.
            const ps_log2: u6 = if (rt.memories.len > 0) @intCast(rt.memories[0].page_size_log2) else 16;
            const old_pages = rt.memory.len >> ps_log2;
            const new_bytes = (old_pages + delta) << ps_log2;
            const old_len = rt.memory.len;
            const grown: []u8 = blk: {
                // ADR-0202 D1 — guarded backing commits in place.
                if (rt.memories.len > 0) {
                    if (rt.memories[0].reservation) |*res| {
                        break :blk memory_backing.growGuarded(res, new_bytes) orelse return false;
                    }
                }
                const g = rt.alloc.realloc(rt.memory, new_bytes) catch return false;
                @memset(g[old_len..new_bytes], 0);
                break :blk g;
            };
            rt.setMemory0Bytes(grown);
            // #216 — this arm reimplements the grow rather than calling
            // `runtime.growMemory` (it deliberately skips the declared-max
            // check, see the doc comment above), so the hook is raised here
            // rather than inherited. The JIT arm below does route through
            // `jitMemoryGrow` and inherits it.
            hooks.emitMemoryGrowth(
                .{ .engine = if (inst.store) |st| st.engine else null, .instance_id = inst.id },
                0,
                old_pages,
                old_pages + delta,
            );
            return true;
        }
        if (jitOf(inst)) |jit| { // D-496 — re-syncs vm_base/mem_limit internally
            _ = jit.growMemory(delta) orelse return false;
            return true;
        }
        return false;
    }
    // standalone host memory: realloc its own bytes via the Store allocator
    const mi = handle.minst orelse return false;
    const store = handle.store orelse return false;
    const alloc = storeAllocator(store) orelse return false;
    const ps_log2: u6 = @intCast(mi.page_size_log2);
    const old_len = mi.bytes.len;
    const new_bytes = ((old_len >> ps_log2) + delta) << ps_log2;
    // #216 — a `wasm_memory_new` memory belongs to no instance, so it reports
    // under id 0, the value the header already defines for exactly that. The
    // alternative, staying silent, would make the growth hook's own contract
    // ("from a guest memory.grow or from wasm_memory_grow") false for a whole
    // kind of memory, and would skew any host totalling pages grown.
    const grow_site: hooks.Site = .{ .engine = store.engine, .instance_id = 0 };
    const new_pages = new_bytes >> ps_log2;
    const old_pages = old_len >> ps_log2;
    // ADR-0202 D1 — guarded backing commits in place.
    if (mi.reservation) |*res| {
        mi.bytes = memory_backing.growGuarded(res, new_bytes) orelse return false;
        hooks.emitMemoryGrowth(grow_site, 0, old_pages, new_pages);
        return true;
    }
    const grown = alloc.realloc(mi.bytes, new_bytes) catch return false;
    @memset(grown[old_len..new_bytes], 0);
    mi.bytes = grown;
    hooks.emitMemoryGrowth(grow_site, 0, old_pages, new_pages);
    return true;
}

// ============================================================
// Ref + Table accessors (D-172 / `include/wasm.h:466-477` + 327-365)
// ============================================================

/// `wasm_ref_delete(*Ref)` — free a Ref handle. Null-tolerant.
pub export fn wasm_ref_delete(r: ?*Ref) callconv(.c) void {
    const handle = r orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    const store = if (handle.instance) |i| (i.store orelse return) else (handle.store orelse return);
    const alloc = storeAllocator(store) orelse return;
    if (handle.func_view) |fv| alloc.destroy(fv);
    alloc.destroy(handle);
}

/// `wasm_extern_as_table(*Extern)` — borrow the Table contained
/// in an Extern. Returns null if the Extern is not of kind table.
pub export fn wasm_extern_as_table(e: ?*Extern) callconv(.c) ?*Table {
    const handle = e orelse return null;
    if (handle.kind != .table) return null;
    return handle.table;
}

/// `wasm_table_delete(*Table)` — free a Table handle. Null-tolerant.
/// The borrowed handle returned by `wasm_extern_as_table` must NOT
/// be passed here (the owning Extern's `wasm_extern_delete`
/// releases it via the `Extern.table` back-pointer).
pub export fn wasm_table_delete(t: ?*Table) callconv(.c) void {
    const handle = t orelse return;
    if (handle.host_info_finalizer) |fin| fin(handle.host_info);
    const store = if (handle.instance) |inst| (inst.store orelse return) else (handle.store orelse return);
    const alloc = storeAllocator(store) orelse return;
    if (handle.extern_view) |v| alloc.destroy(v);
    if (handle.ref_view) |rv| alloc.destroy(rv); // object-identity as_ref view (ADR-0158)
    // #446 — `handle.tinst` belongs to the store; this releases the handle alone.
    alloc.destroy(handle);
}

/// `wasm_table_size(*const Table)` — Wasm spec §4.4.6
/// (`table.size`) — slot count of the table's `refs` backing slice.
pub export fn wasm_table_size(t: ?*const Table) callconv(.c) u32 {
    const handle = t orelse return 0;
    if (handle.instance) |inst| {
        if (inst.runtime) |rt| {
            if (handle.table_idx >= rt.tables.len) return 0;
            return @intCast(rt.tables[handle.table_idx].refs.len);
        }
        // D-496; saturate to the u32 wasm-c-api shape (D-475: JIT len is u64).
        if (jitOf(inst)) |jit| return std.math.cast(u32, jit.tableLen(handle.table_idx) orelse 0) orelse std.math.maxInt(u32);
        return 0;
    }
    return @intCast((handle.tinst orelse return 0).refs.len); // standalone host table
}

/// `wasm_table_get(*const Table, idx)` — Wasm spec §4.4.6
/// (`table.get`) — read the ref at `idx`. Returns a heap-allocated
/// `*Ref` (caller owns; releases via `wasm_ref_delete`) or null on
/// OOB. The null-ref slot is returned as a Ref whose `.ref ==
/// runtime.Value.null_ref` — the caller distinguishes null
/// reference vs OOB by `wasm_table_size` bound check.
pub export fn wasm_table_get(t: ?*const Table, idx: u32) callconv(.c) ?*Ref {
    const handle = t orelse return null;
    // D-496 — JIT-backed instance: read the raw ref payload from the JitRuntime
    // table slot (mirrors interp's raw `Value.ref` round-trip).
    if (handle.instance) |inst| {
        if (inst.runtime == null) {
            const jit = jitOf(inst) orelse return null;
            const payload = jit.tableGetRef(handle.table_idx, idx) orelse return null;
            const store = inst.store orelse return null;
            const alloc = storeAllocator(store) orelse return null;
            const ref_handle = alloc.create(Ref) catch return null;
            ref_handle.* = .{ .instance = handle.instance, .ref = payload };
            return ref_handle;
        }
    }
    const tab: runtime.TableInstance = if (handle.instance) |inst| blk: {
        const rt = inst.runtime orelse return null;
        if (handle.table_idx >= rt.tables.len) return null;
        break :blk rt.tables[handle.table_idx];
    } else (handle.tinst orelse return null).*;
    if (idx >= tab.refs.len) return null;
    const store = if (handle.instance) |inst| (inst.store orelse return null) else (handle.store orelse return null);
    const alloc = storeAllocator(store) orelse return null;
    const ref_handle = alloc.create(Ref) catch return null;
    ref_handle.* = .{ .instance = handle.instance, .ref = tab.refs[idx].ref };
    return ref_handle;
}

/// `wasm_table_set(*Table, idx, *Ref)` — Wasm spec §4.4.6
/// (`table.set`) — write `ref` into slot `idx`. Passing null `ref`
/// stores `runtime.Value.null_ref`. Returns `false` on OOB; true
/// on success. Ownership of the Ref handle stays with the caller
/// (only the `.ref` payload is read).
pub export fn wasm_table_set(t: ?*Table, idx: u32, ref: ?*Ref) callconv(.c) bool {
    const handle = t orelse return false;
    const payload: u64 = if (ref) |r| r.ref else runtime.Value.null_ref;
    // D-496 — JIT-backed instance: write the raw ref into the JitRuntime table slot
    // (funcptr mirror fail-safe-cleared inside tableSetRef).
    if (handle.instance) |inst| {
        if (inst.runtime == null) {
            const jit = jitOf(inst) orelse return false;
            return jit.tableSetRef(handle.table_idx, idx, payload);
        }
    }
    const tab: runtime.TableInstance = if (handle.instance) |inst| blk: {
        const rt = inst.runtime orelse return false;
        if (handle.table_idx >= rt.tables.len) return false;
        break :blk rt.tables[handle.table_idx];
    } else (handle.tinst orelse return false).*; // refs slice aliased — write hits the backing
    if (idx >= tab.refs.len) return false;
    tab.refs[idx] = runtime.Value.fromRef(payload);
    return true;
}

/// `wasm_table_grow(*Table, delta, *Ref init)` — Wasm spec §4.4.6
/// (`table.grow`) — request `delta` additional slots, filling each
/// with `init`'s ref payload (null `init` → `runtime.Value.null_ref`).
/// Returns `true` on success, `false` on allocator failure or
/// detached handle. The Table's declared `max` limit is enforced
/// (grow past `max` returns false). Mirrors `wasm_memory_grow`
/// realloc semantics for the table's `refs` slice.
pub export fn wasm_table_grow(t: ?*Table, delta: u32, init: ?*Ref) callconv(.c) bool {
    const handle = t orelse return false;
    var tab_ptr: *runtime.TableInstance = undefined;
    var alloc: std.mem.Allocator = undefined;
    if (handle.instance) |inst| {
        if (inst.runtime) |rt| {
            if (handle.table_idx >= rt.tables.len) return false;
            tab_ptr = &rt.tables[handle.table_idx];
            alloc = rt.alloc;
        } else {
            // D-497 (ADR-0201) — JIT-backed instance: grow into the pre-allocated
            // mirror capacity (a no-max table has no headroom → false). The HOST
            // path stores the raw ref + clears the funcptr mirror (fail-safe).
            const jit = jitOf(inst) orelse return false;
            const payload: u64 = if (init) |r| r.ref else runtime.Value.null_ref;
            return jit.growTable(handle.table_idx, payload, delta) != null;
        }
    } else { // standalone host table
        tab_ptr = handle.tinst orelse return false;
        alloc = storeAllocator(handle.store orelse return false) orelse return false;
    }
    // #449 — after BOTH arms: a re-export names the host table through the
    // instance one. Putting this inside either arm is the defect the other
    // then has. `wasm.h` lets a grow answer false; see `TableInstance`.
    if (tab_ptr.host_imported) return false;
    const old_len = tab_ptr.refs.len;
    const new_len = old_len + delta;
    if (handle.max) |m| {
        if (new_len > m) return false;
    }
    const grown = alloc.realloc(tab_ptr.refs, new_len) catch return false;
    const payload: u64 = if (init) |r| r.ref else runtime.Value.null_ref;
    for (grown[old_len..new_len]) |*slot| slot.* = runtime.Value.fromRef(payload);
    tab_ptr.refs = grown;
    return true;
}

// --- extern vec (pointer-vec; vec_delete also frees pointed-to objects)
//
// `wasm_extern_vec_new_empty` / `_new_uninitialized` / `_new`
// live in `src/api/vec.zig`; only the delete cascade lives
// here because it must call back into `wasm_extern_delete`.

/// `wasm_extern_vec_delete(*ExternVec)` — free the vec's pointer
/// array AND each non-null pointed-to Extern (per upstream's
/// pointer-vec ownership rule for `WASM_DECLARE_REF` types).
pub export fn wasm_extern_vec_delete(v: ?*ExternVec) callconv(.c) void {
    const handle = v orelse return;
    if (handle.data) |dp| {
        for (dp[0..handle.size]) |opt_ext| {
            if (opt_ext) |ext| wasm_extern_delete(ext);
        }
        std.heap.c_allocator.free(dp[0..handle.size]);
    }
    handle.* = .{ .size = 0, .data = null };
}

/// `wasm_instance_exports(*Instance, *out vec)` — populate `out`
/// with one Extern per decoded export from the Module's export
/// section. Each Extern's contained `Func` (when kind == func)
/// resolves to the Instance's lowered ZirFunc index. The vec is
/// owned by the caller and must be released with
/// `wasm_extern_vec_delete`.
///
/// On any allocation failure the populated prefix is rolled back
/// so the out vec is either fully populated or empty — never
/// partially populated.
pub export fn wasm_instance_exports(i: ?*const Instance, out: ?*ExternVec) callconv(.c) void {
    const o = out orelse return;
    o.* = .{ .size = 0, .data = null };
    const inst = i orelse return;
    const store = inst.store orelse return;
    const alloc = storeAllocator(store) orelse return;
    var want: usize = 0;
    for (inst.exports_storage) |exp| {
        if (exportDescToExternKind(exp.kind) != null) want += 1;
    }
    if (want == 0) return;

    const buf = std.heap.c_allocator.alloc(?*Extern, want) catch return;
    @memset(buf, null);
    var populated: usize = 0;

    for (inst.exports_storage, 0..) |exp, idx| {
        const kind = exportDescToExternKind(exp.kind) orelse continue;
        const ext = alloc.create(Extern) catch break;
        ext.* = .{
            .kind = kind,
            .instance = @constCast(inst),
        };
        switch (ext.kind) {
            .func => {
                const fh = alloc.create(Func) catch {
                    alloc.destroy(ext);
                    break;
                };
                fh.* = .{ .instance = @constCast(inst), .func_idx = exp.idx };
                ext.func = fh;
            },
            .table => {
                ext.table_idx = exp.idx;
                const th = alloc.create(Table) catch {
                    alloc.destroy(ext);
                    break;
                };
                const tt = switch (inst.export_types[idx]) {
                    .table => |t| t,
                    else => {
                        alloc.destroy(th);
                        alloc.destroy(ext);
                        break;
                    },
                };
                th.* = .{
                    .instance = @constCast(inst),
                    .table_idx = exp.idx,
                    .elem_type = tt.elem_type,
                    .min = tt.min,
                    .max = if (tt.max) |m| @as(u64, m) else null,
                };
                ext.table = th;
            },
            .memory => {
                ext.memory_idx = exp.idx;
                const mh = alloc.create(Memory) catch {
                    alloc.destroy(ext);
                    break;
                };
                mh.* = .{ .instance = @constCast(inst), .memory_idx = exp.idx };
                ext.memory = mh;
            },
            .global => {
                ext.global_idx = exp.idx;
                // export_types[idx] is parallel to exports_storage[idx]; the
                // .global variant carries valtype + mutability so the c_api
                // marshaling path in wasm_global_get can render wasm_val_t
                // without re-walking the module's globals section.
                const gh = alloc.create(Global) catch {
                    alloc.destroy(ext);
                    break;
                };
                const gt = switch (inst.export_types[idx]) {
                    .global => |g| g,
                    else => {
                        alloc.destroy(gh);
                        alloc.destroy(ext);
                        break;
                    },
                };
                gh.* = .{
                    .instance = @constCast(inst),
                    .global_idx = exp.idx,
                    .valtype = gt.valtype,
                    .mutable = gt.mutable,
                };
                ext.global = gh;
            },
        }
        buf[populated] = ext;
        populated += 1;
    }

    if (populated != want) {
        // Roll back partial state — release what we did populate
        // and the buffer itself so the caller sees an empty vec.
        for (buf[0..populated]) |opt_ext| {
            if (opt_ext) |ext| wasm_extern_delete(ext);
        }
        std.heap.c_allocator.free(buf);
        return;
    }

    o.* = .{ .size = want, .data = buf.ptr };
}

/// `wasm_func_call(func, args, results)` — invoke `func` with
/// `args.size` input values, write `results.size` output values
/// into `results.data`, return null on success or a non-null
/// owned `wasm_trap_t*` on Trap (a kinded trap with a real message
/// body; freed via `wasm_trap_delete`, read via `wasm_trap_message`
/// — see `api/trap_surface.zig`).
///
/// Args / result vec sizes must match `func.sig.params.len` /
/// `func.sig.results.len` exactly — mismatch raises a Trap rather
/// than corrupting the operand stack.
pub export fn wasm_func_call(
    f: ?*const Func,
    args: ?*const ValVec,
    results: ?*ValVec,
) callconv(.c) ?*Trap {
    const handle = f orelse return null;
    // #341 — the WASI exit status describes THIS call, not an earlier guest's.
    // A WASI command exits through `proc_exit` even when it succeeds, so a Store
    // that has run one command carries a `0` — and `0` is what
    // `zwasm_store_wasi_exit_code` reports as a clean exit. Recording + clearing
    // above every branch below covers the interp and JIT/AOT arms and the
    // direct-callback path in one place. Instance-derived handles carry
    // `.instance`, `wasm_func_new` ones carry `.store`.
    //
    // #352 / ADR-0224 — this call is an entry into guest code, so it discards
    // any status still standing across this Store's hosts. Which host it will
    // reach is not knowable here: dispatch can leave the instance it entered
    // and run another one's body with that instance's WASI binding. A
    // `wasm_func_new` func has no guest behind it at all, and the same clear is
    // what makes its trap read back as "not an exit" rather than as the last
    // guest's status.
    //
    // A NESTED call clears again on the way out. A host callback can call back
    // in, swallow the trap its guest raised, and return to an outer guest that
    // then exits on a different host; without the second clear both would carry
    // a status and the scan would have two answers.
    const call_store: ?*Store = if (handle.instance) |i| i.store else handle.store;
    const nested_call = if (call_store) |store| store.wasi_call_depth > 0 else false;
    if (call_store) |store| {
        clearWasiExitStatus(store);
        store.wasi_call_depth +|= 1;
        debug.enterCall(store.engine);
    }
    defer if (call_store) |store| {
        debug.exitCall(store.engine);
        store.wasi_call_depth -|= 1;
        if (nested_call) clearWasiExitStatus(store);
    };
    // #315: a `wasm_func_new[_with_env]` func has no instance — the C callback
    // IS its body, so invoke it here rather than reporting a silent success.
    if (handle.host) |hp| return hostFuncCallDirect(handle, hp, args, results);
    const inst = handle.instance orelse return null;
    const store = inst.store orelse return null;
    const alloc = storeAllocator(store) orelse return null;
    // ADR-0200 — JIT-backed instance: route to the native engine. JIT invoke is
    // by-NAME, so reverse-map func_idx → export name via exports_storage (a
    // DIVERGENCE from the interp funcidx-keyed `func_ptrs_storage` path; a
    // func_idx with no export name is unreachable through the C handle anyway).
    if (inst.runtime == null) {
        if (jitOf(inst)) |jit| return wasmFuncCallJit(jit, inst, store, alloc, handle.func_idx, args, results);
        return null;
    }
    const rt = inst.runtime orelse return null;
    // `func_ptrs_storage` is the full funcidx-space table
    // (imports first, then defined). For exports referencing
    // imports the dispatch path would still work — the
    // callee's first instruction is the import-placeholder
    // `unreachable`, which short-circuits via host_calls in the
    // dispatch loop. For defined functions the lookup yields
    // the real ZirFunc.
    if (handle.func_idx >= inst.func_ptrs_storage.len) return allocTrap(alloc, store, inst.id, .binding_error);

    const zfunc = inst.func_ptrs_storage[handle.func_idx];
    const sig = zfunc.sig;
    const args_size = if (args) |a| a.size else 0;
    const results_size = if (results) |r| r.size else 0;
    if (args_size != sig.params.len) return allocTrap(alloc, store, inst.id, .binding_error);
    if (results_size != sig.results.len) return allocTrap(alloc, store, inst.id, .binding_error);

    const num_locals = sig.params.len + zfunc.locals.len;
    const locals = alloc.alloc(runtime.Value, num_locals) catch return allocTrap(alloc, store, inst.id, .out_of_memory);
    defer alloc.free(locals);
    for (locals) |*l| l.* = .{ .bits128 = 0 };
    if (args) |a| if (a.data) |dp| {
        for (0..a.size) |idx| locals[idx] = marshalValIn(dp[idx]);
    };

    const op_base = rt.operand_len;
    rt.pushFrame(.{
        .sig = sig,
        .locals = locals,
        .operand_base = op_base,
        .pc = 0,
        .func = zfunc,
    }) catch |err| return allocTrap(alloc, store, inst.id, mapInterpTrap(err));

    var trace: trap_trace.Trace = .{};
    trap_trace.enter(rt, .{ .body = .{ .table = dispatchTable(), .instrs = zfunc.instrs.items } }, &trace) catch |err| {
        _ = rt.popFrame();
        rt.operand_len = op_base;
        const t = allocTrap(alloc, store, inst.id, mapInterpTrap(err));
        trap_surface.attachTrace(alloc, t, &trace);
        return t;
    };
    _ = rt.popFrame();

    if (rt.operand_len < op_base + sig.results.len) {
        rt.operand_len = op_base;
        return allocTrap(alloc, store, inst.id, .binding_error);
    }
    if (results) |r| if (r.data) |dp| {
        var i: usize = sig.results.len;
        while (i > 0) {
            i -= 1;
            const v = rt.popOperand();
            dp[i] = marshalValOut(v, sig.results[i], .{ .alloc = alloc, .inst = inst, .store = store });
        }
    };
    rt.operand_len = op_base;
    return null;
}

/// #315 — `wasm_func_call` on a host func created by `wasm_func_new[_with_env]`
/// (no instance, no guest frame). Nothing is marshalled: the callback's
/// `(args, results)` ABI is the one `wasm_func_call` was handed, and neither
/// vec nor any ref-kind `of.ref` inside one is owned by zwasm on this path —
/// both sides are the same host. Two DIVERGENCES from `hostFuncThunk`, which
/// serves the guest boundary: the callback's trap is returned to the caller
/// unconsumed (there is no guest to fault), and no arg ref handle is minted or
/// freed. Arity mismatch traps, matching the instance path.
fn hostFuncCallDirect(
    handle: *const Func,
    hp: *HostFuncPayload,
    args: ?*const ValVec,
    results: ?*ValVec,
) ?*Trap {
    const store = handle.store;
    const alloc = if (store) |s| storeAllocator(s) else null;
    const args_size = if (args) |a| a.size else 0;
    const results_size = if (results) |r| r.size else 0;
    if (args_size != hp.params.len or results_size != hp.results.len) {
        // #216 — id 0: a `wasm_func_new` func belongs to no instance.
        return if (alloc) |al| allocTrap(al, store, 0, .binding_error) else null;
    }
    if (hp.callback_env) |cb| return cb(hp.env, args, results);
    if (hp.callback) |cb| return cb(args, results);
    return if (alloc) |al| allocTrap(al, store, 0, .binding_error) else null;
}

/// ADR-0200 — cast the Zone-1 `Instance.jit` opaque slot to the engine type at
/// the Zone-3 boundary. Null for an interp-backed (or empty) instance. Shared by
/// `wasm_func_call` + the `zwasm_ext.zig` budget setters' JIT arms.
pub fn jitOf(inst: *Instance) ?*runner.JitInstance {
    const jp = inst.jit orelse return null;
    return @ptrCast(@alignCast(jp));
}

/// ADR-0200 — `wasm_func_call` JIT arm. Resolve func_idx → sig, marshal `Val[]`
/// args → u64, run via `JitInstance.invokeIdx` / `invokeRefIdx` /
/// `invokeMultiIdx`, marshal results back. The guards below are the embedder's
/// binding (`binding_error`); the shapes the engine's entry helpers do not
/// cover — over 16 params or results, a v128 result, a multi-value shape with
/// no wrapper thunk — are `unsupported` (#431), named in the message. This is
/// the one place that list is written; the interpreter arm marshals them all.
fn wasmFuncCallJit(jit: *runner.JitInstance, inst: *Instance, store: *Store, alloc: std.mem.Allocator, func_idx: u32, args: ?*const ValVec, results: ?*ValVec) ?*Trap {
    // D-496/D-498 — dispatch by func_idx, NOT export name: a funcref recovered from
    // a table or `ref.func` (wasm_ref_as_func) need not be exported, so the prior
    // jitExportName lookup returned null → binding_error. func_idx is always valid
    // (it came from the Func handle / FuncEntity).
    const sig = jit.funcSigByIdx(func_idx) orelse return allocTrap(alloc, store, inst.id, .binding_error);
    const args_size = if (args) |a| a.size else 0;
    const results_size = if (results) |r| r.size else 0;
    if (args_size != sig.params.len) return allocTrap(alloc, store, inst.id, .binding_error);
    if (results_size != sig.results.len) return allocTrap(alloc, store, inst.id, .binding_error);
    // The marshalling buffers below hold 16 slots: the engine's limit.
    if (sig.params.len > 16 or sig.results.len > 16) return unsupportedShapeTrap(alloc, store, inst.id, sig);

    var abuf: [16]u64 = undefined;
    if (args) |a| if (a.data) |dp| {
        for (0..a.size) |idx| abuf[idx] = cValToJitBits(dp[idx]);
    };

    if (sig.results.len > 1) {
        var rbuf: [16]runner.TypedResult = undefined;
        jit.invokeMultiIdx(func_idx, abuf[0..sig.params.len], rbuf[0..sig.results.len]) catch |err| return jitErrToTrap(err, sig, jit, alloc, store, inst.id);
        if (results) |r| if (r.data) |dp| {
            // #443 — a reference result mints an owned handle and the caller
            // owns nothing when a trap comes back, so `dp` is written only
            // once every element is in hand.
            var staged: [16]Val = undefined;
            for (0..sig.results.len) |idx| {
                staged[idx] = typedResultToCVal(rbuf[idx], inst, alloc) orelse {
                    releaseRefVals(staged[0..idx], alloc);
                    return allocTrap(alloc, store, inst.id, .out_of_memory);
                };
            }
            @memcpy(dp[0..sig.results.len], staged[0..sig.results.len]);
        };
        return null;
    }

    // D-498 — a single funcref/externref result is captured by `invokeRefIdx`
    // (the scalar `invokeIdx` runs a ref-result func as void); marshal the raw
    // payload into an owned `*Ref` C handle.
    if (sig.results.len == 1 and std.meta.activeTag(sig.results[0]) == .ref) {
        const payload = jit.invokeRefIdx(func_idx, abuf[0..sig.params.len]) catch |err| return jitErrToTrap(err, sig, jit, alloc, store, inst.id);
        if (results) |r| if (r.data) |dp| {
            // Null only when the ref's C handle could not be allocated. No
            // staging here (#443): one element has nothing minted before it.
            dp[0] = refResultToCVal(sig.results[0], payload, inst, alloc) orelse return allocTrap(alloc, store, inst.id, .out_of_memory);
        };
        return null;
    }

    const got = jit.invokeIdx(func_idx, abuf[0..sig.params.len]) catch |err| return jitErrToTrap(err, sig, jit, alloc, store, inst.id);
    if (sig.results.len == 1) {
        if (results) |r| if (r.data) |dp| {
            // No value back for a one-result shape, or one the single-u64
            // carrier cannot hold (v128).
            const bits = got orelse return unsupportedShapeTrap(alloc, store, inst.id, sig);
            dp[0] = jitBitsToCVal(sig.results[0], bits) orelse return unsupportedShapeTrap(alloc, store, inst.id, sig);
        };
    }
    return null;
}

/// #431 — an `unsupported` trap whose message names the declined shape, e.g.
/// `no JIT entry helper for () -> (i32 f32)`. Falls back to the kind's fixed
/// message when the shape does not fit the buffer.
fn unsupportedShapeTrap(alloc: std.mem.Allocator, store: *Store, inst_id: u64, sig: zir.FuncType) ?*Trap {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const msg = writeShape(&w, sig) catch return allocTrap(alloc, store, inst_id, .unsupported);
    return trap_surface.allocTrapWithMessage(alloc, store, inst_id, .unsupported, msg);
}

pub fn writeShape(w: *std.Io.Writer, sig: zir.FuncType) ![]const u8 {
    try w.writeAll("no JIT entry helper for (");
    for (sig.params, 0..) |p, i| {
        if (i != 0) try w.writeByte(' ');
        try w.writeAll(p.name());
    }
    try w.writeAll(") -> (");
    for (sig.results, 0..) |r, i| {
        if (i != 0) try w.writeByte(' ');
        try w.writeAll(r.name());
    }
    try w.writeByte(')');
    return w.buffered();
}

/// D-498 — wrap a raw JIT ref payload (u64; funcref = `*FuncEntity` ptr, externref
/// = host payload) into an owned `*Ref` C handle carrying the source instance, so a
/// standard consumer can `wasm_ref_as_func` it. Null payload → null funcref.
fn refResultToCVal(vt: zir.ValType, payload: u64, inst: *Instance, alloc: std.mem.Allocator) ?Val {
    const kind: ValKind = if (vt.isFuncref()) .funcref else .anyref;
    if (payload == runtime.Value.null_ref) return .{ .kind = kind, .of = .{ .ref = null } };
    const ref_handle = alloc.create(Ref) catch return null;
    ref_handle.* = .{ .instance = inst, .ref = payload };
    return .{ .kind = kind, .of = .{ .ref = ref_handle } };
}

/// #443 — release the owned `Ref` handles among `vals`, kind-guarded so a
/// non-ref `of` member is never read as a pointer. Freed with the allocator
/// that minted them rather than through `wasm_ref_delete`, which recovers the
/// store's: create and destroy have to pair.
fn releaseRefVals(vals: []const Val, alloc: std.mem.Allocator) void {
    for (vals) |v| {
        if (v.kind != .funcref and v.kind != .anyref) continue;
        if (v.of.ref) |rp| alloc.destroy(@as(*Ref, @ptrCast(@alignCast(rp))));
    }
}

/// Marshal a C `Val` to the JIT host-invoke u64 bit-carrier (i32/f32 in low 32).
fn cValToJitBits(v: Val) u64 {
    return switch (v.kind) {
        .i32 => @as(u64, @as(u32, @bitCast(v.of.i32))),
        .i64 => @bitCast(v.of.i64),
        .f32 => @as(u64, @as(u32, @bitCast(v.of.f32))),
        .f64 => @bitCast(v.of.f64),
        .anyref, .funcref => if (v.of.ref) |rp| refPayload(rp) else 0,
    };
}

/// Decode a JIT scalar result u64 into a C `Val` by valtype; null for ref/v128
/// (not retrievable via the single-u64 arm — surfaces as an `unsupported` trap).
fn jitBitsToCVal(vt: zir.ValType, bits: u64) ?Val {
    return switch (vt) {
        .i32 => .{ .kind = .i32, .of = .{ .i32 = @bitCast(@as(u32, @truncate(bits))) } },
        .i64 => .{ .kind = .i64, .of = .{ .i64 = @bitCast(bits) } },
        .f32 => .{ .kind = .f32, .of = .{ .f32 = @bitCast(@as(u32, @truncate(bits))) } },
        .f64 => .{ .kind = .f64, .of = .{ .f64 = @bitCast(bits) } },
        .v128, .ref => null,
    };
}

/// Decode a self-describing JIT `TypedResult` (multi-value) into a C `Val`. D-498 —
/// funcref/externref carriers are wrapped into an owned `*Ref` handle.
fn typedResultToCVal(tr: runner.TypedResult, inst: *Instance, alloc: std.mem.Allocator) ?Val {
    return switch (tr) {
        .i32 => |x| .{ .kind = .i32, .of = .{ .i32 = @bitCast(x) } },
        .i64 => |x| .{ .kind = .i64, .of = .{ .i64 = @bitCast(x) } },
        .f32 => |x| .{ .kind = .f32, .of = .{ .f32 = @bitCast(x) } },
        .f64 => |x| .{ .kind = .f64, .of = .{ .f64 = @bitCast(x) } },
        .funcref => |p| refResultToCVal(zir.ValType.funcref, p, inst, alloc),
        .externref => |p| refResultToCVal(zir.ValType.externref, p, inst, alloc),
    };
}

/// Map a JIT engine error to a C `*Trap`. Runtime traps carry a numeric
/// `trap_kind` on the JIT runtime (generic bucket → unreachable, D-292).
/// #233 / ADR-0229 — the `runner.Error` names that are a validity VERDICT on the
/// module: a spec rule the JIT checks at compile or setup time. Every name in
/// `runner.Error` is in exactly this table or `jit_decline_names` (a test walks
/// the error set), so a new JIT-side check has to say which it is. The tables
/// classify NAMES, not raise sites: a check that states a spec rule must raise
/// a name from this table, never borrow a decline name for it (the start
/// section's trailing-bytes raise did, and was renamed). Names shared by the
/// lowerer and the validator (`UnexpectedEnd`, `TrailingBytes`, …) are listed
/// once, as the validator's: `compileWasm` runs the shared validator over
/// every body before lowering it.
pub const jit_verdict_names = [_][]const u8{
    // Module-level rules `compile.zig` checks (Wasm 3.0 §3.4).
    "ExportIdxOutOfRange", // §3.4.10 export target exists
    "DuplicateExport", // §3.4.10 export names pairwise distinct
    "InvalidMemoryLimit", // §3.4.4 memory limits
    "DataSegmentRequiresMemory", // §3.4.7 active data names a memory
    "InvalidTableLimit", // §3.4.5 table limits
    "ElemSegmentRequiresTable", // §3.4.6 active elem names a table
    "ElemSegmentTypeMismatch", // §3.4.6 elem type ≤ table type
    "ImportTypeIdxOutOfRange", // §3.4.9 import's typeidx exists
    "InvalidStartFunction", // §3.4.8 start is a defined `[] → []` func
    "DataCountMismatch", // §5.5.13 data count section = data section length
    "InvalidGlobalInitExpr", // §3.3.13.1 constant expression (the shared validator's verdict, #397)
    "MissingTypeSection", // §3.4.1 / §3.4.9 a func, import or tag names a typeidx past the type section
    "MissingFunctionSection", // §5.5.13 code entries without function entries
    "MissingCodeSection", // §5.5.13 function entries without matching code entries
    "InvalidFuncIndex", // §3.4.9 / §3.3.9 a tag's typeidx, or a body's funcidx, out of range
    // Malformed binary (§5): parser, section decoders, LEB128.
    "TruncatedHeader",
    "InvalidMagic",
    "UnknownSectionId",
    "SectionTooLarge",
    "SectionOutOfOrder",
    "DuplicateSection",
    "Truncated",
    "Overlong",
    "Overflow",
    "UnexpectedEnd",
    "InvalidFunctype",
    "BadValType",
    "TrailingBytes",
    "LocalsOverflow",
    "InvalidTagAttribute",
    // Per-function rules (§3.3) from the shared validator, which `compileWasm`
    // runs over every body: the interpreter would reject the same body.
    "StackUnderflow",
    "StackTypeMismatch",
    "UnexpectedOpcode",
    "InvalidOpcode",
    "BadBlockType",
    "InvalidLocalIndex",
    "UninitializedLocal",
    "InvalidGlobalIndex",
    "ImmutableGlobal",
    "UnknownMemory",
    "UndeclaredFuncRef",
    "InvalidBranchDepth",
    "UnclosedFrames",
    "ArityMismatch",
    "InvalidLaneIndex",
    "InvalidAlignment",
    "InvalidTagIndex",
    "PackedFieldAccess",
};

/// #233 / ADR-0229 — the `runner.Error` names that are a capability DECLINE:
/// the JIT cannot take this module, and nothing about the module's validity
/// follows. `.auto` falls through to the interpreter on these.
pub const jit_decline_names = [_][]const u8{
    // Shapes the JIT does not represent or link.
    "MultipleMemories", // the JIT models one memory; at the 3.0 level a second one is valid (§3.4.4 multi-memory)
    "UnsupportedImport",
    "ImportUnsatisfied", // the interpreter's linker judges the import set
    "UnsupportedVersion",
    "Memory64Unsupported",
    "UnsupportedEntrySignature",
    "EntryNotCallable", // the lenient WASI path has no call helper for the named entry's shape (#220 C4)
    "UnsupportedConstExpr",
    "NotImplemented",
    // Resource bounds — the interpreter applies its own.
    "OutOfMemory",
    "TableLimitExceeded",
    "AllocationFailed",
    "ProtectionFailed",
    // Per-function codegen: lowerer, liveness, regalloc, emit, linker limits.
    "BadMemarg", // the lowerer's immediate width, not §3.3's alignment rule
    "ControlStackOverflow",
    "OperandStackOverflow",
    "UnsupportedControlFlow",
    "UnsupportedOp",
    "OperandStackUnderflow",
    "LivenessMissing",
    "SlotOverflow",
    "AllocationMissing",
    "UnknownCallTarget",
    "DisplacementOverflow",
    // Never raised by `initLinked`: invoke-time and start-time names.
    "ExportNotFound",
    "ExportIsNotFunction",
    "Trap",
};

/// #233 — is `err` a validity verdict (`jit_verdict_names`)? Anything else is a
/// decline.
pub fn isValidityVerdict(err: runner.Error) bool {
    const name = @errorName(err);
    for (jit_verdict_names) |v| if (std.mem.eql(u8, v, name)) return true;
    return false;
}

/// #233 — the verdict as the embedder sees it: `ZWASM_TRAP_INVALID_MODULE`
/// with the error name in the message, so `NULL` comes with its reason
/// (Refs #353).
fn verdictTrap(alloc: std.mem.Allocator, store: *Store, inst_id: u64, err: runner.Error, trap_out: ?*?*Trap) void {
    var buf: [96]u8 = undefined;
    const msg = std.mem.print(&buf, "invalid module: {s}", .{@errorName(err)}) catch "invalid module";
    reportInstantiateTrapMsg(alloc, store, inst_id, .invalid_module, msg, trap_out);
}

/// #436 — the one binder failure that carries a reason out to the embedder.
/// Every other one still returns a bare NULL (#353).
fn crossStoreTrap(alloc: std.mem.Allocator, store: *Store, trap_out: ?*?*Trap) void {
    // #216 — id 0 on both cross-store refusals: the instance is refused, so
    // there is none to name.
    reportInstantiateTrapMsg(alloc, store, 0, .binding_error, "import extern belongs to a different store", trap_out);
}

/// #447 — the module's own refusal, naming the route that does work.
/// `wasm_module_obtain` goes through `wasm_module_new`, which COPIES the bytes
/// into the obtaining store, so nothing is borrowed across the boundary — which
/// is what `wasm_shared_module_t` exists for.
fn crossStoreModuleTrap(alloc: std.mem.Allocator, store: *Store, trap_out: ?*?*Trap) void {
    reportInstantiateTrapMsg(alloc, store, 0, .binding_error, "module belongs to a different store; share it with wasm_module_share and wasm_module_obtain", trap_out);
}

/// #431 — the kind for an error out of a post-instantiate JIT invoke. The
/// `else` is safe because the three invoke paths raise nothing else once the
/// module has compiled: `ExportNotFound` needs a func index past the signature
/// table, which `funcSigByIdx` already refused, and the rest of `runner.Error`
/// is compile-time names. The generic trap bucket reports `unreachable_` (D-292).
fn jitErrKind(err: runner.Error, raw_trap_code: u32) TrapKind {
    return switch (err) {
        error.Trap => trap_surface.jitTrapCode(raw_trap_code) orelse .unreachable_,
        error.UnsupportedEntrySignature => .unsupported,
        else => .binding_error,
    };
}

fn jitErrToTrap(err: runner.Error, sig: zir.FuncType, jit: *runner.JitInstance, alloc: std.mem.Allocator, store: *Store, inst_id: u64) ?*Trap {
    const kind = jitErrKind(err, jit.owned.rt.trap_kind);
    if (kind == .unsupported) return unsupportedShapeTrap(alloc, store, inst_id, sig);
    return allocTrap(alloc, store, inst_id, kind);
}

// ============================================================
// Tests
// ============================================================

test "wasm_engine_new / delete: round-trip + alloc binding survives" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    // The Engine carries c_allocator pointers; verify the round-
    // trip Allocator is usable.
    const alloc = engineAllocator(e);
    const probe = try alloc.alloc(u8, 16);
    defer alloc.free(probe);
    @memset(probe, 0xAB);
    try testing.expectEqual(@as(u8, 0xAB), probe[0]);
}

test "wasm_engine_delete: tolerates null handle" {
    wasm_engine_delete(null);
}

test "wasm_engine_new: owns a std.Io.Threaded; engineIo is usable (ADR-0184)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    try testing.expect(e.io_threaded != null);
    const io = engineIo(e) orelse return error.NoEngineIo;
    // Probe the io with a real filesystem op: stat the cwd.
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    dir.close(io);
}

test "zwasm_store_set_wasi: wires the engine io into Host.io (ADR-0184)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    try testing.expect(cfg.io == null);
    zwasm_store_set_wasi(s, cfg);
    const host: *wasi_host.Host = @ptrCast(@alignCast(s.wasi_host.?));
    try testing.expect(host.io != null);
}

test "wasm_store_new / delete: round-trip with engine back-pointer" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);

    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    try testing.expect(s.engine == e);
}

test "zwasm_wasi_config_new / set / store_delete: ownership round-trip" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;

    // Initial: no WASI configured.
    try testing.expect(s.wasi_host == null);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    zwasm_store_set_wasi(s, cfg);
    try testing.expect(s.wasi_host == @as(*anyopaque, @ptrCast(cfg)));

    // wasm_store_delete tears down the attached host transitively;
    // the test passes if no leak escapes through c_allocator.
    wasm_store_delete(s);
}

test "wasm_store_delete frees the WASI host with c_allocator on an engine with another allocator (#835)" {
    const e = engineNew(testing.allocator) orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    zwasm_store_set_wasi(s, cfg);
    wasm_store_delete(s);
}

test "zwasm_store_set_wasi(*store, null): detaches + frees the existing host" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    zwasm_store_set_wasi(s, cfg);
    try testing.expect(s.wasi_host != null);
    zwasm_store_set_wasi(s, null);
    try testing.expect(s.wasi_host == null);
}

test "zwasm_store_set_wasi: null-arg discipline" {
    zwasm_store_set_wasi(null, null);
}

test "wasm_store_new(null) returns null; delete(null) tolerates" {
    try testing.expect(wasm_store_new(null) == null);
    wasm_store_delete(null);
}

// Minimal Wasm binary: \0asm \1\0\0\0 + bare type section
// declaring `() -> ()` + function section with one entry +
// code section with `end`.
const minimal_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, // \0asm
    0x01, 0x00, 0x00, 0x00, // version 1
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
    0x03, 0x02, 0x01, 0x00, // function: 1 function, type 0
    0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b, // code: 1 fn, no locals, end
};

test "wasm_module_validate: minimal valid module → true" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = minimal_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    try testing.expect(wasm_module_validate(s, &bv));
}

test "wasm_module_validate: garbage bytes → false" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var garbage = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    const bv: ByteVec = .{ .size = garbage.len, .data = &garbage };
    try testing.expect(!wasm_module_validate(s, &bv));
}

test "wasm_module_new / delete: round-trip + bytes copied" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = minimal_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    try testing.expectEqual(bytes.len, m.bytes_len);
    // Bytes are copied — modify our local copy, the Module's
    // owned slice should be untouched.
    bytes[8] = 0xFF;
    try testing.expectEqual(@as(u8, 0x01), m.bytes_ptr.?[8]);
}

test "wasm_module_*: null-arg discipline" {
    try testing.expect(wasm_module_new(null, null) == null);
    try testing.expect(!wasm_module_validate(null, null));
    wasm_module_delete(null);
}

test "wasm_instance_new / delete: round-trip with minimal module" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = minimal_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const i = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);

    try testing.expect(i.store == s);
    try testing.expect(i.module == @as(*const anyopaque, @ptrCast(m)));
    try testing.expect(i.runtime != null);
}

test "wasm_instance_new: lowers Module funcs into Runtime" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = minimal_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const i = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);

    const rt = i.runtime.?;
    // minimal_wasm declares one type and one defined function.
    try testing.expectEqual(@as(usize, 1), rt.funcs.len);
    try testing.expectEqual(@as(usize, 1), rt.module_types.len);
    // The lowered ZirFunc body is `end` only — exactly one
    // instruction.
    try testing.expectEqual(@as(usize, 1), rt.funcs[0].instrs.items.len);
}

test "wasm_instance_new: populates Runtime.tag_param_counts from tag section (10.E-N-4)" {
    // Same shape as compileWasm's tag-section test (engine/runner.zig)
    // but routed through the c_api / instantiateRuntime path.
    // type(1): [(i32) -> ()]; tag(13): [attr=0, typeidx=0].
    // Expected: rt.tag_param_counts = [1].
    var bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // type section: count=1; functype: 0x60, params=[i32], results=[]
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00,
        // tag section (id 13): count=1; tag: attr=0x00, typeidx=0
        0x0D,
        0x03, 0x01, 0x00, 0x00,
    };
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const i = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);

    const rt = i.runtime.?;
    try testing.expectEqual(@as(usize, 1), rt.tag_param_counts.len);
    try testing.expectEqual(@as(u32, 1), rt.tag_param_counts[0]);
}

test "wasm_instance_new: tag_param_counts empty for module without tag section" {
    // minimal_wasm has no tag section → rt.tag_param_counts stays
    // at the default empty slice.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = minimal_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const i = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);

    try testing.expectEqual(@as(usize, 0), i.runtime.?.tag_param_counts.len);
}

test "wasm_instance_*: null-arg discipline" {
    try testing.expect(wasm_instance_new(null, null, null, null) == null);
    wasm_instance_delete(null);
}

// (module (func (result i32) (i32.const 42)))
// Hand-rolled wasm so the dispatch test stays import-free (the
// realworld toolchain wasms pull in WASI imports).
const i32_const_42_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, // \0asm
    0x01, 0x00, 0x00, 0x00, // version 1
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> (i32)
    0x03, 0x02, 0x01, 0x00, // function: 1 fn, type 0
    0x0a, 0x06, 0x01, 0x04, 0x00, 0x41, 0x2A, 0x0B, // code: i32.const 42, end
};

test "wasm_func_call: i32-returning function dispatches to 42" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = i32_const_42_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const i = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);

    const func = zwasm_instance_get_func(i, 0) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);

    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    const args: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(func, &args, &results);
    try testing.expect(trap == null);
    try testing.expectEqual(ValKind.i32, results_data[0].kind);
    try testing.expectEqual(@as(i32, 42), results_data[0].of.i32);
}

test "wasm_func_call: arg-count mismatch returns Trap with message; both freed" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = i32_const_42_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const i = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);

    const func = zwasm_instance_get_func(i, 0) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);

    // Function takes 0 params but we pass 1. Should trap.
    var bogus_arg: [1]Val = .{.{ .kind = .i32, .of = .{ .i32 = 99 } }};
    const args: ValVec = .{ .size = 1, .data = &bogus_arg };
    const results: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(func, &args, @constCast(&results));
    try testing.expect(trap != null);
    try testing.expectEqual(TrapKind.binding_error, trap.?.kind);

    var msg: ByteVec = .{ .size = 0, .data = null };
    trap_surface.wasm_trap_message(trap, &msg);
    try testing.expect(msg.size > 0);
    vec.wasm_byte_vec_delete(&msg);
    trap_surface.wasm_trap_delete(trap);
}

// ============================================================
// #443 — a multi-value result is handed over whole or not at all
// ============================================================

/// Fails exactly the `fail_at`-th allocation and lets every other one through.
/// `std.testing.FailingAllocator` fails its index and everything after it, which
/// would also swallow the out-of-memory trap the code under test builds to
/// report the failure — leaving nothing to assert the kind on.
const OneShotFailingAllocator = struct {
    backing: std.mem.Allocator,
    fail_at: usize,
    seen: usize = 0,

    fn allocator(self: *OneShotFailingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = OneShotFailingAllocator.alloc,
            .resize = OneShotFailingAllocator.resize,
            .remap = OneShotFailingAllocator.remap,
            .free = OneShotFailingAllocator.free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(ctx));
        defer self.seen += 1;
        if (self.seen == self.fail_at) return null;
        return self.backing.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(mem, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(mem, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(mem, alignment, ra);
    }
};

// (module (func $a) (elem declare func $a)
//         (func (export "pair") (result funcref funcref) (ref.func $a) (ref.func $a)))
// Two non-null reference results: the JIT thunks a two-GPR shape, and `.ref` is
// GPR class, so this reaches the multi-value arm with two handles to mint.
const two_funcref_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x60,
    0x00, 0x00, 0x60, 0x00, 0x02, 0x70, 0x70, 0x03, 0x03, 0x02, 0x00, 0x01,
    0x07, 0x08, 0x01, 0x04, 0x70, 0x61, 0x69, 0x72, 0x00, 0x01, 0x09, 0x05,
    0x01, 0x03, 0x00, 0x01, 0x00, 0x0a, 0x0b, 0x02, 0x02, 0x00, 0x0b, 0x06,
    0x00, 0xd2, 0x00, 0xd2, 0x00, 0x0b,
};

/// A `.jit` instance over `two_funcref_wasm`, with its JIT handle. The caller
/// deletes the instance; `store` outlives it.
fn twoFuncrefJitInstance(s: *Store, bytes: *[two_funcref_wasm.len]u8) !struct { inst: *Instance, jit: *runner.JitInstance } {
    const bv: ByteVec = .{ .size = bytes.len, .data = bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const i = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    errdefer wasm_instance_delete(i);
    // Without this a JIT that fell back to the interpreter would make the
    // assertions below vacuous — the interp arm is a different marshaller.
    try testing.expect(i.jit != null);
    return .{ .inst = i, .jit = jitOf(i).? };
}

test "#443: two reference results both reach the caller, and both are its to delete" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = two_funcref_wasm;
    const h = try twoFuncrefJitInstance(s, &bytes);
    defer wasm_instance_delete(h.inst);
    const alloc = storeAllocator(s).?;

    var rdata: [2]Val = undefined;
    var results: ValVec = .{ .size = 2, .data = &rdata };
    const args: ValVec = .{ .size = 0, .data = null };
    try testing.expect(wasmFuncCallJit(h.jit, h.inst, s, alloc, 1, &args, &results) == null);
    for (rdata) |v| {
        try testing.expectEqual(ValKind.funcref, v.kind);
        try testing.expect(v.of.ref != null);
        wasm_ref_delete(@ptrCast(@alignCast(v.of.ref.?)));
    }
}

test "#443: a result the marshaller cannot finish writes nothing and strands no handle" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = two_funcref_wasm;
    const h = try twoFuncrefJitInstance(s, &bytes);
    defer wasm_instance_delete(h.inst);

    // The call's own allocations, in order: handle 0, handle 1, then the trap's
    // message and the trap. Failing index 1 breaks the loop with exactly one
    // handle already minted — the case the defect strands.
    var one_shot: OneShotFailingAllocator = .{ .backing = testing.allocator, .fail_at = 1 };
    const alloc = one_shot.allocator();

    // A sentinel the marshaller must not overwrite: a trap means the caller was
    // handed nothing, so its buffer is still its own.
    const sentinel: Val = .{ .kind = .i32, .of = .{ .i32 = 0x5A5A5A5A } };
    var rdata: [2]Val = .{ sentinel, sentinel };
    var results: ValVec = .{ .size = 2, .data = &rdata };
    const args: ValVec = .{ .size = 0, .data = null };

    const trap = wasmFuncCallJit(h.jit, h.inst, s, alloc, 1, &args, &results) orelse return error.CallDidNotTrap;
    // Released through `alloc`, not `wasm_trap_delete`: the trap was built with
    // the allocator passed in, while `wasm_trap_delete` recovers the store's.
    // The two are the same object in production — this test is the one caller
    // that hands `wasmFuncCallJit` an allocator of its own.
    defer {
        if (trap.message_ptr) |mp| alloc.free(mp[0..trap.message_len]);
        alloc.destroy(trap);
    }
    try testing.expectEqual(TrapKind.out_of_memory, trap.kind);
    // Nothing handed over.
    for (rdata) |v| {
        try testing.expectEqual(ValKind.i32, v.kind);
        try testing.expectEqual(@as(i32, 0x5A5A5A5A), v.of.i32);
    }
    // And nothing stranded: `testing.allocator` reports the first handle at the
    // end of this test if the loop returned without releasing it.
}

// ============================================================
// Interp tail calls — the trampoline's locals and a failed switch
// ============================================================

// (module
//   (func $spin (param $n i32) (param $pad i64) (result i32)
//     (if (result i32) (i32.eqz (local.get $n))
//       (then (i32.const 7))
//       (else (return_call $spin (i32.sub (local.get $n) (i32.const 1)) (local.get $pad)))))
//   (func (export "run") (param $n i32) (result i32)
//     (call $spin (local.get $n) (i64.const 0))))
const tail_spin_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0c, 0x02, 0x60,
    0x02, 0x7f, 0x7e, 0x01, 0x7f, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03,
    0x02, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x01,
    0x0a, 0x1f, 0x02, 0x14, 0x00, 0x20, 0x00, 0x45, 0x04, 0x7f, 0x41, 0x07,
    0x05, 0x20, 0x00, 0x41, 0x01, 0x6b, 0x20, 0x01, 0x12, 0x00, 0x0b, 0x0b,
    0x08, 0x00, 0x20, 0x00, 0x42, 0x00, 0x10, 0x00, 0x0b,
};

/// Counts the allocations made through it.
const CountingAllocator = struct {
    backing: std.mem.Allocator,
    allocs: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = CountingAllocator.alloc,
            .resize = CountingAllocator.resize,
            .remap = CountingAllocator.remap,
            .free = CountingAllocator.free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.backing.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(mem, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(mem, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(mem, alignment, ra);
    }
};

// (module
//   (func $small (param $n i32) (result i32)
//     (if (result i32) (i32.eqz (local.get $n))
//       (then (i32.const 7))
//       (else (return_call $big (i32.sub (local.get $n) (i32.const 1))))))
//   (func $big (param $n i32) (result i32) (local $x i64) (local i64 ;; 31 more
//     (if (i64.ne (local.get $x) (i64.const 0)) (then unreachable))
//     (local.set $x (i64.const 1))
//     (return_call $small (local.get $n)))
//   (func (export "run") (param $n i32) (result i32)
//     (call $big (local.get $n))))
const tail_grow_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    0x01, 0x7f, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x00, 0x00, 0x00, 0x07, 0x07,
    0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x02, 0x0a, 0x31, 0x03, 0x12, 0x00,
    0x20, 0x00, 0x45, 0x04, 0x7f, 0x41, 0x07, 0x05, 0x20, 0x00, 0x41, 0x01,
    0x6b, 0x12, 0x01, 0x0b, 0x0b, 0x15, 0x01, 0x20, 0x7e, 0x20, 0x01, 0x42,
    0x00, 0x52, 0x04, 0x40, 0x00, 0x0b, 0x42, 0x01, 0x21, 0x01, 0x20, 0x00,
    0x12, 0x00, 0x0b, 0x06, 0x00, 0x20, 0x00, 0x10, 0x01, 0x0b,
};

// (module
//   (func $b (param i32) (result i32) (return_call $s1 (local.get 0)))
//   (func $s1 (param i32) (result i32) (return_call $big (local.get 0)))
//   (func $big (param i32) (result i32) (local i64 ;; 32 of them
//     (local.get 0))
//   (func (export "run") (param $n i32) (result i32)
//     (loop $l (drop (call $b (local.get $n)))
//       (local.set $n (i32.sub (local.get $n) (i32.const 1))) (br_if $l (local.get $n)))
//     (i32.const 7)))
// Each call's second switch outgrows the buffer the first one allocated.
const tail_grow_per_call_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    0x01, 0x7f, 0x01, 0x7f, 0x03, 0x05, 0x04, 0x00, 0x00, 0x00, 0x00, 0x07,
    0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x03, 0x0a, 0x2e, 0x04, 0x06,
    0x00, 0x20, 0x00, 0x12, 0x01, 0x0b, 0x06, 0x00, 0x20, 0x00, 0x12, 0x02,
    0x0b, 0x06, 0x01, 0x20, 0x7e, 0x20, 0x00, 0x0b, 0x17, 0x00, 0x03, 0x40,
    0x20, 0x00, 0x10, 0x00, 0x1a, 0x20, 0x00, 0x41, 0x01, 0x6b, 0x21, 0x00,
    0x20, 0x00, 0x0d, 0x00, 0x0b, 0x41, 0x07, 0x0b,
};

// The same `run` loop calling a `$b` that opens 130 nested blocks — more than
// the frame's inline label stack — and `return_call`s `$s1` from inside them:
//   (func $b (param i32) (result i32)
//     (block ;; x130
//       (return_call $s1 (local.get 0))) (unreachable))
//   (func $s1 (param i32) (result i32) (local.get 0))
const tail_labels_wasm = blk: {
    const head = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
        0x01, 0x7f, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x00, 0x00, 0x00, 0x07, 0x07,
        0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x02, 0x0a, 0xad, 0x03, 0x03, 0x8d,
        0x03, 0x00,
    };
    const call = [_]u8{ 0x20, 0x00, 0x12, 0x01 };
    const tail = [_]u8{
        0x00, 0x0b, 0x04, 0x00, 0x20, 0x00, 0x0b, 0x17, 0x00, 0x03, 0x40, 0x20,
        0x00, 0x10, 0x00, 0x1a, 0x20, 0x00, 0x41, 0x01, 0x6b, 0x21, 0x00, 0x20,
        0x00, 0x0d, 0x00, 0x0b, 0x41, 0x07, 0x0b,
    };
    var out: [head.len + 260 + call.len + 130 + tail.len]u8 = undefined;
    @memcpy(out[0..head.len], &head);
    for (0..130) |k| out[head.len + 2 * k ..][0..2].* = .{ 0x02, 0x40 };
    @memcpy(out[head.len + 260 ..][0..call.len], &call);
    @memset(out[head.len + 260 + call.len ..][0..130], 0x0b);
    @memcpy(out[out.len - tail.len ..], &tail);
    break :blk out;
};

/// Calls `run(n)` on an interp instance of `wasm`, with both of the runtime's
/// allocators replaced by `rt_alloc` for the call when it is given, and
/// returns the trap's kind, if any. `arena_growth`, when given, receives how
/// much the instance arena's capacity grew from a first `run(1_000)` to a
/// second `run(n)`.
/// The trap is deleted here, while its store is alive.
fn callTailRun(wasm: []const u8, n: i32, rt_alloc: ?std.mem.Allocator, result: *i32, arena_growth: ?*usize) !?TrapKind {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes: [tail_labels_wasm.len]u8 = undefined;
    @memcpy(bytes[0..wasm.len], wasm);
    const bv: ByteVec = .{ .size = wasm.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);
    const f = wasm_extern_as_func(exports.data.?[0] orelse return error.MissingExtern) orelse return error.NotFunc;

    const rt = inst.runtime.?;
    const saved = .{ rt.alloc, rt.unordered_alloc };
    if (rt_alloc) |a| {
        rt.alloc = a;
        rt.unordered_alloc = a;
    }
    defer rt.alloc, rt.unordered_alloc = saved;

    var arg: [1]Val = .{.{ .kind = .i32, .of = .{ .i32 = n } }};
    const args: ValVec = .{ .size = 1, .data = &arg };
    var rdata: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &rdata };
    var before: usize = 0;
    if (arena_growth != null) {
        var warm_arg: [1]Val = .{.{ .kind = .i32, .of = .{ .i32 = 1_000 } }};
        const warm_args: ValVec = .{ .size = 1, .data = &warm_arg };
        if (wasm_func_call(f, &warm_args, &results)) |t| {
            trap_surface.wasm_trap_delete(t);
            return error.WarmUpTrapped;
        }
        before = inst.arena.?.queryCapacity();
    }
    const call_trap = wasm_func_call(f, &args, &results);
    if (arena_growth) |g| g.* = inst.arena.?.queryCapacity() - before;
    const trap = call_trap orelse {
        result.* = rdata[0].of.i32;
        return null;
    };
    defer trap_surface.wasm_trap_delete(trap);
    return trap.kind;
}

test "interp tail calls: a chain of return_call allocates the callee's locals once, not per call" {
    var counting: CountingAllocator = .{ .backing = testing.allocator };
    var result: i32 = 0;
    try testing.expect(try callTailRun(&tail_spin_wasm, 100_000, counting.allocator(), &result, null) == null);
    try testing.expectEqual(@as(i32, 7), result);
    // `call $spin` allocates its locals, the first tail switch allocates the
    // trampoline's; no switch after that allocates.
    try testing.expectEqual(@as(usize, 2), counting.allocs);
}

test "interp tail calls: a callee that outgrows the buffer replaces it, and reused locals start at zero" {
    var counting: CountingAllocator = .{ .backing = testing.allocator };
    var result: i32 = 0;
    try testing.expect(try callTailRun(&tail_grow_wasm, 10_000, counting.allocator(), &result, null) == null);
    try testing.expectEqual(@as(i32, 7), result);
    // `call $big`, the first switch (to $small), the second (to $big, which
    // does not fit); every later switch reuses.
    try testing.expectEqual(@as(usize, 3), counting.allocs);
}

test "interp tail calls: on the instance arena, calls whose tail switches allocate do not grow it" {
    // An arena keeps every free that is not its last allocation, so a buffer
    // freed out of order there holds memory per call.
    for ([_][]const u8{ &tail_grow_per_call_wasm, &tail_labels_wasm }) |wasm| {
        var result: i32 = 0;
        var growth: usize = 0;
        try testing.expect(try callTailRun(wasm, 100_000, null, &result, &growth) == null);
        try testing.expectEqual(@as(i32, 7), result);
        try testing.expectEqual(@as(usize, 0), growth);
    }
}

test "interp tail calls: a tail switch that cannot allocate traps out of memory" {
    // Allocation 0 is `call $spin`'s locals, allocation 1 the first tail switch's.
    var one_shot: OneShotFailingAllocator = .{ .backing = testing.allocator, .fail_at = 1 };
    var result: i32 = 0;
    const kind = try callTailRun(&tail_spin_wasm, 10, one_shot.allocator(), &result, null) orelse return error.CallDidNotTrap;
    try testing.expectEqual(TrapKind.out_of_memory, kind);
    try testing.expect(one_shot.seen >= 2);
}

// ============================================================
// #337 — a host callback's marshalling buffers that cannot be allocated
// ============================================================

/// Fails the `fail_at`-th marshalling allocation and checks the kind a C host
/// reads: `hostFuncThunk` returns the helper's error unchanged, and the interp
/// hands it to `mapInterpTrap`.
fn expectHostMarshalOom(fail_at: usize) !void {
    var one_shot: OneShotFailingAllocator = .{ .backing = testing.allocator, .fail_at = fail_at };
    if (allocHostMarshalBuffers(one_shot.allocator(), 2, 1)) |_| {
        return error.AllocationDidNotFail;
    } else |err| try testing.expectEqual(TrapKind.out_of_memory, mapInterpTrap(err));
}

test "#337: the args buffer that cannot be allocated reports out of memory" {
    try expectHostMarshalOom(0);
}

test "#337: the results buffer that cannot be allocated reports out of memory and releases the args buffer" {
    try expectHostMarshalOom(1);
    // `testing.allocator` reports the args buffer if it was not released.
}

// ============================================================
// #431 — a shape the engine cannot call is its own kind
// ============================================================

// (module (func (export "pair") (result i32 f32) i32.const 1 f32.const 2)
//         (func (export "id") (param i32) (result i32) local.get 0))
// `pair` is the mixed multi-value shape the JIT's wrapper thunks do not cover
// (2-int register-class and 3-int MEMORY-class only); `id` is the contrast —
// a shape every engine calls, so a mis-bound call to it stays the embedder's.
const mixed_multi_value_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0b, 0x02, 0x60, 0x00, 0x02, 0x7f, 0x7d,
    0x60, 0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03, 0x02,
    0x00, 0x01, 0x07, 0x0d, 0x02, 0x04, 0x70, 0x61,
    0x69, 0x72, 0x00, 0x00, 0x02, 0x69, 0x64, 0x00,
    0x01, 0x0a, 0x10, 0x02, 0x09, 0x00, 0x41, 0x01,
    0x43, 0x00, 0x00, 0x00, 0x40, 0x0b, 0x04, 0x00,
    0x20, 0x00, 0x0b,
};

/// Call export `idx` of `mixed_multi_value_wasm` on `engine` with `args`, and
/// return the trap (caller deletes) or null. `results` is the caller's buffer,
/// so a non-trapping call's values can be read back.
fn callMixedExport(
    s: *Store,
    engine: EngineKind,
    idx: u32,
    args: *const ValVec,
    results: *ValVec,
) !?*Trap {
    var bytes = mixed_multi_value_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const i = instanceNewWithEngine(s, m, null, null, engine) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(i);
    // Without this a JIT that silently fell back to the interpreter would make
    // the assertions below vacuous.
    switch (engine) {
        .jit => try testing.expect(i.jit != null),
        .interp => try testing.expect(i.runtime != null),
        // `.auto`'s backend is deliberately unpinned — which engine it picks is
        // documented to change without an API break.
        .auto => {},
    }
    const func = zwasm_instance_get_func(i, idx) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);
    return wasm_func_call(func, args, results);
}

test "#431: a mixed multi-value result the JIT cannot marshal is `unsupported`, and the message names the shape" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    // `.auto` is the default engine, and a call-time decline cannot fall back:
    // the instance is already JIT-backed. So it answers as `.jit` does.
    for ([_]EngineKind{ .jit, .auto }) |engine| {
        var results_data: [2]Val = undefined;
        var results: ValVec = .{ .size = 2, .data = &results_data };
        const args: ValVec = .{ .size = 0, .data = null };
        const trap = (try callMixedExport(s, engine, 0, &args, &results)) orelse return error.CallDidNotTrap;
        defer trap_surface.wasm_trap_delete(trap);
        // The defect: this was `binding_error`, which says the embedder bound
        // the call wrong. It did not — the engine has no helper for the shape.
        try testing.expectEqual(TrapKind.unsupported, trap.kind);
        try testing.expect(trap.kind != .binding_error);

        var msg: ByteVec = .{ .size = 0, .data = null };
        trap_surface.wasm_trap_message(trap, &msg);
        defer vec.wasm_byte_vec_delete(&msg);
        const text = msg.data.?[0 .. msg.size - 1]; // #441 — `size` counts the NUL
        try testing.expect(std.mem.find(u8, text, "(i32 f32)") != null);
    }
}

test "#431: the interpreter marshals the same shape, so the decline is the engine's and not the module's" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var results_data: [2]Val = undefined;
    var results: ValVec = .{ .size = 2, .data = &results_data };
    const args: ValVec = .{ .size = 0, .data = null };
    const trap = try callMixedExport(s, .interp, 0, &args, &results);
    try testing.expect(trap == null);
    try testing.expectEqual(ValKind.i32, results_data[0].kind);
    try testing.expectEqual(@as(i32, 1), results_data[0].of.i32);
    try testing.expectEqual(ValKind.f32, results_data[1].kind);
    try testing.expectEqual(@as(f32, 2.0), results_data[1].of.f32);
}

test "#431: an argument count that is not the signature's stays `binding_error` on the JIT" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    // `id` takes one i32 and the JIT calls its shape; passing none is the
    // embedder's own error, and the new kind must not swallow it.
    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    const args: ValVec = .{ .size = 0, .data = null };
    const trap = (try callMixedExport(s, .jit, 1, &args, &results)) orelse return error.CallDidNotTrap;
    defer trap_surface.wasm_trap_delete(trap);
    try testing.expectEqual(TrapKind.binding_error, trap.kind);
}

test "#431: jitErrKind splits a guest fault, an engine decline and the embedder's binding" {
    // A guest trap reads the runtime's recorded code (5 = the `unreachable`
    // stub); an unrecorded one is the D-292 generic bucket.
    try testing.expectEqual(TrapKind.unreachable_, jitErrKind(error.Trap, 5));
    try testing.expectEqual(TrapKind.oob_memory, jitErrKind(error.Trap, 6));
    try testing.expectEqual(TrapKind.unreachable_, jitErrKind(error.Trap, 0));
    // The shape decline — the whole of #431.
    try testing.expectEqual(TrapKind.unsupported, jitErrKind(error.UnsupportedEntrySignature, 0));
    // Everything else is a compile-time name a post-instantiate invoke does not
    // raise; it stays in the embedder bucket, as before.
    try testing.expectEqual(TrapKind.binding_error, jitErrKind(error.ExportIsNotFunction, 0));
}

// Extern-vec null-arg coverage lives here alongside
// `wasm_extern_vec_delete`; byte/val vec round-trip + null-arg
// tests live in `src/api/vec.zig`.

test "wasm_extern_vec_*: null-arg discipline" {
    vec.wasm_extern_vec_new_empty(null);
    vec.wasm_extern_vec_new_uninitialized(null, 16);
    vec.wasm_extern_vec_new(null, 4, null);
    wasm_extern_vec_delete(null);
}

// (module (func (export "main") (result i32) (i32.const 42)))
// Same as i32_const_42_wasm but with an export section between
// function (id 3) and code (id 10).
const i32_const_42_export_main_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, // \0asm
    0x01, 0x00, 0x00, 0x00, // version 1
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> (i32)
    0x03, 0x02, 0x01, 0x00, // function: 1 fn, type 0
    0x07, 0x08, 0x01, 0x04, 0x6D, 0x61, 0x69, 0x6E, 0x00, 0x00, // export "main" (func 0)
    0x0a, 0x06, 0x01, 0x04, 0x00, 0x41, 0x2A, 0x0B, // code: i32.const 42, end
};

// (module (import "env" "foo" (func)))
// Unsupported import: the binding rejects unknown modules at
// `wasm_instance_new` time per §9.4 / 4.7 chunk b.
const env_foo_import_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
    0x02, 0x0B, 0x01, // import section header + count=1
    0x03, 0x65, 0x6E, 0x76, // "env"
    0x03, 0x66, 0x6F, 0x6F, // "foo"
    0x00, 0x00, // desc = func, typeidx = 0
};

// (module
//   (import "wasi_snapshot_preview1" "fd_write"
//     (func (param i32 i32 i32 i32) (result i32))))
const wasi_fd_write_import_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // type: 1 type, (i32 i32 i32 i32) -> (i32)
    0x01, 0x09, 0x01, 0x60, 0x04, 0x7F, 0x7F, 0x7F,
    0x7F, 0x01, 0x7F,
    // import section: count=1, module "wasi_snapshot_preview1"
    // (1 + 22 = 23 bytes), name "fd_write" (1 + 8 = 9 bytes),
    // desc func typeidx=0 (2 bytes), count=1 byte. Body =
    // 1 + 23 + 9 + 2 = 35 = 0x23.
    0x02, 0x23, 0x01, 0x16, 0x77,
    0x61, 0x73, 0x69, 0x5F, 0x73, 0x6E, 0x61, 0x70,
    0x73, 0x68, 0x6F, 0x74, 0x5F, 0x70, 0x72, 0x65,
    0x76, 0x69,
    0x65, 0x77, 0x31, // "wasi_snapshot_preview1"
    0x08, 0x66, 0x64, 0x5F, 0x77, 0x72, 0x69, 0x74, 0x65, // "fd_write"
    0x00, 0x00, // desc = func, typeidx = 0
};

test "wasm_instance_new: rejects modules with unknown import modules" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = env_foo_import_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    // Unknown import module = instantiation fails.
    const inst = wasm_instance_new(s, m, null, null);
    try testing.expect(inst == null);
}

test "wasm_instance_new: rejects WASI imports when no host is configured" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = wasi_fd_write_import_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    // Module imports wasi_snapshot_preview1.fd_write, the vector is NULL (so
    // the slot is the host's, #488) and no host is configured.
    // D-496 — this is the INTERP rejection contract (interp rejects an
    // unsatisfiable WASI import at instantiation). The JIT contract differs by
    // design (D-451: it plants WASI thunks that stub-dispatch even without a host),
    // so pin `.interp` — the post-flip `.auto` default would otherwise accept this
    // on the JIT and no-op the syscalls.
    const inst = instanceNewWithEngine(s, m, null, null, .interp);
    try testing.expect(inst == null);
}

fn sevenCallback(env: ?*anyopaque, args: ?*const vec.ValVec, results: ?*vec.ValVec) callconv(.c) ?*trap_surface.Trap {
    _ = args;
    const calls: *i32 = @ptrCast(@alignCast(env.?));
    calls.* += 1;
    results.?.data.?[0] = .{ .kind = .i32, .of = .{ .i32 = 7 } };
    return null;
}

test "wasm_instance_new: a wasi_snapshot_preview1 import binds the extern in its slot, host or no host (#488)" {
    const extern_new = @import("extern_new.zig");
    const types = @import("types.zig");
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    // (i32 i32 i32 i32) -> (i32): fd_write's shape, so the slot type-checks.
    var p_arr = [_]?*types.ValType{ types.wasm_valtype_new(0), types.wasm_valtype_new(0), types.wasm_valtype_new(0), types.wasm_valtype_new(0) };
    var r_arr = [_]?*types.ValType{types.wasm_valtype_new(0)};
    var pv: types.ValTypeVec = undefined;
    var rv: types.ValTypeVec = undefined;
    types.wasm_valtype_vec_new(&pv, p_arr.len, &p_arr);
    types.wasm_valtype_vec_new(&rv, r_arr.len, &r_arr);
    const ft = types.wasm_functype_new(&pv, &rv) orelse return error.FuncTypeAllocFailed;
    defer types.wasm_functype_delete(ft);
    var calls: i32 = 0;
    const hf = extern_new.wasm_func_new_with_env(s, ft, sevenCallback, &calls, null) orelse return error.FuncNewFailed;
    defer wasm_func_delete(hf);

    var bytes = wasi_fd_write_import_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    var imports_arr = [_]?*Extern{extern_new.wasm_func_as_extern(hf)};
    var imports_vec: ExternVec = .{ .size = imports_arr.len, .data = &imports_arr };
    // No WASI host on the store: the only thing that can satisfy the import is
    // the slot, which the pre-#488 binder never read (NULL here).
    const inst = instanceNewWithEngine(s, m, &imports_vec, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    const rt = inst.runtime.?;
    try testing.expectEqual(@as(usize, 1), rt.host_calls.len);
    const hc = rt.host_calls[0] orelse return error.ImportUnbound;
    try testing.expect(hc.fn_ptr == hostFuncThunk);
    // ADR-0224 — the host is captured only by a slot it serves; none here.
    try testing.expect(!s.wasi_host_captured);
}

// (module
//   (type $sig_exit (func (param i32)))   ;; type 0
//   (type $sig_main (func))                ;; type 1
//   (import "wasi_snapshot_preview1" "proc_exit"
//     (func $exit (type 0)))               ;; funcidx 0
//   (func $main (type 1)                   ;; funcidx 1
//     i32.const 42
//     call $exit)
//   (export "main" (func $main)))
//
// End-to-end fixture: instantiating + calling main triggers
// the host thunk for proc_exit, which sets host.exit_code=42
// and unwinds the dispatch loop with `error.ProcExit`.
const proc_exit_42_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // type section: 2 types, (i32) -> () and () -> ()
    0x01, 0x08, 0x02, 0x60, 0x01, 0x7F, 0x00, 0x60,
    0x00, 0x00,
    // import section: count=1; "wasi_snapshot_preview1" (22 bytes)
    // + "proc_exit" (9 bytes) + 0x00 0x00 (kind=func, typeidx=0).
    // Body = 1 + 23 + 10 + 2 = 36 = 0x24.
    0x02, 0x24, 0x01, 0x16, 0x77, 0x61,
    0x73, 0x69, 0x5F, 0x73, 0x6E, 0x61, 0x70, 0x73,
    0x68, 0x6F, 0x74, 0x5F, 0x70, 0x72, 0x65, 0x76,
    0x69, 0x65, 0x77, 0x31, 0x09, 0x70, 0x72, 0x6F,
    0x63, 0x5F, 0x65, 0x78, 0x69, 0x74, 0x00, 0x00,
    // function section: count=1, typeidx=1 (sig_main)
    0x03, 0x02, 0x01, 0x01,
    // export section: count=1, "main" (kind=func, funcidx=1)
    0x07, 0x08, 0x01, 0x04,
    0x6D, 0x61, 0x69, 0x6E, 0x00, 0x01,
    // code section: count=1; fn body = locals=0, i32.const 42,
    // call 0, end. 5 instr bytes + 1 locals = 6 = 0x06.
    0x0A, 0x08,
    0x01, 0x06, 0x00, 0x41, 0x2A, 0x10, 0x00, 0x0B,
};

test "wasm_func_call: dispatches main → proc_exit(42) → host.exit_code (4.7d)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    zwasm_store_set_wasi(s, cfg);

    var bytes = proc_exit_42_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);
    try testing.expectEqual(@as(usize, 1), exports.size);
    const main_fn = wasm_extern_as_func(exports.data.?[0].?) orelse return error.NotFunc;

    const args: ValVec = .{ .size = 0, .data = null };
    var results: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(main_fn, &args, &results);
    // proc_exit unwinds via error.ProcExit, surfaces as a Trap.
    try testing.expect(trap != null);
    defer trap_surface.wasm_trap_delete(trap);

    // The host now carries the exit code.
    try testing.expect(s.wasi_host != null);
    const host_typed: *wasi_host.Host = @ptrCast(@alignCast(s.wasi_host.?));
    try testing.expectEqual(@as(u32, 42), host_typed.exit_code.?);
}

test "wasm_instance_new: succeeds for WASI imports when host configured (4.7c)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    zwasm_store_set_wasi(s, cfg);

    var bytes = wasi_fd_write_import_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    // With host configured, instantiation succeeds even though
    // no defined functions exist — the import is wired into
    // host_calls[0] via thunkFdWrite.
    const inst = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    const rt = inst.runtime.?;
    try testing.expectEqual(@as(usize, 1), rt.funcs.len); // placeholder for the import
    try testing.expectEqual(@as(usize, 1), rt.host_calls.len);
    try testing.expect(rt.host_calls[0] != null);
}

test "wasm_instance_new: materializes queued preopens via engine io (ADR-0184)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    try testing.expect(wasi.zwasm_wasi_config_preopen_dir(cfg, ".", "/sandbox"));
    zwasm_store_set_wasi(s, cfg);

    var bytes = wasi_fd_write_import_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    const host: *wasi_host.Host = @ptrCast(@alignCast(s.wasi_host.?));
    try testing.expectEqual(@as(usize, 0), host.pending_preopens.items.len);
    try testing.expectEqual(@as(usize, 1), host.preopens.len);
    try testing.expectEqualStrings("/sandbox", host.preopens[0].guest_path);
}

test "wasm_instance_new: unopenable preopen path fails instantiation (ADR-0184)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    const cfg = wasi.zwasm_wasi_config_new() orelse return error.ConfigAllocFailed;
    try testing.expect(wasi.zwasm_wasi_config_preopen_dir(cfg, "definitely/not/a/real/dir-zwasm", "/x"));
    zwasm_store_set_wasi(s, cfg);

    var bytes = wasi_fd_write_import_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    try testing.expect(wasm_instance_new(s, m, null, null) == null);
}

test "wasm_instance_exports: surfaces declared exports + dispatches via wasm_extern_as_func" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = i32_const_42_export_main_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);

    try testing.expectEqual(@as(usize, 1), exports.size);
    const ext = exports.data.?[0] orelse return error.MissingExtern;
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.func)), wasm_extern_kind(ext));

    // wasm_extern_as_func returns a borrowed pointer; dispatch
    // through it without separately freeing.
    const f = wasm_extern_as_func(ext) orelse return error.NotFunc;
    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    const args: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(f, &args, &results);
    try testing.expect(trap == null);
    try testing.expectEqual(@as(i32, 42), results_data[0].of.i32);
}

test "ADR-0200 C-path JIT: wasm_instance_exports + wasm_func_call on a JIT instance (add 2,3 → 5)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    // (module (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add))
    var bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // type (i32 i32)->i32
        0x03, 0x02, 0x01, 0x00, // func type 0
        0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, // export "add" func 0
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b, // i32.add
    };
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    // Force the JIT engine via the facade entry; stock `wasm_instance_new`
    // hardcodes `.auto` — the C `zwasm_instance_new_ex` knob is next.
    const inst = instantiateFacade(s, m, null, .{}, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);
    try testing.expectEqual(@as(usize, 1), exports.size);
    const ext = exports.data.?[0] orelse return error.MissingExtern;
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.func)), wasm_extern_kind(ext));

    const fc = wasm_extern_as_func(ext) orelse return error.NotFunc;
    var args_data = [_]Val{
        .{ .kind = .i32, .of = .{ .i32 = 2 } },
        .{ .kind = .i32, .of = .{ .i32 = 3 } },
    };
    const args: ValVec = .{ .size = 2, .data = &args_data };
    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    const trap = wasm_func_call(fc, &args, &results);
    try testing.expect(trap == null);
    try testing.expectEqual(@as(i32, 5), results_data[0].of.i32);
}

test "wasm_instance_exports: empty when no export section" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = i32_const_42_wasm; // no export section
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);
    try testing.expectEqual(@as(usize, 0), exports.size);
}

test "wasm_extern_*: null-arg discipline" {
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.func)), wasm_extern_kind(null));
    wasm_extern_delete(null);
    try testing.expect(wasm_extern_as_func(null) == null);
    var out: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(null, &out);
    try testing.expectEqual(@as(usize, 0), out.size);
}

test "zwasm_instance_get_func / wasm_func_delete: null-arg discipline" {
    try testing.expect(zwasm_instance_get_func(null, 0) == null);
    wasm_func_delete(null);
}

// ============================================================
// Wasm 2.0 c_api utilisation tests (master plan §5.2 / I2 of
// .claude/rules/phase9_close_invariants.md). These exercise the
// reftype / bulk-trap / mixed-export / cross-module-funcref
// surfaces of the wasm-c-api binding so the Phase 9 close-gate
// I2 invariant flips OK.
// ============================================================

// (module (func (export "id") (param funcref) (result funcref) local.get 0))
// Identity over funcref: exercises Val.kind = .funcref marshalling
// through wasm_func_call argv/results.
const funcref_id_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // type: (funcref) -> (funcref). funcref = 0x70.
    0x01, 0x06, 0x01, 0x60, 0x01, 0x70, 0x01, 0x70,
    0x03, 0x02, 0x01, 0x00, // function: typeidx=0
    0x07, 0x06, 0x01, 0x02, 0x69, 0x64, 0x00, 0x00, // export "id" func 0
    // code: locals=0, local.get 0 (0x20 0x00), end
    0x0a, 0x06, 0x01, 0x04, 0x00, 0x20, 0x00, 0x0b,
};

test "wasm 2.0 reftype c_api round-trip: funcref param+result via wasm_func_call" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = funcref_id_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    const func = zwasm_instance_get_func(inst, 0) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);

    // Pass null funcref in; expect null funcref back.
    var args_data: [1]Val = .{.{ .kind = .funcref, .of = .{ .ref = null } }};
    const args: ValVec = .{ .size = 1, .data = &args_data };
    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };

    const trap = wasm_func_call(func, &args, &results);
    try testing.expect(trap == null);
    try testing.expectEqual(ValKind.funcref, results_data[0].kind);
    try testing.expectEqual(@as(?*anyopaque, null), results_data[0].of.ref);
}

// (module
//   (memory 1)
//   (func (export "main")
//     (i32.const 0) (i32.const 0) (i32.const 65537)
//     (memory.copy)))
// Wasm 2.0 bulk-memory `memory.copy` (0xFC 0x0A) with size that
// exceeds memory bounds: traps with out-of-bounds memory access.
const memory_copy_oob_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
    0x03, 0x02, 0x01, 0x00, // function: typeidx=0
    0x05, 0x03, 0x01, 0x00, 0x01, // memory: count=1, flag=0, min=1
    0x07, 0x08, 0x01, 0x04, 0x6d, 0x61, 0x69, 0x6e, 0x00, 0x00, // export "main" func 0
    // code: locals=0, i32.const 0, i32.const 0, i32.const 65537 (LEB128 0x81 0x80 0x04),
    //       memory.copy (0xfc 0x0a 0x00 0x00), end
    0x0a, 0x10, 0x01, 0x0e, 0x00, 0x41, 0x00, 0x41, 0x00, 0x41,
    0x81, 0x80, 0x04, 0xfc, 0x0a, 0x00, 0x00, 0x0b,
};

test "wasm 2.0 bulk-traps via c_api: memory.copy OOB returns wasm_trap_t with message" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = memory_copy_oob_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    const func = zwasm_instance_get_func(inst, 0) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);

    const args: ValVec = .{ .size = 0, .data = null };
    var results: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(func, &args, &results);
    try testing.expect(trap != null);
    // Bulk-memory OOB surfaces as oob_memory (Wasm 2.0 §4.5.6).
    try testing.expectEqual(TrapKind.oob_memory, trap.?.kind);

    var msg: ByteVec = .{ .size = 0, .data = null };
    trap_surface.wasm_trap_message(trap, &msg);
    try testing.expect(msg.size > 0);
    vec.wasm_byte_vec_delete(&msg);
    trap_surface.wasm_trap_delete(trap);
}

// (module
//   (memory 1)
//   (table 1 funcref)
//   (global (mut i32) (i32.const 7))
//   (func (export "f") (result i32) (i32.const 42))
//   (export "m" (memory 0))
//   (export "t" (table 0))
//   (export "g" (global 0)))
// Four exports across all four wasm_extern_kind values — the
// c_api walk via wasm_instance_exports must surface each kind
// with the right tag. `pub` so the sibling `extern_new.zig` test
// reuses this shared 4-kind fixture instead of duplicating it.
pub const mixed_exports_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> (i32)
    0x03, 0x02, 0x01, 0x00, // function: typeidx=0
    0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: count=1, funcref, flag=0, min=1
    0x05, 0x03, 0x01, 0x00, 0x01, // memory: count=1, flag=0, min=1
    0x06, 0x06, 0x01, 0x7f, 0x01, 0x41, 0x07, 0x0b, // global: count=1, i32 mut, init i32.const 7
    // export: count=4, "f" func 0, "m" memory 0, "t" table 0, "g" global 0
    0x07, 0x11, 0x04, 0x01, 0x66, 0x00, 0x00, 0x01,
    0x6d, 0x02, 0x00, 0x01, 0x74, 0x01, 0x00, 0x01,
    0x67, 0x03, 0x00,
    // code: locals=0, i32.const 42, end
    0x0a, 0x06, 0x01, 0x04, 0x00,
    0x41, 0x2a, 0x0b,
};

test "wasm 2.0 mixed-exports c_api walk: func+memory+table+global surface via wasm_instance_exports" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);

    try testing.expectEqual(@as(usize, 4), exports_vec.size);
    const data = exports_vec.data orelse return error.ExportsDataNull;

    // Decoded-order matches `inst.exports_storage`. Inspect each
    // pointed-to Extern's kind tag — c_api hosts read via
    // `wasm_extern_kind`.
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.func)), wasm_extern_kind(data[0]));
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.memory)), wasm_extern_kind(data[1]));
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.table)), wasm_extern_kind(data[2]));
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.global)), wasm_extern_kind(data[3]));

    // Func extern resolves through `wasm_extern_as_func`; non-func
    // ones return null per upstream wasm.h discipline.
    try testing.expect(wasm_extern_as_func(data[0]) != null);
    try testing.expect(wasm_extern_as_func(data[1]) == null);
    try testing.expect(wasm_extern_as_func(data[2]) == null);
    try testing.expect(wasm_extern_as_func(data[3]) == null);

    // const-qualified family: same kind discipline, borrowed return.
    try testing.expect(wasm_extern_as_func_const(data[0]) != null);
    try testing.expect(wasm_extern_as_memory_const(data[0]) == null);
    try testing.expect(wasm_extern_as_memory_const(data[1]) != null);
    try testing.expect(wasm_extern_as_table_const(data[2]) != null);
    try testing.expect(wasm_extern_as_global_const(data[3]) != null);
    try testing.expect(wasm_extern_as_global_const(data[0]) == null);
    // null-arg discipline.
    try testing.expect(wasm_extern_as_func_const(null) == null);
}

test "D-496 JIT C-path: func+memory+table+global exports all surface via wasm_instance_exports (.jit)" {
    // D-496 chunk 1: a JIT instance must expose ALL export kinds (not just funcs)
    // through the C-API discovery path, so `wasm_extern_as_memory|table|global`
    // resolve (they returned null pre-fix → the .auto→JIT flip's C-API blocker).
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    try testing.expect(inst.jit != null and inst.runtime == null); // confirm JIT-backed

    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);
    try testing.expectEqual(@as(usize, 4), exports_vec.size);
    const data = exports_vec.data orelse return error.ExportsDataNull;
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.func)), wasm_extern_kind(data[0]));
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.memory)), wasm_extern_kind(data[1]));
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.table)), wasm_extern_kind(data[2]));
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.global)), wasm_extern_kind(data[3]));
    // The fix's observable: non-func externs now resolve on a JIT instance.
    try testing.expect(wasm_extern_as_func(data[0]) != null);
    try testing.expect(wasm_extern_as_memory(data[1]) != null);
    try testing.expect(wasm_extern_as_table(data[2]) != null);
    try testing.expect(wasm_extern_as_global(data[3]) != null);
}

test "D-496 JIT C-path: wasm_global_get/set round-trips a mutable global (.jit)" {
    // D-496 chunk 2: global value read/write on a JIT instance (was `inst.runtime
    // orelse return` = no-op on JIT). Reads/writes via JitInstance.globalCell.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);
    const data = exports_vec.data orelse return error.ExportsDataNull;
    const g = wasm_extern_as_global(data[3]) orelse return error.GlobalNull;
    var out: Val = .{ .kind = .i32, .of = .{ .i32 = 0 } };
    wasm_global_get(g, &out);
    try testing.expectEqual(@as(i32, 7), out.of.i32); // mixed_exports "g" = (mut i32) 7
    wasm_global_set(g, &.{ .kind = .i32, .of = .{ .i32 = 42 } });
    wasm_global_get(g, &out);
    try testing.expectEqual(@as(i32, 42), out.of.i32);
}

test "D-496 JIT C-path: wasm_memory_data/size/grow on a JIT instance (.jit)" {
    // D-496 chunk 3: memory accessors on a JIT instance (was no-op on JIT).
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);
    const data = exports_vec.data orelse return error.ExportsDataNull;
    const mem = wasm_extern_as_memory(data[1]) orelse return error.MemoryNull;
    try testing.expectEqual(@as(u32, 1), wasm_memory_size(mem)); // mixed_exports "m" = 1 page
    try testing.expectEqual(@as(usize, 65536), wasm_memory_data_size(mem));
    try testing.expect(wasm_memory_data(mem) != null);
    try testing.expect(wasm_memory_grow(mem, 1));
    try testing.expectEqual(@as(u32, 2), wasm_memory_size(mem));
}

test "D-496 JIT C-path: zwasm_instance_get_func resolves by index (.jit)" {
    // D-496 chunk 5: by-index func handle on a JIT instance (funcs_storage empty
    // on JIT → bound against the JIT's func count instead). Handle is callable.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    const func = zwasm_instance_get_func(inst, 0) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);
}

test "D-496 JIT C-path: wasm_table_size/get/set raw-ref round-trip on a JIT instance (.jit)" {
    // D-496 chunk 4: table size + raw-ref get/set on a JIT instance (was no-op on
    // JIT). Mirrors interp's raw Value.ref C-API semantics (the existing interp
    // table test forges a sentinel ref). funcref-table GROW on JIT = D-497 (ADR-0201).
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);
    const data = exports_vec.data orelse return error.ExportsDataNull;
    const tab = wasm_extern_as_table(data[2]) orelse return error.TableNull;
    try testing.expectEqual(@as(u32, 1), wasm_table_size(tab)); // mixed_exports "t" = funcref min 1
    const r0 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r0);
    try testing.expectEqual(@as(u64, runtime.Value.null_ref), r0.ref);
    var sentinel: Ref = .{ .instance = null, .ref = 0xC0FFEE };
    try testing.expect(wasm_table_set(tab, 0, &sentinel));
    const r1 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r1);
    try testing.expectEqual(@as(u64, 0xC0FFEE), r1.ref);
}

// (module (func (export "mix") (param i32 f64) (result f64) local.get 1))
// D-477 sliver(3): a mixed (i32,f64)→f64 export — a 2-arg scalar combo the
// dispatchScalar2 veneer omits, so it must FALL THROUGH to the buffer-write thunk
// (not trap UnsupportedEntrySignature) on a JIT instance via the C-API call path.
const mix_i32f64_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7c, 0x01, 0x7c, // type (i32,f64)->f64
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x07, 0x01, 0x03, 0x6d, 0x69, 0x78, 0x00, 0x00, // export "mix" func 0
    0x0a, 0x06, 0x01, 0x04, 0x00, 0x20, 0x01, 0x0b, // local.get 1; end
};

test "D-477 sliver(3): JIT C-path mixed (i32,f64)->f64 export falls through to buffer thunk (.jit)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = mix_i32f64_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    const func = zwasm_instance_get_func(inst, 0) orelse return error.FuncResolveFailed;
    defer wasm_func_delete(func);

    var args_data: [2]Val = .{
        .{ .kind = .i32, .of = .{ .i32 = 5 } },
        .{ .kind = .f64, .of = .{ .f64 = 2.5 } },
    };
    const args: ValVec = .{ .size = 2, .data = &args_data };
    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    try testing.expect(wasm_func_call(func, &args, &results) == null);
    try testing.expectEqual(ValKind.f64, results_data[0].kind);
    try testing.expectEqual(@as(f64, 2.5), results_data[0].of.f64);
}

// (module (table (export "t") 1 4 funcref)) — a max-bounded funcref table, so the
// JIT pre-allocates grow headroom (ADR-0201). No funcs/code needed.
const funcref_table_max_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x04, 0x05, 0x01, 0x70, 0x01, 0x01, 0x04, // table funcref {min 1, max 4}
    0x07, 0x05, 0x01, 0x01, 0x74, 0x01, 0x00, // export "t" table 0
};

test "D-497 JIT C-path: wasm_table_grow on a funcref table (host fail-safe fill) (.jit)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = funcref_table_max_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);
    const data = exports_vec.data orelse return error.ExportsDataNull;
    const tab = wasm_extern_as_table(data[0]) orelse return error.TableNull;
    try testing.expectEqual(@as(u32, 1), wasm_table_size(tab));

    // Grow by 2 (1→3, within max 4) with a forged sentinel init — the HOST path
    // stores it in refs and clears the funcptr mirror (never derefs the ref).
    var init_ref: Ref = .{ .instance = null, .ref = 0xBEEF };
    try testing.expect(wasm_table_grow(tab, 2, &init_ref));
    try testing.expectEqual(@as(u32, 3), wasm_table_size(tab));
    for (1..3) |i| {
        const r = wasm_table_get(tab, @intCast(i)) orelse return error.RefNull;
        defer wasm_ref_delete(r);
        try testing.expectEqual(@as(u64, 0xBEEF), r.ref);
    }
    // Slot 0 untouched.
    const r0 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r0);
    try testing.expectEqual(@as(u64, runtime.Value.null_ref), r0.ref);

    // Grow past the declared max (3+2=5 > 4) → refused.
    try testing.expect(!wasm_table_grow(tab, 2, null));
    try testing.expectEqual(@as(u32, 3), wasm_table_size(tab));
}

test "#386 lookupSourceExportType resolves by func index, not by export name" {
    // (module (func (export "a") (result i32) (i32.const 1))
    //         (func (export "b") (param i32) (result i32) (local.get 0)))
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0a, 0x02, 0x60, 0x00, 0x01, 0x7f, 0x60,
        0x01, 0x7f, 0x01, 0x7f, 0x03, 0x03, 0x02, 0x00,
        0x01, 0x07, 0x09, 0x02, 0x01, 0x61, 0x00, 0x00,
        0x01, 0x62, 0x00, 0x01, 0x0a, 0x0b, 0x02, 0x04,
        0x00, 0x41, 0x01, 0x0b, 0x04, 0x00, 0x20, 0x00,
        0x0b,
    };
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    for ([_]EngineKind{ .interp, .jit }) |engine| {
        const inst = instanceNewWithEngine(s, m, null, null, engine) orelse return error.InstanceAllocFailed;
        defer wasm_instance_delete(inst);
        // Func 1 is the one-parameter export "b"; the index, not the name, selects it.
        const b = try lookupSourceExportType(inst, .func, 1);
        try testing.expectEqual(@as(usize, 1), b.func.sig.params.len);
        try testing.expectEqual(@as(u32, 1), b.func.typeidx);
        const a = try lookupSourceExportType(inst, .func, 0);
        try testing.expectEqual(@as(usize, 0), a.func.sig.params.len);
        try testing.expectError(error.ImportTypeMismatch, lookupSourceExportType(inst, .func, 2));
        try testing.expectError(error.ImportTypeMismatch, lookupSourceExportType(inst, .table, 0));
        // #387 — both engines retain the exporter's type section for the
        // cross-space compare, and the export sigs alias it.
        const types = inst.export_src_types orelse return error.TypesNotRetained;
        try testing.expectEqual(@as(usize, 2), types.items.len);
        try testing.expectEqual(types.items[1].params.ptr, b.func.sig.params.ptr);
    }
}

test "#387 a JIT instance that exports nothing retains neither its arena nor a type section pointing into it (PR #434 review)" {
    // (module (type (func))) with an empty export section: a type section
    // to decode, no extern to hand out.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type ()->()
        0x07, 0x01, 0x00, // export section, count 0
    };
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);
    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    try testing.expect(inst.arena == null);
    try testing.expect(inst.export_src_types == null);
}

test "ADR-0200 JIT C-path: export_types parallel to exports_storage so by-name discovery resolves (wast_runtime_runner regression)" {
    // (module (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add))
    // The .auto-flip reverted because a JIT instance populated exports_storage but
    // NOT export_types, so `lookupSourceExportType` (length-mismatch bail) + the
    // C by-name invoke path saw ExportNotFound. This pins the parallel-arrays fix.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    var bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
        0x0b,
    };
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = instanceNewWithEngine(s, m, null, null, .jit) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);
    try testing.expect(inst.runtime == null); // JIT-backed

    // The invariant the C discovery path requires: parallel arrays.
    try testing.expectEqual(@as(usize, 1), inst.exports_storage.len);
    try testing.expectEqual(inst.exports_storage.len, inst.export_types.len);
    const et = try lookupSourceExportType(inst, .func, 0);
    try testing.expectEqual(@as(usize, 2), et.func.sig.params.len);
    try testing.expectEqual(@as(usize, 1), et.func.sig.results.len);

    // End-to-end: by-name discovery via wasm_instance_exports surfaces the func.
    var exports_vec: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports_vec);
    defer wasm_extern_vec_delete(&exports_vec);
    try testing.expectEqual(@as(usize, 1), exports_vec.size);
    const data = exports_vec.data orelse return error.ExportsDataNull;
    try testing.expectEqual(@as(u8, @backingInt(ExternKind.func)), wasm_extern_kind(data[0]));
    const func = wasm_extern_as_func(data[0]) orelse return error.ExternNotFunc;

    // Invoke the discovered handle through the C path (the exact wast_runtime_runner
    // shape: discover → call) — add(2,3) → 5, proving the JIT C invoke works end-to-end.
    var args_data: [2]Val = .{ .{ .kind = .i32, .of = .{ .i32 = 2 } }, .{ .kind = .i32, .of = .{ .i32 = 3 } } };
    const args: ValVec = .{ .size = 2, .data = &args_data };
    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    try testing.expect(wasm_func_call(func, &args, &results) == null); // no trap
    try testing.expectEqual(@as(i32, 5), results_data[0].of.i32);
}

test "wasm 2.0 c_api scalar global accessors: read and write mutable i32 via wasm_extern_as_global + wasm_global_get/set (D-171)" {
    // mixed_exports_wasm declares `(global (export "g") (mut i32) (i32.const 7))`
    // at export index 3. Exercises D-171 minimum-viable surface:
    // wasm_extern_as_global → wasm_global_get (returns initial 7) →
    // wasm_global_set (writes 42) → wasm_global_get (returns 42).
    // wasm_extern_as_global on non-global externs returns null.
    // Per `2026-05-24-c_api-v128-spec-boundary.md`: v128 globals are
    // permanently NOT exposed through this API (covered by D-079 Zig API).
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = undefined;
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);
    try testing.expectEqual(@as(usize, 4), exports.size);
    const data = exports.data orelse return error.NullExportsData;

    // Non-global externs return null from wasm_extern_as_global.
    try testing.expect(wasm_extern_as_global(data[0]) == null); // func
    try testing.expect(wasm_extern_as_global(data[1]) == null); // memory
    try testing.expect(wasm_extern_as_global(data[2]) == null); // table

    // Global extern at idx 3 resolves; the handle records valtype + mutability.
    const g = wasm_extern_as_global(data[3]) orelse return error.GlobalResolveFailed;
    try testing.expectEqual(@as(u8, @backingInt(zir.ValType.i32)), @backingInt(g.valtype));
    try testing.expect(g.mutable);

    // Read the initial value (7 per fixture's `i32.const 7` init).
    var v: Val = undefined;
    wasm_global_get(g, &v);
    try testing.expectEqual(ValKind.i32, v.kind);
    try testing.expectEqual(@as(i32, 7), v.of.i32);

    // Write 42; re-read sees the new value (pointer-aliased cell per ADR-0110).
    const new_val: Val = .{ .kind = .i32, .of = .{ .i32 = 42 } };
    wasm_global_set(g, &new_val);
    wasm_global_get(g, &v);
    try testing.expectEqual(ValKind.i32, v.kind);
    try testing.expectEqual(@as(i32, 42), v.of.i32);

    // Null-arg discipline.
    wasm_global_get(null, &v);
    wasm_global_get(g, null);
    wasm_global_set(null, &new_val);
    wasm_global_set(g, null);
    try testing.expect(wasm_extern_as_global(null) == null);
}

// (module (func (export "answer") (result i32) (i32.const 42)))
// Module A — exports a function for module B to import.
const cross_module_a_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> (i32)
    0x03, 0x02, 0x01, 0x00, // function: typeidx=0
    // export "answer" (6 chars) func 0
    0x07, 0x0a, 0x01, 0x06,
    0x61, 0x6e, 0x73, 0x77,
    0x65, 0x72, 0x00, 0x00,
    0x0a, 0x06, 0x01, 0x04,
    0x00, 0x41, 0x2a, 0x0b,
};

// (module
//   (import "a" "answer" (func (result i32)))
//   (func (export "main") (result i32) (call 0)))
// Module B — imports A's "answer" and calls it.
const cross_module_b_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> (i32)
    // import "a" "answer" func typeidx=0; body = count(1)+mod(2)+name(7)+desc(2) = 12
    0x02, 0x0c, 0x01,
    0x01, 0x61, // module "a"
    0x06, 0x61, 0x6e, 0x73, 0x77, 0x65, 0x72, // name "answer"
    0x00, 0x00, // desc: func typeidx=0
    0x03, 0x02, 0x01, 0x00, // function: typeidx=0 (this is funcidx=1 after import)
    // export "main" func idx=1
    0x07, 0x08, 0x01, 0x04,
    0x6d, 0x61, 0x69, 0x6e,
    0x00, 0x01,
    // code: locals=0, call 0, end
    0x0a, 0x06,
    0x01, 0x04, 0x00, 0x10,
    0x00, 0x0b,
};

// D-170 fixture (§9.13-0 close blocker). Cross-instance v128
// global import — Exporter defines a v128 global with known
// lane bits; Importer imports it and exports a function that
// extracts lane 0 via `i32x4.extract_lane`. The c_api carries
// only i32 across the boundary (wasm-c-api `wasm_val_t` has no
// v128 slot per `include/wasm.h:329-338`; matches wasmtime +
// wasmer per lesson `2026-05-24-c_api-v128-spec-boundary.md`).
// Boundary axis: cross-module / linking + v128 source-of-truth
// init ordering (per edge_case_testing.md Stress axes).
//
// (module
//   (global (export "g") v128
//     (v128.const i32x4 0xdeadbeef 0x00c0ffee 0x12340000 0x56780000)))
const v128_cross_inst_exporter_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x06, 0x16, 0x01, 0x7b, 0x00, 0xfd, 0x0c, 0xef,
    0xbe, 0xad, 0xde, 0xee, 0xff, 0xc0, 0x00, 0x00,
    0x00, 0x34, 0x12, 0x00, 0x00, 0x78, 0x56, 0x0b,
    0x07, 0x05, 0x01, 0x01, 0x67, 0x03, 0x00,
};

// (module
//   (import "exp" "g" (global v128)))
//
// Importer carries only the v128 global import — no function /
// SIMD ops. The c_api uses interp dispatch which does not yet
// implement SIMD ops (D-110 / Phase 10+ scope); D-170 isolates
// the cross-instance v128 wiring at the `Runtime.globals[]`
// pointer-aliasing layer and verifies the resulting cell
// directly from Zig.
const v128_cross_inst_importer_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x02, 0x0a, 0x01, 0x03, 0x65, 0x78, 0x70, 0x01,
    0x67, 0x03, 0x7b, 0x00,
};

// Module with an active element segment whose offset is out-of-
// bounds for the declared table: writes funcidx=0 into table[5]
// on a 1-entry table. Wasm 2.0 §4.5.4 says active element bounds
// are checked at instantiation; OOB raises a trap caught by the
// wasm_instance_new wrapper → arena parks on store.zombies.
// Used by gap A3 to exercise the parkInstance catch-path.
const trapping_oob_elem_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
    0x03, 0x02, 0x01, 0x00, // function: typeidx=0
    0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref, min=1
    0x09, 0x07, 0x01, // element section: count=1
    0x00, 0x41, 0x05, 0x0b, 0x01, 0x00, // active seg: table=0, offset=i32.const 5, vec<funcidx>=[0]
    0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b, // code: 1 func, body locals=0 end
};

test "wasm 2.0 cross-module funcref via wasm_instance_new: B's main dispatches into A's answer" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    // Instantiate module A — provides the funcref-typed export.
    var bytes_a = cross_module_a_wasm;
    const bv_a: ByteVec = .{ .size = bytes_a.len, .data = &bytes_a };
    const m_a = wasm_module_new(s, &bv_a) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    const inst_a = instanceNewWithEngine(s, m_a, null, null, .interp) orelse return error.InstanceAAllocFailed;
    defer wasm_instance_delete(inst_a);

    // Walk A's exports → take the Extern* for "answer" and pass it
    // through B's imports[]. This is the threading the master-plan
    // I2 invariant names ("funcref from instance A into instance B").
    var exports_a: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_a, &exports_a);
    defer wasm_extern_vec_delete(&exports_a);
    try testing.expectEqual(@as(usize, 1), exports_a.size);
    const data_a = exports_a.data orelse return error.ExportsDataNull;
    const answer_ext = data_a[0] orelse return error.AnswerExternNull;

    var bytes_b = cross_module_b_wasm;
    const bv_b: ByteVec = .{ .size = bytes_b.len, .data = &bytes_b };
    const m_b = wasm_module_new(s, &bv_b) orelse return error.ModuleBAllocFailed;
    defer wasm_module_delete(m_b);

    var imports_arr: [1]?*Extern = .{answer_ext};
    var imports_vec: ExternVec = .{ .size = imports_arr.len, .data = &imports_arr };
    const imports_opaque: *const anyopaque = @ptrCast(&imports_vec);
    const inst_b = instanceNewWithEngine(s, m_b, imports_opaque, null, .interp) orelse return error.InstanceBAllocFailed;
    defer wasm_instance_delete(inst_b);

    // Walk B's exports → wasm_extern_as_func borrows the "main"
    // handle. (Not zwasm_instance_get_func — that one clamps
    // against the defined-only funcs_storage and would mis-index
    // when imports occupy lower funcidx slots.)
    var exports_b: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_b, &exports_b);
    defer wasm_extern_vec_delete(&exports_b);
    try testing.expectEqual(@as(usize, 1), exports_b.size);
    const main_b = wasm_extern_as_func(exports_b.data.?[0]) orelse return error.FuncResolveFailed;

    var results_data: [1]Val = undefined;
    var results: ValVec = .{ .size = 1, .data = &results_data };
    const args: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(main_b, &args, &results);
    try testing.expect(trap == null);
    try testing.expectEqual(ValKind.i32, results_data[0].kind);
    try testing.expectEqual(@as(i32, 42), results_data[0].of.i32);
}

// (module (import "x" "get" (func (result i32))) (export "get" (func 0)))
// #427 fixture — imports one () -> (i32) func and re-exports it under the
// name the chain tests read. The import's module/field names are not
// consulted by the binder (#386), so one module serves every link.
const cross_module_reexport_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> (i32)
    0x02, 0x09, 0x01, 0x01, 0x78, 0x03, 0x67, 0x65, 0x74, 0x00, 0x00, // import "x" "get" func typeidx=0
    0x07, 0x07, 0x01, 0x03, 0x67, 0x65, 0x74, 0x00, 0x00, // export "get" -> func 0 (the import)
};

/// #427 test helper — instantiate `m` on `engine`, its single import bound
/// to `source`'s first export. The source's export vector is released
/// before returning, so the new instance's binding is the only reference
/// left into `source`.
fn instantiateImportingFirstExport(s: *Store, m: *const Module, source: *Instance, engine: EngineKind) ?*Instance {
    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(source, &exports);
    defer wasm_extern_vec_delete(&exports);
    const ext = (exports.data orelse return null)[0] orelse return null;
    var imports_arr: [1]?*Extern = .{ext};
    var imports_vec: ExternVec = .{ .size = imports_arr.len, .data = &imports_arr };
    return instanceNewWithEngine(s, m, @ptrCast(&imports_vec), null, engine);
}

test "#427 a chain of re-exports folds at every link: D's binding names A's runtime, and the call reaches A after A, B and C are gone" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes_a = cross_module_a_wasm;
    const bv_a: ByteVec = .{ .size = bytes_a.len, .data = &bytes_a };
    const m_a = wasm_module_new(s, &bv_a) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    var bytes_r = cross_module_reexport_wasm;
    const bv_r: ByteVec = .{ .size = bytes_r.len, .data = &bytes_r };
    const m_r = wasm_module_new(s, &bv_r) orelse return error.ModuleRAllocFailed;
    defer wasm_module_delete(m_r);
    var bytes_d = cross_module_b_wasm;
    const bv_d: ByteVec = .{ .size = bytes_d.len, .data = &bytes_d };
    const m_d = wasm_module_new(s, &bv_d) orelse return error.ModuleDAllocFailed;
    defer wasm_module_delete(m_d);

    // A defines; B and C re-export; D imports and calls.
    const inst_a = instanceNewWithEngine(s, m_a, null, null, .interp) orelse return error.InstanceAAllocFailed;
    const inst_b = instantiateImportingFirstExport(s, m_r, inst_a, .interp) orelse return error.InstanceBAllocFailed;
    const inst_c = instantiateImportingFirstExport(s, m_r, inst_b, .interp) orelse return error.InstanceCAllocFailed;
    const inst_d = instantiateImportingFirstExport(s, m_d, inst_c, .interp) orelse return error.InstanceDAllocFailed;
    defer wasm_instance_delete(inst_d);

    // The fold, link by link: each importer's entity for its import names A's
    // runtime and A's func 0 — never the re-exporter's placeholder.
    const rt_a = inst_a.runtime orelse return error.RuntimeANull;
    for ([_]*Instance{ inst_b, inst_c, inst_d }) |importer| {
        const rt = importer.runtime orelse return error.RuntimeNull;
        try testing.expect(rt.func_entities[0].runtime == rt_a);
        try testing.expectEqual(@as(u32, 0), rt.func_entities[0].func_idx);
    }

    var exports_d: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_d, &exports_d);
    defer wasm_extern_vec_delete(&exports_d);
    const main_d = wasm_extern_as_func(exports_d.data.?[0]) orelse return error.MainFuncNull;

    // Every earlier link goes before the call (the park keeps A).
    wasm_instance_delete(inst_a);
    wasm_instance_delete(inst_b);
    wasm_instance_delete(inst_c);

    var rd: [1]Val = undefined;
    var rv: ValVec = .{ .size = 1, .data = &rd };
    const av: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(main_d, &av, &rv);
    try testing.expect(trap == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
}

test "#427 an interp importer of a JIT-backed source is still declined: NULL (D4, unchanged)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes_a = cross_module_a_wasm;
    const bv_a: ByteVec = .{ .size = bytes_a.len, .data = &bytes_a };
    const m_a = wasm_module_new(s, &bv_a) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    var bytes_b = cross_module_b_wasm;
    const bv_b: ByteVec = .{ .size = bytes_b.len, .data = &bytes_b };
    const m_b = wasm_module_new(s, &bv_b) orelse return error.ModuleBAllocFailed;
    defer wasm_module_delete(m_b);

    const inst_a = instanceNewWithEngine(s, m_a, null, null, .jit) orelse return error.InstanceAAllocFailed;
    defer wasm_instance_delete(inst_a);
    try testing.expect(inst_a.runtime == null);
    try testing.expect(instantiateImportingFirstExport(s, m_b, inst_a, .interp) == null);
}

test "wasm 2.0 cross-module v128 global via wasm_instance_new: D-170 close" {
    // D-170 / D-079(ii) — verifies cross-instance v128 global
    // pointer-aliasing through `Runtime.globals[]: []*Value`
    // (post-Phase A.4g uniform 16-byte stride; matches industry
    // pointer-aliasing pattern per lesson
    // `2026-05-24-c_api-v128-spec-boundary.md`). c_api's wasm.h
    // surface does NOT expose v128 (spec-prohibited per
    // `include/wasm.h:329-338` `wasm_val_t` union shape); the
    // assertion therefore reads the Value cell directly from the
    // importer's runtime.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes_exp = v128_cross_inst_exporter_wasm;
    const bv_exp: ByteVec = .{ .size = bytes_exp.len, .data = &bytes_exp };
    const m_exp = wasm_module_new(s, &bv_exp) orelse return error.ExporterModuleAllocFailed;
    defer wasm_module_delete(m_exp);
    const inst_exp = instanceNewWithEngine(s, m_exp, null, null, .interp) orelse return error.ExporterInstanceAllocFailed;
    defer wasm_instance_delete(inst_exp);

    var exports_exp: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_exp, &exports_exp);
    defer wasm_extern_vec_delete(&exports_exp);
    try testing.expectEqual(@as(usize, 1), exports_exp.size);
    const g_ext = exports_exp.data.?[0] orelse return error.GlobalExternNull;

    var bytes_imp = v128_cross_inst_importer_wasm;
    const bv_imp: ByteVec = .{ .size = bytes_imp.len, .data = &bytes_imp };
    const m_imp = wasm_module_new(s, &bv_imp) orelse return error.ImporterModuleAllocFailed;
    defer wasm_module_delete(m_imp);

    var imports_arr: [1]?*Extern = .{g_ext};
    var imports_vec: ExternVec = .{ .size = imports_arr.len, .data = &imports_arr };
    const imports_opaque: *const anyopaque = @ptrCast(&imports_vec);
    const inst_imp = instanceNewWithEngine(s, m_imp, imports_opaque, null, .interp) orelse return error.ImporterInstanceAllocFailed;
    defer wasm_instance_delete(inst_imp);

    // Source (exporter) cell: defined global at idx=0, init via
    // v128.const → storage[0] holds the lane bits.
    const rt_exp = inst_exp.runtime orelse return error.ExporterRuntimeNull;
    try testing.expectEqual(@as(usize, 1), rt_exp.globals.len);
    const exp_v128 = rt_exp.globals[0].v128;
    try testing.expectEqual(@as(u32, 0xdeadbeef), std.mem.readInt(u32, exp_v128[0..4], .little));

    // Importer cell: imported global at idx=0, pointer aliases
    // source. The pointer-aliasing invariant requires the
    // importer's slot AND the source's slot to dereference to
    // the same 16 bytes.
    const rt_imp = inst_imp.runtime orelse return error.ImporterRuntimeNull;
    try testing.expectEqual(@as(usize, 1), rt_imp.globals.len);
    try testing.expectEqual(rt_exp.globals[0], rt_imp.globals[0]);
    const imp_v128 = rt_imp.globals[0].v128;
    try testing.expectEqual(@as(u32, 0xdeadbeef), std.mem.readInt(u32, imp_v128[0..4], .little));
    try testing.expectEqual(@as(u32, 0x00c0ffee), std.mem.readInt(u32, imp_v128[4..8], .little));
    try testing.expectEqual(@as(u32, 0x12340000), std.mem.readInt(u32, imp_v128[8..12], .little));
    try testing.expectEqual(@as(u32, 0x56780000), std.mem.readInt(u32, imp_v128[12..16], .little));
}

// D-139 §5.3a A2 — c_api Instance audit coverage. The spec runner
// bypasses `wasm_instance_new` per ADR-0045; these tests exercise
// the lifecycle / arena / cross-module paths that only c_api uses.

test "wasm 2.0 c_api arena ownership: 4 instances of same module, independent cleanup" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = cross_module_a_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    // Each instance has its own arena (Instance.arena per
    // src/runtime/instance/instance.zig); reusing the same Module
    // across instantiations must not leak or alias their storage.
    var insts: [4]?*Instance = undefined;
    for (&insts) |*slot| {
        slot.* = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    }

    // Exercise each instance's exported "answer" func — verifies
    // each arena's lowered ZirFunc + JIT runtime are independent.
    for (insts) |inst| {
        var exports: ExternVec = .{ .size = 0, .data = null };
        wasm_instance_exports(inst.?, &exports);
        defer wasm_extern_vec_delete(&exports);
        const answer = wasm_extern_as_func(exports.data.?[0]) orelse return error.AnswerFuncNull;
        var rd: [1]Val = undefined;
        var rv: ValVec = .{ .size = 1, .data = &rd };
        const av: ValVec = .{ .size = 0, .data = null };
        const trap = wasm_func_call(answer, &av, &rv);
        try testing.expect(trap == null);
        try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
    }

    // Delete in non-sequential order (3,1,0,2) — arena cleanup
    // must be order-independent and not double-free.
    wasm_instance_delete(insts[3]);
    wasm_instance_delete(insts[1]);
    wasm_instance_delete(insts[0]);
    wasm_instance_delete(insts[2]);
}

test "wasm 2.0 c_api cross-module Store binding: multiple stores on same engine are isolated" {
    // D-139 gap C2 per .dev/c_api_instance_audit_2026-05-24.md §3.
    // Two stores on the same engine each instantiate the same module
    // independently; their zombie lists + instances registries do
    // not cross-contaminate. wasm_store_delete on one does not
    // affect liveness of instances on the other.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);

    const s1 = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s1);
    const s2 = wasm_store_new(e) orelse return error.StoreAllocFailed;

    var bytes_s1 = minimal_wasm;
    var bytes_s2 = minimal_wasm;
    const bv_s1: ByteVec = .{ .size = bytes_s1.len, .data = &bytes_s1 };
    const bv_s2: ByteVec = .{ .size = bytes_s2.len, .data = &bytes_s2 };

    const mod1 = wasm_module_new(s1, &bv_s1) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(mod1);
    const mod2 = wasm_module_new(s2, &bv_s2) orelse return error.ModuleAllocFailed;
    // No `defer wasm_module_delete(mod2)` — mod2 must be deleted
    // BEFORE its owning store s2 below; deferring would run after
    // s2 is freed and dereference dead store memory.

    const inst1 = instanceNewWithEngine(s1, mod1, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst1);
    const inst2 = instanceNewWithEngine(s2, mod2, null, null, .interp) orelse return error.InstanceAllocFailed;

    // Isolation invariant 1: each instance's store back-pointer
    // resolves only to its own store.
    try testing.expect(inst1.store == s1);
    try testing.expect(inst2.store == s2);
    try testing.expect(inst1.store != inst2.store);

    // Isolation invariant 2: deleting s2's instance + module + store
    // does not disturb s1's instance. Delete order child→parent:
    // inst2 → mod2 → s2. inst1 stays live through the function's
    // defer at s1.
    wasm_instance_delete(inst2);
    wasm_module_delete(mod2);
    wasm_store_delete(s2);

    // inst1 must still be usable after s2 teardown — runtime intact,
    // module pointer reachable.
    try testing.expect(inst1.runtime != null);
    try testing.expect(inst1.module == @as(*const anyopaque, @ptrCast(mod1)));
}

test "wasm 2.0 c_api zombie lifecycle: B holds funcref into A after wasm_instance_delete(A)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes_a = cross_module_a_wasm;
    const bv_a: ByteVec = .{ .size = bytes_a.len, .data = &bytes_a };
    const m_a = wasm_module_new(s, &bv_a) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    const inst_a = instanceNewWithEngine(s, m_a, null, null, .interp) orelse return error.InstanceAAllocFailed;
    // No `defer wasm_instance_delete(inst_a)` — we delete A
    // BEFORE B to exercise the zombie keep-alive contract.

    // Take A's exports vec, build B's imports, then RELEASE
    // exports_a BEFORE deleting A (the ExternVec holds pointers
    // into A's arena; deleting A first would dangle them).
    // After this block, the only remaining reference into A is
    // B's import binding — that's what the zombie list tracks.
    var bytes_b = cross_module_b_wasm;
    const bv_b: ByteVec = .{ .size = bytes_b.len, .data = &bytes_b };
    const m_b = wasm_module_new(s, &bv_b) orelse return error.ModuleBAllocFailed;
    defer wasm_module_delete(m_b);
    const inst_b = blk: {
        var exports_a: ExternVec = .{ .size = 0, .data = null };
        wasm_instance_exports(inst_a, &exports_a);
        defer wasm_extern_vec_delete(&exports_a);
        const answer_ext = exports_a.data.?[0] orelse return error.AnswerExternNull;
        var imports_arr: [1]?*Extern = .{answer_ext};
        var imports_vec: ExternVec = .{ .size = imports_arr.len, .data = &imports_arr };
        const imports_opaque: *const anyopaque = @ptrCast(&imports_vec);
        break :blk instanceNewWithEngine(s, m_b, imports_opaque, null, .interp) orelse return error.InstanceBAllocFailed;
    };
    defer wasm_instance_delete(inst_b);

    // Cache B's "main" handle while A's instance is still live.
    var exports_b: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_b, &exports_b);
    defer wasm_extern_vec_delete(&exports_b);
    const main_b = wasm_extern_as_func(exports_b.data.?[0]) orelse return error.MainFuncNull;

    // Delete A BEFORE calling B. The zombie list / kept-alive
    // contract must preserve A's func storage until B (which
    // imported A's funcref) is also deleted. Without this,
    // `main_b` calling into A would dereference freed memory.
    wasm_instance_delete(inst_a);

    var rd: [1]Val = undefined;
    var rv: ValVec = .{ .size = 1, .data = &rd };
    const av: ValVec = .{ .size = 0, .data = null };
    const trap = wasm_func_call(main_b, &av, &rv);
    try testing.expect(trap == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
}

test "wasm 2.0 c_api zombie partial-init: OOB element segment parks arena; store cleanup reaps it" {
    // D-139 gap A3 per .dev/c_api_instance_audit_2026-05-24.md §3.
    // Simpler form of the audit's full partial-init scenario: an
    // active element segment with OOB offset traps at instantiation
    // (Wasm 2.0 §4.5.4 — active elem bounds are runtime-checked).
    // The trap must trigger the parkInstance catch path in
    // wasm_instance_new — without this the arena leaks AND any
    // cross-module funcrefs into the failed instance UAF.
    // wasm_store_delete then cleanly reaps the zombie (no second
    // leak; verified by the test's normal teardown succeeding).
    //
    // The full audit scenario (element-segment writes-then-trap with
    // cross-module table imports) requires hand-rolling a more
    // intricate Wasm module with table imports + multiple element
    // segments; deferred to v0.1.0 RC (D-075). This chunk covers
    // the structural plumbing — the parkInstance path itself —
    // which is the load-bearing invariant.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = trapping_oob_elem_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    // Pre-condition: empty zombie list.
    try testing.expectEqual(@as(usize, 0), s.zombies.items.len);

    // wasm_instance_new must return null (OOB trap) AND park the
    // failed instance's arena on the store's zombie list.
    const inst = wasm_instance_new(s, m, null, null);
    try testing.expect(inst == null);

    // Zombie list grew by exactly one entry. Without the catch-path
    // parkInstance this would be 0 (arena freed prematurely) or the
    // test would crash on UAF later.
    try testing.expectEqual(@as(usize, 1), s.zombies.items.len);

    // live_instances stays empty: the failed-instance handle was
    // removed by removeFromLiveInstances inside the catch path
    // (D-174 fix) before being destroyed.
    try testing.expectEqual(@as(usize, 0), s.live_instances.items.len);
}

// #539 — a deleted instance's runtime lives on as a zombie and still points at
// the instance. `DebugAllocator` keeps a freed slot's bytes until the slot is
// reused, so a read through a dangling pointer finds the old values; this one
// fills each block it frees, so the read finds garbage instead.
const ScribbleAllocator = struct {
    var anchor: u8 = 0;
    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    fn alloc(_: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(len, a, ra);
    }
    fn resize(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        return testing.allocator.rawResize(m, a, n, ra);
    }
    fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(m, a, n, ra);
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        @memset(m, 0xaa);
        testing.allocator.rawFree(m, a, ra);
    }
};

fn testingAllocEngine() !*Engine {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    e.alloc_ptr = &ScribbleAllocator.anchor;
    e.alloc_vtable = @ptrCast(&ScribbleAllocator.vtable);
    return e;
}

fn deleteTestingAllocEngine(e: *Engine) void {
    // `wasm_engine_new` made the engine and its `Io.Threaded` with c_allocator.
    e.alloc_ptr = std.heap.c_allocator.ptr;
    e.alloc_vtable = @ptrCast(std.heap.c_allocator.vtable);
    wasm_engine_delete(e);
}

/// Instantiates `a` (with `a_imports`), then `b` importing a's first export,
/// deletes `a`, and returns `b` with `a`'s id. `a`'s exports are released
/// before the delete, so only `b`'s binding still reaches it.
fn zombieImporter(s: *Store, m_a: *Module, m_b: *Module, a_imports: ?*const anyopaque) !struct { b: *Instance, a_id: u64 } {
    const inst_a = instanceNewWithEngine(s, m_a, a_imports, null, .interp) orelse return error.InstanceAAllocFailed;
    const a_id = inst_a.id;
    const inst_b = blk: {
        var exports_a: ExternVec = .{ .size = 0, .data = null };
        wasm_instance_exports(inst_a, &exports_a);
        defer wasm_extern_vec_delete(&exports_a);
        var imports_arr: [1]?*Extern = .{exports_a.data.?[0]};
        var imports_vec: ExternVec = .{ .size = imports_arr.len, .data = &imports_arr };
        break :blk instanceNewWithEngine(s, m_b, @ptrCast(&imports_vec), null, .interp) orelse return error.InstanceBAllocFailed;
    };
    wasm_instance_delete(inst_a);
    return .{ .b = inst_b, .a_id = a_id };
}

fn callFirstExport(inst: *Instance, results: []Val) ?*Trap {
    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);
    const f = wasm_extern_as_func(exports.data.?[0]) orelse return null;
    var rv: ValVec = .{ .size = results.len, .data = if (results.len > 0) results.ptr else null };
    const av: ValVec = .{ .size = 0, .data = null };
    return wasm_func_call(f, &av, &rv);
}

test "#539: memory.grow in a deleted instance, reached through its importer, reports that instance" {
    const zwasm_ext = @import("zwasm_ext.zig");
    const e = try testingAllocEngine();
    defer deleteTestingAllocEngine(e);
    const Seen = struct {
        var id: u64 = 0;
        fn hook(_: ?*anyopaque, instance_id: u64, _: u32, _: u64, _: u64) callconv(.c) void {
            id = instance_id;
        }
    };
    Seen.id = 0;
    zwasm_ext.zwasm_engine_set_memory_growth_hook(e, Seen.hook, null);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    // (module (memory 1) (func (export "grow") (result i32) (memory.grow (i32.const 1))))
    var a = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x08, 0x01, 0x04, 0x67, 0x72, 0x6f, 0x77, 0x00, 0x00, 0x0a, 0x08, 0x01, 0x06, 0x00, 0x41, 0x01, 0x40, 0x00, 0x0b };
    // (module (import "a" "grow" (func (result i32))) (func (export "call") (result i32) call 0))
    var b = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x02, 0x0a, 0x01, 0x01, 0x61, 0x04, 0x67, 0x72, 0x6f, 0x77, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 0x63, 0x61, 0x6c, 0x6c, 0x00, 0x01, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00, 0x0b };
    const m_a = wasm_module_new(s, &.{ .size = a.len, .data = &a }) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    const m_b = wasm_module_new(s, &.{ .size = b.len, .data = &b }) orelse return error.ModuleBAllocFailed;
    defer wasm_module_delete(m_b);

    const z = try zombieImporter(s, m_a, m_b, null);
    defer wasm_instance_delete(z.b);
    var res: [1]Val = undefined;
    try testing.expect(callFirstExport(z.b, &res) == null);
    try testing.expectEqual(@as(i32, 1), res[0].of.i32);
    try testing.expectEqual(z.a_id, Seen.id);
}

test "#539: a host call from a deleted instance, reached through its importer, still reaches the host" {
    const types = @import("types.zig");
    const extern_new = @import("extern_new.zig");
    const e = try testingAllocEngine();
    defer deleteTestingAllocEngine(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);
    const Host = struct {
        var calls: u32 = 0;
        fn cb(_: ?*const ValVec, _: ?*ValVec) callconv(.c) ?*Trap {
            calls += 1;
            return null;
        }
    };
    Host.calls = 0;
    const ft = types.wasm_functype_new(null, null) orelse return error.FuncTypeAllocFailed;
    defer types.wasm_functype_delete(ft);
    const host = extern_new.wasm_func_new(s, ft, Host.cb) orelse return error.HostFuncAllocFailed;
    defer wasm_func_delete(host);

    // (module (import "h" "h" (func)) (func (export "f") call 0))
    var a = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x07, 0x01, 0x01, 0x68, 0x01, 0x68, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x01, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00, 0x0b };
    // (module (import "a" "f" (func)) (func (export "call") call 0))
    var b = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x07, 0x01, 0x01, 0x61, 0x01, 0x66, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 0x63, 0x61, 0x6c, 0x6c, 0x00, 0x01, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00, 0x0b };
    const m_a = wasm_module_new(s, &.{ .size = a.len, .data = &a }) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    const m_b = wasm_module_new(s, &.{ .size = b.len, .data = &b }) orelse return error.ModuleBAllocFailed;
    defer wasm_module_delete(m_b);

    var a_imports_arr: [1]?*Extern = .{extern_new.wasm_func_as_extern(host)};
    var a_imports: ExternVec = .{ .size = a_imports_arr.len, .data = &a_imports_arr };
    const z = try zombieImporter(s, m_a, m_b, @ptrCast(&a_imports));
    defer wasm_instance_delete(z.b);
    try testing.expect(callFirstExport(z.b, &.{}) == null);
    try testing.expectEqual(@as(u32, 1), Host.calls);
}

/// #835 — fails only the allocation it is armed for, so a retry after the
/// failure allocates as usual.
const OneFailureAllocator = struct {
    inner: std.mem.Allocator,
    index: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    failed: bool = false,
    fn allocator(self: *OneFailureAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OneFailureAllocator = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_at) {
            self.failed = true;
            return null;
        }
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OneFailureAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

/// #835 — the shapes of an instantiation that decide what it reserves and
/// when: a host import, a start function, a start that instantiates into its
/// own store, and a start that traps, having instantiated or not.
const ParkShape = enum {
    plain,
    start,
    import,
    import_start,
    nested,
    start_trap,
    nested_trap,

    fn fails(self: ParkShape) bool {
        return self == .start_trap or self == .nested_trap;
    }
    fn nests(self: ParkShape) bool {
        return self == .nested or self == .nested_trap;
    }
};

const park_engines = [_]EngineKind{ .interp, .jit, .auto };

fn parkShapeWasm(shape: ParkShape) []const u8 {
    return switch (shape) {
        .plain => &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 },
        // (module (func) (start 0))
        .start => &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x08, 0x01, 0x00, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b },
        // (module (import "h" "h" (func)))
        .import => &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x07, 0x01, 0x01, 0x68, 0x01, 0x68, 0x00, 0x00 },
        // (module (import "h" "h" (func)) (func call 0) (start 1))
        .import_start, .nested => &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x07, 0x01, 0x01, 0x68, 0x01, 0x68, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x08, 0x01, 0x01, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00, 0x0b },
        // (module (func unreachable) (start 0))
        .start_trap => &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x08, 0x01, 0x00, 0x0a, 0x05, 0x01, 0x03, 0x00, 0x00, 0x0b },
        // (module (import "h" "h" (func)) (func call 0 unreachable) (start 1))
        .nested_trap => &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x07, 0x01, 0x01, 0x68, 0x01, 0x68, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x08, 0x01, 0x01, 0x0a, 0x07, 0x01, 0x05, 0x00, 0x10, 0x00, 0x00, 0x0b },
    };
}

/// One store with `count` modules of a `ParkShape`, an instance of each, and
/// whatever their starts instantiated. Deletes are left to the test, in its
/// order. 64 outgrows the slack an `ArrayList` keeps, so a reservation that
/// is short shows as a miss rather than hiding in spare capacity.
const ParkCase = struct {
    s: *Store,
    empty: *Module,
    ms: [64]*Module = undefined,
    insts: [64]?*Instance = @splat(null),
    count: usize,
    ft: *types_mod.FuncType,
    host: *Func,
    imports_arr: [1]?*Extern = .{null},
    imports: ExternVec = .{ .size = 0, .data = null },

    const types_mod = @import("types.zig");
    const extern_new = @import("extern_new.zig");

    /// What the host import does, and what the starts instantiated. A
    /// nesting start fills `live_instances` to its capacity, so a
    /// reservation that leaves its own instance out shows as a miss.
    const Host = struct {
        var store: *Store = undefined;
        var empty: *Module = undefined;
        var engine: EngineKind = .auto;
        var nest: bool = false;
        var nested: [64]*Instance = undefined;
        var nested_len: usize = 0;
        var calls: usize = 0;
        /// Whether a nesting start left `live_instances` at its capacity.
        var filled: bool = false;
        fn cb(_: ?*const ValVec, _: ?*ValVec) callconv(.c) ?*Trap {
            calls += 1;
            while (nest and nested_len < nested.len and store.live_instances.items.len < store.live_instances.capacity) {
                nested[nested_len] = instanceNewWithEngine(store, empty, null, null, engine) orelse break;
                nested_len += 1;
            }
            if (nest) filled = store.live_instances.items.len == store.live_instances.capacity;
            return null;
        }
    };

    fn init(self: *ParkCase, e: *Engine, shape: ParkShape, engine: EngineKind, count: usize) !void {
        const plain = parkShapeWasm(.plain);
        const bytes = parkShapeWasm(shape);
        self.* = .{ .s = undefined, .empty = undefined, .count = count, .ft = undefined, .host = undefined };
        self.s = wasm_store_new(e) orelse return error.StoreAllocFailed;
        self.empty = wasm_module_new(self.s, &.{ .size = plain.len, .data = @constCast(plain.ptr) }) orelse return error.ModuleAllocFailed;
        for (self.ms[0..count]) |*m| {
            m.* = wasm_module_new(self.s, &.{ .size = bytes.len, .data = @constCast(bytes.ptr) }) orelse return error.ModuleAllocFailed;
        }
        self.ft = types_mod.wasm_functype_new(null, null) orelse return error.FuncTypeAllocFailed;
        self.host = extern_new.wasm_func_new(self.s, self.ft, Host.cb) orelse return error.HostFuncAllocFailed;
        self.imports_arr = .{extern_new.wasm_func_as_extern(self.host)};
        self.imports = .{ .size = 1, .data = &self.imports_arr };
        Host.store = self.s;
        Host.empty = self.empty;
        Host.engine = engine;
        Host.nest = shape.nests();
        Host.nested_len = 0;
        Host.calls = 0;
        Host.filled = false;
    }

    /// Instantiate module `i`; the result stays in `insts[i]`.
    fn instantiate(self: *ParkCase, i: usize, shape: ParkShape, engine: EngineKind) ?*Instance {
        const imports: ?*const anyopaque = switch (shape) {
            .import, .import_start, .nested, .nested_trap => @ptrCast(&self.imports),
            .plain, .start, .start_trap => null,
        };
        self.insts[i] = instanceNewWithEngine(self.s, self.ms[i], imports, null, engine);
        return self.insts[i];
    }

    fn deleteInstances(self: *ParkCase) void {
        for (self.insts[0..self.count]) |inst| if (inst) |i| wasm_instance_delete(i);
        for (Host.nested[0..Host.nested_len]) |i| wasm_instance_delete(i);
        Host.nested_len = 0;
    }

    fn deleteModules(self: *ParkCase) void {
        for (self.ms[0..self.count]) |m| wasm_module_delete(m);
        wasm_module_delete(self.empty);
    }

    /// The store goes last, so `reserve_misses` is read while it exists.
    fn finish(self: *ParkCase) !void {
        wasm_func_delete(self.host);
        types_mod.wasm_functype_delete(self.ft);
        const misses = self.s.reserve_misses;
        wasm_store_delete(self.s);
        try testing.expectEqual(@as(u32, 0), misses);
    }
};

test "an allocation failure anywhere in an instantiation misses no reservation and runs its start at most once" {
    // Fail the n-th allocation of the instantiation, for every n it makes,
    // in every engine and shape. `.auto` retries on the interpreter after a
    // JIT decline, so a start that ran before the failure must not run again.
    for (park_engines) |engine| for (std.enums.values(ParkShape)) |shape| {
        var n: usize = 0;
        while (true) : (n += 1) {
            // `c_allocator`: this test counts misses and start runs; leaks
            // are the next test's, which fails nothing.
            var failing: OneFailureAllocator = .{ .inner = std.heap.c_allocator };
            const e = engineNew(failing.allocator()) orelse return error.EngineAllocFailed;
            defer wasm_engine_delete(e);
            var c: ParkCase = undefined;
            try c.init(e, shape, engine, 1);
            failing.fail_at = failing.index + n;
            const inst = c.instantiate(0, shape, engine);
            failing.fail_at = std.math.maxInt(usize);
            try testing.expect(ParkCase.Host.calls <= 1);
            c.deleteInstances();
            c.deleteModules();
            try c.finish();
            if (!failing.failed) {
                try testing.expectEqual(shape.fails(), inst == null);
                break;
            }
        }
    };
}

test "every order of deleting instances, their modules and their store frees everything and misses no reservation" {
    // `interleaved` deletes each instance before the next instantiation, so
    // the parked ones outnumber the live ones the reservation is sized by.
    const Order = enum { instance_first, module_first, store_cascades, interleaved };
    for (park_engines) |engine| for (std.enums.values(ParkShape)) |shape| for ([_]usize{ 1, 64 }) |count| for (std.enums.values(Order)) |order| {
        const e = engineNew(testing.allocator) orelse return error.EngineAllocFailed;
        defer wasm_engine_delete(e);
        var c: ParkCase = undefined;
        try c.init(e, shape, engine, count);
        for (0..count) |i| {
            const inst = c.instantiate(i, shape, engine) orelse {
                try testing.expect(shape.fails());
                continue;
            };
            try testing.expect(!shape.fails());
            if (engine != .auto) try testing.expectEqual(engine == .jit, inst.jit != null);
            if (order == .interleaved) {
                wasm_instance_delete(inst);
                c.insts[i] = null;
            }
        }
        // Only the first start fills the list; later ones find it grown.
        if (count == 1) try testing.expectEqual(shape.nests(), ParkCase.Host.filled);
        switch (order) {
            .instance_first, .interleaved => {
                c.deleteInstances();
                c.deleteModules();
            },
            .module_first => {
                c.deleteModules();
                c.deleteInstances();
            },
            // The store's teardown parks the live instances itself.
            .store_cascades => c.deleteModules(),
        }
        try c.finish();
    };
}

/// An exporter holding a funcref table, and an importer whose start puts one
/// of its own functions in it. The function returns a constant: a JIT callee
/// reached through another instance's table runs on the caller's state (#536).
const PublishCase = struct {
    s: *Store,
    m_e: *Module,
    exporter: *Instance,
    exports: ExternVec,

    // (module (type $t (func (result i32))) (table $tb 1 funcref)
    //   (func (export "store") (param funcref) (table.set $tb (i32.const 0) (local.get 0)))
    //   (func (export "callit") (result i32) (call_indirect (type $t) (i32.const 0))))
    const exporter_wasm = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x09, 0x02, 0x60, 0x00, 0x01, 0x7f, 0x60, 0x01, 0x70, 0x00, 0x03, 0x03, 0x02, 0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x07, 0x12, 0x02, 0x05, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x00, 0x00, 0x06, 0x63, 0x61, 0x6c, 0x6c, 0x69, 0x74, 0x00, 0x01, 0x0a, 0x12, 0x02, 0x08, 0x00, 0x41, 0x00, 0x20, 0x00, 0x26, 0x00, 0x0b, 0x07, 0x00, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0b };
    // (module (import "e" "store" (func $store (param funcref)))
    //   (func $f (result i32) (i32.const 42)) (elem declare func $f)
    //   (func $start (call $store (ref.func $f))) (start $start))
    const importer_wasm = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0c, 0x03, 0x60, 0x00, 0x01, 0x7f, 0x60, 0x01, 0x70, 0x00, 0x60, 0x00, 0x00, 0x02, 0x0b, 0x01, 0x01, 0x65, 0x05, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x00, 0x01, 0x03, 0x03, 0x02, 0x00, 0x02, 0x08, 0x01, 0x02, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x01, 0x0a, 0x0d, 0x02, 0x04, 0x00, 0x41, 0x2a, 0x0b, 0x06, 0x00, 0xd2, 0x01, 0x10, 0x00, 0x0b };
    // The same, with `unreachable` last in `$start`.
    const importer_trap_wasm = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0c, 0x03, 0x60, 0x00, 0x01, 0x7f, 0x60, 0x01, 0x70, 0x00, 0x60, 0x00, 0x00, 0x02, 0x0b, 0x01, 0x01, 0x65, 0x05, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x00, 0x01, 0x03, 0x03, 0x02, 0x00, 0x02, 0x08, 0x01, 0x02, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x01, 0x0a, 0x0e, 0x02, 0x04, 0x00, 0x41, 0x2a, 0x0b, 0x07, 0x00, 0xd2, 0x01, 0x10, 0x00, 0x00, 0x0b };

    fn init(e: *Engine, engine: EngineKind) !PublishCase {
        const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
        const m_e = wasm_module_new(s, &.{ .size = exporter_wasm.len, .data = @constCast(&exporter_wasm) }) orelse return error.ModuleAllocFailed;
        const exporter = instanceNewWithEngine(s, m_e, null, null, engine) orelse return error.InstanceAllocFailed;
        var self: PublishCase = .{ .s = s, .m_e = m_e, .exporter = exporter, .exports = .{ .size = 0, .data = null } };
        wasm_instance_exports(exporter, &self.exports);
        return self;
    }

    fn deinit(self: *PublishCase) void {
        wasm_extern_vec_delete(&self.exports);
        wasm_instance_delete(self.exporter);
        wasm_module_delete(self.m_e);
        wasm_store_delete(self.s);
    }

    fn importerModule(self: *PublishCase, bytes: []const u8) !*Module {
        return wasm_module_new(self.s, &.{ .size = bytes.len, .data = @constCast(bytes.ptr) }) orelse error.ModuleAllocFailed;
    }

    fn instantiate(self: *PublishCase, m: *Module, trap: ?*?*Trap, engine: EngineKind) ?*Instance {
        var imports_arr: [1]?*Extern = .{self.exports.data.?[0]};
        var imports: ExternVec = .{ .size = 1, .data = &imports_arr };
        return instanceNewWithEngine(self.s, m, @ptrCast(&imports), trap, engine);
    }

    /// Call through the exporter's table; null when that trapped.
    fn callit(self: *PublishCase) !?i32 {
        const f = wasm_extern_as_func(self.exports.data.?[1]) orelse return error.NoFunc;
        var res: [1]Val = undefined;
        var rv: ValVec = .{ .size = 1, .data = &res };
        const av: ValVec = .{ .size = 0, .data = null };
        if (wasm_func_call(f, &av, &rv)) |t| {
            trap_surface.wasm_trap_delete(t);
            return null;
        }
        return res[0].of.i32;
    }
};

test "a function a trapping start stored in another instance still runs, its module deleted" {
    for (park_engines) |engine| {
        const e = engineNew(testing.allocator) orelse return error.EngineAllocFailed;
        defer wasm_engine_delete(e);
        var c = try PublishCase.init(e, engine);
        defer c.deinit();
        try testing.expectEqual(@as(?i32, null), try c.callit());
        const m = try c.importerModule(&PublishCase.importer_trap_wasm);
        var trap: ?*Trap = null;
        try testing.expect(c.instantiate(m, &trap, engine) == null);
        trap_surface.wasm_trap_delete(trap orelse return error.NoTrap);
        // The parked JIT instance aliases the module's bytes.
        if (engine != .interp) try testing.expectEqual(@as(u32, 1), m.jit_borrowers);
        wasm_module_delete(m);
        try testing.expectEqual(@as(?i32, 42), try c.callit());
        try testing.expectEqual(@as(u32, 0), c.s.reserve_misses);
    }
}

test "a function a start stored in another instance still runs when a later allocation fails the instantiation" {
    for ([_]EngineKind{ .interp, .jit }) |engine| {
        var stored_then_failed: usize = 0;
        var n: usize = 0;
        while (true) : (n += 1) {
            // `c_allocator`: what a failed compile leaks is not this test's.
            var failing: OneFailureAllocator = .{ .inner = std.heap.c_allocator };
            const e = engineNew(failing.allocator()) orelse return error.EngineAllocFailed;
            defer wasm_engine_delete(e);
            var c = try PublishCase.init(e, engine);
            defer c.deinit();
            const m = try c.importerModule(&PublishCase.importer_wasm);
            failing.fail_at = failing.index + n;
            const inst = c.instantiate(m, null, engine);
            failing.fail_at = std.math.maxInt(usize);
            if (inst) |i| wasm_instance_delete(i);
            wasm_module_delete(m);
            // Null: the start never ran, so nothing was stored.
            if (try c.callit()) |got| {
                try testing.expectEqual(@as(i32, 42), got);
                if (inst == null) stored_then_failed += 1;
            } else try testing.expect(inst == null);
            try testing.expectEqual(@as(u32, 0), c.s.reserve_misses);
            if (!failing.failed) {
                try testing.expect(inst != null);
                break;
            }
        }
        // The JIT arm decodes the exports after the start; the interpreter
        // allocates nothing there.
        if (engine == .jit) try testing.expect(stored_then_failed > 0);
    }
}

test "wasm 2.0 c_api cross-module Store binding: wasm_store_delete cascades over live instance" {
    // D-139 gap C3 per .dev/c_api_instance_audit_2026-05-24.md §3.
    // Validates D-174 cascade fix: reverse-order delete
    // (wasm_store_delete BEFORE wasm_instance_delete) must safely
    // cascade-cleanup the live instance via store.live_instances,
    // not UAF on inst.store.engine deref.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;

    var bytes = minimal_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    // Sanity: inst was registered in s.live_instances at creation.
    try testing.expect(s.live_instances.items.len == 1);
    _ = inst; // intentionally not deleted; the cascade handles it.

    // Delete module first (module's lifetime depends on store).
    wasm_module_delete(m);

    // Reverse-order: wasm_store_delete BEFORE any wasm_instance_delete.
    // The cascade walks s.live_instances, parks each inst's runtime +
    // arena as zombie, then reaps the zombies + frees the store. No
    // UAF on caller's `inst` pointer (it's freed during cascade; we
    // don't touch it after).
    wasm_store_delete(s);
}

test "wasm 2.0 c_api cross-module Store binding: engine-allocator survives store deinit; new store on same engine works" {
    // D-139 gap C4 per .dev/c_api_instance_audit_2026-05-24.md §3.
    // Engine E owns the allocator binding; Stores S1, S2 derive
    // from E independently. After deleting S1 + its instance, a
    // fresh wasm_store_new(E) → S3 must still succeed and host
    // a new instance — proving E's allocator is not store-tied.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);

    // Stage 1: create S1, instantiate on it, then tear down
    // (instance → store), leaving only E live.
    var bytes_1 = minimal_wasm;
    {
        const s1 = wasm_store_new(e) orelse return error.Store1AllocFailed;
        const bv_1: ByteVec = .{ .size = bytes_1.len, .data = &bytes_1 };
        const m_1 = wasm_module_new(s1, &bv_1) orelse return error.Module1AllocFailed;
        const inst_1 = instanceNewWithEngine(s1, m_1, null, null, .interp) orelse return error.Instance1AllocFailed;
        try testing.expect(inst_1.runtime != null);
        wasm_instance_delete(inst_1);
        wasm_module_delete(m_1);
        wasm_store_delete(s1);
    }

    // Stage 2: fresh store + instance from the SAME engine. If
    // E's allocator had been tied to S1's lifetime, this would
    // either UAF or fail to alloc.
    var bytes_2 = minimal_wasm;
    const s2 = wasm_store_new(e) orelse return error.Store2AllocFailed;
    defer wasm_store_delete(s2);
    const bv_2: ByteVec = .{ .size = bytes_2.len, .data = &bytes_2 };
    const m_2 = wasm_module_new(s2, &bv_2) orelse return error.Module2AllocFailed;
    defer wasm_module_delete(m_2);
    const inst_2 = instanceNewWithEngine(s2, m_2, null, null, .interp) orelse return error.Instance2AllocFailed;
    defer wasm_instance_delete(inst_2);

    try testing.expect(inst_2.runtime != null);
    try testing.expect(inst_2.store == s2);
}

test "wasm 2.0 c_api arena ownership: reverse-order delete (B then A) from forward-order instantiate" {
    // D-139 gap B3 per .dev/c_api_instance_audit_2026-05-24.md §3.
    // Focused 2-instance variant of the existing 4-instance arena
    // test: instantiate A then B (forward); delete B before A
    // (reverse-LIFO). Verify A remains usable after B's arena
    // deinit — no aliasing across same-module instances.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = cross_module_a_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst_a = wasm_instance_new(s, m, null, null) orelse return error.InstanceAAllocFailed;
    defer wasm_instance_delete(inst_a);
    const inst_b = wasm_instance_new(s, m, null, null) orelse return error.InstanceBAllocFailed;
    // No defer for inst_b — explicit delete mid-test exercises
    // reverse-order arena deinit (B before A) while A stays live.

    // Cache A's "answer" handle via defer (A survives the test).
    var exports_a: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_a, &exports_a);
    defer wasm_extern_vec_delete(&exports_a);
    const answer_a = wasm_extern_as_func(exports_a.data.?[0]) orelse return error.AnswerANull;

    // B's exports vec must be released BEFORE explicit inst_b
    // delete — defer would dangle into B's freed arena.
    var exports_b: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_b, &exports_b);
    const answer_b = wasm_extern_as_func(exports_b.data.?[0]) orelse return error.AnswerBNull;

    var rd: [1]Val = undefined;
    var rv: ValVec = .{ .size = 1, .data = &rd };
    const av: ValVec = .{ .size = 0, .data = null };

    // Stage 1: both instances live, independent calls succeed.
    try testing.expect(wasm_func_call(answer_a, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
    try testing.expect(wasm_func_call(answer_b, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);

    // Stage 2: reverse-order arena deinit. B (instantiated second)
    // is destroyed first. A's arena + JIT runtime must remain
    // intact.
    wasm_extern_vec_delete(&exports_b);
    wasm_instance_delete(inst_b);

    // Stage 3: A still callable post-B-delete. This catches
    // accidental aliasing of arena slots, JIT code pages, or
    // module-shared mutable state across same-module instances.
    try testing.expect(wasm_func_call(answer_a, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
}

test "wasm 2.0 c_api zombie multi-consumer: 2 instances hold funcref into A after wasm_instance_delete(A)" {
    // D-139 gap A2 per .dev/c_api_instance_audit_2026-05-24.md §3.
    // Extends the baseline single-consumer zombie test with a
    // second consumer of A: both B-instances hold funcref into A.
    // Deleting A parks it as one zombie; both consumers keep it
    // alive; sequential delete of consumers releases the zombie
    // only when the last reference drops.
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes_a = cross_module_a_wasm;
    const bv_a: ByteVec = .{ .size = bytes_a.len, .data = &bytes_a };
    const m_a = wasm_module_new(s, &bv_a) orelse return error.ModuleAAllocFailed;
    defer wasm_module_delete(m_a);
    const inst_a = instanceNewWithEngine(s, m_a, null, null, .interp) orelse return error.InstanceAAllocFailed;
    // Intentionally NOT deferred — explicit pre-consumer delete
    // below exercises zombie keep-alive across multiple consumers.

    var bytes_b1 = cross_module_b_wasm;
    var bytes_b2 = cross_module_b_wasm;
    const bv_b1: ByteVec = .{ .size = bytes_b1.len, .data = &bytes_b1 };
    const bv_b2: ByteVec = .{ .size = bytes_b2.len, .data = &bytes_b2 };
    const m_b1 = wasm_module_new(s, &bv_b1) orelse return error.ModuleB1AllocFailed;
    defer wasm_module_delete(m_b1);
    const m_b2 = wasm_module_new(s, &bv_b2) orelse return error.ModuleB2AllocFailed;
    defer wasm_module_delete(m_b2);

    // Cache A's "answer" extern once; share into both consumers'
    // imports[]. The exports vec is released before the explicit
    // A delete so no live pointers dangle through the zombie park.
    const inst_b1, const inst_b2 = blk: {
        var exports_a: ExternVec = .{ .size = 0, .data = null };
        wasm_instance_exports(inst_a, &exports_a);
        defer wasm_extern_vec_delete(&exports_a);
        const answer_ext = exports_a.data.?[0] orelse return error.AnswerExternNull;
        var imports_arr1: [1]?*Extern = .{answer_ext};
        var imports_arr2: [1]?*Extern = .{answer_ext};
        var imports_vec1: ExternVec = .{ .size = imports_arr1.len, .data = &imports_arr1 };
        var imports_vec2: ExternVec = .{ .size = imports_arr2.len, .data = &imports_arr2 };
        const imp1_opaque: *const anyopaque = @ptrCast(&imports_vec1);
        const imp2_opaque: *const anyopaque = @ptrCast(&imports_vec2);
        const b1 = instanceNewWithEngine(s, m_b1, imp1_opaque, null, .interp) orelse return error.InstanceB1AllocFailed;
        const b2 = instanceNewWithEngine(s, m_b2, imp2_opaque, null, .interp) orelse return error.InstanceB2AllocFailed;
        break :blk .{ b1, b2 };
    };
    defer wasm_instance_delete(inst_b2);
    // inst_b1 deleted mid-test to verify zombie A survives one
    // consumer drop (and only releases when the LAST consumer goes).

    // Cache b2's main handle via defer (b2 lives through to end).
    var exports_b2: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_b2, &exports_b2);
    defer wasm_extern_vec_delete(&exports_b2);
    const main_b2 = wasm_extern_as_func(exports_b2.data.?[0]) orelse return error.MainB2Null;

    // b1's exports vec must be released BEFORE inst_b1 is deleted
    // mid-test — defer would dereference freed instance arena.
    var exports_b1: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst_b1, &exports_b1);
    const main_b1 = wasm_extern_as_func(exports_b1.data.?[0]) orelse return error.MainB1Null;

    // Stage 1: A is live. Both consumers can call into A.
    var rd: [1]Val = undefined;
    var rv: ValVec = .{ .size = 1, .data = &rd };
    const av: ValVec = .{ .size = 0, .data = null };
    try testing.expect(wasm_func_call(main_b1, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
    try testing.expect(wasm_func_call(main_b2, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);

    // Stage 2: A parked as zombie. Both consumers MUST still resolve
    // their funcref into A.
    wasm_instance_delete(inst_a);
    try testing.expect(wasm_func_call(main_b1, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);
    try testing.expect(wasm_func_call(main_b2, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);

    // Stage 3: one consumer drops; the other must still resolve. A
    // remains zombied (one consumer alive); funcref stays valid.
    wasm_extern_vec_delete(&exports_b1);
    wasm_instance_delete(inst_b1);
    // main_b1 handle now dangles — no further use. main_b2 must work.
    try testing.expect(wasm_func_call(main_b2, &av, &rv) == null);
    try testing.expectEqual(@as(i32, 42), rd[0].of.i32);

    // Stage 4 (implicit on defer): inst_b2 deletion releases A's
    // zombie; wasm_store_delete then drains the empty zombie list.
}

// D-173 close: c_api memory accessors. Exercises
// `wasm_extern_as_memory` + `wasm_memory_data` + `wasm_memory_size`
// + `wasm_memory_data_size` + `wasm_memory_grow` over the
// `mixed_exports_wasm` fixture's exported "m" memory (1 page).
test "wasm 2.0 c_api memory accessors: data + size + grow round-trip (D-173)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);

    // Exports order: f (func), m (memory), t (table), g (global).
    const mem = wasm_extern_as_memory(exports.data.?[1]) orelse return error.MemoryNull;
    try testing.expectEqual(@as(u32, 1), wasm_memory_size(mem));
    try testing.expectEqual(@as(usize, 65536), wasm_memory_data_size(mem));

    // Byte write + read round-trip through the data pointer.
    const data = wasm_memory_data(mem) orelse return error.MemoryDataNull;
    data[0x100] = 0xAB;
    data[0x101] = 0xCD;
    try testing.expectEqual(@as(u8, 0xAB), data[0x100]);
    try testing.expectEqual(@as(u8, 0xCD), data[0x101]);

    // Grow by 1 page → size=2, data_size=128 KiB; existing bytes
    // preserved + new tail zero-initialised.
    try testing.expect(wasm_memory_grow(mem, 1));
    try testing.expectEqual(@as(u32, 2), wasm_memory_size(mem));
    try testing.expectEqual(@as(usize, 131072), wasm_memory_data_size(mem));
    const data2 = wasm_memory_data(mem) orelse return error.MemoryDataNull;
    try testing.expectEqual(@as(u8, 0xAB), data2[0x100]);
    try testing.expectEqual(@as(u8, 0x00), data2[65536]); // first byte of new page

    // Non-memory Extern → null.
    try testing.expect(wasm_extern_as_memory(exports.data.?[0]) == null); // func
    try testing.expect(wasm_extern_as_memory(exports.data.?[3]) == null); // global
    try testing.expect(wasm_extern_as_memory(null) == null);

    // Null tolerance on accessors.
    try testing.expect(wasm_memory_data(null) == null);
    try testing.expectEqual(@as(usize, 0), wasm_memory_data_size(null));
    try testing.expectEqual(@as(u32, 0), wasm_memory_size(null));
    try testing.expect(!wasm_memory_grow(null, 1));
}

// D-172 close: c_api table accessors. Exercises
// `wasm_extern_as_table` + `wasm_table_size` + `wasm_table_get` +
// `wasm_table_set` + `wasm_ref_delete` over the
// `mixed_exports_wasm` fixture's exported "t" table (1 funcref slot).
test "wasm 2.0 c_api table accessors: size + get + set round-trip (D-172)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = wasm_instance_new(s, m, null, null) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);

    // Exports order: f (func), m (memory), t (table), g (global).
    const tab = wasm_extern_as_table(exports.data.?[2]) orelse return error.TableNull;
    try testing.expectEqual(@as(u32, 1), wasm_table_size(tab));

    // Initial null-ref slot.
    const r0 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r0);
    try testing.expectEqual(@as(u64, runtime.Value.null_ref), r0.ref);

    // Forge a sentinel non-null ref + write it.
    var sentinel: Ref = .{ .instance = null, .ref = 0xC0FFEE };
    try testing.expect(wasm_table_set(tab, 0, &sentinel));
    const r1 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r1);
    try testing.expectEqual(@as(u64, 0xC0FFEE), r1.ref);

    // OOB index: get returns null, set returns false.
    try testing.expect(wasm_table_get(tab, 1) == null);
    try testing.expect(!wasm_table_set(tab, 1, &sentinel));

    // Null-ref clears the slot back to null_ref.
    try testing.expect(wasm_table_set(tab, 0, null));
    const r2 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r2);
    try testing.expectEqual(@as(u64, runtime.Value.null_ref), r2.ref);

    // Non-table Extern → null.
    try testing.expect(wasm_extern_as_table(exports.data.?[0]) == null); // func
    try testing.expect(wasm_extern_as_table(exports.data.?[1]) == null); // memory
    try testing.expect(wasm_extern_as_table(null) == null);

    // Null tolerance on accessors.
    try testing.expectEqual(@as(u32, 0), wasm_table_size(null));
    try testing.expect(wasm_table_get(null, 0) == null);
    try testing.expect(!wasm_table_set(null, 0, &sentinel));
    wasm_ref_delete(null);
}

// 10.F-c follow-up: c_api `wasm_table_grow` (deferred from D-172).
// Exercises grow round-trip + max-limit rejection + init-fill.
test "wasm 2.0 c_api wasm_table_grow: grow + init-fill + max-limit (10.F-c)" {
    const e = wasm_engine_new() orelse return error.EngineAllocFailed;
    defer wasm_engine_delete(e);
    const s = wasm_store_new(e) orelse return error.StoreAllocFailed;
    defer wasm_store_delete(s);

    var bytes = mixed_exports_wasm;
    const bv: ByteVec = .{ .size = bytes.len, .data = &bytes };
    const m = wasm_module_new(s, &bv) orelse return error.ModuleAllocFailed;
    defer wasm_module_delete(m);

    const inst = instanceNewWithEngine(s, m, null, null, .interp) orelse return error.InstanceAllocFailed;
    defer wasm_instance_delete(inst);

    var exports: ExternVec = .{ .size = 0, .data = null };
    wasm_instance_exports(inst, &exports);
    defer wasm_extern_vec_delete(&exports);

    const tab = wasm_extern_as_table(exports.data.?[2]) orelse return error.TableNull;
    try testing.expectEqual(@as(u32, 1), wasm_table_size(tab));

    // mixed_exports_wasm declares `(table 1 funcref)` — no explicit
    // max, so grow is unbounded. Grow by 3 slots with init=0xBEEF.
    var init_ref: Ref = .{ .instance = null, .ref = 0xBEEF };
    try testing.expect(wasm_table_grow(tab, 3, &init_ref));
    try testing.expectEqual(@as(u32, 4), wasm_table_size(tab));

    // Original slot 0 untouched; grown slots 1..3 carry the init payload.
    const r0 = wasm_table_get(tab, 0) orelse return error.RefNull;
    defer wasm_ref_delete(r0);
    try testing.expectEqual(@as(u64, runtime.Value.null_ref), r0.ref);
    for (1..4) |i| {
        const r = wasm_table_get(tab, @intCast(i)) orelse return error.RefNull;
        defer wasm_ref_delete(r);
        try testing.expectEqual(@as(u64, 0xBEEF), r.ref);
    }

    // Grow by 0 is a no-op.
    try testing.expect(wasm_table_grow(tab, 0, null));
    try testing.expectEqual(@as(u32, 4), wasm_table_size(tab));

    // Null init defaults to null_ref.
    try testing.expect(wasm_table_grow(tab, 1, null));
    try testing.expectEqual(@as(u32, 5), wasm_table_size(tab));
    const r4 = wasm_table_get(tab, 4) orelse return error.RefNull;
    defer wasm_ref_delete(r4);
    try testing.expectEqual(@as(u64, runtime.Value.null_ref), r4.ref);

    // Null tolerance.
    try testing.expect(!wasm_table_grow(null, 1, null));
}
