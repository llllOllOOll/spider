//! `spider.LatestFrame`: the newest frame of a live picture (a camera, a
//! screen), published by the code that produces it and read by every
//! `spider.Stream` that follows it. It keeps one frame, never a queue: a
//! reader that falls behind skips to the newest one, so memory stays flat
//! and a slow client never delays the others.

const std = @import("std");
const Io = std.Io;

/// The newest frame of a live picture. Make one per picture, for as long as
/// the server runs (a global of the feature), publish to it from anywhere,
/// and stream it with `Stream.follow`.
///
/// ```zig
/// pub var camera: spider.LatestFrame = .init(std.heap.page_allocator);
///
/// // the thread that reads the camera
/// try camera.publish(io, jpeg);
///
/// // the route: .stream("/camera", controller.camera, .{ .authenticated = true })
/// fn camera(stream: *spider.Stream) !void {
///     try stream.follow(&camera, "image/jpeg");
/// }
/// ```
pub const LatestFrame = struct {
    gpa: std.mem.Allocator,
    _mutex: Io.Mutex = .init,
    _bytes: std.ArrayList(u8) = .empty,
    // How many frames were published; readers wait for it to change.
    _sequence: std.atomic.Value(u32) = .init(0),

    /// An empty frame source; `gpa` holds the copy of the newest frame.
    pub fn init(gpa: std.mem.Allocator) LatestFrame {
        return .{ .gpa = gpa };
    }

    /// Frees the copy of the newest frame. No stream may follow it any more.
    pub fn deinit(self: *LatestFrame) void {
        self._bytes.deinit(self.gpa);
    }

    /// Replaces the newest frame with a copy of `bytes` and wakes the
    /// streams that follow it. Any thread may call it. Fails with
    /// `error.OutOfMemory`, or `error.Canceled` when `io` cancels the wait
    /// for the lock.
    pub fn publish(self: *LatestFrame, io: Io, bytes: []const u8) !void {
        {
            try self._mutex.lock(io);
            defer self._mutex.unlock(io);
            self._bytes.clearRetainingCapacity();
            try self._bytes.appendSlice(self.gpa, bytes);
            _ = self._sequence.fetchAdd(1, .release);
        }
        io.futexWake(u32, &self._sequence.raw, std.math.maxInt(u32));
    }

    // internal: what Stream.follow waits for. Returns the number of the
    // newest frame once it differs from `seen`, or `seen` when `timeout`
    // passed first. The wait is short: a publisher on another Io wakes no
    // one here, and the next check sees its frame.
    pub fn waitNewer(self: *LatestFrame, io: Io, seen: u32, timeout: Io.Timeout) Io.Cancelable!u32 {
        const now = self._sequence.load(.acquire);
        if (now != seen) return now;
        try io.futexWaitTimeout(u32, &self._sequence.raw, seen, timeout);
        return self._sequence.load(.acquire);
    }

    // internal: copies the newest frame into `into` (owned by `gpa`), so it
    // is written to the client without holding the lock. False when nothing
    // was published yet.
    pub fn copyTo(self: *LatestFrame, io: Io, gpa: std.mem.Allocator, into: *std.ArrayList(u8)) !bool {
        try self._mutex.lock(io);
        defer self._mutex.unlock(io);
        if (self._sequence.load(.acquire) == 0) return false;
        into.clearRetainingCapacity();
        try into.appendSlice(gpa, self._bytes.items);
        return true;
    }
};

const testing = std.testing;

test "LatestFrame: keeps only the newest frame" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var frame: LatestFrame = .init(testing.allocator);
    defer frame.deinit();

    var copy: std.ArrayList(u8) = .empty;
    defer copy.deinit(testing.allocator);
    try testing.expect(!try frame.copyTo(io, testing.allocator, &copy));

    try frame.publish(io, "first");
    try frame.publish(io, "second");
    try testing.expect(try frame.copyTo(io, testing.allocator, &copy));
    try testing.expectEqualStrings("second", copy.items);
}

test "LatestFrame: waitNewer returns at once when a frame is newer, and the same number when the time runs out" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var frame: LatestFrame = .init(testing.allocator);
    defer frame.deinit();

    try frame.publish(io, "a");
    try testing.expectEqual(@as(u32, 1), try frame.waitNewer(io, 0, .none));

    const short: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } };
    try testing.expectEqual(@as(u32, 1), try frame.waitNewer(io, 1, short));
}
