//! Internal: the index of template files on disk (name -> path), built by
//! walking the views directory. The server builds it when templates are
//! read from disk; `Ctx.view()` looks names up in it.

const std = @import("std");
const paths = @import("../internal/paths.zig");
const template_name = @import("template_name.zig");

pub const TemplateEntry = struct {
    name: []const u8,
    path: []const u8,
};

pub const ViewsIndex = struct {
    entries: []TemplateEntry,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ViewsIndex) void {
        for (self.entries) |entry| {
            self.allocator.free(entry.name);
            self.allocator.free(entry.path);
        }
        self.allocator.free(self.entries);
    }

    pub fn get(self: *const ViewsIndex, name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const normalized = template_name.normalized(&buf, name) orelse return null;
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, normalized)) {
                return entry.path;
            }
        }
        return null;
    }
};

pub fn buildIndex(
    io: std.Io,
    allocator: std.mem.Allocator,
    root_dir: []const u8,
) !ViewsIndex {
    var entries: std.ArrayList(TemplateEntry) = .empty;
    errdefer {
        for (entries.items) |e| {
            allocator.free(e.name);
            allocator.free(e.path);
        }
        entries.deinit(allocator);
    }

    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, root_dir, .{ .iterate = true }) catch {
        std.debug.print(
            "[spider] WARNING: views_dir \"{s}\" not found.\n" ++
                "[spider]          Templates will not load in runtime mode.\n" ++
                "[spider]          Check your spider.config.zig -> views_dir setting.\n",
            .{root_dir},
        );
        return ViewsIndex{ .entries = &.{}, .allocator = allocator };
    };
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var template_count: usize = 0;
    // Old names, after every template: one never hides a template's own.
    var aliases: std.ArrayList(TemplateEntry) = .empty;
    defer aliases.deinit(allocator);

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".html") and
            !std.mem.endsWith(u8, entry.path, ".md")) continue;

        // Names use '/' on every system (the walk gives '\' on Windows).
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = paths.slashPath(entry.path, std.fs.path.sep, &rel_buf);
        var buffers: template_name.Buffers = .{};
        const names = template_name.fromPath(rel, &buffers) catch continue;
        if (names.primary.len == 0) continue;

        const full_path = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}",
            .{ root_dir, entry.path },
        );

        try entries.append(allocator, .{
            .name = try allocator.dupe(u8, names.primary),
            .path = full_path,
        });
        template_count += 1;

        if (names.alias) |alias| {
            const alias_path = try allocator.dupe(u8, full_path);
            try aliases.append(allocator, .{
                .name = try allocator.dupe(u8, alias),
                .path = alias_path,
            });
        }
    }
    for (aliases.items) |alias| {
        if (hasName(entries.items, alias.name)) {
            allocator.free(alias.name);
            allocator.free(alias.path);
        } else try entries.append(allocator, alias);
    }

    if (template_count == 0) {
        std.debug.print(
            "[spider] WARNING: No templates found in \"{s}\".\n" ++
                "[spider]          Make sure your .html/.md files are inside views_dir.\n" ++
                "[spider]          Check your spider.config.zig -> views_dir setting.\n",
            .{root_dir},
        );
    } else {
        std.debug.print(
            "[spider] runtime templates: {d} loaded from \"{s}\"\n",
            .{ template_count, root_dir },
        );
    }

    return ViewsIndex{
        .entries = try entries.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

fn hasName(entries: []const TemplateEntry, name: []const u8) bool {
    for (entries) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
    return false;
}

test "buildIndex: a layout and a component are found in any folder, and an old name never hides a template" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{
        "shared/layouts/base.html",
        "shared/components/Button.html",
        "components_Button.html",
        "features/home/views/index.html",
    }) |path| {
        if (std.fs.path.dirname(path)) |dir| try tmp.dir.createDirPath(t.io, dir);
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = path });
    }
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];
    var index = try buildIndex(t.io, t.allocator, root);
    defer index.deinit();

    try t.expectStringEndsWith(index.get("base").?, "/shared/layouts/base.html");
    try t.expectStringEndsWith(index.get("shared/layouts/base").?, "/shared/layouts/base.html");
    try t.expectStringEndsWith(index.get("Button").?, "/shared/components/Button.html");
    try t.expectStringEndsWith(index.get("components_Button").?, "/components_Button.html");
    try t.expectStringEndsWith(index.get("home/index").?, "/features/home/views/index.html");
}

test "a template under Windows separators gets the same name as under '/'" {
    var path_buf: [256]u8 = undefined;
    const path = paths.slashPath("features\\home\\views\\index.html", '\\', &path_buf);
    var buffers: template_name.Buffers = .{};
    const names = try template_name.fromPath(path, &buffers);
    try std.testing.expectEqualStrings("home_index", names.primary);
}
