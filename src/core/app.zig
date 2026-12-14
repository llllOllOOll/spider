//! The server: `spider.app(.{})` builds one, the route methods fill it, and
//! `listen()` runs it. Also here: the request lifecycle (handleConnection),
//! the accept loops of both io backends, and the route listing.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const build_options = @import("spider_build_options");
const env = @import("../internal/env.zig");
const static_mod = @import("../modules/static.zig");
/// Where static files are served from; see `Server.staticDir`.
pub const StaticConfig = static_mod.StaticConfig;
// internal: the shape of the RBAC part of a route config.
pub const RouteConfig = struct {
    roles: []const []const u8 = &.{},
    org_roles: []const []const u8 = &.{},
};

const ctx_mod = @import("context.zig");
const Ctx = ctx_mod.Ctx;
const Response = ctx_mod.Response;
const MiddlewareFn = ctx_mod.MiddlewareFn;
const ErrorHandler = ctx_mod.ErrorHandler;
const ViewsConfig = ctx_mod.ViewsConfig;
const Database = @import("database.zig").Database;
const Router = @import("../routing/router.zig").Router;
const auth_marker = @import("../modules/auth_marker.zig");
const Handler = @import("../routing/router.zig").Handler;
const Route = @import("../routing/router.zig").Route;
const RouteMeta = @import("../routing/router.zig").RouteMeta;
const Group = @import("../routing/group.zig").Group;
const Config = @import("../internal/config.zig").Config;
const Env = @import("../internal/config.zig").Env;
const default_config = @import("../internal/config.zig").default;
const views_mod = @import("../render/views.zig");
const dev_reload = @import("../modules/dev_reload.zig");
const assets_mod = @import("../render/assets.zig");
const listen_port = @import("listen_port.zig");
const module_mod = @import("module.zig");
const migration_mod = @import("migration.zig");
const health_mod = @import("../modules/health.zig");
const Hub = @import("../ws/hub.zig").Hub;
const Ws = @import("../ws/ws.zig").Ws;
const sse_mod = @import("../ws/sse.zig");
const stream_mod = @import("../ws/stream.zig");
const Sse = sse_mod.Sse;
const Stream = stream_mod.Stream;
const websocket = @import("../ws/websocket.zig");
const dragonfly_server = @import("dragonfly_server.zig");
const cancel_signal = @import("cancel_signal.zig");
const Watchdog = @import("watchdog.zig").Watchdog;
const timed_stream = @import("timed_stream.zig");
const TimedReader = timed_stream.TimedReader;
const TimedWriter = timed_stream.TimedWriter;
const ArenaRecycler = @import("arena_recycler.zig").ArenaRecycler;
const admission_mod = @import("admission.zig");
const Admission = admission_mod.Admission;
const handler_mod = @import("handler.zig");
const route_config = @import("../routing/route_config.zig");
const origin_mod = @import("origin.zig");
const usesExtractors = handler_mod.usesExtractors;
const buildAutoWrapper = handler_mod.buildAutoWrapper;
const watchdog_mod = @import("watchdog.zig");
const rbac = @import("../modules/rbac.zig");

const WsRouteHub = ctx_mod.WsRouteHub;

/// Whether the request `path` is the WebSocket route `pattern`: segment by
/// segment, a `:name` segment matching any one.
fn wsPathMatches(pattern: []const u8, path: []const u8) bool {
    var want = std.mem.tokenizeScalar(u8, pattern, '/');
    var got = std.mem.tokenizeScalar(u8, path, '/');
    while (want.next()) |segment| {
        const actual = got.next() orelse return false;
        if (segment[0] != ':' and !std.mem.eql(u8, segment, actual)) return false;
    }
    return got.next() == null;
}

test "wsPathMatches: the same path, a :name standing for any segment" {
    try std.testing.expect(wsPathMatches("/chat", "/chat"));
    try std.testing.expect(wsPathMatches("/chat", "/chat/"));
    try std.testing.expect(!wsPathMatches("/chat", "/open"));
    try std.testing.expect(!wsPathMatches("/chat", "/chat/7"));
    try std.testing.expect(wsPathMatches("/rooms/:id", "/rooms/7"));
    try std.testing.expect(!wsPathMatches("/rooms/:id", "/rooms"));
    try std.testing.expect(!wsPathMatches("/rooms/:id/live", "/rooms/7/dead"));
}

fn nextFn(c: *Ctx) anyerror!Response {
    if (c._chain_mws.len == 0) {
        return c._chain_handler.?(c);
    }
    const m = c._chain_mws[0];
    c._chain_mws = c._chain_mws[1..];
    return m(c, nextFn);
}

fn runChain(c: *Ctx, middlewares: []const MiddlewareFn, handler: Handler) anyerror!Response {
    c._chain_mws = middlewares;
    c._chain_handler = handler;
    return nextFn(c);
}

const PathMiddlewareEntry = struct {
    path: []const u8,
    middleware: MiddlewareFn,
};

/// Whether a `useAt` path covers a request path: the path itself and
/// whatever is under it. "/admin", "/admin/" and "/admin/*" are the same
/// and cover "/admin" and "/admin/users", not "/administrators". The match
/// is by whole segments: comparing the text alone let a guard on "/admin"
/// run for "/administrators", and one on "/admin/*" miss "/admin" itself.
fn pathCovers(pattern: []const u8, request_path: []const u8) bool {
    var base = pattern;
    if (std.mem.endsWith(u8, base, "*")) base = base[0 .. base.len - 1];
    base = std.mem.trimEnd(u8, base, "/");
    const path = if (std.mem.indexOfScalar(u8, request_path, '?')) |q| request_path[0..q] else request_path;
    if (base.len == 0) return true; // "/", "/*": everything
    if (!std.mem.startsWith(u8, path, base)) return false;
    return path.len == base.len or path[base.len] == '/';
}

/// The middlewares of one request, in the order they run: the global ones,
/// the ones whose path covers the request, the route's own.
fn collectMiddlewares(
    arena: std.mem.Allocator,
    global_middlewares: []const MiddlewareFn,
    path_middlewares: []const PathMiddlewareEntry,
    path: []const u8,
    route_middlewares: []const MiddlewareFn,
) ![]const MiddlewareFn {
    var list: std.ArrayList(MiddlewareFn) = .empty;
    try list.ensureTotalCapacity(arena, global_middlewares.len + path_middlewares.len + route_middlewares.len);
    list.appendSliceAssumeCapacity(global_middlewares);
    for (path_middlewares) |entry| {
        if (pathCovers(entry.path, path)) list.appendAssumeCapacity(entry.middleware);
    }
    list.appendSliceAssumeCapacity(route_middlewares);
    return list.items;
}

const WorkerCtx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    listener: *Io.net.Server,
    router: *Router,
    static_config: StaticConfig,
    views_index: ?*const views_mod.ViewsIndex,
    config: Config,
    error_handler: ?ErrorHandler,
    _db: ?*const Database,
    decorations: ?*const anyopaque,
    ws_route_hubs: []const WsRouteHub,
    sse_hub: ?*Hub,
    global_middlewares: []const MiddlewareFn,
    path_middlewares: []const PathMiddlewareEntry,
    watchdog: *Watchdog,
    arenas: *ArenaRecycler,
    admission: *Admission,
};

const ConnCtx = struct {
    stream: Io.net.Stream,
    io: Io,
    gpa: std.mem.Allocator,
    router: *Router,
    static_config: StaticConfig,
    views_index: ?*const views_mod.ViewsIndex,
    config: Config,
    error_handler: ?ErrorHandler,
    _db: ?*const Database,
    decorations: ?*const anyopaque,
    ws_route_hubs: []const WsRouteHub,
    sse_hub: ?*Hub,
    global_middlewares: []const MiddlewareFn,
    path_middlewares: []const PathMiddlewareEntry,
    watchdog: *Watchdog,
    arenas: *ArenaRecycler,
    admission: *Admission,
};

/// When a refused connection was last logged (awake clock, seconds): one
/// line a second at most, however many are refused.
var refused_logged_at: std.atomic.Value(i64) = .init(0);

fn logRefusedConnection(io: Io, err: anyerror) void {
    const now: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_s));
    const last = refused_logged_at.load(.monotonic);
    if (now == last or refused_logged_at.cmpxchgStrong(last, now, .monotonic, .monotonic) != null) return;
    if (err == error.ConcurrencyUnavailable) {
        std.log.warn("overload: closing new connections, every thread is busy (max_threads)", .{});
    } else {
        std.log.err("worker concurrent error: {s}", .{@errorName(err)});
    }
}

fn workerLoop(wctx: WorkerCtx) void {
    var group: std.Io.Group = .init;
    var failures: u32 = 0;

    while (true) {
        const stream = wctx.listener.accept(wctx.io) catch |err| switch (err) {
            // Shutdown: the only way out. Any other accept error leaves the
            // listener usable, and leaving the loop used to stop the server
            // for good while the process stayed up (one EMFILE burst was
            // enough on zio, which has a single accept loop).
            error.Canceled, error.SocketNotListening => break,
            error.ConnectionAborted, error.WouldBlock => continue,
            else => {
                failures += 1;
                if (failures == 1 or failures % 100 == 0) {
                    std.log.warn("accept failed ({s}, {d} in a row); still serving, retrying", .{ @errorName(err), failures });
                }
                // Out of descriptors/memory tends to last a moment: back off
                // (10 ms doubling to 1 s) instead of spinning on it, while the
                // connection deadlines free descriptors.
                const backoff_ms: i64 = @min(1000, @as(i64, 10) << @intCast(@min(failures - 1, 7)));
                std.Io.sleep(wctx.io, .fromMilliseconds(backoff_ms), .awake) catch break;
                continue;
            },
        };
        if (failures > 0) {
            std.log.info("accept recovered after {d} failed attempts", .{failures});
            failures = 0;
        }

        group.concurrent(wctx.io, handleConnection, .{ConnCtx{
            .stream = stream,
            .io = wctx.io,
            .gpa = wctx.gpa,
            .router = wctx.router,
            .static_config = wctx.static_config,
            .views_index = wctx.views_index,
            .config = wctx.config,
            .error_handler = wctx.error_handler,
            ._db = wctx._db,
            .decorations = wctx.decorations,
            .ws_route_hubs = wctx.ws_route_hubs,
            .sse_hub = wctx.sse_hub,
            .global_middlewares = wctx.global_middlewares,
            .path_middlewares = wctx.path_middlewares,
            .watchdog = wctx.watchdog,
            .arenas = wctx.arenas,
            .admission = wctx.admission,
        }}) catch |err| {
            // At Config.max_threads (threaded backend) the connection is
            // closed: the server keeps its memory bounded.
            logRefusedConnection(wctx.io, err);
            stream.close(wctx.io);
        };
    }

    group.await(wctx.io) catch {}; // canceled at shutdown: nothing left to report
}

const Expectation = enum { none, @"continue", unknown };

/// What the request's Expect header asks for (RFC 9110, 10.1.1), taken off
/// the head: std.http asserts that it was handled before the body is read,
/// and its respond() fails on a value it does not know. Must run before
/// anything reads the body or responds. An HTTP/1.0 client's is ignored.
fn takeExpectation(head: *std.http.Server.Request.Head) Expectation {
    const value = head.expect orelse return .none;
    head.expect = null;
    if (head.version == .@"HTTP/1.0") return .none;
    return if (std.ascii.eqlIgnoreCase(value, "100-continue")) .@"continue" else .unknown;
}

fn sendContinue(out: *Io.Writer) !void {
    try out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
    try out.flush();
}

/// The body reader of a request that frames a body (Content-Length or
/// chunked), whatever its method. std.http reads none for GET, DELETE or
/// OPTIONS; a DELETE with a JSON body is allowed (RFC 9110), and its bytes
/// must be read, or the next request on the connection would start inside
/// them. The Expect header was taken off the head (takeExpectation).
fn bodyReaderOf(request: *std.http.Server.Request, buffer: []u8) *std.Io.Reader {
    if (request.head.method.requestHasBody()) return request.readerExpectNone(buffer);
    std.debug.assert(request.head.expect == null);
    // As readerExpectNone does: reading the body may overwrite the head's
    // strings (the caller restores the target from its arena copy).
    request.head.target = undefined;
    if (request.head.content_type) |*v| v.* = undefined;
    return request.server.reader.bodyReader(buffer, request.head.transfer_encoding, request.head.content_length);
}

fn routeFor(router: *Router, method: std.http.Method, path: []const u8, arena: std.mem.Allocator) !?@import("../routing/router.zig").MatchResult {
    if (try router.match(method, path, arena)) |m| return m;
    if (method == .HEAD) return router.match(.GET, path, arena);
    return null;
}

/// "GET, HEAD, POST": the methods `path` has a route for, HEAD included
/// when GET is there; null when it has none.
fn allowedMethods(router: *Router, path: []const u8, arena: std.mem.Allocator) !?[]const u8 {
    const order = [_]std.http.Method{ .GET, .HEAD, .POST, .PUT, .PATCH, .DELETE, .OPTIONS };
    var out: std.ArrayList(u8) = .empty;
    var has_get = false;
    for (order) |m| {
        const found = (try router.match(m, path, arena)) != null or (m == .HEAD and has_get);
        if (m == .GET) has_get = found;
        if (!found) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, @tagName(m));
    }
    return if (out.items.len == 0) null else out.items;
}

/// The name of the first header whose name or value holds a control
/// character other than a tab (a line break, above all), or null.
fn unsafeHeader(headers: []const std.http.Header) ?[]const u8 {
    for (headers) |h| {
        for (h.name) |b| if (b <= 0x20 or b == 0x7f or b == ':') return h.name;
        for (h.value) |b| if ((b < 0x20 and b != '\t') or b == 0x7f) return h.name;
    }
    return null;
}

test "unsafeHeader: a line break or control byte in a name or value" {
    const ok = [_]std.http.Header{ .{ .name = "Location", .value = "/a%0D%0A" }, .{ .name = "X-T", .value = "a\tb" } };
    try std.testing.expect(unsafeHeader(&ok) == null);
    try std.testing.expectEqualStrings("X-Echo", unsafeHeader(&.{.{ .name = "X-Echo", .value = "a\r\nSet-Cookie: x" }}).?);
    try std.testing.expectEqualStrings("Bad Name", unsafeHeader(&.{.{ .name = "Bad Name", .value = "v" }}).?);
    try std.testing.expectEqualStrings("X-Del", unsafeHeader(&.{.{ .name = "X-Del", .value = "a\x7f" }}).?);
}

fn isRequestIdChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.';
}

/// Echoed into logs and a response header, so only a short token of safe
/// characters is accepted from the client.
fn isSaneRequestId(v: []const u8) bool {
    if (v.len == 0 or v.len > 64) return false;
    for (v) |ch| if (!isRequestIdChar(ch)) return false;
    return true;
}

test "isSaneRequestId" {
    try std.testing.expect(isSaneRequestId("proxy-abc_123.4"));
    try std.testing.expect(!isSaneRequestId(""));
    try std.testing.expect(!isSaneRequestId("bad id <script>"));
    try std.testing.expect(!isSaneRequestId("a\r\nSet-Cookie: x"));
    var long: [65]u8 = undefined;
    @memset(&long, 'x');
    try std.testing.expect(!isSaneRequestId(&long));
}

// Incoming X-Request-Id when it looks sane (e.g. set by a reverse proxy, so
// its log lines and ours share one id), otherwise 16 random hex chars.
// internal: shared by the servers in this folder.
pub fn makeRequestId(io: Io, arena: std.mem.Allocator, headers: std.StringHashMapUnmanaged([]const u8)) []const u8 {
    var it = headers.iterator();
    while (it.next()) |e| {
        if (!std.ascii.eqlIgnoreCase(e.key_ptr.*, "X-Request-Id")) continue;
        const v = e.value_ptr.*;
        if (isSaneRequestId(v)) return v;
        break;
    }
    var rnd: [8]u8 = undefined;
    std.Io.random(io, &rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    return arena.dupe(u8, &hex) catch "-";
}

/// A failed write to the client is almost always the client going away
/// (closed tab, navigation, timeout) — debug level, not an error.
fn logRespondError(err: anyerror, rid: []const u8, method: []const u8, path: []const u8) void {
    std.log.debug("rid={s} {s} {s}: response not delivered ({s}); client likely disconnected", .{ rid, method, path, @errorName(err) });
}

/// Turns an error from the chain into a Response: the app's onError when
/// set, otherwise statusForError() + detail (JSON for fetch callers).
fn respondToError(error_handler: ?ErrorHandler, c: *Ctx, err: anyerror) Response {
    const method = @tagName(c.request.head.method);
    if (error_handler) |eh| {
        return eh(c, err) catch |eh_err| {
            std.log.err("rid={s} {s} {s}: onError failed with {s} while handling {s}", .{ c.requestId(), method, c.getPath(), @errorName(eh_err), @errorName(err) });
            return Response{ .status = .internal_server_error, .body = "Internal Server Error", .content_type = "text/plain" };
        };
    }
    const status = ctx_mod.statusForError(err);
    if (@backingInt(status) >= 500) {
        std.log.err("rid={s} {s} {s}: unhandled error {s}", .{ c.requestId(), method, c.getPath(), @errorName(err) });
    }
    const message = c.errorDetail() orelse (status.phrase() orelse "Error");
    if (c.wantsJson()) {
        return c.json(.{ .@"error" = @errorName(err), .message = message }, .{ .status = status }) catch
            Response{ .status = status, .body = message, .content_type = "text/plain" };
    }
    return c.text(message, .{ .status = status }) catch Response{ .status = status, .body = message, .content_type = "text/plain" };
}

/// Reads exactly `len` body bytes, re-arming the body deadline after every
/// read that makes progress: it bounds silence, not total upload time.
fn readBody(r: *Io.Reader, arena: std.mem.Allocator, len: u64, watch: *Watchdog.Entry, timeout_ms: u32) ![]u8 {
    const buf = try arena.alloc(u8, @intCast(len));
    var got: usize = 0;
    while (got < buf.len) {
        watch.arm(timeout_ms);
        const avail = try r.peekGreedy(1);
        const n = @min(avail.len, buf.len - got);
        @memcpy(buf[got..][0..n], avail[0..n]);
        r.toss(n);
        got += n;
    }
    watch.disarm();
    return buf;
}

/// Reads a chunked body to its end, with the same deadline as `readBody`.
/// `max` bytes at most (0: no limit): a longer body is error.PayloadTooLarge.
fn readChunkedBody(r: *Io.Reader, arena: std.mem.Allocator, max: u64, watch: *Watchdog.Entry, timeout_ms: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        watch.arm(timeout_ms);
        const avail = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (max != 0 and out.items.len + avail.len > max) return error.PayloadTooLarge;
        try out.appendSlice(arena, avail);
        r.toss(avail.len);
    }
    watch.disarm();
    return out.items;
}

// Adds a request header to `headers`. A header may come on several
// lines (two Cookie lines, an X-Forwarded-For per proxy): they are one
// list, joined in the order received. Names are the same in any letter
// case. `name` and `value` must live as long as the map.
// internal: shared by the servers in this folder.
pub fn addHeader(headers: *std.StringHashMapUnmanaged([]const u8), arena: std.mem.Allocator, name: []const u8, value: []const u8) !void {
    var it = headers.iterator();
    const earlier = while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) break entry.value_ptr;
    } else null;
    if (earlier) |held| {
        const separator = if (std.ascii.eqlIgnoreCase(name, "cookie")) "; " else ", ";
        held.* = try std.mem.concat(arena, u8, &.{ held.*, separator, value });
        return;
    }
    try headers.put(arena, name, value);
}

fn headerIgnoreCase(headers: std.StringHashMapUnmanaged([]const u8), name: []const u8) ?[]const u8 {
    var it = headers.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) return e.value_ptr.*;
    }
    return null;
}

fn handleConnection(ctx: ConnCtx) error{Canceled}!void {
    timed_stream.markServing();
    defer ctx.stream.close(ctx.io);
    // Registered after the close defer, so it is unregistered before the
    // socket is closed (see watchdog.zig on fd reuse).
    var watch: Watchdog.Entry = .{ .fd = ctx.stream.socket.handle };
    ctx.watchdog.add(&watch);
    defer ctx.watchdog.remove(&watch);

    // A warm arena from a connection that closed, when there is one; it
    // goes back for the next connection when this one closes.
    var req_arena = ctx.arenas.take(ctx.gpa);
    defer ctx.arenas.give(req_arena, ctx.config.request_memory_retain);

    const site = siteOf(ctx);
    var read_buf: [4096]u8 = undefined;
    var write_buf: [4096]u8 = undefined;

    var stream_reader = TimedReader.init(ctx.stream, ctx.io, &watch, &read_buf);
    var stream_writer = TimedWriter.init(ctx.stream, ctx.io, &watch, &write_buf);

    var http = std.http.Server.init(
        &stream_reader.interface,
        &stream_writer.interface,
    );

    while (true) {
        // What a request used stays with the connection for the next one,
        // up to Config.request_memory_retain: the memory is not handed back
        // to the system and asked for again on every request.
        _ = req_arena.reset(.{ .retain_with_limit = ctx.config.request_memory_retain });
        const arena = req_arena.allocator();

        // Idle until the next request starts (keep-alive, or the first one),
        // then a separate, shorter budget for the rest of the head. No
        // deadline while the handler runs (SSE/WebSocket streams live there).
        watch.arm(ctx.config.keepalive_timeout_ms);
        stream_reader.interface.fill(1) catch break;
        watch.arm(ctx.config.header_timeout_ms);
        var request = http.receiveHead() catch break;
        watch.disarm();

        // The head (target, header names and values) lives in the
        // connection's read buffer, which reading the body reuses: a body
        // larger than that buffer overwrote them, so the route stopped
        // matching and headers read back body bytes. Copy them into the
        // request arena before anything reads the body.
        const target = arena.dupe(u8, request.head.target) catch break;
        request.head.target = target;
        const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;

        var headers_map: std.StringHashMapUnmanaged([]const u8) = .{};
        {
            var hdr_iter = request.iterateHeaders();
            while (hdr_iter.next()) |h| {
                const name = arena.dupe(u8, h.name) catch |err| {
                    std.log.err("{s} {s}: dropped header {s} ({s})", .{ @tagName(request.head.method), path, h.name, @errorName(err) });
                    continue;
                };
                const value = arena.dupe(u8, h.value) catch |err| {
                    std.log.err("{s} {s}: dropped header {s} ({s})", .{ @tagName(request.head.method), path, h.name, @errorName(err) });
                    continue;
                };
                addHeader(&headers_map, arena, name, value) catch |err| {
                    std.log.err("{s} {s}: dropped header {s} ({s})", .{ @tagName(request.head.method), path, h.name, @errorName(err) });
                };
            }
        }
        const request_id = makeRequestId(ctx.io, arena, headers_map);
        const method_name = @tagName(request.head.method);

        // respond() asserts that a method with a body came with a length or
        // chunked when the connection is kept (std.http discardBody), which
        // reading the head does not check. Such a request (a bare POST) is
        // answered, whatever the answer, and its connection closed.
        if (request.head.method.requestHasBody() and request.head.transfer_encoding == .none and request.head.content_length == null)
            request.head.keep_alive = false;

        const expectation = takeExpectation(&request.head);
        if (expectation == .unknown) {
            std.log.warn("rid={s} {s} {s}: unknown Expect header refused", .{ request_id, method_name, path });
            request.respond("Expectation Failed", .{
                .status = .expectation_failed,
                .extra_headers = &.{ .{ .name = "content-type", .value = "text/plain" }, .{ .name = "X-Request-Id", .value = request_id } },
                .keep_alive = false,
            }) catch |werr| logRespondError(werr, request_id, method_name, path);
            break;
        }

        // Checked before the body is read: the Content-Length alone would
        // otherwise size the allocation (a declared 4 GB body used to be
        // allocated as such).
        if ((request.head.content_length orelse 0) > ctx.config.max_body_bytes) {
            std.log.warn("rid={s} {s} {s}: request body of {d} bytes over max_body_bytes ({d})", .{ request_id, method_name, path, request.head.content_length.?, ctx.config.max_body_bytes });
            request.respond("Payload Too Large", .{
                .status = .payload_too_large,
                .extra_headers = &.{ .{ .name = "content-type", .value = "text/plain" }, .{ .name = "X-Request-Id", .value = request_id } },
                .keep_alive = false,
            }) catch |werr| logRespondError(werr, request_id, method_name, path);
            break;
        }

        // The client holds its body until it is asked for it.
        if (expectation == .@"continue" and (request.head.transfer_encoding == .chunked or (request.head.content_length orelse 0) > 0)) {
            watch.armWrite(ctx.config.stream_write_timeout_ms);
            sendContinue(&stream_writer.interface) catch |werr| {
                logRespondError(werr, request_id, method_name, path);
                break;
            };
            watch.disarm();
        }

        var body_error: ?anyerror = null;
        const body: ?[]const u8 = blk: {
            // A body of unknown length, sent in chunks: read to its end,
            // up to max_body_bytes (there is no length to refuse upfront).
            if (request.head.transfer_encoding == .chunked) {
                var body_io_buf: [4096]u8 = undefined;
                const body_reader = bodyReaderOf(&request, &body_io_buf);
                request.head.target = target;
                const chunked = readChunkedBody(body_reader, arena, ctx.config.max_body_bytes, &watch, ctx.config.body_timeout_ms) catch |err| {
                    body_error = err;
                    break :blk null;
                };
                break :blk if (chunked.len == 0) null else chunked;
            }
            const cl = request.head.content_length orelse break :blk null;
            if (cl == 0) break :blk null;
            var body_io_buf: [4096]u8 = undefined;
            const body_reader = bodyReaderOf(&request, &body_io_buf);
            // readerExpectNone invalidates the head strings; target is the
            // arena copy above (Ctx.query/getPath read it).
            request.head.target = target;
            break :blk readBody(body_reader, arena, cl, &watch, ctx.config.body_timeout_ms) catch |err| {
                body_error = err;
                break :blk null;
            };
        };
        if (body_error) |err| if (err == error.PayloadTooLarge) {
            std.log.warn("rid={s} {s} {s}: chunked request body over max_body_bytes ({d})", .{ request_id, method_name, path, ctx.config.max_body_bytes });
            request.respond("Payload Too Large", .{
                .status = .payload_too_large,
                .extra_headers = &.{ .{ .name = "content-type", .value = "text/plain" }, .{ .name = "X-Request-Id", .value = request_id } },
                .keep_alive = false,
            }) catch |werr| logRespondError(werr, request_id, method_name, path);
            break;
        };
        // A body that couldn't be read (client stalled/disconnected mid-upload,
        // OOM) used to reach the handler as "no body" and surface as a
        // misleading error.BodyEmpty. Answer 400 here instead, log the real
        // cause, and drop the connection: the stream position is unknown.
        if (body_error) |err| {
            std.log.warn("rid={s} {s} {s}: could not read request body ({d} bytes): {s}", .{ request_id, method_name, path, request.head.content_length orelse 0, @errorName(err) });
            request.respond("Could not read request body", .{
                .status = .bad_request,
                .extra_headers = &.{ .{ .name = "content-type", .value = "text/plain" }, .{ .name = "X-Request-Id", .value = request_id } },
                .keep_alive = false,
            }) catch |werr| logRespondError(werr, request_id, method_name, path);
            break;
        }

        var incoming: Incoming = .{
            .request = request,
            .target = target,
            .path = path,
            .headers = headers_map,
            .body = body,
            .request_id = request_id,
            .stream = ctx.stream,
            .watch = &watch,
        };
        switch (answer(site, arena, &incoming)) {
            .taken => break,
            .respond => |reply| {
                request.respond(reply.body, .{
                    .status = reply.status,
                    .extra_headers = reply.headers,
                    .keep_alive = !reply.close,
                }) catch |err| {
                    logRespondError(err, request_id, method_name, path);
                    break;
                };
                if (reply.close or !request.head.keep_alive) break;
            },
        }
    }
}

// What serves the routes, whatever server reads the requests: one per
// connection (the std server) or per server (Dragonfly).
// internal: built by the servers in this folder.
pub const Site = struct {
    io: Io,
    gpa: std.mem.Allocator,
    router: *Router,
    static_config: StaticConfig,
    views_index: ?*const views_mod.ViewsIndex,
    config: Config,
    error_handler: ?ErrorHandler,
    _db: ?*const Database,
    decorations: ?*const anyopaque,
    ws_route_hubs: []const WsRouteHub,
    sse_hub: ?*Hub,
    global_middlewares: []const MiddlewareFn,
    path_middlewares: []const PathMiddlewareEntry,
    admission: *Admission,
};

// The site of a worker or a connection, which name the same fields.
// internal: shared by the servers in this folder.
pub fn siteOf(ctx: anytype) Site {
    return .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .router = ctx.router,
        .static_config = ctx.static_config,
        .views_index = ctx.views_index,
        .config = ctx.config,
        .error_handler = ctx.error_handler,
        ._db = ctx._db,
        .decorations = ctx.decorations,
        .ws_route_hubs = ctx.ws_route_hubs,
        .sse_hub = ctx.sse_hub,
        .global_middlewares = ctx.global_middlewares,
        .path_middlewares = ctx.path_middlewares,
        .admission = ctx.admission,
    };
}

// A request whose head and body were read, as `answer` takes it.
// internal: filled by the servers in this folder.
pub const Incoming = struct {
    /// The head for `Ctx.request` (method and target).
    request: std.http.Server.Request,
    target: []const u8,
    path: []const u8,
    headers: std.StringHashMapUnmanaged([]const u8),
    body: ?[]const u8,
    request_id: []const u8,
    /// The connection's socket. With `take_over` set it is lent only when
    /// a handler takes it (`Ctx.rawStream`); until then only its address
    /// may be read.
    stream: Io.net.Stream,
    watch: ?*Watchdog.Entry,
    take_over: ?ctx_mod.TakeOver = null,
    /// Set by a server that frames a streamed response itself.
    stream_out: ?ctx_mod.StreamOut = null,
    /// The request's place in `Site.admission`, given back when a handler
    /// starts a stream (set by `answer`).
    slot: ?*admission_mod.Slot = null,

    fn rawStream(incoming: *Incoming) !Io.net.Stream {
        if (incoming.take_over) |take_over| {
            incoming.stream = try take_over.take(take_over.context);
            incoming.take_over = null;
        }
        return incoming.stream;
    }
};

// How a request is answered.
// internal: written by the servers in this folder.
pub const Reply = union(enum) {
    /// A response to write; `close` when the connection closes after it.
    respond: struct {
        status: std.http.Status,
        body: []const u8,
        headers: []const std.http.Header,
        close: bool = false,
    },
    /// A handler spoke on the connection itself (SSE, WebSocket) and
    /// returned: nothing is written, and the connection closes.
    taken,
};

// Answers a request that was read: static files, the dev reload, the
// origin check, then the route and its middleware chain.
// internal: the request lifecycle both servers share.
pub fn answer(site: Site, arena: std.mem.Allocator, in: *Incoming) Reply {
    var slot = site.admission.enter(site.io);
    if (slot.refused != null) {
        return plainReply(arena, .service_unavailable, "Service Unavailable", in.request_id, slot.close);
    }
    defer slot.leave();
    in.slot = &slot;
    var reply = answerAdmitted(site, arena, in);
    // Memory near the limit: connections close, so idle ones stop
    // holding buffers (keep-alive off).
    if (slot.close) switch (reply) {
        .respond => |*r| r.close = true,
        .taken => {},
    };
    return reply;
}

fn answerAdmitted(site: Site, arena: std.mem.Allocator, in: *Incoming) Reply {
    const method = in.request.head.method;
    const method_name = @tagName(method);
    const path = in.path;
    const request_id = in.request_id;

    // A file answers a GET or a HEAD; any other method is for the routes.
    if (method == .GET or method == .HEAD) {
        if (staticReply(site, arena, in)) |reply| return reply;
    }

    // `spider dev`: the reload script and its socket, before routing so
    // no middleware (auth, https redirect) gets in the way.
    if (dev_reload.compiled_in and (site.config.dev_reload orelse false) and method == .GET) {
        if (std.mem.eql(u8, path, dev_reload.script_path)) {
            return .{ .respond = .{ .status = .ok, .body = dev_reload.script, .headers = &.{
                .{ .name = "content-type", .value = "text/javascript; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            } } };
        }
        if (std.mem.eql(u8, path, dev_reload.socket_path)) {
            if (websocket.wantsUpgrade(&in.headers)) {
                const stream = in.rawStream() catch return .taken;
                _ = dev_reload.serveSocket(site.io, stream, arena, &in.headers);
                return .taken;
            }
            return .{ .respond = .{ .status = .bad_request, .body = "WebSocket only", .headers = &.{.{ .name = "content-type", .value = "text/plain" }} } };
        }
    }

    if (!origin_mod.allowed(site.config.origin_check, .{
        .method = method,
        .path = path,
        .host = headerIgnoreCase(in.headers, "Host"),
        .origin = headerIgnoreCase(in.headers, "Origin"),
        .sec_fetch_site = headerIgnoreCase(in.headers, "Sec-Fetch-Site"),
        .upgrade = headerIgnoreCase(in.headers, "Upgrade"),
    })) {
        std.log.warn("rid={s} {s} {s}: cross-site request refused (origin={s}, sec-fetch-site={s})", .{ request_id, method_name, path, headerIgnoreCase(in.headers, "Origin") orelse "-", headerIgnoreCase(in.headers, "Sec-Fetch-Site") orelse "-" });
        return plainReply(arena, .forbidden, "Cross-site request refused", request_id, false);
    }

    const response = routeResponse(site, arena, in) catch |err| {
        // Only fails on OOM; that used to read as "no route" and answer 404.
        std.log.err("rid={s} {s} {s}: route lookup failed: {s}", .{ request_id, method_name, path, @errorName(err) });
        return plainReply(arena, .internal_server_error, "Internal Server Error", request_id, true);
    };

    if (response.raw) {
        // The handler wrote a stream to this connection itself (SSE,
        // WebSocket) and has returned: the stream is over. It had no
        // length, so closing the connection is what tells the client;
        // no further HTTP request can be read from it.
        return .taken;
    }

    const extra_headers = arena.alloc(std.http.Header, 2 + response.headers.len + response.cookies.len) catch |err| {
        std.log.err("rid={s} {s} {s}: no memory for the response headers: {s}", .{ request_id, method_name, path, @errorName(err) });
        return plainReply(arena, .internal_server_error, "Internal Server Error", request_id, true);
    };
    extra_headers[0] = .{ .name = "content-type", .value = response.content_type };
    extra_headers[1] = .{ .name = "X-Request-Id", .value = request_id };
    for (response.headers, 2..) |h, i| extra_headers[i] = .{ .name = h[0], .value = h[1] };
    for (response.cookies, 2 + response.headers.len..) |c, i| extra_headers[i] = .{ .name = "Set-Cookie", .value = c[1] };

    // std.http.Server asserts that no header name or value holds a line
    // break: one built from client data would stop the whole process
    // (ReleaseSafe) or split the header (ReleaseFast/Small). Such a
    // response is refused here: a 500, logged, and the connection closed.
    if (unsafeHeader(extra_headers)) |bad| {
        const log = if (builtin.is_test) std.log.warn else std.log.err;
        log("rid={s} {s} {s}: header \"{s}\" has a line break or another control character; answering 500 instead", .{ request_id, method_name, path, bad });
        return plainReply(arena, .internal_server_error, "internal server error", request_id, true);
    }

    var final_body = response.body orelse "";
    if (dev_reload.compiled_in and (site.config.dev_reload orelse false) and dev_reload.isHtml(response.content_type)) {
        final_body = dev_reload.inject(arena, final_body);
    }
    return .{ .respond = .{ .status = response.status, .body = final_body, .headers = extra_headers } };
}

/// A static file for a GET or a HEAD, when one matches the path.
/// The names at the top of the static directory, for a release build:
/// with them, a request that cannot be a file is never looked up on disk.
fn knownStaticNames(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) ?*static_mod.TopLevel {
    if (!static_mod.TopLevel.used or dir.len == 0) return null;
    return static_mod.TopLevel.read(gpa, io, dir);
}

fn staticReply(site: Site, arena: std.mem.Allocator, in: *Incoming) ?Reply {
    const method_name = @tagName(in.request.head.method);
    const static_response = static_mod.serve(site.io, arena, site.static_config, in.path, .{
        .query = if (std.mem.indexOfScalar(u8, in.target, '?')) |q| in.target[q + 1 ..] else null,
        .if_none_match = headerIgnoreCase(in.headers, "If-None-Match"),
        .accept_gzip = static_mod.acceptsGzip(headerIgnoreCase(in.headers, "Accept-Encoding") orelse ""),
    }) catch |err| {
        if (err == error.StaticFileTooLarge) {
            std.log.warn("rid={s} {s} {s}: the file is over static_max_file_bytes ({d}) and was not served; raise the limit in spider.config.zig, or serve it from somewhere else", .{ in.request_id, method_name, in.path, site.static_config.max_file_bytes });
        } else {
            std.log.err("rid={s} {s} {s}: static file error {s}", .{ in.request_id, method_name, in.path, @errorName(err) });
        }
        return null;
    } orelse return null;
    // content-type + ETag, Cache-Control, Vary, Content-Encoding.
    const headers = arena.alloc(std.http.Header, 1 + static_response.headers.len) catch return null;
    headers[0] = .{ .name = "content-type", .value = static_response.content_type };
    for (static_response.headers, headers[1..]) |h, *to| to.* = .{ .name = h[0], .value = h[1] };
    return .{ .respond = .{ .status = static_response.status, .body = static_response.body orelse "", .headers = headers } };
}

/// A text answer of Spider's own, with the request's id.
fn plainReply(arena: std.mem.Allocator, status: std.http.Status, body: []const u8, request_id: []const u8, close: bool) Reply {
    const headers = arena.alloc(std.http.Header, 2) catch return .{ .respond = .{ .status = status, .body = body, .headers = &.{}, .close = true } };
    headers[0] = .{ .name = "content-type", .value = "text/plain" };
    headers[1] = .{ .name = "X-Request-Id", .value = request_id };
    return .{ .respond = .{ .status = status, .body = body, .headers = headers, .close = close } };
}

/// The route's response through its middleware chain: 405 when the path
/// has routes but not for this method, error.NotFound when it has none.
/// Fails only when the route lookup has no memory.
fn routeResponse(site: Site, arena: std.mem.Allocator, in: *Incoming) !Response {
    const path = in.path;
    const views_cfg: ?ViewsConfig = if (site.config.views_dir) |vd| ViewsConfig{
        .views_dir = vd,
        .layout = site.config.layout,
        .strict = site.config.templates_strict orelse if (@import("builtin").mode == .debug) .warn else .off,
        .default_layout = site.config.default_layout,
        .compiled = site.config.compiled_templates,
        .io = site.io,
        .arena = arena,
        .mode = .runtime,
        .index = site.views_index,
    } else null;

    // HEAD with no route of its own is answered by the GET route: same
    // status and headers, and the server leaves the body out for HEAD.
    const match = try routeFor(site.router, in.request.head.method, path, arena);
    var ctx_req = Ctx{
        .request = in.request,
        .arena = arena,
        .params = if (match) |m| m.params else .{},
        .body = in.body,
        ._db = site._db,
        ._views = views_cfg,
        ._io = site.io,
        ._stream = in.stream,
        ._take_over = in.take_over,
        ._stream_out = in.stream_out,
        ._slot = in.slot,
        ._headers = in.headers,
        ._decorations = site.decorations,
        ._ws_hub = null,
        ._no_route = match == null,
        ._ws_route_hubs = site.ws_route_hubs,
        ._sse_hub = site.sse_hub,
        ._request_id = in.request_id,
        ._watch = in.watch,
        ._stream_write_timeout_ms = site.config.stream_write_timeout_ms,
        ._trusted_proxies = site.config.trusted_proxies,
        ._sse_allowed_origins = site.config.sse_allowed_origins,
        ._dev_reload = dev_reload.compiled_in and (site.config.dev_reload orelse false),
    };

    if (match) |m| {
        // Two WebSocket routes may share a handler: the path tells
        // their hubs apart.
        for (site.ws_route_hubs) |rh| {
            if (rh.handler == m.handler and wsPathMatches(rh.path, path)) {
                ctx_req._ws_hub = rh.hub;
                break;
            }
        }
        ctx_req._route = m.meta;
        const chain = collectMiddlewares(arena, site.global_middlewares, site.path_middlewares, path, m.middlewares) catch |err|
            return respondToError(site.error_handler, &ctx_req, err);
        return runChain(&ctx_req, chain, m.handler) catch |err|
            respondToError(site.error_handler, &ctx_req, err);
    }

    const chain = collectMiddlewares(arena, site.global_middlewares, site.path_middlewares, path, &.{}) catch |err|
        return respondToError(site.error_handler, &ctx_req, err);
    // The path has routes, but not for this method: 405 with the
    // methods it has (RFC 9110 asks for Allow).
    ctx_req._allow = allowedMethods(site.router, path, arena) catch null;
    if (ctx_req._allow != null) {
        const notAllowedHandler: Handler = struct {
            fn h(c: *Ctx) anyerror!Response {
                const hdrs = try c.arena.alloc([2][]const u8, 1);
                hdrs[0] = .{ "Allow", c._allow.? };
                return .{ .status = .method_not_allowed, .body = "Method Not Allowed", .content_type = "text/plain", .headers = hdrs };
            }
        }.h;
        return runChain(&ctx_req, chain, notAllowedHandler) catch |err|
            respondToError(site.error_handler, &ctx_req, err);
    }
    // No route: error.NotFound through the same path as any handler
    // error, so an app's onError renders its own 404 (it used to be a
    // fixed text response that bypassed onError).
    const notFoundHandler: Handler = struct {
        fn h(_: *Ctx) anyerror!Response {
            return error.NotFound;
        }
    }.h;
    return runChain(&ctx_req, chain, notFoundHandler) catch |err|
        respondToError(site.error_handler, &ctx_req, err);
}

/// The argument of `Server.listen`. `.{}` takes both from the app's config.
///
/// The port is, in this order: `spider dev --port`, `.port` here, the
/// `PORT` variable (environment or `.env`), then `spider.config.zig`.
/// `.host` replaces `Config.host`. Under `spider.testing.start` both are
/// ignored: the server listens on 127.0.0.1, on the port the test chose.
///
/// `.unix_path` listens on a Unix domain socket at that path instead of a
/// TCP port (port and host are then not used): for a reverse proxy on the
/// same machine, or a program that talks to the app without opening a
/// port. A socket file left there by a process that ended is replaced; a
/// socket a running server listens on, or a file of another kind, makes
/// `listen()` fail with `error.AddressInUse`.
/// The file is removed when `listen()` returns. Who may connect is decided
/// by the permissions of the directory that holds it. On Windows it needs a
/// build for Windows 10 1803 or later (`-Dtarget=x86_64-windows.win10_rs4-gnu`):
/// std leaves Unix sockets out of an older target, and `listen()` then fails
/// with `error.AddressFamilyUnsupported`.
pub const ListenOptions = struct {
    port: ?u16 = null,
    host: ?[]const u8 = null,
    unix_path: ?[]const u8 = null,
};

/// The socket listen() accepts on: the Unix socket at `options.unix_path`,
/// or the TCP address `host`:`port`.
fn openListener(io: Io, options: ListenOptions, host: []const u8, port: u16) !Io.net.Server {
    const path = options.unix_path orelse {
        const address = try Io.net.IpAddress.parse(host, port);
        return address.listen(io, .{ .reuse_address = true });
    };
    const address = try Io.net.UnixAddress.init(path);
    return address.listen(io, .{}) catch |err| {
        if (err != error.AddressInUse or !staleSocket(io, address, path)) return err;
        try Io.Dir.cwd().deleteFile(io, path);
        return address.listen(io, .{});
    };
}

/// Whether `path` holds the socket file of a server that is gone: nobody
/// answers on it, and it is a socket (a file of any other kind is not ours
/// to delete). On Windows the socket's file is a reparse point that does
/// not stat as a socket: without following links it reads as kind
/// `.unknown` (std's threaded I/O) or `.sym_link` (zio), and following
/// them it does not read at all. Deleting a link never deletes its target.
fn staleSocket(io: Io, address: Io.net.UnixAddress, path: []const u8) bool {
    if (address.connect(io)) |stream| {
        stream.close(io);
        return false; // a running server
    } else |_| {}
    const windows = builtin.os.tag == .windows;
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err|
        return windows and err != error.FileNotFound;
    return switch (stat.kind) {
        .unix_domain_socket => true,
        .unknown, .sym_link => windows,
        else => false,
    };
}

fn logListening(options: ListenOptions, host: []const u8, port: u16, backend: []const u8) void {
    if (options.unix_path) |path| {
        std.log.info("Server listening on unix:{s}{s}", .{ path, backend });
    } else {
        std.log.info("Server listening on http://{s}:{d}{s}", .{ host, port, backend });
    }
}

fn removeSocketFile(io: Io, options: ListenOptions) void {
    const path = options.unix_path orelse return;
    Io.Dir.cwd().deleteFile(io, path) catch {};
}

fn findFieldName(comptime T: type, comptime ParamType: type) []const u8 {
    const T_info = @typeInfo(T).@"struct";
    inline for (T_info.field_names, T_info.field_types) |fname, ftype| {
        if (ftype == ParamType) {
            return fname;
        }
    }
    @compileError("field not found");
}

fn buildWrapper(comptime handler: anytype, comptime T: type) Handler {
    const fn_info = @typeInfo(@TypeOf(handler)).@"fn";
    const extra = fn_info.param_types[1..];
    const extra_len = extra.len;

    if (extra_len == 0) return @as(Handler, handler);

    comptime {
        const T_info = @typeInfo(T).@"struct";
        for (extra) |p| {
            const pt = p orelse @compileError("generic param not supported");
            var found = false;
            for (T_info.field_types) |ft| {
                if (ft == pt) found = true;
            }
            if (!found) {
                @compileError(std.fmt.comptimePrint(
                    "handler requires type `{s}` which was not provided to spider.app(). " ++
                        "Add a field of this type to the app() argument.",
                    .{@typeName(pt)},
                ));
            }
        }
    }

    const W = struct {
        pub fn call(ctx: *Ctx) anyerror!Response {
            const decos: *const T = @as(*const T, @ptrCast(@alignCast(ctx._decorations.?)));

            if (extra_len == 1) {
                const f0 = comptime findFieldName(T, extra[0].?);
                return handler(ctx, @field(decos, f0));
            }
            if (extra_len == 2) {
                const f0 = comptime findFieldName(T, extra[0].?);
                const f1 = comptime findFieldName(T, extra[1].?);
                return handler(ctx, @field(decos, f0), @field(decos, f1));
            }
            if (extra_len == 3) {
                const f0 = comptime findFieldName(T, extra[0].?);
                const f1 = comptime findFieldName(T, extra[1].?);
                const f2 = comptime findFieldName(T, extra[2].?);
                return handler(ctx, @field(decos, f0), @field(decos, f1), @field(decos, f2));
            }
            if (extra_len == 4) {
                const f0 = comptime findFieldName(T, extra[0].?);
                const f1 = comptime findFieldName(T, extra[1].?);
                const f2 = comptime findFieldName(T, extra[2].?);
                const f3 = comptime findFieldName(T, extra[3].?);
                return handler(ctx, @field(decos, f0), @field(decos, f1), @field(decos, f2), @field(decos, f3));
            }
            @compileError("max 4 extra params supported");
        }
    };
    return W.call;
}

fn buildWsWrapper(comptime handler: fn (*Ws) anyerror!void) Handler {
    const W = struct {
        pub fn call(ctx: *Ctx) anyerror!Response {
            const hub = ctx._ws_hub orelse return ctx.text("", .{});
            // In the arena, not on the stack: it holds a 64 KB read buffer.
            // Not a WebSocket request: answered as any other, the socket
            // not taken.
            if (!websocket.wantsUpgrade(&ctx._headers)) return ctx.text("", .{});
            const raw = try ctx.rawStream();
            const ws_server = try ctx.arena.create(websocket.Server);
            ws_server.initIn(raw, ctx._io, ctx.arena);
            if (!try ws_server.handshake(ctx.arena, &ctx._headers)) {
                return ctx.text("", .{});
            }

            var rand_buf: [8]u8 = undefined;
            std.Io.random(ctx._io, &rand_buf);
            const conn_id = std.mem.readInt(u64, &rand_buf, .little);
            try hub.add(.{ .id = conn_id, .stream = raw, .watch = ctx._watch });
            defer hub.remove(conn_id);

            var ws = Ws{
                ._server = ws_server,
                ._hub = hub,
                ._conn_id = conn_id,
                .params = ctx.params,
                .arena = ctx.arena,
                .io = ctx._io,
            };

            handler(&ws) catch |err| {
                // The protocol was switched: an HTTP error can no longer be
                // answered (it would be read as a broken frame). The error
                // goes to the log, and the client is told why the socket
                // closes: 1011, the server met something unexpected.
                if (!sse_mod.isDisconnect(err)) {
                    std.log.warn("rid={s} GET {s}: the WebSocket handler ended with error.{s}", .{ ctx.requestId(), ctx.getPath(), @errorName(err) });
                    ws._server.sendClose(1011) catch {};
                }
            };
            return Response{ .raw = true, .status = .switching_protocols };
        }
    };
    return W.call;
}

/// Passed to a feature's or a module's `boot()` and to a module's
/// `shutdown()` (see Server.mount).
pub const Boot = struct {
    /// Thread-safe, lives for the whole process.
    allocator: std.mem.Allocator,
    /// The server's Io.
    io: Io,
};
// internal: the type of a feature's boot().
pub const BootFn = *const fn (Boot) anyerror!void;
// internal: the type of a module's shutdown().
pub const ShutdownFn = *const fn (Boot) void;

/// A periodic task a feature declares: `pub const jobs = .{spider.every(60_000, retryLoop)};`
/// Runs on its own thread every `every_ms` with the SSE hub (like sseInterval)
/// and an Io of that thread's own. `listen()` starts it; the first run comes
/// one interval later.
pub const Job = struct {
    every_ms: u64,
    run: *const fn (*Hub, std.Io) void,
};

/// A job that runs `run` every `every_ms` milliseconds, for a feature's
/// `jobs`:
///
/// ```zig
/// pub const jobs = .{spider.every(60_000, cleanUp)};
///
/// fn cleanUp(hub: *spider.Hub, io: std.Io) void {
///     // runs once a minute, on its own thread
/// }
/// ```
///
/// `io` is the job's own: everything the job does (HTTP calls, files,
/// running a process, the time) goes through it. It is not the server's
/// Io: the job runs on a thread of its own, and with the zio backend the
/// server's Io only works inside the server's own tasks (a process started
/// through it from a job stopped the app with "no current executor"). The
/// hub's own Io (`hub.io`) is for the hub. It carries the process's
/// environment, so a process the job starts gets it too.
///
/// `run` may also be `fn (*Hub) void`, for a job that needs no Io.
pub fn every(every_ms: u64, comptime run: anytype) Job {
    return .{ .every_ms = every_ms, .run = jobFn(run) };
}

// internal: `fn (*Hub, std.Io) void` as it is, `fn (*Hub) void` wrapped.
fn jobFn(comptime run: anytype) *const fn (*Hub, std.Io) void {
    const F = @TypeOf(run);
    if (F == fn (*Hub, std.Io) void or F == *const fn (*Hub, std.Io) void) return run;
    if (F == fn (*Hub) void or F == *const fn (*Hub) void) return struct {
        fn call(hub: *Hub, _: std.Io) void {
            run(hub);
        }
    }.call;
    @compileError("spider.every: a job is fn (*spider.Hub, std.Io) void or fn (*spider.Hub) void, not " ++ @typeName(F));
}

/// The process's environment, for every Io the server makes (the
/// handlers' on the threaded backend, a job's, the checks'). Zig's startup code
/// keeps it in `std.Options.debug_threaded_io` before `main`; on Windows the
/// environment is the process's own block. A `std.Io.Threaded` made with
/// `.{}` has none, and the processes it starts get none either (on Windows,
/// PowerShell then cannot even load: no SystemRoot).
fn processEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    if (std.Options.debug_threaded_io) |t| return t.environ.process_environ;
    return .empty;
}

const IntervalEntry = struct {
    hub: *Hub,
    ms: u64,
    callback: *const fn (*Hub, std.Io) void,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Set by `stopInterval`: ends the wait between two runs at once.
    stopped: std.Io.Event = .unset,
    thread: ?std.Thread = null,
};

/// Asks the job to end and wakes it from its wait: `deinit` joins it right
/// after, so a job with a long interval (an hour) does not keep the app
/// from ending. A run in progress finishes first.
fn stopInterval(entry: *IntervalEntry) void {
    entry.running.store(false, .release);
    // The job waits on its own Io.Threaded; the wake is a plain futex wake,
    // the same from any Io.Threaded.
    entry.stopped.set(std.Io.Threaded.global_single_threaded.io());
}

fn intervalLoop(entry: *IntervalEntry) void {
    // The job's own Io, made on its thread: the server's Io is not one a
    // plain thread can use for everything (see `every`).
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .environ = processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    while (entry.running.load(.acquire)) {
        waitInterval(entry, io);
        if (entry.running.load(.acquire)) {
            entry.callback(entry.hub, io);
        }
    }
}

/// The interval, or less when the job is stopped. The monotonic clock: it
/// does not jump when the system's time is set.
fn waitInterval(entry: *IntervalEntry, io: std.Io) void {
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
        .raw = .fromMilliseconds(@as(i64, @intCast(entry.ms))),
        .clock = .awake,
    });
    while (true) {
        // error.Timeout also comes back on a spurious wake-up: wait again
        // until the deadline.
        entry.stopped.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Timeout => if (deadline.durationFromNow(io).raw.nanoseconds > 0) continue,
            error.Canceled => {},
        };
        return;
    }
}

test "a stopped job ends at once, not after its interval" {
    var hub: Hub = undefined;
    var entry: IntervalEntry = .{ .hub = &hub, .ms = 10_000, .callback = jobFn(jobTestNothing) };
    const io = std.testing.io;
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const t = try std.Thread.spawn(.{}, intervalLoop, .{&entry});
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    stopInterval(&entry);
    t.join();
    const took = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(took < 2_000);
}

fn jobTestNothing(_: *Hub, _: std.Io) void {}

var job_test_out: [256]u8 = undefined;
var job_test_len: std.atomic.Value(usize) = .init(0);
var job_test_entry: ?*IntervalEntry = null;

fn jobTestRun(_: *Hub, io: std.Io) void {
    defer job_test_entry.?.running.store(false, .release);
    // A process started through the job's Io, with the process's
    // environment: PATH on POSIX, SystemRoot on Windows.
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd", "/c", "echo %SystemRoot%" }
    else
        &.{ "sh", "-c", "printf %s \"$PATH\"" };
    const res = std.process.run(std.heap.smp_allocator, io, .{ .argv = argv }) catch return;
    defer std.heap.smp_allocator.free(res.stdout);
    defer std.heap.smp_allocator.free(res.stderr);
    const n = @min(res.stdout.len, job_test_out.len);
    @memcpy(job_test_out[0..n], res.stdout[0..n]);
    job_test_len.store(n, .release);
}

test "a job's own Io runs a process, and the process gets the environment" {
    var hub: Hub = undefined;
    var entry: IntervalEntry = .{ .hub = &hub, .ms = 1, .callback = jobFn(jobTestRun) };
    job_test_entry = &entry;
    const t = try std.Thread.spawn(.{}, intervalLoop, .{&entry});
    t.join();
    const out = std.mem.trim(u8, job_test_out[0..job_test_len.load(.acquire)], " \r\n");
    // Not empty and not the literal: the variable came through.
    try std.testing.expect(out.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out, "%SystemRoot%") == null);
}

fn jobTestOld(_: *Hub) void {}
fn jobTestNew(_: *Hub, _: std.Io) void {}

test "every takes a job with or without the Io" {
    try std.testing.expectEqual(@as(u64, 10), every(10, jobTestOld).every_ms);
    try std.testing.expectEqual(@as(u64, 20), every(20, jobTestNew).every_ms);
}

/// What `migrate` did not apply on a run that only reports: the server that
/// listens, another one when main() migrates first, has them in its report.
var left_to_report: []const migration_mod.Migration = &.{};

/// How many migrations this process applied, in main() and in listen().
var applied_in_all: usize = 0;

fn inspecting() bool {
    return env.get("SPIDER_CHECK") != null or env.get("SPIDER_ROUTES") != null;
}

/// The server type. Apps get one from `spider.app(.{})` and do not name
/// it. Every method that registers something returns the server, so the
/// calls chain:
///
/// ```zig
/// var server = spider.app(.{});
/// defer server.deinit();
/// try server
///     .use(spider.logger)
///     .mount(features)
///     .onError(onError)
///     .listen(.{});
/// ```
pub fn Server(comptime T: type) type {
    return struct {
        const Self = @This();

        spider_arena: std.heap.ArenaAllocator,
        spider_gpa: std.heap.DebugAllocator(.{}),
        allocator: std.mem.Allocator,
        gpa: std.mem.Allocator,
        router: Router,
        decorations: T,
        global_middlewares: std.ArrayListUnmanaged(MiddlewareFn) = .empty,
        path_middlewares: [32]PathMiddlewareEntry = undefined,
        path_middleware_count: usize = 0,
        error_handler: ?ErrorHandler = null,
        _db: ?Database = null,
        static_config: StaticConfig = .{ .dir = "./public", .prefix = "/" },
        config: Config = default_config,
        views_index: ?views_mod.ViewsIndex = null,
        ws_route_hubs: std.ArrayListUnmanaged(WsRouteHub) = .empty,
        sse_hub: ?Hub = null,
        // internal: the `<spider-frames>` script route was added (ensureFramesScript).
        serves_frames_script: bool = false,
        sse_threaded: ?std.Io.Threaded = null,
        /// Requested via sseHeartbeat()/sseSweep(); started by listen() once
        /// the hub runs on the server's Io (see bindHubs).
        sse_heartbeat_ms: ?u64 = null,
        sse_sweep_ms: ?u64 = null,
        interval_threads: std.ArrayListUnmanaged(IntervalEntry) = .empty,
        /// Features' boot() hooks, run by listen() before the first accept.
        boot_hooks: std.ArrayListUnmanaged(BootFn) = .empty,
        /// Mounted modules, in the order they start (see mount).
        module_entries: std.ArrayListUnmanaged(module_mod.Entry) = .empty,
        /// Modules' boot() hooks, run before the features'.
        module_boot_hooks: std.ArrayListUnmanaged(BootFn) = .empty,
        /// Modules' shutdown() hooks, run by deinit() in reverse order.
        module_shutdown_hooks: std.ArrayListUnmanaged(ShutdownFn) = .empty,
        /// How many mount() calls had modules: more than one is refused by listen().
        module_mounts: u8 = 0,
        /// The app's own migrations (see migrations()), after the modules'.
        app_migrations: []const migration_mod.Migration = &.{},

        // internal: `spider.app` and `spider.appWithConfig` call it.
        pub fn init() Self {
            env.autoLoad(std.heap.page_allocator);
            env.checkGitignore();

            var self: Self = .{
                .spider_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
                .spider_gpa = .init,
                .allocator = undefined,
                .gpa = undefined,
                .router = Router.init(std.heap.page_allocator) catch unreachable,
                .decorations = undefined,
                .path_middleware_count = 0,
            };
            self.allocator = std.heap.page_allocator;
            self.gpa = if (builtin.mode == .debug)
                self.spider_gpa.allocator()
            else
                std.heap.smp_allocator;
            return self;
        }

        /// Frees what the server allocated. Call it with `defer` after `spider.app`.
        pub fn deinit(self: *Self) void {
            for (self.interval_threads.items) |*e| stopInterval(e);
            for (self.interval_threads.items) |*e| {
                if (e.thread) |t| t.join();
            }
            self.runShutdownHooks();
            self.module_entries.deinit(std.heap.smp_allocator);
            self.module_boot_hooks.deinit(std.heap.smp_allocator);
            self.module_shutdown_hooks.deinit(std.heap.smp_allocator);
            if (self.views_index) |*idx| idx.deinit();
            self.router.deinit();
            for (self.ws_route_hubs.items) |*rh| {
                rh.threaded.deinit();
                std.heap.smp_allocator.free(rh.path);
                rh.hub.deinit();
                std.heap.smp_allocator.destroy(rh.hub);
            }
            self.ws_route_hubs.deinit(std.heap.smp_allocator);
            if (self.sse_hub) |*h| h.deinit();
            if (self.sse_threaded) |*t| t.deinit();
            self.interval_threads.deinit(std.heap.smp_allocator);
            self.global_middlewares.deinit(std.heap.smp_allocator);
            if (self._db) |db_ptr| db_ptr.deinit();
            _ = self.spider_gpa.deinit();
            self.spider_arena.deinit();
        }

        /// Adds a middleware that runs on every request, in the order added,
        /// before the route's own access checks, as many as are added. It also
        /// runs for a request no route matches (on its way to a 404), but not
        /// for a static file, which is answered before any middleware.
        pub fn use(self: *Self, m: MiddlewareFn) *Self {
            self.global_middlewares.append(std.heap.smp_allocator, m) catch @panic("Server.use: out of memory");
            return self;
        }

        /// Adds a middleware for `path` and everything under it: `"/admin"`
        /// covers `/admin` and `/admin/users`, not `/administrators`.
        /// `"/admin/"` and `"/admin/*"` mean the same as `"/admin"`; `"/"`
        /// covers every request.
        /// It runs after the global ones, matched route or not. `path` is not
        /// copied. At most 32 in the whole server, the ones of mounted groups
        /// included: one more panics.
        pub fn useAt(self: *Self, path: []const u8, m: MiddlewareFn) *Self {
            if (self.path_middleware_count >= self.path_middlewares.len) {
                std.debug.panic(
                    "Server.useAt: path middleware capacity exceeded (max {d}) registering \"{s}\"",
                    .{ self.path_middlewares.len, path },
                );
            }
            self.path_middlewares[self.path_middleware_count] = .{ .path = path, .middleware = m };
            self.path_middleware_count += 1;
            return self;
        }

        /// Sets where every error a handler or a middleware returns ends up,
        /// and the `error.NotFound` of a request no route matches. Without one,
        /// the error becomes its default status (`spider.statusForError`) with a
        /// plain text body, or JSON for a caller that wants JSON. If the
        /// function itself fails, the answer is a plain 500.
        ///
        /// ```zig
        /// fn onError(c: *spider.Ctx, err: anyerror) !spider.Response {
        ///     if (err == error.NotFound) {
        ///         return c.view("not-found", .{}, .{ .status = .not_found });
        ///     }
        ///     return fallback(c, err);
        /// }
        /// const fallback = spider.errorHandler(.{});
        /// ```
        pub fn onError(self: *Self, handler: ErrorHandler) *Self {
            self.error_handler = handler;
            return self;
        }

        // internal: the old generic database handle; apps call `spider.pg.init` or `spider.sqlite.init`.
        pub fn db(self: *Self, database: Database) *Self {
            self._db = database;
            return self;
        }

        /// Serves the files of `dir` from the root of the site, in place of the
        /// `static_dir` of the config. `dir` is not copied.
        pub fn staticDir(self: *Self, dir: []const u8) *Self {
            self.static_config.dir = dir;
            self.static_config.prefix = "/";
            return self;
        }

        /// Serves the files of `dir` under the path `prefix`, in place of the
        /// `static_dir` of the config: a server has one static directory, and
        /// the last of `staticDir` / `staticAt` wins.
        pub fn staticAt(self: *Self, dir: []const u8, prefix: []const u8) *Self {
            self.static_config.dir = dir;
            self.static_config.prefix = prefix;
            return self;
        }

        /// Registers a GET route.
        ///
        /// `path` may have `:name` segments (`"/posts/:id"`), read in the handler
        /// with `c.params.get("id")`; a `*` segment matches any one segment. A
        /// literal segment wins over a `:name` at the same place. A route
        /// registered twice for one method and path logs a warning, and the
        /// later one wins.
        ///
        /// `handler` is `fn (*spider.Ctx) !spider.Response`; it may also take
        /// `spider.Path`, `spider.Form` and `spider.Loaded` parameters.
        ///
        /// `config` says who may call the route and is required, even when
        /// empty (`.{}`, which declares nothing: the route is open to whoever
        /// the app's middlewares let through):
        ///
        /// - `.public = true`: anyone; auth middlewares let the request pass.
        /// - `.authenticated = true`: anyone signed in; 401 otherwise.
        /// - `.roles = &.{"admin"}`: a user with one of these roles; 403 otherwise.
        /// - `.org_roles = &.{"owner"}`: one of these roles in the active
        ///   organization, or in any of the user's when none is active; 403
        ///   otherwise.
        /// - `.policy = ...`: a rule of the app (`spider.policy`,
        ///   `spider.resourcePolicy`, `spider.policySet`); 403, or 401 without a user.
        /// - `.quiet_log = true`: a successful request is not logged.
        /// - `.allow_http = true`: served over plain HTTP under `spider.forceHttps`.
        ///
        /// An unknown key is a compile error, and so is `.public` together with
        /// `.roles`, `.org_roles` or `.authenticated`.
        ///
        /// ```zig
        /// server.get("/posts/:id", show, .{ .public = true })
        /// ```
        pub fn get(self: *Self, path: []const u8, handler: anytype, comptime config: anytype) *Self {
            const H = if (@TypeOf(handler) == Handler)
                handler
            else if (comptime usesExtractors(handler))
                buildAutoWrapper(handler)
            else
                buildWrapper(handler, T);
            self.router.addRouteOrPanic(.GET, path, .{
                .handler = H,
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
                .reads_params = comptime handler_mod.pathParamNames(@TypeOf(handler)),
                .reads_hubs = comptime handler_mod.wsHubPaths(@TypeOf(handler)),
            });
            return self;
        }

        /// Registers a POST route. Path, handler and config as in `get`.
        pub fn post(self: *Self, path: []const u8, handler: anytype, comptime config: anytype) *Self {
            const H = if (@TypeOf(handler) == Handler)
                handler
            else if (comptime usesExtractors(handler))
                buildAutoWrapper(handler)
            else
                buildWrapper(handler, T);
            self.router.addRouteOrPanic(.POST, path, .{
                .handler = H,
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
                .reads_params = comptime handler_mod.pathParamNames(@TypeOf(handler)),
                .reads_hubs = comptime handler_mod.wsHubPaths(@TypeOf(handler)),
            });
            return self;
        }

        /// Registers a PUT route. Path, handler and config as in `get`.
        pub fn put(self: *Self, path: []const u8, handler: anytype, comptime config: anytype) *Self {
            const H = if (@TypeOf(handler) == Handler)
                handler
            else if (comptime usesExtractors(handler))
                buildAutoWrapper(handler)
            else
                buildWrapper(handler, T);
            self.router.addRouteOrPanic(.PUT, path, .{
                .handler = H,
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
                .reads_params = comptime handler_mod.pathParamNames(@TypeOf(handler)),
                .reads_hubs = comptime handler_mod.wsHubPaths(@TypeOf(handler)),
            });
            return self;
        }

        /// Registers a DELETE route. Path, handler and config as in `get`.
        pub fn delete(self: *Self, path: []const u8, handler: anytype, comptime config: anytype) *Self {
            const H = if (@TypeOf(handler) == Handler)
                handler
            else if (comptime usesExtractors(handler))
                buildAutoWrapper(handler)
            else
                buildWrapper(handler, T);
            self.router.addRouteOrPanic(.DELETE, path, .{
                .handler = H,
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
                .reads_params = comptime handler_mod.pathParamNames(@TypeOf(handler)),
                .reads_hubs = comptime handler_mod.wsHubPaths(@TypeOf(handler)),
            });
            return self;
        }

        /// Registers a PATCH route. Path, handler and config as in `get`.
        pub fn patch(self: *Self, path: []const u8, handler: anytype, comptime config: anytype) *Self {
            const H = if (@TypeOf(handler) == Handler)
                handler
            else if (comptime usesExtractors(handler))
                buildAutoWrapper(handler)
            else
                buildWrapper(handler, T);
            self.router.addRouteOrPanic(.PATCH, path, .{
                .handler = H,
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
                .reads_params = comptime handler_mod.pathParamNames(@TypeOf(handler)),
                .reads_hubs = comptime handler_mod.wsHubPaths(@TypeOf(handler)),
            });
            return self;
        }

        /// Registers a HEAD route. Path, handler and config as in `get`.
        pub fn head(self: *Self, path: []const u8, handler: anytype, comptime config: anytype) *Self {
            const H = if (@TypeOf(handler) == Handler)
                handler
            else if (comptime usesExtractors(handler))
                buildAutoWrapper(handler)
            else
                buildWrapper(handler, T);
            self.router.addRouteOrPanic(.HEAD, path, .{
                .handler = H,
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
                .reads_params = comptime handler_mod.pathParamNames(@TypeOf(handler)),
                .reads_hubs = comptime handler_mod.wsHubPaths(@TypeOf(handler)),
            });
            return self;
        }

        /// Registers a WebSocket route (a GET). The handler runs once per
        /// connection; when it returns, the connection is closed:
        ///
        /// ```zig
        /// fn chat(ws: *spider.Ws) !void {
        ///     while (try ws.next()) |message| {
        ///         _ = message;
        ///     }
        /// }
        /// ```
        ///
        /// An error the handler returns is logged (with the request id) and
        /// the client gets a close frame with code 1011 before the
        /// connection closes; `onError` is not called, since no HTTP answer
        /// can be sent any more.
        ///
        /// Each WebSocket route has a hub of its own: the socket handler
        /// sends through its `*Ws`, and an ordinary handler takes the hub as
        /// a parameter, `spider.WsHub("/chat")`. The route
        /// takes no config, so it declares no access: use `wsWith` to say
        /// who may open it. With `require_route_access` on, `listen()`
        /// refuses to start while a route registered with `ws` exists. A
        /// request that is not a WebSocket upgrade gets an empty 200.
        pub fn ws(self: *Self, path: []const u8, comptime handler: fn (*Ws) anyerror!void) *Self {
            return self.wsRoute(path, handler, &.{}, .{});
        }

        /// `ws()` with a route config, like `get`: `.public`,
        /// `.authenticated`, `.roles`, `.org_roles`, `.policy`,
        /// `.quiet_log`, `.allow_http`. The checks run on the request that
        /// asks for the socket: one that fails them is answered 401 or 403
        /// and the protocol is not switched.
        ///
        /// ```zig
        /// server.wsWith("/chat", chat, .{ .authenticated = true })
        /// ```
        pub fn wsWith(self: *Self, path: []const u8, comptime handler: fn (*Ws) anyerror!void, comptime config: anytype) *Self {
            return self.wsRoute(path, handler, comptime route_config.middlewares(config), comptime route_config.metaOf(config));
        }

        fn wsRoute(self: *Self, path: []const u8, comptime handler: fn (*Ws) anyerror!void, middlewares: []const MiddlewareFn, meta: RouteMeta) *Self {
            var threaded = std.Io.Threaded.init_single_threaded;
            const hub_ptr = std.heap.smp_allocator.create(Hub) catch unreachable;
            hub_ptr.* = Hub.init(std.heap.smp_allocator, threaded.io());
            const H = buildWsWrapper(handler);
            self.router.addRoute(.GET, path, .{ .handler = H, .middlewares = middlewares, .meta = meta }) catch unreachable;
            self.ws_route_hubs.append(std.heap.smp_allocator, .{
                .handler = H,
                .path = std.heap.smp_allocator.dupe(u8, path) catch unreachable,
                .hub = hub_ptr,
                .threaded = threaded,
            }) catch unreachable;
            return self;
        }

        /// Registers a WebSocket route whose clients only listen (what they
        /// send is read and dropped), and calls `callback` with the route's hub
        /// every `ms` milliseconds, to send to them. The calls start with
        /// `listen()`, on a thread of their own. Like `ws`, the route takes no
        /// config.
        pub fn wsInterval(self: *Self, path: []const u8, ms: u64, comptime callback: fn (*Hub) void) *Self {
            var threaded = std.Io.Threaded.init_single_threaded;
            const hub_ptr = std.heap.smp_allocator.create(Hub) catch unreachable;
            hub_ptr.* = Hub.init(std.heap.smp_allocator, threaded.io());
            const H = buildWsWrapper(struct {
                fn handle(w: *Ws) anyerror!void {
                    while (try w.next()) |_| {}
                }
            }.handle);
            self.router.add(.GET, path, H) catch unreachable;
            self.ws_route_hubs.append(std.heap.smp_allocator, .{
                .handler = H,
                .path = std.heap.smp_allocator.dupe(u8, path) catch unreachable,
                .hub = hub_ptr,
                .threaded = threaded,
            }) catch unreachable;
            self.interval_threads.append(std.heap.smp_allocator, .{
                .hub = hub_ptr,
                .ms = ms,
                .callback = jobFn(callback),
            }) catch |err| std.log.err("interval not scheduled: {s}", .{@errorName(err)});
            return self;
        }

        // Lazily creates the server's single shared SSE hub. Idempotent —
        // safe to call from .sse(), .sseInterval(), and mount() (when a
        // mounted Group has SSE routes of its own).
        //
        // The dedicated Io.Threaded only serves calls made before listen()
        // (e.g. an emit during setup); listen() switches the hub to the
        // server's own Io (bindHubs) before the first connection.
        // A page shows a stream route with `<spider-frames>`: the server that
        // has one serves its script, once.
        fn ensureFramesScript(self: *Self) void {
            if (self.serves_frames_script) return;
            self.serves_frames_script = true;
            _ = self.get(stream_mod.script_path, stream_mod.serveScript, .{ .public = true, .quiet_log = true });
        }

        fn ensureSseHub(self: *Self) void {
            if (self.sse_hub == null) {
                self.sse_threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .environ = processEnviron() });
                self.sse_hub = Hub.init(std.heap.smp_allocator, self.sse_threaded.?.io());
            }
        }

        /// Calls `callback` with the SSE hub every `ms` milliseconds, on its own
        /// thread: a place to publish events on a schedule. The calls start
        /// with `listen()`, the first one `ms` after it.
        pub fn sseInterval(self: *Self, ms: u64, comptime callback: fn (*Hub) void) *Self {
            self.ensureSseHub();
            self.interval_threads.append(std.heap.smp_allocator, .{
                .hub = if (self.sse_hub) |*h| h else unreachable,
                .ms = ms,
                .callback = jobFn(callback),
            }) catch |err| std.log.err("interval not scheduled: {s}", .{@errorName(err)});
            return self;
        }

        /// Turns on the heartbeat of the SSE hub: the comment
        /// `: heartbeat` sent to every stream on every interval, which keeps
        /// connections open through proxies and load balancers that close
        /// idle ones. `interval_ms` null uses Hub.default_heartbeat_ms (30 s).
        /// It starts in `listen()`; if its thread cannot be started, an error
        /// is logged and the server runs without it.
        pub fn sseHeartbeat(self: *Self, interval_ms: ?u64) *Self {
            self.ensureSseHub();
            self.sse_heartbeat_ms = interval_ms orelse Hub.default_heartbeat_ms;
            return self;
        }

        /// Turns on the SSE hub's sweep of dead connections — independent of
        /// sseHeartbeat, so a channel that's both quiet and never emitted to
        /// doesn't accumulate zombie connections indefinitely. `interval_ms`
        /// null uses Hub.default_sweep_ms (60 s). It starts in `listen()`; if
        /// its thread cannot be started, an error is logged and the server
        /// runs without it.
        pub fn sseSweep(self: *Self, interval_ms: ?u64) *Self {
            self.ensureSseHub();
            self.sse_sweep_ms = interval_ms orelse Hub.default_sweep_ms;
            return self;
        }

        /// Puts every hub on the server's Io before the first connection.
        /// Hub writes used to go through their own Io.Threaded: on the zio
        /// backend the sockets are non-blocking, so a client with a full
        /// buffer made the write fail with EAGAIN — a panic in Debug, a
        /// silently dropped client in release builds. Heartbeat/sweep start
        /// only now, so no hub mutex is ever shared by two Io implementations.
        fn bindHubs(self: *Self, io: Io) void {
            const write_ms = self.config.stream_write_timeout_ms;
            if (self.sse_hub) |*hub| {
                hub.io = io;
                hub.write_timeout_ms = write_ms;
                if (self.sse_heartbeat_ms) |ms| hub.startHeartbeat(ms) catch |err|
                    std.log.err("SSE heartbeat not started: {s}", .{@errorName(err)});
                if (self.sse_sweep_ms) |ms| hub.startSweep(ms) catch |err|
                    std.log.err("SSE sweep not started: {s}", .{@errorName(err)});
            }
            for (self.ws_route_hubs.items) |rh| {
                rh.hub.io = io;
                rh.hub.write_timeout_ms = write_ms;
            }
        }

        /// Registers a Server-Sent Events route (a GET). The handler receives
        /// the stream of one client; see `spider.Sse`. When it returns, the
        /// connection is closed. It declares no access: use `sseWith` to say
        /// who may call it.
        pub fn sse(self: *Self, path: []const u8, comptime handler: fn (*Sse) anyerror!void) *Self {
            self.ensureSseHub();
            const H = sse_mod.buildHandler(handler);
            self.router.add(.GET, path, H) catch unreachable;
            return self;
        }

        /// sse() with a route config, the same one as get(): `.public`,
        /// `.authenticated`, `.roles`, `.org_roles`, `.policy`, `.quiet_log`,
        /// `.allow_http`.
        pub fn sseWith(self: *Self, path: []const u8, comptime handler: fn (*Sse) anyerror!void, comptime config: anytype) *Self {
            self.ensureSseHub();
            self.router.addRoute(.GET, path, .{
                .handler = sse_mod.buildHandler(handler),
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
            }) catch unreachable;
            return self;
        }

        /// Registers a stream route (a GET) with a route config, the same one
        /// as get(). The handler receives one client; see `spider.Stream`.
        /// When it returns, the connection is closed.
        pub fn stream(self: *Self, path: []const u8, comptime handler: fn (*Stream) anyerror!void, comptime config: anytype) *Self {
            self.ensureFramesScript();
            self.router.addRoute(.GET, path, .{
                .handler = stream_mod.buildHandler(handler),
                .middlewares = comptime route_config.middlewares(config),
                .meta = comptime route_config.metaOf(config),
            }) catch unreachable;
            return self;
        }

        /// Registers a GET route with an empty config. The server already answers `/up`.
        pub fn health(self: *Self, path: []const u8, comptime handler: anytype) *Self {
            return self.get(path, handler, .{});
        }

        // internal: registers a route from already built parts.
        pub fn addRoute(
            self: *Self,
            method: std.http.Method,
            path: []const u8,
            middlewares: []const MiddlewareFn,
            handler: Handler,
        ) void {
            self.router.addRoute(method, path, .{ .handler = handler, .middlewares = middlewares }) catch |err|
                std.log.err("route {s} {s} not registered: {s}", .{ @tagName(method), path, @errorName(err) });
        }

        // internal: the older way to group routes; apps use `spider.Group` and `mount`.
        pub fn group(
            self: *Self,
            prefix: []const u8,
            middlewares: []const MiddlewareFn,
            register: *const fn (*Self, []const u8, []const MiddlewareFn) void,
        ) *Self {
            register(self, prefix, middlewares);
            return self;
        }

        /// Deprecated: `mount(features)` does this. Registers every feature of
        /// a `features` namespace, and leaves its modules out.
        pub fn mountFeatures(self: *Self, comptime features: type) *Self {
            return self.mountFeatureList(features);
        }

        fn mountFeatureList(self: *Self, comptime features: type) *Self {
            inline for (comptime featuresIn(features)) |F| _ = self.mountOneFeature(F);
            return self;
        }

        /// Deprecated: `mount(.{ notify, audit })` does this.
        pub fn mountModules(self: *Self, comptime modules: anytype) *Self {
            return self.mountModuleList(&comptime moduleTypes(modules));
        }

        fn mountModuleList(self: *Self, comptime list: []const type) *Self {
            const manifests = comptime blk: {
                var ms: [list.len]module_mod.Manifest = undefined;
                for (list, 0..) |M, i| ms[i] = module_mod.manifestOf(M);
                break :blk ms;
            };
            comptime {
                if (module_mod.planProblem(&manifests)) |p| @compileError("mount: " ++ p);
                for (list, manifests) |M, m| {
                    if (module_mod.declProblem(M, Boot, Group, Job)) |p|
                        @compileError(std.fmt.comptimePrint("mount: module \"{s}\": {s}", .{ m.name, p }));
                }
            }
            const start_order = comptime module_mod.order(&manifests) catch unreachable;
            self.module_mounts +|= 1;
            const smp = std.heap.smp_allocator;
            inline for (start_order) |i| {
                const M = list[i];
                self.module_entries.append(smp, .{
                    .manifest = manifests[i],
                    .check = if (@hasDecl(M, "check")) M.check else null,
                }) catch |err| std.log.err("module {s} not registered: {s}", .{ manifests[i].name, @errorName(err) });
                if (@hasDecl(M, "routes")) {
                    inline for (@typeInfo(M.routes).@"struct".decl_names) |fname| {
                        const f = @field(M.routes, fname);
                        const FT = @TypeOf(f);
                        if (comptime @typeInfo(FT) == .@"fn" and @typeInfo(FT).@"fn".return_type == Group) _ = self.mountGroup(f());
                    }
                }
                if (@hasDecl(M, "jobs")) inline for (M.jobs) |job| self.addJob(job);
                if (@hasDecl(M, "boot")) self.module_boot_hooks.append(smp, M.boot) catch |err|
                    std.log.err("module {s}: boot hook not registered: {s}", .{ manifests[i].name, @errorName(err) });
                if (@hasDecl(M, "shutdown")) self.module_shutdown_hooks.append(smp, M.shutdown) catch |err|
                    std.log.err("module {s}: shutdown hook not registered: {s}", .{ manifests[i].name, @errorName(err) });
            }
            return self;
        }

        fn moduleTypes(comptime modules: anytype) [modules.len]type {
            const List = @TypeOf(modules);
            if (@typeInfo(List) != .@"struct" or !@typeInfo(List).@"struct".is_tuple)
                @compileError("mountModules takes a tuple of modules: .{ notify, audit }");
            var out: [modules.len]type = undefined;
            for (&out, 0..) |*o, i| {
                if (@TypeOf(modules[i]) != type) @compileError("mountModules: every item must be a module namespace (a type)");
                o.* = modules[i];
            }
            return out;
        }

        fn addJob(self: *Self, j: Job) void {
            self.ensureSseHub();
            self.interval_threads.append(std.heap.smp_allocator, .{
                .hub = if (self.sse_hub) |*h| h else unreachable,
                .ms = j.every_ms,
                .callback = j.run,
            }) catch |err| std.log.err("job not scheduled: {s}", .{@errorName(err)});
        }

        /// The app's own migrations, embedded in the binary: they run after
        /// the modules' ones, with the same guarantees (a transaction per
        /// migration, with its `schema_migrations` row, under a lock; a
        /// checksum that refuses an applied migration whose SQL changed),
        /// and listen() refuses to start while one is pending. Keys are the
        /// bare names, as `spider migrate` has always recorded the files of
        /// `src/core/db/migrations/`, so the rows already there count as
        /// applied. The list comes from `spider.addMigrations` in build.zig:
        ///
        /// ```zig
        /// // build.zig
        /// exe.root_module.addImport("migrations", spider_build.addMigrations(b, spider_dep, "src/core/db/migrations"));
        /// // main.zig
        /// _ = server.mount(.{notify}).migrations(@import("migrations").all);
        /// ```
        ///
        /// Fails the build when a name is not `NNNN_description`, when the
        /// names are not in increasing order, when two have the same
        /// number, or when a file has no SQL.
        pub fn migrations(self: *Self, comptime list: []const migration_mod.Migration) *Self {
            return self.migrationsWith(list, .{});
        }

        /// `migrations`, for a list that already holds two migrations with
        /// the same number that ran on every database the app uses:
        /// renumbering one would run it again. List those numbers, and
        /// they keep running in the order of the rest of their names:
        ///
        /// ```zig
        /// _ = server.migrationsWith(@import("migrations").all, .{
        ///     .shared_numbers = &.{ "1789000000", "1789000100" },
        /// });
        /// ```
        ///
        /// Any other shared number still fails the build, and so does a
        /// listed number that two migrations no longer share.
        pub fn migrationsWith(self: *Self, comptime list: []const migration_mod.Migration, comptime options: migration_mod.ListOptions) *Self {
            // listProblemWith raises the comptime quota with each migration.
            comptime {
                if (migration_mod.listProblemWith("migrations", list, options)) |p| @compileError(p);
            }
            self.app_migrations = list;
            return self;
        }

        /// Runs what listen() checks before it starts, for every mounted
        /// module and the app's own migrations: Spider's checks (required
        /// environment variables set; migrations applied, with the checksum
        /// they were applied with) and each module's `check()`. Returns the
        /// report, allocated in `arena`; `report.ok()` is true when nothing
        /// failed. Useful in an app's tests:
        ///
        /// ```zig
        /// const report = server.check(arena, io);
        /// try std.testing.expect(report.ok());
        /// ```
        pub fn check(self: *Self, arena: std.mem.Allocator, io: Io) module_mod.Report {
            var report: module_mod.Report = .{ .arena = arena };
            if (self.module_mounts > 1) report.add("spider", "modules were mounted in {d} calls: mount every module in one call, so their order and dependencies are checked together", .{self.module_mounts});
            module_mod.runChecks(&report, io, self.module_entries.items, migrationStatus());
            const app_migrations = if (self.app_migrations.len > 0) self.app_migrations else left_to_report;
            if (app_migrations.len > 0) {
                report.app_migrations = true;
                if (module_mod.appStepsOf(arena, app_migrations)) |steps|
                    module_mod.checkMigrations(&report, "app", "", steps, migrationStatus())
                else |_|
                    report.add("app", "out of memory while listing its migrations", .{});
            }
            return report;
        }

        /// Applies every pending migration: the mounted modules' ones first,
        /// in the order the modules start, then the app's own (see
        /// migrations()). Each runs in its own transaction with its
        /// `schema_migrations` row (key `module/name`, or the bare name for
        /// the app's, with the checksum of its SQL); a migration that cannot
        /// run in a transaction (`CREATE INDEX CONCURRENTLY`) runs alone,
        /// outside one. Rows from before checksums get theirs. Returns how
        /// many ran (0 when there are none, with or without a database).
        /// Fails with error.NoDatabase when the app is built without
        /// PostgreSQL, error.DatabaseNotInitialized before `spider.pg.init`,
        /// error.MigrationChanged when an applied migration's SQL differs
        /// from what ran, or the database's error (the failed migration is
        /// rolled back; the ones before it stay applied). What `spider
        /// migrate` runs (`SPIDER_MIGRATE=1`).
        ///
        /// A run that only reports (`spider routes`, `spider check
        /// --modules`; see `spider.inspecting`) changes no database: it
        /// applies nothing and returns 0, and the app's own migrations are in
        /// the report of the server that listens.
        pub fn migrate(self: *Self, arena: std.mem.Allocator) !usize {
            if (inspecting()) {
                left_to_report = self.app_migrations;
                return 0;
            }
            const module_steps = try module_mod.stepsOf(arena, self.module_entries.items);
            const app_steps = try module_mod.appStepsOf(arena, self.app_migrations);
            const steps = try std.mem.concat(arena, migration_mod.Step, &.{ module_steps, app_steps });
            // No migrations need no database.
            if (steps.len == 0) return 0;
            if (comptime !build_options.pg) return error.NoDatabase;
            const m = @import("spider_pg").migrations;
            const applied = try m.apply(arena, steps);
            applied_in_all += applied;
            // A database ahead of this binary (a rollback): said, not refused.
            for (self.module_entries.items) |e| {
                if (e.manifest.migrations.len == 0) continue;
                warnUnknown(arena, e.manifest.name, e.manifest.name, try module_mod.stepsOf(arena, &.{e}));
            }
            if (app_steps.len > 0) warnUnknown(arena, "app", "", app_steps);
            return applied;
        }

        fn warnUnknown(arena: std.mem.Allocator, owner: []const u8, module_name: []const u8, steps: []const migration_mod.Step) void {
            if (comptime !build_options.pg) return;
            const unknown = @import("spider_pg").migrations.unknownApplied(arena, module_name, steps) catch return;
            if (unknown.len == 0) return;
            std.log.warn("{s}: {s}", .{ owner, module_mod.unknownMessage(arena, unknown) });
        }

        fn migrationStatus() ?module_mod.Db {
            if (comptime build_options.pg) {
                const m = @import("spider_pg").migrations;
                return .{ .status = m.status, .unknown = m.unknownApplied };
            }
            return null;
        }

        /// listen()'s gate: every module and the app's migrations ready, or
        /// error.ModulesNotReady with the report in the log.
        fn requireReady(self: *Self) !void {
            if (self.module_entries.items.len == 0 and self.module_mounts <= 1 and self.app_migrations.len == 0) return;
            var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena_state.deinit();
            var threaded: Io.Threaded = .init(std.heap.smp_allocator, .{ .environ = processEnviron() });
            defer threaded.deinit();
            const report = self.check(arena_state.allocator(), threaded.io());
            if (report.ok()) {
                // Ready, but worth knowing (a rollback onto a newer schema).
                for (report.warnings.items) |p| std.log.warn("{s}: {s}", .{ p.module, p.message });
                return;
            }
            var out: Io.Writer.Allocating = .init(arena_state.allocator());
            report.write(&out.writer) catch {};
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
            while (lines.next()) |line| {
                if (builtin.is_test) std.log.warn("{s}", .{line}) else std.log.err("{s}", .{line});
            }
            return error.ModulesNotReady;
        }

        fn runShutdownHooks(self: *Self) void {
            if (self.module_shutdown_hooks.items.len == 0) return;
            var threaded: Io.Threaded = .init(std.heap.smp_allocator, .{ .environ = processEnviron() });
            defer threaded.deinit();
            var i = self.module_shutdown_hooks.items.len;
            while (i > 0) {
                i -= 1;
                self.module_shutdown_hooks.items[i](.{ .allocator = std.heap.smp_allocator, .io = threaded.io() });
            }
        }

        /// Deprecated: `mount(features.home)` does this.
        pub fn mountFeature(self: *Self, comptime F: type) *Self {
            return self.mountOneFeature(F);
        }

        fn mountOneFeature(self: *Self, comptime F: type) *Self {
            if (@hasDecl(F, "routes") and @TypeOf(F.routes) == type and @typeInfo(F.routes) == .@"struct") {
                inline for (@typeInfo(F.routes).@"struct".decl_names) |fname| {
                    const f = @field(F.routes, fname);
                    const FT = @TypeOf(f);
                    if (comptime isRouteBuilder(FT)) _ = self.mountGroup(f());
                }
            }
            if (@hasDecl(F, "jobs")) {
                inline for (F.jobs) |job| {
                    const j: Job = job;
                    self.addJob(j);
                }
            }
            if (@hasDecl(F, "boot")) {
                self.boot_hooks.append(std.heap.smp_allocator, F.boot) catch |err|
                    std.log.err("boot hook not registered: {s}", .{@errorName(err)});
            }
            return self;
        }

        fn runBootHooks(self: *Self, io: Io) !void {
            for (self.module_boot_hooks.items) |hook| {
                hook(.{ .allocator = std.heap.smp_allocator, .io = io }) catch |err| {
                    std.log.err("module boot() failed: {s}", .{@errorName(err)});
                    return err;
                };
            }
            for (self.boot_hooks.items) |hook| {
                hook(.{ .allocator = std.heap.smp_allocator, .io = io }) catch |err| {
                    std.log.err("feature boot() failed: {s}", .{@errorName(err)});
                    return err;
                };
            }
        }

        /// Adds to the server what the app is made of. What `what` is
        /// decides, when the app compiles, what happens:
        ///
        ///   - a namespace of features (`src/features/mod.zig`): every
        ///     `pub const` in it that is a namespace is registered as a
        ///     feature, in declaration order. Route matching does not depend
        ///     on that order. A module in it is left out, so that it is
        ///     mounted with the other modules.
        ///   - one feature (`features.home`, usually its mod.zig): every
        ///     `pub fn` of its `routes` namespace with no parameters that
        ///     returns a `spider.Group` is mounted (`build()`,
        ///     `buildWebhook()`); its `jobs`, a tuple of `spider.every(...)`,
        ///     are scheduled; its `pub fn boot(b: spider.Boot) !void` is run
        ///     by `listen()` before the first connection (not when only
        ///     listing routes), and one that fails stops `listen()`, which
        ///     returns its error. Anything else in it is ignored.
        ///   - a module, a namespace that declares `spider_module` (see
        ///     `spider.module`). The manifest, the exact signatures of
        ///     `check`, `boot`, `shutdown`, `routes` and `jobs`, the unique
        ///     names and the modules it `requires` are checked at compile
        ///     time. Modules start in dependency order (ties keep the order
        ///     given), before the features, and `deinit()` runs their
        ///     `shutdown()` in reverse. Mount every module in one call, as a
        ///     tuple: `listen()` refuses a second one.
        ///   - a `spider.Group`: its routes are registered.
        ///   - a tuple of any of these: the modules first, then the rest in
        ///     the order given.
        ///
        /// ```zig
        /// try server
        ///     .mount(.{ notify, @import("spider_audit") })
        ///     .mount(features)
        ///     .listen(.{});
        /// ```
        ///
        /// Fails the build when `what` is none of these.
        pub fn mount(self: *Self, what: anytype) *Self {
            const What = @TypeOf(what);
            if (What == Group) return self.mountGroup(what);
            if (What == type) return self.mountNamespace(what);
            const info = @typeInfo(What);
            if (info != .@"struct" or !info.@"struct".is_tuple)
                @compileError("mount takes a namespace of features, a feature, a module, a spider.Group, or a tuple of them, not " ++ @typeName(What));

            comptime var modules: []const type = &.{};
            inline for (what) |item| {
                if (comptime @TypeOf(item) == type and isModule(item)) modules = modules ++ .{item};
            }
            if (modules.len > 0) _ = self.mountModuleList(modules);

            inline for (what) |item| {
                if (@TypeOf(item) == type) {
                    if (comptime !isModule(item)) _ = self.mountNamespace(item);
                } else {
                    _ = self.mount(item);
                }
            }
            return self;
        }

        fn mountNamespace(self: *Self, comptime N: type) *Self {
            if (@typeInfo(N) != .@"struct")
                @compileError("mount takes a namespace, not the type " ++ @typeName(N));
            if (comptime isModule(N)) return self.mountModuleList(&.{N});
            if (comptime !isFeature(N)) return self.mountFeatureList(N);
            inline for (comptime featuresIn(N)) |F| {
                if (comptime hasRoutes(F))
                    @compileError("mount: " ++ @typeName(N) ++ " holds the feature " ++ @typeName(F) ++ " and has routes, jobs or a boot() of its own: move them into a feature");
            }
            return self.mountOneFeature(N);
        }

        fn featuresIn(comptime N: type) []const type {
            var found: []const type = &.{};
            for (@typeInfo(N).@"struct".decl_names) |name| {
                const F = @field(N, name);
                if (@TypeOf(F) == type and @typeInfo(F) == .@"struct" and !isModule(F)) found = found ++ .{F};
            }
            return found;
        }

        fn isModule(comptime N: type) bool {
            return @typeInfo(N) == .@"struct" and @hasDecl(N, "spider_module");
        }

        /// Whether a namespace is a feature, and not a list of features: the
        /// features of a list may be named `routes`, `jobs` or `boot`.
        fn isFeature(comptime N: type) bool {
            if (hasRoutes(N)) return true;
            if (@hasDecl(N, "jobs") and @TypeOf(N.jobs) != type) return true;
            return @hasDecl(N, "boot") and @TypeOf(N.boot) != type;
        }

        fn hasRoutes(comptime N: type) bool {
            if (!@hasDecl(N, "routes") or @TypeOf(N.routes) != type) return false;
            if (@typeInfo(N.routes) != .@"struct") return false;
            for (@typeInfo(N.routes).@"struct".decl_names) |name| {
                if (isRouteBuilder(@TypeOf(@field(N.routes, name)))) return true;
            }
            return false;
        }

        fn isRouteBuilder(comptime F: type) bool {
            if (@typeInfo(F) != .@"fn") return false;
            const info = @typeInfo(F).@"fn";
            return info.param_types.len == 0 and info.return_type == Group;
        }

        fn mountGroup(self: *Self, child: Group) *Self {
            const MountCtx = struct { s: *Self, use: []const MiddlewareFn };
            const mctx: MountCtx = .{ .s = self, .use = child.use_middlewares[0..child.use_count] };
            child.router.forEach(std.heap.page_allocator, mctx, struct {
                fn cb(m: MountCtx, method: std.http.Method, path: []const u8, route: Route) void {
                    var r = route;
                    // Group.use(): after the route's own (RBAC) middlewares.
                    if (m.use.len > 0) {
                        const all = std.heap.page_allocator.alloc(MiddlewareFn, r.middlewares.len + m.use.len) catch @panic("OOM");
                        @memcpy(all[0..r.middlewares.len], r.middlewares);
                        @memcpy(all[r.middlewares.len..], m.use);
                        r.middlewares = all;
                    }
                    m.s.router.addRoute(method, path, r) catch |err|
                        std.log.err("mounted route {s} {s} not registered: {s}", .{ @tagName(method), path, @errorName(err) });
                }
            }.cb);

            const remaining = self.path_middlewares.len - self.path_middleware_count;
            if (child.path_middleware_count > remaining) {
                std.debug.panic(
                    "Server.mount: path middleware capacity exceeded (max {d} total across all .useAt() and .mount() calls) while mounting group prefix \"{s}\" ({d} entries, {d} slots remaining)",
                    .{ self.path_middlewares.len, child.prefix, child.path_middleware_count, remaining },
                );
            }
            for (child.path_middlewares[0..child.path_middleware_count]) |entry| {
                self.path_middlewares[self.path_middleware_count] = .{
                    .path = entry.path,
                    .middleware = entry.middleware,
                };
                self.path_middleware_count += 1;
            }

            // The SSE route itself was already wrapped into a plain Handler
            // inside Group.sse(), so forEach()'s generic copy above already
            // carried it over correctly — this only needs to make sure the
            // server's shared hub exists for it to actually work at runtime.
            if (child.has_sse) self.ensureSseHub();
            if (child.has_stream) self.ensureFramesScript();

            return self;
        }

        /// One watchdog thread per listening server, only when some
        /// connection deadline is enabled (see Config.*_timeout_ms).
        fn startWatchdog(self: *Self, watchdog: *Watchdog, io: Io) void {
            const timeouts = [_]u32{ self.config.keepalive_timeout_ms, self.config.header_timeout_ms, self.config.body_timeout_ms, self.config.stream_write_timeout_ms };
            if (std.mem.allEqual(u32, &timeouts, 0)) return;
            const t = std.Thread.spawn(.{}, Watchdog.run, .{ watchdog, io, watchdog_mod.tickFor(&timeouts) }) catch |err| {
                std.log.warn("connection deadlines disabled: watchdog thread not started ({s})", .{@errorName(err)});
                return;
            };
            t.detach();
        }

        /// The route table: method, path, access and flags, sorted by path.
        /// Printed by listen() instead of serving when SPIDER_ROUTES is set
        /// (what `spider routes` does).
        pub fn writeRoutes(self: *Self, w: *std.Io.Writer) !void {
            const list = try self.router.entries(std.heap.page_allocator);
            defer Router.freeEntries(std.heap.page_allocator, list);
            for (list) |e| {
                const m = e.route.meta;
                try w.print("{s: <7} {s: <48} ", .{ @tagName(e.method), e.path });
                try m.writeAccess(w);
                if (m.quiet_log) try w.writeAll("  quiet_log");
                if (m.allow_http) try w.writeAll("  allow_http");
                try w.writeAll("\n");
            }
            try w.print("{d} routes", .{list.len});
            if (self.router.duplicates > 0) try w.print(", {d} registered twice (see the warnings above)", .{self.router.duplicates});
            try w.writeAll("\n");

            // Background jobs (sseInterval / features' jobs), shortest first.
            const ms = try self.jobIntervals(std.heap.page_allocator);
            defer std.heap.page_allocator.free(ms);
            if (ms.len > 0) {
                try w.print("{d} background jobs, every:", .{ms.len});
                for (ms) |v| try w.print(" {d}ms", .{v});
                try w.writeAll("\n");
            }
        }

        fn jobIntervals(self: *Self, allocator: std.mem.Allocator) ![]u64 {
            const ms = try allocator.alloc(u64, self.interval_threads.items.len);
            for (self.interval_threads.items, 0..) |e, i| ms[i] = e.ms;
            std.mem.sort(u64, ms, {}, std.sort.asc(u64));
            return ms;
        }

        /// The route listing as one line of JSON (`SPIDER_ROUTES=json`, read
        /// by `spider routes --json/--check/--lock/--diff`):
        /// {"auth":bool,"routes":[{"method","path","access","public",
        /// "authenticated","roles","org_roles","quiet_log","allow_http",
        /// "policy"}],"jobs_ms":[..],"duplicates":n}
        pub fn writeRoutesJson(self: *Self, w: *std.Io.Writer) !void {
            const list = try self.router.entries(std.heap.page_allocator);
            defer Router.freeEntries(std.heap.page_allocator, list);
            const ms = try self.jobIntervals(std.heap.page_allocator);
            defer std.heap.page_allocator.free(ms);
            var js: std.json.Stringify = .{ .writer = w };
            try js.beginObject();
            try js.objectField("auth");
            try js.write(self.hasAuth());
            try js.objectField("routes");
            try js.beginArray();
            for (list) |e| {
                const m = e.route.meta;
                var buf: [512]u8 = undefined;
                var aw: std.Io.Writer = .fixed(&buf);
                m.writeAccess(&aw) catch {};
                try js.beginObject();
                try js.objectField("method");
                try js.write(@tagName(e.method));
                try js.objectField("path");
                try js.write(e.path);
                try js.objectField("access");
                try js.write(aw.buffered());
                try js.objectField("public");
                try js.write(m.public);
                try js.objectField("authenticated");
                try js.write(m.authenticated);
                try js.objectField("roles");
                try js.write(m.roles);
                try js.objectField("org_roles");
                try js.write(m.org_roles);
                try js.objectField("quiet_log");
                try js.write(m.quiet_log);
                try js.objectField("allow_http");
                try js.write(m.allow_http);
                try js.objectField("policy");
                try js.write(m.policy);
                try js.endObject();
            }
            try js.endArray();
            try js.objectField("jobs_ms");
            try js.write(ms);
            try js.objectField("duplicates");
            try js.write(self.router.duplicates);
            try js.endObject();
            try w.writeAll("\n");
        }

        /// True when a middleware installed with use()/useAt() authenticates
        /// requests (Spider's providers, or one marked with
        /// spider.markAuthMiddleware).
        pub fn hasAuth(self: *Self) bool {
            for (self.global_middlewares.items) |m| {
                if (auth_marker.isMarked(m)) return true;
            }
            for (self.path_middlewares[0..self.path_middleware_count]) |e| {
                if (auth_marker.isMarked(e.middleware)) return true;
            }
            return false;
        }

        /// Every route must say who may call it (`.public`, `.authenticated`,
        /// `.roles`, `.org_roles` or `.policy`): listen() refuses to start
        /// otherwise, listing the ones that don't. Same as
        /// `require_route_access = true` in spider.config.zig. Off by default.
        pub fn requireRouteAccess(self: *Self) *Self {
            self.config.require_route_access = true;
            return self;
        }

        /// The boot check behind require_route_access: logs every route
        /// without declared access and fails with error.RouteAccessUndeclared.
        /// Does nothing when the option is off.
        pub fn checkRouteAccess(self: *Self) !void {
            if (!self.config.require_route_access) return;
            const list = try self.router.entries(std.heap.page_allocator);
            defer Router.freeEntries(std.heap.page_allocator, list);
            // warn under `zig test`: the test runner fails any test that logs at err.
            const log = if (builtin.is_test) std.log.warn else std.log.err;
            var missing: usize = 0;
            for (list) |e| {
                if (e.route.meta.declaresAccess()) continue;
                missing += 1;
                log("route {s} {s} declares no access (require_route_access): add .public, .authenticated, .roles, .org_roles or .policy to its config, or a defaults() to its group", .{ @tagName(e.method), e.path });
            }
            if (missing > 0) {
                log("{d} route(s) without declared access; not starting", .{missing});
                return error.RouteAccessUndeclared;
            }
        }

        /// The boot check behind `spider.WsHub`: logs every route whose
        /// handler takes the hub of a path that no WebSocket route serves,
        /// and fails with error.WsRouteMissing.
        pub fn checkWsHubs(self: *Self) !void {
            const list = try self.router.entries(std.heap.page_allocator);
            defer Router.freeEntries(std.heap.page_allocator, list);
            // warn under `zig test`: the test runner fails any test that logs at err.
            const log = if (builtin.is_test) std.log.warn else std.log.err;
            var missing: usize = 0;
            for (list) |e| {
                for (e.route.reads_hubs) |ws_path| {
                    if (self.hasWsRoute(ws_path)) continue;
                    missing += 1;
                    log("route {s} {s} takes spider.WsHub(\"{s}\"), but no WebSocket route is at {s}: add server.ws(\"{s}\", ...) or fix the path", .{ @tagName(e.method), e.path, ws_path, ws_path, ws_path });
                }
            }
            if (missing > 0) {
                log("{d} spider.WsHub without its WebSocket route; not starting", .{missing});
                return error.WsRouteMissing;
            }
        }

        fn hasWsRoute(self: *Self, path: []const u8) bool {
            for (self.ws_route_hubs.items) |rh| {
                if (std.mem.eql(u8, rh.path, path)) return true;
            }
            return false;
        }

        /// Starts the server and serves until the process ends. Before the first
        /// connection it runs the features' `boot()` hooks and starts their jobs.
        ///
        /// ```zig
        /// try server.listen(.{});
        /// try server.listen(.{ .port = 8080, .host = "0.0.0.0" });
        /// ```
        ///
        /// With `SPIDER_ROUTES` set it prints the route table and returns instead
        /// (what `spider routes` runs). With `SPIDER_CHECK` set it prints the
        /// modules' report (see check) and returns, with
        /// `error.ModulesNotReady` when a module failed (`spider check
        /// --modules`). With `SPIDER_MIGRATE` set it applies the
        /// migrations, the modules' and then the app's (see migrate), and
        /// returns (`spider migrate`; see also `spider.migrating`).
        ///
        /// Before it binds the address it runs every module's checks and
        /// fails with `error.ModulesNotReady`, the report in the log, when
        /// one is not ready. It also fails with `error.RouteAccessUndeclared`
        /// under `require_route_access`, with `error.WsRouteMissing` when a
        /// handler takes a `spider.WsHub` of a path no WebSocket route
        /// serves, with the error of a module's or a
        /// feature's `boot()`, or with the system's error when the address
        /// cannot be bound (a port in use, a host that is not an IP address).
        pub fn listen(self: *Self, options: ListenOptions) !void {
            if (env.get("SPIDER_ROUTES")) |mode| {
                var threaded = std.Io.Threaded.init_single_threaded;
                var buf: [4096]u8 = undefined;
                var out = std.Io.File.stdout().writer(threaded.io(), &buf);
                if (std.mem.eql(u8, mode, "json")) try self.writeRoutesJson(&out.interface) else try self.writeRoutes(&out.interface);
                try out.interface.flush();
                return;
            }
            if (env.get("SPIDER_CHECK") != null) return self.printCheck();
            if (env.get("SPIDER_MIGRATE") != null) return self.printMigrate();
            try self.checkRouteAccess();
            try self.checkWsHubs();
            try self.requireReady();
            // Embedded templates are parsed once, here: a syntax error stops
            // the server now instead of answering 500 to a request later.
            const warmed = ctx_mod.warmTemplates() catch |err| {
                std.log.err("spider: a template does not parse ({s}), see the line above; refusing to start", .{@errorName(err)});
                return err;
            };
            if (warmed > 0) std.log.info("spider: {d} templates parsed once at startup", .{warmed});
            self.config.dev_reload = dev_reload.resolve(self.config.dev_reload);
            if (comptime build_options.io_backend == .zio) {
                return self.listenZio(options);
            }
            return self.listenThreaded(options);
        }

        fn printCheck(self: *Self) !void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena_state.deinit();
            var threaded: Io.Threaded = .init(std.heap.smp_allocator, .{ .environ = processEnviron() });
            defer threaded.deinit();
            const report = self.check(arena_state.allocator(), threaded.io());
            var buf: [4096]u8 = undefined;
            var out = std.Io.File.stdout().writer(threaded.io(), &buf);
            try report.write(&out.interface);
            try out.interface.flush();
            if (!report.ok()) return error.ModulesNotReady;
        }

        fn printMigrate(self: *Self) !void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena_state.deinit();
            var threaded: Io.Threaded = .init(std.heap.smp_allocator, .{ .environ = processEnviron() });
            defer threaded.deinit();
            _ = try self.migrate(arena_state.allocator());
            var buf: [256]u8 = undefined;
            var out = std.Io.File.stdout().writer(threaded.io(), &buf);
            try out.interface.print("spider: {d} migration(s) applied\n", .{applied_in_all});
            try out.interface.flush();
        }

        /// The `threaded` backend (`-Dio_backend=threaded`). One `Io.Threaded` pool shared by every worker
        /// thread; each of the `cpu_count` threads below runs its own
        /// `accept()` loop directly against the listener socket.
        fn listenThreaded(self: *Self, options: ListenOptions) !void {
            const where = listen_port.resolve(options.host orelse self.config.host, options.port, self.config.port);
            const port = where.port;
            const host = where.host;

            const gpa = std.heap.smp_allocator;

            // With the process's environment: a process a handler starts
            // through `c.io()` gets it, as it does on zio.
            var threaded: Io.Threaded = .init(gpa, .{
                .environ = processEnviron(),
                // A connection holds a thread, and a thread never ends:
                // without a ceiling the memory of the busiest moment stays.
                .concurrent_limit = if (self.config.max_threads == 0) .unlimited else .limited(self.config.max_threads),
            });
            defer threaded.deinit();
            const io = threaded.io();
            assets_mod.configure(io, self.static_config.dir, self.static_config.prefix);
            const static_names = knownStaticNames(gpa, io, self.static_config.dir);
            defer if (static_names) |names| names.deinit();
            self.static_config._top_level = static_names;
            defer self.static_config._top_level = null;

            var listener = try openListener(io, options, host, port);
            // Dragonfly takes the listener and closes it itself.
            var listener_ours = true;
            defer if (listener_ours) listener.deinit(io);
            defer removeSocketFile(io, options);
            logListening(options, host, port, "");

            var watchdog: Watchdog = .{};
            self.startWatchdog(&watchdog, io);
            self.bindHubs(io);
            try self.runBootHooks(io);

            for (self.interval_threads.items) |*entry| {
                entry.thread = std.Thread.spawn(.{}, intervalLoop, .{entry}) catch continue;
            }

            const cpu_count = @max(1, self.config.workers orelse (std.Thread.getCpuCount() catch 2));
            var arenas: ArenaRecycler = .init(cpu_count);
            defer arenas.deinit();
            var admission: Admission = .init(self.config);

            const threads = try gpa.alloc(std.Thread, cpu_count);
            defer gpa.free(threads);

            const views_idx_ptr: ?*const views_mod.ViewsIndex = if (self.views_index) |*idx| idx else null;

            const worker_ctx = WorkerCtx{
                .io = io,
                .gpa = gpa,
                .listener = &listener,
                .router = &self.router,
                .static_config = self.static_config,
                .views_index = views_idx_ptr,
                .config = self.config,
                .error_handler = self.error_handler,
                ._db = if (self._db) |*d| @as(*const Database, d) else null,
                .decorations = if (@sizeOf(T) == 0) null else @as(*const anyopaque, @ptrCast(&self.decorations)),
                .ws_route_hubs = self.ws_route_hubs.items,
                .sse_hub = if (self.sse_hub) |*h| h else null,
                .global_middlewares = self.global_middlewares.items,
                .path_middlewares = self.path_middlewares[0..self.path_middleware_count],
                .watchdog = &watchdog,
                .arenas = &arenas,
                .admission = &admission,
            };

            if (comptime build_options.server == .dragonfly) {
                // Dragonfly cancels; in a test binary the runner's Io would
                // otherwise put back the default action of its signal.
                cancel_signal.keepAfterTestRunner();
                listener_ours = false;
                return dragonfly_server.run(siteOf(worker_ctx), worker_ctx.watchdog, listener, .{});
            }

            for (threads) |*t| {
                t.* = std.Thread.spawn(.{}, workerLoop, .{worker_ctx}) catch |err| {
                    std.log.err("failed to spawn worker thread: {s}", .{@errorName(err)});
                    continue;
                };
            }

            for (threads) |t| t.join();
        }

        /// The default backend (`zio`). `zio.Runtime` manages
        /// its own N executors internally, so unlike `listenThreaded` this
        /// does not spawn cpu_count raw OS threads each doing their own
        /// accept() — a single `workerLoop` call is enough: its
        /// `group.concurrent()` call (unchanged, shared with the threaded
        /// backend) is what the runtime actually distributes across
        /// executors.
        fn listenZio(self: *Self, options: ListenOptions) !void {
            const zio = @import("zio");

            const where = listen_port.resolve(options.host orelse self.config.host, options.port, self.config.port);
            const port = where.port;
            const host = where.host;

            const gpa = std.heap.smp_allocator;

            // A "Coroutine stack overflow!" abort chased through this code
            // turned out to be a red herring: root cause was an app-level
            // template bug (a component including itself, unbounded
            // recursive parse+render), not anything about zio's
            // stack sizing or pooling. Left at zio's own defaults.
            var rt = try zio.Runtime.init(gpa, .{
                .executors = .auto,
            });
            defer rt.deinit();
            const io = rt.io();
            assets_mod.configure(io, self.static_config.dir, self.static_config.prefix);
            const static_names = knownStaticNames(gpa, io, self.static_config.dir);
            defer if (static_names) |names| names.deinit();
            self.static_config._top_level = static_names;
            defer self.static_config._top_level = null;

            var listener = try openListener(io, options, host, port);
            // Dragonfly takes the listener and closes it itself.
            var listener_ours = true;
            defer if (listener_ours) listener.deinit(io);
            defer removeSocketFile(io, options);
            logListening(options, host, port, " (io_backend=zio)");

            var arenas: ArenaRecycler = .init(std.Thread.getCpuCount() catch 2);
            defer arenas.deinit();
            var admission: Admission = .init(self.config);

            var watchdog: Watchdog = .{};
            self.startWatchdog(&watchdog, io);
            self.bindHubs(io);
            try self.runBootHooks(io);

            for (self.interval_threads.items) |*entry| {
                entry.thread = std.Thread.spawn(.{}, intervalLoop, .{entry}) catch continue;
            }

            const views_idx_ptr: ?*const views_mod.ViewsIndex = if (self.views_index) |*idx| idx else null;

            const worker_ctx = WorkerCtx{
                .io = io,
                .gpa = gpa,
                .listener = &listener,
                .router = &self.router,
                .static_config = self.static_config,
                .views_index = views_idx_ptr,
                .config = self.config,
                .error_handler = self.error_handler,
                ._db = if (self._db) |*d| @as(*const Database, d) else null,
                .decorations = if (@sizeOf(T) == 0) null else @as(*const anyopaque, @ptrCast(&self.decorations)),
                .ws_route_hubs = self.ws_route_hubs.items,
                .sse_hub = if (self.sse_hub) |*h| h else null,
                .global_middlewares = self.global_middlewares.items,
                .path_middlewares = self.path_middlewares[0..self.path_middleware_count],
                .watchdog = &watchdog,
                .arenas = &arenas,
                .admission = &admission,
            };

            if (comptime build_options.server == .dragonfly) {
                // Dragonfly cancels; in a test binary the runner's Io would
                // otherwise put back the default action of its signal.
                cancel_signal.keepAfterTestRunner();
                listener_ours = false;
                // Pinned, each worker keeps to one of zio's threads.
                const placing: dragonfly_server.Placing = if (comptime build_options.zio_scheduling == .pinned) placed: {
                    const zio_placement = @import("zio_placement.zig");
                    break :placed .{ .placement = zio_placement.placement(), .workers = zio_placement.threads(rt) };
                } else .{};
                return dragonfly_server.run(siteOf(worker_ctx), worker_ctx.watchdog, listener, placing);
            }
            workerLoop(worker_ctx);
        }
    };
}

const EmptyDeco = struct {};

fn AppType(comptime T: type) type {
    return Server(T);
}

// internal: a server with no config; apps call `spider.app`.
pub fn server() Server(EmptyDeco) {
    return Server(EmptyDeco).init();
}

/// Builds the server of an app, with the config of `spider.config.zig`.
/// It already answers `/up` (for load balancers) and `/_spider/health`,
/// both public, and serves the static directory. It also loads the `.env`
/// files (see `spider.env`).
///
/// ```zig
/// var server = spider.app(.{});
/// defer server.deinit();
/// ```
///
/// `decorations` is a struct of values handlers may ask for by type: a
/// handler that takes, after `*spider.Ctx`, a parameter of the type of one
/// of its fields receives that field (up to four such parameters). Only
/// routes registered on the server itself can: a `spider.Group` route, or
/// a handler that takes `spider.Path` / `spider.Form` / `spider.Loaded`,
/// cannot. Most apps pass `.{}`.
pub fn app(decorations: anytype) AppType(@TypeOf(decorations)) {
    const cfg = @import("../internal/config.zig").fromRoot();
    var s = Server(@TypeOf(decorations)).init();
    s.decorations = decorations;
    s.config = cfg;
    s.static_config = .{ .dir = cfg.static_dir orelse "", .prefix = "/", .max_file_bytes = cfg.static_max_file_bytes };
    var threaded = std.Io.Threaded.init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    // An app without spider.config.zig runs on the defaults, which is fine.
    // One that has the file but whose build does not register it would
    // ignore it without a word: say so.
    if (@hasDecl(@import("spider_config"), "is_default")) noteConfigNotBuilt(io);
    if (!ctx_mod.has_embed) {
        // views_index (disk-scan) is only consulted by Ctx.view() when there's
        // no embedded Templates struct — building it when has_embed is true
        // is wasted work, since that branch of view() never reaches vc.index.
        // views_dir = null: c.view() fails with ViewsNotConfigured, so
        // there is nothing to scan (and no warning to print).
        if (cfg.views_dir) |views_dir| {
            s.views_index = views_mod.buildIndex(io, std.heap.smp_allocator, views_dir) catch |err| blk: {
                std.log.warn("views index for \"{s}\" not built: {s}", .{ views_dir, @errorName(err) });
                break :blk null;
            };
            if (ctx_mod.embed_skipped) noteTemplatesFromDisk(views_dir);
        }
    }

    health_mod.init();

    // Liveness probe (load balancers, reverse proxies): no login, not logged on success.
    _ = s.get("/up", health_mod.up, .{ .public = true, .quiet_log = true });
    _ = s.get("/_spider/health", health_mod.health, .{ .public = true, .quiet_log = true });

    return s;
}

/// Said when the binary runs on the default config while a
/// spider.config.zig sits in the working directory: the build did not
/// register it as the `spider_config` import, so its settings are ignored.
fn noteConfigNotBuilt(io: std.Io) void {
    std.Io.Dir.cwd().access(io, "spider.config.zig", .{}) catch return;
    std.log.warn(
        "spider.config.zig is in the working directory, but this binary was built without it: " ++
            "its settings are ignored and the defaults apply. Register it in build.zig as the " ++
            "\"spider_config\" import of the spider module (spider new does).",
        .{},
    );
}

/// Said once when an app that embeds its templates runs a build that reads
/// them from disk: this binary needs the directory beside it.
fn noteTemplatesFromDisk(views_dir: []const u8) void {
    std.debug.print(
        "[spider] templates are read from \"{s}\" on every request (Debug build): edits need no rebuild.\n" ++
            "[spider] A release build (-Doptimize=ReleaseSafe/Fast/Small) embeds them; " ++
            "`.templates = .embedded` on the spider dependency does so in every build.\n",
        .{views_dir},
    );
}

/// The same server as `spider.app(.{})`, with the config given in code
/// instead of read from `spider.config.zig` (tests, small programs). It
/// has no decorations.
pub fn appWithConfig(config: Config) Server(EmptyDeco) {
    var s = Server(EmptyDeco).init();
    s.config = config;
    s.static_config = .{ .dir = config.static_dir orelse "", .prefix = "/", .max_file_bytes = config.static_max_file_bytes };
    var threaded = std.Io.Threaded.init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    if (!ctx_mod.has_embed) {
        if (config.views_dir) |views_dir| {
            s.views_index = views_mod.buildIndex(io, std.heap.smp_allocator, views_dir) catch |err| blk: {
                std.log.warn("views index for \"{s}\" not built: {s}", .{ views_dir, @errorName(err) });
                break :blk null;
            };
            if (ctx_mod.embed_skipped) noteTemplatesFromDisk(views_dir);
        }
    }

    health_mod.init();

    // Liveness probe (load balancers, reverse proxies): no login, not logged on success.
    _ = s.get("/up", health_mod.up, .{ .public = true, .quiet_log = true });
    _ = s.get("/_spider/health", health_mod.health, .{ .public = true, .quiet_log = true });

    return s;
}
