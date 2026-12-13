//! Internal: the server's configuration, checked once, before any socket
//! opens (P7). `validate` is the only way to get a `Valid`, and the
//! server takes nothing else: a configuration it runs with has been
//! checked, and it is a copy no one can change afterwards.
const std = @import("std");
const limits = @import("limits.zig");

pub const Config = struct {
    limits: limits.Limits = .{},
    deadlines: limits.Deadlines = .{},
};

/// A configuration that passed `validate`.
pub const Valid = struct {
    config: Config,
};

pub fn validate(given: Config) error{InvalidConfig}!Valid {
    var buffer: [128]u8 = undefined;
    if (problem(given, &buffer) != null) return error.InvalidConfig;
    return .{ .config = given };
}

/// The first rule `given` breaks, said in `buffer`; null when it is valid.
pub fn problem(given: Config, buffer: []u8) ?[]const u8 {
    return limitsProblem(given.limits, buffer) orelse deadlinesProblem(given.deadlines);
}

/// A request line needs a method, a target and a version, and the head an
/// empty line: 256 bytes is the least that serves anything.
const min_head_bytes = 256;
/// A status line, a Content-Length and a few fields.
const min_write_buffer_bytes = 512;
/// Sixteen hexadecimal digits and CRLF.
const min_chunk_line_bytes = 18;

fn limitsProblem(given: limits.Limits, buffer: []u8) ?[]const u8 {
    if (given.head_bytes < min_head_bytes) {
        return say(buffer, "limits.head_bytes is {d}; a head needs at least {d}", .{ given.head_bytes, min_head_bytes });
    }
    if (given.target_bytes == 0) return "limits.target_bytes must be at least 1";
    if (given.target_bytes >= given.head_bytes) {
        return say(buffer, "limits.target_bytes ({d}) must be smaller than limits.head_bytes ({d})", .{ given.target_bytes, given.head_bytes });
    }
    if (given.fields == 0) return "limits.fields must be at least 1 (an HTTP/1.1 request has a Host)";
    if (given.chunk_line_bytes < min_chunk_line_bytes) {
        return say(buffer, "limits.chunk_line_bytes is {d}; a chunk size line needs at least {d}", .{ given.chunk_line_bytes, min_chunk_line_bytes });
    }
    if (given.requests_per_connection == 0) return "limits.requests_per_connection must be at least 1";
    if (given.connections == 0) return "limits.connections must be at least 1";
    if (given.read_buffer_bytes <= given.head_bytes) {
        return say(buffer, "limits.read_buffer_bytes ({d}) must be larger than limits.head_bytes ({d})", .{ given.read_buffer_bytes, given.head_bytes });
    }
    if (given.write_buffer_bytes < min_write_buffer_bytes) {
        return say(buffer, "limits.write_buffer_bytes is {d}; a response head needs at least {d}", .{ given.write_buffer_bytes, min_write_buffer_bytes });
    }
    if (given.memory_bytes < given.read_buffer_bytes + given.write_buffer_bytes + given.request_memory_retain_bytes) {
        return say(buffer, "limits.memory_bytes ({d}) does not hold one connection's buffers and kept request memory", .{given.memory_bytes});
    }
    return null;
}

fn deadlinesProblem(given: limits.Deadlines) ?[]const u8 {
    if (given.idle_ms <= 0) return "deadlines.idle_ms must be positive";
    if (given.head_ms <= 0) return "deadlines.head_ms must be positive";
    if (given.body_read_ms <= 0) return "deadlines.body_read_ms must be positive";
    if (given.write_ms <= 0) return "deadlines.write_ms must be positive";
    if (given.cancel_grace_ms <= 0) return "deadlines.cancel_grace_ms must be positive";
    if (given.tick_ms <= 0) return "deadlines.tick_ms must be positive";
    if (given.keep_buffers_ms <= 0) return "deadlines.keep_buffers_ms must be positive";
    if (given.linger_ms < 0) return "deadlines.linger_ms must not be negative";
    if (given.drain_ms <= 0) return "deadlines.drain_ms must be positive";
    if ((given.request_ms orelse 1) <= 0) return "deadlines.request_ms must be positive, or null for none";
    if ((given.connection_age_ms orelse 1) <= 0) return "deadlines.connection_age_ms must be positive, or null for none";
    if (given.body_min_bytes_per_second > 0 and given.body_rate_grace_ms <= 0) {
        return "deadlines.body_rate_grace_ms must be positive when a minimum body rate is set";
    }
    return null;
}

fn say(buffer: []u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buffer, format, args) catch format;
}
