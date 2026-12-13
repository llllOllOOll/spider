//! Internal: the stream of one request, whatever its HTTP version. It
//! calls the handler, keeps the state of the response, and decides how
//! the stream ends. The bytes are the connection's: it hands the stream
//! an Exchange, a type known at compile time with
//!
//!     readBody(*Exchange, []u8) ExchangeError!usize   // 0: the body ended
//!     sendHead(*Exchange, u16, []const Field, ?u64) ExchangeError!void
//!     sendBody(*Exchange, []const u8) ExchangeError!void
//!     finish(*Exchange) ExchangeError!void            // the body is complete
//!     takeOver(*Exchange) ExchangeError!handler.Taken // the handler takes the connection
//!
//! The rules of the handler seam live here:
//! - a handler that fails, or returns without responding, before the head
//!   gets a 500;
//! - after the head, a failure or a body the handler did not end closes
//!   the connection, and the body is never ended as if it were complete;
//! - a body over its ceiling, or broken, is answered 413 or 400 when the
//!   handler did not respond, and the connection closes;
//! - a head the exchange cannot send (InvalidResponse) is answered 500;
//! - a failure of the exchange (peer gone, deadline, cancelation) is the
//!   cause of the end even when the handler swallowed it.
const std = @import("std");
const handler = @import("handler");
const events = @import("events");

pub const ExchangeError = error{ PeerGone, Timeout, Canceled, BodyTooLarge, MalformedBody, InvalidResponse };

/// Why a stream ended: the events' list, so there is one copy of it.
pub const Cause = events.EndCause;

pub const End = struct {
    cause: Cause,
    /// Whether the connection may carry another request.
    keep_alive: bool,
};

pub fn Stream(comptime Exchange: type) type {
    return struct {
        exchange: *Exchange,
        output: Output = .not_started,
        /// The first failure of the exchange; it decides the end.
        failure: ?ExchangeError = null,
        /// Set when the request is canceled; the handler can poll it.
        canceled: std.atomic.Value(bool) = .init(false),
        /// The flag the handler polls instead, when the one who cancels
        /// outlives the stream (the connection's supervision).
        cancel_flag: ?*std.atomic.Value(bool) = null,
        /// The cause of a cancelation, read only after the handler returned.
        pending_cancel: ?ExchangeError = null,

        const Self = @This();

        const Output = union(enum) {
            not_started,
            /// The head is sent; `length` is the declared length, if any.
            body: struct { length: ?u64, sent: u64 = 0 },
            ended,
            /// The handler took the connection over: nothing more is sent.
            taken,
        };

        const response_vtable: handler.Response.VTable = .{ .start = start, .write = write, .end = end, .takeOver = takeOver };

        /// Calls the handler once and says how the stream ended.
        pub fn run(self: *Self, app: anytype, request: handler.Request) End {
            return self.close(self.serve(app, request));
        }

        /// Calls the handler; true when it failed. `close` then decides
        /// the end, once the handler returned.
        pub fn serve(self: *Self, app: anytype, request: handler.Request) bool {
            var lent = request;
            lent.body = .{ .context = self, .readFn = readBody };
            lent.cancel = .{ .flag = self.cancel_flag orelse &self.canceled };
            var response: handler.Response = .{ .context = self, .vtable = &response_vtable };
            return if (app.serve(&lent, &response)) false else |_| true;
        }

        /// Marks the request canceled with `cause`, which decides the end
        /// unless the exchange failed otherwise before.
        pub fn cancel(self: *Self, cause: ExchangeError) void {
            self.canceled.store(true, .release);
            if (self.cancel_flag) |flag| flag.store(true, .release);
            self.pending_cancel = cause;
        }

        // internal: called after the handler returned.
        pub fn close(self: *Self, handler_failed: bool) End {
            if (self.pending_cancel) |cause| {
                const replaced = self.failure == null or self.failure.? == error.Canceled;
                if (replaced) self.failure = cause;
            }
            if (self.output == .taken) {
                const cause = if (self.pending_cancel) |cancel_cause| causeOf(cancel_cause) else .taken_over;
                return .{ .cause = cause, .keep_alive = false };
            }
            if (self.failure) |failure| return self.closeFailed(failure);
            return switch (self.output) {
                .not_started => self.answer(500, .handler_failed),
                .body => .{ .cause = .handler_failed, .keep_alive = false },
                .ended => .{ .cause = if (handler_failed) .handler_failed else .completed, .keep_alive = true },
                .taken => unreachable,
            };
        }

        fn closeFailed(self: *Self, failure: ExchangeError) End {
            const cause = causeOf(failure);
            if (self.output == .not_started) switch (failure) {
                error.BodyTooLarge => return closing(self.answer(413, cause)),
                error.MalformedBody => return closing(self.answer(400, cause)),
                error.InvalidResponse => return self.answer(500, cause),
                else => {},
            };
            return .{ .cause = cause, .keep_alive = false };
        }

        /// The server's own answer, without a body.
        fn answer(self: *Self, status: u16, cause: Cause) End {
            self.exchange.sendHead(status, &.{}, 0) catch return .{ .cause = cause, .keep_alive = false };
            self.exchange.finish() catch return .{ .cause = cause, .keep_alive = false };
            return .{ .cause = cause, .keep_alive = true };
        }

        fn takeOver(context: *anyopaque) handler.Error!handler.Taken {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.output != .not_started) return error.ResponseStarted;
            const taken = self.exchange.takeOver() catch |err| return self.fail(err);
            self.output = .taken;
            return taken;
        }

        fn readBody(context: *anyopaque, buffer: []u8) handler.Error!usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.exchange.readBody(buffer) catch |err| self.fail(err);
        }

        fn start(context: *anyopaque, status: u16, fields: []const handler.Field, length: ?u64) handler.Error!void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.output != .not_started) return error.ResponseStarted;
            self.exchange.sendHead(status, fields, length) catch |err| return self.fail(err);
            self.output = .{ .body = .{ .length = length } };
        }

        fn write(context: *anyopaque, bytes: []const u8) handler.Error!void {
            const self: *Self = @ptrCast(@alignCast(context));
            const body = switch (self.output) {
                .body => |*body| body,
                else => return error.ResponseNotStarted,
            };
            if (body.length) |length| {
                if (body.sent + bytes.len > length) return error.BodyLength;
            }
            self.exchange.sendBody(bytes) catch |err| return self.fail(err);
            body.sent += bytes.len;
        }

        fn end(context: *anyopaque) handler.Error!void {
            const self: *Self = @ptrCast(@alignCast(context));
            const body = switch (self.output) {
                .body => |body| body,
                else => return error.ResponseNotStarted,
            };
            if (body.length) |length| {
                if (body.sent != length) return error.BodyLength;
            }
            self.exchange.finish() catch |err| return self.fail(err);
            self.output = .ended;
        }

        /// Keeps the first failure and hands it to the handler.
        fn fail(self: *Self, err: ExchangeError) handler.Error {
            if (self.failure == null) self.failure = err;
            return err;
        }
    };
}

fn causeOf(failure: ExchangeError) Cause {
    return switch (failure) {
        error.PeerGone => .peer_gone,
        error.Timeout => .timeout,
        error.Canceled => .canceled,
        error.BodyTooLarge => .body_too_large,
        error.MalformedBody => .malformed_body,
        error.InvalidResponse => .handler_failed,
    };
}

/// A stream that ended on a broken request: its connection cannot carry
/// another, since the rest of the body was not read.
fn closing(end_of_stream: End) End {
    return .{ .cause = end_of_stream.cause, .keep_alive = false };
}
