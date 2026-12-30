;; #850 fixture: a v128 result leaving through `br_if`. Enough v128 values
;; are live that the register allocator spills the value at that site. Before
;; #850 the JIT declined the function there (`resolveXmm` rejected the
;; spilled vreg). Expected value from wasmtime 49.0.4.
(module
  (global $one (mut i32) (i32.const 1))
  (func $h (result v128)
    (i32x4.splat (i32.const 3)) (i32x4.splat (i32.const 10)) (i32x4.splat (i32.const 17)) (i32x4.splat (i32.const 24)) (i32x4.splat (i32.const 31)) (i32x4.splat (i32.const 38))
    (br_if 0 (global.get $one))
    (v128.or) (v128.or) (v128.or) (v128.or) (v128.or))
  (func (export "test") (result i32)
    (local $r v128)
    (local.set $r (call $h))
    (i32.add (i32x4.extract_lane 0 (local.get $r)) (i32x4.extract_lane 3 (local.get $r)))))
