//! Internal: the runtime the I/O tests run on: zio, with non-blocking
//! sockets, as the server runs in production. std.Io.Threaded writes to
//! a blocking socket, and a write it has started waits for the kernel to
//! take every byte, past any deadline. Only the test builds have this
//! module; no part of the server imports it.
const std = @import("std");
const zio = @import("zio");

var runtime: ?*zio.Runtime = null;

pub fn io() std.Io {
    if (runtime == null) {
        runtime = zio.Runtime.init(std.heap.smp_allocator, .{}) catch |err| std.debug.panic("zio: {t}", .{err});
    }
    return runtime.?.io();
}

/// This runtime moves tasks between threads: the server places none.
pub const pins = false;
