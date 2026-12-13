//! Internal: properties of the HTTP/1.1 codec that must hold for any
//! input, checked with Zig's fuzzer (`zig build test --fuzz`). A plain
//! `zig build test` runs each property once on the seed inputs.
const std = @import("std");
const head = @import("head.zig");
const body = @import("body.zig");
const response = @import("response.zig");

const Smith = std.testing.Smith;

const head_ceilings: head.Ceilings = .{ .head_bytes = 512, .target_bytes = 128 };
const body_ceilings: body.Ceilings = .{ .body_bytes = 256, .line_bytes = 32, .trailer_bytes = 64 };

const head_seeds: []const []const u8 = &.{
    "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
    "POST /p HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nbody",
    "POST /p HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n",
    "\r\nGET /x?y=1 HTTP/1.0\r\nX-A: 1\r\n\r\n",
};

test "a head is parsed the same whatever prefix arrived first" {
    try std.testing.fuzz({}, headPrefixes, .{ .corpus = head_seeds });
}

/// A complete head stays within its input and its ceiling, and every
/// prefix of it asks for more bytes instead of being refused.
fn headPrefixes(_: void, smith: *Smith) !void {
    var input: [600]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    var fields: [16]head.Field = undefined;
    const result = head.parse(bytes, &fields, head_ceilings) catch return;
    if (result == .incomplete) return;
    const len = result.complete.len;
    try std.testing.expect(len <= bytes.len and len <= head_ceilings.head_bytes);
    for (0..len) |prefix| {
        var prefix_fields: [16]head.Field = undefined;
        const partial = try head.parse(bytes[0..prefix], &prefix_fields, head_ceilings);
        try std.testing.expect(partial == .incomplete);
    }
}

const body_seeds: []const []const u8 = &.{
    "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\nnext",
    "a;x=y\r\n0123456789\r\n0\r\nX-Sum: 1\r\n\r\n",
    "0\r\n\r\n",
};

test "a chunked body decodes the same whatever pieces it arrives in" {
    try std.testing.fuzz({}, bodyPieces, .{ .corpus = body_seeds });
}

/// Decoding the input whole and one byte at a time gives the same body,
/// the same end, or the same refusal.
fn bodyPieces(_: void, smith: *Smith) !void {
    var input: [300]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    var whole_out: [256]u8 = undefined;
    var bytewise_out: [256]u8 = undefined;
    const whole = decode(bytes, bytes.len, &whole_out);
    const bytewise = decode(bytes, 1, &bytewise_out);
    if (whole) |w| {
        const b = try bytewise;
        try std.testing.expectEqualStrings(w.data, b.data);
        try std.testing.expectEqual(w.consumed, b.consumed);
    } else |err| {
        try std.testing.expectError(err, bytewise);
    }
}

const Decoded = struct { data: []const u8, consumed: usize };

fn decode(input: []const u8, piece: usize, out: []u8) (body.Error || error{Unfinished})!Decoded {
    var decoder = try body.Body.init(.chunked, body_ceilings);
    var data_len: usize = 0;
    var start: usize = 0;
    var arrived: usize = 0;
    while (true) {
        const step = try decoder.decode(input[start..arrived]);
        @memcpy(out[data_len..][0..step.data.len], step.data);
        data_len += step.data.len;
        start += step.consumed;
        if (step.done) return .{ .data = out[0..data_len], .consumed = start };
        if (step.consumed == 0 and step.data.len == 0) {
            if (arrived == input.len) return error.Unfinished;
            arrived = @min(arrived + piece, input.len);
        }
    }
}

test "no field a handler gives can split a response" {
    try std.testing.fuzz({}, responseSplitting, .{ .corpus = &.{ "X-A\x00value", "X-B\x00a\r\nSet-Cookie: b" } });
}

/// A written head has exactly one empty line, at its end, and no CR or
/// LF outside its line endings.
fn responseSplitting(_: void, smith: *Smith) !void {
    var input: [200]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    const split = std.mem.indexOfScalar(u8, bytes, 0) orelse return;
    const fields = [_]response.Field{.{ .name = bytes[0..split], .value = bytes[split + 1 ..] }};
    var out: [512]u8 = undefined;
    const written = response.writeHead(&out, .{
        .status = 200,
        .fields = &fields,
        .length = 0,
        .request_version = .http_1_1,
        .keep_alive = true,
    }) catch return;
    const text = out[0..written.len];
    try std.testing.expectEqual(text.len - 4, std.mem.indexOf(u8, text, "\r\n\r\n").?);
    for (text, 0..) |byte, i| {
        if (byte == '\n') try std.testing.expect(i > 0 and text[i - 1] == '\r');
        if (byte == '\r') try std.testing.expect(i + 1 < text.len and text[i + 1] == '\n');
    }
}
