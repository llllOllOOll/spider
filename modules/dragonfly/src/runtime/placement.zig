//! Internal: where the server's tasks run, when whoever embeds the server
//! can say. `std.Io` starts a task and picks its thread itself. A runtime
//! whose tasks never change thread can do better: a Worker's accept loop,
//! its tick and the connections it accepted all on one thread, so what
//! the Worker holds is touched by that thread alone and needs no lock.
//!
//! The server stays on `std.Io`: the embedder, who knows its runtime,
//! gives the two functions. Without them every task is placed by
//! `std.Io` and the Workers lock what they share between tasks.
const std = @import("std");

pub const Placement = struct {
    context: ?*anyopaque = null,
    /// Null: `std.Io` places every task.
    vtable: ?*const VTable = null,

    pub const Start = *const fn (argument: *anyopaque) void;

    /// Both start `start(argument)` as a task of `group`, which stays on
    /// its thread for its whole life.
    pub const VTable = struct {
        /// On thread `thread`, counted from 0. The server asks for as
        /// many threads as it has Workers.
        on: *const fn (context: ?*anyopaque, thread: usize, group: *std.Io.Group, start: Start, argument: *anyopaque) std.Io.ConcurrentError!void,
        /// On the thread of the task that calls.
        here: *const fn (context: ?*anyopaque, group: *std.Io.Group, start: Start, argument: *anyopaque) std.Io.ConcurrentError!void,
    };

    /// Whether a Worker's tasks all run on its one thread.
    pub fn pins(placement: Placement) bool {
        return placement.vtable != null;
    }

    /// Starts `func(argument)` as a task of `group` on thread `thread`.
    pub fn startOn(placement: Placement, io: std.Io, thread: usize, group: *std.Io.Group, comptime T: type, comptime func: fn (*T) void, argument: *T) std.Io.ConcurrentError!void {
        const vtable = placement.vtable orelse return group.concurrent(io, func, .{argument});
        return vtable.on(placement.context, thread, group, erased(T, func), argument);
    }

    /// Starts `func(argument)` as a task of `group` on the caller's thread.
    pub fn startHere(placement: Placement, io: std.Io, group: *std.Io.Group, comptime T: type, comptime func: fn (*T) void, argument: *T) std.Io.ConcurrentError!void {
        const vtable = placement.vtable orelse return group.concurrent(io, func, .{argument});
        return vtable.here(placement.context, group, erased(T, func), argument);
    }

    fn erased(comptime T: type, comptime func: fn (*T) void) Start {
        return struct {
            fn start(argument: *anyopaque) void {
                func(@ptrCast(@alignCast(argument)));
            }
        }.start;
    }
};

/// Records where it was asked to start each task, and starts none.
const Recording = struct {
    on_thread: ?usize = null,
    here: usize = 0,
    ran: usize = 0,

    const vtable: Placement.VTable = .{ .on = on, .here = startHere };

    fn on(context: ?*anyopaque, thread: usize, _: *std.Io.Group, start: Placement.Start, argument: *anyopaque) std.Io.ConcurrentError!void {
        const recording: *Recording = @ptrCast(@alignCast(context.?));
        recording.on_thread = thread;
        start(argument);
    }

    fn startHere(context: ?*anyopaque, _: *std.Io.Group, start: Placement.Start, argument: *anyopaque) std.Io.ConcurrentError!void {
        const recording: *Recording = @ptrCast(@alignCast(context.?));
        recording.here += 1;
        start(argument);
    }

    fn task(recording: *Recording) void {
        recording.ran += 1;
    }
};

test "a placement that was given places every task; without one the server does not pin" {
    var recording: Recording = .{};
    const placement: Placement = .{ .context = &recording, .vtable = &Recording.vtable };
    try std.testing.expect(placement.pins());
    try std.testing.expect(!(Placement{}).pins());

    var group: std.Io.Group = .init;
    try placement.startOn(undefined, 3, &group, Recording, Recording.task, &recording);
    try std.testing.expectEqual(3, recording.on_thread);
    try placement.startHere(undefined, &group, Recording, Recording.task, &recording);
    try std.testing.expectEqual(1, recording.here);
    try std.testing.expectEqual(2, recording.ran);
}
