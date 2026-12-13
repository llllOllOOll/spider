//! Internal: The loop of one connection, one implementation per HTTP version behind the same surface: read bytes, feed the codec, drive the streams, drain on Shutdown.
//!
//! May import: stream, codec, transport, limits, memory, events. The rule is enforced by build.zig.
