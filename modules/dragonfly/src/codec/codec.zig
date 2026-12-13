//! Internal: Bytes to messages and messages to bytes, for each HTTP version. No I/O, no clock, no runtime: it can be tested and fuzzed without a network.
//!
//! May import: nothing. The rule is enforced by build.zig.
