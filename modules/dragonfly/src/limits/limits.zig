//! Internal: Every ceiling and deadline in one place, as data. The part that reads a limit decides what to do when it is reached.
//!
//! May import: nothing. The rule is enforced by build.zig.

/// Ceilings, in bytes or counts.
pub const Limits = struct {
    /// A request head, with its empty line.
    head_bytes: usize = 16 * 1024,
    target_bytes: usize = 8 * 1024,
    /// Header fields of one request.
    fields: usize = 100,
    /// A request body, after chunked decoding.
    body_bytes: u64 = 1024 * 1024,
    chunk_line_bytes: usize = 1024,
    trailer_bytes: usize = 4 * 1024,
    /// Body bytes a handler left unread that are read and dropped to keep
    /// the connection; past them, it closes.
    drain_bytes: u64 = 64 * 1024,
    requests_per_connection: u32 = 1000,
    /// What a request arena keeps for the next request; the rest of a
    /// large request's memory goes back at its end.
    request_memory_retain_bytes: usize = 64 * 1024,
    /// Connections open at once, all Workers together. At the ceiling a
    /// new connection takes the place of one that has waited
    /// `keep_buffers_ms` for its next request, and is refused when there
    /// is none.
    connections: u32 = 10_000,
    /// A connection's read buffer: a head and the body bytes read after
    /// it. Larger than `head_bytes`.
    read_buffer_bytes: usize = 32 * 1024,
    /// A connection's write buffer: one response head.
    write_buffer_bytes: usize = 8 * 1024,
    /// The server's memory ceiling: what the connections hold (a record
    /// each, buffers while they are not idle, the request memory they
    /// keep). A connection that would pass it is refused.
    memory_bytes: u64 = 512 * 1024 * 1024,
};

/// Deadlines, in milliseconds.
pub const Deadlines = struct {
    /// Between requests, waiting for the first byte of the next one.
    idle_ms: i64 = 60_000,
    /// The whole head, from its first byte.
    head_ms: i64 = 10_000,
    /// Each read of the body.
    body_read_ms: i64 = 30_000,
    /// The slowest a body may arrive once its grace period is over, in
    /// bytes per second; 0 for no minimum.
    body_min_bytes_per_second: u32 = 0,
    body_rate_grace_ms: i64 = 5_000,
    /// How long a connection waiting for its next request keeps its
    /// buffers; past it they serve other connections, and it takes
    /// buffers again when the request comes.
    keep_buffers_ms: i64 = 1_000,
    /// Each write of the response.
    write_ms: i64 = 30_000,
    /// The whole request, handler included; null for none.
    request_ms: ?i64 = null,
    /// A canceled handler's time to return before it is reported stuck.
    cancel_grace_ms: i64 = 5_000,
    /// How often the worker looks at the requests being served: a request
    /// deadline, a peer that went away and a stuck handler are noticed up
    /// to twice this long after the fact. A handler that two looks in a
    /// row find running has its peer watched.
    tick_ms: i64 = 100,
    /// After the last response, how long the peer has to close its side.
    linger_ms: i64 = 1_000,
    /// The oldest a connection may get: the response after it says
    /// Connection: close. Null for no age.
    connection_age_ms: ?i64 = null,
    /// How long Shutdown lets the requests in flight finish before it
    /// cancels them.
    drain_ms: i64 = 30_000,
};

const config = @import("config.zig");
pub const Config = config.Config;
pub const Valid = config.Valid;
pub const validate = config.validate;
pub const problem = config.problem;

test {
    _ = @import("config_test.zig");
}
