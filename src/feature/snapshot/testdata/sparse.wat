;; One page with one non-zero byte from a data segment; `clear_and_grow`
;; zeroes it and grows to 256 MiB, so a file saved after holds no region.
(module
  (memory 1)
  (data (i32.const 0) "\01")
  (func (export "clear_and_grow")
    (i32.store8 (i32.const 0) (i32.const 0))
    (drop (memory.grow (i32.const 4095)))))
