//! Internal: the moment a wait must end by, on the monotonic clock that
//! does not count suspended time (`.awake`): a wait on the wall clock
//! would jump with the date, and some runtimes cannot arm a timer for it.
const std = @import("std");

pub const Deadline = struct {
    at: std.Io.Clock.Timestamp,

    /// The moment `milliseconds` from now (in the past when negative).
    pub fn fromNow(io: std.Io, milliseconds: i64) Deadline {
        return .{ .at = .fromNow(io, .{ .raw = .fromMilliseconds(milliseconds), .clock = .awake }) };
    }

    pub fn passed(deadline: Deadline, io: std.Io) bool {
        return deadline.at.durationFromNow(io).raw.nanoseconds <= 0;
    }

    /// The deadline as std.Io takes it for a wait.
    pub fn timeout(deadline: Deadline) std.Io.Timeout {
        return .{ .deadline = deadline.at };
    }
};

test "a deadline passes after its time, not before" {
    const io = std.testing.io;
    const deadline: Deadline = .fromNow(io, 30);
    try std.testing.expect(!deadline.passed(io));
    try std.Io.sleep(io, .fromMilliseconds(40), .awake);
    try std.testing.expect(deadline.passed(io));
}
