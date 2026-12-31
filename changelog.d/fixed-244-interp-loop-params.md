- **The interpreter runs a `loop` whose block type has parameters** (#244).
  It trapped `unreachable` on entering one, and a branch back to it dropped
  the values it carries. moonc emits that shape for every `for`.
