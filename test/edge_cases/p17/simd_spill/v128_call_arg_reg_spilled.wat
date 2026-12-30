;; #850 fixture: six v128 call arguments (SysV: xmm0-5; Win64: by pointer).
;; Enough v128 values are live that the register allocator spills the value
;; at that site. Before #850 the JIT declined the function there
;; (`resolveXmm` rejected the spilled vreg). Expected value from wasmtime
;; 49.0.4.
(module
  (func $f (param v128 v128 v128 v128 v128 v128) (result i32)
    (local $acc v128)
    (local.get 0)
    (i32x4.mul (i32x4.splat (i32.const 3))) (local.get 1) (i32x4.add)
    (i32x4.mul (i32x4.splat (i32.const 3))) (local.get 2) (i32x4.add)
    (i32x4.mul (i32x4.splat (i32.const 3))) (local.get 3) (i32x4.add)
    (i32x4.mul (i32x4.splat (i32.const 3))) (local.get 4) (i32x4.add)
    (i32x4.mul (i32x4.splat (i32.const 3))) (local.get 5) (i32x4.add)
    (local.set $acc)
    (i32.add (i32x4.extract_lane 0 (local.get $acc)) (i32x4.extract_lane 3 (local.get $acc))))
  (func (export "test") (result i32)
    (i32x4.splat (i32.const 3)) (i32x4.splat (i32.const 10)) (i32x4.splat (i32.const 17)) (i32x4.splat (i32.const 24))
    (i32x4.splat (i32.const 31)) (i32x4.splat (i32.const 38))
    (call $f))
)
