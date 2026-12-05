// End-to-end tests for listen(.{ .unix_path }): the server answers on a Unix
// socket instead of a TCP port, with the same request handling.

const std = @import("std");
const spider = @import("spider");

fn hello(c: *spider.Ctx) !spider.Response {
    return c.text("hello over a unix socket", .{});
}

fn echo(c: *spider.Ctx) !spider.Response {
    return c.text(c.getBody() orelse "", .{});
}

var path_buf: [64]u8 = undefined;
var socket_path: []const u8 = "";

fn run() void {
    var server = spider.appWithConfig(.{ .views_dir = null });
    defer server.deinit();
    server
        .get("/hello", hello, .{ .public = true })
        .post("/echo", echo, .{ .public = true })
        .listen(.{ .unix_path = socket_path }) catch |err| std.debug.panic("listen: {s}", .{@errorName(err)});
}

/// Starts the server once, on a path where a stale socket file waits: one
/// left by a process that died must not keep the server from starting.
fn start(io: std.Io) !void {
    if (socket_path.len > 0) return;
    socket_path = try std.fmt.bufPrint(&path_buf, "/tmp/spider-e2e-{d}.sock", .{std.c.getpid()});
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var stale = try address.listen(io, .{});
    stale.deinit(io); // closes the socket and leaves its file, as a crash does
    const thread = try std.Thread.spawn(.{}, run, .{});
    thread.detach();
    for (0..400) |_| {
        var stream = address.connect(io) catch {
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            continue;
        };
        stream.close(io);
        return;
    }
    return error.ServerDidNotStart;
}

/// Sends one raw request on a new connection and returns the whole response.
fn exchange(io: std.Io, request: []const u8, out: []u8) ![]const u8 {
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try address.connect(io);
    defer stream.close(io);
    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(request);
    try writer.interface.flush();
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const n = try reader.interface.readSliceShort(out);
    return out[0..n];
}

test "listen on a unix socket: a GET is answered" {
    const io = std.testing.io;
    try start(io);
    var out: [4096]u8 = undefined;
    const res = try exchange(io, "GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, res, "hello over a unix socket"));
}

test "listen on a unix socket: a POST body reaches the handler" {
    const io = std.testing.io;
    try start(io);
    var out: [4096]u8 = undefined;
    const res = try exchange(io, "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 5\r\n\r\nabcde", &out);
    try std.testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, res, "\r\n\r\nabcde"));
}
