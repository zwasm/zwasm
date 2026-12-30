;; #850 fixture: a v128 result leaving through `return` with 13 v128 values
;; live, one more than the arm64 V-register pool leaves room for, so the
;; returned value is spilled. Before #850 the arm64 JIT declined the function
;; there (`resolveFp` rejected the spilled vreg). Expected value from wasmtime
;; 49.0.4.
(module
  (func $h (result v128)
    (i32x4.splat (i32.const 3)) (i32x4.splat (i32.const 10)) (i32x4.splat (i32.const 17)) (i32x4.splat (i32.const 24))
    (i32x4.splat (i32.const 31)) (i32x4.splat (i32.const 38)) (i32x4.splat (i32.const 45)) (i32x4.splat (i32.const 52))
    (i32x4.splat (i32.const 59)) (i32x4.splat (i32.const 66)) (i32x4.splat (i32.const 73)) (i32x4.splat (i32.const 80))
    (i32x4.splat (i32.const 87))
    (return))
  (func (export "test") (result i32)
    (local $r v128)
    (local.set $r (call $h))
    (i32.add (i32x4.extract_lane 0 (local.get $r)) (i32x4.extract_lane 3 (local.get $r)))))
