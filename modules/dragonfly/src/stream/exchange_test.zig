//! Internal: the rules of a stream, driven through an exchange that keeps
//! what the server would send in memory.
const std = @import("std");
const handler = @import("handler");
const exchange = @import("exchange.zig");
const Fake = @import("fake_exchange.zig").Fake;

fn plainRequest() handler.Request {
    return .{
        .method = "GET",
        .target = "/",
        .version = .http_1_1,
        .fields = &.{},
        .conn = .{ .peer = .{ .ip4 = .loopback(80) } },
        .io = std.testing.io,
        .cancel = undefined,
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

test "a handler that takes the connection over gets it, and the stream ends taken over" {
    const App = struct {
        got: []const u8 = "",
        pub fn serve(app: *@This(), _: *handler.Request, response: *handler.Response) !void {
            const taken = try response.takeOver();
            app.got = taken.buffered;
        }
    };
    var fake: Fake = .{ .buffered = "early" };
    var app: App = .{};
    try expectEnd(run(&fake, &app), .taken_over, false);
    try std.testing.expectEqualStrings("early", app.got);
    try std.testing.expectEqual(null, fake.status);
}

test "a connection cannot be taken over once the response started, nor answered once taken" {
    const Late = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            try response.start(200, &.{}, null);
            try std.testing.expectError(error.ResponseStarted, response.takeOver());
            try response.end();
        }
    };
    var fake: Fake = .{};
    var late: Late = .{};
    try expectEnd(run(&fake, &late), .completed, true);

    const Twice = struct {
        pub fn serve(_: *@This(), _: *handler.Request, response: *handler.Response) !void {
            _ = try response.takeOver();
            try std.testing.expectError(error.ResponseStarted, response.start(200, &.{}, null));
        }
    };
    var other: Fake = .{};
    var twice: Twice = .{};
    try expectEnd(run(&other, &twice), .taken_over, false);
}
