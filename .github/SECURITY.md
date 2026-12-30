# Security Policy

zwasm is a WebAssembly runtime: it loads and executes **untrusted `.wasm`
bytecode** in the same process as the host. Memory safety and sandbox
integrity are therefore first-class concerns, and we take reports seriously.

zwasm is maintained by a small group. This policy states what that group can
keep doing, not what a larger project could promise: the deadlines and
advisories below cover [tier 1](#security-tiers). As the project gains
maintainers it will widen: more of zwasm in tier 1, an advisory for every
finding, and fixes prepared in private before they are released.

## Supported versions

zwasm v2's first stable release is **`v2.0.0`**. Security fixes land on the
`main` branch and the latest `v2.x` release. Older `v1.x` tags are frozen and no
longer receive updates.

| Version         | Supported |
|-----------------|-----------|
| `v2.x` / `main` | ✅ |
| `v1.x` (frozen) | ❌ |

## Security tiers

| Tier | What it covers | A vulnerability in it |
| --- | --- | --- |
| 1 | On Linux x86_64 and aarch64, on the interpreter and the JIT: modules that use Wasm 1.0, Wasm 2.0 and, of Wasm 3.0, exception handling (the `try_table` form; the legacy `try` / `catch` form is not supported), tail calls, memory64, multi-memory, extended constant expressions and relaxed SIMD, with WASI 0.1. This covers the released Linux binaries, and `libzwasm` built from a release tag with the default options, `-Dwasi=p2` or `-Dcompiler-rt=true`, in Debug or ReleaseSafe. Also a breach of goal 4 (grants) on Linux, whatever the module uses or which engine runs it. | Released and announced as the sections below say. |
| 2 | Everything else the default build ships: GC and typed function references, threads (atomics), the component model with WASI 0.2 and 0.3, `wasi:http` and `zwasm serve`, AOT (`zwasm compile`, `.cwasm`, `--cache`), every feature on macOS aarch64 and Windows x86_64, and the rest of the default build. | Recorded privately and fixed in order of severity, on the scale GitHub advisories use, a critical one ahead of feature work. No release deadline or advisory is promised; an advisory may still be published. The release that fixes it lists it under **Security** in the [CHANGELOG](../CHANGELOG.md). |

A defect is tier 1 if a module that uses only tier 1 features can cause it on
Linux, on the interpreter or the JIT. Otherwise it is tier 2. A module counts
as using a feature when it contains its constructs, valid or not. A breach of
goal 4 on Linux is always tier 1: a host call that gives a guest something it
was not granted. What a guest could reach after breaching goal 1 does not count
as goal 4 here.

Out of scope: other targets and other build options, ReleaseFast and
ReleaseSmall among them, also when set through a Zig dependency's `.optimize`.

CI runs the test suites, the spec testsuite among them, on all four targets
for every code change, for both tiers; some tests are skipped on Windows. In
either tier the maintainers may know of a vulnerability before it is published.
Once a fix is ready, tier 1 has a deadline for releasing it; tier 2 has none.

A part of zwasm can join tier 1, by an amendment to
[ADR-0237](../.dev/decisions/0237_security_policy_states_what_the_maintainers_can_keep.md),
once the reason given there for keeping it in tier 2 no longer holds. A
vulnerability classified before the tiers (January 2027) whose fix is in the
first release after them is released and announced as if it were in tier 1.

## Reporting a vulnerability

**Please do not open a public issue or Discussion for security problems.**

Report privately via GitHub's **[Private Vulnerability Reporting](https://github.com/zwasm/zwasm/security/advisories/new)**
(the "Report a vulnerability" button under the repository's *Security* tab).
If that is unavailable to you, open a minimal public Discussion asking a
maintainer to reach out — **without any exploit detail** — and mention
`@chaploud` and `@jtakakura`.

Please include, where possible:

- affected version / commit and target (`aarch64-macos`, `x86_64-linux`,
  `aarch64-linux`, or `x86_64-windows`) and execution mode (interpreter / JIT / AOT);
- a minimal `.wasm` (or `.wat`) reproducer and the exact CLI / embedding call;
- the observed impact (host memory corruption, sandbox escape, WASI capability
  bypass, denial of service, etc.).

We aim to acknowledge a report within a few days. Because this is a
small, resource-limited project, please allow reasonable time for a fix
before any public disclosure.

## Scope

In scope: host memory corruption or an abort of the host process from a
malformed or adversarial module, sandbox / WASI-capability escapes, JIT
code-generation bugs with a security impact, and unbounded resource use that
the documented limits (fuel, timeout, memory ceiling) fail to contain.

Out of scope: behaviour of untrusted guest code that stays *within* the
sandbox, and misuse of the embedding API in ways the documentation warns
against.

For the trust boundaries, the settings that relax them, and how a report is
classified, see [the threat model](../docs/threat_model.md).

A report about tier 2 is taken privately in the same way. The CHANGELOG
entry credits the reporter, unless they ask not to be named. If the report
comes with a disclosure date, a public issue names the affected configuration
by that date; if exploitation is seen in use, as soon as that is confirmed.

## When a fix is released

This section and the next cover tier 1. A fix is ready when it has passed CI
and review. How soon it is released depends on the
[security goal](../docs/threat_model.md#security-goals) that was breached:

| Breach | Release |
| --- | --- |
| Goals 1, 3 and 4 (sandbox, isolation, grants): a guest reads, writes, runs or reaches something it was not given | Within 30 days of the fix being ready, or within 14 days if it was reported from outside. The fix is merged on the day of the release. |
| Goal 2 (host integrity) or goal 5 (limits): the host process stops or misbehaves, or a set limit does not hold, and the guest gains nothing | The next release, whatever its reason, and no later than 30 days after the fix is ready. |

Security releases are batched: at most one every two weeks, carrying the
fixes that are ready. Two things override that: a report from outside that
comes with a disclosure date, and exploitation seen in use. Either is
released as soon as its fix is ready.

A fix in the second row, or in tier 2, may reach `main` before the release. Build from
`main` if you cannot wait.

## Advisories

A [security advisory](https://github.com/zwasm/zwasm/security/advisories) is
published with the release that carries the fix, for:

- a breach of goals 1, 3 or 4 in tier 1;
- anything in tier 1 reported from outside, whatever goal it breaches.

A breach of goal 2 or 5 that the maintainers found themselves has no
advisory. It is listed under **Security** in the
[CHANGELOG](../CHANGELOG.md) section of the release that fixes it.

An advisory says what a guest could do, which versions are affected and which
version fixes it. The tests the fix adds are the reproduction.

## Hardening the host

zwasm ships deny-by-default WASI capabilities, fuel metering, a wall-clock
timeout, a memory ceiling, W^X JIT pages, and signal-handled traps. See
[the README](../README.md#embedding) and
[the CLI reference](../docs/reference/cli.md#run) for how to configure these
limits.
