//! Internal: the name a template file is called by (`c.view`, a component
//! call, `extends`), from its path. One rule for the two ways templates
//! reach the app: the index of the files on disk (views.zig) and the file
//! generate-templates writes.

const std = @import("std");

/// The names of a template file.
pub const Names = struct {
    primary: []const u8,
    /// The name the file had before its folder stopped being part of it;
    /// null when there is none.
    alias: ?[]const u8 = null,
};

/// Buffers for the names `fromPath` returns.
pub const Buffers = struct {
    primary: [256]u8 = undefined,
    alias: [256]u8 = undefined,
};

/// The names of the template at `path` (relative to the directory of the
/// templates, separated by '/'). The result points into `buffers`.
///
/// - `features/books/views/index.html` is `books_index`, and
///   `views/BookCard.html` of any feature is `BookCard`;
/// - under a `templates/` or a `layouts/` folder, the name is what comes
///   after it: `shared/layouts/base.html` is `base`;
/// - a PascalCase file is a component, called by its own name in any folder:
///   `shared/components/Button.html` is `Button`;
/// - anything else is its whole path: `home/index.html` is `home_index`.
///
/// `error.NameTooLong` when a name does not fit in its buffer.
pub fn fromPath(path: []const u8, buffers: *Buffers) error{NameTooLong}!Names {
    const no_ext = if (std.mem.endsWith(u8, path, ".html"))
        path[0 .. path.len - ".html".len]
    else if (std.mem.endsWith(u8, path, ".md"))
        path[0 .. path.len - ".md".len]
    else
        path;
    const file = std.fs.path.basenamePosix(no_ext);
    const is_component = file.len > 0 and std.ascii.isUpper(file[0]);

    if (splitAtFolder(no_ext, "views")) |found| {
        const feature = std.fs.path.basenamePosix(found.before);
        if (feature.len == 0) return .{ .primary = try joined(&buffers.primary, &.{found.after}) };
        if (is_component or std.mem.eql(u8, feature, file)) return .{ .primary = try joined(&buffers.primary, &.{file}) };
        return .{ .primary = try joined(&buffers.primary, &.{ feature, "_", file }) };
    }

    const found = splitAtFolder(no_ext, "templates") orelse splitAtFolder(no_ext, "layouts");
    const inside = if (found) |f| f.after else no_ext;
    const primary = if (is_component) try joined(&buffers.primary, &.{file}) else try joined(&buffers.primary, &.{inside});
    const old = if (std.mem.startsWith(u8, no_ext, "shared/templates/")) inside else no_ext;
    const alias = try joined(&buffers.alias, &.{old});
    return .{ .primary = primary, .alias = if (std.mem.eql(u8, alias, primary)) null else alias };
}

/// `name` as templates are called (`books/new-form` is `books_new_form`), or
/// null when it does not fit in `buffer`.
pub fn normalized(buffer: []u8, name: []const u8) ?[]const u8 {
    return joined(buffer, &.{name}) catch null;
}

const Split = struct { before: []const u8, after: []const u8 };

/// `path` around its first folder called `folder`: a whole path segment, so
/// `reviews/index` has no folder `views`.
fn splitAtFolder(path: []const u8, folder: []const u8) ?Split {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, from, '/')) |slash| {
        if (std.mem.eql(u8, path[from..slash], folder))
            return .{ .before = path[0..from -| 1], .after = path[slash + 1 ..] };
        from = slash + 1;
    }
    return null;
}

/// The parts one after another, with '/' and '-' as '_'.
fn joined(buffer: []u8, parts: []const []const u8) error{NameTooLong}![]const u8 {
    var len: usize = 0;
    for (parts) |part| {
        if (part.len > buffer.len - len) return error.NameTooLong;
        for (part, buffer[len..][0..part.len]) |c, *out| out.* = if (c == '/' or c == '-') '_' else c;
        len += part.len;
    }
    return buffer[0..len];
}

const t = std.testing;

fn expectNames(path: []const u8, primary: []const u8, alias: ?[]const u8) !void {
    var buffers: Buffers = .{};
    const names = try fromPath(path, &buffers);
    try t.expectEqualStrings(primary, names.primary);
    if (alias) |a| try t.expectEqualStrings(a, names.alias orelse "") else try t.expectEqual(null, names.alias);
}

test "a view is called by its feature and its file" {
    try expectNames("features/books/views/index.html", "books_index", null);
    try expectNames("features/books/views/books.html", "books", null);
    try expectNames("features/books/views/BookCard.html", "BookCard", null);
    try expectNames("features/books/views/new-form.html", "books_new_form", null);
    try expectNames("features/docs/views/intro.md", "docs_intro", null);
    try expectNames("views/books/new-form.html", "books_new_form", null);
}

test "a folder is matched whole: a feature called reviews has views" {
    try expectNames("features/reviews/views/index.html", "reviews_index", null);
    try expectNames("reviews/index.html", "reviews_index", null);
    try expectNames("email_templates/welcome.html", "email_templates_welcome", null);
}

test "under templates/ the name is what comes after it" {
    try expectNames("shared/templates/layout.html", "layout", null);
    try expectNames("shared/templates/nav-bar.html", "nav_bar", null);
    try expectNames("shared/templates/Button.html", "Button", null);
    try expectNames("shared/templates/components/Button.html", "Button", "components_Button");
    try expectNames("shared/templates/layouts/base.html", "layouts_base", null);
    try expectNames("admin/templates/menu.html", "menu", "admin_templates_menu");
}

test "under layouts/ the name is what comes after it" {
    try expectNames("shared/layouts/base.html", "base", "shared_layouts_base");
    try expectNames("shared/layouts/admin/shell.html", "admin_shell", "shared_layouts_admin_shell");
    try expectNames("layouts/base.html", "base", "layouts_base");
}

test "a component is called by its own name in any folder" {
    try expectNames("shared/components/Button.html", "Button", "shared_components_Button");
    try expectNames("components/Button.html", "Button", "components_Button");
    try expectNames("Button.html", "Button", null);
    try expectNames("shared/layouts/Base.html", "Base", "shared_layouts_Base");
}

test "a file outside those folders is its whole path" {
    try expectNames("home.html", "home", null);
    try expectNames("pages/about-us.html", "pages_about_us", null);
}

test "a name that does not fit is an error, not half a name" {
    const long: [300]u8 = @splat('a');
    var buffers: Buffers = .{};
    try t.expectError(error.NameTooLong, fromPath(&long, &buffers));
    try t.expectEqual(null, normalized(&buffers.primary, &long));
}

test "normalized: how a template is called, as its name" {
    var buffer: [64]u8 = undefined;
    try t.expectEqualStrings("admin_shell", normalized(&buffer, "admin/shell").?);
    try t.expectEqualStrings("water_readings_new_form", normalized(&buffer, "water-readings/new-form").?);
}
