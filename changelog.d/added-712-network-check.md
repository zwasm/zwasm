- **`Host.network_check` decides which addresses a component's network calls reach**
  (#712). A callback on the Zig API's `wasi.Host`, asked with the use and the address
  or name after `allow_network` grants a call. TCP bind, listen, connect, accept and
  name lookup ask it; while one is set, UDP and HTTP requests are refused. The name a
  check is asked about is the guest's name lower-cased, without a trailing dot; the
  lookup uses the same lower-cased name with the guest's trailing dot kept.
