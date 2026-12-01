//! The database the tests of an app run on (`spider.sqlite.resetTestDatabase`).
const std = @import("std");
const env = @import("spider").env;

/// Deletes the database file `SQLITE_PATH` names, so that the tests of an
/// app start on an empty one. build.zig sets `SQLITE_PATH` for them.
///
/// ```zig
/// fn run(init: std.process.Init) !void {
///     try spider.sqlite.resetTestDatabase(init.gpa, init.io);
///     try main(init);
/// }
/// ```
///
/// It only deletes what is plainly for tests: a file named `test.sqlite` or
/// `<name>_test.sqlite` (or `.db`); any other is error.NotATestDatabase.
pub fn resetTestDatabase(allocator: std.mem.Allocator, io: std.Io) !void {
    try deleteDatabase(allocator, io, std.Io.Dir.cwd(), env.getOr("SQLITE_PATH", ""));
}

fn deleteDatabase(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    if (!isTestDatabase(path)) return error.NotATestDatabase;
    // SQLite keeps what it has not merged yet beside the file.
    for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
        const file = try std.mem.concat(allocator, u8, &.{ path, suffix });
        defer allocator.free(file);
        dir.deleteFile(io, file) catch |err| if (err != error.FileNotFound) return err;
    }
}

fn isTestDatabase(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    if (!std.mem.eql(u8, extension, ".sqlite") and !std.mem.eql(u8, extension, ".db")) return false;
    const stem = std.fs.path.stem(path);
    return std.mem.eql(u8, stem, "test") or std.mem.endsWith(u8, stem, "_test");
}

test "resetTestDatabase: only a file that is plainly for tests" {
    for ([_][]const u8{ ".zig-cache/test.sqlite", "blog_test.sqlite", "/tmp/blog_test.db" }) |path| {
        try std.testing.expect(isTestDatabase(path));
    }
    for ([_][]const u8{ "", "db.sqlite", ":memory:", "test", "latest.sqlite", "test/db.sqlite", "test.sqlite.bak" }) |path| {
        try std.testing.expect(!isTestDatabase(path));
    }
}

test "resetTestDatabase: the file and what SQLite keeps beside it; none there is fine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][]const u8{ "test.sqlite", "test.sqlite-wal", "test.sqlite-shm" };
    for (names) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    for (0..2) |_| try deleteDatabase(std.testing.allocator, io, tmp.dir, "test.sqlite");
    for (names) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, name, .{}));
}
