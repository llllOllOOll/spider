//! Internal: what the worker's tick does to the requests being served,
//! over real sockets: one connection canceled and no other, a stuck
//! handler reported, many requests on a connection with nothing left over.
const std = @import("std");
const harness = @import("harness.zig");

const io = harness.io;
const quick = harness.quick;
const Running = harness.Running;

test "a peer that goes away cancels its own request, and the request beside it completes" {
    var config = quick;
    config.deadlines.tick_ms = 20;
    const running = try Running.start(config);
    defer running.finish();
    var leaving = try running.connect();
    try leaving.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    var staying = try running.connect();
    defer staying.close();
    try staying.send("GET /slow HTTP/1.1\r\nHost: a\r\n\r\n");
    try io().sleep(.fromMilliseconds(60), .awake);
    leaving.close();

    var got: [256]u8 = undefined;
    const answer = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nslow";
    try std.testing.expectEqualStrings(answer, try staying.read(got[0..answer.len]));
    try std.testing.expect(running.endedWithin(2, 2000));
    try std.testing.expectEqual(1, running.recorder.ended(.peer_gone));
    try std.testing.expectEqual(1, running.recorder.ended(.completed));
}

test "a request past its deadline is canceled, and the connection beside it goes on serving" {
    var config = quick;
    config.deadlines.tick_ms = 20;
    config.deadlines.request_ms = 150;
    const running = try Running.start(config);
    defer running.finish();
    var late = try running.connect();
    defer late.close();
    try late.send("GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    var quick_peer = try running.connect();
    defer quick_peer.close();
    var got: [256]u8 = undefined;
    for (0..20) |_| {
        try quick_peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
        try std.testing.expectEqualStrings(harness.hello, try quick_peer.read(got[0..harness.hello.len]));
        try io().sleep(.fromMilliseconds(15), .awake);
    }
    try std.testing.expect(late.closedByServer());
    try std.testing.expectEqual(1, running.recorder.ended(.timeout));
    try std.testing.expectEqual(20, running.recorder.ended(.completed));
}

test "a canceled handler that does not return is reported stuck once, and still waited for" {
    var config = quick;
    config.deadlines.tick_ms = 10;
    config.deadlines.request_ms = 50;
    config.deadlines.cancel_grace_ms = 50;
    const running = try Running.start(config);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /stubborn HTTP/1.1\r\nHost: a\r\n\r\n");
    try std.testing.expect(running.endedWithin(1, 2000));
    try std.testing.expectEqual(1, running.recorder.stuckCount());
    try std.testing.expectEqual(1, running.recorder.ended(.timeout));
    try std.testing.expect(running.app.stubborn_returned.load(.acquire));
    try std.testing.expect(running.app.stubborn_memory_intact.load(.acquire));
}

test "connections that come and go leave nothing behind" {
    var config = quick;
    config.deadlines.tick_ms = 10;
    config.deadlines.linger_ms = 10;
    const running = try Running.start(config);
    defer running.finish();
    var got: [256]u8 = undefined;
    for (0..50) |_| {
        var peer = try running.connect();
        defer peer.close();
        try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
        _ = try peer.read(&got);
    }
    // The tick frees the records of the connections that ended.
    try io().sleep(.fromMilliseconds(100), .awake);
    try std.testing.expectEqual(0, running.server.worker.open.load(.acquire));
    try std.testing.expectEqual(null, running.server.worker.finished);
    try std.testing.expectEqual(50, running.recorder.ended(.completed));
}
