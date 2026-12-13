//! Internal: What the server needs from the runtime that runs its tasks: tasks, waits with deadlines, cancelation, a monotonic clock. The server is given a std.Io.
//!
//! May import: nothing (only the operating system). The rule is enforced by build.zig.

pub const Deadline = @import("deadline.zig").Deadline;
pub const Placement = @import("placement.zig").Placement;
/// Keeps the signal std.Io.Threaded cancels with handled (cancel_signal.zig).
pub const keepCancelSignal = @import("cancel_signal.zig").keep;

test {
    _ = @import("deadline.zig");
    _ = @import("placement.zig");
    _ = @import("cancel_signal.zig");
    _ = @import("cancel_one_test.zig");
}
