//! Internal: the rules of the HTTP/1.1 response head, one test per rule.
const std = @import("std");
const response = @import("response.zig");

const text_plain = [_]response.Field{.{ .name = "Content-Type", .value = "text/plain" }};

fn expectHead(expected: []const u8, given: response.Response) !response.Written {
    var out: [512]u8 = undefined;
    const written = try response.writeHead(&out, given);
    try std.testing.expectEqualStrings(expected, out[0..written.len]);
    return written;
}

fn expectRefused(expected: response.Error, given: response.Response) !void {
    var out: [512]u8 = undefined;
    try std.testing.expectError(expected, response.writeHead(&out, given));
}

test "a body of known length is framed by Content-Length" {
    const written = try expectHead(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\n",
        .{ .status = 200, .fields = &text_plain, .length = 5, .request_version = .http_1_1, .keep_alive = true },
    );
    try std.testing.expectEqual(response.Framing{ .length = 5 }, written.framing);
    try std.testing.expect(written.keep_alive);
}

test "a body of unknown length is chunked for HTTP/1.1" {
    const written = try expectHead(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        .{ .status = 200, .fields = &.{}, .length = null, .request_version = .http_1_1, .keep_alive = true },
    );
    try std.testing.expectEqual(response.Framing.chunked, written.framing);
    var start: [18]u8 = undefined;
    try std.testing.expectEqualStrings("ff\r\n", response.chunkStart(&start, 255));
    try std.testing.expectEqualStrings("ffffffffffffffff\r\n", response.chunkStart(&start, std.math.maxInt(u64)));
}

test "a body of unknown length for HTTP/1.0 ends when the connection closes" {
    const written = try expectHead(
        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
        .{ .status = 200, .fields = &.{}, .length = null, .request_version = .http_1_0, .keep_alive = true },
    );
    try std.testing.expectEqual(response.Framing.close, written.framing);
    try std.testing.expect(!written.keep_alive);
}

test "the connection's fate is said: close when asked, keep-alive for HTTP/1.0" {
    _ = try expectHead(
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{ .status = 200, .fields = &.{}, .length = 0, .request_version = .http_1_1, .keep_alive = false },
    );
    _ = try expectHead(
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n",
        .{ .status = 200, .fields = &.{}, .length = 0, .request_version = .http_1_0, .keep_alive = true },
    );
}

test "the handler's hop-by-hop and framing fields are dropped and counted" {
    const fields = [_]response.Field{
        .{ .name = "connection", .value = "upgrade" },
        .{ .name = "Keep-Alive", .value = "timeout=5" },
        .{ .name = "Proxy-Connection", .value = "keep-alive" },
        .{ .name = "TE", .value = "trailers" },
        .{ .name = "Trailer", .value = "X-Sum" },
        .{ .name = "Transfer-Encoding", .value = "gzip" },
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Content-Length", .value = "999" },
        .{ .name = "X-Kept", .value = "yes" },
    };
    const written = try expectHead(
        "HTTP/1.1 200 OK\r\nX-Kept: yes\r\nContent-Length: 2\r\n\r\n",
        .{ .status = 200, .fields = &fields, .length = 2, .request_version = .http_1_1, .keep_alive = true },
    );
    try std.testing.expectEqual(8, written.dropped);
}

test "a field with CR, LF or another control character, or a bad name, is refused" {
    const cases = [_]response.Field{
        .{ .name = "X-Split", .value = "a\r\nSet-Cookie: b" },
        .{ .name = "X-Split", .value = "a\nb" },
        .{ .name = "X-Nul", .value = "a\x00b" },
        .{ .name = "Bad Name", .value = "a" },
        .{ .name = "", .value = "a" },
    };
    for (cases) |field| {
        try expectRefused(error.InvalidField, .{ .status = 200, .fields = &.{field}, .length = 0, .request_version = .http_1_1, .keep_alive = true });
    }
}

test "1xx, 204 and 304 carry no framing and no body" {
    for ([_]u16{ 103, 204, 304 }) |status| {
        const written = try expectHead(
            if (status == 103) "HTTP/1.1 103 Early Hints\r\n\r\n" else if (status == 204) "HTTP/1.1 204 No Content\r\n\r\n" else "HTTP/1.1 304 Not Modified\r\n\r\n",
            .{ .status = status, .fields = &.{}, .length = null, .request_version = .http_1_1, .keep_alive = true },
        );
        try std.testing.expectEqual(response.Framing.none, written.framing);
        try expectRefused(error.BodyNotAllowed, .{ .status = status, .fields = &.{}, .length = 3, .request_version = .http_1_1, .keep_alive = true });
    }
}

test "the answer to HEAD says the length it would have, and has no body" {
    const known = try expectHead(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n",
        .{ .status = 200, .fields = &.{}, .length = 5, .request_version = .http_1_1, .head_request = true, .keep_alive = true },
    );
    try std.testing.expectEqual(response.Framing.none, known.framing);
    const unknown = try expectHead(
        "HTTP/1.1 200 OK\r\n\r\n",
        .{ .status = 200, .fields = &.{}, .length = null, .request_version = .http_1_1, .head_request = true, .keep_alive = true },
    );
    try std.testing.expectEqual(response.Framing.none, unknown.framing);
    try std.testing.expect(unknown.keep_alive);
}

test "a status outside 100 to 599 is refused; one without a known reason has none" {
    try expectRefused(error.InvalidStatus, .{ .status = 99, .fields = &.{}, .length = 0, .request_version = .http_1_1, .keep_alive = true });
    try expectRefused(error.InvalidStatus, .{ .status = 600, .fields = &.{}, .length = 0, .request_version = .http_1_1, .keep_alive = true });
    _ = try expectHead(
        "HTTP/1.1 599 \r\nContent-Length: 0\r\n\r\n",
        .{ .status = 599, .fields = &.{}, .length = 0, .request_version = .http_1_1, .keep_alive = true },
    );
}

test "a head that does not fit the buffer is refused" {
    var out: [16]u8 = undefined;
    try std.testing.expectError(error.NoSpace, response.writeHead(&out, .{ .status = 200, .fields = &text_plain, .length = 5, .request_version = .http_1_1, .keep_alive = true }));
}
