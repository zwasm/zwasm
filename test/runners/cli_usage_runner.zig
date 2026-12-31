// DBG-INIT-EXEMPT: no zwasm import — the engine runs in the spawned CLI, which reads ZWASM_DEBUG itself (cli/main.zig).
//! `zwasm run`'s option parsing, observed from outside (#236, #232). Options
//! precede the module path, so an unknown one is a usage error (exit 2) — not
//! a module path that cannot be read (exit 1) — and `--` ends them. Anything
//! after the path is the guest's argv, even when it spells a known option.
//! And which engine runs a SIMD module, said where the run fails (#597).
//! `--timeout` fires while the guest sleeps in `poll_oneoff` (#598).
//! An f32 param with three results is refused by the JIT, not misread (#618).
//! A component reaches the host's network only with `--allow-network`.
//! A catch clause whose label is a loop branches to the loop's header (#369).
//! A catch clause whose label is the function's own label returns the delivered
//! values.
//! An `if` whose then-arm ends in `unreachable` returns the else arm's value
//! on every engine (#739). A block that closes short of its f64 result
//! before any vreg exists traps on every engine (#399). An `if` with no else
//! whose then arm branches to the `if`'s own label gives its params on cond=0
//! and the branch's values on cond=1, on every engine. Two edges into one
//! merge whose values sit in each other's places each deliver their own
//! values: a block's and an `if`'s on every engine, a loop's on the JIT;
//! the edge may be a `br_on_*`. `br_on_null` to a loop branches when its
//! operand is null, with and without a fuel budget.
//! `throw_ref` of a null exnref traps on every engine, caught or not (#745).
//! A garbage collection marks a value only when it is a real object start, so an
//! even in-range integer a guest holds no longer corrupts an object; the default
//! engine falls back to the interpreter for a module the JIT declines.
//! A garbage collection marks a long chain of GC objects without recursing on
//! the native stack, on every engine.
//! A `throw` of a tag with more than 16 payload values is declined by the JIT
//! (`UnsupportedOp`, exit 1); the 16-value form is caught and returns 42.
//!
//! Usage: `zig build test-cli-usage` /
//!        `zwasm-cli-usage <zwasm-cli> <module.wasm> <argv_echo.wasm>
//!         <simd_op.wasm> <simd_jit_decline.wasm> <select_v128_spilled_val2.wasm>
//!         <poll_sleep.wasm> <f32_param_three_results.wasm>
//!         <wasi_p2_tcp_rust.wasm> <catch_to_loop.wasm>
//!         <catch_to_loop_ref_result.wasm> <catch_to_loop_params.wasm>
//!         <catch_to_loop_unset_params.wasm> <if_dead_then_arm.wasm>
//!         <short_frame_f64.wasm> <if_branch_own_label.wasm> <catch_to_func.wasm>
//!         <catch_all_to_func.wasm> <merge_moves.wasm> <merge_moves_v128.wasm>
//!         <merge_moves_br_on.wasm> <merge_moves_br_on_null_loop.wasm>
//!         <br_on_null_loop.wasm> <throw_ref_null.wasm> <gc_alloc_trap.wasm>
//!         <gc_v128_array_new.wasm> <gc_root_struct.wasm> <gc_root_array.wasm>
//!         <gc_root_ordinary.wasm> <gc_root_auto.wasm> <gc_mark_deep.wasm> <gc_array_new_f32.wasm>
//!         <gc_array_new_f64.wasm> <gc_array_fill_f32.wasm>
//!         <gc_array_fill_f64.wasm> <gc_fp_array_with_simd.wasm>
//!         <gc_struct_array_fixed_fp.wasm> <gc_fp_largeframe.wasm> <throw16.wasm> <throw17.wasm>`

const std = @import("std");
const builtin = @import("builtin");
const spawned_cli = @import("spawned_cli");

const Match = union(enum) {
    any,
    has: []const u8,
    is: []const u8,

    fn ok(m: Match, s: []const u8) bool {
        return switch (m) {
            .any => true,
            .has => |n| std.mem.find(u8, s, n) != null,
            .is => |e| std.mem.eql(u8, s, e),
        };
    }
};

const Row = struct {
    args: []const []const u8,
    exit: u8,
    stdout: Match = .any,
    stderr: Match = .any,
};

/// Stand-ins for the module paths, in argument order: a `_start` that does
/// nothing, one that echoes argv[1..] a line each, one SIMD op, a SIMD module
/// the JIT declines, #596's select, a 5 s sleep in `poll_oneoff`, #618's
/// `(f32) -> (i32 i32 i32)`, a Rust wasip2 TCP client, #369's catch clauses
/// that target a loop (without params, with a result, with params, and with a
/// param the stack never held a value for), #739's two `if`s, #399's block,
/// an `if` with no else whose then arm branches to its own label, two catch
/// clauses that target the function's label, and frames whose edges deliver
/// values that sit in each other's places (the v128 loop in a module of its
/// own, and the `br_on_*` edges in two more), and a loop with no params
/// whose back edge is a `br_on_null`, and #745's `throw_ref` of a null
/// exnref under each kind of clause, #364's two array.new* exports that ask
/// for a ~8 GiB array, and #364/D-495's v128-element array.new the JIT
/// declines, array.new / array.fill of an f32 / f64 element the JIT now fills
/// from the floating-point register, an f32 array.new in a module with a SIMD
/// export (which runs on the JIT, no module-wide decline), and struct.new /
/// array.new_fixed of an f32 / f64 field / element both engines already read.
const M = "<module>";
const E = "<argv_echo>";
const S = "<simd_op>";
const D = "<simd_jit_decline>";
const V = "<select_spill>";
const P = "<poll_sleep>";
const F = "<f32_three>";
const T = "<tcp_client>";
const L = "<catch_to_loop>";
const R = "<catch_to_loop_ref_result>";
const Q = "<catch_to_loop_params>";
const U = "<catch_to_loop_unset_params>";
const I = "<if_dead_then>";
const B = "<short_frame>";
const O = "<if_branch_own_label>";
const C = "<catch_to_func>";
const A = "<catch_all_to_func>";
const G = "<merge_moves>";
const W = "<merge_moves_v128>";
const K = "<merge_moves_br_on>";
const N = "<merge_moves_br_on_null_loop>";
const Y = "<br_on_null_loop>";
const Z = "<throw_ref_null>";
const H = "<gc_alloc_trap>";
const X = "<gc_v128_array_new>";
const GS = "<gc_root_struct>";
const GA = "<gc_root_array>";
const GO = "<gc_root_ordinary>";
const GU = "<gc_root_auto>";
const GD = "<gc_mark_deep>";
const AN32 = "<gc_array_new_f32>";
const AN64 = "<gc_array_new_f64>";
const AF32 = "<gc_array_fill_f32>";
const AF64 = "<gc_array_fill_f64>";
const SI = "<gc_fp_array_with_simd>";
const SA = "<gc_struct_array_fixed_fp>";
const LF = "<gc_fp_largeframe>";
const T6 = "<throw16>";
const T7 = "<throw17>";
const placeholders = [_][]const u8{ M, E, S, D, V, P, F, T, L, R, Q, U, I, B, O, C, A, G, W, K, N, Y, Z, H, X, GS, GA, GO, GU, GD, AN32, AN64, AF32, AF64, SI, SA, LF, T6, T7 };

const all_engines = [_][]const []const u8{ &.{ "--engine", "interp" }, &.{ "--engine", "jit" }, &.{} };
/// The JIT and the default engine, for rows the interpreter is not checked on.
const jit_engines = all_engines[1..];

/// `run --invoke <name> <module>` on each engine, each printing `out`.
fn onEngines(comptime engines: []const []const []const u8, comptime module: []const u8, comptime name: []const u8, comptime out: []const u8) [engines.len]Row {
    var r: [engines.len]Row = undefined;
    for (engines, &r) |e, *row| row.* = .{ .args = &(.{"run"} ++ e[0..e.len].* ++ .{ "--invoke", name, module }), .exit = 0, .stdout = .{ .is = out } };
    return r;
}

/// `onEngines` for each `{ invocation, output }` of `list`.
fn eachOn(comptime engines: []const []const []const u8, comptime module: []const u8, comptime list: []const [2][]const u8) [engines.len * list.len]Row {
    var r: [engines.len * list.len]Row = undefined;
    for (list, 0..) |c, i| r[i * engines.len ..][0..engines.len].* = onEngines(engines, module, c[0], c[1]);
    return r;
}

/// `merge_moves_br_on_null_loop`: the same back edge as a `br_on_null`,
/// whose condition arm64 holds in the register the moves park in. The x86_64
/// JIT declines `br_on_null` to a loop, so there `--engine interp` and
/// `auto` (which falls back to the interpreter) are checked instead.
const null_loop_list = [_][2][]const u8{
    .{ "null_loop=1", "292236\n" },     .{ "null_loop=0", "223629\n" },
    .{ "null_loop_f64=1", "292236\n" }, .{ "null_loop_f64=0", "223629\n" },
};
const null_loop_rows = if (builtin.cpu.arch == .x86_64) [_]Row{
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "null_loop=1", N }, .exit = 1, .stderr = .{ .has = "UnsupportedOp" } },
} ++ eachOn(&.{ all_engines[0], all_engines[2] }, N, &null_loop_list) else eachOn(jit_engines, N, &null_loop_list);

/// The engines with a fuel budget, which a loop's back edge polls.
const metered_engines = [_][]const []const u8{ &.{ "--fuel", "100000", "--engine", "interp" }, &.{ "--fuel", "100000", "--engine", "jit" }, &.{ "--fuel", "100000" } };

/// `br_on_null_loop`: `br_on_null` as the back edge of a loop with no params.
/// `passes` returns how many times the body ran: the edge is taken once when
/// its argument is set. The x86_64 JIT declines `br_on_null` to a loop, and
/// the default engine then runs the interpreter.
const null_back_edge_passes = [_][2][]const u8{ .{ "passes=1", "2\n" }, .{ "passes=0", "1\n" } };
const null_back_edge_rows = if (builtin.cpu.arch == .x86_64)
    eachOn(&.{ all_engines[0], all_engines[2], metered_engines[0], metered_engines[2] }, Y, &null_back_edge_passes) ++ [_]Row{
        .{ .args = &.{ "run", "--engine", "jit", "--invoke", "passes=1", Y }, .exit = 1, .stderr = .{ .has = "UnsupportedOp" } },
    }
else
    eachOn(&(all_engines ++ metered_engines), Y, &null_back_edge_passes);

/// Every export of `throw_ref_null.wat` on each engine setting: exit 1 with
/// `null_reference`, and nothing printed, since no clause catches it.
const throw_ref_rows = blk: {
    const exports = [_][]const u8{ "plain", "catch_all", "catch_all_ref", "catch_tag_i32", "catch_tag_funcref", "catch_ref_tag_i32" };
    var out: [all_engines.len * exports.len]Row = undefined;
    for (all_engines, 0..) |engine, i| {
        for (exports, 0..) |name, j| {
            const args = [_][]const u8{"run"} ++ engine[0..engine.len].* ++ [_][]const u8{ "--invoke", name, Z };
            out[i * exports.len + j] = .{ .args = &args, .exit = 1, .stdout = .{ .is = "" }, .stderr = .{ .has = "trap kind=null_reference" } };
        }
    }
    const final = out;
    break :blk final;
};

/// struct.new / array.new_fixed of an f32 / f64 field / element read the value
/// correctly on both engines — a const value and a computed (stack-resident)
/// one. They pop a pre-homed value, so the GPR loader already read the real
/// bytes; array.new / array.fill now read the register-resident operand from
/// the floating-point register too.
const sa_engines = [_][]const []const u8{ all_engines[0], all_engines[1] }; // interp, jit
const sa_list = [_][2][]const u8{
    .{ "sn32_const", "1073741824\n" },           .{ "sn32_stack", "1073741824\n" },
    .{ "sn64_const", "4611686018427387904\n" },  .{ "sn64_stack", "4611686018427387904\n" },
    .{ "anf32_const", "1073741824\n" },          .{ "anf32_stack", "1073741824\n" },
    .{ "anf64_const", "4611686018427387904\n" }, .{ "anf64_stack", "4611686018427387904\n" },
};

const rows = [_]Row{
    .{ .args = &.{ "run", "--bogus", M }, .exit = 2, .stderr = .{ .has = "unknown option '--bogus'" } },
    .{ .args = &.{ "run", "-bogus", M }, .exit = 2, .stderr = .{ .has = "unknown option '-bogus'" } },
    .{ .args = &.{ "run", "--invok", "add", M }, .exit = 2, .stderr = .{ .has = "unknown option '--invok'" } },
    .{ .args = &.{ "run", "--invoke", "--bogus", M }, .exit = 2, .stderr = .{ .has = "usage: zwasm run --invoke" } },
    .{ .args = &.{ "run", "--dir", "--bogus", M }, .exit = 2, .stderr = .{ .has = "usage: zwasm run --dir" } },
    .{ .args = &.{ "run", "--", M }, .exit = 0 },
    .{ .args = &.{ "run", E, "--engine", "jit" }, .exit = 0, .stdout = .{ .is = "--engine\njit\n" }, .stderr = .{ .is = "" } },
    .{ .args = &.{"--help"}, .exit = 0, .stdout = .{ .has = "run [options]" } },
    .{ .args = &.{ "run", "--engine", "interp", S }, .exit = 1, .stderr = .{ .has = "the interpreter does not execute `v128.const`" } },
    .{ .args = &.{ "run", D }, .exit = 1, .stderr = .{ .has = "`return_call` with a 3-result callee\nthe interpreter does not execute `v128.const`" } },
    .{ .args = &.{ "run", "--invoke", "test", V }, .exit = 0, .stdout = .{ .is = "63\n" } },
    .{ .args = &.{ "run", "--timeout", "500", "--engine", "interp", P }, .exit = 1, .stderr = .{ .has = "interrupted" } },
    .{ .args = &.{ "run", "--timeout", "500", "--engine", "jit", P }, .exit = 1, .stderr = .{ .has = "interrupted" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "f=2.5", F }, .exit = 0, .stdout = .{ .is = "7\n250\n2500\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "f=2.5", F }, .exit = 1, .stderr = .{ .has = "unsupported entry signature" } },
    .{ .args = &.{ "run", "--invoke", "f=2.5", F }, .exit = 1, .stderr = .{ .has = "unsupported" } },
    // Nothing listens on loopback port 1, so a granted connect is refused by
    // the peer; a listener row would hang on accept once the gate broke.
    .{ .args = &.{ "run", T, "1" }, .exit = 1, .stderr = .{ .has = "connect failed: Os { code: 2, kind: PermissionDenied" } },
    .{ .args = &.{ "run", "--allow-network", T, "1" }, .exit = 1, .stderr = .{ .has = "connect failed: Os { code: 14, kind: ConnectionRefused" } },
    // A catch whose loop param the stack never held a value for: the JIT once
    // declined it (the param was the placeholder vreg), but since #399 the
    // frame mints a real vreg for it, so the JIT runs the shape and traps on
    // the `unreachable` it reaches, as the interpreter does.
    .{ .args = &.{ "run", "--engine", "interp", U }, .exit = 1, .stderr = .{ .has = "trap kind=unreachable_" } },
    .{ .args = &.{ "run", "--engine", "jit", U }, .exit = 1, .stderr = .{ .has = "trap kind=unreachable_" } },
    .{ .args = &.{ "run", U }, .exit = 1, .stderr = .{ .has = "trap kind=unreachable_" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "else_arm=0", I }, .exit = 0, .stdout = .{ .is = "-2\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "else_arm=0", I }, .exit = 0, .stdout = .{ .is = "-2\n" } },
    .{ .args = &.{ "run", "--invoke", "else_arm=0", I }, .exit = 0, .stdout = .{ .is = "-2\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "ref_result=0", I }, .exit = 0, .stdout = .{ .is = "47\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "ref_result=0", I }, .exit = 0, .stdout = .{ .is = "47\n" } },
    .{ .args = &.{ "run", "--invoke", "ref_result=0", I }, .exit = 0, .stdout = .{ .is = "47\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "param_else=0", I }, .exit = 0, .stdout = .{ .is = "45\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "param_else=0", I }, .exit = 0, .stdout = .{ .is = "45\n" } },
    .{ .args = &.{ "run", "--invoke", "param_else=0", I }, .exit = 0, .stdout = .{ .is = "45\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "param_else_only=0", I }, .exit = 0, .stdout = .{ .is = "15\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "param_else_only=0", I }, .exit = 0, .stdout = .{ .is = "15\n" } },
    .{ .args = &.{ "run", "--invoke", "param_else_only=0", I }, .exit = 0, .stdout = .{ .is = "15\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "param_brif=0,0", I }, .exit = 0, .stdout = .{ .is = "340\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "param_brif=0,0", I }, .exit = 0, .stdout = .{ .is = "340\n" } },
    .{ .args = &.{ "run", "--invoke", "param_brif=0,0", I }, .exit = 0, .stdout = .{ .is = "340\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "implicit_else=0", I }, .exit = 0, .stdout = .{ .is = "-2\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "implicit_else=0", I }, .exit = 0, .stdout = .{ .is = "-2\n" } },
    .{ .args = &.{ "run", "--invoke", "implicit_else=0", I }, .exit = 0, .stdout = .{ .is = "-2\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "f", B }, .exit = 1, .stderr = .{ .has = "kind=unreachable" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "f", B }, .exit = 1, .stderr = .{ .has = "kind=unreachable" } },
    .{ .args = &.{ "run", "--invoke", "f", B }, .exit = 1, .stderr = .{ .has = "kind=unreachable" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "else_short=1", B }, .exit = 0, .stdout = .{ .is = "17\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "else_short=1", B }, .exit = 0, .stdout = .{ .is = "17\n" } },
    .{ .args = &.{ "run", "--invoke", "else_short=1", B }, .exit = 0, .stdout = .{ .is = "17\n" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "else_unreachable=1", B }, .exit = 0, .stdout = .{ .is = "115\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "else_unreachable=1", B }, .exit = 0, .stdout = .{ .is = "115\n" } },
    .{ .args = &.{ "run", "--invoke", "else_unreachable=1", B }, .exit = 0, .stdout = .{ .is = "115\n" } },
} ++ onEngines(&all_engines, L, "catch_to_loop", "3\n") ++
    onEngines(&all_engines, L, "catch_to_block", "1\n") ++
    onEngines(&all_engines, L, "catch_all_to_loop", "3\n") ++
    onEngines(&all_engines, L, "catch_to_outer_loop", "3\n") ++
    onEngines(&all_engines, R, "test", "42\n") ++
    onEngines(&all_engines, Q, "payload_to_loop", "3\n") ++
    onEngines(&all_engines, Q, "f64_payload_to_loop", "4.5\n") ++
    onEngines(&all_engines, Q, "catch_ref_to_loop", "10\n") ++
    // cond=0: the params are the results. cond=1: the branch carries them.
    onEngines(&all_engines, O, "i32_result=0", "150\n") ++
    onEngines(&all_engines, O, "i32_result=1", "107\n") ++
    onEngines(&all_engines, O, "ref_result=0", "100\n") ++
    onEngines(&all_engines, O, "ref_result=1", "101\n") ++
    // A catch clause whose label is the function's own label returns the
    // delivered values on every engine: `catch_to_func` returns the tag's
    // payload (77); the `catch_all` form returns with no values (exit 0, no
    // output).
    onEngines(&all_engines, C, "D1", "77\n") ++
    onEngines(&all_engines, A, "D1", "") ++
    // `merge_moves`: each export folds its frame's results as r0 + 100*r1
    // (+ 10000*r2). A block's fall-through leaves [22 29 36] where its
    // `br_if` carries [29 36 57]; the same with two f64s.
    onEngines(&all_engines, G, "block=0", "362922\n") ++
    onEngines(&all_engines, G, "block=1", "573629\n") ++
    onEngines(&all_engines, G, "block_f64=0", "2922\n") ++
    onEngines(&all_engines, G, "block_f64=1", "5729\n") ++
    // A then arm reaches `else` with [22 29] after its `br_if` carried [29 57].
    onEngines(&all_engines, G, "if_then=1,0", "2922\n") ++
    onEngines(&all_engines, G, "if_then=1,1", "5729\n") ++
    // An else arm reaches `end` with [29 57] where the then arm's `br_if`
    // carries [22 29].
    onEngines(&all_engines, G, "if_else=0,0", "5729\n") ++
    onEngines(&all_engines, G, "if_else=1,1", "2922\n") ++
    // An else arm's `br_if` carries [22 29] where the then arm's `br` carries
    // [29 57], as f64.
    onEngines(&all_engines, G, "if_f64=0,1", "2922\n") ++
    onEngines(&all_engines, G, "if_f64=1,0", "5729\n") ++
    // A loop's back edge carries [29 57] into its params [22 29]; then one
    // that carries the params back in each other's place, as i32 and as v128.
    onEngines(&all_engines, G, "loop=1", "5729\n") ++
    onEngines(&all_engines, G, "loop=0", "2922\n") ++
    onEngines(&all_engines, G, "loop_swap=1", "2922\n") ++
    onEngines(&all_engines, G, "loop_swap=0", "2229\n") ++
    // The interpreter does not run SIMD.
    onEngines(jit_engines, W, "loop_swap=1", "2922\n") ++
    onEngines(jit_engines, W, "loop_swap=0", "2229\n") ++
    // `merge_moves_br_on`: a `br_on_*` is the edge. Into a block (c, n): taken
    // (0,1) it carries [22 29 ..] into the merge a `br_if` named with
    // [29 57 ..]; not taken (0,0) the body leaves [3 4 ..]. A null reference
    // result adds 1000000.
    eachOn(&all_engines, K, &.{
        .{ "null_block=0,1", "2922\n" },             .{ "null_block=0,0", "403\n" },
        .{ "non_null_block=0,1", "2922\n" },         .{ "non_null_block=0,0", "1000403\n" },
        .{ "cast_block=0,1", "2922\n" },             .{ "cast_block=0,0", "1000403\n" },
        .{ "cast_fail_block=0,1", "1002922\n" },     .{ "cast_fail_block=0,0", "403\n" },
        .{ "null_block_f64=0,1", "2922\n" },         .{ "null_block_f64=0,0", "403\n" },
        .{ "non_null_block_f64=0,1", "2922\n" },     .{ "non_null_block_f64=0,0", "1000403\n" },
        .{ "cast_block_f64=0,1", "2922\n" },         .{ "cast_block_f64=0,0", "1000403\n" },
        .{ "cast_fail_block_f64=0,1", "1002922\n" }, .{ "cast_fail_block_f64=0,0", "403\n" },
    }) ++
    // As a loop's back edge, taken once (1) or not (0), it carries
    // [22 29 36] back rotated by one; the moves form a cycle.
    eachOn(&all_engines, K, &.{
        .{ "cast_loop=1", "1292236\n" },         .{ "cast_loop=0", "1223629\n" },
        .{ "cast_fail_loop=1", "292236\n" },     .{ "cast_fail_loop=0", "223629\n" },
        .{ "cast_loop_f64=1", "1292236\n" },     .{ "cast_loop_f64=0", "1223629\n" },
        .{ "cast_fail_loop_f64=1", "292236\n" }, .{ "cast_fail_loop_f64=0", "223629\n" },
    }) ++ null_loop_rows ++ null_back_edge_rows ++ [_]Row{
    // The pad's back-edge poll stops a loop re-entered only through its catch;
    // without it the run ends after 10^8 iterations and prints the count.
    .{ .args = &.{ "run", "--timeout", "500", "--engine", "jit", "--invoke", "catch_all_spin=100000000", L }, .exit = 1, .stderr = .{ .has = "interrupted" } },
    .{ .args = &.{ "run", "--fuel", "100000", "--engine", "jit", "--invoke", "catch_all_spin=100000000", L }, .exit = 1, .stderr = .{ .has = "all fuel consumed" } },
    // #364 — a GC allocation past the heap's 4 GiB cap traps out_of_memory at
    // the allocating instruction on the JIT and the default engine, as it
    // already does on the interpreter; the trailing (i32.const 42) never runs.
    // array.new* are the only GC allocs whose SINGLE allocation can overshoot
    // the cap (a runtime length), so they are the cheap ones to exercise here.
    // struct.new* / array.new_fixed share the same zero-check and it is equally
    // load-bearing: a guest that fills the heap (retained refs) makes their
    // next alloc fail too — that path is just not cheap to drive in a fixture.
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "array_new_default", H }, .exit = 1, .stderr = .{ .has = "kind=out_of_memory" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "array_new_default", H }, .exit = 1, .stderr = .{ .has = "kind=out_of_memory" } },
    .{ .args = &.{ "run", "--invoke", "array_new_default", H }, .exit = 1, .stderr = .{ .has = "kind=out_of_memory" } },
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "array_new", H }, .exit = 1, .stderr = .{ .has = "kind=out_of_memory" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "array_new", H }, .exit = 1, .stderr = .{ .has = "kind=out_of_memory" } },
    .{ .args = &.{ "run", "--invoke", "array_new", H }, .exit = 1, .stderr = .{ .has = "kind=out_of_memory" } },
    // #364 / D-495 — array.new of a v128 element is not an allocation failure:
    // the JIT fill cannot marshal a 16-byte init, so the JIT declines (not an
    // out_of_memory trap) and the default engine falls back to the interpreter,
    // which does not execute v128.const. Both engines refuse, each for its own
    // reason. array.new_default is unaffected (not asserted here — it needs no
    // v128.const, so it has no cli-usage shape distinct from the GC rows above).
    .{ .args = &.{ "run", "--engine", "interp", "--invoke", "new", X }, .exit = 1, .stderr = .{ .has = "the interpreter does not execute `v128.const`" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "new", X }, .exit = 1, .stderr = .{ .has = "the JIT does not compile `array.new` with a v128 element" } },
    .{ .args = &.{ "run", "--invoke", "new", X }, .exit = 1, .stderr = .{ .has = "the JIT does not compile `array.new` with a v128 element" } },
    // A `throw` of a tag with more than 16 payload values is one past the JIT's
    // `Exception.payload[16]`. On `--engine jit` the 16-value form compiles and
    // runs (the throw is caught, `go` returns 42); the 17-value form declines
    // (`UnsupportedOp`, exit 1). The `auto` / `interp` outcome of the 17-value
    // form is #781's wrong trap and is left unpinned — it would have to flip
    // when #781 is fixed.
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "go", T6 }, .exit = 0, .stdout = .{ .is = "42\n" } },
    .{ .args = &.{ "run", "--engine", "jit", "--invoke", "go", T7 }, .exit = 1, .stderr = .{ .has = "UnsupportedOp" } },
    // array.new / array.fill of an f32 / f64 element: the JIT reads the init /
    // fill value from the floating-point register and fills every slot with it,
    // so every engine — the explicit JIT included — returns the value, not the
    // bits of some register the value was never in. 2.0 is f32 1073741824 / f64
    // 4611686018427387904, 2.5 is f32 1075838976. Each width is its own module,
    // so a broken branch of one width is not masked by the other.
} ++ eachOn(&all_engines, AN32, &.{.{ "new_f32", "1073741824\n" }}) ++
    eachOn(&all_engines, AN64, &.{.{ "new_f64", "4611686018427387904\n" }}) ++
    eachOn(&all_engines, AF32, &.{ .{ "fill_f32_c", "1075838976\n" }, .{ "fill_f32_r", "1073741824\n" } }) ++
    eachOn(&all_engines, AF64, &.{ .{ "fill_f64_c", "4611686018427387904\n" }, .{ "fill_f64_r", "4611686018427387904\n" } }) ++
    // A SIMD export beside an f32 array.new: the module compiles wholly on the
    // JIT (no module-wide decline), so the v128 export runs there and the
    // default engine does not fall to the interpreter — which cannot run this
    // module at all (`v128.const`), so only the JIT and default engines apply.
    eachOn(jit_engines, SI, &.{ .{ "simd", "7\n" }, .{ "mk", "1073741824\n" } }) ++
    // A spilled f32/f64 array.new / array.fill element, in a frame large enough
    // (4200 i64 locals → spill base > 32,760 B) that the spill slot is past the
    // FP load's imm bound. The arm64 emit loads the operand's bits straight from
    // the slot into the GPR with the large-offset-safe GPR frame load, so the
    // element holds the right value on the JIT instead of declining. The value is
    // a call result (homed large-offset-safe), read back in a small-frame helper
    // so no later FP op forces its own spill. jit + default engine.
    eachOn(jit_engines, LF, &.{ .{ "new_f32", "1073741824\n" }, .{ "new_f64", "4611686018427387904\n" }, .{ "fill_f32", "1073741824\n" }, .{ "fill_f64", "4611686018427387904\n" } }) ++
    eachOn(&sa_engines, SA, &sa_list) ++ throw_ref_rows ++ gc_root_rows ++ gc_mark_deep_rows;

/// The GC conservative-root defect, reproduced end to end. The interpreter once
/// marked an even in-range integer that was not an object start, flipping a
/// field, corrupting an array length, or aborting on a bogus kind byte, and a
/// plain GC program could sum wrong once its heap passed 1 MiB. The JIT already
/// checked object starts, so its rows were always green; the default `auto`
/// engine reaches the defect only for `gc_root_auto`, whose >256 MiB memory the
/// JIT declines, so it runs the interpreter. Post-fix only a real object start
/// is marked, so each run returns the uncorrupted value on every engine.
const gc_root_rows =
    onEngines(&all_engines, GS, "run=9,0", "0\n") ++ // control: an odd plant is never a root
    onEngines(&all_engines, GS, "run=10,0", "0\n") ++ // an even interior offset no longer flips field 0
    onEngines(&all_engines, GS, "run=10,5", "5\n") ++ // ... and no longer aborts on a bogus kind byte
    onEngines(&all_engines, GA, "len=6", "1\n") ++ // ... and no longer corrupts an array length
    onEngines(&all_engines, GO, "run=44000,1", "967978000\n") ++ // an ordinary GC program sums exactly
    [_]Row{
        // A module reaches the defect with its own bytes alone: no flag, no
        // argument. The default engine runs the interpreter here because the
        // JIT declines the >256 MiB memory (#489); `--engine jit` is refused.
        .{ .args = &.{ "run", GU }, .exit = 0, .stdout = .{ .is = "" } },
        .{ .args = &.{ "run", "--engine", "interp", GU }, .exit = 0, .stdout = .{ .is = "" } },
        .{ .args = &.{ "run", "--engine", "jit", GU }, .exit = 1, .stderr = .{ .has = "UnsupportedEntrySignature" } },
    };

/// A long GC chain, marked end to end. Building it past the 1 MiB watermark
/// fires a collection while the whole list is live; the mark once recursed one
/// native frame per node, so a long enough chain overflowed the native stack and
/// the process died on a fatal signal. Post-fix the mark uses an explicit work
/// list, so a chain of any length marks in a bounded native depth and `run`
/// returns its argument unchanged on every engine. (The ambient `ulimit -s`
/// decides how long a chain the OLD mark survived, so this end-to-end row is a
/// completion check; the stack-independent regression is the unit test in
/// `src/feature/gc/collector_mark_sweep.zig`.)
const gc_mark_deep_rows =
    onEngines(&all_engines, GD, "run=100001", "100001\n");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer arg_it.deinit();
    _ = arg_it.next().?;
    const cli = arg_it.next() orelse return error.MissingCliPath;
    var paths: [placeholders.len][]const u8 = undefined;
    for (&paths) |*p| p.* = arg_it.next() orelse return error.MissingModulePath;
    try spawned_cli.assertRunnerBuildMode(gpa, io, cli);

    var failed: u32 = 0;
    for (rows) |row| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, cli);
        for (row.args) |a| {
            const path = for (placeholders, paths) |ph, p| {
                if (std.mem.eql(u8, a, ph)) break p;
            } else a;
            try argv.append(gpa, path);
        }

        const result = try std.process.run(gpa, io, .{ .argv = argv.items });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        const exit: u8 = switch (result.term) {
            .exited => |c| c,
            else => 255,
        };
        const ok = exit == row.exit and row.stdout.ok(result.stdout) and row.stderr.ok(result.stderr);
        if (!ok) failed += 1;
        const shown = try std.mem.join(gpa, " ", row.args);
        defer gpa.free(shown);
        std.debug.print("cli-usage {s:<4} {s:<40} exit {d} (want {d}) stdout \"{f}\" stderr \"{f}\"\n", .{
            if (ok) "ok" else "FAIL",
            shown,
            exit,
            row.exit,
            std.zig.fmtString(result.stdout[0..@min(result.stdout.len, 40)]),
            std.zig.fmtString(std.mem.trimEnd(u8, result.stderr, "\n")),
        });
    }
    std.debug.print("cli-usage: {d} rows, {d} failed\n", .{ rows.len, failed });
    return if (failed != 0) 1 else 0;
}
