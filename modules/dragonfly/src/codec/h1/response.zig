//! Internal: the head of an HTTP/1.1 response (RFC 9112 §4 to §7), written
//! into a buffer without I/O. The server frames every body: Content-Length
//! when the length is known, chunked when it is not, the end of the
//! connection for an HTTP/1.0 client. The handler's own hop-by-hop and
//! framing fields are dropped, and a field that could split the response
//! (CR, LF, any control character) is refused.
//!
//! Chunk data is never copied: the connection writes `chunkStart`, the
//! data and `chunk_end` side by side, and `last_chunk` at the end.
const std = @import("std");
const head = @import("head.zig");
const syntax = @import("syntax.zig");

pub const Field = syntax.Field;

/// How the body that follows the head is delimited.
pub const Framing = union(enum) {
    /// No body follows (1xx, 204, 304, an answer to HEAD).
    none,
    length: u64,
    chunked,
    /// The body ends when the connection closes (HTTP/1.0, unknown length).
    close,
};

pub const Response = struct {
    status: u16,
    /// The handler's fields, in its order.
    fields: []const Field,
    /// The body's length, or null when it is not known before it is written.
    length: ?u64,
    request_version: head.Version,
    head_request: bool = false,
    /// Whether the server wants to keep the connection after this response.
    keep_alive: bool,
};

pub const Written = struct {
    /// Bytes of the head in the buffer.
    len: usize,
    framing: Framing,
    /// Whether the connection stays open after the body.
    keep_alive: bool,
    /// How many of the handler's fields were dropped.
    dropped: usize,
};

pub const Error = error{ InvalidStatus, InvalidField, BodyNotAllowed, NoSpace };

pub const chunk_end = "\r\n";
pub const last_chunk = "0\r\n\r\n";

/// Writes the head into `out`.
pub fn writeHead(out: []u8, response: Response) Error!Written {
    if (response.status < 100 or response.status > 599) return error.InvalidStatus;
    for (response.fields) |field| try checkField(field);
    const framing = try framingOf(response);
    const keep_alive = response.keep_alive and framing != .close;

    var writer: std.Io.Writer = .fixed(out);
    var dropped: usize = 0;
    writeAll(&writer, response, framing, keep_alive, &dropped) catch return error.NoSpace;
    return .{ .len = writer.end, .framing = framing, .keep_alive = keep_alive, .dropped = dropped };
}

/// The line that starts a chunk of `len` bytes (`len` > 0): its size in
/// hexadecimal and CRLF.
pub fn chunkStart(out: *[18]u8, len: u64) []const u8 {
    return std.fmt.bufPrint(out, "{x}\r\n", .{len}) catch unreachable;
}

/// The fields a handler may not set: they describe one connection
/// (RFC 9110 §7.6.1), or the framing the server owns.
pub fn isServerOwned(name: []const u8) bool {
    const owned = [_][]const u8{
        "connection",        "keep-alive", "proxy-connection", "te", "trailer",
        "transfer-encoding", "upgrade",    "content-length",
    };
    for (owned) |owned_name| {
        if (std.ascii.eqlIgnoreCase(name, owned_name)) return true;
    }
    return false;
}

fn checkField(field: Field) Error!void {
    if (!syntax.isToken(field.name)) return error.InvalidField;
    for (field.value) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return error.InvalidField;
    }
}

/// RFC 9110 §6.4.1 and RFC 9112 §6.3.
fn framingOf(response: Response) Error!Framing {
    const no_body = response.status < 200 or response.status == 204 or response.status == 304;
    if (no_body) {
        if ((response.length orelse 0) > 0) return error.BodyNotAllowed;
        return .none;
    }
    if (response.head_request) return .none;
    if (response.length) |n| return .{ .length = n };
    return if (response.request_version == .http_1_1) .chunked else .close;
}

fn writeAll(writer: *std.Io.Writer, response: Response, framing: Framing, keep_alive: bool, dropped: *usize) std.Io.Writer.Error!void {
    const status: std.http.Status = @fromBackingInt(@intCast(response.status));
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{ response.status, status.phrase() orelse "" });
    for (response.fields) |field| {
        if (isServerOwned(field.name)) {
            dropped.* += 1;
            continue;
        }
        try writer.print("{s}: {s}\r\n", .{ field.name, field.value });
    }
    switch (framing) {
        .length => |n| try writer.print("Content-Length: {d}\r\n", .{n}),
        .chunked => try writer.writeAll("Transfer-Encoding: chunked\r\n"),
        .none => if (response.head_request) {
            if (response.length) |n| try writer.print("Content-Length: {d}\r\n", .{n});
        },
        .close => {},
    }
    if (!keep_alive) {
        try writer.writeAll("Connection: close\r\n");
    } else if (response.request_version == .http_1_0) {
        try writer.writeAll("Connection: keep-alive\r\n");
    }
    try writer.writeAll("\r\n");
}
