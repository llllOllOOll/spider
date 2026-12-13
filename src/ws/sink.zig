//! Internal: where the hub writes for a connection whose socket stays with
//! the server. An HTTP server that frames a streamed response itself lends
//! no socket: the hub hands it each piece of the stream through a `Sink`,
//! and closes the sink, not a socket, when a write fails.

const std = @import("std");

pub const Sink = struct {
    context: *anyopaque,
    /// Sends `bytes` as the next piece of the stream; an error means the
    /// client is gone or too slow, and the hub drops the connection.
    writeFn: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,
    closed: std.Io.Event = .unset,

    /// The hub's side: nothing more will be written. Wakes `wait`.
    pub fn close(sink: *Sink, io: std.Io) void {
        sink.closed.set(io);
    }

    /// The handler's side: returns when the hub closed the sink, or when
    /// the server canceled the request (its client left, it is stopping).
    pub fn wait(sink: *Sink, io: std.Io) void {
        sink.closed.wait(io) catch {};
    }

    /// A `std.Io.Writer` over a sink: each flush is one piece.
    pub const Writer = struct {
        sink: *Sink,
        interface: std.Io.Writer,

        pub fn init(sink: *Sink, buffer: []u8) Writer {
            return .{ .sink = sink, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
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
            w.sink.writeFn(w.sink.context, bytes) catch return error.WriteFailed;
        }
    };
};

const testing = std.testing;
const Hub = @import("hub.zig").Hub;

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
    var kept: Kept = .{};
    kept.init();
    defer kept.deinit();
    var buffer: [8]u8 = undefined;
    var writer = Sink.Writer.init(&kept.sink, &buffer);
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
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var hub = Hub.init(testing.allocator, io);
    defer hub.deinit();
    var kept: Kept = .{ .failing = true };
    kept.init();
    defer kept.deinit();

    try hub.add(.{ .id = 1, .stream = undefined, .sink = &kept.sink, .channel = "room:1", .type = .sse });
    try testing.expect(!kept.sink.closed.isSet());
    hub.emitTo("room:1", "ping", .{ .n = 1 });
    try testing.expectEqual(0, hub.count());
    try testing.expect(kept.sink.closed.isSet());
    // Returns at once: the handler's wait is over.
    kept.sink.wait(io);
}
