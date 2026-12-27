//! WASM Spec §4.2.x / wasm-c-api `wasm_store_t` — module-
//! instantiation context + zombie-instance container.
//!
//! Per ADR-0023 §3 reference table: extracted from
//! `c_api/instance.zig`. The C ABI binding code stays in
//! `api/wasm.zig` (post-ADR-0023 §7 item 11); this file owns
//! only the data shape and the per-Store zombie list type that
//! Wasm 2.0 partial-init semantics require (ADR-0014 §2.1 /
//! 6.K.2 sub-change 4).
//!
//! WASI host wiring is forward-declared via an opaque pointer so
//! `runtime/` does not need to import `wasi/`. The C ABI binding
//! at `api/wasm.zig` casts back to `*wasi.Host` when handing the
//! pointer to `zwasm_store_set_wasi`.
//!
//! Zone 1 (`src/runtime/`).

const std = @import("std");

const engine_mod = @import("engine.zig");
const runtime_mod = @import("runtime.zig");

const Engine = engine_mod.Engine;
const Runtime = runtime_mod.Runtime;

/// `wasm_store_t` — module-instantiation context. Carries a
/// back-pointer to its owning Engine so subsequent C-API entries
/// can recover the allocator without a global. Hosts the
/// per-Store zombie-instance list (ADR-0014 §2.1 / 6.K.2 sub-
/// change 4) so cross-module funcrefs into a failed-or-
/// destroyed instance still dispatch correctly until store
/// teardown.
///
/// Plain (non-`extern`) struct: C only sees `wasm_store_t` as
/// opaque per upstream wasm.h, so the layout is private.
/// Matches the `Instance` shape choice for the same reason.
/// #446 — a standalone entity's backing, held untyped. The tag is what lets
/// one list free three shapes — Zone 3 casts back and frees per kind.
pub const HostBacking = struct {
    kind: enum(u8) { global, memory, table },
    ptr: *anyopaque,
};

pub const Store = struct {
    engine: ?*Engine,
    /// Optional WASI host (`zwasm_wasi_config_t` from C's
    /// perspective). Stored as `?*anyopaque` so this file in
    /// Zone 1 (`runtime/`) does not need to import Zone 2
    /// (`wasi/`). The C ABI binding casts back to `*wasi.Host`.
    /// Set via `zwasm_store_set_wasi`; ownership transfers to
    /// the Store. Freed by `wasm_store_delete`, or by the next
    /// `zwasm_store_set_wasi` while no instantiation has captured
    /// it (see `wasi_host_captured`). Null when the store has no
    /// WASI hosting configured.
    wasi_host: ?*anyopaque = null,
    /// Set once an instantiation baked `wasi_host`'s address into
    /// something that outlives the call: the interpreter's per-import
    /// `host_call.ctx`, or the JIT runtime's own `wasi_host`. A
    /// captured host can no longer be freed by the next
    /// `zwasm_store_set_wasi` — it retires onto `retired_wasi_hosts`
    /// instead. Deliberately NOT cleared when an instance is deleted:
    /// the interp bindings are parked with the instance's arena on
    /// `zombies` and stay callable until store teardown. Cleared only
    /// when a different host is installed.
    wasi_host_captured: bool = false,
    /// Re-entrancy depth of Store-mediated entry into guest code — a
    /// `wasm_func_call`, or a `wasm_instance_new` whose `(start)` runs.
    /// ADR-0224: every such entry clears the exit status across this Store's
    /// hosts on the way in, and a NESTED one clears again on the way out.
    /// That second clear is what keeps at most one host carrying a status: a
    /// host callback can make a nested call, swallow the trap its guest
    /// raised, and return to an outer guest that then exits on a different
    /// host. Only the outermost entry's status is the embedder's to read.
    wasi_call_depth: u32 = 0,
    /// Hosts displaced by `zwasm_store_set_wasi` while captured.
    /// `wasm_store_delete` frees each one exactly like `wasi_host`.
    /// Erased to `*anyopaque` for the same Zone-1 reason.
    retired_wasi_hosts: std.ArrayList(*anyopaque) = .empty,
    /// Hosts the Zig facade's `Linker.defineWasi` created on this Store
    /// (#490). Linker-owned, list included: it lives in the facade Engine's
    /// allocator, which this Store does not know, and the last `Linker.deinit`
    /// frees it — Linkers die before their Engine, so it is empty here at
    /// `wasm_store_delete`.
    linker_wasi_hosts: std.ArrayList(*anyopaque) = .empty,
    /// Per-Store zombie-instance list (ADR-0014 §2.1 / 6.K.2
    /// sub-change 4). When `instantiateRuntime` traps mid-
    /// element-segment processing, prior writes into a foreign
    /// instance's table cells already hold `*FuncEntity`
    /// pointers into the failing instance's arena. Per Wasm 2.0
    /// partial-init semantics those writes must persist; the
    /// failing instance's runtime + arena therefore park here
    /// instead of being destroyed by the catch path.
    /// `wasm_instance_delete` on a successfully-instantiated
    /// handle also parks (so cross-module funcrefs stay valid
    /// through the importer's lifetime). Walked + freed by
    /// `wasm_store_delete`.
    zombies: std.ArrayList(Zombie) = .empty,
    /// The JIT-backed counterpart of `zombies` (#360). A cross-module
    /// func import against a JIT exporter bakes that exporter's runtime
    /// address and entry point into the importer's bridge thunk (D-225),
    /// so freeing the exporter's `JitInstance` at `wasm_instance_delete`
    /// leaves the importer calling into released code — the same hazard
    /// ADR-0014 §2.1 parks the interpreter runtime for. JIT instances
    /// therefore park here instead and are freed by `wasm_store_delete`,
    /// by when no importer can reach them. Each entry is the C-API
    /// `Instance` (whose `jit` holds the `JitInstance`), parked with it
    /// because `FuncEntity.owner` points at it (ADR-0233 D3); the
    /// store teardown in `api/` casts it back.
    jit_zombies: std.ArrayList(*anyopaque) = .empty,
    /// #360 — byte buffers of modules the embedder deleted while a JIT-backed
    /// instance built from them was alive or parked. `setup.zig`'s passive
    /// data / elem segment descriptors alias the module's bytes (the
    /// `wasm_bytes` outlives `RuntimeOwned` contract), so `wasm_module_delete`
    /// moves the buffer here instead of freeing it — the handle itself is
    /// destroyed as before, so a use-after-delete of the handle still faults
    /// rather than going quiet. Freed by `wasm_store_delete` AFTER the
    /// `jit_zombies` reap, by when no runtime aliases them.
    orphaned_module_bytes: std.ArrayList([]u8) = .empty,
    /// #439 — every `HostFuncPayload` `wasm_func_new[_with_env]` built on this
    /// store, registered at CREATION. A binding made from the handle keeps the
    /// payload's raw address and nothing else — the interp in
    /// `host_calls[i].ctx`, the JIT in `host_payloads[]` — so no handle can
    /// know whether one still holds it. Upstream `wasm.h` declares
    /// `wasm_func_t` through `WASM_DECLARE_REF` — the handle is a reference to
    /// the store's instance — so the store frees it, once, at teardown.
    /// Registering at creation is what makes that once unconditional: a store
    /// torn down while a handle is still live must finalize it too.
    ///
    /// Payloads therefore accumulate until teardown, the trade `jit_zombies`
    /// and `orphaned_module_bytes` already take; a refcount buys an earlier
    /// free for a second lifetime rule. `*anyopaque` because the payload is
    /// an `api/` type (`HostFuncPayload`), which this Zone-1 file cannot name.
    host_func_payloads: std.ArrayList(*anyopaque) = .empty,
    /// #446 — the same rule for the other three standalone entities, whose
    /// backing an import binding aliases just as directly: `wasm_global_new`'s
    /// cell, `wasm_memory_new`'s instance and pages, `wasm_table_new`'s
    /// instance and refs. `host_func_payloads` above says why creation is when
    /// the store takes it and what the deferred free costs; one list with a
    /// kind tag, because the three free differently but live identically.
    host_backings: std.ArrayList(HostBacking) = .empty,
    /// Wasm 1.0 §4.5 cross-module instance registry per ADR-0065
    /// (Phase 9 Cat III §9.9-III scope). Spec testsuite uses
    /// `(register "M" $inst)` to bind a previously-instantiated
    /// module under a host-import alias; subsequent modules can
    /// `(import "M" "f" ...)` to call into the registered
    /// instance's exports. Stored as `*anyopaque` (a `*Instance`
    /// erased) to avoid the `store.zig` ↔ `instance/instance.zig`
    /// circular import — callers in Zone 2/3 cast back to
    /// `*Instance`. Key bytes are caller-owned (typically the
    /// runner harness's session arena for spec_assert); Store does
    /// NOT copy them. Walked + freed (the hashmap itself) by
    /// `wasm_store_delete`.
    instances: std.StringHashMapUnmanaged(*anyopaque) = .empty,
    /// Per-Store live c_api Instance back-registry (D-174 defensive
    /// fix). Distinct from `instances` (host-import alias registry)
    /// and `zombies` (already-deinited instances kept for cross-
    /// module funcref survival). Every successful `wasm_instance_new`
    /// appends its handle; `wasm_instance_delete` swap-removes.
    /// `wasm_store_delete` walks this list to cascade-cleanup any
    /// instance still alive at store-teardown time — without this,
    /// reverse-order delete (`wasm_store_delete(s)` before
    /// `wasm_instance_delete(inst)`) UAFs on the freed Store via
    /// `inst.store.engine` deref. Stored as `*anyopaque` to avoid the
    /// `store.zig` ↔ `api/instance.zig` circular import. See
    /// `.dev/c_api_instance_audit_2026-05-24.md` §3 C3.
    live_instances: std.ArrayList(*anyopaque) = .empty,
    /// #835 — how many appends into `live_instances`, `zombies`,
    /// `jit_zombies` or `orphaned_module_bytes` found no reserved slot and
    /// left their entry out (`api/instance.zig` `appendReserved`). Zero
    /// unless the reservation arithmetic is wrong; tests read it.
    reserve_misses: u32 = 0,

    /// Register an instance under a host-import alias. The `name`
    /// bytes are caller-owned (NOT copied). Errors only on OOM in
    /// the underlying hashmap. Idempotent: re-registering the same
    /// name overwrites the previous binding (matches the wast
    /// `(register "M" $inst)` re-bind semantics).
    pub fn register(
        store: *Store,
        alloc: std.mem.Allocator,
        name: []const u8,
        instance_opaque: *anyopaque,
    ) std.mem.Allocator.Error!void {
        try store.instances.put(alloc, name, instance_opaque);
    }

    /// Look up a registered instance by alias. Returns null when
    /// the alias is unknown.
    pub fn lookup(store: *const Store, name: []const u8) ?*anyopaque {
        return store.instances.get(name);
    }
};

/// One parked instance. Keeps the runtime, arena and instance alive until
/// `wasm_store_delete` walks the list. Per ADR-0014 §2.1 /
/// 6.K.2 sub-change 4.
pub const Zombie = struct {
    runtime: *Runtime,
    arena: *std.heap.ArenaAllocator,
    /// The C-API `Instance`, held untyped as `jit_zombies` holds it.
    /// Kept too because `runtime.instance` and the `Ref`s a host call is
    /// handed point at it (#539).
    instance: *anyopaque,
};

const testing = std.testing;

test "Store.register / lookup round-trip" {
    var store: Store = .{ .engine = null };
    defer store.instances.deinit(testing.allocator);

    var dummy_a: u8 = 0;
    var dummy_b: u8 = 0;
    try store.register(testing.allocator, "M1", &dummy_a);
    try store.register(testing.allocator, "M2", &dummy_b);

    try testing.expectEqual(@as(?*anyopaque, &dummy_a), store.lookup("M1"));
    try testing.expectEqual(@as(?*anyopaque, &dummy_b), store.lookup("M2"));
    try testing.expectEqual(@as(?*anyopaque, null), store.lookup("M3"));
}

test "Store.register rebind overwrites" {
    var store: Store = .{ .engine = null };
    defer store.instances.deinit(testing.allocator);

    var v1: u8 = 0;
    var v2: u8 = 0;
    try store.register(testing.allocator, "alias", &v1);
    try store.register(testing.allocator, "alias", &v2);
    try testing.expectEqual(@as(?*anyopaque, &v2), store.lookup("alias"));
}
