// End-to-end tests for stream routes: a live picture sent frame after
// frame, following a LatestFrame that another thread publishes to, the
// route config that guards it like any GET, and the script of the
// `<spider-frames>` element the server then serves.

const std = @import("std");
const spider = @import("spider");
const h = @import("../e2e_test.zig");

var port: u16 = 0;
var start_mutex: std.Io.Mutex = .init;
var started = false;

var picture: spider.LatestFrame = .init(std.heap.page_allocator);

fn live(stream: *spider.Stream) !void {
    try stream.follow(&picture, "image/jpeg");
}

fn twoFrames(stream: *spider.Stream) !void {
    try stream.frame("text/plain", "one");
    try stream.frame("text/plain", "three");
}

fn nothing(_: *spider.Stream) !void {}

fn runApp(p: u16) void {
    var s = spider.appWithConfig(.{ .views_dir = null, .static_dir = null });
    s.stream("/live", live, .{})
        .stream("/two", twoFrames, .{})
        .stream("/empty", nothing, .{})
        .stream("/staff", twoFrames, .{ .roles = &.{"staff"} })
        .listen(.{ .port = p, .host = "127.0.0.1" }) catch |err| {
        std.log.err("stream app listen() failed: {s}", .{@errorName(err)});
    };
}

fn ensureStarted(io: std.Io) !u16 {
    try start_mutex.lock(io);
    defer start_mutex.unlock(io);
    if (!started) {
        port = try h.reserveEphemeralPort(io);
        (try std.Thread.spawn(.{}, runApp, .{port})).detach();
        try h.waitForPort(io, port);
        started = true;
    }
    return port;
}

/// Publishes numbered frames until told to stop: the camera of the test.
fn publishFrames(io: std.Io, stop: *std.atomic.Value(bool)) void {
    var n: u32 = 0;
    while (!stop.load(.acquire)) : (n += 1) {
        var buf: [32]u8 = undefined;
        const frame = std.fmt.bufPrint(&buf, "frame-{d}", .{n}) catch unreachable;
        picture.publish(io, frame) catch return;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return;
    }
}

const Client = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    rbuf: [4096]u8,
    seen: std.ArrayList(u8) = .empty,

    fn open(self: *Client, io: std.Io, path: []const u8) !void {
        self.seen = .empty;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        self.stream = try address.connect(io, .{ .mode = .stream });
        try h.setReadTimeout(self.stream, 3);
        var wbuf: [256]u8 = undefined;
        var w = self.stream.writer(io, &wbuf);
        try w.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{path});
        try w.interface.flush();
        self.reader = self.stream.reader(io, &self.rbuf);
    }

    /// Reads until `needle` shows up after everything matched so far.
    fn expectContains(self: *Client, needle: []const u8) !void {
        const from = self.seen.items.len;
        while (std.mem.indexOf(u8, self.seen.items[from..], needle) == null) {
            const b = self.reader.interface.takeByte() catch |err| {
                std.debug.print("\n  stream client: waiting for \"{s}\", got {s} after: {s}\n", .{ needle, @errorName(err), self.seen.items });
                return error.PartNotReceived;
            };
            try self.seen.append(std.testing.allocator, b);
        }
    }

    fn close(self: *Client, io: std.Io) void {
        self.seen.deinit(std.testing.allocator);
        self.stream.close(io);
    }
};

test "stream: frames go out one after the other, each led by its length; the type is in the Content-Type" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try ensureStarted(std.testing.io);

    const res = try h.request(std.testing.io, arena.allocator(), port, "/two", .{});
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqualStrings("application/vnd.spider.frames; type=text/plain", res.header("Content-Type").?);
    try std.testing.expectEqualStrings("\x00\x00\x00\x03one" ++ "\x00\x00\x00\x05three", res.body);
}

test "stream: the server serves the <spider-frames> script" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try ensureStarted(std.testing.io);

    const res = try h.request(std.testing.io, arena.allocator(), port, "/_spider/frames.js", .{});
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expect(std.mem.startsWith(u8, res.header("Content-Type").?, "text/javascript"));
    try std.testing.expect(std.mem.indexOf(u8, res.body, "customElements.define(\"spider-frames\"") != null);
}

test "stream: a handler that sends nothing still answers, with no frames" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try ensureStarted(std.testing.io);

    const res = try h.request(std.testing.io, arena.allocator(), port, "/empty", .{});
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqualStrings("application/vnd.spider.frames", res.header("Content-Type").?);
    try std.testing.expectEqualStrings("", res.body);
}

test "stream: the route config guards it like any GET" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try ensureStarted(std.testing.io);

    const res = try h.request(std.testing.io, arena.allocator(), port, "/staff", .{});
    try std.testing.expect(res.status == 401 or res.status == 403);
    try std.testing.expect(res.header("Content-Type") == null or !std.mem.startsWith(u8, res.header("Content-Type").?, "application/vnd.spider.frames"));
}

test "stream: follow sends the frames another thread publishes, to every client" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    _ = try ensureStarted(io);

    var stop: std.atomic.Value(bool) = .init(false);
    const publisher = try std.Thread.spawn(.{}, publishFrames, .{ io, &stop });
    defer publisher.join();
    defer stop.store(true, .release);

    var first: Client = undefined;
    try first.open(io, "/live");
    defer first.close(io);
    var second: Client = undefined;
    try second.open(io, "/live");
    defer second.close(io);

    for ([_]*Client{ &first, &second }) |client| {
        try client.expectContains("application/vnd.spider.frames; type=image/jpeg");
        // Several frames in a row: the stream keeps following the source.
        for (0..3) |_| try client.expectContains("frame-");
    }
}
