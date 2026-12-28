- **On the JIT, a `throw` or a `catch` of a tag with a `v128` parameter is
  declined.** The payload buffer carries 8-byte values, and the JIT moved a
  `v128` through it as if it were one: the catcher received 16 bytes that were
  not the thrown value, including host data, on x86_64 and arm64, the default
  engine, `--engine jit`, the C API and a `.cwasm`. A `.cwasm` compiled by an
  earlier build is refused at load by this release (#788): compile it again
  with `zwasm compile <file.wasm> -o <out.cwasm>`. One compiled by this release or
  later is not affected.
  [GHSA-fxm2-wjmf-rvcg](https://github.com/zwasm/zwasm/security/advisories/GHSA-fxm2-wjmf-rvcg).
