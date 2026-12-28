- **A garbage collection keeps GC objects that a table, an element segment, a
  global or a caught exception still holds.** The JIT and `.cwasm` freed any of
  those, the interpreter all but a global, so a later read could return another
  object's value. A payload caught by reference now stays until the instance
  ends, so heap use grows per such catch.
  [GHSA-j755-vpfv-cm4v](https://github.com/zwasm/zwasm/security/advisories/GHSA-j755-vpfv-cm4v).
