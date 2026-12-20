- **The interpreter's native-stack limit is the calling thread's, computed
  once per thread** (#695). It was cached on the runtime from the first
  caller, so a call from another thread was checked against the wrong stack:
  it trapped `CallStackExhausted` at once, or was not checked at all. On musl
  a non-main thread still gets the main thread's bounds (#533).
