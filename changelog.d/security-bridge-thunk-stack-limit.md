- **A JIT call into another linked instance runs under the calling thread's
  stack limit.** The callee ran under the limit of its own instance's last
  host entry, which was unset or written for another thread, so deep
  recursion past the import could write outside the stack instead of
  trapping `call stack exhausted`. On x86_64 a tail call through a table
  or a funcref from the export the host invoked reached that bridge
  without the caller's runtime, so a trap in the callee was also written
  outside the guest and the call returned as a success.
  [GHSA-4gwq-26wx-5jh2](https://github.com/zwasm/zwasm/security/advisories/GHSA-4gwq-26wx-5jh2).
