//! Internal: a write that never waits. A response almost always fits in
//! the socket's buffer, so the transport tries this first and arms a
//! deadline only for the bytes the socket had no room for: a write that
//! is taken at once costs no timer.
//!
//! It asks the system directly, since a runtime's write may wait. Where
//! there is no such call, nothing is written here and every write goes
//! through the runtime with its deadline.
const std = @import("std");
const builtin = @import("builtin");

/// How many parts one call takes; the ones after wait for the next.
pub const max_parts = 8;

/// The bytes of `parts` the socket took, in order; null when it took
/// none without waiting, or failed: the write with a deadline that
/// follows waits, or reports the failure.
pub fn writeNow(handle: std.Io.net.Socket.Handle, parts: []const []const u8) ?usize {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    var vectors: [max_parts]std.posix.iovec_const = undefined;
    const count = @min(parts.len, max_parts);
    for (parts[0..count], vectors[0..count]) |part, *vector| vector.* = .{ .base = part.ptr, .len = part.len };
    const message: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &vectors,
        .iovlen = count,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    // NOSIGNAL: a peer that closed is an error to report, not a signal.
    const result = linux.sendmsg(handle, &message, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
    if (linux.errno(result) != .SUCCESS or result == 0) return null;
    return result;
}
