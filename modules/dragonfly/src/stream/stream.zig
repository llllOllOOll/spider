//! Internal: One request and its response: an explicit state machine with an input half and an output half, the request body read on demand, the response written with backpressure, and Cancel.
//!
//! May import: handler, limits, memory, events, runtime. The rule is enforced by build.zig.

const exchange = @import("exchange.zig");
pub const Stream = exchange.Stream;
pub const End = exchange.End;
pub const Cause = exchange.Cause;
pub const ExchangeError = exchange.ExchangeError;
pub const Guard = @import("guard.zig").Guard;
pub const Trigger = @import("guard.zig").Trigger;
pub const runGuarded = @import("guard.zig").runGuarded;

test {
    _ = @import("exchange_test.zig");
    _ = @import("guard_test.zig");
}
