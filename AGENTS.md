# AGENTS.md — working on the Spider framework

Spider is a web framework for **Zig 0.17.1** (official releases only, no dev builds; std.Io era): router, middleware,
templates, SSE/WebSocket, auth providers (Keycloak/JWKS, Google, Clerk), Postgres
and SQLite drivers, a `spider` CLI that scaffolds apps. This file is for coding
agents. API reference: `llms.txt`. Human docs: `README.md`.

**The human docs are partly stale.** Many README examples no longer compile
(two-argument routes — the route config `.{}` is required; `c.param()` — it's
`c.params.get()` or `spider.Path`; `pg.init(io, …)` — it's
`init(allocator, io, …)`; a `mysql` driver that doesn't exist). `CONTRIBUTING.md` and
`docs/POSTGRES.md` (libpq era) describe an older tree. When they
disagree with `src/spider.zig` / `llms.txt`, the code wins.

## Which version to work on

All work goes into **0.14, on the `develop` branch**. 0.12 (`main`, tag
v0.12.1) is outdated, decided by the maintainer on 2026-12-05: no fixes,
no backports, no parallel work, and no measuring or bisecting against
v0.12.1. A bug report that compares with 0.12 is worked on in develop
alone. Only the maintainer reopens 0.12, for an extreme case.
The `.version` in `build.zig.zon` read `0.12.1` for a while after the tag:
a develop commit with that version belongs to the 0.14 line, not to the
0.12.1 release (`git describe --tags <commit>` tells them apart).

## Commands

All from the repo root.

| What | Command | Needs |
|---|---|---|
| Build lib + CLI | `zig build` | — (CLI lands in `zig-out/bin/spider`) |
| Unit tests | `zig build test` | — |
| End-to-end (real sockets) | `zig build test-e2e` | free ephemeral ports (zio, the default backend) |
| Same, threaded backend | `zig build test-e2e -Dio_backend=threaded` | — |
| Same, Dragonfly with a worker per thread | `zig build test-e2e -Dserver=dragonfly -Dzio_scheduling=pinned` | zio only |
| zio integration test | `zig build test-zio-backend` | the step does not exist with `-Dio_backend=threaded` |
| Postgres wrapper tests | `PG_HOST=127.0.0.1 PG_PORT=5435 PG_USER=postgres PG_PASSWORD=postgres PG_DB=postgres zig build test-pg` | a **disposable** Postgres (see below) |
| SQL Server module tests | `MSSQL_HOST=127.0.0.1 MSSQL_PORT=1435 MSSQL_PASSWORD='Spider_Test_1' MSSQL_TRUST_SERVER_CERTIFICATE=true zig build test-mssql` | a **disposable** SQL Server: `docker compose -f docker-compose.mssql.yml up -d` (takes ~15 s to accept logins) |
| HTTP client tests | `zig build test-pacman` | network access (most tests call httpbingo.org) |
| Same, scripted local servers | `zig build test-pacman-local` (also with `-Dio_backend=zio`) | — |
| SQLite tests | `zig build test-sqlite` | — (the tests get an env stub as their `spider` module) |
| R2 module tests | `zig build test-r2` | — (signing, addresses, config; no network) |
| xlsx module tests | `zig build test-xlsx` | — (`cd modules/xlsx && zig build test-libreoffice` needs LibreOffice) |
| QR code module tests | `zig build test-qrcode` | — |
| Dragonfly (the HTTP server package) tests | `zig build test-dragonfly` | — (also proves its import rules: `modules/dragonfly/docs/architecture.md`) |
| Server benchmark | `bench/server/bench.sh` (see `bench/server/README.md`) | `oha` and `node` on `PATH` |
| Template engine benchmark | `zig build bench-render -Doptimize=ReleaseFast` | — (the interpreter; Elroy is checked by `elroy_parity_test.zig`) |
| Pages of a generated app at 9 widths, 320 px to 4K | `node scripts/layout_widths.mjs <url>...` (`SHOTS=<dir>`: screenshots) | the app running; Chromium, Node 22+ |
| Format | `zig fmt <the files you touched>` | CI fails on an unformatted file (`zig fmt --check`) |

Disposable Postgres for `test-pg`: `docker compose -f docker-compose.test.yml up -d`
(postgres/postgres on 5435, tmpfs). Without the `PG_*` vars the tests target
localhost:5432 as spider/spider — don't point them at a database you care about.
First build fetches dependencies (zio) over the network. zio is pinned to its
v0.20.1 release (`?ref=v0.20.1#<commit>` in build.zig.zon).

Before calling a change done: `zig build test`, and for anything under
`src/core/`, `src/ws/`, `src/routing/` or `src/providers/` also `test-e2e` on
**both** io backends (the default is `zio`; `-Dio_backend=threaded` for the
other).

## Rules

- **These rules are mandatory, for every agent and every change.** Read this
  file, `llms.txt` and `docs/guides/clean-code.md` before writing code and
  follow them; use what Spider already has before adding something new. A
  change is done when its tests (the table above) pass. A rule that seems
  wrong for the case is asked about, never skipped.
- **Everything in this repository is 100% English**, whatever language the
  conversation is in: source, comments, log lines, error messages, test
  names, identifiers, sample data (people, files, addresses, cell texts),
  documentation (README, CHANGELOG, llms.txt, this file), commit messages,
  and everything the CLI generates (code, pages, messages). Spider is used worldwide. The same holds for the projects
  built with it here: the docs site (`../spiderme-site`) and its example
  app (`../spiderme-site/examples/posts`), and the demos in `demos/`. If a request seems to ask for another language
  in the repository, ask before writing it.
- **Only Spider in this repository.** Code, comments, tests, test data,
  docs, RFCs, demos and commit messages describe Spider on its own terms:
  no other frameworks, libraries or tools as comparisons or examples ("like
  X does"), no applications or companies that use Spider, no benchmarks
  against other projects, no ids from outside issue trackers. What Spider
  itself integrates or ships (Keycloak, htmx, Postgres, SQLite, zio, ...),
  standards (semver, HTTP, MIME) and Zig are fine, and so are credits the
  maintainer asked for. Anything else only when the maintainer asks for it
  explicitly, in that conversation. Before every commit, read the diff and
  the message for it.
- No `Co-authored-by` trailers, and no mention of tools, in commits.
- **Every `pub` name says which side it is on**, right above it: `///` when
  an app uses it (it goes to the API reference: say what it does, what it
  returns, when it fails; a fenced ```zig example on the main entry
  points), or `// internal: why` when it is public only for Spider's own
  files. Every file starts with a `//!` header; a file with nothing for
  apps starts it with `//! Internal:` and needs no per-name notes. Fields
  starting with `_` are internal. `zig build test` fails on a name or a
  file that says neither (`src/doc_check.zig`; the CLI and the tests are
  not checked). Every sentence of a `///` is something the code does:
  check signatures and error names, and take examples from the tests.
- **Live data is pushed, never polled.** What the CLI generates, the demos
  and the docs show data that changes while a page is open over SSE, never
  with `hx-trigger="every ..."`, a `setInterval` that fetches or a reload on
  a timer; `spider check` warns about it in apps (`polling`).
- **Code is clean, and apps are guided to be.** `docs/guides/clean-code.md`
  says how a Spider app is written. The same holds for new code here: one
  subject per file, what matters first and then what it calls, functions that
  fit on a screen, names that say what and comments that say why, nothing
  unused, one copy of a rule. What the CLI generates is being brought
  to the guide: a generator you touch moves towards it, never away. A change
  of convention changes, together, the guide, `llms.txt` ("How an app is
  written") and `src/cli/templates/AGENTS.md.template`.
- Fix with a test that fails first. Unit tests live next to the code; tests that
  need a listening server go in `e2e_test.zig` / `e2e/*.zig`.
- A new test file is **not discovered** unless imported from the `test {}` block
  at the bottom of `src/spider.zig` (Zig only runs tests of the root file and
  whole-file imports). If you forget, `zig build test` fails naming the file
  (`spider.testing.expectAllTestsDiscovered` + the `spider-test-manifest`
  build step; apps get the same via `testManifest()` in `build.zig`).
- `test`, `test-e2e` and `test-sqlite` use Zig's default runner, which fails any
  test that logs at `.err` ("N errors were logged"). Code that errors on purpose
  in tests logs at `.warn` under `builtin.is_test` (see `src/render/renderer.zig`).
  `test-pg` uses `test_runner.zig`, which doesn't have that check.
- Don't bind port 3000 in tests; use `reserveEphemeralPort()` (`e2e_test.zig`).

## Zig 0.17 gotchas seen in this repo

- `std.Io` everywhere: files, sockets, sleep, mutexes take an `io`.
  `std.Io.Mutex`/`RwLock` (need `io`); `std.Thread.Mutex` doesn't exist —
  `std.atomic.Mutex` (`tryLock`/`unlock`) for tiny critical sections.
- `ArrayList` is unmanaged: `.empty`, pass the allocator to every call.
- `**` (array repeat) is rejected: use `@splat`, e.g. `const a: [n]u8 = @splat('x');`.
- `@typeInfo(T).@"struct".field_names` / `.field_types` (not `.fields`).
- Writers need `flush()`; `std.Io.Reader`: `fill`, `peekGreedy`, `toss`, `readSliceShort`.
- `builtin.mode` is `std.lang.Optimize`: `.debug`/`.safe`/`.fast`/`.small` (not `.Debug`, `.ReleaseSafe`, …).
- `std.Uri.getHost`/`getHostAlloc` are gone: `std.Io.net.HostName.fromUri(uri, &buf)`.
- In a binary built with `-fincremental` (what `spider dev` runs), a C library
  *variable* reads as null: `std.c.environ` crashed every HTTP client
  request. Call C functions (`getenv`) instead; they work.
- A wait for a while (`std.Io.sleep`, a timeout) uses the `.awake` clock,
  never `.real`: on Windows, zio arms a wall-clock timer for `.real` that
  fails (`SetWaitableTimer failed: INVALID_PARAMETER`, one line per wait).
  `.real` is for reading the date and time.
- A signed int with a width/fill spec prints a sign (`{d:0>2}` of 5 is `+5`); cast to unsigned first.

## Layout

```
src/spider.zig        public API (everything apps import) + test discovery block
src/core/
  app.zig             Server(T): routes, middleware, mount (features, modules, groups)
                      (+ check, migrate), listen(),
                      accept loop, handleConnection (request lifecycle),
                      writeRoutes (SPIDER_ROUTES / `spider routes`)
  handler.zig         handler wrapping shared by Server and Group (extractors)
  context.zig         Ctx (per-request API), Response, statusForError()
  download.zig        Content-Disposition for c.download (file-name rules)
  extractors.zig      spider.Path(T, name) / spider.Form(T) handler params
  watchdog.zig        connection deadlines (idle/header/body/stream write)
  listen_port.zig     the port and host listen() takes (test, dev, PORT, config)
  module.zig          modules (RFC 0001): spider.module manifests, the
                      compile-time rules (manifest, signatures, requires,
                      start order), spider.Check and the checks run before
                      listen(); modules_test.zig drives them on a Server
  migration.zig       spider.Migration, keys, the up part of a file, checksums; std only
                      (the pg tests build it alone)
  arena_recycler.zig  arenas of closed connections, reused by new ones
                      (with Config.request_memory_retain)
  admission.zig       whether answer() takes a request on: max_in_flight and
                      memory pressure (memory_pressure.zig, the cgroup's
                      usage over its limit) → 503 or no keep-alive
src/version.zig       spider.version (= build.zig.zon, checked by version_check_tool.zig)
src/routing/          router (trie + static map; RouteMeta), Group (defaults, use),
                      route_config.zig (the route config keys, checked at comptime)
src/i18n/             translations (spider.i18n): i18n.zig (catalogs, compile-time
                      checks of c.t), plural.zig (CLDR rules), negotiate.zig
                      (?lang= / cookie / Accept-Language), source.zig (reads the
                      JSON files for src/generate_translations.zig, the tool
                      behind addTranslations; i18n_generator_test.zig runs it)
src/render/           template engine: parser → AST → renderer; escaping, RawHtml
  elroy/              the template compiler: codegen.zig (emits a Zig function
                      per template, run by the template generator at build
                      time), runtime.zig (the language's rules, resolved by
                      type), fixtures.zig (the parity cases)
  manifest.zig        what each template reads (spider_manifest in the
                      generated file); check_view.zig compares it with the
                      data type in c.view
  props_decl.zig      a component's `-- props:` line
  component_tag.zig   a component call, parsed; component_attrs.zig the extra
                      attributes it gives (`...attrs`), as nodes the
                      interpreter, Elroy and the manifest share;
                      html_attributes.zig which names are attributes
  template_name.zig   the name a template file is called by
  parsed_cache.zig    embedded templates parsed once, at listen()
src/ws/               Hub (SSE/WS fan-out, channels, replay), Sse, Ws
src/binding/          form + multipart parsing
src/providers/        jwks (JWT via JWKS), keycloak, google, clerk
src/modules/          rbac, logger, static files, health, push (Web Push), auth (HS256),
                      password (argon2id), session (signed cookie login),
                      mail/ (Mailer + provider transports: brevo, resend, postmark, log, memory)
src/internal/         config (spider.Config), env (.env loading), logfmt
src/cli/              `spider` CLI; src/cli/templates/*.template = files it generates
                      update.zig / self_update.zig = `spider update` / `self-update`;
                      project_version.zig = the warning when a project's Spider is
                      not the CLI's; release_cli.zig hands a project to the CLI of its
                      release (~/.cache/spider/cli/X.Y.Z, %LOCALAPPDATA% on
                      Windows; SPIDER_DISPATCH=0 off);
                      checksums.zig = SHA-256 of what `spider install` downloads
                      feature.zig = `spider g feature`; names.zig = what it calls
                      things; feature_access.zig = its access
                      ui.zig = the UI kit; ui_registry.zig = the components
                      `spider ui add` copies (templates/ui/), ui_components.zig,
                      ui_lock.zig (ui.lock), ui_catalog.zig (/components)
                      dev.zig = `spider dev` (supervises `zig build dev --watch` and
                      the app; build.zig's devStep() + src/dev_notify_tool.zig)
modules/pg|sqlite|r2|qrcode|xlsx   separate packages re-exported as spider.pg etc.
                      (opt-in: -Dpg/-Dsqlite/-Dr2/-Dqrcode/-Dxlsx; xlsx is std only)
modules/dragonfly     Dragonfly, the HTTP server package (std only, one Zig module
                      per part; docs/architecture.md says who may import whom)
modules/pacman        the HTTP client (spider.http_client), always present; uses
                      its own copy of std's http/Client.zig (src/std_http/, with
                      the proxy TLS fix) — builds with an unmodified Zig
e2e_test.zig, e2e/    end-to-end tests; zio_backend_test.zig
elroy_parity_test.zig interpreter vs Elroy, byte for byte (part of `zig build test`)
render_bench_main.zig `zig build bench-render`
demos/                curated example apps, built by CI
```

## Request lifecycle (src/core/app.zig)

`listen()` → one accept loop per worker (threaded) or one loop on the zio runtime →
`handleConnection` per connection: watchdog deadlines while reading
head/body → static files → `router.match` → middleware chain
(global `.use`, path `.useAt`, then per-route RBAC from `.{ .roles, .org_roles }`)
→ handler → on error: the app's `onError(c, err)` or `statusForError(err)` →
response. Handlers return `!spider.Response`; errors like `error.NotFound`,
`error.Forbidden`, `error.Unauthorized` map to 404/403/401.

Per-request memory: `c.arena` (reset between requests on the same connection).

## Routes and features (how apps are structured)

- Route config (3rd argument, required): `.roles`, `.org_roles`, `.public`,
  `.authenticated`, `.policy` (`spider.policy(name, fn)`, or
  `spider.resourcePolicy(name, T, .{ .load, .check })`, whose resource the
  handler takes as `spider.Loaded(T)`; `spider.policySet(T, .{ .name, .load,
  .rules })` groups a model's rules: `Set.route(.action)`, `Set.can(c, .action, x)`),
  `.quiet_log`, `.allow_http` — validated at compile time
  (routing/route_config.zig). It travels with the route as `RouteMeta`
  (`c.route()`): jwks/keycloak and HS256 auth skip `.public`, the logger
  skips successful `.quiet_log`, `spider.forceHttps` skips `.allow_http`.
- `Group.defaults(config)` before the routes; a route declaring
  `.roles/.org_roles/.public/.authenticated/.policy` replaces the defaults. `Group.use(mw)` wraps
  every route of the group after its RBAC checks (added at mount).
- Apps: each feature exposes `routes.build()` (+ any other zero-arg fn
  returning `spider.Group`), optional `pub const jobs = .{spider.every(..)}`
  and `pub fn boot(spider.Boot) !void`; `main.zig` calls
  `server.mount(features)` (`mount` takes one feature, modules, a Group or
  a tuple of them as well). Route matching doesn't
  depend on registration order.
- Modules (RFC 0001, `docs/rfcs/0001-modules.md`): a namespace with
  `pub const spider_module = spider.module(.{ ... })`, mounted with
  `server.mount(.{ ... })` (every module in one call). The rules are functions that
  return the problem as text (`manifestProblem`, `planProblem`,
  `declProblem` in core/module.zig): test them there, at comptime, since a
  compile error cannot be tested. `listen()` runs the checks before binding
  (`error.ModulesNotReady`); `SPIDER_CHECK` / `SPIDER_MIGRATE` make it print
  the report / apply the migrations and return (CLI: `spider check
  --modules`, `spider migrate`). The migration engine lives in
  `modules/pg/src/migrations.zig` (rows `module/name`, or the bare name for
  the app's own, + `checksum` in `schema_migrations`); an app embeds its
  own files with `spider.addMigrations` (build.zig) and
  `server.migrations(...)`. The official modules are in the `spider-modules`
  repository; `scripts/ecosystem.sh` there is the release gate.
- App conventions: `src/conventions.zig` (rules; `theme_contrast.zig` the
  theme's) behind
  `spider.testing.expectConventions()` (generated apps run it in `zig build
  test`) and `spider check` (CLI, via the spider_testing module).
- Access checks for apps: `spider.testing.expectRoutes(group, rows)` (a
  feature's method/path/access table as a test), `spider routes
  --check/--lock/--diff` (reads the listing from `SPIDER_ROUTES=json`), and
  `requireRouteAccess()` / `Config.require_route_access` (listen() refuses
  routes that declare no access). "Has auth" = a `use`/`useAt` middleware
  marked by `modules/auth_marker.zig` (providers mark theirs).
- Ready-made app pieces: `spider.errorHandler(.{..})` (onError for JSON /
  htmx toast / page), `spider.forceHttps(.{..})`, `spider.varyHtmx`,
  `KeycloakConfig.fromEnv()`.

## Subsystems — what to know before editing

- **Templates** (`src/render`): `{ expr }` is HTML-escaped. Verbatim only: slots,
  literal component props, `template_helpers` calls, and `spider.RawHtml` values.
  `<script>`/`<style>` bodies are never interpolated. Components are PascalCase
  files; `extends "layout"` for layouts. Recursion is capped
  (`template_max_component_depth`).
  Templates are read from disk in a Debug build and embedded in a release
  build (build option `templates`, `ctx_mod.has_embed`): when from disk,
  `root.spider_templates` must stay unreferenced, or the compiler embeds
  the files and every template edit changes the binary again.
  Embedded templates (`spider_templates`) are one comptime map
  (`render/embedded.zig`) read by non-generic code in `Ctx.prepareView`;
  keep anything that depends on template contents out of generic
  (`anytype`) functions — they multiply binary size and invalidate every
  view on a template edit. The exception is by design: `c.view` (one
  instance per call site, the name is comptime) checks the data against
  `spider_manifest` and, in a release build, renders with the function
  Elroy generated (`spider_templates.elroy`); what it shares with every
  view stays in the non-generic `prepareView`. `c.viewFragment` checks the
  same way against `spider_fragments` (a component rendered alone);
  `spider_files` gives each template's file for the messages.
  Elroy must write exactly what the interpreter writes: a change to the
  template language goes into both, with a case in
  `src/render/elroy/fixtures.zig` (`elroy_parity_test.zig` compares them
  byte for byte). Components and layouts compile to shared functions
  (`__f<id>`) whose scope type comes from a type function (`__S<id>`), so
  calls with the same types share one instance.
- **io backends**: `threaded` (default; Io.Threaded, blocking sockets) and `zio`
  (fibers, non-blocking sockets, `-Dio_backend=zio`). Anything
  that writes to a socket must use the server's `Io` — a separate Io.Threaded on
  a zio socket gets EAGAIN (this is why hubs are rebound in `listen()`).
  `-Dzio_scheduling=pinned` builds zio so that a task never changes
  thread (the default, `work_stealing`, moves them). With
  `-Dserver=dragonfly` the server then runs one worker per zio thread and
  each connection stays on the thread that accepted it
  (`core/zio_placement.zig`); `Config.workers` still sets the count.
- **SSE/WS hub** (`src/ws/hub.zig`): per-slot `io_mutex` + refcount; the hub never
  closes an fd (handleConnection owns it); a failed write `drop()`s the slot.
  A connection is written through its socket or, on a server that frames
  the stream itself (`Ctx._stream_out`, set by the Dragonfly adapter),
  through its `Sink` (`src/ws/sink.zig`): the SSE route then never takes
  the socket, and a drop closes the sink, which ends the handler's `wait`.
  WebSocket still takes the socket.
- **Connection deadlines**: `Config.keepalive_timeout_ms`, `header_timeout_ms`,
  `body_timeout_ms`, `stream_write_timeout_ms`; never applied while a handler runs.
  The watchdog arms them; the connection's reads and writes wait at most
  that long themselves (`core/timed_stream.zig`), and the watchdog's
  shutdown backs them up. On Windows only the timed reads and writes
  work (a shutdown wakes nothing there), so with `-Dio_backend=threaded`
  on Windows nothing bounds a connection: std.Io.Threaded refuses a timed
  read there. The e2e deadline tests skip that case (`deadlinesBounded`).
  Windows e2e: cross-compile (`-Dtarget=x86_64-windows`) and run the
  test binary on Windows next to `views/`, `public/` and `e2e/fixtures/`.
- **`spider dev`** (`src/cli/dev.zig`, `src/modules/dev_reload.zig`): the CLI
  supervises `zig build dev --watch --cache-dir .zig-cache/dev` (a cache of
  its own: another `zig build` on the same cache made the watching build
  rebuild everything and lose saves made meanwhile) and a COPY of the binary (never the
  cache binary itself: the incremental linker rewrites it in place). The
  browser reload lives in the server, same origin, Debug builds only, on
  when SPIDER_DEV is set: script tag injected into HTML responses, plus
  `/_spider/dev.js` and the `/_spider/dev` WebSocket answered before
  routing. Keep it same-origin (apps send `script-src 'self'`). The tag
  is injected after the middlewares ran, except that `spider.gzip` injects
  it itself before compressing (browsers ask for gzip; curl does not, so
  test with `curl --compressed`). A build
  that changes only the assets (CSS) rewrites the reload file named in
  SPIDER_DEV; the dev socket polls it and sends `reload`. Build helpers in
  build.zig: `devStep` (notify step; never cached) and `watchSources`.
- **Where listen() listens** (`core/listen_port.zig`): a test
  (`spider.testing.start`, one-shot, 127.0.0.1), `spider dev --port`, the
  `.port` given to `listen()`, the `PORT` variable, the config. PORT stays
  after an explicit `.port`: apps (and this repo's `.env`) have a PORT line
  for other uses, and the e2e apps pass their own port.
- **Test helper** (`testing/http.zig`): `spider.testing.start(run)` runs the
  app's serve function on a detached thread and talks to it over a real
  socket. `src/testing.zig` is also compiled alone as the CLI's
  `spider_testing` module: keep `testing/*.zig` free of imports from the
  rest of the framework (`testing/port.zig` is the only link to core).
- **Markdown** (`render/zmd`): everything the author typed is escaped
  (`Formatters.escape`, `safeAddress`). A new formatter that prints
  `node.href`, `node.title` or `node.meta` must escape them.
- **Before routing** (`handleConnection`): `max_body_bytes` (413, checked on
  Content-Length before reading), static files (ETag; `immutable` with `?v=`;
  304), then `origin_check` (core/origin.zig: cross-site unsafe method or WS
  upgrade → 403). `Ctx.clientIp()` uses `trusted_proxies` (core/client_ip.zig).
- **HTTP client** (`modules/pacman`): `src/std_http/Client.zig` is a copy of
  Zig's `std/http/Client.zig` with fixes std lacks (TLS over a proxy tunnel,
  proxy credentials on CONNECT, no https forwarded in the clear). Change it
  only for such fixes and list each one in `src/std_http/README.md`; never
  ask users to patch their Zig. `request.zig` reads the body to the end of
  its framing so the connection returns to the pool. Redirects are not
  followed. A repeatable request (not POST/PATCH) that fails on a POOLED
  connection before any response is sent again on a new one
  (`staleConnection` in `request.zig`): servers close idle connections
  silently. Never retry a new connection, a cancelation (timeouts cancel),
  or a non-repeatable method. Behaviour tests go in `local_test.zig` (no network).
- **Postgres** (`modules/pg/src/pg.zig`): use `query`/`queryOne`/`queryExecute`
  and `begin()`/`transaction()`; the rest is deprecated. `pg.exec("BEGIN")`
  is refused on purpose (each call is a different pooled connection).
  Typed mapping: missing column / NULL into non-optional fails
  (`DbConfig.mapping = .fail`, or `.warn` to log once per field).
- **An app's own users** (`modules/password.zig`, `modules/session.zig`,
  `src/cli/auth_local.zig` + `templates/auth_local/`): what `spider g auth`
  generates by default. `spider.session` signs with `auth.jwtSign` and
  verifies with `auth.jwtPayload` (`jwtVerify` allocates every string of
  the claims with the allocator it is given: pass an arena). The
  generator appends request tests to the project's `src/app_test.zig`
  only when its `run()` starts a database. `spider g auth
  --provider=keycloak` is the older generator (`src/cli/auth.zig`).
- **Auth**: `keycloak.Keycloak` wraps `jwks.JwksAuth`; tokens must be issued to
  the app's client (`audience`, defaults to `client_id`). RBAC reads the
  `_auth_*` params; providers set them (`JwksConfig.roles_claim` /
  `org_claims` / `map_claims` decide which claims) and apps can too via the
  Ctx identity API (`setUser`, `addRole`, `addOrgRole`). Apps read
  `_auth_org_N_{id,name,role}` / `_auth_orgs_count` directly: keep that layout.

## Architecture decisions

`docs/adr/` records why Spider is built the way it is, one numbered file
per decision (`docs/adr/README.md`, `docs/adr/template.md`). A decision is
written there only once it is settled: studied, measured where numbers
matter, alternatives compared, sources given, and accepted by the
maintainer. An accepted record is never edited; a new one replaces it.

## Performance ideas: into the backlog, after research

Something that would make Spider (or every app built on it) faster, or a
missing piece apps keep writing themselves, goes into Spider's **backlog**,
not into the code of the task at hand. Add it only after research, so the
backlog holds what is worth doing:

- **Measured**: numbers from a real app or a benchmark (before and what it
  would be after: bytes, milliseconds, queries), and how they were taken.
- **Looked up**: how at least two established frameworks or servers handle
  it, with links. If nobody does it, say why Spider should.
- **Placed**: the file and function in Spider where it would go, and what
  it costs or risks (memory, compatibility, a new API, a dependency).

A hunch without a measurement or a reference is not an entry. Search the
backlog first and add to an existing entry instead of opening a second one.

## Known traps in this repo

- `src/cli/build.zig` is a stale template copy, not the CLI's build (the CLI is
  built by the root `build.zig`); generated-project templates are
  `src/cli/templates/*.template`.
- `zig fmt` rewrites `@enumFromInt` / `@intFromEnum` into `@fromBackingInt`
  / `@backingInt`. The tree is formatted and CI runs `zig fmt --check` on
  it (the paths are in `.github/workflows/ci.yml`; `zig-pkg/` holds other
  people's code and is left out).
- `test-mysql*.zig` are leftovers; don't treat them as current tests.
- htmx: a project is on htmx 4 (what `spider new` writes) or 2
  (`spider new --htmx=2`, and every project made before 0.14), and says which
  by the script its layouts load (`/js/htmx.min.js` or `/js/htmx4.min.js`;
  `src/cli/htmx.zig`). The CLI's templates are written for htmx 2 and
  `htmx.zig` rewrites the few spots that differ: a new template that uses
  an htmx event name, inheritance or `hx-disabled-elt` needs its htmx 4
  form there, and a run of both in a browser.
- `.env.local` is yours and not in git. `spider.env` loads it, so a `PORT`
  line in it moves any app in this tree that calls `listen()` without a
  port.
- `Config.layout` and `Config.env` are deprecated: nothing reads them. They
  stay so that existing `spider.config.zig` files compile; do not give them
  a meaning, and do not write them in new code or generated files.
