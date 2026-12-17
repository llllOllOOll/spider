//! Internal: where the hub writes for a connection whose socket stays with
//! the server. An HTTP server that frames a streamed response itself lends
//! no socket: the hub hands it each piece of the stream through a `Sink`,
//! and closes the sink, not a socket, when a write fails.
//!
//! The server's write waits with a deadline, which only a thread that runs
//! connections can do (with zio, any other thread has no event loop to
//! wait on, and the process aborts). A piece written from another thread
//! (an app's job, the hub's heartbeat) is queued instead, and the
//! handler's task writes it in `wait`. The queue is bounded: a client that
//! lets it fill is too slow, and the hub drops it instead of holding the
//! thread that writes.

const std = @import("std");
const timed_stream = @import("../core/timed_stream.zig");

pub const Sink = struct {
    context: *anyopaque,
    /// Sends `bytes` as the next piece of the stream; an error means the
    /// client is gone or too slow, and the hub drops the connection.
    writeFn: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,
    /// The most bytes queued for the handler's task before the client
    /// counts as too slow.
    queue_limit: usize = default_queue_limit,

    _closed: std.atomic.Value(bool) = .init(false),
    /// Set when the sink closes or a piece is queued: wakes `wait`.
    _wake: std.Io.Event = .unset,
    /// One write at a time: a piece written now and the queue's flush.
    _writing: std.Io.Mutex = .init,
    _queue: std.ArrayList(u8) = .empty,
    _queue_lock: std.atomic.Mutex = .unlocked,

    pub const default_queue_limit = 1024 * 1024;

    /// Sends `bytes`: at once on a thread that runs connections, after
    /// what is queued; queued for the handler's task on any other thread.
    pub fn write(sink: *Sink, io: std.Io, bytes: []const u8) !void {
        if (sink.isClosed()) return error.SinkClosed;
        if (!timed_stream.isServing()) return sink.enqueue(io, bytes);
        sink._writing.lock(io) catch return error.SinkClosed;
        defer sink._writing.unlock(io);
        try sink.flushLocked();
        try sink.writeFn(sink.context, bytes);
    }

    /// The hub's side: nothing more will be written. Wakes `wait`.
    pub fn close(sink: *Sink, io: std.Io) void {
        sink._closed.store(true, .release);
        sink._wake.set(io);
    }

    pub fn isClosed(sink: *const Sink) bool {
        return sink._closed.load(.acquire);
    }

    /// The handler's side, on its own task: writes what other threads
    /// queued, and returns when the hub closed the sink, a queued write
    /// failed, or the server canceled the request (its client left, it is
    /// stopping).
    pub fn wait(sink: *Sink, io: std.Io) void {
        while (true) {
            sink._wake.wait(io) catch return;
            sink._wake.reset();
            if (sink.isClosed()) return;
            sink.flush(io) catch {
                sink._closed.store(true, .release);
                return;
            };
        }
    }

    /// The handler returned: what is still queued goes out before the
    /// stream ends, unless the hub dropped the client.
    pub fn finish(sink: *Sink, io: std.Io) void {
        if (sink.isClosed()) return;
        sink.flush(io) catch {};
    }

    /// Frees the queue, once no thread writes to the sink any more.
    pub fn deinit(sink: *Sink) void {
        sink._queue.deinit(std.heap.smp_allocator);
    }

    fn enqueue(sink: *Sink, io: std.Io, bytes: []const u8) !void {
        {
            while (!sink._queue_lock.tryLock()) std.atomic.spinLoopHint();
            defer sink._queue_lock.unlock();
            if (sink._queue.items.len + bytes.len > sink.queue_limit) return error.ClientTooSlow;
            try sink._queue.appendSlice(std.heap.smp_allocator, bytes);
        }
        sink._wake.set(io);
    }

    fn flush(sink: *Sink, io: std.Io) !void {
        sink._writing.lock(io) catch return error.SinkClosed;
        defer sink._writing.unlock(io);
        try sink.flushLocked();
    }

    /// Writes the queue, taken whole so the threads that queue never wait
    /// on the client. Called with `_writing` held.
    fn flushLocked(sink: *Sink) !void {
        var taken: std.ArrayList(u8) = blk: {
            while (!sink._queue_lock.tryLock()) std.atomic.spinLoopHint();
            defer sink._queue_lock.unlock();
            const queued = sink._queue;
            sink._queue = .empty;
            break :blk queued;
        };
        defer taken.deinit(std.heap.smp_allocator);
        if (taken.items.len > 0) try sink.writeFn(sink.context, taken.items);
    }

    /// A `std.Io.Writer` over a sink: each flush is one piece.
    pub const Writer = struct {
        sink: *Sink,
        io: std.Io,
        interface: std.Io.Writer,

        pub fn init(sink: *Sink, io: std.Io, buffer: []u8) Writer {
            return .{ .sink = sink, .io = io, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
        }

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));
            try w.send(io_w.buffered());
            io_w.end = 0;
            var sent: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try w.send(bytes);
                sent += bytes.len;
            }
            const pattern = data[data.len - 1];
            for (0..splat) |_| {
                try w.send(pattern);
                sent += pattern.len;
            }
            return sent;
        }

        fn send(w: *Writer, bytes: []const u8) std.Io.Writer.Error!void {
            if (bytes.len == 0) return;
            w.sink.write(w.io, bytes) catch return error.WriteFailed;
        }
    };
};

const testing = std.testing;
const Hub = @import("hub.zig").Hub;

/// Runs the rest of a test as a thread that runs connections: the sink
/// writes at once there. Returns what to put back.
fn asServer() bool {
    return timed_stream.setServing(true);
}

/// A sink that keeps what it was given, and can be made to fail.
const Kept = struct {
    bytes: std.ArrayList(u8) = .empty,
    pieces: usize = 0,
    failing: bool = false,
    sink: Sink = undefined,

    fn init(kept: *Kept) void {
        kept.sink = .{ .context = kept, .writeFn = write };
    }

    fn deinit(kept: *Kept) void {
        kept.sink.deinit();
        kept.bytes.deinit(testing.allocator);
    }

    fn write(context: *anyopaque, bytes: []const u8) anyerror!void {
        const kept: *Kept = @ptrCast(@alignCast(context));
        if (kept.failing) return error.ClientGone;
        kept.pieces += 1;
        try kept.bytes.appendSlice(testing.allocator, bytes);
    }
};

test "Sink.Writer: what is written reaches the sink at flush, a big write in pieces" {
    const was = asServer();
    defer _ = timed_stream.setServing(was);
    var kept: Kept = .{};
    kept.init();
    defer kept.deinit();
    var buffer: [8]u8 = undefined;
    var threaded = std.Io.Threaded.init_single_threaded;
    var writer = Sink.Writer.init(&kept.sink, threaded.io(), &buffer);
    try writer.interface.writeAll("data: ");
    try testing.expectEqual(0, kept.pieces);
    try writer.interface.writeAll("a text longer than the buffer\n\n");
    try writer.interface.flush();
    try testing.expectEqualStrings("data: a text longer than the buffer\n\n", kept.bytes.items);

    kept.failing = true;
    try writer.interface.writeAll("x");
    try testing.expectError(error.WriteFailed, writer.interface.flush());
}

test "hub: a connection with a sink gets its head and its events through it, never through a socket" {
    const was = asServer();
    defer _ = timed_stream.setServing(was);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    var kept: Kept = .{};
    kept.init();
    defer kept.deinit();

    // No socket at all: a write that went to `stream` would not arrive.
    try hub.add(.{ .id = 1, .stream = undefined, .sink = &kept.sink, .channel = "room:1", .type = .sse, .head = "retry: 3000\n\n" });
    try testing.expectEqual(0, kept.pieces);
    hub.emitTo("room:1", "ping", .{ .n = 1 });
    try testing.expect(std.mem.startsWith(u8, kept.bytes.items, "retry: 3000\n\n"));
    try testing.expect(std.mem.indexOf(u8, kept.bytes.items, "event: ping\ndata: {\"n\":1}\n\n") != null);
    try testing.expectEqual(1, hub.count());
    hub.remove(1);
}

test "hub: a sink whose write fails is dropped and closed, which is what wakes its handler" {
    const was = asServer();
    defer _ = timed_stream.setServing(was);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    var kept: Kept = .{ .failing = true };
    kept.init();
    defer kept.deinit();

    try hub.add(.{ .id = 1, .stream = undefined, .sink = &kept.sink, .channel = "room:1", .type = .sse });
    try testing.expect(!kept.sink.isClosed());
    hub.emitTo("room:1", "ping", .{ .n = 1 });
    try testing.expectEqual(0, hub.count());
    try testing.expect(kept.sink.isClosed());
    // Returns at once: the handler's wait is over.
    kept.sink.wait(io);
}

test "Sink: a piece from a thread that runs no connections waits in the queue for the handler's task" {
    const was = timed_stream.setServing(false);
    defer _ = timed_stream.setServing(was);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var kept: Kept = .{};
    kept.init();
    defer kept.deinit();

    try kept.sink.write(io, "event: a\n\n");
    try kept.sink.write(io, "event: b\n\n");
    try testing.expectEqual(0, kept.pieces);
    // What `wait` does on the handler's task once woken: the queue in one piece.
    kept.sink.finish(io);
    try testing.expectEqual(1, kept.pieces);
    try testing.expectEqualStrings("event: a\n\nevent: b\n\n", kept.bytes.items);
}

test "Sink: a queue past its limit refuses the piece; a closed sink refuses everything" {
    const was = timed_stream.setServing(false);
    defer _ = timed_stream.setServing(was);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var kept: Kept = .{};
    kept.init();
    defer kept.deinit();
    kept.sink.queue_limit = 8;

    try kept.sink.write(io, "12345");
    try testing.expectError(error.ClientTooSlow, kept.sink.write(io, "6789"));
    kept.sink.close(io);
    try testing.expectError(error.SinkClosed, kept.sink.write(io, "1"));
    // Dropped: what was queued is not written after the close.
    kept.sink.finish(io);
    try testing.expectEqual(0, kept.pieces);
}

test "hub: a job's thread filling a slow client's queue drops it, and is not held" {
    const was = timed_stream.setServing(false);
    defer _ = timed_stream.setServing(was);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    var kept: Kept = .{};
    kept.init();
    defer kept.deinit();
    kept.sink.queue_limit = 64;

    try hub.add(.{ .id = 1, .stream = undefined, .sink = &kept.sink, .channel = "room:1", .type = .sse });
    const piece: [48]u8 = @splat('x');
    hub.emitHtmlTo("room:1", "", &piece);
    try testing.expectEqual(1, hub.count());
    hub.emitHtmlTo("room:1", "", &piece);
    try testing.expectEqual(0, hub.count());
    try testing.expect(kept.sink.isClosed());
    try testing.expectEqual(0, kept.pieces);
}
