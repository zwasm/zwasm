- **Unreachable code after a reference instruction is typed as the spec
  requires** (#753). After an `unreachable`, `ref.cast`, `ref.as_non_null` and
  `br_on_null` were followed by a value of any type, and `br_on_non_null` took
  a label whose last type is not a reference. A cast now gives its target type,
  the others a reference.
