- **On the interpreter, `return_call_ref` and `return_call_indirect` accept
  the callee types `call_ref` and `call_indirect` accept** (#858). A callee
  whose type was equal with another index trapped `indirect call type
  mismatch`, and a supertype that matched only in shape ran; now the first
  runs and the second traps. The JIT is not changed.
