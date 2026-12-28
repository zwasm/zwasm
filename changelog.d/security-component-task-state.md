- **A component's `cabi_realloc` or post-return can no longer call a host
  function.** The Component Model forbids such a call; zwasm ran it while the
  host held its own memory across the call. It now traps (`HostTrap`). The
  check costs about 0.5 ns per host call.
  [GHSA-vjh7-pvr4-hq2x](https://github.com/zwasm/zwasm/security/advisories/GHSA-vjh7-pvr4-hq2x).
