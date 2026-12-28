;; Graph fixture for the host-call scope tests: C exports `ping`; B imports it
;; and exports `arm(on: u32)` and `take(s: string) -> u32`; A imports both and
;; exports `run(armed: u32) -> u32`. While B is armed, B's `cabi_realloc` calls
;; `ping`. `run(armed)` sets B's flag to `armed`, then returns `take("Z")`, which
;; is 7 (the boundary lowers "Z" through B's `cabi_realloc`). Each export takes
;; and returns a u32 because the graph boundary marshals those shapes.
(component
  (component $C
    (core module $MC (func (export "ping") (param i32) (result i32) (local.get 0)))
    (core instance $ic (instantiate $MC))
    (func (export "ping") (param "x" u32) (result u32) (canon lift (core func $ic "ping"))))

  (component $B
    (import "ping" (func $ping (param "x" u32) (result u32)))
    (core func $ping_core (canon lower (func $ping)))
    (core instance $pdeps (export "ping" (func $ping_core)))
    (core module $libc
      (import "h" "ping" (func $ping (param i32) (result i32)))
      (memory (export "mem") 1)
      (global $armed (mut i32) (i32.const 0))
      (global $bump (mut i32) (i32.const 1024))
      (func (export "arm") (param i32) (result i32) (global.set $armed (local.get 0)) (i32.const 0))
      (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
        (local $p i32)
        (if (global.get $armed) (then (drop (call $ping (i32.const 1)))))
        (local.set $p (global.get $bump))
        (global.set $bump (i32.add (global.get $bump) (local.get 3)))
        (local.get $p))
      (func (export "take") (param i32 i32) (result i32) (i32.const 7)))
    (core instance $blibc (instantiate $libc (with "h" (instance $pdeps))))
    (func (export "arm") (param "on" u32) (result u32) (canon lift (core func $blibc "arm")))
    (func (export "take") (param "s" string) (result u32)
      (canon lift (core func $blibc "take")
        (memory (core memory $blibc "mem")) (realloc (core func $blibc "cabi_realloc")))))

  (component $A
    (import "arm" (func $arm (param "on" u32) (result u32)))
    (import "take" (func $take (param "s" string) (result u32)))
    (core module $libc (memory (export "mem") 1))
    (core instance $alibc (instantiate $libc))
    (core func $arm_core (canon lower (func $arm)))
    (core func $take_core (canon lower (func $take) (memory (core memory $alibc "mem"))))
    (core module $MA
      (import "deps" "arm" (func $arm (param i32) (result i32)))
      (import "deps" "take" (func $take (param i32 i32) (result i32)))
      (import "libc" "mem" (memory 1))
      (func (export "run") (param $armed i32) (result i32)
        (drop (call $arm (local.get $armed)))
        (i32.store8 (i32.const 16) (i32.const 0x5A))
        (call $take (i32.const 16) (i32.const 1))))
    (core instance $deps (export "arm" (func $arm_core)) (export "take" (func $take_core)))
    (core instance $ia (instantiate $MA
      (with "deps" (instance $deps)) (with "libc" (instance $alibc))))
    (func (export "run") (param "armed" u32) (result u32)
      (canon lift (core func $ia "run"))))

  (instance $c (instantiate $C))
  (instance $b (instantiate $B (with "ping" (func $c "ping"))))
  (instance $a (instantiate $A (with "arm" (func $b "arm")) (with "take" (func $b "take"))))
  (export "run" (func $a "run")))
