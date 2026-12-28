- **The validator checks the reference a struct or array accessor takes
  against the instruction's type index.** `struct.get` / `struct.set`, the
  `array.get` / `array.set` family, `array.fill`, `array.copy` and
  `array.init_*` accepted a reference to any struct or array type, abstract
  ones included, and used their own type's layout on it.
  [GHSA-w8xm-g6x6-39jc](https://github.com/zwasm/zwasm/security/advisories/GHSA-w8xm-g6x6-39jc).
