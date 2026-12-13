//! Internal: the server over real sockets on 127.0.0.1, on the runtime of
//! test_io: accepting, the ceilings checked at accept, and Shutdown.
const std = @import("std");
const events = @import("events");
const worker = @import("worker");
const harness = @import("harness.zig");

const io = harness.io;
const hello = harness.hello;
const quick = harness.quick;
const Running = harness.Running;

test {
    _ = @import("invariants_test.zig");
    _ = @import("failures_test.zig");
    _ = @import("supervision_test.zig");
    _ = @import("memory_test.zig");
    _ = @import("workers_test.zig");
}

test "a server answers on the port it listens on, and Shutdown ends it" {
    const running = try Running.start(quick);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    var got: [256]u8 = undefined;
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", try peer.read(&got));
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
}

test "after Shutdown no connection is accepted" {
    const running = try Running.start(quick);
    defer running.finish();
    const port = running.server.port();
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    const address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", port);
    try std.testing.expectError(error.ConnectionRefused, address.connect(io(), .{ .mode = .stream }));
}

test "a request in flight at Shutdown finishes, answered with Connection: close" {
    const running = try Running.start(quick);
    defer running.finish();
    var peer = try running.connect();
    try peer.send("GET /slow HTTP/1.1\r\nHost: a\r\n\r\n");
    try io().sleep(.fromMilliseconds(50), .awake);
    running.server.shutdown();
    var got: [256]u8 = undefined;
    const answer = peer.read(&got);
    // A client closes once a response says Connection: close; the server
    // lingers until it does (at most linger_ms).
    peer.close();
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nslow", try answer);
    try std.testing.expect(running.stopsWithin(500));
}

test "an idle connection is closed at Shutdown, without waiting for its idle deadline" {
    const running = try Running.start(quick);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    var first: [hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(hello, try peer.read(&first));
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    try std.testing.expect(peer.closedByServer());
}

test "the requests left when the drain deadline passes are canceled" {
    var config = quick;
    config.deadlines.drain_ms = 100;
    const running = try Running.start(config);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    try io().sleep(.fromMilliseconds(50), .awake);
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1500));
    try std.testing.expectEqual(1, running.recorder.ended(.canceled));
}

test "a second Shutdown cancels the requests left at once" {
    const running = try Running.start(quick);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    try io().sleep(.fromMilliseconds(50), .awake);
    running.server.shutdown();
    try io().sleep(.fromMilliseconds(50), .awake);
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1500));
    try std.testing.expectEqual(1, running.recorder.ended(.canceled));
}

test "a connection past the connection ceiling is refused at accept" {
    var config = quick;
    config.limits.connections = 1;
    try expectSecondRefused(config, .connections);
}

test "a connection the memory ceiling has no room for is refused at accept" {
    var config = quick;
    // Room for one connection at work, not for two.
    config.limits.request_memory_retain_bytes = 1024;
    config.limits.memory_bytes = worker.connectionBytes(config.limits) + 2048;
    try expectSecondRefused(config, .memory);
}

/// A first connection is busy with a request; a second one is closed at
/// once, for `reason`.
fn expectSecondRefused(config: @TypeOf(quick), reason: events.RefuseReason) !void {
    const running = try Running.start(config);
    defer running.finish();
    var first = try running.connect();
    defer first.close();
    try first.send("GET /slow HTTP/1.1\r\nHost: a\r\n\r\n");
    try io().sleep(.fromMilliseconds(50), .awake);
    var second = try running.connect();
    defer second.close();
    try std.testing.expect(second.closedByServer());
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    try std.testing.expectEqual(1, running.recorder.refused_count);
    try std.testing.expectEqual(reason, running.recorder.refused[0]);
}

test "a server serves on a listening socket it is given, TCP or Unix" {
    const tcp_address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
    const tcp = try Running.startListening(quick, try tcp_address.listen(io(), .{ .reuse_address = true }), 1);
    defer tcp.finish();
    var peer = try tcp.connect();
    defer peer.close();
    try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    var got: [hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(hello, try peer.read(&got));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/s.sock", .{tmp.sub_path});
    const unix_address: std.Io.net.UnixAddress = try .init(path);
    const unix = try Running.startListening(quick, try unix_address.listen(io(), .{}), 1);
    defer unix.finish();
    var unix_peer: harness.Peer = .{ .stream = try unix_address.connect(io()) };
    defer unix_peer.close();
    try unix_peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try std.testing.expectEqualStrings(hello, try unix_peer.read(&got));
}
