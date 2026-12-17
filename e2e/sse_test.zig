// End-to-end tests for SSE: many simultaneous EventSource-style clients on
// one server, fan-out through the shared Hub, and normal requests staying
// responsive while SSE connections are held open.

const std = @import("std");
const spider = @import("spider");
const h = @import("../e2e_test.zig");

var port: u16 = 0;
var start_mutex: std.Io.Mutex = .init;
var started = false;

fn events(sse: *spider.Sse) !void {
    const room = sse.param("room") orelse "lobby";
    const channel = try std.fmt.allocPrint(sse.arena, "room:{s}", .{room});
    try sse.joinWithReplay(channel);
    sse.wait();
}

/// A handler with something to do before it listens (a query, a check):
/// it joins its channel a moment after the request arrived.
fn slow(sse: *spider.Sse) !void {
    std.Io.sleep(sse.io, .fromMilliseconds(300), .awake) catch {};
    try sse.join("room:slow");
    sse.wait();
}

/// Sends a piece of HTML to a room as a message without a name: what
/// htmx 4 swaps into the page.
fn push(c: *spider.Ctx) !spider.Response {
    const room = c.params.get("room") orelse "lobby";
    const channel = try std.fmt.allocPrint(c.arena, "room:{s}", .{room});
    c.sseHub().emitHtmlTo(channel, "", "<p id=\"note\">New\nmessage</p>");
    return c.text("sent", .{});
}

/// One connection, several channels — what an app does instead of opening
/// one EventSource per channel.
fn multi(sse: *spider.Sse) !void {
    try sse.subscribeWithReplay(&.{ "room:m-team", "room:m-user", "room:m-door" });
    sse.wait();
}

/// Sends one event, then fails: what a handler does when its query breaks.
fn failing(sse: *spider.Sse) !void {
    try sse.send("hello", .{ .n = 1 });
    return error.Boom;
}

fn emit(c: *spider.Ctx) !spider.Response {
    const room = c.params.get("room") orelse "lobby";
    const channel = try std.fmt.allocPrint(c.arena, "room:{s}", .{room});
    c.sseHub().emitTo(channel, "ping", .{ .room = room });
    return c.text("sent", .{});
}

fn count(c: *spider.Ctx) !spider.Response {
    return c.text(try std.fmt.allocPrint(c.arena, "{d}", .{c.sseHub().count()}), .{});
}

/// How many connections are on one room.
fn roomCount(c: *spider.Ctx) !spider.Response {
    const channel = try std.fmt.allocPrint(c.arena, "room:{s}", .{c.params.get("room") orelse "lobby"});
    return c.text(try std.fmt.allocPrint(c.arena, "{d}", .{c.sseHub().channelCount(channel)}), .{});
}

/// The app's hub, for a test that emits from a thread of its own.
var app_hub: ?*spider.Hub = null;

fn captureHub(c: *spider.Ctx) !spider.Response {
    app_hub = c.sseHub();
    return c.text("ok", .{});
}

fn boom(_: *spider.Ctx) !spider.Response {
    return error.Forbidden;
}

fn hello(c: *spider.Ctx) !spider.Response {
    return c.text("hello", .{});
}

fn runApp(p: u16) void {
    var s = spider.app(.{});
    s
        // The global middleware and hub maintenance of a production app.
        .use(spider.logger)
        .use(spider.gzip)
        .sseHeartbeat(null)
        .sseSweep(null)
        .sse("/events/:room", events)
        .sse("/multi", multi)
        .sse("/slow", slow)
        .post("/push/:room", push, .{})
        .sse("/failing", failing)
        .post("/emit/:room", emit, .{})
        .get("/sse-count", count, .{})
        .get("/sse-count/:room", roomCount, .{})
        .get("/hello", hello, .{})
        .get("/capture-hub", captureHub, .{})
        .get("/boom", boom, .{})
        .listen(.{ .port = p, .host = "127.0.0.1" }) catch |err| {
        std.log.err("sse app listen() failed: {s}", .{@errorName(err)});
    };
}

/// Starts the app once, before the test makes its own Io: an Io.Threaded
/// made earlier and ended while the server runs would put back the default
/// action of the signal its cancellations use, and the process would die
/// on the next one.
fn ensureStarted() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    try start_mutex.lock(io);
    defer start_mutex.unlock(io);
    if (started) return;
    port = try h.reserveEphemeralPort(io);
    (try std.Thread.spawn(.{}, runApp, .{port})).detach();
    try h.waitForPort(io, port);
    started = true;
}

/// One open SSE connection, read with a receive timeout so a missing event
/// fails the test instead of hanging it.
const SseClient = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    rbuf: [4096]u8,
    /// Everything read so far (test allocator; freed in close()).
    seen: std.ArrayList(u8) = .empty,

    fn open(self: *SseClient, io: std.Io, room: []const u8) !void {
        var path_buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/events/{s}", .{room});
        return self.openPath(io, path);
    }

    fn openPath(self: *SseClient, io: std.Io, path: []const u8) !void {
        self.seen = .empty;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        self.stream = try address.connect(io, .{ .mode = .stream });
        try h.setReadTimeout(self.stream, 3);

        var wbuf: [256]u8 = undefined;
        var w = self.stream.writer(io, &wbuf);
        try w.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n", .{path});
        try w.interface.flush();
        self.reader = self.stream.reader(io, &self.rbuf);
        // Status line + headers + the default "retry:" frame.
        try self.expectContains("200 OK");
        try self.expectContains("retry:");
    }

    /// Reads until `needle` shows up AFTER everything matched so far.
    fn expectContains(self: *SseClient, needle: []const u8) !void {
        const from = self.seen.items.len;
        while (std.mem.indexOf(u8, self.seen.items[from..], needle) == null) {
            const b = self.reader.interface.takeByte() catch |err| {
                std.debug.print("\n  SSE client: waiting for \"{s}\", got {s} after: {s}\n", .{ needle, @errorName(err), self.seen.items });
                return error.SseEventNotReceived;
            };
            try self.seen.append(std.testing.allocator, b);
        }
    }

    fn close(self: *SseClient, io: std.Io) void {
        self.seen.deinit(std.testing.allocator);
        self.stream.close(io);
    }
};

fn waitForCountAt(io: std.Io, arena: std.mem.Allocator, target: []const u8, want: usize) !void {
    var tries: usize = 0;
    while (tries < 250) : (tries += 1) {
        const res = try h.request(io, arena, port, target, .{});
        const n = try std.fmt.parseInt(usize, res.body, 10);
        if (n == want) return;
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    const res = try h.request(io, arena, port, target, .{});
    std.debug.print("\n  {s}: expected {d}, got {s}\n", .{ target, want, res.body });
    return error.UnexpectedConnectionCount;
}

fn fanOut(n: usize, room: []const u8) !void {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const clients = try std.testing.allocator.alloc(SseClient, n);
    defer std.testing.allocator.free(clients);
    var opened: usize = 0;
    defer for (clients[0..opened]) |*c| c.close(io);
    for (clients) |*c| {
        try c.open(io, room);
        opened += 1;
    }
    // Counted on this test's own room: the whole hub's count still holds
    // the connections an earlier test closed, until the hub notices.
    try waitForCountAt(io, arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "/sse-count/{s}", .{room}), n);

    // Normal requests are still served while n SSE connections are held.
    const hello_res = try h.request(io, arena.allocator(), port, "/hello", .{});
    try std.testing.expectEqualStrings("hello", hello_res.body);

    const target = try std.fmt.allocPrint(arena.allocator(), "/emit/{s}", .{room});
    _ = try h.request(io, arena.allocator(), port, target, .{ .method = "POST", .body = "" });
    for (clients, 0..) |*c, i| {
        c.expectContains("event: ping") catch |err| {
            std.debug.print("  client {d}/{d} did not receive the event\n", .{ i + 1, n });
            return err;
        };
    }
}

test "sse: two simultaneous clients on one channel both receive an event" {
    try fanOut(2, "two");
}

test "sse: 20 simultaneous clients on one channel all receive an event" {
    try fanOut(20, "twenty");
}

test "sse: 60 simultaneous clients (30 tabs x team+user) all receive an event" {
    try fanOut(60, "sixty");
}

test "sse: clients on different channels only get their own events" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var a: SseClient = undefined;
    var b: SseClient = undefined;
    try a.open(io, "alpha");
    defer a.close(io);
    try b.open(io, "beta");
    defer b.close(io);

    _ = try h.request(io, arena.allocator(), port, "/emit/beta", .{ .method = "POST", .body = "" });
    try b.expectContains("event: ping");
    _ = try h.request(io, arena.allocator(), port, "/emit/alpha", .{ .method = "POST", .body = "" });
    try a.expectContains("event: ping");
}

test "sse: closed clients leave the hub" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The room's own count: the hub's total also moves with the clients of
    // other tests that are still leaving.
    var c: SseClient = undefined;
    try c.open(io, "leave");
    {
        errdefer c.close(io);
        try waitForCountAt(io, arena.allocator(), "/sse-count/leave", 1);
    }
    c.close(io);
    try waitForCountAt(io, arena.allocator(), "/sse-count/leave", 0);
}

fn emitNamed(io: std.Io, arena: std.mem.Allocator, room: []const u8, event_tag: []const u8) !void {
    _ = event_tag;
    const target = try std.fmt.allocPrint(arena, "/emit/{s}", .{room});
    _ = try h.request(io, arena, port, target, .{ .method = "POST", .body = "" });
}

test "sse: ONE connection subscribed to three channels receives events from all of them" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var c: SseClient = .{ .stream = undefined, .reader = undefined, .rbuf = undefined };
    try c.openPath(io, "/multi");
    defer c.close(io);

    try emitNamed(io, arena.allocator(), "not-mine", "");
    for ([_][]const u8{ "m-team", "m-user", "m-door" }) |room| {
        try emitNamed(io, arena.allocator(), room, "");
        var buf: [64]u8 = undefined;
        try c.expectContains(try std.fmt.bufPrint(&buf, "\"room\":\"{s}\"", .{room}));
    }
    // A channel it never subscribed to never reached it.
    try std.testing.expect(std.mem.indexOf(u8, c.seen.items, "not-mine") == null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, c.seen.items, "event: ping"));
}

// This app has NO onError: default error mapping (statusForError).

test "default errors (no onError): status mapping, JSON for fetch callers" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const html = try h.request(io, arena.allocator(), port, "/boom", .{});
    try std.testing.expectEqual(@as(u16, 403), html.status);
    try std.testing.expectEqualStrings("Forbidden", html.body);

    const fetched = try h.request(io, arena.allocator(), port, "/boom", .{ .headers = &.{"Sec-Fetch-Dest: empty"} });
    try std.testing.expectEqual(@as(u16, 403), fetched.status);
    try std.testing.expectEqualStrings("{\"error\":\"Forbidden\",\"message\":\"Forbidden\"}", fetched.body);

    const missing = try h.request(io, arena.allocator(), port, "/nope", .{ .headers = &.{"Accept: application/json"} });
    try std.testing.expectEqual(@as(u16, 404), missing.status);
    try std.testing.expectEqualStrings("{\"error\":\"NotFound\",\"message\":\"Not Found\"}", missing.body);
}

test "sse: a handler that returns an error does not disturb the server" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var client: SseClient = .{ .stream = undefined, .reader = undefined, .rbuf = undefined };
    try client.openPath(io, "/failing");
    defer client.close(io);
    try client.expectContains("event: hello");

    // The error itself goes to the log: the response had already started.
    const res = try h.request(io, arena.allocator(), port, "/hello", .{});
    try std.testing.expectEqualStrings("hello", res.body);
}

test "sse: when the handler returns, the server closes the stream" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var client: SseClient = .{ .stream = undefined, .reader = undefined, .rbuf = undefined };
    try client.openPath(io, "/failing");
    defer client.close(io);
    try client.expectContains("event: hello");

    // A stream has no length: the only way a client learns that it is over
    // (and reconnects, for an EventSource) is the connection closing.
    const ended = while (true) {
        _ = client.reader.interface.takeByte() catch |err| break err;
    };
    try std.testing.expectEqual(error.EndOfStream, ended);
}

test "sse: a message without a name carries its data and no event line" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var client: SseClient = undefined;
    try client.open(io, "unnamed");
    defer client.close(io);
    try waitForCountAt(io, arena.allocator(), "/sse-count/unnamed", 1);

    const before = client.seen.items.len;
    _ = try h.request(io, arena.allocator(), port, "/push/unnamed", .{ .method = "POST", .body = "" });
    try client.expectContains("data: <p id=\"note\">New\ndata: message</p>\n\n");
    // Nothing names the message: a browser (and htmx 4) reads it as the
    // default one.
    try std.testing.expect(std.mem.indexOf(u8, client.seen.items[before..], "event:") == null);
}

test "sse: a stream is not open for the client before its handler is on its channel" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The handler of /slow joins its channel 300 ms after the request.
    var client: SseClient = undefined;
    try client.openPath(io, "/slow");
    defer client.close(io);

    // The moment the client has its answer, an event for that channel is
    // sent. The client must get it: "the stream is open" has to mean
    // "what is sent from now on arrives".
    _ = try h.request(io, arena.allocator(), port, "/emit/slow", .{ .method = "POST", .body = "" });
    try client.expectContains("event: ping");
}

test "sse: an event emitted from a thread outside the server reaches the client, and the server lives on" {
    try ensureStarted();
    // A worker or a job of the app runs on a thread of its own: its write
    // to an SSE stream is bounded by the write deadline like any other.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var client: SseClient = undefined;
    try client.open(io, "outside");
    defer client.close(io);
    try waitForCountAt(io, arena.allocator(), "/sse-count/outside", 1);
    _ = try h.request(io, arena.allocator(), port, "/capture-hub", .{});

    // This thread is the test's, not one of the server's.
    app_hub.?.emitHtmlTo("room:outside", "", "<p>from a thread</p>");
    try client.expectContains("<p>from a thread</p>");

    const res = try h.request(io, arena.allocator(), port, "/hello", .{});
    try std.testing.expectEqualStrings("hello", res.body);
}

test "sse: a thread outside the server emitting to a client that stopped reading is not held, and the server lives on" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var client: SseClient = undefined;
    try client.open(io, "stuck");
    defer client.close(io);
    // From here on the client reads nothing: what the server writes piles
    // up in the socket's buffers until a write has to wait.
    const small: c_int = 4096;
    try std.posix.setsockopt(client.stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&small));
    try waitForCountAt(io, arena.allocator(), "/sse-count/stuck", 1);
    _ = try h.request(io, arena.allocator(), port, "/capture-hub", .{});

    // A job of the app emits from a thread of its own, far more than the
    // buffers hold. Neither the write that has to wait nor the ones after
    // it may hold this thread for the write deadline (10 s).
    const piece: [64 * 1024]u8 = @splat('x');
    const before = std.Io.Clock.now(.awake, io);
    for (0..128) |_| app_hub.?.emitHtmlTo("room:stuck", "", &piece);
    const took = before.durationTo(std.Io.Clock.now(.awake, io));
    try std.testing.expect(took.toMilliseconds() < 2_000);

    // The client that cannot keep up leaves the hub; everyone else is served.
    try waitForCountAt(io, arena.allocator(), "/sse-count/stuck", 0);
    const res = try h.request(io, arena.allocator(), port, "/hello", .{});
    try std.testing.expectEqualStrings("hello", res.body);
}

test "sse: the server frames the stream itself, sends it in chunks and ends the body before closing" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try h.setReadTimeout(stream, 3);
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("GET /failing HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n");
    try w.interface.flush();

    // The handler sends one event and returns: everything up to the close.
    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    const all = try reader.interface.allocRemaining(arena.allocator(), .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, all, "Transfer-Encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "Content-Type: text/event-stream\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "retry: 3000\n\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "event: hello\ndata: {\"n\":1}\n\n") != null);
    // A complete body: a client can tell this end from a cut connection.
    try std.testing.expect(std.mem.endsWith(u8, all, "0\r\n\r\n"));
}
