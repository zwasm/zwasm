- **On musl and other non-glibc Linux, a call from a thread other than the main
  one gets that thread's own stack limit** (#533). Every such call trapped
  `call stack exhausted` on the interpreter and the JIT. On musl, `libzwasm.a`
  now takes `pthread_getattr_np` from the embedder's libc.
