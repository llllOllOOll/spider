# 0003. Dragonfly is Spider's only HTTP server

- **Status:** Accepted
- **Date:** 2026-12-15
- **Applies to:** Spider 0.14

## Context

[0002](0002-dragonfly-opt-in-server.md) shipped Dragonfly as a build
option (`-Dserver=dragonfly`) and kept the server inside
`src/core/app.zig` (the "std server") as the default, until an app had
served real traffic on Dragonfly for a period, its e2e passed on Windows
and macOS, and its connection ceiling was part of `spider.Config`.

Two days later:

- The apps that run Spider in production are the maintainer's, and the
  main ones serve through Dragonfly since 2026-12-13.
- The connection ceiling is in `spider.Config` (`max_connections`,
  `connections_memory_bytes`).
- The std server read a request head into 4096 bytes. A browser sends
  more than that legitimately (one cookie may be 4 KB): a request with a
  3 KB cookie was answered, one with 5 KB had its connection closed with
  no response and no log line, which a client sees as a network reset.
  HTTP says a server that will not process a head that large answers a
  4xx status (RFC 9110, section 5.4), and RFC 6585 gives it one, 431.
  Dragonfly reads a head up to 16 KB and answers 431 past it.
- With Dragonfly the default, the whole e2e suite passed unchanged on zio,
  threaded and pinned zio.

Keeping two servers means fixing such gaps twice, and one more e2e run per
change.

## Decision

Dragonfly is the only HTTP server. `listen()` always serves through
`modules/dragonfly/` (adapter: `src/core/dragonfly_server.zig`), on either
io backend; the std server's connection loop and the `-Dserver` build
option are removed. The request lifecycle (`app.answer`) stays separate
from the server that reads the request.

The maintainer accepted this without the Windows and macOS e2e runs 0002
asked for: no one outside the maintainer runs Spider in production, and a
problem found there is fixed in Dragonfly.

## Alternatives considered

- **Wait for 0002's criteria.** Keeps a server that drops large heads in
  silence as the default meanwhile, and two servers to maintain, for apps
  that already left it.
- **Fix the std server too (a larger buffer, a 431) and keep both.** The
  same work in two places, and the other gaps 0002 listed (lenient head
  parsing, no deadline on every wait) would stay.
- **Make Dragonfly the default and keep the std server as an option for a
  release.** A choice no app makes, and its code and CI run kept for
  nothing.

## Consequences

- One server to maintain and test; CI runs the e2e suite on zio,
  threaded and pinned zio.
- A head up to 16 KB is served; a larger one gets 431.
- An app whose `build.zig` passes `.server` to the Spider dependency must
  drop it.
- Dragonfly's e2e has not run on Windows or macOS. Run it there
  (cross-compiled test binary, as for the rest of the e2e suite) and fix
  what fails in Dragonfly.
- Another HTTP server could be put under `listen()` the same way, with an
  adapter that feeds `app.answer`; nothing in apps depends on which.

## References

- [0002](0002-dragonfly-opt-in-server.md): the measurements of both
  servers and the criteria this record sets aside.
- `modules/dragonfly/` and its `docs/architecture.md`;
  `src/core/dragonfly_server.zig`; `src/core/app.zig` (`answer`).
- RFC 9110, section 5.4 (field limits); RFC 6585, section 5 (431).
- `e2e_test.zig`, "head size": a 5 KB cookie is answered, a larger head
  gets 431.
