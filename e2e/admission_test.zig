// End-to-end tests for Config.max_in_flight: past the limit a request gets
// 503 at once instead of waiting, the place comes back when the request
// ends, and an SSE stream stops counting once it starts.

const std = @import("std");
const spider = @import("spider");
const h = @import("../e2e_test.zig");

var port: u16 = 0;
var start_mutex: std.Io.Mutex = .init;
var started = false;

var holding: std.atomic.Value(bool) = .init(false);
var release: std.atomic.Value(bool) = .init(false);

/// Stays in flight until the test lets it go.
fn hold(c: *spider.Ctx) !spider.Response {
    holding.store(true, .seq_cst);
    while (!release.load(.seq_cst)) std.Io.sleep(c.io(), .fromMilliseconds(5), .awake) catch {};
    return c.text("held", .{});
}

fn hello(c: *spider.Ctx) !spider.Response {
    return c.text("hello", .{});
}

fn events(sse: *spider.Sse) !void {
    try sse.join("admission");
    sse.wait();
}

fn runApp(p: u16) void {
    var s = spider.appWithConfig(.{ .views_dir = null, .static_dir = null, .max_in_flight = 1 });
    s
        .get("/hold", hold, .{ .public = true })
        .get("/hello", hello, .{ .public = true })
        .sse("/events", events)
        .listen(.{ .port = p, .host = "127.0.0.1" }) catch |err| {
        std.log.err("admission app listen() failed: {s}", .{@errorName(err)});
    };
}

/// Starts the app once, before the test makes its own Io (see sse_test.zig).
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

fn getHold(io: std.Io, status: *u16) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const res = h.request(io, arena.allocator(), port, "/hold", .{}) catch return;
    status.* = res.status;
}

test "admission: past max_in_flight a request gets 503 at once, and the place comes back" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    holding.store(false, .seq_cst);
    release.store(false, .seq_cst);
    var held_status: u16 = 0;
    const holder = try std.Thread.spawn(.{}, getHold, .{ io, &held_status });
    while (!holding.load(.seq_cst)) std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};

    const refused = try h.request(io, a, port, "/hello", .{});
    try std.testing.expectEqual(@as(u16, 503), refused.status);

    release.store(true, .seq_cst);
    holder.join();
    try std.testing.expectEqual(@as(u16, 200), held_status);

    const after = try h.request(io, a, port, "/hello", .{});
    try std.testing.expectEqual(@as(u16, 200), after.status);
    try std.testing.expectEqualStrings("hello", after.body);
}

test "admission: an open SSE stream does not hold a place" {
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try h.setReadTimeout(stream, 3);
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n");
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    // The stream's head arrives with its first frame.
    const first = try r.interface.peekGreedy(1);
    try std.testing.expect(std.mem.startsWith(u8, first, "HTTP/1.1 200"));

    const res = try h.request(io, arena.allocator(), port, "/hello", .{});
    try std.testing.expectEqual(@as(u16, 200), res.status);
}
