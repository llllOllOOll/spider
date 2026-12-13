//! Internal: keeps a handler on the signal std.Io.Threaded cancels a
//! blocked wait with (SIGIO), for a server that cancels while other
//! Io.Threaded instances come and go.
//!
//! Each Io.Threaded installs a handler that does nothing and, when it
//! ends, puts back the action it found. An instance made while no handler
//! was installed saved the default action, which ends the process, and
//! puts it back when it ends even if a server still runs and cancels.
//! The Zig test runner makes such an instance for every test
//! (`std.testing.io_instance`), so a server that outlives one test died
//! on its next cancelation. Changing what that instance saved to the
//! handler breaks the chain: it puts the handler back, and every instance
//! made after it saves the handler too.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const has_sig_io = posix.Sigaction != void and @hasField(posix.SIG, "IO");

// internal: listen() calls it in a test binary, before the server runs.
pub fn keepAfterTestRunner() void {
    if (builtin.is_test) keepAfter(&std.testing.io_instance);
}

/// Makes `threaded` put back the handler installed now, instead of the
/// default action, when it ends. Nothing changes when it saved something
/// else, or when no handler is installed now.
fn keepAfter(threaded: *std.Io.Threaded) void {
    if (comptime !has_sig_io) return;
    if (!threaded.have_signal_handler) return;
    if (threaded.old_sig_io.handler.handler != posix.SIG.DFL) return;
    var current: posix.Sigaction = undefined;
    posix.sigaction(.IO, null, &current);
    if (current.handler.handler == posix.SIG.DFL) return;
    threaded.old_sig_io = current;
}

test "an Io.Threaded made before the server and ended while it runs leaves the handler, not the default action" {
    if (comptime !has_sig_io) return error.SkipZigTest;
    var held: posix.Sigaction = undefined;
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.IO, &default, &held);
    defer posix.sigaction(.IO, &held, null);

    // Made when no handler was installed: it saves the default action.
    var earlier: std.Io.Threaded = .init(std.testing.allocator, .{});
    // The server's own, made while the earlier one runs.
    var server: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer server.deinit();

    keepAfter(&earlier);
    earlier.deinit();

    var now: posix.Sigaction = undefined;
    posix.sigaction(.IO, null, &now);
    try std.testing.expect(now.handler.handler != posix.SIG.DFL);
}
