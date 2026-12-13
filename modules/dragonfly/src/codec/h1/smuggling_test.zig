//! Internal: known request smuggling shapes, each refused by the head
//! parser or framed one way only. A request smuggled past a front server
//! depends on two parsers reading the body's end differently; here every
//! such ambiguity is a refusal.
const std = @import("std");
const head = @import("head.zig");

const ceilings: head.Ceilings = .{ .head_bytes = 1024, .target_bytes = 256 };

fn expectRefused(bytes: []const u8) !void {
    var fields: [16]head.Field = undefined;
    if (head.parse(bytes, &fields, ceilings)) |result| {
        std.debug.print("accepted: {any}\n", .{result});
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "Content-Length and Transfer-Encoding together, in either order" {
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 13\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nSMUGGLED");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n8\r\nSMUGGLED\r\n0\r\n\r\n");
}

test "a Transfer-Encoding disguised so one parser misses it" {
    const disguises = [_][]const u8{
        "Transfer-Encoding: xchunked",
        "Transfer-Encoding : chunked",
        "Transfer-Encoding\t: chunked",
        " Transfer-Encoding: chunked",
        "Transfer-Encoding: chunked\r\nTransfer-Encoding: x",
        "Transfer-Encoding: x\r\nTransfer-Encoding: chunked",
        "Transfer-Encoding:\r\n chunked",
        "Transfer-Encoding: chunked, identity",
        "Transfer-Encoding: \x0bchunked",
        "Transfer-Encoding: chunked\x00",
        "Transfer_Encoding: chunked\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked",
    };
    for (disguises) |field| {
        var buffer: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(&buffer, "POST / HTTP/1.1\r\nHost: a\r\n{s}\r\n\r\n", .{field});
        try expectRefused(request);
    }
}

test "two Content-Lengths, the same or not, in one field or two" {
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nContent-Length: 44\r\n\r\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 4\r\n\r\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4, 44\r\n\r\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 4 4\r\n\r\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 18446744073709551620\r\n\r\n");
}

test "a line ending one parser counts and another does not" {
    try expectRefused("POST / HTTP/1.1\r\nHost: a\nContent-Length: 4\r\n\r\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\rContent-Length: 4\r\n\r\n");
    try expectRefused("GET / HTTP/1.1\nHost: a\n\n");
    try expectRefused("POST / HTTP/1.1\r\nHost: a\r\nX: y\r\n\nContent-Length: 4\r\n\r\n");
}

test "a Transfer-Encoding on HTTP/1.0, which does not know it" {
    try expectRefused("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n");
}

test "two Hosts, which two servers may route differently" {
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n");
}
