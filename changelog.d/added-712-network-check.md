- **`Host.network_check` decides which addresses a component's network calls reach**
  (#712). A callback on the Zig API's `wasi.Host`, asked with the use and the address
  after `allow_network` grants a call. TCP bind, listen, connect and accept ask it;
  while one is set, UDP, name lookup and HTTP requests are refused.
