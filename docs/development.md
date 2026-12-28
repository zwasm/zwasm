# Developing zwasm

This is the single entry point for building, testing, and contributing to
zwasm on a fresh machine. If any other document disagrees with this one about
the development environment, this one wins (design/architecture questions are
owned by [`.dev/ROADMAP.md`](../.dev/ROADMAP.md)).

**The short version: you need Zig 0.17.1 and `wasm-tools`.** The authoritative
test gate is GitHub CI, which runs the 3-OS matrix on every pull request
(every leg blocking) — you do not need multiple machines, SSH hosts,
Nix, or any maintainer-specific setup to contribute.

## Quick start

```sh
git clone https://github.com/zwasm/zwasm
cd zwasm
zig build                # compile the CLI + library
zig build test           # unit tests
zig build test-all       # every enabled test layer (what CI runs)
zig fmt src/             # format before committing
```

`zig version` must print `0.17.1` — the project pins it exactly
(`.github/versions.lock`, `flake.nix`). Get it from
[ziglang.org/download](https://ziglang.org/download/) or via the Nix shell
below.

## Build options

The complete `-D` surface (`zig build --help` is always authoritative):

| Option | Values (default first) | Effect |
|---|---|---|
| `-Dwasm` | `v3_0` / `v2_0` / `v1_0` | Wasm spec level. Below `v3_0` the build leaves out memory64, the GC struct, array and i31 code, and the JIT's exception-handling and tail-call code; `v1_0` also leaves out the interpreter's Wasm 2.0 handlers and part of the JIT's SIMD code. The validator, the lowering and the rest stay, so the level is not a limit on which modules are accepted: one that uses a later proposal may run or be refused, and one case aborts on the JIT (#844; ADR-0073) |
| `-Dwasi` | `p3` / `p2` / `p1` / `none` | Ordered WASI tier. `p2` = Component Model + WASI-P2 host; `p3` adds Preview-3 native async; `p1` is the lean opt-out (strips the whole component subsystem). `none` builds the same code as `p1` today (#810) |
| `-Dengine` | `both` / `jit` / `interp` | Meant to select the engines compiled in. Today only `--version` reads it: every value builds both engines (#809) |
| `-Dstrip` | `false` / `true` | Strip debug info from the CLI binary |
| `-Dsanitize` | `off` / `address` / `thread` | ASan+UBSan / TSan (Mac + Linux only — a Windows target rejects a non-`off` value at configure time rather than silently building unsanitized) |
| `-Dcompiler-rt` | `false` / `true` | Bundle Zig compiler-rt into `libzwasm.a` for non-Zig linkers (`__zig_probe_stack` etc.) |
| `-Dtrace-ringbuffer` | `false` / `true` | Compile in the diagnostic trace ringbuffer |
| `-Dtrace-stackprobe` | `false` / `true` | Compile in the JIT stack-probe diagnostic prints |
| `-Ddebugger` | `false` / `true` | Compile in the interpreter debugger and its Zig API (ADR-0240). The default build is byte for byte the one without it |
| `-Dsnapshot` | `false` / `true` | Compile in snapshot / restore (ADR-0242). So far it only makes an interpreter instance keep its module's bytes, for the check of ADR-0242 D2. The default build is byte for byte the one without it |
| `-Dtest-filter` | (string) | Run only matching tests in every unit suite (`zig build test`, `test-wasi-p2`) |

There is no separate GC flag: WasmGC ships with `-Dwasm=v3_0` (the default),
and the wasm level is the strip lever.

## Tools: required vs optional

| Tool | Status | Used for |
|---|---|---|
| Zig 0.17.1 (exact) | **required** | everything |
| git | **required** | everything |
| [wasmtime](https://wasmtime.dev/) | optional | differential oracle in some suites — absent = those comparisons **skip**, never fail |
| Nix (flakes) | optional | reproducible dev shell (`nix develop`), fixture regeneration shells |
| `yq` (mikefarah v4) | optional | `.dev/debt.yaml` ledger checks in the pre-commit hook — guarded, prints an install pointer if missing |
| [wasm-tools](https://github.com/bytecodealliance/wasm-tools) | **required** | the default `zig build` installs `zwasm-spec-wasm-2-0-assert`, which embeds `spectest.wasm` generated from `test/spec/spectest.wat`; absent = the build **fails**, it is not guarded |
| hyperfine / wabt | optional | benchmarks, fixture tooling — all guarded |

The committed test corpus (spec suite, WASI conformance, real-world `.wasm`
fixtures) runs with **no toolchain beyond Zig and `wasm-tools`**. Regenerating
fixtures from source is a maintainer task, with the toolchains `flake.nix` pins
in the `gen` shells (MoonBit is installed by hand:
`test/realworld/p10/moonbit/PROVENANCE.md`) — contributors never need it; the
`.wasm` files are committed.

## Test layers

| Command | What it runs |
|---|---|
| `zig build test` | unit tests (all zones), incl. the official `wasm32-wasip3` conformance corpus |
| `zig build test-spec` | Wasm spec testsuite (1.0/2.0/3.0) |
| `zig build test-wasi-p1` | WASI 0.1 fixture suite |
| `zig build test-wasi-p1-official` | official wasi-testsuite `wasm32-wasip1` corpus, `interp` + `jit` lanes. **Not in `test-all`** — see below |
| `zig build test-wasi-p2` | unit tests of the `-Dwasi=p2` build (no WASI 0.3 async) |
| `zig build test-realworld` / `test-realworld-run` | real-world `.wasm` fixtures (parse / run) |
| `zig build test-all` | all of the above except `test-wasi-p1-official` (the CI core gate) |
| `zig build lint -- --max-warnings 0` | project linter |

`test-wasi-p1-official` is the one layer `test-all` does not carry. The corpus
is not green (D-583 carries the live count — no copy of it here, that is what
went stale last time), so CI runs it as its own **blocking** step in the `gate`
job, on every PR and on the merge. What makes that placement possible is the
ratchet in `test/wasi/official_runner.zig`: linux and macOS are at baseline 0
and must stay there, while the Windows leg carries a `known_table` of the
currently-failing names — those are tolerated, anything else is not, and a
listed test that starts passing fails the run so its entry gets removed with
the fix. The table is written for CI's windows-2022 runner; a local Windows 11
box fails one more (D-583), and that is the box disagreeing with the runner,
not the table being wrong. It is not part of the local `gate_commit.sh` /
`gate_merge.sh` flow, so run it directly when touching WASI preview1. When
D-583 discharges, the step joins `test-all` and this paragraph goes away
(ADR-0208 D2, ADR-0225).

## The merge gate — CI is authoritative

`main` is protected: every change lands via a branch → pull request → the
required **`ci-required`** status check. CI runs
[`scripts/ci_gate.sh`](../scripts/ci_gate.sh) on **all three supported OSes**, as
four legs — macOS aarch64, Linux x86_64 and aarch64, Windows x86_64. Your PR
gets the *core* gate: fmt
+ `test-all` + the rust-host consumer + the test-discovery guard + the
ReleaseSafe-runner floor guard (ADR-0177) + the unit tests built
ReleaseSafe (Linux and Windows legs; the mode every release binary is built
in) + the check that the default CLI holds no debugger function (Linux legs;
ADR-0240 D12) — plus
`test-wasi-p1-official`, which blocks from a step of its own rather than from
inside the script (ADR-0225). The extended
static/build checks (lint, the build-option DCE matrix, AOT cross-compile,
`zone_check`) run on the merge to `main`, not per PR — they are ~11
cold-cache ReleaseSafe builds per leg and would dominate every PR's
wall-clock. That run skips the core gate when the queue run passed the same
commit (#691). A failure of that
`main` run is reported as a comment on the open `ci:main-failure` issue, since
the run's actor is the merge queue's bot and GitHub notifies nobody (#312).
All four legs are blocking (ADR-0211 D3, #545). There is no additional hidden gate
beyond CI.

A green `zig build test` / `test-all` on a single OS is **not** sufficient
evidence for changes that touch platform branches, ABI boundaries, or feature
flips — each OS masks the other two's failures (a POSIX run says nothing about
Windows; aarch64 nothing about x86_64). Let the 3-OS PR gate judge those.

Doc-only pushes (Markdown, `docs/`, `.dev/`, `.claude/`, `LICENSE` — the list
is `scripts/gate_exclusions.regex`) skip the heavy 3-OS legs automatically and
are gated by the fast `doc-truth` job instead. The decision is per push, not
per PR: a doc-only push rides on the previous head's `ci-required` when that
succeeded, and pays in full after a failed or cancelled one; the merge queue's
own run gates the merged tree regardless, by running the gate on it or by
proving it identical to a tree the PR run gated (ADR-0227).

To run what CI runs, locally, on your own machine — the script defines the
leg's content except for the one blocking step beside it:

```sh
bash scripts/ci_gate.sh                    # core (fmt + test-all)
ZWASM_CI_RELEASESAFE_UNIT=1 bash scripts/ci_gate.sh  # + the ReleaseSafe unit tests (the Linux + Windows rows)
ZWASM_CI_MUSL_UNIT=1 bash scripts/ci_gate.sh  # + the musl unit tests (the x86_64-linux row)
ZWASM_CI_EXTENDED=1 bash scripts/ci_gate.sh  # + lint/DCE/AOT/zone checks (Unix)
ZWASM_CI_CORE=0 ZWASM_CI_EXTENDED=1 bash scripts/ci_gate.sh  # extended alone (the push to main)
zig build test-wasi-p1-official            # the blocking step outside the script
```

On Apple Silicon the extended lines build the DCE matrix for x86_64-linux as
well as natively. CI's macOS leg leaves those nine builds to its x86_64-linux
leg; add `ZWASM_CI_DCE_NATIVE_ONLY=1` to run what that leg runs.

## Cutting a release

Releases are cut by hand, by a maintainer, and never by automation acting on
its own (ADR-0156). Three manual steps; the rest is the `release` workflow.

1. **Dispatch `release_prep`** with the version:
   `gh workflow run release_prep.yml --repo zwasm/zwasm -f version=X.Y.Z`.
   SemVer against the previous tag — `git log v<previous>..main --no-merges`
   is the input to that call. It folds `changelog.d/` into a dated CHANGELOG
   section, bumps `.version` in `build.zig.zon`, and pushes the commit as
   `release/vX.Y.Z`; its job summary prints the `gh pr create` line.
2. **Merge the release PR through the queue.** Edit the section on that
   branch first if it needs it.
3. **Push the tag.** `git tag -a vX.Y.Z -m "<one-paragraph summary>" &&
   git push origin vX.Y.Z`. Annotated, on the merge commit of the release
   PR: the message is what `git show vX.Y.Z` prints, and it is the only
   place a reader sees the release described without the CHANGELOG open.

Pushing a `v*` tag triggers `.github/workflows/release.yml`, which builds
and packages all four targets in ReleaseSafe (macOS aarch64, Linux
x86_64/aarch64, Windows x86_64), attests each archive's build provenance,
then creates the GitHub Release with the archives and `SHA256SUMS`. A user
checks an archive with `gh attestation verify <archive> --repo zwasm/zwasm`.
The workflow runs no tests: the tag's
correctness rests on the commit's queue run (the core gate) and its `main`
run (the extended checks), so check the `main` run completed before pushing
the tag. The Release
notes are GitHub's generated pull-request list unless a Release for the tag
already exists — to hand-write them, create the Release (with the CHANGELOG
section as its body) before the workflow reaches that step, or edit it
after. Nothing else in this repository needs touching.

**One step is outside this repository and is not automated: the Homebrew
formula.** `zwasm/homebrew-tap`'s `Formula/zwasm.rb` pins the release URL
and its sha256, so until it is updated `brew install zwasm/tap/zwasm` still
installs the previous version — while the README points readers at exactly
that command. The formula carries three URLs and three sha256 values; take
them from the Release's `SHA256SUMS`, not from a local build. Update the
formula as part of the release, not after someone reports it. Downstream
bindings that vendor this repository (`zwasm-rust-sdk`) pin the tag in
their own docs and are their maintainers' step, not this one.

## Git hooks (recommended)

The repo ships its hooks in `.githooks/` (fast static checks at commit,
cheap ratchet audits at push). Activate them once per clone:

```sh
git config core.hooksPath .githooks
```

The Nix dev shell does this automatically; on a plain checkout it is this
one command. The hooks are advisory helpers — CI re-checks everything.

## Nix (optional)

```sh
nix develop            # pinned Zig + wabt + wasmtime + wasm-tools + lldb
nix develop .#bench    # + hyperfine, for benchmarks
```

Maintainer-only shells: `.#gen` / `.#gen-wasip3` (fixture regeneration
toolchains — see [`.dev/toolchain_provisioning.md`](../.dev/toolchain_provisioning.md)),
`.#rust-host` (the Rust embedding-consumer test).

## Things you may see referenced but do NOT need

- **Remote pre-flight scripts** (`scripts/gate_merge.sh`,
  `scripts/run_remote_*.sh`): an *optional* way to run `zig build test-all`
  on spare x86_64 Linux / Windows machines before opening a PR. That is one
  step of each CI leg, not the leg — the script's header names what it leaves
  out. CI is the authoritative gate — you never need these. To use them, copy
  [`scripts/dev_hosts.env.example`](../scripts/dev_hosts.env.example) to
  `scripts/dev_hosts.env` (gitignored) and point the three values at your own
  hosts; every remote-gate script sources it. No host name is baked into the
  repo, so until you write that file `gate_merge.sh` simply skips the remote
  legs.
- **Gitignored local scratch**: a few scripts probe gitignored local paths and
  skip cleanly when they are absent. No build, test, or review path requires
  any file outside the committed tree.
- **Reference clones** (`~/Documents/OSS/...` paths in `.dev/` docs): a local
  layout for reading other runtimes' source
  ([`.dev/reference_clones.md`](../.dev/reference_clones.md)) — not required
  to build, test, or review.
- **`.claude/`**: AI-agent workflow scaffolding (skills, session rules).
  Interesting as documentation of how the project is developed, but nothing
  in it is needed to contribute by hand.

## Project conventions (pointers)

- **Where decisions live**: [`.dev/ROADMAP.md`](../.dev/ROADMAP.md) (mission /
  architecture / phase plan — the design SSOT),
  [`.dev/decisions/`](../.dev/decisions/) (ADRs),
  [`.dev/debt.yaml`](../.dev/debt.yaml) (tech-debt ledger),
  [`.dev/lessons/`](../.dev/lessons/) (observational notes).
- **Language policy**: code, comments, commits, docs — English.
- **Layering**: `src/` is organized in import-ordered zones (support/platform
  → ir/runtime/parse/validate → interp/engine/wasi → cli/api); enforced by
  `scripts/zone_check.sh`. See [`.claude/rules/zone_deps.md`](../.claude/rules/zone_deps.md).
- **Contribution flow, license, review expectations**:
  [`.github/CONTRIBUTING.md`](../.github/CONTRIBUTING.md).
- **Using zwasm (not developing it)**: [`docs/tutorial.md`](tutorial.md).
