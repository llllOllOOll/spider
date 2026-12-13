//! Internal: how long a wait may last, on the monotonic clock that does
//! not count suspended time (`.awake`): a wait on the wall clock would
//! jump with the date, and some runtimes cannot arm a timer for it.
//!
//! Most deadlines bound a single wait (the next read, one write). Those
//! are a duration, counted by the runtime from the moment the wait begins:
//! nobody reads the clock for them. A deadline that several waits share
//! is a moment.
const std = @import("std");

pub const Deadline = union(enum) {
    /// Milliseconds, counted from the start of the wait it is given to.
    within: i64,
    at: std.Io.Clock.Timestamp,

    /// A deadline for one wait; the clock is not read.
    pub fn after(milliseconds: i64) Deadline {
        return .{ .within = milliseconds };
    }

    /// The moment `milliseconds` from now (in the past when negative), for
    /// several waits to share.
    pub fn fromNow(io: std.Io, milliseconds: i64) Deadline {
        return .{ .at = .fromNow(io, .{ .raw = .fromMilliseconds(milliseconds), .clock = .awake }) };
    }

    /// The deadline as a moment: what a wait that did not finish the work
    /// hands to the waits after it. A duration starts counting here.
    pub fn pinned(deadline: Deadline, io: std.Io) Deadline {
        return switch (deadline) {
            .within => |milliseconds| fromNow(io, milliseconds),
            .at => deadline,
        };
    }

    pub fn passed(deadline: Deadline, io: std.Io) bool {
        return switch (deadline) {
            .within => |milliseconds| milliseconds <= 0,
            .at => |at| at.durationFromNow(io).raw.nanoseconds <= 0,
        };
    }

    /// The deadline as std.Io takes it for a wait.
    pub fn timeout(deadline: Deadline) std.Io.Timeout {
        return switch (deadline) {
            .within => |milliseconds| .{ .duration = .{ .raw = .fromMilliseconds(milliseconds), .clock = .awake } },
            .at => |at| .{ .deadline = at },
        };
    }
};

test "a deadline passes after its time, not before" {
    const io = std.testing.io;
    const deadline: Deadline = .fromNow(io, 30);
    try std.testing.expect(!deadline.passed(io));
    try std.Io.sleep(io, .fromMilliseconds(40), .awake);
    try std.testing.expect(deadline.passed(io));
}

test "a deadline for one wait counts from that wait, and from where it is pinned" {
    const io = std.testing.io;
    const deadline: Deadline = .after(30);
    try std.Io.sleep(io, .fromMilliseconds(40), .awake);
    // Not given to a wait yet: its time has not begun.
    try std.testing.expect(!deadline.passed(io));
    try std.testing.expectEqual(30, deadline.timeout().duration.raw.toMilliseconds());

    const pinned = deadline.pinned(io);
    try std.testing.expect(!pinned.passed(io));
    try std.Io.sleep(io, .fromMilliseconds(40), .awake);
    try std.testing.expect(pinned.passed(io));
    try std.testing.expectEqual(pinned, pinned.pinned(io));
    try std.testing.expect(Deadline.after(0).passed(io));
}
