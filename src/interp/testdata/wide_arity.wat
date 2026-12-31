;; Generated: one export per shape and value count (16, 17). Each export folds
;; the values it receives in order. Read by src/interp/wide_arity_tests.zig.
(module
  (type $p16 (func (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)))
  (type $r16 (func (result i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)))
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
  (func (export "loop_br_if_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
        i32.const 1000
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
        loop (type $p16)
          local.get $k
          i32.eqz
          i32.const 1
          local.set $k
          br_if 0
          call $fold16
    local.set $acc
        end
        local.get $acc
        i32.add)
  (func (export "loop_rot_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
        i32.const 2000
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
          local.set $v15
    local.set $v14
    local.set $v13
    local.set $v12
    local.set $v11
    local.set $v10
    local.set $v9
    local.set $v8
    local.set $v7
    local.set $v6
    local.set $v5
    local.set $v4
    local.set $v3
    local.set $v2
    local.set $v1
    local.set $v0
          local.get $v1
    local.get $v2
    local.get $v3
    local.get $v4
    local.get $v5
    local.get $v6
    local.get $v7
    local.get $v8
    local.get $v9
    local.get $v10
    local.get $v11
    local.get $v12
    local.get $v13
    local.get $v14
    local.get $v15
    local.get $v0
          local.get $k
          i32.const 3
          i32.lt_u
          local.get $k
          i32.const 1
          i32.add
          local.set $k
          br_if $l
          call $fold16
    local.set $acc
        end
        local.get $acc
        i32.add)
  (func (export "loop_br_table_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
        i32.const 3000
        block $out (type $r16)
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
            i32.eqz
            br_table $l $out
          end
          unreachable
        end
        call $fold16
    local.set $acc
        local.get $acc
        i32.add)
  (func (export "block_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
        i32.const 4000
        block (type $r16)
          i32.const 5
          block (type $r16)
            i32.const 6
            i32.const 10
    i32.const 11
    i32.const 12
    i32.const 13
    i32.const 14
    i32.const 15
    i32.const 16
    i32.const 17
    i32.const 18
    i32.const 19
    i32.const 20
    i32.const 21
    i32.const 22
    i32.const 23
    i32.const 24
    i32.const 25
            br 1
          end
          unreachable
        end
        call $fold16
    local.set $acc
        local.get $acc
        i32.add)
  (func (export "block_fall_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
    i32.const 4500
    block (type $r16)
      i32.const 40
    i32.const 41
    i32.const 42
    i32.const 43
    i32.const 44
    i32.const 45
    i32.const 46
    i32.const 47
    i32.const 48
    i32.const 49
    i32.const 50
    i32.const 51
    i32.const 52
    i32.const 53
    i32.const 54
    i32.const 55
    end
    call $fold16
    local.set $acc
    local.get $acc
    i32.add)
  (func $ret16 (export "ret_16") (type $r16)
        i32.const 9
        i32.const 8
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
        return)
  (func $brf16 (type $r16)
        i32.const 9
        block
          i32.const 8
          i32.const 30
    i32.const 31
    i32.const 32
    i32.const 33
    i32.const 34
    i32.const 35
    i32.const 36
    i32.const 37
    i32.const 38
    i32.const 39
    i32.const 40
    i32.const 41
    i32.const 42
    i32.const 43
    i32.const 44
    i32.const 45
          br 1
        end
        unreachable)
  (func (export "func_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
        i32.const 5000
        call $ret16
        call $fold16
    local.set $acc
        local.get $acc
        i32.add)
  (func (export "func_br_16") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32)
        i32.const 6000
        call $brf16
        call $fold16
    local.set $acc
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
  (func (export "loop_br_if_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
        i32.const 1000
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
        loop (type $p17)
          local.get $k
          i32.eqz
          i32.const 1
          local.set $k
          br_if 0
          call $fold17
    local.set $acc
        end
        local.get $acc
        i32.add)
  (func (export "loop_rot_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
        i32.const 2000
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
          local.set $v16
    local.set $v15
    local.set $v14
    local.set $v13
    local.set $v12
    local.set $v11
    local.set $v10
    local.set $v9
    local.set $v8
    local.set $v7
    local.set $v6
    local.set $v5
    local.set $v4
    local.set $v3
    local.set $v2
    local.set $v1
    local.set $v0
          local.get $v1
    local.get $v2
    local.get $v3
    local.get $v4
    local.get $v5
    local.get $v6
    local.get $v7
    local.get $v8
    local.get $v9
    local.get $v10
    local.get $v11
    local.get $v12
    local.get $v13
    local.get $v14
    local.get $v15
    local.get $v16
    local.get $v0
          local.get $k
          i32.const 3
          i32.lt_u
          local.get $k
          i32.const 1
          i32.add
          local.set $k
          br_if $l
          call $fold17
    local.set $acc
        end
        local.get $acc
        i32.add)
  (func (export "loop_br_table_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
        i32.const 3000
        block $out (type $r17)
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
            i32.eqz
            br_table $l $out
          end
          unreachable
        end
        call $fold17
    local.set $acc
        local.get $acc
        i32.add)
  (func (export "block_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
        i32.const 4000
        block (type $r17)
          i32.const 5
          block (type $r17)
            i32.const 6
            i32.const 10
    i32.const 11
    i32.const 12
    i32.const 13
    i32.const 14
    i32.const 15
    i32.const 16
    i32.const 17
    i32.const 18
    i32.const 19
    i32.const 20
    i32.const 21
    i32.const 22
    i32.const 23
    i32.const 24
    i32.const 25
    i32.const 26
            br 1
          end
          unreachable
        end
        call $fold17
    local.set $acc
        local.get $acc
        i32.add)
  (func (export "block_fall_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
    i32.const 4500
    block (type $r17)
      i32.const 40
    i32.const 41
    i32.const 42
    i32.const 43
    i32.const 44
    i32.const 45
    i32.const 46
    i32.const 47
    i32.const 48
    i32.const 49
    i32.const 50
    i32.const 51
    i32.const 52
    i32.const 53
    i32.const 54
    i32.const 55
    i32.const 56
    end
    call $fold17
    local.set $acc
    local.get $acc
    i32.add)
  (func $ret17 (export "ret_17") (type $r17)
        i32.const 9
        i32.const 8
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
    i32.const 36
        return)
  (func $brf17 (type $r17)
        i32.const 9
        block
          i32.const 8
          i32.const 30
    i32.const 31
    i32.const 32
    i32.const 33
    i32.const 34
    i32.const 35
    i32.const 36
    i32.const 37
    i32.const 38
    i32.const 39
    i32.const 40
    i32.const 41
    i32.const 42
    i32.const 43
    i32.const 44
    i32.const 45
    i32.const 46
          br 1
        end
        unreachable)
  (func (export "func_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
        i32.const 5000
        call $ret17
        call $fold17
    local.set $acc
        local.get $acc
        i32.add)
  (func (export "func_br_17") (result i32) (local $k i32) (local $acc i32) (local $v0 i32) (local $v1 i32) (local $v2 i32) (local $v3 i32) (local $v4 i32) (local $v5 i32) (local $v6 i32) (local $v7 i32) (local $v8 i32) (local $v9 i32) (local $v10 i32) (local $v11 i32) (local $v12 i32) (local $v13 i32) (local $v14 i32) (local $v15 i32) (local $v16 i32)
        i32.const 6000
        call $brf17
        call $fold17
    local.set $acc
        local.get $acc
        i32.add)
)