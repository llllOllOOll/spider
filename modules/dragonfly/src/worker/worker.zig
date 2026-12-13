//! Internal: One per core: accepts connections, owns them for their whole life, checks the connection budget before taking one.
//!
//! May import: connection, transport, limits, memory, events, runtime. The rule is enforced by build.zig.
