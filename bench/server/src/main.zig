//! The benchmark app: a short text answer, a short JSON answer, a
//! 1 MiB answer (for clients that read slowly) and a handler that blocks
//! its thread, no logger, no middleware. Listens on BENCH_PORT (default 8089).
const std = @import("std");
const spider = @import("spider");

pub fn main(init: std.process.Init) !void {
    var server = spider.app(.{});
    defer server.deinit();
    try server
        .get("/plaintext", plaintext, .{ .public = true })
        .get("/json", json, .{ .public = true })
        .get("/big", big, .{ .public = true })
        .get("/block", block, .{ .public = true })
        .listen(.{ .port = port(init) });
}

fn plaintext(c: *spider.Ctx) !spider.Response {
    return c.text("Hello, World!", .{});
}

fn json(c: *spider.Ctx) !spider.Response {
    return c.json(.{ .message = "Hello, World!" }, .{});
}

const big_body: [1024 * 1024]u8 = @splat('x');

fn big(c: *spider.Ctx) !spider.Response {
    return c.text(&big_body, .{});
}

/// Holds its thread for 50 ms without telling the runtime: what a
/// handler does when it calls something that blocks (a driver that waits
/// on its own socket, a long computation).
fn block(c: *spider.Ctx) !spider.Response {
    const wait: std.os.linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&wait, null);
    return c.text("blocked", .{});
}

fn port(init: std.process.Init) u16 {
    const text = init.environ_map.get("BENCH_PORT") orelse return 8089;
    return std.fmt.parseInt(u16, text, 10) catch 8089;
}
