const std = @import("std");
const htmx = @import("htmx.zig");

// Embedded templates
const build_zig_tmpl = @embedFile("templates/build.zig.template");
const build_zon_tmpl = @embedFile("templates/build.zig.zon.template");
const spider_config_tmpl = @embedFile("templates/spider.config.zig.template");
const main_zig_tmpl = @embedFile("templates/main.zig.template");
const layout_html_tmpl = @embedFile("templates/app/layout.html.template");
const app_layout_html_tmpl = @embedFile("templates/app/app.html.template");
const reading_layout_html_tmpl = @embedFile("templates/app/reading.html.template");
const head_tmpl = @embedFile("templates/app/Head.html.template");
const nav_bar_tmpl = @embedFile("templates/app/NavBar.html.template");
const toast_tmpl = @embedFile("templates/app/Toast.html.template");
const home_index_tmpl = @embedFile("templates/home_index.html.template");
const home_link_tmpl = @embedFile("templates/home_link.html.template");
const home_controller_tmpl = @embedFile("templates/home_controller.zig.template");
const dockerfile_tmpl = @embedFile("templates/Dockerfile.template");
const docker_compose_tmpl = @embedFile("templates/docker-compose.yml.template");
const env_example_tmpl = @embedFile("templates/.env.example.template");
const env_example_pg_tmpl = @embedFile("templates/.env.example.pg.template");
const env_example_nodb_tmpl = @embedFile("templates/.env.example.nodb.template");
const dockerignore_tmpl = @embedFile("templates/.dockerignore.template");
const app_test_tmpl = @embedFile("templates/app_test.zig.template");
const gitignore_tmpl = @embedFile("templates/.gitignore.template");
const gitattributes_tmpl = @embedFile("templates/.gitattributes.template");
const core_mod_tmpl = @embedFile("templates/core_mod.zig.template");
const features_mod_tmpl = @embedFile("templates/features_mod.zig.template");
const features_mod_api_tmpl = @embedFile("templates/features_mod.zig.api.template");
const home_mod_tmpl = @embedFile("templates/home_mod.zig.template");
const home_routes_tmpl = @embedFile("templates/home_routes.zig.template");
const home_routes_test_tmpl = @embedFile("templates/home_routes_test.zig.template");
const styles_css_tmpl = @embedFile("templates/styles.css.template");
const stores_js_tmpl = @embedFile("templates/stores.js.template");
const spider_logo_png = @embedFile("assets/spider_logo.png");
const favicon_png = @embedFile("assets/favicon.png");
const favicon_ico = @embedFile("assets/favicon.ico");
const ui_mod = @import("ui.zig");
const ui_components = @import("ui_components.zig");
const build_zig_pg_tmpl = @embedFile("templates/build.zig.pg.template");
const build_zig_sqlite_tmpl = @embedFile("templates/build.zig.sqlite.template");
const build_zig_api_tmpl = @embedFile("templates/build.zig.api.template");
const build_zig_api_pg_tmpl = @embedFile("templates/build.zig.api.pg.template");
const migrations_embedded_tmpl = @embedFile("templates/migrations_embedded.zig.template");
const migrations_zig_sqlite_tmpl = @embedFile("templates/migrations.zig.sqlite.template");
const agents_md_tmpl = @embedFile("templates/AGENTS.md.template");
const agents_views_html_tmpl = @embedFile("templates/agents_views_html.md.template");
const agents_views_api_tmpl = @embedFile("templates/agents_views_api.md.template");
const agents_views_conv_html_tmpl = @embedFile("templates/agents_views_conv_html.md.template");
const agents_views_code_tmpl = @embedFile("templates/agents_views_code.md.template");
const agents_views_conv_api_tmpl = @embedFile("templates/agents_views_conv_api.md.template");
const agents_db_sqlite_tmpl = @embedFile("templates/agents_db_sqlite.md.template");
const agents_db_pg_tmpl = @embedFile("templates/agents_db_pg.md.template");
const agents_db_none_tmpl = @embedFile("templates/agents_db_none.md.template");

/// The Spider release a new project starts on: the one this CLI belongs to.
pub const spider_ref = "v" ++ @import("version.zig").version;

fn zigFetch(io: std.Io, app_name: []const u8, url: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "zig", "fetch", "--save=spider", url },
        .cwd = .{ .path = app_name },
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.ZigFetchFailed,
        else => return error.ZigFetchFailed,
    }
}

const spider_repo = "https://github.com/llllOllOOll/spider";

/// Where the Spider dependency comes from.
const FetchSource = enum { tag, main };

/// The answer of `git ls-remote --tags <repo> refs/tags/<tag>` (null: git
/// did not answer) read as where to fetch from: the tag when it is listed,
/// main when git answered without it. `zig fetch ...?ref=<tag>` of a tag
/// that does not exist saves the default branch without a word, under the
/// tag's name, so the tag is checked first. Without an answer the tag is
/// tried, and a fetch that fails falls back to main.
fn fetchSource(ls_remote: ?[]const u8, tag: []const u8) FetchSource {
    const out = ls_remote orelse return .tag;
    var lines = std.mem.tokenizeAny(u8, out, "\r\n");
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const name = line[tab + 1 ..];
        if (!std.mem.startsWith(u8, name, "refs/tags/")) continue;
        const listed = std.mem.trimEnd(u8, name["refs/tags/".len..], "^{}");
        if (std.mem.eql(u8, listed, tag)) return .tag;
    }
    return .main;
}

test "fetchSource: the tag only when git lists it" {
    const listed = "b64fc5389b2548192c1df2b31edbfbd21128e1c1\trefs/tags/v0.11.0\nb896a90ade8d02fb814e1f362c1f14dfc713715d\trefs/tags/v0.11.0^{}\n";
    try std.testing.expectEqual(FetchSource.tag, fetchSource(listed, "v0.11.0"));
    try std.testing.expectEqual(FetchSource.main, fetchSource(listed, "v0.11"));
    try std.testing.expectEqual(FetchSource.main, fetchSource("", "v0.12.0"));
    try std.testing.expectEqual(FetchSource.main, fetchSource("abc\trefs/tags/v0.12.0-rc1\n", "v0.12.0"));
    try std.testing.expectEqual(FetchSource.tag, fetchSource(null, "v0.12.0"));
}

/// What `git ls-remote --tags` answers for `tag`, or null when git is not
/// there or fails (no network): the caller then trusts `zig fetch`.
fn lsRemoteTag(io: std.Io, allocator: std.mem.Allocator, tag: []const u8) ?[]u8 {
    const ref = std.fmt.allocPrint(allocator, "refs/tags/{s}", .{tag}) catch return null;
    defer allocator.free(ref);
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "git", "ls-remote", "--tags", spider_repo, ref },
    }) catch return null;
    allocator.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        allocator.free(res.stdout);
        return null;
    }
    return res.stdout;
}

/// A development build of the CLI (a version like 0.14.0-dev): new projects
/// start on the development branch, `develop`, the channel it comes from.
pub fn isDevBuild(v: []const u8) bool {
    return std.mem.indexOf(u8, v, "-dev") != null;
}

test "build.zig: every module of the app follows the build's mode" {
    // A module without `.optimize` stays in Debug in a release build: its
    // test binary then sees no tests from Spider's side, and the discovery
    // test fails in -Doptimize=ReleaseSmall.
    const templates = .{ build_zig_tmpl, build_zig_pg_tmpl, build_zig_sqlite_tmpl, build_zig_api_tmpl, build_zig_api_pg_tmpl, @embedFile("templates/minimal/build.zig.template") };
    inline for (templates) |tmpl| {
        var rest: []const u8 = tmpl;
        while (std.mem.indexOf(u8, rest, "b.createModule(.{")) |at| {
            const block = rest[at..];
            const end = std.mem.indexOf(u8, block, "});").?;
            const body = block[0..end];
            // Modules of build-time helpers (spider.config.zig) have no target.
            if (std.mem.indexOf(u8, body, ".target = target") != null)
                try std.testing.expect(std.mem.indexOf(u8, body, ".optimize = optimize") != null);
            rest = block[end..];
        }
    }
}

test "isDevBuild: -dev versions only" {
    try std.testing.expect(isDevBuild("0.14.0-dev"));
    try std.testing.expect(!isDevBuild("0.12.1"));
    try std.testing.expect(!isDevBuild("0.14.0-rc1"));
}

/// Saves the Spider dependency: the release with this CLI's version (its
/// tag, which never moves). A development build uses `develop`. A release
/// CLI whose tag is not published yet falls back to main, saying so.
fn runZigFetch(io: std.Io, allocator: std.mem.Allocator, app_name: []const u8) !void {
    const repo = "git+" ++ spider_repo;
    if (comptime isDevBuild(@import("version.zig").version)) {
        std.debug.print("note: this spider is a development build ({s}); the project uses the develop branch\n", .{@import("version.zig").version});
        return zigFetch(io, app_name, repo ++ "#develop");
    }
    const answer = lsRemoteTag(io, allocator, spider_ref);
    defer if (answer) |a| allocator.free(a);
    if (fetchSource(answer, spider_ref) == .main) {
        std.debug.print("warning: Spider {s} is not published; using the main branch instead\n", .{spider_ref});
        return zigFetch(io, app_name, repo ++ "#main");
    }
    zigFetch(io, app_name, repo ++ "?ref=" ++ spider_ref) catch {
        std.debug.print("warning: Spider {s} is not published; using the main branch instead\n", .{spider_ref});
        return zigFetch(io, app_name, repo ++ "#main");
    };
}

/// The host port of the project's PostgreSQL container: one in 5433..5932
/// picked from the app name, so two projects rarely ask for the same.
pub fn pgPort(app_name: []const u8) u16 {
    return 5433 + @as(u16, @intCast(std.hash.Fnv1a_32.hash(app_name) % 500));
}

fn runZigInit(io: std.Io, app_name: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "zig", "init", "-m" },
        .cwd = .{ .path = app_name },
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.ZigInitFailed,
        else => return error.ZigInitFailed,
    }
}

fn extractFingerprint(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    const prefix = ".fingerprint = ";
    const idx = std.mem.indexOf(u8, content, prefix) orelse return error.FingerprintNotFound;
    const rest = content[idx + prefix.len ..];
    const end = std.mem.indexOfAny(u8, rest, ",\n") orelse rest.len;
    return allocator.dupe(u8, std.mem.trim(u8, rest[0..end], " "));
}

fn readFingerprint(io: std.Io, allocator: std.mem.Allocator, dir: std.Io.Dir) ![]const u8 {
    const file = try dir.openFile(io, "build.zig.zon", .{});
    defer file.close(io);
    var buf: [256]u8 = undefined;
    var reader: std.Io.File.Reader = .init(file, io, &buf);
    const content = try reader.interface.allocRemaining(allocator, .limited(8192));
    defer allocator.free(content);
    return extractFingerprint(allocator, content);
}

fn toZonSafe(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const result = try allocator.dupe(u8, name);
    for (result) |*c| {
        switch (c.*) {
            '-', ' ', '.' => c.* = '_',
            else => {},
        }
    }
    return result;
}

/// What an API project with SQLite has in its build.zig, as the other
/// templates have written in them.
const sqlite_test_database =
    "    // Never the development database: the tests delete this one (src/app_test.zig).\n" ++
    "    run_unit_tests.setEnvironmentVariable(\"SQLITE_PATH\", \".zig-cache/test.sqlite\");\n";

fn render(allocator: std.mem.Allocator, tmpl: []const u8, app_name: []const u8, zon_name: []const u8, fingerprint: []const u8, db_module: []const u8, sqlite_enabled: []const u8) ![]const u8 {
    const step1 = try std.mem.replaceOwned(u8, allocator, tmpl, "{{app_name}}", app_name);
    defer allocator.free(step1);
    const step2 = try std.mem.replaceOwned(u8, allocator, step1, "{{zon_name}}", zon_name);
    defer allocator.free(step2);
    const step3 = try std.mem.replaceOwned(u8, allocator, step2, "{{fingerprint}}", fingerprint);
    defer allocator.free(step3);
    const step4 = try std.mem.replaceOwned(u8, allocator, step3, "{{db_module}}", db_module);
    defer allocator.free(step4);
    const step5 = try std.mem.replaceOwned(u8, allocator, step4, "{{sqlite_enabled}}", sqlite_enabled);
    defer allocator.free(step5);
    const test_database = if (std.mem.eql(u8, sqlite_enabled, "true")) sqlite_test_database else "";
    const step6b = try std.mem.replaceOwned(u8, allocator, step5, "{{test_database}}", test_database);
    defer allocator.free(step6b);
    var port_buf: [5]u8 = undefined;
    const port = std.fmt.bufPrint(&port_buf, "{d}", .{pgPort(app_name)}) catch unreachable;
    const step6 = try std.mem.replaceOwned(u8, allocator, step6b, "{{pg_port}}", port);
    defer allocator.free(step6);
    return std.mem.replaceOwned(u8, allocator, step6, "{{spider_version}}", @import("version.zig").version);
}

/// AGENTS.md for the new project: the shared template plus the sections that
/// depend on the variant (views or API-only; SQLite, PostgreSQL or no db).
fn renderAgentsMd(allocator: std.mem.Allocator, app_name: []const u8, api_only: bool, no_db: bool, use_pg: bool) ![]const u8 {
    const variant = try std.fmt.allocPrint(allocator, "{s}, {s}", .{
        if (api_only) "API-only" else "HTML views",
        if (no_db) "no database" else if (use_pg) "PostgreSQL" else "SQLite",
    });
    defer allocator.free(variant);
    var port_buf: [5]u8 = undefined;
    const port = std.fmt.bufPrint(&port_buf, "{d}", .{pgPort(app_name)}) catch unreachable;
    const api = if (api_only) " --api" else "";
    const what = if (api_only) "JSON at /<name>" else "one page";
    const feature_rows = if (no_db)
        try std.fmt.allocPrint(allocator, "| New feature (`post` or `posts`: the same): routes, a controller, {s}; no table, the app has no database | `spider g feature <name>{s}` |\n", .{ what, api })
    else
        try std.fmt.allocPrint(allocator, "| New CRUD feature (`post` or `posts`: the same) | `spider g feature <name>{s}` |\n| New feature without a table (routes, a controller, {s}) | `spider g feature <name>{s} --no-db` |\n", .{ api, what, api });
    defer allocator.free(feature_rows);
    const vars = [_][2][]const u8{
        .{ "{{app_name}}", app_name },
        .{ "{{variant}}", variant },
        .{ "{{feature_rows}}", feature_rows },
        .{ "{{migrate_command}}", if (no_db) "" else "| Apply migrations | `spider migrate` |\n" },
        .{ "{{extra_commands}}", if (!no_db and use_pg) "| First-time setup | `docker compose up -d db` |\n" else "" },
        .{ "{{core_db_line}}", if (no_db) "" else if (use_pg) "\n  db/migrations/          SQL files, built into the binary (build.zig: spider.addMigrations)" else "\n  db/migrations.zig       migration list (+ SQL files in db/migrations/)" },
        .{ "{{views_layout}}", if (api_only) agents_views_api_tmpl else agents_views_html_tmpl },
        .{ "{{views_code_rules}}", if (api_only) "" else agents_views_code_tmpl },
        .{ "{{views_conventions}}", if (api_only) agents_views_conv_api_tmpl else agents_views_conv_html_tmpl },
        .{ "{{db_section}}", if (no_db) agents_db_none_tmpl else if (use_pg) agents_db_pg_tmpl else agents_db_sqlite_tmpl },
        .{ "{{pg_port}}", port },
    };
    var out = try allocator.dupe(u8, agents_md_tmpl);
    for (vars) |v| {
        const next = try std.mem.replaceOwned(u8, allocator, out, v[0], v[1]);
        allocator.free(out);
        out = next;
    }
    return out;
}

test "renderAgentsMd: how the code is written, and its templates only for an app that has them" {
    const a = std.testing.allocator;
    const has = std.mem.indexOf;
    const views = try renderAgentsMd(a, "blog", false, false, false);
    defer a.free(views);
    const api = try renderAgentsMd(a, "blog", true, false, false);
    defer a.free(api);

    inline for (.{ views, api }) |text| try std.testing.expect(has(u8, text, "## How the code is written\n") != null);
    try std.testing.expect(has(u8, views, "What repeats is a component") != null);
    try std.testing.expect(has(u8, api, "What repeats is a component") == null);
}

test "renderAgentsMd: spider migrate only for a project with a database" {
    const a = std.testing.allocator;
    const has = std.mem.indexOf;
    const none = try renderAgentsMd(a, "blog", false, true, false);
    defer a.free(none);
    try std.testing.expect(has(u8, none, "spider migrate") == null);
    try std.testing.expect(has(u8, none, "{{") == null);
    inline for (.{ false, true }) |use_pg| {
        const with_db = try renderAgentsMd(a, "blog", false, false, use_pg);
        defer a.free(with_db);
        try std.testing.expect(has(u8, with_db, "| Apply migrations | `spider migrate` |\n") != null);
        try std.testing.expect(has(u8, with_db, "{{") == null);
    }
}

/// src/app_test.zig for the new project: a first test, and the function that
/// runs main() on a database made for the tests when the project has one.
pub fn renderAppTest(allocator: std.mem.Allocator, api_only: bool, no_db: bool, use_pg: bool) ![]u8 {
    const first_test = try fill(allocator,
        \\test "{{what}} answers" {
        \\    const app = try spider.testing.start({{run}});
        \\
        \\    var res = try app.get("{{path}}");
        \\    defer res.deinit();
        \\    try res.expectStatus(200);
        \\}
        \\
    , &.{
        .{ "{{what}}", if (api_only) "the health check" else "the home page" },
        .{ "{{path}}", if (api_only) "/up" else "/" },
        .{ "{{run}}", if (no_db) "main" else "run" },
    });
    defer allocator.free(first_test);
    const run_on_database = try fill(allocator,
        \\
        \\/// main() on an empty database, the one build.zig names for the tests{{note}}.
        \\fn run(init: std.process.Init) !void {
        \\    try spider.{{db}}.resetTestDatabase(init.gpa, init.io);
        \\    try main(init);
        \\}
        \\
    , &.{
        .{ "{{note}}", if (use_pg) ". Without a\n/// server they are skipped" else "" },
        .{ "{{db}}", if (use_pg) "pg" else "sqlite" },
    });
    defer allocator.free(run_on_database);
    return fill(allocator, app_test_tmpl, &.{
        .{ "{{std}}", if (no_db) "" else "const std = @import(\"std\");\n" },
        .{ "{{first_test}}", first_test },
        .{ "{{run}}", if (no_db) "" else run_on_database },
    });
}

test "renderAppTest: main() itself, on a test database when the project has one" {
    const a = std.testing.allocator;
    const has = std.mem.indexOf;

    inline for (.{ .{ false, "spider.sqlite" }, .{ true, "spider.pg" } }) |kind| {
        const text = try renderAppTest(a, false, false, kind[0]);
        defer a.free(text);
        try std.testing.expect(has(u8, text, "    try " ++ kind[1] ++ ".resetTestDatabase(init.gpa, init.io);\n    try main(init);\n") != null);
        try std.testing.expect(has(u8, text, "start(run)") != null);
        try std.testing.expect(has(u8, text, "app.get(\"/\")") != null);
        try std.testing.expect(has(u8, text, "{{") == null);
    }
    const api = try renderAppTest(a, true, true, false);
    defer a.free(api);
    try std.testing.expect(has(u8, api, "start(main)") != null);
    try std.testing.expect(has(u8, api, "app.get(\"/up\")") != null);
    try std.testing.expect(has(u8, api, "resetTestDatabase") == null);
    try std.testing.expect(has(u8, api, "{{") == null);
}

/// The build.zig of a new project: its kind (API or pages) and its database.
fn buildZigTemplate(api_only: bool, no_db: bool, use_pg: bool) []const u8 {
    if (api_only) return if (!no_db and use_pg) build_zig_api_pg_tmpl else build_zig_api_tmpl;
    if (no_db) return build_zig_tmpl;
    return if (use_pg) build_zig_pg_tmpl else build_zig_sqlite_tmpl;
}

/// The src/main.zig of a new project: the same one function in all of them,
/// with its database and the error handler of its kind. Caller owns it.
fn renderMain(allocator: std.mem.Allocator, api_only: bool, no_db: bool, use_pg: bool) ![]u8 {
    return fillMain(allocator, api_only, no_db, use_pg, true);
}

/// The main.zig of `--minimal`: the one of a project without a database,
/// with no parameter, since nothing in it uses the process's Init.
fn renderMinimalMain(allocator: std.mem.Allocator) ![]u8 {
    return fillMain(allocator, false, true, false, false);
}

/// main.zig; `takes_init` false leaves out the Init (and std) a project
/// without a database does not use.
fn fillMain(allocator: std.mem.Allocator, api_only: bool, no_db: bool, use_pg: bool, takes_init: bool) ![]u8 {
    return fill(allocator, main_zig_tmpl, &.{
        .{ "{{std}}", if (takes_init) "const std = @import(\"std\");\n" else "" },
        .{ "{{imports}}", if (no_db)
            "const features = @import(\"features\");\n"
        else if (use_pg)
            "const core = @import(\"core\");\nconst features = @import(\"features\");\nconst db = spider.pg;\n"
        else
            "const core = @import(\"core\");\nconst features = @import(\"features\");\nconst db = spider.sqlite;\n" },
        .{ "{{params}}", if (!takes_init) "" else if (no_db) "_: std.process.Init" else "init: std.process.Init" },
        .{
            "{{database}}",
            if (no_db) "" else
                \\    const allocator = init.arena.allocator();
                \\
                \\    try db.init(allocator, init.io, .{});
                \\    defer db.deinit();
                \\
                \\    try core.db.migrations.migrate(allocator);
                \\
                \\
        },
        .{ "{{errors}}", if (api_only) ".always_json = true" else ".template_not_found_is_404 = true" },
    });
}

/// `tmpl` with each name replaced by its text. Caller owns it.
fn fill(allocator: std.mem.Allocator, tmpl: []const u8, vars: []const [2][]const u8) ![]u8 {
    var out = try allocator.dupe(u8, tmpl);
    errdefer allocator.free(out);
    for (vars) |v| {
        const next = try std.mem.replaceOwned(u8, allocator, out, v[0], v[1]);
        allocator.free(out);
        out = next;
    }
    return out;
}

test "renderMain: one function, whatever the project" {
    const a = std.testing.allocator;
    const has = std.mem.indexOf;
    inline for (.{ false, true }) |api| {
        inline for (.{ .{ true, false }, .{ false, false }, .{ false, true } }) |kind| {
            const main = try renderMain(a, api, kind[0], kind[1]);
            defer a.free(main);
            try std.testing.expect(has(u8, main, "{{") == null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, main, "fn "));
            try std.testing.expectEqual(!kind[0], has(u8, main, "try core.db.migrations.migrate(allocator);") != null);
            try std.testing.expectEqual(api, has(u8, main, ".always_json = true") != null);
        }
    }
}

test "new: a project with pages registers its templates with addTemplates" {
    const has = std.mem.indexOf;
    inline for (.{ .{ false, false }, .{ false, true }, .{ true, false } }) |kind| {
        const build = buildZigTemplate(false, kind[0], kind[1]);
        try std.testing.expect(has(u8, build, "addTemplates(b, spider_dep, \"src\")") != null);
        try std.testing.expect(has(u8, build, "generate-templates") == null);
    }
}

test "new --api --pg: a PostgreSQL main.zig and build.zig, not the SQLite ones" {
    const a = std.testing.allocator;
    const has = std.mem.indexOf;
    const main_pg = try renderMain(a, true, false, true);
    defer a.free(main_pg);
    try std.testing.expect(has(u8, main_pg, "spider.pg") != null);
    try std.testing.expect(has(u8, main_pg, "sqlite") == null);
    const build_pg = buildZigTemplate(true, false, true);
    try std.testing.expect(has(u8, build_pg, ".pg = true") != null);
    try std.testing.expect(has(u8, build_pg, "core_mod.addImport(\"migrations\"") != null);
    try std.testing.expect(has(u8, build_pg, "sqlite") == null);
    try std.testing.expect(has(u8, buildZigTemplate(true, false, false), "{{sqlite_enabled}}") != null);
}

test "generated build.zig: the tests of the app have a database of their own" {
    const has = std.mem.indexOf;
    for ([_][]const u8{ build_zig_pg_tmpl, build_zig_api_pg_tmpl }) |tmpl|
        try std.testing.expect(has(u8, tmpl, "run_unit_tests.setEnvironmentVariable(\"PG_DB\", \"{{zon_name}}_test\");") != null);
    try std.testing.expect(has(u8, build_zig_sqlite_tmpl, sqlite_test_database) != null);
    try std.testing.expect(has(u8, build_zig_api_tmpl, "{{test_database}}") != null);
    try std.testing.expect(has(u8, build_zig_tmpl, "setEnvironmentVariable") == null);
}

test "the generated toast shows the event spider.errorHandler sends to htmx" {
    const has = std.mem.indexOf;
    // spider:toast is errorHandler's default `toast_event` (src/modules/errors.zig).
    try std.testing.expect(has(u8, toast_tmpl, "@spider:toast.window=\"$store.toast.fire($event.detail.message, $event.detail.type)\"") != null);
    try std.testing.expect(has(u8, toast_tmpl, "x-show=\"$store.toast.show\"") != null);
    try std.testing.expect(has(u8, stores_js_tmpl, "Alpine.store('toast'") != null);
}

/// The generated .env: `.env.example` with the JWT_SECRET placeholder
/// replaced by `secret`.
pub fn envFromExample(allocator: std.mem.Allocator, example: []const u8, secret: []const u8) ![]u8 {
    const placeholder = "JWT_SECRET=change_me_in_production";
    const line = try std.fmt.allocPrint(allocator, "JWT_SECRET={s}", .{secret});
    defer allocator.free(line);
    return std.mem.replaceOwned(u8, allocator, example, placeholder, line);
}

test "envFromExample: the example's settings with a generated JWT_SECRET" {
    const a = std.testing.allocator;
    inline for (.{ env_example_tmpl, env_example_pg_tmpl, env_example_nodb_tmpl }) |tmpl| {
        const out = try envFromExample(a, tmpl, "0123abcd");
        defer a.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\nJWT_SECRET=0123abcd\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "change_me") == null);
    }
}

test "each .env.example only has the settings of its database" {
    const has = std.mem.indexOf;
    try std.testing.expect(has(u8, env_example_tmpl, "SQLITE_PATH=db.sqlite") != null);
    try std.testing.expect(has(u8, env_example_tmpl, "PG_") == null);
    try std.testing.expect(has(u8, env_example_pg_tmpl, "PG_PORT={{pg_port}}") != null);
    try std.testing.expect(has(u8, env_example_pg_tmpl, "SQLITE") == null);
    try std.testing.expect(has(u8, env_example_nodb_tmpl, "PG_") == null);
    try std.testing.expect(has(u8, env_example_nodb_tmpl, "SQLITE") == null);
}

test "pgPort: stable for a name, inside 5433..5932, rendered into the templates" {
    try std.testing.expectEqual(pgPort("blog"), pgPort("blog"));
    for ([_][]const u8{ "blog", "shop", "posts", "a", "my_app_2" }) |name| {
        try std.testing.expect(pgPort(name) >= 5433 and pgPort(name) <= 5932);
    }
    try std.testing.expect(pgPort("blog") != pgPort("shop"));

    const a = std.testing.allocator;
    const compose = try render(a, docker_compose_tmpl, "blog", "blog", "0x0", "", "false");
    defer a.free(compose);
    var buf: [32]u8 = undefined;
    const mapping = try std.fmt.bufPrint(&buf, "\"{d}:5432\"", .{pgPort("blog")});
    try std.testing.expect(std.mem.indexOf(u8, compose, mapping) != null);
    try std.testing.expect(std.mem.indexOf(u8, compose, "{{") == null);
}

test "the generated Dockerfile builds with the official Zig release" {
    const has = std.mem.indexOf;
    try std.testing.expect(has(u8, dockerfile_tmpl, "llllollooll/zig") == null);
    try std.testing.expect(has(u8, dockerfile_tmpl, "https://ziglang.org/download/${ZIG_VERSION}/") != null);
    try std.testing.expect(has(u8, dockerfile_tmpl, "sha256sum -c") != null);
    try std.testing.expect(has(u8, dockerfile_tmpl, "ARG ZIG_VERSION=0.17.1") != null);
}

test "the generated .dockerignore keeps secrets and local builds out of the image" {
    inline for (.{ "\n.env\n", "\ndb.sqlite\n", "\nzig-pkg/\n", "\n.zig-cache/\n", "\nbin/\n" }) |line| {
        try std.testing.expect(std.mem.indexOf(u8, dockerignore_tmpl, line) != null);
    }
}

test "the generated .gitignore keeps the SQLite database out of git" {
    try std.testing.expect(std.mem.indexOf(u8, gitignore_tmpl, "\ndb.sqlite\n") != null);
}

test "the generated .gitignore keeps .env out of git" {
    try std.testing.expect(std.mem.indexOf(u8, gitignore_tmpl, "\n.env\n") != null);
}

fn writeFile(io: std.Io, dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        dir.createDirPath(io, parent) catch {};
    }
    const file = try dir.createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer: std.Io.File.Writer = .init(file, io, &buf);
    try writer.interface.writeAll(content);
    try writer.interface.flush();
}

/// The files of `--minimal` besides src/main.zig and src/app_test.zig, which
/// are the ones a project without a database gets. The feature is laid out
/// as every feature is; only its page and its controller are its own.
const minimal_files = .{
    .{ "build.zig", @embedFile("templates/minimal/build.zig.template") },
    .{ "build.zig.zon", @embedFile("templates/minimal/build.zig.zon.template") },
    .{ "spider.config.zig", spider_config_tmpl },
    .{ "src/features/mod.zig", features_mod_tmpl },
    .{ "src/features/home/mod.zig", home_mod_tmpl },
    .{ "src/features/home/routes.zig", home_routes_tmpl },
    .{ "src/features/home/routes_test.zig", home_routes_test_tmpl },
    .{ "src/features/home/controller.zig", @embedFile("templates/minimal/controller.zig.template") },
    .{ "src/features/home/views/index.html", @embedFile("templates/minimal/index.html.template") },
    .{ "src/features/home/views/Hello.html", @embedFile("templates/minimal/Hello.html.template") },
    .{ ".gitignore", @embedFile("templates/minimal/.gitignore.template") },
    .{ ".gitattributes", gitattributes_tmpl },
};

/// `spider new <name> --minimal`: main.zig as in every project, one feature
/// with a page and a component, its tests, and the build that checks and
/// embeds the templates. No database, Tailwind or Docker.
pub fn runMinimal(io: std.Io, allocator: std.mem.Allocator, app_name: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, app_name, .default_dir) catch |err| {
        if (err == error.PathAlreadyExists) {
            std.debug.print("error: directory '{s}' already exists\n", .{app_name});
            return error.DirExists;
        }
        return err;
    };
    errdefer {
        std.debug.print("  Cleaning up {s}/...\n", .{app_name});
        cwd.deleteTree(io, app_name) catch {};
    }
    // zig init gives the package its fingerprint.
    try runZigInit(io, app_name);
    var project_dir = try cwd.openDir(io, app_name, .{});
    defer project_dir.close(io);
    const fingerprint = try readFingerprint(io, allocator, project_dir);
    defer allocator.free(fingerprint);
    const zon_safe_name = try toZonSafe(allocator, app_name);
    defer allocator.free(zon_safe_name);

    std.debug.print("Creating {s}...\n", .{app_name});
    const main_zig = try renderMinimalMain(allocator);
    defer allocator.free(main_zig);
    try writeMinimal(io, project_dir, app_name, "src/main.zig", main_zig);
    inline for (minimal_files) |f| {
        const content = try render(allocator, f[1], app_name, zon_safe_name, fingerprint, "", "false");
        defer allocator.free(content);
        try writeMinimal(io, project_dir, app_name, f[0], content);
    }
    const app_test = try renderAppTest(allocator, false, true, false);
    defer allocator.free(app_test);
    try writeMinimal(io, project_dir, app_name, "src/app_test.zig", app_test);

    std.debug.print("Fetching Spider {s}...\n", .{spider_ref});
    try runZigFetch(io, allocator, app_name);

    std.debug.print("\nDone! Next steps:\n", .{});
    std.debug.print("  cd {s}\n", .{app_name});
    std.debug.print("  spider dev           ← builds, runs, and reloads the browser as you edit\n", .{});
    std.debug.print("  zig build run        ← or: one build, one run\n", .{});
}

fn writeMinimal(io: std.Io, project_dir: std.Io.Dir, app_name: []const u8, path: []const u8, content: []const u8) !void {
    try writeFile(io, project_dir, path, content);
    std.debug.print("  create  {s}/{s}\n", .{ app_name, path });
}

test "new --minimal: one feature, built with addTemplates and tested" {
    const has = std.mem.indexOf;
    const main_zig = try renderMinimalMain(std.testing.allocator);
    defer std.testing.allocator.free(main_zig);
    try std.testing.expect(std.mem.startsWith(u8, main_zig, "const spider = @import(\"spider\");\n"));
    try std.testing.expect(has(u8, main_zig, "pub fn main() !void {\n") != null);
    try std.testing.expect(has(u8, main_zig, "{{") == null);
    inline for (minimal_files) |f| {
        if (comptime std.mem.eql(u8, f[0], "build.zig")) {
            try std.testing.expect(has(u8, f[1], "addTemplates(b, spider_dep, \"src\")") != null);
            try std.testing.expect(has(u8, f[1], "b.path(\"src/features/mod.zig\")") != null);
            try std.testing.expect(has(u8, f[1], "b.path(\"src/app_test.zig\")") != null);
            try std.testing.expect(has(u8, f[1], "devStep(") != null);
        }
        if (comptime std.mem.eql(u8, f[0], "src/features/home/controller.zig"))
            try std.testing.expect(has(u8, f[1], "c.view(\"home/index\", .{ .name = \"World\" }, .{})") != null);
        if (comptime std.mem.eql(u8, f[0], "src/features/home/views/Hello.html"))
            try std.testing.expect(std.mem.startsWith(u8, f[1], "-- props: name!\n"));
    }
}

/// What the layouts use of `spider ui list`.
fn addComponents(io: std.Io, gpa: std.mem.Allocator, project_dir: std.Io.Dir, app_name: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app = try ui_components.App.open(io, arena.allocator(), project_dir);
    app.shown_under = try std.fmt.allocPrint(arena.allocator(), "{s}/", .{app_name});
    try ui_components.addMissing(&app, &.{ "theme-select", "confirm-dialog" });
}

pub fn run(io: std.Io, allocator: std.mem.Allocator, app_name: []const u8, ui_kit: ui_mod.Kit, skip_downloads: bool, api_only: bool, no_db: bool, use_pg: bool, with_pwa: bool, htmx_version: htmx.Version) !void {
    // check zig is available
    const zig_result = std.process.run(allocator, io, .{
        .argv = &.{ "zig", "version" },
    }) catch {
        std.debug.print("error: 'zig' command not found\n", .{});
        std.debug.print("Spider requires Zig 0.17.1.\n", .{});
        std.debug.print("Download at: https://ziglang.org/download/\n", .{});
        return error.ZigNotFound;
    };
    defer allocator.free(zig_result.stdout);
    defer allocator.free(zig_result.stderr);

    switch (zig_result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("error: 'zig version' returned exit code {d}\n", .{code});
            return error.ZigNotFound;
        },
        else => {
            std.debug.print("error: 'zig version' terminated abnormally\n", .{});
            return error.ZigNotFound;
        },
    }

    const zig_version = std.mem.trim(u8, zig_result.stdout, " \n\r\t");
    std.debug.print("Using Zig: {s}\n", .{zig_version});

    // --api skips frontend assets; --api does not force no-db
    const effective_no_db = no_db;
    const effective_skip = skip_downloads or api_only;

    const cwd = std.Io.Dir.cwd();

    cwd.createDir(io, app_name, .default_dir) catch |err| {
        if (err == error.PathAlreadyExists) {
            std.debug.print("error: directory '{s}' already exists\n", .{app_name});
            return error.DirExists;
        }
        return err;
    };

    // Registered first → runs second (after error is logged)
    errdefer {
        std.debug.print("  Cleaning up {s}/...\n", .{app_name});
        cwd.deleteTree(io, app_name) catch {};
    }

    // Registered second → runs first (LIFO), prints before cleanup
    var current_step: []const u8 = "unknown";
    var fail_err: anyerror = error.Unknown;
    errdefer std.debug.print("error: failed at step '{s}' — {s}\n", .{ current_step, @errorName(fail_err) });

    current_step = "zig init";
    runZigInit(io, app_name) catch |err| {
        fail_err = err;
        return err;
    };

    var project_dir = cwd.openDir(io, app_name, .{}) catch |err| {
        fail_err = err;
        return err;
    };
    defer project_dir.close(io);

    project_dir.createDirPath(io, "bin") catch {};
    project_dir.createDirPath(io, "public/js") catch {};
    project_dir.createDirPath(io, "public/css") catch {};

    if (!effective_skip) {
        std.debug.print("  Run 'spider install' to download frontend assets\n", .{});
    }

    current_step = "read fingerprint";
    const fingerprint = readFingerprint(io, allocator, project_dir) catch |err| {
        fail_err = err;
        return err;
    };
    defer allocator.free(fingerprint);

    const zon_safe_name = try toZonSafe(allocator, app_name);
    defer allocator.free(zon_safe_name);

    std.debug.print("Creating {s}...\n", .{app_name});

    const selected_build_zig_tmpl = buildZigTemplate(api_only, effective_no_db, use_pg);
    const selected_env_example_tmpl = if (effective_no_db) env_example_nodb_tmpl else if (use_pg) env_example_pg_tmpl else env_example_tmpl;

    // For API projects, use sqlite_enabled flag in build.zig.api.template
    const sqlite_enabled = if (api_only and !no_db) "true" else "false";

    const files = .{
        .{ "build.zig", selected_build_zig_tmpl },
        .{ "build.zig.zon", build_zon_tmpl },
        .{ "spider.config.zig", spider_config_tmpl },
        .{ "src/styles.css", styles_css_tmpl },
        .{ "src/core/mod.zig", core_mod_tmpl },
        .{ "src/features/mod.zig", features_mod_tmpl },
        .{ "src/features/home/mod.zig", home_mod_tmpl },
        .{ "src/shared/layouts/layout.html", layout_html_tmpl },
        .{ "src/shared/layouts/app.html", app_layout_html_tmpl },
        .{ "src/shared/layouts/reading.html", reading_layout_html_tmpl },
        .{ "src/shared/components/Head.html", head_tmpl },
        .{ "src/shared/components/NavBar.html", nav_bar_tmpl },
        .{ "src/shared/components/Toast.html", toast_tmpl },
        .{ "public/js/stores.js", stores_js_tmpl },
        .{ "src/features/home/views/index.html", home_index_tmpl },
        .{ "src/features/home/views/HomeLink.html", home_link_tmpl },
        .{ "src/features/home/controller.zig", home_controller_tmpl },
        .{ "src/features/home/routes.zig", home_routes_tmpl },
        .{ "src/features/home/routes_test.zig", home_routes_test_tmpl },
        .{ "Dockerfile", dockerfile_tmpl },
        .{ ".dockerignore", dockerignore_tmpl },
        .{ ".env.example", selected_env_example_tmpl },
        .{ ".gitignore", gitignore_tmpl },
        .{ ".gitattributes", gitattributes_tmpl },
    };

    const static_assets = .{
        .{ "public/images/logo.png", spider_logo_png },
        .{ "public/favicon.png", favicon_png },
        .{ "public/favicon.ico", favicon_ico },
    };

    current_step = "write files";
    if (api_only) {
        const api_files = .{
            .{ "build.zig", selected_build_zig_tmpl },
            .{ "build.zig.zon", build_zon_tmpl },
            .{ "spider.config.zig", spider_config_tmpl },
            .{ "src/core/mod.zig", core_mod_tmpl },
            .{ "src/features/mod.zig", features_mod_api_tmpl },
            .{ "Dockerfile", dockerfile_tmpl },
            .{ ".dockerignore", dockerignore_tmpl },
            .{ ".env.example", selected_env_example_tmpl },
            .{ ".gitignore", gitignore_tmpl },
            .{ ".gitattributes", gitattributes_tmpl },
        };
        inline for (api_files) |f| {
            const path = f[0];
            const tmpl = f[1];
            const content = render(allocator, tmpl, app_name, zon_safe_name, fingerprint, "", sqlite_enabled) catch |err| {
                fail_err = err;
                return err;
            };
            defer allocator.free(content);
            writeFile(io, project_dir, path, content) catch |err| {
                fail_err = err;
                return err;
            };
            std.debug.print("  create  {s}/{s}\n", .{ app_name, path });
        }
    } else {
        inline for (files) |f| {
            const path = f[0];
            const tmpl = f[1];
            const rendered = render(allocator, tmpl, app_name, zon_safe_name, fingerprint, "", sqlite_enabled) catch |err| {
                fail_err = err;
                return err;
            };
            defer allocator.free(rendered);
            // The pages load the htmx the project was asked for.
            const content = htmx.layout(allocator, rendered, htmx_version) catch |err| {
                fail_err = err;
                return err;
            };
            defer allocator.free(content);
            writeFile(io, project_dir, path, content) catch |err| {
                fail_err = err;
                return err;
            };
            std.debug.print("  create  {s}/{s}\n", .{ app_name, path });
        }
    }

    {
        const main_zig = renderMain(allocator, api_only, effective_no_db, use_pg) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(main_zig);
        writeFile(io, project_dir, "src/main.zig", main_zig) catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/src/main.zig\n", .{app_name});
    }

    // A first test that sends a request to the app (spider.testing.start).
    {
        const app_test = renderAppTest(allocator, api_only, effective_no_db, use_pg) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(app_test);
        writeFile(io, project_dir, "src/app_test.zig", app_test) catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/src/app_test.zig\n", .{app_name});
    }

    // The compose file only starts a PostgreSQL server: other projects have
    // no use for it.
    if (use_pg and !effective_no_db) {
        const compose = render(allocator, docker_compose_tmpl, app_name, zon_safe_name, fingerprint, "", sqlite_enabled) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(compose);
        writeFile(io, project_dir, "docker-compose.yml", compose) catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/docker-compose.yml (PostgreSQL on port {d})\n", .{ app_name, pgPort(app_name) });
    }

    if (!api_only) {
        // UI kit layer: templates use ui-* classes defined here (spider ui).
        // The app has colors of its own: addComponents writes src/theme.css.
        const ui_css = try ui_kit.cssFor(allocator, true);
        defer allocator.free(ui_css);
        writeFile(io, project_dir, "src/ui.css", ui_css) catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/src/ui.css (UI kit: {s})\n", .{ app_name, ui_kit.name });

        addComponents(io, allocator, project_dir, app_name) catch |err| {
            fail_err = err;
            return err;
        };

        if (with_pwa) {
            const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{app_name});
            defer allocator.free(prefix);
            @import("pwa.zig").add(io, allocator, project_dir, app_name, prefix) catch |err| {
                fail_err = err;
                return err;
            };
        }
    }

    {
        // .env ready to use: the same settings as .env.example (which is the
        // one to commit; .gitignore ignores .env) with its own random
        // JWT_SECRET. Without it `spider migrate` found no database until
        // the developer copied the file by hand.
        const example = render(allocator, selected_env_example_tmpl, app_name, zon_safe_name, fingerprint, "", sqlite_enabled) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(example);
        var secret: [32]u8 = undefined;
        std.Io.random(io, &secret);
        const hex = std.fmt.bytesToHex(secret, .lower);
        const env_content = envFromExample(allocator, example, &hex) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(env_content);
        writeFile(io, project_dir, ".env", env_content) catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/.env (local settings, git-ignored; JWT_SECRET generated)\n", .{app_name});
    }

    {
        // Guide for coding agents; CLAUDE.md just imports it (Claude Code reads CLAUDE.md).
        const agents_md = renderAgentsMd(allocator, app_name, api_only, effective_no_db, use_pg) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(agents_md);
        inline for (.{ .{ "AGENTS.md", agents_md }, .{ "CLAUDE.md", "@AGENTS.md\n" } }) |f| {
            writeFile(io, project_dir, f[0], f[1]) catch |err| {
                fail_err = err;
                return err;
            };
            std.debug.print("  create  {s}/{s}\n", .{ app_name, f[0] });
        }
    }

    if (!api_only) {
        inline for (static_assets) |f| {
            const path = f[0];
            const content = f[1];
            writeFile(io, project_dir, path, content) catch |err| {
                fail_err = err;
                return err;
            };
            std.debug.print("  create  {s}/{s}\n", .{ app_name, path });
        }
    }

    if (!effective_no_db and use_pg) {
        // The migrations are the files of this folder, built into the
        // binary (build.zig: spider.addMigrations): no list to keep.
        writeFile(io, project_dir, "src/core/db/migrations/.gitkeep", "") catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/src/core/db/migrations/\n", .{app_name});
    }

    if (!effective_no_db) {
        const selected_migrations_tmpl = if (use_pg) migrations_embedded_tmpl else migrations_zig_sqlite_tmpl;
        const migrations_content = render(allocator, selected_migrations_tmpl, app_name, zon_safe_name, fingerprint, if (use_pg) "pg" else "sqlite", sqlite_enabled) catch |err| {
            fail_err = err;
            return err;
        };
        defer allocator.free(migrations_content);
        writeFile(io, project_dir, "src/core/db/migrations.zig", migrations_content) catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/src/core/db/migrations.zig\n", .{app_name});

        // wire db/mod.zig into the module tree
        writeFile(io, project_dir, "src/core/db/mod.zig", "pub const migrations = @import(\"migrations.zig\");\n") catch |err| {
            fail_err = err;
            return err;
        };
        std.debug.print("  create  {s}/src/core/db/mod.zig\n", .{app_name});

        {
            const core_mod_content = try project_dir.readFileAlloc(io, "src/core/mod.zig", allocator, .limited(4096));
            defer allocator.free(core_mod_content);
            if (std.mem.indexOf(u8, core_mod_content, "pub const db") == null) {
                const updated = try std.mem.concat(allocator, u8, &.{ "pub const db = @import(\"db/mod.zig\");\n\n", core_mod_content });
                defer allocator.free(updated);
                writeFile(io, project_dir, "src/core/mod.zig", updated) catch |err| {
                    fail_err = err;
                    return err;
                };
                std.debug.print("  update  {s}/src/core/mod.zig\n", .{app_name});
            }
        }
    }

    if (!effective_skip) {
        // only compile CSS if tailwindcss is already installed
        const tailwind_exists = blk: {
            project_dir.access(io, "bin/tailwindcss", .{}) catch break :blk false;
            break :blk true;
        };

        if (tailwind_exists) {
            current_step = "compile css";
            var css_child = std.process.spawn(io, .{
                .argv = &.{ "./bin/tailwindcss", "-i", "src/styles.css", "-o", "public/css/app.css" },
                .cwd = .{ .path = app_name },
            }) catch |err| {
                fail_err = err;
                return err;
            };
            const css_term = css_child.wait(io) catch |err| {
                fail_err = err;
                return err;
            };
            switch (css_term) {
                .exited => |code| if (code != 0) {
                    fail_err = error.TailwindCompileFailed;
                    return error.TailwindCompileFailed;
                },
                else => {
                    fail_err = error.TailwindCompileFailed;
                    return error.TailwindCompileFailed;
                },
            }
            std.debug.print("  CSS compiled → public/css/app.css\n", .{});
        } else {
            std.debug.print("  CSS will be compiled on first 'zig build run'\n", .{});
        }
    }

    current_step = "fetch spider";
    std.debug.print("Fetching Spider {s}...\n", .{spider_ref});
    runZigFetch(io, allocator, app_name) catch |err| {
        fail_err = err;
        return err;
    };

    std.debug.print("\nDone! Next steps:\n", .{});
    std.debug.print("  cd {s}\n", .{app_name});
    if (use_pg and !effective_no_db) std.debug.print("  docker compose up -d db\n", .{});
    std.debug.print("  spider dev           ← builds, runs, and reloads the browser as you edit\n", .{});
    std.debug.print("  zig build run        ← or: one build, one run\n", .{});
    std.debug.print("                         (requires spider CLI in PATH — run: spider install)\n", .{});

    if (effective_skip) {
        std.debug.print("\nwarning: assets not downloaded, run `spider install` to download them.\n", .{});
    }
}
