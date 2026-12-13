//! Internal: the rules of a stream, driven through an exchange that keeps
//! what the server would send in memory.
const std = @import("std");
const handler = @import("handler");
const exchange = @import("exchange.zig");

/// The connection's side, in memory: a scripted body, and what was sent.
const Fake = struct {
    body: []const u8 = "",
    body_failure: ?exchange.ExchangeError = null,
    write_failure: ?exchange.ExchangeError = null,
    status: ?u16 = null,
    length: ?u64 = null,
    sent: [256]u8 = undefined,
    sent_len: usize = 0,
    finished: bool = false,

    pub fn readBody(fake: *Fake, buffer: []u8) exchange.ExchangeError!usize {
        if (fake.body.len == 0) {
            if (fake.body_failure) |failure| return failure;
            return 0;
        }
        const n = @min(buffer.len, fake.body.len);
        @memcpy(buffer[0..n], fake.body[0..n]);
        fake.body = fake.body[n..];
        return n;
    }

    pub fn sendHead(fake: *Fake, status: u16, fields: []const handler.Field, length: ?u64) exchange.ExchangeError!void {
        _ = fields;
        if (fake.write_failure) |failure| return failure;
        fake.status = status;
        fake.length = length;
    }

    pub fn sendBody(fake: *Fake, bytes: []const u8) exchange.ExchangeError!void {
        if (fake.write_failure) |failure| return failure;
        @memcpy(fake.sent[fake.sent_len..][0..bytes.len], bytes);
        fake.sent_len += bytes.len;
    }

    pub fn finish(fake: *Fake) exchange.ExchangeError!void {
        if (fake.write_failure) |failure| return failure;
        fake.finished = true;
    }

    fn body_sent(fake: *const Fake) []const u8 {
        return fake.sent[0..fake.sent_len];
    }
};

fn plainRequest() handler.Request {
    return .{
        .method = "GET",
        .target = "/",
        .version = .http_1_1,
        .fields = &.{},
        .conn = .{ .peer = .{ .ip4 = .loopback(80) } },
        .arena = std.testing.allocator,
        .body = undefined,
    };
}

fn run(fake: *Fake, app: anytype) exchange.End {
    var stream: exchange.Stream(Fake) = .{ .exchange = fake };
    return stream.run(app, plainRequest());
}

fn expectEnd(end: exchange.End, cause: exchange.Cause, keep_alive: bool) !void {
    try std.testing.expectEqual(cause, end.cause);
    try std.testing.expectEqual(keep_alive, end.keep_alive);
}

test "a response sent whole has its length, its body and an end" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.send(200, &.{}, "hello");
        }
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .completed, true);
    try std.testing.expectEqual(200, fake.status.?);
    try std.testing.expectEqual(5, fake.length.?);
    try std.testing.expectEqualStrings("hello", fake.body_sent());
    try std.testing.expect(fake.finished);
}

test "a response written in pieces, of unknown length, ends when the handler ends it" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.start(200, &.{}, null);
            try response.write("a");
            try response.write("b");
            try response.end();
        }
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .completed, true);
    try std.testing.expectEqual(null, fake.length);
    try std.testing.expectEqualStrings("ab", fake.body_sent());
    try std.testing.expect(fake.finished);
}

test "a handler that fails before responding gets a 500, and the connection may stay" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, _: *handler.Response) !void {
            return error.DatabaseDown;
        }
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .handler_failed, true);
    try std.testing.expectEqual(500, fake.status.?);
    try std.testing.expect(fake.finished);
}

test "a handler that returns without responding gets a 500" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, _: *handler.Response) !void {}
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .handler_failed, true);
    try std.testing.expectEqual(500, fake.status.?);
}

test "a handler that fails after the head closes the connection, the body never ended" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.start(200, &.{}, null);
            try response.write("par");
            return error.DatabaseDown;
        }
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .handler_failed, false);
    try std.testing.expect(!fake.finished);
}

test "a response the handler never ends is not ended for it" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.start(200, &.{}, null);
            try response.write("par");
        }
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .handler_failed, false);
    try std.testing.expect(!fake.finished);
}

test "a body shorter or longer than its length is refused, never ended as complete" {
    const Short = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.start(200, &.{}, 5);
            try response.write("abc");
            try std.testing.expectError(error.BodyLength, response.end());
        }
    };
    var fake: Fake = .{};
    var short: Short = .{};
    try expectEnd(run(&fake, &short), .handler_failed, false);
    try std.testing.expect(!fake.finished);

    const Long = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.start(200, &.{}, 2);
            try std.testing.expectError(error.BodyLength, response.write("abc"));
            try response.write("ab");
            try response.end();
        }
    };
    var fake_long: Fake = .{};
    var long: Long = .{};
    try expectEnd(run(&fake_long, &long), .completed, true);
    try std.testing.expectEqualStrings("ab", fake_long.body_sent());
}

test "the response's steps out of order are refused" {
    const App = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try std.testing.expectError(error.ResponseNotStarted, response.write("a"));
            try std.testing.expectError(error.ResponseNotStarted, response.end());
            try response.send(204, &.{}, "");
            try std.testing.expectError(error.ResponseStarted, response.start(200, &.{}, 0));
            try std.testing.expectError(error.ResponseNotStarted, response.write("a"));
        }
    };
    var fake: Fake = .{};
    var app: App = .{};
    try expectEnd(run(&fake, &app), .completed, true);
    try std.testing.expectEqual(204, fake.status.?);
}

test "the body is read on demand, to its end" {
    const App = struct {
        pub fn serve(_: *@This(), request: *handler.Request, response: *handler.Response) !void {
            var buffer: [3]u8 = undefined;
            var all: [16]u8 = undefined;
            var len: usize = 0;
            while (true) {
                const n = try request.body.read(&buffer);
                if (n == 0) break;
                @memcpy(all[len..][0..n], buffer[0..n]);
                len += n;
            }
            try response.send(200, &.{}, all[0..len]);
        }
    };
    var fake: Fake = .{ .body = "echo me" };
    var app: App = .{};
    try expectEnd(run(&fake, &app), .completed, true);
    try std.testing.expectEqualStrings("echo me", fake.body_sent());
}

/// Reads the body to its end and answers 200, whatever it is.
const ReadAll = struct {
    pub fn serve(_: *@This(), request: *handler.Request, response: *handler.Response) !void {
        var buffer: [8]u8 = undefined;
        while (try request.body.read(&buffer) != 0) {}
        try response.send(200, &.{}, "");
    }
};

test "a body over its ceiling is answered 413 when the handler did not respond" {
    var fake: Fake = .{ .body = "abc", .body_failure = error.BodyTooLarge };
    var app: ReadAll = .{};
    try expectEnd(run(&fake, &app), .body_too_large, false);
    try std.testing.expectEqual(413, fake.status.?);
}

test "a broken body is answered 400 when the handler did not respond" {
    var fake: Fake = .{ .body_failure = error.MalformedBody };
    var app: ReadAll = .{};
    try expectEnd(run(&fake, &app), .malformed_body, false);
    try std.testing.expectEqual(400, fake.status.?);
}

test "a failure the handler swallowed still ends the stream with its cause" {
    const Swallow = struct {
        pub fn serve(_: *@This(), request: *handler.Request, response: *handler.Response) !void {
            var buffer: [8]u8 = undefined;
            _ = request.body.read(&buffer) catch {};
            try response.send(200, &.{}, "ok");
        }
    };
    var fake: Fake = .{ .body_failure = error.BodyTooLarge };
    var app: Swallow = .{};
    try expectEnd(run(&fake, &app), .body_too_large, false);
    try std.testing.expectEqual(200, fake.status.?);
}

test "a peer gone, a deadline or a cancelation ends the stream without an answer" {
    const cases = [_]struct { exchange.ExchangeError, exchange.Cause }{
        .{ error.PeerGone, .peer_gone },
        .{ error.Timeout, .timeout },
        .{ error.Canceled, .canceled },
    };
    for (cases) |case| {
        var fake: Fake = .{ .body_failure = case[0] };
        var app: ReadAll = .{};
        try expectEnd(run(&fake, &app), case[1], false);
        try std.testing.expectEqual(null, fake.status);

        var fake_write: Fake = .{ .write_failure = case[0] };
        var sender: ReadAll = .{};
        try expectEnd(run(&fake_write, &sender), case[1], false);
    }
}
