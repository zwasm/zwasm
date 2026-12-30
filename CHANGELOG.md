# Changelog

All notable changes to zwasm are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning
will follow [SemVer](https://semver.org/) from the first tag.

zwasm v2 is a ground-up redesign of v1. **v1 ABI compatibility is out of
scope** — see [`docs/migration_v1_to_v2.md`](docs/migration_v1_to_v2.md).
SemVer compatibility guarantees start at the first stable `v2.0.0` tag.

## [Unreleased]

## [2.13.0] - 2026-12-30

### Added

- **The Zig API can attach a debugger to the interpreter, in a build with
  `-Ddebugger`** (#452, ADR-0240). `Engine.attachDebugger` takes a callback
  called before each instruction and one called on a trap; while either runs,
  the guest is stopped and the callback reads frames, locals, operands, memory,
  globals and module bytes across instances. `.abort` ends the call with
  `error.Interrupted`. JIT-backed instances are not seen. In such a build an
  interpreter instance keeps its module's bytes until its Store is deleted. The
  option is off by default, and the default build is unchanged.

- **`Host.network_check` decides which addresses a component's network calls reach**
  (#712). A callback on the Zig API's `wasi.Host`, asked with the use and the address
  or name after `allow_network` grants a call. TCP bind, listen, connect, accept, name
  lookup and HTTP requests ask it; while one is set, UDP is refused. The name a
  check is asked about is the guest's name lower-cased, without a trailing dot; the
  lookup uses the same lower-cased name with the guest's trailing dot kept.

### Changed

- **An HTTP request is checked against the network grant again when it is
  sent** (#652). A Zig embedder that clears `Host.allow_network` after a
  component handed a request to the host now sees it refused with
  `HTTP-request-denied`, at 0.2 `future-incoming-response.get` or the 0.3
  send's result, where it went out before. The CLI sets the grant once.

- **The `zwasm` CLI no longer carries std's TLS client** (#836). The outgoing
  `wasi:http` client sends `http` only, so the code was never reached. The
  stripped ReleaseSmall binary on x86_64 Linux is 11.5% smaller (2.36 MB to
  2.09 MB). A Zig embedder sets `http_disable_tls` in its own root file.

- **An outgoing HTTP request tries the host's addresses one at a time** (#712).
  zwasm looks up the authority itself and connects to its addresses in the
  resolver's order, allowing each but the last 2 s, where it raced them all, and
  skips an address `wasi:sockets` refuses for a connect: a name that resolves only
  to `0.0.0.0` fails. A host whose first address does not answer costs up to 2 s.

- **Modules whose supertype chains are deeper than 63 are refused**
  (ADR-0241). The core spec leaves the limit to the implementation; 63 is the
  limit wasmparser and the JS API set. Validation and the `.cwasm` load apply
  it.

- **0.3 `tcp-socket.bind` binds without listening** (#712). The socket starts
  listening at `listen`, as WASI specifies; until then no connection to it is
  established. A second `bind` to the same address can now succeed on Linux,
  and `address-in-use` then comes from `listen` or `connect`. `connect` from a
  bound socket uses that socket instead of rebinding its port.

### Removed

- **`runtime.Runtime.trace_cb` / `trace_ctx`, `runtime.TraceEvent` and
  `runtime.TraceCallback` are removed** (#452). Nothing in zwasm set the
  callback; the interpreter now has one copy of its loop, with no trace test on
  entry, and `interp.dispatch.step` runs one handler and reports nothing. These
  are in the `runtime` namespace, outside SemVer.

### Fixed

- **On musl and other non-glibc Linux, a call from a thread other than the main
  one gets that thread's own stack limit** (#533). Every such call trapped
  `call stack exhausted` on the interpreter and the JIT. On musl, `libzwasm.a`
  now takes `pthread_getattr_np` from the embedder's libc.

- **The interpreter does no trace work per instruction** (#680). The loop read
  the frame's pc and checked `trace_cb` on every instruction; on x86_64 (Zen 3,
  ReleaseFast) six shootout fixtures now execute 16–24% fewer instructions.

- **The interpreter's native-stack limit is the calling thread's, computed
  once per thread** (#695). It was cached on the runtime from the first
  caller, so a call from another thread was checked against the wrong stack:
  it trapped `CallStackExhausted` at once, or was not checked at all.

- **Unreachable code after a reference instruction is typed as the spec
  requires** (#753). After an `unreachable`, `ref.cast`, `ref.as_non_null` and
  `br_on_null` were followed by a value of any type, and `br_on_non_null` took
  a label whose last type is not a reference. A cast now gives its target type,
  the others a reference.

- **JIT SIMD constants are 16-byte aligned in memory for every function**
  (#788). The linker packed function bodies back to back, so a constant pool
  padded to 16 bytes inside its own function landed misaligned in the code
  block for every function after the first. The linker now starts each body
  on a 16-byte boundary. `.cwasm` files from earlier builds (`v0.5`) are
  refused and need recompiling.

- **A by-name `Instance.invoke` on a JIT instance resolves the export from the
  compiled table, not by re-parsing the module per call** (#792). Each call
  walked the section list and decoded the export section, so its cost grew with
  the module size; it now scans the func-export table the compiler builds once.

- **A name lookup with more than 32 addresses returns** (#814). WASI 0.3
  `resolve-addresses` and the `wasi:http` send stopped at the 33rd address;
  now every address is returned. An `Io` that cannot run the lookup as a
  concurrent task answers a name with `other` (`resolve-addresses`) or
  `internal-error` (`wasi:http`); an IP literal still answers.

- **The Zig API's runtime allocates from the allocator passed to `Engine.init`**
  (#835). It took one byte from it and served the store, instances, GC heaps,
  traps and call buffers from `malloc`, so `std.testing.allocator` saw none of
  them. Linear memories with guard pages and JIT code are still mapped from the
  OS. The C API keeps `malloc`.

- **The JIT and AOT compile a function whose v128 value spills at a call
  argument, a call result, a return, `global.get` or `global.set` on x86_64,
  or at a return on arm64** (#850). They declined it with `UnsupportedOp`, and
  the interpreter does not run SIMD, so such a module ran on no engine; Blood's
  default SIMD benchmark build is one.

- **`ref.test` and `ref.cast` treat two equal types as equal however deeply
  their references nest.** Before, types whose references nested more than 64
  rec groups deep were taken as different at run time.

- **A Linker keeps working after its Engine value is moved**. `Linker` held a pointer to the `Engine`, so moving the `Engine` value left the linker dangling. It now keeps the allocator and store by value (like `Module`), so an existing linker remains valid after a move, and the `engine` field is gone.

- **A WASI 0.3 component that waits on a timer is woken when it comes due**
  (#799). If a timer came due between the scheduler's poll and its next clock
  read, the runner fired it there but did not count it as progress: with no
  other timer armed the run ended with `AsyncDeadlock`, and with one armed
  the event waited for that later deadline.

- **Validation refuses a type that names a later rec group** (ADR-0241). A
  type's definition may name only types in its own rec group or an earlier
  one, as the spec requires; a reference past that was accepted. A `.cwasm`
  whose embedded module has one is refused at load.

- **Validation takes two equal GC types of one module as equal however deeply
  their references nest** (#856). A reference to an equal type with another
  index, nested more than 64 rec groups deep, was refused with a type mismatch
  at `struct.get` / `array.get` and the other accessors, at `local.set` and at
  a call argument. Matching an import against another module's export is not
  changed.

- **WASI sockets refuse the addresses `wasi:sockets` calls invalid, and IPv6
  sockets are IPv6-only.** 0.2 TCP `start-bind` accepted IPv4-mapped, multicast
  and broadcast addresses, `start-connect` also unspecified and port-0 ones, and
  0.3 UDP `send` IPv4-mapped ones; they answer `invalid-argument`, as every path
  now does for an IPv4-compatible address. An IPv6 listener or UDP socket no
  longer receives from IPv4 peers.

### Security

- **A JIT call into another linked instance runs under the calling thread's
  stack limit.** The callee ran under the limit of its own instance's last
  host entry, which was unset or written for another thread, so deep
  recursion past the import could write outside the stack instead of
  trapping `call stack exhausted`. On x86_64 a tail call through a table
  or a funcref from the export the host invoked reached that bridge
  without the caller's runtime, so a trap in the callee was also written
  outside the guest and the call returned as a success.
  [GHSA-4gwq-26wx-5jh2](https://github.com/zwasm/zwasm/security/advisories/GHSA-4gwq-26wx-5jh2).

- **At instantiation, finding which of a module's GC types are equal no longer
  takes time exponential in how deeply their fields name earlier types.**
  Before, a valid module of a few kilobytes held instantiation for hours, past a
  `--timeout` or fuel limit set for the run, on every engine and from a `.cwasm`.

- **A component's `cabi_realloc` or post-return can no longer call a host
  function.** The Component Model forbids such a call; zwasm ran it while the
  host held its own memory across the call. It now traps. The check costs
  about 0.5 ns per host call.
  [GHSA-vjh7-pvr4-hq2x](https://github.com/zwasm/zwasm/security/advisories/GHSA-vjh7-pvr4-hq2x).

- **On the JIT, a `throw` or a `catch` of a tag with a `v128` parameter is
  declined.** The payload buffer carries 8-byte values, and the JIT moved a
  `v128` through it as if it were one: the catcher received 16 bytes that were
  not the thrown value, including host data, on x86_64 and arm64, the default
  engine, `--engine jit`, the C API and a `.cwasm`. A `.cwasm` compiled by an
  earlier build is refused at load by this release (#788): compile it again
  with `zwasm compile <file.wasm> -o <out.cwasm>`. One compiled by this release or
  later is not affected.
  [GHSA-fxm2-wjmf-rvcg](https://github.com/zwasm/zwasm/security/advisories/GHSA-fxm2-wjmf-rvcg).

- **The validator checks the reference a struct or array accessor takes
  against the instruction's type index.** `struct.get` / `struct.set`, the
  `array.get` / `array.set` family, `array.fill`, `array.copy` and
  `array.init_*` accepted a reference to any struct or array type, abstract
  ones included, and used their own type's layout on it.
  [GHSA-w8xm-g6x6-39jc](https://github.com/zwasm/zwasm/security/advisories/GHSA-w8xm-g6x6-39jc).

- **A garbage collection keeps GC objects that a table, an element segment, a
  global or a caught exception still holds.** The JIT and `.cwasm` freed any of
  those, the interpreter all but a global, so a later read could return another
  object's value. A payload caught by reference now stays until the instance
  ends, so heap use grows per such catch.
  [GHSA-j755-vpfv-cm4v](https://github.com/zwasm/zwasm/security/advisories/GHSA-j755-vpfv-cm4v).

- **On the interpreter, an exception thrown by a function imported from the
  instance that defines it is taken by the innermost handler on the call stack,
  as the specification requires.** Before, a function that called into another
  instance could resume after the call that threw; a handler around a
  `call_indirect` or `call_ref` of another instance's function was skipped; and
  a function's handler could take a throw from beyond its own tail call.

- **On the interpreter, a frame resumes on its own operands after a call into
  another instance ends in an error.** Before, the callee's values stayed on its
  instance's operand stack: a frame of that instance resuming below, after a
  caught exception, returned a wrong value or aborted the process, and repeated
  trapped calls left the instance refusing every call.
  [GHSA-cmp3-6xgr-jvrj](https://github.com/zwasm/zwasm/security/advisories/GHSA-cmp3-6xgr-jvrj).

- **On the interpreter, a loop of tail calls reuses one buffer for the
  callee's locals.** Before, every `return_call` allocated them again and the
  instance kept each allocation until it was freed; no memory limit covered
  them. Once an allocation failed, the process aborted where an
  `out_of_memory` trap was due.
  [GHSA-wm3c-h2wh-69gw](https://github.com/zwasm/zwasm/security/advisories/GHSA-wm3c-h2wh-69gw).

- **On the JIT, an instance whose instantiation fails after its start function
  ran is kept until its store is deleted, as the interpreter keeps it.**
  Before, it was freed at once, and calling one of its functions from an
  instance the start had handed it to could end the process.

- **A load, store, atomic or SIMD memory access whose memory index names no
  memory is refused at validation.** Before, such an invalid module was
  accepted; compiling it on the JIT aborted the process, or the access ran
  against memory 0.
  [GHSA-m6q9-28r2-5m2j](https://github.com/zwasm/zwasm/security/advisories/GHSA-m6q9-28r2-5m2j).

- **With a 64-bit memory, an access whose address plus static offset passes
  2^64 no longer aborts the process or reaches past the guest's memory.**
  Before, the released builds aborted on such an access in the interpreter and,
  on x86_64, in the JIT's atomic operations, and a ReleaseFast build let it read
  or write outside the guest's memory.
  [GHSA-8hj8-w3v5-vfgx](https://github.com/zwasm/zwasm/security/advisories/GHSA-8hj8-w3v5-vfgx).

- **On musl and other non-glibc Linux, the main thread of a process with many
  mappings keeps its stack bounds.** They were lost, so a garbage collection
  during JIT code freed GC objects a JIT frame still held, and deep recursion
  in JIT code ended the process on a fatal signal instead of trapping `call
  stack exhausted`. A collection that cannot find the bounds now frees nothing.
  [GHSA-4vfq-8p28-37j8](https://github.com/zwasm/zwasm/security/advisories/GHSA-4vfq-8p28-37j8).

- **On musl and other non-glibc Linux, a garbage collection that starts while
  JIT code on the main thread is close to its stack limit no longer ends the
  process on a fatal signal.** The collection read the main thread's stack
  bounds with a buffer larger than the stack room the JIT leaves, on every v2
  release (by reading the code). It now reads them once per thread, at JIT
  entry, with a small buffer.

- **`zwasm serve` frees the instances and memories of the component it
  rebuilds after a handler traps.** Before, each rebuild kept the old build's
  instances, their memories included, until the server stopped, so requests
  that made the handler trap grew the server's memory until it ended. Since
  2.11.0, where `serve` was added.

- **On Windows x86_64, the JIT declines a tail call with a `v128` argument.**
  `return_call`, `return_call_indirect` and `return_call_ref` to a function in
  the same module released the copy of the `v128` before the callee read it;
  with a small caller frame the process ended. Such a module now fails to
  instantiate with the reason, on the default engine, `--engine jit`, the
  C API and a `.cwasm`. Other targets are not affected.
  [GHSA-3w6v-vrm5-5hvf](https://github.com/zwasm/zwasm/security/advisories/GHSA-3w6v-vrm5-5hvf).

### Documentation

- **The Zig API reference says SemVer does not cover `Caller.rt`,
  `Memory.backing` or `Engine.c_engine`.** They exist for the library's own
  use, and any release may change or remove them or what is declared behind
  them, such as the fields of `runtime.Runtime`. A type a facade method takes
  or returns stays covered even where one of them also reaches it.

### Known limitations

- **`-Dengine` and `-Dwasi=none` do not change what is built** (#809, #810).
  A `-Dengine=interp` binary still carries the JIT and AOT code (`--engine jit`
  and `zwasm compile` work), and a `-Dwasi=none` binary still carries the WASI
  preview1 host; only the `--version` line differs. The README and
  `docs/development.md` now say so.

## [2.12.2] - 2026-12-04

### Fixed

- **A GC collection frees its temporary buffers when it returns.** Before, the
  list of object starts each collection built could stay in the arena behind
  the GC heap, so a GC guest held more host memory than its live heap needed:
  657 MB against 319 MB at peak for 8 million live objects on the JIT (x86_64
  Linux).

### Security

- **On arm64, importing another module's function with 518 or more `i32`
  parameters is refused at instantiation.** Before, instantiating the importing
  module aborted the process, whether or not it called the function. Measured
  through the C API on aarch64 Linux; x86_64 instantiated the same modules.

- **On the arm64 JIT, a function whose `i32` or `f32` parameter arrives on the
  stack more than 16 KiB above the frame is declined to the interpreter.**
  Before, the load of that parameter did not fit its encoding and the process
  aborted when the module was instantiated, on `--engine jit` and on the
  default engine. x86_64 was not affected.

- **On the JIT, `array.new` and `array.fill` of an `f32` or `f64` element now
  write the value they are given** (#783). Before, the JIT filled each element
  from a general register, which an `f32` / `f64` value — held in a
  floating-point register — never reaches, so the elements held other bits,
  which on x86_64 included host addresses or bits of them. This was reachable
  through `--engine jit`, the default engine, and the C API; the interpreter
  was unaffected.
  [GHSA-3vrq-86vg-4f72](https://github.com/zwasm/zwasm/security/advisories/GHSA-3vrq-86vg-4f72).

- **A GC allocation that reaches the heap's 4 GiB cap no longer aborts the
  process** (#787). The allocation that crossed the cap overflowed the heap's
  size arithmetic. It now fails like any other allocation the heap refuses: a
  trap while the guest runs, a failed instantiation in an initializer.

- **On the interpreter, a garbage collection marks a value only when it is the
  start of a GC object.** Before, an even integer in a local, an operand or a
  global that fell inside the GC heap was marked as a reference, which changed a
  field or a reference inside an object or aborted the process; a GC program
  with over 1 MiB of heap could get a wrong value.
  [GHSA-r97j-q8fv-gg5r](https://github.com/zwasm/zwasm/security/advisories/GHSA-r97j-q8fv-gg5r).

- **A garbage collection marks a chain of GC objects of any length without
  recursing on the native stack.** Before, the mark phase recursed once per
  object, so a linked list of about 90,000 structs overflowed an 8 MiB stack at
  the next collection and the process died on a fatal signal, on the
  interpreter and on the JIT.

- **On the JIT, a function that throws a tag with more than 16 parameters is
  declined to the interpreter**, which traps `unreachable` on such a throw
  rather than catching it (#781). Before, compiling the `throw` aborted the
  process, on x86_64 and arm64, on `--engine jit`, the default engine and the
  C API.

- **On the x86_64 JIT, a call's arguments, the frame reserved for them and the
  return buffer of a callee with three or more results follow one rule**.
  Before, a call passing a `v128` with more arguments than fit in registers could
  make it overlap a slot of the caller's frame (Linux) or another argument
  (Windows): bits the guest chose became an address or a reference, or a wrong
  value came back, on `--engine jit`, the default engine, the C API and a `.cwasm`.
  [GHSA-592x-9xmj-r4cg](https://github.com/zwasm/zwasm/security/advisories/GHSA-592x-9xmj-r4cg).

## [2.12.1] - 2026-11-20

### Added

- **Each release archive carries SLSA build provenance.** `gh attestation
  verify <archive> --repo zwasm/zwasm` confirms the archive was built by the
  release workflow from the tagged commit; `SHA256SUMS` alone could not tell a
  replaced archive from the original.

### Fixed

- **On the arm64 JIT, `br_on_null` to a loop branches exactly when its
  operand is null.** On the back edge of a loop with no params the branch
  was never taken without a fuel budget, and always taken with one (the call
  then ended in `out_of_fuel`): it tested a register the back-edge poll had
  just written. It now reads its condition first.

- **On the JIT, an `if` with no else whose then arm branches to the `if`'s
  own label gives its params when the condition is zero.** An `if` with no
  else behaves as one whose else arm is empty, so its params are its results,
  and a branch to its label carries the results. The JIT compiles the shape
  to that rule and gives what the interpreter gives.

### Security

- **On the JIT, a GC allocation that fails now traps `out_of_memory`** (#364).
  `array.new`, `array.new_default`, `array.new_fixed`, `struct.new` and
  `struct.new_default` checked the result on the interpreter but not the JIT,
  where a failed allocation (the GC heap's 4 GiB cap) returned a null reference.
  The JIT now traps there, and declines a v128-element `array.new`.
  [GHSA-pjxf-4q9v-jpwq](https://github.com/zwasm/zwasm/security/advisories/GHSA-pjxf-4q9v-jpwq).

- **On the arm64 JIT, a call's stack arguments, the frame reserved for them and
  the return buffer of a callee with three or more results follow one rule**
  (#425). On Apple targets the buffer was placed by an eight-bytes-per-scalar
  count while the frame reserved the four-byte-packed size; it now starts where
  the reserved argument region ends, on every arm64 target.
  [GHSA-493c-fvh2-2pv7](https://github.com/zwasm/zwasm/security/advisories/GHSA-493c-fvh2-2pv7).

- **`throw_ref` of a null `exnref` traps `null_reference` on the JIT, as on the
  interpreter** (#745). It raised an exception instead, which a `try_table`
  clause could catch and the run went on.
  [GHSA-wwr2-84fx-2j37](https://github.com/zwasm/zwasm/security/advisories/GHSA-wwr2-84fx-2j37).

- **On arm64, the JIT declines a function when a branch or a literal load in
  it cannot reach its target, and the interpreter runs the module.** Both
  reach 1 MiB, so this is a function with more than about 1 MiB of machine
  code; `--engine jit` reports the distance and the reach. A module is also
  declined when an entry wrapper is more than a call's 128 MiB from its
  function (`DisplacementOverflow`).
  [GHSA-9v38-4fvh-wjp6](https://github.com/zwasm/zwasm/security/advisories/GHSA-9v38-4fvh-wjp6).

- **A `try_table` catch clause whose label is the function's own label returns
  the delivered values — the tag's payload, and the exnref for a `_ref` clause —
  as the function's results, on the interpreter and on both JIT architectures.**
  Earlier neither engine reached the function's return path for it.

- **On the JIT, every path that reaches the end of an `if` delivers its own
  values to it**, when an arm ends in a terminator, when a `br_if` targets the
  `if`, and when the `if` has no else (#739). Before, a then-arm short of its
  results took its value from below the `if`, with no trap.
  [GHSA-grpg-98rp-93g7](https://github.com/zwasm/zwasm/security/advisories/GHSA-grpg-98rp-93g7).

- **On the JIT, the values an edge delivers to a merge are moved as one
  parallel assignment**, on x86_64 and arm64: at the end of a block or of an
  `if` arm, and on a branch to a block, an `if` or a loop. Each edge delivers
  its own values when they sit where another edge's values go.
  [GHSA-4wxj-2fwr-xxwq](https://github.com/zwasm/zwasm/security/advisories/GHSA-4wxj-2fwr-xxwq).

- **On the JIT, a block whose body ends in `unreachable` before producing its
  result traps as the interpreter does** (#399). Before, in a function that
  computed nothing else, reading that result indexed an empty table and the
  process aborted, on `--engine jit` and on the default engine.
  [GHSA-pxpg-mx84-x9c9](https://github.com/zwasm/zwasm/security/advisories/GHSA-pxpg-mx84-x9c9).

### Documentation

- **`SECURITY.md` states what a small group of maintainers can keep doing**
  (ADR-0237). A sandbox, isolation or grant breach is released within 30 days
  of its fix being ready (14 if it was reported from outside), at most one
  security release every two weeks. An advisory is published for those and
  for any report from outside; other security fixes are listed under
  Security here.

### Known limitations

- **The `wasi:http` host holds every request and response body whole in host
  memory** (#761). `--max-memory` and the memory-pages limit cap a guest's
  linear memory, not this: a guest that makes or serves an HTTP exchange, or
  the peer of its request, chooses the size of a host allocation. Bound the
  process's memory from outside when such a guest is not trusted.

## [2.12.0] - 2026-11-15

### Changed

- **zwasm is built and tested with Zig 0.17.1** (#727). Zig 0.17.0 still
  builds the package and does not refuse its `minimum_zig_version` of 0.17.1,
  but CI no longer runs it.

### Fixed

- **A `wasi:http` request goes out with only the guest's headers, `host` and
  its framing** (#711). The host added `user-agent`, `accept-encoding` and
  `connection: keep-alive` the guest did not set, and a guest that set
  `user-agent` or `accept-encoding` itself sent that header twice.

- **A `wasi:http` 0.3 handler that awaits the future `response.new` returns
  completes** (#734). Nothing resolved it, so the handler failed with
  `AsyncDeadlock` and `zwasm serve` answered 500. It now resolves `ok` once the
  host has the whole response or the response is dropped, and with what the
  guest writes to `res` when the guest passes its own response to `consume-body`.

- **A `wasi:http` response with a `content-encoding` std's HTTP client does not
  decode no longer stops the call** (#738). A zstd or compress response failed
  only after the peer closed the connection; it now reaches the guest undecoded.
  A br response fails at once with `HTTP-response-content-coding`, and any head
  the client cannot parse closes the connection rather than waiting on it.

### Security

- **On the JIT, a catch clause whose label is a `loop` branches to the loop's
  header, as `br` to that label does** (#369).
  [GHSA-3983-xv7h-r8vx](https://github.com/zwasm/zwasm/security/advisories/GHSA-3983-xv7h-r8vx).

- **The validator types each operand of a GC constructor in a constant
  expression, and each element segment item, against the type its position
  requires** (#430, #285). A module whose operand or item does not fit, as
  the spec's constant-expression typing and `check_elem` require, is rejected.
  [GHSA-rg2g-8x8j-3pm9](https://github.com/zwasm/zwasm/security/advisories/GHSA-rg2g-8x8j-3pm9).

- **A constant expression's value has all 16 bytes defined, so `zwasm compile`
  gives the same `.cwasm` bytes for the same module.** Above the value's own
  bytes the slot is zero, for globals, tables and element items on both engines.
  [GHSA-gj6g-62gx-5cwf](https://github.com/zwasm/zwasm/security/advisories/GHSA-gj6g-62gx-5cwf).

- **The validator checks the reference operand of `throw_ref`, `ref.test`,
  `ref.cast`, `array.len`, `br_on_cast` and `i31.get` against its spec type**
  (#322): `exnref`, the cast target's hierarchy, `arrayref`, `rt1` and
  `i31ref`. A module whose operand is outside it is rejected.
  [GHSA-fv27-pjx7-p4m3](https://github.com/zwasm/zwasm/security/advisories/GHSA-fv27-pjx7-p4m3).

- **A WASI path is resolved one component at a time and stays beneath its
  preopen.** A path that leaves it, as text or through a symlink, is refused
  (`notcapable` on 0.1, `not-permitted` on 0.2 and 0.3), and a new symlink's
  target is checked from the directory the link lands in.
  [GHSA-vh35-jrc2-qj4q](https://github.com/zwasm/zwasm/security/advisories/GHSA-vh35-jrc2-qj4q).

### Documentation

- **`SECURITY.md` says when a security fix is released.** A sandbox,
  isolation or grant breach, or memory unsafety in the host, gets a release
  of its own. A host process that stops cleanly, or a limit that does not
  hold, rides the next release, at most 30 days after the fix reaches `main`.

### Known limitations

- **`--timeout` and `Instance.interrupt` do not stop a guest inside a host call
  that blocks** (#732). A preview1 `fd_read` of a silent stdin outlasts them; a
  preview1 `poll_oneoff` clock wait is interrupted. A WASI 0.2 / 0.3 clock wait
  and a 0.2 socket read outlast them too (#730).

## [2.11.1] - 2026-11-12

### Fixed

- **`zig build` configures on a tree without `test/`, so zwasm builds as a
  package again** (#724). 2.11.0's `build.zig` walked a test corpus on every
  build and panicked when it was missing, which is the tree a Zig dependency
  or a vendored copy holds. 2.10.0 was not affected.

## [2.11.0] - 2026-11-11

### Added

- **`zwasm serve` runs a WASI 0.3 `wasi:http/service` component as an
  HTTP/1.1 server** (#688). One instance, one request at a time; `--addr`
  (default `127.0.0.1:8080`, port 0 picks a free one); prints
  `Serving HTTP on http://…` to stderr. The 0.2 `incoming-handler` half is
  still not served.

### Fixed

- **A WASI 0.1 `poll_oneoff` clock subscription with an unknown `clock_id`
  fails with `inval` on the relative path too** (#311). Before, an id that is
  none of the four `clockid` values was checked only when `ABSTIME` was set,
  and a relative subscription with it became a plain timer.

- **A WASI 0.2 guest's filesystem error for a path outside the preopen is
  `not-permitted`, as the spec and wasmtime give it** (#462). That and seven
  other conditions (`deadlock`, `quota`, `no-lock`, `not-recoverable`,
  `no-tty`, `no-such-device`, `text-file-busy`) read as `io` before.

- **The interpreter's speed no longer moves with code laid out around it**
  (#548). The dispatch loop and every handler sit in one link section; a
  change elsewhere in the binary used to shift them by up to 12%.

- **A trap the guest's `cabi_realloc` or a resource destructor raises reaches
  the embedder as that trap** (#550). Before, both reported `HostTrap`, the
  name for a host-side failure.

- **`wasi:http` fields refuse the forbidden field names** (#698). `set`,
  `append`, `from-list`, `delete` and `get-and-delete` answer `forbidden` for
  `connection`, `host`, `transfer-encoding` and the six others wasmtime
  refuses, in any casing; before, any syntactically valid name went through.

- **`wasi:http` `set-path-with-query` refuses a path that is not
  origin-form** (#699). A value must be empty or start with `/` or `?`;
  before, `a/b/c` or `http://other.example/x` was accepted and then spliced
  onto the request's authority.

- **A WASI 0.3 request's `sent` future resolves, so a guest that awaits it
  no longer deadlocks** (#703). The host minted it and never wrote it; now
  it resolves with the send's outcome (`ok`, or the `error-code`
  `client.send` returned), and `ok` when the request is dropped unsent, as
  wasmtime does.

- **A WASI 0.3 response's trailer section reaches the guest** (#704). The
  trailers future `consume-body` hands out always resolved `ok(none)`; it
  now resolves `ok(some(fields))` with the trailers a chunked response
  carried.

- **A WASI 0.3 request sends the trailers its future resolves to** (#705).
  The host dropped the request's trailers future at `client.send`, so the
  guest's write never completed and the instance deadlocked. Now
  `ok(some)` sends the body chunked with that trailer section, and `err`
  aborts the request: `client.send` returns the guest's error.

- **An interpreter call chain deeper than 256 no longer traps
  `CallStackExhausted` while the host stack has room** (#638). Frames past
  256 go into heap chunks; the cap is `Runtime.max_frame_depth` (16384),
  and the native-stack check still traps runaway recursion first.

- **A component built with the preview1 adapter (Go, TinyGo, C) links and
  runs** (#634). It failed with `UnknownImport`: the adapter's `env::memory`
  and three WASI 0.2 rows it imports (`filesystem-error-code`, the 0.2 clock
  `resolution`s) were not served.

### Security

- **On the JIT, a value a block carries out through `br_on_null`,
  `br_on_non_null`, `br_on_cast` or `br_on_cast_fail` keeps its register
  until it is used** (#400). Before, a call in between could take the
  register, and a module could make the JIT read or write outside the GC
  heap through a reference of its choosing. The interpreter was not affected.
  [GHSA-4p74-j99r-p339](https://github.com/zwasm/zwasm/security/advisories/GHSA-4p74-j99r-p339).

- **A `wasi:http` request answered with a 3xx returns that response to the
  guest** (#711). Before, the host followed up to three redirects itself, and
  a redirect to an `https://` URL stopped the host process. Now the guest
  receives the 3xx with its `location` header and body, and the host sends no
  further request, as wasmtime does. Both 0.2 and 0.3.
  [GHSA-hqq2-pc6j-fjq9](https://github.com/zwasm/zwasm/security/advisories/GHSA-hqq2-pc6j-fjq9).

- **A `wasi:http` client request is sent only when its scheme is `http`.**
  Before, the 0.3 client sent a request whose scheme was `https`, another
  scheme or unset as plain `http://`, and the 0.2 client did so for an unset
  scheme. Now 0.3 fails with `HTTP-protocol-error` and 0.2's `handle` refuses
  with `HTTP-request-URI-invalid`. The client does not speak `https` yet.
  [GHSA-7h6h-97q3-p224](https://github.com/zwasm/zwasm/security/advisories/GHSA-7h6h-97q3-p224).

### Documentation

- **The threat model covers `zwasm serve`.** A peer that connects to its
  listener is untrusted, and a host crash it causes is a breach of goal 2;
  the listener has no TLS or authentication, and its availability is not a
  security goal.

## [2.10.0] - 2026-11-08

### Added

- **A `wasm32-wasip2` guest that makes HTTP requests runs** (#564). The
  `wasi:http/types@0.2.x` client resources and `outgoing-handler.handle` are
  served behind `--allow-network` (2.9 refused the component with
  `UnsupportedWasiImport`). Only the `http` scheme is sent; the server half
  (`incoming-handler`) is not served.

### Changed

- **zwasm runs WASI 0.3 async components by default** (#673). `zwasm run` on a
  `wasm32-wasip3` component no longer needs a `-Dwasi=p3` build (2.9 exited 1).
  `-Dwasi=p2` is the opt-out; `zig build test-wasi-p3` is now `test-wasi-p2`,
  its unit suite. The ReleaseSafe binary grows 0.68 MB stripped on x86_64
  Linux, mostly the HTTP/TLS client the 0.3 outgoing handler reaches.

### Fixed

- **A table exported by one instance and imported by another no longer grows
  on either side** (#449). Before, a grow reallocated the buffer both read and
  left the other instance reading freed memory; now `table.grow` returns `-1`
  and `wasm_table_grow` returns `false`, as for an imported `wasm_table_new`
  table. `Linker.defineTable` by value declines on the importer's side only.

- **A component using the Component Model features WASI 0.3.1 adopted decodes
  and runs** (#611, #612). A `map<K, V>` type is accepted, its key and value
  validated as the spec says, and crosses the canonical ABI as
  `list<tuple<K, V>>`; the `implements` / `version-suffix` / `external-id`
  attributes on an import or export name are read and ignored, as type checking
  ignores them.

- **`zwasm run` on a component runs its `wasi:cli/run` export by name, and
  `--invoke` reaches a component** (#622). It ran the first lifted export (on
  `-Dwasi=p2`, even an async-only one) and dropped `--invoke`. Without one,
  the component is refused with its exports listed. `--invoke NAME=args` takes
  WIT scalar, char and string args.

- **`invokeTyped` calls a single-module component that has no memory** (#676).
  A component lifting only scalar signatures needs none, but the call failed
  with `NoMemory` before it reached the guest.

- **The JIT runs `memory.init`, `table.init`, `data.drop` and `elem.drop` on
  any segment index** (#659). It declined data index 2048, elem index 1024
  and, on arm64, drop index 4096, caps that only the arm64 immediate encoding
  needed, so `--engine jit` and `zwasm compile` failed with `UnsupportedOp`.

- **On the interpreter, an element segment can read an imported global** (#662,
  #282). A `global.get` item of an imported funcref global, or an active
  offset that reads an imported global, made instantiation fail.

- **`wasm_module_imports` and `wasm_module_exports` list a memory64 memory
  whose minimum does not fit `u32`** (#670). The import list came back empty
  and `zwasm_module_imports_ex` returned `false`; the minimum now reports as
  `0xffffffff`, as a table64 bound already did, since `wasm_limits_t` is `u32`.

- **`zwasm run` on a component with a sync `wasi:cli/run` next to an async
  export runs `run`** (#677). It ran the first async-lifted export instead. The
  entry is `wasi:cli/run#run` by name, the highest generation first, else a
  top-level `run` typed `func()` or `func() -> result`, each driven sync or
  async as it is lifted.

### Security

- **On the interpreter, an active element segment whose table64 offset lies
  past the table is refused** (#685). Before, an offset near 2^64 overflowed
  the range check and the host process stopped.
  [GHSA-ph9p-gw3q-7chp](https://github.com/zwasm/zwasm/security/advisories/GHSA-ph9p-gw3q-7chp).

- **A component that nests types, declarations or components past zwasm's
  caps, or chains func re-exports, is refused or resolved** (#682). Before, the
  host process stopped. A type nests at most 100 levels, and a binary holds at
  most 1000 nested components.
  [GHSA-j6hh-4gp6-h45c](https://github.com/zwasm/zwasm/security/advisories/GHSA-j6hh-4gp6-h45c).

### Known limitations

- **WASI 0.2 and 0.3 `open-at` ignores the requested descriptor-flags and
  opens every file read-write** (#254), so a host file the process may read
  but not write cannot be opened.

## [2.9.0] - 2026-10-31

### Changed

- **zwasm builds with Zig 0.17.0, and only 0.17.0** (#624). An embedder that
  depends on the Zig package moves to 0.17.0 with this release; 0.16.0 remains
  the Zig for 2.8.x (ADR-0235).

- **`zwasm --version` spells the build mode as Zig 0.17 does** (#624):
  `mode: safe` / `fast` / `small` / `debug` where 2.8 printed `ReleaseSafe` /
  `ReleaseFast` / `ReleaseSmall` / `Debug`. The bench's `engine_build_mode`
  and `runner_build_mode` fields change the same way.

- **Interpreter calls are faster** (#624). Against 0.16.0 on one host, the
  shootout `fib2` fixture takes 67% less time on the interpreter, `ctype` 48%
  and `ratelimit` 19%.

### Fixed

- **On the interpreter, `nearest` rounds ties to even and quiets a signalling
  NaN, and `min` / `max` return `-0` / `+0` for a pair of zeros** (#655). They
  rounded ties away from zero, could return the signalling NaN, and took the
  zero's sign from operand order. The Wasm 2.0 value-assert corpus now also
  runs on the interpreter in `test-all`.

- **A component built with the preview1 adapter (a Go reactor, for one)
  places lowered results through the lower's own realloc** (#639). It used
  `cabi_realloc`, and the adapter asserted. Lowers naming two different
  reallocs now fail the build with `UnsupportedLowerRealloc`.

### Known limitations

- **The JIT declines `memory.init` on a data segment index of 2048 or more,
  and `table.init` on an element segment index of 1024 or more** (#659).
  `--engine jit` and `zwasm compile` fail with `UnsupportedOp`; the
  interpreter runs the module, so `--engine interp` is the workaround.

- **A `.cwasm` does not record which zwasm build produced it** (#665).
  `zwasm run x.cwasm` accepts any artifact whose format version and arch
  match and reads the runtime at the producing build's layout. Load a `.cwasm`
  only into the binary that compiled it; the `--cache` directory is keyed by
  version, so only development builds sharing one are exposed.

## [2.8.1] - 2026-10-29

### Security

- **On the interpreter, a trapping float-to-int truncation of exactly 2^31,
  2^32, 2^63 or 2^64 traps** (#656). It traps `integer overflow`, as the JIT
  does; before, the host process stopped.
  [GHSA-xcf3-8ww5-fwxh](https://github.com/zwasm/zwasm/security/advisories/GHSA-xcf3-8ww5-fwxh).

## [2.8.0] - 2026-10-28

### Changed

- **A component reaches the host's network only when granted.** `zwasm run`
  takes `--allow-network`, the Zig API `Host.allow_network`; both are off by
  default. Without the grant, WASI 0.2 and 0.3 sockets, 0.3 name lookup and
  0.3 outbound HTTP answer `access-denied`, in the default build too.

- **The x86_64 JIT allocates eight general-purpose registers** (#503). The pool
  was the four callee-saved registers; RSI, RDI, R8 and R9 join it, since every
  value live across a call already goes to a slot (ADR-0060), call arguments now
  move in parallel, and the handlers that write argument registers are fenced
  (ADR-0077). The bench's shootout fixtures run 23–25% faster on the JIT and AOT
  (geomean), and a 200k-row sqlite insert + index 8.5% faster.

- **`zwasm --version` names the build mode** (#307). The line gains a `mode:`
  field carrying the optimize mode the binary was built at
  (`zwasm v2.7.0 (wasm: v3_0, wasi: p2, engine: both, mode: ReleaseSafe)`), so
  a bug report and a harness driving the CLI can both tell a Debug build from
  a release one without knowing how it was produced.

### Added

- **A WASI 0.3.2 component binds** — the WASI 0.3.1 and 0.3.2 releases change
  only the package version strings; `test-all` now carries a component bound
  to the 0.3.2 names.

- **A WASI command compiled once runs many times: `cli.run_prepared.PreparedWasi`.**
  `runWasmCapturedFull` validates, JIT-compiles and instantiates on every call,
  which for a Go wasip1 guest (5-12 MB) is seconds of compile per run.
  `PreparedWasi.init` validates and compiles once; each `run` gets a fresh
  store, WASI host and instance with its own argv, stdio, preopens, env and
  limits, and returns the exit code the cold path would, a trap included.

- **`wasm_trap_origin` and `wasm_trap_trace` name where an interpreter trap
  happened** (#498). The origin is the frame that trapped and the trace every
  frame the trap unwound, innermost first, across instances, each with its
  function index and its offsets in the module and the function. Both were
  empty on every trap; they stay empty on the JIT and for an exception no
  frame caught.

- **`Instance.wasiExitCode`** — the Zig facade's counterpart to
  `zwasm_store_wasi_exit_code` (#490). After an `invoke` that a preview1
  `proc_exit` ended with `error.ProcExit`, it returns the guest's code; like the
  C surface since #341, the status describes that call alone.

- **`zwasm_module_imports_ex`** — `wasm_module_imports` with a verdict (#475).
  `wasm.h` returns `void`, so the stock call answers an allocation failure
  mid-build with a short vector, which reads exactly like a module with fewer
  imports. The `_ex` sibling returns `true` only when `out` holds every import,
  signatures included, and on `false` leaves `out` empty with nothing leaked —
  never a partial answer. The stock call is now that same walk with the verdict
  discarded.

### Fixed

- **A ReleaseSafe build hashes the linear memory at a host call only when
  `ZWASM_DEBUG=mem.cksum` asks** (#649). It hashed it on every WASI host call,
  so the released binaries ran llama2.c on the JIT at 9.5 tok/s, a quarter of
  ReleaseFast's 36.8; they now run it at 36.8.

- **A failed 0.3 outbound HTTP exchange answers `internal-error`** (#643). The
  host wrote ordinal 37, which is `configuration-error`, so the guest read a
  misconfigured host where the exchange had failed.

- **On x86_64-windows the JIT refuses a host call with one float param and
  three results** (#618), as on the other targets. The param was passed in a
  general-purpose register, so the function read a register nothing wrote.

- **A JIT function with register-homed locals gives its float values every FP
  register** (#600). The homes held the FP registers of the same slot ids, so
  with four homes an x86_64 function had two XMM registers. llama2.c's scalar
  build runs 2.3× faster on the JIT and the shootout `heapsort` fixture 14%.

- **`--timeout` fires while the guest sleeps in `poll_oneoff`** (#598). The
  clock wait slept in one call and read no interrupt flag, so a 5 s sleep under
  `--timeout 500` ran 5 s and could exit 0. It now traps `interrupted` within
  10 ms of the flag, also for `Instance.interrupt` and `zwasm_instance_interrupt`.

- **The interpreter refuses a module holding an op it does not execute, at
  instantiation** (#597). A SIMD op trapped as the guest's own `unreachable`,
  and the default engine sent a SIMD module the JIT declined there. The failure
  now names the op, and under the default engine the JIT's reason too.

- **A v128 `select` whose second operand spills compiles** (#596). Both JIT
  backends read that operand only from a register, so seven v128 values live
  at one select (more on aarch64) declined the module on the JIT and in AOT.

- **A 0.2 `descriptor.write` or file output-stream write completes or fails**
  (#617). A short write was reported as the whole list written.

- **A 0.2 or 0.3 `append-via-stream` writes at the file's end as of each
  write** (#617, #627). It wrote at the size read when the stream was opened,
  so a second append stream on the file, or a write through another
  descriptor, was overwritten.

- **A WASI 0.2 clock pollable is ready at its deadline** (#621).
  `subscribe-duration` and `subscribe-instant` dropped their argument and
  returned an always-ready pollable, so a guest's sleep returned at once: a
  50 ms `subscribe-duration` then `poll` took 0.16 ms, where wasmtime takes
  54.62 ms.

- **On x86_64 Windows, a JIT function with more than two results reads its
  float params from the registers the caller wrote** (#607). It read each one
  from the XMM one position early, so the param held whatever that register
  held, with no trap.

- **Loading a `.cwasm` no longer costs call relocs × functions** (#613). The
  loader found each reloc's function by scanning the function table from the
  first; it now binary-searches it. The artifact is unchanged; esbuild's (8,565
  functions, 97,064 relocs) loads in 150 ms instead of 369 ms.

- **The JIT merges a v128 `if` or `block` result as a vector** (#605). It
  took the 16-byte move from shape tags that a second walk of the function
  numbered: a call's results and `struct.new` counted as no push, a
  `try_table` catch's values were missed, and a v128 `select`, `global.get`,
  call result or relaxed-SIMD op was tagged scalar, so the vector went through
  a scalar register. The tags now come from the classes liveness records,
  which also give those values 16-byte spill cells.

- **A caught exception's f32 or f64 payload reaches the catch's target block
  intact on the JIT** (#602, #378). `throw` stored each tag param from a
  general-purpose register and the landing pad loaded it back into one,
  whatever its type, so a float payload came out as whatever the FP register
  held, with no trap. The 8 float `try_table` directives of the
  exception-handling spec corpus now pass on the JIT lane.

- **The JIT merges an `if` or `block` result in its own register class**
  (#601). The merge move took the class of a neighbouring value after a void or
  multi-result call, `table.fill` or `atomic.fence`, called an f32 `call`,
  `global.get` or `select` result an integer, and missed the values a
  `try_table` catch hands its target block, so the function returned a stale
  register with exit 0. The class now comes from liveness, which numbers the
  values in the first place. A v128 result still takes the 16-byte move from
  the shape tags, which miscount after a call or a catch (#605).

- **`zwasm compile` writes only what `zwasm run` reads** (#530). `run` read
  64 MiB and `compile` wrote any size, so a 150 MB artifact compiled with exit
  0 and failed to run as `StreamTooLong`. `compile`, `run` and the cache share
  one 256 MiB cap, which raises `run`'s `.wasm` limit too; a refusal names it.

- **A `.cwasm` of a module with no functions loads** (#432). The loader
  required a type section, which such a module need not have, so `zwasm run`
  failed with `MissingTypeSection` where the `.wasm` reports the missing entry.

- **An unknown `zwasm run` option is a usage error** (#236). It was taken as
  the module path and reported as a file that cannot be read, with exit 1; it
  now exits 2 and names the option. An option whose value starts with `-` is a
  usage error too, and `--` ends the options.

- **`zwasm --help` says `run`'s options go before the module path** (#232).
  Everything after the path is the guest's argv, as on wasmtime.

- **A host callback whose argument or result buffer cannot be allocated
  reports out of memory** (#337). The interpreter trapped as if the guest had
  run `unreachable`; `zwasm_trap_kind` now answers `ZWASM_TRAP_OUT_OF_MEMORY`
  (10), not `ZWASM_TRAP_UNREACHABLE` (1).

- **An out-of-bounds access in an embedder's first multi-result call traps
  instead of killing the process** (#302). The JIT entry that multi-result
  exports, and argument lists with no dedicated helper, go through never
  armed the fault handler, so when it made a process's first JIT call, an
  access the guard page catches (ADR-0202 D4) died by SIGSEGV. The CLI
  installs a handler at startup and was not affected.

- **A funcref the host reads back calls its own instance's function** (#566).
  Read from another instance's table or global, returned by its function or
  handed to a host callback, `wasm_ref_as_func` resolved the funcref against
  that instance, so the call ran whichever of its functions shared the index,
  with no trap. A funcref also keeps working after `wasm_instance_delete` of a
  JIT-backed instance, as an interpreter one's already did.

- **A captured run closes the `--dir` directories it opened** (#573). An
  embedder calling `runWasmCapturedFull`, or the JIT or component runner,
  repeatedly lost one file descriptor per `--dir` per run, a failed run
  included, until it reached the process limit. A directory that cannot be
  opened is now reported at instantiation, by its path.

- **Compiling a call-heavy function on the x86_64 JIT no longer costs calls ×
  instructions** (#557). Every return path — and every call site emits one for
  its trap exit — rebuilt the register-homing plan by scanning the whole
  function; it now takes the plan the emitter already built. The generated
  code is byte-identical; compiling sqlite takes 142 ms instead of 172 ms.

- **Deep recursion through a large frame traps as `stack_overflow` on the
  JIT** (#495). A function whose frame exceeded the stack guard headroom
  (16 KiB on Linux and macOS) passed the prologue's stack probe and took the
  host down with a fatal signal. The probe now accounts for the frame, so it
  traps like the interpreter.

- **A spilled v128 value moves to and from a local whole** (#558).
  On x86_64, `local.get`, `local.set` and `local.tee` of a v128 local moved 8 of
  its 16 bytes through a spilled vreg, so with more than six v128 values live,
  lanes 2 and 3 came back as garbage or 0.

- **A v128 spill on x86_64 stays inside its own slot** (#559). The
  slot address named the low edge of an 8-byte cell, so a 16-byte store reached
  8 bytes into the slot above: a scalar spilled just before a v128 value read
  back the v128's upper lanes.

- **A v128 `select` whose result spills returns the selected value**
  (#560). The x86_64 handler staged the spilled result through the
  register it also used as scratch, so the result was 0.

- **The JIT runs on aarch64-linux** (#547). The executable-memory layer had no
  branch for it, so every JIT compile there returned `NotImplemented`: the
  default engine fell back to the interpreter, and `--engine jit` and a JIT
  instance from the C API failed. It now maps code read-write-execute as on
  x86_64-linux, and syncs the instruction cache on every publish, which aarch64
  does not do on its own.

- **The interpreter's dispatch loop and handler table no longer move with
  unrelated code** (#541). The interpreter's speed moved by up to 13% with where
  `run`'s loop fell against a 64-byte boundary, and by 11% with where the
  dispatch table fell within a page, both set by whatever else was in the
  binary. The loop is now a `noinline` function aligned to 64 bytes and the
  table is page-aligned; on x86_64-linux this measures about 1% faster.

- **On the interpreter, `return_call_indirect` and `return_call_ref` route a
  host or foreign callee like their non-tail forms** (#517). They ran another
  instance's function on the caller's globals, memories and tables, and trapped
  on a host import; they now take the same two arms `call_indirect` and
  `call_ref` do.

- **A component guest's bad handle traps as `Unreachable` and its bad pointer
  as the memory trap, whichever trampoline caught it** (#535). The name was
  chosen per call site: the async builtins mapped a handle that does not exist,
  or a drop or cancel out of order, to `Unreachable` and an out-of-bounds buffer
  with them, while the synchronous preview2 and preview3 trampolines let both
  fall to `HostTrap`, whose contract is that nothing in the guest faulted. One
  rule now runs at the trampoline boundary for every component host function:
  a name the handle tables return is a guest fault and traps as `Unreachable`;
  a buffer past the end of memory keeps the accessor's `OutOfBoundsLoad` or
  `OutOfBoundsStore`; a host-side failure stays `HostTrap`. A host function an
  embedder registers on the facade is not mapped.

- **A host function's error that is not a trap traps as `HostTrap`, instead of
  aborting the process** (#519). A Zig-facade host fn (`Linker.defineFunc`,
  `defineFuncCtx`, `defineFuncRaw`) that returned a name outside the trap set —
  an embedder's own error — reached the facade's error map, which has no arm
  for it, and panicked. A trap name or `ProcExit` still passes through; any
  other now ends the call with `HostTrap`, as a C callback's trap does. `poll`
  given a handle that is not a pollable traps too, as `ready` and `block` do,
  instead of counting it ready.

- **A function nested deeper than 1024 blocks lowers on every engine** (#520).
  The lowerer kept its own copy of the control-stack cap at 1024 while the
  validator admits 4096 (ADR-0165), so esbuild (depth 3232) validated and then
  failed to instantiate; the lowerer now sources the validator's constant.

- **A component's stdin pollable waits for a byte** (#512). Since #508 a
  component reads stdin on demand, but the pollable `input-stream.subscribe`
  minted still answered ready at once, so a guest that polls before reading
  spun until the first byte. It now waits the way a socket's does: `ready`,
  `block` and `poll` answer from the host fd.

- **A host function in an import slot binds only when its type matches the
  import's, on both engines** (#514). A `wasm_func_new` callback bound to a
  func import with no type compare, so a mistyped callback was called with the
  import's signature. It is now held to the rule a cross-module export is, and
  a mismatch fails the instantiation like any other import kind.

- **A `wasi_snapshot_preview1` import binds the extern the embedder supplies,
  on both engines** (#488). The interpreter served every such import from the
  store's WASI host and never read the slot; the JIT read it only for fields
  its dispatch does not implement. A NULL slot is still the host's.

- **A Linker entry under `wasi_snapshot_preview1` binds before the WASI host**
  (#504). `Linker.instantiate` served every such import from `defineWasi`'s
  host, so a `defineFunc` stub of a WASI call was never bound, and failed
  `UnknownImport` with no host. `zwasm run` hit the same on a component whose
  `with` arg satisfies a core module's preview1 imports, the shape wit-component's
  preview1 adapter produces. The host now serves only a name with no entry.

- **A component reads the process stdin on demand, a terminal included**
  (#508). The component host served fd 0 from a byte slice only, so the CLI
  read a piped stdin to EOF before the guest ran, capped at 64 MiB, and handed
  a terminal stdin over as EOF. Every surface that serves fd 0 (preview1
  `fd_read`, the preview2 `input-stream`, the preview3 stream source) now
  reads through one function, which inherits the host's stdin one read at a
  time; the up-front read and its cap are gone. `input-stream.read` answers
  an empty list while nothing is queued, as it may not wait.

- **A component on a real terminal sees one** (#507). `get-terminal-stdin`,
  `-stdout` and `-stderr` answered `none` whatever the host fd was, and the
  preview1 adapter every wasip2 toolchain links derives the stdio filetype,
  hence `isatty`, from that answer alone. Each now answers `some` when the
  host's stdio fd is a tty, by the predicate the preview1 filetype uses since
  #494, and `none` otherwise: wasmtime's answer.

- **Host callbacks re-exported by JIT-backed modules can be imported on
  JIT and AUTO** (#437). Importer instantiation no longer returns NULL for
  these callbacks. The JIT resolves them through the re-exporting instance's
  dispatch entry and runtime.

- **A guest on a piped or redirected stdin no longer sees a tty** (#494).
  `fd_fdstat_get` and `fd_filestat_get` answered `character_device` for fds
  0 / 1 / 2 whatever the host fd was, which wasi-libc's `isatty` reads as a
  terminal, so sqlite3's WASI build printed its banner and prompt on batch
  input. A stdio fd is now `character_device` only when the host fd is one,
  and `unknown` otherwise: wasmtime's answer.

- **A preview1 `proc_exit` no longer takes the embedder down through the Zig
  facade** (#490). The interpreter's thunk unwound under a second error name
  that `Instance.invoke` did not know, so it panicked; both engine arms now
  return `error.ProcExit`, the name the component exit paths already used.

- **A function with 65,535 or more vregs no longer takes the process down on
  the JIT** (#487). The buffer-size arithmetic ran in the cap's `u16` and
  wrapped one step before `SlotOverflow` could decline; it runs in `usize`, so
  such a function compiles when few of its values are live at once, and
  declines when they are not.

- **A tag export is listed at its position** (#478). The parser dropped a
  tag export on decode, so `wasm_module_exports`, the Zig facade's
  `Module.exports` and every other reader of the decoded list never saw it,
  and the JIT re-scanned the raw section to find one. A tag export is now
  decoded like the other four kinds: `wasm_module_exports` reports it with
  kind `WASM_EXTERN_TAG` and the tag's signature, and an out-of-range tag
  export index is rejected like the others. A tag has no `wasm_extern_t` yet,
  so `wasm_instance_exports` still omits it (#479).

- **A signature that cannot be allocated is not reported as a different
  signature** (#475). `buildValTypeVec` turned three distinct allocation
  failures into ordinary-looking results: an empty vector (read as a shorter
  parameter or result list), a vector holding a null element (read as `i32`,
  because that is what `wasm_valtype_kind` answers for NULL), and an empty
  vector that also leaked every valtype already built. `wasm_module_imports`,
  `wasm_module_exports`, `wasm_extern_type` and `wasm_func_type` all published
  the wrong signature as a good one. They now report no type at all, which each
  of them already had a way to say.

- **`wasm_module_imports` lists a tag import at its position** (#475). A tag
  import was dropped from the vector, so an embedder that walked the result
  positionally bound every later import to the wrong declaration — and the
  count alone gave no sign of it. The externtype is now a `WASM_EXTERN_TAG`
  whose `wasm_externtype_as_tagtype` yields the tag's parameter signature; the
  `tagtype` family `wasm.h` declares has been implemented since before the
  comment that called it absent.

- **A component exporting two or more interfaces exposes all of them.**
  wit-component lays interface exports out as definition, export, definition,
  export; an instance-sort `export` mints an instance index but defines nothing,
  and resolving an index by COUNTING the non-import origins below it landed one
  past the end from the second interface on. `exportedFuncs` silently dropped
  the second interface and `invokeTyped` answered ExportNotResolved for it, on
  both the single-module and the WASI-P2 graph path. Each instance origin now
  records the construct that minted it: an `import` carries its interface name,
  and `local`, `alias` and `re_export` carry the index of the entry that minted
  them. A re-export resolves to the earlier instance it names. D-527 made an
  export mint an index in both the func and the instance space, but only the
  func-side resolver learned to follow a re-export to its definition; this is
  the instance-side twin.

- **A composed graph can reach a child through the child's instance export.**
  The graph's provider lookup (a child's import satisfied by another child's
  func) and export lookup (an outer func export aliasing a child's func)
  counted origins too, so a `with` arg or outer export that aliased a func
  through an exported child instance resolved to no child.

- **An imported instance that the component re-exports still resolves as that
  import.** A func or type aliased through the re-export (`(import "wasi:cli/…"
  (instance))`, `(export "…" (instance 0))`, then `alias export` on the
  re-export) now classifies as the WASI import it is and types against the
  import's instance-type decls. Before, the lowering host answered null and the
  type bridge `UnsupportedType`.

- **A rust-std `wasm32-wasip2` component that touches the filesystem now
  instantiates.** wasi-libc fills `st_ino` / `d_ino` from
  `wasi:filesystem/types@0.2` `[method]descriptor.metadata-hash-at` (stat,
  readdir) and `metadata-hash` (fstat), so `fs::metadata`, `File::metadata`
  and `fs::read_dir` all import both. The 0.2 adapter table had a row for
  `metadata-hash` (an err(unsupported) stub) and none for `metadata-hash-at`,
  so the whole world failed to LINK with `UnsupportedWasiImport` before a
  single guest instruction ran; a `println!`-only guest passed because it
  never linked the filesystem interface. Both are now real: a hash over the
  P1 filestat, the same derivation the 0.3 host already used, so one object
  has one identity whichever generation the guest speaks. Fixtures:
  `test/component/wasi_p2_fs_meta_rust.wasm` (the rust-std guest links and
  runs) and `test/component/wasi_p2_fs_meta.wasm` (the fd route and the path
  route hash one file to the same value).

- **A rust-std `wasm32-wasip2` guest reads and writes files** (#617).
  `fs::read`, `fs::write` and an append-mode write go through
  `wasi:filesystem/types@0.2` `[method]descriptor.read-via-stream`,
  `write-via-stream` and `append-via-stream`, which answered err(unsupported);
  each now returns a stream that reads or writes the file from its offset.

- **The 0.2 filesystem `error-code` ordinals past `no-lock` were one too
  high.** `P2ErrorCode` named only the members the P1 errnos map onto, each
  with a hand-written ordinal, and after `no-entry` (20) it left a gap of two
  where `no-lock` takes one. `unsupported` lowered as 28, which is `no-tty` in
  the WIT, so every err(unsupported) stub (the `get-flags` method) reached a
  rust-std guest as ENOTTY "Not a tty" instead of ENOTSUP; `not-directory`,
  `not-permitted`, `read-only` and the rest of the tail were shifted the same
  way, so every 0.2 filesystem error past `no-lock` reached
  the guest as its neighbour. The enum now declares all 37 members in WIT
  order with no explicit values, so the ordinals cannot drift from the
  declaration.

### Security

- **A component no longer reaches the host's network without a grant**; see
  `--allow-network` under Changed.
  [GHSA-cp4q-2jww-w63r](https://github.com/zwasm/zwasm/security/advisories/GHSA-cp4q-2jww-w63r).

- **WASI 0.1 `fd_seek` answers `inval` for a result past the u64 range**, and
  `fd_read` / `fd_write` at a cursor past the i64 range answer `inval`, as
  wasmtime does.

- **A positional file read or write past the i64 offset range answers
  `invalid`**: WASI 0.1 `fd_pread` / `fd_pwrite`, 0.2 `descriptor.read` /
  `write`, and the 0.2 / 0.3 file via-streams. It failed as an I/O error.

- **A size or address the WASI host derives from a guest's values is
  checked.** When it does not fit in u32 the call traps as the guest's memory
  access (`OutOfBoundsStore`); before, the host process stopped.
  [GHSA-wf5j-gpc8-4xvg](https://github.com/zwasm/zwasm/security/advisories/GHSA-wf5j-gpc8-4xvg).

- **More host arithmetic on a guest's values is checked.** A WASI 0.1 gather
  or scatter stops short before an iovec that would take its u32 total past
  the range, a `stream.read` / `stream.write` of more than 2^28 − 1 elements
  traps as the spec says, a component-graph list param whose byte size passes
  u32 traps as its memory access, and a WASI 0.1 call sees only the first
  4 GiB of a 64-bit memory, the part its pointers address.

### Documentation

- `zwasm.h` and the C / CLI references say what the engine does: which
  cross-module func imports have no AUTO fallback, that an unrecognized
  `engine_kind` is AUTO, which function entries the JIT polls, and that the C
  API and a core-module CLI run start unmetered (#458, #459, #466, #228).
  The Zig API reference says `InstantiateOpts.engine` is read by
  `Module.instantiate` only, so a `Linker` instance runs on the interpreter
  (#574).
  The Zig API reference states which part of the package SemVer covers — the
  facade — and that the internal namespaces the package root also exports
  (`ir`, `runtime`, …) may change in any release.
- `docs/threat_model.md` names whom zwasm trusts, its trust boundaries, what
  counts as a vulnerability and how mature the runtime is; `SECURITY.md` points
  to it and names a second maintainer to mention.

### Known limitations

- **The Component Model features WASI 0.3.1 adopted are refused at decode**
  (#611, #612). A `map<K, V>` type fails `InvalidDefType`, and an import or
  export carrying an `implements` attribute fails `InvalidExternDesc` /
  `InvalidSort`. No WASI interface through 0.3.2 uses either.

## [2.7.0] - 2026-09-14

### Added

- **An embedder can hear what the engine does** (#216). Five observability
  hooks in `include/zwasm.h`, registered one at a time on the engine:
  `zwasm_engine_set_compile_hook`, `..._instantiate_hook`, `..._trap_hook`,
  `..._fuel_exhausted_hook` and `..._memory_growth_hook`, mirrored on the Zig
  facade's `Engine`. They report events, not durations — the core carries no
  clock — and name instances by a monotonic `uint64_t` id rather than a
  pointer, which is reusable after a delete. ADR-0231.
- **`zwasm_instance_engine`** — an instance reports the engine that runs it,
  `ZWASM_ENGINE_JIT` or `ZWASM_ENGINE_INTERP`, never `AUTO` (ADR-0200 D3).
  `Instance.engine()` on the Zig facade. An `AUTO` instantiation runs a module
  the JIT declines on the interpreter without saying so; this is how an
  embedder finds out.
- **`ZWASM_TRAP_INVALID_MODULE` (19)** — the JIT's validity verdict at
  instantiation: a spec rule it checks that the front-end validator does not
  (#285). `AUTO` does not retry the interpreter on it. See the entry under
  Changed.
- **`ZWASM_TRAP_UNSUPPORTED` (20)** — the trap kind for a call whose shape the
  instance's engine has no implementation for. Both are appended, so the
  existing `ZWASM_TRAP_*` values are unchanged.

### Fixed

- **A standalone global, memory or table outlives its handle** (#446).
  `wasm_global_new`, `wasm_memory_new` and `wasm_table_new` hung their backing
  off the returned handle, so `wasm_global_delete` / `wasm_memory_delete` /
  `wasm_table_delete` freed it while an instance that imported the entity was
  still reading it — a SIGSEGV for a memory, a garbage read for a global, a
  wrong answer for a table, all within one store. The store owns the backing
  now and frees it at `wasm_store_delete`, exactly as it already did for a host
  callback's payload (#439). An import of such an entity from another store is
  refused for the same reason that one naming another store's instance is.

- **A cross-module `return_call` to an import delivers every argument** (#424).
  It is the one tail form that keeps its frame — it lowers as call-and-return
  through the bridge thunk — but `computeOutgoingMaxBytes` reserved no
  outgoing-args region for any tail form, so the overflow words landed on the
  caller's own spill slots and the callee read its 8th and later integer
  arguments from the wrong place: 8, 9 and 10 `i32` parameters all returned the
  7th on x86_64 SysV, where the interpreter returned each correctly.

- **A cross-module throw reaches the importer's handler through the C API**
  (#426). The process-global EH registry the unwinder consults to find which
  instance owns a frame had no production writer: only the test runners
  registered, so an embedder that linked two JIT-backed instances and threw
  across the bridge unwound against an empty registry and died on a fatal
  signal instead of landing in the importer's `catch_all`. `instantiateJit`
  now registers every instance it heap-pins, and the registry grows instead
  of dropping registrations past a fixed 64. The handler also runs as the
  instance that owns it: a throw leaves through the bridge thunk's frame
  rather than returning through it, so the thunk's restore of the caller's
  pinned runtime never ran and a handler reading `global.get` got the
  THROWING instance's global — 1000 where its own was 7. A reified `exnref`
  keeps its tag identity across the boundary too: a tag index is per module, so
  a later `throw_ref` was resolving the thrower's number among the catcher's
  tags and its own handler caught what should have escaped.

- **A multi-value result is handed over whole or not at all** (#443). The C
  API marshalled the JIT's results straight into the caller's buffer one at a
  time, so a reference result that could not allocate its handle left the
  handles minted before it stranded in a buffer the caller does not own once a
  trap comes back. The elements are staged now, and the caller's buffer is
  written only when every one is in hand.

- **A call shape the engine cannot marshal is `ZWASM_TRAP_UNSUPPORTED`, not
  `ZWASM_TRAP_BINDING_ERROR`** (#431). Calling a valid export with a mixed
  multi-value result — `(result i32 f32)`, a shape the JIT's wrapper thunks do
  not cover — reported the embedder's binding as wrong, on the default engine
  and on `--engine jit` alike, while `--engine interp` returned both values.
  The kind now separates the two, and its message names the shape. The
  interpreter still marshals every shape, and `zwasm run` prints the reason
  instead of `binding_error`.

- **An import whose extern belongs to another store is refused instead of
  linked** (#436). Nothing tied the two stores' lifetimes, so deleting the
  exporter's store left the importer's call running freed code on every
  engine. `wasm_instance_new` / `zwasm_instance_new_ex` now return NULL with a
  `ZWASM_TRAP_BINDING_ERROR` trap naming the boundary, on every engine — the
  store rule is decided before any capability check, so a forced `jit` gives
  the same reason rather than a bare NULL. `.auto` does not retry on the
  interpreter, whose binder would build the same dangling reference. A
  standalone global, memory or table is handle-owned rather than store-owned
  and is not refused. Composition inside one store is unchanged.

- **`wasm_func_delete` no longer frees a host callback an instance is still
  importing** (#439). Every binding made from the handle kept the payload's
  raw address and nothing counted them, so deleting the handle ran the
  finalizer and freed the arity out from under the live importers; the next
  call into the import read released memory on both engines. See the
  finalizer-timing note under Changed.

- **On the interpreter, a re-exported import binds to what the re-exporter
  bound, so a chain reaches its definition** (#427). The binder pointed the
  importer at the re-exporter's own import slot — a placeholder whose body is
  `unreachable` — so in a chain A→B→C, C linked and its call trapped. It now
  folds at link time as the JIT has since #388: C's binding names A's runtime
  directly, or copies a re-exported host callback's binding, and A stays
  parked on the store until `wasm_store_delete` however B and C are deleted.

- **A cross-module import through the C API binds to the extern the embedder
  passed, and its type is compared across both modules' type spaces** (#386,
  #387). The binder re-resolved the source by the import's field name — an
  import under a different name failed to instantiate, and an export that
  happened to share the name was bound in the passed entity's stead — and
  read the exporter's signature in the importer's type space, so a typed
  function reference (`(ref $t)`) at a different index failed to link on
  both engines. Signatures naming a struct or array type still decline on
  the JIT.

### Changed

- **A module the JIT judges invalid is refused, on the default engine too**
  (#233, ADR-0229). `instantiateJit` produced one NULL for two different
  things — a shape the JIT cannot take, and a spec rule it checks that the
  front-end validator does not (#285) — and `.auto` retried the interpreter on
  both, so a module `--engine jit` and `zwasm compile` refused **ran to exit 0
  by default**. A verdict is now final on `.auto` and `.jit` alike: NULL with a
  `ZWASM_TRAP_INVALID_MODULE` trap naming it. A capability decline still falls
  through to the interpreter. **This is observable**: a module with a duplicate
  export name, or a start function that takes parameters, instantiated and ran
  under 2.6.0 and now fails to instantiate — `zwasm run` exits 1 with the
  reason where it exited 0 with a result. `wasm_module_validate` still answers
  true for these, which is #285.

- **A trap message ends with the NUL `wasm.h` declares, and its size says so**
  (#441). `wasm_trap_message` copied the message bytes alone into a
  `wasm_message_t` the header types as NUL-terminated, so a C host reading it
  as a string ran past the allocation — measured at 42 bytes against a `size`
  of 36. The vector now carries the NUL and counts it, the text being
  `size - 1` bytes, and `wasm_trap_new` takes a host message either way so a
  round trip keeps its length. **A host that slices the message by `size`
  rather than reading it as a C string must read `size - 1`**, or it gains a
  trailing NUL inside the string it builds; `zwasm-rust-sdk` 0.2.0 is such a
  host.

- **A guest's `argv[0]` is the module file's base name** (#256). `zwasm run
  sub/guest.wasm` handed the guest the path as written; it now hands it
  `guest.wasm`, whatever path reached the CLI, as wasmtime does. A guest that
  echoed or parsed `argv[0]` sees the shorter string.

- **A host callback's function instance belongs to the store, not to the
  handle** (#439). `wasm_func_new[_with_env]`'s payload — the callback, its
  `env` and finalizer, the marshalled arity — is now released by
  `wasm_store_delete` instead of by `wasm_func_delete`, so **`finalizer(env)`
  fires at store teardown rather than at handle deletion**, mid-teardown, so a
  finalizer must release its own resources and not call back into that store.
  Embedders that relied on the old timing must move that work.
  `wasm_func_delete` still releases the handle; what changes is that deleting
  it no longer destroys the function for the instances that imported it.

- **A tail call whose frame cannot carry its arguments is declined by the JIT,
  not miscompiled** (#424). `return_call`, `return_call_indirect` and
  `return_call_ref` consume the caller's frame before jumping, so a callee
  whose arguments overflow the registers — or that returns through a
  MEMORY-class buffer — read somewhere the arguments were not: the three forms
  returned a garbage value, trapped `oob_table` and died on a fatal signal.
  All three now decline, and `zwasm run` names the op and the shape instead of
  reporting a bare `UnsupportedOp`; the default engine runs the module on the
  interpreter. A cross-module `return_call` to an import is unaffected (it
  keeps its frame). A cross-module *importer* that hits the decline cannot
  fall back to the interpreter, so through the C API it now fails to
  instantiate rather than answering wrongly.

- **`zwasm run` has one default-entry contract on every path** (#220,
  ADR-0230). The entry is `_start`, else `main`; the third fallback — the
  first function export, whatever its name — is gone: a module with neither
  is refused with exit 1 and the reason (`--invoke` names the export instead).
  A zero-parameter entry runs whatever its results, and the results print on
  stdout on `--engine jit` and on a `.cwasm` as they already did on the
  default engine. An entry that takes parameters is refused by name with exit
  1 on every path, where `--engine jit` and a `.cwasm` used to instantiate and
  exit 0 without running it; a shape the JIT cannot call (a lone reference
  result, a mixed multi-value result) is refused the same way instead of
  silently skipped.

- **A host table that has been imported no longer grows** (#449). The binder
  hands an importer a value copy of a `wasm_table_new` table whose `refs`
  header aliases the same buffer, so growing from either side reallocated it
  under the other: `wasm_table_grow` left the guest reading the freed buffer,
  and the guest's `table.grow` left the handle on it. Both sides now decline —
  `false` and `-1` respectively, results the C API and the spec each allow —
  instead of producing a stale pointer. Reads, writes and `wasm_table_size`
  are unaffected, and a table that is never imported grows as before.

- **A module is instantiated only on the store that created it** (#447).
  `wasm_instance_new` / `zwasm_instance_new_ex` now return NULL with a
  `ZWASM_TRAP_BINDING_ERROR` when the module belongs to another store: a
  JIT-backed instance borrows the module's bytes, and `wasm_module_delete`
  defers them to the module's own store, so deleting that store left the
  instance reading freed memory — silently, with a wrong result rather than a
  trap. Move a module between stores with `wasm_module_share` +
  `wasm_module_obtain`, which copies the bytes into the obtaining store; that
  is what `wasm_shared_module_t` is for.

### Documentation

- The README's WASI rows claim what a lane re-derives rather than what a run
  once printed: 0.1 names both engines and the upstream `adapters/zwasm.py`,
  and 0.2 / 0.3 name the lanes that reconcile their counts (#395, #380). The
  Wasm 3.0 row now names the engine its "green" describes, because the JIT
  lane carries enumerated known-wrong directives that the interpreter lane does
  not (#378). `include/zwasm.h` states that the engine is single-threaded —
  one thread per process, not per Store — and gives the trap-message NUL
  contract beside the kind. ClojureWasm is no longer named as a consumer
  (#407).

### Known limitations

- **The JIT returns a constant for a `try_table` f32/f64 result** (#378), on
  the default engine, with no trap: the value thrown is ignored. Eight
  `assert_return` directives in the exception-handling corpus — every float
  directive in it — are enumerated in the JIT spec lane's known list, which
  fails the run if one of them starts passing or a ninth appears. The
  interpreter returns each correctly, so `--engine interp` is the workaround.
- **A host callback re-exported by a JIT-backed module binds on neither the JIT
  nor the default engine** (#437). In a chain whose root is a `wasm_func_new` callback rather than a
  guest function, the downstream importer fails to instantiate with NULL and
  no trap on `AUTO` and `JIT`; `INTERP` links it since #427. A chain whose root
  is a guest-defined function works on all three.
- **A re-exported func import is type-checked against the re-exporter's
  declaration**, not against the defining function's type (#440). Where the
  declaration is a strict supertype, a downstream import the spec links is
  refused. One-directional — a missed link, never an unsound one.
- **An imported host table declines both grows** (#449, above). Sharing one
  `TableInstance`, the shape memory imports already have, is the real fix and
  is not in this release.
- **The JIT declines every tail-call form with overflow arguments** (#424);
  the default engine runs such a module on the interpreter, and a cross-module
  importer that hits the decline fails to instantiate. On Apple aarch64 the
  MEMORY-class return-buffer offset and the frame reservation follow different
  packing rules (#425); the `deep` case in `cross_module_abi.c` did not
  reproduce it on the aarch64-macos leg, so nothing is declined for it.
- **A cross-module func import whose signature takes a `v128` parameter is
  declined by the JIT** — the SysV call site's own overflow rule excludes
  v128, so the bridge thunk cannot size a copy for it. A `v128` *result* is
  carried.
- **Instantiation failures still return NULL with no trap for three causes**
  (#353, narrowed): an unknown import module, an import type mismatch, and a
  JIT capability decline. A store-boundary refusal (#436, #446, #447) and a
  validity verdict (#233) now carry a trap.
- **The JIT does not trap on the GC heap cap** (#364): an `array.new_default`
  past the 4 GiB cap returns a reference and the guest runs on, where the
  interpreter traps `out_of_memory`.
- **The C API has no way to feed a guest's stdin** (#365):
  `zwasm_wasi_config_inherit_stdio` routes stdout and stderr but not fd 0.
- **The official preview1 corpus is host-dependent on Windows** — 65/72 on
  CI's `windows-2022`, 64/72 on a Windows 11 host, which also fails
  `path_symlink_trailing_slashes` (#290). Symlink, hardlink and readdir cases.
  Linux and macOS are 72/72 on both engines.

## [2.6.0] - 2026-08-31

### Added

- **A C host can read a WASI guest's exit status** (#234).
  `zwasm_store_wasi_exit_code` (`wasi.h`) returns the value the guest passed to
  `proc_exit`, and false when the Store has no WASI host or the guest never
  called it. The contract took four passes to settle and the final shape is
  what ships: the status is **per call** — each `wasm_func_call` into a Store
  clears it before running, so a `true` return describes the call just made and
  never an earlier guest's (#341) — and it follows **the runtime that actually
  ran `proc_exit`**, including when a call reaches another instance's export
  through an imported func or an imported table (#345, #352, ADR-0222 /
  ADR-0224) — measured on the interpreter, which is where a cross-instance
  call binds at all until #360.
  `zwasm_store_set_wasi` retires the host it replaces instead of
  freeing it, so an instance built under the old configuration keeps working
  (#314, ADR-0219). A `proc_exit` trap is also classified apart from a guest
  fault as `ZWASM_TRAP_WASI_EXIT`, identically on every engine (#331,
  ADR-0218) — but the kind never carries the number, so a host that needs the
  status reads it through the accessor either way.

- **WASI 0.1 is 72/72 on the official wasi-testsuite** for both engines on
  macOS and Linux, up from 58/72 on the interpreter and 54/72 on the JIT when
  the corpus was first measured on x86_64-linux (ADR-0208, D-583). The step is
  advisory and runs on the merge rather than on a PR, so nothing blocking holds
  that number yet — D-583's discharge is what moves it into `test-all`.
  A preopen now advertises the rights wasmtime does plus
  `PATH_FILESTAT_SET_SIZE` (ADR-0215 D2), and each call checks the right its
  witx doc comment names, answering `notcapable` when it is absent (#251,
  #260). wasmtime reports rights but only reads `FD_READ` / `FD_WRITE`; zwasm
  enforces them, as WasmEdge, WAMR and wasmer do. `poll_oneoff` answers
  `fd_read` / `fd_write`
  subscriptions rather than only clock ones (#263, ADR-0217). Path handling
  lost four host aborts and two wrong answers along the way: a trailing slash
  on `path_unlink_file` and a dotted final component on `path_rename` no longer
  panic the process (#310, #267), `path_open` honours `LOOKUP_SYMLINK_FOLLOW`
  on the final component (#276), four `fd_*` calls honour state the slot
  already carries (#274), and a `..` that stays inside the preopen is an
  ordinary path (#261).

- **`zwasm_version`** (`zwasm.h`) — the linked library reports its own semver
  (#237, ADR-0221). Only the accessor: macros, numeric fields and build
  identity are deferred with named triggers, because `libzwasm.a` and the
  headers are installed from one checkout by `zig build static-lib`, so the
  header/library mismatch a version macro detects cannot occur.

### Fixed

- **Four JIT liveness divergences that desynced vreg numbering into silent
  miscompiles** (#250, #252, #258, #272, D-596). Liveness simulates the operand
  stack and must agree with what emit actually pushes; where they disagreed the
  numbering slid and the JIT produced a wrong answer with no trap. The shapes:
  a block reached only by `br` losing its result vreg past `.end`,
  `ref.as_non_null` treated as 1→1 rather than transparent, the if-merge and
  terminator drains indexing from the wrong base, and the `else` arm's
  `param_arity` run one level deeper than emit. `ZWASM_DEBUG=liveverify` now
  checks the two against each other by vreg (#269), which is how the last of
  them was found.

- **`wasm_func_call` on a func created by `wasm_func_new` reported success
  without running the callback** (#315, ADR-0220). It returned NULL — the
  wasm-c-api's "no trap" — leaving the caller's result vector untouched;
  `wasm_func_param_arity` answers for host funcs, so an embedder that
  validated its argument shape first got a clean pass and then an unwritten
  answer. wasmtime permits the direct call, so ported code compiled, ran and
  was wrong. The callback now runs.

- **The EH frame sniffer dereferenced an unaligned frame pointer** (#323).
  ReleaseSafe-only, which is the configuration every release binary is built
  in — and which no lane ran the unit tests under, which is how it reached
  `main`. The Linux leg of every PR now runs them ReleaseSafe, and a `main`
  run is no longer cancelled by the next merge (#347, #312). Separately, `signal.ensureInstalled` marked the fault handler installed
  before installing it, so a second thread entering JIT code inside that window
  ran with no handler and died on the first guard fault — a race, in any build
  mode (#320).

- **A `try_table` with a catch clause lost its fall-through result on the
  JIT** (#280): emcc `-fwasm-exceptions` output trapped `oob_memory` on the
  default engine where the interpreter and wasmtime return the value. Behind
  it, the same family: register-homed locals were stale at a landing pad
  (they are reloaded there now, and spilled before a `throw` leaves the
  frame), an enclosing try_table could shadow a nested one covering the same
  code, and a `try_table` left dead by a tail call desynced the JIT's
  internal numbering for the rest of the function. The emcc fixture runs in
  the realworld lane's JIT result-check now.

- **`zwasm run` never handed a core module the process stdin** (#257) —
  `fd_read` on fd 0 was always EOF, whatever stdin held. The guest reads the
  process stdin on demand now: piped and redirected input arrive as the
  guest asks for them (no size cap, no read-ahead on a pipe that stays
  open, a terminal works), end of input is a zero-byte read, and
  `poll_oneoff` reports the descriptor readable rather than hung up. The C
  API still has no stdin source — that is #365 below.

- **Trap kinds on the C surface describe the call just made.** On x86_64 an
  out-of-bounds `return_call_indirect` or `call_indirect` and a null
  `return_call_ref` reported `unreachable` (#357); the JIT never cleared
  the kind between calls, so a kindless trap could report the previous
  call's — including `WASI_EXIT` (#336); and the interpreter mapped the GC
  heap cap to `binding_error` instead of `out_of_memory` (#361's
  interpreter half). On Windows, RDI/RSI are callee-saved under Win64 and
  were missing from the JIT's clobber list (#287), and `path.confine`
  treated `..\` as an opaque byte, so a backslash path escaped the preopen
  (#262).

- **Three JIT codegen faults on paths a real toolchain reaches.** The mixed
  multi-result thunks did not survive optimisation on Win64 (#288);
  `table.get`'s index was read after the descriptor loads rather than
  snapshotted before them (#212); and a null funcptr in a table was executed
  rather than trapped (D-586).

- **Validation accepted modules the specification rejects.** `call_ref` and
  `return_call_ref` checked their callee with a bare `isRef`, so a non-null
  externref was read as a function entity and both engines died; they now
  require a subtype of `(ref null typeidx)` and an immediate that names a func
  type (#249). A module with no code section was skipped by the validate path
  entirely (#278). Three GC subtype gaps closed alongside (#231, #240, #247).

### Changed

- **Building zwasm no longer fetches anything** (#235). `build.zig` imported
  the zlinter dev-dep at the top level, so every step — including
  `static-lib`, the one C and Rust consumers build — had to resolve the lint
  tool first, pulling zlinter, zls, diffz, known_folders and lsp_kit from
  GitHub. Packaged consumers (the `zwasm-sys` crate), `cargo vendor
  --offline`, sandboxed builders and offline CI all failed on it. The lint
  wiring moved to `tools/lint/build.zig` with its own manifest (ADR-0214);
  the root package now declares no dependencies at all. `zig build lint` is
  unchanged in rules, coverage and exit code — it is the only step that still
  needs the network on a cold package store.

### Documentation

- `include/zwasm.h` no longer claims the interpreter is the default engine — it
  has been `auto` (JIT-first, interpreter fallback) since ADR-0200, and the
  header is the only file a C embedder reads (#309). `include/wasi.h`'s
  trap-kind advice catches up with ADR-0218 (#348). The tutorial and README
  name `zig build static-lib` as the step that produces `libzwasm.a` and the
  public headers, which nothing in the reader's path said before (#325).
  `docs/development.md` records how a release is cut (#241). The Homebrew
  install points at `zwasm/homebrew-tap`, the last live `clojurewasm`
  reference in the tree.

### Known limitations

- **A cross-module func import cannot bind when the source instance is
  JIT-backed** (#360), which is the stock engine since ADR-0200. Two modules
  cannot be composed through `wasm_instance_new`. Forcing
  `ZWASM_ENGINE_INTERP` on the source through `zwasm_instance_new_ex` works,
  but that is a zwasm extension rather than the portable wasm-c-api path.
- **Instantiation failures return NULL without setting the trap
  out-parameter** (#353), so a failed link reports no reason.
- **The official preview1 corpus is host-dependent on Windows** — 65/72 on
  CI's `windows-2022`, 64/72 on a Windows 11 host, which also fails
  `path_symlink_trailing_slashes` (#290). Symlink, hardlink and readdir cases.
  Measurable there for the first time in this release; the runner previously
  died mid-corpus and the advisory step reported the leg green.
- **The JIT does not trap on the GC heap cap** (#364): an
  `array.new_default` past the 4 GiB cap returns a reference and the guest
  runs on, where the interpreter traps `out_of_memory` and wasmtime traps
  "allocation size too large".
- **The C API has no way to feed a guest's stdin** (#365):
  `zwasm_wasi_config_inherit_stdio` routes stdout and stderr but not fd 0,
  so an embedder's guest reads EOF where the CLI serves the process stdin.

## [2.5.0] - 2026-08-11

### Added

- **Full WASI 0.3 coverage** (ADR-0205, opt-in `-Dwasi=p3`). zwasm now serves
  all six WASI 0.3.0 proposals — `cli` / `clocks` / `random` / `filesystem` /
  `sockets` / `http` — over the Component-Model async substrate. Conformance is
  the official `wasm32-wasip3` corpus, **45/45 green on all three supported
  OSes** (macOS aarch64 / Linux x86_64 / Windows x86_64; `@unstable`-gated
  interfaces excluded, matching upstream release gating). Sockets and http run
  their real data planes: TCP/UDP connect / listen / send / receive / echo,
  `ip-name-lookup` real DNS, `wasi:http` fields / request / response /
  request-options resources, the exported `handler.handle` (service world),
  and `client.send` over `std.http.Client`. Platform substance behind the
  claim: on Linux, TCP listen composes a raw SO_REUSEADDR-only bind (the
  stdlib couples SO_REUSEPORT, whose `fastreuseport` bind-bucket cache breaks
  the address-in-use contract); on Windows, the runtime composes its own
  NT/AFD socket control plane (UNIQUE-share bind, dgram/bound connect,
  getsockname) and NT hardlinks (`FILE_LINK_INFORMATION`) where the pinned
  stdlib has gaps. A `doc-truth` CI guard
  (`check_wasi03_coverage_claims.sh`) keeps the coverage prose honest.

### Fixed

- **"the interpreter is the default engine" was still claimed in five places**
  (#163, reported by @jtakakura). The default has been `auto` (prefers the JIT,
  interpreter fallback) since the D-496 ch6 flip; v2.4.1 corrected `zwasm
  --help` but not `docs/benchmarks.md` (engine table + methodology),
  `.github/ISSUE_TEMPLATE/bug_report.yml` (the Execution-mode dropdown, which
  had no way to say "I did not pass `--engine`"), `.dev/ROADMAP.md` §10.2, or
  `docs/handoff_cw_v2_zig_api.md`. The same sweep retired two adjacent stale
  claims found alongside them: ROADMAP §10.2 still said the JIT was
  compute-only and rejected `--dir` (D-244 closed that), and the cljw handoff
  still listed JIT fuel / memory-cap / table-cap as a gap (they ship on both
  engines; only the D-314(a) epoch-counter upgrade remains). Published
  benchmark numbers are unaffected — `scripts/run_bench.sh --engines=` passes
  `--engine` explicitly for every row. `scripts/check_engine_default_claims.sh`
  now gates the claim: it anchors on the CLI usage text and sweeps tracked
  files for the stale phrasings, and it runs in `gate_commit.sh` **and** in a
  new always-on CI `doc-truth` job — doc-only PRs skip the 3-host matrix, which
  is how a prose claim rotted past three releases in the first place.

- **81 declared C-API symbols were missing from `libzwasm.a`** (#161). Zig only
  emits `export fn` symbols from files the analysis pass visits, and four
  `src/api/` files (`ref_base.zig`, `config.zig`, `host_info.zig`,
  `module_serialize.zig`) were absent from the `src/zwasm.zig` comptime
  force-analyse block — their lazy `pub const` re-exports through `api/wasm.zig`
  never trigger analysis. Every `wasm_X_copy` / `wasm_X_same` / `wasm_X_as_ref` /
  `wasm_ref_as_X` / `wasm_X_{get,set}_host_info` / `wasm_config_*` /
  `wasm_module_serialize`-family call declared in `include/wasm.h` failed at
  link time. `ref_base.zig` additionally did not compile (`wasm_extern_copy`
  nulled a field `Extern` does not have) — unnoticed precisely because the file
  was never analysed; its 6 tests (plus 5 more from the other three files) now
  run under `zig build test`. Three guards close the class: commit-time
  `scripts/check_api_export_analysis.sh` (every `pub export fn` file listed in
  the comptime block), plus two archive assertions in `scripts/test_extlink.sh`
  (every `src/api/` `pub export fn`, and every installed-header declaration,
  present in `libzwasm.a`). Verified end-to-end from C, Rust, and Go (cgo)
  consumers over the system linker.

## [2.4.1] - 2026-08-04

Consumer-driven patch release. Both fixes were found from ClojureWasm, and both
are things zwasm's own fixtures could not have surfaced: every component fixture
in this repo exported exactly one function, and no test captured guest output
from a guest that wanted to produce a lot of it.

### Added

- **`Limits.max_output_bytes` / `Host.max_capture_bytes`** — a cap on how many
  bytes a captured run may buffer. Nothing else bounded this: fuel bounds
  instructions, and bytes-per-instruction is the guest's choice. Measured from
  ClojureWasm, a guest looping on a 64-byte `fd_write` buffered 64,000,000 bytes
  for 1,000,000 fuel — ~64 GB under zwasm's own 1e9 default before the fuel trap
  fires. `null` stays the default, so every existing caller is unchanged; a
  capped buffer keeps the prefix that fits and returns `.nospc` (#158).

### Fixed

A component with two or more exports failed validation. Every component
fixture in this repo and in every known downstream exported exactly one
function, which is why it survived to a tagged release.

- **Component export index-space accounting.** A component-level
  `export` of a func ADDS an entry to the component func index space
  (`Binary.md`) — it does not merely name an existing one. Exports were
  never appended, so from the second export onward every `canon lift`'s
  sortidx read out of bounds and the component was rejected with
  `InvalidSort`. `wasm-tools validate --features all` accepts every case
  this rejected, i.e. zwasm was refusing spec-valid components rather
  than being strict. `.instance` exports had the same omission (#157).
- **An export could satisfy its own sortidx bound.** Once exports began
  extending their index spaces, the export bound check read the space
  size AFTER the export's own entry, so `(export "a" (instance 0))` with
  no instances validated — the export was the instance it named. The
  bound is now the space size at the export's definition point, which is
  what a sortidx referring only to earlier definitions actually means.
  Caught by the official corpus (`types_02`).

Found from the consumer side: ClojureWasm could not load a typed
16-export component fixture built to verify its WIT marshalling table.
Its headline feature — a Wasm component becoming a Clojure namespace —
could only ever load single-function components.

## [2.4.0] - 2026-08-03

External-consumer release: static-library linking from non-Zig
toolchains now works without a workaround, and sub-3.0 builds shed the
GC code that had been leaking into them.

### Added

- **`-Dcompiler-rt=true` for `zig build static-lib`** — bundles Zig's
  compiler-rt into `libzwasm.a` so an external non-Zig linker (rustc,
  gcc, clang) can resolve `__zig_probe_stack` (x86_64-macos) and the
  `__divti3`-class builtins. Same spelling as the v1 option. Default
  stays off, and the default archive is byte-identical to before.
  Thanks to [@jtakakura](https://github.com/jtakakura) for the report
  and the fix (#153, #154).

### Fixed

- **Docs corrected**: `docs/migration_v1_to_v2.md` claimed no
  `compiler-rt` flag was needed because "Zig bundles it into the
  archive". That is false — Zig's implicit default covers executables
  and dynamic libraries only, never a static library. The external
  link line now builds with `-Dcompiler-rt=true`, and
  `scripts/test_extlink.sh` asserts `compiler_rt.o` is in the archive
  and runs on the CI extended leg so the claim can no longer rot.

- **Sub-3.0 builds no longer carry the WasmGC code path.** The
  GC/subtyping JIT helpers are held as `JitRuntime` function-pointer
  fields whose default is the real helper (ADR-0203 D1), and a field
  default takes the address unconditionally — so the whole GC cohort
  stayed live even in a `-Dwasm=1.0` build. Each helper body is now
  comptime-guarded, letting DCE reclaim it: `-Dwasm=1.0 -Dwasi=p1`
  `.text` drops 2,957,749 → 2,614,800 bytes (−11.6%). Wasm 3.0 builds
  are unaffected (#150).

## [2.3.0] - 2026-07-17

Inventory sweep against the officially released **WASI 0.3.0**
(2026-06-11): the first slice of the official interface set, plus a
docs truth-sweep and Homebrew packaging.

### Added

- **Official WASI 0.3.0 clocks surface** — `wasi:clocks/system-clock`
  (0.3.0's renamed `wall-clock`; `instant{seconds: s64, nanoseconds:
  u32}`, pre-1970 instants representable with the floored split) and
  `get-resolution` on both clocks, served on the component host. The
  async `wait-until` / `wait-for` need scheduler-wired timer waitables
  and are tracked as debt (D-524).
- **Homebrew**: `brew install clojurewasm/tap/zwasm` (macOS arm64,
  Linux x86_64 / aarch64), packaging the release binaries.

### Changed

- **wasip3 fixture toolchain repinned** nightly-2026-06-14 →
  nightly-2026-06-24 (the newest nightly that can still `-Z build-std`
  wasm32-wasip3 — 2026-07-08/-16 hit an upstream std regression) and
  the conformance fixtures regenerated. Measured: the emitted imports
  are unchanged (wasi 0.2.6) because they come from the borrowed
  wasip2 wasi-libc, not the nightly's std bindings — the official-WIT
  fixture gap remains open as D-523.

### Fixed

- **`zwasm --help` engine wording**: the usage text claimed
  `interp (default)`; the real default (since 2.0.0) is `auto` — prefers
  the JIT with transparent interpreter fallback. The help now matches
  `docs/reference/cli.md` and the README, and also lists the `--cache` /
  `--cache-clear` flags shipped in 2.2.0.

### Documentation

- **WASI 0.3 documented**: README gains a WASI 0.3 row (Component-Model
  native-async core, opt-in `-Dwasi=p3`; official WASI 0.3.0 released
  2026-06-11 — `wasi:filesystem`/`wasi:sockets` data-plane and `wasi:http`
  pending), and the migration guide's "until it settles" framing is
  replaced accordingly.
- **GC build default corrected in the migration guide**: WasmGC is
  compiled in and executes by default (part of `-Dwasm=v3_0`); the guide
  previously described it as opt-in via `-Dgc`, which is inert (tracked
  as debt).
- **README gains an Install section** (Homebrew + prebuilt release
  binaries).

## [2.2.1] - 2026-07-16

Binary-size campaign (ADR-0204, PRs #144-#146), triggered by downstream
embedder measurement (cljw): the zwasm binary shrank ~21% (ReleaseSafe
arm64 CLI 5,282,584 → 4,173,736 B) with no API, behaviour, or JIT-output
change.

### Changed

- **JIT host-callback FP thunks share their bridge bodies** (D-522
  stage 1): the `f32`/`f64`-arg host-call thunks previously monomorphized
  the full marshalling body per (arg-kinds × result × slot) —
  ~300 B × 3,840 instantiations. The bodies now live in 60 shared
  `noinline` bridges; each per-slot thunk is a ~23 B tail-forwarder.
  `api.jit_host_bridge` code: 1,311 KB → 232 KB (−82%). Thunk C-ABI
  signatures, trap semantics, and the embedder-facing API are unchanged.

### Internal

- Binary-size baseline + per-stage rows recorded in
  `bench/results/size_history.yaml`; campaign record in ADR-0204
  (including the measured refutation of the "table-driven dispatch
  shrinks the emitter" hypothesis — D-521 discharged).

## [2.2.0] - 2026-07-09

AOT-full-fidelity campaign (ADR-0203, PRs #136-#142): `.cwasm` is now a
real deployment-grade artifact, and compilation is transparently cacheable.

### Added

- **Transparent compilation cache** (`zwasm run --cache[=DIR]`, D-508):
  modules are keyed by content hash and the `.cwasm` artifact of a previous
  run is reused — parse/validate/codegen skipped (measured 2.2x cold start
  on a 3 MB Go module). Deploy artifact stays `.wasm`; the cache lives in
  the platform user-cache dir under a versioned subdirectory. Any cache
  defect (corrupt entry, unserializable module, I/O failure) degrades to a
  miss or bypass — the cache can never make `run` fail. `--cache-clear`
  deletes this build's cache subdirectory.
- **`.cwasm` format v0.5**: embeds the original module bytes plus per-func
  frame/EH/oob metadata, so an artifact loads back into the FULL runtime.

### Changed

- **`zwasm run x.cwasm` now runs through the full runtime** — identical
  WASI, sandbox limits (`--fuel`/`--timeout`/`--max-memory`/
  `--max-table-elements`), `--invoke NAME=ARGS`, and start-function
  behaviour to running the source `.wasm` (cache-hit == cache-miss by
  construction). The former compute-only AOT mini-runtime is retired, and
  the `.cwasm` sandbox-flag refusal is gone.
- **Bounds-check-elided artifacts serialize** (guard-page hosts): `zwasm
  compile` output now carries the elision bit and re-registers trap
  entries at load; non-guarded hosts refuse the artifact loudly.
- `--engine interp` with a `.cwasm` input is now a loud exit-2 refusal
  (the artifact is precompiled JIT code); with `--cache` it bypasses the
  cache and runs the interpreter as asked.

### Fixed

- **JIT helper addresses are no longer baked into emitted code** (D-516):
  a `.cwasm` produced by one process crashed (or worse) in another under
  ASLR — all 36 helper call sites now route through position-independent
  runtime slots. A cross-process differential gate
  (`zig build test-aot-diff`, 63 fixtures) pins the fix.
- **`(start)` function now runs on the lenient JIT path** (Wasm §4.5.4) —
  a pre-existing `--engine jit` spec bug the campaign's differential
  harness caught.
- CI: the `ci-required` aggregator no longer reports green when its
  change-detection job fails.

## [2.1.0] - 2026-07-06

### Added

- **table64 compiles natively in the JIT** (D-475) — i64-indexed tables (the
  memory64 proposal's table extension) no longer fall back to the interpreter:
  the JIT table descriptors widened to u64 (`TableSlice.len`/`max`,
  `table_size`), and every table op (`table.get/set/size/grow/fill/copy/init`),
  `call_indirect`, and `return_call_indirect` now emits the index width
  declared by the table's type on both arm64 and x86_64, with wrap-safe
  64-bit bounds sums. i32 tables keep the byte-identical fast path.

### Fixed

- **table64 element segments under the JIT engine**: an active elem segment
  with an `i64.const` offset failed instantiation on the JIT path (masked by
  the interp fallback) — offsets now evaluate at u64 width, matching the
  interpreter.
- **Instantiate-time bounds hardening**: a guest-chosen 64-bit element offset
  can no longer wrap the table bounds check.
- **AOT**: a table64 whose minimum size exceeds the `.cwasm` u32 field is now
  rejected loudly instead of silently saturated.

## [2.0.0] - 2026-07-01

First **stable** release. Carries the complete feature set of `v2.0.0-rc.1`
(below), promoted to stable after the final hardening pass.

### Added

- **JIT `table.grow` for no-max tables** — a table declared without an upper
  bound now grows under the JIT up to a synthesized cap (`max(min*2, 1024)`,
  matching WAMR), where it previously returned the spec `-1` (D-501).

### Fixed

- **Docs / reference / examples** corrected to the code truth: the default
  engine is `.auto` (JIT-preferring, interp fallback); `include/zwasm.h` carries
  the sandboxing + engine-selection + `zwasm_instance_get_func` surface;
  `Linker.instantiate` takes `(module, opts)`; the build flag is `-Dwasm=v3_0`.
  The `docs/examples/zig_dep` external consumer builds and runs again.
- **Repo layout** decluttered: `CLAUDE.md` → `.claude/`, `THIRD_PARTY.md` →
  `legal/`, `examples/` → `docs/examples/`, community-health files → `.github/`.
- **Test harness**: guest std streams no longer leak to the real process fd 1/2
  in test builds (removed a phantom `failed command: … --listen=-` that appeared
  even when every test passed).

## [2.0.0-rc.1] - 2026-07-01

The first tagged **release candidate** for `v2.0.0`. The v2 redesign is
feature-complete and verified on the 3-host gate (Mac aarch64 + Linux x86_64 +
Windows x86_64). Earlier pre-releases were tagged `v2.0.0-alpha.*`.

### Added

- **WebAssembly 3.0** — all 9 proposals: GC, exception handling, tail
  calls, memory64, multi-memory, typed function references,
  extended-const, relaxed-SIMD, custom annotations. Plus full Wasm 1.0 + 2.0 (multi-value,
  SIMD-128, bulk-memory, reference-types, non-trapping FP→int conversion,
  sign-extension, mutable globals). Spec testsuite green, `skip-impl == 0`.
- **Execution backends** — interpreter (full WASI), JIT for ARM64
  (AAPCS64) + x86_64 SysV + x86_64 Win64 (MSVC ABI), and AOT (`.cwasm`
  compile + load + run). `interp == jit` differential testing.
- **Memory-safe GC-on-JIT** — a conservative native-stack-scan collector
  roots live references across collections; verified by an adversarial
  use-after-free test on aarch64 + x86_64.
- **WASI preview1** — args, environment, preopened directories, clock,
  random, fd I/O (under the interpreter).
- **C API** — `include/wasm.h` byte-identical to the upstream wasm-c-api
  standard (the interface wasmtime/wasmer follow), with full coverage of
  the standard surface, plus `wasi.h` + `zwasm.h` extensions.
- **Zig embedding API** — native `Engine` / `Module` /
  `Instance` / `Linker` / `Caller` / `Memory` / `Global` / `Table` /
  `TypedFunc` / `Trap` / `Value` facade, consumable as an external
  `build.zig.zon` dependency.
- **CLI** — `zwasm run` (WASI exec, `--invoke` / `--engine` / `--dir` /
  `--env`) and `zwasm compile` (`.cwasm` AOT), plus `--version` /
  `--help`.
- **Sandboxing** — cooperative interruption (cancel/timeout),
  deterministic fuel metering, and a host memory-growth cap, on BOTH
  engines (the JIT polls at function entry + every loop back-edge):
  Zig facade setters, C `zwasm_instance_*` setters + `zwasm_trap_kind`
  (`zwasm.h`), and CLI `--fuel` / `--timeout` / `--max-memory`.

### Changed (from v1)

- Breaking redesign of the C / Zig / CLI surfaces to the first-principles,
  industry-standard shape (not v1 parity). The CLI drops v1's
  `validate` / `inspect` / `features` / `wat` / `wasm` subcommands and
  capability-flag sprawl — validation is programmatic; conversion and
  introspection delegate to `wasm-tools` / `wabt`.

### Known limitations

- WASI 0.1 (preview1) `sock_*` calls have no host socket layer (they
  validate the fd and return `notsock`; preview1 has no socket-open).
  Real socket support — including TCP listeners — is available via
  WASI 0.2 (`wasi:sockets/tcp`), which is default-ON (Component Model
  functional, not deferred).
- Table funcref slots surface as opaque handles (not yet directly
  callable from the host).
