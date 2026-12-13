//! The seam with the application: Request, Response, Cancel and ConnInfo.
//! The application imports this and nothing else of the server. (May
//! import: nothing; the rule is enforced by build.zig.)
//!
//! An application gives the server a handler: a type with
//! `fn serve(self: *Self, request: *Request, response: *Response) !void`.
//! The server knows it at compile time and calls it directly.
//!
//! Everything a Request holds is lent until `serve` returns: the head's
//! bytes, the fields, the arena. A framework points at them and copies
//! nothing. Body and Response are interfaces the server implements, so
//! the same handler serves any HTTP version.
const std = @import("std");

/// A header field. Both parts are lent by the server.
pub const Field = struct { name: []const u8, value: []const u8 };

/// The HTTP version of the request.
pub const Version = enum { http_1_0, http_1_1 };

/// What the server knows of the connection a request came on.
pub const ConnInfo = struct {
    peer: std.Io.net.IpAddress,
};

/// A connection a handler took over: its socket, and the bytes the server
/// had read from it past the request (the start of what the peer sent
/// next), which the handler reads first.
pub const Taken = struct {
    stream: std.Io.net.Stream,
    buffered: []const u8,
};

/// What the body and the response fail with.
pub const Error = error{
    /// The peer went away.
    PeerGone,
    /// A deadline passed while reading the body or writing the response.
    Timeout,
    /// The server canceled the request (Shutdown, request deadline).
    Canceled,
    /// The body is longer than the server accepts. Return without
    /// responding and the server answers 413.
    BodyTooLarge,
    /// The body's framing is broken. Return without responding and the
    /// server answers 400.
    MalformedBody,
    /// `start` (or `send`) after the response started.
    ResponseStarted,
    /// `write` or `end` before `start`, or after `end`.
    ResponseNotStarted,
    /// More bytes than the length given to `start`, or fewer at `end`.
    BodyLength,
    /// A status or a field the server cannot send (a field value with CR
    /// or LF, a status outside 100 to 599). Before the head, the server
    /// answers 500.
    InvalidResponse,
};

/// A request, lent to the handler until `serve` returns.
pub const Request = struct {
    method: []const u8,
    target: []const u8,
    version: Version,
    fields: []const Field,
    conn: ConnInfo,
    /// The runtime the handler runs on. Its waits end with
    /// `error.Canceled` once the request is canceled.
    io: std.Io,
    /// Whether the server canceled the request; for loops that do not wait.
    cancel: Cancel,
    /// Freed in one piece after the response; use it for anything that
    /// lives as long as the request.
    arena: std.mem.Allocator,
    body: Body,
};

/// Whether the request was canceled (the peer went away, the request's
/// deadline passed, the server is shutting down). A handler that waits
/// on `io` learns it from `error.Canceled`; one that computes without
/// waiting asks here.
pub const Cancel = struct {
    flag: *const std.atomic.Value(bool),

    /// True once the request is canceled.
    pub fn requested(cancel: Cancel) bool {
        return cancel.flag.load(.acquire);
    }
};

/// The request body, read on demand: nothing is read before the handler asks.
pub const Body = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, buffer: []u8) Error!usize,

    /// Reads body bytes into `buffer`; 0 means the body has ended.
    pub fn read(body: Body, buffer: []u8) Error!usize {
        return body.readFn(body.context, buffer);
    }
};

/// The response. Either `send` it whole, or `start` it, `write` its body
/// in pieces and `end` it. A write waits while the peer reads slowly:
/// that is the backpressure, so a handler never holds more than it writes.
pub const Response = struct {
    context: *anyopaque,
    vtable: *const VTable,

    // internal: the server implements it.
    pub const VTable = struct {
        start: *const fn (context: *anyopaque, status: u16, fields: []const Field, length: ?u64) Error!void,
        write: *const fn (context: *anyopaque, bytes: []const u8) Error!void,
        end: *const fn (context: *anyopaque) Error!void,
        takeOver: *const fn (context: *anyopaque) Error!Taken,
    };

    /// Gives the handler the connection itself, before any response was
    /// sent: the handler then speaks to the peer on its own (an upgraded
    /// protocol, a stream of events written from other tasks). The server
    /// sends nothing more on it and closes it once the handler returned.
    /// Fails with `error.ResponseStarted` once the head was sent.
    pub fn takeOver(response: Response) Error!Taken {
        return response.vtable.takeOver(response.context);
    }

    /// Sends the head. `length` is the body's length, or null when it is
    /// not known yet; the server frames the body from it.
    pub fn start(response: Response, status: u16, fields: []const Field, length: ?u64) Error!void {
        return response.vtable.start(response.context, status, fields, length);
    }

    /// Writes body bytes; waits while the peer reads slowly.
    pub fn write(response: Response, bytes: []const u8) Error!void {
        return response.vtable.write(response.context, bytes);
    }

    /// Ends the body. A response the handler does not end is incomplete:
    /// the server closes the connection instead of ending it as complete.
    pub fn end(response: Response) Error!void {
        return response.vtable.end(response.context);
    }

    /// The whole response at once.
    pub fn send(response: Response, status: u16, fields: []const Field, body: []const u8) Error!void {
        try response.start(status, fields, body.len);
        try response.write(body);
        try response.end();
    }
};
