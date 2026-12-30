;; #850 fixture: `global.get` of a v128 above five live v128. Enough v128
;; values are live that the register allocator spills the value at that site.
;; Before #850 the JIT declined the function there (`resolveXmm` rejected the
;; spilled vreg). Expected value from wasmtime 49.0.4.
(module
  (global $n (mut i32) (i32.const 1))
  (global $g (mut v128) (v128.const i32x4 64 128 256 512))
  (func (export "test") (result i32)
    (local $r v128)
    (i32x4.splat (i32.shl (global.get $n) (i32.const 0))) (i32x4.splat (i32.shl (global.get $n) (i32.const 1))) (i32x4.splat (i32.shl (global.get $n) (i32.const 2))) (i32x4.splat (i32.shl (global.get $n) (i32.const 3))) (i32x4.splat (i32.shl (global.get $n) (i32.const 4)))
    (global.get $g)
    (v128.or) (v128.or) (v128.or) (v128.or) (v128.or)
    (local.set $r)
    (i32.add (i32x4.extract_lane 0 (local.get $r)) (i32x4.extract_lane 3 (local.get $r)))))
