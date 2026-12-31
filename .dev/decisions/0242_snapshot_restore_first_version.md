# 0242 — snapshot / restore, first version: memory and globals between calls, behind `-Dsnapshot`

- **Status**: Accepted (2026-12-26 — sign-off on PR #848)
- **Date**: 2026-12-26
- **Author**: Junji Takakura
- **Tags**: runtime, api, build

## Context

An embedder wants to stop a program, keep its state in a file, and resume it
in another process: a counter that keeps counting after a restart. zwasm can
do none of this today.

- **Between calls, an instance's state is memory, globals, tables and segment
  flags**, plus host-side state the guest names by number. Memory and globals
  are plain bytes and values; table entries are native addresses on both
  engines, which no file can carry.
- **Each engine keeps memory 0 and the globals in one place.** The
  interpreter in `Runtime.memory` / `Runtime.globals`, the JIT in
  `JitRuntime.vm_base` / `mem_limit` / `globals_base`. The JIT reloads them
  from `JitRuntime` on entry (arm64) or at each use (x86_64), so a write
  made while no call is in progress is seen by the next call. Both grows keep
  every copy of base and length in step (`Runtime.growMemory`,
  `jitMemoryGrow`).
- **The facade already reads both engines the same way**: `Memory.liveBytes`,
  `Global.get` / `set`, and `value_conv` for values.
- **An interpreter instance does not keep its module's bytes** unless built
  with `-Ddebugger` (ADR-0240 D5). A JIT instance does.
- **wizer** (`wasmtime wizer`) snapshots an instance after its initializer and
  writes the state back as a module: one data segment per non-zero run of
  memory, every global rewritten. It refuses `table.set` and `data.drop`
  statically.

## Decision

1. **What is saved: memory 0's bytes and the mutable defined globals of
   numeric type, while no call is in progress.** Nothing else. Tables,
   segment flags, the GC heap and host-side state are not saved; modules whose
   such state could differ from a fresh instance's are refused (Decision 2).
   "A call is in progress" is `Store.wasi_call_depth > 0`, so a snapshot from
   inside a host function is refused for every instance of that Store.

2. **One check refuses what would not come back.** It is a function of the
   module's bytes, in `src/feature/snapshot/check.zig`, and runs at save and
   again at restore, as the file may come from another zwasm build. It decodes
   the sections and scans every body's lowered ops (`ir/lower.zig`
   `lowerFunctionBody`): a scan of the raw bytes would match opcode bytes
   inside immediates.

   | Refused | Error |
   | --- | --- |
   | A call in progress | `CallInProgress` |
   | An imported global, table, memory or tag | `ImportedState` |
   | More than one memory | `MultipleMemories` |
   | A shared memory | `SharedMemory` |
   | memory64 | `Memory64` |
   | A non-default page size (custom-page-sizes) | `CustomPageSize` |
   | `table.set/grow/fill/copy/init` in any body's lowered ops, or an exported table | `MutableTable` |
   | `data.drop` or `elem.drop` in any body's lowered ops | `SegmentDrop` |
   | A mutable global of a reference type | `RefGlobal` |
   | Any struct or array type | `GcTypes` |

   Not refused: active data and element segments (their offsets are
   constants, as no global is imported, so instantiation applies them again
   identically); passive data segments, never dropped; function imports,
   WASI included. What function imports leave out is documented, not
   detected: host-side state (fds, exit status, fuel, the interrupt flag),
   numbers in guest memory that name host resources, and the state of an
   instance whose exports this one imports.

3. **The file has no pointers and names its module.** The codec is
   `src/feature/snapshot/format.zig` and imports only `std`.
   - **Header**: magic `00 7A 73 6E`, a `u32` version (1), and the SHA-256 of
     the module's whole bytes.
   - **Sections** `{id: u8, len: u64, body}`. Ids `0x01`–`0x7F` are known to
     the reader, in increasing order; ids `0x80`–`0xFF` are metadata a reader
     skips. Version 1 has globals (`0x01`: index, Wasm value type, raw bits)
     and memory (`0x02`: index, page size, byte length, the non-zero regions).
   - **Trailer**: CRC32 of everything before it. Little-endian throughout.
   - **Counts are bounded by the bytes left** before anything is allocated.
   - A change a version-1 reader cannot skip bumps the version, and older
     readers refuse the file.

4. **Restore writes into an instance the embedder created from the same
   module**, on either engine and with the usual instantiate. The start
   function and segment initialisation run as always; their effects on memory
   and mutable globals are overwritten, and what they set that is not
   overwritten is the same in every instance by Decision 2. Their effects on
   the host happen again.
   - **Order.** Refuse bytes inside the instance's memory (`FileInMemory`),
     then decode and check everything; refuse a current memory larger
     than the file's (`MemoryTooLarge`) and a file larger than the declared
     maximum or the host's cap (`MemoryLimitExceeded`, decided from the caps,
     as both grows return one failure for every cause); grow through the
     engine's own grow (its failure is `OutOfMemory`); clear the bytes outside
     the regions that are not already zero; write the regions; set the
     globals through `value_conv`.
   - **Nothing is written until every check passed and the grow succeeded**,
     so a refused restore leaves the instance as it was. The instance need not
     be fresh; it must not be in a call.
   - **A different module** is `ModuleMismatch`; a damaged file is the codec's
     `DecodeError`.

5. **Save on one engine, restore on the other.** The file names no engine,
   and save and restore go through the facade's views of memory and globals,
   so either engine reads what the other wrote. Generated code is not
   changed.

6. **In a `-Dsnapshot` build, an interpreter instance keeps its module's
   bytes**, borrowed as ADR-0240 D5 borrows them (`Module.jit_borrowers`),
   for the hash and the check. In a build with both options the two share one
   field. The default build keeps today's lifetime.

7. **The surface is two methods on the Zig facade's `Instance`, outside
   SemVer.**

   ```zig
   pub fn saveSnapshot(self: *Instance, gpa: Allocator) SnapshotError![]u8;
   pub fn restoreSnapshot(self: *Instance, bytes: []const u8) RestoreError!void;
   ```

   `RestoreError` is `SnapshotError`, the codec's `DecodeError`, and
   `FileInMemory`, `ModuleMismatch`, `MemoryTooLarge`, `MemoryLimitExceeded`.
   The names, the error sets and the file format may change in any release;
   `zig_api.md` lists the feature as experimental. No C API.

8. **A snapshot file is trusted input, as a `.cwasm` is.** The docs say to
   restore only files you saved yourself. `docs/threat_model.md` is not
   changed: its scope already leaves out non-default build options. The
   codec still checks bounds, order and the CRC, as a damaged file must be
   refused, not misread.

9. **Compiled in only with `-Dsnapshot`, off by default**, read once as
   `pub const enabled`, as ADR-0240 D12 reads `-Ddebugger`.
   - **Fenced when off.** Decision 6's field is `void`. The methods stay
     declared, and a call is a compile error that names the option.
   - **The default build is unchanged.** In the PR that adds the option, the
     default build's `.text`, `.rodata` and `.data` equal its merge-base's,
     for the CLI and `libzwasm`.
   - **Tests.** Two forced test tiers set `snapshot = true`: the debugger's,
     and one with `-Dsnapshot` alone, the build where Decision 6 rests on this
     option by itself. Both run in `test-all` on the Linux legs.
     `test-snapshot` runs both anywhere, with the two-process runs of
     Decision 10.

10. **wizer is the reference.** A counter module is snapshotted by
    `wasmtime wizer` once, and its output is a committed fixture, so CI needs
    no wasmtime. The tests:
    - the wizer fixture and a restored instance agree, restoring on each
      engine;
    - a host executable run twice: the first run counts and saves, the second
      restores and keeps counting;
    - the same, saved under the interpreter and restored under the JIT;
    - one fixture per refused row, and the codec's round-trip, golden-bytes
      and no-panic tests.

## Alternatives considered

- **Save the dropped flags of data and element segments** instead of refusing
  `data.drop` / `elem.drop`: a third section. Refusing is what wizer does, and
  the flags can be added later without breaking a version-1 file.
- **A C API** now, or the format under SemVer. The first consumer is a Zig
  host; a C surface later breaks nothing, and a frozen format before a second
  kind of state is known would be frozen too early.
- **A snapshot file as untrusted input.** It would bring the feature into the
  threat model's scope and make every field a trust boundary. A hostile file
  sets the guest's memory and mutable globals to values of its choosing,
  which guest code can do itself; the experimental, off-by-default feature
  does not need that boundary yet.
- **Write the state out as a module, as wizer does.** It needs no new loader,
  but it rewrites the module's identity, and a resumed program is then a
  different module from the one the embedder deployed.
- **Snapshot in the middle of a call.** It needs the interpreter's frames and
  has no JIT counterpart.

## Consequences

- **Positive.** A host built with `-Dsnapshot` can stop a guest between calls,
  keep its memory and globals in a file, and resume it in another process on
  either engine.
- **Negative.**
  - **Many modules are refused**, among them any module that uses
    `data.drop` (bulk memory's `memory.init` + `data.drop` pattern) and any
    with an exported table.
  - **Host-side state is not restored.** A program that opened a file finds
    the fd number in its memory naming nothing, or something else.
  - **Two build configurations**, as with `-Ddebugger`; a macOS- or
    Windows-only break of the `-Dsnapshot` suite is not caught by CI.
  - **A `-Dsnapshot` interpreter instance keeps its module's bytes** until
    the Store is deleted.
  - **The check lowers every body at each save and restore**, with no cache.
- **Left for later.** A journal of host calls replayed on restore (durable
  execution on top of this file); a snapshot in the middle of a call; writing
  the restored state out as a module.

## References

- **ADRs:** ADR-0240 (D5, D12).
- **Other:** `docs/threat_model.md` (Scope; "Artifact ↔ runtime");
  `docs/reference/zig_api.md` SemVer; wasmtime 49 `wasmtime wizer`.
