//! Internal: The closed list of events the server emits, delivered to one function the application registers. The only way out of the server besides the handler.
//!
//! May import: nothing. The rule is enforced by build.zig.

/// Why a request ended.
pub const EndCause = enum(u8) {
    completed,
    handler_failed,
    peer_gone,
    timeout,
    canceled,
    body_too_large,
    malformed_body,
    /// The handler took the connection over (`Response.takeOver`).
    taken_over,
};

/// Why a connection was refused at accept.
pub const RefuseReason = enum {
    /// `limits.connections` are open.
    connections,
    /// `limits.memory_bytes` has no room for another connection.
    memory,
    /// The runtime cannot run another task.
    concurrency,
};

/// Something the server reports. Slices are lent for the call only.
pub const Event = union(enum) {
    /// A request ended; `status` is the response's, 0 when none was sent.
    request_ended: struct { target: []const u8, status: u16, cause: EndCause },
    /// A connection closed as soon as it was accepted, because taking it
    /// would pass a ceiling.
    connection_refused: struct { reason: RefuseReason },
    /// A head refused before any handler ran (400, 413, 414, 431, 501, 505).
    head_refused: struct { status: u16 },
    /// Fields the handler set that the server owns (hop-by-hop, framing)
    /// were left out of the response.
    fields_dropped: struct { target: []const u8, count: usize },
    /// A canceled handler did not return within its grace period. The
    /// server keeps waiting for it: its memory cannot be freed before.
    handler_stuck: struct { target: []const u8 },
};

/// Where events go. The function runs on the task that emits, and must
/// not block.
pub const Sink = struct {
    context: ?*anyopaque = null,
    emitFn: *const fn (context: ?*anyopaque, event: Event) void = ignore,

    pub fn emit(sink: Sink, event: Event) void {
        sink.emitFn(sink.context, event);
    }

    fn ignore(_: ?*anyopaque, _: Event) void {}
};
