const std = @import("std");
const fs_utils = @import("fs_utils.zig");
const modules_cmd = @import("modules_cmd.zig");

/// The number a new migration gets: the current second, or one more than
/// the highest number already in `src/core/db/migrations/` when that is not
/// greater. Two generators run in the same second used to give two
/// migrations the same number, and their order was then only the order of
/// a list in a source file.
pub fn generateTimestamp(io: std.Io, root_dir: std.Io.Dir) u64 {
    const now = std.Io.Clock.now(.real, io);
    const seconds: u64 = @intCast(@divFloor(now.nanoseconds, 1_000_000_000));
    return after(seconds, highestIn(io, root_dir));
}

fn after(now: u64, highest: u64) u64 {
    return if (now > highest) now else highest + 1;
}

/// The number a migration file name starts with ("1791667710_create_rooms.sql"
/// -> 1791667710), or null for a name that does not start with one.
fn numberOf(name: []const u8) ?u64 {
    const end = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    return std.fmt.parseInt(u64, name[0..end], 10) catch null;
}

fn highestIn(io: std.Io, root_dir: std.Io.Dir) u64 {
    var dir = root_dir.openDir(io, "src/core/db/migrations", .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var highest: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (numberOf(entry.name)) |n| highest = @max(highest, n);
    }
    return highest;
}

test "a new migration is numbered after every one there is" {
    try std.testing.expectEqual(@as(u64, 1791667710), after(1791667710, 0));
    try std.testing.expectEqual(@as(u64, 1791667710), after(1791667710, 1791551322));
    // The same second as the last one, or a clock that went back: one more.
    try std.testing.expectEqual(@as(u64, 1791667711), after(1791667710, 1791667710));
    try std.testing.expectEqual(@as(u64, 1791667716), after(1791667710, 1791667715));

    try std.testing.expectEqual(@as(?u64, 1791667710), numberOf("1791667710_create_rooms.sql"));
    try std.testing.expectEqual(@as(?u64, null), numberOf("README.md"));
    try std.testing.expectEqual(@as(?u64, null), numberOf("notes_about_things.sql"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try std.testing.expectEqual(@as(u64, 0), highestIn(io, tmp.dir)); // no migrations yet
    try tmp.dir.createDirPath(io, "src/core/db/migrations");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/core/db/migrations/1791667710_create_rooms.sql", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/core/db/migrations/1791551322_seed.sql", .data = "" });
    try std.testing.expectEqual(@as(u64, 1791667710), highestIn(io, tmp.dir));

    // Two generators in a row, whatever the clock says: two different numbers.
    const first = generateTimestamp(io, tmp.dir);
    var name_buf: [96]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buf, "src/core/db/migrations/{d}_create_a.sql", .{first}), .data = "" });
    const second = generateTimestamp(io, tmp.dir);
    try std.testing.expect(second > first);
}

/// Whether the project's build.zig builds its migrations into the binary
/// (spider.addMigrations): then every file of src/core/db/migrations/ is a
/// migration, and there is no list to keep.
pub fn projectEmbedsMigrations(io: std.Io, allocator: std.mem.Allocator, root_dir: std.Io.Dir) bool {
    const text = root_dir.readFileAlloc(io, "build.zig", allocator, .limited(8 * 1024 * 1024)) catch return false;
    defer allocator.free(text);
    return modules_cmd.mentionsAddMigrations(text);
}

/// Makes a new migration file (`<timestamp>_create_<plural>.sql`) part of the
/// app. Nothing to do when build.zig embeds the folder; otherwise its entry
/// in src/core/db/migrations.zig, exported by src/core/db/mod.zig and
/// src/core/mod.zig (created when missing).
pub fn registerMigration(io: std.Io, allocator: std.mem.Allocator, root_dir: std.Io.Dir, timestamp: u64, plural: []const u8, migrations_zig_tmpl: []const u8) !void {
    if (projectEmbedsMigrations(io, allocator, root_dir)) {
        std.debug.print("  (built into the binary by spider.addMigrations: no list to update)\n", .{});
        return;
    }
    try updateMigrationsZig(io, allocator, root_dir, timestamp, plural, migrations_zig_tmpl);
    std.debug.print("  update  src/core/db/migrations.zig\n", .{});

    const db_mod_content = root_dir.readFileAlloc(io, "src/core/db/mod.zig", allocator, .limited(256)) catch "";
    defer if (db_mod_content.len > 0) allocator.free(db_mod_content);
    if (db_mod_content.len == 0 or std.mem.indexOf(u8, db_mod_content, "pub const migrations") == null) {
        try fs_utils.writeFile(io, root_dir, "src/core/db/mod.zig", "pub const migrations = @import(\"migrations.zig\");\n");
        std.debug.print("  create  src/core/db/mod.zig\n", .{});
    }

    const core_mod_content = try root_dir.readFileAlloc(io, "src/core/mod.zig", allocator, .limited(4096));
    defer allocator.free(core_mod_content);
    if (std.mem.indexOf(u8, core_mod_content, "pub const db") == null) {
        const updated = try std.mem.concat(allocator, u8, &.{ "pub const db = @import(\"db/mod.zig\");\n\n", core_mod_content });
        defer allocator.free(updated);
        try fs_utils.writeFile(io, root_dir, "src/core/mod.zig", updated);
        std.debug.print("  update  src/core/mod.zig\n", .{});
    }
}

/// Where the next entry of the MIGRATIONS list goes: the start of the
/// line that closes it (`};`).
fn listEnd(text: []const u8) ?usize {
    const start = std.mem.indexOf(u8, text, "const MIGRATIONS = [_]Migration{") orelse return null;
    const close = std.mem.indexOfPos(u8, text, start, "\n};") orelse return null;
    return close + 1;
}

pub fn updateMigrationsZig(io: std.Io, allocator: std.mem.Allocator, root_dir: std.Io.Dir, timestamp: u64, plural: []const u8, migrations_zig_tmpl: []const u8) !void {
    const migrations_zig_path = "src/core/db/migrations.zig";

    const new_entry = try std.fmt.allocPrint(allocator, "    .{{\n" ++
        "        .version = \"{d}_create_{s}\",\n" ++
        "        .sql_file = @embedFile(\"./migrations/{d}_create_{s}.sql\"),\n" ++
        "    }},\n", .{ timestamp, plural, timestamp, plural });
    defer allocator.free(new_entry);

    const existing = root_dir.readFileAlloc(io, migrations_zig_path, allocator, .limited(64 * 1024)) catch "";
    defer if (existing.len > 0) allocator.free(existing);

    if (existing.len == 0) {
        const content = try std.mem.replaceOwned(u8, allocator, migrations_zig_tmpl, "{{entry}}", new_entry);
        defer allocator.free(content);
        try fs_utils.writeFile(io, root_dir, migrations_zig_path, content);
    } else {
        const pos = listEnd(existing) orelse {
            std.debug.print("warning: could not find MIGRATIONS closing in migrations.zig\n", .{});
            return;
        };
        const new_content = try std.mem.concat(allocator, u8, &.{
            existing[0..pos],
            new_entry,
            existing[pos..],
        });
        defer allocator.free(new_content);
        try fs_utils.writeFile(io, root_dir, migrations_zig_path, new_content);
    }
}

test "registerMigration: a project that embeds its migrations keeps no list" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "exe.root_module.addImport(\"migrations\", @import(\"spider\").addMigrations(b, spider_dep, \"src/core/db/migrations\"));\n" });
    try registerMigration(io, std.testing.allocator, tmp.dir, 1791667710, "rooms", "const MIGRATIONS = [_]Migration{\n    // {{entry}}\n};\n\nfn extractUpSection");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "src/core/db/migrations.zig", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "src/core/db/mod.zig", .{}));
}

test "registerMigration: a project with a list gets the entry, and db/mod.zig and core's export" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "const std = @import(\"std\");\n" });
    try tmp.dir.createDirPath(io, "src/core");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/core/mod.zig", .data = "pub const x = 1;\n" });
    try registerMigration(io, std.testing.allocator, tmp.dir, 1791667710, "rooms", "const MIGRATIONS = [_]Migration{\n    // {{entry}}\n};\n\nfn extractUpSection");
    const list = try tmp.dir.readFileAlloc(io, "src/core/db/migrations.zig", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"1791667710_create_rooms\"") != null);
    const core = try tmp.dir.readFileAlloc(io, "src/core/mod.zig", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(core);
    try std.testing.expect(std.mem.indexOf(u8, core, "pub const db = @import(\"db/mod.zig\");") != null);
}

test "registerMigration: the list that spider new writes gets each new entry" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "const std = @import(\"std\");\n" });
    try tmp.dir.createDirPath(io, "src/core/db");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/core/mod.zig", .data = "pub const db = @import(\"db/mod.zig\");\n" });
    inline for (.{ "templates/migrations.zig.sqlite.template", "templates/migrations.zig.pg.template" }) |path| {
        const tmpl = @embedFile(path);
        try tmp.dir.writeFile(io, .{ .sub_path = "src/core/db/migrations.zig", .data = tmpl });
        try registerMigration(io, std.testing.allocator, tmp.dir, 1791667710, "rooms", tmpl);
        try registerMigration(io, std.testing.allocator, tmp.dir, 1791667711, "books", tmpl);
        const list = try tmp.dir.readFileAlloc(io, "src/core/db/migrations.zig", std.testing.allocator, .limited(16 * 1024));
        defer std.testing.allocator.free(list);
        const rooms = std.mem.indexOf(u8, list, "\"1791667710_create_rooms\"").?;
        const books = std.mem.indexOf(u8, list, "\"1791667711_create_books\"").?;
        try std.testing.expect(rooms < books);
        // Both inside the list.
        try std.testing.expect(books < listEnd(list).?);
    }
}
