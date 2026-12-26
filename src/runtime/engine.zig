//! WASM Spec §4.2.x / wasm-c-api `wasm_engine_t` — top-level
//! configuration handle that owns the allocator vtable injected
//! by the C host.
//!
//! Per ADR-0023 §3 reference table: extracted from
//! `c_api/instance.zig`. The C ABI binding code (`wasm_engine_new`
//! / `_delete`) stays in `api/wasm.zig` (post-ADR-0023 §7 item 11);
//! this file owns only the data shape.
//!
//! Zone 1 (`src/runtime/`).

/// `wasm_engine_t` — top-level configuration handle. Carries the
/// allocator that backs every Store / Module / Instance that
/// derive from it (so the C host can recover its allocator from
/// any future `wasm_store_t` GC roots). `wasm_engine_new` binds
/// `std.heap.c_allocator`; the Zig `Engine.init` binds its caller's.
pub const Engine = extern struct {
    /// Type-erased allocator pointer + vtable. Stored as two erased
    /// pointers because `std.mem.Allocator` is not `extern`;
    /// `engineAllocator` rebuilds it. Not optional, as `Allocator.ptr` is
    /// not: an allocator with no state (`c_allocator`, `page_allocator`)
    /// sets it `undefined`, which a null check on the way back would read.
    alloc_ptr: *anyopaque,
    alloc_vtable: ?*const anyopaque,
    /// Engine-owned `std.Io.Threaded` (ADR-0184). The C-ABI
    /// boundary cannot receive a Zig io token, so the engine
    /// manufactures one; WASI preopens / env inheritance flow
    /// through it. Heap-allocated by `wasm_engine_new`, deinited
    /// at `wasm_engine_delete`. Type-erased for the same
    /// C-stable-layout reason as the allocator pair; the §9.3
    /// binding casts to `*std.Io.Threaded`.
    io_threaded: ?*anyopaque = null,
    /// #216 / ADR-0231 — the embedder's five observability slots, set through
    /// `zwasm_engine_set_*_hook` (C) or `Engine.set*Hook` (Zig). Every raising
    /// site reaches them from here, which is why the counter below lives here
    /// too rather than on the Store.
    hooks: hooks_mod.Hooks = .{},
    /// #216 — source of the `u64` instance ids the hooks report. Monotonic and
    /// never reused, so an id identifies one instantiation for the engine's
    /// whole life, unlike a pointer a later instance can be handed again.
    /// Plain integer: a Store is single-threaded by design, and an Engine is
    /// used from one thread (`include/zwasm.h`, "Threads").
    next_instance_id: u64 = 0,
    /// ADR-0240 — the attached debugger. `dispatch.run` reads it on entry
    /// through its `Runtime`'s instance and Store (`debug.attachedTo`), so
    /// every `Runtime` of the Engine sees an attach at its next entry. A
    /// pointer because this struct is `extern`.
    /// These three are `void` without `-Ddebugger` (D12).
    debugger: if (debug.enabled) ?*debug.Debugger else void = if (debug.enabled) null else debug.off,
    /// ADR-0240 D7 — source of the debugger session tokens, never reused.
    debug_generation: if (debug.enabled) u64 else void = if (debug.enabled) 0 else debug.off,
    /// ADR-0240 D9 — calls into a guest in progress; the exit that brings it
    /// to 0 completes a pending detach and clears the abort flag.
    debug_depth: if (debug.enabled) u32 else void = if (debug.enabled) 0 else debug.off,
};

const hooks_mod = @import("hooks.zig");
const debug = @import("debug.zig");
