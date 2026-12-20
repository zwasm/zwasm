- **The interpreter does no trace work per instruction** (#680). The loop read
  the frame's pc and checked `trace_cb` on every instruction; on x86_64 (Zen 3,
  ReleaseFast) six shootout fixtures now execute 16–24% fewer instructions.
