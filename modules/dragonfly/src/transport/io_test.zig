//! Internal: the TCP transport over real sockets on 127.0.0.1, on the
//! runtime of test_io (`zig build test` builds this file as a module of
//! its own: see build.zig).
const std = @import("std");
const runtime = @import("runtime");
const Tcp = @import("tcp.zig").Tcp;

const test_io = @import("test_io");

fn io() std.Io {
    return test_io.io();
}

/// A connected pair: the server's side as a Tcp, the client's as a plain stream.
const Pair = struct {
    server: Tcp,
    client: std.Io.net.Stream,

    fn open() !Pair {
        const any: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
        var listener = try any.listen(io(), .{ .reuse_address = true });
        defer listener.deinit(io());
        const client = try listener.socket.address.connect(io(), .{ .mode = .stream });
        const accepted = try listener.accept(io());
        return .{ .server = .{ .stream = accepted }, .client = client };
    }

    fn close(pair: Pair) void {
        pair.server.close(io());
        pair.client.close(io());
    }

    fn send(pair: Pair, bytes: []const u8) !void {
        var buffer: [64]u8 = undefined;
        var writer = pair.client.writer(io(), &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }
};

fn elapsedMs(start: std.Io.Clock.Timestamp) i64 {
    return start.durationTo(.now(io(), .awake)).raw.toMilliseconds();
}

test "read gives the bytes the peer sent" {
    const pair: Pair = try .open();
    defer pair.close();
    try pair.send("hello");
    var buffer: [16]u8 = undefined;
    const n = try pair.server.read(io(), &buffer, .fromNow(io(), 1000));
    try std.testing.expectEqualStrings("hello", buffer[0..n]);
}

test "read waits no longer than its deadline" {
    const pair: Pair = try .open();
    defer pair.close();
    var buffer: [16]u8 = undefined;
    const start: std.Io.Clock.Timestamp = .now(io(), .awake);
    try std.testing.expectError(error.Timeout, pair.server.read(io(), &buffer, .fromNow(io(), 100)));
    const waited = elapsedMs(start);
    try std.testing.expect(waited >= 90 and waited < 1000);
}

test "a deadline already past fails at once" {
    const pair: Pair = try .open();
    defer pair.close();
    var buffer: [16]u8 = undefined;
    const start: std.Io.Clock.Timestamp = .now(io(), .awake);
    try std.testing.expectError(error.Timeout, pair.server.read(io(), &buffer, .fromNow(io(), -10)));
    try std.testing.expect(elapsedMs(start) < 50);
}

test "read after the peer closed is the end of the stream" {
    const pair: Pair = try .open();
    defer pair.server.close(io());
    pair.client.close(io());
    var buffer: [16]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, pair.server.read(io(), &buffer, .fromNow(io(), 1000)));
}

test "writeAll sends every part, in order" {
    const pair: Pair = try .open();
    defer pair.close();
    try pair.server.writeAll(io(), &.{ "HTTP/1.1 200 OK\r\n", "\r\n", "body" }, .fromNow(io(), 1000));
    var buffer: [64]u8 = undefined;
    var reader = pair.client.reader(io(), &buffer);
    const got = try reader.interface.take(23);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\n\r\nbody", got);
}

test "a write to a peer that does not read waits no longer than its deadline" {
    const pair: Pair = try .open();
    defer pair.close();
    const big = try std.testing.allocator.alloc(u8, 64 * 1024 * 1024);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    const start: std.Io.Clock.Timestamp = .now(io(), .awake);
    try std.testing.expectError(error.Timeout, pair.server.writeAll(io(), &.{big}, .fromNow(io(), 150)));
    const waited = elapsedMs(start);
    try std.testing.expect(waited >= 140 and waited < 1500);
}

test "a canceled read says canceled, not timeout" {
    const pair: Pair = try .open();
    defer pair.close();
    var buffer: [16]u8 = undefined;
    var future = try io().concurrent(Tcp.read, .{ pair.server, io(), &buffer, runtime.Deadline.fromNow(io(), 5000) });
    try std.Io.sleep(io(), .fromMilliseconds(20), .awake);
    try std.testing.expectError(error.Canceled, future.cancel(io()));
}

test "the peer is the client's address" {
    const pair: Pair = try .open();
    defer pair.close();
    const peer = pair.server.peer();
    try std.testing.expectEqual(std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = peer.ip4.port } }, peer);
    try std.testing.expect(peer.ip4.port != 0);
}

test "peek waits for bytes and leaves them for the next read" {
    const pair: Pair = try .open();
    defer pair.close();
    try pair.send("next");
    try pair.server.peek(io(), .fromNow(io(), 1000));
    var buffer: [16]u8 = undefined;
    const n = try pair.server.read(io(), &buffer, .fromNow(io(), 1000));
    try std.testing.expectEqualStrings("next", buffer[0..n]);
}

test "peek after the peer closed is the end of the stream" {
    const pair: Pair = try .open();
    defer pair.server.close(io());
    pair.client.close(io());
    try std.testing.expectError(error.EndOfStream, pair.server.peek(io(), .fromNow(io(), 1000)));
}

test "peek waits no longer than its deadline" {
    const pair: Pair = try .open();
    defer pair.close();
    try std.testing.expectError(error.Timeout, pair.server.peek(io(), .fromNow(io(), 50)));
}
