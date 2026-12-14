# 0239 — arm64 JIT: re-emit a function to widen the branches and literal loads it cannot reach with `imm19`; P6 amended

- **Status**: Accepted (2026-12-14, on PR #824)
- **Date**: 2026-12-08
- **Author**: Junji Takakura
- **Tags**: jit, arm64, codegen, roadmap

## Context

On arm64 a conditional branch (`B.cond`, `CBZ`, `CBNZ`) and a literal load
(`LDR Q`) carry a 19-bit word displacement (`imm19`, about ±1 MiB); `B` and
`BL` carry `imm26` (±128 MiB). When a distance does not fit, `gpr.rel`
records an `out_of_reach` decline note and returns `UnsupportedOp`: the
default engine runs the module on the interpreter without saying so, and
`--engine jit` fails to instantiate (#790). The trap stubs and the SIMD
constant pool (ADR-0042, ADR-0051) follow the body, so in a large function
the early probes, trap checks and constant loads fall out of reach first, as
does a `br_if` or `if` over more than 1 MiB. #790's reproducer, one `br_if`
over 70000 statements (1,120,004 bytes to the target), declines; 60000
compiles.

Two texts bound the answer. ADR-0042 D5: "Single-pass discipline preserved:
the emit phase still walks ZirInstr in linear order; the fixup pass is
bookkeeping over already-emitted bytes (no re-lowering)", with the
Consequence "Single LDR-literal per use site". And P6, which read "Decode →
ZIR → regalloc → emit, four linear passes per function. No multi-pass IR
optimisation." ADR-0153 says a change that would violate P3 or P6 "must stop
for a P-level ADR + user decision". The maintainer, this ADR's author,
decides it with this ADR (2026-12-08). The design was posted on #790 by the
author of PR #818.

## Decision

1. **A breach re-emits the function, widening only the sites that need it.**
   The emit stage runs again over the same ZIR and register allocation. One
   owner emits every relaxable site, numbering them in emission order (the
   site's ordinal), long when the ordinal is in the pass's selected set, short
   otherwise. A short site out of `imm19` reach records its ordinal and marks
   the pass breached; the pass runs to its end, its output is discarded, and
   the next pass widens what was recorded: the short sites that breached, the
   short sites at or above 90% of the reach (which the widening could push
   out), and every long site, so the selected set only grows. The first pass
   with no breach is the result.

2. **At most four emits.** Pass 0 emits every site short; passes 1 and 2 widen
   the recorded set; pass 3 widens every relaxable site, which then cannot
   breach `imm19`. Should pass 3 still report a breach, the function is
   declined with a decline note that says so. A long form that cannot reach
   declines, with a note, as `rel` does: a long branch past `imm26`, a long
   literal load past its reach, a function larger than 128 MiB.

3. **Below the reach, the bytes do not change, and that is measured before
   the code merges.** A function in which no short site breaches is emitted
   once, every site short, to the bytes the emitter produced before this
   decision. Before the code merges, three measurements are taken on its final
   head against its merge base: byte identity of the functions below the
   reach; compile time below the reach (P3), not slower than the merge base
   beyond run-to-run noise; and time to first call of a module past the
   reach, against today's interpreter fallback.

4. **The relaxable sites and their long forms.**

   | Site | Short form | Long form | Long form reaches |
   |---|---|---|---|
   | `B.cond` (trap checks, prologue stack / interrupt / fuel probes, back-edge polls) | `B.cond target` | `B.!cond +8 ; B target` | ±128 MiB (`imm26`) |
   | `CBZ W` (the skip of an `if`) | `CBZ Wt, target` | `CBNZ Wt, +8 ; B target` | ±128 MiB |
   | `CBNZ W` (`br_if`, forward and backward; `br_on_null`, `br_on_cast`, `br_on_cast_fail`) | `CBNZ Wt, target` | `CBZ Wt, +8 ; B target` | ±128 MiB |
   | `LDR Q` literal (the constant pool) | `LDR Qt, literal` | `ADR X16, #pad ; ADD X16, X16, #hi12, LSL #12 ; LDR Qt, [X16, #lo12]` | forward, 16 MiB − 16 |

   `pad` (0–15) makes the remaining distance a multiple of 16, as the scaled
   `LDR Q` offset requires. A long branch writes no register and no flag. The
   long forms are PC-relative within the function, so the linker, `.cwasm` and
   the emitter's output record are unchanged. Not relaxable: `B` (`imm26`
   already); a skip inside one op, which takes `gpr.rel` and declines out of
   reach; a call between functions, which the linker patches with `imm26`.

5. **Rules the long forms put on the emitter.**
   - The long literal load writes X16, an op-handler scratch outside the
     allocatable registers (`abi.zig`); a handler must not hold a value of its
     own in X16 across a SIMD constant load. A comment where the long form is
     emitted states it.
   - A displacement that spans a relaxable site is taken from `gpr.rel` with
     the offsets of the span's two ends, after the span is emitted, never
     written as a word count that changes when the site is long. This keeps
     P6's "a repeat may change only which of those branches and loads take
     their long form" true; a skip counted by hand does not meet it.
   - An ordinal names the same site in every pass, so no emission decision
     before the last relaxable site may depend on a byte offset. A broken
     ordinal widens the wrong sites (extra passes, past the last a decline),
     not wrong code: each site is patched for the form it was emitted in.

6. **The long forms are executed in CI, not only compiled.** In production
   only an arm64 build executes one, and only in a function past 1 MiB.
   - A comptime build option, part of the code change, forces relaxable sites
     where their form is decided: none (the default), all (every function
     emitted once), or a seeded random choice per site (long and short side
     by side).
   - A CI lane on the aarch64-linux leg runs the JIT-executing test runners
     with the option forced, so the spec corpus runs through the long forms.
     The lane is a gate definition (ADR-0212 D1) and lands in its own PR.
   - A test executes a function past 1 MiB that resolves with some sites long
     and some short, so the long forms run with large displacements, which the
     small spec functions never give them. A test also executes the all-long
     form.

## P6 amended; ADR-0042 D5

**P6, original wording** (ROADMAP §2): "Decode → ZIR → regalloc → emit, four
linear passes per function. No multi-pass IR optimisation." Glossary:
"**Single-pass** — decode → ZIR → regalloc → emit, four linear passes per
function. Not "no IR" (the cranelift winch sense)."

**P6, new wording** (edited in place): "Decode → ZIR → regalloc → emit, four
linear stages per function. Emit runs once per compiled function, except that
a function whose code exceeds the reach of an arm64 `imm19` branch or literal
load may be emitted again over the same ZIR and register allocation, four
emits in total at most, and a repeat may change only which of those branches
and loads take their long form (ADR-0239). No multi-pass IR optimisation."
Glossary: "**Single-pass** — decode → ZIR → regalloc → emit, four linear
stages per function; only the emit stage may repeat, as P6 bounds it. Not
"no IR" (the cranelift winch sense)."

**Why the mismatch existed.** P6 counts stages and says nothing of an
encoding that cannot reach its target, an edge case it did not anticipate.
arm64's `imm19` exposed it (#790): widening the sites that need it takes a
second emit, which "four linear passes" did not allow. That is ROADMAP
§18.1's third bullet, as ADR-0071 was for P14. "Passes" becomes "stages"
because `shared/compile.zig` runs more walks per function than four (lower,
loop info, hoist, liveness, regalloc, coalesce, emit; hoist rewrites the ZIR,
ADR-0031), and its trace calls each traced walk a pass.

**What the new sentence does not admit**: a second regalloc, a re-emit to
shorten code, a repeat of any stage but emit, or a repeat for an encoding
other than arm64 `imm19` (`imm26` included). Any of those is a change of P6
and goes through ROADMAP §18.

**x86_64 needs no counterpart.** Its branches to labels, trap stubs and other
functions use `rel32` (±2 GiB); the `rel8` skip in `br_table`'s case chain is
not a label branch: it spans one case and declines past 127 bytes. Both
backends then reach past ±1 MiB for these branches (P7).

**ADR-0042 D5.** ADR-0042 does not define "re-lowering". Read as "the
function's machine code is not generated again", "(no re-lowering)" stops
holding for a function emitted again; read as "the Lowerer does not run
again", it still holds. "Single LDR-literal per use site" stops holding at a
widened load. ADR-0042 keeps its status, with a dated note at D5 that says
the same; the branch half of this decision has no counterpart there.

## Alternatives considered

### Alternative A — one retry, with every relaxable site long

- **Sketch**: the selective form with the selection fixed to "all": two
  emits at most, no 90% rule, no ordinals.
- **Why rejected**: in a function that breaches, A makes every relaxable site
  long; the selective form, only those that need it. The run-time difference
  is not measured; A remains the fallback if the selection proves costly.

### Alternative B — islands of veneers in the stream, no re-emit

- **Sketch**: Cranelift's `MachBuffer`: emit short and, before the nearest
  pending fixup's deadline, emit `B over ; island ; over:` with a `B` veneer
  per pending branch.
- **Why rejected**: the most new machinery (deadlines, island placement, a
  margin in place of a per-op worst-case size zwasm does not have). An
  `LDR Q` literal cannot use a veneer, so the constants move into the islands
  (ADR-0042's rejected Option C) or go long anyway. An island is jumped over,
  every iteration inside a loop. It would have left P6 and D5 untouched.

### Alternative C — every relaxable site long, always

- **Sketch**: every relaxable site long in every function, or only when a
  size bound computed before emit says the function may pass the reach.
- **Why rejected**: the cost of the long forms (Consequences) lands on every
  function. A sound bound needs a worst-case size for every op, which exists
  nowhere, would drift with every handler, and costs one more walk. It would
  have needed one emit, and the default suite would cover the long forms.

### Alternative D — keep declining

- **Why rejected**: one function past `imm19` sends its whole module to the
  interpreter, silently under the default engine, and `--engine jit` cannot
  run it. arm64 Linux is a primary target.

### Alternative E — `ADRP` + `LDR Q [Xn, #lo12]` for the literal load

- **Sketch**: the form #790 lists as an open question: two instructions,
  ±4 GiB.
- **Why rejected**: `ADRP` encodes the distance in 4 KiB pages from its own
  page, so its immediate depends on where the linker places the function: a
  new relocation, applied at every link (including a `.cwasm`'s re-link at
  load) and serialized in `.cwasm`. It answers only the loads.

### Alternative F — the constant pool and the trap stubs before the body

- **Sketch**: emit the pool and the stubs first, so every literal load and
  trap check is backward, with a known distance, and its form is chosen at
  the site.
- **Why rejected**: the entry is no longer the first byte. Either every call
  enters through a `B` over the pool, or a per-function entry offset is
  applied wherever the shared linker (also x86_64's) uses a function's offset
  (call patching, the thunks' `BL`, the entry accessors, table pointers
  computed at load) and serialized in `.cwasm`; the trap registry and code
  map would have to say which start they mean. ADR-0051's constants are
  appended during emit, so they would have to be known before it. Forward
  `br_if` and `if` still need a mechanism; E or F for the loads with re-emit
  for the branches keeps the costs of both and still amends P6.

### Alternative G — a bound of three emits

- **Sketch**: short, one selective pass, then all-long.
- **Why rejected**: a function can be built that needs a second selective
  pass (widening many constant loads pushes a branch below 90% of the reach
  past it); this bound sends it all-long one pass earlier. Whether a real
  module needs it is not known.

Insert-and-shift (widen in place and move what follows) was not taken: every
recorded offset and every PC-relative word across an insertion point would
need adjusting, including the skips inside one op, which are recorded nowhere.

## Consequences

- **Positive**: a function past 1 MiB can compile on the arm64 JIT (±128 MiB
  for branches, 16 MiB − 16 to the pool). P6 bounds the repeat itself.
- **Negative**: a function that breaches costs two to four full emits; peak
  memory stays about one code buffer (a breached pass's output is freed). In
  it each widened trap check is 4 bytes longer and takes a branch on its fast
  path, each widened `if` or `br_if` adds an instruction on one path and a
  taken branch on the other, and each widened load is 8 bytes longer and
  writes X16; the 90% rule widens some sites that did not breach.
- **Negative**: the long forms, the retry and the 90% rule run in production
  only in functions past 1 MiB; Decision 6 is what executes them otherwise.
- **Negative**: the rules of Decision 5 bind every future handler that emits
  a relaxable site or a SIMD constant load.
- **Still declined**: a function larger than 128 MiB, a constant load more
  than 16 MiB − 16 before the pool, a skip inside one op past `imm19`; and per
  module, a call between functions more than ±128 MiB apart, which the linker
  refuses with `DisplacementOverflow`. #818's author reports that the module
  behind #790 also needed such calls, which the author's fork adds with
  veneers; this decision does not. #784 (an f32 / f64 spill past 32760 bytes)
  is a separate limit a large function also meets.
- **Determinism**: which sites widen depends only on offsets in the function's
  own buffer; under the forced random pattern, also on the seed.
- **AOT**: the AOT path calls the same emit; a `.cwasm` gains no relocation.
- **Measured cost**: nothing recorded yet; Decision 3's measurements are
  entered here, with a Revision history row, when the code merges.
- **Neutral / follow-ups**:
  - the CI lane of Decision 6, in its own PR;
  - when the code merges: Measured cost;
  - deciding a backward site's form at emit, its target being known.

## References

- zwasm/zwasm#790 (the decline, the design), #818 (the code), #784
- ROADMAP §2 P3 / P6 / P7, §18.1-18.2, glossary "Single-pass"
- ADR-0042 (D5), ADR-0051, ADR-0071 (P14 sharpened in place), ADR-0153 and
  ADR-0181 (single-pass), ADR-0212 D1 (gate definitions)
- Cranelift `MachBuffer` (`cranelift-codegen` 0.137.2, `machinst/buffer.rs`)
- Files: `src/engine/codegen/shared/compile.zig` (the stages);
  `src/engine/codegen/arm64/emit.zig`, `op_control.zig` (the sites)
