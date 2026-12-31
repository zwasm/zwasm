# Zig embedding API reference

The native Zig facade (ADR-0109) lives in
[`src/zwasm.zig`](../../src/zwasm.zig) and `src/zwasm/`. It is the
authoritative source — this page organizes the surface and links to it;
exact signatures + doc-comments live in the code. Runnable usage:
[`docs/examples/zig_dep/`](../examples/zig_dep/) (external `build.zig.zon`
path-dep consumer) and [`docs/examples/zig_host/`](../examples/zig_host/).

## Consuming the package

Add zwasm to your `build.zig.zon` `.dependencies`, then in `build.zig`:

```zig
const zw = b.dependency("zwasm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zwasm", zw.module("zwasm"));
```

`@import("zwasm")` then exposes everything below. zwasm links libc (its
Engine carries a C allocator path).

zwasm's outgoing `wasi:http` client sends `http` only. Zig reads `std_options`
from your executable's root file, so dropping std's TLS client is yours to set
there: `pub const std_options: std.Options = .{ .http_disable_tls = true };`.
It applies to the whole program: set it only if nothing else in it uses
`std.http.Client` over `https`, which then reaches `unreachable`.

SemVer (see the [CHANGELOG](../../CHANGELOG.md)) covers the facade:
`Engine`, `Module`, `Instance`, `Linker` and the other types this page lists,
with the types, error sets, and options reached through them. A type a facade
method takes or returns is covered wherever it is declared: `exportFuncSig`'s
`FuncType`, declared in `ir`, is one today (#568). The root also
exports `support`, `platform`, `ir`, `parse`, `validate`, `runtime`,
`diagnostic`, `feature`, `interp`, `instruction`, `engine`, `wasi`, `api`, and
`cli`. Those namespaces exist so the library's own files can import across
zones (ADR-0024 D-3), and any release may change or remove what is in them
without notice. If you depend on one of them, open an issue naming what the
facade is missing.

`Caller.rt`, `Memory.backing` and `Engine.c_engine` exist for the library's
own use. SemVer does not cover these three fields, and any release may change
or remove them or what is declared behind them, such as the fields of the
`runtime.Runtime` that `Caller.rt` points to. A type a facade method takes or
returns stays covered even where one of these fields also reaches it.

`Linker.wasi_host` points to a `wasi.Host`, so its `network_check` field, and
`NetworkCheck`, `NetworkUse` and `NetworkTarget`, are covered as facade types.
The check acts only on a component's network calls, and a component runs on
the `Host` passed to `feature.component.host.open`, which this page does not
cover; a core module's WASI has no socket, so a check set on
`Linker.wasi_host` changes nothing a guest can do. Adding a `NetworkUse` member
is not a breaking change; a new `NetworkTarget` variant is. The callback is
asked after `allow_network` grants an operation, and `false` refuses it; its
contract is the doc comment on `NetworkCheck`.

## Allocation

The runtime allocates from the allocator `Engine.init(alloc, .{})` takes: the
engine's modules and instances, their GC heaps, traps and call buffers, and what
`Caller.allocator()` returns. Linear memories with guard pages and JIT code are
mapped from the OS instead, as are the process-wide tables that register each
JIT instance's exception handlers, which are never freed. Two things come from
`std.heap.c_allocator`: the engine's internal `std.Io.Threaded`, and the scratch
a JIT instance's by-name export lookup parses the module into, freed before the
call returns.

## Types

All values are `union(enum)` / `struct` re-exported from
[`src/zwasm.zig`](../../src/zwasm.zig); borrowed handles (`Memory`,
`Global`, `Table`, `Caller`) stay valid for the owning `Instance`'s
lifetime.

| Type             | Purpose                                | Key methods (see source)                                                                                                                                                                           |
|------------------|----------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `Engine`         | runtime allocator; parses + validates  | `init(alloc, .{})` · `compile(bytes) → Module` · `deinit()`                                                                                                                                     |
| `Module`         | a validated module                     | `instantiate(.{}) → Instance` · `sectionCount()` · `deinit()`                                                                                                                                   |
| `Instance`       | an instantiated module                 | `typedFunc(Sig, name)` · `invoke(name, args, results)` · `memory()` · `global(name)` · `table(name)` · `exportFuncSig(name)` · `deinit()`                                                    |
| `TypedFunc(Sig)` | comptime-typed export handle           | `call(args_tuple) → Result` (multi-result via anon-struct return)                                                                                                                                 |
| `Memory`         | linear-memory view                     | `slice()` · `size()` · `read(T, addr)` · `write(addr, val)`                                                                                                                                     |
| `Global`         | exported global accessor               | `get() → Value` · `set(Value) !void` (`error.Immutable` on const)                                                                                                                                |
| `Table`          | exported table accessor                | `size()` · `get(idx)` · `set(idx, Value)` · `grow(delta, init)`                                                                                                                                 |
| `Linker`         | host-import builder                    | `init(engine)` · `defineFunc(mod, name, Sig, fn)` · `defineWasi(cfg)` · `defineMemory`/`defineGlobal`/`defineTable` (each takes a different source handle — see source) · cross-module variants · `instantiate(module, opts) → Instance` · `deinit()` |
| `Caller`         | host-fn first param                    | `memory()` · `allocator()`                                                                                                                                                                        |
| `Trap`           | the 12 spec trap conditions            | re-exported error set (`error.DivByZero`, `error.OutOfBoundsLoad`, …)                                                                                                                             |
| `Value`          | host-boundary value                    | `i32`/`i64`/`f32`(bits)/`f64`(bits)/`v128`/`funcref`/`externref` + `fromI32`/`fromI64`/`fromF32Bits`/`fromF64Bits`                                                                                 |

## Instantiation options

`Module.instantiate` and `Linker.instantiate` both take an `InstantiateOpts`
(`.{}` = defaults). Fields (`src/zwasm/module.zig`):

- `engine`: `.auto` (default — prefers JIT, interp fallback when the JIT declines the module; an invalid module is `InstantiateFailed` on every engine, #233) · `.jit` · `.interp`.
  The request, not the outcome: `Instance.engine()` reads back which engine ended up running the instance (`.jit` / `.interp`, never `.auto`).
  Read by `Module.instantiate` only: a `Linker` instance runs on the interpreter whatever `engine` says, and `Instance.engine()` reports `.interp` (#574).
- `fuel`: a `Budget` — `.{ .limited = N }` (default finite) or `.unmetered`.
- `max_memory_pages`, `max_table_elements`: `Budget` host caps (finite by default).

Both budgets default to a **finite** value, so `init → compile → instantiate →
invoke` is bounded without an extra call. On a live instance, `Instance.setFuel`
/ `fuelRemaining` / `setMemoryPagesLimit` / `interrupt` adjust or cancel the
budgets.

## Threads

The engine is single-threaded: one thread per process, not one per `Engine` or
`Instance`. Make every call into zwasm from the same thread. Instances share
process-global state, so a call from a second thread is undefined even when no
other call is running. `Instance.interrupt` is the one exception: it is made to
be called from another thread. The [C API](c_api.md) has the same rule.

## Observability hooks

`Engine.setCompileHook` / `setInstantiateHook` / `setTrapHook` /
`setFuelExhaustedHook` / `setMemoryGrowthHook`, each taking
`(?fn, ?*anyopaque)` — the same five slots the C
`zwasm_engine_set_*_hook` family writes, on the same engine, so a host can use
either surface (#216, ADR-0231). Signatures are in
[`src/runtime/hooks.zig`](../../src/runtime/hooks.zig); the contract is in
[`include/zwasm.h`](../../include/zwasm.h) and holds here unchanged: no
calling back into the engine from a hook, set the slots before first use, and
a borrowed `(ptr, len)` string lives only for the callback. Instances are named
by a `u64` id, never a pointer.

A failed `Instance.invoke` raises the trap hook with the kind and message the C
surface would have put on the `wasm_trap_t`, even though this surface builds
none. `ExportNotFound` and `NotAFunc` are the exception: they are this
surface's by-name lookup failing, which the C surface does not do and never
traps for.

## Debugger

The debugger is compiled in only with `-Ddebugger` (off by default; a package
passes `.debugger = true` to `b.dependency`). Without it the types and methods
below are declared, and a call to a method does not compile.

`Engine.attachDebugger(ctx, callbacks)` attaches a debugger to every
interpreter instance of the Engine and returns a session token;
`Engine.detachDebugger(token)` acts only on that token (ADR-0240). The types
are `Engine.DebugSite` (`instance_id`, `func_idx`, `module_offset`),
`DebugVerdict` (`.run` / `.abort`) and `DebugCallbacks`, declared in
[`src/runtime/debug.zig`](../../src/runtime/debug.zig).
`AttachDebuggerError` is `DebuggerAttached` (another session is attached) or
`OutOfMemory`, and may grow. `Engine.deinit` ends an attached session with
no callback.

`on_instruction` is called before each instruction, `on_trap` once per failure
while its frames still exist. The guest is stopped while a callback runs, on
the guest's thread, with less than 128 KiB of native stack. From there the
callback reads the frames across instances (`debugFrameCount`, `debugFrame`,
`debugLocal`, `debugOperandCount`, `debugOperand`) and an instance's memory,
globals and module bytes (`debugMemory`, `debugGlobal`, `debugModuleBytes`).
SemVer covers what a callback can read while the guest is stopped, not these
eight read methods' names, which are fixed once a consumer uses them.
`.abort` ends the call with `error.Interrupted`. A JIT-backed instance calls no
callback: debug with `.engine = .interp`.

## Snapshot / restore

Compiled in only with `-Dsnapshot` (off by default; a package passes
`.snapshot = true` to `b.dependency`), and outside SemVer: the names, errors
and file format may change in any release (ADR-0242).

`Instance.saveSnapshot(gpa)` returns the bytes of a file holding memory 0 and
the mutable globals, which the caller frees. `Instance.restoreSnapshot(bytes)`
writes them back into an instance of the same module, on either engine. Both are refused
while a call is in progress in the instance's Store, and for a module whose
other state could differ from a fresh instance's, such as tables written,
segments dropped or imported state (ADR-0242 D2 lists them all): the errors are
`Instance.SnapshotError` and `Instance.RestoreError`. Restore also refuses
bytes that lie in the instance's own memory. A refused restore leaves the
instance as it was.

A file is trusted input, as a `.cwasm` is: restore only files you saved. The
checksum catches damage, not a forged file.

## Two embedding shapes

**No imports** — `Engine.compile` → `Module.instantiate(.{})` →
`Instance.typedFunc(...).call(...)`. See `docs/examples/zig_dep` block (1).

**Host imports** — build a `Linker`, `defineFunc("env", "add", fn (*Caller, i32, i32) i32, hostAdd)`
(the Wasm signature is comptime-derived from the Zig fn; first param is
`*Caller`), then `linker.instantiate(&module, .{})`. `defineWasi(.{ .args, .envs, .preopens, .io })`
satisfies any `wasi_snapshot_preview1` import (`args` + `envs` + filesystem `preopens` —
preopens need `.io`; stdio capture stays C-API-only). See `docs/examples/zig_dep` block (2).
An entry defined under that module name takes precedence; the host serves the names
that have none.
A guest's `proc_exit` ends `invoke` with `error.ProcExit`, not a trap, and when
its WASI came from `defineWasi`, `Instance.wasiExitCode()` then returns its code
— whichever Linker's instance ran it; the next `invoke` clears it.
A host fn that returns an error ends `invoke` with it when it is a `Trap` name
or `ProcExit`, and with `error.HostTrap` otherwise.
A host fn is not run while a component's `cabi_realloc` or post-return runs on
the same thread (the Component Model forbids that call): the call traps with
`error.HostTrap`. A typed invoke that lowers an argument through that
`cabi_realloc` fails with `error.AllocFailed` instead, and a call across a
component graph with `error.OutOfBoundsStore`.

## Errors

`Engine.compile` → `error{ParseFailed, ValidateFailed, OutOfMemory}`. `Instance.invoke` /
`TypedFunc.call` → `InvokeError` = binding-shape errors
(`ExportNotFound`/`NotAFunc`/`ArgArityMismatch`/`ResultArityMismatch`) ∪ the
full `Trap` set, so callers branch on the exact spec condition.
`Linker.instantiate` → `LinkError` (`UnknownImport`/`ImportKindMismatch`/
`SignatureMismatch`/…). `Module.instantiate` → `InstantiateError` =
`StartTrapped` (the `(start)` function trapped) / `MemoryLimitExceeded` /
`TableLimitExceeded` (declared initial exceeds the `opts` cap) / `InstantiateFailed`
(any other link/alloc failure).
