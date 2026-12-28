- **On musl and other non-glibc Linux, the main thread of a process with many
  mappings keeps its stack bounds.** They were lost, so a garbage collection
  during JIT code freed GC objects a JIT frame still held, and deep recursion
  in JIT code ended the process on a fatal signal instead of trapping `call
  stack exhausted`. A collection that cannot find the bounds now frees nothing.
  [GHSA-4vfq-8p28-37j8](https://github.com/zwasm/zwasm/security/advisories/GHSA-4vfq-8p28-37j8).
