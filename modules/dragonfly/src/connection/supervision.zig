//! Internal: what a connection and the worker's tick share about the
//! request being served, so that no task is made per request. The
//! connection marks where its handler begins and ends; the tick, from its
//! own task, decides: cancel it (its deadline passed), watch its peer (it
//! is taking long), report it stuck.
//!
//! The connection never reads the clock for it. A request's time is
//! counted from the tick that first sees it, so a request is noticed up to
//! one tick after it began, and most are never noticed at all.
//!
//! One short lock per connection keeps the two sides in step: a decision is
//! taken about the request the tick looked at, never about the next one.
const std = @import("std");
const events = @import("events");

pub const Cause = events.EndCause;

pub const Supervision = struct {
    gate: std.atomic.Mutex = .unlocked,
    phase: Phase = .idle,
    /// When the tick first saw the request, in milliseconds of the
    /// `.awake` clock; null until it does.
    seen_ms: ?i64 = null,
    /// Why the handler was canceled, and when.
    cause: Cause = .canceled,
    canceled_ms: i64 = 0,
    stuck_reported: bool = false,
    /// Nothing of the request is left to read: an end of stream on the
    /// socket now means the peer went away.
    watchable: bool = false,
    watching: bool = false,
    /// Set when the request is canceled; a handler that computes without
    /// waiting polls it.
    flag: std.atomic.Value(bool) = .init(false),

    pub const Phase = enum { idle, handler, canceling };

    /// What the tick should do about the request.
    pub const Verdict = enum {
        nothing,
        /// The deadline passed: the cancelation is claimed, and the caller
        /// cancels the connection's task.
        cancel,
        /// The handler is taking long: the caller starts watching the
        /// peer, under the lock, and calls `watchStarted`.
        watch,
        /// Canceled for longer than the grace period: report it, once.
        stuck,
    };

    pub const Ended = struct {
        /// Why the request was canceled, if it was.
        cause: ?Cause,
        /// A peer watch runs: the connection stops it.
        watching: bool,
    };

    pub const Times = struct {
        /// The request's deadline, if any.
        request_ms: ?i64,
        /// How long a canceled handler has before it is reported stuck.
        grace_ms: i64,
    };

    pub fn lock(self: *Supervision) void {
        while (!self.gate.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *Supervision) void {
        self.gate.unlock();
    }

    /// The handler begins.
    pub fn begin(self: *Supervision, watchable: bool) void {
        self.lock();
        defer self.unlock();
        self.phase = .handler;
        self.seen_ms = null;
        self.stuck_reported = false;
        self.watchable = watchable;
        self.watching = false;
        self.flag.store(false, .release);
    }

    /// The request's body ended with nothing else read.
    pub fn markWatchable(self: *Supervision) void {
        self.lock();
        defer self.unlock();
        self.watchable = true;
    }

    /// The handler returned.
    pub fn end(self: *Supervision) Ended {
        self.lock();
        defer self.unlock();
        const ended: Ended = .{
            .cause = if (self.phase == .canceling) self.cause else null,
            .watching = self.watching,
        };
        self.phase = .idle;
        self.watching = false;
        return ended;
    }

    /// Claims the cancelation of the handler running now; false when none
    /// runs or it is canceled already. On true the caller cancels the
    /// connection's task.
    pub fn claimCancel(self: *Supervision, cause: Cause, now_ms: i64) bool {
        self.lock();
        defer self.unlock();
        return self.claimLocked(cause, now_ms);
    }

    /// The tick's look at the request. Call with the lock held.
    pub fn check(self: *Supervision, now_ms: i64, times: Times) Verdict {
        switch (self.phase) {
            .idle => return .nothing,
            .canceling => {
                if (self.stuck_reported or now_ms - self.canceled_ms < times.grace_ms) return .nothing;
                self.stuck_reported = true;
                return .stuck;
            },
            .handler => {
                const seen_ms = self.seen_ms orelse {
                    self.seen_ms = now_ms;
                    return .nothing;
                };
                if (times.request_ms) |limit| {
                    if (now_ms - seen_ms >= limit and self.claimLocked(.timeout, now_ms)) return .cancel;
                }
                // Seen by a tick before this one: it is taking long.
                if (self.watchable and !self.watching) return .watch;
                return .nothing;
            },
        }
    }

    /// The peer watch runs. Call with the lock held, after `check` said
    /// `.watch`.
    pub fn watchStarted(self: *Supervision) void {
        self.watching = true;
    }

    fn claimLocked(self: *Supervision, cause: Cause, now_ms: i64) bool {
        if (self.phase != .handler) return false;
        self.phase = .canceling;
        self.cause = cause;
        self.canceled_ms = now_ms;
        self.flag.store(true, .release);
        return true;
    }
};

const sample: Supervision.Times = .{ .request_ms = 1000, .grace_ms = 500 };

fn checked(supervision: *Supervision, now_ms: i64, given: Supervision.Times) Supervision.Verdict {
    supervision.lock();
    defer supervision.unlock();
    return supervision.check(now_ms, given);
}

test "a request that ends in time is left alone" {
    var supervision: Supervision = .{};
    try std.testing.expectEqual(.nothing, checked(&supervision, 0, sample));
    supervision.begin(false);
    try std.testing.expectEqual(.nothing, checked(&supervision, 50, sample));
    const ended = supervision.end();
    try std.testing.expectEqual(null, ended.cause);
    try std.testing.expect(!ended.watching);
    try std.testing.expectEqual(.nothing, checked(&supervision, 5000, sample));
}

test "a request's deadline counts from the tick that first sees it, and cancels it once" {
    var supervision: Supervision = .{};
    supervision.begin(false);
    try std.testing.expectEqual(.nothing, checked(&supervision, 100, sample));
    try std.testing.expectEqual(.nothing, checked(&supervision, 1099, sample));
    try std.testing.expect(!supervision.flag.load(.acquire));
    try std.testing.expectEqual(.cancel, checked(&supervision, 1100, sample));
    try std.testing.expect(supervision.flag.load(.acquire));
    try std.testing.expectEqual(.nothing, checked(&supervision, 1200, sample));
    try std.testing.expectEqual(Cause.timeout, supervision.end().cause.?);

    // The next request's time starts over.
    supervision.begin(false);
    try std.testing.expectEqual(.nothing, checked(&supervision, 5000, sample));
    try std.testing.expectEqual(.nothing, checked(&supervision, 5999, sample));
    try std.testing.expectEqual(null, supervision.end().cause);
}

test "with no deadline a request is never canceled by time" {
    var supervision: Supervision = .{};
    supervision.begin(false);
    var without = sample;
    without.request_ms = null;
    try std.testing.expectEqual(.nothing, checked(&supervision, 0, without));
    try std.testing.expectEqual(.nothing, checked(&supervision, 1_000_000, without));
}

test "a cancelation is about the request it was decided for, never the next" {
    var supervision: Supervision = .{};
    supervision.begin(false);
    _ = supervision.end();
    // The request ended before the claim: nothing to cancel.
    try std.testing.expect(!supervision.claimCancel(.peer_gone, 5));
    supervision.begin(false);
    try std.testing.expectEqual(null, supervision.end().cause);

    supervision.begin(false);
    try std.testing.expect(supervision.claimCancel(.peer_gone, 25));
    try std.testing.expect(!supervision.claimCancel(.canceled, 26));
    try std.testing.expectEqual(Cause.peer_gone, supervision.end().cause.?);
    // The next request starts clean.
    supervision.begin(false);
    try std.testing.expect(!supervision.flag.load(.acquire));
    try std.testing.expectEqual(null, supervision.end().cause);
}

test "the peer is watched only once a second tick finds the handler running with nothing left to read" {
    var supervision: Supervision = .{};
    supervision.begin(false);
    try std.testing.expectEqual(.nothing, checked(&supervision, 0, sample));
    // A body is still to be read: the bytes on the socket are the handler's.
    try std.testing.expectEqual(.nothing, checked(&supervision, 100, sample));
    supervision.markWatchable();
    try std.testing.expectEqual(.watch, checked(&supervision, 200, sample));
    supervision.lock();
    supervision.watchStarted();
    supervision.unlock();
    try std.testing.expectEqual(.nothing, checked(&supervision, 300, sample));
    try std.testing.expect(supervision.end().watching);

    // A request that one tick saw and the next did not is never watched.
    supervision.begin(true);
    try std.testing.expectEqual(.nothing, checked(&supervision, 400, sample));
    try std.testing.expect(!supervision.end().watching);
    supervision.begin(true);
    try std.testing.expectEqual(.nothing, checked(&supervision, 500, sample));
    try std.testing.expect(!supervision.end().watching);
}

test "a canceled handler that does not return is reported stuck once" {
    var supervision: Supervision = .{};
    supervision.begin(false);
    try std.testing.expect(supervision.claimCancel(.canceled, 100));
    try std.testing.expectEqual(.nothing, checked(&supervision, 599, sample));
    try std.testing.expectEqual(.stuck, checked(&supervision, 600, sample));
    try std.testing.expectEqual(.nothing, checked(&supervision, 5000, sample));
}
