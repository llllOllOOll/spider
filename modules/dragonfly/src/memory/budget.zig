//! Internal: the server's memory ceiling (W3). Memory is reserved before
//! it is taken, so a request for more is refused before the ceiling is
//! passed, never after: a connection is refused at accept instead of
//! failing halfway through a request.
const std = @import("std");

pub const Budget = struct {
    limit: u64,
    used: std.atomic.Value(u64) = .init(0),

    /// Reserves `bytes`; false, and nothing reserved, when they would
    /// pass the limit.
    pub fn reserve(budget: *Budget, bytes: u64) bool {
        var current = budget.used.load(.monotonic);
        while (true) {
            if (bytes > budget.limit - @min(current, budget.limit)) return false;
            current = budget.used.cmpxchgWeak(current, current + bytes, .acq_rel, .monotonic) orelse return true;
        }
    }

    pub fn release(budget: *Budget, bytes: u64) void {
        _ = budget.used.fetchSub(bytes, .acq_rel);
    }

    pub fn inUse(budget: *const Budget) u64 {
        return budget.used.load(.acquire);
    }
};
