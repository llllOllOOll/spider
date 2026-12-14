//! The request and the response: `Ctx` (what every handler receives),
//! `Response`, the option structs, and `statusForError`.

const std = @import("std");
const template_mod = @import("../render/template.zig");
const parsed_cache = @import("../render/parsed_cache.zig");
const check_view = @import("../render/check_view.zig");
const Template = template_mod.Template;
const views_mod = @import("../render/views.zig");
const Database = @import("database.zig").Database;
// internal: see Ctx.db.
pub const DatabaseCtx = @import("database.zig").DatabaseCtx;
const zmd = @import("../render/zmd/zmd.zig");
const embedded = @import("../render/embedded.zig");
const template_names = @import("../render/template_name.zig");
const Hub = @import("../ws/hub.zig").Hub;
const Watchdog = @import("watchdog.zig").Watchdog;
const admission_mod = @import("admission.zig");
const RouteMeta = @import("../routing/router.zig").RouteMeta;
const i18n = @import("../i18n/i18n.zig");
const elroy_runtime = @import("../render/elroy/runtime.zig");

const root = @import("root");
// internal: whether the app's templates were chosen to be read from disk (build
// option `templates`; the default does so in a Debug build).
pub const templates_from_disk = @import("spider_build_options").templates_from_disk;
// The app's generated templates: what `spider.addTemplates` in its build.zig
// registered as the `spider_templates` module, or `pub const
// spider_templates` in its main.zig (how apps declared them before).
const templates_in_root = @hasDecl(root, "spider_templates");
const templates_module = @import("spider_templates");
const has_templates = templates_in_root or @hasDecl(templates_module, "EmbeddedTemplates");
const AppTemplates = if (templates_in_root) root.spider_templates else templates_module.EmbeddedTemplates;
// internal: false when templates are read from disk, even if the app has
// generated templates. `AppTemplates` is never referenced in that case, so
// the compiler does not embed the files and a template edit changes no
// binary.
pub const has_embed = !templates_from_disk and has_templates;
// internal: the app has templates to embed and this build reads them from disk.
pub const embed_skipped = templates_from_disk and has_templates;
// internal: parses the app's embedded templates once, before the server
// takes requests (render/parsed_cache.zig). Nothing to do when the app
// reads its templates from disk. Fails, after the parser logged which
// template and where, when one does not parse.
pub fn warmTemplates() !usize {
    if (!has_embed) return 0;
    return parsed_cache.build(&embedded_templates);
}

/// The app's embedded templates as one map (see render/embedded.zig).
const embedded_templates: embedded.Map = if (has_embed) embedded.buildMap(AppTemplates) else .initComptime(.{});

// internal: how the server found the app's templates.
pub const ViewsMode = enum { runtime, embed };

// internal: where views are read from; the server fills it in listen().
pub const ViewsConfig = struct {
    views_dir: []const u8 = "./views",
    layout: ?[]const u8 = "layout",
    /// Config.templates_strict, resolved (see there).
    strict: template_mod.Strictness = .off,
    /// Config.default_layout.
    default_layout: ?[]const u8 = null,
    /// Config.compiled_templates.
    compiled: bool = true,
    io: std.Io,
    arena: std.mem.Allocator,
    mode: ViewsMode = .runtime,
    index: ?*const views_mod.ViewsIndex = null,
};

/// What a middleware calls to let the request go on: the next middleware,
/// or the handler.
pub const NextFn = *const fn (*Ctx) anyerror!Response;

/// A middleware: runs around the handler. It answers by itself, or calls
/// `next(c)` and may change the response on the way back.
///
/// ```zig
/// fn noStore(c: *spider.Ctx, next: spider.NextFn) !spider.Response {
///     var res = try next(c);
///     const headers = try c.arena.alloc([2][]const u8, res.headers.len + 1);
///     @memcpy(headers[0..res.headers.len], res.headers);
///     headers[res.headers.len] = .{ "Cache-Control", "no-store" };
///     res.headers = headers;
///     return res;
/// }
/// ```
///
/// Register it with `Server.use`, `Server.useAt` or `Group.use`.
pub const MiddlewareFn = *const fn (*Ctx, NextFn) anyerror!Response;

/// The function given to `Server.onError`: every error a handler, a
/// middleware or an extractor returns ends up there, and `error.NotFound`
/// for a request no route matches. `spider.errorHandler(.{})` makes a ready
/// one.
pub const ErrorHandler = *const fn (*Ctx, anyerror) anyerror!Response;

/// The attributes of a cookie, for `Ctx.withCookie`, `Ctx.setCookie` and
/// `Ctx.deleteCookie`. The defaults are the safe ones: not readable from
/// JavaScript, sent over HTTPS only, `SameSite=Lax`, for the whole site.
pub const CookieOptions = struct {
    /// Not used: the value is the argument of the function.
    value: []const u8 = "",
    /// `HttpOnly`: JavaScript in the page cannot read the cookie.
    http_only: bool = true,
    /// `Secure`: sent over HTTPS only. Browsers still send it to
    /// `http://localhost`.
    secure: bool = true,
    /// `SameSite`: "Lax", "Strict" or "None".
    same_site: []const u8 = "Lax",
    path: []const u8 = "/",
    /// Seconds the browser keeps it. Null: until the browser closes.
    max_age: ?u32 = null,
    /// Domain attribute (null: host-only, the safer default).
    domain: ?[]const u8 = null,
    /// Percent-encode the value. For text a person typed (a name with an
    /// accent, a `;`): without it such a value is error.InvalidCookie or
    /// depends on the browser. Read it back with `Ctx.cookieDecoded`.
    encode: bool = false,
};

/// htmx response headers, built by `Ctx.htmx`. htmx 2 and htmx 4 read the
/// same ones, except the two marked below.
pub const HtmxHeaders = struct {
    /// HX-Trigger: an event name, or JSON from `Ctx.hxEvent` to send data.
    trigger: ?[]const u8 = null,
    /// HX-Trigger-After-Swap. htmx 2 only: htmx 4 ignores the header (use
    /// `trigger`).
    trigger_after_swap: ?[]const u8 = null,
    /// HX-Trigger-After-Settle. htmx 2 only: htmx 4 ignores the header (use
    /// `trigger`).
    trigger_after_settle: ?[]const u8 = null,
    retarget: ?[]const u8 = null,
    reswap: ?Swap = null,
    reselect: ?[]const u8 = null,
    push_url: ?[]const u8 = null,
    replace_url: ?[]const u8 = null,
    /// Client-side redirect (full page load).
    redirect: ?[]const u8 = null,
    /// Client-side navigation without a full reload (a path or JSON).
    location: ?[]const u8 = null,
    refresh: bool = false,

    /// How htmx puts the response into the page: the values of `hx-swap`.
    pub const Swap = enum { innerHTML, outerHTML, textContent, beforebegin, afterbegin, beforeend, afterend, delete, none };
};

/// The last argument of `Ctx.json`, `Ctx.text`, `Ctx.html`, `Ctx.view` and
/// the others that build a response. `.{}` is a 200 with no extra header.
///
/// ```zig
/// return c.json(.{ .id = id }, .{ .status = .created });
/// ```
pub const ResponseOptions = struct {
    status: std.http.Status = .ok,
    /// Extra response headers, as `.{ name, value }` pairs. The list is
    /// copied, so `&.{.{ "X-Id", id }}` with a runtime value is fine; the
    /// names and values themselves must stay valid until the response is
    /// sent (literals, or memory from `c.arena`).
    headers: []const [2][]const u8 = &.{},
    /// `.{ name, full Set-Cookie value }` pairs: each is sent as one
    /// `Set-Cookie` header with the second item as its value (the name is
    /// not sent). `Ctx.withCookie` is the short way to set one cookie.
    cookies: []const [2][]const u8 = &.{},
};

const download_mod = @import("download.zig");
/// Content types for downloads: `content_types.xlsx`, `.csv`, `.pdf`, `.binary`.
pub const content_types = download_mod.content_types;

/// Options of `Ctx.download`.
pub const DownloadOptions = struct {
    /// The name the browser offers to save the file under. It may come
    /// from user data: it is cleaned before it reaches the header (see
    /// core/download.zig), and falls back to `download` when nothing of
    /// it can be kept.
    filename: []const u8,
    content_type: []const u8 = content_types.binary,
    /// `.attachment` saves the file; `.@"inline"` lets the browser show
    /// it (a PDF, an image).
    disposition: download_mod.Disposition = .attachment,
    status: std.http.Status = .ok,
    /// Sent after the download's own headers.
    headers: []const [2][]const u8 = &.{},
    cookies: []const [2][]const u8 = &.{},
};

/// What a handler returns. Build it with the methods of `Ctx` (`c.json`,
/// `c.view`, `c.redirect`, ...); a middleware may change its fields after
/// `next(c)`.
pub const Response = struct {
    status: std.http.Status = .ok,
    /// Null is sent as an empty body.
    body: ?[]const u8 = null,
    content_type: []const u8 = "text/plain",
    /// Extra headers, as `.{ name, value }` pairs. The server adds
    /// `content-type`, `X-Request-Id` and the length itself, then sends
    /// these, then the cookies.
    headers: []const [2][]const u8 = &.{},
    /// `.{ name, full Set-Cookie value }` pairs, each sent as one
    /// `Set-Cookie` header.
    cookies: []const [2][]const u8 = &.{},
    /// The handler already wrote to the connection itself (SSE, WebSocket):
    /// the server sends nothing more and closes the connection.
    raw: bool = false,
};

// internal: a WebSocket route's hub, found by the route's handler (the
// request on that route) or by its path (spider.WsHub). Owned by the Server.
pub const WsRouteHub = struct {
    handler: *const fn (*Ctx) anyerror!Response,
    path: []const u8,
    hub: *Hub,
    threaded: std.Io.Threaded,
};

// internal: how a server that lends the socket only when asked gives it
// to the handler (`Ctx.rawStream`).
pub const TakeOver = struct {
    context: *anyopaque,
    take: *const fn (context: *anyopaque) anyerror!std.Io.net.Stream,
};

// internal: a response the server frames and sends piece by piece, for a
// handler whose answer is a stream (SSE) on a server that keeps the socket.
// `start` sends the head, `write` each piece, `end` what closes the body.
pub const StreamOut = struct {
    context: *anyopaque,
    startFn: *const fn (context: *anyopaque, status: std.http.Status, headers: []const std.http.Header) anyerror!void,
    writeFn: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,
    endFn: *const fn (context: *anyopaque) void,
};

/// The request, and what builds the response: every handler and middleware
/// receives a `*Ctx`.
///
/// ```zig
/// fn show(c: *spider.Ctx) !spider.Response {
///     const id = c.params.get("id") orelse return error.NotFound;
///     return c.json(.{ .id = id }, .{});
/// }
/// ```
///
/// Fields whose name starts with `_` belong to Spider: they change without
/// notice.
pub const Ctx = struct {
    /// The request as std parsed it: `request.head.method`,
    /// `request.head.target`. Most handlers use `getMethod`, `getPath`,
    /// `header` and `query` instead.
    request: std.http.Server.Request,
    /// Memory for this request, freed when the response is sent. What a
    /// handler allocates for its answer goes here; nothing is freed by hand.
    arena: std.mem.Allocator,
    /// The `:name` segments of the matched route: `c.params.get("id")`.
    /// A value is percent-decoded: `/users/Ann%20Reed` gives
    /// "Ann Reed", and `a%2Fb` is "a/b" in one segment.
    /// Spider also keeps who the request is from here, under names that
    /// start with `_auth_`; read those with `userId`, `hasRole` and the
    /// like.
    params: std.StringHashMapUnmanaged([]const u8),
    /// The request body, whole, or null when there is none. A body sent
    /// with chunked transfer encoding arrives here put together, like one
    /// with a `Content-Length`. See `bodyJson` and `parseForm`.
    body: ?[]const u8 = null,
    _db: ?*const Database = null,
    _views: ?ViewsConfig = null,
    _io: std.Io = undefined,
    _no_route: bool = false,
    // internal: the methods the path does have routes for, when the request's
    // method has none (the `Allow` of a 405).
    _allow: ?[]const u8 = null,
    /// The connection's socket; with `_take_over` set, only its address
    /// is real until `rawStream` takes it.
    _stream: std.Io.net.Stream = undefined,
    // internal: set when the server lends the socket only to a handler that
    // asks for it (Dragonfly); `rawStream` takes it.
    _take_over: ?TakeOver = null,
    // internal: set by a server that streams a response itself; the SSE
    // route answers through it and leaves the socket alone.
    _stream_out: ?StreamOut = null,
    // The request's place among those in flight (admission.zig), given
    // back when the handler starts a stream.
    _slot: ?*admission_mod.Slot = null,
    _headers: std.StringHashMapUnmanaged([]const u8) = .{},
    _decorations: ?*const anyopaque = null,
    _last_template: ?[]const u8 = null,
    _ws_hub: ?*Hub = null,
    _ws_route_hubs: []const WsRouteHub = &.{},
    _sse_hub: ?*Hub = null,
    /// Middleware chain position for THIS request (see app.zig runChain).
    /// Per-request, not threadlocal: under zio a middleware that does I/O
    /// before next() yields its fiber, and another request on the same
    /// thread would otherwise overwrite the chain and resume this one into
    /// the wrong handler.
    _chain_mws: []const MiddlewareFn = &.{},
    _chain_handler: ?*const fn (*Ctx) anyerror!Response = null,
    /// Correlation id for this request (see requestId()).
    _request_id: []const u8 = "",
    /// This connection's watchdog entry (deadlines), for SSE/WebSocket
    /// streams to bound their writes. Null outside Server.listen().
    _watch: ?*Watchdog.Entry = null,
    // internal: Config.stream_write_timeout_ms, for a stream route's writes.
    _stream_write_timeout_ms: u32 = 0,
    /// What the matched route declared (.public, .quiet_log, .allow_http,
    /// roles); defaults when no route matched.
    _route: RouteMeta = .{},
    /// Human-readable detail for the error the handler/extractor returned.
    _error_detail: ?[]const u8 = null,
    /// The resource a route's resourcePolicy loaded (see loaded()), and a
    /// marker of its type.
    _loaded: ?*anyopaque = null,
    /// Config.trusted_proxies, for clientIp().
    _trusted_proxies: []const []const u8 = &.{},
    /// Config.sse_allowed_origins, for the SSE response head.
    _sse_allowed_origins: []const []const u8 = &.{},
    /// The server is running under `spider dev` (modules/dev_reload.zig).
    _dev_reload: bool = false,
    _loaded_type: ?*const anyopaque = null,
    /// The request's language, an index of the app's languages, once
    /// picked (see locale()).
    _locale: ?usize = null,

    /// The request's language: one of the app's (`spider.i18n.locales()`),
    /// picked once per request from `?lang=`, then the `lang` cookie, then
    /// the browser's Accept-Language (its weights honoured; `pt` and
    /// `pt-PT` reach `pt-BR` when that is what the app has), then the
    /// app's default language. `setLocale` sets it instead. "" when the
    /// app has no translations (`spider.addTranslations` in build.zig).
    ///
    /// ```zig
    /// // a language menu: remember the choice for the next requests
    /// const opts = try c.withCookie("lang", c.locale(), .{ .path = "/", .max_age = 31_536_000 });
    /// ```
    pub fn locale(self: *Ctx) []const u8 {
        const tags = i18n.app_catalogs.tags;
        if (tags.len == 0) return "";
        return tags[self.localeIndex(i18n.app_catalogs)];
    }

    /// Sets the request's language (from a user's profile, say) to the
    /// app's language `tag` names, matched as `?lang=` is.
    /// `error.UnknownLocale` when the app has no such language.
    pub fn setLocale(self: *Ctx, tag: []const u8) !void {
        self._locale = i18n.app_catalogs.match(tag) orelse return error.UnknownLocale;
    }

    /// The text of translation `key` in the request's language (`locale()`),
    /// with `args`' fields put in its `{name}`s, allocated in `c.arena`. A
    /// key the language lacks comes in the default language. For a plural
    /// (`items_one`, `items_other` in the file), `.count` picks the form
    /// by the language's rules.
    ///
    /// The key and the fields are checked when the app compiles: a key the
    /// default language's file does not have, a `{name}` its text has and
    /// `args` lacks, or a field its text does not use fail the build.
    ///
    /// ```zig
    /// const greeting = try c.t("hello", .{ .name = user.name });
    /// const total = try c.t("items", .{ .count = items.len });
    /// ```
    pub fn t(self: *Ctx, comptime key: []const u8, args: anytype) ![]const u8 {
        return i18n.translateIn(self.arena, self.localeIndex(i18n.app_catalogs), key, args);
    }

    // internal: the request's language in `catalogs`, picked on the first
    // call (locale(), t(), a view); the template tests pass their own.
    pub fn localeIndex(self: *Ctx, catalogs: *const i18n.Catalogs) usize {
        if (self._locale) |i| return i;
        const i = if (catalogs.tags.len == 0) 0 else catalogs.pick(self.query("lang"), self.cookie("lang"), self.header("Accept-Language"));
        self._locale = i;
        return i;
    }

    // internal: what a view's `{ t("key") }` reads; null without translations.
    fn translator(self: *Ctx) ?i18n.Translator {
        if (!i18n.enabled) return null;
        return .{ .catalogs = i18n.app_catalogs, .locale = self.localeIndex(i18n.app_catalogs) };
    }

    /// Id correlating every log line and the response of this request: the
    /// incoming `X-Request-Id` when it looks sane (e.g. set by a proxy: 1 to
    /// 64 letters, digits, `-`, `_` or `.`), otherwise 16 random hex digits.
    /// Also sent back as the `X-Request-Id` header.
    pub fn requestId(self: *Ctx) []const u8 {
        return self._request_id;
    }

    /// Attach a human-readable reason to the error about to be returned
    /// (e.g. "invalid path param: id"); onError/default handling can show it.
    /// `detail` is not copied: a literal, or memory from `c.arena`.
    pub fn setErrorDetail(self: *Ctx, detail: []const u8) void {
        self._error_detail = detail;
    }

    /// The reason attached with `setErrorDetail`, if any.
    pub fn errorDetail(self: *Ctx) ?[]const u8 {
        return self._error_detail;
    }

    /// True when the client expects JSON rather than HTML: an explicit
    /// `Accept: application/json`, or a script request (fetch/XHR:
    /// `Sec-Fetch-Dest: empty`) that isn't htmx. Lets an error handler answer
    /// fetch() callers with a parseable body instead of an HTML page.
    pub fn wantsJson(self: *Ctx) bool {
        if (self.header("Accept")) |accept| {
            if (std.mem.indexOf(u8, accept, "application/json") != null) return true;
        }
        if (self.isHtmx()) return false;
        const dest = self.header("Sec-Fetch-Dest") orelse return false;
        return std.mem.eql(u8, dest, "empty");
    }

    /// The `std.Io` the server runs on: files, sockets, sleep and locks
    /// take it. Use this one inside a request, never an `Io` of your own:
    /// under the zio backend another `Io` does not work on the server's
    /// sockets.
    ///
    /// ```zig
    /// const res = try spider.http_client.get(c.io(), c.arena, url, .{});
    /// ```
    pub fn io(self: *const Ctx) std.Io {
        return self._io;
    }

    // internal: the old generic database handle; apps use spider.pg or
    // spider.sqlite directly.
    pub fn db(self: *Ctx) DatabaseCtx {
        return .{
            ._db = self._db.?,
            ._arena = self.arena,
        };
    }

    /// A JSON response: `value` (a struct, a slice, anything `std.json` can
    /// write) serialized, with `Content-Type: application/json`.
    ///
    /// ```zig
    /// return c.json(.{ .id = post.id, .title = post.title }, .{});
    /// return c.json(.{ .errors = errors }, .{ .status = .unprocessable_entity });
    /// ```
    pub fn json(self: *Ctx, value: anytype, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        const body = try std.json.Stringify.valueAlloc(self.arena, value, .{});
        return Response{
            .status = opts.status,
            .body = body,
            .content_type = "application/json",
            .headers = opts.headers,
            .cookies = opts.cookies,
        };
    }

    /// A plain text response (UTF-8). `content` is not copied: it must stay
    /// valid until the response is sent (a literal, or memory from `c.arena`).
    pub fn text(self: *Ctx, content: []const u8, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        return Response{
            .status = opts.status,
            .body = content,
            .content_type = "text/plain; charset=utf-8",
            .headers = opts.headers,
            .cookies = opts.cookies,
        };
    }

    /// An HTML response from a string you already have. It is sent as it is:
    /// nothing is escaped. For a page, `view` renders a template and escapes
    /// the data.
    pub fn html(self: *Ctx, content: []const u8, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        return Response{
            .status = opts.status,
            .body = content,
            .content_type = "text/html; charset=utf-8",
            .headers = opts.headers,
            .cookies = opts.cookies,
        };
    }

    /// Hands `bytes` to the client as a file: `Content-Disposition` with
    /// a safe file name, the given content type and
    /// `X-Content-Type-Options: nosniff`, so a browser never interprets
    /// the file as something else. `Content-Length` is written by the
    /// server, as for every response.
    ///
    /// `bytes` is not copied: it must stay valid until the response is
    /// sent. Memory from `c.arena` does, and is freed with the request.
    ///
    /// `error.InvalidContentType` when the content type is not a single
    /// line of the form `type/subtype`.
    pub fn download(self: *Ctx, bytes: []const u8, opts: DownloadOptions) !Response {
        if (!download_mod.isValidContentType(opts.content_type)) return error.InvalidContentType;
        const headers = try self.arena.alloc([2][]const u8, 2 + opts.headers.len);
        headers[0] = .{ "Content-Disposition", try download_mod.contentDisposition(self.arena, opts.filename, opts.disposition) };
        headers[1] = .{ "X-Content-Type-Options", "nosniff" };
        @memcpy(headers[2..], opts.headers);
        return Response{
            .status = opts.status,
            .body = bytes,
            .content_type = opts.content_type,
            .headers = headers,
            .cookies = if (opts.cookies.len > 0) try self.arena.dupe([2][]const u8, opts.cookies) else opts.cookies,
        };
    }

    /// Renders a template given as text (not a file) with `data`, as HTML.
    /// `view` is the usual one: it finds the template by name and knows the
    /// layout and the components.
    pub fn render(self: *Ctx, tmpl: []const u8, data: anytype, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        var tmpl_instance = try Template.init(self.arena, tmpl);
        defer tmpl_instance.deinit();
        if (self._views) |vc| tmpl_instance.strict = vc.strict;

        const html_body = try tmpl_instance.render(data, self.arena);
        return Response{
            .status = opts.status,
            .body = html_body,
            .content_type = "text/html; charset=utf-8",
            .headers = opts.headers,
            .cookies = opts.cookies,
        };
    }

    // internal: the render behind `view`, by a name known at run time (the
    // check is `view`'s, at compile time).
    fn renderView(self: *Ctx, name: []const u8, data: anytype, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        switch (try self.prepareView(name, opts)) {
            .done => |resp| return resp,
            .template => |prepared| {
                var tmpl = prepared;
                defer tmpl.deinit();
                tmpl.default_layout = self.defaultLayout(&tmpl);
                return htmlResponse(try tmpl.render(data, self.arena), opts);
            },
        }
    }

    /// Renders a template of the app with `data` and answers it as HTML,
    /// with the template checked against `data` when the app compiles.
    ///
    /// `name` is the feature and the file: `"posts/index"` is
    /// `src/features/posts/views/index.html`; it must be known at compile
    /// time (a literal, or a comptime value: a template chosen at run time
    /// is an `inline` switch over the names). `data` is a struct; its
    /// fields are the names the template reads, and everything is
    /// HTML-escaped unless it is a `spider.RawHtml`. Templates also see
    /// `current_user` when someone is signed in.
    ///
    /// Every variable, field, loop and component prop the template reads
    /// (its components and layout included) has to be in `data`'s type,
    /// with a type templates render, and every component call has to fit
    /// the component's `-- props:` line; otherwise the build fails with the
    /// view, the line and the path:
    ///
    /// ```zig
    /// return c.view("books/show", .{ .book = book }, .{});
    /// // error: view "books/show", line 4: `book.titel`: `book` has no
    /// //        field `titel` (it has: id, title, author, year, finished)
    /// ```
    ///
    /// A name read with `??` or compared with `null` may be missing;
    /// `current_user`, `slot` and `loop` are always there. It needs the
    /// templates the app's build generates: `spider.addTemplates(b,
    /// spider_dep, "views")` in build.zig (or, as older apps do, `pub const
    /// spider_templates` in src/main.zig). In a release build it renders
    /// with the function Elroy compiled for the template, when there is one.
    ///
    /// `error.TemplateNotFound` when there is no such template at run time,
    /// `error.ViewsNotConfigured` when `Config.views_dir` is null.
    pub fn view(self: *Ctx, comptime name: []const u8, data: anytype, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        comptime check: {
            // A test binary's root is the test runner: the app's own build
            // (root = src/main.zig) is where the check runs.
            if (!has_templates and @import("builtin").is_test) break :check;
            if (!has_templates)
                @compileError("c.view(\"" ++ name ++ "\") needs the generated templates: `spider.addTemplates(b, spider_dep, \"views\")` in build.zig");
            const T = AppTemplates;
            if (!@hasDecl(T, "spider_manifest"))
                @compileError("c.view(\"" ++ name ++ "\"): the generated templates have no manifest; it was generated by an older Spider (rebuild)");
            var key: [name.len]u8 = undefined;
            for (name, 0..) |ch, i| key[i] = if (ch == '/' or ch == '-') '_' else ch;
            const k = key;
            if (!@hasDecl(T.spider_manifest, &k))
                @compileError("c.view: no template named \"" ++ name ++ "\"");
            check_view.checkAs(@TypeOf(data), "view \"" ++ name ++ "\"", fileOf(&k), @field(T.spider_manifest, &k));
        }
        if (comptime elroyKey(name)) |k| {
            if (self.elroyFits(k, name)) {
                self._last_template = name;
                var out = try std.Io.Writer.Allocating.initCapacity(self.arena, 16 * 1024);
                const req: elroy_runtime.Request = .{ .current_user = self.viewUser(), .translator = self.translator() };
                try @field(AppTemplates.elroy, k)(&out.writer, data, self.arena, &req);
                return htmlResponse(out.written(), opts);
            }
        }
        return self.renderView(name, data, opts);
    }

    /// Deprecated: `c.view` checks the template now; this is the same call
    /// under its former name, kept for one release.
    pub fn viewChecked(self: *Ctx, comptime name: []const u8, data: anytype, opts_in: ResponseOptions) !Response {
        return self.view(name, data, opts_in);
    }

    /// The name of the function Elroy generated for template `name`, when
    /// the build embeds the templates and Elroy compiled this one.
    fn elroyKey(comptime name: []const u8) ?[]const u8 {
        if (!has_embed or !@hasDecl(AppTemplates, "elroy")) return null;
        const k = comptime blk: {
            var key: [name.len]u8 = undefined;
            for (name, 0..) |ch, i| key[i] = if (ch == '/' or ch == '-') '_' else ch;
            const final = key;
            break :blk &final;
        };
        return if (@hasDecl(AppTemplates.elroy, k)) k else null;
    }

    /// Whether the compiled template renders what `view` would: the app
    /// keeps them on, no template diagnostics to log, and no default layout
    /// to put the page in (decided per request: route, htmx).
    fn elroyFits(self: *Ctx, key: []const u8, name: []const u8) bool {
        const vc = self._views orelse return false;
        if (!vc.compiled or vc.strict != .off) return false;
        const content = embedded_templates.get(key) orelse return false;
        const page = parsed_cache.page(content) orelse return false;
        const tmpl = Template.fromCache(self.arena, page, name);
        return self.defaultLayout(&tmpl) == null;
    }

    /// The layout a page goes inside when its template has no `extends`:
    /// the route's `.layout` (its group's `defaults` included; "" is none),
    /// else `Config.default_layout`. None for a whole document (`<html`)
    /// and for an htmx request that is not a boosted navigation (it swaps a
    /// part of the page).
    fn defaultLayout(self: *Ctx, tmpl: *const Template) ?[]const u8 {
        if (tmpl.layout != null or tmpl.is_root) return null;
        if (self.isHtmx() and !self.isBoosted()) return null;
        const name = self.route().layout orelse (self._views orelse return null).default_layout orelse return null;
        return if (name.len == 0) null else name;
    }

    /// Renders one component of a template, without the layout or the rest of
    /// the page: what an htmx request that swaps a part of the page wants.
    /// `component_name` is a component file the template uses; both are
    /// known at compile time, and the component is
    /// checked against `data` as `c.view` checks a page: `data` is what a
    /// call `<PostList />` would see, so it has to give the component's
    /// required props and every name it reads.
    ///
    /// ```zig
    /// return c.viewFragment("posts/index", "PostList", .{ .posts = posts }, .{});
    /// ```
    ///
    /// `error.ComponentNotFound` when there is none at run time,
    /// `error.ViewsNotConfigured` when `Config.views_dir` is null.
    pub fn viewFragment(self: *Ctx, comptime template_name: []const u8, comptime component_name: []const u8, data: anytype, opts_in: ResponseOptions) !Response {
        comptime check: {
            if (!has_templates and @import("builtin").is_test) break :check;
            const call = "c.viewFragment(\"" ++ template_name ++ "\", \"" ++ component_name ++ "\")";
            if (!has_templates)
                @compileError(call ++ " needs the generated templates: `spider.addTemplates(b, spider_dep, \"views\")` in build.zig");
            const T = AppTemplates;
            if (!@hasDecl(T, "spider_fragments"))
                @compileError(call ++ ": the generated templates have no fragment manifest; they were generated by an older Spider (rebuild)");
            const k = templateKey(template_name);
            if (!@hasDecl(T.spider_manifest, k))
                @compileError("c.viewFragment: no template named \"" ++ template_name ++ "\"");
            const F = T.spider_fragments;
            const snake = snakeName(component_name);
            const in_template = @hasDecl(F.inline_, k) and @hasDecl(@field(F.inline_, k), component_name);
            const file_key = if (in_template) k else if (@hasDecl(F.files, component_name)) component_name else snake;
            const uses = if (in_template)
                @field(@field(F.inline_, k), component_name)
            else if (@hasDecl(F.files, component_name))
                @field(F.files, component_name)
            else if (@hasDecl(F.files, snake))
                @field(F.files, snake)
            else
                @compileError(call ++ ": no component <" ++ component_name ++ "> in \"" ++ template_name ++ "\" or among the component files");
            check_view.checkAs(@TypeOf(data), "fragment <" ++ component_name ++ "> of \"" ++ template_name ++ "\"", fileOf(file_key), uses);
        }
        const opts = try self.owned(opts_in);
        switch (try self.prepareView(template_name, opts)) {
            .done => |resp| return resp,
            .template => |prepared| {
                var tmpl = prepared;
                defer tmpl.deinit();
                return htmlResponse(try tmpl.renderFragment(component_name, data, self.arena), opts);
            },
        }
    }

    /// The file of the template the manifest names `key`, as the check's
    /// messages show it; "" when the generated templates do not say.
    fn fileOf(comptime key: []const u8) []const u8 {
        if (!@hasDecl(AppTemplates, "spider_files") or !@hasDecl(AppTemplates.spider_files, key)) return "";
        return @field(AppTemplates.spider_files, key);
    }

    /// The manifest's name for template `name`: `posts/index` is `posts_index`.
    fn templateKey(comptime name: []const u8) []const u8 {
        comptime {
            var key: [name.len]u8 = undefined;
            for (name, 0..) |ch, i| key[i] = if (ch == '/' or ch == '-') '_' else ch;
            const final = key;
            return &final;
        }
    }

    /// `BookCard` as a file name: `book_card` (how a component call finds
    /// its file when there is no `BookCard.html`).
    fn snakeName(comptime name: []const u8) []const u8 {
        comptime {
            var out: []const u8 = "";
            for (name, 0..) |ch, i| {
                if (std.ascii.isUpper(ch)) {
                    out = out ++ (if (i > 0) "_" else "") ++ &[_]u8{std.ascii.toLower(ch)};
                } else out = out ++ &[_]u8{ch};
            }
            return out;
        }
    }

    // internal: what view()/viewFragment() need before rendering: the parsed
    // template with its components, or the finished response of a
    // `-- doc` page. Not generic on purpose: view() is instantiated once
    // per `data` type, and everything that depends on the templates
    // themselves lives here, compiled once.
    pub const PreparedView = union(enum) {
        done: Response,
        template: Template,
    };

    fn prepareView(self: *Ctx, name: []const u8, opts: ResponseOptions) !PreparedView {
        const vc = self._views orelse return error.ViewsNotConfigured;
        if (has_embed) return self.prepareEmbedded(&embedded_templates, name, opts);
        return self.prepareRuntime(vc, name, opts);
    }

    // internal: embedded mode of view(): template and components come from
    // `map` (static memory, not copied per request). Public for the tests
    // in render/embedded_test.zig.
    pub fn prepareEmbedded(self: *Ctx, map: *const embedded.Map, name: []const u8, opts: ResponseOptions) !PreparedView {
        self._last_template = name;
        var buf: [embedded.max_name_len]u8 = undefined;
        const key = template_names.normalized(&buf, name) orelse return error.TemplateNotFound;
        const content = map.get(key) orelse return error.TemplateNotFound;

        if (try self.docResponse(content, opts)) |resp| return .{ .done = resp };

        // Parsed once at startup (render/parsed_cache.zig); parsed here
        // only when the cache was not built (tests, before listen()).
        var tmpl = if (parsed_cache.page(content)) |cached|
            Template.fromCache(self.arena, cached, name)
        else
            try Template.initNamed(self.arena, content, name);
        tmpl.strict = vc_strict: {
            const vc = self._views orelse break :vc_strict .off;
            break :vc_strict vc.strict;
        };
        tmpl.base_components = map;
        tmpl.globals = try self.viewGlobals();
        tmpl.translator = self.translator();
        return .{ .template = tmpl };
    }

    /// Runtime mode: reads the template, and every indexed template as a
    /// component, from disk.
    fn prepareRuntime(self: *Ctx, vc: ViewsConfig, name: []const u8, opts: ResponseOptions) !PreparedView {
        const views_io = vc.io;
        const view_path = if (vc.index) |idx|
            idx.get(name) orelse {
                self._last_template = name;
                return error.TemplateNotFound;
            }
        else
            try std.fmt.allocPrint(self.arena, "{s}/{s}.html", .{ vc.views_dir, name });

        const view_content = std.Io.Dir.cwd().readFileAlloc(
            views_io,
            view_path,
            self.arena,
            .limited(512 * 1024),
        ) catch |err| {
            if (err == error.FileNotFound) {
                self._last_template = name;
                return error.TemplateNotFound;
            }
            return err;
        };

        if (try self.docResponse(view_content, opts)) |resp| return .{ .done = resp };

        var components = std.StringHashMapUnmanaged([]const u8){};

        if (vc.index) |idx| {
            for (idx.entries) |entry| {
                const content = std.Io.Dir.cwd().readFileAlloc(
                    views_io,
                    entry.path,
                    self.arena,
                    .limited(512 * 1024),
                ) catch continue;
                try components.put(self.arena, try self.arena.dupe(u8, entry.name), content);
                if (std.mem.startsWith(u8, entry.name, "components_")) {
                    const alias = entry.name["components_".len..];
                    try components.put(self.arena, try self.arena.dupe(u8, alias), try self.arena.dupe(u8, content));
                }
            }
        }

        var tmpl = try Template.initNamed(self.arena, view_content, name);
        tmpl.strict = vc.strict;
        tmpl.components = components;
        tmpl.globals = try self.viewGlobals();
        tmpl.translator = self.translator();
        return .{ .template = tmpl };
    }

    /// What every view can use besides its own data: `current_user` (`id`,
    /// `email`, `name`) when the request has a user, so a layout can say
    /// who is signed in without each handler passing it. Without a user
    /// the name is not there: `if (current_user) { ... } else { ... }`.
    fn viewGlobals(self: *Ctx) ![]const Template.Global {
        return Template.userGlobals(self.arena, self.viewUser());
    }

    /// `current_user` as templates read it; null when no one is signed in.
    fn viewUser(self: *Ctx) ?template_mod.User {
        const id = self.userId() orelse return null;
        return .{
            .id = id,
            .email = self.params.get("_auth_email") orelse "",
            .name = self.params.get("_auth_name") orelse "",
        };
    }

    /// A template starting with `-- doc` is Markdown: rendered to HTML as is,
    /// no template processing.
    fn docResponse(self: *Ctx, content: []const u8, opts: ResponseOptions) !?Response {
        if (!std.mem.startsWith(u8, content, "-- doc")) return null;
        const md_html = try zmd.parse(self.arena, content["-- doc".len..], zmd.Formatters{});
        return htmlResponse(md_html, opts);
    }

    fn htmlResponse(body: []const u8, opts: ResponseOptions) Response {
        return Response{
            .status = opts.status,
            .body = body,
            .content_type = "text/html; charset=utf-8",
            .headers = opts.headers,
            .cookies = opts.cookies,
        };
    }

    /// The request body as it arrived (the same as the `body` field).
    pub fn getBody(self: *Ctx) ?[]const u8 {
        return self.body;
    }

    /// The JSON body parsed into `T`, allocated in `c.arena`. Fields of the
    /// JSON that `T` does not have are ignored; a field `T` needs and the
    /// JSON lacks is an error (`error.MissingField`), as is JSON that does
    /// not parse (`error.SyntaxError`, `error.UnexpectedToken`, ...).
    /// `error.BodyEmpty` when there is no body. A body that parses and does
    /// not fit `T` in another way (a number too big for its field, a number
    /// written as bad text, an array of the wrong length) is
    /// `error.InvalidJson`, with the parser's own name for it in
    /// `c.errorDetail()`. All of these answer 400 by default.
    ///
    /// ```zig
    /// const Input = struct { title: []const u8, body: []const u8 = "" };
    /// const input = try c.bodyJson(Input);
    /// ```
    pub fn bodyJson(self: *Ctx, comptime T: type) !T {
        const raw = self.body orelse return error.BodyEmpty;
        const parsed = std.json.parseFromSlice(T, self.arena, raw, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // What the parser reports about a body by a name of its own
            // already answers 400 (see statusForError).
            error.SyntaxError,
            error.UnexpectedEndOfInput,
            error.UnexpectedToken,
            error.MissingField,
            error.UnknownField,
            error.DuplicateField,
            error.InvalidNumber,
            error.InvalidEnumTag,
            => return err,
            // The rest have names any code may use (Overflow,
            // InvalidCharacter, LengthMismatch...): here they all mean "the
            // body does not fit `T`", which is the client's mistake.
            else => {
                self.setErrorDetail(@errorName(err));
                return error.InvalidJson;
            },
        };
        return parsed.value;
    }

    /// The parts of a `multipart/form-data` body: the fields and the uploaded
    /// files, allocated in `c.arena`. `error.BodyEmpty`,
    /// `error.MissingContentType` or `error.InvalidBoundary` when the request
    /// is not one; `error.InvalidMultipartEncoding`, `error.MissingFieldName`
    /// or `error.BoundaryTooLong` when its body is malformed. All answer 400
    /// by default.
    pub fn parseMultipart(self: *Ctx) !@import("../binding/multipart.zig").MultipartData {
        const body = self.body orelse return error.BodyEmpty;
        const ct = self.header("content-type") orelse return error.MissingContentType;
        const boundary = (@import("../binding/multipart.zig").extractBoundary(ct)) orelse return error.InvalidBoundary;
        return @import("../binding/multipart.zig").parse(self.arena, body, boundary);
    }

    /// The fields of a submitted form as a `T`, whether it came as
    /// `application/x-www-form-urlencoded` or `multipart/form-data`.
    ///
    /// ```zig
    /// const Input = struct { title: []const u8 = "", body: []const u8 = "" };
    /// const input = try c.parseForm(Input);
    /// ```
    ///
    /// A field of `T` is `[]const u8`, `i32`, `i64`, `u32`, `f32`, `f64`,
    /// `bool`, `spider.UploadedFile` (multipart forms), or an optional of
    /// one of them; another type is a compile error. Text is copied into
    /// `c.arena`.
    ///
    /// No field is required. One the form does not send takes the default
    /// declared in `T`; without a default it is null when optional, else
    /// `""` or `0`. A number field left blank counts as not sent. A `bool`
    /// is true for "true", "1" and "on", and false when it is not sent,
    /// whatever its default: a browser sends nothing for an unchecked box.
    /// Check what must be there after parsing.
    ///
    /// A request with no body is a form with no fields (a browser sends
    /// nothing for a form whose only field is an unchecked box): every
    /// field takes its default.
    ///
    /// `error.InvalidNumber` (a 400) when a number field holds text that is
    /// not a number of the field's type ("12,50", "abc", a value too big);
    /// `error.MissingField` when a multipart form lacks a non-optional
    /// `UploadedFile`.
    pub fn parseForm(self: *Ctx, comptime T: type) !T {
        // A form with nothing to send (its only field an unchecked box)
        // comes with an empty body: it is a form with no fields.
        const body = self.body orelse return emptyForm(self.arena, T);
        const ct = self.header("content-type");
        if (ct) |content_type| {
            if (@import("../binding/multipart.zig").extractBoundary(content_type)) |boundary| {
                var mp = try @import("../binding/multipart.zig").parse(self.arena, body, boundary);
                defer mp.deinit();
                return try @import("../binding/form_parser.zig").FormParser.fromMultipartData(&mp, self.arena, T);
            }
        }
        var parser = try @import("../binding/form_parser.zig").FormParser.init(self.arena, body);
        defer parser.deinit();
        return try parser.parse(T);
    }

    fn emptyForm(arena: std.mem.Allocator, comptime T: type) !T {
        var parser = try @import("../binding/form_parser.zig").FormParser.init(arena, null);
        defer parser.deinit();
        return try parser.parse(T);
    }

    /// True for a request htmx made (the `HX-Request` header).
    pub fn isHtmx(self: *Ctx) bool {
        return self.header("HX-Request") != null;
    }

    /// True for a navigation htmx made through `hx-boost` (the `HX-Boosted` header).
    pub fn isBoosted(self: *Ctx) bool {
        return self.header("HX-Boosted") != null;
    }

    /// Raw getter for the `HX-Request-Type` header, introduced in htmx 4.0.
    /// Confirmed values per the official htmx docs: `"partial"` (a fragment
    /// swap) or `"full"` (a full-page request, including boosted navigation
    /// and history restores). Returns `null` on htmx 2.x requests — that
    /// version never sends this header — and on non-htmx requests.
    ///
    /// This is a thin, unopinionated wrapper around `header()`, mirroring
    /// `isHtmx()`/`isBoosted()`. Most call sites should prefer `requestKind()`
    /// below, which already resolves the 2.x/4.0 difference for you.
    pub fn requestType(self: *Ctx) ?[]const u8 {
        return self.header("HX-Request-Type");
    }

    /// Consolidated classification of an htmx request, spanning both the
    /// 2.x header set (`HX-Request`, `HX-Boosted`) and the 4.0 header
    /// (`HX-Request-Type: partial|full`).
    pub const RequestKind = enum {
        /// A fragment/partial swap.
        /// - htmx 4.0: `HX-Request-Type: partial`.
        /// - htmx 2.x: `HX-Request` present and `HX-Boosted` absent.
        fragment,
        /// A boosted navigation (`hx-boost`) — an AJAX request that
        /// represents real navigation, not a UI fragment swap.
        /// - htmx 4.0 and 2.x: `HX-Boosted` present.
        boosted,
        /// A full, non-htmx request — direct navigation, refresh, or a
        /// plain (non-AJAX, non-boosted) link/form submission.
        /// - htmx 4.0: `HX-Request-Type: full`.
        /// - htmx 2.x: none of the htmx headers present.
        full,
    };

    /// Resolves `RequestKind` for the current request, automatically
    /// bridging htmx 2.x and 4.0: it checks `HX-Request-Type` (4.0) first,
    /// and falls back to the `HX-Request`/`HX-Boosted` header pair (2.x)
    /// when that header is absent. There is no `.history_restore` variant —
    /// htmx 4.0 removed the history-restore request case and always issues
    /// a full request for history navigation.
    ///
    /// `isHtmx()` and `isBoosted()` remain fully valid and are unaffected by
    /// this addition — `requestKind()` is a new convenience on top of them,
    /// not a replacement. Existing call sites using `isHtmx()`/`isBoosted()`
    /// keep working exactly as before.
    pub fn requestKind(self: *Ctx) RequestKind {
        if (self.requestType()) |rt| {
            if (std.mem.eql(u8, rt, "partial")) return .fragment;
            return .full;
        }
        if (self.isBoosted()) return .boosted;
        if (self.isHtmx()) return .fragment;
        return .full;
    }

    /// The value of the cookie `name` as the browser sent it, or null. A
    /// cookie written with `.encode = true` is read with `cookieDecoded`.
    pub fn cookie(self: *Ctx, name: []const u8) ?[]const u8 {
        const cookie_header = self.header("Cookie") orelse return null;
        var iter = std.mem.splitScalar(u8, cookie_header, ';');
        while (iter.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " ");
            if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
                const key = std.mem.trim(u8, trimmed[0..eq], " ");
                if (std.mem.eql(u8, key, name)) {
                    return std.mem.trim(u8, trimmed[eq + 1 ..], " ");
                }
            }
        }
        return null;
    }

    /// A cookie written with `.encode = true`, decoded. A value that was
    /// not encoded comes back as it is, unless it contains a `%XX`.
    pub fn cookieDecoded(self: *Ctx, name: []const u8) ?[]const u8 {
        const raw = self.cookie(name) orelse return null;
        const copy = self.arena.dupe(u8, raw) catch return raw;
        return std.Uri.percentDecodeInPlace(copy);
    }

    /// Response options that set one cookie:
    ///
    /// ```zig
    /// return c.redirectWith("/", try c.withCookie("theme", "dark", .{ .max_age = 86400 * 365 }));
    /// ```
    ///
    /// `error.InvalidCookie` for a name or value a cookie cannot hold; text a
    /// person typed needs `.encode = true`.
    pub fn withCookie(self: *Ctx, name: []const u8, value: []const u8, opts: CookieOptions) !ResponseOptions {
        const cookie_str = try self.setCookie(name, value, opts);
        const headers = try self.arena.alloc([2][]const u8, 1);
        headers[0] = .{ "Set-Cookie", cookie_str };
        return ResponseOptions{ .headers = headers };
    }

    /// The Set-Cookie value for `name=value` with `opts`. A name, value or
    /// attribute that could inject another attribute or header (`;`, CR/LF,
    /// control characters; in names also `=`, spaces and separators) is
    /// error.InvalidCookie. Spaces and UTF-8 in values are accepted, as
    /// browsers do.
    pub fn setCookie(
        self: *Ctx,
        name: []const u8,
        value: []const u8,
        opts: CookieOptions,
    ) ![]const u8 {
        if (opts.encode) {
            var plain = opts;
            plain.encode = false;
            return self.setCookie(name, try percentEncode(self.arena, value), plain);
        }
        if (!validCookieName(name) or !validCookieText(value) or !validCookieText(opts.path) or
            !validCookieText(opts.same_site) or (opts.domain != null and !validCookieText(opts.domain.?)))
            return error.InvalidCookie;
        var out: std.ArrayList(u8) = .empty;
        try out.print(self.arena, "{s}={s}; Path={s}", .{ name, value, opts.path });
        if (opts.domain) |d| try out.print(self.arena, "; Domain={s}", .{d});
        if (opts.max_age) |age| try out.print(self.arena, "; Max-Age={d}", .{age});
        try out.print(self.arena, "; SameSite={s}", .{opts.same_site});
        if (opts.http_only) try out.appendSlice(self.arena, "; HttpOnly");
        if (opts.secure) try out.appendSlice(self.arena, "; Secure");
        return out.items;
    }

    /// htmx response headers for `ResponseOptions.headers`, allocated in
    /// `c.arena`:
    ///
    /// ```zig
    /// return c.html(body, .{ .headers = try c.htmx(.{
    ///     .retarget = "#form",
    ///     .reswap = .outerHTML,
    ///     .trigger = try c.hxEvent("spider:toast", .{ .message = "Saved", .type = "success" }),
    /// }) });
    /// ```
    ///
    /// A value containing CR/LF is error.InvalidHeaderValue.
    pub fn htmx(self: *Ctx, h: HtmxHeaders) ![]const [2][]const u8 {
        var out: std.ArrayList([2][]const u8) = .empty;
        const pairs = [_]struct { []const u8, ?[]const u8 }{
            .{ "HX-Trigger", h.trigger },
            .{ "HX-Trigger-After-Swap", h.trigger_after_swap },
            .{ "HX-Trigger-After-Settle", h.trigger_after_settle },
            .{ "HX-Retarget", h.retarget },
            .{ "HX-Reswap", if (h.reswap) |s| @tagName(s) else null },
            .{ "HX-Reselect", h.reselect },
            .{ "HX-Push-Url", h.push_url },
            .{ "HX-Replace-Url", h.replace_url },
            .{ "HX-Redirect", h.redirect },
            .{ "HX-Location", h.location },
            .{ "HX-Refresh", if (h.refresh) "true" else null },
        };
        for (pairs) |p| {
            const v = p[1] orelse continue;
            if (std.mem.indexOfAny(u8, v, "\r\n") != null) return error.InvalidHeaderValue;
            try out.append(self.arena, .{ p[0], v });
        }
        return out.items;
    }

    /// HX-Trigger JSON carrying data: `{"name":<data>}` (non-ASCII escaped,
    /// so it is a valid header value). For `HtmxHeaders.trigger*`.
    pub fn hxEvent(self: *Ctx, name: []const u8, data: anytype) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .escape_unicode = true } };
        try js.beginObject();
        try js.objectField(name);
        try js.write(data);
        try js.endObject();
        return out.written();
    }

    /// The Set-Cookie value that removes `name`: empty value, Max-Age=0.
    /// Pass the same path/domain it was set with, or the browser keeps it.
    pub fn deleteCookie(self: *Ctx, name: []const u8, opts: CookieOptions) ![]const u8 {
        var o = opts;
        o.max_age = 0;
        return self.setCookie(name, "", o);
    }

    /// The query string value of `name` exactly as it came in the URL: NOT
    /// percent-decoded (`?q=Zo%C3%AB+Smith` gives "Zo%C3%AB+Smith"). For
    /// text a user typed (a search box, a name) use `queryDecoded`. Null
    /// when the name is not there or has no `=`; when it is repeated, the
    /// first one.
    pub fn query(self: *Ctx, name: []const u8) ?[]const u8 {
        return queryValue(self.request.head.target, name);
    }

    /// The query string value of `name`, decoded once like a form field:
    /// `+` → space, `%2B` → "+", `%C3%AB` → "ë"; an invalid escape is kept as
    /// typed. Don't decode the result again (a literal "%2F" would become
    /// "/"). Allocated in the request arena; on allocation failure the raw
    /// value is returned.
    pub fn queryDecoded(self: *Ctx, name: []const u8) ?[]const u8 {
        const raw = self.query(name) orelse return null;
        return decodeFormValue(self.arena, raw) catch raw;
    }

    /// The value of a request header, or null. The name is matched without
    /// regard to case: `c.header("content-type")`. A header the client sent
    /// on several lines is one value, the lines joined with ", " in the
    /// order received (`Cookie` with "; ").
    pub fn header(self: *Ctx, name: []const u8) ?[]const u8 {
        var iter = self._headers.iterator();
        while (iter.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) {
                return entry.value_ptr.*;
            }
        }
        return null;
    }

    // internal: the connection's socket, for a handler that speaks on it
    // itself (SSE, WebSocket, a stream route). On a server that lends it
    // only when asked, this takes the connection over: no HTTP response
    // goes out for this request afterwards.
    pub fn rawStream(self: *Ctx) !std.Io.net.Stream {
        self.streamStarted();
        if (self._take_over) |take_over| {
            self._stream = try take_over.take(take_over.context);
            self._take_over = null;
        }
        return self._stream;
    }

    // internal: a stream (SSE, WebSocket) lasts as long as its client
    // stays: it stops counting among the requests in flight
    // (Config.max_in_flight) once it starts.
    pub fn streamStarted(self: *Ctx) void {
        if (self._slot) |slot| slot.leave();
    }

    /// The immediate TCP peer's address (no port), allocated in `arena`.
    /// Null only when that allocation fails.
    ///
    /// Behind a reverse proxy, this is the proxy's address, not the
    /// original client's — use `clientIp()` with `Config.trusted_proxies`
    /// in that case (not the raw X-Forwarded-For, which clients can forge).
    /// This exists for the direct-connection case (no proxy
    /// in front, e.g. local dev or a LAN device hitting the server
    /// directly), where no proxy ever adds that header, and callers would
    /// otherwise have no way to identify who connected.
    pub fn peerAddress(self: *Ctx) ?[]const u8 {
        return switch (self._stream.socket.address) {
            .ip4 => |a| std.fmt.allocPrint(
                self.arena,
                "{d}.{d}.{d}.{d}",
                .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] },
            ) catch null,
            .ip6 => |a| std.fmt.allocPrint(
                self.arena,
                "{f}",
                .{std.Io.net.Ip6Address.Unresolved{ .bytes = a.bytes, .interface_name = null }},
            ) catch null,
        };
    }

    /// The client's address: the TCP peer, or — when the peer is one of
    /// `Config.trusted_proxies` — the first untrusted address in
    /// X-Forwarded-For (right to left). Use this for logs, audit and rate
    /// limits; a client can write X-Forwarded-For itself, so reading the
    /// header directly lets anyone pick their own address. Null when the
    /// address is unknown: no peer, or an entry the walk reaches is not an
    /// address (then it is not the proxy's address either).
    pub fn clientIp(self: *Ctx) ?[]const u8 {
        return @import("client_ip.zig").resolve(self.peerAddress(), self.header("X-Forwarded-For"), self._trusted_proxies);
    }

    /// A redirect that also sends headers or cookies:
    ///
    /// ```zig
    /// return c.redirectWith("/posts", try c.withCookie("author", name, .{ .encode = true }));
    /// ```
    ///
    /// Answers 303 See Other, the status for "saved, now GET this page";
    /// `.status` set to another 3xx is kept. Control characters (a line
    /// break included), DEL and non-ASCII bytes in `url` are percent-encoded,
    /// so a target that came from the client cannot add a header; `%XX`
    /// already in it is kept.
    pub fn redirectWith(self: *Ctx, url: []const u8, opts_in: ResponseOptions) !Response {
        const opts = try self.owned(opts_in);
        const hdrs = try self.arena.alloc([2][]const u8, opts.headers.len + 1);
        hdrs[0] = .{ "Location", try self.locationOf(url) };
        @memcpy(hdrs[1..], opts.headers);
        const code = @backingInt(opts.status);
        return Response{
            .status = if (code >= 300 and code < 400) opts.status else .see_other,
            .body = null,
            .content_type = "text/plain",
            .headers = hdrs,
            .cookies = opts.cookies,
        };
    }

    /// Where to go after a form, whoever posted it. A form htmx posted gets
    /// the address in an `HX-Redirect` header (with a 200): a 3xx there is
    /// followed by the browser itself, and htmx receives the next page as
    /// the content to swap into the form's target. Any other request gets
    /// a 303 See Other. Works with htmx 2 and htmx 4.
    ///
    /// ```zig
    /// const id = try repository.create(c.arena, input);
    /// return c.htmxRedirect(try std.fmt.allocPrint(c.arena, "/posts/{d}", .{id}));
    /// ```
    ///
    /// error.InvalidHeaderValue for a `url` with a line break.
    pub fn htmxRedirect(self: *Ctx, url: []const u8) !Response {
        if (!self.isHtmx()) return self.redirectWith(url, .{});
        return Response{ .status = .ok, .body = null, .content_type = "text/plain", .headers = try self.htmx(.{ .redirect = url }) };
    }

    /// A 302 redirect to `url`. After a form was saved, `redirectWith` is the
    /// better one: it answers 303, and can set a cookie; `htmxRedirect` is
    /// the one for a form that htmx may have posted. `url` is encoded as in
    /// `redirectWith`.
    pub fn redirect(self: *Ctx, url: []const u8) !Response {
        const hdrs = try self.arena.alloc([2][]const u8, 1);
        hdrs[0] = .{ "Location", try self.locationOf(url) };
        return Response{
            .status = .found,
            .body = null,
            .content_type = "text/plain",
            .headers = hdrs,
        };
    }

    // internal: `opts` with its headers and cookies lists copied into the
    // arena. A handler may build them as `&.{.{ "X-Id", value }}` with a
    // runtime value: that array lives on its stack, gone before the
    // response is sent.
    fn owned(self: *Ctx, opts: ResponseOptions) !ResponseOptions {
        var o = opts;
        if (opts.headers.len > 0) o.headers = try self.arena.dupe([2][]const u8, opts.headers);
        if (opts.cookies.len > 0) o.cookies = try self.arena.dupe([2][]const u8, opts.cookies);
        return o;
    }

    // internal: a Location value for `url`: control bytes, DEL and non-ASCII
    // as %XX, the rest as it is (the same set a URL may not carry raw).
    fn locationOf(self: *Ctx, url: []const u8) ![]const u8 {
        const unsafe = struct {
            fn is(b: u8) bool {
                return b < 0x20 or b >= 0x7f;
            }
        }.is;
        var n: usize = 0;
        for (url) |b| n += @intFromBool(unsafe(b));
        if (n == 0) return url;
        const out = try self.arena.alloc(u8, url.len + 2 * n);
        var i: usize = 0;
        for (url) |b| {
            if (unsafe(b)) {
                out[i] = '%';
                out[i + 1] = "0123456789ABCDEF"[b >> 4];
                out[i + 2] = "0123456789ABCDEF"[b & 0xf];
                i += 3;
            } else {
                out[i] = b;
                i += 1;
            }
        }
        return out;
    }

    // internal: the hub of the WebSocket route at `path`, for spider.WsHub
    // (core/handler.zig). Null when no WebSocket route has that path.
    pub fn hubOfWsRoute(self: *Ctx, path: []const u8) ?*Hub {
        for (self._ws_route_hubs) |rh| {
            if (std.mem.eql(u8, rh.path, path)) return rh.hub;
        }
        return null;
    }

    /// The hub of the WebSocket route this request is on, for a middleware
    /// of that route. Only a request to a WebSocket route (`Server.ws`) has
    /// one: called from any other handler it panics. An ordinary handler
    /// takes a route's hub as a parameter instead, `spider.WsHub("/chat")`,
    /// which `listen()` checks before the first request.
    pub fn wsHub(self: *Ctx) *Hub {
        return self._ws_hub orelse @panic("wsHub: no hub attached — use server.ws()");
    }

    /// The hub of the app's SSE streams, to publish events from a handler:
    /// `c.sseHub().emit("post_created", .{ .id = id })`. Panics when the app
    /// has no SSE hub: the server creates it for the first SSE route
    /// (`Server.sse`, `Group.sse`), `sseInterval`, `sseHeartbeat`, `sseSweep`
    /// or feature job.
    pub fn sseHub(self: *Ctx) *Hub {
        return self._sse_hub orelse @panic("sseHub: no SSE hub — use server.sse()");
    }

    /// The id of the first organization where the user holds `role`, or
    /// null.
    pub fn getOrgByRole(self: *Ctx, role: []const u8) ?[]const u8 {
        const count_str = self.params.get("_auth_orgs_count") orelse return null;
        const count = std.fmt.parseInt(usize, count_str, 10) catch return null;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const role_key = std.fmt.allocPrint(self.arena, "_auth_org_{d}_role", .{i}) catch return null;
            const r = self.params.get(role_key) orelse continue;
            if (std.mem.eql(u8, r, role)) {
                const id_key = std.fmt.allocPrint(self.arena, "_auth_org_{d}_id", .{i}) catch return null;
                return self.params.get(id_key);
            }
        }
        return null;
    }

    /// True when the user holds `role` in any of their organizations.
    /// `hasActiveOrgRole` looks at the selected one only.
    pub fn hasOrgRole(self: *Ctx, role: []const u8) bool {
        const count_str = self.params.get("_auth_orgs_count") orelse return false;
        const count = std.fmt.parseInt(usize, count_str, 10) catch return false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const key = std.fmt.allocPrint(self.arena, "_auth_org_{d}_role", .{i}) catch return false;
            const r = self.params.get(key) orelse continue;
            if (std.mem.eql(u8, r, role)) return true;
        }
        return false;
    }

    /// Org the current request acts on, when one was selected — by the auth
    /// provider (`active_org_cookie`) or by an app middleware via
    /// `setActiveOrg`. Null means "no selection", not "no orgs".
    pub fn activeOrgId(self: *Ctx) ?[]const u8 {
        return self.params.get("_auth_active_org");
    }

    /// Marks `org_id` as the org this request acts on. `requireOrgRoles` and
    /// `hasActiveOrgRole` then only accept roles held in THIS org. Setting an
    /// org the user isn't a member of is allowed and simply grants no org role.
    pub fn setActiveOrg(self: *Ctx, org_id: []const u8) !void {
        try self.params.put(self.arena, "_auth_active_org", try self.arena.dupe(u8, org_id));
    }

    /// True when `org_id` is one of the user's organizations: the ones the
    /// auth provider read from the token, or the app added with `addOrgRole`.
    pub fn isOrgMember(self: *Ctx, org_id: []const u8) bool {
        const count_str = self.params.get("_auth_orgs_count") orelse return false;
        const count = std.fmt.parseInt(usize, count_str, 10) catch return false;
        var key_buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const key = std.fmt.bufPrint(&key_buf, "_auth_org_{d}_id", .{i}) catch return false;
            const id = self.params.get(key) orelse continue;
            if (std.mem.eql(u8, id, org_id)) return true;
        }
        return false;
    }

    /// True when the user holds `role` in the active org. With no active org
    /// selected, falls back to "in any of the user's orgs" (same as hasOrgRole).
    pub fn hasActiveOrgRole(self: *Ctx, role: []const u8) bool {
        return self.orgRoleIn(&.{role}, self.activeOrgId());
    }

    /// Shared by hasActiveOrgRole and rbac.requireOrgRoles: does any
    /// `_auth_org_{i}` entry (restricted to `org_filter` when non-null) carry
    /// one of `wanted`?
    pub fn orgRoleIn(self: *Ctx, wanted: []const []const u8, org_filter: ?[]const u8) bool {
        const count_str = self.params.get("_auth_orgs_count") orelse return false;
        const count = std.fmt.parseInt(usize, count_str, 10) catch return false;
        var key_buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (org_filter) |want| {
                const id_key = std.fmt.bufPrint(&key_buf, "_auth_org_{d}_id", .{i}) catch return false;
                const id = self.params.get(id_key) orelse continue;
                if (!std.mem.eql(u8, id, want)) continue;
            }
            const role_key = std.fmt.bufPrint(&key_buf, "_auth_org_{d}_role", .{i}) catch return false;
            const r = self.params.get(role_key) orelse continue;
            for (wanted) |want_role| {
                if (std.mem.eql(u8, r, want_role)) return true;
            }
        }
        return false;
    }

    /// True when the user holds `role` (a role of the account, not of an
    /// organization): what `.roles` on a route checks.
    pub fn hasRole(self: *Ctx, role: []const u8) bool {
        const count_str = self.params.get("_auth_roles_count") orelse return false;
        const count = std.fmt.parseInt(usize, count_str, 10) catch return false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const key = std.fmt.allocPrint(self.arena, "_auth_role_{d}", .{i}) catch return false;
            const r = self.params.get(key) orelse continue;
            if (std.mem.eql(u8, r, role)) return true;
        }
        return false;
    }

    // --- Identity: who the request is from, and what it may do ------------
    //
    // Auth providers fill these (jwks/keycloak/clerk from the token, the
    // HS256 `auth` middleware its user id); an app whose users or roles live
    // elsewhere (its database, a session, another IdP) fills them from its
    // own middleware, registered after the auth one. `.authenticated`,
    // `.roles`, `.org_roles` and policies read them the same way whatever
    // the source.

    /// Who a request is from, for `setUser`.
    pub const User = struct {
        id: []const u8,
        email: ?[]const u8 = null,
        name: ?[]const u8 = null,
    };

    /// Marks the request as coming from `user` (what `.authenticated` checks).
    pub fn setUser(self: *Ctx, user: User) !void {
        try self.params.put(self.arena, "_auth_sub", try self.arena.dupe(u8, user.id));
        if (user.email) |e| try self.params.put(self.arena, "_auth_email", try self.arena.dupe(u8, e));
        if (user.name) |n| try self.params.put(self.arena, "_auth_name", try self.arena.dupe(u8, n));
    }

    /// The logged-in user's id: what `setUser` stored (the token's subject
    /// for jwks/keycloak/clerk, the session's user for `spider.session`), or
    /// the HS256 `auth` middleware's user id. Null for an anonymous request.
    pub fn userId(self: *Ctx) ?[]const u8 {
        return self.params.get("_auth_sub") orelse self.params.get("_user_id");
    }

    /// Grants the user a role (what `.roles` and `hasRole` check).
    pub fn addRole(self: *Ctx, role: []const u8) !void {
        const n = self.authCount("_auth_roles_count");
        try self.params.put(self.arena, try std.fmt.allocPrint(self.arena, "_auth_role_{d}", .{n}), try self.arena.dupe(u8, role));
        try self.params.put(self.arena, "_auth_roles_count", try std.fmt.allocPrint(self.arena, "{d}", .{n + 1}));
    }

    /// Replaces the user's roles (e.g. the token's) with `list`.
    pub fn setRoles(self: *Ctx, list: []const []const u8) !void {
        try self.params.put(self.arena, "_auth_roles_count", "0");
        for (list) |r| try self.addRole(r);
    }

    /// The user's roles, in the order they were granted.
    pub fn roles(self: *Ctx) ![]const []const u8 {
        const n = self.authCount("_auth_roles_count");
        var out: std.ArrayList([]const u8) = .empty;
        for (0..n) |i| {
            const r = self.params.get(try std.fmt.allocPrint(self.arena, "_auth_role_{d}", .{i})) orelse continue;
            try out.append(self.arena, r);
        }
        return out.items;
    }

    /// One role of the user inside one organization, for `addOrgRole`.
    pub const OrgRole = struct {
        org_id: []const u8,
        org_name: []const u8 = "",
        role: []const u8,
    };

    /// Grants the user a role inside an organization (what `.org_roles`,
    /// `isOrgMember` and `hasActiveOrgRole` check). One call per role.
    pub fn addOrgRole(self: *Ctx, r: OrgRole) !void {
        const n = self.authCount("_auth_orgs_count");
        const a = self.arena;
        try self.params.put(a, try std.fmt.allocPrint(a, "_auth_org_{d}_id", .{n}), try a.dupe(u8, r.org_id));
        try self.params.put(a, try std.fmt.allocPrint(a, "_auth_org_{d}_name", .{n}), try a.dupe(u8, r.org_name));
        try self.params.put(a, try std.fmt.allocPrint(a, "_auth_org_{d}_role", .{n}), try a.dupe(u8, r.role));
        try self.params.put(a, "_auth_orgs_count", try std.fmt.allocPrint(a, "{d}", .{n + 1}));
    }

    /// The resource the route's `spider.resourcePolicy` loaded and allowed,
    /// when it is a `T` (handlers can also take `spider.Loaded(T)`). Null
    /// when the route has none, or it is of another type.
    pub fn loaded(self: *Ctx, comptime T: type) ?*T {
        if (self._loaded_type != typeMarker(T)) return null;
        return @ptrCast(@alignCast(self._loaded.?));
    }

    /// Hands `value` (allocated for the request, e.g. in `arena`) on to the
    /// handler as `loaded(T)`. resourcePolicy calls it; so can an app's own
    /// middleware that loads what a route works on.
    pub fn setLoaded(self: *Ctx, comptime T: type, value: *T) void {
        self._loaded = value;
        self._loaded_type = typeMarker(T);
    }

    fn authCount(self: *Ctx, key: []const u8) usize {
        return std.fmt.parseInt(usize, self.params.get(key) orelse return 0, 10) catch 0;
    }

    /// The matched route's declarations (see routing/route_config.zig).
    pub fn route(self: *const Ctx) RouteMeta {
        return self._route;
    }

    /// False for a request no route matched: it is on its way to a 404, and
    /// `route()` is then an empty config. A middleware that guards routes
    /// lets such a request through.
    pub fn hasRoute(self: *const Ctx) bool {
        return !self._no_route;
    }

    /// The target of the request as it was sent: the path and, when there is
    /// one, the query string (`/posts?q=zig`).
    pub fn getPath(self: *Ctx) []const u8 {
        return self.request.head.target;
    }

    /// The request method in capitals: "GET", "POST", ...
    pub fn getMethod(self: *Ctx) []const u8 {
        return @tagName(self.request.head.method);
    }
};

/// Default HTTP status for an error returned by a handler, middleware or
/// extractor. Used when the app has no `onError`, and exposed so an app's
/// own handler can fall back to it for errors it doesn't special-case.
///
/// - 404: `error.NotFound`; `error.InvalidPathParam` (a path segment that
///   is not a value of its `spider.Path` type).
/// - 403: `error.Forbidden`.
/// - 401: `error.Unauthorized`; a token that fails verification
///   (`error.Expired`, `error.InvalidSignature`, `error.InvalidFormat`);
///   `error.OAuthCodeRejected`.
/// - 400: `error.BadRequest`; input that cannot be bound
///   (`error.BodyEmpty`,
///   `error.BodyUnreadable`, `error.MissingField`, `error.MissingFieldName`,
///   `error.MissingContentType`, `error.InvalidBoundary`,
///   `error.BoundaryTooLong`, `error.InvalidMultipartEncoding`, and the JSON
///   errors `error.SyntaxError`, `error.UnexpectedEndOfInput`,
///   `error.UnexpectedToken`, `error.UnknownField`, `error.DuplicateField`,
///   `error.InvalidNumber`, `error.InvalidEnumTag`);
///   `error.OAuthStateMismatch`, `error.OAuthCodeMissing`; and the Postgres
///   errors about a value (`error.InvalidTextRepresentation`,
///   `error.InvalidUUID`, `error.StringDataRightTruncation`,
///   `error.NumericValueOutOfRange`, `error.InvalidDatetimeFormat`,
///   `error.DatetimeFieldOverflow`, `error.NotNullViolation`,
///   `error.CheckViolation`).
/// - 409: `error.UniqueViolation`, `error.ForeignKeyViolation`,
///   `error.ExclusionViolation`.
/// - 413: `error.PayloadTooLarge`.
/// - 422: `error.RaisedException` (a RAISE in a trigger or a function).
/// - 502: `error.OAuthProfileFailed`.
/// - 503: `error.SerializationFailure`, `error.DeadlockDetected`,
///   `error.LockNotAvailable`, `error.QueryCanceled`, `error.QueueTimeout`
///   and `error.PoolExhausted` (no free database connection in time).
/// - 500: every other error, `error.MissingPathParam` among them (a
///   `spider.Path` the route does not capture: the app's bug, refused when
///   the route is registered).
pub fn statusForError(err: anyerror) std.http.Status {
    return switch (err) {
        // A path segment that is not a value of its spider.Path type
        // (`/books/banana` for an integer id) names no resource: 404.
        error.NotFound, error.InvalidPathParam => .not_found,
        error.Forbidden => .forbidden,
        error.Unauthorized => .unauthorized,
        // A token that fails verification (spider.auth.jwtVerify, JWKS):
        // the caller isn't authenticated, the server isn't broken.
        error.Expired, error.InvalidSignature, error.InvalidFormat => .unauthorized,
        // Client input: path/form/multipart/JSON that can't be bound, or that
        // app code rejected itself (error.BadRequest + c.setErrorDetail).
        error.BadRequest,
        error.BodyEmpty,
        error.BodyUnreadable,
        error.MissingField,
        error.MissingFieldName,
        error.MissingContentType,
        error.InvalidBoundary,
        error.BoundaryTooLong,
        error.InvalidMultipartEncoding,
        error.SyntaxError,
        error.UnexpectedEndOfInput,
        error.UnexpectedToken,
        error.UnknownField,
        error.DuplicateField,
        error.InvalidNumber,
        error.InvalidEnumTag,
        error.InvalidJson,
        => .bad_request,
        // A sign-in through a provider (spider.google): a callback that
        // is not this browser's or has no code is the client's; a code the
        // provider refuses leaves the visitor signed out; a provider that
        // then fails is a bad gateway.
        error.OAuthStateMismatch, error.OAuthCodeMissing => .bad_request,
        error.OAuthCodeRejected => .unauthorized,
        error.OAuthProfileFailed => .bad_gateway,
        error.PayloadTooLarge => .payload_too_large,
        // Postgres (spider.pg typed errors). Input-shaped failures are the
        // client's; conflicts are 409; transient contention is 503 (retrying
        // helps); a trigger/plpgsql RAISE is a business rule (422).
        error.UniqueViolation,
        error.ForeignKeyViolation,
        error.ExclusionViolation,
        => .conflict,
        error.InvalidTextRepresentation,
        error.InvalidUUID,
        error.StringDataRightTruncation,
        error.NumericValueOutOfRange,
        error.InvalidDatetimeFormat,
        error.DatetimeFieldOverflow,
        error.NotNullViolation,
        error.CheckViolation,
        => .bad_request,
        error.RaisedException => .unprocessable_entity,
        error.SerializationFailure,
        error.DeadlockDetected,
        error.LockNotAvailable,
        error.QueryCanceled,
        // The database is not keeping up, or not reachable at all: the
        // pool gave no connection in time.
        error.QueueTimeout,
        error.PoolExhausted,
        => .service_unavailable,
        else => .internal_server_error,
    };
}

/// A distinct address per type (a variable declared inside a generic
/// instantiation exists once per `T`).
fn typeMarker(comptime T: type) *const anyopaque {
    const S = struct {
        const Of = T;
        var marker: u8 = 0;
    };
    return &S.marker;
}

/// Raw value of `name` in a request target's query string (first match;
/// a key without `=` has no value).
fn queryValue(target: []const u8, name: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var iter = std.mem.splitScalar(u8, target[start + 1 ..], '&');
    while (iter.next()) |pair| {
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
        }
    }
    return null;
}

fn decodeFormValue(alc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    return @import("../binding/form.zig").urlDecode(alc, raw);
}

test "queryValue/decodeFormValue: lookup is raw, decoding follows form rules and happens once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target = "/s?page=2&q=ZZ+Test%2B1&flag&name=Zo%C3%AB&bad=100%";
    try std.testing.expectEqualStrings("2", queryValue(target, "page").?);
    try std.testing.expectEqualStrings("ZZ+Test%2B1", queryValue(target, "q").?);
    try std.testing.expect(queryValue(target, "flag") == null);
    try std.testing.expect(queryValue(target, "missing") == null);
    try std.testing.expect(queryValue("/s", "q") == null);
    try std.testing.expectEqualStrings("ZZ Test+1", try decodeFormValue(a, queryValue(target, "q").?));
    try std.testing.expectEqualStrings("Zo\u{eb}", try decodeFormValue(a, queryValue(target, "name").?));
    try std.testing.expectEqualStrings("100%", try decodeFormValue(a, queryValue(target, "bad").?));
    // Once: an encoded percent stays encoded.
    try std.testing.expectEqualStrings("%2F", try decodeFormValue(a, "%252F"));
}

test "typeMarker: one per type" {
    try std.testing.expect(typeMarker(u8) == typeMarker(u8));
    try std.testing.expect(typeMarker(u8) != typeMarker(u16));
    try std.testing.expect(typeMarker(struct { a: u8 }) != typeMarker(struct { a: u8 }));
}

/// Percent-encodes everything but letters, digits and `-_.~`.
fn percentEncode(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-_.~", byte) != null) {
            try out.append(arena, byte);
        } else {
            try out.print(arena, "%{X:0>2}", .{byte});
        }
    }
    return out.items;
}

fn validCookieText(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == ';') return false;
    }
    return true;
}

fn validCookieName(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch <= 0x20 or ch >= 0x7f) return false;
        if (std.mem.indexOfScalar(u8, "()<>@,;:\\\"/[]?={}", ch) != null) return false;
    }
    return true;
}
