//! Internal: the writer of a connection a handler took over (WebSocket, a
//! stream route, the hub's writes), with the deadline the watchdog Entry
//! holds.
//!
//! The watchdog ends a write that waits too long by shutting the socket
//! down. That wakes it on Linux and macOS, but not on Windows, where a
//! pending send keeps waiting. Here the write itself waits at most until
//! the armed deadline, the same way on every system: past it, it fails and
//! the connection ends through its normal path. With no deadline armed it
//! is a plain write.
//!
//! A write from a thread the server does not run (an app's worker or job
//! emitting to an SSE stream through the hub) is a plain write too: there
//! the zio backend has no event loop to wait on a timer with, and the
//! watchdog's shutdown is what bounds it.

const std = @import("std");
const Io = std.Io;
const Watchdog = @import("watchdog.zig").Watchdog;
const sys = @import("../internal/sys.zig");

/// Whether this thread runs the server's connections (the server marks
/// it): only there may a write wait on a timer.
threadlocal var serving: bool = false;

// internal: the server calls it on the thread that runs a connection.
pub fn markServing() void {
    _ = setServing(true);
}

// internal: marks or unmarks this thread; returns what it was (tests
// that drive both kinds of thread put it back).
pub fn setServing(on: bool) bool {
    const was = serving;
    serving = on;
    return was;
}

// internal: whether this thread runs connections, where a write may wait
// with a deadline (ws/sink.zig hands the other threads' writes over).
pub fn isServing() bool {
    return serving;
}

pub const TimedWriter = struct {
    io: Io,
    interface: Io.Writer,
    stream: Io.net.Stream,
    watch: ?*const Watchdog.Entry,

    pub fn init(stream: Io.net.Stream, io: Io, watch: ?*const Watchdog.Entry, buffer: []u8) TimedWriter {
        return .{
            .io = io,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
            .stream = stream,
            .watch = watch,
        };
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *TimedWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const operation: Io.Operation = .{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = io_w.buffered(),
            .data = data,
            .splat = splat,
        } };
        const done = w.operate(operation) catch return error.WriteFailed;
        const n = done.net_write catch return error.WriteFailed;
        return io_w.consume(n);
    }

    /// The write, bounded by a write deadline (armWrite): past it, the
    /// write fails. A read deadline is not the writer's: the answer to a
    /// body that stopped arriving (400) still goes out.
    fn operate(w: *TimedWriter, operation: Io.Operation) error{ Timeout, Canceled }!Io.Operation.Result {
        if (!serving) return w.io.operate(operation);
        const watch = w.watch orelse return w.io.operate(operation);
        if (watch.how.load(.acquire) != .both) return w.io.operate(operation);
        const deadline = watch.deadline.load(.acquire);
        if (deadline == 0) return w.io.operate(operation);
        const left = deadline - sys.monotonicNs();
        if (left <= 0) return error.Timeout;
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } };
        return w.io.operateTimeout(operation, timeout) catch |err| switch (err) {
            error.Timeout, error.Canceled => |e| e,
            // A backend that cannot wait on a timer: the watchdog's
            // shutdown ends the write where the system allows it.
            error.ConcurrencyUnavailable => w.io.operate(operation),
        };
    }
};
