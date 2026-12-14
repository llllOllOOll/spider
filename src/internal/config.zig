//! The app's settings: `Config` is the type of the `config` constant that
//! an app declares in its `spider.config.zig`. Every field has a default, so
//! an app sets only what it changes.
const std = @import("std");

/// The values of `Config.templates_strict`.
pub const TemplateStrictness = @import("../render/renderer.zig").Strictness;

/// The value of `Config.env`.
pub const Env = enum {
    development,
    production,
    testing,
};

/// The settings of an app. `spider.app()` reads them from the `config`
/// constant of the project's `spider.config.zig` (the defaults below when
/// the project has no such file); `spider.appWithConfig(.{...})` takes them
/// in code.
///
/// ```zig
/// // spider.config.zig
/// const spider = @import("spider");
///
/// pub const config = spider.Config{
///     .views_dir = "./src",
///     .port = 3000,
///     .host = "0.0.0.0",
/// };
/// ```
pub const Config = struct {
    /// Port `listen()` binds when nothing else names one. `spider dev
    /// --port`, the `.port` given to `listen()` and the `PORT` variable
    /// (environment or `.env`) come first, in that order. Default 3000.
    port: u16 = 3000,
    /// Address `listen()` binds; the `.host` given to `listen()` replaces
    /// it. The default, "127.0.0.1", accepts local connections only: use
    /// "0.0.0.0" to accept connections from other machines (a container).
    host: []const u8 = "127.0.0.1",
    /// Directory searched, with its subdirectories, for the templates
    /// (`.html`, `.md`) that `c.view()` renders when they are read from
    /// disk: a view named "posts/index" is `<views_dir>/posts/index.html`
    /// or, in the layout of a generated app,
    /// `<views_dir>/features/posts/views/index.html`. Default "./views" (a
    /// generated app sets "./src"). null: `c.view()` fails with
    /// error.ViewsNotConfigured, embedded templates or not.
    views_dir: ?[]const u8 = "./views",
    /// Deprecated: nothing reads it, and it will be removed in a future
    /// release. A template names its layout itself, with `extends
    /// "layout"`. Remove the line from `spider.config.zig`.
    layout: ?[]const u8 = "layout",
    /// What a view does with a name its templates read that is not there:
    /// a variable or a field the handler does not pass (a typo, a field
    /// left out), a prop, a component or a layout that does not exist.
    /// A null optional field is not "not there": it is declared, and
    /// renders empty without a word.
    ///   - `.off`: renders empty, silently;
    ///   - `.warn`: renders empty and logs one line per name and view
    ///     (the view, the components it was in, the name);
    ///   - `.error`: the view fails with `error.TemplateNameNotFound`
    ///     (a 500) after the same line; for an app's tests.
    /// null (the default): `.warn` in a Debug build, `.off` otherwise.
    templates_strict: ?TemplateStrictness = null,
    /// Render with the templates compiled at build time (Elroy) when a
    /// view can: a release build (templates embedded), `c.view`, a template Elroy compiled, `templates_strict`
    /// `.off`, and no default layout to add (a page with `extends`, or a
    /// route and an app without one). Every other view renders with the
    /// interpreter, the same HTML. `false`: always the interpreter.
    compiled_templates: bool = true,
    /// The layout a page rendered with `c.view` goes inside when its
    /// template has no `extends` and its route (or the route's group, via
    /// `defaults(.{ .layout = ... })`) names none. null (the default): no
    /// layout, as before. Never applied to a template that is a whole
    /// document (it has `<html`), to an htmx request that is not a boosted
    /// navigation, to `viewFragment`, or to a `-- doc` view.
    default_layout: ?[]const u8 = null,
    /// Directory served as static files at "/" (before routing and before
    /// any middleware: always public). null: no static files.
    /// `server.staticDir()` / `staticAt()` override it. Default "./public".
    /// A release build reads the names at the top of the directory at
    /// `listen()` and looks a request up on disk only when its path starts
    /// with one of them: a file or folder added at the top while the
    /// server runs is served after a restart. A Debug build looks every
    /// path up.
    static_dir: ?[]const u8 = "./public",
    /// The largest static file served, in bytes. A file is read whole into
    /// memory for each request, so raise it with care; bigger files belong
    /// in object storage or behind the proxy. Default: 10 MiB.
    static_max_file_bytes: usize = 10 * 1024 * 1024,
    /// Deprecated: nothing reads it (it changes no behaviour), and it will
    /// be removed in a future release. Remove the line from
    /// `spider.config.zig`; what differs between environments goes in the
    /// `.env` files (`SPIDER_ENV` picks `.env.<name>`).
    env: Env = .development,
    /// Accept threads of the threaded I/O backend (null: one per CPU).
    /// Ignored by the zio backend.
    workers: ?usize = null,
    /// Connection deadlines (ms, 0 = off), enforced by the connection
    /// watchdog so idle or stalled clients can't hold file descriptors
    /// forever. None applies while a handler runs, so SSE/WebSocket streams
    /// and slow handlers are unaffected.
    ///
    /// Waiting for the next request on a connection (the first one too).
    /// Keep it above the idle timeout of a reverse proxy in front (Go's
    /// default is 90 s), so the proxy, not the app, closes idle upstreams.
    /// Default: 120 s.
    keepalive_timeout_ms: u32 = 120_000,
    /// From the first byte of a request to its complete head (slowloris).
    /// Milliseconds, 0 = off. Default: 30 s.
    header_timeout_ms: u32 = 30_000,
    /// Longest silence while receiving a request body; restarts on every
    /// chunk, so a slow but steady upload is never cut. When it passes, the
    /// request is answered 400 and the connection closed. Milliseconds,
    /// 0 = off. Default: 60 s.
    body_timeout_ms: u32 = 60_000,
    /// Largest request body accepted, in bytes. With a Content-Length, a
    /// bigger one is answered 413 before anything is read or allocated; a
    /// chunked body, which declares no length, is answered 413 as soon as
    /// it passes the limit. The connection is then closed. Uploads that go
    /// straight to object storage (presigned URLs) never reach it; raise it
    /// for apps that take files through the app. Default: 10 MiB.
    max_body_bytes: u64 = 10 * 1024 * 1024,
    /// Memory a connection keeps between its requests, in bytes. Each
    /// request allocates from its connection's arena and frees it all at
    /// the end; up to this much of what it used stays for the next request
    /// instead of going back to the system and being asked for again (a
    /// page that renders a few hundred KB of HTML used to pay for that on
    /// every request). A connection never keeps more than it used. Lower it
    /// for many idle keep-alive connections and little memory. Default:
    /// 1 MiB.
    request_memory_retain: usize = 1024 * 1024,
    /// Requests worked on at once, both servers; past it a new request
    /// gets 503 at once instead of waiting, so a slow database or a burst
    /// turns into quick refusals rather than requests piling up in memory.
    /// An SSE or WebSocket stream stops counting once it starts. 0: no
    /// limit. Default: 0.
    max_in_flight: u32 = 0,
    /// Threads the threaded backend may run at once. There each open
    /// connection holds a thread, and a thread stays once started, with
    /// the memory it used: past the ceiling a new connection is closed at
    /// once, so the server's memory stays bounded however many clients
    /// come. 0: no ceiling. Ignored by the zio backend. Default: 200.
    max_threads: u32 = 200,
    /// Connections open at once, with `-Dserver=dragonfly`: past it a new
    /// connection takes the place of one idle for a second since its last
    /// request, or is closed when there is none. Default: 10000.
    max_connections: u32 = 10_000,
    /// What open connections may hold together (buffers and kept request
    /// memory), with `-Dserver=dragonfly`: a connection that would pass it
    /// is closed at accept, never in the middle of a request. Default: 512 MiB.
    connections_memory_bytes: u64 = 512 * 1024 * 1024,
    /// Fractions of the memory limit (the container's, read from its
    /// cgroup once a second, or `memory_limit_bytes`) at which the server
    /// protects itself: from `memory_close_at` every response closes its
    /// connection (no keep-alive); from `memory_refuse_at` new requests get
    /// 503. Nothing happens without a limit. 0 turns each off. Defaults:
    /// 0.92 and 0.95.
    memory_close_at: f64 = 0.92,
    memory_refuse_at: f64 = 0.95,
    /// A memory limit of the app's own, in bytes, for `memory_close_at` and
    /// `memory_refuse_at`; the container's still counts when it is smaller.
    /// 0: the container's alone. Default: 0.
    memory_limit_bytes: u64 = 0,
    /// Cross-site request check, on by default: a state-changing request a
    /// browser sends from another site (CSRF) or a cross-site WebSocket
    /// upgrade gets 403 before routing. Non-browser clients (webhooks,
    /// servers) aren't affected. See core/origin.zig; add `trusted_origins`
    /// or `exempt_paths` for legitimate cross-site posts, `.enabled = false`
    /// to turn it off.
    origin_check: @import("../core/origin.zig").Policy = .{},
    /// Reverse proxies whose X-Forwarded-For is believed by `Ctx.clientIp()`:
    /// CIDRs or addresses, e.g. &.{"10.0.0.0/8", "172.16.0.0/12"} for a
    /// proxy on a private network. Empty (the default): the header is ignored.
    trusted_proxies: []const []const u8 = &.{},
    /// Other sites whose pages may read this app's SSE streams, as origins
    /// (`"https://app.example.com"`: scheme, host and port, no path). A
    /// stream answers a listed origin with `Access-Control-Allow-Origin`
    /// naming it. Empty (the default): only the app's own pages.
    /// `&.{"*"}` lets any site read them: only for streams with nothing
    /// private in them.
    sse_allowed_origins: []const []const u8 = &.{},
    /// Longest a server push to an SSE/WebSocket client may stay blocked
    /// (its socket buffer full: the client stopped reading). The connection
    /// is then closed, so the client reconnects instead of silently missing
    /// events, and a stuck client can't hold up delivery to everyone else.
    /// Milliseconds, 0 = off. Default: 10 s.
    stream_write_timeout_ms: u32 = 10_000,
    /// Browser reload for `spider dev` (modules/dev_reload.zig): a script
    /// added to HTML pages plus `/_spider/dev.js` and `/_spider/dev`. null
    /// (the default): on when SPIDER_DEV is set, which `spider dev` does for
    /// the app it runs. Never on in a release build.
    dev_reload: ?bool = null,
    /// Every route must declare who may call it (`.public`,
    /// `.authenticated`, `.roles`, `.org_roles` or `.policy`, directly or
    /// through its group's defaults()); listen() refuses to start otherwise
    /// (error.RouteAccessUndeclared) and names the routes that don't. Turns
    /// "forgot the RBAC" into a boot error. Routes that take no config
    /// (`ws()`, `wsInterval()`, plain `sse()`) count as not declaring.
    /// Default false. Also `server.requireRouteAccess()`.
    require_route_access: bool = false,
};

// internal: every field at its default; core/app.zig reads it.
pub const default = Config{};

// internal: the config of the project being built; `spider.app()` calls it.
pub fn fromRoot() Config {
    // spider_config is always available: either the project's spider.config.zig
    // (registered by myapp/build.zig) or the default fallback from spider's build.zig
    return @import("spider_config").config;
}
