;; Generated: one export per shape and value count (16, 17). Each export folds
;; the values it receives in order. Read by src/interp/wide_arity_tests.zig.
(module
  (type $p16 (func (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)))
  (type $r16 (func (result i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)))
  (import "a" "ret_16" (func $ia16 (type $r16)))
  (import "a" "ret_17" (func $ia17 (type $r17)))
  (func $fold16 (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32)
    i32.const 0
    i32.const 31
    i32.mul
    local.get 15
    i32.add
    i32.const 31
    i32.mul
    local.get 14
    i32.add
    i32.const 31
    i32.mul
    local.get 13
    i32.add
    i32.const 31
    i32.mul
    local.get 12
    i32.add
    i32.const 31
    i32.mul
    local.get 11
    i32.add
    i32.const 31
    i32.mul
    local.get 10
    i32.add
    i32.const 31
    i32.mul
    local.get 9
    i32.add
    i32.const 31
    i32.mul
    local.get 8
    i32.add
    i32.const 31
    i32.mul
    local.get 7
    i32.add
    i32.const 31
    i32.mul
    local.get 6
    i32.add
    i32.const 31
    i32.mul
    local.get 5
    i32.add
    i32.const 31
    i32.mul
    local.get 4
    i32.add
    i32.const 31
    i32.mul
    local.get 3
    i32.add
    i32.const 31
    i32.mul
    local.get 2
    i32.add
    i32.const 31
    i32.mul
    local.get 1
    i32.add
    i32.const 31
    i32.mul
    local.get 0
    i32.add
  )
  (func $ret16 (type $r16)
    i32.const 20
    i32.const 21
    i32.const 22
    i32.const 23
    i32.const 24
    i32.const 25
    i32.const 26
    i32.const 27
    i32.const 28
    i32.const 29
    i32.const 30
    i32.const 31
    i32.const 32
    i32.const 33
    i32.const 34
    i32.const 35)
  (func (export "loop_null_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
    i32.const 7000
    i32.const 1
    i32.const 2
    i32.const 3
    i32.const 4
    i32.const 5
    i32.const 6
    i32.const 7
    i32.const 8
    i32.const 9
    i32.const 10
    i32.const 11
    i32.const 12
    i32.const 13
    i32.const 14
    i32.const 15
    i32.const 16
    loop $l (type $p16)
      local.get $k
      i32.const 1
      local.set $k
      if (result funcref)
        ref.func $ret16
      else
        ref.null func
      end
      br_on_null $l
      drop
      call $fold16
    local.set $acc
    end
    local.get $acc
    i32.add)
  (type $p17 (func (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)))
  (type $r17 (func (result i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)))
  (func $fold17 (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32)
    i32.const 0
    i32.const 31
    i32.mul
    local.get 16
    i32.add
    i32.const 31
    i32.mul
    local.get 15
    i32.add
    i32.const 31
    i32.mul
    local.get 14
    i32.add
    i32.const 31
    i32.mul
    local.get 13
    i32.add
    i32.const 31
    i32.mul
    local.get 12
    i32.add
    i32.const 31
    i32.mul
    local.get 11
    i32.add
    i32.const 31
    i32.mul
    local.get 10
    i32.add
    i32.const 31
    i32.mul
    local.get 9
    i32.add
    i32.const 31
    i32.mul
    local.get 8
    i32.add
    i32.const 31
    i32.mul
    local.get 7
    i32.add
    i32.const 31
    i32.mul
    local.get 6
    i32.add
    i32.const 31
    i32.mul
    local.get 5
    i32.add
    i32.const 31
    i32.mul
    local.get 4
    i32.add
    i32.const 31
    i32.mul
    local.get 3
    i32.add
    i32.const 31
    i32.mul
    local.get 2
    i32.add
    i32.const 31
    i32.mul
    local.get 1
    i32.add
    i32.const 31
    i32.mul
    local.get 0
    i32.add
  )
  (func $ret17 (type $r17)
    i32.const 20
    i32.const 21
    i32.const 22
    i32.const 23
    i32.const 24
    i32.const 25
    i32.const 26
    i32.const 27
    i32.const 28
    i32.const 29
    i32.const 30
    i32.const 31
    i32.const 32
    i32.const 33
    i32.const 34
    i32.const 35
    i32.const 36)
  (func (export "loop_null_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
    i32.const 7000
    i32.const 1
    i32.const 2
    i32.const 3
    i32.const 4
    i32.const 5
    i32.const 6
    i32.const 7
    i32.const 8
    i32.const 9
    i32.const 10
    i32.const 11
    i32.const 12
    i32.const 13
    i32.const 14
    i32.const 15
    i32.const 16
    i32.const 17
    loop $l (type $p17)
      local.get $k
      i32.const 1
      local.set $k
      if (result funcref)
        ref.func $ret17
      else
        ref.null func
      end
      br_on_null $l
      drop
      call $fold17
    local.set $acc
    end
    local.get $acc
    i32.add)
  (elem declare func $ret16 $ret17)
  (func $tail16 (type $r16)
    i32.const 9
    i32.const 8
    return_call $ia16)
  (func (export "tail_16") (result i32) (local $acc i32)
    i32.const 8000
    call $tail16
    call $fold16
    i32.add)
  (func $tail17 (type $r17)
    i32.const 9
    i32.const 8
    return_call $ia17)
  (func (export "tail_17") (result i32) (local $acc i32)
    i32.const 8000
    call $tail17
    call $fold17
    i32.add)
)