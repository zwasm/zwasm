- **With a 64-bit memory, an access whose address plus static offset passes
  2^64 no longer aborts the process or reaches past the guest's memory.**
  Before, the released builds aborted on such an access in the interpreter and,
  on x86_64, in the JIT's atomic operations, and a ReleaseFast build let it read
  or write outside the guest's memory.
  [GHSA-8hj8-w3v5-vfgx](https://github.com/zwasm/zwasm/security/advisories/GHSA-8hj8-w3v5-vfgx).
