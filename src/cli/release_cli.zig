//! The CLI of a project's own release: in a project pinned to another
//! Spider release, `spider` installs that release's CLI once, into a cache
//! folder, and runs it with the same arguments, so each project keeps the
//! CLI of its version and nobody has to move. On Linux and macOS it takes
//! this process's place; on Windows it runs as a child, whose exit code
//! this process ends with.

const std = @import("std");
const builtin = @import("builtin");
const project_version = @import("project_version.zig");
const self_update = @import("self_update.zig");
const update = @import("update.zig");
const fs_utils = @import("fs_utils.zig");

const is_windows = builtin.os.tag == .windows;

/// Runs the CLI of the project's release, when the project around the
/// current directory is pinned to a release other than `version`. Does not
/// return when it runs it. Returns, and the caller warns, when the project
/// is on a branch, a commit or a local path, when that CLI cannot be
/// installed, with SPIDER_DISPATCH=0, or inside a CLI it started.
pub fn dispatch(io: std.Io, allocator: std.mem.Allocator, env: *std.process.Environ.Map, version: []const u8, args: []const []const u8) void {
    if (env.get("SPIDER_DISPATCHED") != null) return;
    if (env.get("SPIDER_DISPATCH")) |v| if (std.mem.eql(u8, v, "0")) return;
    const v = projectRelease(io, allocator) orelse return;
    if (std.mem.eql(u8, v, version)) return;
    const place = Place.of(allocator, env, v) orelse return;
    if (!fileExists(io, place.exe)) {
        std.debug.print("note: this project uses Spider v{s}; installing its spider CLI into {s} (once; SPIDER_DISPATCH=0 turns this off)\n", .{ v, place.dir });
        installRelease(io, allocator, v, place.dir);
        if (!fileExists(io, place.exe)) {
            std.debug.print("note: could not install the spider CLI v{s}; using this one (v{s})\n", .{ v, version });
            return;
        }
    }
    env.put("SPIDER_DISPATCHED", "1") catch return;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(allocator, place.exe) catch return;
    argv.appendSlice(allocator, args) catch return;
    const err = run(io, argv.items, env);
    std.debug.print("note: could not run {s} ({s}); using this spider (v{s})\n", .{ place.exe, @errorName(err), version });
}

/// The release (`X.Y.Z`) the project around the current directory pins, or
/// null. Digits and dots only: safe in the install command.
fn projectRelease(io: std.Io, allocator: std.mem.Allocator) ?[]const u8 {
    const root = fs_utils.findProjectRoot(io) catch return null;
    const zon = root.readFileAlloc(io, "build.zig.zon", allocator, .limited(64 * 1024)) catch return null;
    const v = switch (project_version.pinOf(zon) orelse return null) {
        .release => |r| r,
        else => return null,
    };
    const target = update.parseTarget(&.{v}) catch return null;
    return if (target == .version) v else null;
}

/// Where the CLI of release `v` is kept: `%LOCALAPPDATA%\spider\cli\<v>`
/// on Windows, `$XDG_CACHE_HOME/spider/cli/<v>` or
/// `~/.cache/spider/cli/<v>` elsewhere.
const Place = struct {
    dir: []const u8,
    exe: []const u8,

    fn of(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, v: []const u8) ?Place {
        return at(allocator, is_windows, .{
            .local_app_data = env.get("LOCALAPPDATA"),
            .xdg_cache_home = env.get("XDG_CACHE_HOME"),
            .home = env.get("HOME"),
        }, v);
    }

    const Vars = struct {
        local_app_data: ?[]const u8 = null,
        xdg_cache_home: ?[]const u8 = null,
        home: ?[]const u8 = null,
    };

    /// Null when the variables give no folder, or when the folder has a
    /// quote (it goes between quotes in the install command).
    fn at(allocator: std.mem.Allocator, windows: bool, vars: Vars, v: []const u8) ?Place {
        const dir = if (windows)
            std.fmt.allocPrint(allocator, "{s}\\spider\\cli\\{s}", .{ vars.local_app_data orelse return null, v }) catch return null
        else if (vars.xdg_cache_home) |x|
            std.fmt.allocPrint(allocator, "{s}/spider/cli/{s}", .{ x, v }) catch return null
        else
            std.fmt.allocPrint(allocator, "{s}/.cache/spider/cli/{s}", .{ vars.home orelse return null, v }) catch return null;
        if (std.mem.indexOfScalar(u8, dir, '\'') != null) return null;
        const exe = std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, if (windows) "\\spider.exe" else "/spider" }) catch return null;
        return .{ .dir = dir, .exe = exe };
    }
};

/// Installs the CLI of release `v` into `dir` with the install script,
/// quietly. It is never added to PATH: only this dispatch runs it.
fn installRelease(io: std.Io, allocator: std.mem.Allocator, v: []const u8, dir: []const u8) void {
    const cmd = installCommand(allocator, is_windows, v, dir) catch return;
    const argv: []const []const u8 = if (is_windows) &.{ "powershell", "-NoProfile", "-Command", cmd } else &.{ "sh", "-c", cmd };
    var child = std.process.spawn(io, .{ .argv = argv }) catch return;
    _ = child.wait(io) catch return;
}

/// The install command for release `v` into `dir` (no quote in it: see
/// Place.at), for PowerShell on Windows and sh elsewhere.
fn installCommand(allocator: std.mem.Allocator, windows: bool, v: []const u8, dir: []const u8) ![]u8 {
    return if (windows)
        std.fmt.allocPrint(allocator, "{s} -Version {s} -InstallDir '{s}' -NoPath *> $null", .{ self_update.install_windows, v, dir })
    else
        std.fmt.allocPrint(allocator, "{s} -s -- --version {s} --install-dir '{s}' >/dev/null", .{ self_update.install, v, dir });
}

/// Runs `argv` with `env`: in this process's place on Linux and macOS; as a
/// child on Windows (which has no exec), ending this process with its exit
/// code. Returns only the error that kept it from running.
fn run(io: std.Io, argv: []const []const u8, env: *const std.process.Environ.Map) anyerror {
    if (!is_windows) return std.process.replace(io, .{ .argv = argv, .environ_map = env });
    var child = std.process.spawn(io, .{ .argv = argv, .environ_map = env }) catch |err| return err;
    const term = child.wait(io) catch |err| return err;
    std.process.exit(switch (term) {
        .exited => |code| code,
        else => 1,
    });
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

const t = std.testing;

test "Place: the cache folder of a release's CLI on each system" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const win = Place.at(a, true, .{ .local_app_data = "C:\\Users\\ana\\AppData\\Local" }, "0.12.1").?;
    try t.expectEqualStrings("C:\\Users\\ana\\AppData\\Local\\spider\\cli\\0.12.1", win.dir);
    try t.expectEqualStrings("C:\\Users\\ana\\AppData\\Local\\spider\\cli\\0.12.1\\spider.exe", win.exe);
    try t.expect(Place.at(a, true, .{ .home = "C:\\Users\\ana" }, "0.12.1") == null);

    const xdg = Place.at(a, false, .{ .xdg_cache_home = "/c", .home = "/home/ana" }, "0.12.1").?;
    try t.expectEqualStrings("/c/spider/cli/0.12.1/spider", xdg.exe);
    const home = Place.at(a, false, .{ .home = "/home/ana" }, "0.12.1").?;
    try t.expectEqualStrings("/home/ana/.cache/spider/cli/0.12.1", home.dir);
    try t.expect(Place.at(a, false, .{ .home = "/home/o'neil" }, "0.12.1") == null);
}

test "installCommand: the release's CLI goes into its folder and never into PATH" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ps = try installCommand(arena.allocator(), true, "0.12.1", "C:\\x\\spider\\cli\\0.12.1");
    try t.expect(std.mem.indexOf(u8, ps, "install.ps1") != null);
    try t.expect(std.mem.endsWith(u8, ps, " -Version 0.12.1 -InstallDir 'C:\\x\\spider\\cli\\0.12.1' -NoPath *> $null"));
    const sh = try installCommand(arena.allocator(), false, "0.12.1", "/c/spider/cli/0.12.1");
    try t.expect(std.mem.endsWith(u8, sh, " -s -- --version 0.12.1 --install-dir '/c/spider/cli/0.12.1' >/dev/null"));
}
