//! Internal: the grammar a request head and chunked trailers share
//! (RFC 9110 §5, RFC 9112 §2.2 and §5): line endings, tokens, fields.
const std = @import("std");

/// A header or trailer field. Both parts point into the bytes parsed.
pub const Field = struct { name: []const u8, value: []const u8 };

/// Refuses a bare LF, and a CR followed by anything but LF. A CR at the
/// very end may still be followed by its LF.
pub fn checkLineEndings(bytes: []const u8) error{Malformed}!void {
    // Two searches, each many bytes at a time, instead of two questions
    // asked of every byte.
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, from, '\n')) |at| : (from = at + 1) {
        if (at == 0 or bytes[at - 1] != '\r') return error.Malformed;
    }
    from = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, from, '\r')) |at| : (from = at + 1) {
        if (at + 1 < bytes.len and bytes[at + 1] != '\n') return error.Malformed;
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
    // A block of bytes per step; the bytes left at the end, one by one.
    var rest = text;
    while (rest.len >= block_len) : (rest = rest[block_len..]) {
        const block: Block = rest[0..block_len].*;
        const control = @intFromBool(block < space) & @intFromBool(block != tab);
        const refused = control | @intFromBool(block == delete);
        if (@reduce(.Or, refused) != 0) return false;
    }
    for (rest) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    }
    return true;
}

const block_len = 16;
const Block = @Vector(block_len, u8);
const space: Block = @splat(0x20);
const tab: Block = @splat('\t');
const delete: Block = @splat(0x7f);

/// RFC 9110 §5.6.2.
pub fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!token_bytes[byte]) return false;
    }
    return true;
}

/// One read per byte, instead of a search among the marks for each one.
const token_bytes: [256]bool = table: {
    var allowed: [256]bool = @splat(false);
    for ('a'..'z' + 1) |byte| allowed[byte] = true;
    for ('A'..'Z' + 1) |byte| allowed[byte] = true;
    for ('0'..'9' + 1) |byte| allowed[byte] = true;
    for ("!#$%&'*+-.^_`|~") |byte| allowed[byte] = true;
    break :table allowed;
};

// Each rule again, written out byte by byte, for every byte there is:
// however the checks are made, they accept exactly these.

test "a token is letters, digits and the fifteen marks of RFC 9110, and never empty" {
    try std.testing.expect(!isToken(""));
    for (0..256) |code| {
        const byte: u8 = @intCast(code);
        const expected = switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9' => true,
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
        try std.testing.expectEqual(expected, isToken(&.{byte}));
        try std.testing.expectEqual(expected, isToken(&.{ 'a', byte, 'z' }));
    }
}

test "field text is every byte but the control characters, with the tab" {
    try std.testing.expect(isFieldText(""));
    for (0..256) |code| {
        const byte: u8 = @intCast(code);
        const expected = byte == '\t' or (byte >= 0x20 and byte != 0x7f);
        try std.testing.expectEqual(expected, isFieldText(&.{byte}));
        try std.testing.expectEqual(expected, isFieldText(&.{ 'a', byte, 'z' }));
        // Long enough for any stride, with the byte at each place.
        var text: [70]u8 = @splat('x');
        for (0..text.len) |at| {
            text[at] = byte;
            try std.testing.expectEqual(expected, isFieldText(&text));
            text[at] = 'x';
        }
    }
}

test "line endings: a CR and its LF together, never one alone, wherever it falls" {
    try checkLineEndings("");
    try checkLineEndings("a\r\nb\r\n\r\n");
    // A CR at the very end may still get its LF.
    try checkLineEndings("a\r\nb\r");
    for ([_][]const u8{ "\n", "a\nb", "a\r\n\n", "a\rb", "\r\r\n", "a\r\nb\n", "\ra" }) |bad| {
        try std.testing.expectError(error.Malformed, checkLineEndings(bad));
    }
    // Long enough for any stride, with the fault at each place.
    var text: [70]u8 = @splat('x');
    try checkLineEndings(&text);
    for (0..text.len) |at| {
        text[at] = '\n';
        try std.testing.expectError(error.Malformed, checkLineEndings(&text));
        text[at] = '\r';
        if (at + 1 < text.len) try std.testing.expectError(error.Malformed, checkLineEndings(&text));
        text[at] = 'x';
    }
}
