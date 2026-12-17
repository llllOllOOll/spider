//! `spider.Sse`: one Server-Sent Events stream, as the handler of an SSE
//! route receives it. The handler subscribes the stream to channels and
//! waits; the rest of the app publishes through the hub (`c.sseHub()`).

const std = @import("std");
const posix = std.posix;
const net = std.Io.net;
const Hub = @import("hub.zig").Hub;
const Out = @import("hub.zig").Out;
const Sink = @import("sink.zig").Sink;
const StreamOut = @import("../core/context.zig").StreamOut;
const Ctx = @import("../core/context.zig").Ctx;
const Response = @import("../core/context.zig").Response;
const Handler = @import("../routing/router.zig").Handler;

/// One open SSE stream. An SSE handler (`Server.sse`, `Group.sse`) receives
/// it after the response headers went out: it picks the channels, then calls
/// `wait()` so the stream stays open. When the handler returns, the
/// connection is closed.
///
/// ```zig
/// fn events(sse: *spider.Sse) !void {
///     const room = sse.param("room") orelse "lobby";
///     const channel = try std.fmt.allocPrint(sse.arena, "room:{s}", .{room});
///     try sse.joinWithReplay(channel);
///     sse.wait();
/// }
/// ```
///
/// Events for the channel come from anywhere in the app:
/// `c.sseHub().emitTo("room:lobby", "message", .{ .text = "hi" })`.
///
/// An error returned by the handler ends the stream. Nothing can be answered
/// any more, so the server logs it at `warn` with the request id and the
/// path; an error that only says the client went away (a failed write, a
/// closed connection) is not logged.
///
/// A page of another site can read the stream only when the app lists its
/// origin in `Config.sse_allowed_origins`: the response then carries
/// `Access-Control-Allow-Origin` for that origin (`*` when the list has `*`).
pub const Sse = struct {
    _stream: net.Stream,
    /// Set when the server keeps the socket: the stream goes through it.
    _sink: ?*Sink = null,
    _hub: *Hub,
    _conn_id: u64,
    /// The channel given to `join`, or the first one given to `subscribe`. Empty before that.
    channel: []const u8 = "",
    /// The request's params at the time the stream opened: route segments and
    /// what the middlewares set (the `_auth_*` values). See `param`.
    params: std.StringHashMapUnmanaged([]const u8) = .{},
    /// The request headers. See `header` for a lookup that ignores case.
    headers: std.StringHashMapUnmanaged([]const u8) = .{},
    /// Lives as long as the stream. Channel names given to `join` belong here.
    arena: std.mem.Allocator,
    /// The server's Io.
    io: std.Io,

    /// Sends the event `event`, with `data` as JSON, to this connection only.
    /// It carries no event id and is not recorded for replay. Fails with the
    /// write error when the client is gone.
    pub fn send(self: *Sse, event: []const u8, data: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(self.arena, data, .{});
        defer self.arena.free(json);
        try self.writeFrame(Hub.sendSse, .{ event, json });
    }

    /// send() for HTML: `html` goes out as is (not JSON-encoded), one
    /// `data:` line per line, for htmx's SSE extension: a named event for
    /// htmx 2 (`sse-swap`), `""` as `event` for htmx 4, which swaps only a
    /// message without a name.
    pub fn sendHtml(self: *Sse, event: []const u8, html: []const u8) !void {
        try self.writeFrame(Hub.sendSse, .{ event, html });
    }

    /// Writes through the Hub's per-connection lock when this connection is
    /// registered (so it can't interleave with a concurrent emitTo/heartbeat
    /// on the same socket); falls back to a direct write otherwise.
    fn writeFrame(self: *Sse, comptime writeFn: anytype, args: anytype) !void {
        self._hub.writeToConn(self._conn_id, writeFn, args) catch |err| switch (err) {
            error.UnknownConnection => {
                const direct: Hub.Connection = .{ .id = self._conn_id, .stream = self._stream, .sink = self._sink };
                return @call(.auto, writeFn, .{ self._hub, &direct } ++ args);
            },
            else => return err,
        };
    }

    /// Sends "retry: {ms}\n\n" — tells the client's EventSource how long to
    /// wait before reconnecting after a drop. Every stream already announces
    /// `Hub.default_retry_ms` (3 seconds) when it opens; this replaces it.
    /// Safe to call more than once (e.g. to change it mid-connection); the
    /// client applies whatever the most recently received retry: field said.
    pub fn setRetry(self: *Sse, ms: u64) !void {
        try self.writeFrame(writeRetry, .{ms});
    }

    fn writeRetry(hub: *Hub, to: *const Hub.Connection, ms: u64) !void {
        var write_buf: [64]u8 = undefined;
        var sw = Out.init(hub, to, &write_buf);
        const writer = sw.writer();
        try writer.print("retry: {d}\n\n", .{ms});
        try writer.flush();
    }

    /// Makes `channel` the only channel of this connection: what
    /// `Hub.emitTo(channel, ...)` sends then reaches it, and the channels it had
    /// are dropped. The name is copied: the caller's buffer may be reused.
    pub fn join(self: *Sse, channel: []const u8) !void {
        // The stream and the hub keep the name for as long as the
        // connection lives: a copy of their own, since a handler usually
        // builds it in a buffer that does not last.
        const owned = try self.arena.dupe(u8, channel);
        self.channel = owned;
        try self._hub.updateChannel(self._conn_id, owned);
        // On the channel: from here on the client may see the stream open.
        self.open();
    }

    /// Sends the response head if nothing was sent yet. The stream calls it
    /// by itself once the handler listens (`join`, `subscribe`, `wait`) and
    /// before the first event; a handler that does long work before any of
    /// those may call it to answer the client sooner.
    pub fn open(self: *Sse) void {
        self._hub.open(self._conn_id) catch {};
    }

    /// join() plus replay: if the client reconnected with a Last-Event-ID
    /// header, immediately re-sends every event this channel recorded after
    /// that id (bounded history: the last 50 events of the channel, at most
    /// 5 minutes old), so a dropped connection doesn't silently miss events
    /// between reconnects. No-op replay (just a plain join) if there's no
    /// Last-Event-ID header or nothing newer is in history.
    pub fn joinWithReplay(self: *Sse, channel: []const u8) !void {
        try self.join(channel);
        const last_id = self.lastEventId() orelse return;
        const entries = try self._hub.historySince(self.arena, channel, last_id);
        for (entries) |e| {
            try self.sendRaw(e.id, e.event, e.data);
        }
    }

    /// Adds `channel` to this connection's subscriptions, keeping the ones it
    /// already has (unlike join(), which replaces them). Lets one EventSource
    /// carry several channels — browsers cap HTTP/1.1 connections per origin
    /// at 6, so one EventSource per channel per tab runs out after a few tabs.
    /// The name is copied; the `channel` field holds the first one given.
    pub fn subscribe(self: *Sse, channel: []const u8) !void {
        try self.addChannel(channel);
        self.open();
    }

    fn addChannel(self: *Sse, channel: []const u8) !void {
        try self._hub.addChannel(self._conn_id, channel);
        if (self.channel.len == 0) self.channel = try self.arena.dupe(u8, channel);
    }

    /// subscribe() to every channel, then replay what the client missed
    /// across all of them (Last-Event-ID is hub-wide, so one id covers every
    /// channel), in the original emit order.
    pub fn subscribeWithReplay(self: *Sse, channels: []const []const u8) !void {
        // On every channel first, then open: the client must not see the
        // stream while some of its channels are still to come.
        for (channels) |ch| try self.addChannel(ch);
        self.open();
        const last_id = self.lastEventId() orelse return;

        var all: std.ArrayListUnmanaged(Hub.HistoryEntry) = .empty;
        for (channels) |ch| {
            try all.appendSlice(self.arena, try self._hub.historySince(self.arena, ch, last_id));
        }
        std.mem.sort(Hub.HistoryEntry, all.items, {}, struct {
            fn lt(_: void, a: Hub.HistoryEntry, b: Hub.HistoryEntry) bool {
                return a.id < b.id;
            }
        }.lt);
        for (all.items) |e| try self.sendRaw(e.id, e.event, e.data);
    }

    /// `join` on the channel `user:<user_id>`, the one `Hub.notifyUser(user_id,
    /// ...)` sends to. Like `join`, it replaces the channels the connection had.
    pub fn joinUser(self: *Sse, user_id: u64) !void {
        // Must outlive this call — join() stores the slice on self.channel
        // and in the Hub's connection list for the connection's whole
        // lifetime. A stack buffer here would leave both as dangling slices
        // the moment this function returns (caught by a hanging test: the
        // Hub compares garbage bytes against a freshly-built channel name
        // and never finds a match, so nothing is ever delivered).
        const channel = try std.fmt.allocPrint(self.arena, "user:{d}", .{user_id});
        try self.join(channel);
    }

    /// A request param by name: a route segment (`:room`) or a value a
    /// middleware set, such as `_auth_sub`. Null when there is none.
    pub fn param(self: *Sse, key: []const u8) ?[]const u8 {
        return self.params.get(key);
    }

    /// A request header by name, ignoring case, as `Ctx.header` does. Null
    /// when the request did not send it.
    pub fn header(self: *Sse, name: []const u8) ?[]const u8 {
        var iter = self.headers.iterator();
        while (iter.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) {
                return entry.value_ptr.*;
            }
        }
        return null;
    }

    /// A cookie of the request by name, read from its `Cookie` header as
    /// `Ctx.cookie` does. The value comes as it was sent, not decoded. Null
    /// when there is no such cookie.
    pub fn cookie(self: *Sse, name: []const u8) ?[]const u8 {
        const cookie_header = self.header("Cookie") orelse return null;
        var it = std.mem.splitScalar(u8, cookie_header, ';');
        while (it.next()) |pair| {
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

    /// The Last-Event-ID header the browser sends automatically on
    /// reconnect, once it has seen at least one "id:" line — null if absent
    /// or not a valid integer.
    pub fn lastEventId(self: *Sse) ?u64 {
        const raw = self.header("Last-Event-ID") orelse return null;
        return std.fmt.parseInt(u64, raw, 10) catch null;
    }

    /// Writes a pre-formatted "id: N\nevent: X\ndata: Y\n\n" frame — used by
    /// joinWithReplay() to resend history entries verbatim (already-recorded
    /// event/data strings, not re-serialized).
    fn sendRaw(self: *Sse, id: u64, event: []const u8, data: []const u8) !void {
        try self.writeFrame(Hub.sendSseWithId, .{ id, event, data });
    }

    /// Blocks until the client closes the connection or the hub drops it (a
    /// failed write). Call it last: it is what keeps the handler, and so the
    /// stream, alive.
    pub fn wait(self: *Sse) void {
        self.open();
        if (self._sink) |sink| return sink.wait(self.io);
        var buf: [1]u8 = undefined;
        var read_buf: [256]u8 = undefined;
        var reader = net.Stream.Reader.init(self._stream, self.io, &read_buf);
        _ = reader.interface.readSliceAll(&buf) catch {};
    }
};

/// What `Access-Control-Allow-Origin` says for a request from `origin`
/// (its Origin header, if any), given the origins the app allows: the
/// origin itself when it is listed, `*` when the list has `*`, or null:
/// no header, and the browser keeps the stream from the other site's page.
fn corsOrigin(allowed: []const []const u8, origin: ?[]const u8) ?[]const u8 {
    for (allowed) |entry| {
        if (std.mem.eql(u8, entry, "*")) return "*";
    }
    const from = origin orelse return null;
    // A header value goes back out: nothing that could start another line.
    if (std.mem.indexOfAny(u8, from, "\r\n") != null) return null;
    for (allowed) |entry| {
        if (std.ascii.eqlIgnoreCase(entry, from)) return from;
    }
    return null;
}

// internal: true for the errors a handler returns only because its client
// went away: every stream ends that way, and it is not worth a log line.
// The WebSocket wrapper in core/app.zig uses it too.
pub fn isDisconnect(err: anyerror) bool {
    return switch (err) {
        error.WriteFailed,
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        error.EndOfStream,
        error.AlreadyClosed,
        error.UnknownConnection,
        error.Canceled,
        => true,
        else => false,
    };
}

// Shared by Server.sse() and Group.sse() — kept here (not in core/app.zig)
// so routing/group.zig can use it without importing app.zig, which would
// create a circular import (app.zig already imports group.zig for
// mount()'s parameter type).
// internal: wraps an SSE handler into a route handler, for `Server.sse` and `Group.sse`.
pub fn buildHandler(comptime handler: fn (*Sse) anyerror!void) Handler {
    const W = struct {
        // internal: the route handler `buildHandler` returns.
        pub fn call(ctx: *Ctx) anyerror!Response {
            const hub = ctx._sse_hub orelse return ctx.text("", .{});
            if (ctx._stream_out) |out| {
                ctx.streamStarted();
                return streamed(ctx, hub, out);
            }

            // The answer's head is written here and sent later: with the
            // first thing the stream carries, or when the handler says it
            // is listening (join, subscribe, wait). Sent at once, a client
            // saw the stream as open while its handler was still on its
            // way to a channel, and an event emitted in between was lost.
            var head: std.ArrayList(u8) = .empty;
            try head.appendSlice(ctx.arena, "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: text/event-stream\r\n" ++
                "Cache-Control: no-cache\r\n" ++
                "Connection: keep-alive\r\n");
            // Another site may read the stream only when the app listed it
            // (Config.sse_allowed_origins). The answer names that origin, so
            // it differs per origin: Vary keeps caches from mixing them.
            if (corsOrigin(ctx._sse_allowed_origins, ctx.header("Origin"))) |origin| {
                try head.print(ctx.arena, "Access-Control-Allow-Origin: {s}\r\n", .{origin});
                if (!std.mem.eql(u8, origin, "*")) try head.appendSlice(ctx.arena, "Vary: Origin\r\n");
            }
            // Then a sensible default, so that the browser's EventSource
            // does not fall back to its own unspecified reconnect delay;
            // `sse.setRetry(ms)` in the handler replaces it.
            try head.print(ctx.arena, "\r\nretry: {d}\n\n", .{Hub.default_retry_ms});

            const conn_id = newConnId(ctx._io);

            const raw = try ctx.rawStream();
            try hub.add(.{
                .id = conn_id,
                .stream = raw,
                .type = .sse,
                .watch = ctx._watch,
                .head = head.items,
            });
            defer hub.remove(conn_id);

            var sse = Sse{
                ._stream = raw,
                ._hub = hub,
                ._conn_id = conn_id,
                .params = ctx.params,
                .headers = ctx._headers,
                .arena = ctx.arena,
                .io = ctx._io,
            };

            // A handler that returns without having sent or joined anything
            // still answers: the head goes out before the stream ends.
            defer hub.open(conn_id) catch {};

            run(ctx, &sse);
            return Response{ .raw = true };
        }

        /// The same route on a server that keeps the socket: the stream is
        /// a response it frames, written through the hub piece by piece.
        fn streamed(ctx: *Ctx, hub: *Hub, out: StreamOut) anyerror!Response {
            var answer: Streamed = .{ .out = out, .cors = corsOrigin(ctx._sse_allowed_origins, ctx.header("Origin")) };
            answer.sink = .{ .context = &answer, .writeFn = Streamed.write };
            defer answer.sink.deinit();
            // What closes the body, after everything the handler sent and
            // what other threads queued for it.
            defer if (answer.started) out.endFn(out.context);
            defer answer.sink.finish(ctx._io);

            const conn_id = newConnId(ctx._io);
            try hub.add(.{
                .id = conn_id,
                .stream = ctx._stream,
                .sink = &answer.sink,
                .type = .sse,
                .head = std.fmt.comptimePrint("retry: {d}\n\n", .{Hub.default_retry_ms}),
            });
            defer hub.remove(conn_id);

            var sse = Sse{
                ._stream = ctx._stream,
                ._sink = &answer.sink,
                ._hub = hub,
                ._conn_id = conn_id,
                .params = ctx.params,
                .headers = ctx._headers,
                .arena = ctx.arena,
                .io = ctx._io,
            };
            defer hub.open(conn_id) catch {};

            run(ctx, &sse);
            return Response{ .raw = true };
        }

        fn run(ctx: *Ctx, sse: *Sse) void {
            handler(sse) catch |err| {
                // The response is already a stream: nothing can be answered
                // any more, so the log is the only place the error shows.
                if (!isDisconnect(err)) std.log.warn("rid={s} GET {s}: the SSE handler ended with error.{s}", .{ ctx.requestId(), ctx.getPath(), @errorName(err) });
            };
        }
    };
    return W.call;
}

fn newConnId(io: std.Io) u64 {
    var rand_buf: [8]u8 = undefined;
    std.Io.random(io, &rand_buf);
    return std.mem.readInt(u64, &rand_buf, .little);
}

/// An SSE answer the server frames: the head goes out with the first
/// piece, so a client does not see the stream open before its handler
/// listens, as on a socket.
const Streamed = struct {
    out: StreamOut,
    cors: ?[]const u8,
    started: bool = false,
    sink: Sink = undefined,

    fn write(context: *anyopaque, bytes: []const u8) anyerror!void {
        const answer: *Streamed = @ptrCast(@alignCast(context));
        if (!answer.started) {
            try answer.start();
            answer.started = true;
        }
        try answer.out.writeFn(answer.out.context, bytes);
    }

    fn start(answer: *Streamed) !void {
        var headers: [5]std.http.Header = undefined;
        headers[0] = .{ .name = "Content-Type", .value = "text/event-stream" };
        headers[1] = .{ .name = "Cache-Control", .value = "no-cache" };
        // When the handler returns the connection closes, as on a socket:
        // it is how a client tells a stream that ended from one that stalls.
        headers[2] = .{ .name = "Connection", .value = "close" };
        var n: usize = 3;
        // The same rule as on a socket: only a listed origin is named.
        if (answer.cors) |origin| {
            headers[n] = .{ .name = "Access-Control-Allow-Origin", .value = origin };
            n += 1;
            if (!std.mem.eql(u8, origin, "*")) {
                headers[n] = .{ .name = "Vary", .value = "Origin" };
                n += 1;
            }
        }
        try answer.out.startFn(answer.out.context, .ok, headers[0..n]);
    }
};

// =============================================================================
// Tests
// =============================================================================
// Sse itself had zero coverage before this — Hub (hub.zig) already had a
// decent suite for join/broadcast/emit/remove at the connection-list level,
// but nothing exercised the Sse wrapper methods (send/join/joinUser/param)
// directly. These construct a Sse by hand (not through buildHandler, which
// needs a full Ctx/HTTP handshake) over a real socketpair, mirroring the
// pattern hub.zig's own tests already use.

const testing = std.testing;

fn makeSocketPair() ![2]net.Socket {
    // A Unix socket pair; Windows has none (the end-to-end tests cover
    // these paths there with real sockets).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fds: [2]posix.fd_t = undefined;
    const rc = posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0, &fds);
    if (rc != 0) return error.Unexpected;
    return .{
        net.Socket{ .handle = fds[0], .address = .{ .ip4 = .{ .bytes = [4]u8{ 0, 0, 0, 0 }, .port = 0 } } },
        net.Socket{ .handle = fds[1], .address = .{ .ip4 = .{ .bytes = [4]u8{ 0, 0, 0, 0 }, .port = 0 } } },
    };
}

// ── Baseline: current behavior (send/join/joinUser/param) ──────────────────

test "Sse: send writes 'event: X\\ndata: Y\\n\\n' wire format" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    defer sockets[0].close(io);
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.send("greeting", .{ .msg = "hi" });

    const expected = "event: greeting\ndata: {\"msg\":\"hi\"}\n\n";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

test "Sse: join updates the connection's channel on the Hub" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    // sockets[0] is handed to the Hub below and stays registered for the
    // whole test — Hub.deinit() closes it, so closing it again here would
    // double-close (crashes as EBADF in debug builds).
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.join("room:42");
    try testing.expectEqualStrings("room:42", sse.channel);

    // Confirms the Hub-side channel really updated, not just the local field —
    // emitTo("room:42", ...) must actually reach this connection now.
    hub.emitTo("room:42", "notice", .{ .text = "hi" });

    // emitTo() now prefixes every channel event with "id: N\n" (incrementing
    // per channel) ahead of "event: ".
    const expected = "id: 1\nevent: ";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

test "Sse: join to a different channel does not receive emitTo on the old one" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    // sockets[0] stays Hub-registered — see the send-format test above.
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .channel = "room:old", .type = .sse });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .channel = "room:old",
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.join("room:new");

    // Nothing should arrive on the old channel anymore.
    hub.emitTo("room:old", "should-not-arrive", .{});
    try (net.Stream{ .socket = sockets[0] }).shutdown(io, .send);
}

test "Sse: joinUser joins the 'user:{id}' channel" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    // sockets[0] is handed to the Hub below and stays registered for the
    // whole test — Hub.deinit() closes it, so closing it again here would
    // double-close (crashes as EBADF in debug builds).
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.joinUser(99);
    try testing.expectEqualStrings("user:99", sse.channel);

    hub.notifyUser(99, "private", .{});

    // notifyUser() routes through emitTo(), which now prefixes every channel
    // event with "id: N\n" ahead of "event: ".
    const expected = "id: 1\nevent: ";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

test "Sse: param returns the value for a known key and null for an unknown one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var params: std.StringHashMapUnmanaged([]const u8) = .{};
    try params.put(arena.allocator(), "_auth_sub", "abc-123");

    var sse = Sse{
        ._stream = undefined,
        ._hub = &hub,
        ._conn_id = 1,
        .params = params,
        .arena = arena.allocator(),
        .io = io,
    };

    try testing.expectEqualStrings("abc-123", sse.param("_auth_sub").?);
    try testing.expectEqual(@as(?[]const u8, null), sse.param("team_id"));
}

// ── id: field (was the TDD red spec, now implemented in Hub.emitTo) ────────

test "Sse: emitTo includes an incrementing id: line" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    // sockets[0] stays Hub-registered — see the send-format test above.
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .channel = "room:1", .type = .sse });

    hub.emitTo("room:1", "notice", .{ .text = "first" });
    hub.emitTo("room:1", "notice", .{ .text = "second" });

    var buf: [256]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);

    const expected_first = "id: 1\nevent: notice\ndata: {\"text\":\"first\"}\n\n";
    try reader.interface.readSliceAll(buf[0..expected_first.len]);
    try testing.expectEqualStrings(expected_first, buf[0..expected_first.len]);

    const expected_second = "id: 2\nevent: notice\ndata: {\"text\":\"second\"}\n\n";
    try reader.interface.readSliceAll(buf[0..expected_second.len]);
    try testing.expectEqualStrings(expected_second, buf[0..expected_second.len]);
}

// ── retry: field ─────────────────────────────────────────────────────────

test "Sse: setRetry writes a retry: line" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    defer sockets[0].close(io);
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.setRetry(5000);

    const expected = "retry: 5000\n\n";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

// ── Headers / cookies ────────────────────────────────────────────────────

fn testSseWithHeaders(hub: *Hub, arena: std.mem.Allocator, io: std.Io, pairs: []const [2][]const u8) !Sse {
    var headers: std.StringHashMapUnmanaged([]const u8) = .{};
    for (pairs) |p| try headers.put(arena, p[0], p[1]);
    return Sse{
        ._stream = undefined,
        ._hub = hub,
        ._conn_id = 1,
        .headers = headers,
        .arena = arena,
        .io = io,
    };
}

test "Sse: header is case-insensitive and returns null for unknown names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var sse = try testSseWithHeaders(&hub, arena.allocator(), io, &.{
        .{ "Last-Event-ID", "42" },
    });

    try testing.expectEqualStrings("42", sse.header("last-event-id").?);
    try testing.expectEqualStrings("42", sse.header("Last-Event-ID").?);
    try testing.expectEqual(@as(?[]const u8, null), sse.header("X-Missing"));
}

test "Sse: cookie parses the Cookie header, mirroring Ctx.cookie()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var sse = try testSseWithHeaders(&hub, arena.allocator(), io, &.{
        .{ "Cookie", "active_org=abc; session=xyz" },
    });

    try testing.expectEqualStrings("abc", sse.cookie("active_org").?);
    try testing.expectEqualStrings("xyz", sse.cookie("session").?);
    try testing.expectEqual(@as(?[]const u8, null), sse.cookie("missing"));
}

test "Sse: cookie returns null when there is no Cookie header at all" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var sse = try testSseWithHeaders(&hub, arena.allocator(), io, &.{});
    try testing.expectEqual(@as(?[]const u8, null), sse.cookie("anything"));
}

test "Sse: lastEventId parses Last-Event-ID as an integer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var sse = try testSseWithHeaders(&hub, arena.allocator(), io, &.{
        .{ "Last-Event-ID", "7" },
    });
    try testing.expectEqual(@as(?u64, 7), sse.lastEventId());
}

test "Sse: lastEventId is null when the header is missing or not a number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    var missing = try testSseWithHeaders(&hub, arena.allocator(), io, &.{});
    try testing.expectEqual(@as(?u64, null), missing.lastEventId());

    var invalid = try testSseWithHeaders(&hub, arena.allocator(), io, &.{
        .{ "Last-Event-ID", "not-a-number" },
    });
    try testing.expectEqual(@as(?u64, null), invalid.lastEventId());
}

// ── joinWithReplay (Last-Event-ID replay) ───────────────────────────────

test "Sse: joinWithReplay resends only events missed since Last-Event-ID" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    // Two events happen on the channel before this connection ever joins —
    // as if a previous connection on the same channel had already seen id 1.
    hub.emitTo("room:1", "a", .{ .n = 1 });
    hub.emitTo("room:1", "b", .{ .n = 2 });

    const sockets = try makeSocketPair();
    // sockets[0] becomes Hub-registered inside joinWithReplay -> join() below.
    defer sockets[1].close(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var headers: std.StringHashMapUnmanaged([]const u8) = .{};
    try headers.put(arena.allocator(), "Last-Event-ID", "1");

    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });
    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .headers = headers,
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.joinWithReplay("room:1");

    // Only event "b" (id 2) should have been replayed — id 1 is already
    // known to the client per its own Last-Event-ID.
    const expected = "id: 2\nevent: b\ndata: {\"n\":2}\n\n";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

test "Sse: joinWithReplay without a Last-Event-ID header just joins, no replay" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    hub.emitTo("room:1", "a", .{ .n = 1 });

    const sockets = try makeSocketPair();
    // sockets[0] becomes Hub-registered below — see "Hub: add increases
    // count" in hub.zig for why it must not also get its own defer close.
    defer sockets[1].close(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });
    var sse = Sse{
        ._stream = .{ .socket = sockets[0] },
        ._hub = &hub,
        ._conn_id = 1,
        .arena = arena.allocator(),
        .io = io,
    };

    try sse.joinWithReplay("room:1");
    try testing.expectEqualStrings("room:1", sse.channel);

    // Nothing should have been sent — confirm without blocking forever.
    try (net.Stream{ .socket = sockets[0] }).shutdown(io, .send);
}

// ── subscribe / subscribeWithReplay ─────────────────────────────────────

test "Sse: subscribe keeps previous channels, join replaces them" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    defer sockets[1].close(io);
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var sse = Sse{ ._stream = .{ .socket = sockets[0] }, ._hub = &hub, ._conn_id = 1, .arena = arena.allocator(), .io = io };

    try sse.subscribe("team:1");
    try sse.subscribe("user:2");
    try testing.expectEqual(@as(usize, 1), hub.channelCount("team:1"));
    try testing.expectEqual(@as(usize, 1), hub.channelCount("user:2"));

    try sse.join("only");
    try testing.expectEqual(@as(usize, 0), hub.channelCount("team:1"));
    try testing.expectEqual(@as(usize, 0), hub.channelCount("user:2"));
    try testing.expectEqual(@as(usize, 1), hub.channelCount("only"));
}

test "Sse: subscribeWithReplay replays missed events from all channels in emit order" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();

    hub.emitTo("team:1", "c1", .{ .k = 1 }); // id 1 (client already saw it)
    hub.emitTo("user:2", "u1", .{ .k = 1 }); // id 2
    hub.emitTo("other", "x", .{ .k = 1 }); // id 3, not subscribed
    hub.emitTo("team:1", "c2", .{ .k = 1 }); // id 4

    const sockets = try makeSocketPair();
    defer sockets[1].close(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var headers: std.StringHashMapUnmanaged([]const u8) = .{};
    try headers.put(arena.allocator(), "Last-Event-ID", "1");
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });
    var sse = Sse{ ._stream = .{ .socket = sockets[0] }, ._hub = &hub, ._conn_id = 1, .headers = headers, .arena = arena.allocator(), .io = io };

    try sse.subscribeWithReplay(&.{ "team:1", "user:2" });

    const expected = "id: 2\nevent: u1\ndata: {\"k\":1}\n\nid: 4\nevent: c2\ndata: {\"k\":1}\n\n";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

test "Sse: setRetry and send go through the hub lock when registered" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    defer sockets[1].close(io);
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 7, .stream = .{ .socket = sockets[0] }, .type = .sse });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var sse = Sse{ ._stream = .{ .socket = sockets[0] }, ._hub = &hub, ._conn_id = 7, .arena = arena.allocator(), .io = io };

    try sse.setRetry(1500);
    try sse.send("hi", .{ .a = 1 });
    const expected = "retry: 1500\n\nevent: hi\ndata: {\"a\":1}\n\n";
    var buf: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualStrings(expected, &buf);
}

test "isDisconnect: a client that went away is not news, a failing handler is" {
    try std.testing.expect(isDisconnect(error.WriteFailed));
    try std.testing.expect(isDisconnect(error.BrokenPipe));
    try std.testing.expect(isDisconnect(error.AlreadyClosed));
    try std.testing.expect(!isDisconnect(error.OutOfMemory));
    try std.testing.expect(!isDisconnect(error.UniqueViolation));
    try std.testing.expect(!isDisconnect(error.Unexpected));
}

test "corsOrigin: only a listed origin, or anyone when the list says so" {
    const none: []const []const u8 = &.{};
    const one: []const []const u8 = &.{ "https://app.example.com", "http://localhost:5173" };
    const any: []const []const u8 = &.{"*"};

    try std.testing.expect(corsOrigin(none, "https://app.example.com") == null);
    try std.testing.expect(corsOrigin(none, null) == null);
    try std.testing.expectEqualStrings("https://app.example.com", corsOrigin(one, "https://app.example.com").?);
    try std.testing.expectEqualStrings("HTTPS://APP.EXAMPLE.COM", corsOrigin(one, "HTTPS://APP.EXAMPLE.COM").?);
    try std.testing.expectEqualStrings("http://localhost:5173", corsOrigin(one, "http://localhost:5173").?);
    try std.testing.expect(corsOrigin(one, "https://app.example.com.evil.example") == null);
    try std.testing.expect(corsOrigin(one, "https://app.example.com/") == null);
    try std.testing.expect(corsOrigin(one, null) == null);
    try std.testing.expectEqualStrings("*", corsOrigin(any, "https://anywhere.example").?);
    try std.testing.expectEqualStrings("*", corsOrigin(any, null).?);
}

test "join and subscribe keep their own copy of the channel name" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try makeSocketPair();
    // sockets[0] belongs to the hub from here on (Hub.deinit closes it).
    defer sockets[1].close(io);

    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    try hub.add(.{ .id = 1, .stream = .{ .socket = sockets[0] }, .type = .sse });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var sse = Sse{ ._stream = .{ .socket = sockets[0] }, ._hub = &hub, ._conn_id = 1, .arena = arena.allocator(), .io = io };

    // The way a handler builds a name: in a buffer of its own, which is
    // reused or gone once the handler moves on.
    var buf: [32]u8 = undefined;
    try sse.join(try std.fmt.bufPrint(&buf, "room:{d}", .{42}));
    @memset(&buf, 'x');
    try testing.expectEqualStrings("room:42", sse.channel);
    try testing.expectEqual(@as(usize, 1), hub.channelCount("room:42"));

    try sse.subscribe(try std.fmt.bufPrint(&buf, "user:{d}", .{7}));
    @memset(&buf, 'y');
    try testing.expectEqual(@as(usize, 1), hub.channelCount("user:7"));
    try testing.expectEqual(@as(usize, 1), hub.channelCount("room:42"));

    // subscribe on a stream that joined nothing yet: the first name is kept.
    try hub.add(.{ .id = 2, .stream = .{ .socket = sockets[0] }, .type = .sse });
    var second = Sse{ ._stream = .{ .socket = sockets[0] }, ._hub = &hub, ._conn_id = 2, .arena = arena.allocator(), .io = io };
    try second.subscribe(try std.fmt.bufPrint(&buf, "feed:{d}", .{1}));
    @memset(&buf, 'z');
    try testing.expectEqualStrings("feed:1", second.channel);
    hub.remove(2);
}
