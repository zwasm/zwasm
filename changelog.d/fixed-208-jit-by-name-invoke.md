- **A by-name `Instance.invoke` on a JIT instance resolves the export from the
  compiled table, not by re-parsing the module per call** (#208). Each call
  walked the section list and decoded the export section, so its cost grew with
  the module size; it now reads the name-to-func-index table the compiler
  builds once, and the cost no longer grows with the module.
