- **On the interpreter, a loop of tail calls reuses one buffer for the
  callee's locals.** Before, every `return_call` allocated them again and the
  instance kept each allocation until it was freed; no memory limit covered
  them. Once an allocation failed, the process aborted where an
  `out_of_memory` trap was due.
  [GHSA-wm3c-h2wh-69gw](https://github.com/zwasm/zwasm/security/advisories/GHSA-wm3c-h2wh-69gw).
