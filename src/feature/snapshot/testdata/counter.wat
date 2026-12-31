;; ADR-0242 D10: the counter of the snapshot tests. `counter.wizer.wasm` is
;; this module after `wizer-initialize`, written out by wizer.
(module
  (memory 1)
  (global $count (export "count") (mut i32) (i32.const 0))
  (func (export "wizer-initialize")
    (global.set $count (i32.const 5))
    (i32.store (i32.const 0) (i32.const 5))
    ;; A marker far from address 0, so the saved memory has two regions.
    (i32.store8 (i32.const 60000) (i32.const 0xab)))
  (func (export "next") (result i32)
    (global.set $count (i32.add (global.get $count) (i32.const 1)))
    (i32.store (i32.const 0) (global.get $count))
    (global.get $count)))
