//! Internal: the body of an HTTP/1.1 request (RFC 9112 §6 and §7), decoded
//! without I/O and without copying. The connection hands it the bytes it
//! has and gets back how many it used and the body bytes among them, as a
//! slice of what it handed in. Bytes after the body are never used: they
//! are the next request.
//!
//! Chunk extensions are skipped and trailers are checked and dropped:
//! nothing reads them, and a field that reaches the handler only after the
//! body would be a header the head never declared.
const std = @import("std");
const head = @import("head.zig");
const syntax = @import("syntax.zig");

pub const Ceilings = struct {
    /// The body's bytes, after chunked decoding.
    body_bytes: u64,
    /// One chunk-size line, or one trailer line, without its CRLF.
    line_bytes: usize,
    /// All the trailers, with their CRLFs.
    trailer_bytes: usize,
};

pub const Error = error{ Malformed, BodyTooLarge, TrailersTooLarge };

/// What one call to `decode` did.
pub const Step = struct {
    /// Bytes of the input used; the next call starts after them.
    consumed: usize,
    /// Body bytes, inside the consumed ones.
    data: []const u8 = "",
    /// The body has ended; the bytes after `consumed` are not the body's.
    done: bool = false,
};

/// The decoder of one request body. Nothing returned or used of `decode`
/// means the input ends before anything could be decoded: call it again
/// with more bytes.
pub const Body = struct {
    state: State,
    ceilings: Ceilings,
    received: u64 = 0,
    trailers_received: usize = 0,

    const State = union(enum) { length: u64, size_line, data: u64, data_end, trailers, done };

    /// Refuses a Content-Length over the ceiling before any of it is read.
    pub fn init(framing: head.Framing, ceilings: Ceilings) Error!Body {
        const state: State = switch (framing) {
            .none => .done,
            .length => |n| if (n > ceilings.body_bytes) return error.BodyTooLarge else if (n == 0) .done else .{ .length = n },
            .chunked => .size_line,
        };
        return .{ .state = state, .ceilings = ceilings };
    }

    /// Whether the body has ended.
    pub fn ended(self: *const Body) bool {
        return self.state == .done;
    }

    pub fn decode(self: *Body, bytes: []const u8) Error!Step {
        return switch (self.state) {
            .done => .{ .consumed = 0, .done = true },
            .length => |remaining| self.decodeLength(bytes, remaining),
            else => self.decodeChunked(bytes),
        };
    }

    fn decodeLength(self: *Body, bytes: []const u8, remaining: u64) Step {
        const n: usize = @intCast(@min(remaining, bytes.len));
        const done = n == remaining;
        self.state = if (done) .done else .{ .length = remaining - n };
        return .{ .consumed = n, .data = bytes[0..n], .done = done };
    }

    /// Runs the chunked states until there are body bytes to give, the
    /// input runs out, or the body ends.
    fn decodeChunked(self: *Body, bytes: []const u8) Error!Step {
        var consumed: usize = 0;
        while (true) {
            const rest = bytes[consumed..];
            switch (self.state) {
                .size_line => {
                    const line = try nextLine(rest, self.ceilings.line_bytes) orelse return .{ .consumed = consumed };
                    consumed += line.len + 2;
                    try self.startChunk(try chunkSize(line));
                },
                .data => |remaining| {
                    if (rest.len == 0) return .{ .consumed = consumed };
                    const n: usize = @intCast(@min(remaining, rest.len));
                    self.state = if (n == remaining) .data_end else .{ .data = remaining - n };
                    return .{ .consumed = consumed + n, .data = rest[0..n] };
                },
                .data_end => {
                    if (rest.len < 2) {
                        if (rest.len == 1 and rest[0] != '\r') return error.Malformed;
                        return .{ .consumed = consumed };
                    }
                    if (!std.mem.startsWith(u8, rest, "\r\n")) return error.Malformed;
                    consumed += 2;
                    self.state = .size_line;
                },
                .trailers => {
                    const line = try nextLine(rest, self.ceilings.line_bytes) orelse return .{ .consumed = consumed };
                    consumed += line.len + 2;
                    if (line.len == 0) {
                        self.state = .done;
                        return .{ .consumed = consumed, .done = true };
                    }
                    try self.dropTrailer(line);
                },
                .length, .done => unreachable,
            }
        }
    }

    /// Counts a chunk against the ceiling as soon as its size is known.
    fn startChunk(self: *Body, size: u64) Error!void {
        if (size == 0) {
            self.state = .trailers;
            return;
        }
        self.received = std.math.add(u64, self.received, size) catch return error.BodyTooLarge;
        if (self.received > self.ceilings.body_bytes) return error.BodyTooLarge;
        self.state = .{ .data = size };
    }

    fn dropTrailer(self: *Body, line: []const u8) Error!void {
        self.trailers_received += line.len + 2;
        if (self.trailers_received > self.ceilings.trailer_bytes) return error.TrailersTooLarge;
        _ = try syntax.field(line);
    }
};

/// The status a refusal is answered with.
pub fn status(err: Error) u16 {
    return switch (err) {
        error.Malformed => 400,
        error.BodyTooLarge => 413,
        error.TrailersTooLarge => 431,
    };
}

/// The line at the start of `bytes`, without its CRLF, or null while its
/// CRLF has not arrived. A line refused now is refused before its end.
fn nextLine(bytes: []const u8, max: usize) Error!?[]const u8 {
    const end = std.mem.indexOf(u8, bytes, "\r\n") orelse {
        try syntax.checkLineEndings(bytes);
        if (bytes.len > max + 1) return error.Malformed;
        return null;
    };
    if (end > max) return error.Malformed;
    return bytes[0..end];
}

/// RFC 9112 §7.1: hexadecimal digits, then nothing or extensions after a
/// semicolon. Extensions are skipped once they are known to hold no
/// control characters.
fn chunkSize(line: []const u8) Error!u64 {
    var size: u64 = 0;
    var digits: usize = 0;
    while (digits < line.len) : (digits += 1) {
        const value = std.fmt.charToDigit(line[digits], 16) catch break;
        size = std.math.mul(u64, size, 16) catch return error.Malformed;
        size += value;
    }
    if (digits == 0) return error.Malformed;
    const extensions = line[digits..];
    if (extensions.len == 0) return size;
    const first = std.mem.trimStart(u8, extensions, " \t");
    if (first.len == 0 or first[0] != ';') return error.Malformed;
    if (!syntax.isFieldText(extensions)) return error.Malformed;
    return size;
}
