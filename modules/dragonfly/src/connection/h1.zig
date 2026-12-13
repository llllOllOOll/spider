//! Internal: an HTTP/1.1 connection. It waits for a head (the idle
//! deadline, then the head deadline from its first byte), runs one stream
//! per request, and is the stream's Exchange: it decodes the body on
//! demand and writes the response with the codec.
//!
//! The connection closes on Connection: close, on a head it cannot parse
//! (after answering its status: it never tries to find the next request
//! in the bytes), on a failure after the response head, after the last
//! request it may carry, and when a body the handler left unread is
//! longer than it drains. It closes by sending a FIN and reading what the
//! peer still sends for a short while, so the last response is not lost
//! to a reset.
//!
//! The connection never closes its socket: its owner does, once `serve`
//! returned, so that Shutdown can wake a connection without racing its
//! close.
//!
//! Bytes in the read buffer before `body_base` are the current head, lent
//! to the handler: they never move while the request runs.
const std = @import("std");
const stream = @import("stream");
const handler = @import("handler");
const codec = @import("codec");
const transport = @import("transport");
const limits = @import("limits");
const memory = @import("memory");
const events = @import("events");
const runtime = @import("runtime");
const Supervision = @import("supervision.zig").Supervision;

const head = codec.h1.head;
const body = codec.h1.body;
const response = codec.h1.response;

/// Response fields converted to the codec's type on the stack; more go in
/// the request arena.
const max_response_fields = 64;

const continue_line = "HTTP/1.1 100 Continue\r\n\r\n";

/// A head refused (with its status), or `Quiet`: the peer left or sent
/// nothing in time, and gets no answer.
const HeadError = head.Error || error{Quiet};

/// The memory of one connection, given by its owner.
pub const Buffers = struct {
    /// The request head and body bytes; larger than `Limits.head_bytes`
    /// so that body bytes fit after the longest head.
    read: []u8,
    /// One response head.
    write: []u8,
    /// `Limits.fields` long, both.
    request_fields: []head.Field,
    handler_fields: []handler.Field,

    /// What a connection has while its buffers serve others.
    pub const none: Buffers = .{ .read = &.{}, .write = &.{}, .request_fields = &.{}, .handler_fields = &.{} };
};

/// The owner of the buffers, for a connection that gives them back while
/// it waits for its next request.
pub const Lender = struct {
    context: *anyopaque,
    /// Buffers again, or null when the memory ceiling has no room.
    borrow: *const fn (context: *anyopaque) ?Buffers,
    giveBack: *const fn (context: *anyopaque) void,
};

/// The bytes `carveBuffers` needs for `given`.
pub fn buffersBytes(given: limits.Limits) usize {
    const fields = given.fields * (@sizeOf(head.Field) + @sizeOf(handler.Field));
    const slack = @alignOf(head.Field) + @alignOf(handler.Field);
    return fields + slack + given.read_buffer_bytes + given.write_buffer_bytes;
}

/// Cuts a connection's buffers out of `block`, which holds at least
/// `buffersBytes(given)`.
pub fn carveBuffers(block: []u8, given: limits.Limits) Buffers {
    std.debug.assert(block.len >= buffersBytes(given));
    var fixed: std.heap.FixedBufferAllocator = .init(block);
    const allocator = fixed.allocator();
    // buffersBytes counted every byte and the alignment of each part.
    return .{
        .request_fields = allocator.alloc(head.Field, given.fields) catch unreachable,
        .handler_fields = allocator.alloc(handler.Field, given.fields) catch unreachable,
        .read = allocator.alloc(u8, given.read_buffer_bytes) catch unreachable,
        .write = allocator.alloc(u8, given.write_buffer_bytes) catch unreachable,
    };
}

pub const Options = struct {
    limits: limits.Limits = .{},
    deadlines: limits.Deadlines = .{},
    events: events.Sink = .{},
    shutdown: *Shutdown,
    /// Who cancels the connection's task when its peer goes away while a
    /// handler runs; with none, the handler runs to its end.
    canceler: ?Canceler = null,
    /// With none, the connection keeps its buffers for its whole life.
    lender: ?Lender = null,
    /// Where the request memory the connection keeps is counted.
    budget: ?*memory.Budget = null,
};

/// The owner of the connection's task, asked to cancel it. The request is
/// claimed already (`Supervision.claimCancel`); `cancel` must not wait for
/// the task, since the one asking is a task the connection waits for.
pub const Canceler = struct {
    context: *anyopaque,
    cancel: *const fn (context: *anyopaque) void,
};

/// What Shutdown shares with every connection.
pub const Shutdown = struct {
    /// Set when Shutdown begins: responses say Connection: close, and a
    /// connection waiting for its next request ends.
    draining: std.atomic.Value(bool) = .init(false),
};

/// Where a connection is, for Shutdown: only a connection waiting for its
/// next request may be closed under it.
pub const State = enum(u8) { busy, idle, closing };

pub fn H1(comptime App: type) type {
    return struct {
        io: std.Io,
        tcp: transport.Tcp,
        app: *App,
        options: Options,
        buffers: Buffers,
        /// Reset before each request; the handler's `request.arena`.
        arena: *std.heap.ArenaAllocator,
        /// Buffered bytes not used yet: `buffers.read[start..end]`.
        start: usize = 0,
        end: usize = 0,
        body_base: usize = 0,
        state: std.atomic.Value(State) = .init(.busy),
        /// Set by Shutdown before it ends the connection's waits: an end of
        /// stream that follows is Shutdown's, not the peer's.
        interrupted: std.atomic.Value(bool) = .init(false),
        /// The request being served, as the worker's tick sees it.
        supervision: Supervision = .{},
        /// The task that watches the peer of a handler that takes long.
        watch: std.Io.Group = .init,
        /// Set while the connection waits without its buffers.
        parked: std.atomic.Value(bool) = .init(false),
        /// Bytes of request memory kept for the next request, as reserved
        /// in the budget. Its owner gives them back when it frees the arena.
        memory_kept: std.atomic.Value(usize) = .init(0),
        /// When the connection was accepted, for `connection_age_ms`.
        born: std.Io.Clock.Timestamp = undefined,
        current: Current = undefined,

        const Self = @This();

        /// The state of the request being served.
        const Current = struct {
            target: []const u8,
            version: head.Version,
            head_request: bool,
            keep_alive: bool,
            expects_continue: bool,
            body: body.Body,
            /// Decoded body bytes not handed to the handler yet.
            pending: []const u8 = "",
            /// The response's framing, once its head was written.
            framing: response.Framing = .none,
            /// A response head waiting in `buffers.write`, sent with the
            /// first body bytes.
            head_len: usize = 0,
            /// The response's status, 0 until its head is written.
            status: u16 = 0,
            /// When the body's first read began, and the bytes read since,
            /// for the minimum body rate.
            body_started: ?std.Io.Clock.Timestamp = null,
            body_received: u64 = 0,
        };

        /// Serves requests until the connection ends, then shuts it down;
        /// the caller closes the socket.
        pub fn serve(self: *Self) void {
            defer self.closeGracefully();
            self.born = .now(self.io, .awake);
            var served: u32 = 0;
            while (true) {
                const request_head = self.readHead() catch |err| return self.refuse(err);
                served += 1;
                const last = served >= self.options.limits.requests_per_connection;
                if (!self.serveOne(request_head, last)) return;
                self.keepRequestMemory();
            }
        }

        /// Ends the request's memory, keeping up to
        /// `request_memory_retain_bytes` for the next one: done as the
        /// request ends, so a connection that waits holds no more than
        /// that. What it keeps is reserved in the budget; with no room
        /// there, it keeps nothing.
        fn keepRequestMemory(self: *Self) void {
            _ = self.arena.reset(.{ .retain_with_limit = self.options.limits.request_memory_retain_bytes });
            const budget = self.options.budget orelse return;
            const had = self.memory_kept.load(.acquire);
            var kept = self.arena.queryCapacity();
            if (kept > had and !budget.reserve(kept - had)) {
                _ = self.arena.reset(.free_all);
                kept = 0;
            }
            if (kept < had) budget.release(had - kept);
            self.memory_kept.store(kept, .release);
        }

        /// The connection ceiling is reached: ends the connection if it has
        /// waited for its next request long enough to give its buffers
        /// back; true when it was ended. A connection between two requests
        /// of a client at work is left alone. Any task may call it.
        pub fn closeIfParked(self: *Self) bool {
            if (!self.parked.load(.seq_cst)) return false;
            if (self.state.cmpxchgStrong(.idle, .closing, .seq_cst, .seq_cst) != null) return false;
            self.tcp.shutdownReceive(self.io);
            return true;
        }

        /// Shutdown has begun: ends the connection if it is waiting for its
        /// next request, or for the peer to close after the last response.
        /// Any task may call it.
        pub fn wakeIfIdle(self: *Self) void {
            const was = self.state.cmpxchgStrong(.idle, .closing, .seq_cst, .seq_cst) orelse State.idle;
            if (was != .busy) self.tcp.shutdownReceive(self.io);
        }

        /// The drain deadline passed: ends every wait of the connection.
        pub fn interrupt(self: *Self) void {
            self.interrupted.store(true, .seq_cst);
            self.tcp.shutdownReceive(self.io);
        }

        fn draining(self: *const Self) bool {
            return self.options.shutdown.draining.load(.seq_cst);
        }

        fn readHead(self: *Self) HeadError!head.Head {
            self.compact(0);
            const deadlines = self.options.deadlines;
            var started = self.start < self.end;
            if (!started) {
                // Idle first, then the check: Shutdown sets the flag first,
                // then wakes the idle, so one of the two sees the other.
                self.state.store(.idle, .seq_cst);
                if (self.draining()) return error.Quiet;
            }
            // The wait for a request is one read. A head almost always
            // comes whole in it; one that does not has `head_ms` from
            // there for the reads left, and only then is the clock read.
            const lends = !started and self.options.lender != null and deadlines.keep_buffers_ms < deadlines.idle_ms;
            var deadline: runtime.Deadline = .after(if (lends) deadlines.keep_buffers_ms else deadlines.idle_ms);
            var lent = false;
            var head_deadline_set = false;
            while (true) {
                switch (try head.parse(self.buffered(), self.buffers.request_fields, self.headCeilings())) {
                    .complete => |complete| return complete,
                    .incomplete => {},
                }
                if (self.end == self.buffers.read.len) return error.HeadTooLarge;
                if (started and !head_deadline_set) {
                    deadline = .fromNow(self.io, deadlines.head_ms);
                    head_deadline_set = true;
                }
                self.end += self.tcp.read(self.io, self.buffers.read[self.end..], deadline) catch |err| {
                    if (err != error.Timeout or !lends or lent) return error.Quiet;
                    try self.waitWithoutBuffers(deadlines.idle_ms - deadlines.keep_buffers_ms);
                    lent = true;
                    deadline = .after(deadlines.head_ms);
                    continue;
                };
                // Shutdown is closing it: a request that arrives now is
                // not taken, as if it came after the close.
                if (!started and self.state.cmpxchgStrong(.idle, .busy, .seq_cst, .seq_cst) != null) return error.Quiet;
                started = true;
            }
        }

        /// No request came for a while: the buffers go back to their
        /// owner, and the connection waits for the first byte without
        /// taking it (a peek needs no buffer), `ms` at most. It has
        /// buffers again when this returns.
        fn waitWithoutBuffers(self: *Self, ms: i64) error{Quiet}!void {
            const lender = self.options.lender.?;
            lender.giveBack(lender.context);
            self.buffers = .none;
            self.parked.store(true, .seq_cst);
            defer self.parked.store(false, .seq_cst);
            self.tcp.peek(self.io, .after(ms)) catch return error.Quiet;
            self.buffers = lender.borrow(lender.context) orelse {
                self.options.events.emit(.{ .connection_refused = .{ .reason = .memory } });
                return error.Quiet;
            };
        }

        /// Serves one request; false when the connection must close.
        fn serveOne(self: *Self, request_head: head.Head, last: bool) bool {
            self.start += request_head.len;
            self.body_base = self.start;
            self.current = self.begin(request_head, last) catch |err| {
                // No stream ran, so it is a refused head.
                self.refuseStatus(switch (err) {
                    error.ExpectationFailed => 417,
                    error.BodyTooLarge => 413,
                });
                return false;
            };
            var exchange: stream.Stream(Self) = .{ .exchange = self };
            const end = self.runStream(&exchange, self.handlerRequest(request_head));
            self.options.events.emit(.{ .request_ended = .{
                .target = self.current.target,
                .status = self.current.status,
                .cause = end.cause,
            } });
            if (!end.keep_alive or !self.current.keep_alive) return false;
            return self.drainBody();
        }

        /// The request's state, or why it is refused before its handler:
        /// an expectation the server does not know (checked first: it
        /// stands whatever the body), or a Content-Length past the ceiling.
        fn begin(self: *Self, request_head: head.Head, last: bool) error{ ExpectationFailed, BodyTooLarge }!Current {
            const http_1_1 = request_head.version == .http_1_1;
            if (http_1_1 and unknownExpectation(request_head.fields)) return error.ExpectationFailed;
            const request_body: body.Body = body.Body.init(request_head.framing, self.bodyCeilings()) catch return error.BodyTooLarge;
            return .{
                .target = request_head.target,
                .version = request_head.version,
                .head_request = std.mem.eql(u8, request_head.method, "HEAD"),
                .keep_alive = !last and !self.tooOld() and !self.draining() and wantsKeepAlive(request_head) and !unframedBody(request_head),
                // With no body to wait for, the client gets its answer only.
                .expects_continue = http_1_1 and !request_body.ended() and hasToken(request_head.fields, "expect", "100-continue"),
                .body = request_body,
            };
        }

        fn handlerRequest(self: *Self, request_head: head.Head) handler.Request {
            const fields = self.buffers.handler_fields[0..request_head.fields.len];
            for (request_head.fields, fields) |field, *lent| lent.* = .{ .name = field.name, .value = field.value };
            return .{
                .method = request_head.method,
                .target = request_head.target,
                .version = if (request_head.version == .http_1_1) .http_1_1 else .http_1_0,
                .fields = fields,
                .conn = .{ .peer = self.tcp.peer() },
                .io = self.io,
                .cancel = undefined,
                .arena = self.arena.allocator(),
                .body = undefined,
            };
        }

        /// Runs the handler on this task. Nothing is made for the request:
        /// the supervision says when it began, and the worker's tick, on
        /// its own task, cancels this one if the request passes its
        /// deadline, if Shutdown gives up on it, or if its peer goes away.
        fn runStream(self: *Self, exchange: *stream.Stream(Self), request: handler.Request) stream.End {
            exchange.cancel_flag = &self.supervision.flag;
            self.supervision.begin(self.nothingLeftToRead());
            const failed = exchange.serve(self.app, request);
            const ended = self.supervision.end();
            if (ended.watching) {
                runtime.keepCancelSignal();
                self.watch.cancel(self.io);
            }
            if (ended.cause) |cause| exchange.cancel(switch (cause) {
                .timeout => error.Timeout,
                .peer_gone => error.PeerGone,
                else => error.Canceled,
            });
            return exchange.close(failed);
        }

        fn nowMs(self: *const Self) i64 {
            const now: std.Io.Clock.Timestamp = .now(self.io, .awake);
            return @intCast(@divFloor(now.raw.nanoseconds, std.time.ns_per_ms));
        }

        fn nothingLeftToRead(self: *const Self) bool {
            return self.current.body.ended() and self.start == self.end;
        }

        /// The tick's look at this connection, from the worker's task: true
        /// when the request's cancelation was claimed, and the caller
        /// cancels the connection's task.
        ///
        /// A handler a second tick finds running, with nothing left to read,
        /// gets a task that watches the socket without taking anything
        /// from it (a peek): an end of stream means the peer went away and
        /// cancels the handler; bytes are the next request, left where
        /// they are, and end the watch. A request that ends within a tick,
        /// as most do, is never watched.
        pub fn supervise(self: *Self, now_ms: i64) bool {
            const deadlines = self.options.deadlines;
            self.supervision.lock();
            defer self.supervision.unlock();
            switch (self.supervision.check(now_ms, .{
                .request_ms = deadlines.request_ms,
                .grace_ms = deadlines.cancel_grace_ms,
            })) {
                .nothing => {},
                .cancel => return true,
                .stuck => self.options.events.emit(.{ .handler_stuck = .{ .target = self.current.target } }),
                .watch => if (self.options.canceler != null) {
                    if (self.watch.concurrent(self.io, watchPeer, .{self})) |_| self.supervision.watchStarted() else |_| {}
                },
            }
            return false;
        }

        /// Shutdown gives up on the request being served: true when its
        /// cancelation was claimed, and the caller cancels the task.
        pub fn giveUp(self: *Self, now_ms: i64) bool {
            return self.supervision.claimCancel(.canceled, now_ms);
        }

        fn watchPeer(self: *Self) void {
            while (true) {
                // The watch lasts as long as the handler, which has its
                // own deadlines; each read is bounded all the same.
                const deadline: runtime.Deadline = .after(self.options.deadlines.idle_ms);
                self.tcp.peek(self.io, deadline) catch |err| switch (err) {
                    error.Timeout => continue,
                    error.EndOfStream, error.Reset => {
                        if (self.interrupted.load(.seq_cst)) return;
                        if (!self.supervision.claimCancel(.peer_gone, self.nowMs())) return;
                        const canceler = self.options.canceler.?;
                        return canceler.cancel(canceler.context);
                    },
                    error.Canceled, error.DeadlineUnavailable, error.Failed => return,
                };
                return;
            }
        }

        /// Reads and drops what the handler left of the body, up to
        /// `drain_bytes`; false when the connection must close instead.
        fn drainBody(self: *Self) bool {
            // A client waiting for 100-continue sends no body until told:
            // closing is the only way not to read it.
            if (self.current.expects_continue and !self.current.body.ended()) return false;
            var dropped: u64 = self.current.pending.len;
            self.current.pending = "";
            while (!self.current.body.ended()) {
                if (dropped > self.options.limits.drain_bytes) return false;
                self.decodeMore() catch return false;
                dropped += self.current.pending.len;
                self.current.pending = "";
            }
            return dropped <= self.options.limits.drain_bytes;
        }

        /// A head that could not be read: answered with its status, unless
        /// the peer left or went quiet.
        fn refuse(self: *Self, err: HeadError) void {
            const status = switch (err) {
                error.Quiet => return,
                else => |head_error| head.status(head_error),
            };
            self.refuseStatus(status);
        }

        fn refuseStatus(self: *Self, status: u16) void {
            self.options.events.emit(.{ .head_refused = .{ .status = status } });
            self.answerAndClose(status);
        }

        fn answerAndClose(self: *Self, status: u16) void {
            const written = response.writeHead(self.buffers.write, .{
                .status = status,
                .fields = &.{},
                .length = 0,
                .request_version = .http_1_1,
                .keep_alive = false,
            }) catch return;
            // Straight to the transport: no response of a request is
            // pending here, and `current` may not hold one yet.
            const deadline: runtime.Deadline = .after(self.options.deadlines.write_ms);
            self.tcp.writeAll(self.io, &.{self.buffers.write[0..written.len]}, deadline) catch {};
        }

        /// Sends a FIN and reads what the peer still sends for a short
        /// while. The owner closes the socket.
        fn closeGracefully(self: *Self) void {
            self.state.store(.closing, .seq_cst);
            self.tcp.shutdownSend(self.io);
            // Closing, then the check: a Shutdown that began meanwhile
            // missed this connection in its sweep, and cuts the linger here.
            if (self.draining()) self.tcp.shutdownReceive(self.io);
            const deadline: runtime.Deadline = .fromNow(self.io, self.options.deadlines.linger_ms);
            var discard: [512]u8 = undefined;
            while (true) _ = self.tcp.read(self.io, &discard, deadline) catch break;
        }

        // The Exchange the stream drives.

        pub fn readBody(self: *Self, buffer: []u8) stream.ExchangeError!usize {
            if (self.current.pending.len == 0) try self.decodeMore();
            const n = @min(buffer.len, self.current.pending.len);
            @memcpy(buffer[0..n], self.current.pending[0..n]);
            self.current.pending = self.current.pending[n..];
            return n;
        }

        pub fn sendHead(self: *Self, status: u16, fields: []const handler.Field, length: ?u64) stream.ExchangeError!void {
            var on_stack: [max_response_fields]response.Field = undefined;
            const converted = if (fields.len <= on_stack.len)
                on_stack[0..fields.len]
            else
                self.arena.allocator().alloc(response.Field, fields.len) catch return error.InvalidResponse;
            var closes = false;
            for (fields, converted) |field, *to| {
                to.* = .{ .name = field.name, .value = field.value };
                if (std.ascii.eqlIgnoreCase(field.name, "connection") and hasCloseToken(field.value)) closes = true;
            }
            const written = response.writeHead(self.buffers.write, .{
                .status = status,
                .fields = converted,
                .length = length,
                .request_version = self.current.version,
                .head_request = self.current.head_request,
                // The handler may ask for the connection to close after
                // its response (`Connection: close`); the field itself is
                // the server's to write.
                .keep_alive = self.current.keep_alive and !self.draining() and !closes,
            }) catch return error.InvalidResponse;
            if (written.dropped > 0) {
                self.options.events.emit(.{ .fields_dropped = .{ .target = self.current.target, .count = written.dropped } });
            }
            self.current.status = status;
            self.current.framing = written.framing;
            self.current.keep_alive = written.keep_alive;
            self.current.head_len = written.len;
            self.current.expects_continue = false;
        }

        /// The handler takes the socket, with the bytes read past the
        /// request; the connection carries no other request.
        pub fn takeOver(self: *Self) stream.ExchangeError!handler.Taken {
            const taken: handler.Taken = .{ .stream = self.tcp.stream, .buffered = self.buffered() };
            self.start = self.end;
            self.current.keep_alive = false;
            return taken;
        }

        pub fn sendBody(self: *Self, bytes: []const u8) stream.ExchangeError!void {
            switch (self.current.framing) {
                .none => try self.writeAll(&.{}),
                .length, .close => try self.writeAll(&.{bytes}),
                .chunked => {
                    if (bytes.len == 0) return;
                    var size_line: [18]u8 = undefined;
                    try self.writeAll(&.{ response.chunkStart(&size_line, bytes.len), bytes, response.chunk_end });
                },
            }
        }

        pub fn finish(self: *Self) stream.ExchangeError!void {
            const last: []const u8 = if (self.current.framing == .chunked) response.last_chunk else "";
            try self.writeAll(&.{last});
        }

        /// Decodes body bytes into `current.pending`, reading as needed;
        /// leaves it empty when the body has ended.
        fn decodeMore(self: *Self) stream.ExchangeError!void {
            try self.sendContinue();
            while (true) {
                const step = self.current.body.decode(self.buffered()) catch |err| {
                    // The rest of a broken body cannot be skipped: the
                    // answer says the connection closes.
                    self.current.keep_alive = false;
                    return switch (err) {
                        error.BodyTooLarge => error.BodyTooLarge,
                        error.Malformed, error.TrailersTooLarge => error.MalformedBody,
                    };
                };
                self.start += step.consumed;
                if (step.data.len > 0 or step.done) {
                    self.current.pending = step.data;
                    if (step.done and self.start == self.end) self.supervision.markWatchable();
                    return;
                }
                try self.readMore();
            }
        }

        fn sendContinue(self: *Self) stream.ExchangeError!void {
            if (!self.current.expects_continue) return;
            self.current.expects_continue = false;
            try self.writeAll(&.{continue_line});
        }

        fn readMore(self: *Self) stream.ExchangeError!void {
            self.compact(self.body_base);
            if (self.end == self.buffers.read.len) return error.MalformedBody;
            const n = self.tcp.read(self.io, self.buffers.read[self.end..], self.bodyDeadline()) catch |err| return exchangeError(err);
            self.end += n;
            self.current.body_received += n;
        }

        /// The deadline of one body read: `body_read_ms`, or sooner when
        /// the body would fall under its minimum rate. Once the grace
        /// period is over, byte N must have arrived by
        /// start + grace + N / rate.
        fn bodyDeadline(self: *Self) runtime.Deadline {
            const deadlines = self.options.deadlines;
            const rate = deadlines.body_min_bytes_per_second;
            if (rate == 0) return .after(deadlines.body_read_ms);
            const per_read: runtime.Deadline = .fromNow(self.io, deadlines.body_read_ms);
            const started = self.current.body_started orelse started: {
                const now: std.Io.Clock.Timestamp = .now(self.io, .awake);
                self.current.body_started = now;
                break :started now;
            };
            const allowed_ms: i64 = deadlines.body_rate_grace_ms + @as(i64, @intCast((self.current.body_received + 1) * 1000 / rate));
            const by_rate: runtime.Deadline = .{ .at = started.addDuration(.{ .raw = .fromMilliseconds(allowed_ms), .clock = .awake }) };
            return if (by_rate.at.raw.nanoseconds < per_read.at.raw.nanoseconds) by_rate else per_read;
        }

        fn tooOld(self: *Self) bool {
            const age_ms = self.options.deadlines.connection_age_ms orelse return false;
            return self.born.durationTo(.now(self.io, .awake)).raw.toMilliseconds() >= age_ms;
        }

        /// Writes `parts` after the response head still waiting, if any.
        fn writeAll(self: *Self, parts: []const []const u8) stream.ExchangeError!void {
            var all: [5][]const u8 = undefined;
            all[0] = self.buffers.write[0..self.current.head_len];
            @memcpy(all[1..][0..parts.len], parts);
            self.current.head_len = 0;
            const deadline: runtime.Deadline = .after(self.options.deadlines.write_ms);
            self.tcp.writeAll(self.io, all[0 .. parts.len + 1], deadline) catch |err| return exchangeError(err);
        }

        fn buffered(self: *const Self) []const u8 {
            return self.buffers.read[self.start..self.end];
        }

        /// Moves the bytes not used yet to `base`, making room after them.
        fn compact(self: *Self, base: usize) void {
            if (self.start == base) return;
            const len = self.end - self.start;
            std.mem.copyForwards(u8, self.buffers.read[base..][0..len], self.buffered());
            self.start = base;
            self.end = base + len;
        }

        fn headCeilings(self: *const Self) head.Ceilings {
            const given = self.options.limits;
            return .{ .head_bytes = given.head_bytes, .target_bytes = given.target_bytes };
        }

        fn bodyCeilings(self: *const Self) body.Ceilings {
            const given = self.options.limits;
            return .{ .body_bytes = given.body_bytes, .line_bytes = given.chunk_line_bytes, .trailer_bytes = given.trailer_bytes };
        }
    };
}

fn exchangeError(err: transport.Error) stream.ExchangeError {
    return switch (err) {
        error.Timeout => error.Timeout,
        error.Canceled => error.Canceled,
        error.EndOfStream, error.Reset, error.DeadlineUnavailable, error.Failed => error.PeerGone,
    };
}

/// RFC 9112 §9.3: HTTP/1.1 keeps the connection unless asked to close;
/// HTTP/1.0 closes it unless asked to keep it.
fn wantsKeepAlive(request_head: head.Head) bool {
    if (hasToken(request_head.fields, "connection", "close")) return false;
    if (request_head.version == .http_1_1) return true;
    return hasToken(request_head.fields, "connection", "keep-alive");
}

/// Whether a field named `name` lists `token`, case aside.
fn hasToken(fields: []const head.Field, name: []const u8, token: []const u8) bool {
    for (fields) |field| {
        if (std.ascii.eqlIgnoreCase(field.name, name) and listHas(field.value, token)) return true;
    }
    return false;
}

/// An Expect field whose value is not 100-continue.
fn unknownExpectation(fields: []const head.Field) bool {
    for (fields) |field| {
        if (std.ascii.eqlIgnoreCase(field.name, "expect") and !std.ascii.eqlIgnoreCase(std.mem.trim(u8, field.value, " \t"), "100-continue")) return true;
    }
    return false;
}

/// A method that usually carries a body, with no framing: its body is
/// empty, but a client that sends one anyway (until the connection
/// closes) would have it read as the next request, so the connection
/// closes after the answer.
fn unframedBody(request_head: head.Head) bool {
    if (request_head.framing != .none) return false;
    for ([_][]const u8{ "POST", "PUT", "PATCH", "QUERY" }) |method| {
        if (std.mem.eql(u8, request_head.method, method)) return true;
    }
    return false;
}

fn hasCloseToken(value: []const u8) bool {
    return listHas(value, "close");
}

/// Whether a comma-separated field value lists `token`, in any case.
fn listHas(value: []const u8, token: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, value, ", \t");
    while (tokens.next()) |item| {
        if (std.ascii.eqlIgnoreCase(item, token)) return true;
    }
    return false;
}
