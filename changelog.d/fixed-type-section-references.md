- **Validation refuses a type that names a later rec group** (ADR-0241). A
  type's definition may name only types in its own rec group or an earlier
  one, as the spec requires; a reference past that was accepted. A `.cwasm`
  whose embedded module has one is refused at load.
