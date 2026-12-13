//! Internal: the rules of docs/architecture.md ("Rules the tests prove"),
//! one test each, over real sockets.
const std = @import("std");
const harness = @import("harness.zig");

const io = harness.io;
const quick = harness.quick;
const Running = harness.Running;
const Peer = harness.Peer;

const hundred: [100]u8 = @splat('x');

/// Deadlines short enough for a test to wait them out.
fn impatient() @TypeOf(quick) {
    var config = quick;
    config.deadlines.idle_ms = 200;
    config.deadlines.head_ms = 200;
    config.deadlines.body_read_ms = 200;
    config.deadlines.write_ms = 200;
    config.deadlines.linger_ms = 50;
    return config;
}

/// Everything the server sends until it closes; fails when it has not
/// closed within `ms`.
fn readUntilClosed(peer: *Peer, into: []u8, ms: i64) ![]const u8 {
    const began: std.Io.Clock.Timestamp = .now(io(), .awake);
    const got = try peer.read(into);
    if (got.len == into.len) return error.TooMuchData;
    try std.testing.expect(began.durationTo(.now(io(), .awake)).raw.toMilliseconds() < ms);
    return got;
}

test "invariant 1: no wait without a deadline, so a peer that stalls is let go at every step" {
    const running = try Running.start(impatient());
    defer running.finish();
    var got: [4096]u8 = undefined;

    // Waiting for a request.
    var silent = try running.connect();
    defer silent.close();
    try std.testing.expectEqualStrings("", try readUntilClosed(&silent, &got, 1000));

    // Waiting for the rest of a head.
    var half_head = try running.connect();
    defer half_head.close();
    try half_head.send("GET /hello HTTP/1.1\r\n");
    try std.testing.expectEqualStrings("", try readUntilClosed(&half_head, &got, 1000));

    // Waiting for the rest of a body.
    var half_body = try running.connect();
    defer half_body.close();
    try half_body.send("POST /read HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\n0123456789");
    _ = try readUntilClosed(&half_body, &got, 1000);

    // Waiting for a peer that does not read the response.
    var deaf = try running.connect();
    defer deaf.close();
    try deaf.send("GET /big HTTP/1.1\r\nHost: a\r\n\r\n");
    try std.testing.expect(running.endedWithin(2, 2000));
    try std.testing.expectEqual(2, running.recorder.ended(.timeout));
}

test "invariant 2: every stream ends with a cause, and every end is an event" {
    var config = quick;
    config.limits.body_bytes = 64;
    config.deadlines.request_ms = 200;
    const running = try Running.start(config);
    defer running.finish();
    const requests = [_][]const u8{
        "GET /hello HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /fail HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /forever HTTP/1.1\r\nHost: a\r\n\r\n",
        "POST /read HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
        "POST /read HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n64\r\n" ++ hundred ++ "\r\n0\r\n\r\n",
    };
    var peers: [requests.len]Peer = undefined;
    for (requests, &peers) |request, *peer| {
        peer.* = try running.connect();
        try peer.send(request);
    }
    defer for (&peers) |*peer| peer.close();
    var gone = try running.connect();
    try gone.send("POST /read HTTP/1.1\r\nHost: a\r\nContent-Length: 50\r\n\r\n0123456789");
    try io().sleep(.fromMilliseconds(50), .awake);
    gone.close();
    // A body refused by its Content-Length never reaches a handler: no
    // stream, but an event all the same.
    var refused = try running.connect();
    defer refused.close();
    try refused.send("POST /read HTTP/1.1\r\nHost: a\r\nContent-Length: 1000\r\n\r\n");
    var got: [256]u8 = undefined;
    _ = try readUntilClosed(&refused, &got, 1000);

    try std.testing.expect(running.endedWithin(6, 2000));
    inline for (.{ .completed, .handler_failed, .timeout, .malformed_body, .body_too_large, .peer_gone }) |cause| {
        std.testing.expectEqual(1, running.recorder.ended(cause)) catch |err| {
            std.debug.print("cause {t}\n", .{cause});
            return err;
        };
    }
    try std.testing.expectEqual(1, running.recorder.heads_refused);
    try std.testing.expectEqual(413, running.recorder.statuses[0]);
}

test "invariant 3: request memory is freed once, after its handler returned, even a handler that ignores its cancelation" {
    var config = quick;
    config.deadlines.drain_ms = 50;
    config.deadlines.cancel_grace_ms = 50;
    const running = try Running.start(config);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /stubborn HTTP/1.1\r\nHost: a\r\n\r\n");
    try io().sleep(.fromMilliseconds(30), .awake);
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(2000));
    // run returned only after the handler did, and the handler's memory
    // was its own until then. The testing allocator fails the test on a
    // leak or a second free.
    try std.testing.expect(running.app.stubborn_returned.load(.acquire));
    try std.testing.expect(running.app.stubborn_memory_intact.load(.acquire));
}

test "invariant 4: an incomplete body is never ended as complete" {
    const bodies = [_][]const u8{
        "POST /read HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\n0123456789",
        "POST /read HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n",
    };
    for (bodies) |request| {
        const running = try Running.start(quick);
        defer running.finish();
        var peer = try running.connect();
        defer peer.close();
        try peer.send(request);
        // The peer says it sends nothing more, and still reads.
        try peer.stream.shutdown(io(), .send);
        try std.testing.expect(running.endedWithin(1, 2000));
        try std.testing.expectEqual(harness.App.BodyOutcome.failed, running.app.body_outcome.load(.acquire));
        try std.testing.expectEqual(0, running.recorder.ended(.completed));
    }
}

test "invariant 5: Shutdown never drops a stream before the drain deadline" {
    const running = try Running.start(quick);
    defer running.finish();
    var peers: [3]Peer = undefined;
    for (&peers) |*peer| {
        peer.* = try running.connect();
        try peer.send("GET /slow HTTP/1.1\r\nHost: a\r\n\r\n");
    }
    try io().sleep(.fromMilliseconds(50), .awake);
    running.server.shutdown();
    for (&peers) |*peer| {
        var got: [256]u8 = undefined;
        const answer = peer.read(&got);
        peer.close();
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nslow", try answer);
    }
    try std.testing.expect(running.stopsWithin(1000));
    try std.testing.expectEqual(3, running.recorder.ended(.completed));
}

test "invariant 6: an HTTP/1.1 parse error always closes the connection" {
    const running = try Running.start(impatient());
    defer running.finish();
    const broken = [_][]const u8{
        "GET /hello HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET /hello HTTP/1.1\r\nHost : a\r\n\r\n",
        "GET /hello HTTP/1.1\nHost: a\r\n\r\n",
        "GET /hello HTTP/2.0\r\nHost: a\r\n\r\n",
        "GET /hello HTTP/1.1\r\nHost: a\r\nX: a\rb\r\n\r\n",
    };
    for (broken) |head| {
        var peer = try running.connect();
        defer peer.close();
        // A valid request right behind it must not be served.
        try peer.send(head);
        try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
        var got: [1024]u8 = undefined;
        const answer = try readUntilClosed(&peer, &got, 1000);
        try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 4") or std.mem.startsWith(u8, answer, "HTTP/1.1 5"));
        try std.testing.expect(std.mem.indexOf(u8, answer, "hello") == null);
    }
}
