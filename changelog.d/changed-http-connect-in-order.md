- **An outgoing HTTP request tries the host's addresses one at a time** (#712).
  zwasm looks up the authority itself and connects to its addresses in the
  resolver's order, allowing each but the last 2 s, where it raced them all, and
  skips an address `wasi:sockets` refuses for a connect: a name that resolves only
  to `0.0.0.0` fails. A host whose first address does not answer costs up to 2 s.
