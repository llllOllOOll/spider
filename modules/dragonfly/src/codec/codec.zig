//! Internal: Bytes to messages and messages to bytes, for each HTTP version. No I/O, no clock, no runtime: it can be tested and fuzzed without a network.
//!
//! May import: nothing. The rule is enforced by build.zig.

/// HTTP/1.1 (RFC 9112).
pub const h1 = struct {
    pub const head = @import("h1/head.zig");
    pub const body = @import("h1/body.zig");
    pub const response = @import("h1/response.zig");
};

test {
    _ = @import("h1/head_test.zig");
    _ = @import("h1/body_test.zig");
    _ = @import("h1/response_test.zig");
    _ = @import("h1/smuggling_test.zig");
    _ = @import("h1/fuzz_test.zig");
}
