//! Internal: What the server needs from the runtime that runs its tasks: tasks, waits with deadlines, cancelation, a monotonic clock. The server is given a std.Io.
//!
//! May import: nothing (only the operating system). The rule is enforced by build.zig.

pub const Deadline = @import("deadline.zig").Deadline;

test {
    _ = @import("deadline.zig");
}
