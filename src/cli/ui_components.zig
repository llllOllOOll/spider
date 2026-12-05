//! `spider ui list`, `add` and `remove`: components copied into the app, which
//! owns them from then on.

const std = @import("std");
const fs_utils = @import("fs_utils.zig");
const htmx = @import("htmx.zig");
const registry = @import("ui_registry.zig");
const ui_catalog = @import("ui_catalog.zig");
const ui_lock = @import("ui_lock.zig");
const Component = registry.Component;
const File = registry.File;

/// The app the command runs in.
pub const App = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    root: std.Io.Dir,
    lock: ui_lock.Lock,
    htmx_version: htmx.Version,
    /// What the paths are shown under: the folder of a new app.
    shown_under: []const u8 = "",

    pub fn open(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir) !App {
        const lock_text = root.readFileAlloc(io, ui_lock.path, arena, .limited(1024 * 1024)) catch "";
        return .{
            .io = io,
            .arena = arena,
            .root = root,
            .lock = try ui_lock.Lock.parse(arena, lock_text),
            .htmx_version = htmx.ofProject(io, arena, root),
        };
    }

    pub fn read(app: App, path: []const u8) ?[]const u8 {
        return app.root.readFileAlloc(app.io, path, app.arena, .limited(4 * 1024 * 1024)) catch null;
    }

    pub fn write(app: App, path: []const u8, content: []const u8) !void {
        try fs_utils.writeFile(app.io, app.root, path, content);
    }

    /// The file as it is written in this app.
    fn contentOf(app: App, file: File) ![]const u8 {
        if (!std.mem.endsWith(u8, file.path, ".html")) return file.content;
        return htmx.view(app.arena, file.content, app.htmx_version);
    }

    /// Every template of the app.
    pub fn templates(app: App) ![]const Template {
        var out: std.ArrayList(Template) = .empty;
        var src = app.root.openDir(app.io, "src", .{ .iterate = true }) catch return &.{};
        defer src.close(app.io);
        var walker = try src.walk(app.arena);
        while (try walker.next(app.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".html")) continue;
            // '/' on every system, as the registry writes them.
            const path = try std.fmt.allocPrint(app.arena, "src/{s}", .{entry.path});
            std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            try out.append(app.arena, .{ .path = path, .text = app.read(path) orelse continue });
        }
        return out.items;
    }
};

pub const Template = struct { path: []const u8, text: []const u8 };

const State = struct {
    installed: bool = false,
    edited: bool = false,
    outdated: bool = false,
};

pub fn stateOf(app: App, component: Component) !State {
    var state: State = .{ .installed = true };
    for (component.files) |file| {
        const on_disk = app.read(file.path) orelse return .{};
        if (file.once) continue;
        if (!app.lock.has(file.path)) return .{};
        if (!app.lock.matches(file.path, on_disk)) state.edited = true;
        if (!app.lock.matches(file.path, try app.contentOf(file))) state.outdated = true;
    }
    return state;
}

pub fn list(app: App) !void {
    say("Components (copied into src/shared/components/; yours to edit):\n", .{});
    for (registry.components) |component| {
        const state = try stateOf(app, component);
        const what = if (!state.installed)
            ""
        else if (state.edited and state.outdated)
            " [installed, edited, newer version]"
        else if (state.outdated)
            " [installed, newer version]"
        else if (state.edited)
            " [installed, edited]"
        else
            " [installed]";
        say("  {s: <15} {s}{s}\n", .{ component.name, component.about, what });
    }
    say("\nAdd: spider ui add <name>...   See them: spider ui catalog\n", .{});
}

pub fn add(app: *App, args: []const []const u8) !u8 {
    const request = (try Request.parse(app.arena, args)) orelse return 2;
    if (request.components.len == 0) {
        say("usage: spider ui add <name>... | --all  [--overwrite]   (spider ui list)\n", .{});
        return 2;
    }

    for (request.components) |component| {
        for (component.files) |file| if (try clash(app.*, file)) |other| {
            say("error: {s} already is a template called {s}: rename it, or leave `{s}` out\n", .{ other, std.fs.path.stem(file.path), component.name });
            return 2;
        };
    }
    for (request.components) |component| try addOne(app, component, request.overwrite);

    try app.write(ui_lock.path, try app.lock.render());
    try ui_catalog.refresh(app.*);
    return 0;
}

/// What generated views are made of: each component the app has none of. One
/// the app has by that name, edited or its own, stays as it is.
pub fn addMissing(app: *App, wanted: []const []const u8) !void {
    var missing: std.ArrayList(Component) = .empty;
    for (wanted) |name| try appendWithNeeds(app.arena, &missing, registry.find(name).?);
    for (missing.items) |component| {
        if (!try hasAny(app.*, component)) try addOne(app, component, false);
    }
    try app.write(ui_lock.path, try app.lock.render());
    try ui_catalog.refresh(app.*);
}

fn hasAny(app: App, component: Component) !bool {
    for (component.files) |file| {
        if (app.read(file.path) != null or try clash(app, file) != null) return true;
    }
    return false;
}

fn addOne(app: *App, component: Component, overwrite: bool) !void {
    for (component.files) |file| try addFile(app, file, overwrite);
    if (component.stylesheet) |sheet| try importStylesheet(app.*, sheet);
    if (component.script) |script| try loadScript(app.*, script);
    if (component.in_layout.len > 0) try putInLayout(app.*, component.in_layout);
}

fn addFile(app: *App, file: File, overwrite: bool) !void {
    const content = try app.contentOf(file);
    const on_disk = app.read(file.path);
    if (on_disk) |current| {
        if (file.once) return;
        const same = std.mem.eql(u8, current, content);
        if (!same and !overwrite) {
            const why = if (app.lock.matches(file.path, current)) "an older version" else "edited";
            say("  keep    {s} ({s}; --overwrite replaces it)\n", .{ file.path, why });
            return;
        }
        try app.lock.set(file.path, content);
        if (same) return;
    }
    try app.write(file.path, content);
    if (!file.once) try app.lock.set(file.path, content);
    say("  {s}  {s}{s}\n", .{ if (on_disk == null) "create" else "update", app.shown_under, file.path });
}

pub fn remove(app: *App, args: []const []const u8) !u8 {
    const request = (try Request.parse(app.arena, args)) orelse return 2;
    if (request.named.len == 0) {
        say("usage: spider ui remove <name>... [--overwrite]   (spider ui list)\n", .{});
        return 2;
    }
    for (request.named) |component| {
        if (!(try stateOf(app.*, component)).installed) {
            say("error: `{s}` is not installed\n", .{component.name});
            return 2;
        }
        if (try userOf(app.*, component, request.named)) |user| {
            say("error: `{s}` is used in {s}\n", .{ component.name, user });
            return 2;
        }
        if ((try stateOf(app.*, component)).edited and !request.overwrite) {
            say("error: `{s}` was edited; --overwrite removes it all the same\n", .{component.name});
            return 2;
        }
    }
    for (request.named) |component| {
        for (component.files) |file| {
            if (file.once) continue;
            app.root.deleteFile(app.io, file.path) catch continue;
            app.lock.remove(file.path);
            say("  delete  {s}\n", .{file.path});
        }
        if (component.script) |script| try takeOut(app.*, script.tag);
        if (component.in_layout.len > 0) try takeOut(app.*, component.in_layout);
    }

    try app.write(ui_lock.path, try app.lock.render());
    try ui_catalog.refresh(app.*);
    return 0;
}

/// What the command line asks for.
const Request = struct {
    /// Those named, as named.
    named: []const Component,
    /// Those named and what they need, what is needed first.
    components: []const Component,
    overwrite: bool,

    /// Null, after saying why, when a name or an option is not known.
    fn parse(arena: std.mem.Allocator, args: []const []const u8) !?Request {
        var named: std.ArrayList(Component) = .empty;
        var components: std.ArrayList(Component) = .empty;
        var overwrite = false;
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--overwrite")) {
                overwrite = true;
            } else if (std.mem.eql(u8, arg, "--all")) {
                for (registry.components) |component| {
                    try named.append(arena, component);
                    try appendWithNeeds(arena, &components, component);
                }
            } else if (registry.find(arg)) |component| {
                try named.append(arena, component);
                try appendWithNeeds(arena, &components, component);
            } else {
                say("error: there is no component or option '{s}' (spider ui list)\n", .{arg});
                return null;
            }
        }
        return .{ .named = named.items, .components = components.items, .overwrite = overwrite };
    }
};

fn appendWithNeeds(arena: std.mem.Allocator, out: *std.ArrayList(Component), component: Component) !void {
    for (out.items) |c| if (std.mem.eql(u8, c.name, component.name)) return;
    for (component.needs) |need| try appendWithNeeds(arena, out, registry.find(need).?);
    try out.append(arena, component);
}

/// Another template with the name of `file`, which would not compile.
fn clash(app: App, file: File) !?[]const u8 {
    if (!std.mem.endsWith(u8, file.path, ".html")) return null;
    for (try app.templates()) |template| {
        if (std.mem.eql(u8, template.path, file.path)) continue;
        if (std.mem.eql(u8, std.fs.path.basename(template.path), std.fs.path.basename(file.path))) return template.path;
    }
    return null;
}

/// A template that calls `component`, other than those being removed and the
/// catalog, which is written again.
fn userOf(app: App, component: Component, removed: []const Component) !?[]const u8 {
    for (try app.templates()) |template| {
        if (std.mem.eql(u8, template.path, ui_catalog.page_path)) continue;
        if (isOneOf(removed, template.path)) continue;
        for (component.files) |file| {
            if (!std.mem.endsWith(u8, file.path, ".html")) continue;
            // What was put in the layout is taken out of it.
            const text = if (component.in_layout.len == 0) template.text else try std.mem.replaceOwned(u8, app.arena, template.text, component.in_layout, "");
            if (callsComponent(text, std.fs.path.stem(file.path))) return template.path;
        }
    }
    return null;
}

fn isOneOf(components: []const Component, path: []const u8) bool {
    for (components) |c| for (c.files) |file| if (std.mem.eql(u8, file.path, path)) return true;
    return false;
}

/// Whether `text` has a call `<Name`.
pub fn callsComponent(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| {
        from = at + name.len;
        if (at == 0 or text[at - 1] != '<') continue;
        if (from == text.len or !std.ascii.isAlphanumeric(text[from])) return true;
    }
    return false;
}

fn importStylesheet(app: App, sheet: []const u8) !void {
    const path = "src/styles.css";
    const styles = app.read(path) orelse return;
    const line = try std.fmt.allocPrint(app.arena, "@import \"{s}\";", .{sheet});
    if (std.mem.indexOf(u8, styles, line) != null) return;
    const tailwind = "@import \"tailwindcss\";\n";
    const at = if (std.mem.indexOf(u8, styles, tailwind)) |i| i + tailwind.len else 0;
    try app.write(path, try std.mem.concat(app.arena, u8, &.{ styles[0..at], line, "\n", styles[at..] }));
    say("  update  {s}{s} (imports {s})\n", .{ app.shown_under, path, sheet });
}

fn loadScript(app: App, script: registry.Script) !void {
    for (try app.templates()) |template| {
        const updated = (try withScript(app.arena, template.text, script)) orelse continue;
        try app.write(template.path, updated);
        say("  update  {s}{s} (loads {s})\n", .{ app.shown_under, template.path, script.path });
    }
}

/// The layout of an app's own pages, as `spider new` writes it.
pub const app_layout = "src/shared/layouts/app.html";
/// The narrow layout of the app's text pages and forms, as `spider new`
/// writes it next to `app_layout`.
pub const reading_layout = "src/shared/layouts/reading.html";

/// Puts `tag` at the end of the <body> of the layouts of the app's pages
/// (`app_layout`, `reading_layout`), or of every layout in an app without them.
fn putInLayout(app: App, tag: []const u8) !void {
    const has_app_layout = app.read(app_layout) != null;
    for (try app.templates()) |template| {
        const of_pages = std.mem.eql(u8, template.path, app_layout) or std.mem.eql(u8, template.path, reading_layout);
        if (has_app_layout and !of_pages) continue;
        const end = std.mem.indexOf(u8, template.text, "</body>") orelse continue;
        if (std.mem.indexOf(u8, template.text, tag) != null) continue;
        const at = lineStart(template.text, end);
        try app.write(template.path, try std.mem.concat(app.arena, u8, &.{ template.text[0..at], template.text[at..end], "    ", tag, "\n", template.text[at..] }));
        say("  update  {s}{s} ({s})\n", .{ app.shown_under, template.path, tag });
    }
}

/// Takes the line of `tag` out of every template.
fn takeOut(app: App, tag: []const u8) !void {
    for (try app.templates()) |template| {
        const at = std.mem.indexOf(u8, template.text, tag) orelse continue;
        const start = lineStart(template.text, at);
        const end = if (std.mem.indexOfScalarPos(u8, template.text, at, '\n')) |i| i + 1 else template.text.len;
        try app.write(template.path, try std.mem.concat(app.arena, u8, &.{ template.text[0..start], template.text[end..] }));
        say("  update  {s} (without {s})\n", .{ template.path, tag });
    }
}

/// `text` with the script in its <head>; null when it has none, or loads it.
pub fn withScript(arena: std.mem.Allocator, text: []const u8, script: registry.Script) !?[]const u8 {
    const head_end = std.mem.indexOf(u8, text, "</head>") orelse return null;
    if (std.mem.indexOf(u8, text, script.path) != null) return null;
    const anchor = if (script.first) std.mem.indexOf(u8, text, "<link rel=\"stylesheet\"") orelse head_end else firstDeferred(text, head_end);
    const at = lineStart(text, anchor);
    const indent = text[at..anchor];
    return try std.mem.concat(arena, u8, &.{ text[0..at], indent, script.tag, "\n", text[at..] });
}

/// The first Alpine or other deferred script of the <head>, else its end: a
/// deferred script put there runs before Alpine starts.
fn firstDeferred(text: []const u8, head_end: usize) usize {
    return std.mem.indexOf(u8, text[0..head_end], "<script defer") orelse head_end;
}

fn lineStart(text: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else 0;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

const t = std.testing;

fn testApp(arena: std.mem.Allocator, dir: std.Io.Dir) !App {
    const app = try App.open(t.io, arena, dir);
    try app.write("src/shared/layouts/layout.html",
        \\<head>
        \\    <link rel="stylesheet" href="/css/app.css">
        \\    <script src="/js/htmx4.min.js"></script>
        \\    <script defer src="/js/alpine.min.js"></script>
        \\</head>
        \\
    );
    try app.write("src/styles.css", "@import \"tailwindcss\";\n@import \"./ui.css\";\n");
    return App.open(t.io, arena, dir);
}

fn expectState(app: App, name: []const u8, expected: State) !void {
    try t.expectEqual(expected, try stateOf(app, registry.find(name).?));
}

test "add: the component, what it needs, its script and its stylesheet, once" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try testApp(arena.allocator(), tmp.dir);

    for (0..2) |_| try t.expectEqual(0, try add(&app, &.{ "confirm-dialog", "ThemeSelect" }));

    try expectState(app, "button", .{ .installed = true });
    try expectState(app, "theme", .{ .installed = true });
    try expectState(app, "badge", .{});
    try t.expectEqualStrings(
        \\<head>
        \\    <script src="{ asset_url("/js/theme.js") }"></script>
        \\    <link rel="stylesheet" href="/css/app.css">
        \\    <script src="/js/htmx4.min.js"></script>
        \\    <script defer src="{ asset_url("/js/confirm.js") }"></script>
        \\    <script defer src="/js/alpine.min.js"></script>
        \\</head>
        \\
    , app.read("src/shared/layouts/layout.html").?);
    try t.expectEqualStrings("@import \"tailwindcss\";\n@import \"./theme.css\";\n@import \"./ui.css\";\n", app.read("src/styles.css").?);
}

test "add: what the app edited is kept, what Spider changed is told, and --overwrite replaces both" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try testApp(arena.allocator(), tmp.dir);
    const path = "src/shared/components/Badge.html";
    _ = try add(&app, &.{"badge"});

    try app.write(path, "mine");
    try expectState(app, "badge", .{ .installed = true, .edited = true });
    _ = try add(&app, &.{"badge"});
    try t.expectEqualStrings("mine", app.read(path).?);

    try app.write(path, "older");
    try app.lock.set(path, "older");
    try expectState(app, "badge", .{ .installed = true, .outdated = true });

    _ = try add(&app, &.{ "badge", "--overwrite" });
    try expectState(app, "badge", .{ .installed = true });
}

test "add: a modal is written for the htmx of the app" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try testApp(arena.allocator(), tmp.dir);

    _ = try add(&app, &.{"modal"});

    try t.expect(std.mem.indexOf(u8, app.read("src/shared/components/Modal.html").?, "hx-on::after:request=") != null);
}

test "add: an unknown name, and a template of the same name, write nothing" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try testApp(arena.allocator(), tmp.dir);
    try app.write("src/shared/templates/Button.html", "<b></b>");

    try t.expectEqual(2, try add(&app, &.{"buton"}));
    try t.expectEqual(2, try add(&app, &.{"confirm-dialog"}));
    try t.expectEqual(null, app.read(ui_lock.path));
    try t.expectEqual(null, app.read("src/shared/components/ConfirmDialog.html"));
}

test "remove: not what is used, nor what was edited" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try testApp(arena.allocator(), tmp.dir);
    _ = try add(&app, &.{ "confirm-dialog", "badge" });
    const layout_with_script = app.read("src/shared/layouts/layout.html").?;
    try app.write("src/features/home/views/index.html", "<Badge label=\"x\" />");

    try t.expectEqual(2, try remove(&app, &.{"button"})); // ConfirmDialog has one
    try t.expectEqual(2, try remove(&app, &.{"badge"}));
    try app.write("src/features/home/views/index.html", "");
    try app.write("src/shared/components/Badge.html", "mine");
    try t.expectEqual(2, try remove(&app, &.{"badge"}));
    try t.expectEqual(0, try remove(&app, &.{ "badge", "--overwrite" }));

    try t.expect(std.mem.indexOf(u8, layout_with_script, "confirm.js") != null);
    try t.expectEqual(0, try remove(&app, &.{ "confirm-dialog", "button" }));
    try t.expect(std.mem.indexOf(u8, app.read("src/shared/layouts/layout.html").?, "confirm.js") == null);
    try expectState(app, "button", .{});
}

test "confirm-dialog: in the layout of the app's pages, or in every layout, and out of it when removed" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const bare = "<body>\n    { slot }\n</body>\n";
    const with_dialog = "<body>\n    { slot }\n    <ConfirmDialog />\n</body>\n";

    inline for (.{ app_layout, "src/shared/templates/app.html" }, .{ bare, with_dialog }) |path, other_layout| {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var app = try App.open(t.io, arena.allocator(), tmp.dir);
        const other = "src/shared/layouts/layout.html";
        try app.write(path, bare);
        try app.write(other, bare);

        for (0..2) |_| try t.expectEqual(0, try add(&app, &.{"confirm-dialog"}));
        try t.expectEqualStrings(with_dialog, app.read(path).?);
        try t.expectEqualStrings(other_layout, app.read(other).?);

        try t.expectEqual(0, try remove(&app, &.{"confirm-dialog"}));
        try t.expectEqualStrings(bare, app.read(path).?);
        try t.expectEqualStrings(bare, app.read(other).?);
    }
}

test "confirm-dialog: in both layouts of the app's pages, app and reading" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const bare = "<body>\n    { slot }\n</body>\n";
    const with_dialog = "<body>\n    { slot }\n    <ConfirmDialog />\n</body>\n";
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try App.open(t.io, arena.allocator(), tmp.dir);
    try app.write(app_layout, bare);
    try app.write(reading_layout, bare);
    try app.write("src/shared/layouts/layout.html", bare);

    try t.expectEqual(0, try add(&app, &.{"confirm-dialog"}));
    try t.expectEqualStrings(with_dialog, app.read(app_layout).?);
    try t.expectEqualStrings(with_dialog, app.read(reading_layout).?);
    try t.expectEqualStrings(bare, app.read("src/shared/layouts/layout.html").?);
}

test "addMissing: the app's own component of that name stays, wherever it is" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app = try testApp(arena.allocator(), tmp.dir);
    try app.write("src/shared/templates/Button.html", "<b></b>");

    try addMissing(&app, &.{ "button", "badge" });

    try t.expectEqual(null, app.read("src/shared/components/Button.html"));
    try expectState(app, "badge", .{ .installed = true });
}

test "callsComponent: a call, not a longer name nor a closing tag" {
    try t.expect(callsComponent("<p><Tab label=\"x\" /></p>", "Tab"));
    try t.expect(!callsComponent("<Tabs>x</Tabs></Tab>", "Tab"));
    try t.expect(!callsComponent("Tab", "Tab"));
}
