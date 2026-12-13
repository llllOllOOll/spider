//! Internal: the grammar a request head and chunked trailers share
//! (RFC 9110 §5, RFC 9112 §2.2 and §5): line endings, tokens, fields.
const std = @import("std");

/// A header or trailer field. Both parts point into the bytes parsed.
pub const Field = struct { name: []const u8, value: []const u8 };

/// Refuses a bare LF, and a CR followed by anything but LF. A CR at the
/// very end may still be followed by its LF.
pub fn checkLineEndings(bytes: []const u8) error{Malformed}!void {
    for (bytes, 0..) |byte, i| {
        if (byte == '\n' and (i == 0 or bytes[i - 1] != '\r')) return error.Malformed;
        if (byte == '\r' and i + 1 < bytes.len and bytes[i + 1] != '\n') return error.Malformed;
    }
}

/// A name, a colon right after it, and a value without control
/// characters. A line that starts with whitespace continues the previous
/// field (obsolete folding) and is refused, as RFC 9112 §5.2 allows.
pub fn field(line: []const u8) error{Malformed}!Field {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Malformed;
    const name = line[0..colon];
    if (!isToken(name)) return error.Malformed;
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (!isFieldText(value)) return error.Malformed;
    return .{ .name = name, .value = value };
}

/// Visible characters, spaces and tabs: what a field value may hold.
pub fn isFieldText(text: []const u8) bool {
    for (text) |byte| {
        const visible = byte > 0x20 and byte != 0x7f;
        if (!visible and byte != ' ' and byte != '\t') return false;
    }
    return true;
}

/// RFC 9110 §5.6.2.
pub fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}
