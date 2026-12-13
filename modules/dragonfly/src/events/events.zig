//! Internal: The closed list of events the server emits, delivered to one function the application registers. The only way out of the server besides the handler.
//!
//! May import: nothing. The rule is enforced by build.zig.

/// Something the server reports. Slices are lent for the call only.
pub const Event = union(enum) {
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
