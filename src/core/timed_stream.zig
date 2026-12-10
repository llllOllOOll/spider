//! Internal: the reader and the writer of a connection, with the deadline
//! the watchdog Entry holds.
//!
//! The watchdog ends a read or a write that waits too long by shutting the
//! socket down. That wakes them on Linux and macOS, but not on Windows,
//! where a pending receive or send keeps waiting. Here the operation
//! itself waits at most until the armed deadline, the same way on every
//! system: past it, a read ends as if the client had closed (what the
//! shutdown gives) and a write fails, and the connection ends through its
//! normal path. With no deadline armed they are plain reads and writes.
//!
//! A write from a thread the server does not run (an app's worker or job
//! emitting to an SSE stream through the hub) is a plain write too: there
//! the zio backend has no event loop to wait on a timer with, and the
//! watchdog's shutdown is what bounds it.

const std = @import("std");
const Io = std.Io;
const Watchdog = @import("watchdog.zig").Watchdog;
const sys = @import("../internal/sys.zig");

/// Whether this thread runs the server's connections (handleConnection
/// marks it): only there may a read or a write wait on a timer.
threadlocal var serving: bool = false;

// internal: handleConnection calls it on the thread that runs it.
pub fn markServing() void {
    serving = true;
}

pub const TimedReader = struct {
    io: Io,
    interface: Io.Reader,
    stream: Io.net.Stream,
    watch: *const Watchdog.Entry,

    pub fn init(stream: Io.net.Stream, io: Io, watch: *const Watchdog.Entry, buffer: []u8) TimedReader {
        return .{
            .io = io,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
            .stream = stream,
            .watch = watch,
        };
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const operation: Io.Operation = .{ .net_read = .{ .socket_handle = r.stream.socket.handle, .data = iovecs_buffer[0..dest_n] } };
        const done = r.operate(operation) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.Canceled => return error.ReadFailed,
        };
        const result = done.net_read catch return error.ReadFailed;
        if (result.data_len == 0) return error.EndOfStream;
        if (result.data_len > data_size) {
            r.interface.end += result.data_len - data_size;
            return data_size;
        }
        return result.data_len;
    }

    /// The read, bounded by the armed deadline. A deadline already past, or
    /// one reached while waiting, ends the stream.
    fn operate(r: *TimedReader, operation: Io.Operation) error{ EndOfStream, Canceled }!Io.Operation.Result {
        if (!serving) return r.io.operate(operation);
        const deadline = r.watch.deadline.load(.acquire);
        if (deadline == 0) return r.io.operate(operation);
        const left = deadline - sys.monotonicNs();
        if (left <= 0) return error.EndOfStream;
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } };
        return r.io.operateTimeout(operation, timeout) catch |err| switch (err) {
            error.Timeout => error.EndOfStream,
            error.Canceled => error.Canceled,
            // A backend that cannot wait on a timer: the watchdog's
            // shutdown ends the read where the system allows it (not on
            // Windows with Io.Threaded: there nothing bounds it yet).
            error.ConcurrencyUnavailable => r.io.operate(operation),
        };
    }
};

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
