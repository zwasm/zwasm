# 0160 — JIT GC collection trigger: native-stack scan plus the instance's reference holders

- **Status**: Accepted (2026-06-05; §16.6 memory-safety, ADR-0156 endgame). Revised 2026-12-28.
- **Revision (2026-12-28)**: the original premise, "every live JIT GcRef is on the native stack", was
  false. A global, a table, an element segment that has not been dropped, and the payload of an exception
  caught by reference hold references that are on no stack. The Decision now walks those holders as well, and
  the interpreter's walk gains the same three it lacked (tables, element segments, exception payloads).
  The spill-at-call argument below still covers the values *in flight*.
- **Date**: 2026-06-05
- **Author**: claude (Phase 16 完成形 memory-safety)
- **Tags**: gc, jit, memory-safety, rooting, conservative-scan, holder-roots, ROADMAP §16.6,
  D-258, D-261, ADR-0128, ADR-0146
- **Extends**: ADR-0146 (heap-pressure collection trigger — interp only) to the
  JIT alloc path; ADR-0128 §2 (spill-at-call conservative rooting model).

## Context

§15.1 / ADR-0146 wired the heap-pressure GC collection trigger into the **interp**
alloc helpers only: `struct_ops.allocateStruct` / `array_ops.allocateArray` →
`root_scope.maybeCollect(heap, gti, rt)`. The **JIT** GC-alloc trampolines
(`jit_abi.zig` `jitGcAlloc` / `jitGcAllocArray`) call `object_alloc.*` directly,
bypassing the trigger (D-258) — so a JIT-only allocation loop never collects, and
once free-list reuse landed (ADR-0147) the JIT path leaks relative to interp.

The interp `maybeCollect` calls `coll.bindRuntime(rt)` to walk **precise** roots
(operand stack / locals / globals) **plus** `coll.scan_native_stack = true`. But
`JitRuntime` (the per-instance struct the trampolines receive) carries
`gc_heap` + `gc_type_infos_ptr` but **no `*Runtime`**. The original Decision
concluded that the JIT path has only the conservative native-stack scan. The
revision corrects that: `JitRuntime` also holds the instance's globals, tables and
element segments, and points to its caught exceptions (`eh_reify_ctx`), and the
Decision walks them.

## Decision

**A JIT-triggered collection marks from two sources**: the conservative native-stack
scan, and a walk of the instance's reference holders that the trampoline supplies
(no `bindRuntime`). `root_scope.maybeCollectJit(heap, gti, holders)` runs at the head of
`jitGcAlloc` / `jitGcAllocArray` (before `object_alloc`), gated by
`heap.shouldCollect()`. `holders` is a `RootSource` (`{ ctx, walk }`, a Zone 1 type in
`feature/gc/`). The trampoline passes its own `*JitRuntime` as `ctx` and a `walk` in
`jit_abi.zig` that reports:

- every global slot (`globals_base[0..globals_count]`), imported ones included;
- every table entry (`tables_ptr[i].refs[0..len]`), imported tables included;
- every entry of an element segment whose `elem_dropped_ptr[i]` is 0;
- every payload slot of every exception reified at a `catch_ref` / `catch_all_ref`
  (`EhReifyCtx.exceptions`, through `eh_reify_ctx`). An exnref is a native `*Exception`, so no other walk
  reaches its payload.

Each value goes through the same object-start check as a stack word
(`markIfObjectStart`), so a funcref or an i31 is never marked as an object, and a
stale value equal to an object start only keeps that object alive.

The interpreter's `walkRootsImpl` reports the same holders from `Runtime`: `tables`,
`elems` that are not dropped, and the payloads of the `live_exceptions` an exnref was
made for (`Exception.exnref_made`, set by `catch_ref` / `catch_all_ref`), in addition
to the operand stack, locals and globals it already walked. `live_exceptions` keeps
every throw; the payload of one caught without a reference is on the operand stack.
A payload thrown and not yet caught needs no root on either engine: unwinding runs no
GC allocation, so no collection happens between a throw and its catch.

**What this costs.** Nothing on the allocation path, and no generated code or
`JitRuntime` layout changes, so a `.cwasm` compiled earlier keeps working with the
fix. Each collection walks every holder slot once. The payload of an exception caught
by reference stays live until instance teardown, on both engines: neither
`Runtime.live_exceptions` nor `EhReifyCtx` frees an exception before then. So GC heap
use grows with each catch by reference, even once the program has dropped the exnref,
and a loop that catches by reference (`catch_all_ref` … `throw_ref` cleanup) can end in
an out-of-memory trap sooner than before. Rooting a payload only while its exnref is
reachable would remove that; it is a follow-up, not part of this revision.

The stack half is **correct** because GC-on-JIT execution is **pure-JIT**:

1. **No interp↔JIT call interleaving.** zwasm selects the engine per run (whole
   module interp OR whole module JIT); there is no per-call bridge that puts an
   interp frame (with roots in Runtime value buffers) below a JIT frame. So at a
   JIT collection point there are **no interp Runtime-buffer roots** to miss.
   (ADR-0128 §22: precise GC stack-map rooting is interp-only / deferred to D-211;
   the JIT's *stack* rooting IS the conservative scan.)
2. **Every GcRef in flight in JIT code is on the native stack at the trampoline CALL**
   (ADR-0128 §2 spill-at-call): a caller-saved register holding a live GcRef is
   spilled by the JIT body before the `CALL`; a callee-saved register holding one
   is saved into the `callconv(.c)` trampoline's own frame by its prologue. Either
   way the value sits in scannable stack memory while the collector runs inside
   the trampoline. The object-start-validated scan (`scanNativeStackRoots`) marks
   it.

A value the module has stored (in a global, a table, an element segment or an
exception) is not in flight, and is covered by the holder walk above.

### Verification gate (D-261, correctness-first)

The pure-JIT + spill-at-call guarantee is **load-bearing and was previously
unverified** (D-261). This ADR is accepted ONLY together with an **adversarial
test**: a JIT function that holds a GcRef across a collection-forcing
`struct.new`/`array.new`, in a shape that keeps the ref register-resident across
the trampoline CALL, asserting the object SURVIVES (not swept) — run under
ReleaseSafe on the 3-host gate. If that test ever fails, the spill model is
violated and this decision is void (escalate to D-211 precise rooting).

**Structural proof (2026-06-05, D-276 discharge).** The spill-at-call guarantee
is not merely tested — it is **structurally enforced** by **ADR-0060** (force-spill
call-crossing vregs). The regalloc's force-spill pre-scan
(`src/engine/codegen/shared/regalloc_compute.zig`) collects every callout PC —
explicitly *including* the internal `struct.new`/`array.new` alloc CALL into the
`jitGcAlloc` trampoline (the `inclusive` marking) — and force-spills any vreg live
across it to a stack spill slot (`spans_call` vregs "mint and reuse spill slots
only", never a register). Therefore **no live GcRef is ever register-resident-only
across the collect-triggering call**: at the collection point inside the trampoline
every live GcRef sits in a frame spill slot, which `scanNativeStackRoots` walks.
The D-276 worst case (a GcRef in an unspilled callee-saved register the trampoline
never touches) is thus impossible by construction — this is the "prove the
prologue/spill model makes that impossible" discharge path, stronger than the
register-resident test (which zwasm's regalloc cannot even produce, since
call-crossing vregs are always spilled). D-276 discharged.

### Rejected alternatives

- **Thread `*Runtime` into `JitRuntime`** so the JIT path can do a precise walk.
  Rejected: the JIT does not keep roots in Runtime value buffers (it uses native
  regs/stack), so precise roots would be empty anyway; adding the field is dead
  weight + layout churn on the hot per-instance struct.
  *Revision 2026-12-28:* the rejection stands, but "precise roots would be empty" was
  wrong: the JIT's globals, tables, element segments and caught exceptions are roots.
  `JitRuntime` reaches them through its own pointers (`eh_reify_ctx` for the
  exceptions), not through `Runtime`, so the field would still point at the wrong
  storage.
- **Pass the holders to the collector as slices.** Rejected: the JIT's tables and
  element segments are `TableSlice` / `ElemSlice` (`engine/codegen/shared/`), which
  the collector (Zone 1, `feature/gc/`) cannot name without an upward import.
  Converting them to Zone 1 slices would copy every table on each collection. The
  `RootSource` callback walks them in place and needs no new `JitRuntime` field.
- **Conservative-scan-only (this ADR's original Decision).** Rejected by the
  revision: it misses every holder that is not a stack.
- **Fold `maybeCollect` into `object_alloc`.** Rejected: `object_alloc` is
  deliberately heap-only (shared by interp + JIT); it has no root context. The
  trigger must live at each call site so the caller supplies its own root model
  (interp = precise+conservative; JIT = conservative-only).
  *Revision 2026-12-28:* the JIT's root model is now conservative stack scan +
  `RootSource` holder walk; the interpreter's Runtime walk also covers tables,
  element segments and exception payloads.

## Consequences

- `jitGcAlloc` / `jitGcAllocArray` now collect under heap pressure → no JIT-path
  leak relative to interp; closes D-258.
- The JIT rooting contract is "native stack (conservative) + instance holders
  (`RootSource`)" until D-211 (precise `GcRootMap` stack-map) lands.
- D-261's adversarial test still guards the stack half. Tests with one object kept
  only in each holder (global, table, element segment, exception payload), on interp,
  JIT and a `.cwasm`, guard the holder half. A failure of either voids this decision.
- References a host keeps through the embedding API are rooted by neither half.
  That is tracked separately.
- The payload of an exception caught by reference is kept until instance teardown
  (see "What this costs"); precise exnref reachability is a follow-up.

## References

- ROADMAP §16.6; D-258 / D-261 / D-276 (debt ledger). **ADR-0060** (force-spill
  call-crossing vregs — the structural proof). ADR-0128 §2 + §22 (conservative
  rooting + interp-only precise rooting). ADR-0146 (interp trigger), ADR-0147
  (free-list), ADR-0148 (rooting carve-out). `src/feature/gc/root_scope.zig`
  (maybeCollect), `src/feature/gc/collector_mark_sweep.zig` (walkRootsImpl /
  scanNativeStackRoots), `src/engine/codegen/shared/jit_abi.zig` (trampolines),
  `src/engine/codegen/shared/regalloc_compute.zig` (ADR-0060 force-spill pre-scan).

## Revision history

| Date       | Commit       | Summary                                  |
|------------|--------------|------------------------------------------|
| 2026-06-05 | `ee91686f7`  | Initial Decision (conservative-scan-only JIT root model). |
| 2026-06-05 | `4accb5564`  | D-276 discharged by the ADR-0060 force-spill proof. |
| 2026-12-28 | `<backfill>` | Root model revised: the JIT also walks the instance's holders (`RootSource`); the interpreter's walk gains tables, element segments and exception payloads. |
