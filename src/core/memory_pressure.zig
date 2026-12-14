//! Internal: how close the process is to its memory limit, as a fraction
//! (0 to 1): the memory its cgroup uses over the cgroup's limit, the
//! limit a container runs under. Read at most once a second, by whichever
//! request asks first; the others read the last value. With no limit
//! (outside a container, or `max`), the pressure is 0. Admission
//! (admission.zig) turns it into actions.
const std = @import("std");
const Io = std.Io;

// cgroup v2, then v1: inside a container both are the container's own.
const v2_usage = "/sys/fs/cgroup/memory.current";
const v2_limit = "/sys/fs/cgroup/memory.max";
const v1_usage = "/sys/fs/cgroup/memory/memory.usage_in_bytes";
const v1_limit = "/sys/fs/cgroup/memory/memory.limit_in_bytes";

/// How often the files are read again.
pub const refresh_ns: i96 = std.time.ns_per_s;

pub const MemoryPressure = struct {
    /// A limit of the app's own, in bytes (0: the cgroup's alone); the
    /// smaller of the two counts.
    limit_bytes: u64 = 0,
    /// The last pressure read, in millionths (an atomic integer).
    _millionths: std.atomic.Value(u32) = .init(0),
    /// When the files are read next (awake clock, nanoseconds).
    _next_read: std.atomic.Value(i64) = .init(0),

    /// The pressure, read again from the cgroup files when the last read
    /// is more than `refresh_ns` old.
    pub fn current(self: *MemoryPressure, io: Io) f64 {
        const now: i64 = @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
        const next = self._next_read.load(.monotonic);
        if (now >= next and self._next_read.cmpxchgStrong(next, now + @as(i64, refresh_ns), .monotonic, .monotonic) == null) {
            const read = readPressure(io, self.limit_bytes);
            self._millionths.store(@intFromFloat(@min(read, 4.0) * 1_000_000), .monotonic);
        }
        return @as(f64, @floatFromInt(self._millionths.load(.monotonic))) / 1_000_000;
    }
};

fn readPressure(io: Io, own_limit: u64) f64 {
    if (readUsage(io, v2_usage, v2_limit)) |u| return pressureOf(u.usage, u.limit, own_limit);
    if (readUsage(io, v1_usage, v1_limit)) |u| return pressureOf(u.usage, u.limit, own_limit);
    return pressureOf(0, null, own_limit);
}

const Usage = struct { usage: u64, limit: ?u64 };

fn readUsage(io: Io, usage_path: []const u8, limit_path: []const u8) ?Usage {
    var usage_buf: [32]u8 = undefined;
    var limit_buf: [32]u8 = undefined;
    const usage_text = readSmall(io, usage_path, &usage_buf) orelse return null;
    const limit_text = readSmall(io, limit_path, &limit_buf) orelse return null;
    return .{
        .usage = std.fmt.parseInt(u64, usage_text, 10) catch return null,
        .limit = parseLimit(limit_text),
    };
}

/// The limit in a cgroup file: null for none ("max" in v2, "-1" or a
/// number near 2^63 in v1).
fn parseLimit(text: []const u8) ?u64 {
    if (std.mem.eql(u8, text, "max") or std.mem.eql(u8, text, "-1")) return null;
    const limit = std.fmt.parseInt(u64, text, 10) catch return null;
    return if (limit >= 1 << 62) null else limit;
}

/// usage over the smaller limit; 0 with no limit at all.
fn pressureOf(usage: u64, cgroup_limit: ?u64, own_limit: u64) f64 {
    var limit = cgroup_limit orelse 0;
    if (own_limit > 0 and (limit == 0 or own_limit < limit)) limit = own_limit;
    if (limit == 0) return 0;
    return @as(f64, @floatFromInt(usage)) / @as(f64, @floatFromInt(limit));
}

fn readSmall(io: Io, path: []const u8, buf: []u8) ?[]const u8 {
    const text = Io.Dir.cwd().readFile(io, path, buf) catch return null;
    return std.mem.trim(u8, text, " \n");
}

test "parseLimit: max, -1 and a huge v1 value mean no limit" {
    try std.testing.expectEqual(@as(?u64, null), parseLimit("max"));
    try std.testing.expectEqual(@as(?u64, null), parseLimit("-1"));
    try std.testing.expectEqual(@as(?u64, null), parseLimit("9223372036854771712"));
    try std.testing.expectEqual(@as(?u64, 402653184), parseLimit("402653184"));
}

test "pressureOf: usage over the smaller limit, 0 without one" {
    try std.testing.expectEqual(@as(f64, 0.5), pressureOf(200, 400, 0));
    try std.testing.expectEqual(@as(f64, 1.0), pressureOf(200, 400, 200));
    try std.testing.expectEqual(@as(f64, 0.5), pressureOf(200, null, 400));
    try std.testing.expectEqual(@as(f64, 0), pressureOf(200, null, 0));
}

test "MemoryPressure: an own limit far below the usage reads as full" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var pressure: MemoryPressure = .{ .limit_bytes = 1 };
    // Without cgroup files (outside a container) the usage reads 0: 0 / 1.
    // With them, any usage over a 1-byte limit is past full.
    const value = pressure.current(threaded.io());
    try std.testing.expect(value == 0 or value >= 1);
}
