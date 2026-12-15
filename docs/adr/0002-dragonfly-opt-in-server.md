# 0002. Dragonfly is an opt-in HTTP server; the std server stays the default

- **Status:** Superseded by [0003](0003-dragonfly-only-server.md)
- **Date:** 2026-12-13
- **Applies to:** Spider 0.14

## Context

`listen()` serves HTTP/1.1 with the server inside `src/core/app.zig`,
written on `std.Io` (the "std server" below). It reads a request, runs the
router and the middlewares, and writes the response. What it does not do
lives nowhere else either: a request head is parsed leniently, a
connection has no memory ceiling, there is no ceiling on open
connections, and one request cannot be canceled without its connection.

Dragonfly (`modules/dragonfly/`) is an HTTP/1.1 server package that
depends on the Zig standard library only, one module per part, with the
import rules checked by the build (`modules/dragonfly/docs/architecture.md`).
7,046 lines, 3,437 of them tests: 177 tests and a fuzzed codec. Compared
with the std server it adds:

- a strict codec: Content-Length together with Transfer-Encoding,
  ambiguous headers and CR/LF in a value are refused, and what a handler
  asks to write is checked as well;
- a deadline on every wait (idle, head, body, write), a minimum body rate
  and an optional total deadline per request;
- a memory ceiling reserved before use (a connection is refused at accept,
  never in the middle of a request) and a connection ceiling that replaces
  an idle connection with a new one;
- canceling one request (peer gone, deadline, shutdown) with no task per
  request, and a two-step shutdown that drains;
- events from a closed list (request done, connection refused, handler
  stuck, ...);
- an idle connection that gives its buffers back: 17.9 KB per idle
  connection against 26.2 KB on the std server.

`-Dserver=dragonfly` puts it under `listen()`. The router, middlewares,
static files, the origin check and `onError` are the same code on both
servers (`app.answer`); SSE goes out as a streamed response that Dragonfly
frames, and WebSocket, stream routes and the dev reload take the socket.
Apps change nothing.

**How it was measured.** One 12-thread laptop running server and load,
ReleaseFast, zio on epoll, the bench in `bench/server/`. Short responses
(`/plaintext`, 256 connections, the server on 6 cores):

| Server | Requests/s | CPU per request |
|---|---|---|
| std server | 531k–563k | 7.4–7.6 µs |
| Dragonfly, work stealing | 495k–550k | 7.1–7.6 µs |
| Dragonfly, a worker per thread (`-Dzio_scheduling=pinned`) | 540k–551k | 6.0–6.2 µs |

The load generator saturates before either server here; with the server
held to 2 and to 4 cores the two stay within noise. Dragonfly held 10,000
idle connections without refusing one, 1,000 slow heads for 30 s and 200
slow readers without a failure.

A route whose handler blocks its thread for 50 ms (`/block`), with
`/plaintext` measured at the same time on 6 threads:

| Blocking requests in flight | std server | Dragonfly, work stealing | Dragonfly, pinned |
|---|---|---|---|
| 2 | 383k–406k | 375k–398k | 44k–46k |
| 6 | 359k–386k | 62k–254k | 11k–25k |
| 24 | 279 | 393 | 853 |

The whole e2e suite passes on both servers: 191/191 with Dragonfly on zio,
on threaded and on pinned zio; the std server 190, with the one test that
holds only for Dragonfly skipped. Measuring also found a cost in Spider
itself, not in either server: every request looked for a static file on
disk. With that fixed (a request for a route is no longer looked up), both
servers went from about 350k to 500k–560k requests/s.

What was not measured: an app under real load, each protection's cost on
its own (only the character checks, about 3% of the instructions), SSE
with many slow clients, and Windows and macOS (Dragonfly's e2e ran on
Linux only).

## Decision

Dragonfly ships with Spider as a build option, `-Dserver=dragonfly`. The
std server stays the default. zio keeps work stealing as its default
scheduling; a worker per thread stays an option.

Dragonfly becomes the default only when all of these hold, recorded in a
new decision that supersedes this one:

- an app has served real traffic on it for a period;
- its e2e passes on Windows and macOS;
- its connection ceiling is part of `spider.Config`.

## Alternatives considered

- **Make Dragonfly the default now** and drop the std server, or keep it
  for one release. The protections would arrive for every app at once, at
  no measured cost. Not chosen: no app has served real traffic on it, and
  Windows and macOS have no e2e run; a default needs both.
- **Do not ship it**, and move single ideas (the strict codec, the
  deadlines) into the std server. No new code to maintain. Not chosen: the
  protections would have to be rebuilt inside `app.zig`, the place where
  they are missing today, and the invariant tests and the failure matrix
  would be lost.
- **A worker per thread as the default.** 15–30% less CPU per request
  with a free core, the same throughput; but one handler that blocks costs
  the other routes about 90% of their throughput. It stays an option.

## Consequences

- Two HTTP servers to maintain, and one more e2e run in CI, until one of
  them is retired.
- `develop` gets the request lifecycle split from the server that reads
  the request, which any future server reuses.
- An app can try Dragonfly with a build option and go back the same way.
- Open while it is an option: the 10,000-connection ceiling is not in
  `spider.Config`; at the ceiling a worker only makes room among its own
  connections; WebSocket and the dev reload still take the socket, outside
  Dragonfly's limits; deadlines are noticed up to two ticks late (200 ms
  by default), which the docs must say.
- More blocking requests than threads stalls either server. That is a
  limit of Spider today, not of a server, and has no decision yet.

## References

- `modules/dragonfly/` and its `docs/architecture.md`.
- `src/core/app.zig` (`answer`), `src/core/dragonfly_server.zig`,
  `src/core/zio_placement.zig`.
- `bench/server/` and its README: the routes, the load and how the numbers
  were taken.
- [0001](0001-io-backend.md): zio as the default I/O backend.
