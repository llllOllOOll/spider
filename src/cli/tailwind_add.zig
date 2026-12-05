//! `spider add tailwind`: Tailwind in an app made without it (`spider new
//! --minimal`). What `spider new` writes for every other app:
//!
//!   src/styles.css      `@import "tailwindcss";`
//!   build.zig           bin/tailwindcss turns it into public/css/app.css, on
//!                       every build and on a save under `spider dev`
//!   the <head>          `<link rel="stylesheet" href="{ asset_url("/css/app.css") }">`
//!                       in the layouts, or in each whole page without one
//!   .gitignore          bin/ and public/css/, which builds write
//!
//! and bin/tailwindcss itself (the standalone binary: no Node). The build
//! is the one file it cannot always change: when its `devStep` line is not
//! the one `spider new` writes, nothing is changed and the lines to add are
//! printed.

const std = @import("std");
const fs_utils = @import("fs_utils.zig");
const install = @import("install.zig");

const stylesheet = "src/styles.css";
const styles = "@import \"tailwindcss\";\n";
const link = "<link rel=\"stylesheet\" href=\"{ asset_url(\"/css/app.css\") }\">";
const ignored = [_][]const u8{ "bin/", "public/css/" };

/// Where `spider new` writes the <head>.
const layouts = [_][]const u8{
    "src/shared/components/Head.html",
    "src/shared/layouts/app.html",
    "src/shared/layouts/layout.html",
    "src/shared/templates/app.html",
    "src/shared/templates/layout.html",
};

pub fn run(io: std.Io, gpa: std.mem.Allocator) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = fs_utils.findProjectRoot(io) catch {
        std.debug.print("error: not inside a Spider app (no build.zig.zon here or above)\n", .{});
        return 2;
    };

    const build_zig = try root.readFileAlloc(io, "build.zig", arena, .limited(1024 * 1024));
    if (std.mem.indexOf(u8, build_zig, "tailwindcss") != null) {
        std.debug.print("This app already has Tailwind: its build.zig runs bin/tailwindcss.\n", .{});
        return 0;
    }
    const pages = try pagesWithHead(io, arena, root);
    if (pages.len == 0) {
        std.debug.print("error: no template with a <head> (a layout, or a whole page): nowhere to link the stylesheet\n", .{});
        return 2;
    }
    const new_build = (try withTailwindBuild(arena, build_zig)) orelse {
        std.debug.print(
            \\error: build.zig has no `devStep(...)` line as `spider new` writes it; nothing was changed.
            \\Add Tailwind to it by hand, before that line:
            \\
            \\{s}
            \\and give devStep `.assets = &.{{"public/css/app.css"}}`, then `dev.step.dependOn(&css.step);`.
            \\
        , .{try buildLines(arena, "spider_build", &.{"src"}, "    ")});
        return 1;
    };

    try fs_utils.writeFile(io, root, "build.zig", new_build);
    say("update", "build.zig (bin/tailwindcss: src/styles.css -> public/css/app.css)");
    if (root.access(io, stylesheet, .{})) |_| {} else |_| {
        try fs_utils.writeFile(io, root, stylesheet, styles);
        say("create", stylesheet);
    }
    for (pages) |page| {
        const updated = (try withStylesheet(arena, page.text)) orelse continue;
        try fs_utils.writeFile(io, root, page.path, updated);
        say("update", try std.fmt.allocPrint(arena, "{s} (<link> to the stylesheet)", .{page.path}));
    }
    const gitignore = root.readFileAlloc(io, ".gitignore", arena, .limited(64 * 1024)) catch "";
    if (try withIgnored(arena, gitignore)) |updated| {
        try fs_utils.writeFile(io, root, ".gitignore", updated);
        say("update", ".gitignore (bin/, public/css/)");
    }
    try install.downloadTailwind(io, arena, root);

    std.debug.print(
        \\
        \\Tailwind added. Write its classes in the templates (class="text-lg font-bold");
        \\`spider dev` builds public/css/app.css with the ones they use.
        \\
    , .{});
    return 0;
}

fn say(verb: []const u8, what: []const u8) void {
    std.debug.print("  {s}  {s}\n", .{ verb, what });
}

const Page = struct { path: []const u8, text: []const u8 };

/// The layouts, or, in an app without one, every template that is a whole
/// page (it has its own <head>).
fn pagesWithHead(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir) ![]const Page {
    var out: std.ArrayList(Page) = .empty;
    for (layouts) |path| {
        const text = root.readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch continue;
        if (std.mem.indexOf(u8, text, "</head>") != null) try out.append(arena, .{ .path = path, .text = text });
    }
    if (out.items.len > 0) return out.items;
    for ([_][]const u8{ "src", "views" }) |folder| {
        var dir = root.openDir(io, folder, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(arena);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".html")) continue;
            const path = try std.fs.path.join(arena, &.{ folder, entry.path });
            const text = root.readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch continue;
            if (std.mem.indexOf(u8, text, "</head>") != null) try out.append(arena, .{ .path = path, .text = text });
        }
    }
    return out.items;
}

/// `build_zig` with the Tailwind step before its `devStep` line, and that
/// line given the stylesheet; null when the line is not one `spider new`
/// writes (`_ = <import>.devStep(..., .{ .templates = "<dir>" });`).
pub fn withTailwindBuild(arena: std.mem.Allocator, build_zig: []const u8) !?[]u8 {
    const call = std.mem.indexOf(u8, build_zig, ".devStep(") orelse return null;
    const line_start = if (std.mem.lastIndexOfScalar(u8, build_zig[0..call], '\n')) |nl| nl + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, build_zig, call, '\n') orelse return null;
    const line = build_zig[line_start..line_end];

    const prefix = "    _ = ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const import_name = line[prefix.len .. call - line_start];
    const templates_key = ".{ .templates = \"";
    const key_at = std.mem.indexOf(u8, line, templates_key) orelse return null;
    const dir_start = key_at + templates_key.len;
    const dir_end = std.mem.indexOfScalarPos(u8, line, dir_start, '"') orelse return null;
    const dir = line[dir_start..dir_end];
    if (!std.mem.endsWith(u8, line, "\" });")) return null;

    // The comment over the devStep line stays with it.
    var insert_at = line_start;
    const before = build_zig[0..line_start];
    if (std.mem.lastIndexOfScalar(u8, before[0..before.len -| 1], '\n')) |nl| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, before[nl + 1 ..], " "), "//")) insert_at = nl + 1;
    }
    const watched: []const []const u8 = if (std.mem.eql(u8, dir, "src")) &.{"src"} else &.{ "src", dir };
    const new_line = try std.fmt.allocPrint(arena, "    const dev = {s}.devStep{s}.{{ .assets = &.{{\"public/css/app.css\"}}, .templates = \"{s}\" }});\n    dev.step.dependOn(&css.step);", .{
        import_name,
        line[call - line_start + ".devStep".len .. key_at],
        dir,
    });
    return try std.mem.concat(arena, u8, &.{
        build_zig[0..insert_at],
        try buildLines(arena, import_name, watched, "    "),
        "\n",
        build_zig[insert_at..line_start],
        new_line,
        build_zig[line_end..],
    });
}

/// The Tailwind step of build.zig, each line after `indent`.
fn buildLines(arena: std.mem.Allocator, import_name: []const u8, watched: []const []const u8, indent: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}// Tailwind: src/styles.css, with the classes the templates use, into\n", .{indent});
    try out.print(arena, "{s}// public/css/app.css (bin/tailwindcss: `spider install` downloads it).\n", .{indent});
    try out.print(arena, "{s}const css = b.addSystemCommand(&.{{ \"./bin/tailwindcss\", \"-i\", \"src/styles.css\", \"-o\", \"public/css/app.css\", \"--minify\" }});\n", .{indent});
    for (watched) |dir| try out.print(arena, "{s}{s}.watchSources(b, css, \"{s}\", &.{{ \".css\", \".html\" }});\n", .{ indent, import_name, dir });
    try out.print(arena, "{s}b.getInstallStep().dependOn(&css.step);\n", .{indent});
    return out.items;
}

/// `page` with the <link> to the stylesheet last in its <head>; null when it
/// links it already, or has no </head>.
pub fn withStylesheet(arena: std.mem.Allocator, page: []const u8) !?[]u8 {
    if (std.mem.indexOf(u8, page, "/css/app.css") != null) return null;
    const head_end = std.mem.indexOf(u8, page, "</head>") orelse return null;
    const line_start = if (std.mem.lastIndexOfScalar(u8, page[0..head_end], '\n')) |nl| nl + 1 else 0;
    const indent = page[line_start..head_end];
    if (std.mem.trim(u8, indent, " \t").len != 0) {
        // `...</head>` after other text on its line: the link goes right before it.
        return try std.mem.concat(arena, u8, &.{ page[0..head_end], link, page[head_end..] });
    }
    return try std.mem.concat(arena, u8, &.{ page[0..line_start], indent, "    ", link, "\n", page[line_start..] });
}

/// `gitignore` with bin/ and public/css/; null when it has both.
pub fn withIgnored(arena: std.mem.Allocator, gitignore: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, gitignore);
    var added = false;
    for (ignored) |entry| {
        var lines = std.mem.splitScalar(u8, gitignore, '\n');
        const present = while (lines.next()) |l| {
            if (std.mem.eql(u8, std.mem.trim(u8, l, " \r"), entry)) break true;
        } else false;
        if (present) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
        try out.print(arena, "{s}\n", .{entry});
        added = true;
    }
    return if (added) out.items else null;
}

const t = std.testing;

test "withTailwindBuild: the minimal build.zig gets the step and the stylesheet in devStep" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const before =
        \\    b.step("run", "Run the app").dependOn(&run.step);
        \\
        \\    // `spider dev`: rebuild on save and reload the browser.
        \\    _ = spider_build.devStep(b, spider_dep.artifact("spider-dev-notify"), exe, .{ .templates = "src" });
        \\}
        \\
    ;
    const after = (try withTailwindBuild(arena.allocator(), before)).?;
    try t.expectEqualStrings(
        \\    b.step("run", "Run the app").dependOn(&run.step);
        \\
        \\    // Tailwind: src/styles.css, with the classes the templates use, into
        \\    // public/css/app.css (bin/tailwindcss: `spider install` downloads it).
        \\    const css = b.addSystemCommand(&.{ "./bin/tailwindcss", "-i", "src/styles.css", "-o", "public/css/app.css", "--minify" });
        \\    spider_build.watchSources(b, css, "src", &.{ ".css", ".html" });
        \\    b.getInstallStep().dependOn(&css.step);
        \\
        \\    // `spider dev`: rebuild on save and reload the browser.
        \\    const dev = spider_build.devStep(b, spider_dep.artifact("spider-dev-notify"), exe, .{ .assets = &.{"public/css/app.css"}, .templates = "src" });
        \\    dev.step.dependOn(&css.step);
        \\}
        \\
    , after);
}

test "withTailwindBuild: templates in views/ are watched too; another devStep line is left alone" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const views = (try withTailwindBuild(arena.allocator(), "    _ = spider_build.devStep(b, d, exe, .{ .templates = \"views\" });\n}\n")).?;
    try t.expect(std.mem.indexOf(u8, views, "watchSources(b, css, \"views\"") != null);
    try t.expect(std.mem.indexOf(u8, views, ".templates = \"views\" });\n    dev.step.dependOn(&css.step);") != null);
    try t.expect(try withTailwindBuild(arena.allocator(), "    const dev = x.devStep(b, d, exe, .{\n        .assets = &.{},\n    });\n") == null);
    try t.expect(try withTailwindBuild(arena.allocator(), "pub fn build() void {}\n") == null);
}

test "withStylesheet: last in the <head>, at its indentation; once" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const page = "<html>\n<head>\n    <title>x</title>\n</head>\n<body></body>\n</html>\n";
    const linked = (try withStylesheet(arena.allocator(), page)).?;
    try t.expectEqualStrings("<html>\n<head>\n    <title>x</title>\n    <link rel=\"stylesheet\" href=\"{ asset_url(\"/css/app.css\") }\">\n</head>\n<body></body>\n</html>\n", linked);
    try t.expect(try withStylesheet(arena.allocator(), linked) == null);
    try t.expect(try withStylesheet(arena.allocator(), "<p>no head</p>") == null);
}

test "withIgnored: bin/ and public/css/ once" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const updated = (try withIgnored(arena.allocator(), "zig-out/\n.env")).?;
    try t.expectEqualStrings("zig-out/\n.env\nbin/\npublic/css/\n", updated);
    try t.expect(try withIgnored(arena.allocator(), updated) == null);
}
