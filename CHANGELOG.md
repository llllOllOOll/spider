# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

The next release is **0.14.0**: the number 0.13 is skipped and will not be
used.

### Breaking changes

- **Jobs run as tasks of the server.** A `spider.every` job, an
  `sseInterval` or `wsInterval` callback, and the SSE heartbeat and sweep
  run on the server's Io, like a request handler, and the `io` a job
  receives is the server's (it was an `Io.Threaded` of the job's own
  thread). They write to the hubs, and with zio a connection can only be
  written from the server's own tasks: an event emitted from a job's
  thread to a client that read slowly aborted the process ("Race groups
  are not supported in blocking mode"). `listen()` cancels them when it
  ends. A job that holds the thread without going through `io` (a long
  computation, a blocking C library) now holds one of the server's
  threads for as long.

- **Dragonfly is Spider's only HTTP server.** `listen()` always serves
  through `modules/dragonfly/`, on either io backend; the server that was
  inside `src/core/app.zig` and the `-Dserver` build option are gone. A
  `build.zig` that passes `.server = ...` to the Spider dependency must
  drop it. Routes, middlewares, static files and `onError` are unchanged.
  What apps notice: a request head up to 16 KB is read (it was 4 KB), and
  a larger one is answered `431 Request Header Fields Too Large` instead
  of the connection being closed with no answer and no log line.
  `docs/adr/0003-dragonfly-only-server.md`.
- **`spider.pg` gives every statement 15 seconds.** Each connection
  opens with `statement_timeout` set from `DbConfig.statement_timeout_ms`
  (`PG_STATEMENT_TIMEOUT_MS`, default 15000): Postgres cancels a longer
  statement and the call fails with `error.QueryCanceled`, a 503.
  Migrations run without it. A report that needs more raises it; 0
  turns it off. Behind PgBouncer, which refuses unknown startup
  parameters, set 0 or list `statement_timeout` in its
  `ignore_startup_parameters`.
- **A call that cannot get a database connection fails with
  `error.QueueTimeout`, a 503.** It was `error.Timeout`, answered 500,
  after up to 10 seconds of waiting. Waiting callers are now served in
  the order they came, and when the database stops keeping up (even the
  shortest wait of `queue_interval_ms`, 2 s, passed `queue_target_ms`,
  50 ms) a call that has waited more than twice the target fails at
  once, so requests do not pile up in memory behind a slow database.
  `error.PoolExhausted` (no connection open at all) is a 503 too.

- **Spider needs Zig 0.17.1.** Zig 0.17.1 gave `std.http.Reader` a
  required `side` field, so the HTTP client's copy of `std.http.Client`
  (`modules/pacman/src/std_http/`) no longer compiled, and with it every
  app that makes requests (R2, push, any `spider.http_client` call). The
  copy now follows Zig 0.17.1's client, which does not compile on 0.17.0:
  `minimum_zig_version` is `0.17.1` for Spider and for apps `spider new`
  generates, and their Dockerfile downloads 0.17.1. An existing app moves
  its `minimum_zig_version` and the Zig it builds with to 0.17.1.
- **`c.view` checks the template against the data when the app
  compiles; the unchecked view is gone.** What `c.viewChecked` did is now
  `c.view`: the name is known at compile time, and a missing template, a
  field the data does not have, a value of a type templates do not render
  or a component call that does not fit its `-- props:` line fails the
  build. A view whose name was chosen at run time becomes an `inline`
  switch over the names (or a function taking `comptime name`). The app
  needs its generated templates (`spider.addTemplates` in `build.zig`, as
  `spider new` writes it, or `pub const spider_templates` in `main.zig`).
  `c.viewChecked` stays for this release as the same call under its former
  name. `c.render` (a template given as text) is unchanged.
- **`c.viewFragment` checks the component against the data when the app
  compiles.** The template and the component are known at compile time,
  and the data is checked as what a call `<Name />` would see: every name
  the component reads, its required props, the types of its typed props.
  A component chosen at run time becomes an `if`/`switch` over the
  names, and a function that passes them on takes them as `comptime`. At
  run time, a declared prop the data lacks now takes its default, as in a
  call.
- **A component that declares its props sees only its props.** A
  component with a `-- props:` line used to see every name of its caller
  as well; now it sees its props (given by the call, a declared name the
  call leaves out taken from the caller, or the default), the props the
  call gives and `current_user`, and nothing else: another caller name it
  reads renders empty, as a name that is not there. Its slot content is
  the caller's markup and still sees the caller's names. A component
  without the line is unchanged. Both the interpreter and the compiled
  templates follow the rule. To read another caller name, declare it.
- **A path value that is not of its `spider.Path` type is a 404, not a
  400.** `/books/banana` for `spider.Path(u32, "id")` names no book:
  `error.InvalidPathParam` now maps to 404 in `spider.statusForError` (and
  so in `spider.errorHandler`). An app whose own `onError` matched the
  error name is unchanged; one that relied on the 400 status changes.
- **A route that does not capture a `spider.Path` its handler reads is
  refused at startup.** `server.get("/books/:book", show, …)` with
  `show(id: spider.Path(u32, "id"), …)` used to answer every request with
  `error.MissingPathParam` (400); now the server panics while the route is
  registered: `route GET /books/:book: the handler reads spider.Path(_,
  "id"), but the path has no ':id' segment`. The error itself, still
  reachable through a ready `Handler`, maps to 500 (the app's bug, not the
  client's).

### Fixed

- **An SSE event emitted from a thread outside the server no longer
  aborts the process with zio.** A piece written to a stream the server
  frames, from a thread that runs no connections, waits in a bounded
  queue (1 MiB) and the handler's own task writes it; a client that lets
  the queue fill is dropped, and the thread that emitted is never held.

- **`spider update` works on Windows.** It asked GitHub for the latest
  release through `sh` and `curl`, which a Windows machine without Git Bash
  does not have; it now asks over HTTPS itself, the same on every system.

- **Two WebSocket routes that share a handler have a hub each.** A
  connection was put in the hub of the first route registered with that
  handler, so a broadcast on one route reached the sockets of the other.

- **Templates read from disk are fast again in a Debug build.** Telling a
  script's `if (` from the template's (inside `onclick`, `hx-on`, `@event`,
  `x-...`) read the template from its start at every interpolation and
  every block, so parsing grew with the square of the template's size. A
  Debug build parses the templates on disk at every request: a page with
  a few components took about ten times as long. The parser now reads the
  template once. Embedded templates (release builds) are parsed once, at
  startup, and were not affected in serving.

- **An app with a long-interval job ends at once.** Stopping the server
  waited for each `spider.every` job to finish its current wait, so a job
  that runs every hour kept the process alive for up to an hour. Stopping
  now wakes the job; a run in progress still finishes first.

- **A form posted with an empty body is a form with no fields.**
  `spider.Form(T)` and `c.parseForm(T)` answered 400 (`error.BodyEmpty`)
  to a request without a body, which is what a browser sends for a form
  whose only field is an unchecked box. Every field now takes its
  default, as for any field the form does not send.

- **Connection deadlines work on Windows with zio, the default backend.**
  A client that connected and sent nothing, sent a head or a body too
  slowly, or stopped reading an SSE stream held its connection forever:
  the deadlines shut the socket down, which wakes nothing on Windows. The
  connection's reads and writes now wait at most until the deadline
  themselves, on every system. With `-Dio_backend=threaded` on Windows
  they still do not close anything (the README says so). A write from a
  thread the server does not run (an app's worker or job emitting to an
  SSE stream through the hub, the hub's heartbeat) stays a plain write,
  bounded by the shutdown alone: waiting on a timer there aborted the
  process with zio, which has no event loop on such a thread.
- **Windows, zio backend: no more `SetWaitableTimer failed: INVALID_PARAMETER`
  lines.** Spider's waits (the connection deadlines' sweep, the accept
  backoff, the hubs' heartbeats, `spider.testing`) slept on the wall clock,
  for which zio arms a Windows timer that refuses them. They now sleep on
  the monotonic clock, which is also what a wait should use: it does not
  jump when the system time changes.
- **Templates read from disk (Debug builds, `spider dev`) render faster.**
  The interpreter copied every item of a `for` loop and, for a page with a
  layout, the whole data of the page; now the loop lends the item and the
  layout reads the page's data where it is. On the catalog page of
  `zig build bench-render`: 2774 µs to 1694 µs per render in Debug, 224 µs
  to 106 µs in ReleaseFast, allocations 4531 to 2138, the same output.
- **`zig build test -Doptimize=ReleaseSmall` (or another release mode)
  passes in a generated app.** The `core` and `features` modules in the
  `build.zig` that `spider new` writes had no `.optimize`, so their test
  binaries stayed in Debug while Spider followed the release mode; Spider
  then saw none of their tests, and "every file with tests is part of this
  test binary" failed, naming files that are part of it. New projects give
  both modules `.optimize = optimize`; in an existing one, add that line to
  them. The discovery test now says this when it sees no tests at all.
- **Two migrations with the same number are refused when the app builds.**
  They ran in the order of the rest of their names (`_create_bookings`
  before `_create_rooms`), which nobody chose and which can break a new
  database. The message names both: give the one that has not run
  anywhere yet a higher number (a renamed migration that already ran
  would run again). When both already ran on every database the app
  uses, `server.migrationsWith(list, .{ .shared_numbers = &.{"NNNN"} })`
  takes `server.migrations(list)`'s place and lists those numbers: they
  keep the order of the rest of their names, every other shared number is
  still refused, and so is a listed number that two migrations no longer
  share.
- **A migration with CRLF line ends runs.** The `src/core/db/migrations.zig`
  that `spider new` writes looked for `-- migrate:up` followed by `\n`: a
  file checked out with CRLF (Git on Windows does it by default) ran
  nothing and was recorded as run, so its table was never made. It now
  calls `spider.migration.upSection`, the server's rule, and a migration
  with no SQL to run stops the app (`error.EmptyMigration`) instead of
  being recorded. An app made before keeps its own copy: replace the body
  of its `extractUpSection` with `return spider.migration.upSection(sql_file);`.
  `spider migrate` reads the files the same way. `spider new` writes a
  `.gitattributes` that keeps LF line ends in every text file.
- **A component that names `slot` in its `-- props:` gets the content
  between its tags.** In a release build (templates compiled by Elroy) the
  slot came out empty, without a warning, while a Debug build showed it.
- **`spider migrate` in a new project says it has no migrations yet**
  instead of failing with `MigrationsDirNotFound`: an app on SQLite gets
  `src/core/db/migrations/` with its first migration.
- **A process a handler starts gets the process's environment on the
  `threaded` backend.** `std.process.run(c.arena, c.io(), ...)` started it
  with no variables at all (no `PATH`, no `XDG_RUNTIME_DIR`), as zio
  never did. The Io of the checks, of `SPIDER_CHECK` / `SPIDER_MIGRATE`,
  of the modules' shutdown and of the SSE hub before `listen()` carry it
  too.
- **`spider install` fetches Alpine and htmx only when a template loads
  them**: an app made with `--minimal` got both, unused.
- **`spider ui` says what an app without a UI kit has.** In one with no
  CSS it said the app "was generated before UI kits and uses daisyUI
  classes"; now it points to `spider add tailwind`, and `spider ui use`
  refuses there (its `src/ui.css` would be read by nothing).
- **`spider g` refuses an option it does not have** (exit 2) instead of
  warning and going on: a mistyped `--no-db` would have generated a table.
- **`spider g feature` in a `--minimal` project writes pages, not JSON.**
  A project was taken for an API one when it had no `src/shared` folder;
  now it is one when it has no template under `src/` at all.
- **`spider dev` shows a template's error as one line**:
  `src/features/home/views/index.html:8: view "home/index": prop `year`
  of <BookCard> is int; "nineteen" is not`, without the line of Spider
  that raised it, its code, where it was called from and the reference
  trace. The build runs with `--error-style minimal --summary line`, so
  any other error comes without the compiler's command line and the build
  tree; colors stay in a terminal.
- **A template's error is on the line of the call that is wrong.** With
  several calls to one component, a literal of the wrong type or a
  required prop left out was reported on the line of the first call.
- **Template errors say what a value is in a template's words**: `text`,
  `a number`, `true/false`, `a list`, `a record`, with the Zig type after
  it (`but is text ([]const u8)`), not the Zig type alone
  (`*const [4:0]u8`).
- **A line that holds only an `if (...) {`, a `for (...) |x| {`, a
  `} else {` or a `}` is not output.** Each one used to leave its line
  break and its indentation in the page: a `for` written on lines of its
  own put a blank line between the items. As Jinja's `trim_blocks` and
  `lstrip_blocks`; a block on one line (`if (done) { <b>read</b> }`) is
  output as before.
- **A component called on lines of its own leaves no blank lines in the
  page.** The content between `<Hello>` and `</Hello>` is taken without
  the line breaks and indentation around it (spaces were already
  dropped), and a template's last line break, the one editors end every
  file with, is not output. `<Hello>` with a `<p>` inside used to leave
  the `<p>` indented as in the caller and two blank lines after it.
- **`spider.sqlite` enforces foreign keys.** SQLite starts every
  connection with them off, and nothing turned them on: `REFERENCES` and
  `ON DELETE` in a migration did nothing, silently. Every connection
  `init` opens, the single one and each one of the pool, now runs
  `PRAGMA foreign_keys = ON`. A row pointing at nothing is refused with
  `error.ConstraintForeignKey`, and `ON DELETE SET NULL` / `CASCADE` run.
  Rows already in a database are not checked again until they change:
  `PRAGMA foreign_key_check` lists the ones that point at nothing.
- **`spider dev` finds a template added while it runs**: a new page failed with
  "no template named" until it was started again.
- **The value of a prop is read as an attribute's.** `href="/books/{ id }"`
  printed `{ id }`; `title="{ name }!"` stopped the build and, with the
  templates read from disk, the server; an attribute with no value, in single
  quotes or as `n={ x }` was left out. A call that is not closed is a template
  error with its line.
- **A component inside a component that declares its props keeps its
  defaults** in a release build, where a prop left out was empty.
- **Layouts and components may live in any folder.** A template has one name
  in development and in a release build. A component (a PascalCase file)
  outside `templates/` rendered empty in development only; a file under a
  `layouts/` folder is now called by what comes after it, as under
  `templates/` (`src/shared/layouts/base.html` is `extends "base"`), and
  `extends "admin/shell"` finds `layouts/admin/shell.html`. The names these
  files had keep working.
- **`extends` of a layout that does not exist fails the build**, as a
  component that does not exist does: the page rendered without it, and in
  a release build without a word.
- **A feature whose name ends in "views" finds its views**: those of
  `features/reviews` were looked up as `re/...`.
- **Two templates of the same name fail the build naming both files.**
- `spider install`, `spider add pwa` and the generators find the layouts in
  `src/shared/layouts` too.
- **A cross-site POST with no length no longer stops the server.** A
  request of a method with a body, with neither `Content-Length` nor
  `Transfer-Encoding`, refused by `origin_check`, reached an assert while
  its 403 was being sent, and ended the process in a Debug or ReleaseSafe
  build. Such a request now gets its answer, whichever it is, and the
  connection is closed.
- **A request with a body and an `Expect` header no longer stops the
  server.** It reached an assert while the body was being read, so in a
  Debug or ReleaseSafe build one such request, to any path and before any
  middleware, ended the process. `Expect: 100-continue` is now answered
  with `100 Continue` before the body is read (not when the body is over
  `max_body_bytes`: that is the 413 alone; nor for a request with no body
  or an HTTP/1.0 one), and any other value with 417 and the connection
  closed.
- **The build cache is pruned for a program that grows.** The automatic
  pruning of `.zig-cache` told the copies of a program by their size, and
  one that grew by more than 0.25% a build was never pruned (one app had
  18 GB of them). It now reads Zig's own manifests, which name each
  step's current output. A cache filled before is emptied by
  `spider clean`.
- **A long list of migrations compiles.** `server.migrations(list)`
  checked every file under a fixed comptime quota, so an app with a few
  hundred migrations (about a megabyte of SQL) failed the build with
  "evaluation exceeded 1000000 backwards branches". The quota now grows with
  each migration and its size, the scan for the `-- migrate:up` and
  `-- migrate:down` lines reads each file once, and `spider.module` raises
  its quota with the number of migrations too. The checks and their messages
  are the same.
- **`inline-style` and `inline-svg` warn only where a class or an icon
  would do.** A `style=` whose value comes from the data (`width: { pct }%`)
  or sets the safe area (`env(safe-area-inset-top)`) is no longer flagged:
  no class can hold it. An `<svg data-graphic>` (a chart, an illustration,
  a logo) is no longer taken for a pasted icon; the attribute may sit on
  any line of the tag.
- **A view with hundreds of problems shows them.** Listing them ran out of
  comptime branches first, so the build failed with "evaluation exceeded
  100000 backwards branches" instead of the messages. Repeats are now
  looked for only among the messages of the same line, and the quota grows
  with the number of reads.
- **`component-no-props` no longer flags a template that defines a
  component of its own name.** `agenda_panel.html` defining
  `<AgendaPanel>...</AgendaPanel>` was taken as a call to
  `agenda_panel.html`; like the renderer, `spider check` now takes a
  root-level `<Name>...</Name>` under a name no template has as a
  definition, and checks the calls inside it.
- **`spider g auth` no longer leaves the app failing its own tests.** The
  features generated before it kept their routes open, which the
  `route-access` convention refuses once the app has auth. It now gives
  each feature whose routes are still as generated the access the new
  auth gives: any logged-in user with the app's own users, the feature's
  role with Keycloak (and the routes test table to match). A feature
  generated after `spider g auth` gets the same; the app's own login was
  not recognized as auth before.
- **`spider g feature` in a project without a database stops with a
  message**, as `spider g auth` does, instead of writing code that does
  not build.
- **No warning for an app without `spider.config.zig`; one for a config
  the build leaves out.** `spider.app()` warned on every start of an app
  without the file that "runtime template loading may not work", which
  was not true: the defaults read templates from `./views`. It now says
  nothing then, and warns instead when a `spider.config.zig` is in the
  working directory but the binary was built without it, so its settings
  are ignored.
- **A long-lived HTTP client accepts certificates issued after it
  started.** `spider.http_client` (and `spider.r2`, which keeps one client
  per process) checked server certificates against the time of the
  client's first HTTPS request. Once a server rotated its certificate, the
  new one was "not yet valid": every call failed with
  `TlsInitializationFailed` until the process restarted, and an expired
  certificate kept passing. Each TLS handshake now uses the real time, and
  the system's root certificates are read again when they are more than an
  hour old.

- **A job can run a process, and gets an Io it can use.** A job
  (`spider.every`) runs on a thread of its own, but the only Io it could
  reach was the server's (`hub.io`). With the zio backend, the default,
  what needs one of the server's own tasks failed there: starting a
  process with `std.process.run` stopped the whole app with `panic: no
  current executor` (exit 134), on Linux and Windows alike. Each job
  thread now has a `std.Io.Threaded` of its own, made with the process's
  environment (one made with `.{}` has none, so the processes it starts
  have no PATH, and on Windows no SystemRoot), and a job may take it:
  `fn (job: *spider.Hub, io: std.Io) void`. A job written as
  `fn (*spider.Hub) void` still compiles and runs as before. The wait
  between runs uses the monotonic clock.

- **The mTLS client works on Windows.** It wrote the request's certificate
  and key to `/tmp`, which Windows does not have, so every call failed. It
  uses the user's temporary directory there (what `%TEMP%` points to);
  POSIX systems keep `/tmp`.

- **`spider clean` removes stale cache manifests on Windows.** Zig writes
  the cache paths in its manifests with `\` there, and only `o/` was
  recognized, so a manifest naming a removed output was never dropped.

- **A new app's tests pass on Windows.** The test-file discovery check and
  `spider.testing.conventions` read paths with `\` on Windows, so every
  test file looked left out of the test binary and route files were not
  recognized: `zig build test` failed on an app nobody had touched. Both
  use `/` on every system now.

- **Templates read at run time are found on Windows.** In a Debug build,
  where templates are read from `views_dir` on every request, their names
  were built from paths with `\` on Windows, so every view answered
  `TemplateNotFound`. The names use `/` on every system, as in the
  embedded templates file.

- **`spider install` works on Windows.** Marking the downloaded
  `tailwindcss` as executable crashed there (the standard library has no
  file permissions on Windows), so the first `zig build` of a new app
  failed. Windows has no execute permission to set; the step is skipped.

- **Apps build for Windows and macOS.** The connection watchdog, the health
  handlers and the log timestamps called Linux or POSIX functions directly
  (`clock_gettime`, `shutdown`, `isatty`), so no app compiled for Windows,
  and none for macOS. They go through a small internal layer now (libc on
  POSIX, the native calls on Windows); the WebSocket hub uses the portable
  stream shutdown. The test suites compile for both systems too, and CI
  builds the demo app for each from Linux.

- **Apps cross-compile without an emulator.** `generate-templates`, which an
  app runs while it builds, was built for the app's target: building for
  another system ran a foreign binary and failed. It is built for the
  machine that builds now, like Spider's other build tools.

- **Apps with templates build on Windows.** The embedded templates file was
  written with the walk's `\` separators on Windows (field names such as
  `features\store\views\home`), which is not valid Zig. Template names
  and `@embedFile` paths now use `/` on every system.

- **A WebSocket connection no longer keeps ~200 KB of stack.** Its server
  state (with a 64 KB read buffer) was built on the stack and copied twice;
  it lives in the request arena now and is set up in place, so only the
  buffer pages a message actually uses take memory. 3000 WebSocket
  connections under zio went from 712 MiB to 319 MiB.
- **`spider.gzip` no longer touches ~500 KB of stack on every request.**
  The compressor (about 230 KB in Zig 0.17) and its 64 KB window sat on
  the middleware's stack frame, touched even when nothing was compressed;
  under zio each connection's fiber keeps those pages. They live in the
  request arena now, only when a body is compressed, and the static files'
  compression is kept out of the request path (it was inlined into it, and
  every connection touched its frame): 1000 idle keep-alive connections
  under zio went from 974 MiB to 37 MiB.
- **Response headers built with a runtime value arrive intact.**
  `.headers = &.{.{ "X-Id", id }}` with a runtime `id` puts the list on
  the handler's stack, gone before the response is sent: the header went
  out with whatever was left in that memory. The response helpers (`text`,
  `json`, `html`, `view`, `viewChecked`, `render`, `viewFragment`,
  `redirectWith`, `download`) copy the headers and cookies lists now.
- **A `DELETE` (or another method) with a body is read.** std.http reads
  no body for `DELETE`, `GET` or `OPTIONS`, so a `DELETE` with a JSON body
  got a 400 and its connection closed. Any request that declares a body
  (Content-Length or chunked) has it read now; the handler gets it, and the
  next request on the connection starts where it should.
- **A trailing `/*` wildcard takes the rest of the path.** `/files/*`
  matched `/files/a` but not `/files/a/b`; it matches any depth now, and
  `c.params.get("*")` holds the rest as sent (`a/b%2Fc.pdf`).
- **`spider.gzip` skips formats that are compressed already.** Images
  (SVG excepted), video, audio, woff fonts, zip and gzip archives, PDF and
  the Office formats were compressed again for no gain; they go as they
  are now, and so does any body gzip would not make smaller.
- **`spider.gzip` reads `Accept-Encoding` with its q-values.** It
  compressed whenever the header mentioned gzip, so `gzip;q=0` (a refusal)
  got gzip. `gzip` or `*` above q=0 accepts it now.
- **`clientIp()` reads an `X-Forwarded-For` entry with a port or IPv6
  brackets.** Some proxies write `203.0.113.7:4242` or
  `[2001:db8::1]:443`; such an entry was not read. The port and brackets
  are stripped now; a malformed entry (a bad port, a bracketed IPv4) is
  unknown.
- **A method the path has no route for answers `405` with `Allow`.** It
  answered 404, as if the page did not exist. The `Allow` header lists the
  methods the path does have (`HEAD` with `GET`); a path with no route at
  all is still a 404.
- **`HEAD` is answered by the `GET` route.** A `HEAD` request to a page
  that has only a `GET` route got a 404; it now gets the `GET`'s status and
  headers, without the body. A route registered for `HEAD` itself still
  wins.
- **`spider.gzip` leaves an already encoded response alone.** A response
  that set its own `Content-Encoding` (a precompressed file, a proxied
  response) was compressed again and sent with two encodings, which no
  client can read.
- **A line break in a response header no longer stops the server.** A
  redirect whose target came from the client (`?next=` after a login)
  stopped the process in a ReleaseSafe build (std.http asserts there is
  none) and could split the header in ReleaseFast/Small. `redirect` and
  `redirectWith` percent-encode control characters, DEL and non-ASCII
  bytes in the target, and any header still holding a line break is
  refused with a 500 instead of reaching the socket.
- **`clientIp()` no longer answers with the proxy's address for an
  unreadable `X-Forwarded-For` entry.** Behind a trusted proxy, an entry
  such as `unknown` or garbage made it return the peer, so a client could
  pass for the proxy (an allowlist of internal addresses, a per-address
  limit). It is null (unknown) now; an unreadable entry beyond the client
  is still never read.

- **A field that points to a struct renders the struct's fields.**
  `c.view("x", .{ .book = &book }, .{})` rendered `{ book.title }` empty:
  the pointer was read as an object with no fields. It now reads the struct
  it points to, as a struct field does.
- **A page of a few hundred KB no longer asks the system for its memory on
  every request.** A connection kept only 8 KiB of its request memory
  between requests; the rest went back to the system and was asked for
  again on the next one (the arena's blocks grow past the size the
  allocator hands straight to the system). It now keeps up to
  `Config.request_memory_retain` (1 MiB by default), never more than it
  used, and the arenas of closed connections are kept warm for the next
  connections (up to three quarters of the CPU count). On a catalog page
  of 80 KB of HTML: about 3x the requests per second with keep-alive,
  about 2x without.
- **JavaScript in an attribute keeps its `if` and its braces.**
  `hx-on::after-request="if (event.detail.successful) { … }"` came out as
  `hx-on::after-request=""`: the template took the script's `if` for its
  own, found no `event` on the server and dropped the code. In the value
  of an attribute that holds JavaScript (`on…`, `hx-on…`, `@event`,
  Alpine's `x-…`, `:bind`) `if (` and `for (` are now the script's, and a
  `{ … }` is the script's block unless it is a plain name or path
  (`{ id }`, `{ user.name }`, `{ title ?? "x" }`), which is still
  interpolated. Every other attribute (`class="step if (on) { active }"`)
  and the text of the page work as before. Writing such JavaScript inside
  `{{ … }}` still works too.

### Changed

- **A request for a route no longer asks the disk for a static file.**
  Before routing, every request was looked up as a file under the static
  directory: one failed file open per request, which on the zio backend
  also meant a trip to another thread and back. A release build now reads
  the names at the top of the static directory at `listen()` and looks a
  request up only when its path starts with one of them. On the server
  benchmark's short answer (256 connections, 6 cores for the server) the
  CPU time per request went from 13 µs to 7 µs, and requests per second
  from about 350,000 to over 500,000. A file or folder added at the top of
  the directory while the server runs is served after a restart; one added
  inside a folder that was already there is served at once. A Debug build
  (what `spider dev` runs) looks every path up, as before.
- **`spider g feature` writes the code the guide describes**: one form for
  creating and editing in a `<dialog>`, validation in the model (422 with a
  message per field, in pages and in JSON), a missing record is a 404, the
  questions asked by `ConfirmDialog`. Its screens use the components of `spider
  ui`, which it adds when the app does not have them, and the menu of
  `NavBar.html` gets a link. The name is given as one or as many (`product`,
  `products`, `OrderItem`): the folder, the table and the path are the plural,
  the type the singular. A JSON feature answers `PUT /:id` instead of `PATCH`.
- **`spider new` starts clean**: `src/shared/layouts` and `src/shared/components`,
  the theme (light and dark, `src/theme.css`), one `NavBar`, a home page of 24
  lines. Gone: the sidebar, the mobile bar, the made-up user and the links to
  pages that did not exist. An app made before keeps what it has.
  The themes daisyUI ships stay out of its CSS (`themes: false`), and
  `spider ui use daisyui` does the same in an app that has `src/theme.css`.
- **`src/main.zig` is one function in every new project**, with SQLite,
  PostgreSQL or no database, pages or JSON; `src/app_test.zig` runs it. Tests
  have a database of their own, empty each time: build.zig names it, and
  `spider.sqlite.resetTestDatabase` / `spider.pg.resetTestDatabase` make it
  (only one named for tests and, with PostgreSQL, on this machine). With
  PostgreSQL the tests that need the app are skipped while no server answers.
  Apps made before keep theirs; the generators work in both.
- `spider.testing.start` takes the app's `main`, with its `std.process.Init`.
- `migrate` of a server applies nothing under `spider routes` and `spider check
  --modules`; `spider migrate` counts what main() applied.
- `spider g feature` and `spider g auth` find the database in `build.zig` when
  `src/main.zig` does not name it, and `--provider=keycloak` works whatever the
  variable of the server is called. In a project without a database it refuses
  instead of writing pages that do not compile.
- **`spider ui add confirm-dialog` puts `<ConfirmDialog />` in the layout**, and
  `spider ui remove` takes it out.
- A project on htmx 2 shows the answer of a refused form (422): `spider new` and
  `spider g feature` write the `htmx-config` it needs in the `<head>`.

- **One `mount` for everything an app is made of.** `server.mount(x)`
  takes the features (`mount(features)`), one feature
  (`mount(features.home)`), the modules (`mount(.{ notify, audit })`), a
  `spider.Group`, or a tuple of any of these, and decides by the type when
  the app compiles. `mountFeatures`, `mountFeature` and `mountModules`
  still compile and do the same; they are deprecated. What `spider new`
  and the generators write uses `mount`, and the generators work on an
  app that uses the former names.
- **`spider new` registers the templates with `spider.addTemplates(b,
  spider_dep, "src")`**: no `generate-templates` step in `build.zig`, no
  `spider_templates` line in `main.zig`, no `src/embedded_templates.zig`.
- **`spider g feature` and `spider g auth` find out an API project by
  itself** (no `src/shared/templates`): `--api` is no longer needed there.
- **`spider new` makes htmx 4 projects.** `--htmx=2` keeps htmx 2. An
  existing project stays on the htmx its layouts load
  (`/js/htmx.min.js` is htmx 2), and the generators keep writing for it.
- **HTML escaping is faster, with the same output.** The next character
  to escape is searched 16 bytes at a time and the text before it copied in
  one piece; consecutive specials come from a table. Text with few specials
  renders about 4x faster, attributes about 2x, text full of them about
  1.3x; the bytes are the same (checked against the byte-by-byte
  replacement on every byte value and on random text).
- **`zio` is the default I/O backend** (`-Dio_backend`, and what `spider
  new` writes). It serves any number of connections on a few threads
  (fibers on an event loop: epoll on Linux, kqueue on macOS and the BSDs,
  IOCP on Windows). `threaded` keeps one OS thread per open connection; at
  around a thousand connections at once new ones waited seconds for a
  thread and the threads' memory stayed after they closed. An app that
  sets `.io_backend = .threaded` in its `build.zig` keeps it; one that sets
  nothing moves to `zio`. zio is pinned to its v0.20.1 release (it fixes a
  thread leak in its own pool), and on Linux it uses epoll, not io_uring,
  which Docker's default seccomp profile refuses. Why: `docs/adr/0001-io-backend.md`.
- **A component prop's default is used only when nobody gives the value.**
  With `-- props: size = "md"`, `<Card />` in a page whose data has a
  `size` now sees the page's `size`, as a component without the
  declaration does; the default fills in when neither the call nor the
  caller has one. Before, the default always won over the caller's value.

- **Embedded templates are parsed once, when the server starts.** A build
  that embeds its templates (a release build, or `.templates = .embedded`)
  used to parse the page, its layout, each component and the content
  between a component's tags on every request. `listen()` now parses them
  all before the first request and renders from that shared, read-only
  tree. A template that does not parse stops the server at startup,
  naming the template and the line, instead of answering 500 to the one
  request that reached it. Templates read from disk (a Debug build) are
  still read and parsed on every request, so an edit shows at once.
  `spider.Template` is unchanged for templates an app makes itself.

### Added

- **The server protects itself from overload.** `Config.max_in_flight`
  (0, off, by default) caps the requests worked on at once: past it a new
  request gets 503 at once instead of waiting; an SSE or WebSocket stream
  stops counting once it starts. Under a memory limit (a container's,
  read from its cgroup once a second, or `Config.memory_limit_bytes`),
  responses close their connection from `Config.memory_close_at` (0.92)
  of the limit and new requests get 503 from `Config.memory_refuse_at`
  (0.95), instead of the process growing until it is killed. Both
  servers.
- **`Config.max_connections` (10,000) and `Config.connections_memory_bytes`
  (512 MiB)** set Dragonfly's connection and memory ceilings, which
  were fixed at those values.
- **`Config.max_threads` (200) bounds the threaded backend.** A
  connection holds a thread there and a thread never ends once started,
  so the memory of the busiest moment used to stay for good (and kept a
  memory limit's refusals on after the load was gone). Past the ceiling
  a new connection is closed at once; one log line a second says so.
  0: no ceiling. The zio backend ignores it.
- **`spider.pg` pool settings:** `pool_timeout_ms`, `queue_target_ms`,
  `queue_interval_ms` and `statement_timeout_ms` in `DbConfig`
  (`PG_POOL_TIMEOUT_MS`, `PG_QUEUE_TARGET_MS`, `PG_QUEUE_INTERVAL_MS`,
  `PG_STATEMENT_TIMEOUT_MS`). A connection no longer starts two threads
  for each caller waiting for it on the threaded backend.
- **Dragonfly, an HTTP server you can build Spider with.** `-Dserver=dragonfly`
  serves `listen()` through `modules/dragonfly/`, a server on the Zig
  standard library with a strict HTTP/1.1 codec, a deadline on every wait,
  a memory and a connection ceiling, canceling one request at a time and a
  draining shutdown. Routes, middlewares, static files and `onError` run the
  same code on both servers, and apps change nothing. The default server is
  unchanged; `-Dzio_scheduling=pinned` with Dragonfly runs one worker per
  thread. Why it is an option and what would make it the default:
  `docs/adr/0002-dragonfly-opt-in-server.md`.
- **The build says which templates are not compiled, and why.** The
  template generator lists each template that renders with the interpreter
  in a release build, grouped by the cause and its file and line
  (`src/shared/components/Tree.html:1: includes itself`, then the pages
  that use it). Before, it printed only how many were compiled.
  `spider_build.addTemplatesWith(b, spider_dep, .{ .dir = "src",
  .require_compiled = true })` makes any of them fail the build.

- **Translations: an app in several languages.** One JSON file per
  language in a folder (`locales/en.json`, `locales/pt-BR.json`), named in
  `build.zig` with `spider_build.addTranslations(b, spider_dep, .{ .dir =
  "locales", .default = "en" })`; a new language is a new file. Nested
  objects make dotted keys, `{name}` puts a value in, and keys ending in a
  CLDR plural form (`_one`, `_other`, ...) make a plural whose form `count`
  picks by the language's rules. Each request gets a language from
  `?lang=`, then the `lang` cookie, then `Accept-Language` (weights
  honoured, `pt` reaching `pt-BR`), then the default: `c.locale()`,
  `c.setLocale(tag)`. Handlers write `c.t("hello", .{ .name = n })`,
  templates `{ t("hello", name: user.name) }` and `<html lang="{ locale() }">`,
  mail and jobs `spider.i18n.text(alc, tag, key, args)`. A key the default
  language's file does not have, or values that are not the `{name}`s of
  its text, fail the build (in templates under `c.view`); a language file
  with a key, a plural or a `{name}` the default does not have fails it
  too, naming the file and the key; keys a language lacks are listed by the
  build and show in the default language. Compiled templates (Elroy)
  translate too, and read `current_user`: a page whose layout shows who is
  signed in is no longer left to the interpreter.

- **Stream routes: a live picture (a camera, a screen) on a page.**
  `stream(path, handler, config)`, on the server and on a group, sends
  frames one after the other as they are, with no re-encoding
  (`stream.frame(media_type, bytes)`), and the page shows them with
  `<spider-frames src="...">`, from `/_spider/frames.js`, which the server
  serves once it has a stream route: it draws the newest frame on a canvas
  and reopens the stream when it drops, the same in a browser and in a
  desktop window. `spider.LatestFrame` holds the newest frame of a
  picture, published from any thread (`camera.publish(io, jpeg)`), and
  `stream.follow(&camera, "image/jpeg")` sends each new one; a client that
  reads slower skips to the newest, so memory stays at one frame. Writes
  are bounded by `Config.stream_write_timeout_ms`, like SSE.
- **`spider.WsHub("/chat")`: an ordinary handler reaches a WebSocket
  route's hub.** A handler takes it as a parameter and tells that route's
  sockets something (`room.value.broadcast("news")`). `listen()` refuses to
  start with `error.WsRouteMissing`, naming the route, while a handler
  takes the hub of a path no `ws()` route serves, so no request finds it
  missing. `c.wsHub()` stays, for a middleware of a WebSocket route; called
  anywhere else it still panics.

- **Listen on a Unix domain socket**: `listen(.{ .unix_path = path })`
  serves the app on a Unix socket instead of a TCP port, on both I/O
  backends, with the same request handling. A socket file left by a process
  that ended is replaced; the file is removed when `listen()` returns.

- **Install the CLI on Windows from PowerShell**: `irm
  https://spiderme.org/install.ps1 | iex` puts `spider.exe` in
  `%LOCALAPPDATA%\Programs\spider` and on the user's PATH; `-Version
  X.Y.Z` a release (checked against the SHA-256 GitHub gives for it),
  `-Version canary` a build of `develop`. It replaces a `spider.exe` that
  is running. `spider self-update` uses it on Windows, and `install.sh`
  run from Git Bash or MSYS points to it instead of failing with
  "Unsupported operating system".
- **The app `spider new` writes uses the width of the screen**, from a
  phone to 4K. The `app` layout was 896 px wide at any size; it now takes
  the screen up to 2560 px, with margins that grow with it, and a new
  `reading` layout keeps text pages and forms narrow. `src/styles.css`
  adds two breakpoints for desktop screens, `fhd` (a Full HD window,
  112rem) and `big` (QHD and up, 150rem), and the lists `spider g feature`
  writes are grids that gain columns with them; a long name wraps inside
  its card instead of pushing the page sideways on a phone. `spider ui add
  confirm-dialog` puts the dialog in both layouts. Apps made before keep
  their layouts. `scripts/layout_widths.mjs` checks pages at nine widths,
  320 px to 4K.
- **`spider add tailwind`**: Tailwind in an app made without it (`spider
  new --minimal`), as every other app has it: `src/styles.css`, the
  build step that turns it into `public/css/app.css` with the standalone
  binary (no Node), the `<link>` through `asset_url` in the layouts (or in
  each whole page), `bin/` and `public/css/` in `.gitignore`, and
  `bin/tailwindcss` itself. It changes nothing in an app with Tailwind,
  and prints the lines to add when `build.zig` was changed by hand.
- **`spider g feature <name> --no-db`**: a feature without a table, its
  routes and their access test, a controller and one page at `/<name>`
  (JSON with `--api`), linked from the menu. It is what the command does
  in a project without a database (`--no-db`, `--minimal`), where it used
  to refuse. The page extends the app's layout, or is a whole document in
  an app without one.
- **`spider fmt`** indents the templates: four spaces for each level of
  elements, components and `if` / `for` blocks, the children of `<html>`
  at the left as in the generated layouts. Only the spaces at the start of
  a line change; `<pre>`, `<textarea>`, `<script>`, `<style>` and comments
  are kept as written. `--check` lists what is not formatted and exits
  with 1; `--stdin` formats what comes in, for an editor to run on save
  (HTML formatters read `if (...) {` and `}` as text and undo the
  indentation of what is inside them).
- **`spider ui add <name>...`** copies components into
  `src/shared/components/`, where they are the app's to edit, with the
  components, the script and the stylesheet they need: button, icon-button,
  button-link, badge, field, page-header, empty-state, stat, tabs, nav, modal,
  confirm-dialog, theme, theme-select. They are Tailwind and the `ui-*` classes
  every kit has, and work with htmx 2 and 4. `spider ui list` says which are
  installed, which the app edited and which have a newer version (`ui.lock`
  records what was written); `spider ui remove` refuses one that is used.
- **`spider ui catalog`** writes the page `/components`, with every component
  the app has and how it is called. It answers only while developing.
- **`spider check` reads the contrast of `src/theme.css`** (`theme-contrast`):
  a text color hard to read on its surface, in light, in dark and in each
  scheme.
- **A component takes extra attributes**: `...attrs` in its `-- props:` line
  and `{ attrs }` in its element. `<Button label="Save" hx-post="/books/{ id }"
  disabled="{ locked }" />` gives them, read in the caller's scope; a name that
  is not an attribute does not compile.
- **A prop may list the values it takes**: `variant: primary|ghost =
  "primary"`. Another value does not compile, nor does a Zig enum with another
  tag.
- **Templates read enums** (and optional ones), as the tag's name.
- **A guide to clean code in a Spider app** (`docs/guides/clean-code.md`,
  shipped with the package), with its rules in `llms.txt` and in the
  `AGENTS.md` that `spider new` writes.
- **`spider new <name> --minimal`**: the `src/main.zig` every project
  has, one feature (`src/features/home`: a route, a page and a component
  that declares its props) and its tests, laid out as the clean code guide
  says. No database, Tailwind or Docker; `spider dev` and `zig build test`
  work on it. It takes no other option.
- **A call to a component that does not exist fails the build.** Under
  `c.view` and `c.viewFragment`, `<BookCrad />` with no `BookCrad.html`,
  `book_crad.html` or inline definition is a compile error at the line of
  the call; at run time it rendered nothing.
- **The check's messages start with the template's file and line**:
  `views/home.html:7: view "home" (in <Card>): ...`. What a component
  reads is reported at the line of its call. `spider.addTemplates` passes
  the directory to the generator (its optional third argument); without
  it, a relative `source_dir` names the files.
- **What a component reads through a prop is checked against the
  caller's data.** `<BookCard book="{ b }" />` in `for (books) |b|`, with
  the component reading `{ book.title }`, makes `c.view` check
  `books[].title`: a field the item does not have, a loop over a
  non-list, a struct printed as text fail the build, as they do in the
  page itself.
- **`spider check` warns about a component without a `-- props:` line**
  (`component-no-props`): a component file that templates call and that
  declares nothing is not checked at its calls and sees every name of its
  caller. `-- props:` alone declares a component that only takes a slot.
  The components `spider new` and `spider g feature` write declare their
  props, and the generated pages pass them in the call.
- **`spider.addTemplates(b, spider_dep, "views")`: an app's templates from
  one line in `build.zig`.** It runs the template generator on every
  `*.html` and `*.md` file under the folder and hands the result to the
  `spider` module: `c.view` checks views against their templates
  and a release build embeds them, with nothing declared in `main.zig`.
  An app that declares `pub const spider_templates` in `main.zig` and runs
  `generate-templates` itself keeps working unchanged.

- **`c.view` checks component calls against their `-- props:`
  line.** A prop the component does not declare (`<Hello nmae="…">`), a
  literal of the wrong type (`year="1969x"` for `year: int`), a required
  prop that neither the call nor the data gives, and a name the component
  reads that is not one of its props are compile errors naming the view,
  the line or the component, as a missing field already was. Until now the
  first two were warnings at run time and in `spider check` only.

- **`spider.mssql`: Microsoft SQL Server.** A native TDS 7.4 driver in Zig
  (SQL Server 2012 and later, Azure SQL), with TLS and a connection pool,
  behind `.mssql = true` on the dependency. The same `query`, `queryOne`,
  `queryExecute`, `begin()` and `transaction()` as `spider.pg`; errors carry
  the `spider.pg` names, so `statusForError` maps them the same way.
  `zig build test-mssql` runs its tests against a disposable server
  (`docker-compose.mssql.yml`).

- **README: Acknowledgements.** A section thanks the authors of the
  libraries Spider is built on: pg.zig and zqlite.zig (Karl Seguin) and zio
  (Lukáš Lalinský). The SQLite module's copy of zqlite.zig now carries its
  MIT license file, as the license asks.

- **Each project runs the CLI of its own Spider release.** In a project
  pinned to another release (`?ref=vX.Y.Z`), `spider` installs that
  release's CLI once into `~/.cache/spider/cli/X.Y.Z` (or
  `$XDG_CACHE_HOME/spider/cli/X.Y.Z`; on Windows
  `%LOCALAPPDATA%\spider\cli\X.Y.Z`, never added to PATH) and runs it with the same arguments,
  so projects on different versions live side by side on one machine and
  nobody has to move. A project on a branch, a commit or a local path keeps
  the installed CLI (with the warning above); so does `SPIDER_DISPATCH=0`.

- **`spider update` and `spider self-update` take a version or a
  channel.** `spider update` moves the project to the latest release (as
  before), `spider update X.Y.Z` to that release (checked to exist first:
  `zig fetch` of a missing tag would save the default branch without a
  word), `--patch` to the latest patch of the project's release line, and
  `--canary` to the develop branch. `spider self-update` installs the
  latest CLI (as before), `X.Y.Z` that release, `--canary` a build of the
  develop branch; the install script takes `--version canary` (needs git
  and zig).

- **The CLI warns when a project is on another Spider.** Before `spider g`,
  `add`, `remove`, `ui`, `icons`, `migrate`, `check`, `dev`, `routes` and
  `install`, it reads how the project's build.zig.zon pins Spider
  (`?ref=vX.Y.Z`, a branch, a commit, a local path) and, when that is not
  its own version, says so and shows how to install the matching CLI
  (`install.sh --version X.Y.Z`): code it writes follows its own version.
  It does not stop the command. A local path or a commit is not checked.

- **Compiled templates in release builds (Elroy).** The template generator
  also compiles every template it can into a Zig function, and
  `c.viewChecked` renders with it in a release build: the data is read by
  field (no conversion to a value tree, no name lookups) and the HTML is
  byte for byte the interpreter's. Components and layouts are compiled
  once as shared functions; markup is written as slices of the embedded
  template files. Debug builds, `c.view`, `templates_strict` other than
  `.off`, a default layout added per request and templates Elroy does not
  compile (`current_user`, a condition that calls a function, a component
  that includes itself) keep the interpreter. `Config.compiled_templates`
  (default true) turns it off. A parity test renders a set of templates
  both ways. On a catalog page: about 13 thousand to 52 thousand requests
  per second; on a 561-template app, about 4 MiB more code and two more
  minutes of release build.

- **`installApp(b, exe)` in build.zig, and apps from `spider new` use
  it: a release binary without its debug info, `<app>.debug` next to it.**
  The binary that ships is small and still names the functions in a
  crash's stack trace; with `<app>.debug` beside it (keep it with each
  release) the trace has files and lines. A release build keeps its debug
  info for this: `-Doptimize=ReleaseSmall`, which the generated Dockerfile
  uses, used to drop it, and a crash printed no stack trace at all. The
  split uses `llvm-objcopy`, else the system `objcopy` (native target);
  with neither, or with `-Ddebug-info=true`, the debug info stays inside
  the binary. The generated Dockerfile installs binutils. An app made
  before this keeps `b.installArtifact(exe)` until it switches.

- **`Config.request_memory_retain`**: how much request memory a
  connection keeps for its next request (default 1 MiB). Lower it for
  many idle keep-alive connections and little memory.

- **`c.viewChecked(name, data, opts)`: the view and its data checked when
  the app compiles.** The build reads every template (with the components
  and the layout it uses) and lists what it reads from the view's data;
  `viewChecked` compares that with the type of `data`. A template that
  does not exist, a name the template reads that the data does not have
  (`books[].titel`), a value of a type templates do not render (an enum, a
  list of numbers), a struct printed as text, a loop over something that
  is not a list, or a value of the wrong type for a typed component prop
  (`year: int` given a string) is a compile error that names the view, the
  line or the component it was read through, and the fields the data has.
  All the problems of a view come in one error. A name read only behind
  `?? "default"` or `x == null`, or a declared prop the call leaves out,
  may be missing. Needs the generated templates (`spider.addTemplates` in
  `build.zig`); `c.view` is unchanged and still checks nothing.

- **A default layout for pages, per group or for the app.**
  `group.defaults(.{ .layout = "admin" })` puts every page of the group
  whose template has no `extends` inside the `admin` layout; a route can
  name its own (`.layout = "auth"`) or none (`.layout = ""`), and
  `Config.default_layout` covers the rest of the app. Off by default: a page
  with `extends` keeps its own, and a whole document (`<html`), an htmx
  request that is not a boosted navigation, `viewFragment` and `-- doc`
  views are never wrapped. `Config.layout` is still unread (deprecated);
  an app that sets it does not get a default layout from it.
- **A component can declare its props** on its first line:
  `-- props: title!, year: int, finished: bool = false, size = "md"`
  (`!` required; `string`, `int` or `bool`; a default). Opt-in: a component
  without the line works as before. When it renders, a prop the call
  leaves out takes its default; a required one may also come from the
  caller's names (a component sees them), and is reported when neither
  gives it; a prop the component does not declare and a literal of the
  wrong type (`year="1969x"`) are reported; `bool` literals become true or
  false. Reports follow `Config.templates_strict` (`.error` fails the view
  with `error.TemplatePropInvalid`). `spider check` and
  `expectConventions()` check every call against the declaration before
  anything runs: an undeclared prop or a literal of the wrong type is an
  error (`component-props`), a required prop the call does not give is a
  warning (`component-required`). A `-- props:` line that does not parse is
  a syntax error of the component.
- **Templates say when they read a name that is not there.** A variable or
  a field the handler did not pass (a typo, a field left out), a prop the
  component reads and nobody gives it, a component or a layout that does
  not exist: until now each one rendered empty without a word. With
  `Config.templates_strict` (`spider.TemplateStrictness`):
  - `.warn`, the default in a Debug build, renders as before and logs one
    line per name and view: `[spider] template "posts/show" in <Card>: name
    `titel` not found; it renders empty`;
  - `.error` fails the view with `error.TemplateNameNotFound` (a 500),
    for an app's tests;
  - `.off`, the default in a release build, is the old silence.
  A null optional field is declared, not missing: it renders empty, is
  false, takes the `??` default and is `== null`, and is never reported;
  neither are `x == null` checks, `{ x ?? "default" }`, `slot`, `loop`,
  `.len` and a list index past the end. A component still sees its
  caller's names. A `spider.Template` made by the app itself keeps
  `.strict = .off` unless it sets it. `current_user` is always declared
  (with no value when nobody is signed in).
- **`spider.Path` reads enums**, by tag name:
  `spider.Path(enum { daily, weekly }, "period")` takes `/reports/weekly`;
  any other name is a 404.
- **`spider.errorHandler(.{ .not_found_view = "not_found" })`** renders that
  view for a full-page 404 (an unknown route, `error.NotFound`, a path value
  that is not of its type), with `.message` (the 404 text of `messages`) and
  `.path`. JSON and htmx callers keep their usual answers.

### Security

- **`spider install` checks the SHA-256 of everything it downloads.**
  Tailwind (every platform), daisyUI, Alpine, htmx 2 and 4 (and the SSE
  extension), the Tabler webfont and the icon-set tarballs are compared
  with the hashes pinned in `src/cli/checksums.zig` before anything is
  written or made executable. A file that does not match, or a URL with no
  pinned hash, is refused and nothing is written. A cached file that fails
  the check (one cached before this, or changed since) is downloaded again.
  Bumping a version means adding its hashes there; the file says where to
  get each one from two sources, and a test fails when a URL has none.

## [0.12.1] - 2026-11-08

### Added

- **A template syntax error says where and how to fix it.** A view that
  does not parse still answers 500, but the log line now names the
  template, the line, the text that failed and the form that works,
  instead of only `ExpectedBrace`:

  ```text
  template "home/rules", line 5: { if (r.effect == "allow") "badge-success" }: an `if` inside { } needs its body in braces
      fix: { "badge-success" if (r.effect == "allow") } (a class or an attribute), or if (r.effect == "allow") { ... }
  ```

  The same for an unclosed `{ `, block or `(`, and a `for` without
  `|item|` or braces; components, slots and layouts say their name.
  `spider check` (and `spider.testing.expectConventions()`, which
  generated apps run in `zig build test`) parses every template and
  reports the error as `template-syntax`, so it no longer waits for
  someone to open the page. `Template.initNamed` is `Template.init` with
  the name in that log line.
- `{ if (cond) "x" }` (no braces around the body) was never a form of
  Spider's templates: at the top of a template it failed, and inside a
  `for` it printed nothing. Since 0.12.0 it fails everywhere; write
  `{ "x" if (cond) }` or `if (cond) { x } else { y }`.

### Fixed

- **`spider dev` sees a migration file added while it runs.**
  `addMigrations` lists the `.sql` files when build.zig is configured, and
  the `zig build --watch` that `spider dev` runs never configures again:
  a migration added (or removed) during a session never reached the
  binary, so the app ran the new code against the old schema without
  seeing the migration as pending. `spider dev` now checks the set of
  `.sql` files under `src/` every second and starts the build again when
  it changes (editing a file is still the watch's job). A new migration is
  in the running app within a few seconds.

- **A query with an optional filter on a parameter is no longer kept in
  `spider.pg`'s statement cache** (`($1 = '' OR col = $1)`, `$2 = 0 OR`,
  `$3 IS NULL OR`, `($4 = 'all' OR ...)`, `$5 = true OR`, `$6 <> 'x' OR`,
  `OR $1 IS NULL`, `COALESCE($1, col)`, `NULLIF($1, '') IS NULL OR`, a
  boolean parameter alone in `OR`/`AND` such as `($2 OR NOT x)` or
  `(x.active OR $2::boolean)`, and `CASE WHEN $1 THEN a = $2 ELSE b = $2
  END`; a `CASE WHEN $1` that picks a value stays cached). After a few runs
  of a named statement Postgres may switch to a generic plan, which cannot
  drop the unused branch and serves every combination of filters, often
  by reading the whole table: a 20 000-row list page went from 2 ms to
  293 ms in an app after 0.12.0. Such a query now runs unnamed, planned
  for its values every time, as before 0.12.0 (one round trip more than a
  cached statement when Postgres would have kept a good plan: ~50 us).
  `/* spider:no-cache */` in the SQL keeps any other statement out of the
  cache. To keep the cache for a list with optional filters, build the SQL
  with only the filters in use.

## [0.12.0] - 2026-11-07

Faster apps and lighter builds. Static files go gzipped and versioned
(`asset_url`, now built in and used by the generated layouts), `spider.pg`
keeps prepared statements per connection, Debug binaries are less than half
the size, and every build prunes the `.zig-cache` it leaves behind. Plus
template, form, auth and CLI fixes.

Upgrading: change the Spider dependency to v0.12.0. Modules must accept it
(`.spider = ">=0.12.0 <0.13.0"` or a range that contains 0.12.0); the
official modules do from spider-modules' matching commit. Behind PgBouncer
in transaction mode without `max_prepared_statements`, set
`PG_STATEMENT_CACHE=0` (or `DbConfig.statement_cache = 0`). An app's own
`asset_url` helper keeps working and still takes precedence.

### Added

- **`spider.pg` keeps prepared statements per connection**: a query with
  parameters run again on the same connection skips parsing and planning.
  Measured on the same connection: a query with six joins went from
  ~1.9 ms to ~0.4 ms, a primary key lookup from ~240 us to ~150 us. Up to
  256 statements per connection (`DbConfig.statement_cache`, or
  `PG_STATEMENT_CACHE`); `0` turns it off, as PgBouncer in transaction
  mode without `max_prepared_statements` needs. After a migration changes
  a table a cached statement reads, Postgres refuses the statement: it is
  prepared again and the query run once more (inside a transaction the
  error is returned, as Postgres aborted the transaction).

- **Static files are served gzipped** to clients that accept it: text
  files (CSS, JavaScript, SVG, JSON, HTML, ...) of 1 KiB or more, with
  `Content-Encoding: gzip` and `Vary: Accept-Encoding`. Each file is
  compressed once (best level) and kept in memory until its content
  changes. `spider.gzip` never reached them, as they are answered before
  the middlewares. A generated app's `app.css` goes from 80 KB to 12 KB,
  htmx from 52 KB to 17 KB.
- **Every build of a Spider app prunes its `.zig-cache`.** Zig never
  removes old outputs: each build left a new copy of the app's binary
  (hundreds of MB in Debug), and nothing removed the old ones.
  The first `testManifest()` step of a build now keeps the two newest
  copies of each binary (outputs younger than two minutes are never
  touched) and clears old `tmp/` leftovers, in `.zig-cache` and in the
  `spider dev` cache inside it. Nothing changes in the app's build.zig.
  An output goes only when two newer copies of the same binary exist
  (same name, size within 0.5%): the newest output of a step must stay,
  as Zig fails the step instead of compiling it again when it is gone.
  Only programs (the app, test binaries) are removed, never libraries or
  objects (compiler_rt, libc, a C library), and a `.zig-cache` that also
  holds Zig's global cache (CI with `ZIG_GLOBAL_CACHE_DIR=.zig-cache`) is
  left alone.
  Spider's own build does the same before every step (`test`, `test-pg`,
  `test-e2e`, ...). `SPIDER_KEEP_ZIG_CACHE=1` turns it off.
- **`spider clean`** keeps only the newest copy of each binary;
  `spider clean --all` deletes the whole `.zig-cache`.
- **`{ asset_url("css/app.css") }` is built into templates**: the file's
  URL with a version from its content (`/css/app.css?v=<hash>`), which the
  static files answer with a year-long `immutable` cache. A release build
  hashes each file once; a Debug build on every call, so edits show at
  once. Nothing to list in build.zig. An app's own `asset_url` helper
  still takes precedence.

### Changed

- Spider and the CLI are 0.12.0; `spider new` starts projects on it.

- **Generated layouts load their CSS and JavaScript through
  `asset_url`** (`spider new`): `/css/app.css?v=<hash>` and the same for
  htmx, Alpine and `stores.js`, cached by the browser for a year instead
  of asked again on every page. The paths keep their leading slash, so an
  older CLI's `spider install` still sees which htmx a project loads.

- **Debug builds of apps are less than half the size and build twice as
  fast.** Spider's generic code made a copy of itself per struct field:
  each field mapped by `spider.pg` had its own log calls, and each type
  given to a template its own converter and render loop. That code is now
  shared, and only a small reader per field remains. Measured on an app
  with ~1,400 query row types and ~390 view data types (Debug, zio): the
  binary went from 776 MB to 296 MB, a clean build from 42 s to 21 s, a
  rebuild after an edit from 43 s to 20 s, and the build's peak memory
  from 1.6 GB to 1.1 GB. Behaviour and log lines are the same.

- **The check report names the app's migrations apart from the
  modules**: `spider: the app's migrations are not ready, refusing to
  start` (or `N module(s) and the app's migrations ...`) instead of
  counting the app as a module. `ModuleReport.checked` counts modules only;
  `ModuleReport.app_migrations` says the app's were checked.
- **`spider.auth.jwtVerify` allocates every string of the claims with the
  allocator it is given.** Pass an arena (`c.arena`, as the `Auth`
  middleware does). With a general-purpose allocator the caller frees
  each string, and a payload that fails to parse half way leaves the
  strings read so far allocated.
- **Template conditions read a name on either side.** `if (loc.id ==
  selected_id)` compares with the value of `selected_id`; it used to
  compare with the text "selected_id", so such a condition was never
  true. Each side is a quoted string, a number, `true`/`false`, `null` or
  a name. A bare word that is no name in the data is now "", not that
  word: quote literals (`role == "admin"`).
- **A function call in a template condition fails the render**
  (`error.UnsupportedCondition`, logged with the condition):
  `if (std.mem.eql(u8, m, "x"))` used to be false without a word.

### Fixed

- **A literal component prop was read as a name of the caller's data**:
  `<Field name="cst_icms" />`, on a page whose data had `cst_icms = "90"`,
  rendered `name="90"`, and the form saved into another field. A literal
  is now its text; only `attr="{ expr }"` is looked up. An expression
  prop that resolves to nothing is empty (it was the text of the
  expression).
- **`spider.form` `FormData.getArray` of a field sent once** (one
  checkbox ticked, without `[]` in its name) returned a slice of memory
  in its own stack frame, which the next call overwrote: a crash or
  garbage values later.
- **`spider.auth.jwtVerify` with claims of your own** returned `sub` and
  every string other than `email`, `name` and `locale` pointing into
  memory freed before it returned.
- **`== null` / `!= null` in a template** compared with the text "null":
  `if (id != null)` was true for a missing `id` and for a null optional.
  A missing name and a null optional are now null.
- **`{ list.len }` printed nothing**; it prints the count, as `.len`
  already did in conditions.
- **`{ selected if (o.on) }` inside a `for` or an `if` printed nothing**,
  even with `o.on` true: the body of a block did not know the
  `{ word if (cond) }` / `{ "class" if (cond) }` sugar. It works there as
  at the top of a template.
- **`views_dir = null` scanned `src` for templates** and printed a
  warning; it scans nothing now.
- **Several copies of an app migrating a new PostgreSQL database at once**
  failed (all but one: "duplicate key value violates unique constraint
  pg_type_typname_nsp_index"): `schema_migrations` is now created under
  the migrations' lock.
- **`spider new --api --pg` generated a SQLite project that did not
  compile.** It generates a PostgreSQL one, with its migrations built
  into the binary.
- **`spider check --modules` and `spider routes` applied the pending
  migrations** of a generated project (its `main()` migrated before
  `listen()`). They change nothing now, and on PostgreSQL the check
  reports the app's migrations not applied yet. New `spider.inspecting()`
  says whether a run is one of them.
- **The toast of generated apps never showed `spider.errorHandler`'s
  `spider:toast` event** (a failed htmx request). The `<Toast />`
  component shows `$store.toast` and listens to it, on htmx 2 and 4.
- **`spider new` on a CLI whose release is not tagged yet** saved the
  main branch under the missing tag's name (`?ref=v0.11.0#<main>`). It
  checks the tag first (`git ls-remote`) and says it uses main.
- **`spider g feature` said "until spider migrate, /notes answers 500"**:
  the app applies the new migration as it starts, so it says to restart
  it. The help of `spider g` and the AGENTS.md of SQLite projects say the
  same; a project without a database no longer lists `spider migrate`.
- Docs: path parameters (`c.params`, `spider.Path`) are percent-decoded;
  `listen()` reads `PORT`; the PostgreSQL defaults are `spider` /
  `spider` / `spider_db` with a pool of 10.

## [0.11.0] - 2026-10-18

Modules (RFC 0001, `docs/rfcs/0001-modules.md`): packages that plug into an
app through one contract that is checked before they can run, and one
migration engine for the modules and the app, in the binary. Nothing here
asks an existing app to change: an app without modules builds, migrates
and starts as before, and its migration history stays valid.

### Added

- **`spider.module(.{ ... })` and `server.mountModules(.{ ... })`.** A
  module declares a manifest: name, version, the Spider range it supports,
  the modules it requires, its migrations and the environment variables it
  reads. At compile time Spider checks the manifest (the range against
  `spider.version` included), the exact signatures of `check`, `boot`,
  `shutdown`, `jobs` and `routes` (a route builder with parameters is an
  error, not skipped), unique names and the dependencies between modules
  (missing or circular), and computes the order they start in.
- **Modules are checked before the server listens.** `listen()` runs, for
  every module, Spider's own checks (required environment variables;
  migrations applied, with the checksum they ran with) and the module's
  `check(c: *spider.Check)`, and refuses to start with
  `error.ModulesNotReady` and a report listing every problem.
  `server.check(arena, io)` gives the same report to an app's tests;
  `spider check --modules` (`SPIDER_CHECK=1`) prints it.
- **Modules ship their migrations.** `server.migrate(arena)`
  (`spider migrate`, `SPIDER_MIGRATE=1`) applies them in start order, each
  in its own transaction with its `schema_migrations` row, under an
  advisory lock. They are recorded as `module/name` with a SHA-256
  checksum (a new nullable `checksum` column; the app's own rows are
  untouched); an applied migration that was edited stops the migration
  and the start (`error.MigrationChanged`); BEGIN/COMMIT inside one is
  refused before anything runs. `spider migrate` runs the modules' first
  when the app mounts any, then the app's files; `--no-modules` and
  `--modules-only` pick one side.
- **The app's migrations can live in the binary too.**
  `spider.addMigrations(b, spider_dep, "src/core/db/migrations")` in
  build.zig embeds every `*.sql` file of the folder, and
  `server.migrations(list)` hands them to the server: the same engine as
  the modules' (a transaction per migration with its row, the lock, the
  checksum), after the modules' ones, and `listen()` refuses to start
  while one is pending. Keys are the bare file names `spider migrate` has
  always written, so the rows already there count as applied; the first
  run records their checksums. Files written for the old runner keep
  working: a `BEGIN; ... COMMIT;` around the whole file is left out, and a
  migration that cannot run in a transaction (`CREATE INDEX
  CONCURRENTLY`, alone in its file) runs outside one. With it, a
  production server migrates with its own binary (`SPIDER_MIGRATE=1
  ./app`) and needs neither the CLI nor the files. `spider migrate`
  detects it and just runs the binary. `spider.migrating()` tells main()
  it is a migrate run, to skip what migrating does not need.
- **A rollback is noticed.** When the database holds migrations the binary
  does not know (a newer version applied them), the check warns and the
  server still starts: `report.warnings`, logged by `listen()`.
- **New PostgreSQL projects use the engine.** `spider new --pg` embeds
  `src/core/db/migrations/` (`spider.addMigrations`), and the generated
  `main()` migrates before it serves through `migrate()` in `src/main.zig`
  (also for the tests, on a test database). `spider g feature` and
  `spider g auth` only write the `.sql` file in such a project; projects
  with a `src/core/db/migrations.zig` list keep getting their entry.
- **Lifecycle.** Modules boot in dependency order before the features;
  `shutdown(b: spider.Boot)` runs from `server.deinit()` in reverse order,
  after the jobs stopped.
- **`spider.version`**, the version of this Spider as a
  `std.SemanticVersion`; `zig build test` fails when it differs from
  `build.zig.zon`.
- **CI and the release gate.** `.github/workflows/ci.yml` runs on every push
  and pull request to `develop` and `main`: build, unit tests (also with
  `spider.pg`), SQLite, R2/xlsx/QR code, the HTTP client against local
  servers, end to end on both io backends, `spider.pg` against PostgreSQL
  17, and the official modules (`spider-modules`, `ecosystem.yml`) against
  the same commit. `release.yml` runs it on the tag first: a release does
  not ship while a test or an official module fails.
- `test_runner.zig` is part of the package (modules' and apps' database
  tests use it).
- Docs: `docs/rfcs/0001-modules.md` (the decision and roadmap) and
  `docs/guides/modules.md` (writing and using a module).

### Changed

- `mountFeatures` skips a namespace that declares `spider_module`: it is a
  module, mounted once by `mountModules`.
- `spider migrate` refuses unknown options instead of ignoring them.
- Spider and the CLI are 0.11.0; `spider new` starts projects on it.

### Fixed

- `spider migrate` ran the `-- migrate:down` part of a file that has no
  `-- migrate:up` line, right after the rest of it (a table created and
  dropped in the same run). The down part never runs now.
- Spider fetched by URL (an app's or a module's dependency) aborted its
  build while configuring: the test-e2e step listed a folder that is not
  part of the package. That step now exists only in Spider's own build.

## [0.10.1] - 2026-10-10

What building a second example app on PostgreSQL and htmx 4 turned up.
Nothing here asks an app to change: pages with lists render much
faster, an SSE stream no longer misses the event sent right after it
opens, and there is more to use (array columns in `spider.pg`,
`c.htmxRedirect`, `spider new --htmx=4`).

(The entries of 0.10.0 below were still under "Unreleased" in the
changelog shipped with that release.)

### Added

- **`spider new --htmx=4`**: a project on htmx 4. Its layouts load
  `/js/htmx4.min.js`, `spider install` fetches htmx 4.0.0 (and its SSE
  extension when a layout loads `/js/htmx4-sse.min.js`), and `spider g
  feature` writes its views in the words of the version the project
  loads. htmx 2 stays the default: htmx 4 changed attribute
  inheritance, error swaps and event names, and an existing project
  does not move by itself.
- **`c.htmxRedirect(url)`**: where to go after a form, whoever posted
  it. A form htmx posted gets the address in `HX-Redirect`; any other
  request a 303. Answering htmx with a plain redirect makes the browser
  follow it and hand htmx the next page as the content to swap in,
  which is a classic way to end up with a page inside a form.
- **SSE messages without a name.** An event name of `""`
  (`hub.emitHtmlTo(channel, "", html)`, `sse.sendHtml("", html)`) sends
  the data with no `event:` line. htmx 4 swaps only such messages into
  the page (a named one becomes a DOM event there); htmx 2 keeps using
  named events with `sse-swap`.
- **`sse.open()`**: sends the response head of a stream now, for a
  handler that does long work before it joins a channel.
- **`spider.pg`: an array column maps to a slice field.** A struct with
  `features: []const []const u8` takes a `TEXT[]` column, `ids: []const
  i64` a `BIGINT[]`, and so on for every element type a field can have.
  It did not compile before, and the way around was to turn the array
  into text in the query. One dimension; a NULL element needs an
  optional element type (`[]const ?i32`), otherwise it is
  `error.UnexpectedNull`; an array of arrays is `error.TypeMismatch`.

### Changed

- **`spider install` fetches htmx 2.0.11** (it was 2.0.4). A project
  that already has `public/js/htmx.min.js` keeps the file it has:
  delete it and run `spider install` to get the new one.

### Fixed

- **A `for` in a template copied the whole page's data on every
  iteration**, and so did every component. A list inside a list cost
  its size squared: a grid of 20 rows by 20 cells made 835,000
  allocations, and a page with a 6 by 24 grid took 200 to 350 ms to
  render where its neighbours took 5. An iteration and a component now
  open a small context on top of the page's (they see everything, and
  hold only their own item and props). The same grid: under 10,000
  allocations.
- **Two generators run in the same second gave their migrations the
  same number** (`spider g feature a && spider g feature b` in a
  script). A new migration is now numbered after every one the project
  has.
- Doc comments that were no longer true: `Mailer.send` said a delivery
  had no time limit (it has had one since 0.10.0), and `HtmxHeaders`
  did not say that `trigger_after_swap` and `trigger_after_settle` are
  ignored by htmx 4.
- **An SSE stream looked open to the client before its handler was on a
  channel.** The response head was sent as soon as the request arrived;
  the handler joined its channel a moment later, and an event emitted
  in between was lost with nothing to show for it (a page that opened
  its stream and missed the change that came right after). The head is
  now sent when the handler listens (`join`, `subscribe`, `wait`) or
  with its first event. `subscribeWithReplay` opens after every channel
  is added.

## [0.10.0] - 2026-10-10

A review of the whole library: every public name documented and checked
(`zig build test` now fails on one that is not), and the defects that
review found, fixed one by one with a test each. Several fixes change
what an app sees, which is why this is 0.10 and not a patch: the entries
marked **Breaking** under "Changed" say what to adjust. The ones most
apps should read first: a `.env` file never replaces a variable of the
process; forms use the defaults of their struct; a path parameter
arrives decoded; `.roles` and `.org_roles` answer 401 to a request that
is nobody's; SSE sends CORS headers only for `sse_allowed_origins`;
SQLite maps rows strictly; `useAt` matches whole path segments.

### Added

- **`QR.encodeAuto(allocator, text, ecc)`** (`spider.qrcode`): the
  smallest version the text fits in. `encode` takes a fixed version, so
  every app wrote its own loop over the versions.
- **`keys.privateKeyText()` and `keys.publicKeyText()`** on what
  `WebPush.generateKeys` returns: the two values as `PushConfig` and
  the `VAPID_*` variables take them. `generateKeys` gave raw bytes and
  the config wanted base64url, with nothing in between.
- **`zig build test-qrcode`**: the QR code module's tests, which no
  build step ran.
- **A time limit for sending mail**: `MAIL_TIMEOUT_MS` (or
  `Settings.timeout_ms`, and `timeout_ms` on `Brevo`, `Resend` and
  `Postmark`), 30 seconds by default. A provider that accepted the
  connection and then stayed silent held the request that was sending
  for as long as it liked; the delivery now fails with
  `error.MailDeliveryFailed`. 0 keeps the old behaviour.
- **`auth.cookieFor(alloc, token)` and `auth.cookieCleared(alloc)`**
  (`spider.auth.Auth`): the Set-Cookie values for the cookie that Auth
  reads. They follow `AuthConfig.cookie_name` and `secure_cookie`, which
  nothing honoured: the free `cookieSet`/`cookieClear` always wrote a
  cookie named "token", so an app that set `cookie_name` wrote one
  cookie and read another.
- **`clerk.loginHandler()` / `clerk.login(c)`**: the login route for
  Clerk's OAuth flow. It redirects with a random `state` that it also
  keeps in a cookie. `Clerk.authUrlWith(arena, .{ .state })` is there
  for an app that keeps the state its own way.
- **`spider.google.clearState(c, config)`**: a `.cookies` entry that
  removes the state cookie in the response after a callback (it used to
  stay for its 10 minutes).
- **`c.io()`**: the `std.Io` the server runs on, for code inside a request
  that needs one (the HTTP client, files, sleep). It replaces reading the
  field `c._io`, which keeps working.
- **`static_max_file_bytes`** in `spider.config.zig`: the largest static
  file served. The limit was already there, fixed at 10 MiB and unnamed: a
  bigger file answered 404 with a log line that only said
  `StreamTooLong`. The default is the same; the log now names the file,
  the limit and the setting.
- **Google sign-in, complete: `spider.google.login` and
  `spider.google.callback`.** `login(c, config)` sends the visitor to
  Google with a random `state` that it also keeps in a cookie;
  `callback(c, config)` refuses a callback whose state is not this
  browser's (someone else finishing a login in the visitor's browser),
  then trades the code and returns the profile. `authUrlWith(arena,
  config, .{ .state })` is there for an app that keeps the state its own
  way.
- **`server.wsWith(path, handler, config)`**: a WebSocket route that says
  who may open it, like `sseWith`. `ws()` took no config, so its routes
  declared no access: any app with a WebSocket route could not start with
  `require_route_access` on, and a socket could not be limited to signed-in
  users at the route. A request that fails the checks is answered 401 or
  403 before the protocol is switched.
- **xlsx: names for four types a caller meets.** `xlsx.ReadLimitKind`
  (`ReadDiagnostic.limit`), `xlsx.ReadPart` (`ReadDiagnostic.part`),
  `xlsx.SheetVisibility` (`SheetInfo.visibility`) and `xlsx.DateSystem`:
  they were types of public fields with no name to write.
- **`current_user` in every view.** When the request has a user (a session,
  a token, `c.setUser`), templates can read `current_user.id`,
  `current_user.email` and `current_user.name` without the handler passing
  them, in the layout and in components too: `if (current_user) { ... }
  else { ... }`. A handler that passes its own `current_user` keeps it.

### Changed

- **`Config.layout` and `Config.env` are deprecated.** Nothing reads
  either (a template names its layout with `extends`; the environment
  changes no behaviour). They still compile, and will be removed in a
  future release: take the two lines out of `spider.config.zig`. New
  projects are generated without them.
- **Breaking: `QR.encode` with a version outside 1-40 is
  `error.InvalidVersion`.** It was an assertion: a stop in a Debug
  build and undefined behaviour in a release one.
- **A refused push is logged once, at `warn`, with the push service
  only.** `send` logged it at `err` with the whole endpoint (which is
  what lets its holder push to that device) and `sendRaw` did not log
  it at all.
- A handful of helpers of the xlsx module, the mail transports'
  `payload` and `spider.dev_reload` are marked internal: they were
  documented as API but no app can reach them (or should).
- **A page that `extends` a layout nobody registered says so in the
  log.** It rendered without the layout and without a word (a typo in
  the name, a layout file outside the views directory).
- **`spider.env.getBool` reads any letter case**, and `on` / `off`:
  `TRUE`, `Yes` and `On` used to give the default.
- **A `.env` file over 64 KiB, or one that cannot be read, is a warning
  in the log.** It was skipped without a word and the app started
  without its settings.
- **The `.gitignore` warning looks at what the file ignores.** A line
  such as `.env.example` contained the text ".env" and was enough to
  silence it while `.env` itself was not ignored.
- **Breaking: `spider.pg.queryOneWith` and `spider.pg.Config` are gone.**
  `queryOneWith` (deprecated) allocated the strings of every result
  with the allocator given to `init` and never freed them: use
  `queryOne(T, arena, sql, params)`. `pg.Config` was read by nothing:
  `init` takes a `DbConfig`.
- **SQLite: `queryExecute(i64, ...)`** did not compile, with an error
  about types deep in the module. It now says what to do: a script
  returns no rows, pass `void`.
- **Breaking: `.roles` and `.org_roles` answer 401 to a request that is
  nobody's**, as `.authenticated` and `.policy` already did. They
  answered 403, which says "you may not" to someone who only has to log
  in, and an `onError` that sends 401 to the login page never saw it.
  Someone signed in without the role still gets 403. (Nobody's: no
  user, no role and no organization on the request.)
- **`spider.session`: a bad `Authorization: Bearer` no longer hides a
  good cookie.** The header was the only token looked at when present,
  so a browser session behind something that adds its own Authorization
  header was anonymous. The cookie is now tried when the header is not
  a valid token.
- **Breaking: the Clerk callback checks the OAuth `state`**
  (`ClerkConfig.verify_state`, on by default). It did not: anyone could
  send a visitor a callback link carrying a code of their own, and the
  visitor's browser was logged in as them. A callback whose state is
  not the cookie's is now sent back to `login_path` before Clerk is
  asked anything. A login must start at `clerk.loginHandler()`; an app
  that redirected to `authUrl()` itself mounts the handler instead.
- **`Clerk.authUrl` URL-encodes** the key and the redirect address.
- **Clerk's session cookie is `Secure` only when the app is reached over
  https**, the same rule as Keycloak and Google.
- **Breaking: a JWT must say `"alg":"RS256"` in its header**
  (`spider.jwks`, and so Keycloak and Clerk). The header's `alg` was not
  read: every token was checked as RS256 whatever it claimed. A token
  that names another algorithm, `none`, or no algorithm is now refused
  with `error.UnsupportedAlgorithm` (a 401 from the middleware).
- **Breaking: Keycloak's cookies are `Secure` only when the app is reached
  over https** (`redirect_uri` does not start with `http://`). They were
  always Secure, and a browser drops a Secure cookie that arrives over
  plain http: on a developer's machine at an address other than
  localhost, the login never completed. Nothing changes for an app
  served over https.
- **Breaking: `KeycloakConfig.state_prefix` is gone.** Nothing read it.
  Remove the line from the config.
- **`Keycloak.authUrl` URL-encodes** the state, the client id and the
  redirect address. They went into the URL as given: a `&` in the state
  became another parameter.
- **A token not valid yet (`nbf`) in `api_mode`** gets the same JSON 401
  as the other refusals; it was the one answered in plain text.
- **Breaking: a path parameter arrives percent-decoded.** `/users/:name`
  asked as `/users/Ann%20Reed` gave `Ann%20Reed`; it now gives
  `Ann Reed`, and `a%2Fb` gives `a/b` (one value, not two segments).
  Code that decoded the value itself must stop: decoding twice turns a
  literal `%41` into `A`.
- **Breaking: a static file answers GET and HEAD only.** A POST, PUT or
  DELETE to the address of a file in `public/` was answered with the
  file, before the routes and before the cross-site check. It now goes
  to the routes like any other request (a route there answers it; none
  is a 404).
- **The logger's line for an SSE or WebSocket stream** said `open` and
  was printed when the stream ended. It now says `stream` and how long
  it stayed open (`stream 3.4s`).
- **SSE streams are no longer readable from any site.** Every stream
  answered `Access-Control-Allow-Origin: *`, fixed in the code: a page on
  any other site could read a stream that did not depend on cookies. The
  header is now sent only to the origins listed in `sse_allowed_origins`
  (`spider.config.zig`), naming the origin. **An app whose streams are
  read from another origin must list it** (or `&.{"*"}` for the old
  behaviour). An app that reads its own streams changes nothing.
- **The process's own environment wins over every `.env` file.**
  `.env.<SPIDER_ENV>` and `.env.local` used to replace variables the
  process already had (a container's `PORT`, a secret set by the
  platform); only `.env` respected them. Now no file does: the files fill
  in what is missing, `.env.local` over `.env.<SPIDER_ENV>` over `.env`,
  as before among themselves. **A deploy that ships a `.env.production` or `.env.local`
  whose value differs from the container's now gets the container's.**
- **`useAt` covers a path and what is under it, by whole segments.** The
  path was compared as text: a middleware on `"/admin"` also ran for
  `/administrators`, and one on `"/admin/*"` did **not** run for `/admin`
  itself, which left that page without the guard. `"/admin"`, `"/admin/"`
  and `"/admin/*"` now all mean `/admin` and everything below it, and
  nothing else. **Check each `useAt` of your app**: a page that was
  outside a guard by this accident is inside it now, and the other way
  round.
- **R2: a missing setting is an error when the client is created.**
  `R2.init` and `R2.initFromEnv` accepted an empty account id, key or
  bucket and failed at the first upload with a refused signature. They
  return `error.R2ConfigMissing` now and log which one. **An app that
  creates its R2 client at start without the variables set (a developer's
  machine, a test) no longer starts that way**: set them, or create the
  client only where it is used.
- **Forms: a number field with text that is not a number is an error.**
  `c.parseForm` and `spider.Form` turned "12,50" or "abc" in a number
  field into 0 and went on. It is `error.InvalidNumber` now, a 400. A
  number field left blank is still accepted (it counts as not sent).
  **A form that relied on bad input becoming 0 now answers 400**: validate
  on the page, or take the field as text and convert it yourself.
- **SQLite: a row that does not fit the struct is an error.** A struct
  field with no column of its name used to get 0, `""` or `false` without
  a word, and a NULL column read into a field that is not optional became
  `""` or 0. They are now `error.ColumnMissing` and `error.UnexpectedNull`,
  logged with the struct and the field, as in `spider.pg`. To say that a
  value may be absent, make the field optional (`?[]const u8`) or give it
  a default (`role: []const u8 = "user"`). **An app that relied on the
  silent zero has to change its struct or its SELECT.**
- **An object is true in a template condition.** `if (post) { ... }` used
  to be false whatever `post` held; it is now true when the name holds an
  object.

### Fixed

- **R2: a secret key over 252 bytes failed every signed call** with
  `error.NoSpaceLeft` (a fixed buffer). Any length works.
- **R2: `presignedPut` and `presignedGet` left a dozen strings
  allocated** unless given an arena. Only the URL is the caller's now.
- **A page with a layout that failed half way kept memory** when
  rendered with an allocator that is not an arena (the slot being
  written was never freed), and so did the conversion of the data
  given to a view when it ran out of memory: a key was allocated before
  its value, lists freed none of the items they had made, and a failed
  `set` left an entry without a key behind. `c.view()` uses the request
  arena and was not affected; `Template.render` with your own allocator
  was.
- **Loading the `.env` files a second time replaced values that had not
  changed** (the server loads them again when it starts). On musl that
  freed the string `spider.env.get` had already handed out.
- Two files nothing imported are gone (`src/internal/buffer_pool.zig`,
  and `src/internal/logger.zig`, which no longer compiled).
- **`spider.env.get` allocated a copy on every call and never freed
  it** (a page from the system each time, `getOr`, `getInt` and
  `getBool` included). It returns the process's own value now: reading
  a setting inside a handler no longer grows the process.
- **mTLS client (`spider.http_client_mtls`): the temporary files of the
  certificate were named after the clock.** Two requests in the same
  nanosecond shared them, and the next name could be guessed by anyone
  on the machine. The names are random now, and a file is never
  written where one already exists. Its failures go to the log instead
  of straight to stderr.
- **SQLite: a stored integer that does not fit the field stopped the
  process** (a 300 read into a `u8`, a negative number into an
  unsigned field) in a build with safety checks. It is
  `error.IntegerOverflow` now, as in `spider.pg`.
- **SQLite: `begin()` kept the connection when the transaction could not
  start.** With a pool, each failure took one connection away for good.
- **SQLite: the old `spider.Database` bridge split its script on `;`**,
  cutting triggers and any `;` inside a string, which `queryExecute`
  had stopped doing. The script now runs whole.
- **Postgres: a script that failed inside its own `BEGIN; ...; COMMIT`**
  (`queryExecute(void, ...)`, `execRaw`) returned its connection to the
  pool mid-transaction, where it was closed and a new one opened. The
  transaction is now rolled back and the connection kept.
- **Postgres: the deprecated `queryWith`** returned the raw `error.PG`
  for a statement that failed while its rows were read (no typed error,
  no `lastError()`), and leaked what it had read so far.
- **`spider.auth.jwtVerify` leaked the strings it had copied** when a
  later copy ran out of memory (its `errdefer`s were written inside
  blocks that had already ended).
- **A key set with a key that is not RSA made the whole login fail**
  (`spider.jwks`): one EC or Ed25519 key in the provider's JWKS, as
  Keycloak realms and Auth0 tenants can publish, and `init` returned
  `error.JwksFetchFailed`. Keys of other kinds are now skipped; the
  error is kept for a set with no usable RSA key.
- **JWT verification allocated three pages from the system on every
  request** (`page_allocator`, one `mmap` each). It uses the stack now.
- **A failed key download was printed to stderr** with the whole
  response body, outside the log. It is a `warn` line with the first
  200 bytes.
- **`server.use()` dropped the 17th middleware without a word**, and a
  request ran at most 64 middlewares in all. An app that added its
  authentication after sixteen others ran without it. Both limits are
  gone: every middleware added runs.
- **A response lost its headers and cookies after the 30th**, also
  without a word. All of them are sent.
- **A WebSocket client could stop the whole server with one frame.** A
  frame with a reserved opcode made the server panic. It now closes that
  connection with code 1002 (protocol error) and keeps serving.
- **Web Push: a subscription with keys of the wrong size crashed the
  sender.** `p256dh` and `auth` come from the browser; a longer value
  made `send` panic (and write outside a buffer in a ReleaseFast build), a
  shorter one left part of the key undefined. Both are now
  `error.InvalidKeyLength`, as is a VAPID private key of the wrong size.
- **SQLite: `defer tx.rollback()` after `tx.commit()` broke the pool.**
  The rollback gave the connection back a second time: a panic, or two
  transactions on one connection. A transaction now remembers that it
  ended; a second `commit()` or `rollback()` does nothing, as in
  `spider.pg`.
- **`Ws.joinUser` never delivered.** The channel name was kept in memory
  that ended with the call, so a message sent to `user:<id>` found
  nobody. (`Sse.joinUser` had been fixed for the same thing.)
- **Clerk: the provider used memory it had freed.** `Clerk.init` freed the
  address of the key set while the token verifier kept it, so the first
  token signed with a key it had not seen yet crashed the server; and the
  callback answered with headers that no longer existed by the time they
  were sent (seen in optimized builds). `deinit` now also frees the two
  addresses `init` builds.
- **PostgreSQL: a date before 1970 could not be read as text.** A `date`,
  `timestamp` or `timestamptz` earlier than 1970-01-01 read into a
  `[]const u8` field failed with `error.TypeMismatch` (a birth date, for
  one). They now come back like the others, from year 1 on.
- **PostgreSQL: `pg.array(T, values)` never worked.** Every query that
  used it failed with `error.CannotBindStruct`. It now sends the list, as
  a plain slice parameter already did.
- **WebSocket: `Ws.send` could mix its bytes with a broadcast.** A
  handler's own `send` wrote to the socket without the lock that
  `broadcast` from other connections takes, so two frames written at the
  same moment corrupted the stream. `send` now takes the same lock.
- **SSE: an error returned by a stream's handler left no trace.** It was
  dropped silently. The server now logs it, with the request id and the
  path; a client that simply went away is still not logged.
- **A stream whose handler returned was left open.** After an SSE or
  WebSocket handler returned, the server kept the connection and waited
  on it for another HTTP request, so the client only learned that the
  stream was over when the idle timeout closed it. The connection is now
  closed as soon as the handler returns.
- **SQLite: `query(i64, ...)` answered 0 when the statement failed.** A
  statement that failed while running looked the same as one with no row.
  The error is returned now, for `spider.sqlite.query` and inside a
  transaction.
- **`spider.auth` middleware: a public path with a query string was not
  public.** `public_paths` was compared with the path and its query
  string, so `/login?next=/home` was sent back to the login page. Only the
  path counts now.
- **Google sign-in: a refused code looked like a parse error.**
  `fetchProfile` did not look at the status of Google's answers. A code
  Google refuses is `error.OAuthCodeRejected` (401), a profile it does not
  return is `error.OAuthProfileFailed` (502), and the reason goes to the
  log.
- **Google sign-in: the redirect address was not URL-encoded.** A
  `redirect_uri` with a query string of its own leaked its parameters into
  Google's URL. `client_id` and `redirect_uri` are encoded now.
- **HTTP client: `params` and `query` did not work together, and a
  param value was not encoded.** With both options the `:name`
  placeholders were left in the address; and a value with `/`, `?` or a
  space changed the address asked for. Values are URL-encoded now and the
  two options combine.
- **`spider.forceHttps` behind two proxies redirected forever.** The
  protocol header had to be exactly `https`; a chain of proxies sends a
  list (`https, http`). The first value, the client's, decides now, in
  any letter case.
- **HTTP client: a `Client` ignored the headers of each request.**
  `client.get(path, .{ .headers = ... })` sent only the headers given to
  `Client.init`. Both are sent now; a request header with the name of a
  client header replaces it for that request.
- **Markdown: an underscore inside a word started italics.**
  `max_body_bytes` came out as "max", italic "body", "bytes", and two
  names on one line lost an underscore each. `_` now opens italics only at
  the start of a word and closes them at the end of one, as in CommonMark:
  names stay as written, `_this_` is still italic, and `*` is unchanged.
- **Markdown: `zmd.parseFull` ignored custom formatters.**
  `parseFull(a, text, .{ .h1 = heading })` threw the whole value away
  unless `root` was customised too. The formatters given are used now, in
  `parseFull` and in `parse`.
- **Forms: the defaults of the struct were ignored.** With `per_page: u32
  = 20`, a form that did not send `per_page` gave 0. A field the form does
  not send now takes its default. (A checkbox is the exception: not sent
  means unchecked, so it is false whatever the default.)
- **A request body sent in chunks was not read.** With
  `Transfer-Encoding: chunked` (a client that does not know the length in
  advance: some HTTP libraries, devices, streamed uploads) the handler saw
  no body, and `bodyJson` or `parseForm` failed with `BodyEmpty`. The body
  is read now, within `max_body_bytes` (413 when it grows past it) and the
  body deadline.
- **Keycloak / JWKS: an address that does not exist sent visitors to the
  login.** Without a token, any path no route matches was redirected to
  `login_path`; after signing in, the visitor got the 404. It is a 404
  from the start now, for everyone, as with `spider.session`.
- **HTTP client: a body on GET, HEAD or DELETE crashed the process.** The
  HTTP layer asserts that those methods carry none; `spider.http_client`
  passed the body along. It is `error.BodyNotAllowed` now, before anything
  is sent.
- **WebSocket: a handler's error was answered with HTTP inside the open
  socket.** After the protocol had been switched, an error returned by
  the handler went through the normal error path: the text of an HTTP
  500 was written into the WebSocket stream and the connection stayed
  open. The error is logged now, the client gets a close frame (1011)
  and the connection closes.
- **SSE and WebSocket: `join` and `subscribe` kept the caller's buffer.**
  The channel name was stored as given, so a name built in a local buffer
  (`bufPrint(&buf, "room:{d}", .{id})`) pointed at memory that was reused,
  and the stream silently received nothing. `Sse.join`, `Sse.subscribe`
  and `Ws.join` copy the name now.
- **A request header sent on several lines kept only one of them.** Two
  `Cookie` lines lost a cookie; an `X-Forwarded-For` written by each
  proxy on a line of its own lost part of the chain; the same header in
  two letter cases was two headers. The values are joined into one list
  now, in the order received.
- **Clerk: a real publishable key did not work.** The key decodes to the
  instance's host followed by `$` (`example.accounts.dev$`); the provider
  used that text as the issuer's address as it was, so `Clerk.init`
  failed with any key from Clerk's dashboard. The host is read, over
  https, and base64 with padding is accepted. Not yet tried against a
  live Clerk instance.
- **`c.bodyJson`: some bad JSON answered 500.** A number too big for its
  field, a number written as bad text, or an array of the wrong length
  came out as errors with generic names (`Overflow`, `InvalidCharacter`,
  `LengthMismatch`) that no status was mapped to, so the client got
  "internal server error" and the log blamed the server. They are
  `error.InvalidJson` now, a 400, with the parser's name for the problem
  in `c.errorDetail()`. The errors `bodyJson` already returned by name
  (`MissingField`, `SyntaxError`, ...) are unchanged.
- **R2: `publicUrl` did not encode the key.** A file name with a space,
  an accent, `#` or `?` gave an address that pointed elsewhere or nowhere.
  The key is percent-encoded as a path now. Also: the clock is read
  through `std.Io` instead of a Linux system call, a failed `delete` is
  logged like the other operations, and the unused address `init`
  allocated and never freed is gone. The module's tests were never run by
  any build step: `zig build test-r2` runs them now.
- **Web Push: a payload too big was encrypted and sent anyway.** The
  push service then refused it. It is `error.PayloadTooLarge` before
  anything is sent, and `spider.push.max_payload_len` (3993 bytes) says
  how much fits. Also: the VAPID token is written as JSON properly (a
  quote in the configured subject broke it), and the clock is read
  through `std.Io` instead of a Linux system call.
- **xlsx: `TimeOfDay.fromFraction` crashed on a number outside the day.**
  A negative fraction, a huge one or not-a-number was converted to an
  integer the language does not define (a panic in safe builds). They
  give 00:00:00 or 23:59:59.999 now. The module's README was brought in
  line with the code (stored entries are read, limits are errors, a
  date-time gets a date-time format) and its example is in English.
- The two files the build writes for an app without its own
  (`spider_config.zig`, `template_helpers.zig`) end with a newline, so
  `zig build` documentation of an app no longer reports them as errors.

## [0.9.2] - 2026-10-09

A login that needs nothing outside the app, tests that call the app, and a
fix for `spider dev`. Existing projects are not changed by updating: the
generators only affect what they generate from now on.

### Changed

- **`spider g auth` generates a login with the app's own users.** The
  Keycloak login it used to generate is now `spider g auth
  --provider=keycloak`. A project that already has its auth feature is not
  touched.
- **`spider new` splits `src/main.zig` in two**: `main()` sets up the
  database and calls `pub fn serve(allocator, io)`, which builds the server
  and listens. The tests call `serve` too.

### Added

- **`spider g auth`**: `src/features/auth/` with a users table (migration),
  sign in, sign up, sign out and an account page. `--api` generates JSON
  routes that answer a bearer token instead of pages. It adds
  `spider.session.middleware()` to `src/main.zig`, sends a visitor without
  a session to the sign-in page, and appends tests of the whole flow to
  `src/app_test.zig`. Nothing outside the app is involved, so the tests
  run anywhere. Works with SQLite and PostgreSQL; a project without a
  database is told why it cannot have a login.
- **`spider.password`**: `hash(c, password)` and `verify(c, stored,
  password)` (argon2id with OWASP's parameters, a PHC string for one text
  column), and `decoy`, a hash to verify against when the account does not
  exist, so a missing account takes as long to refuse as a wrong password.
- **`spider.session`**: `start(c, user)` and `end(c)` give the response
  options that write and clear a signed cookie (HS256, with the user's id,
  email, name and roles); `token(c, user)` gives the token for an API;
  `middleware()` reads the cookie or an `Authorization: Bearer` header,
  fills in the request's user (what `.authenticated`, `.roles` and
  `c.userId()` check) and answers 401 on a route that is not `.public`. A
  request that matches no route still gets its 404. The secret is
  `JWT_SECRET`; without one a debug build makes one up for the run and a
  release build refuses to sign. There is no table of sessions: a session
  cannot be revoked before it expires (14 days by default).
- **`spider new` writes `src/app_test.zig`**: a first test that sends a
  request to the running app with `spider.testing.start`, on a scratch
  database in a SQLite project. A new project's `zig build test` starts
  its own server from the first day.
- `spider.testing`: `app.with(headers)` is the same app sending those
  header lines with every request, for a test that acts as a signed-in
  visitor.
- `c.hasRoute()`: false for a request no route matched, so a middleware
  that guards routes can let it through to its 404.
- `spider.auth.jwtPayload(alloc, token, secret)`: the verified payload of
  an HS256 token.
- `spider check` counts `spider.session.middleware()` as authentication.

### Fixed

- **`spider dev` lost changes after another `zig build` ran in the
  project.** Running `zig build test` in a second terminal made the
  watching build recompile everything; a file saved during that rebuild
  (a generator writing several) was compiled half-written and not again,
  so the app kept running without the change. The build of `spider dev`
  now has a cache of its own, `.zig-cache/dev`. The first `spider dev`
  after updating builds from scratch once.

### Known limits

- The generated login has no password reset, email confirmation, limit on
  sign-in attempts or two-factor.
- A PostgreSQL project gets the login but not its request tests: the test
  server of a generated PostgreSQL project starts no database.
- `spider.auth.jwtVerify` with claims other than `spider.auth.Claims`
  returns text that may point to freed memory. `spider.session` does not
  use it; prefer `jwtPayload` in new code.

## [0.9.1] - 2026-10-09

Fixes found while writing the new documentation site and its example app,
and one found in production (the HTTP client on connections the server
closed). Nothing here asks an existing app to change its code; "What an
app may notice" lists the differences in behaviour.

### What an app may notice

- Markdown output: quotes in text are written as `&quot;` / `&#39;`, and
  what used to pass through unescaped (see Security) no longer does.
- `sqlite.queryExecute` and the PostgreSQL script calls no longer split a
  script on every `;`.
- An app that calls `listen()` WITHOUT a port takes `PORT` from the
  environment or `.env` when it is set. An app that passes `.port` is not
  affected.
- A persistent HTTP `Client` closes connections idle for more than 30 s.
- Only for projects created from now on: migrations applied at startup,
  `listen(.{})`, the new Dockerfile, no compose file without `--pg`.

### Security

- **Markdown (`spider.zmd`) wrote what the author typed unescaped** in four
  places: a link's address and text, an image's address and title, the
  language of a code block, and the body of a `{% raw %}` block. A document
  could inject markup (`[x](https://a" onmouseover="...)`) or a script. All
  are escaped now, quotes included, and a link or image whose address has a
  scheme other than `http`, `https` or `mailto` (`javascript:`, `data:`)
  keeps only its text. An app that renders Markdown from its users should
  update.

### Added

- `spider.testing.start(run)`: an app's tests send real requests to its
  server. `run` is what `main()` does to serve; it runs on a thread, once
  per test binary, and its `listen()` takes a free port on 127.0.0.1. The
  `App` has `get`, `postForm`, `postJson`, `request`; a `Response` has
  `status`, `header`, `cookie`, `body` and `expectStatus`, `expectContains`,
  `expectNotContains`, `expectHeader`, `expectRedirect`.
- `c.redirectWith(url, opts)`: a redirect with headers or cookies, 303 by
  default (`c.redirect` takes none and answers 302):
  `c.redirectWith("/posts", try c.withCookie("author", name, .{ .encode = true }))`.
- `CookieOptions.encode` percent-encodes a cookie's value, so text a person
  typed (an accent, a `;`) is valid; `c.cookieDecoded(name)` reads it back.
- `PORT` (the environment or `.env`) sets the port of an app that does not
  pass one to `listen()`. Order: `spider dev --port`, `listen(.{ .port })`,
  `PORT`, `spider.config.zig`. New projects call `listen(.{})`.
- Markdown: a line starting with `> ` is a blockquote.
- `zig build test-sqlite` compiles and runs again.

### Fixed

- **Router**: two routes that name the param at the same position
  differently (`GET /posts/:author`, `POST /posts/:id`) each get their own
  name. The second used to answer 400, "missing path param". `spider
  routes` lists each route as it was declared.
- **SQLite**: `queryExecute` (and `exec`) ran a script by splitting it on
  every `;`, which cut a `CREATE TRIGGER` and any `;` inside a string. The
  generated `src/core/db/migrations.zig` could not apply the migration
  `spider g feature` writes. The script now runs as one piece.
- **PostgreSQL**: `queryExecute`, `execRaw` and the `Database` bridge split
  a script on every `;`, and the transaction guard did the same, so a
  plpgsql function body (`$$ BEGIN ...; END; $$`) failed with
  `UseBeginForTransactions`. Statements now end only outside strings,
  quoted names, dollar-quoted bodies and comments.
- **Generated apps apply pending migrations when they start**
  (`core.db.migrations.migrate()` in `main.zig`): a container or a fresh
  clone has its tables on the first request. `spider migrate` still works
  and shares the same bookkeeping table.
- **HTTP client: a persistent `Client` failed on connections the server
  had closed.** Servers close idle keep-alive connections without a word
  (Cloudflare R2 within minutes); the next request went out on the dead
  socket and failed at once with `error.HttpConnectionClosing`, once per
  dead connection in the pool. It showed as R2 reads failing after
  a quiet period, and in bursts when a page asked for several objects.
  Now: a GET, HEAD, PUT, DELETE, OPTIONS or TRACE that fails on a pooled
  connection before any response arrives is sent again on a new connection
  (the other idle connections to that host are closed first); a connection
  idle for more than 30 s is not reused (`Client.init(.{ .idle_timeout_ms
  })`, 0 for no limit); `.keep_alive = false` opens a connection per
  request. A POST or PATCH is not repeated: the server may have received
  it. `spider.r2` only uses the repeatable methods.
- **Generated Dockerfile**: it used an image with a Zig older than 0.17.0
  and did not build. It now downloads the official Zig release, checks its
  checksum, and installs the `spider` command for the assets the build
  downloads. New: a `.dockerignore` (`.env`, databases, local builds).
- **A fresh clone of a generated project**: `zig build test` builds the
  template index first (it is no longer kept in git); `spider migrate`
  reads `.env.example` when there is no `.env`; `.gitignore` lists
  `db.sqlite`.
- `spider new`: `docker-compose.yml` only for `--pg` projects, on a port
  picked from the app's name (it was 5452 in every project);
  `.env.example` only has the settings of the project's database.
- `spider new` and `spider update` save a released tag of Spider, not the
  tip of `main`.
- `spider self-update` falls back to the install script in the repository
  when spiderme.org does not answer.
- `spider g feature` adds its line next to the others in
  `src/features/mod.zig` (it went after the tests).

## [0.9.0] - 2026-10-08

### Breaking changes

- **Templates are read from disk in a Debug build** and embedded only in a
  release build (`-Doptimize=ReleaseSafe`/`Fast`/`Small`). Until now an app
  that declared `spider_templates` embedded them in every build. A Debug
  binary now needs its template directory (`views_dir`) beside it; it says
  so when it starts. Deploys that build in a release mode (the generated
  Dockerfile does) are unchanged. To embed in every build as before, pass
  `.templates = .embedded` to the spider dependency in `build.zig`
  (`.disk` forces the other way). The rule follows the `optimize` the app
  passes to the dependency: an app that does not pass it gets Debug, hence
  disk, even in its own release build — pass `.optimize = optimize`.

### Removed

- `spider.livereload` (`src/modules/livereload.zig`): the old live reload,
  which was never wired in. `spider dev` replaces it.

### Added

- `spider dev`: builds the app, runs it, and replaces it after every build
  that succeeds. It runs `zig build dev --watch` (incremental compilation on
  x86_64 Linux: an edit is back on the page in well under a second in a
  generated app) and starts a copy of the new binary each time. While a
  build runs or after it fails, the app that is up keeps serving and the
  compiler's errors go to the terminal. Ctrl+C stops the build and the app.
  One `spider dev` per project. Not on Windows yet. `--port N` makes the
  app listen on N instead of the port in its code. In an app without the
  `dev` build step it says which lines to add to `build.zig`.
- Under `spider dev` the browser reloads by itself after each build. The
  app (Debug builds only, when `spider dev` started it) adds a small script
  to its HTML pages and serves it and a WebSocket at `/_spider/dev.js` and
  `/_spider/dev`, before routing and before any middleware, so an app's
  auth does not get in the way. The script reloads the page when the
  process it was connected to has been replaced by a new one; a failed
  build reloads nothing. Everything is same-origin, so it works under a
  `script-src 'self'` / `connect-src 'self'` Content-Security-Policy.
  `Config.dev_reload` forces it on or off. Nothing of it is in a release
  build. Pages compressed by `spider.gzip` get the script too.
- `devStep()` in Spider's `build.zig` and the `spider-dev-notify` build
  tool: the `dev` build step `spider dev` relies on. New apps have it; in an
  existing app add to `build.zig`:

  ```zig
  const spider_build = @import("spider");
  const dev = spider_build.devStep(b, spider_dep.artifact("spider-dev-notify"), exe, .{
      .assets = &.{"public/css/app.css"},
  });
  dev.step.dependOn(&css.step); // the Tailwind step, if the app has one
  ```

  `assets` are the files the page loads besides the binary, and
  `.templates = "src"` names the template directory. When a build changes
  only those (an edit to `src/styles.css` or to a template, which a Debug
  build reads from disk), `spider dev` keeps the app running and reloads
  the browser: about a second in an app of 378 templates, where a restart
  took four. A new, removed or renamed template restarts the app.
- `watchSources()` in Spider's `build.zig`: declares the files a build step
  reads, so `zig build --watch` reruns it when they change and skips it
  when they don't. Generated apps use it for Tailwind.

## [0.8.0] - 2026-10-08

### Breaking changes

- Spider needs the **Zig 0.17.0 release** (`minimum_zig_version` is
  `0.17.0`, for Spider and generated apps). The development build
  `0.17.0-dev.956` no longer builds it. In an app: install Zig 0.17.0, set
  `minimum_zig_version = "0.17.0"`, and rename what the standard library
  renamed (`builtin.mode == .Debug` is `.debug`; `uri.getHost(&buf)` is
  `std.Io.net.HostName.fromUri(uri, &buf)`).
- From this release Spider follows official Zig releases only. It stays on
  0.17.0 until 0.18.0 is released and no longer tracks Zig's development
  branch (README, "Zig Version Policy").
- zio (the `-Dio_backend=zio` runtime) moves from 0.13.0 to its `main`
  branch at 3bbd74d (0.19.0), the first line of zio that supports Zig
  0.17.0. No zio release tag has it yet, so the dependency is pinned to
  that commit.

### Added

- `c.download(bytes, .{ .filename, .content_type })`: answers with a file.
  It sets `Content-Disposition: attachment` (or `.disposition = .@"inline"`),
  the content type and `X-Content-Type-Options: nosniff`. The file name may
  come from user data: paths, control characters, line breaks and quotes
  are removed, it is cut to 120 bytes, and accents and emoji are sent as
  `filename*=UTF-8''…` beside an ASCII name. `spider.content_types` has
  `xlsx`, `csv`, `pdf` and `binary`. An addition only: nothing existing
  changes.
- `spider.xlsx` also **reads** `.xlsx` files: `xlsx.Reader.open(gpa, bytes,
  limits)` lists the sheets and `rows(sheet, .{})` iterates typed rows
  (text, number, boolean, date, time, error; the number format code with
  each cell; formula text on request, never evaluated) straight from the
  compressed part, in bounded memory. Every read is held to limits set per
  call (file size, zip entries, part and total size, compression ratio,
  shared strings memory, rows, columns, cell text, XML depth and sizes),
  with safe defaults and a `large` profile; encrypted files, .xls, .xlsb
  and zip64 are refused with a clear error, and a `<!DOCTYPE` is never
  accepted. It brings its own zip reader over bytes in memory (CRC-32 and
  sizes verified) and its own streaming XML reader.
- `spider.xlsx`: writing Excel `.xlsx` files, in pure Zig (`std` only), as
  an opt-in module (`.xlsx = true` on the dependency, `-Dxlsx=true` here; the
  default build does not compile it). Several sheets; text, numbers,
  booleans, dates and formulas; column widths and row heights; fonts (name,
  size, colour, bold, italic, underline), background colour, borders,
  alignment, wrapped text, shrink-to-fit and number formats; merged cells;
  links to sites and e-mail addresses; hidden rows and columns; frozen
  panes, zoom and a filter per sheet; for printing: paper, orientation,
  margins, scale or fit-to-page, print area, page breaks, repeated header
  rows, header and footer; sheet and workbook protection (a guard against
  accidental edits, not security). The file is
  built in memory and returned as bytes or written to any `std.Io.Writer`.
  User text is always written as text, so it can never become a formula.
  Entries are stored uncompressed for now; no streamed writing yet. See
  `modules/xlsx/README.md`.
- `spider.mail`: sending mail through a provider's HTTP API. A `Mail`
  (`from`, `to`, `cc`, `bcc`, `reply_to`, `subject`, `html`, `text`) goes to a
  `Mailer`, whose backend is Brevo, Resend, Postmark, `log` (development:
  writes the message to the log), `memory` (tests: an `Outbox` to inspect) or
  the app's own `Transport`. `Mailer.fromEnv()` picks it from `MAIL_TRANSPORT`,
  so handlers never name a provider. `send(c, mail)` in a handler,
  `sendWith(arena, io, mail)` in jobs. Messages are validated before they
  leave (sender, recipients, body, address shape, no CR/LF in headers), and
  provider answers map to `MailUnauthorized`, `MailRejected` and
  `MailDeliveryFailed`. Not a mail server; no SMTP and no attachments yet.
- `c.queryDecoded(name)`: the query string value decoded once, with the same
  rules as form fields (`+` → space, `%2B` → "+", `%C3%AB` → "ë"; an invalid
  escape is kept as typed). `c.query(name)` is unchanged and still returns the
  raw value, as documented, so apps that decode it themselves are not
  decoded twice. Use `queryDecoded` for text a user typed: with `query`, a
  search for "Zoë Smith" arrived as "Zo%C3%AB+Smith" (and the
  "20" of "%20" matches any search for digits).

### Fixed

- Generated apps under `zig build --watch`: Tailwind never ran again after
  the first build, so a class first used in a template had no CSS, and an
  edit to `src/styles.css` did nothing. The Tailwind step now declares its
  sources (`watchSources`). It also no longer runs before the compiler but
  alongside it. In an existing app: add
  `spider_build.watchSources(b, css, "src", &.{ ".css", ".html", ".js" });`
  and replace `exe.step.dependOn(&css.step)` with
  `b.getInstallStep().dependOn(&css.step)`.
- A generated app with SQLite did not link in a release build
  (`zig build -Doptimize=ReleaseSmall`, which is what its Dockerfile runs):
  undefined `__ubsan_handle_*` symbols. The app's `build.zig` did not pass
  its optimize mode to Spider, so the bundled SQLite stayed in Debug. New
  apps pass `.optimize = optimize`; in an existing app, add that line to
  `b.dependency("spider", .{ ... })`.
- HTTP client (`spider.http_client`):
  - Every request crashed (segmentation fault) in an app built with
    incremental compilation, which is how `spider dev` builds: the client
    looked for proxy settings by walking libc's `environ` variable, which
    reads as a null pointer in such a build (Zig 0.17.0). It now calls
    `getenv()`.
  - A persistent `Client` opened a new connection for every request whose
    response was compressed and chunked (most APIs): the end of the body
    was left unread, so the connection could not be reused. It is now read
    to the end and the connection goes back to the pool.
  - https through an HTTP proxy that asks for a password failed: the
    CONNECT request went out without the credentials.
  - When an HTTP proxy refused the tunnel, an https request was sent to the
    proxy unencrypted (`GET https://…`). It now fails with
    `error.ConnectionRefused`.
  - A persistent `Client` with a proxy leaked the proxy settings on
    `deinit()`.
  - `head()` on a response that names a compressed body crashed in release
    builds.
- A request with a body larger than the connection's read buffer (e.g. an
  access device posting an event with a photo) lost its path, headers and
  request id: they pointed into that buffer, which reading the body reused.
  The route stopped matching (no `.public`, so auth middlewares redirected
  to the login) and `c.header()` read body bytes. The head is now copied
  into the request arena before the body is read.

### Changed

- zio is a lazy dependency again: it is only downloaded when something
  builds with `-Dio_backend=zio`. On a clean machine one `zig build` still
  does everything (Zig 0.17.0 fetches it and configures again by itself).
- Spider's `build.zig.zon` no longer lists an old Spider (0.6.8) as a
  dependency of itself. Nothing used it, every app downloaded it, and it
  made `zig build --fork=<local spider>` fail in apps.
- The HTTP client (`spider.http_client`) builds with an unmodified Zig.
  Its proxy support (https through an HTTP proxy, SOCKS5) used to need a
  Zig whose `lib/std/http/Client.zig` had been patched by hand; that file
  now lives in the module, fixed (`modules/pacman/src/std_http/`), and
  goes away when the standard library has the fix. Behaviour is unchanged.
- The HTTP client (pacman, `spider.http_client`) now lives in the monorepo
  (`modules/pacman`) instead of being fetched from its own repository: one
  dependency less to download on the first build. Its sources are the
  standalone repository's at 1c68d77, which adds a fix for an arena leaked
  when a request failed. `zig build test-pacman` runs its tests (they need
  network access).
- Embedded templates are one map built at compile time
  (`src/render/embedded.zig`). `c.view()` / `c.viewFragment()` no longer
  walk every template inside the generic view function or copy every
  template into the request arena: lookup, components and `-- doc` pages
  are handled by non-generic code, and only rendering depends on `data`.
  In an app with 297 templates the Debug binary went from 632 MB to 355 MB, and
  an edited `.html` rebuilds in ~1 s under `zig build --watch -fincremental`
  (was 10–12 s). Rendered pages are unchanged.
- `Template.base_components`: a read-only component map looked up after
  `components` (inline components still win).
- A template name longer than 256 bytes is `error.TemplateNotFound` instead
  of overflowing a buffer.

## [0.7.0] - 2026-09-27

### Breaking changes

- Cross-site request check on by default (`Config.origin_check`): a browser's
  cross-site POST/PUT/PATCH/DELETE or WebSocket upgrade gets 403 before
  routing. Non-browser clients (webhooks, servers) are unaffected; use
  `trusted_origins` / `exempt_paths` for legitimate cross-site posts.
- Request bodies over `Config.max_body_bytes` (10 MiB) get 413.
- `Config.static_dir` is now honored: `null` turns static files off.
- Template interpolation `{ … }` is HTML-escaped by default.
- Removed: `spider.metrics` (never updated by the server), `spider.dashboard`
  (did not compile when used), the `spider_build` module (`setup()` could not
  be imported and ignored `spider.config.zig`).
- Live reload is disabled (`/_spider/reload` is no longer registered; the
  module stays for a future `spider dev`). `Config.env` is not read today.
- `minimum_zig_version` is `0.17.0-dev.956+2dca73595` (Spider and generated apps).

### Added

- App structure: features with `routes.build()`, `server.mountFeatures()`,
  jobs (`spider.every`) and `boot` hooks; `spider.Group` defaults/use/sseWith.
- Route config (third argument, checked at compile time): `.roles`,
  `.org_roles`, `.public`, `.authenticated`, `.policy`, `.quiet_log`,
  `.allow_http`.
- Authorization: `spider.policy`, `spider.resourcePolicy` (+ `spider.Loaded`,
  `c.loaded`), `spider.policySet` (`route`, `can`, `find`).
- Identity from any source: `c.setUser`, `c.userId`, `c.addRole`,
  `c.setRoles`, `c.roles`, `c.addOrgRole`; JWKS/Keycloak/Clerk `roles_claim`,
  `org_claims`, `map_claims`; Clerk active-organization roles.
- Route access tooling: `spider routes [--json|--check|--lock|--diff]`,
  `spider.testing.expectRoutes`, `require_route_access`.
- `spider check` (conventions with file:line and fix; `bool-attr`,
  `route-access`, `kit-class`, …) and `spider.testing.expectConventions`.
- CLI: `spider new` writes `.env`, AGENTS.md; `--ui=daisyui|tailwind`,
  `--pwa`; `spider ui`, `spider icons`, `spider add|remove pwa`,
  `spider g auth` for the features layout; generated `build.zig` picks the
  I/O backend with one line.
- `c.clientIp()` with `Config.trusted_proxies`; `Config.workers` honored.
- Cookies: `c.deleteCookie`, `CookieOptions.domain`, injection-safe values.
- htmx: `c.htmx(.{ … })`, `c.hxEvent`, `spider.varyHtmx`;
  `spider.errorHandler`, `spider.forceHttps`, `KeycloakConfig.fromEnv`.
- Templates: `{ disabled if (cond) }` / `{ "cls" if (cond) }`.
- SSE: `Hub.emitHtmlTo`, `Sse.sendHtml`; multi-line data framed per line.
- Static files: ETag, 304, `immutable` for `?v=` URLs.
- `error.BadRequest` → 400; typed Postgres errors mapped to 409/400/422/503.

### Fixed

- Tokens that fail verification (`jwtVerify`, JWKS) are 401, not 500.
- JWKS rejects tokens issued to other clients of the realm.
- The server keeps accepting after accept errors; connection deadlines.
- SSE hub writes on the server's Io, bounded; a failed client is dropped.
- Live reload script follows the page's scheme (wss on https).
- Form url-decoding, Group handlers known only at runtime, test discovery.

### Docs

- README rewritten and every example compiled against the current code;
  `llms.txt` (API reference) and AGENTS.md for coding agents; exact Zig build
  and how to verify it.

## [0.6.6] - 2026-06-08

### Fixed

- Migration runner no longer splits SQL by `;` — now sends entire SQL block via SimpleQuery,
  fixing `CREATE FUNCTION` with `$$` dollar-quoting that previously broke on multi-line function bodies
- Migration templates now idempotent: `DROP TRIGGER IF EXISTS` before `CREATE TRIGGER` in PostgreSQL,
  `CREATE TRIGGER IF NOT EXISTS` in SQLite

### Added

- Global asset cache for `spider install` — assets downloaded to `~/.cache/spider/`
  (or `~/Library/Caches/spider/` on macOS, `%LOCALAPPDATA%\spider\cache\` on Windows)
  and reused across projects without re-downloading
- Hardcoded asset versions for reproducible installs (Tailwind 4.3.0, DaisyUI 5.5.23,
  Alpine 3.14.8, HTMX 2.0.4, Tabler 3.31.0) — replaces `@latest` URLs
- Alternative PostgreSQL port (5452) in templates to avoid conflicts with local installations
- `.env.example.pg.template` without `SQLITE_PATH` for `--pg` projects

### Changed

- Default PostgreSQL port in `docker-compose.yml.template` and `.env.example.template`:
  `5432` → `5452`
- `spider generate feature` uses correct `.env.example` template based on `--pg` flag

### Removed

- `src/main.zig` — dead code (unused TechEmpower benchmark)

## [Unreleased] — Modular Architecture

### Breaking Changes

- `spider migrate` CLI command removed → use `spider migrate` (new implementation) or `./myapp migrate`
- MySQL and SQLite skeleton drivers removed (will return as proper modules)
- `DriverType` enum removed from `Database` interface

### New Features

#### Modular Modules

- `spider-pg` — PostgreSQL support, opt-in with `-Dpg=true`
- `spider-sqlite` — SQLite support, opt-in with `-Dsqlite=true`, zero config, **default for new projects**
- `spider-r2` — Cloudflare R2 storage, opt-in with `-Dr2=true`

#### CLI

- `spider new myapp` — SQLite by default, server runs immediately without configuration
- `spider new myapp --pg` — PostgreSQL project
- `spider new myapp --api` — no database, no frontend assets
- `spider new myapp --no-db` — no database, with frontend assets
- `spider install` — download frontend assets on demand (spider new is now instant)
- `spider generate feature` — auto-detects database (pg or sqlite) and generates correct SQL syntax
- `spider migrate` — new implementation, supports both SQLite and PostgreSQL

#### Framework

- `sseInterval(ms, callback)` — timer-based SSE broadcasts, Spider manages the thread
- `./myapp migrate` — app binary subcommand for running migrations

### Bug Fixes

- Fixed `intervalLoop` use-after-free (critical) — detached threads accessing freed hub memory
- Fixed `Hub.deinit()` not closing active WebSocket/SSE connections on shutdown
- Fixed `Io.Threaded` handle leak in `app()` and `appWithConfig()`
- Fixed `buildIndex()` error path leaking allocated strings
- Fixed `dupeSentinel` usage for null-terminated strings (Zig 0.17)
- Fixed migration SQL compatibility: SQLite uses `TEXT`/`datetime('now')`/`?1`, PostgreSQL uses `TIMESTAMPTZ`/`NOW()`/`$1`
- Fixed `.env` template: `PG_DATABASE` → `PG_DB`

### Internal

- Memory audit: all confirmed leaks resolved
- `spider-pg`, `spider-sqlite`, `spider-r2` use monorepo structure under `modules/`
- Lazy dependencies via `build.zig.zon` — modules not compiled unless requested
- Test coverage: 13 pg tests, 8 sqlite tests

## [Unreleased]

### Added
- Live reload — WebSocket auto-inject in dev mode
- Runtime mode fully working — includes, layout, HTMX identical to embed mode
- Auto-detect markdown via `--doc` signature in `c.view()`
- Template AST parser rewrite with component support (PascalCase lookup)
- Named slots (`slot_header`, `slot_sidebar`, etc.) and context clone
- Interpolate slot content from parent context
- Struct object support in for loops with dot notation
- Support newlines in component props, `evalBool` for strings
- `array()` helper function for PostgreSQL `ANY()` optimization
- `else if` support in conditionals
- Comparison operators (`==`, `!=`, `<`, `<=`, `>`, `>=`) in templates
- Coalescing operator (`??`) in templates
- Support string slice iteration and dot notation in `evalBool`
- `c.render()` method to render template string directly

### Fixed
- WebSocket RFC 6455 compliance — `std.Io`, endianness, ping/pong, close handshake, hub broadcast
- Skip script tags in templates, support quoted strings in conditionals, handle nested structs
- Support int/float types, literal props, nested components, and parsed slot
- Parse if/for blocks in `parseTextNodes` and support dot notation in `evalBool`
- Prevent `extends` from leaking into rendered output
- `generate_templates` use parent dir inside views/ for field name prefix
- Silence `ReadFailed` logs, use `std.log` for middleware
- Remove `extends` handling from `view()` — engine handles it internally

### Changed
- **BREAKING**: PostgreSQL driver rewritten — pure Zig wire protocol (no libpq dependency)
- Reorganize PostgreSQL driver structure
- Remove legacy Spider files — `pipeline.zig`, `server.zig`, `web.zig`, stubs

### Removed
- `libpq` dependency (PostgreSQL driver is now pure Zig)
- Legacy `src/web.zig`, `src/core/pipeline.zig`

## [0.1.0] - 2026-04-24

### Added
- HTTP server with graceful shutdown (SIGINT/SIGTERM)
- Trie-based router with dynamic params (`/users/:id`), wildcards
- Template engine with blocks, variables, loops, conditionals, includes
- HTMX-aware rendering (partial content for HX-Request)
- WebSocket support + hub broadcasting
- PostgreSQL client with struct mapping, connection pooling, retry logic
- Authentication system (JWT, cookies, Google OAuth)
- HTTP client for external HTTPS API requests
- FormData parsing (arrays, dot notation, URL decoding)
- Structured JSON logging
- Metrics collection with built-in dashboard
- Connection & buffer pooling
- Middleware system (chain functions via `server.use(fn)`)
- Static file serving
- Environment configuration (.env file support)
- Group routes (`.groupGet` / `.group` for route prefixes)
- Docker support with official Zig image
- Zig 0.16+ compatibility
