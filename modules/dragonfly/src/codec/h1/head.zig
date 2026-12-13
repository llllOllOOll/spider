//! Internal: the head of an HTTP/1.1 request (RFC 9112), parsed strictly
//! and without I/O. The connection hands it the bytes read so far and
//! gets back the head, a request for more bytes, or the reason to refuse
//! it, which says its status. Whatever two parsers could read in two
//! different ways (the ground of request smuggling) is refused: a bare CR
//! or LF, whitespace before a colon, a folded field, a body length given
//! twice or in two ways.
const std = @import("std");

/// The ceilings of one head, in bytes. The number of fields is bounded by
/// the room the caller gives for them.
pub const Ceilings = struct {
    /// The whole head, empty lines before it and the empty line after it included.
    head_bytes: usize,
    /// The request target.
    target_bytes: usize,
};

pub const Version = enum { http_1_0, http_1_1 };

/// A header field. Both parts point into the bytes given to `parse`.
pub const Field = struct { name: []const u8, value: []const u8 };

/// How the body of the request is delimited.
pub const Framing = union(enum) { none, length: u64, chunked };

/// A request head. Every slice points into the bytes given to `parse`.
pub const Head = struct {
    method: []const u8,
    target: []const u8,
    version: Version,
    fields: []const Field,
    framing: Framing,
    /// Bytes the head took, empty line included: the body starts here.
    len: usize,
};

pub const Error = error{
    Malformed,
    HeadTooLarge,
    TargetTooLong,
    VersionNotSupported,
    EncodingNotImplemented,
};

pub const Result = union(enum) { incomplete, complete: Head };

/// Parses the head at the start of `bytes`, storing its fields in `fields`.
pub fn parse(bytes: []const u8, fields: []Field, ceilings: Ceilings) Error!Result {
    const start = skipEmptyLines(bytes);
    const rest = bytes[start..];
    const end = std.mem.indexOf(u8, rest, "\r\n\r\n") orelse {
        try refuseEarly(bytes, rest, ceilings);
        return .incomplete;
    };
    const len = start + end + 4;
    if (len > ceilings.head_bytes) return error.HeadTooLarge;

    var lines = std.mem.splitSequence(u8, rest[0..end], "\r\n");
    const line = try requestLine(lines.first(), ceilings);
    var count: usize = 0;
    while (lines.next()) |field_line| : (count += 1) {
        if (count == fields.len) return error.HeadTooLarge;
        fields[count] = try field(field_line);
    }
    try checkHost(fields[0..count], line.version);
    return .{ .complete = .{
        .method = line.method,
        .target = line.target,
        .version = line.version,
        .fields = fields[0..count],
        .framing = try framing(fields[0..count], line.version),
        .len = len,
    } };
}

/// The status a refusal is answered with.
pub fn status(err: Error) u16 {
    return switch (err) {
        error.Malformed => 400,
        error.TargetTooLong => 414,
        error.HeadTooLarge => 431,
        error.EncodingNotImplemented => 501,
        error.VersionNotSupported => 505,
    };
}

/// RFC 9112 §2.2: a server should ignore empty lines before the request line.
fn skipEmptyLines(bytes: []const u8) usize {
    var start: usize = 0;
    while (std.mem.startsWith(u8, bytes[start..], "\r\n")) start += 2;
    return start;
}

/// Refuses an incomplete head as soon as it cannot become a valid one, so
/// that a client cannot hold a connection by never sending the empty line.
fn refuseEarly(bytes: []const u8, rest: []const u8, ceilings: Ceilings) Error!void {
    try checkLineEndings(rest);
    if (std.mem.indexOf(u8, rest, "\r\n") == null) {
        const after_method = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        const target = rest[@min(after_method + 1, rest.len)..];
        const target_len = std.mem.indexOfScalar(u8, target, ' ') orelse target.len;
        if (target_len > ceilings.target_bytes) return error.TargetTooLong;
    }
    if (bytes.len >= ceilings.head_bytes) return error.HeadTooLarge;
}

fn checkLineEndings(bytes: []const u8) Error!void {
    for (bytes, 0..) |byte, i| {
        if (byte == '\n' and (i == 0 or bytes[i - 1] != '\r')) return error.Malformed;
        if (byte == '\r' and i + 1 < bytes.len and bytes[i + 1] != '\n') return error.Malformed;
    }
}

const RequestLine = struct { method: []const u8, target: []const u8, version: Version };

/// RFC 9112 §3: method, target and version, one space apart.
fn requestLine(line: []const u8, ceilings: Ceilings) Error!RequestLine {
    const method_end = std.mem.indexOfScalar(u8, line, ' ') orelse return error.Malformed;
    const method = line[0..method_end];
    if (!isToken(method)) return error.Malformed;

    const after_method = line[method_end + 1 ..];
    const target_end = std.mem.indexOfScalar(u8, after_method, ' ') orelse return error.Malformed;
    const target = after_method[0..target_end];
    if (target.len > ceilings.target_bytes) return error.TargetTooLong;
    if (target.len == 0) return error.Malformed;
    for (target) |byte| if (byte < 0x21 or byte > 0x7e) return error.Malformed;

    return .{ .method = method, .target = target, .version = try version(after_method[target_end + 1 ..]) };
}

fn version(text: []const u8) Error!Version {
    if (std.mem.eql(u8, text, "HTTP/1.1")) return .http_1_1;
    if (std.mem.eql(u8, text, "HTTP/1.0")) return .http_1_0;
    const is_version = text.len == 8 and std.mem.startsWith(u8, text, "HTTP/") and
        std.ascii.isDigit(text[5]) and text[6] == '.' and std.ascii.isDigit(text[7]);
    return if (is_version) error.VersionNotSupported else error.Malformed;
}

/// RFC 9112 §5: a name, a colon right after it, and a value without
/// control characters. A line that starts with whitespace continues the
/// previous field (obsolete folding) and is refused, as §5.2 allows.
fn field(line: []const u8) Error!Field {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Malformed;
    const name = line[0..colon];
    if (!isToken(name)) return error.Malformed;
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    for (value) |byte| {
        const visible = byte > 0x20 and byte != 0x7f;
        if (!visible and byte != ' ' and byte != '\t') return error.Malformed;
    }
    return .{ .name = name, .value = value };
}

/// RFC 9110 §5.6.2.
fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}

/// RFC 9112 §3.2: an HTTP/1.1 request has exactly one Host field.
fn checkHost(fields: []const Field, request_version: Version) Error!void {
    var hosts: usize = 0;
    for (fields) |f| {
        if (std.ascii.eqlIgnoreCase(f.name, "host")) hosts += 1;
    }
    if (hosts > 1) return error.Malformed;
    if (hosts == 0 and request_version == .http_1_1) return error.Malformed;
}

/// RFC 9112 §6. Stricter than the RFC where it leaves a choice: a
/// Content-Length given twice is refused even when both agree.
fn framing(fields: []const Field, request_version: Version) Error!Framing {
    var length: ?u64 = null;
    var coding: ?[]const u8 = null;
    for (fields) |f| {
        if (std.ascii.eqlIgnoreCase(f.name, "content-length")) {
            if (length != null) return error.Malformed;
            length = try contentLength(f.value);
        } else if (std.ascii.eqlIgnoreCase(f.name, "transfer-encoding")) {
            if (coding != null) return error.Malformed;
            coding = f.value;
        }
    }
    if (coding) |value| {
        if (length != null or request_version == .http_1_0) return error.Malformed;
        return transferCoding(value);
    }
    if (length) |n| return .{ .length = n };
    return .none;
}

fn contentLength(value: []const u8) Error!u64 {
    if (value.len == 0) return error.Malformed;
    var n: u64 = 0;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.Malformed;
        n = std.math.mul(u64, n, 10) catch return error.Malformed;
        n = std.math.add(u64, n, byte - '0') catch return error.Malformed;
    }
    return n;
}

/// Only chunked is decoded. A body whose last coding is not chunked has
/// no end the server could find (§6.3), so it is malformed; chunked after
/// other codings is valid but not implemented.
fn transferCoding(value: []const u8) Error!Framing {
    if (std.ascii.eqlIgnoreCase(value, "chunked")) return .chunked;
    const last_comma = std.mem.lastIndexOfScalar(u8, value, ',') orelse return error.Malformed;
    const last = std.mem.trim(u8, value[last_comma + 1 ..], " \t");
    if (std.ascii.eqlIgnoreCase(last, "chunked")) return error.EncodingNotImplemented;
    return error.Malformed;
}
