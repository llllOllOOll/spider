//! Internal: Spider served by Dragonfly (`-Dserver=dragonfly`). Dragonfly
//! reads the requests and writes the responses; Spider answers each one
//! with the lifecycle the std server uses too (`app.answer`): static
//! files, the dev reload, the origin check, the route and its middleware
//! chain. An SSE stream is a response Dragonfly frames, sent piece by piece
//! (`Ctx._stream_out`). A handler that speaks on the connection itself
//! (WebSocket, a stream route) takes it over through `Ctx.rawStream`.
const std = @import("std");
const dragonfly = @import("dragonfly");
const app = @import("app.zig");
const ctx_mod = @import("context.zig");
const Config = @import("../internal/config.zig").Config;
const Watchdog = @import("watchdog.zig").Watchdog;
const timed_stream = @import("timed_stream.zig");

const Request = dragonfly.handler.Request;
const Response = dragonfly.handler.Response;

/// Serves `site` on `listener` until the server shuts down. The listener
/// is the server's from then on: it closes it. A connection a handler
/// takes over (WebSocket, a stream route) goes to `watchdog`, which bounds its
/// writes as the std server's connections are bounded.
pub fn run(site: app.Site, watchdog: *Watchdog, listener: std.Io.net.Server, placing: Placing) !void {
    var adapter: Adapter = .{ .site = site, .watchdog = watchdog };
    const config = dragonfly.limits.validate(configOf(site.config)) catch |err| {
        var buffer: [128]u8 = undefined;
        std.log.err("spider: the server's limits are not valid: {s}", .{dragonfly.limits.problem(configOf(site.config), &buffer) orelse "?"});
        return err;
    };
    var server: dragonfly.server.Server(Adapter) = undefined;
    try server.init(site.gpa, site.io, &adapter, config, .{
        .listen = .{ .listener = listener },
        // Several accept from the one socket.
        .workers = site.config.workers orelse placing.workers,
        .placement = placing.placement,
    });
    defer server.deinit();
    try server.run();
}

/// How Dragonfly's tasks are shared among the runtime's threads.
pub const Placing = struct {
    /// Given on a runtime whose tasks stay on their thread.
    placement: dragonfly.server.Placement = .{},
    /// The workers when `Config.workers` does not say: one, or one for
    /// each thread when the tasks are placed.
    workers: usize = 1,
};

/// Spider's settings as Dragonfly's ceilings and deadlines.
fn configOf(config: Config) dragonfly.limits.Config {
    return .{
        .limits = .{
            .body_bytes = config.max_body_bytes,
            .request_memory_retain_bytes = config.request_memory_retain,
            .connections = config.max_connections,
            .memory_bytes = config.connections_memory_bytes,
        },
        .deadlines = .{
            .idle_ms = deadline(config.keepalive_timeout_ms),
            .head_ms = deadline(config.header_timeout_ms),
            .body_read_ms = deadline(config.body_timeout_ms),
            .write_ms = deadline(config.stream_write_timeout_ms),
        },
    };
}

/// Spider's 0 turns a deadline off; Dragonfly bounds every wait, so off
/// is a day.
fn deadline(ms: u32) i64 {
    return if (ms == 0) std.time.ms_per_day else ms;
}

/// The application Dragonfly calls for every request.
const Adapter = struct {
    site: app.Site,
    watchdog: *Watchdog,

    pub fn serve(adapter: *Adapter, request: *Request, response: *Response) !void {
        const site = adapter.site;
        // Writes to a taken connection wait on a timer here (timed_stream).
        timed_stream.markServing();
        const arena = request.arena;
        const method = std.meta.stringToEnum(std.http.Method, request.method) orelse
            return response.send(501, &.{}, "Not Implemented");

        var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (request.fields) |field| try app.addHeader(&headers, arena, field.name, field.value);
        const request_id = app.makeRequestId(site.io, arena, headers);

        // 100-continue is Dragonfly's; any other expectation is refused, as
        // the std server does.
        if (headerValue(headers, "Expect")) |expect| {
            if (request.version == .http_1_1 and !std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                std.log.warn("rid={s} {s} {s}: unknown Expect header refused", .{ request_id, request.method, request.target });
                return response.send(417, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "Expectation Failed");
            }
        }

        const body = readBody(request, headers) catch |err| switch (err) {
            // A body that stopped arriving, or whose client hung up while
            // sending it: 400, with the cause in the log, and the
            // connection closes (it is not at a request's start).
            error.Timeout, error.PeerGone => {
                std.log.warn("rid={s} {s} {s}: could not read request body: {s}", .{ request_id, request.method, request.target, @errorName(err) });
                return response.send(400, &.{
                    .{ .name = "Content-Type", .value = "text/plain" },
                    .{ .name = "X-Request-Id", .value = request_id },
                }, "Could not read request body");
            },
            // Answered by Dragonfly: 413, 400.
            else => return err,
        };

        var taking: Taking = .{ .response = response, .watchdog = adapter.watchdog };
        defer taking.end();
        const target = request.target;
        var incoming: app.Incoming = .{
            .request = stdRequest(method, request, headers),
            .target = target,
            .path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target,
            .headers = headers,
            .body = body,
            .request_id = request_id,
            // Its address only: the socket is lent when a handler takes it.
            .stream = .{ .socket = .{ .handle = undefined, .address = request.conn.peer } },
            .watch = &taking.watch,
            .take_over = .{ .context = &taking, .take = Taking.take },
            .stream_out = .{ .context = response, .startFn = Streaming.start, .writeFn = Streaming.write, .endFn = Streaming.end },
        };
        switch (app.answer(site, arena, &incoming)) {
            .taken => {},
            .respond => |reply| {
                const fields = try arena.alloc(dragonfly.handler.Field, reply.headers.len);
                for (reply.headers, fields) |header, *field| field.* = .{ .name = header.name, .value = header.value };
                try response.send(@backingInt(reply.status), fields, reply.body);
            },
        }
    }
};

/// The whole body, read before the handler runs, as the std server does.
/// Dragonfly refuses a body past `max_body_bytes` (413).
fn readBody(request: *Request, headers: std.StringHashMapUnmanaged([]const u8)) !?[]const u8 {
    var body: std.ArrayList(u8) = .empty;
    if (headerValue(headers, "Content-Length")) |length| {
        const declared = std.fmt.parseInt(usize, length, 10) catch 0;
        try body.ensureTotalCapacity(request.arena, declared);
    }
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const n = try request.body.read(&buffer);
        if (n == 0) break;
        try body.appendSlice(request.arena, buffer[0..n]);
    }
    return if (body.items.len == 0) null else body.items;
}

/// The head `Ctx.request` holds: Spider reads its method and target.
fn stdRequest(method: std.http.Method, request: *Request, headers: std.StringHashMapUnmanaged([]const u8)) std.http.Server.Request {
    return .{
        .server = undefined,
        .head_buffer = "",
        .head = .{
            .method = method,
            .target = request.target,
            .version = if (request.version == .http_1_1) .@"HTTP/1.1" else .@"HTTP/1.0",
            .expect = null,
            .content_type = headerValue(headers, "Content-Type"),
            .content_length = if (headerValue(headers, "Content-Length")) |length| std.fmt.parseInt(u64, length, 10) catch null else null,
            .transfer_encoding = .none,
            .transfer_compression = .identity,
            .keep_alive = true,
        },
    };
}

/// A response sent piece by piece (an SSE stream): Dragonfly frames it,
/// bounds each write and keeps the socket.
const Streaming = struct {
    const max_fields = 8;

    fn start(context: *anyopaque, status: std.http.Status, headers: []const std.http.Header) anyerror!void {
        const response: *Response = @ptrCast(@alignCast(context));
        var fields: [max_fields]dragonfly.handler.Field = undefined;
        if (headers.len > max_fields) return error.TooManyHeaders;
        for (headers, fields[0..headers.len]) |header, *field| field.* = .{ .name = header.name, .value = header.value };
        try response.start(@backingInt(status), fields[0..headers.len], null);
    }

    fn write(context: *anyopaque, bytes: []const u8) anyerror!void {
        const response: *Response = @ptrCast(@alignCast(context));
        try response.write(bytes);
    }

    fn end(context: *anyopaque) void {
        const response: *Response = @ptrCast(@alignCast(context));
        response.end() catch {};
    }
};

/// A request's connection, while a handler may take it over: once taken,
/// it is in the watchdog until the request ends (Dragonfly closes it then).
const Taking = struct {
    response: *Response,
    watchdog: *Watchdog,
    watch: Watchdog.Entry = .{ .fd = undefined },
    watched: bool = false,

    fn take(context: *anyopaque) anyerror!std.Io.net.Stream {
        const taking: *Taking = @ptrCast(@alignCast(context));
        // A WebSocket client waits for the 101 before it sends anything:
        // no bytes are left over.
        const taken = try taking.response.takeOver();
        taking.watch.fd = taken.stream.socket.handle;
        taking.watchdog.add(&taking.watch);
        taking.watched = true;
        return taken.stream;
    }

    fn end(taking: *Taking) void {
        if (taking.watched) taking.watchdog.remove(&taking.watch);
    }
};

fn headerValue(headers: std.StringHashMapUnmanaged([]const u8), name: []const u8) ?[]const u8 {
    var it = headers.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) return entry.value_ptr.*;
    }
    return null;
}
