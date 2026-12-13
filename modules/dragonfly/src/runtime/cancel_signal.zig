//! Internal: the signal std.Io.Threaded cancels a blocked wait with
//! (SIGIO), kept handled while the server cancels.
//!
//! Each std.Io.Threaded installs a handler that does nothing, so the
//! signal only interrupts the wait, and when it ends puts back the action
//! it found. An instance made before the server and ended while it runs
//! (a test runner makes one per test) leaves the default action, which
//! ends the process: the server's next cancelation would. So before each
//! cancelation the server puts the handler back when it finds the default
//! action. A handler of someone else's, or an ignored signal, is left as
//! it is. Other runtimes do not use the signal; for them this costs one
//! system call per cancelation.
const std = @import("std");
const posix = std.posix;

const has_sig_io = posix.Sigaction != void and @hasField(posix.SIG, "IO");

/// Makes sure a cancelation does not end the process: installs a handler
/// that does nothing when the signal has its default action.
pub fn keep() void {
    if (comptime !has_sig_io) return;
    var current: posix.Sigaction = undefined;
    posix.sigaction(.IO, null, &current);
    if (current.handler.handler != posix.SIG.DFL) return;
    const nothing: posix.Sigaction = .{ .handler = .{ .handler = doNothing }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.IO, &nothing, null);
}

fn doNothing(_: posix.SIG) callconv(.c) void {}

test "the default action is replaced; another handler is left as it is" {
    if (comptime !has_sig_io) return error.SkipZigTest;
    var held: posix.Sigaction = undefined;
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.IO, &default, &held);
    defer posix.sigaction(.IO, &held, null);

    keep();
    var now: posix.Sigaction = undefined;
    posix.sigaction(.IO, null, &now);
    try std.testing.expect(now.handler.handler == doNothing);

    const Other = struct {
        fn handle(_: posix.SIG) callconv(.c) void {}
    };
    const other: posix.Sigaction = .{ .handler = .{ .handler = Other.handle }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.IO, &other, null);
    keep();
    posix.sigaction(.IO, null, &now);
    try std.testing.expect(now.handler.handler == Other.handle);
}
