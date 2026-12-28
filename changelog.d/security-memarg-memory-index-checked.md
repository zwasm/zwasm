- **A load, store, atomic or SIMD memory access whose memory index names no
  memory is refused at validation.** Before, such an invalid module was
  accepted; compiling it on the JIT aborted the process, or the access ran
  against memory 0.
  [GHSA-m6q9-28r2-5m2j](https://github.com/zwasm/zwasm/security/advisories/GHSA-m6q9-28r2-5m2j).
