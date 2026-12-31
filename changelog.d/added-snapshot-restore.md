- **The Zig API can save an instance's memory and globals to a file and
  restore them, in a build with `-Dsnapshot`** (#848, ADR-0242).
  `saveSnapshot` and `restoreSnapshot` work between calls, on either engine,
  so a program saved in one process keeps going in another. Modules with state
  the file cannot carry are refused. Experimental, outside SemVer; the default
  build is unchanged.
