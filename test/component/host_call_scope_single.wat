;; Single-module fixture for the host-call scope tests: `echo(s: string) ->
;; string` with a `cabi_realloc` and a post-return. `trap-realloc` /
;; `trap-post` make the next `cabi_realloc` / post-return trap, once.
(component
  (core module $m
    (memory (export "memory") 1)
    (global $bump (mut i32) (i32.const 1024))
    (global $trap_realloc (mut i32) (i32.const 0))
    (global $trap_post (mut i32) (i32.const 0))
    (func (export "trap-realloc") (global.set $trap_realloc (i32.const 1)))
    (func (export "trap-post") (global.set $trap_post (i32.const 1)))
    (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
      (local $p i32)
      (if (global.get $trap_realloc) (then
        (global.set $trap_realloc (i32.const 0))
        (unreachable)))
      (local.set $p (global.get $bump))
      (global.set $bump (i32.add (global.get $bump) (local.get 3)))
      (local.get $p))
    (func (export "echo") (param i32 i32) (result i32)
      (i32.store (i32.const 0) (local.get 0))
      (i32.store (i32.const 4) (local.get 1))
      (i32.const 0))
    (func (export "post-echo") (param i32)
      (if (global.get $trap_post) (then
        (global.set $trap_post (i32.const 0))
        (unreachable)))))
  (core instance $i (instantiate $m))
  (func (export "echo") (param "s" string) (result string)
    (canon lift (core func $i "echo") (memory (core memory $i "memory"))
      (realloc (core func $i "cabi_realloc")) (post-return (core func $i "post-echo")))))
