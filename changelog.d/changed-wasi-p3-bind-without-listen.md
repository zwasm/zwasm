- **0.3 `tcp-socket.bind` binds without listening** (#712). The socket starts
  listening at `listen`, as WASI specifies; until then no connection to it is
  established. A second `bind` to the same address can now succeed on Linux,
  and `address-in-use` then comes from `listen` or `connect`. `connect` from a
  bound socket uses that socket instead of rebinding its port.
