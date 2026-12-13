//! Internal: Bytes and deadlines: read, write and close, every wait given a deadline. Knows nothing of HTTP.
//!
//! May import: runtime. The rule is enforced by build.zig.

pub const Tcp = @import("tcp.zig").Tcp;
pub const Error = @import("tcp.zig").Error;
