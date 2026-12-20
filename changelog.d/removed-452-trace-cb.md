- **`runtime.Runtime.trace_cb` / `trace_ctx`, `runtime.TraceEvent` and
  `runtime.TraceCallback` are removed** (#452). Nothing in zwasm set the
  callback; the interpreter now has one copy of its loop, with no trace test on
  entry, and `interp.dispatch.step` runs one handler and reports nothing. These
  are in the `runtime` namespace, outside SemVer.
