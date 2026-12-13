//! Internal: a TCP connection whose every wait ends by a deadline. A wait
//! that reaches it fails with `error.Timeout`; one whose task is canceled
//! fails with `error.Canceled`. The two stay apart because the server
//! answers them differently (a deadline is the peer's fault, a cancelation
//! the server's own decision).
const std = @import("std");
const runtime = @import("runtime");
const write_now = @import("write_now.zig");

pub const Error = error{
    Timeout,
    Canceled,
    /// The peer closed its side.
    EndOfStream,
    /// The peer reset the connection.
    Reset,
    /// The runtime cannot wait with a deadline (std.Io.Threaded on a
    /// system without the means to). The server refuses to run there
    /// rather than wait without one.
    DeadlineUnavailable,
    /// Any other failure of the socket; the connection is over.
    Failed,
};

pub const Tcp = struct {
    stream: std.Io.net.Stream,

    /// The address of the other end.
    pub fn peer(tcp: Tcp) std.Io.net.IpAddress {
        return tcp.stream.socket.address;
    }

    /// Reads at least one byte into `buffer`, waiting until `deadline` at most.
    pub fn read(tcp: Tcp, io: std.Io, buffer: []u8, deadline: runtime.Deadline) Error!usize {
        var data: [1][]u8 = .{buffer};
        const operation: std.Io.Operation = .{ .net_read = .{ .socket_handle = tcp.stream.socket.handle, .data = &data } };
        const result = (try operate(io, operation, deadline)).net_read catch |err| return switch (err) {
            error.ConnectionResetByPeer => error.Reset,
            else => error.Failed,
        };
        if (result.data_len == 0) return error.EndOfStream;
        return result.data_len;
    }

    /// Waits until the peer has sent a byte, without taking it: the bytes
    /// stay for the next read. A wait canceled midway loses nothing.
    pub fn peek(tcp: Tcp, io: std.Io, deadline: runtime.Deadline) Error!void {
        var byte: [1]u8 = undefined;
        var message: [1]std.Io.net.IncomingMessage = .{.init};
        const operation: std.Io.Operation = .{ .net_receive = .{
            .socket_handle = tcp.stream.socket.handle,
            .message_buffer = &message,
            .data_buffer = &byte,
            .flags = .{ .peek = true },
        } };
        const result = (try operate(io, operation, deadline)).net_receive;
        if (result[0]) |err| return switch (err) {
            error.ConnectionResetByPeer => error.Reset,
            else => error.Failed,
        };
        if (result[1] == 0 or message[0].data.len == 0) return error.EndOfStream;
    }

    /// Writes every byte of `parts`, in order, waiting until `deadline` at
    /// most for all of them. What the socket takes at once is written
    /// without a wait, so without a deadline to arm; only the bytes left
    /// wait, and a deadline for one wait becomes a moment at the first of
    /// those waits, for the ones after it.
    pub fn writeAll(tcp: Tcp, io: std.Io, parts: []const []const u8, given: runtime.Deadline) Error!void {
        var deadline = given;
        var left: Left = .{ .parts = parts };
        var waited = false;
        // Past the empty parts: nothing is asked of the socket for them.
        left.advance(0);
        while (left.part < parts.len) {
            var pending: [write_now.max_parts][]const u8 = undefined;
            const now = left.next(&pending);
            if (write_now.writeNow(tcp.stream.socket.handle, now)) |written| {
                left.advance(written);
                continue;
            }
            if (waited) deadline = deadline.pinned(io);
            waited = true;
            left.advance(try tcp.write(io, now, deadline));
        }
    }

    /// The bytes of a write still to send.
    const Left = struct {
        parts: []const []const u8,
        part: usize = 0,
        /// Bytes of `parts[part]` sent already.
        offset: usize = 0,

        fn next(left: *const Left, into: *[write_now.max_parts][]const u8) []const []const u8 {
            const count = @min(left.parts.len - left.part, into.len);
            into[0] = left.parts[left.part][left.offset..];
            for (1..count) |i| into[i] = left.parts[left.part + i];
            return into[0..count];
        }

        fn advance(left: *Left, written: usize) void {
            var rest = written;
            while (left.part < left.parts.len and rest >= left.parts[left.part].len - left.offset) {
                rest -= left.parts[left.part].len - left.offset;
                left.part += 1;
                left.offset = 0;
            }
            left.offset += rest;
        }
    };

    /// One write: some of the bytes of `parts`, at least one.
    fn write(tcp: Tcp, io: std.Io, parts: []const []const u8, deadline: runtime.Deadline) Error!usize {
        const operation: std.Io.Operation = .{ .net_write = .{ .socket_handle = tcp.stream.socket.handle, .data = parts } };
        return (try operate(io, operation, deadline)).net_write catch |err| switch (err) {
            error.ConnectionResetByPeer => error.Reset,
            else => error.Failed,
        };
    }

    /// Ends the sending side (a FIN): the peer reads what was sent, then
    /// the end of the stream.
    pub fn shutdownSend(tcp: Tcp, io: std.Io) void {
        tcp.stream.shutdown(io, .send) catch {};
    }

    /// Ends the reading side: a read waiting on it, from any task, returns
    /// the end of the stream. How Shutdown wakes a connection.
    pub fn shutdownReceive(tcp: Tcp, io: std.Io) void {
        tcp.stream.shutdown(io, .recv) catch {};
    }

    pub fn close(tcp: Tcp, io: std.Io) void {
        tcp.stream.close(io);
    }
};

fn operate(io: std.Io, operation: std.Io.Operation, deadline: runtime.Deadline) Error!std.Io.Operation.Result {
    if (deadline.passed(io)) return error.Timeout;
    return io.operateTimeout(operation, deadline.timeout()) catch |err| switch (err) {
        error.Timeout => error.Timeout,
        error.Canceled => error.Canceled,
        error.ConcurrencyUnavailable => error.DeadlineUnavailable,
    };
}
