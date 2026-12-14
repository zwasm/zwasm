- **The Zig API reference says SemVer does not cover `Caller.rt`,
  `Memory.backing` or `Engine.c_engine`.** They exist for the library's own
  use, and any release may change or remove them or what is declared behind
  them, such as the fields of `runtime.Runtime`. A type a facade method takes
  or returns stays covered even where one of them also reaches it.
