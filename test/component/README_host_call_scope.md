# Component fixtures: host_call_scope (host calls from a realloc or post-return)

Used by `src/api/component_host_call_scope_tests.zig`. Each `.wat` header says
what its exports do.

- `host_call_scope` — WASI component: a `cabi_realloc` and a post-return that
  call `get-stdout` once armed, or only `context.*` / `resource.rep`.
- `host_call_scope_graph` — 3-component graph: the callee's `cabi_realloc`
  calls another component's export once armed.
- `host_call_scope_single` — single-module component whose `cabi_realloc` or
  post-return traps once.

## Reproduce

```sh
wasm-tools parse host_call_scope.wat -o host_call_scope.wasm
wasm-tools parse host_call_scope_graph.wat -o host_call_scope_graph.wasm
wasm-tools parse host_call_scope_single.wat -o host_call_scope_single.wasm
wasm-tools validate --features all host_call_scope.wasm
wasm-tools validate --features all host_call_scope_graph.wasm
wasm-tools validate --features all host_call_scope_single.wasm
```

## Files

- `host_call_scope.wat` / `host_call_scope.wasm` (1719 B)
- `host_call_scope_graph.wat` / `host_call_scope_graph.wasm` (1176 B)
- `host_call_scope_single.wat` / `host_call_scope_single.wasm` (407 B)
