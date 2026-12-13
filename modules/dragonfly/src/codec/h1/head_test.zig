//! Internal: the rules of the HTTP/1.1 head parser, one test per rule.
const std = @import("std");
const head = @import("head.zig");

const ceilings: head.Ceilings = .{ .head_bytes = 256, .target_bytes = 32 };

fn parse(bytes: []const u8, fields: []head.Field) head.Error!head.Result {
    return head.parse(bytes, fields, ceilings);
}

fn expectComplete(bytes: []const u8, fields: []head.Field) !head.Head {
    const result = try parse(bytes, fields);
    try std.testing.expect(result == .complete);
    return result.complete;
}

fn expectRefused(bytes: []const u8, expected: head.Error) !void {
    var fields: [4]head.Field = undefined;
    try std.testing.expectError(expected, parse(bytes, &fields));
}

test "a complete head gives its parts, and where the body starts" {
    var fields: [4]head.Field = undefined;
    const bytes = "POST /posts?page=2 HTTP/1.1\r\nHost: example.com\r\nContent-Length: 4\r\n\r\nbody";
    const request = try expectComplete(bytes, &fields);
    try std.testing.expectEqualStrings("POST", request.method);
    try std.testing.expectEqualStrings("/posts?page=2", request.target);
    try std.testing.expectEqual(head.Version.http_1_1, request.version);
    try std.testing.expectEqual(2, request.fields.len);
    try std.testing.expectEqualStrings("Host", request.fields[0].name);
    try std.testing.expectEqualStrings("example.com", request.fields[0].value);
    try std.testing.expectEqual(head.Framing{ .length = 4 }, request.framing);
    try std.testing.expectEqualStrings("body", bytes[request.len..]);
}

test "a head without its empty line yet asks for more bytes" {
    var fields: [4]head.Field = undefined;
    try std.testing.expectEqual(head.Result.incomplete, try parse("GET / HTTP/1.1\r\nHost: a\r\n", &fields));
    try std.testing.expectEqual(head.Result.incomplete, try parse("GET / HTTP/1.1\r\nHost: a\r\n\r", &fields));
    try std.testing.expectEqual(head.Result.incomplete, try parse("", &fields));
}

test "empty lines before the request line are skipped" {
    var fields: [4]head.Field = undefined;
    const request = try expectComplete("\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n", &fields);
    try std.testing.expectEqualStrings("GET", request.method);
}

test "a field value loses the spaces and tabs around it" {
    var fields: [4]head.Field = undefined;
    const request = try expectComplete("GET / HTTP/1.1\r\nHost: \t a b \t\r\n\r\n", &fields);
    try std.testing.expectEqualStrings("a b", request.fields[0].value);
}

test "a body is framed by Content-Length, by chunked, or not at all" {
    var fields: [4]head.Field = undefined;
    const chunked = try expectComplete("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n", &fields);
    try std.testing.expectEqual(head.Framing.chunked, chunked.framing);
    const none = try expectComplete("GET / HTTP/1.1\r\nHost: a\r\n\r\n", &fields);
    try std.testing.expectEqual(head.Framing.none, none.framing);
    const zero = try expectComplete("POST / HTTP/1.1\r\nHost: a\r\ncontent-length: 0\r\n\r\n", &fields);
    try std.testing.expectEqual(head.Framing{ .length = 0 }, zero.framing);
}

test "Content-Length together with Transfer-Encoding is refused" {
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n", error.Malformed);
}

test "a Content-Length given twice, as a list, or not as plain digits is refused" {
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 4\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4, 4\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +4\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4_0\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0x4\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length:\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999\r\n\r\n", error.Malformed);
}

test "a Transfer-Encoding that does not end in chunked, or that is given twice, is refused" {
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, gzip\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n", error.Malformed);
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", error.EncodingNotImplemented);
    try expectRefused("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n", error.Malformed);
}

test "whitespace between a field name and its colon is refused" {
    try expectRefused("GET / HTTP/1.1\r\nHost : a\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nContent-Length\t: 4\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nNo colon\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\n: no name\r\n\r\n", error.Malformed);
}

test "a field folded over two lines is refused" {
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nX-Note: one\r\n two\r\n\r\n", error.Malformed);
}

test "a bare CR or LF is refused, as soon as it arrives" {
    try expectRefused("GET / HTTP/1.1\r\nHost: a\nX-Note: b\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\rX-Note: b\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\nHost: a\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\rX", error.Malformed);
}

test "control characters in a field value are refused" {
    try expectRefused("GET / HTTP/1.1\r\nHost: a\x00b\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\x7fb\r\n\r\n", error.Malformed);
}

test "a head over its ceiling is refused with 431, complete or not" {
    const filler: [300]u8 = @splat('a');
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nX-Filler: " ++ filler ++ "\r\n\r\n", error.HeadTooLarge);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nX-Filler: " ++ filler, error.HeadTooLarge);
}

test "more fields than the caller has room for are refused with 431" {
    var fields: [2]head.Field = undefined;
    try std.testing.expectError(error.HeadTooLarge, parse("GET / HTTP/1.1\r\nHost: a\r\nA: 1\r\nB: 2\r\n\r\n", &fields));
}

test "a target over its ceiling is refused with 414, before the head ends" {
    const long: [40]u8 = @splat('a');
    try expectRefused("GET /" ++ long ++ " HTTP/1.1\r\nHost: a\r\n\r\n", error.TargetTooLong);
    try expectRefused("GET /" ++ long, error.TargetTooLong);
}

test "a request line that is not method, target and version, one space apart, is refused" {
    try expectRefused("GET  / HTTP/1.1\r\nHost: a\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1 \r\nHost: a\r\n\r\n", error.Malformed);
    try expectRefused("GET /\r\nHost: a\r\n\r\n", error.Malformed);
    try expectRefused("G(ET / HTTP/1.1\r\nHost: a\r\n\r\n", error.Malformed);
    try expectRefused("GET /a\x01b HTTP/1.1\r\nHost: a\r\n\r\n", error.Malformed);
    try expectRefused("GET / http/1.1\r\nHost: a\r\n\r\n", error.Malformed);
}

test "an HTTP version other than 1.0 and 1.1 is refused with 505" {
    try expectRefused("GET / HTTP/2.0\r\nHost: a\r\n\r\n", error.VersionNotSupported);
    try expectRefused("GET / HTTP/0.9\r\nHost: a\r\n\r\n", error.VersionNotSupported);
}

test "an HTTP/1.1 request needs exactly one Host; HTTP/1.0 at most one" {
    try expectRefused("GET / HTTP/1.1\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", error.Malformed);
    try expectRefused("GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n", error.Malformed);
    var fields: [4]head.Field = undefined;
    const old = try expectComplete("GET / HTTP/1.0\r\n\r\n", &fields);
    try std.testing.expectEqual(head.Version.http_1_0, old.version);
}

test "each refusal says its status" {
    try std.testing.expectEqual(400, head.status(error.Malformed));
    try std.testing.expectEqual(431, head.status(error.HeadTooLarge));
    try std.testing.expectEqual(414, head.status(error.TargetTooLong));
    try std.testing.expectEqual(505, head.status(error.VersionNotSupported));
    try std.testing.expectEqual(501, head.status(error.EncodingNotImplemented));
}
