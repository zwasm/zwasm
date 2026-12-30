;; #850 fixture: two v128 call results, the first live across the second
;; call, so it is force-spilled (ADR-0060) where the result is captured. Before
;; #850 the x86_64 JIT declined the function there (`resolveXmm` rejected the
;; spilled vreg). Expected value from wasmtime 49.0.4.
(module
  (func $g (param i32) (result v128)
    (i32x4.add (i32x4.splat (local.get 0)) (v128.const i32x4 0 10 20 30)))
  (func (export "test") (result i32)
    (local $r v128)
    (local.set $r (i32x4.add (call $g (i32.const 3)) (call $g (i32.const 10))))
    (i32.add (i32x4.extract_lane 0 (local.get $r)) (i32x4.extract_lane 3 (local.get $r)))))
