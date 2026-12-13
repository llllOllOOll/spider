//! Internal: where Dragonfly's tasks run on a zio runtime built with
//! pinned scheduling (`-Dzio_scheduling=pinned`), where a task never
//! changes thread: worker N on executor N, and a connection on the
//! executor of the worker that accepted it. Only compiled into such a
//! build: with work stealing zio refuses a placement.
const std = @import("std");
const zio = @import("zio");
const dragonfly = @import("dragonfly");

const Placement = dragonfly.server.Placement;

pub fn placement() Placement {
    return .{ .vtable = &.{ .on = on, .here = here } };
}

/// The executors of `runtime`: one worker for each.
pub fn threads(runtime: *zio.Runtime) usize {
    return runtime.executors.items.len;
}

fn on(_: ?*anyopaque, thread: usize, group: *std.Io.Group, start: Placement.Start, argument: *anyopaque) std.Io.ConcurrentError!void {
    zio.Group.fromStd(group).spawnInto(.{ .executor = @intCast(thread) }, call, .{ start, argument }) catch return error.ConcurrencyUnavailable;
}

fn here(_: ?*anyopaque, group: *std.Io.Group, start: Placement.Start, argument: *anyopaque) std.Io.ConcurrentError!void {
    zio.Group.fromStd(group).spawnInto(.local, call, .{ start, argument }) catch return error.ConcurrencyUnavailable;
}

fn call(start: Placement.Start, argument: *anyopaque) void {
    start(argument);
}
