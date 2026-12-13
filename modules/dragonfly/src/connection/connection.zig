//! Internal: The loop of one connection, one implementation per HTTP version behind the same surface: read bytes, feed the codec, drive the streams, drain on Shutdown.
//!
//! May import: stream, handler, codec, transport, limits, memory, events, runtime. The rule is enforced by build.zig.

const h1 = @import("h1.zig");
pub const H1 = h1.H1;
pub const Buffers = h1.Buffers;
pub const Options = h1.Options;
pub const Shutdown = h1.Shutdown;
pub const buffersBytes = h1.buffersBytes;
pub const carveBuffers = h1.carveBuffers;
pub const Supervision = @import("supervision.zig").Supervision;

test {
    _ = @import("supervision.zig");
}
pub const Canceler = h1.Canceler;
pub const Lender = h1.Lender;
