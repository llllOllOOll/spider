//! Internal: the runtime of the pinned tests: zio built so that a task
//! never changes thread, with more threads than the tests give workers,
//! and the placement a server is given on such a runtime. Only the test
//! builds have this module; no part of the server imports it.
const std = @import("std");
const zio = @import("zio");

/// More than any test's workers: a task the server did not place shows
/// on a thread no worker has.
pub const threads = 4;

var runtime: ?*zio.Runtime = null;

pub fn io() std.Io {
    if (runtime == null) {
        runtime = zio.Runtime.init(std.heap.smp_allocator, .{ .executors = .exact(threads) }) catch |err| std.debug.panic("zio: {t}", .{err});
    }
    return runtime.?.io();
}

/// This runtime keeps a task on its thread: the server may place them.
pub const pins = true;

const Start = *const fn (argument: *anyopaque) void;

/// Starts `start(argument)` as a task of `group` on executor `thread`.
pub fn on(_: ?*anyopaque, thread: usize, group: *std.Io.Group, start: Start, argument: *anyopaque) std.Io.ConcurrentError!void {
    zio.Group.fromStd(group).spawnInto(.{ .executor = @intCast(thread) }, call, .{ start, argument }) catch return error.ConcurrencyUnavailable;
}

/// Starts `start(argument)` as a task of `group` on the caller's executor.
pub fn here(_: ?*anyopaque, group: *std.Io.Group, start: Start, argument: *anyopaque) std.Io.ConcurrentError!void {
    zio.Group.fromStd(group).spawnInto(.local, call, .{ start, argument }) catch return error.ConcurrencyUnavailable;
}

fn call(start: Start, argument: *anyopaque) void {
    start(argument);
}
