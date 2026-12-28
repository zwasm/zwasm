- **On Windows x86_64, the JIT declines a tail call with a `v128` argument.**
  `return_call`, `return_call_indirect` and `return_call_ref` to a function in
  the same module released the copy of the `v128` before the callee read it;
  with a small caller frame the process ended. Such a module now fails to
  instantiate with the reason, on the default engine, `--engine jit`, the
  C API and a `.cwasm`. Other targets are not affected.
  [GHSA-3w6v-vrm5-5hvf](https://github.com/zwasm/zwasm/security/advisories/GHSA-3w6v-vrm5-5hvf).
