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
};

/// Deadlines, in milliseconds.
pub const Deadlines = struct {
    /// Between requests, waiting for the first byte of the next one.
    idle_ms: i64 = 60_000,
    /// The whole head, from its first byte.
    head_ms: i64 = 10_000,
    /// Each read of the body.
    body_read_ms: i64 = 30_000,
    /// Each write of the response.
    write_ms: i64 = 30_000,
    /// The whole request, handler included; null for none.
    request_ms: ?i64 = null,
    /// A canceled handler's time to return before it is reported stuck.
    cancel_grace_ms: i64 = 5_000,
    /// After the last response, how long the peer has to close its side.
    linger_ms: i64 = 1_000,
};
