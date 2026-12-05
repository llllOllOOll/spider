//! Who may call the routes of a generated feature: what its routes.zig and its
//! routes_test.zig say, for the login the app has.

const std = @import("std");
const fs_utils = @import("fs_utils.zig");
const Names = @import("names.zig").Names;
const renderNames = @import("feature.zig").renderNames;

const routes_tmpl = @embedFile("templates/feature/routes.zig.template");
const routes_api_tmpl = @embedFile("templates/feature/routes.zig.api.template");
const routes_test_tmpl = @embedFile("templates/feature/routes_test.zig.template");
const plain_routes_tmpl = @embedFile("templates/feature/plain/routes.zig.template");

/// What the app's routes are behind, read from src/main.zig: what decides
/// the access a generated feature declares.
pub const Auth = enum {
    /// No auth middleware: every route is open, defaults() stays commented.
    none,
    /// A provider (Keycloak, JWKS, a marked middleware): users carry roles,
    /// so the feature gets a role of its own.
    roles,
    /// `spider g auth` (spider.session): one `role` column per user, so the
    /// feature is for any logged-in user.
    session,
};

/// The auth `main_src` (a src/main.zig) sets up: the middlewares the
/// `route-access` convention looks for.
pub fn authOf(main_src: []const u8) Auth {
    if (std.mem.indexOf(u8, main_src, "spider.session.middleware()") != null) return .session;
    if (std.mem.indexOf(u8, main_src, "_auth.middleware()") != null or
        std.mem.indexOf(u8, main_src, "markAuthMiddleware") != null) return .roles;
    return .none;
}

const defaults_commented =
    "        // Who may use these routes. Once the app has auth (spider g auth),\n" ++
    "        // enable this and set the role; until then every route is open:\n" ++
    "        // .defaults(.{ .roles = &.{\"{{plural}}_admin\"} })\n";

/// The defaults() lines of a feature's routes.zig for `auth`.
fn defaultsLines(auth: Auth) []const u8 {
    return switch (auth) {
        .none => defaults_commented,
        .roles => "        // Who may use these routes: adjust the role (or use .org_roles).\n" ++
            "        .defaults(.{ .roles = &.{\"{{plural}}_admin\"} })\n",
        .session => "        // Who may use these routes: any logged-in user. For a role, use\n" ++
            "        // .roles = &.{\"admin\"} (the role column of the users table).\n" ++
            "        .defaults(.{ .authenticated = true })\n",
    };
}

/// The access column of routes_test.zig for routes declared with `auth`.
fn accessLabel(allocator: std.mem.Allocator, auth: Auth, plural: []const u8) ![]u8 {
    return switch (auth) {
        .none => allocator.dupe(u8, "-"),
        .roles => std.fmt.allocPrint(allocator, "roles:{s}_admin", .{plural}),
        .session => allocator.dupe(u8, "authenticated"),
    };
}

/// routes.zig with its defaults() line: active when the app has auth,
/// commented out otherwise (a role nobody can hold would answer 403 to
/// every request until auth exists).
pub fn renderRoutes(arena: std.mem.Allocator, names: Names, auth: Auth, api: bool) ![]const u8 {
    const tmpl = if (api) routes_api_tmpl else routes_tmpl;
    return renderNames(arena, try std.mem.replaceOwned(u8, arena, tmpl, "{{defaults}}", defaultsLines(auth)), names);
}

/// routes.zig of a feature without a table (`--no-db`): its one page, with
/// the same defaults() as a feature with one.
pub fn renderPlainRoutes(arena: std.mem.Allocator, names: Names, auth: Auth) ![]const u8 {
    return renderNames(arena, try std.mem.replaceOwned(u8, arena, plain_routes_tmpl, "{{defaults}}", defaultsLines(auth)), names);
}

/// For `spider g auth`: each feature whose routes.zig still has the
/// commented defaults() it was generated with gets the access `auth` gives
/// (what `spider g feature` writes in an app with that auth), and its
/// routes_test.zig the matching access column. Without it, every such
/// route would fail the `route-access` convention. A feature edited by
/// hand is left alone and named.
pub fn closeFeatures(io: std.Io, allocator: std.mem.Allocator, root_dir: std.Io.Dir, auth: Auth) !void {
    var features = root_dir.openDir(io, "src/features", .{ .iterate = true }) catch return;
    defer features.close(io);
    var it = features.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or std.mem.eql(u8, entry.name, "auth")) continue;
        var dir = features.openDir(io, entry.name, .{}) catch continue;
        defer dir.close(io);
        const routes = dir.readFileAlloc(io, "routes.zig", allocator, .limited(256 * 1024)) catch continue;
        defer allocator.free(routes);
        const closed = (try closeRoutes(allocator, routes, auth)) orelse {
            if (!declaresAnyAccess(routes))
                std.debug.print("  note: src/features/{s}/routes.zig declares no access: add a defaults(...) (spider check)\n", .{entry.name});
            continue;
        };
        defer allocator.free(closed.routes);
        defer allocator.free(closed.label);
        try fs_utils.writeFile(io, dir, "routes.zig", closed.routes);
        std.debug.print("  update  src/features/{s}/routes.zig (defaults: {s})\n", .{ entry.name, closed.label });
        const tests = dir.readFileAlloc(io, "routes_test.zig", allocator, .limited(256 * 1024)) catch continue;
        defer allocator.free(tests);
        const row_end = "\", \"-\" },\n";
        if (std.mem.indexOf(u8, tests, row_end) == null) continue;
        const new_end = try std.fmt.allocPrint(allocator, "\", \"{s}\" }},\n", .{closed.label});
        defer allocator.free(new_end);
        const new_tests = try std.mem.replaceOwned(u8, allocator, tests, row_end, new_end);
        defer allocator.free(new_tests);
        try fs_utils.writeFile(io, dir, "routes_test.zig", new_tests);
        std.debug.print("  update  src/features/{s}/routes_test.zig\n", .{entry.name});
    }
}

/// Whether `routes` names any access key: a feature that does not cannot
/// pass the `route-access` convention once the app has auth.
fn declaresAnyAccess(routes: []const u8) bool {
    for ([_][]const u8{ ".defaults(", ".public", ".authenticated", ".roles", ".org_roles", ".policy" }) |key| {
        if (std.mem.indexOf(u8, routes, key) != null) return true;
    }
    return false;
}

const Closed = struct { routes: []u8, label: []u8 };

/// `routes` with its generated, commented defaults() made active for
/// `auth`; null when it has no such lines (edited, or already active).
fn closeRoutes(allocator: std.mem.Allocator, routes: []const u8, auth: Auth) !?Closed {
    const head_end = std.mem.indexOf(u8, defaults_commented, "        // .defaults(").?;
    const head = defaults_commented[0..head_end];
    const start = std.mem.indexOf(u8, routes, head) orelse return null;
    const line = routes[start + head.len ..];
    const prefix = "        // .defaults(.{ .roles = &.{\"";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const plural_end = std.mem.indexOfPos(u8, line, prefix.len, "_admin\"} })\n") orelse return null;
    const plural = line[prefix.len..plural_end];
    const end = start + head.len + plural_end + "_admin\"} })\n".len;
    const active = try std.mem.replaceOwned(u8, allocator, defaultsLines(auth), "{{plural}}", plural);
    defer allocator.free(active);
    const out = try std.mem.concat(allocator, u8, &.{ routes[0..start], active, routes[end..] });
    errdefer allocator.free(out);
    return .{ .routes = out, .label = try accessLabel(allocator, auth, plural) };
}

/// The routes the templates register (method, path after the prefix), in
/// the order routes.zig lists them.
const html_routes = [_][2][]const u8{
    .{ "GET", "" },         .{ "GET", "/new" },         .{ "GET", "/:id/edit" },
    .{ "POST", "/create" }, .{ "POST", "/:id/update" }, .{ "POST", "/:id/delete" },
};
const plain_routes = [_][2][]const u8{.{ "GET", "" }};
const api_routes = [_][2][]const u8{
    .{ "GET", "" }, .{ "GET", "/:id" }, .{ "POST", "" }, .{ "PUT", "/:id" }, .{ "DELETE", "/:id" },
};

/// routes_test.zig: the access table matching routes.zig as generated
/// (what defaults() gives for the app's auth, "-" without).
pub fn renderRoutesTest(arena: std.mem.Allocator, names: Names, auth: Auth, api: bool) ![]const u8 {
    return routesTest(arena, names, auth, if (api) &api_routes else &html_routes);
}

/// routes_test.zig of a feature without a table.
pub fn renderPlainRoutesTest(arena: std.mem.Allocator, names: Names, auth: Auth) ![]const u8 {
    return routesTest(arena, names, auth, &plain_routes);
}

fn routesTest(arena: std.mem.Allocator, names: Names, auth: Auth, routes: []const [2][]const u8) ![]const u8 {
    const access = try accessLabel(arena, auth, names.plural);
    var rows: std.ArrayList(u8) = .empty;
    for (routes) |route| {
        try rows.print(arena, "        .{{ \"{s}\", \"/{s}{s}\", \"{s}\" }},\n", .{ route[0], names.plural, route[1], access });
    }
    return renderNames(arena, try std.mem.replaceOwned(u8, arena, routes_test_tmpl, "{{rows}}", rows.items), names);
}

const t = std.testing;

const test_names: Names = .{ .singular = "post", .plural = "posts", .type = "Post", .label = "post", .labels = "posts" };

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "renderRoutesTest: one row per generated route, access matching defaults()" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const open = try renderRoutesTest(arena.allocator(), test_names, .none, false);
    const closed = try renderRoutesTest(arena.allocator(), test_names, .roles, true);
    const session = try renderRoutesTest(arena.allocator(), test_names, .session, false);

    try t.expect(has(open, "        .{ \"POST\", \"/posts/:id/delete\", \"-\" },\n"));
    try t.expect(has(open, "test \"posts: method, path and access\""));
    try t.expectEqual(6, std.mem.count(u8, open, "        .{ \""));
    try t.expect(has(closed, "        .{ \"PUT\", \"/posts/:id\", \"roles:posts_admin\" },\n"));
    try t.expectEqual(5, std.mem.count(u8, closed, "        .{ \""));
    try t.expect(has(session, "        .{ \"GET\", \"/posts\", \"authenticated\" },\n"));
}

test "renderRoutes: defaults() active only when the app has auth" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const open = try renderRoutes(arena.allocator(), test_names, .none, false);
    const closed = try renderRoutes(arena.allocator(), test_names, .roles, true);
    const session = try renderRoutes(arena.allocator(), test_names, .session, false);

    try t.expect(has(open, "        // .defaults(.{ .roles = &.{\"posts_admin\"} })\n"));
    try t.expect(has(open, "Group.init(\"/posts\")"));
    try t.expect(has(closed, "\n        .defaults(.{ .roles = &.{\"posts_admin\"} })\n"));
    try t.expect(has(closed, ".put(\"/:id\", controller.update, .{})"));
    try t.expect(has(session, "\n        .defaults(.{ .authenticated = true })\n"));
    inline for (.{ open, closed, session }) |text| try t.expect(!has(text, "{{"));
}

test "every generated route is in the table, and the other way around" {
    inline for (.{ .{ routes_tmpl, html_routes }, .{ routes_api_tmpl, api_routes }, .{ plain_routes_tmpl, plain_routes } }) |kind| {
        var registered: usize = 0;
        inline for (.{ ".get(\"", ".post(\"", ".put(\"", ".delete(\"" }) |call| registered += std.mem.count(u8, kind[0], call);
        try t.expectEqual(kind[1].len, registered);
        for (kind[1]) |route| try t.expect(has(kind[0], route[1]));
    }
}

test "authOf: a provider middleware, a session, none" {
    try t.expectEqual(Auth.roles, authOf("        .use(keycloak_auth.middleware())\n"));
    try t.expectEqual(Auth.session, authOf("        .use(spider.session.middleware())\n"));
    try t.expectEqual(Auth.none, authOf("        .use(spider.logger)\n"));
}

test "closeRoutes: the generated commented defaults() becomes the auth's, an edited one is left" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const open = try renderRoutes(a, test_names, .none, false);
    inline for (.{ Auth.session, Auth.roles }) |auth| {
        const closed = (try closeRoutes(a, open, auth)).?;
        try t.expectEqualStrings(try renderRoutes(a, test_names, auth, false), closed.routes);
    }
    const edited = try std.mem.replaceOwned(u8, a, open, "// .defaults(", "// .defaults (");
    try t.expectEqual(null, try closeRoutes(a, edited, .session));
}
