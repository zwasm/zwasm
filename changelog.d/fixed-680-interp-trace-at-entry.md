- **The interpreter does no trace work per instruction when no trace callback
  is set** (#680). The loop read the frame's pc and checked `trace_cb` on every
  instruction; on x86_64 (Zen 3, ReleaseFast) six shootout fixtures now execute
  16–24% fewer instructions. A callback set while `run` is on the stack takes
  effect at the next `run` entry; clearing one still takes effect at once.
