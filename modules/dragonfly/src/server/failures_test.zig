//! Internal: the failure matrix of HTTP/1.1. In each state of a
//! connection and its stream, one failure at a time: the peer goes away,
//! a deadline passes, Shutdown cancels, the handler fails, memory runs
//! out. After each one the rules must still hold: the stream ended once,
//! with the expected cause and one event; the server still serves; Shutdown
//! ends it promptly; the testing allocator sees no leak and no double free.
const std = @import("std");
const events = @import("events");
const limits = @import("limits");
const harness = @import("harness.zig");

const io = harness.io;
const hello = harness.hello;
const Running = harness.Running;
const Peer = harness.Peer;

const Case = struct {
    name: []const u8,
    /// Drives the connection into its state and injects the failure;
    /// true when it called Shutdown.
    inject: *const fn (*Running) anyerror!bool,
    /// How the stream ends; null when the failure comes before any stream.
    cause: ?events.EndCause,
    config: limits.Config = base,
};

/// Short deadlines, so that every failure is over in a test's time.
const base: limits.Config = .{
    .limits = .{ .memory_bytes = 16 * 1024 * 1024 },
    .deadlines = .{
        .idle_ms = 200,
        .head_ms = 200,
        .body_read_ms = 200,
        .write_ms = 200,
        .linger_ms = 50,
        .drain_ms = 100,
        .cancel_grace_ms = 100,
    },
};

fn withRequestDeadline() limits.Config {
    var config = base;
    config.deadlines.request_ms = 200;
    return config;
}

const cases = [_]Case{
    // Waiting for the next request, after one was answered.
    .{ .name = "idle, peer gone", .inject = idlePeerGone, .cause = .completed },
    .{ .name = "idle, deadline", .inject = idleDeadline, .cause = .completed },
    .{ .name = "idle, Shutdown", .inject = idleShutdown, .cause = .completed },
    // Reading a head.
    .{ .name = "head, peer gone", .inject = headPeerGone, .cause = null },
    .{ .name = "head, deadline", .inject = headDeadline, .cause = null },
    .{ .name = "head, Shutdown", .inject = headShutdown, .cause = null },
    // The handler runs and reads nothing.
    .{ .name = "handler, peer gone", .inject = handlerPeerGone, .cause = .peer_gone },
    .{ .name = "handler, deadline", .inject = handlerDeadline, .cause = .timeout, .config = withRequestDeadline() },
    .{ .name = "handler, Shutdown", .inject = handlerShutdown, .cause = .canceled },
    .{ .name = "handler, fails", .inject = handlerFails, .cause = .handler_failed },
    .{ .name = "handler, out of memory", .inject = handlerOutOfMemory, .cause = .handler_failed },
    // The handler reads a body that stops halfway.
    .{ .name = "body, peer gone", .inject = bodyPeerGone, .cause = .peer_gone },
    .{ .name = "body, deadline", .inject = bodyDeadline, .cause = .timeout },
    .{ .name = "body, Shutdown", .inject = bodyShutdown, .cause = .canceled },
    .{ .name = "body, handler fails", .inject = bodyHandlerFails, .cause = .handler_failed },
    // The response is streaming.
    .{ .name = "response, peer gone", .inject = responsePeerGone, .cause = .peer_gone },
    .{ .name = "response, deadline", .inject = responseDeadline, .cause = .timeout },
    .{ .name = "response, Shutdown", .inject = responseShutdown, .cause = .canceled },
    .{ .name = "response, handler fails", .inject = responseHandlerFails, .cause = .handler_failed },
    // The response was sent; the body the handler left is drained.
    .{ .name = "drain, peer gone", .inject = drainPeerGone, .cause = .completed },
    .{ .name = "drain, deadline", .inject = drainDeadline, .cause = .completed },
    .{ .name = "drain, Shutdown", .inject = drainShutdown, .cause = .completed },
    // The last response was sent; waiting for the peer to close.
    .{ .name = "linger, peer gone", .inject = lingerPeerGone, .cause = .completed },
    .{ .name = "linger, deadline", .inject = lingerDeadline, .cause = .completed },
    .{ .name = "linger, Shutdown", .inject = lingerShutdown, .cause = .completed },
};

test "the failure matrix: one failure at a time, in every state, and the rules still hold" {
    var broken: usize = 0;
    for (cases) |case| {
        check(case) catch |err| {
            std.debug.print("failure matrix: \"{s}\" broke a rule: {t}\n", .{ case.name, err });
            broken += 1;
        };
    }
    try std.testing.expectEqual(0, broken);
}

fn check(case: Case) !void {
    const running = try Running.start(case.config);
    defer running.finish();
    const shut = try case.inject(running);

    var served: usize = 0;
    if (!shut) {
        // The server still serves.
        var peer = try running.connect();
        defer peer.close();
        try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
        var got: [hello.len]u8 = undefined;
        try std.testing.expectEqualStrings(hello, try peer.read(&got));
        served = 1;
        running.server.shutdown();
    }
    try std.testing.expect(running.stopsWithin(2000));

    // Each stream ended once, with its cause, and one event said so.
    const streams: usize = if (case.cause == null) 0 else 1;
    try std.testing.expectEqual(streams + served, running.recorder.endedTotal());
    if (case.cause) |cause| {
        const extra: usize = if (cause == .completed) served else 0;
        try std.testing.expectEqual(1 + extra, running.recorder.ended(cause));
    }
}

// Helpers.

fn open(running: *Running, request: []const u8) !Peer {
    var peer = try running.connect();
    errdefer peer.close();
    try peer.send(request);
    return peer;
}

/// Everything the server sends until it closes; fails when it has not
/// closed within `ms`.
fn untilClosed(peer: *Peer, into: []u8, ms: i64) ![]const u8 {
    const began: std.Io.Clock.Timestamp = .now(io(), .awake);
    const got = try peer.read(into);
    if (got.len == into.len) return error.TooMuchData;
    if (began.durationTo(.now(io(), .awake)).raw.toMilliseconds() >= ms) return error.ClosedTooLate;
    return got;
}

fn pause() !void {
    try io().sleep(.fromMilliseconds(50), .awake);
}

const get_hello = "GET /hello HTTP/1.1\r\nHost: a\r\n\r\n";
const half_head = "GET /hello HTTP/1.1\r\n";
const half_body = "POST /read HTTP/1.1\r\nHost: a\r\nContent-Length: 50\r\n\r\n0123456789";

fn answered(running: *Running, request: []const u8) !Peer {
    var peer = try open(running, request);
    errdefer peer.close();
    var got: [hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(hello, try peer.read(&got));
    return peer;
}

// Idle.

fn idlePeerGone(running: *Running) !bool {
    var peer = try answered(running, get_hello);
    peer.close();
    try pause();
    return false;
}

fn idleDeadline(running: *Running) !bool {
    var peer = try answered(running, get_hello);
    defer peer.close();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return false;
}

fn idleShutdown(running: *Running) !bool {
    var peer = try answered(running, get_hello);
    defer peer.close();
    running.server.shutdown();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return true;
}

// Head.

fn headPeerGone(running: *Running) !bool {
    var peer = try open(running, half_head);
    peer.close();
    try pause();
    return false;
}

fn headDeadline(running: *Running) !bool {
    var peer = try open(running, half_head);
    defer peer.close();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return false;
}

fn headShutdown(running: *Running) !bool {
    var peer = try open(running, half_head);
    defer peer.close();
    try pause();
    running.server.shutdown();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return true;
}

// Handler.

fn handlerPeerGone(running: *Running) !bool {
    var peer = try open(running, "GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    try pause();
    peer.close();
    try std.testing.expect(running.endedWithin(1, 1000));
    return false;
}

fn handlerDeadline(running: *Running) !bool {
    var peer = try open(running, "GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    try std.testing.expect(running.endedWithin(1, 1000));
    return false;
}

fn handlerShutdown(running: *Running) !bool {
    var peer = try open(running, "GET /forever HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    try pause();
    running.server.shutdown();
    var got: [512]u8 = undefined;
    _ = try untilClosed(&peer, &got, 1000);
    return true;
}

fn handlerFails(running: *Running) !bool {
    var peer = try open(running, "GET /fail HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    try expectStatus(&peer, "500");
    return false;
}

fn handlerOutOfMemory(running: *Running) !bool {
    var peer = try open(running, "GET /huge HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    try expectStatus(&peer, "500");
    return false;
}

fn expectStatus(peer: *Peer, status: []const u8) !void {
    var got: [12]u8 = undefined;
    const line = try peer.read(&got);
    try std.testing.expectEqualStrings(status, line[9..12]);
}

// Body.

fn bodyPeerGone(running: *Running) !bool {
    var peer = try open(running, half_body);
    try pause();
    peer.close();
    try std.testing.expect(running.endedWithin(1, 1000));
    return false;
}

fn bodyDeadline(running: *Running) !bool {
    var peer = try open(running, half_body);
    defer peer.close();
    var got: [512]u8 = undefined;
    _ = try untilClosed(&peer, &got, 1000);
    return false;
}

fn bodyShutdown(running: *Running) !bool {
    var config_body = try open(running, "POST /read HTTP/1.1\r\nHost: a\r\nContent-Length: 50\r\n\r\n01");
    defer config_body.close();
    // Shutdown before the body read deadline passes.
    running.server.shutdown();
    var got: [512]u8 = undefined;
    _ = try untilClosed(&config_body, &got, 1000);
    return true;
}

fn bodyHandlerFails(running: *Running) !bool {
    var peer = try open(running, "POST /read-fail HTTP/1.1\r\nHost: a\r\nContent-Length: 50\r\n\r\n0123456789");
    defer peer.close();
    var got: [512]u8 = undefined;
    const answer = try untilClosed(&peer, &got, 1000);
    try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 500"));
    return false;
}

// Response.

fn responsePeerGone(running: *Running) !bool {
    var peer = try open(running, "GET /drip HTTP/1.1\r\nHost: a\r\n\r\n");
    var got: [64]u8 = undefined;
    _ = try peer.read(&got);
    peer.close();
    try std.testing.expect(running.endedWithin(1, 1000));
    return false;
}

fn responseDeadline(running: *Running) !bool {
    var peer = try open(running, "GET /big HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    try std.testing.expect(running.endedWithin(1, 2000));
    return false;
}

fn responseShutdown(running: *Running) !bool {
    var peer = try open(running, "GET /drip HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    var got: [4096]u8 = undefined;
    _ = try peer.read(got[0..64]);
    running.server.shutdown();
    const rest = try untilClosed(&peer, &got, 1000);
    // Canceled midway: never ended as a complete chunked body.
    try std.testing.expect(!std.mem.endsWith(u8, rest, "0\r\n\r\n"));
    return true;
}

fn responseHandlerFails(running: *Running) !bool {
    var peer = try open(running, "GET /drip-fail HTTP/1.1\r\nHost: a\r\n\r\n");
    defer peer.close();
    var got: [4096]u8 = undefined;
    const answer = try untilClosed(&peer, &got, 1000);
    try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 200"));
    try std.testing.expect(!std.mem.endsWith(u8, answer, "0\r\n\r\n"));
    return false;
}

// Drain.

const ignored = "HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nignored";
const ignore_half = "POST /ignore-body HTTP/1.1\r\nHost: a\r\nContent-Length: 50\r\n\r\n0123456789";

fn ignoredPeer(running: *Running) !Peer {
    var peer = try open(running, ignore_half);
    errdefer peer.close();
    var got: [ignored.len]u8 = undefined;
    try std.testing.expectEqualStrings(ignored, try peer.read(&got));
    return peer;
}

fn drainPeerGone(running: *Running) !bool {
    var peer = try ignoredPeer(running);
    peer.close();
    try pause();
    return false;
}

fn drainDeadline(running: *Running) !bool {
    var peer = try ignoredPeer(running);
    defer peer.close();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return false;
}

fn drainShutdown(running: *Running) !bool {
    var peer = try ignoredPeer(running);
    defer peer.close();
    running.server.shutdown();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return true;
}

// Linger.

const closing_hello = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";

fn lingering(running: *Running) !Peer {
    var peer = try open(running, "GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    errdefer peer.close();
    var got: [closing_hello.len]u8 = undefined;
    try std.testing.expectEqualStrings(closing_hello, try peer.read(&got));
    return peer;
}

fn lingerPeerGone(running: *Running) !bool {
    var peer = try lingering(running);
    peer.close();
    try pause();
    return false;
}

fn lingerDeadline(running: *Running) !bool {
    var peer = try lingering(running);
    defer peer.close();
    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try untilClosed(&peer, &got, 1000));
    return false;
}

fn lingerShutdown(running: *Running) !bool {
    var peer = try lingering(running);
    defer peer.close();
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    return true;
}
