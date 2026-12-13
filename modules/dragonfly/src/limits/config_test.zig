//! Internal: each rule of the configuration, refused with its reason.
const std = @import("std");
const limits = @import("limits.zig");

fn expectProblem(given: limits.Config, expected: []const u8) !void {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(expected, limits.problem(given, &buffer) orelse "(accepted)");
    try std.testing.expectError(error.InvalidConfig, limits.validate(given));
}

test "the defaults are valid" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqual(null, limits.problem(.{}, &buffer));
    const valid = try limits.validate(.{});
    try std.testing.expectEqual(16 * 1024, valid.config.limits.head_bytes);
}

test "a head ceiling too small for a request line is refused" {
    try expectProblem(.{ .limits = .{ .head_bytes = 100 } }, "limits.head_bytes is 100; a head needs at least 256");
    try expectProblem(.{ .limits = .{ .head_bytes = 1024, .target_bytes = 1024 } }, "limits.target_bytes (1024) must be smaller than limits.head_bytes (1024)");
    try expectProblem(.{ .limits = .{ .target_bytes = 0 } }, "limits.target_bytes must be at least 1");
}

test "zero where at least one is needed is refused" {
    try expectProblem(.{ .limits = .{ .fields = 0 } }, "limits.fields must be at least 1 (an HTTP/1.1 request has a Host)");
    try expectProblem(.{ .limits = .{ .requests_per_connection = 0 } }, "limits.requests_per_connection must be at least 1");
    try expectProblem(.{ .limits = .{ .connections = 0 } }, "limits.connections must be at least 1");
    try expectProblem(.{ .limits = .{ .chunk_line_bytes = 8 } }, "limits.chunk_line_bytes is 8; a chunk size line needs at least 18");
}

test "connection buffers too small for their contents, or a memory ceiling below one connection, are refused" {
    try expectProblem(.{ .limits = .{ .read_buffer_bytes = 16 * 1024 } }, "limits.read_buffer_bytes (16384) must be larger than limits.head_bytes (16384)");
    try expectProblem(.{ .limits = .{ .write_buffer_bytes = 100 } }, "limits.write_buffer_bytes is 100; a response head needs at least 512");
    try expectProblem(.{ .limits = .{ .memory_bytes = 64 * 1024 } }, "limits.memory_bytes (65536) does not hold one connection's buffers and kept request memory");
}

test "a deadline that is zero or negative is refused" {
    try expectProblem(.{ .deadlines = .{ .idle_ms = 0 } }, "deadlines.idle_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .head_ms = -1 } }, "deadlines.head_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .body_read_ms = 0 } }, "deadlines.body_read_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .write_ms = 0 } }, "deadlines.write_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .cancel_grace_ms = 0 } }, "deadlines.cancel_grace_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .tick_ms = 0 } }, "deadlines.tick_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .keep_buffers_ms = 0 } }, "deadlines.keep_buffers_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .request_ms = 0 } }, "deadlines.request_ms must be positive, or null for none");
    try expectProblem(.{ .deadlines = .{ .connection_age_ms = -5 } }, "deadlines.connection_age_ms must be positive, or null for none");
    try expectProblem(.{ .deadlines = .{ .linger_ms = -1 } }, "deadlines.linger_ms must not be negative");
    try expectProblem(.{ .deadlines = .{ .drain_ms = 0 } }, "deadlines.drain_ms must be positive");
    try expectProblem(.{ .deadlines = .{ .body_min_bytes_per_second = 10, .body_rate_grace_ms = 0 } }, "deadlines.body_rate_grace_ms must be positive when a minimum body rate is set");
}
