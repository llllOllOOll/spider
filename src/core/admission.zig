//! Internal: whether the server takes a request on, before any work is
//! done for it. Two limits, both answered at once with a 503 instead of
//! letting requests pile up until memory runs out:
//!
//! - requests in flight: past `Config.max_in_flight`, a new one is
//!   refused (a stream, SSE or WebSocket, stops counting once it starts);
//! - memory pressure (memory_pressure.zig): from `Config.memory_close_at`
//!   of the memory limit, responses close their connection (no keep-alive);
//!   from `Config.memory_refuse_at`, new requests are refused.
//!
//! `answer` (app.zig) asks at the top, for both servers.
const std = @import("std");
const Io = std.Io;
const Config = @import("../internal/config.zig").Config;
const MemoryPressure = @import("memory_pressure.zig").MemoryPressure;

pub const Admission = struct {
    max_in_flight: u32,
    close_at: f64,
    refuse_at: f64,
    memory: MemoryPressure,
    _in_flight: std.atomic.Value(u32) = .init(0),
    /// When a refusal was last logged (awake clock, seconds): one line a
    /// second at most.
    _logged_at: std.atomic.Value(i64) = .init(0),

    pub fn init(config: Config) Admission {
        return .{
            .max_in_flight = config.max_in_flight,
            .close_at = config.memory_close_at,
            .refuse_at = config.memory_refuse_at,
            .memory = .{ .limit_bytes = config.memory_limit_bytes },
        };
    }

    /// The decision for a new request. A `Slot` that was admitted must be
    /// left (`Slot.leave`) when the request is over or becomes a stream.
    pub fn enter(self: *Admission, io: Io) Slot {
        const watching_memory = self.refuse_at > 0 or self.close_at > 0;
        const pressure = if (watching_memory) self.memory.current(io) else 0;
        const slot = self.decide(pressure);
        if (slot.refused) |reason| self.logRefusal(io, reason, pressure);
        return slot;
    }

    /// `enter` with the memory pressure given.
    fn decide(self: *Admission, pressure: f64) Slot {
        if (self.refuse_at > 0 and pressure >= self.refuse_at) return .{ .refused = .memory };
        const close = self.close_at > 0 and pressure >= self.close_at;
        if (self.max_in_flight == 0) return .{ .close = close };
        var in_flight = self._in_flight.load(.monotonic);
        while (true) {
            if (in_flight >= self.max_in_flight) return .{ .refused = .in_flight };
            in_flight = self._in_flight.cmpxchgWeak(in_flight, in_flight + 1, .monotonic, .monotonic) orelse
                return .{ .admission = self, .close = close };
        }
    }

    fn logRefusal(self: *Admission, io: Io, reason: Reason, pressure: f64) void {
        const now: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_s));
        const last = self._logged_at.load(.monotonic);
        if (now == last or self._logged_at.cmpxchgStrong(last, now, .monotonic, .monotonic) != null) return;
        switch (reason) {
            .memory => std.log.warn("overload: refusing requests, memory at {d:.0}% of the limit", .{pressure * 100}),
            .in_flight => std.log.warn("overload: refusing requests, {d} in flight (max_in_flight)", .{self.max_in_flight}),
        }
    }
};

pub const Reason = enum { memory, in_flight };

/// One request's place: refused, or admitted (and counted while
/// `admission` is set).
pub const Slot = struct {
    refused: ?Reason = null,
    /// The response closes its connection (memory past `close_at`).
    close: bool = false,
    admission: ?*Admission = null,

    /// Gives the place back; once only, so the end of a request and the
    /// start of a stream may both call it.
    pub fn leave(slot: *Slot) void {
        const admission = slot.admission orelse return;
        _ = admission._in_flight.fetchSub(1, .monotonic);
        slot.admission = null;
    }
};

fn testAdmission(max_in_flight: u32) Admission {
    return .{ .max_in_flight = max_in_flight, .close_at = 0.92, .refuse_at = 0.95, .memory = .{} };
}

test "Admission: past max_in_flight a request is refused, and leaving frees the place" {
    var admission = testAdmission(2);
    var a = admission.decide(0);
    var b = admission.decide(0);
    try std.testing.expectEqual(@as(?Reason, null), a.refused);
    try std.testing.expectEqual(@as(?Reason, null), b.refused);
    try std.testing.expectEqual(@as(?Reason, .in_flight), admission.decide(0).refused);

    a.leave();
    a.leave(); // a second leave changes nothing
    var c = admission.decide(0);
    try std.testing.expectEqual(@as(?Reason, null), c.refused);
    b.leave();
    c.leave();
    try std.testing.expectEqual(@as(u32, 0), admission._in_flight.load(.monotonic));
}

test "Admission: memory pressure closes connections, then refuses" {
    var admission = testAdmission(0);
    try std.testing.expectEqual(false, admission.decide(0.5).close);
    const near = admission.decide(0.93);
    try std.testing.expectEqual(true, near.close);
    try std.testing.expectEqual(@as(?Reason, null), near.refused);
    try std.testing.expectEqual(@as(?Reason, .memory), admission.decide(0.96).refused);
}

test "Admission: 0 turns each limit off" {
    var admission: Admission = .{ .max_in_flight = 0, .close_at = 0, .refuse_at = 0, .memory = .{} };
    for (0..1000) |_| {
        const slot = admission.decide(2.0);
        try std.testing.expectEqual(@as(?Reason, null), slot.refused);
        try std.testing.expectEqual(false, slot.close);
    }
}
