- **A GC allocation that reaches the heap's 4 GiB cap now traps
  `out_of_memory` on every engine and surface** (#787). Before, the allocation
  that crossed the cap overflowed the heap's size arithmetic and aborted the
  process.
