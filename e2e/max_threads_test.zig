// End-to-end test for Config.max_threads on the threaded backend: a
// connection holds a thread there, and a thread never ends once started,
// so without a ceiling every connection the server ever held would keep
// its memory for good. Past the ceiling a new connection is closed.

const std = @import("std");
const spider = @import("spider");
const h = @import("../e2e_test.zig");

const ceiling = 8;

var port: u16 = 0;
var start_mutex: std.Io.Mutex = .init;
var started = false;

fn hello(c: *spider.Ctx) !spider.Response {
    return c.text("hello", .{});
}

fn runApp(p: u16) void {
    var s = spider.appWithConfig(.{ .views_dir = null, .static_dir = null, .max_threads = ceiling });
    s.get("/hello", hello, .{ .public = true }).listen(.{ .port = p, .host = "127.0.0.1" }) catch |err| {
        std.log.err("max_threads app listen() failed: {s}", .{@errorName(err)});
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

/// The threads of this process (the server runs in it).
fn threadCount(io: std.Io) !usize {
    var buf: [4096]u8 = undefined;
    const status = try std.Io.Dir.cwd().readFile(io, "/proc/self/status", &buf);
    const at = std.mem.indexOf(u8, status, "Threads:") orelse return error.NoThreadCount;
    var it = std.mem.tokenizeAny(u8, status[at + "Threads:".len ..], " \t\n");
    return std.fmt.parseInt(usize, it.next().?, 10);
}

test "max_threads: idle connections past the ceiling start no thread, and the server still answers" {
    if (@import("spider_build_options").io_backend != .threaded) return error.SkipZigTest;
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    try ensureStarted();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Warm: the server's own threads are there before counting.
    _ = try h.request(io, arena.allocator(), port, "/hello", .{});
    const before = try threadCount(io);

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var idle: [40]std.Io.net.Stream = undefined;
    for (&idle) |*s| s.* = try address.connect(io, .{ .mode = .stream });
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    const during = try threadCount(io);
    for (idle) |s| s.close(io);
    try std.testing.expect(during <= before + ceiling);

    // Once the idle ones are gone, requests are served again.
    var answered = false;
    for (0..100) |_| {
        const res = h.request(io, arena.allocator(), port, "/hello", .{}) catch {
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            continue;
        };
        if (res.status == 200) {
            answered = true;
            break;
        }
    }
    try std.testing.expect(answered);
}
