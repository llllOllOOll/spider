//! `spider fmt`: indents the app's templates (every `.html` under `src/`,
//! and `views/` in projects of before), as template_fmt.zig says. `--check`
//! only lists the files that would change; `--stdin` formats what it reads
//! and writes it out, for an editor to run on save.

const std = @import("std");
const template_fmt = @import("template_fmt.zig");

pub const Options = struct {
    check: bool = false,
    stdin: bool = false,
    /// Files or folders; none: `src` and `views`.
    paths: []const []const u8 = &.{},
};

pub const ParseError = error{ UnknownOption, StdinTakesNoPath };

/// `args` are the ones after `fmt`. `paths` points into `args`, kept in
/// `buf`.
pub fn parse(args: []const []const u8, buf: [][]const u8, bad: *[]const u8) ParseError!Options {
    var options: Options = .{};
    var n: usize = 0;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--check")) {
            options.check = true;
        } else if (std.mem.eql(u8, a, "--stdin")) {
            options.stdin = true;
        } else if (a.len > 0 and a[0] == '-') {
            bad.* = a;
            return error.UnknownOption;
        } else if (n < buf.len) {
            buf[n] = a;
            n += 1;
        }
    }
    if (options.stdin and n > 0) {
        bad.* = buf[0];
        return error.StdinTakesNoPath;
    }
    options.paths = buf[0..n];
    return options;
}

/// Exit status: 1 when `--check` found a file to change, else 0.
pub fn run(io: std.Io, gpa: std.mem.Allocator, options: Options) !u8 {
    if (options.stdin) return formatStdin(io, gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    var files: std.ArrayList([]const u8) = .empty;
    const roots: []const []const u8 = if (options.paths.len > 0) options.paths else &.{ "src", "views" };
    for (roots) |root| try collect(io, a, cwd, root, &files, options.paths.len > 0);

    var changed: usize = 0;
    for (files.items) |path| {
        const before = cwd.readFileAlloc(io, path, a, .limited(4 * 1024 * 1024)) catch |err| {
            std.debug.print("spider fmt: {s}: {s}\n", .{ path, @errorName(err) });
            continue;
        };
        const after = try template_fmt.format(a, before);
        if (std.mem.eql(u8, before, after)) continue;
        changed += 1;
        if (options.check) {
            std.debug.print("{s}\n", .{path});
        } else {
            try cwd.writeFile(io, .{ .sub_path = path, .data = after });
        }
    }
    if (options.check) {
        if (changed > 0) std.debug.print("{d} of {d} template(s) are not formatted: `spider fmt` formats them\n", .{ changed, files.items.len });
        return if (changed > 0) 1 else 0;
    }
    std.debug.print("formatted {d} of {d} template(s)\n", .{ changed, files.items.len });
    return 0;
}

/// The `.html` files at `root` (a file, or a folder walked whole). A root
/// that does not exist is an error only when it was named.
fn collect(io: std.Io, a: std.mem.Allocator, cwd: std.Io.Dir, root: []const u8, files: *std.ArrayList([]const u8), named: bool) !void {
    var dir = cwd.openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return files.append(a, root),
        error.FileNotFound => {
            if (named) std.debug.print("spider fmt: {s}: not found\n", .{root});
            return;
        },
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".html")) continue;
        try files.append(a, try std.fs.path.join(a, &.{ root, entry.path }));
    }
}

fn formatStdin(io: std.Io, gpa: std.mem.Allocator) !u8 {
    var in_buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &in_buf);
    const src = try reader.interface.allocRemaining(gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(src);
    const formatted = try template_fmt.format(gpa, src);
    defer gpa.free(formatted);
    var out_buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &out_buf);
    try writer.interface.writeAll(formatted);
    try writer.interface.flush();
    return 0;
}

test "parse: --check, --stdin and paths" {
    var buf: [4][]const u8 = undefined;
    var bad: []const u8 = "";
    const o = try parse(&.{ "--check", "src/features" }, &buf, &bad);
    try std.testing.expect(o.check and !o.stdin);
    try std.testing.expectEqualStrings("src/features", o.paths[0]);
    try std.testing.expect((try parse(&.{"--stdin"}, &buf, &bad)).stdin);
    try std.testing.expectError(error.UnknownOption, parse(&.{"--write"}, &buf, &bad));
    try std.testing.expectEqualStrings("--write", bad);
    try std.testing.expectError(error.StdinTakesNoPath, parse(&.{ "--stdin", "a.html" }, &buf, &bad));
}
