- **At instantiation, finding which of a module's GC types are equal no longer
  takes time exponential in how deeply their fields name earlier types.**
  Before, a valid module of a few kilobytes held instantiation for hours, past a
  `--timeout` or fuel limit set for the run, on every engine and from a `.cwasm`.
