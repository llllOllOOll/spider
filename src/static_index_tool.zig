//! Internal: build-time tool behind `spider.addStatic`. It lists every file
//! under the app's static directory when the app builds (so a file another
//! step made, a compiled stylesheet, is there) and writes the module that
//! embeds them (static_index.zig).
//!
//! Usage: spider-static-index <dir> <out.zig> <dir name in the config>

const std = @import("std");
const static_index = @import("static_index.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    defer it.deinit();
    _ = it.next();
    const dir_path = it.next() orelse return usage();
    const out_path = it.next() orelse return usage();
    const dir_name = it.next() orelse return usage();

    var paths: std.ArrayList([]const u8) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) try paths.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var out: std.Io.Writer.Allocating = .init(arena);
    try static_index.writeIndex(&out.writer, dir_name, paths.items);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out.written() });
}

fn usage() void {
    std.debug.print("usage: spider-static-index <dir> <out.zig> <dir name>\n", .{});
    std.process.exit(2);
}
