;; ADR-0242 D1: a host function `env.cb`, called from `go`, is inside a call.
(module
  (import "env" "cb" (func))
  (func (export "go") call 0))
