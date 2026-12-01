//! `ui.lock`: what `spider ui add` wrote in an app, one file per line with the
//! SHA-256 of what was written. It tells a file of the app's own from one that
//! was added, one that was edited since, and one Spider has a newer version of.

const std = @import("std");
const checksums = @import("checksums.zig");

pub const path = "ui.lock";

const header =
    \\# What `spider ui add` wrote, and the SHA-256 of each file. Commit it.
    \\
;

pub const Lock = struct {
    arena: std.mem.Allocator,
    hashes: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn parse(arena: std.mem.Allocator, text: []const u8) !Lock {
        var lock: Lock = .{ .arena = arena };
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \r");
            const file = words.next() orelse continue;
            const hash = words.next() orelse continue;
            try lock.hashes.put(arena, file, hash);
        }
        return lock;
    }

    /// Whether `content` is what was written to `file`.
    pub fn matches(lock: Lock, file: []const u8, content: []const u8) bool {
        const hash = lock.hashes.get(file) orelse return false;
        return std.mem.eql(u8, hash, &checksums.hexOf(content));
    }

    pub fn has(lock: Lock, file: []const u8) bool {
        return lock.hashes.contains(file);
    }

    pub fn set(lock: *Lock, file: []const u8, content: []const u8) !void {
        try lock.hashes.put(lock.arena, file, try lock.arena.dupe(u8, &checksums.hexOf(content)));
    }

    pub fn remove(lock: *Lock, file: []const u8) void {
        _ = lock.hashes.orderedRemove(file);
    }

    /// The file's text, sorted by path so that it changes little.
    pub fn render(lock: *Lock) ![]const u8 {
        const files = lock.hashes.keys();
        const sorted = try lock.arena.dupe([]const u8, files);
        std.mem.sort([]const u8, sorted, {}, lessThan);

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(lock.arena, header);
        for (sorted) |file| try out.print(lock.arena, "{s} {s}\n", .{ file, lock.hashes.get(file).? });
        return out.items;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const t = std.testing;

test "a file that was added, one that was edited, and one that was not" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var lock = try Lock.parse(arena.allocator(), "");
    try lock.set("b.html", "two");
    try lock.set("a.html", "one");

    const read = try Lock.parse(arena.allocator(), try lock.render());

    try t.expect(read.matches("a.html", "one"));
    try t.expect(read.has("b.html") and !read.matches("b.html", "edited"));
    try t.expect(!read.has("c.html") and !read.matches("c.html", "one"));
}

test "text: sorted, and the same after it is read back" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var lock = try Lock.parse(arena.allocator(), "");
    try lock.set("b.html", "two");
    try lock.set("a.html", "one");
    const text = try lock.render();

    try t.expect(std.mem.indexOf(u8, text, "a.html").? < std.mem.indexOf(u8, text, "b.html").?);
    var again = try Lock.parse(arena.allocator(), text);
    try t.expectEqualStrings(text, try again.render());
    again.remove("a.html");
    try t.expect(!again.has("a.html"));
}
