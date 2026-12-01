const std = @import("std");
const feature = @import("feature.zig");
const auth = @import("auth.zig");

pub fn run(io: std.Io, allocator: std.mem.Allocator, subcommand: []const u8, args: *std.process.Args.Iterator) !void {
    if (std.mem.eql(u8, subcommand, "feature")) {
        const name = args.next() orelse {
            std.debug.print("Usage: spider generate feature <name> [--api]\n", .{});
            return error.MissingFeatureName;
        };
        var api = false;
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--api")) {
                api = true;
            } else {
                std.debug.print("warning: unknown argument '{s}'\n", .{arg});
            }
        }
        try feature.run(io, allocator, name, api or isApiProject(io));
    } else if (std.mem.eql(u8, subcommand, "auth")) {
        var provider: []const u8 = "local";
        var api = false;
        while (args.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "--provider=")) {
                provider = arg["--provider=".len..];
            } else if (std.mem.eql(u8, arg, "--api")) {
                api = true;
            } else {
                std.debug.print("warning: unknown argument '{s}'\n", .{arg});
            }
        }
        try auth.run(io, allocator, provider, api or isApiProject(io));
    } else {
        std.debug.print("error: unknown generate subcommand '{s}'\n", .{subcommand});
        std.debug.print("Usage: spider generate <subcommand>\n", .{});
        std.debug.print("Available subcommands:\n", .{});
        std.debug.print("  feature <name> [--api]    Generate a new feature (--api for REST API)\n", .{});
        std.debug.print("  auth [--provider=keycloak] [--api]  Login with the app's own users (--provider=keycloak for Keycloak)\n", .{});
    }
}

/// A project made with `spider new --api` has no shared templates
/// (in either folder): what it generates is JSON, without `--api`.
fn isApiProject(io: std.Io) bool {
    const root = @import("fs_utils.zig").findProjectRoot(io) catch return false;
    const folders = [_][]const u8{ "src/shared/templates", "src/shared/layouts" };
    for (folders) |folder| if (root.access(io, folder, .{})) |_| return false else |_| {};
    return true;
}
