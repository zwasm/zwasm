- **The Zig API's runtime allocates from the allocator passed to `Engine.init`**
  (#835). It took one byte from it and served the store, instances, GC heaps,
  traps and call buffers from `malloc`, so `std.testing.allocator` saw none of
  them. Linear memories with guard pages and JIT code are still mapped from the
  OS. The C API keeps `malloc`.
