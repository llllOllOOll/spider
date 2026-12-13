# Dragonfly architecture

Dragonfly is the HTTP server Spider uses ("Spider Dragonfly"). It is a
package of its own: it depends on Zig's standard library only, imports
nothing from Spider, and can serve any application. Spider reaches it
through one seam, the handler; routing, middleware, templates, sessions
and databases stay in Spider.

## Qualities, in the order that breaks ties

Security, robustness, operation, clarity, performance. Performance is last
only to break ties: every protection is measured on its own
(`bench/server` in the Spider repository).

## Parts

Each part is a folder under `src/` and a Zig module of its own.

| Part | What it does |
|---|---|
| `api` | The public API: re-exports `handler`, `server`, `limits` and `events`. |
| `server` | The process: one configuration, validated before any socket opens and frozen after, the Workers, Shutdown. |
| `worker` | Accepts connections and owns each one for its whole life (memory, task, socket); refuses a connection at accept when it would pass the connection or memory ceiling. One Worker for now; one per core later. |
| `connection` | The loop of one connection, one implementation per HTTP version behind one surface. |
| `stream` | One request and its response: an explicit state machine (input half, output half, ended with a cause), the body read on demand, writes with backpressure, Cancel. |
| `transport` | Bytes and deadlines: read, write, close; every wait takes a deadline. Knows nothing of HTTP. |
| `handler` | The seam: Request, Response, Cancel, ConnInfo. |
| `codec` | Bytes to messages and back, per HTTP version. No I/O, no clock, no runtime. |
| `limits` | Every ceiling and deadline, as data. |
| `memory` | Memory scopes: request arena freed in one piece, connection buffers with a ceiling, a pool. |
| `events` | The closed list of events the server emits, to one function the application registers. |
| `runtime` | What the server needs from the runtime: tasks, waits with deadlines, cancelation, a monotonic clock. The server is given a `std.Io`. |

## Who may import whom

Imports only go down this table. `build.zig` gives each module only the
modules listed here, and Zig refuses a file outside a module's folder, so
any other import fails to compile.

| Part | May import |
|---|---|
| `api` | handler, server, limits, events |
| `server` | worker, limits, memory, events, runtime |
| `worker` | connection, transport, limits, memory, events, runtime |
| `connection` | stream, handler, codec, transport, limits, memory, events, runtime |
| `stream` | handler, limits, memory, events, runtime |
| `transport` | runtime |
| `handler`, `codec`, `limits`, `memory`, `events`, `runtime` | nothing |

`handler` declares Body and Response as interfaces; `stream` implements
them. `stream` cannot reach the bytes (no `codec`, no `transport`): the
connection hands it an Exchange, a type known at compile time that reads
the body and sends the head and the body for its HTTP version. The
stream keeps the state of the response and decides how the stream ends
(`stream/exchange.zig`).

## Runtime

The server runs on the `std.Io` it is given. Every wait takes a
deadline (`runtime.Deadline`, on the `.awake` clock), and a wait that
reaches it fails with `error.Timeout`, apart from `error.Canceled`.

The runtime has to bound writes as well as reads. zio does (non-blocking
sockets). `std.Io.Threaded` does not: a write it has started on a
blocking socket waits for the kernel to take every byte, past any
deadline. Reads are bounded on both.

`std.Io.Threaded` interrupts a canceled wait with SIGIO. Each instance
installs a handler that does nothing and, when it ends, puts back the
action it found, so an instance made before the server and ended while
it runs (a test runner makes one per test) leaves the default action,
which ends the process on the next cancelation. Before each cancelation
the server puts the handler back when it finds the default action
(`runtime.keepCancelSignal`); a handler of someone else's is left alone.

The tests over real sockets (`src/<part>/io_test.zig`) run on zio, in
modules of their own that only `zig build test` builds (`src/test_io`).
zio is a lazy dependency fetched by those tests alone: an application
that uses Dragonfly gets the std only.

## The handler seam

- The server type is `Server(Handler)`: the handler is known at compile
  time and called directly, never through a function pointer per request.
- Request parts are borrowed from the stream and valid until the handler
  returns; a framework points at them instead of copying.
- The request arena is the server's; a framework uses it as its own.
- Head errors (400, 413, 414, 431) are answered by the server without
  calling the handler. A handler that fails before the response head
  gets a generic 500; after it, the connection closes without finishing
  the body. An incomplete body is never ended as if it were complete.
- Cancel (peer gone, request deadline, Shutdown) cancels the handler's
  task through `std.Io` (`error.Canceled`) and can be polled.
- The server frames the response (Content-Length or chunked) and owns
  the hop-by-hop headers. A handler's `Connection: close` closes the
  connection after its response.
- The server owns `Expect`: 100-continue is sent when the handler first
  reads a body there is to wait for; any other expectation is answered
  417 before the handler runs (before the body's size is checked). A
  POST, PUT, PATCH or QUERY with no framing has an empty body and its
  connection closes after the answer: a body sent anyway must not be
  read as the next request.
- `response.takeOver()`, before anything was written, gives the
  handler the socket and the bytes already read past the head; the
  server writes nothing more and closes the connection when the handler
  returns (cause `taken_over`). It is how a framework runs its own
  protocol on the connection (an event stream, a WebSocket).
- `Settings.listen` is an address to bind, or a listening socket made
  elsewhere (a Unix socket, an inherited descriptor), which the server
  then owns.

## Shutdown

`Server.shutdown()`, from any task:

1. Accepting stops and the listening socket closes.
2. Every response from then on says `Connection: close`; a connection
   waiting for its next request, or for the peer to close after its last
   response, ends at once (its reading side is shut down).
3. The requests in flight have `deadlines.drain_ms` to finish. Those left
   are then canceled (the handler's waits end with `error.Canceled`) and
   every connection's waits end.
4. A second call skips to step 3 at once.

The server waits for every handler to return, even a stuck one: a
handler's memory is its own until it returns. A connection never closes
its own socket; the Worker does, after unlisting it, so Shutdown never
touches a closed descriptor.

## Rules the tests prove

1. No wait without a deadline.
2. Every stream ends with a cause, and every end emits an event.
3. A scope's memory is freed exactly once, after the handler returned.
4. An incomplete body is never ended as complete.
5. Shutdown never drops a stream before the drain deadline.
6. An HTTP/1.1 parse error always closes the connection.

`src/server/invariants_test.zig` proves each one over real sockets, one
test per rule named after it. A head refused before any handler ran (a
parse error, or a Content-Length past the body ceiling) has no stream:
it emits `head_refused` instead.

`src/server/failures_test.zig` is the failure matrix of HTTP/1.1: in
each state of a connection (idle, reading a head, a handler running, a
body being read, a response streaming, a body being drained, lingering)
one failure at a time (the peer goes away, a deadline passes, Shutdown
cancels, the handler fails, memory runs out), and after each one the
rules above still hold and the server still serves.

While a handler runs and its request has nothing left to read, the
connection watches its socket with a peek, which takes nothing: the end
of the stream cancels the handler (`peer_gone`); bytes are the next
request and stay in the socket. A read could lose bytes to its own
cancelation.

The codec's tests run with every `zig build test`. Its fuzz tests check
properties for any input (a head is parsed the same whatever prefix
arrived first; a chunked body decodes the same whatever pieces it
arrives in; no field can split a response): `zig build fuzz --fuzz=2M`
in `modules/dragonfly` runs them under Zig's fuzzer.
