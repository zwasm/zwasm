# 0241 — one type identity across instances: canonical type ids, owned by the Engine

- **Status**: Accepted (2026-12-26)
- **Date**: 2026-12-21
- **Author**: Junji Takakura
- **Tags**: runtime, interp, jit, api, gc

> Three questions of mechanism are not decided here. The section "Mechanism, settled in implementation" names them,
> says what the Decisions leave open in each, and says when an outcome goes back to the maintainer.

## Context

**The spec has one notion.** A type's identity is its *closed* form: every type index replaced by its defined type,
every reference inside its rec group replaced by a position in the group. Two types are equal when their closed forms
are syntactically equal (core spec `valid/conventions.rst`, closed types; `valid/matching.rst`, defined types: "there
is no explicit definition of type equivalence, since it coincides with syntactic equality"). Closed types belong to no
module: an import is matched in the empty context, and `call_indirect` is `table.get; ref.cast; call_ref`, so the
indirect-call check and the cast check are one relation (SpecTec `4.1-execution.values` `Externaddr_ok/sub`,
`4.3-execution.instructions` lines 206-209). The algorithm appendix assumes types canonicalized so that equality is a
constant-time check.

**zwasm has no single place that decides type identity.** Each module's type indices are its own, and the rule is
written several times, each place with its own code:

| # | Place | What it decides |
|---|---|---|
| a | `src/parse/sections.zig:200-285` `canonicalEqual` | iso-recursive equality inside one module, by recursion |
| b | `src/parse/sections.zig:298-400` `canonicalEqualCross`, `superReachesCross` | the same over two modules' type sections, plus the declared-supertype walk |
| c | `src/feature/gc/type_info.zig:267-286` `canonical_ids`; display `:73-75`, `:209-226` | per-instance class ids; an 8-entry supertype display |
| d | `src/instruction/wasm_3_0/ref_test_ops.zig:136-151`, `:222-233` | subtyping by display and class id, for `ref.test` / `ref.cast` / `br_on_cast`, same-instance indirect calls (`src/interp/mvp.zig:486-487`, `:529-530`) and the JIT's call-out (`src/engine/codegen/shared/jit_abi.zig:1470`) |
| e | `src/validate/gc_subtype.zig:91-128` | subtyping at validation |
| f | link time: functions `src/runtime/instance/instantiate.zig:1709-1753`, `src/api/instance.zig:1155-1162`, `src/zwasm/linker.zig:707-725`; host functions `src/api/instance.zig:1308-1316`, `src/zwasm/linker.zig:678`; globals `instantiate.zig:1757`; tables `:1763`; tags `:1794-1805` | an import against its export |
| g | interpreter run time: `call_indirect` `src/interp/mvp.zig:474-492`, `call_ref` `:517-535`, `return_call_ref` `:620-625`, `return_call_indirect` `:679-681`; `sigEq` `:687-693` | the four indirect forms across instances |
| h | JIT tokens: `src/engine/codegen/shared/canonical_type.zig:52-60`, used in `setup.zig`, `compile_init.zig`, `op_call.zig` and `op_tail_call.zig` on both arches, and `aot/produce.zig:384` | table-slot tokens, per module |

Some of these work inside one module's type space and some across two; nothing makes them agree, and none of them is
the rule. ADR-0131 Decision 2 made d decide same-module indirect calls and `sigEq` (g) cross-module ones.

**ADR-0116 chose the owner and did not build it.** Its Decision 7
(`.dev/decisions/0116_gc_roots_rtt_i31_design.md:306-315`) gives cross-instance type identity to "a per-Engine type
interning index", keyed by structural hashing, and its Alternative E (`:357-361`) rejects a per-Store registry so that
Stores of one Engine share canonical types. No registry exists in `src/`. Its Decision 3 chose an 8-deep display with a
walk-up fallback (c has the display), and its Decision 9 a parser cap of subtyping depth 7 (not built). Decision 7's
subject is a GC reference crossing instances; this ADR takes its choice of owner, applies it to defined types and
function references, and fixes the key and its exact compare, the memory bound, what happens across Engines, the paths
with no Engine, and concurrency.

**Other facts the design must meet.**
- The spec requires a concrete reference to point into its own rec group or an earlier one (`sections.zig:198-199`
  states it as a premise). One input skips validation: a `.cwasm` load (`src/engine/codegen/aot/load_compiled.zig:86`),
  whose module `zwasm compile` validated (`src/cli/compile.zig:75`). The load decodes the embedded module's type
  section (`load_compiled.zig:126`). `moduleNewPrecompiled` (`src/api/instance.zig:145-163`) takes only bytes its
  caller has validated; its one caller validates them first (`src/cli/run_prepared.zig:49`).
- No limit on the number of types, on subtyping depth or on module size exists in `src/parse`, `src/validate` or
  `src/cli` (grep). Module bytes are untrusted input (`docs/threat_model.md:31`); fuel, timeout, memory cap and table
  cap are run-time limits (`:106`, `:113-116`).
- **A funcref names its owner.** The value is `@intFromPtr(*FuncEntity)`; the entity's `owner` is the defining C-API
  `Instance` (ADR-0233; `func.zig:14-37`; on the JIT, `src/engine/runner.zig:1162-1174`), and an `Instance` has
  `store` (`src/runtime/instance/instance.zig:45`). A host function's import keeps the importer as owner
  (`func.zig:34-35`).
- **The Engine.** `wasm_engine_t` (`src/runtime/engine.zig:19-57`) is an `extern struct` holding the allocator, an
  `std.Io.Threaded`, the hooks, a never-reused instance-id counter and the debugger (by pointer). The facade's
  `Engine.init` is to pass the caller's allocator to it through an internal constructor, a change decided separately (#835).
  A Store reaches its Engine (`src/api/instance.zig:283-289`); `wasm_store_delete` reads its Engine's allocator
  (`:295-298`), so the Engine must outlive its Stores, which no document says. The facade and the CLI make one Engine
  and one Store together (`src/zwasm/engine.zig:43-58`, `src/cli/run.zig:694-703`).
- **Values cross stores and Engines through the embedder.** The C API refuses an import from another store
  (`crossesStore`, `src/api/instance.zig:797-805`). Function references also enter through `wasm_table_set` /
  `grow` / `new`, `wasm_global_set` / `new`, call arguments and host results; on the facade through `Table.set` /
  `grow`, `Global.set`, call arguments and host results; and through the Linker, which links an instance of another
  Engine (`linker.zig:592-609`) and takes a `TableInstance`, which has no owner (`:429`, `:439`).
- **Paths with no Engine.** The JIT setup takes none (`src/engine/setup.zig:338-363`); `zwasm run` reaches
  `runner.runWasiLenientArgs` with none (`src/cli/run.zig:233`); a `CompiledWasm` compiled outside any Engine is lent
  to each run's fresh Engine (`src/cli/run.zig:751`); the spec runner links JIT instances with no Engine
  (`test/spec/spec_assert_runner_wasm_3_0.zig:930`, `:1194`).
- **Threads.** The unit is the process: no two threads inside zwasm at once (#796; `include/zwasm.h:160-169`;
  `docs/reference/zig_api.md:93-99`). ROADMAP §7 calls the `Engine` a process singleton and plans a thread-safe
  `Engine` for Phase 11 (`.dev/ROADMAP.md:1192-1195`), which closed without it (`:1576`). The exception unwinder's
  process-global registry serializes writers on a lock and lets readers take none, "deliberately narrower than
  'thread-safe'" (`src/engine/codegen/shared/eh_registry.zig:35-39`, `:94`).
- **Process-global state was weighed before.** ADR-0240 rejected a process-wide count as "global state that `zwasm.h`
  names as the obstacle to threads" (Alternatives D).

**Measured on a prototype** (2026-12-21, interpreter, x86_64, ReleaseFast): store-wide ids assigned at instantiation
cost +67 to +73 instructions per cross-instance call, a callee alternating between two types included, and +4.5k
instructions (of about 595k) for a run that creates two instances of 17 types, one sample. The prototype read no
registry, so the cost of reaching one is not in these figures. The cross-instance call matrix (2208 cells) lands with
stage 2a and the cost fixture with stage 1, so a reader can re-run both there.

## Scope

This ADR gives an id to every defined type and makes **function references** carry one; its refusals across Engines
apply to function references and to the Linker's defines. **GC references** (struct, array, and `any` / `eq`
references to heap objects) crossing instances or Engines are a separate design, and stage 2a does not wait for it;
the ids of this ADR are what that design would give an object header.

## Decision

1. **One notion: a `TypeId` is the canonical id of a closed defined type, within one registry.**
   - **Key of a rec group**: per member, in order: kind, finality, its supertype, and its composite type (params and
     results, fields with storage and mutability, or the array element). Each type reference in it is tagged: a
     member of the same group as `(in_group, position)`, any other type as `(registered, TypeId)`. The tag keeps
     position k apart from id k.
   - **Order**: groups are keyed in index order. A reference outside the group points to an earlier group, whose ids
     exist, so building a key needs no recursion and costs O(size of the group). Validation, or on a `.cwasm` load
     Decision 5's check, establishes this before registration, so the key builder never meets a reference to a later
     group.
   - **Lookup**: a hash index keyed by a random seed drawn when the registry is created (per registry, so no
     process-global state and no first-use initialisation). **A hash match counts only after an exact compare of the
     two keys**; a collision costs one linear compare and never merges two groups. On a match the group's members
     take the registered ids; otherwise they take new ones.
   - The differential test checks the ids against a and b over generated type sections (Decision 11).
   - **The key builder is the one statement of the rule.** Every other place reads ids or is a test oracle
     (Decision 10).

2. **The Engine owns the registry.** One registry per `wasm_engine_t`, as ADR-0116 Decision 7 chose and wasmtime
   does. Every Store of an Engine shares it, so a function reference that crosses Stores of one Engine needs no type
   check where it enters.
   - **Life.** Created by the Engine's constructor with the Engine's allocator (on the Zig API the caller's), kept to
     free with, reached through a pointer field (the `Engine` is `extern`, as the debugger field is; the C header keeps
     it opaque), freed at `wasm_engine_delete`. The Engine must outlive its Stores and every instance set up with its
     registry; this is documented, and enforcing it is not decided here.
   - **Across Engines: refusal.** Every Linker define of another Engine's instance, and every entry where a function
     reference of another Engine can enter, refuses it (names: Decision 12):
     - Linker: `defineCrossModuleFunc`, `defineGlobal`, `defineCrossModuleTag`, `defineInstance`
       (`src/zwasm/linker.zig:453`, `:494`, `:564`, `:592`) at define; `Linker.instantiate` (`:616`, `:858`);
       `defineTable` / `defineTableInstance` (`:429`, `:439`) from stage 2b, when a `TableInstance` carries its
       closed element type (Decision 7).
     - Facade values: `Table.set` / `grow`, `Global.set`, call arguments on both engines (`zwasmToRuntime` callers;
       `jitArgBits`, `src/zwasm/instance.zig:544`), raw host results (`rawThunk`, `host_func_marshal.zig:115`).
     - C API values: `wasm_table_set` / `grow` / `new`, `wasm_global_set` / `new`, call arguments (`marshalValIn`,
       `cValToJitBits`), host results. Refusing reads the entity behind the host's payload at the entry. The JIT's
       host paths never dereference a host payload (a host-grown slot gets the null sentinel in its type mirror,
       `src/engine/setup.zig:300-312`, `:326-333`; `src/engine/runner.zig:1423-1439`), and keep that.
     - `Caller.rt` raw writes and `engine.runner` internals: no refusal; outside SemVer
       (`docs/reference/zig_api.md:40-43`) and documented as unsupported across Engines.

     `defineMemory` and `defineMemoryInstance` pass no references. Components use one Engine
     (`src/api/component_graph.zig:607-616`). A guest reaches only what its imports bind, and the embedder binds them,
     so refusing the link entries closes every crossing a guest could continue.
   - **A missed entry fails closed.** Every check on a function reference (Decision 8) first establishes that `sub`
     was issued by the reader's registry and lies within it, and otherwise answers no (an indirect call traps,
     `ref.test` answers 0, a cast traps), before it reads any entry. A function reference that crosses through an
     entry the list misses is then a refused call, never an accepted one and never a read outside the registry. This
     holds on the interpreter from stage 2a and on the JIT from stage 3, where `call_ref` and `return_call_ref` take
     the same check as `call_indirect`. How an id tells registries apart is mechanism M1.
   - **No producer leaves `type_id` unset.** `FuncEntity.type_id` (Decision 6), and whatever else M1 puts on an
     entity, have no default value, so the compiler names every producer. The JIT's producers set them in stage 2a,
     with the interpreter's, because an interpreter check can read a JIT entity's id once a funcref crosses between
     them in one store.
   - **Every path has a registry.** No JIT or runner path, and no `Runtime`, takes a defaulted or optional registry,
     and none creates one of its own by default: a call that supplies none does not compile, including where the
     registry is reached through another object built by struct literal. The spec runner's JIT arm uses
     `cur_engine`'s; JIT instances linked into one set share one; a self-contained runner entry is given one by its
     caller. What a path is given (the Engine, or a registry object) is mechanism M2.
   - **Handle at check sites.** Interpreter: a field on `Runtime` set by `Runtime.init`, reached from the
     `Runtime.instance` the GC checks already read (`src/instruction/wasm_3_0/ref_test_ops.zig:205-210`) through
     `Instance.store` and `Store.engine`: two dependent loads and two null tests. Any field re-packs `Runtime` under
     Zig's automatic layout; ADR-0240 measured +3.01 % on deep recursion from a comparable change
     (`.dev/decisions/0240_interp_debugger.md:147`, `:155-158`). Measured with placebo builds in stages 1 and 2a. JIT:
     a trailing field on `JitRuntime`, the established way it grows (`src/engine/codegen/shared/jit_abi.zig:1595-1606`;
     `head_size` asserted at `:1802`).
   - **Registration takes a lock; readers take none.** Registration serializes on a per-registry `std.atomic.Mutex`,
     as the unwinder's table does (`eh_registry.zig:94`). The critical section calls no hook, callback or guest code;
     its only call-out is the registry's allocator. Nothing is ever removed (Decision 4), so the read side follows
     `eh_registry.zig:21-33` and `:102-118`:
     - An entry table holds, per id, its kind, depth and a pointer to its display. A display is allocated once and
       never moved or written after it is published. The table carries its own count.
     - A new entry is written past the current count, then the count is stored with release ordering. A full table
       is copied to twice its capacity and published with a release store of the table pointer; superseded tables
       are kept until the registry is freed (together under twice the final one).
     - A check that reads an entry loads the table pointer and then its count with acquire ordering, once, uses the
       count only for the "lies within" test, then reads the entry and its display. No code holds a table or display
       address across checks.

     So a reader sees the old table or the new one, both valid while the registry lives. That is the whole guarantee,
     narrower than thread-safe: the engine stays one thread per process (#796), and making an Engine usable from two
     threads is not part of this decision.
   - **Changing the owner later.** The owner appears in no public signature. Moving to a process-wide registry drops
     the handles and turns the refusals into acceptances, a widening, but needs a cap for the whole process.

3. **Types are registered before their ids are read.** Every path registers into the registry Decision 2 gives it,
   before any check reads the registering module's ids, including the import checks that run before setup (the C
   API's JIT arm, `src/api/instance.zig:1420-1426`; `Linker.instantiate`, `src/zwasm/linker.zig:610-615`). JIT
   entities take their ids at setup. Registration time is linear in the type section, as decoding is, which the
   threat model's compile-time line covers; no poll site is needed. When registration happens is mechanism M3.
   Requirements:
   - **(i)** Registration fails only with `OutOfMemory` or the cap's error (Decision 4), and the id format admits
     every index below the cap. Checked by the error sets and an assertion on the id format.
   - **(ii)** A registration failure on the C API's JIT arm under `.auto` fails the instantiation; it does not run the
     module on the interpreter. Today every error on that arm that is not a validity verdict declines to the
     interpreter (`src/api/instance.zig:1441`); if M3 registers at an instantiation, that arm changes for registration
     failures. Checked by injecting a registration failure there.
   - With Decision 9's requirement: **through the registry, the only ways an earlier module affects whether a later
     one can be created, instantiated or compiled are the cap and running out of memory, and both surface as an
     explicit error.** Outside the registry, a failure on the C API's JIT arm other than a registration failure
     (running out of memory included) still declines to the interpreter under `.auto`, as today
     (`docs/reference/c_api.md:144-153`).

4. **Subtyping is a display of ids, at most 64 long; the registry is capped and never shrinks.**
   - Each id keeps its ancestors, root first, itself last. `sub <: sup` iff `sub == sup`, or
     `depth(sup) < len(display(sub))` and `display(sub)[depth(sup)] == sup`, after Decision 2's test that `sub`
     belongs to the reader's registry and lies within it. Exact for single inheritance, which validation enforces
     (`src/validate/validator_helpers.zig:163-174`). Constant time. Validation refuses a subtyping depth above 63
     (Decision 5), so a display holds at most 64 ids.
   - **Memory bound: a fixed cap on the number of registered types per Engine; nothing is removed** (wazero's shape,
     `internal/wasm/store.go:166-167`, `:699-702`). No slot is rewritten. Past the cap, registering a new group fails
     until the Engine is recycled; a group already registered still succeeds, since a hash hit issues no id. Whoever
     fills the cap blocks new types for every user of that Engine.
   - **The cap's number** meets two conditions: at least 1,000,000, so one module with as many types as wasmparser and
     the JS API accept fits; and a full registry of about 512 MB, the size wazero accepts for the ids alone of its
     2^27 types (`RATIONALE.md`, "Number of function types in a store"). It is settled in stage 1 by measurement; the
     measured size of a full registry, with the per-type size it assumed, is recorded in the Revision history. No API
     sets it.
   - No id, tag included, equals `maxInt(u32)`, which the JIT's table mirror uses as its null-element sentinel
     (`src/engine/codegen/shared/jit_abi.zig:1469`). Growth comes only from module bytes at registration, never from
     guest execution itself.

5. **Validation refuses what the key builder cannot take, and a depth above 63** (stage 0): a concrete reference to a
   type outside its own rec group that is not earlier, as the spec requires; a subtyping depth above 63, as wasmparser
   (`MAX_WASM_SUBTYPING_DEPTH`) and the JS API's implementation-defined limits do (the core spec leaves it to the
   implementation, `appendix/implementation.rst`).
   - **The `.cwasm` load**, the one input that skips validation (Context), checks the type section it already decodes,
     before registration, and refuses the module unless:
     - every type declares at most one supertype, and that supertype comes earlier in the type section;
     - every type reference in a type's definition, and its supertype, is to a type in its own rec group or an earlier
       one (which also keeps every index in range);
     - every supertype chain is at most 63 deep.

     These are what the key builder (Decision 1) and the display (Decision 4) assume, so with them building a key and
     a display cannot fail, and registration fails only with `OutOfMemory` or the cap's error (Decision 3 (i)). A type
     section that does not decode already fails the load. Finality and structural conformance are not checked there:
     neither the key nor the display depends on them, and a `.cwasm` is trusted as native code
     (`docs/threat_model.md:33`). A refusal is the load's, not a registration failure. The load path is the CLI's and
     the runner's, outside SemVer, and reports it, and a registration failure, through its own error set.
   - **`moduleNewPrecompiled`** keeps taking only validated bytes, as its contract says (`src/api/instance.zig:145-149`).
     Outside the library it is reached only through the `api` namespace, which SemVer does not cover
     (`docs/reference/zig_api.md:32-37`).

6. **A function value carries its own type.** `FuncEntity` gains `type_id`: the `TypeId` of the function's type as its
   definer declared it. It is a new field, not a new meaning for `raw_typeidx`
   (`.claude/rules/single_slot_dual_meaning.md`).
   - **Interpreter producers** (stage 2a): defined functions; a `.cross_module` import copies the source entity's id
     (so the Linker's re-export fold and any chain of re-exports keep the definer's type); the C API's function
     handles; component core instances.
   - **JIT producers** (stage 2a; the JIT's own checks read them from stage 3): defined functions; an import takes
     the id of the source export's type from the binding (`src/engine/setup.zig:730-738`).
   - **Host functions, WASI preview1 included, carry the type their importer declared**, as the `.wasi` arm gives
     today (`src/runtime/instance/instantiate.zig:1330-1341`). That id is registered with the importer's module, so a
     host function registers nothing of its own. The JS API does the same: an imported value that is not an Exported
     Function becomes a host function of the import's declared type ("read the imports", Editor's Draft of 11
     December 2026, read on 2026-12-21). One host function then has as many types as importers.
   - **The host-import match stays as it is**: the C API compares the host's signature with the declared type in the
     importer's type space (`src/api/instance.zig:1308-1316`), and the Linker compares parameters and results
     (`src/zwasm/linker.zig:678`). Both read one type space, the importer's, so ids would decide nothing more; no
     stage changes them.

7. **Comparisons across index spaces go through closed value types.** A `ClosedValType` holds a `TypeId` where a
   `zir.ValType` holds a module-local index; `zir.ValType.eql` stays, documented as valid within one type space only.
   Subtyping on closed value types is the abstract heap-type lattice plus, for a concrete type, its kind (each id
   records func, struct or array) and Decision 4; the bottom types (`none`, `nofunc`, `noextern`) are below every
   concrete type of their hierarchy. A `TableInstance` carries its element type as a closed value type, so a table
   passed to `defineTable` / `defineTableInstance` can be matched with no source instance, and refused when it is of
   another Engine; the field has a default, an addition to a type the facade takes. Import matching of the
   **reference-type component** of an export from a module, per the spec: function, `id(export) <: id(declared)`;
   table, the closed element types are equal; global, `const` by closed value type subtype and `var` by equality;
   tag, `id(export) == id(declared)`. Limits, address types, page sizes and sharing are matched by their own rules.

8. **One run-time check.** `typeIdSubtype(sub, sup)` (Decision 4) decides `call_indirect`, `call_ref`,
   `return_call_indirect`, `return_call_ref`, `ref.test`, `ref.cast`, `br_on_cast` and `br_on_cast_fail` on a funcref,
   on both engines. The expected type is the caller's `type_ids[typeidx]`; the callee's is `FuncEntity.type_id`. For
   GC objects the ids come from the instance's `type_ids`.

9. **The JIT compares ids.** Table slots hold `TypeId`s; a call site compares the slot's id with the expected id and
   falls to Decision 4 for a subtype. `call_ref` and `return_call_ref` take the same check (Decision 2). AOT code loads
   the expected id from the instance's id table, as wasmtime's compiled code does, since a `.cwasm` outlives the
   process that made it; the `.cwasm` format version is bumped (precedent: v0.5 → v0.6,
   `src/engine/codegen/aot/format.zig:36-40`) and the per-function token it stores (`canon_typeidx`, `:60`, `:202`)
   goes. In-process JIT code loads ids too; whether it may bake them as immediates instead is settled in stage 3.
   **Requirement: whether a module compiles on the JIT never depends on what other modules registered earlier in its
   Engine.** Today arm64 compares the token as an imm12 and declines a module whose token is 4096 or more
   (`src/engine/codegen/arm64/op_call.zig:394-398`, `op_tail_call.zig:318-319`), harmless for a module-local token
   and not for an Engine-wide id. Loaded ids have no such limit; baked ids on arm64 would need an encoding that covers
   every id (a move into a scratch register).

10. **What happens to each place.**

    | # | Disposition |
    |---|---|
    | a | Validation keeps it until stage 4, which runs the key builder on a module-local table instead; then it is test code |
    | b | Leaves link time in stage 2a; stays as the differential test's oracle, moved to test code in stage 4 |
    | c | Removed: ids and displays come from the registry (interpreter in 2a, JIT in 3) |
    | d | Replaced by `typeIdSubtype` (2a; the JIT call-out in 3) |
    | e | Stays single-module (validation precedes registration); on the key builder in stage 4 |
    | f | Tags on ids in stage 1; functions on ids in 2a; tables and globals on closed types in 2b, which also removes the Linker's structural step and the fallbacks for an exporter with no retained types; host functions unchanged (Decision 6) |
    | g | `typeIdSubtype` for all four forms (2a); `sigEq` leaves the indirect-call path |
    | h | Ids (stage 3); `canonical_type.zig`, `FuncEntity.raw_typeidx` and the `.cwasm` per-function `canon_typeidx` are removed once nothing reads them |

11. **Stages, their order, and how they ship.** Each lands green on its own, as its own PR.
    - **Before 1w**: the change of `Engine.init` to pass the caller's allocator (#835).
    - **0**: Decision 5. May ship alone, in the next release it is ready for.
    - **1w**: a registry on every JIT and runner path (settles M2).
    - **1**: the registry on the Engine, key builder, display, lock and stable storage, the cap (its number measured);
      registration (settles M3), the id format (settles M1); tag imports on ids; the link-entry refusals across
      Engines (every Linker define but the table ones, and `Linker.instantiate`); the differential test (ids equal ⇔ b
      equal, `typeIdSubtype` ⇔ b's equality or supertype walk, over generated type sections).
    - **2a**: Decision 6 on both engines' producers; Decision 8 on the interpreter, with the `Runtime` handle and the
      registry test; the value-entry refusals; function imports on ids; the Linker's re-export fold; the cross-instance
      matrix, plus cells with two Engines.
    - **1w, 1 and 2a ship in one release, a minor** (Decision 12 adds members).
    - **2b**, in the following minor release: Decision 7 for tables and globals, with the closed element type on
      `TableInstance` and the table-define refusal. After 2a, never before.
    - **3**: Decision 9, the `JitRuntime` handle and the registry test on the JIT, including the check on `call_ref`
      and `return_call_ref`; whether in-process JIT code bakes ids. Its release is decided after stage 2a lands.
    - **4**: validation on the key builder; a and b leave production code.

12. **Error and trap names.** An existing name is reused where one fits; where none fits, a member is added, in a
    minor release. A different name in implementation goes back to the maintainer.

    | Stage | Site | Facade (Zig) | C API | |
    |---|---|---|---|---|
    | 0 | Decision 5's refusals | `Engine.CompileError.ValidateFailed` | `wasm_module_new` returns null | reused |
    | 1 | Tag import matched by id (Decision 7) | the error a tag import mismatch returns today | as today | reused |
    | 1 | `defineCrossModuleFunc`, `defineGlobal`, `defineCrossModuleTag`, `defineInstance` of another Engine's instance | `SignatureMismatch` (their sets already return it, `src/zwasm/linker.zig:460`, `:501`, `:571`, `:593`) | — | reused |
    | 1 | `Linker.instantiate` of another Engine's module | `LinkError.SignatureMismatch` | — | reused |
    | 1 | Registration out of memory | `OutOfMemory` (`CompileError`, `LinkError`); `InstantiateFailed` (`Module.InstantiateError` has no `OutOfMemory`) | null, no trap, as today | reused |
    | 1 | Registration past the cap | `error.TypeLimitExceeded`, in `CompileError` if M3 registers at creation, else in `InstantiateError` and `LinkError` (beside `MemoryLimitExceeded`, `TableLimitExceeded`) | at `wasm_module_new`: null, with no reason, as for any failure there; at `wasm_instance_new`: null with a new kind `ZWASM_TRAP_TYPE_LIMIT` | **new** |
    | 2a | `Table.set` with another Engine's funcref | `Table.Error.EngineMismatch` | `wasm_table_set` returns `false` | **new** / reused |
    | 2a | `Table.grow` with such an initial value | `Table.Error.GrowFailed` | `wasm_table_grow` returns `false` | reused |
    | 2a | `Global.set` | `Global.Error.EngineMismatch` | `wasm_global_set` returns `void`: the global is left unchanged, silently | **new** / reused |
    | 2a | `wasm_table_new`, `wasm_global_new` with such a value | — | null | reused |
    | 2a | A call argument | trap `HostTrap` ("the embedder binding could not complete the call", `src/runtime/trap.zig:63-68`) | trap, kind `ZWASM_TRAP_BINDING_ERROR` | reused |
    | 2a | A host function's result | trap `HostTrap` | trap, kind `ZWASM_TRAP_BINDING_ERROR` | reused |
    | 2a, 3 | A funcref of another registry that reached a check | `IndirectCallTypeMismatch`, `CastFailure` (`trap.zig:22`, `:40`); `ref.test` answers 0 | `ZWASM_TRAP_INDIRECT_CALL_MISMATCH`, `ZWASM_TRAP_CAST_FAILURE` | reused |
    | 2b | `defineTable`, `defineTableInstance` of another Engine's table | `SignatureMismatch` (a member their inferred sets gain) | — | reused name |
    | 2b | Table and global imports matched on closed types | the error a table or global import mismatch returns today | as today | reused |
    | 3 | `.cwasm` of an earlier format | today's format-version refusal | as today | reused |

    `ZWASM_TRAP_TYPE_LIMIT` goes beyond a name: today an instantiation failure of this kind returns null with no trap
    (`include/zwasm.h:200-201`), so it adds a reason where none is given (#353 asks for reasons in general). The C API
    kinds are append-only (`include/zwasm.h:183-184`). `docs/reference/zig_api.md` gains the rule that a covered error
    set may gain members in a minor release and that callers keep an `else` branch (precedent: `HostTrap`, added to
    `runtime.Trap` in v2.6.0).

## Mechanism, settled in implementation

Three questions of mechanism are open when this ADR is accepted. Each is settled in stage 1w or 1 by the compiler,
tests and measurements; M1's cost on the JIT, and baking, wait for stage 3, which can reopen M1. Every outcome meets
every Decision. **No thresholds are set**: the PR that settles a question reports its numbers in the Revision
history.

| | Question | What the Decisions leave open | Settled by | Stage |
|---|---|---|---|---|
| M1 | How a check tells registries apart: a registry tag in the id, or a registry compare in each check | Both. Nothing is removed, so 32-bit ids suffice; a tag in a 32-bit id must leave index bits for the cap (Decision 3 (i)), so at most 12 tag bits for a cap of 2^20, fewer for a larger one, and no tagged id may equal the JIT's null sentinel | the fail-closed test; a size assertion on `FuncEntity`; the cost of the registry test on the interpreter's cost fixture | id format in 1; the test in 2a; the JIT's cost in 3 |
| M2 | What a path is given: the Engine, or a registry object separable from it | Both. The registry is on the Engine's allocator under either answer, so tests' leak checks see it either way | the build (every call site that supplies none fails, Engines built by struct literal included); the zone check; the unit tests' wall time | 1w |
| M3 | When types are registered: at module creation, at each instantiation, or at the first, kept on the module | All three. They differ in cost, in where a failure surfaces (Decision 12), and in whether Decision 3 (ii) needs its change (only at an instantiation). If registration is at module creation on the JIT path, `compileWasm`, `compileWasmForAot` and `deserializeToCompiledWasm` register and take a registry in stage 1 | a test that the import checks before setup read assigned ids; a registration count over two instantiations of one module; allocation-failure tests over module creation, instantiation and `Linker.instantiate`; instantiation cost on the cost fixture | 1 |

- **Baking** (stage 3): whether in-process JIT code bakes ids. It needs ids before compilation, code compiled for one
  Engine, and on arm64 an encoding for every id (Decision 9). No id is reused, so a baked id never goes stale.
- **How an outcome is recorded.** A Revision history line, in the PR that settles it, naming the outcome and the test
  or measurement that decided it. If stage 3 reopens M1, the entity fields, their producers and 2a's interpreter
  checks are redone. The maintainer decides first when an outcome would:
  - use an error or trap name other than Decision 12's, or move where an error surfaces;
  - change the `.cwasm` format beyond Decision 9's bump;
  - add process-global state (ADR-0240 Alternatives D);
  - slow the default build by any measured amount;
  - add a limit or a failure users can see other than the cap and running out of memory (Decision 3 (i));
  - change which engine runs a module under `.auto` (Decision 3 (ii));
  - add to a public API: a facade or C API function, parameter or option;
  - or fail a requirement of any Decision.

## Alternatives considered

Designs:
- **A — compare the two type sections at run time, with a cache.** Rejected: a recursive compare per miss inside one
  instruction (+492 instructions per call when the callee alternates), and the rule keeps two statements.
- **B — across instances, accept only flat function types.** Rejected: it refuses valid calls (546 cells of the
  matrix).
- **C — the importer's entity carries the type the importer declared.** Rejected: it decides import carriers only.
- **D — per-instance structural fingerprints, no registry.** Rejected: either an unconfirmed hash decides a type
  check, or A's recursion returns for collisions.
- **E — ids from a never-reused 32-bit counter, with removal.** Rejected: about 12k create-and-delete cycles of a
  module of empty function types use up the ids.
- **F — one registry for the process.** Rejected: process-global state ADR-0240 (Alternatives D) declined; a type
  check always has its `Runtime`, unlike the unwinder, which starts from a bare PC; the memory has no owner to
  recycle; tests in one process see ids that depend on every earlier test.
- **G, H — a registry per Store**, with a Store compare in every check (G) or a refusal where a value enters (H).
  Rejected: ADR-0116 Alternative E (Stores of one Engine share types); G adds a compare to every check; H's entry list
  cannot be closed.
- **I — a registry shared on purpose between Engines.** An API addition on both surfaces; no use found. Comes back if a
  user needs two Engines linked.
- **J — the Engine on API paths, one process registry on internal paths.** Rejected: process-global state, as F.

Options not chosen by the maintainer (2026-12-21):
- **No depth limit, with a walk beyond the display.** The walk is bounded only by the type count, so it needs a
  type-count limit or a known limitation in the threat model; wasmparser and the JS API refuse depth above 63. Comes
  back if a real module deeper than 63 appears.
- **A host function as a final singleton group of its signature**, or **the embedder stating finality and
  supertype.** The first refuses host imports that link today, and its reach is unknown: a scan of 6,504 core modules
  found no GC-language module that imports a host function. The second is wasmtime's shape (`FuncType::new` final,
  `with_finality_and_supertype`) and needs a handle for a registered type on both surfaces. It is considered when a
  user asks for it, with Decision 6 staying the default.
- **Removal with ids reused** (wasmtime's shape, `type_registry.rs:1040-1046`), **removal with a generation in the
  id**, and **removal plus a cap on live types.** Each needs a complete holder list, including the registry's own
  edges between groups; a missed holder accepts a mismatch (reuse) or needs ids wider than 32 bits (generation).
  wasmtime's removal path had a race that unregistered a type twice (GHSA-7qmx-3fpx-r45m, CVE-2024-47813: concurrent
  creation and dropping of types on several threads of one Engine). Comes back when a user with a long-lived shared
  Engine appears.
- **A cap set per Engine.** An API addition on both surfaces. Comes back with a user who needs another number.
- **Other release orders.** Stages 0 and 1 in one release and 2a in the next ships the registry and its failure mode
  before any check uses it, and changes the same cross-Engine uses twice; an interim shape before 2a is a second
  behaviour change for the same calls.
- **New error-set members only in a major release.** A covered set already gained one in a minor (`HostTrap`).
- **`EngineMismatch` for the Linker refusals**, a new member of `LinkError` and the defines' inferred sets. For it: a
  caller can tell an Engine refusal from a type mismatch, and from a source with no runtime, which `SignatureMismatch`
  also reports; `docs/reference/zig_api.md:171-172` presents `SignatureMismatch` as a type mismatch. Against it: these
  defines already return `SignatureMismatch` for refusals about the source, not its signature (`linker.zig:460`,
  `:501`, `:571`, `:593`); reusing it adds no member to `LinkError`. Reuse was chosen.
- **`Instance.InvokeError.EngineMismatch` for a call argument.** `HostTrap` already covers "the embedder binding could
  not complete the call", and the facade already maps the kind `binding_error` to it (`src/zwasm/instance.zig:652`).

## Consequences

- **Positive.**
  - One statement of the rule, one run-time relation, the spec's.
  - Every indirect call and cast on a funcref is a constant-time check. The handle and the registry test are measured
    in 2a (interpreter) and 3 (JIT).
  - Link-time equality is linear in the type sections, at any nesting depth.
  - Ids and memory are per Engine: an Engine starts empty and frees all of it at delete.
- **User-visible behaviour changes**, each a CHANGELOG item in its stage:

  | Stage | Change | Why |
  |---|---|---|
  | 0 | Validation applies Decision 5's rule on type references | spec |
  | 0 | Modules with subtyping depth above 63 are refused | limit |
  | 1 | Tag imports are matched by type identity (Decision 7) | spec |
  | 1 | A Linker define of another Engine's instance, and `Linker.instantiate` of another Engine's module, are refused with `SignatureMismatch` | owner |
  | 1 | Module creation or instantiation (M3) can fail in registration: out of memory, or past the cap (`TypeLimitExceeded`; on the C API's `wasm_instance_new`, a new trap kind where today no reason is given) | limit |
  | 2a | On the interpreter, cross-instance indirect calls and funcref casts are decided by Decision 8 | spec |
  | 2a | Function imports are matched by ids, at any nesting depth | spec |
  | 2a | `ref.test` / `ref.cast` / `br_on_cast` on subtype chains are decided by Decision 4's display (interpreter) | spec |
  | 2a | A function re-exported through the Linker resolves to its definer | spec |
  | 2a | A function reference of another Engine is refused where it enters (table, global, argument, host result); on the interpreter, one that arrives otherwise fails every check | owner |
  | 2b | Table, global and Linker imports are matched on closed types (Decision 7); `const` globals accept a subtype; a table of another Engine passed to `defineTable*` is refused | spec; owner |
  | 3 | The JIT decides calls and casts by ids, as the interpreter does; on the JIT too, a function reference of another Engine that arrives otherwise fails every check | spec; owner |
  | 3 | `.cwasm` files of earlier builds are refused (format version) | format |

- **A use that works today and is refused.** Two `zwasm.Engine` values linked through one `Linker`, and
  `Linker.instantiate` of a module compiled on another Engine; from stage 1 they are refused. No document allows or
  forbids them and no test or example uses them. On the facade a second Engine is the only way to get a second Store
  (`src/zwasm/engine.zig:43-58`), so a host that keeps one Engine per tenant and links a shared library instance into
  each uses exactly this. Function references carried across Engines through the C API or the facade are refused from
  stage 2a.
- **Negative.**
  - **The `.cwasm` load gains Decision 5's check.** On a prototype of the check (ReleaseSafe, x86_64 Linux) it cost
    0.002% to 0.53% of the load on real-world modules of 277 B to 3.2 MB, and 1.5% on a synthetic module of 50,001
    types; full validation of the same bytes would cost 1.8 to 3.5 times the load.
  - **Every same-instance check changes code path.** The spec suites must stay green on both engines: `gc/`
    (`type-subtyping`, `type-equivalence`, `type-rec`, `ref_test`, `ref_cast`, `br_on_cast`, `br_on_cast_fail`,
    `call_indirect`), `function-references/` (`call_ref`, `return_call_ref`) and `tail-call/`
    (`return_call_indirect`).
  - **Memory**: an entry and a display of at most 64 ids (256 bytes) per registered type, shared by every module of
    the Engine that registers the same group, never freed before the Engine. Estimated, not measured: about 50 bytes
    per type for a rec group of empty function types, and about 180 on average for long chains; a full registry is
    measured in stage 1.
  - **Every JIT and runner path, and `Runtime.init`, gains a parameter** (M2): 236 call sites of `Runtime.init`, 234
    of the runner's `run*` entries, 72 of `JitInstance.init`, most of them tests.
  - **`Runtime` and `JitRuntime` gain a field.** The default build changes by design; measured in 2a and 3.
  - **Three questions of mechanism are open** (Mechanism). A measurement can favour an outcome that needs the
    maintainer; the stage then waits. The JIT costs are known only in stage 3, after 2a has fixed what a function
    entity carries.
- **Not decided here.**
  - The release stage 3 ships in, decided after stage 2a lands; until then the JIT's checks stay as they are.
  - What keeps a cross-store reference's definer alive.
  - GC references across instances and Engines (Scope).
  - Enforcing that an Engine outlives its Stores.
  - Making an Engine, or two Stores, usable from two threads (#796).
  - #536 and #578 (cross-instance funcrefs on the JIT and from JIT-backed instances): stage 3 gives them ids to
    compare, not the call path.

## Tracked files this ADR changes or supersedes in part

Each changes in the stage named, through the ROADMAP §18.2 four steps where it is the ROADMAP.

| File | Change | Stage |
|---|---|---|
| `.dev/ROADMAP.md` §4.10 (`:937`) | type identity no longer lives under `feature/gc/` | 1 |
| `.dev/ROADMAP.md` §5 (`:957`) | gains the registry file under `runtime/` | 1 |
| `.dev/ROADMAP.md` §7 (`:1192-1195`) | "`Engine` is a process singleton" corrected (the facade makes an Engine per `Engine.init`); the Phase 11 line marked stale | 1 |
| `.dev/decisions/0116_gc_roots_rtt_i31_design.md` Decision 3 (`:106`) | superseded: the 8-deep display and walk-up give way to Decision 4 | 2a |
| ADR-0116 Decision 7 (`:306`) | carried out for function references; its GC part stays open | 2a |
| ADR-0116 Decision 9 (`:324`) | superseded: depth above 63 refused at validation, not 7 at the parser | 0 |
| `.dev/decisions/0126_gc_type_canonicalization_iso_recursive.md` | superseded in part: per-instance `canonical_ids` give way to registry ids | 2a (JIT: 3) |
| `.dev/decisions/0127_cross_module_func_import_type_identity.md` | superseded in part: the link-time compare b gives way to ids | 2a |
| `.dev/decisions/0131_gti_materialisation_decoupled_from_heap_need.md` Decision 2 (`:41-45`) | superseded in part: `concreteReaches` and `sigEq` as deciders give way to `typeIdSubtype` | 2a (JIT: 3) |
| `.dev/debt.yaml` D-202 (`:1929`) | closed when 2b removes the Linker's structural step (maintainer confirms) | 2b |
| `docs/reference/zig_api.md` | covered error sets may gain members in a minor, callers keep `else`; the error lists at `:167-175` gain `TypeLimitExceeded`; an Engine outlives its Stores; links and values across Engines are refused; `Caller.rt` and runner internals are unsupported across Engines | 1, 2a |
| `docs/reference/c_api.md` | an Engine outlives its Stores; values across Engines are refused; `:142`'s "Phase 11's design" corrected; the `.auto` decline prose (`:144-153`) excepts a registration failure; the `BINDING_ERROR` row (`:191`) gains the cross-Engine argument and host result; `wasm_instance_new` past the cap | 1, 2a |
| `docs/threat_model.md` | known limitation: an Engine's registry is capped and never shrinks, and filling it blocks new types for every user of that Engine; embedder responsibility: recycle the Engine | 1 |
| `include/zwasm.h` | `ZWASM_TRAP_TYPE_LIMIT` appended, an addition beyond a name (`:200-201` excepts it); the `BINDING_ERROR` list (`:185-202`) gains the cross-Engine argument and host result | 1, 2a |
| `src/api/instance.zig:3283-3284` | the comment "every other one still returns a bare NULL" excepts the cap | 1 |
| `src/engine/codegen/aot/format.zig` | `.cwasm` format version bumped | 3 |

## References

- **Spec:** core spec `wg-3.0`: `valid/conventions.rst`, `valid/matching.rst`, `appendix/algorithm.rst`,
  `appendix/implementation.rst`; SpecTec `2.2-validation.subtyping`, `4.1-execution.values`,
  `4.3-execution.instructions`. WebAssembly JavaScript Interface, Editor's Draft of 11 December 2026:
  "Implementation-defined Limits", "read the imports" (web page read on 2026-12-21).
- **Other runtimes:** wasmtime `crates/wasmtime/src/runtime/type_registry.rs` (per-Engine registry, hash-consing with
  full key equality, removal by reference count), `runtime/types.rs` (`with_finality_and_supertype`), `runtime/func.rs`
  (cross-store values refused); advisory GHSA-7qmx-3fpx-r45m (web page read on 2026-12-21); wazero
  `internal/wasm/store.go` and `RATIONALE.md` (store-wide type ids, never removed, capped at 2^27); wasmparser
  `limits.rs` (`MAX_WASM_SUBTYPING_DEPTH`, `MAX_WASM_TYPES`).
- **Issues:** #353, #536, #578, #796, #835.
- **ADRs:** ADR-0116, ADR-0126, ADR-0127, ADR-0131 (see the table above), ADR-0233 (funcref owner), ADR-0240
  (Alternatives D; the `Runtime` layout measurement), ADR-0153 (design priority), ADR-0109 (facade).
- **ROADMAP:** §4.10, §5, §7, §18.2.
- **Debt:** D-202.
- **Rules:** `.claude/rules/single_slot_dual_meaning.md`.

## Revision history

| Date | SHA | Note |
|---|---|---|
| 2026-12-26 | `<backfill>` | Accepted. As proposed: the new names `TypeLimitExceeded` and `EngineMismatch`, and the C API kind `ZWASM_TRAP_TYPE_LIMIT`, which gives a reason where none is given today. The release stage 3 ships in is decided after stage 2a lands. |
