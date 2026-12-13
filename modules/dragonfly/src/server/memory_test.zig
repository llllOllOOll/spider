//! Internal: what the connections cost in memory, over real sockets: an
//! idle connection gives its buffers back, the request memory a
//! connection keeps is counted, and at the connection ceiling an idle
//! connection gives its place to a new one.
const std = @import("std");
const worker = @import("worker");
const harness = @import("harness.zig");

const io = harness.io;
const hello = harness.hello;
const quick = harness.quick;
const Running = harness.Running;
const Peer = harness.Peer;

fn request(peer: *Peer, target: []const u8) !void {
    var line: [64]u8 = undefined;
    try peer.send(try std.fmt.bufPrint(&line, "GET {s} HTTP/1.1\r\nHost: a\r\n\r\n", .{target}));
    var got: [hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(hello, try peer.read(&got));
}

/// Buffers given back quickly, for a test to see it.
fn frugal() @TypeOf(quick) {
    var config = quick;
    config.deadlines.keep_buffers_ms = 20;
    return config;
}

test "a connection waiting for its next request gives its buffers back, and gets them again" {
    const config = frugal();
    const running = try Running.start(config);
    defer running.finish();
    var peers: [8]Peer = undefined;
    for (&peers) |*peer| {
        peer.* = try running.connect();
        try request(peer, "/hello");
    }
    defer for (&peers) |*peer| peer.close();
    const budget = &running.server.worker.budget;
    const with_buffers = budget.inUse();
    try std.testing.expect(with_buffers >= peers.len * worker.buffersBlockBytes(config.limits));

    try io().sleep(.fromMilliseconds(150), .awake);
    try std.testing.expectEqual(0, running.server.worker.buffersLent());
    for (&peers) |*peer| try request(peer, "/hello");
    try std.testing.expectEqual(peers.len, running.server.worker.buffersLent());
}

test "idle connections fit where their buffers would not" {
    var config = frugal();
    // Room for four connections with their buffers, and little else.
    config.limits.memory_bytes = 4 * worker.connectionBytes(config.limits) + 64 * 1024;
    const running = try Running.start(config);
    defer running.finish();
    var peers: [40]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    for (&peers) |*peer| {
        peer.* = try running.connect();
        opened += 1;
        try request(peer, "/hello");
        try io().sleep(.fromMilliseconds(40), .awake);
    }
    try std.testing.expectEqual(0, running.recorder.refused_count);
    // Each one still serves.
    try request(&peers[0], "/hello");
    try request(&peers[39], "/hello");
}

test "the request memory a connection keeps is counted, and goes back when it closes" {
    const running = try Running.start(frugal());
    defer running.finish();
    const budget = &running.server.worker.budget;
    var plain = try running.connect();
    try request(&plain, "/hello");
    var keeper = try running.connect();
    try request(&keeper, "/keep");
    try io().sleep(.fromMilliseconds(150), .awake);
    // Both idle, buffers given back: what differs is the memory kept.
    const kept = running.server.worker.requestMemoryKept();
    try std.testing.expect(kept >= 48 * 1024);
    try std.testing.expect(budget.inUse() >= kept);

    keeper.close();
    plain.close();
    try io().sleep(.fromMilliseconds(250), .awake);
    try std.testing.expectEqual(0, running.server.worker.requestMemoryKept());
    try std.testing.expectEqual(0, running.server.worker.open.load(.acquire));
}

test "at the connection ceiling a connection that has waited long gives its place to a new one" {
    var config = frugal();
    config.limits.connections = 2;
    const running = try Running.start(config);
    defer running.finish();
    var first = try running.connect();
    defer first.close();
    try request(&first, "/hello");
    var second = try running.connect();
    defer second.close();
    try request(&second, "/hello");
    try io().sleep(.fromMilliseconds(100), .awake);

    var third = try running.connect();
    defer third.close();
    try request(&third, "/hello");
    try std.testing.expectEqual(0, running.recorder.refused_count);
    // One of the idle two was closed for it.
    try io().sleep(.fromMilliseconds(100), .awake);
    try std.testing.expectEqual(2, running.server.worker.open.load(.acquire));
}

test "at the connection ceiling a connection between two requests is not closed for a new one" {
    var config = quick;
    config.limits.connections = 2;
    const running = try Running.start(config);
    defer running.finish();
    var working: [2]Peer = undefined;
    for (&working) |*peer| {
        peer.* = try running.connect();
        try request(peer, "/hello");
    }
    defer for (&working) |*peer| peer.close();
    var third = try running.connect();
    defer third.close();
    try std.testing.expect(third.closedByServer());
    try std.testing.expectEqual(1, running.recorder.refused_count);
    // The two go on.
    for (&working) |*peer| try request(peer, "/hello");
}

test "at the connection ceiling with every connection busy, a new one is refused" {
    var config = quick;
    config.limits.connections = 2;
    const running = try Running.start(config);
    defer running.finish();
    var busy: [2]Peer = undefined;
    for (&busy) |*peer| {
        peer.* = try running.connect();
        try peer.send("GET /slow HTTP/1.1\r\nHost: a\r\n\r\n");
    }
    defer for (&busy) |*peer| peer.close();
    try io().sleep(.fromMilliseconds(50), .awake);
    var third = try running.connect();
    defer third.close();
    try std.testing.expect(third.closedByServer());
    try std.testing.expectEqual(1, running.recorder.refused_count);
}
