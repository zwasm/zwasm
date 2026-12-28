;; Acceptance half for the struct and array accessors' operand check: a
;; declared subtype of the accessor's type (`$q` <: `$p`, `$v` <: `$u`) and a
;; type canonically equal to it from another rec group (`$p` read through
;; `$p2`) still validate and run. 9 + 7 + (3 + 3) + (2 + 3) = 27. wasm-tools
;; and wasmtime accept (27).
;;
;; Provenance: hand-written. The reject half lives in
;; validator_reftype_operand_tests.zig and the invalid_module CLI fixtures.
(module
  (rec (type $p (sub (struct (field (mut i32))))))
  (rec (type $p2 (sub (struct (field (mut i32))))))
  (type $q (sub $p (struct (field (mut i32)) (field i64))))
  (type $u (sub (array (mut i32))))
  (type $v (sub $u (array (mut i32))))
  (func (export "test") (result i32)
    (local $s (ref $q))
    (local $a (ref $v))
    (local.set $s (struct.new $q (i32.const 9) (i64.const 1)))
    (local.set $a (array.new $v (i32.const 1) (i32.const 4)))
    (array.set $u (local.get $a) (i32.const 1) (i32.const 2))
    (array.fill $u (local.get $a) (i32.const 2) (i32.const 3) (i32.const 2))
    (array.copy $u $u (local.get $a) (i32.const 0) (local.get $a) (i32.const 3) (i32.const 1))
    (struct.set $p 0 (local.get $s) (i32.const 9))
    (i32.add
      (i32.add
        (struct.get $p 0 (local.get $s))
        (i32.sub (struct.get $p2 0 (struct.new $p (i32.const 9))) (i32.const 2)))
      (i32.add
        (i32.add (array.get $u (local.get $a) (i32.const 0)) (array.get $u (local.get $a) (i32.const 3)))
        (i32.add (array.get $u (local.get $a) (i32.const 1)) (array.get $u (local.get $a) (i32.const 2))))))
)
