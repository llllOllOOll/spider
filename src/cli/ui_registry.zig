//! The components `spider ui add` copies into an app, and what each one needs.

const std = @import("std");

/// A file of a component, as it is written in the app.
pub const File = struct {
    path: []const u8,
    content: []const u8,
    /// Written once and the app's from then on: never replaced nor removed.
    once: bool = false,
};

/// A script the app's pages load.
pub const Script = struct {
    tag: []const u8,
    /// What says a page loads it already.
    path: []const u8,
    /// Before the stylesheet, so it runs before the page shows.
    first: bool = false,
};

pub const Component = struct {
    /// What the command line calls it.
    name: []const u8,
    about: []const u8,
    files: []const File,
    /// The components it uses.
    needs: []const []const u8 = &.{},
    script: ?Script = null,
    /// A stylesheet src/styles.css imports.
    stylesheet: ?[]const u8 = null,
    /// What the layout has of it, once, at the end of its <body>.
    in_layout: []const u8 = "",
    /// The call the catalog shows; "" when there is nothing to see.
    example: []const u8 = "",
};

pub const components = [_]Component{
    .{
        .name = "theme",
        .about = "the colors, light and dark, with a second scheme; who sees the page picks",
        .files = &.{
            .{ .path = "src/theme.css", .content = @embedFile("templates/ui/theme.css"), .once = true },
            .{ .path = "public/js/theme.js", .content = @embedFile("templates/ui/theme.js") },
        },
        .script = .{ .tag = "<script src=\"{ asset_url(\"/js/theme.js\") }\"></script>", .path = "/js/theme.js", .first = true },
        .stylesheet = "./theme.css",
    },
    .{
        .name = "theme-select",
        .about = "picks light, dark or the system's, and the color scheme",
        .files = &.{html("ThemeSelect")},
        .needs = &.{"theme"},
        .example = example("theme-select"),
    },
    .{
        .name = "button",
        .about = "a button, with its variants and an icon",
        .files = &.{html("Button")},
        .example = example("button"),
    },
    .{
        .name = "icon-button",
        .about = "a button that is only an icon",
        .files = &.{html("IconButton")},
        .example = example("icon-button"),
    },
    .{
        .name = "button-link",
        .about = "a link that looks like a button",
        .files = &.{html("ButtonLink")},
        .example = example("button-link"),
    },
    .{
        .name = "badge",
        .about = "a short label, with a tone",
        .files = &.{html("Badge")},
        .example = example("badge"),
    },
    .{
        .name = "field",
        .about = "a form field: its label, its hint and its error",
        .files = &.{html("Field")},
        .example = example("field"),
    },
    .{
        .name = "page-header",
        .about = "the title of a page and its actions",
        .files = &.{html("PageHeader")},
        .example = example("page-header"),
    },
    .{
        .name = "empty-state",
        .about = "what a list shows while it has nothing",
        .files = &.{html("EmptyState")},
        .example = example("empty-state"),
    },
    .{
        .name = "stat",
        .about = "a number and what it is",
        .files = &.{html("Stat")},
        .example = example("stat"),
    },
    .{
        .name = "tabs",
        .about = "pages side by side: Tabs and Tab",
        .files = &.{ html("Tabs"), html("Tab") },
        .example = example("tabs"),
    },
    .{
        .name = "nav",
        .about = "a menu in groups: NavGroup and NavItem",
        .files = &.{ html("NavGroup"), html("NavItem") },
        .example = example("nav"),
    },
    .{
        .name = "modal",
        .about = "a dialog a handler answers with; it closes when its form is accepted",
        .files = &.{html("Modal")},
        .example = example("modal"),
    },
    .{
        .name = "confirm-dialog",
        .about = "asks what hx-confirm says, for the whole app",
        .files = &.{
            html("ConfirmDialog"),
            .{ .path = "public/js/confirm.js", .content = @embedFile("templates/ui/confirm.js") },
        },
        .needs = &.{"button"},
        .script = .{ .tag = "<script defer src=\"{ asset_url(\"/js/confirm.js\") }\"></script>", .path = "/js/confirm.js" },
        .in_layout = "<ConfirmDialog />",
        .example = example("confirm-dialog"),
    },
};

/// The component called `name`: `icon-button` or `IconButton`.
pub fn find(name: []const u8) ?Component {
    for (components) |c| if (isCalled(c.name, name)) return c;
    return null;
}

fn isCalled(kebab: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, kebab, name)) return true;
    var i: usize = 0;
    var start_of_word = true;
    for (kebab) |c| {
        if (c == '-') {
            start_of_word = true;
            continue;
        }
        const expected = if (start_of_word) std.ascii.toUpper(c) else c;
        if (i >= name.len or name[i] != expected) return false;
        start_of_word = false;
        i += 1;
    }
    return i == name.len;
}

fn html(comptime name: []const u8) File {
    return .{ .path = "src/shared/components/" ++ name ++ ".html", .content = @embedFile("templates/ui/" ++ name ++ ".html") };
}

fn example(comptime name: []const u8) []const u8 {
    return @embedFile("templates/ui/examples/" ++ name ++ ".html");
}

const t = std.testing;

test "find: as a file name is written on the command line, or as it is called in a template" {
    try t.expectEqualStrings("icon-button", find("icon-button").?.name);
    try t.expectEqualStrings("icon-button", find("IconButton").?.name);
    try t.expectEqual(null, find("iconbutton"));
    try t.expectEqual(null, find("IconButtons"));
    try t.expectEqual(null, find("Icon"));
}

test "every component needs only components that exist, has an example, and declares its props" {
    for (components) |c| {
        for (c.needs) |need| try t.expect(find(need) != null);
        for (c.files) |f| {
            if (!std.mem.endsWith(u8, f.path, ".html")) continue;
            try t.expectStringStartsWith(f.content, "-- props:");
            try t.expect(c.example.len > 0);
        }
    }
}

test "the components and their examples follow the conventions of an app" {
    const conventions = @import("spider_testing").conventions;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var report: conventions.Report = .{ .arena = arena.allocator() };
    var sources: std.ArrayList(conventions.Source) = .empty;
    for (components) |c| {
        for (c.files) |f| {
            if (std.mem.endsWith(u8, f.path, ".html")) try sources.append(arena.allocator(), .{ .path = f.path, .text = f.content });
        }
        try sources.append(arena.allocator(), .{ .path = c.name, .text = c.example });
    }

    for (sources.items) |s| try conventions.checkTemplate(&report, s.path, s.text, "heroicons.mjs", true);
    try conventions.checkComponentProps(&report, sources.items);

    for (report.issues.items) |issue| std.debug.print("{s}:{d}: {s}\n", .{ issue.path, issue.line, issue.message });
    try t.expectEqual(0, report.issues.items.len);
}
