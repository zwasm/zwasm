- **On musl and other non-glibc Linux, a garbage collection that starts while
  JIT code on the main thread is close to its stack limit no longer ends the
  process on a fatal signal.** The collection read the main thread's stack
  bounds with a buffer larger than the stack room the JIT leaves, on every v2
  release (by reading the code). It now reads them once per thread, at JIT
  entry, with a small buffer.
