//! Internal: a handler run as a task of its own, canceled by the request's
//! deadline or by a trigger (the peer went away, Shutdown). Cancelation
//! is std.Io's: the handler's waits end with `error.Canceled`, and the
//! request's Cancel flag is set for a handler that computes without
//! waiting.
//!
//! A canceled handler gets a grace period to return. Past it, the server
//! reports it stuck and keeps waiting: the request's memory and the
//! stream are the handler's until it returns, so nothing is freed early.
const std = @import("std");
const runtime = @import("runtime");
const handler = @import("handler");
const events = @import("events");
const exchange = @import("exchange.zig");

/// Cancels a running handler from another task: the connection pulls it
/// when the peer goes away, the server when Shutdown's deadline passes.
pub const Trigger = struct {
    event: std.Io.Event = .unset,
    cause: std.atomic.Value(exchange.Cause) = .init(.canceled),

    /// `cause` is `.peer_gone`, or `.canceled` for Shutdown.
    pub fn pull(trigger: *Trigger, io: std.Io, cause: exchange.Cause) void {
        trigger.cause.store(cause, .release);
        trigger.event.set(io);
    }

    fn failure(trigger: *const Trigger) exchange.ExchangeError {
        return switch (trigger.cause.load(.acquire)) {
            .peer_gone => error.PeerGone,
            else => error.Canceled,
        };
    }
};

pub const Guard = struct {
    /// When the request must be over; null for no deadline.
    deadline: ?std.Io.Clock.Timestamp,
    trigger: *Trigger,
    /// The connection's own trigger (the peer went away); null when the
    /// connection does not watch its peer.
    peer: ?*Trigger = null,
    /// How long a canceled handler has to return before it is reported stuck.
    grace: std.Io.Clock.Duration,
    events: events.Sink = .{},
};

/// What ends the wait first: the handler (true when it failed), the
/// deadline or the trigger.
const First = union(enum) {
    handler: bool,
    deadline: std.Io.Cancelable!void,
    trigger: std.Io.Cancelable!void,
    peer: std.Io.Cancelable!void,
};

/// Runs the handler of `stream` (an exchange.Stream) under `guard`. Fails
/// only when the runtime cannot run the handler as a task of its own.
pub fn runGuarded(stream: anytype, io: std.Io, app: anytype, request: handler.Request, guard: Guard) error{ConcurrencyUnavailable}!exchange.End {
    var buffer: [4]First = undefined;
    var select: std.Io.Select(First) = .init(io, &buffer);
    const serve = struct {
        fn serve(s: @TypeOf(stream), a: @TypeOf(app), r: handler.Request) bool {
            return s.serve(a, r);
        }
    }.serve;
    try select.concurrent(.handler, serve, .{ stream, app, request });
    watch(&select, io, guard) catch return stream.close(awaitHandler(&select));

    const first = select.await() catch First{ .trigger = {} };
    switch (first) {
        .handler => |failed| {
            _ = cancelAll(&select);
            return stream.close(failed);
        },
        .deadline => stream.cancel(error.Timeout),
        .trigger => stream.cancel(guard.trigger.failure()),
        .peer => stream.cancel(guard.peer.?.failure()),
    }
    return stream.close(cancelWithGrace(&select, io, guard, request.target));
}

/// The handler runs but nothing watches it: waits for it as it is.
fn awaitHandler(select: *std.Io.Select(First)) bool {
    while (select.await()) |result| switch (result) {
        .handler => |failed| {
            _ = cancelAll(select);
            return failed;
        },
        else => {},
    } else |_| return cancelAll(select);
}

fn watch(select: *std.Io.Select(First), io: std.Io, guard: Guard) std.Io.ConcurrentError!void {
    if (guard.deadline) |deadline| try select.concurrent(.deadline, sleepUntil, .{ io, deadline });
    try select.concurrent(.trigger, std.Io.Event.wait, .{ &guard.trigger.event, io });
    if (guard.peer) |peer| try select.concurrent(.peer, std.Io.Event.wait, .{ &peer.event, io });
}

fn sleepUntil(io: std.Io, deadline: std.Io.Clock.Timestamp) std.Io.Cancelable!void {
    return std.Io.Timeout.sleep(.{ .deadline = deadline }, io);
}

/// Cancels every task left and waits for them; true when the handler failed.
fn cancelAll(select: *std.Io.Select(First)) bool {
    runtime.keepCancelSignal();
    var failed = true;
    while (select.cancel()) |result| switch (result) {
        .handler => |handler_failed| failed = handler_failed,
        else => {},
    };
    return failed;
}

const Waited = union(enum) {
    canceled: bool,
    grace: std.Io.Cancelable!void,
};

/// Cancels the handler and waits for it to return, reporting it stuck if
/// it is still running when the grace period ends.
fn cancelWithGrace(select: *std.Io.Select(First), io: std.Io, guard: Guard, target: []const u8) bool {
    runtime.keepCancelSignal();
    var buffer: [2]Waited = undefined;
    var waiter: std.Io.Select(Waited) = .init(io, &buffer);
    waiter.concurrent(.canceled, cancelAll, .{select}) catch return cancelAll(select);
    waiter.concurrent(.grace, sleepFor, .{ io, guard.grace }) catch {};

    var result = waiter.await() catch Waited{ .grace = {} };
    if (result == .grace) {
        guard.events.emit(.{ .handler_stuck = .{ .target = target } });
        result = waiter.await() catch Waited{ .canceled = true };
    }
    while (waiter.cancel()) |_| {}
    return switch (result) {
        .canceled => |failed| failed,
        .grace => true,
    };
}

fn sleepFor(io: std.Io, duration: std.Io.Clock.Duration) std.Io.Cancelable!void {
    return std.Io.Timeout.sleep(.{ .duration = duration }, io);
}
