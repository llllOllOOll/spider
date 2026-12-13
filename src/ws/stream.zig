//! `spider.Stream`: one client of a stream route, which receives a live
//! picture (a camera, a screen) frame after frame, each as it is: a JPEG is
//! not re-encoded. The page shows it with `<spider-frames src="/camera">`,
//! the element of `/_spider/frames.js`, which draws each frame on a canvas;
//! it works the same in a browser and in a desktop window.
//!
//! The response is `application/vnd.spider.frames; type=<the frames' MIME
//! type>`, and its body is the frames one after the other, each led by its
//! length as 4 bytes, big-endian.

const std = @import("std");
const net = std.Io.net;
const Ctx = @import("../core/context.zig").Ctx;
const Response = @import("../core/context.zig").Response;
const Handler = @import("../routing/router.zig").Handler;
const Watchdog = @import("../core/watchdog.zig").Watchdog;
const TimedWriter = @import("../core/timed_stream.zig").TimedWriter;
const LatestFrame = @import("latest_frame.zig").LatestFrame;
const isDisconnect = @import("sse.zig").isDisconnect;

/// The client of a stream route (`Server.stream`, `Group.stream`). The
/// handler sends frames with `frame`, or follows a `LatestFrame` with
/// `follow`; when it returns, the connection is closed.
///
/// ```zig
/// fn camera(stream: *spider.Stream) !void {
///     try stream.follow(&frames.camera, "image/jpeg");
/// }
/// ```
///
/// An error the handler returns ends the stream and is logged at `warn`,
/// except one that only says the client went away.
pub const Stream = struct {
    _stream: net.Stream,
    _watch: ?*Watchdog.Entry,
    _write_timeout_ms: u32,
    // The frames' MIME type, set by the first frame; null before it.
    _media_type: ?[]const u8 = null,
    /// The request's params when the stream opened: route segments and what
    /// the middlewares set. See `param`.
    params: std.StringHashMapUnmanaged([]const u8) = .{},
    /// Lives as long as the stream.
    arena: std.mem.Allocator,
    /// The server's Io.
    io: std.Io,

    /// Sends one frame, which replaces the previous one on the page.
    /// `media_type` is its MIME type (`image/jpeg`), the same for every
    /// frame of the stream: another one fails with `error.MediaTypeChanged`.
    /// Fails with `error.WriteFailed` when the client is gone or stopped
    /// reading for longer than `Config.stream_write_timeout_ms`, and with
    /// `error.FrameTooLarge` past 4 GiB.
    pub fn frame(self: *Stream, media_type: []const u8, bytes: []const u8) !void {
        if (self._media_type) |known| {
            if (!std.mem.eql(u8, known, media_type)) return error.MediaTypeChanged;
        }
        const len = std.math.cast(u32, bytes.len) orelse return error.FrameTooLarge;
        if (self._watch) |w| if (self._write_timeout_ms != 0) w.armWrite(self._write_timeout_ms);
        defer if (self._watch) |w| w.disarm();
        var buf: [512]u8 = undefined;
        var writer = TimedWriter.init(self._stream, self.io, self._watch, &buf);
        const out = &writer.interface;
        if (self._media_type == null) try writeHead(out, media_type);
        self._media_type = media_type;
        try out.writeInt(u32, len, .big);
        try out.writeAll(bytes);
        try out.flush();
    }

    /// Sends every frame published to `source`, from the newest one on,
    /// until the client goes away (then it returns `error.WriteFailed`, which
    /// is not logged). A client that reads slower than frames arrive skips
    /// to the newest. When nothing new arrives for a second, the newest
    /// frame goes out again: that finds a client that left while the
    /// picture was still.
    pub fn follow(self: *Stream, source: *LatestFrame, media_type: []const u8) !void {
        var newest: std.ArrayList(u8) = .empty;
        defer newest.deinit(source.gpa);
        var seen: u32 = 0;
        var sent_at = std.Io.Clock.Timestamp.now(self.io, .awake);
        while (true) {
            const number = try source.waitNewer(self.io, seen, check_every);
            const quiet = sent_at.durationTo(std.Io.Clock.Timestamp.now(self.io, .awake));
            if (number == seen and quiet.raw.toMilliseconds() < resend_after_ms) continue;
            if (!try source.copyTo(self.io, source.gpa, &newest)) continue;
            try self.frame(media_type, newest.items);
            seen = number;
            sent_at = std.Io.Clock.Timestamp.now(self.io, .awake);
        }
    }

    /// A param of the request, or null.
    pub fn param(self: *Stream, key: []const u8) ?[]const u8 {
        return self.params.get(key);
    }
};

/// The response's MIME type, without the frames' type.
pub const content_type = "application/vnd.spider.frames";

fn writeHead(out: *std.Io.Writer, media_type: ?[]const u8) !void {
    try out.writeAll("HTTP/1.1 200 OK\r\nContent-Type: " ++ content_type);
    if (media_type) |t| try out.print("; type={s}", .{t});
    try out.writeAll("\r\nCache-Control: no-cache, no-store\r\nConnection: close\r\n\r\n");
}

// How long follow() waits for a frame before it looks again: a publisher
// on another Io does not wake it, so this bounds the delay that adds.
const check_every: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } };
const resend_after_ms = 1000;

// internal: wraps a stream handler into a route handler, for `Server.stream`
// and `Group.stream`. Kept here, like the SSE one, so routing/group.zig
// does not import core/app.zig.
pub fn buildHandler(comptime handler: fn (*Stream) anyerror!void) Handler {
    const W = struct {
        pub fn call(ctx: *Ctx) anyerror!Response {
            var stream = Stream{
                ._stream = try ctx.rawStream(),
                ._watch = ctx._watch,
                ._write_timeout_ms = ctx._stream_write_timeout_ms,
                .params = ctx.params,
                .arena = ctx.arena,
                .io = ctx._io,
            };
            handler(&stream) catch |err| {
                if (!isDisconnect(err)) std.log.warn("rid={s} GET {s}: the stream handler ended with error.{s}", .{ ctx.requestId(), ctx.getPath(), @errorName(err) });
            };
            // A handler that sent nothing still answers, with no frames.
            if (stream._media_type == null) writeEmpty(&stream);
            return Response{ .raw = true };
        }
    };
    return W.call;
}

fn writeEmpty(stream: *Stream) void {
    var buf: [256]u8 = undefined;
    var writer = TimedWriter.init(stream._stream, stream.io, stream._watch, &buf);
    // The client may be gone already: then there is no one to answer.
    writeHead(&writer.interface, null) catch return;
    writer.interface.flush() catch return;
}

// internal: `/_spider/frames.js`, the `<spider-frames>` element, served by
// a server that has a stream route.
pub const script = @embedFile("frames.js");
// internal: where the server serves `script`.
pub const script_path = "/_spider/frames.js";

// internal: the route that serves `script`.
pub fn serveScript(c: *Ctx) !Response {
    return Response{
        .body = script,
        .content_type = "text/javascript; charset=utf-8",
        .headers = try c.arena.dupe([2][]const u8, &.{.{ "Cache-Control", "no-cache" }}),
    };
}

const testing = std.testing;
const posix = std.posix;

fn socketPair() ![2]net.Socket {
    // A Unix socket pair; Windows has none (the end-to-end tests cover it).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fds: [2]posix.fd_t = undefined;
    if (posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0, &fds) != 0) return error.Unexpected;
    const any: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
    return .{ .{ .handle = fds[0], .address = any }, .{ .handle = fds[1], .address = any } };
}

test "Stream: the first frame carries the response head; each frame is led by its length" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try socketPair();
    defer sockets[0].close(io);
    defer sockets[1].close(io);

    var stream = Stream{ ._stream = .{ .socket = sockets[0] }, ._watch = null, ._write_timeout_ms = 0, .arena = testing.allocator, .io = io };
    try stream.frame("image/jpeg", "AB");
    try stream.frame("image/jpeg", "C");

    const expected = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.spider.frames; type=image/jpeg\r\n" ++
        "Cache-Control: no-cache, no-store\r\nConnection: close\r\n\r\n" ++
        "\x00\x00\x00\x02AB" ++ "\x00\x00\x00\x01C";
    var got: [expected.len]u8 = undefined;
    var read_buf: [256]u8 = undefined;
    var reader = net.Stream.Reader.init(.{ .socket = sockets[1] }, io, &read_buf);
    try reader.interface.readSliceAll(&got);
    try testing.expectEqualStrings(expected, &got);
}

test "Stream: every frame of a stream has the same type" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const sockets = try socketPair();
    defer sockets[0].close(io);
    defer sockets[1].close(io);

    var stream = Stream{ ._stream = .{ .socket = sockets[0] }, ._watch = null, ._write_timeout_ms = 0, .arena = testing.allocator, .io = io };
    try stream.frame("image/jpeg", "A");
    try testing.expectError(error.MediaTypeChanged, stream.frame("image/png", "B"));
}
