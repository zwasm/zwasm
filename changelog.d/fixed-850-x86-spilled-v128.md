- **The JIT and AOT compile a function whose v128 value spills at a call
  argument, a call result, a return, `global.get` or `global.set` on x86_64,
  or at a return on arm64** (#850). They declined it with `UnsupportedOp`, and
  the interpreter does not run SIMD, so such a module ran on no engine; Blood's
  default SIMD benchmark build is one.
