//! Internal: HTTP/1.1 connections over real sockets on 127.0.0.1, on the
//! runtime of test_io: a raw client on one side, the connection on the
//! other.
const std = @import("std");
const handler = @import("handler");
const stream = @import("stream");
const codec = @import("codec");
const transport = @import("transport");
const limits = @import("limits");
const events = @import("events");
const test_io = @import("test_io");
const H1 = @import("h1.zig").H1;
const Options = @import("h1.zig").Options;
const Shutdown = @import("h1.zig").Shutdown;

fn io() std.Io {
    return test_io.io();
}

/// The application the tests talk to, one behavior per target.
const App = struct {
    pub fn serve(_: *App, request: *handler.Request, response: *handler.Response) !void {
        const target = request.target;
        if (eql(target, "/hello")) return response.send(200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello");
        if (eql(target, "/echo")) return echo(request, response);
        if (eql(target, "/fail")) return error.DatabaseDown;
        if (eql(target, "/read-nothing")) {
            var buffer: [8]u8 = undefined;
            _ = try request.body.read(&buffer);
            return response.send(200, &.{}, "");
        }
        if (eql(target, "/closing")) return response.send(200, &.{.{ .name = "Connection", .value = "close" }}, "");
        if (eql(target, "/many-fields")) {
            var fields: [100]handler.Field = undefined;
            for (&fields) |*field| field.* = .{ .name = "X-Item", .value = "yes" };
            return response.send(200, &fields, "");
        }
        if (eql(target, "/take")) {
            const taken = try response.takeOver();
            var buffer: [64]u8 = undefined;
            var writer = taken.stream.writer(request.io, &buffer);
            try writer.interface.writeAll("RAW:");
            try writer.interface.writeAll(taken.buffered);
            try writer.interface.flush();
            return;
        }
        if (eql(target, "/big-arena")) {
            _ = try request.arena.alloc(u8, 1024 * 1024);
            return response.send(200, &.{}, "");
        }
        if (eql(target, "/drops")) return response.send(200, &.{ .{ .name = "Connection", .value = "upgrade" }, .{ .name = "Upgrade", .value = "x" } }, "");
        if (eql(target, "/bad-field")) return response.send(200, &.{.{ .name = "X-Split", .value = "a\r\nb" }}, "");
        if (eql(target, "/pieces")) {
            try response.start(200, &.{}, null);
            try response.write("ab");
            try response.write("cde");
            return response.end();
        }
        return response.send(404, &.{}, "");
    }

    fn echo(request: *handler.Request, response: *handler.Response) !void {
        var body: [256]u8 = undefined;
        var len: usize = 0;
        while (true) {
            const n = try request.body.read(body[len..]);
            if (n == 0) break;
            len += n;
        }
        try response.send(200, &.{}, body[0..len]);
    }

    fn eql(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

/// Runs one connection on the server side of a fresh socket pair.
const Server = struct {
    options: Options,
    shutdown: Shutdown = .{},
    /// The arena's capacity when the connection ended.
    arena_capacity: usize = 0,
    recorder: Recorder = .{},

    fn run(server: *Server, accepted: std.Io.net.Stream) void {
        var app: App = .{};
        var read: [2048]u8 = undefined;
        var write: [4096]u8 = undefined;
        var request_fields: [16]codec.h1.head.Field = undefined;
        var handler_fields: [16]handler.Field = undefined;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var options = server.options;
        options.shutdown = &server.shutdown;
        options.events = .{ .context = &server.recorder, .emitFn = Recorder.emit };
        var connection: H1(App) = .{
            .io = io(),
            .tcp = .{ .stream = accepted },
            .app = &app,
            .options = options,
            .buffers = .{ .read = &read, .write = &write, .request_fields = &request_fields, .handler_fields = &handler_fields },
            .arena = &arena,
        };
        connection.serve();
        connection.tcp.close(io());
        server.arena_capacity = arena.queryCapacity();
    }
};

/// The events of one connection, in order. Their slices are lent for the
/// call only, so the targets are copied.
const Recorder = struct {
    seen: [16]events.Event = undefined,
    targets: [16][32]u8 = undefined,
    count: usize = 0,

    fn emit(context: ?*anyopaque, event: events.Event) void {
        const recorder: *Recorder = @ptrCast(@alignCast(context.?));
        if (recorder.count == recorder.seen.len) return;
        var kept = event;
        switch (kept) {
            .request_ended => |*ended| ended.target = recorder.keep(ended.target),
            .fields_dropped => |*dropped| dropped.target = recorder.keep(dropped.target),
            .handler_stuck => |*stuck| stuck.target = recorder.keep(stuck.target),
            .head_refused, .connection_refused => {},
        }
        recorder.seen[recorder.count] = kept;
        recorder.count += 1;
    }

    fn keep(recorder: *Recorder, target: []const u8) []const u8 {
        const copy = &recorder.targets[recorder.count];
        @memcpy(copy[0..target.len], target);
        return copy[0..target.len];
    }
};

const small: limits.Limits = .{ .head_bytes = 1024, .body_bytes = 128, .drain_bytes = 16, .fields = 16 };

/// A client talking to one connection; the server side runs concurrently.
const Client = struct {
    stream: std.Io.net.Stream,
    server: *Server,
    task: std.Io.Future(void),
    read_buffer: [4096]u8 = undefined,
    reader: std.Io.net.Stream.Reader = undefined,

    fn open(server: *Server) !*Client {
        const any: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
        var listener = try any.listen(io(), .{ .reuse_address = true });
        defer listener.deinit(io());
        const client_stream = try listener.socket.address.connect(io(), .{ .mode = .stream });
        const accepted = try listener.accept(io());
        const client = try std.testing.allocator.create(Client);
        client.* = .{ .stream = client_stream, .server = server, .task = undefined };
        client.reader = client.stream.reader(io(), &client.read_buffer);
        client.task = try io().concurrent(Server.run, .{ server, accepted });
        return client;
    }

    fn close(client: *Client) void {
        client.stream.close(io());
        client.task.await(io());
        std.testing.allocator.destroy(client);
    }

    fn send(client: *Client, bytes: []const u8) !void {
        var buffer: [64]u8 = undefined;
        var writer = client.stream.writer(io(), &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    /// Reads until `expected.len` bytes arrived or the server closed, and
    /// compares.
    fn expect(client: *Client, expected: []const u8) !void {
        var got: [4096]u8 = undefined;
        const len = client.reader.interface.readSliceShort(got[0..expected.len]) catch 0;
        try std.testing.expectEqualStrings(expected, got[0..len]);
    }

    /// True when the server closed the connection (an end of stream
    /// arrives before any other byte).
    fn expectClosed(client: *Client) !void {
        try std.testing.expectError(error.EndOfStream, client.reader.interface.takeByte());
    }
};

fn serverWith(limits_given: limits.Limits, deadlines: limits.Deadlines) Server {
    return .{ .options = .{ .limits = limits_given, .deadlines = deadlines, .shutdown = undefined } };
}

const hello_response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello";

test "a request is answered, and the connection serves the next one" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect(hello_response);
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect(hello_response);
}

test "pipelined requests are answered in order" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /nothing HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect(hello_response ++ "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
}

test "Connection: close is answered, then the connection closes" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello");
    try client.expectClosed();
}

test "a malformed head is answered with its status, then the connection closes" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET / HTTP/1.1\r\nHost : a\r\n\r\n");
    try client.expect("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    try client.expectClosed();
}

test "a head over its ceiling is answered 431" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    const filler: [1100]u8 = @splat('a');
    try client.send("GET / HTTP/1.1\r\nHost: a\r\nX-Filler: " ++ filler ++ "\r\n\r\n");
    try client.expect("HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
}

test "a body is read by Content-Length or chunked" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    try client.send("POST /echo HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
}

test "a client that expects 100-continue gets it when the body is first read" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\nExpect: 100-continue\r\n\r\n");
    try client.expect("HTTP/1.1 100 Continue\r\n\r\n");
    try client.send("ok");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
}

test "a small body the handler left unread is drained, and the connection kept" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("POST /hello HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nskip");
    try client.expect(hello_response);
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect(hello_response);
}

test "a large body the handler left unread closes the connection" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    const body: [100]u8 = @splat('b');
    try client.send("POST /hello HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\n" ++ body);
    try client.expect(hello_response);
    try client.expectClosed();
}

test "a body over its ceiling is answered 413 and closes the connection" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 500\r\n\r\n");
    try client.expect("HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    try client.expectClosed();
}

test "a response of unknown length is chunked" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /pieces HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n3\r\ncde\r\n0\r\n\r\n");
}

test "the answer to HEAD has the length and no body" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("HEAD /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\n" ++ hello_response);
}

test "a failing handler, or a field that could split the response, is answered 500" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /fail HTTP/1.1\r\nHost: a\r\n\r\nGET /bad-field HTTP/1.1\r\nHost: a\r\n\r\n");
    const error_500 = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";
    try client.expect(error_500 ++ error_500);
}

test "the last request a connection may carry says so, and the connection closes" {
    var two = small;
    two.requests_per_connection = 2;
    var server = serverWith(two, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect(hello_response ++ "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello");
    try client.expectClosed();
}

test "an idle connection is closed at its deadline" {
    var server = serverWith(small, .{ .idle_ms = 100 });
    const client = try Client.open(&server);
    defer client.close();
    const start: std.Io.Clock.Timestamp = .now(io(), .awake);
    try client.expectClosed();
    const waited = start.durationTo(.now(io(), .awake)).raw.toMilliseconds();
    try std.testing.expect(waited >= 90 and waited < 2000);
}

test "a head that arrives too slowly is cut at its deadline" {
    var server = serverWith(small, .{ .head_ms = 100 });
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET / HTTP/1.1\r\n");
    try client.expectClosed();
}

test "a connection past its age says Connection: close on its next response" {
    var server = serverWith(small, .{ .connection_age_ms = 100 });
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect(hello_response);
    try io().sleep(.fromMilliseconds(150), .awake);
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello");
    try client.expectClosed();
}

test "a body slower than the minimum rate is cut after its grace period" {
    var server = serverWith(small, .{ .body_min_bytes_per_second = 100, .body_rate_grace_ms = 100 });
    const client = try Client.open(&server);
    defer client.close();
    try client.send("POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 50\r\n\r\n");
    const start: std.Io.Clock.Timestamp = .now(io(), .awake);
    for (0..50) |_| {
        client.send("x") catch break;
        io().sleep(.fromMilliseconds(50), .awake) catch break;
        if (start.durationTo(.now(io(), .awake)).raw.toMilliseconds() > 1000) break;
    }
    try client.expectClosed();
    try std.testing.expect(start.durationTo(.now(io(), .awake)).raw.toMilliseconds() < 2500);
}

test "the request arena keeps no more than its ceiling after a large request" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    errdefer client.close();
    try client.send("GET /big-arena HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello");
    try client.expectClosed();
    client.close();
    try std.testing.expect(server.arena_capacity <= small.request_memory_retain_bytes);
}

test "every request, refused head and dropped field is an event" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    errdefer client.close();
    try client.send("GET /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /drops HTTP/1.1\r\nHost: a\r\n\r\nGET /fail HTTP/1.1\r\nHost: a\r\n\r\nBAD\r\n\r\n");
    const drops = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
    const failed = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";
    const refused = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    try client.expect(hello_response ++ drops ++ failed ++ refused);
    try client.expectClosed();
    client.close();
    const seen = server.recorder.seen[0..server.recorder.count];
    try std.testing.expectEqual(5, seen.len);
    try std.testing.expectEqualDeep(events.Event{ .request_ended = .{ .target = "/hello", .status = 200, .cause = .completed } }, seen[0]);
    try std.testing.expectEqualDeep(events.Event{ .fields_dropped = .{ .target = "/drops", .count = 2 } }, seen[1]);
    try std.testing.expectEqual(events.EndCause.completed, seen[2].request_ended.cause);
    try std.testing.expectEqual(events.EndCause.handler_failed, seen[3].request_ended.cause);
    try std.testing.expectEqual(500, seen[3].request_ended.status);
    try std.testing.expectEqual(400, seen[4].head_refused.status);
}

test "a handler that takes the connection over speaks on it, then the connection closes" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /take HTTP/1.1\r\nHost: a\r\n\r\nearly");
    try client.expect("RAW:early");
    try client.expectClosed();
    try std.testing.expectEqual(events.EndCause.taken_over, server.recorder.seen[0].request_ended.cause);
}

test "100-continue is sent only when there is a body to wait for" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("POST /read-nothing HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nExpect: 100-continue\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    try client.send("GET /read-nothing HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
}

test "an expectation the server does not know is refused with 417, before the body's size" {
    for ([_][]const u8{
        "POST /read-nothing HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nExpect: something\r\n\r\nhello",
        "POST /read-nothing HTTP/1.1\r\nHost: a\r\nContent-Length: 4000000000\r\nExpect: something\r\n\r\n",
    }) |request| {
        var server = serverWith(small, .{});
        const client = try Client.open(&server);
        defer client.close();
        try client.send(request);
        try client.expect("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        try client.expectClosed();
    }
}

test "a request that may carry a body but declares no framing closes the connection after its answer" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    // A body sent anyway, until the connection closes, must not be read
    // as the next request.
    try client.send("POST /read-nothing HTTP/1.1\r\nHost: a\r\n\r\nGET /smuggled HTTP/1.1\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    try client.expectClosed();
}

test "a handler's Connection: close closes the connection after its response" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /closing HTTP/1.1\r\nHost: a\r\n\r\n");
    try client.expect("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    try client.expectClosed();
}

test "a response may have more fields than fit on the stack" {
    var server = serverWith(small, .{});
    const client = try Client.open(&server);
    defer client.close();
    try client.send("GET /many-fields HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    try expected.appendSlice(std.testing.allocator, "HTTP/1.1 200 OK\r\n");
    for (0..100) |_| try expected.appendSlice(std.testing.allocator, "X-Item: yes\r\n");
    try expected.appendSlice(std.testing.allocator, "Content-Length: 0\r\nConnection: close\r\n\r\n");
    try client.expect(expected.items);
}
