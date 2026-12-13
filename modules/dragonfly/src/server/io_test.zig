//! Internal: the server over real sockets on 127.0.0.1, on the runtime of
//! test_io: accepting, the ceilings checked at accept, and Shutdown.
const std = @import("std");
const handler = @import("handler");
const limits = @import("limits");
const events = @import("events");
const worker = @import("worker");
const test_io = @import("test_io");
const Server = @import("server.zig").Server;

fn io() std.Io {
    return test_io.io();
}

const App = struct {
    pub fn serve(_: *App, request: *handler.Request, response: *handler.Response) !void {
        const target = request.target;
        if (std.mem.eql(u8, target, "/hello")) return response.send(200, &.{}, "hello");
        if (std.mem.eql(u8, target, "/slow")) {
            try request.io.sleep(.fromMilliseconds(300), .awake);
            return response.send(200, &.{}, "slow");
        }
        if (std.mem.eql(u8, target, "/forever")) {
            try request.io.sleep(.fromSeconds(60), .awake);
            return response.send(200, &.{}, "late");
        }
        return response.send(404, &.{}, "");
    }
};

/// The events of a server, from any of its tasks.
const Recorder = struct {
    lock: std.atomic.Mutex = .unlocked,
    refused: [4]events.RefuseReason = undefined,
    refused_count: usize = 0,
    canceled: usize = 0,

    fn emit(context: ?*anyopaque, event: events.Event) void {
        const recorder: *Recorder = @ptrCast(@alignCast(context.?));
        while (!recorder.lock.tryLock()) std.atomic.spinLoopHint();
        defer recorder.lock.unlock();
        switch (event) {
            .connection_refused => |refused| {
                if (recorder.refused_count < recorder.refused.len) recorder.refused[recorder.refused_count] = refused.reason;
                recorder.refused_count += 1;
            },
            .request_ended => |ended| if (ended.cause == .canceled) {
                recorder.canceled += 1;
            },
            else => {},
        }
    }
};

/// A server running on its own task.
const Running = struct {
    app: App = .{},
    recorder: Recorder = .{},
    server: Server(App) = undefined,
    task: std.Io.Future(std.Io.ConcurrentError!void) = undefined,
    stopped: bool = false,

    fn start(config: limits.Config) !*Running {
        const running = try std.testing.allocator.create(Running);
        errdefer std.testing.allocator.destroy(running);
        running.* = .{};
        try running.server.init(std.testing.allocator, io(), &running.app, try limits.validate(config), .{
            .address = try .parseIp4("127.0.0.1", 0),
            .events = .{ .context = &running.recorder, .emitFn = Recorder.emit },
        });
        running.task = try io().concurrent(Server(App).run, .{&running.server});
        return running;
    }

    fn connect(running: *Running) !Peer {
        const address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", running.server.port());
        return .{ .stream = try address.connect(io(), .{ .mode = .stream }) };
    }

    /// Waits for `run` to return; false when it took longer than `ms`.
    fn stopsWithin(running: *Running, ms: i64) bool {
        const began: std.Io.Clock.Timestamp = .now(io(), .awake);
        running.stopped = true;
        running.task.await(io()) catch return false;
        return began.durationTo(.now(io(), .awake)).raw.toMilliseconds() < ms;
    }

    /// Stops the server if a failed check left it running, then frees it.
    fn finish(running: *Running) void {
        if (!running.stopped) {
            running.server.shutdown();
            running.server.shutdown();
            running.task.await(io()) catch {};
        }
        running.server.deinit();
        std.testing.allocator.destroy(running);
    }
};

const Peer = struct {
    stream: std.Io.net.Stream,

    fn send(peer: *Peer, bytes: []const u8) !void {
        var buffer: [64]u8 = undefined;
        var writer = peer.stream.writer(io(), &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    /// Everything the server sends until it closes.
    fn readAll(peer: *Peer, into: []u8) ![]const u8 {
        var buffer: [256]u8 = undefined;
        var reader = peer.stream.reader(io(), &buffer);
        const len = try reader.interface.readSliceShort(into);
        return into[0..len];
    }

    fn close(peer: *Peer) void {
        peer.stream.close(io());
    }
};

const hello = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";

const quick: limits.Config = .{ .limits = .{ .memory_bytes = 16 * 1024 * 1024 } };

test "a server answers on the port it listens on, and Shutdown ends it" {
    const running = try Running.start(quick);
    defer running.finish();
    var peer = try running.connect();
    defer peer.close();
    try peer.send("GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    var got: [256]u8 = undefined;
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", try peer.readAll(&got));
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
    const answer = peer.readAll(&got);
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
    var reader_buffer: [256]u8 = undefined;
    var reader = peer.stream.reader(io(), &reader_buffer);
    _ = try reader.interface.readSliceShort(&first);
    try std.testing.expectEqualStrings(hello, &first);
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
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
    try std.testing.expectEqual(1, running.recorder.canceled);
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
    try std.testing.expectEqual(1, running.recorder.canceled);
}

test "a connection past the connection ceiling is refused at accept" {
    var config = quick;
    config.limits.connections = 1;
    const running = try Running.start(config);
    defer running.finish();
    var first = try running.connect();
    defer first.close();
    try first.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    var got: [256]u8 = undefined;
    var reader_buffer: [256]u8 = undefined;
    var reader = first.stream.reader(io(), &reader_buffer);
    _ = try reader.interface.readSliceShort(got[0..hello.len]);
    var second = try running.connect();
    defer second.close();
    try std.testing.expectEqualStrings("", try second.readAll(&got));
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    try std.testing.expectEqual(1, running.recorder.refused_count);
    try std.testing.expectEqual(events.RefuseReason.connections, running.recorder.refused[0]);
}

test "a connection the memory ceiling has no room for is refused at accept" {
    var config = quick;
    config.limits.memory_bytes = worker.connectionBytes(config.limits) + 1024;
    const running = try Running.start(config);
    defer running.finish();
    var first = try running.connect();
    defer first.close();
    try first.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    var got: [256]u8 = undefined;
    var reader_buffer: [256]u8 = undefined;
    var reader = first.stream.reader(io(), &reader_buffer);
    _ = try reader.interface.readSliceShort(got[0..hello.len]);
    var second = try running.connect();
    defer second.close();
    try std.testing.expectEqualStrings("", try second.readAll(&got));
    running.server.shutdown();
    try std.testing.expect(running.stopsWithin(1000));
    try std.testing.expectEqual(1, running.recorder.refused_count);
    try std.testing.expectEqual(events.RefuseReason.memory, running.recorder.refused[0]);
}
