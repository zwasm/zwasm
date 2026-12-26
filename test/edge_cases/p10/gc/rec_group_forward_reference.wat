;; ADR-0241 Decision 5: a type may name a later type of its own rec group (and
;; not one of a later group, which is refused; that is tested in
;; `validator_helpers_tests.zig` and `instantiate.zig`, since this runner has
;; no invalid-module expectation). `$a` names `$b`, declared after it in the
;; same group.
;;
;; Stress axes (test_discipline.md §1): validator boundary (forward reference
;; inside the group) x nullability of the field.
;;
;; Provenance: hand-written; wasm-tools parse.
(module
  (rec
    (type $a (struct (field (ref null $b))))
    (type $b (struct (field (ref null $a)))))
  (func (export "test") (result i32)
    (ref.test (ref $a)
      (struct.new $a (struct.new $b (ref.null $a))))))
