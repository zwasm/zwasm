- **Validation takes two equal GC types of one module as equal however deeply
  their references nest** (#856). A reference to an equal type with another
  index, nested more than 64 rec groups deep, was refused with a type mismatch
  at `struct.get` / `array.get` and the other accessors, at `local.set` and at
  a call argument. Matching an import against another module's export is not
  changed.
