//! Internal: the server on a runtime whose tasks never change thread,
//! given a placement: a worker's accept loop, its tick and its
//! connections keep to its one thread, and its pools take no lock. A
//! pool without a lock checks, in these builds, that one thread alone
//! uses it: every test here fails on a task that strays.
const std = @import("std");
const builtin = @import("builtin");
const test_io = @import("test_io");
const harness = @import("harness.zig");

const io = harness.io;
const hello = harness.hello;
const quick = harness.quick;
const Running = harness.Running;
const Peer = harness.Peer;

/// Fewer than the runtime's threads.
const workers = 2;

comptime {
    std.debug.assert(workers < test_io.threads);
    // The check that makes a stray task fail.
    std.debug.assert(std.debug.runtime_safety);
}

fn request(peer: *Peer) !void {
    try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    var got: [hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(hello, try peer.read(&got));
}

/// The thread that served one request on `peer`.
fn threadOf(peer: *Peer) !u64 {
    try peer.send("GET /thread HTTP/1.1\r\nHost: a\r\n\r\n");
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n";
    var got: [head.len + 20]u8 = undefined;
    const answer = try peer.read(&got);
    try std.testing.expectEqualStrings(head, answer[0..head.len]);
    return std.fmt.parseInt(u64, answer[head.len..], 10);
}

test "the pools of a pinned worker take no lock" {
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    try std.testing.expect(running.server.placement.pins());
    for (running.server.workers) |*each| {
        try std.testing.expectEqual(.local, each.records.sharing);
        try std.testing.expectEqual(.local, each.buffers.sharing);
    }
}

test "a connection is served on one thread for its whole life, and the server uses a thread for each worker" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();

    var peers: [48]Peer = undefined;
    var homes: [48]u64 = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    for (&peers, &homes) |*peer, *home| {
        peer.* = try running.connect();
        opened += 1;
        home.* = try threadOf(peer);
    }
    // Request after request, with waits in between: never another thread.
    for (0..5) |_| {
        try io().sleep(.fromMilliseconds(5), .awake);
        for (&peers, homes) |*peer, home| try std.testing.expectEqual(home, try threadOf(peer));
    }

    // The runtime has more threads; the connections are on the workers'.
    var seen: [test_io.threads]u64 = undefined;
    var count: usize = 0;
    for (homes) |home| {
        if (std.mem.indexOfScalar(u64, seen[0..count], home) == null) {
            try std.testing.expect(count < seen.len);
            seen[count] = home;
            count += 1;
        }
    }
    try std.testing.expectEqual(workers, count);
}

test "pinned: buffers given back by idle connections and taken again" {
    var config = quick;
    config.deadlines.keep_buffers_ms = 20;
    const running = try Running.startWorkers(config, workers);
    defer running.finish();
    var peers: [16]Peer = undefined;
    var opened: usize = 0;
    defer for (peers[0..opened]) |*peer| peer.close();
    for (&peers) |*peer| {
        peer.* = try running.connect();
        opened += 1;
        try request(peer);
    }
    try io().sleep(.fromMilliseconds(150), .awake);
    try std.testing.expectEqual(0, running.server.buffersLent());
    for (&peers) |*peer| try request(peer);
    try std.testing.expectEqual(peers.len, running.server.buffersLent());
}

test "pinned: connections that come and go leave nothing behind" {
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    var got: [128]u8 = undefined;
    for (0..60) |_| {
        var peer = try running.connect();
        defer peer.close();
        try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
        _ = try peer.read(&got);
    }
    // The ticks free the records of the connections that ended.
    try io().sleep(.fromMilliseconds(250), .awake);
    try std.testing.expectEqual(0, running.server.connectionsOpen());
    for (running.server.workers) |*each| try std.testing.expectEqual(null, each.finished);
    try std.testing.expectEqual(60, running.recorder.ended(.completed));
}

test "pinned: Shutdown ends idle connections, and a second one cancels the requests left" {
    const running = try Running.startWorkers(quick, workers);
    defer running.finish();
    var idle: [8]Peer = undefined;
    var busy: [8]Peer = undefined;
    var opened_idle: usize = 0;
    var opened_busy: usize = 0;
    defer for (idle[0..opened_idle]) |*peer| peer.close();
    defer for (busy[0..opened_busy]) |*peer| peer.close();
    for (&idle) |*peer| {
        peer.* = try running.connect();
        opened_idle += 1;
        try request(peer);
    }
    for (&busy) |*peer| {
        peer.* = try running.connect();
        opened_busy += 1;
        try peer.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    }
    try io().sleep(.fromMilliseconds(50), .awake);

    running.server.shutdown();
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1500));
    try std.testing.expectEqual(busy.len, running.recorder.ended(.canceled));
    try std.testing.expectEqual(0, running.server.connectionsOpen());
    try std.testing.expectEqual(0, running.server.memoryInUse() - keptFree(running));
}

/// What the pools keep free for the next connections, still reserved.
fn keptFree(running: *Running) u64 {
    var total: u64 = 0;
    for (running.server.workers) |*each| {
        total += each.records.free_count * each.records.block_bytes;
        total += each.buffers.free_count * each.buffers.block_bytes;
    }
    return total;
}
