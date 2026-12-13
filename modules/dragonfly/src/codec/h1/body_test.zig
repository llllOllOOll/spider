//! Internal: the rules of the HTTP/1.1 body decoder, one test per rule.
const std = @import("std");
const body = @import("body.zig");
const head = @import("head.zig");

const ceilings: body.Ceilings = .{ .body_bytes = 64, .line_bytes = 32, .trailer_bytes = 64 };

/// What a connection would get: the body's bytes, and where the next
/// request starts. The input arrives in pieces of `piece` bytes.
const Decoded = struct { data: []const u8, next: []const u8 };

fn decodeAll(framing: head.Framing, input: []const u8, piece: usize, out: []u8) (body.Error || error{Unfinished})!Decoded {
    var decoder = try body.Body.init(framing, ceilings);
    var data_len: usize = 0;
    var start: usize = 0;
    var arrived: usize = 0;
    while (true) {
        const step = try decoder.decode(input[start..arrived]);
        @memcpy(out[data_len..][0..step.data.len], step.data);
        data_len += step.data.len;
        start += step.consumed;
        if (step.done) return .{ .data = out[0..data_len], .next = input[start..] };
        if (step.consumed == 0 and step.data.len == 0) {
            if (arrived == input.len) return error.Unfinished;
            arrived = @min(arrived + piece, input.len);
        }
    }
}

fn expectBody(framing: head.Framing, input: []const u8, data: []const u8, next: []const u8) !void {
    var out: [128]u8 = undefined;
    for (1..input.len + 1) |piece| {
        const decoded = try decodeAll(framing, input, piece, &out);
        try std.testing.expectEqualStrings(data, decoded.data);
        try std.testing.expectEqualStrings(next, decoded.next);
    }
}

fn expectRefused(input: []const u8, expected: body.Error) !void {
    var out: [128]u8 = undefined;
    for (1..input.len + 1) |piece| {
        try std.testing.expectError(expected, decodeAll(.chunked, input, piece, &out));
    }
}

test "a Content-Length body is that many bytes, and the next request is left alone" {
    try expectBody(.{ .length = 5 }, "helloGET /", "hello", "GET /");
    try expectBody(.{ .length = 0 }, "GET /", "", "GET /");
}

test "a request without a body ends at once" {
    try expectBody(.none, "GET /", "", "GET /");
}

test "a chunked body is its chunks joined, whatever pieces it arrives in" {
    try expectBody(.chunked, "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\nGET /", "Wikipedia", "GET /");
}

test "chunk sizes are hexadecimal, any case, leading zeros allowed" {
    try expectBody(.chunked, "000A\r\n0123456789\r\na\r\n0123456789\r\n0\r\n\r\n", "01234567890123456789", "");
}

test "chunk extensions are skipped" {
    try expectBody(.chunked, "4;name=value\r\nWiki\r\n0 ; last\r\n\r\n", "Wiki", "");
}

test "trailers are checked and dropped" {
    try expectBody(.chunked, "4\r\nWiki\r\n0\r\nExpires: never\r\nX-Sum: 1\r\n\r\nnext", "Wiki", "next");
}

test "a chunk size that is not plain hexadecimal is refused" {
    try expectRefused("\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("x\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("+4\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("0x4\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("4 4\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("4 \r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("4;a\x01b\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("10000000000000000\r\n", error.Malformed);
}

test "a chunk not followed by CRLF is refused" {
    try expectRefused("4\r\nWikiX\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("4\r\nWiki\rX0\r\n\r\n", error.Malformed);
}

test "a bare CR or LF is refused, as soon as it arrives" {
    try expectRefused("4\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("4\rWiki", error.Malformed);
    try expectRefused("0\r\nExpires: never\n\r\n", error.Malformed);
}

test "a malformed or folded trailer is refused" {
    try expectRefused("0\r\nBad Name: x\r\n\r\n", error.Malformed);
    try expectRefused("0\r\nX-A: 1\r\n folded\r\n\r\n", error.Malformed);
}

test "a chunk line over its ceiling is refused before it ends" {
    const long: [40]u8 = @splat('0');
    try expectRefused(long ++ "4\r\nWiki\r\n0\r\n\r\n", error.Malformed);
    try expectRefused("4;" ++ long, error.Malformed);
}

test "a body over its ceiling is refused, before its bytes arrive" {
    try std.testing.expectError(error.BodyTooLarge, body.Body.init(.{ .length = 65 }, ceilings));
    try expectRefused("41\r\n", error.BodyTooLarge);
    try expectRefused("20\r\n" ++ "01234567890123456789012345678901\r\n21\r\n", error.BodyTooLarge);
}

test "trailers over their ceiling are refused" {
    const value: [20]u8 = @splat('v');
    try expectRefused("0\r\nX-A: " ++ value ++ "\r\nX-B: " ++ value ++ "\r\nX-C: " ++ value ++ "\r\n\r\n", error.TrailersTooLarge);
}

test "a finished body stays finished" {
    var decoder = try body.Body.init(.{ .length = 1 }, ceilings);
    _ = try decoder.decode("a");
    const step = try decoder.decode("more");
    try std.testing.expectEqual(0, step.consumed);
    try std.testing.expect(step.done);
}

test "each refusal says its status" {
    try std.testing.expectEqual(400, body.status(error.Malformed));
    try std.testing.expectEqual(413, body.status(error.BodyTooLarge));
    try std.testing.expectEqual(431, body.status(error.TrailersTooLarge));
}
