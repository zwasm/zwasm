- **`-Dengine` and `-Dwasi=none` do not change what is built** (#809, #810).
  A `-Dengine=interp` binary still carries the JIT and AOT code (`--engine jit`
  and `zwasm compile` work), and a `-Dwasi=none` binary still carries the WASI
  preview1 host; only the `--version` line differs. The README and
  `docs/development.md` now say so.
