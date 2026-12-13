//! Internal: a running handler canceled by its deadline or by a trigger,
//! on std.Io.Threaded (each handler on a thread of its own).
const std = @import("std");
const handler = @import("handler");
const events = @import("events");
const exchange = @import("exchange.zig");
const guard = @import("guard.zig");
const Fake = @import("fake_exchange.zig").Fake;

const io = std.testing.io;

fn plainRequest() handler.Request {
    return .{
        .method = "GET",
        .target = "/slow",
        .version = .http_1_1,
        .fields = &.{},
        .conn = .{ .peer = .{ .ip4 = .loopback(80) } },
        .io = io,
        .cancel = undefined,
        .arena = std.testing.allocator,
        .body = undefined,
    };
}

fn inMs(milliseconds: i64) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = .fromMilliseconds(milliseconds), .clock = .awake });
}

const grace: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(50), .clock = .awake };

fn runGuarded(fake: *Fake, app: anytype, options: guard.Guard) !exchange.End {
    var stream: exchange.Stream(Fake) = .{ .exchange = fake };
    return guard.runGuarded(&stream, io, app, plainRequest(), options);
}

fn elapsedMs(start: std.Io.Clock.Timestamp) i64 {
    return start.durationTo(.now(io, .awake)).raw.toMilliseconds();
}

/// Waits on io for a long time, then answers; records how the wait ended.
const Sleeper = struct {
    canceled: bool = false,

    pub fn serve(self: *@This(), request: *handler.Request, response: *handler.Response) !void {
        request.io.sleep(.fromSeconds(5), .awake) catch |err| {
            self.canceled = err == error.Canceled;
            return err;
        };
        try response.send(200, &.{}, "late");
    }
};

test "a handler that ends in time is not disturbed" {
    const Quick = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.send(200, &.{}, "ok");
        }
    };
    var fake: Fake = .{};
    var app: Quick = .{};
    var trigger: guard.Trigger = .{};
    const end = try runGuarded(&fake, &app, .{ .deadline = inMs(1000), .trigger = &trigger, .grace = grace });
    try std.testing.expectEqual(exchange.Cause.completed, end.cause);
    try std.testing.expectEqualStrings("ok", fake.body_sent());
}

test "the guard's cancelations survive an Io that put back the default action of their signal" {
    // std.Io.Threaded interrupts a canceled wait with SIGIO, whose handler
    // each instance installs and, when it ends, puts back as it found it:
    // an instance made before the server and ended while it runs leaves
    // the default action, which ends the process. That is what this sets.
    if (comptime !has_sig_io) return error.SkipZigTest;
    var held: std.posix.Sigaction = undefined;
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.IO, &default, &held);
    defer std.posix.sigaction(.IO, &held, null);

    const Quick = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.send(200, &.{}, "ok");
        }
    };
    for (0..20) |_| {
        var fake: Fake = .{};
        var app: Quick = .{};
        var trigger: guard.Trigger = .{};
        const end = try runGuarded(&fake, &app, .{ .deadline = inMs(1000), .trigger = &trigger, .grace = grace });
        try std.testing.expectEqual(exchange.Cause.completed, end.cause);
    }
}

const has_sig_io = std.posix.Sigaction != void and @hasField(std.posix.SIG, "IO");

test "the request's deadline cancels the handler's waits" {
    var fake: Fake = .{};
    var app: Sleeper = .{};
    var trigger: guard.Trigger = .{};
    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    const end = try runGuarded(&fake, &app, .{ .deadline = inMs(100), .trigger = &trigger, .grace = grace });
    try std.testing.expectEqual(exchange.Cause.timeout, end.cause);
    try std.testing.expect(!end.keep_alive);
    try std.testing.expect(app.canceled);
    try std.testing.expect(elapsedMs(start) < 2000);
    try std.testing.expectEqual(null, fake.status);
}

fn pullLater(trigger: *guard.Trigger, cause: exchange.Cause) void {
    io.sleep(.fromMilliseconds(50), .awake) catch return;
    trigger.pull(io, cause);
}

test "a trigger (peer gone, Shutdown) cancels the handler, with its cause" {
    for ([_]exchange.Cause{ .peer_gone, .canceled }) |cause| {
        var fake: Fake = .{};
        var app: Sleeper = .{};
        var trigger: guard.Trigger = .{};
        var puller = try io.concurrent(pullLater, .{ &trigger, cause });
        defer puller.cancel(io);
        const end = try runGuarded(&fake, &app, .{ .deadline = null, .trigger = &trigger, .grace = grace });
        try std.testing.expectEqual(cause, end.cause);
        try std.testing.expect(app.canceled);
    }
}

test "the connection's own trigger cancels the handler as well as the shared one" {
    var fake: Fake = .{};
    var app: Sleeper = .{};
    var shared: guard.Trigger = .{};
    var own: guard.Trigger = .{};
    var puller = try io.concurrent(pullLater, .{ &own, .peer_gone });
    defer puller.cancel(io);
    const end = try runGuarded(&fake, &app, .{ .deadline = null, .trigger = &shared, .peer = &own, .grace = grace });
    try std.testing.expectEqual(exchange.Cause.peer_gone, end.cause);
    try std.testing.expect(app.canceled);
}

test "a handler that does not wait can ask whether it was canceled" {
    const Computer = struct {
        pub fn serve(_: *@This(), request: *handler.Request, _: *handler.Response) !void {
            while (!request.cancel.requested()) std.atomic.spinLoopHint();
            return error.Stopped;
        }
    };
    var fake: Fake = .{};
    var app: Computer = .{};
    var trigger: guard.Trigger = .{};
    const end = try runGuarded(&fake, &app, .{ .deadline = inMs(50), .trigger = &trigger, .grace = grace });
    try std.testing.expectEqual(exchange.Cause.timeout, end.cause);
}

const Recorder = struct {
    stuck: usize = 0,

    fn emit(context: ?*anyopaque, event: events.Event) void {
        const recorder: *Recorder = @ptrCast(@alignCast(context.?));
        switch (event) {
            .handler_stuck => |stuck| {
                std.testing.expectEqualStrings("/slow", stuck.target) catch unreachable;
                recorder.stuck += 1;
            },
            else => {},
        }
    }
};

test "a handler that ignores its cancelation is reported stuck, and still waited for" {
    const Stubborn = struct {
        returned: bool = false,

        pub fn serve(self: *@This(), _: *handler.Request, _: *handler.Response) !void {
            const until: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromMilliseconds(300), .clock = .awake });
            while (until.durationFromNow(io).raw.nanoseconds > 0) std.atomic.spinLoopHint();
            self.returned = true;
            return error.Late;
        }
    };
    var fake: Fake = .{};
    var app: Stubborn = .{};
    var trigger: guard.Trigger = .{};
    var recorder: Recorder = .{};
    const end = try runGuarded(&fake, &app, .{
        .deadline = inMs(50),
        .trigger = &trigger,
        .grace = grace,
        .events = .{ .context = &recorder, .emitFn = Recorder.emit },
    });
    try std.testing.expect(app.returned);
    try std.testing.expectEqual(1, recorder.stuck);
    try std.testing.expectEqual(exchange.Cause.timeout, end.cause);
}
