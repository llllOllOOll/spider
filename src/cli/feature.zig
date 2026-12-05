//! `spider g feature <name>`: a resource with its routes, its table and, in an
//! app with pages, its screens. Without a table (`--no-db`, and in an app
//! without a database): its routes, a controller and one page.
//! docs/guides/clean-code.md says why each file is the way it is.

const std = @import("std");
const auth_local = @import("auth_local.zig");
const feature_access = @import("feature_access.zig");
const fs_utils = @import("fs_utils.zig");
const htmx = @import("htmx.zig");
const migration_updater = @import("migration_updater.zig");
const mod_updater = @import("mod_updater.zig");
const names_mod = @import("names.zig");
const routes_updater = @import("routes_updater.zig");
const template_engine = @import("template_engine.zig");
const ui_components = @import("ui_components.zig");
const Names = names_mod.Names;

const Template = struct { path: []const u8, text: []const u8 };

const code = [_]Template{
    .{ .path = "mod.zig", .text = @embedFile("templates/feature/mod.zig.template") },
    .{ .path = "model.zig", .text = @embedFile("templates/feature/model.zig.template") },
    .{ .path = "repository.zig", .text = @embedFile("templates/feature/repository.zig.template") },
};

const controller = @embedFile("templates/feature/controller.zig.template");
const controller_api = @embedFile("templates/feature/controller.zig.api.template");

const views = [_]Template{
    .{ .path = "views/page.html", .text = @embedFile("templates/feature/page.html.template") },
    .{ .path = "views/index.html", .text = @embedFile("templates/feature/index.html.template") },
    .{ .path = "views/{{Type}}List.html", .text = @embedFile("templates/feature/List.html.template") },
    .{ .path = "views/{{Type}}Card.html", .text = @embedFile("templates/feature/Card.html.template") },
    .{ .path = "views/{{Type}}Dialog.html", .text = @embedFile("templates/feature/Dialog.html.template") },
    .{ .path = "views/{{Type}}Form.html", .text = @embedFile("templates/feature/Form.html.template") },
};

/// What the views are made of (`spider ui list`).
const components = [_][]const u8{ "button", "icon-button", "field", "page-header", "empty-state", "modal", "confirm-dialog" };

/// A feature without a table.
const plain = struct {
    const mod = @embedFile("templates/feature/plain/mod.zig.template");
    const controller = @embedFile("templates/feature/plain/controller.zig.template");
    const controller_api = @embedFile("templates/feature/plain/controller.zig.api.template");
    const page = @embedFile("templates/feature/plain/page.html.template");
    const document = @embedFile("templates/feature/plain/document.html.template");
};

const migration_sqlite = @embedFile("templates/feature/migration.sql.sqlite.template");
const migration_pg = @embedFile("templates/feature/migration.sql.pg.template");
const migrations_zig_sqlite = @embedFile("templates/migrations.zig.sqlite.template");
const migrations_zig_pg = @embedFile("templates/migrations.zig.pg.template");

/// What the form shows: only an app with pages has one.
const draft =
    \\/// What the form shows. A draft with no id is of a new {{singular}}.
    \\pub const Draft = struct {
    \\    id: ?i64 = null,
    \\    name: []const u8 = "",
    \\    errors: Errors = .{},
    \\};
    \\
    \\
;

pub fn run(io: std.Io, gpa: std.mem.Allocator, argument: []const u8, api: bool, no_db: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const names = (try Names.parse(arena, argument)) orelse
        fail("'{s}' cannot name a feature: use words in English letters, such as `product` or `order_item`, that the generated code does not use itself", .{argument});
    var generator = try Generator.open(io, arena, names, api, no_db);
    try generator.refuseWhatExists();

    if (!generator.table) return generator.generatePlain();

    say("Generating feature '{s}'...\n", .{names.plural});
    try generator.writeCode();
    if (!api) try generator.writeViews();
    try generator.writeMigration();
    try generator.wire();

    say(
        \\
        \\Done! Next:
        \\  restart the app  it creates the {s} table as it starts (spider dev restarts on save)
        \\  spider routes    what got registered, and who may call it
        \\  access           src/features/{s}/routes.zig
        \\
    , .{ names.plural, names.plural });
}

const Generator = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    root: std.Io.Dir,
    app: ui_components.App,
    names: Names,
    folder: []const u8,
    api: bool,
    /// Null in an app without a database.
    db: ?auth_local.Db,
    /// Whether the feature keeps its records in a table of its own.
    table: bool,
    auth: feature_access.Auth,

    fn open(io: std.Io, arena: std.mem.Allocator, names: Names, api: bool, no_db: bool) !Generator {
        const root = try fs_utils.findProjectRoot(io);
        root.access(io, "src/features", .{}) catch fail("'src/features' not found: is this a Spider project?", .{});
        const main_src = root.readFileAlloc(io, "src/main.zig", arena, .limited(64 * 1024)) catch "";
        const db = auth_local.databaseOf(io, arena, root);
        return .{
            .io = io,
            .arena = arena,
            .root = root,
            .app = try ui_components.App.open(io, arena, root),
            .names = names,
            .folder = try std.fmt.allocPrint(arena, "src/features/{s}", .{names.plural}),
            .api = api,
            .db = db,
            .table = !no_db and db != null,
            .auth = feature_access.authOf(main_src),
        };
    }

    /// A feature without a table: its routes and their access table, a
    /// controller with one page and, in an app with pages, that page.
    fn generatePlain(g: *Generator) !void {
        say("Generating feature '{s}' (no table{s})...\n", .{ g.names.plural, if (g.db == null) ": this app has no database" else "" });
        try g.write("mod.zig", try g.fill(plain.mod));
        try g.write("controller.zig", try g.fill(if (g.api) plain.controller_api else plain.controller));
        try g.write("routes.zig", try feature_access.renderPlainRoutes(g.arena, g.names, g.auth));
        try g.write("routes_test.zig", try feature_access.renderPlainRoutesTest(g.arena, g.names, g.auth));
        if (!g.api) {
            try g.write("views/index.html", try g.fill(if (g.hasLayout()) plain.page else plain.document));
            try g.linkFromNavBar();
        }
        try g.wire();
        say(
            \\
            \\Done! Next:
            \\  spider dev       then open /{s} ({s}; it rebuilds on save)
            \\  spider routes    what got registered, and who may call it
            \\  access           src/features/{s}/routes.zig
            \\
        , .{ g.names.plural, if (g.api) "its JSON" else "its page", g.names.plural });
    }

    /// Whether the app has a layout a page can extend (`app`, or `layout` in
    /// an app without the shell).
    fn hasLayout(g: Generator) bool {
        for ([_][]const u8{ ui_components.app_layout, "src/shared/layouts/layout.html", "src/shared/templates/layout.html" }) |path| {
            if (g.app.read(path) != null) return true;
        }
        return false;
    }

    /// A folder or a component of the same name would be overwritten, or would
    /// not compile.
    fn refuseWhatExists(g: Generator) !void {
        if (g.root.access(g.io, g.folder, .{})) |_| fail("{s} already exists", .{g.folder}) else |_| {}
        // Only the CRUD screens have components (<BookCard>, ...).
        if (g.api or !g.table) return;
        for (views) |view| {
            const name = std.fs.path.basename(try g.fill(view.path));
            if (!std.ascii.isUpper(name[0])) continue;
            for (try g.app.templates()) |template| {
                if (std.mem.eql(u8, std.fs.path.basename(template.path), name)) fail("{s} already is a template of that name", .{template.path});
            }
        }
    }

    fn writeCode(g: Generator) !void {
        for (code) |file| try g.write(file.path, try g.fill(file.text));
        try g.write("controller.zig", try g.fill(if (g.api) controller_api else controller));
        try g.write("routes.zig", try feature_access.renderRoutes(g.arena, g.names, g.auth, g.api));
        try g.write("routes_test.zig", try feature_access.renderRoutesTest(g.arena, g.names, g.auth, g.api));
    }

    fn writeViews(g: *Generator) !void {
        for (views) |file| try g.write(try g.fill(file.path), try g.fill(file.text));
        try ui_components.addMissing(&g.app, &components);
        if (g.app.htmx_version == .two) try g.showRefusedForms();
        try g.linkFromNavBar();
    }

    /// htmx 2 does not show the answer of a refused form until told to.
    fn showRefusedForms(g: Generator) !void {
        for (try g.app.templates()) |template| {
            const updated = (try htmx.withRefusedForms(g.arena, template.text)) orelse continue;
            try g.app.write(template.path, updated);
            say("  update  {s} (shows the answer of a refused form)\n", .{template.path});
        }
    }

    fn linkFromNavBar(g: Generator) !void {
        const path = "src/shared/components/NavBar.html";
        const text = g.app.read(path) orelse return;
        const updated = (try withLink(g.arena, text, g.names)) orelse return;
        try g.app.write(path, updated);
        say("  update  {s} (link to /{s})\n", .{ path, g.names.plural });
    }

    fn writeMigration(g: Generator) !void {
        const timestamp = migration_updater.generateTimestamp(g.io, g.root);
        const path = try std.fmt.allocPrint(g.arena, "src/core/db/migrations/{d}_create_{s}.sql", .{ timestamp, g.names.plural });
        try fs_utils.writeFile(g.io, g.root, path, try g.fill(if (g.db == .pg) migration_pg else migration_sqlite));
        say("  create  {s}\n", .{path});
        try migration_updater.registerMigration(g.io, g.arena, g.root, timestamp, g.names.plural, if (g.db == .pg) migrations_zig_pg else migrations_zig_sqlite);
    }

    fn wire(g: Generator) !void {
        var features = try g.root.openDir(g.io, "src/features", .{});
        defer features.close(g.io);
        try mod_updater.updateFeaturesMod(g.io, g.arena, features, g.names.plural);
        say("  update  src/features/mod.zig\n", .{});

        switch (try routes_updater.wireFeature(g.io, g.arena, g.root, g.names.plural)) {
            .automatic => {},
            .inserted => say("  update  src/main.zig (.mount(features.{s}))\n", .{g.names.plural}),
            .manual, .no_main => say("warning: add `.mount(features.{s})` to the server in src/main.zig\n", .{g.names.plural}),
        }
    }

    fn write(g: Generator, name: []const u8, content: []const u8) !void {
        const path = try std.fmt.allocPrint(g.arena, "{s}/{s}", .{ g.folder, name });
        try g.app.write(path, content);
        say("  create  {s}\n", .{path});
    }

    fn fill(g: Generator, text: []const u8) ![]const u8 {
        const in_app_shell = g.app.read(ui_components.app_layout) != null;
        const named = try template_engine.renderTemplateWithVars(g.arena, text, &.{
            .{ "{{draft}}", if (g.api) "" else draft },
            .{ "{{layout}}", if (in_app_shell) "app" else "layout" },
            .{ "{{content}}", if (in_app_shell) list else "<main class=\"mx-auto max-w-2xl p-8\">\n    " ++ list ++ "\n</main>" },
        });
        const filled = try renderNames(g.arena, named, g.names);
        return if (std.mem.indexOf(u8, filled, "{{db_module}}") == null) filled else auth_local.forDatabase(g.arena, filled, g.db.?);
    }

    const list = "<{{Type}}List {{plural}}=\"{ {{plural}} }\" />";
};

/// `text` with the names of the feature in place of `{{singular}}`, ...
pub fn renderNames(arena: std.mem.Allocator, text: []const u8, names: Names) ![]const u8 {
    return template_engine.renderTemplateWithVars(arena, text, &.{
        .{ "{{singular}}", names.singular },
        .{ "{{plural}}", names.plural },
        .{ "{{Type}}", names.type },
        .{ "{{label}}", names.label },
        .{ "{{labels}}", names.labels },
        .{ "{{Label}}", try names_mod.sentence(arena, names.label) },
        .{ "{{Title}}", try names_mod.sentence(arena, names.labels) },
    });
}

/// The menu of src/shared/components/NavBar.html with a link to the feature;
/// null when it has no menu, or links there.
fn withLink(arena: std.mem.Allocator, text: []const u8, names: Names) !?[]const u8 {
    const link = try renderNames(arena, "        <a href=\"/{{plural}}\" class=\"hover:text-primary\">{{Title}}</a>\n", names);
    const href = try renderNames(arena, "href=\"/{{plural}}\"", names);
    if (std.mem.indexOf(u8, text, href) != null) return null;
    const end = std.mem.indexOf(u8, text, "</nav>") orelse return null;
    const at = if (std.mem.lastIndexOfScalar(u8, text[0..end], '\n')) |i| i + 1 else return null;
    return try std.mem.concat(arena, u8, &.{ text[0..at], link, text[at..] });
}

fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

const t = std.testing;

const test_names: Names = .{ .singular = "order_item", .plural = "order_items", .type = "OrderItem", .label = "order item", .labels = "order items" };

test "every placeholder of every template is filled" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const g: Generator = .{
        .io = t.io,
        .arena = arena.allocator(),
        .root = tmp.dir,
        .app = try ui_components.App.open(t.io, arena.allocator(), tmp.dir),
        .names = test_names,
        .folder = "src/features/order_items",
        .api = false,
        .db = .sqlite,
        .table = true,
        .auth = .none,
    };

    inline for (code ++ views) |file| try t.expect(std.mem.indexOf(u8, try g.fill(file.text), "{{") == null);
    inline for (.{ plain.mod, plain.controller, plain.controller_api, plain.page, plain.document }) |text| try t.expect(std.mem.indexOf(u8, try g.fill(text), "{{") == null);
    inline for (.{ controller, controller_api, migration_sqlite, migration_pg }) |text| try t.expect(std.mem.indexOf(u8, try g.fill(text), "{{") == null);
    try t.expect(std.mem.indexOf(u8, try g.fill(code[2].text), "WHERE id = ?1") != null);
    try t.expectEqualStrings("extends \"layout\"\n\n<main class=\"mx-auto max-w-2xl p-8\">\n    <OrderItemList order_items=\"{ order_items }\" />\n</main>\n", try g.fill(views[0].text));
}

test "withLink: one link per feature, the last of the menu" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bar = "<header>\n    <nav class=\"flex\">\n    </nav>\n</header>\n";

    const linked = (try withLink(a, bar, test_names)).?;

    try t.expectEqualStrings("<header>\n    <nav class=\"flex\">\n        <a href=\"/order_items\" class=\"hover:text-primary\">Order items</a>\n    </nav>\n</header>\n", linked);
    try t.expectEqual(null, try withLink(a, linked, test_names));
    try t.expectEqual(null, try withLink(a, "<header></header>", test_names));
}
