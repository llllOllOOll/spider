//! Internal: The memory scopes: a request arena freed in one piece, connection buffers with a ceiling, a pool they come back to.
//!
//! May import: nothing. The rule is enforced by build.zig.

pub const Budget = @import("budget.zig").Budget;
pub const Pool = @import("pool.zig").Pool;
pub const Sharing = @import("pool.zig").Sharing;

test {
    _ = @import("pool_test.zig");
}
