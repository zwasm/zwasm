- **WASI sockets refuse the addresses `wasi:sockets` calls invalid, and IPv6
  sockets are IPv6-only.** 0.2 TCP `start-bind` accepted IPv4-mapped, multicast
  and broadcast addresses, `start-connect` also unspecified and port-0 ones, and
  0.3 UDP `send` IPv4-mapped ones; they answer `invalid-argument`, as every path
  now does for an IPv4-compatible address. An IPv6 listener or UDP socket no
  longer receives from IPv4 peers.
