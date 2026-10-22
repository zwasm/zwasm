- **A by-name `Instance.invoke` on a JIT instance resolves the export from the
  compiled table, not by re-parsing the module per call** (#792). Each call
  walked the section list and decoded the export section, so its cost grew with
  the module size; it now scans the func-export table the compiler builds once.
