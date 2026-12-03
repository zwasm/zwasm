- **An HTTP request is checked against the network grant again when it is
  sent** (#652). A Zig embedder that clears `Host.allow_network` after a
  component handed a request to the host now sees it refused with
  `HTTP-request-denied`, at 0.2 `future-incoming-response.get` or the 0.3
  send's result, where it went out before. The CLI sets the grant once.
