# 0238 — A check on `Host` decides which addresses a component's network ops reach

- **Status**: Accepted (2026-12-05)
- **Date**: 2026-12-05
- **Author**: Junji Takakura
- **Tags**: wasi, sockets, http, security

## Context

`Host.allow_network` is one bool: granted, a component reaches any address the host can
route and listens on any port it can bind (`docs/threat_model.md`, `--allow-network` row).
An embedder that wants a component to reach one service has no place to say so (#712).
Since #652 the grant is read only by `Host.network()`, and every function that reaches
the OS takes the `NetworkIo` it returns, which holds the `Host`.

## Decision

1. **A check beside the grant.** `Host.network_check: ?NetworkCheck = null`; `null` allows
   every address. An op that needs the grant asks the check after the grant allowed it.
   Accept and receive do not need the grant (they keep working after it is revoked, #652);
   they ask the check whenever one is set.
2. **Shape.** `NetworkCheck = struct { ctx: ?*anyopaque, func: *const fn (?*anyopaque,
   NetworkUse, NetworkTarget) bool }`. `NetworkUse` is a non-exhaustive enum.
   `NetworkTarget` carries an address (`std.Io.net.IpAddress`), a name, or, for
   `http_connect`, the address with the name it was looked up for.
3. **Uses.** `tcp_bind`, `tcp_listen`, `tcp_connect`, `tcp_accept`, `udp_bind`, `udp_send`,
   `udp_receive` (wasmtime ≥ 48's seven), `http_connect`, `name_lookup`.
   - An implicit bind asks `tcp_bind` / `udp_bind` with the wildcard address.
   - UDP `connect` asks `udp_send`, or else `udp_receive`; `udp_send` is asked per datagram.
   - A refused peer on accept / receive is dropped: the guest never sees it, and one call
     drops the refused peers queued before the next allowed one, up to a fixed number per
     call. Past that number the call answers as if nothing was ready, and the next call goes
     on.
   - `name_lookup` gets the name, after validation and lower-casing, without a trailing
     dot, before a resolver. `IpAddress.parse` literals do not ask it. Other forms a
     resolver reads as an address (`2130706433`, `0x7f.1` on glibc) ask it as names; the
     address check still sees the address.
4. **What the check sees.** Only the forms WASI allows: no IPv4-mapped or IPv4-compatible
   IPv6 address, no multicast or broadcast TCP address, no unspecified or port-0
   destination, and every IPv6 socket that can receive from a peer it did not connect to
   is IPv6-only, so an IPv4 peer is never reported as `::ffff:a.b.c.d`. The wildcard
   appears only in a bind or a listen. With a check set, an inbound peer in one of these
   forms, or with the unspecified address, is dropped without asking the check. With no
   check set, inbound peers are not filtered by form.
5. **A missed check does not compile.** `NetworkIo.check(use, address)` returns a
   checked-address value; the functions that call the OS take that value, not an
   address. An inbound peer is returned only by a function that takes the host and asks
   its check.
6. **0.3 `bind` does not listen.** The OS listen is at `listen`; a 0.3 `connect` from a bound
   socket connects that socket. `address-in-use` can therefore come from `listen` or
   `connect` instead of `bind`.
7. **HTTP.** `httpExchange` looks up the validated name (`HostName.fromUri`), asks
   `name_lookup`, then `http_connect` per address, and connects to the allowed addresses
   in lookup order, with a 2 s limit on every attempt but the last. The connection is
   handed to `std.http.Client` keyed by the guest's host, so `Host` stays the guest's
   authority. Only the literal handed to `connectTcpOptions` skips `validate`.
8. **Refusals.** Socket ops and `resolve-addresses` answer `access-denied`; an HTTP request
   answers `HTTP-request-denied` where a revoked grant is refused today (0.2
   `future-incoming-response.get`, the 0.3 send's result).
9. **The callback's contract** (doc comment on `NetworkCheck`):
   - It runs on the thread running the guest while zwasm holds it (inside a host call, or
     between a component's async callbacks), and blocks it; `Instance.interrupt` and
     timeouts are not seen while it runs.
   - It must not call into zwasm (an instance, a linker, the store): re-entry is forbidden.
   - It is called after WASI's validation of the address or name. The name is a host copy
     (at most 254 bytes), valid for the call only; the address is passed by value. A name
     is ASCII (letters, digits, hyphens, dots) and arrives lower-cased, without the
     trailing dot a guest may write. The lookup keeps that dot: with it the resolver skips
     search domains and may not match a hosts-file line, so an allowed name can get a
     different answer than its dotless spelling gets.
   - `false` refuses; there is no error path, so a policy that cannot decide returns `false`.
   - It is asked before an attempt starts; HTTP's per-attempt limit runs only the connect
     concurrently, never the check.
   - An allowed name may be queried with the host's search domains appended, by the
     resolver's rule (`ndots` on Unix), not only a single-label name.
   - One guest operation can ask more than once: once per address a name resolves to, once
     per refused peer an accept or a receive drops, and again when the OS bind happens later
     than the operation that asked for it.
10. **Threat model.** With a check set (Zig API), a guest that opens a connection or sends a
    datagram to an address the check refused, binds or listens on one, looks up a name it
    refused, or is handed a connection or datagram from a peer it refused, breaches goal 4.
    Not covered: where an allowed peer forwards the guest's traffic, the host's own
    resolver, which answer an allowed name gets (a guest's trailing dot asks for the
    absolute name), connections opened before the check changed, and what a refused peer
    shows the guest through readiness: the guest can see that a listener or a UDP socket became
    ready and that nothing arrived. A refused peer still
    completes a TCP handshake with the host, so it learns the port is open.
11. **Order.** Points 4, 6 and 7 land first, without the check. The check then lands one
    family at a time (TCP, UDP, lookup, HTTP, in no fixed order); while a family is not
    wired, its ops refuse whenever a check is set.
12. **SemVer.** `Host.network_check` and the types it names are covered by SemVer, as
    reached through `Linker.wasi_host: ?*wasi.Host` (`src/zwasm/linker.zig:96`), a public
    field of a facade type and a facade user's only route to the grant
    (`docs/reference/zig_api.md:21-31` covers the types reached through the facade).
    Adding a `NetworkUse` member is not a breaking change; a new `NetworkTarget` variant is.
13. **Not decided here.** A CLI flag (none; wasmtime has none), the C API (`include/` has no
    network grant), a check per component of a composition (#570), and IPv6-literal HTTP
    authorities (refused today and after point 7).

## Consequences

- With no check set, four things change: 0.2 TCP and 0.3 UDP `send` refuse the forms of
  point 4 with `invalid-argument`, and an `[::]` listener stops accepting IPv4 peers;
  `address-in-use` moves as point 6 says; an HTTP request tries addresses one at a time
  (point 7) where std raced them, so a dead first address costs up to 2 s; and an HTTP
  request skips a looked-up address in a form point 4 excludes, so a name that resolves
  only to `0.0.0.0` fails where it connected to the local host.
- Every op that reaches the OS with an address, outbound or inbound, asks in one place, and
  a new op that forgets to ask does not compile.
- The check is stricter than wasmtime's for HTTP and name lookup, on purpose.

## Alternatives rejected

- **Requesting the IP literal with `Host` overridden**: cannot reach IPv6, and puts the IP
  in a TLS name.
- **Wrapping `std.Io`'s `netConnectIp`**: cannot tell a refusal from a failed connect, and
  needs every vtable entry forwarded to carry per-`Host` state.
- **The check replacing the bool** (wasmtime): breaks `allow_network`, which the CLI, the
  threat model and the CHANGELOG name.
- **A bool for name lookup** (wasmtime): cannot allow some names.
- **A declarative list on `Host`** (CIDR, ports, names): owns forms and pairing, but loses
  per-request policy and adds a pattern language #712 kept out.

## References

- #712; #652 (the grant as a value)
- ADR-0180 (the network grant, 2026-10-24 entry); ADR-0205 phase C (0.3 `bind`, changed by point 6)
- `docs/threat_model.md` (`--allow-network` row)

## Revision history

| Date       | SHA          | Note |
|------------|--------------|------|
| 2026-12-05 | —            | Initial, Accepted. |
| 2026-12-05 | —            | Amended points 3, 4, 5, 9, 10 and Consequences (#712 γ review). |
| 2026-12-06 | —            | Amended points 3, 9 and 10: the name is lower-cased and handed to the check without a trailing dot; the search-domain rule restated. Point 11: the families land in no fixed order (#712). |
