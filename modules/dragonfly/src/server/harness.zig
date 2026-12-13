//! Internal: what the server's tests over real sockets share: an
//! application with one behavior per target, a server running on its own
//! task, a raw peer and the events seen.
const std = @import("std");
const handler = @import("handler");
const limits = @import("limits");
const events = @import("events");
const runtime = @import("runtime");
const test_io = @import("test_io");
const Server = @import("server.zig").Server;
const Listen = @import("server.zig").Listen;

pub fn io() std.Io {
    return test_io.io();
}

/// The placement the test runtime allows: none on one that moves tasks.
fn placement() runtime.Placement {
    if (!test_io.pins) return .{};
    return .{ .vtable = &.{ .on = test_io.on, .here = test_io.here } };
}

pub const hello = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";

/// A configuration small enough for tests: deadlines stay at their
/// defaults unless a test lowers them.
pub const quick: limits.Config = .{ .limits = .{ .memory_bytes = 16 * 1024 * 1024 } };

pub const App = struct {
    /// What /read saw: the body read to its end, or an error.
    body_outcome: std.atomic.Value(BodyOutcome) = .init(.none),
    /// Set by /stubborn when it returns, with whether its request memory
    /// was still its own.
    stubborn_returned: std.atomic.Value(bool) = .init(false),
    stubborn_memory_intact: std.atomic.Value(bool) = .init(false),

    pub const BodyOutcome = enum(u8) { none, complete, failed };

    pub fn serve(app: *App, request: *handler.Request, response: *handler.Response) !void {
        const target = request.target;
        if (eql(target, "/hello")) return response.send(200, &.{}, "hello");
        if (eql(target, "/thread")) {
            // The thread serving this request, always 20 digits.
            var text: [20]u8 = undefined;
            return response.send(200, &.{}, try std.fmt.bufPrint(&text, "{d:0>20}", .{@as(u64, std.Thread.getCurrentId())}));
        }
        if (eql(target, "/slow")) {
            try request.io.sleep(.fromMilliseconds(300), .awake);
            return response.send(200, &.{}, "slow");
        }
        if (eql(target, "/forever")) {
            try request.io.sleep(.fromSeconds(60), .awake);
            return response.send(200, &.{}, "late");
        }
        if (eql(target, "/fail")) return error.DatabaseDown;
        if (eql(target, "/keep")) {
            // Request memory the connection keeps for its next request.
            _ = try request.arena.alloc(u8, 48 * 1024);
            return response.send(200, &.{}, "hello");
        }
        if (eql(target, "/read")) return app.readAll(request, response);
        if (eql(target, "/big")) return big(response);
        if (eql(target, "/stubborn")) return app.stubborn(request, response);
        if (eql(target, "/huge")) {
            // Far past any memory: the allocation fails.
            _ = try request.arena.alloc(u8, 1 << 46);
            return response.send(200, &.{}, "");
        }
        if (eql(target, "/read-fail")) {
            var buffer: [4]u8 = undefined;
            _ = try request.body.read(&buffer);
            return error.DatabaseDown;
        }
        if (eql(target, "/drip")) return drip(request, response, false);
        if (eql(target, "/drip-fail")) return drip(request, response, true);
        if (eql(target, "/ignore-body")) return response.send(200, &.{}, "ignored");
        return response.send(404, &.{}, "");
    }

    fn readAll(app: *App, request: *handler.Request, response: *handler.Response) !void {
        var buffer: [256]u8 = undefined;
        var total: usize = 0;
        while (true) {
            const n = request.body.read(&buffer) catch |err| {
                app.body_outcome.store(.failed, .release);
                return err;
            };
            if (n == 0) break;
            total += n;
        }
        app.body_outcome.store(.complete, .release);
        var text: [32]u8 = undefined;
        return response.send(200, &.{}, try std.fmt.bufPrint(&text, "read {d}", .{total}));
    }

    /// Far more than the socket buffers hold, for a peer that never reads.
    fn big(response: *handler.Response) !void {
        const piece: [64 * 1024]u8 = @splat('x');
        try response.start(200, &.{}, null);
        for (0..256) |_| try response.write(&piece);
        return response.end();
    }

    /// A streamed response, a piece every 20 ms for a minute; with `fail`,
    /// the handler fails after three pieces.
    fn drip(request: *handler.Request, response: *handler.Response, fail: bool) !void {
        try response.start(200, &.{}, null);
        for (0..3000) |piece| {
            if (fail and piece == 3) return error.DatabaseDown;
            try response.write("drop\n");
            try request.io.sleep(.fromMilliseconds(20), .awake);
        }
        return response.end();
    }

    /// Ignores its cancelation for 300 ms, using its request memory all
    /// along, then reports whether that memory was still its own.
    fn stubborn(app: *App, request: *handler.Request, response: *handler.Response) !void {
        const memory = try request.arena.alloc(u8, 4096);
        @memset(memory, 0xAB);
        const began: std.Io.Clock.Timestamp = .now(request.io, .awake);
        while (began.durationTo(.now(request.io, .awake)).raw.toMilliseconds() < 300) {
            request.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        const intact = std.mem.allEqual(u8, memory, 0xAB);
        app.stubborn_memory_intact.store(intact, .release);
        app.stubborn_returned.store(true, .release);
        return response.send(200, &.{}, "done");
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The events of a server, from any of its tasks.
pub const Recorder = struct {
    lock: std.atomic.Mutex = .unlocked,
    ends: [@typeInfo(events.EndCause).@"enum".field_names.len]usize = @splat(0),
    statuses: [16]u16 = undefined,
    heads_refused: usize = 0,
    refused: [4]events.RefuseReason = undefined,
    refused_count: usize = 0,
    stuck: usize = 0,

    fn emit(context: ?*anyopaque, event: events.Event) void {
        const recorder: *Recorder = @ptrCast(@alignCast(context.?));
        while (!recorder.lock.tryLock()) std.atomic.spinLoopHint();
        defer recorder.lock.unlock();
        switch (event) {
            .connection_refused => |refused| {
                if (recorder.refused_count < recorder.refused.len) recorder.refused[recorder.refused_count] = refused.reason;
                recorder.refused_count += 1;
            },
            .request_ended => |request| recorder.ends[@backingInt(request.cause)] += 1,
            .head_refused => |refused| {
                if (recorder.heads_refused < recorder.statuses.len) recorder.statuses[recorder.heads_refused] = refused.status;
                recorder.heads_refused += 1;
            },
            .handler_stuck => recorder.stuck += 1,
            else => {},
        }
    }

    pub fn stuckCount(recorder: *Recorder) usize {
        while (!recorder.lock.tryLock()) std.atomic.spinLoopHint();
        defer recorder.lock.unlock();
        return recorder.stuck;
    }

    pub fn ended(recorder: *Recorder, cause: events.EndCause) usize {
        while (!recorder.lock.tryLock()) std.atomic.spinLoopHint();
        defer recorder.lock.unlock();
        return recorder.ends[@backingInt(cause)];
    }

    pub fn endedTotal(recorder: *Recorder) usize {
        while (!recorder.lock.tryLock()) std.atomic.spinLoopHint();
        defer recorder.lock.unlock();
        var total: usize = 0;
        for (recorder.ends) |count| total += count;
        return total;
    }
};

/// A server running on its own task.
pub const Running = struct {
    app: App = .{},
    recorder: Recorder = .{},
    server: Server(App) = undefined,
    task: std.Io.Future(std.Io.ConcurrentError!void) = undefined,
    stopped: bool = false,

    pub fn start(config: limits.Config) !*Running {
        return startWorkers(config, 1);
    }

    /// A server with `workers` workers, on a port of its own.
    pub fn startWorkers(config: limits.Config, workers: usize) !*Running {
        const running = try std.testing.allocator.create(Running);
        errdefer std.testing.allocator.destroy(running);
        running.* = .{};
        const address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
        try running.startOn(config, .{ .address = address }, workers);
        return running;
    }

    /// Like `start`, on the socket `on` says.
    pub fn startOn(running: *Running, config: limits.Config, on: Listen, workers: usize) !void {
        try running.server.init(std.testing.allocator, io(), &running.app, try limits.validate(config), .{
            .listen = on,
            .events = .{ .context = &running.recorder, .emitFn = Recorder.emit },
            .workers = workers,
            .placement = placement(),
        });
        running.task = try io().concurrent(Server(App).run, .{&running.server});
    }

    /// A server on a socket the test opened.
    pub fn startListening(config: limits.Config, listener: std.Io.net.Server, workers: usize) !*Running {
        const running = try std.testing.allocator.create(Running);
        errdefer std.testing.allocator.destroy(running);
        running.* = .{};
        try running.startOn(config, .{ .listener = listener }, workers);
        return running;
    }

    pub fn connect(running: *Running) !Peer {
        const address: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", running.server.port());
        return .{ .stream = try address.connect(io(), .{ .mode = .stream }) };
    }

    /// Waits for `run` to return; false when it took longer than `ms`.
    pub fn stopsWithin(running: *Running, ms: i64) bool {
        const began: std.Io.Clock.Timestamp = .now(io(), .awake);
        running.stopped = true;
        running.task.await(io()) catch return false;
        return began.durationTo(.now(io(), .awake)).raw.toMilliseconds() < ms;
    }

    /// Waits until `count` requests have ended; false when `ms` passed first.
    pub fn endedWithin(running: *Running, count: usize, ms: i64) bool {
        const began: std.Io.Clock.Timestamp = .now(io(), .awake);
        while (running.recorder.endedTotal() < count) {
            if (began.durationTo(.now(io(), .awake)).raw.toMilliseconds() > ms) return false;
            io().sleep(.fromMilliseconds(5), .awake) catch return false;
        }
        return true;
    }

    /// Stops the server if a failed check left it running, then frees it.
    pub fn finish(running: *Running) void {
        if (!running.stopped) {
            running.server.shutdown();
            running.server.shutdown();
            running.task.await(io()) catch {};
        }
        running.server.deinit();
        std.testing.allocator.destroy(running);
    }
};

pub const Peer = struct {
    stream: std.Io.net.Stream,
    read_buffer: [256]u8 = undefined,
    reader: ?std.Io.net.Stream.Reader = null,

    pub fn send(peer: *Peer, bytes: []const u8) !void {
        var buffer: [64]u8 = undefined;
        var writer = peer.stream.writer(io(), &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    /// Exactly `into.len` bytes, or fewer when the server closed first.
    pub fn read(peer: *Peer, into: []u8) ![]const u8 {
        const reader = peer.ensureReader();
        const len = try reader.interface.readSliceShort(into);
        return into[0..len];
    }

    /// True when the server closed: the end of the stream comes before
    /// any other byte.
    pub fn closedByServer(peer: *Peer) bool {
        const reader = peer.ensureReader();
        _ = reader.interface.takeByte() catch |err| return err == error.EndOfStream or err == error.ReadFailed;
        return false;
    }

    fn ensureReader(peer: *Peer) *std.Io.net.Stream.Reader {
        if (peer.reader == null) peer.reader = peer.stream.reader(io(), &peer.read_buffer);
        return &peer.reader.?;
    }

    pub fn close(peer: *Peer) void {
        peer.stream.close(io());
    }
};
