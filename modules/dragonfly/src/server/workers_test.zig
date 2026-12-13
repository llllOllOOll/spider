//! Internal: a server with several workers, over real sockets: every
//! worker accepts, the ceilings stay the server's, and Shutdown ends the
//! connections of all of them.
const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness.zig");

const io = harness.io;
const hello = harness.hello;
const quick = harness.quick;
const Running = harness.Running;
const Peer = harness.Peer;

const workers = 4;

fn request(peer: *Peer) !void {
    try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    var got: [hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(hello, try peer.read(&got));
}

/// Opens every peer and gets an answer on each.
fn connectAll(running: *Running, peers: []Peer, opened: *usize) !void {
    for (peers) |*peer| {
        peer.* = try running.connect();
        opened.* += 1;
        try request(peer);
    }
}

fn acceptedBy(running: *Running, index: usize) u64 {
    return running.server.workers[index].accepted.load(.monotonic);
}

test "bound to an address, every worker has a socket of its own and gets connections" {
    // Where the kernel shares the connections of one port out.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    try std.testing.expectEqual(workers, running.server.listeners.len);

    var peers: [96]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    try connectAll(running, &peers, &opened);

    var total: u64 = 0;
    for (0..workers) |index| {
        // 96 connections over 4 sockets: none is left without any.
        try std.testing.expect(acceptedBy(running, index) > 0);
        total += acceptedBy(running, index);
    }
    try std.testing.expectEqual(peers.len, total);
    try std.testing.expectEqual(peers.len, running.server.connectionsOpen());
}

test "on a socket the caller opened with address reuse, every other worker gets a socket on its address" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
    const running = try Running.startListening(quick, try address.listen(io(), .{ .reuse_address = true }), workers);
    defer running.finish();
    try std.testing.expectEqual(workers, running.server.listeners.len);
    for (running.server.listeners) |listener| try std.testing.expectEqual(running.server.port(), listener.socket.address.getPort());

    var peers: [96]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    try connectAll(running, &peers, &opened);
    for (0..workers) |index| try std.testing.expect(acceptedBy(running, index) > 0);
}

test "on a socket the caller opened without address reuse, the workers accept from the one socket" {
    const address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
    const running = try Running.startListening(quick, try address.listen(io(), .{}), workers);
    defer running.finish();
    try std.testing.expectEqual(1, running.server.listeners.len);
    try std.testing.expectEqual(workers, running.server.workers.len);

    var peers: [32]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    try connectAll(running, &peers, &opened);

    var total: u64 = 0;
    for (0..workers) |index| total += acceptedBy(running, index);
    try std.testing.expectEqual(peers.len, total);
}

test "the connection ceiling is the server's: the workers together stop at it" {
    var config = quick;
    config.limits.connections = workers;
    const running = try Running.startWorkers(config, workers);
    defer running.finish();

    // As many busy connections as the ceiling, wherever they landed.
    var busy: [workers]Peer = undefined;
    var opened: usize = 0;
    defer for (busy[0..opened]) |*peer| peer.close();
    for (&busy) |*peer| {
        peer.* = try running.connect();
        opened += 1;
        try peer.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    }
    try io().sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(workers, running.server.connectionsOpen());

    // Each worker alone has room; the server has none.
    for (0..8) |_| {
        var extra = try running.connect();
        defer extra.close();
        try std.testing.expect(extra.closedByServer());
    }
    try std.testing.expectEqual(8, running.recorder.refused_count);
    try std.testing.expectEqual(.connections, running.recorder.refused[0]);
    try std.testing.expectEqual(workers, running.server.connectionsOpen());
}

test "the memory ceiling is the server's: every worker reserves from the one budget" {
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    var peers: [32]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    try connectAll(running, &peers, &opened);
    // All at work a moment ago: every one holds its buffers still.
    try std.testing.expectEqual(peers.len, running.server.buffersLent());
    try std.testing.expect(running.server.memoryInUse() >= peers.len * @import("worker").connectionBytes(quick.limits));
}

test "Shutdown ends the connections of every worker" {
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    var peers: [32]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    try connectAll(running, &peers, &opened);

    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1500));
    try std.testing.expectEqual(0, running.server.connectionsOpen());
    for (&peers) |*peer| try std.testing.expect(peer.closedByServer());
}

test "a second Shutdown cancels the requests of every worker at once" {
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    var peers: [16]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    for (&peers) |*peer| {
        peer.* = try running.connect();
        opened += 1;
        try peer.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    }
    try io().sleep(.fromMilliseconds(50), .awake);

    running.server.shutdown();
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1500));
    try std.testing.expectEqual(peers.len, running.recorder.ended(.canceled));
}
