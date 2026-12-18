- **The interpreter's native-stack limit is the calling thread's, computed
  once per thread** (#695). An embedder that called one instance from a second
  thread whose stack lay below the first caller's low limit trapped
  `CallStackExhausted` on every call; each thread is now checked against its
  own stack.
