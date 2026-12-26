- **Modules whose supertype chains are deeper than 63 are refused**
  (ADR-0241). The core spec leaves the limit to the implementation; 63 is the
  limit wasmparser and the JS API set. Validation and the `.cwasm` load apply
  it.
