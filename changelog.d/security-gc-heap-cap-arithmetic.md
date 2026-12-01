- **A GC allocation that reaches the heap's 4 GiB cap no longer aborts the
  process** (#787). The allocation that crossed the cap overflowed the heap's
  size arithmetic. It now fails like any other allocation the heap refuses: a
  trap while the guest runs, a failed instantiation in an initializer.
