;; #850 fixture: a v128 result leaving through the function's `end`. The
;; value is live across a call, so the register allocator spills it
;; (ADR-0060) and the return marshal reads it from its spill slot. Before
;; #850 the x86_64 JIT declined the function there (`resolveXmm` rejected the
;; spilled vreg). Expected value from wasmtime 49.0.4.
(module
  (func $nop)
  (func $h (result v128)
    (i32x4.splat (i32.const 1234567))
    (call $nop))
  (func (export "test") (result i32)
    (local $r v128)
    (local.set $r (call $h))
    (i32.add (i32x4.extract_lane 0 (local.get $r)) (i32x4.extract_lane 3 (local.get $r)))))
