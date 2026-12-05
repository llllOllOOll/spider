const std = @import("std");
const feature = @import("feature.zig");
const auth = @import("auth.zig");

pub fn run(io: std.Io, allocator: std.mem.Allocator, subcommand: []const u8, args: *std.process.Args.Iterator) !void {
    if (std.mem.eql(u8, subcommand, "feature")) {
        const name = args.next() orelse {
            std.debug.print("Usage: spider generate feature <name> [--api] [--no-db]\n", .{});
            return error.MissingFeatureName;
        };
        var api = false;
        var no_db = false;
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--api")) {
                api = true;
            } else if (std.mem.eql(u8, arg, "--no-db")) {
                no_db = true;
            } else {
                unknownArgument(arg, "feature");
            }
        }
        try feature.run(io, allocator, name, api or isApiProject(io), no_db);
    } else if (std.mem.eql(u8, subcommand, "auth")) {
        var provider: []const u8 = "local";
        var api = false;
        while (args.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "--provider=")) {
                provider = arg["--provider=".len..];
            } else if (std.mem.eql(u8, arg, "--api")) {
                api = true;
            } else {
                unknownArgument(arg, "auth");
            }
        }
        try auth.run(io, allocator, provider, api or isApiProject(io));
    } else {
        std.debug.print("error: unknown generate subcommand '{s}'\n", .{subcommand});
        std.debug.print("Usage: spider generate <subcommand>\n", .{});
        std.debug.print("Available subcommands:\n", .{});
        std.debug.print("  feature <name> [--api] [--no-db]    Generate a new feature (--api for REST API, --no-db without a table)\n", .{});
        std.debug.print("  auth [--provider=keycloak] [--api]  Login with the app's own users (--provider=keycloak for Keycloak)\n", .{});
    }
}

/// An option the subcommand does not have stops it: one ignored (a typo of
/// --no-db) would generate something else than asked.
fn unknownArgument(arg: []const u8, subcommand: []const u8) noreturn {
    std.debug.print("error: unknown option '{s}' for `spider g {s}` (see `spider g --help`)\n", .{ arg, subcommand });
    std.process.exit(2);
}

/// A project made with `spider new --api` has no template anywhere under
/// src/: what it generates is JSON, without `--api`. (A project made with
/// `--minimal` has no shared folder, but has pages.)
fn isApiProject(io: std.Io) bool {
    const root = @import("fs_utils.zig").findProjectRoot(io) catch return false;
    var src = root.openDir(io, "src", .{ .iterate = true }) catch return false;
    defer src.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var walker = src.walk(fba.allocator()) catch return false;
    defer walker.deinit();
    while (walker.next(io) catch return false) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".html")) return false;
    }
    return true;
}
