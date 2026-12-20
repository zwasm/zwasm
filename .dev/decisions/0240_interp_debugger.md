# 0240 — an interpreter debugger behind `-Ddebugger`: one slot in the loop, a controller on the Engine

- **Status**: Accepted (2026-12-20)
- **Date**: 2026-12-11
- **Author**: Junji Takakura
- **Tags**: interp, api, observability, build

## Context

Discussion #452 asked for a debugger on the interpreter, and the maintainer
answered: build one, interpreter first. ADR-0232 took the first of the three
changes #452 agreed (a location is a module byte offset; a trap carries its
origin and trace). This ADR takes the other two: a slot in the loop that can
stop the guest, in place of `trace_cb`, and a controller above `Runtime`, so
that a backtrace crosses module boundaries. #457 is the prototype. No
consumer exists yet.

`dispatch.run` tests `rt.trace_cb` once on entry and runs one of two copies
of the loop (#816). `trace_cb` returns `void`, so it can observe but never
stop, and nothing outside `dispatch.zig`'s tests sets it.

- **A call into another instance switches `Runtime`**, with nothing linking
  the callee's frames to the caller's. zwasm enters `run` from `mvp.invoke`
  or from ADR-0232's `trap_trace.enter`; `dispatch.run`, `dispatch.step`
  and `mvp.invoke` are also public through the root's `interp` namespace,
  outside SemVer. LLDB's Wasm addresses carry a module id: one process,
  several modules.
- **A tail callee's locals die inside `run`**, so a debugger that stops at a
  trap is called from inside `run`, where ADR-0232 records the trace.
- **`runtime.Engine` is `wasm_engine_t`**, an `extern struct` on the heap
  that holds ADR-0231's hooks. The facade's `zwasm.Engine` holds one and one
  Store.
- **`Runtime`'s field order is not pinned**; Zig re-packs it on any change.

Measured on x86_64 Zen 3 against `938729582`, Decisions 1–10 compiled into
every build cost, with nothing attached:
- +4 instructions per `run` entry;
- +11 (ReleaseFast) / +17 (ReleaseSafe) instructions per call into a guest from the C API or the facade, JIT-backed calls included;
- 40 bytes across two heap structs (Decision 11).

Against placebo builds, two of eight cells were slower in two boots. No
released artifact can reach the debugger: the release builds only the CLI,
and neither the CLI nor the C API has a debugger surface.

## Decision

1. **One slot, and it replaces `trace_cb`; the removal lands first, in a PR
   of its own.**
   - **What goes.** `Runtime.trace_cb` / `trace_ctx`, `TraceEvent`, `TraceCallback`, the traced copy of the loop and the trace call in `stepAs`. `dispatch.step` runs one handler and reports nothing.
   - **Why first.** So that Decision 12's default build can be compared with `main` byte for byte.
   - **Its gate.** Exact instruction counts, as #816's: the entry test goes; measured per entry, −2 in ReleaseFast and −1 in ReleaseSafe, where the compiler reaches `run`'s return through one added jump; 0 per JIT-backed call.
   - **Versioning.** CHANGELOG "Removed", minor: `runtime` is outside the facade's SemVer (`zig_api.md`, #826).
   - **What it ends.** ADR-0013's per-instruction trace API (its runner design stands) and ADR-0016's principle 9 (never built). ADR-0028's ring is not touched.

2. **The controller lives on `runtime.Engine`, with no lock.** Same home as
   ADR-0231's hooks; an Engine is LLDB's one process.
   - **Where it lives.** `runtime/debug.zig` (Zone 1, new) holds `Debugger` and the callback types.
   - **What the Engine gains.** `debugger: ?*Debugger` (a pointer: the Engine is `extern`), Decision 9's depth word, and a `u64` generation for Decision 7's tokens.
   - **Allocation.** The `Debugger` is allocated with `zwasm.Engine.alloc`, recorded in it, and freed with it: `Engine.deinit` frees an attached one first, and no callback tells the embedder, as the registration ends with the Engine. A `deinit` during a call, from a callback, is misuse, as a `deinit` before the Engine's modules and instances is.
   - **Why no lock.** No two threads are inside zwasm at once, and a call is inside zwasm until it returns, host functions included (#796; `zwasm.h` "Threads" is stricter). Setting the interrupt flag is the one exception.
   - **When it is written.** `debugger` is written during a call, on the guest's thread, only by an attach in the no-controller state and by the clear at the outermost exit (Decision 9).

3. **`run` reaches the Engine's slot through the instance.** On entry `run`
   walks `rt.instance → store → engine`, tests `engine.debugger != null`, and
   picks the hooked or the unhooked copy; a `Runtime` with no instance runs
   unhooked. `Runtime` gains no field. An attach is seen by
   every `Runtime` of the Engine at its next `run` entry; frames already
   running, and their tail calls, keep the choice made on entry.

4. **The controller holds the chain of live `Runtime`s.** The hooked branch
   hands over to a `noinline` function. That function:
   - keeps a link in its own stack frame (its `Runtime` and the frame count at entry), pushed unless its `Runtime` is already the top;
   - counts the depth (Decision 9);
   - runs the hooked loop, and calls `leave` on an error;
   - pops the link, and decrements the depth last, so nothing touches a `Debugger` the outermost exit freed.

   Nothing is allocated. A link's frames run from the frame `run` was entered for to below the next link on the same `Runtime`, so after A → B → A no frame is listed twice. A host function between two links does not appear.

   Cross-instance tail calls get no special case: until #538 is fixed, a tail call to another instance nests a frame, so the tail caller stays in the backtrace. A `Site` carries ADR-0231's instance id; the GDB stub maps it to LLDB's module id.

5. **In a `-Ddebugger` build, an interpreter instance keeps its module's
   bytes.** LLDB reads them, and `wasm_module_delete` frees them unless a
   JIT instance borrows them.
   - **The borrow.** An interpreter instance borrows them the same way, with no copy (`Module.jit_borrowers`, `Store.orphaned_module_bytes`), from its arena's commit to `wasm_store_delete`.
   - **Attached or not**, because an attach meets instances made before it.
   - **`Instance` gains** a slice of the bytes.
   - **The default build** keeps today's lifetime.

6. **`on_trap` is called from inside the loop.** The hooked copy's `leave`
   that appends a failure's first trace entry calls `on_trap(ctx, site,
   err)`: once per failure, while the frames still exist.
   - **What it covers.** Every error the loop records, `CallStackExhausted` included, except `ProcExit`.
   - **When it is quiet.** Not while the abort flag is set (Decision 8), and not while an embedder callback runs: a guest the callback calls that fails reports it only as the call's error.
   - **A host function's trap.** A trap that a host function returns to the outer guest is a new failure at the host-call site.

7. **The surface is the Zig facade's `Engine`.**
   - **Attach and detach.** `attachDebugger(ctx, callbacks)` returns a per-Engine `u64` session token. `detachDebugger(token)` acts only on the attached session's token. A second attach is refused. The error set (refusal, out-of-memory) may grow.
   - **Callbacks.** `on_instruction(ctx, site) Verdict` runs before each instruction of the hooked loop; `on_trap(ctx, site, err)` runs on a failure.
   - **Types.** `Site` is `{ instance_id: u64, func_idx: u32, module_offset: u32 }`; `Verdict` is `.run` or `.abort`. They are declared in `runtime/debug.zig` and are under SemVer through the facade. No `Runtime` pointer and no ZIR `pc` cross the surface. A `Site` does not name its Engine: a process may attach to several, and the GDB stub serves one.
   - **Frames with no module offset** get no `on_instruction` and no backtrace entry; a set abort flag still ends them. There are two kinds: an import's placeholder and a frame `run` pushes for itself.
   - **Without `-Ddebugger`** the methods are declared and a call does not compile (Decision 12).
   - **Stopping is not returning.** The guest is stopped while a callback runs, on the guest's thread. From there the embedder reads the frames across the chain (as `Site`s), a frame's locals and operand stack, and an instance's globals, memory and module bytes. An instance off the chain is read through the facade `Instance` the embedder passes. Reads after a detach are allowed until the callback returns. A guest a callback calls is not stopped and calls no callback; guest-to-guest, cross-instance and host-called guests stay hooked. A guest called from inside `on_trap` leaves the outer failure's trace and origin unchanged, and `on_trap` is not called again for it.
   - **The reads' names are not under SemVer.** What a callback can read while the guest is stopped is promised; the names of the facade's read methods (`debugFrame` … `debugModuleBytes`) are not, and are fixed when a consumer exists.
   - **Stack.** A callback has less than 128 KiB of native stack (`INTERP_STACK_HEADROOM`). Work that needs more runs on another thread, which may not call zwasm, controller reads included.
   - **Not shipped.** The GDB stub, `test/debugger/gdbstub.zig` (`zig build gdbstub`, built with `-Ddebugger`), is a test harness.
   - **Out of scope.** A `zwasm debug` subcommand, and a C debugger API.

8. **`.abort` ends the call with `Interrupted` unless a host function rewrites
   it.** No new error, and ADR-0232 D2's rule is unchanged.
   - **Sticky.** A host function may swallow the error, so the abort is sticky: once asked, the controller answers `.abort` at every instruction until the outermost exit (Decision 9). It calls neither callback while the flag is set, and it tells its abort from a host timeout by the flag.
   - **Not on the JIT.** The abort does not bind a JIT-backed guest (Decision 10).

9. **A detach at depth above 0 completes at the outermost exit.**
   `runtime.Engine` keeps a depth word. These increment and decrement it:
   - the four sites that count `Store.wasi_call_depth` (every call the C API and the facade make into a guest, JIT-backed ones included);
   - Decision 4's hooked function.

   No callback runs at depth 0. The outermost exit is the one that brings the count to 0.

   | | no controller | attached | detaching |
   |---|---|---|---|
   | `attachDebugger` | allocates, writes the word, returns a token → attached | refused | reuses the `Debugger` with the new `ctx` and callbacks, returns a new token → attached; the abort flag stays |
   | `detachDebugger`, the session's token | — | depth 0: clears the word and frees → no controller; above 0: marks silent → detaching | — |
   | `detachDebugger`, any other token | nothing | nothing | nothing |
   | `on_instruction` answers `.abort` | — | sets the abort flag | the detaching callback's verdict is taken and sets the flag |
   | the outermost exit | nothing | clears the abort flag | clears the flag and the word, frees → no controller |

   A hooked exit that is not the outermost changes no state. Once a detach returns, no callback begins, so `ctx` may be freed.
   - **A silent controller** answers `.abort` if the flag is set, else `.run`, and calls nothing. So one callback can detach and answer `.abort` (a GDB `k`).
   - **Tokens.** A token stops matching when its detach is taken or a re-attach returns a new one, so a cleanup path may detach more than once.

10. **Interpreter only.** A JIT-backed instance calls no callback, as
    ADR-0232 leaves its trace empty. The `Linker` and component cores
    always use the interpreter; `.auto` prefers the JIT, so an embedder that
    debugs those passes `.engine = .interp`. An attach does not change what
    `.auto` picks. A JIT debug point is a
    different design this ADR does not pre-empt.

11. **Cost, and no performance condition on a `-Ddebugger` build.** A build
    without the option costs nothing against `main` (Decision 12). A
    `-Ddebugger` build, unattached, measured against `938729582`:

    | Added | Decision | Measured |
    |---|---|---|
    | `run`'s entry walk and test and the hand-over to the hooked function | 3, 4 | +14 instructions per `run` entry Fast, +15 Safe (against `22e18fd99`) |
    | per call from the C API or the facade, JIT-backed ones included: the depth count | 9 | +11 instructions per call Fast, +17 Safe |
    | 24 bytes per `runtime.Engine`, 16 per `Instance` | 2, 5, 9 | later heap blocks move 32 bytes |

    Cycles against three placebo builds aligned at the same address mod 64, `cycles:u` median per-round difference, two boots, measured before Decision 3 took its present form, when the entry test was +4 instructions (◆: slower than every placebo):

    | cell | ReleaseFast | ReleaseSafe |
    |---|---|---|
    | ackermann | +0.54% ◆ / +0.08% | +1.86% ◆ / +0.63% |
    | leafcall | +1.45% ◆ / −0.22% | −2.59% / −2.70% |
    | deep recursion (10000) | +3.01% ◆ / +0.75% ◆ | −0.24% / −1.21% |
    | JIT-backed calls | −3.13% / −0.94% | +1.43% ◆ / +1.64% ◆ |

    The deep-recursion cell is the heap move putting a 32-byte field the
    call path loads across a cache line. These numbers are a record, not a
    budget: no change to a fenced site is gated on them. A released
    artifact that carries `-Ddebugger` (a CLI debug command) puts the cost
    on everyone who runs it, and reopens the question in its own ADR.
    The debugger is not reachable from the `zwasm` command (`run`,
    `serve`) or the C API; whether a `-Ddebugger` build gains a CLI entry
    is a later step, not decided here.

12. **The debugger is compiled in only with `-Ddebugger`, off by default.**
    `runtime/debug.zig` reads the option once, as `pub const enabled`, the
    way `-Dtrace-ringbuffer` is read (ADR-0028).
    - **Fenced when off.** The fields of Decisions 2 and 5 are `void`, so a use outside a fence is a compile error. `run`'s walk and test and the hooked function are not compiled. The depth count returns before its first statement. Decision 5's borrow is not taken.
    - **The default build is identical to `main`.** In the PR that adds the debugger, the default build's `.text`, `.rodata` and `.data` equal its merge-base's, for the CLI and `libzwasm`, ReleaseSafe and ReleaseFast, with equal allocation sizes. This replaces a statistical gate: it shows no cost rather than bounding one.
    - **Every PR, every leg.** Comptime tests check that the fenced fields are `void` and that `runtime.Engine`, `Instance` and `Runtime` have the layout of the same struct without its zero-bit fields; `Runtime` has none, and the identity check shows its layout is `main`'s.
    - **On the Linux legs.** An `nm` row checks that the CLI has no `runtime.debug.` and no `interp.dispatch.runHooked` function, with the `-Ddebugger` CLI build as positive control. A PE executable carries no symbols for `nm` (they are in the .pdb), and the fences are comptime and the same for every target, so one target shows it. The `-Ddebugger` unit suite runs in `test-all`, as a second build pinned to the option (like `core_p2` / `core_p3`). The suite's added time is read from the PR's own CI runs against recent `main` runs of the Linux legs; past about 2 minutes it moves to a job of its own, which `ci-required` and the doc-only skip must then name.
    - **Opting in.** A Zig package passes `b.dependency("zwasm", .{ .debugger = true })`. The release builds without it.

    **Against ADR-0231 D8.** D8 rejected a `-Dhooks` switch that would
    exist only for footprint and rot as `-Dgc` did (D-525); #209 added
    "add it then with a number attached". This switch carries numbers, for
    time (Decision 11), for a feature no released artifact can call. The
    rot D8 names is a flag that excludes less than it says (`-Dgc`, read by
    nothing; #776, #777, #809, #810, in non-default builds checked only
    after merge). Here the excluding build is the default, built on every
    leg, and a missed fence is a compile error or fails a per-PR check. D8
    stands for ADR-0231's hooks. Unlike ADR-0023 P-J's one flag per
    subtree, this one fences named sites in four zones, as
    `-Dtrace-ringbuffer` does.

    **The facade without `-Ddebugger`.** The debugger's types and methods
    stay declared, and a call to a method is a compile error that names
    the option. One surface text serves both builds, and code that only
    names the types compiles. Each method is an alias, `if (enabled)` the
    real function else an `inline fn` whose body is the `@compileError`.
    An inline body is analysed only where it is called, so
    `std.testing.refAllDecls(zwasm.Engine)` still compiles.

## Alternatives considered

- **A — a second slot next to `trace_cb`.** Two per-instruction observers that can disagree, and `trace_cb` has no consumer.
- **B — a controller per `Runtime`** (#457). A backtrace stops at the module boundary, so the embedder would stitch stacks itself.
- **C — decode names and DWARF in zwasm.** LLDB does both from the bytes; the engine's part is keeping them (Decision 5).
- **D — other entry tests.** Three were considered:
  - a `Runtime` field holding a pointer to the slot, set at instantiate: Zig re-packs `Runtime` for it even as `void`, so the default build would differ from `main` (measured on `22e18fd99`);
  - a `Runtime` field armed through the Store's lists, whose appends are `catch {}`, so a `Runtime` can be missed;
  - a process-wide count, which is global state that `zwasm.h` names as the obstacle to threads.

  Under Decision 12 only a `-Ddebugger` build would pay for them; the reasons other than cost stand.
- **E — a new error for `.abort`.** It grows the public error set, adds an exception to ADR-0232 D2, and would reach `mapDispatchErr`'s `@panic`.
- **F — wasmtime 48's `guest_debug`.** The stop model is the same, but its events come at breakpoints set through an edit API, and it instruments compiled code. A per-instruction callback leaves breakpoints to the embedder; the JIT is Decision 10's other design.
- **G — always compiled in, with a cost gate.** Every JIT and C-API caller would pay Decision 11's cost for a feature nothing released can call. The largest effect was heap placement, which instruction counts do not see and any later heap-size change moves again.

## Consequences

- **Positive.** A host built with `-Ddebugger` can stop a guest on the interpreter, read its state across instances in call order, and serve LLDB names and lines. The default build is shown unchanged by a byte comparison anyone can repeat.
- **Negative.**
  - **`trace_cb` is gone**, with its types.
  - **Two build configurations.** A fenced site must compile and pass in both, and a macOS- or Windows-only break of the `-Ddebugger` suite is not caught by CI.
  - **A host built without the option** needs a rebuild to debug.
  - **In a `-Ddebugger` build**, module bytes stay until the Store is deleted (on the facade, for the Engine's lifetime).
  - **An abort looks like `Interrupted`** to the code it crosses, is recorded in the trap trace, and reaches ADR-0231's `trap` hook as `interrupted`.
- **What a debugger on this does not see or control:**
  - **A frame entered before an attach stays unhooked until it returns.** It gets no stops and no `on_trap`, and the backtrace ends at the first link after the attach. An abort ends it only at its next call that enters `run`. Its in-instance tail calls stay unhooked, and so do its host calls, though a guest they call is hooked. If it passed no depth-counting site, its first hooked call's exit clears the abort flag.
  - **The stack.** Attached, each wasm call adds a native frame, so `CallStackExhausted` comes at a shallower depth.
  - **Instances off the chain.** An instance with no facade `Instance` (a component's inner core, a C-API instance) is readable only while on the chain.
  - **A guest a callback calls** runs unstopped and unseen.
  - **Loops.** A `loop` branch stops at the `loop` opcode once per iteration.
  - **Another thread** can only set the interrupt flag; an unhooked or JIT guest cannot be paused.
  - **Traps `on_trap` misses.** An exception that escapes to the embedder calls no `on_trap`. Nor does a `CallStackExhausted` from `trap_trace.enter`'s own check or an earlier frame push, as the outermost call. Where the innermost frame appends no trace entry, `on_trap` runs after it is gone.

## References

- **Discussions:** zwasm/zwasm#452, #209.
- **PRs:** #457 (prototype), #816 (the entry choice), #826 (the SemVer line).
- **Issues:** #538, #796, #776, #777, #809, #810.
- **ADRs:** ADR-0232, ADR-0231 (D8), ADR-0013, ADR-0016, ADR-0023, ADR-0028, ADR-0073, ADR-0179, ADR-0200.
- **Other:** `include/zwasm.h` "Threads"; `docs/reference/zig_api.md` SemVer; wasmtime 48 `guest_debug`.
