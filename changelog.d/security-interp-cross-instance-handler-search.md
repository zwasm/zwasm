- **On the interpreter, an exception thrown by a function imported from the
  instance that defines it is taken by the innermost handler on the call stack,
  as the specification requires.** Before, a function that called into another
  instance could resume after the call that threw; a handler around a
  `call_indirect` or `call_ref` of another instance's function was skipped; and
  a function's handler could take a throw from beyond its own tail call.
