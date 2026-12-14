- **JIT SIMD constants are 16-byte aligned in memory for every function**
  (#788). The linker packed function bodies back to back, so a constant pool
  padded to 16 bytes inside its own function landed misaligned in the code
  block for every function after the first. The linker now starts each body
  on a 16-byte boundary. `.cwasm` files from earlier builds (`v0.5`) are
  refused and need recompiling.
