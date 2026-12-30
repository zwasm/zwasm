;; #850 fixture: `global.set` of the top of six live v128. Enough v128 values
;; are live that the register allocator spills the value at that site. Before
;; #850 the JIT declined the function there (`resolveXmm` rejected the
;; spilled vreg). Expected value from wasmtime 49.0.4.
(module
  (global $g (mut v128) (v128.const i32x4 0 0 0 0))
  (func (export "test") (result i32)
    (local $r v128)
    (i32x4.splat (i32.const 3)) (i32x4.splat (i32.const 10)) (i32x4.splat (i32.const 17)) (i32x4.splat (i32.const 24)) (i32x4.splat (i32.const 31)) (i32x4.splat (i32.const 38))
    (global.set $g)
    (v128.or) (v128.or) (v128.or) (v128.or)
    (local.set $r)
    (i32.add (i32x4.extract_lane 0 (i32x4.add (local.get $r) (global.get $g))) (i32x4.extract_lane 3 (i32x4.add (local.get $r) (global.get $g))))))
