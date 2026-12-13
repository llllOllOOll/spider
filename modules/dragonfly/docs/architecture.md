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
| `worker` | Accepts connections and owns each one for its whole life (memory, task, socket); at the connection ceiling it closes an idle connection for a new one, and refuses a connection the memory ceiling has no room for. Its tick supervises the requests being served. A server has one or several (`Settings.workers`). |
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

A deadline for one wait (the next request, one read of a body, one
write) is a duration the runtime counts from the start of that wait: the
server does not read the clock for it. A deadline several waits share is
a moment: the rest of a head that came in pieces, a body with a minimum
rate, the linger.

A write is first tried without waiting (`transport/write_now.zig`, a
call to the system, since a runtime's write may wait). A response almost
always fits in the socket's buffer, so it arms no deadline at all. Only
the bytes the socket had no room for wait, with the deadline, which
becomes a moment at the first of those waits for the ones after it.
Where the system has no such call, every write waits with its deadline.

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

## Several workers

A server serves with `Settings.workers` Workers. Each has its own accept
loop, connections, pools and tick, and owns a connection from accept to
close; nothing a Worker holds is another's.

- **Accepting.** Bound to an address on Linux, every Worker has a
  listening socket of its own on the same port and the kernel shares new
  connections out among them. A socket the caller opened is the first
  Worker's, and the server opens one more on its address for each other
  Worker; that needs the caller's socket to allow address reuse, and an
  address with a port (not a Unix socket). On other systems, and when it
  cannot be done, the Workers accept from one socket.
- **What the server counts.** The memory budget and the number of open
  connections are the server's (`worker.Shared`): the ceilings hold for
  the Workers together. A place under the connection ceiling is taken
  before anything else at accept, and given back on every way out.
- **At the connection ceiling** a Worker makes room among its own
  connections only: a new connection is refused when the Worker that
  accepted it has none waiting, even if another has.
- **Shutdown** stops every accept loop, drains every Worker under the one
  `drain_ms`, cancels what is left in all of them, and waits for all.
- **Where a task runs** is the runtime's choice unless the embedder
  says otherwise: the server asks `std.Io` for a task and does not place
  it. A Worker is then a share of the server's connections, not a
  thread, and its pools take a small lock.

### A Worker on one thread

`std.Io` has no way to say which thread a task starts on, and Dragonfly
imports no runtime. An embedder whose runtime keeps a task on its thread
gives `Settings.placement` (`runtime.Placement`): two functions, one that
starts a task on thread N and one that starts it on the caller's thread.
With it:

- Worker N's accept loop and tick start on thread N, and every connection
  starts on the thread of the Worker that accepted it. A connection is
  served by one thread from accept to close.
- The Worker's pools (`memory.Pool`, `.local`) take no lock. In a build
  with safety checks a `.local` pool remembers the thread that uses it
  and stops the program when another one does: the tests on a pinned
  runtime (`src/server/pinned_test.zig`) fail on a task that strays.
- What still crosses threads is what always could: the tasks that cancel
  a connection and the ones that watch a peer are placed by `std.Io`,
  and touch the connection's supervision (behind its own lock), never a
  pool. Shutdown runs on the server's task: it frees a Worker's last
  records only after that Worker's tick has ended (`Worker.finish`).
- The embedder gives as many threads as Workers. A placement on a
  runtime that moves tasks is the embedder's mistake: nothing here can
  check it but the pool's safety check.

## A request costs no task

The handler runs on its connection's task. Nothing is made for a
request: no task, no timer, no wait raced against it. What a request
needs from outside its own task comes from the Worker's tick, one task
for every connection, which every `deadlines.tick_ms` looks at each one:

- a request past `deadlines.request_ms` is canceled (`timeout`). Its
  time counts from the tick that first sees it: the connection reads no
  clock for it;
- a handler that a second tick finds running, with nothing left to read,
  gets its peer watched: a peek at the socket, which takes nothing. The end of the
  stream cancels the handler (`peer_gone`); bytes are the next request
  and stay in the socket. A read could lose bytes to its own cancelation.
  A request that ends within a tick, as most do, is never watched;
- a canceled handler that has not returned after
  `deadlines.cancel_grace_ms` is reported (`handler_stuck`), once.

So a request's deadline, a peer that left and a stuck handler are
noticed up to two ticks late. The connection and the tick share one small record
(`connection/supervision.zig`) behind a lock held for a few instructions:
a cancelation is decided for the request the tick looked at, and is
claimed once, whoever asks (the tick, the peer watch, Shutdown).

Canceling is std.Io's: the handler's waits end with `error.Canceled`,
and `request.cancel` is set for a handler that computes without waiting.
To cancel one connection and no other, each connection is the only task
of a group of its own. Three rules follow from how the runtime cancels:

- canceling waits for the task, so it is done from a task made for it,
  never from the tick or from the peer watch;
- a canceled connection carries no other request: the cancelation is
  delivered once, at the handler's wait or at the connection's next one,
  and the connection closes;
- a task still touches its group as it ends, so a connection never frees
  its own record. It lists it as finished, and the Worker frees it at
  the next accept or tick.

## What a connection holds

The memory budget (`limits.memory_bytes`) counts what is held, never
what might be:

- a record per connection (its state and its arena), for its whole life;
- its buffers, while it is not idle. A connection that has waited
  `deadlines.keep_buffers_ms` for its next request gives them back and
  waits for the first byte with a peek, which needs no buffer; it takes
  buffers again when the request comes, and is closed then if the
  ceiling has no room (`connection_refused`, reason `memory`);
- the request memory it keeps between requests, up to
  `limits.request_memory_retain_bytes`. A request's memory ends when the
  request does, so a waiting connection holds no more than that.

So the memory ceiling bounds the connections at work, and an idle
connection costs its record.

At `limits.connections`, a new connection takes the place of one that
has given its buffers back, which is closed; it is refused when there is
none. A connection between two requests of a client at work is never
the one closed. The count may pass the ceiling for a moment, by
the connections on their way out.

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

`src/server/supervision_test.zig` proves the tick: one connection
canceled and the one beside it untouched, a stuck handler reported once
and still waited for, and nothing left behind by connections that came
and went. `src/runtime/cancel_one_cases.zig` proves, on both runtimes,
what the design takes from `std.Io`.

The codec's tests run with every `zig build test`. Its fuzz tests check
properties for any input (a head is parsed the same whatever prefix
arrived first; a chunked body decodes the same whatever pieces it
arrives in; no field can split a response): `zig build fuzz --fuzz=2M`
in `modules/dragonfly` runs them under Zig's fuzzer.
