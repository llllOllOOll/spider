//! Internal: what the server relies on to cancel one connection and no
//! other, as cases any runtime must pass. Each connection runs as the only
//! task of a group of its own; canceling that group ends the wait the
//! connection is in with `error.Canceled`, once, and the connection goes on
//! to close in order. `cancel_one_test.zig` runs them on std.Io.Threaded,
//! `io_test.zig` on the runtime of the I/O tests.
const std = @import("std");

const Outcome = enum(u8) { running, canceled, finished };

/// A connection in miniature: a wait a handler would be in, then the waits
/// the connection needs to close in order.
const Conn = struct {
    group: std.Io.Group = .init,
    first: std.atomic.Value(Outcome) = .init(.running),
    /// Whether the wait after the cancelation ran to its end.
    closed_in_order: std.atomic.Value(bool) = .init(false),

    fn run(conn: *Conn, io: std.Io, wait_ms: i64) void {
        if (std.Io.sleep(io, .fromMilliseconds(wait_ms), .awake)) |_| {
            conn.first.store(.finished, .release);
        } else |_| {
            conn.first.store(.canceled, .release);
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch return;
        conn.closed_in_order.store(true, .release);
    }
};

fn elapsedMs(io: std.Io, start: std.Io.Clock.Timestamp) i64 {
    return start.durationTo(.now(io, .awake)).raw.toMilliseconds();
}

pub fn cancelingOneLeavesTheOthers(io: std.Io) !void {
    var a: Conn = .{};
    var b: Conn = .{};
    try a.group.concurrent(io, Conn.run, .{ &a, io, 5000 });
    try b.group.concurrent(io, Conn.run, .{ &b, io, 300 });
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);

    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    a.group.cancel(io);
    try std.testing.expect(elapsedMs(io, start) < 1000);
    try std.testing.expectEqual(Outcome.canceled, a.first.load(.acquire));
    // Canceled once: the wait after it ran to its end.
    try std.testing.expect(a.closed_in_order.load(.acquire));

    try b.group.await(io);
    try std.testing.expectEqual(Outcome.finished, b.first.load(.acquire));
    try std.testing.expect(b.closed_in_order.load(.acquire));
}

pub fn aTaskThatEndsAloneLeavesNothingToRelease(io: std.Io) !void {
    var conn: Conn = .{};
    try conn.group.concurrent(io, Conn.run, .{ &conn, io, 10 });
    // Nobody awaits it. Once it has ended the group holds nothing: its
    // token is null again, and an await returns at once.
    var waited: usize = 0;
    while (conn.group.token.load(.acquire) != null) : (waited += 1) {
        if (waited > 200) return error.GroupStillHoldsItsTask;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(conn.closed_in_order.load(.acquire));
    // And it runs the next connection.
    conn = .{};
    try conn.group.concurrent(io, Conn.run, .{ &conn, io, 10 });
    try conn.group.await(io);
    try std.testing.expectEqual(Outcome.finished, conn.first.load(.acquire));
}

/// A handler that does not answer the cancelation for a while.
const Stubborn = struct {
    group: std.Io.Group = .init,
    done: std.atomic.Value(bool) = .init(false),

    fn run(stubborn: *Stubborn, io: std.Io) void {
        const before = io.swapCancelProtection(.blocked);
        std.Io.sleep(io, .fromMilliseconds(400), .awake) catch {};
        _ = io.swapCancelProtection(before);
        stubborn.done.store(true, .release);
    }

    fn cancel(stubborn: *Stubborn, io: std.Io) void {
        stubborn.group.cancel(io);
    }
};

pub fn cancelingFromATaskOfItsOwnDoesNotHoldTheCaller(io: std.Io) !void {
    var stubborn: Stubborn = .{};
    try stubborn.group.concurrent(io, Stubborn.run, .{ &stubborn, io });
    try std.Io.sleep(io, .fromMilliseconds(30), .awake);

    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    var canceling = try io.concurrent(Stubborn.cancel, .{ &stubborn, io });
    // The caller (the worker's tick) is free at once.
    try std.testing.expect(elapsedMs(io, start) < 100);
    try std.testing.expect(!stubborn.done.load(.acquire));
    canceling.await(io);
    try std.testing.expect(stubborn.done.load(.acquire));
}

/// A cancelation that arrives while the task cannot see it (protected, as
/// the connection is while it writes a response) is seen at its next wait.
const Late = struct {
    group: std.Io.Group = .init,
    protected_wait_finished: std.atomic.Value(bool) = .init(false),
    canceled_at_next_wait: std.atomic.Value(bool) = .init(false),

    fn run(late: *Late, io: std.Io) void {
        const before = io.swapCancelProtection(.blocked);
        const protected = std.Io.sleep(io, .fromMilliseconds(150), .awake);
        _ = io.swapCancelProtection(before);
        if (protected) |_| late.protected_wait_finished.store(true, .release) else |_| {}
        std.Io.sleep(io, .fromMilliseconds(3000), .awake) catch {
            late.canceled_at_next_wait.store(true, .release);
        };
    }
};

pub fn aCancelationBetweenWaitsIsSeenAtTheNextOne(io: std.Io) !void {
    var late: Late = .{};
    try late.group.concurrent(io, Late.run, .{ &late, io });
    try std.Io.sleep(io, .fromMilliseconds(30), .awake);
    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    late.group.cancel(io);
    try std.testing.expect(elapsedMs(io, start) < 1500);
    try std.testing.expect(late.protected_wait_finished.load(.acquire));
    try std.testing.expect(late.canceled_at_next_wait.load(.acquire));
}
