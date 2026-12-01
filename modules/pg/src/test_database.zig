//! The database the tests of an app run on (`spider.pg.resetTestDatabase`).
const std = @import("std");
const pg_lib = @import("pg");
const env = @import("spider").env;

/// Drops the database `PG_DB` names and creates it again, empty, for the
/// tests of an app. build.zig sets `PG_DB` for them; server, user and
/// password are the ones `init` reads (`PG_HOST`, `PG_PORT`, `PG_USER`,
/// `PG_PASSWORD`), and the user must be allowed to create databases.
///
/// ```zig
/// fn run(init: std.process.Init) !void {
///     try spider.pg.resetTestDatabase(init.gpa, init.io);
///     try main(init);
/// }
/// ```
///
/// It only drops what is plainly for tests: the name must end in `_test`, of
/// letters, digits and `_` (error.NotATestDatabase), on this machine
/// (error.TestDatabaseNotLocal). error.SkipZigTest when no server answers:
/// returned from `run`, the tests that need the app are skipped. error.PG,
/// with Postgres's message in the log, when the server refuses.
pub fn resetTestDatabase(allocator: std.mem.Allocator, io: std.Io) !void {
    const name = env.getOr("PG_DB", "");
    if (!isTestDatabase(name)) return error.NotATestDatabase;
    const host = env.getOr("PG_HOST", "localhost");
    if (!isLocal(host)) return error.TestDatabaseNotLocal;
    const port = env.getInt(u16, "PG_PORT", 5432);

    var conn = pg_lib.Conn.open(io, allocator, .{ .host = host, .port = port }) catch |err| {
        std.log.warn("pg: no server at {s}:{d} ({s}): the tests that need the app are skipped", .{ host, port, @errorName(err) });
        return error.SkipZigTest;
    };
    defer conn.deinit();
    conn.auth(.{
        .username = env.getOr("PG_USER", "spider"),
        .password = env.getOr("PG_PASSWORD", "spider"),
        .database = "postgres",
    }) catch |err| return refused(&conn, err);

    var buf: [max_name + 64]u8 = undefined;
    try execute(&conn, try std.fmt.bufPrint(&buf, "DROP DATABASE IF EXISTS \"{s}\" WITH (FORCE)", .{name}));
    try execute(&conn, try std.fmt.bufPrint(&buf, "CREATE DATABASE \"{s}\"", .{name}));
}

/// The longest name Postgres keeps whole.
const max_name = 63;

fn isTestDatabase(name: []const u8) bool {
    if (name.len > max_name or name.len == "_test".len or !std.mem.endsWith(u8, name, "_test")) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

fn isLocal(host: []const u8) bool {
    for ([_][]const u8{ "localhost", "127.0.0.1", "::1" }) |local| if (std.mem.eql(u8, host, local)) return true;
    return false;
}

fn execute(conn: *pg_lib.Conn, sql: []const u8) !void {
    _ = conn.exec(sql, .{}) catch |err| return refused(conn, err);
}

fn refused(conn: *pg_lib.Conn, err: anyerror) anyerror {
    if (conn.err) |problem| std.log.err("pg: test database: {s}", .{problem.message});
    return err;
}

test "resetTestDatabase: only a database that is plainly for tests, on this machine" {
    const long = @as([60]u8, @splat('x')) ++ "_test";
    try std.testing.expect(isTestDatabase("blog_test"));
    for ([_][]const u8{ "", "_test", "blog", "blog_development", "test", "blog_test_old", "a\"b_test", "my-app_test", long }) |name| {
        try std.testing.expect(!isTestDatabase(name));
    }
    try std.testing.expect(isLocal("localhost") and isLocal("127.0.0.1") and isLocal("::1"));
    try std.testing.expect(!isLocal("db.example.com") and !isLocal("10.0.0.5") and !isLocal(""));
}

test "resetTestDatabase: makes the database, and makes it again empty" {
    const c = struct {
        extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const before = try gpa.dupeSentinel(u8, env.getOr("PG_DB", ""), 0);
    defer gpa.free(before);
    _ = c.setenv("PG_DB", "spider_reset_test", 1);
    defer _ = c.setenv("PG_DB", before, 1);

    try resetTestDatabase(gpa, io);
    {
        var conn = try openForTest(gpa, io);
        defer conn.deinit();
        _ = try conn.exec("CREATE TABLE books (id int)", .{});
    }
    try resetTestDatabase(gpa, io);
    var conn = try openForTest(gpa, io);
    defer conn.deinit();
    _ = try conn.exec("CREATE TABLE books (id int)", .{});
}

fn openForTest(gpa: std.mem.Allocator, io: std.Io) !pg_lib.Conn {
    return pg_lib.Conn.openAndAuth(io, gpa, .{
        .host = env.getOr("PG_HOST", "localhost"),
        .port = env.getInt(u16, "PG_PORT", 5432),
    }, .{
        .username = env.getOr("PG_USER", "spider"),
        .password = env.getOr("PG_PASSWORD", "spider"),
        .database = env.getOr("PG_DB", ""),
    });
}
