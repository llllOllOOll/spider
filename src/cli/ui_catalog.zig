//! `spider ui catalog`: a page of the app, /components, with every component it
//! has. Written again whenever components are added or removed.

const std = @import("std");
const fs_utils = @import("fs_utils.zig");
const mod_updater = @import("mod_updater.zig");
const registry = @import("ui_registry.zig");
const ui_components = @import("ui_components.zig");
const App = ui_components.App;

pub const folder = "src/features/components";
pub const page_path = folder ++ "/views/catalog.html";

const marker = "<!-- Written by `spider ui catalog`: it is written again, so do not edit it. -->";

const files = [_]struct { []const u8, []const u8 }{
    .{ folder ++ "/mod.zig", @embedFile("templates/ui/catalog/mod.zig.template") },
    .{ folder ++ "/controller.zig", @embedFile("templates/ui/catalog/controller.zig.template") },
    .{ folder ++ "/routes.zig", @embedFile("templates/ui/catalog/routes.zig.template") },
    .{ folder ++ "/routes_test.zig", @embedFile("templates/ui/catalog/routes_test.zig.template") },
};

pub fn run(app: App) !u8 {
    if (!exists(app) and app.read(folder ++ "/mod.zig") != null) {
        std.debug.print("error: {s} is a feature of the app's own\n", .{folder});
        return 2;
    }
    const is_new = !exists(app);
    if (is_new) {
        for (files) |file| {
            try app.write(file[0], file[1]);
            std.debug.print("  create  {s}\n", .{file[0]});
        }
        var features = try app.root.openDir(app.io, "src/features", .{});
        defer features.close(app.io);
        try mod_updater.updateFeaturesMod(app.io, app.arena, features, "components");
    }
    try app.write(page_path, try page(app));
    std.debug.print("  {s}  {s}\n\nOpen /components while developing (a release answers 404).\n", .{ if (is_new) "create" else "update", page_path });
    return 0;
}

/// Writes the page again, in an app that has it.
pub fn refresh(app: App) !void {
    if (!exists(app)) return;
    try app.write(page_path, try page(app));
    std.debug.print("  update  {s}\n", .{page_path});
}

fn exists(app: App) bool {
    const text = app.read(page_path) orelse return false;
    return std.mem.indexOf(u8, text, marker) != null;
}

fn page(app: App) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(app.arena, "extends \"layout\"\n" ++ marker ++ "\n\n<main class=\"mx-auto flex max-w-4xl flex-col gap-10 p-8\">\n    <h1 class=\"text-2xl font-bold\">Components</h1>\n");
    for (registry.components) |component| {
        if (component.example.len == 0 or !try canShow(app, component.example)) continue;
        try section(app.arena, &out, component);
    }
    try out.appendSlice(app.arena, "</main>\n");
    if (try needsConfirmDialog(app)) try out.appendSlice(app.arena, "<ConfirmDialog />\n");
    return out.items;
}

fn section(arena: std.mem.Allocator, out: *std.ArrayList(u8), component: registry.Component) !void {
    const indented = try std.mem.replaceOwned(u8, arena, std.mem.trimEnd(u8, component.example, "\n"), "\n", "\n            ");
    try out.print(arena,
        \\    <section class="flex flex-col gap-3">
        \\        <h2 class="text-lg font-bold">{s}</h2>
        \\        <p class="text-sm text-base-content/70">{s}</p>
        \\        <div class="flex flex-wrap items-start gap-4 rounded-xl border border-base-300 p-6">
        \\            {s}
        \\        </div>
        \\        <pre class="overflow-x-auto rounded-md bg-base-300 p-4 text-xs"><code>{s}</code></pre>
        \\    </section>
        \\
    , .{ component.name, component.about, indented, try shown(arena, component.example) });
}

/// Whether the app has every component the example calls.
fn canShow(app: App, example: []const u8) !bool {
    for (registry.components) |component| for (component.files) |file| {
        if (!std.mem.endsWith(u8, file.path, ".html")) continue;
        if (!ui_components.callsComponent(example, std.fs.path.stem(file.path))) continue;
        if (app.read(file.path) == null) return false;
    };
    return true;
}

fn needsConfirmDialog(app: App) !bool {
    if (app.read("src/shared/components/ConfirmDialog.html") == null) return false;
    for (try app.templates()) |template| {
        const is_the_layout = std.mem.eql(u8, std.fs.path.basename(template.path), "layout.html");
        if (is_the_layout and ui_components.callsComponent(template.text, "ConfirmDialog")) return false;
    }
    return true;
}

/// Template source as text of a page: nothing in it is the template's.
fn shown(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (std.mem.trimEnd(u8, source, "\n")) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '{' => try out.appendSlice(arena, "&#123;"),
        '}' => try out.appendSlice(arena, "&#125;"),
        '(' => try out.appendSlice(arena, "&#40;"),
        else => try out.append(arena, c),
    };
    return out.items;
}

const t = std.testing;

test "shown: a template's source is text, not a template" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("&lt;B x=\"&#123;&#123; a &#125;&#125;\" /&gt; if &#40;b)", try shown(arena.allocator(), "<B x=\"{{ a }}\" /> if (b)\n"));
}

test "page: a section per component the app has, and only those it can show" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const app = try App.open(t.io, arena.allocator(), tmp.dir);
    try app.write("src/shared/components/Badge.html", "");
    try app.write("src/shared/components/PageHeader.html", "");

    const text = try page(app);

    try t.expect(std.mem.indexOf(u8, text, "<Badge label=\"Draft\" />") != null);
    try t.expect(std.mem.indexOf(u8, text, "&lt;Badge label=\"Draft\" /&gt;") != null);
    // Its example has a <Button>, which is not there.
    try t.expect(std.mem.indexOf(u8, text, "<PageHeader") == null);
    try t.expect(std.mem.indexOf(u8, text, "<ConfirmDialog />") == null);
}
