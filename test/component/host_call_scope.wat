;; Fixture for the host-call scope tests. `arm` sets a flag and `disarm` clears
;; it. While it is set, the guest's `cabi_realloc` and the post-return of
;; `probe` call the `get-stdout` import; unset, neither calls anything.
;; - `run` (`wasi:cli/run`) arms, then calls `get-arguments`: the host lowers the
;;   list through `cabi_realloc` when the list is not empty.
;; - `probe: func() -> string` has a post-return.
;; - `take: func(s: string)`: the host lowers `s` through `cabi_realloc`.
(component
  (import "wasi:cli/environment@0.2.0" (instance $env
    (type $arg-list (list string))
    (export "get-arguments" (func (result $arg-list)))))
  (import "wasi:io/streams@0.2.0" (instance $streams
    (export "output-stream" (type $ostream (sub resource)))))
  (alias export $streams "output-stream" (type $ostream))
  (import "wasi:cli/stdout@0.2.0" (instance $stdout
    (alias outer 1 $ostream (type $os-in))
    (export "output-stream" (type $os-ex (eq $os-in)))
    (type $own-os (own $os-ex))
    (export "get-stdout" (func (result $own-os)))))

  (core module $libc (memory (export "memory") 1))
  (core instance $libc (instantiate $libc))

  (core func $getstdout (canon lower (func $stdout "get-stdout")))
  (core instance $hdeps (export "get-stdout" (func $getstdout)))

  (core module $alloc
    (import "libc" "memory" (memory 1))
    (import "h" "get-stdout" (func $getstdout (result i32)))
    (global $armed (mut i32) (i32.const 0))
    (global $bump (mut i32) (i32.const 1024))
    (func (export "arm") (global.set $armed (i32.const 1)))
    (func (export "disarm") (global.set $armed (i32.const 0)))
    (func $maybe_call
      (if (global.get $armed) (then (drop (call $getstdout)))))
    (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
      (local $p i32)
      (call $maybe_call)
      (local.set $p (global.get $bump))
      (global.set $bump (i32.add (global.get $bump) (local.get 3)))
      (local.get $p))
    (func (export "post-probe") (param i32) (call $maybe_call)))
  (core instance $alloc (instantiate $alloc
    (with "libc" (instance $libc))
    (with "h" (instance $hdeps))))
  (alias core export $alloc "cabi_realloc" (core func $cabi_realloc))

  (core func $getargs (canon lower (func $env "get-arguments")
    (memory (core memory $libc "memory")) (realloc $cabi_realloc)))

  (core module $M
    (import "io" "get-arguments" (func $getargs (param i32)))
    (import "a" "arm" (func $arm))
    (import "libc" "memory" (memory 1))
    (data (i32.const 64) "ok")
    (func (export "run") (result i32)
      (call $arm)
      (call $getargs (i32.const 256))
      (i32.const 0))
    (func (export "probe") (result i32)
      (i32.store (i32.const 128) (i32.const 64))
      (i32.store (i32.const 132) (i32.const 2))
      (i32.const 128))
    (func (export "take") (param i32 i32)))
  (core instance $deps (export "get-arguments" (func $getargs)))
  (core instance $m (instantiate $M
    (with "io" (instance $deps))
    (with "a" (instance $alloc))
    (with "libc" (instance $libc))))

  (func (export "arm") (canon lift (core func $alloc "arm")))
  (func (export "disarm") (canon lift (core func $alloc "disarm")))
  (func (export "probe") (result string)
    (canon lift (core func $m "probe") (memory (core memory $libc "memory"))
      (post-return (core func $alloc "post-probe"))))
  (func (export "take") (param "s" string)
    (canon lift (core func $m "take") (memory (core memory $libc "memory")) (realloc $cabi_realloc)))

  (type $run-result (result))
  (func $run (result $run-result) (canon lift (core func $m "run")))
  (component $RunShim
    (import "import-func-run" (func $rf (result (result))))
    (export "run" (func $rf)))
  (instance $run-inst (instantiate $RunShim (with "import-func-run" (func $run))))
  (export "wasi:cli/run@0.2.0" (instance $run-inst))
)
