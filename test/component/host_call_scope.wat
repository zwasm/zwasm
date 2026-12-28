;; Fixture for the host-call scope tests. `arm` sets a flag and `disarm` clears
;; it. While it is set, the guest's `cabi_realloc` and the post-return of
;; `probe` call the `get-stdout` import; unset, neither calls anything.
;; `arm-local` makes them call only built-ins that do not leave the instance
;; (`context.set`, `context.get`, `resource.rep`) instead.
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

  (type $r (resource (rep i32)))
  (core func $getstdout (canon lower (func $stdout "get-stdout")))
  (core func $ctxget (canon context.get i32 0))
  (core func $ctxset (canon context.set i32 0))
  (core func $resnew (canon resource.new $r))
  (core func $resrep (canon resource.rep $r))
  (core instance $hdeps (export "get-stdout" (func $getstdout))
                        (export "ctx-get" (func $ctxget))
                        (export "ctx-set" (func $ctxset))
                        (export "res-new" (func $resnew))
                        (export "res-rep" (func $resrep)))

  (core module $alloc
    (import "libc" "memory" (memory 1))
    (import "h" "get-stdout" (func $getstdout (result i32)))
    (import "h" "ctx-get" (func $ctxget (result i32)))
    (import "h" "ctx-set" (func $ctxset (param i32)))
    (import "h" "res-new" (func $resnew (param i32) (result i32)))
    (import "h" "res-rep" (func $resrep (param i32) (result i32)))
    (global $armed (mut i32) (i32.const 0))
    (global $handle (mut i32) (i32.const 0))
    (global $bump (mut i32) (i32.const 1024))
    (func (export "arm") (global.set $armed (i32.const 1)))
    (func (export "disarm") (global.set $armed (i32.const 0)))
    (func (export "arm-local")
      (global.set $handle (call $resnew (i32.const 5)))
      (global.set $armed (i32.const 2)))
    (func $maybe_call
      (if (i32.eq (global.get $armed) (i32.const 1)) (then (drop (call $getstdout))))
      (if (i32.eq (global.get $armed) (i32.const 2)) (then
        (call $ctxset (i32.const 9))
        (if (i32.ne (call $ctxget) (i32.const 9)) (then unreachable))
        (if (i32.ne (call $resrep (global.get $handle)) (i32.const 5)) (then unreachable)))))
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
  (func (export "arm-local") (canon lift (core func $alloc "arm-local")))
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
