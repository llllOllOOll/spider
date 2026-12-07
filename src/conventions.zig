//! A Spider app's conventions, checked — so code that "looks like it works"
//! but routes, styles or protects things the wrong way fails with a file,
//! a line and the fix, instead of relying on everyone (or every coding
//! agent) having read the docs.
//!
//! Used by `spider check` and, in generated apps, by a test in src/app_test.zig
//! (`spider.testing.expectConventions()`), so `zig build test` enforces it.
//!
//! Errors:
//!   route-outside-routes   a route registered outside src/features/<f>/routes.zig
//!   kit-class              a UI kit class (btn, card, ...) in a template instead of ui-*
//!   icon-set               an icon class from a set src/styles.css doesn't load
//!   bool-attr              disabled/checked/selected/... given "{ expr }" (on even when false)
//!   feature-not-registered a feature folder missing from src/features/mod.zig
//!   template-syntax        a template that does not parse (the page answers 500)
//!   theme-contrast         a text color of src/theme.css hard to read on its surface
//!   component-props        a call to a component that declares its props
//!                          (`-- props:`) with a prop it does not declare, or a
//!                          literal of the wrong type (`year="x"` for `year: int`)
//!   route-access           with auth, a route that declares no access (roles /
//!                          org_roles / public / authenticated / policy, itself or
//!                          through its group's defaults())
//! Warnings:
//!   inline-style           style="..." in a template (fine: display:none for Alpine,
//!                          a value from the data `{ x }`, the safe area `env(...)`)
//!   component-required     a call that does not give a required prop (fine only
//!                          when the caller's scope has a value of that name)
//!   component-no-props     a component file that is called but has no `-- props:`
//!                          line (its calls go unchecked; it sees all of its caller)
//!   inline-svg             <svg> pasted in a template instead of an icon class
//!                          (fine: <svg data-graphic> for a chart, illustration, logo)
//!   routes-test            a feature with routes.zig but no routes_test.zig
//!   polling                a page that asks the server for new data on a timer
//!                          (hx-trigger="every ...", a setInterval that makes a
//!                          request) instead of listening to an SSE stream

const std = @import("std");
const slashPath = @import("internal/paths.zig").slashPath;
const template_parser = @import("render/parser.zig");
const props_decl = @import("render/props_decl.zig");
const ast = @import("render/ast.zig");
const theme_contrast = @import("theme_contrast.zig");

/// How serious an issue is. `err` fails `spider check` and
/// `spider.testing.expectConventions()`; `warn` is only listed, and fails
/// `spider check --strict`.
pub const Severity = enum { err, warn };

/// One broken convention: where it is, which rule, and how to fix it.
pub const Issue = struct {
    severity: Severity,
    /// Relative to the project root.
    path: []const u8,
    /// Line number in the file, starting at 1.
    line: usize,
    /// The name of the rule, as listed at the top of this file (`kit-class`, `route-access`, ...).
    rule: []const u8,
    /// What is wrong, in a sentence.
    message: []const u8,
    /// What to do about it.
    fix: []const u8,
};

/// The issues found by a check. Start with `.{ .arena = arena }`; everything
/// it holds is allocated there.
///
/// ```zig
/// var report: conventions.Report = .{ .arena = arena.allocator() };
/// try conventions.check(io, arena.allocator(), root, &report);
/// ```
pub const Report = struct {
    /// Where the issues and their texts are allocated.
    arena: std.mem.Allocator,
    /// The issues, in the order they were found.
    issues: std.ArrayListUnmanaged(Issue) = .empty,

    /// Adds an issue. `path` is copied and the message is formatted into the
    /// report's arena; `rule` and `fix` are kept as given.
    pub fn add(r: *Report, severity: Severity, path: []const u8, line: usize, rule: []const u8, comptime msg_fmt: []const u8, msg_args: anytype, fix: []const u8) !void {
        try r.issues.append(r.arena, .{
            .severity = severity,
            .path = try r.arena.dupe(u8, path),
            .line = line,
            .rule = rule,
            .message = try std.fmt.allocPrint(r.arena, msg_fmt, msg_args),
            .fix = fix,
        });
    }

    /// Number of issues of the given severity.
    pub fn count(r: Report, severity: Severity) usize {
        var n: usize = 0;
        for (r.issues.items) |i| {
            if (i.severity == severity) n += 1;
        }
        return n;
    }

    /// Writes each issue as "src/x.html:12: error [kit-class]: ...\n    fix: ...",
    /// errors first, then a line with the two counts.
    pub fn write(r: Report, w: *std.Io.Writer) !void {
        for ([_]Severity{ .err, .warn }) |sev| {
            for (r.issues.items) |i| {
                if (i.severity != sev) continue;
                try w.print("{s}:{d}: {s} [{s}]: {s}\n    fix: {s}\n", .{ i.path, i.line, if (sev == .err) "error" else "warning", i.rule, i.message, i.fix });
            }
        }
        try w.print("{d} error(s), {d} warning(s)\n", .{ r.count(.err), r.count(.warn) });
    }
};

// ── Checks over the project tree ────────────────────────────────────────

/// Checks the app whose project directory is `root`: every `.zig` and `.html`
/// file under `src/`, and the features under `src/features/`. Issues are
/// added to `report`; an app without a `src/` directory adds none. The
/// `route-access` rule runs only when `src/main.zig` shows an auth
/// middleware. Fails only on an allocation or a directory read error.
pub fn check(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir, report: *Report) !void {
    const main_src = readOrEmpty(io, arena, root, "src/main.zig");
    const styles = readOrEmpty(io, arena, root, "src/styles.css");
    const has_ui_layer = if (root.access(io, "src/ui.css", .{})) |_| true else |_| false;
    const has_auth = std.mem.indexOf(u8, main_src, "_auth.middleware()") != null or
        std.mem.indexOf(u8, main_src, "spider.session.middleware()") != null or
        std.mem.indexOf(u8, main_src, "markAuthMiddleware") != null;

    var src = root.openDir(io, "src", .{ .iterate = true }) catch return;
    defer src.close(io);
    var walker = try src.walk(arena);
    defer walker.deinit();
    var templates: std.ArrayList(Source) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // '/' on every system (the walk gives '\' on Windows): the rules
        // below match paths such as "/routes.zig".
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.allocPrint(arena, "src/{s}", .{slashPath(entry.path, std.fs.path.sep, &rel_buf)});
        const text = src.readFileAlloc(io, entry.path, arena, .limited(8 * 1024 * 1024)) catch continue;
        if (std.mem.endsWith(u8, path, ".zig")) {
            if (std.mem.endsWith(u8, path, "embedded_templates.zig")) continue;
            if (std.mem.endsWith(u8, path, "/routes.zig")) {
                if (has_auth) try checkRouteAccess(report, path, text);
            } else if (!std.mem.endsWith(u8, path, "_test.zig")) {
                try checkRoutesOutside(report, path, text);
            }
        } else if (std.mem.endsWith(u8, path, ".html")) {
            try checkTemplate(report, path, text, styles, has_ui_layer);
            try templates.append(arena, .{ .path = path, .text = text });
        } else if (std.mem.endsWith(u8, path, ".js")) {
            try checkPolling(report, path, text);
        }
    }
    try checkComponentProps(report, templates.items);
    try checkScripts(io, arena, root, report);
    try checkTheme(report, readOrEmpty(io, arena, root, "src/theme.css"));
    try checkFeatures(io, arena, root, report);
}

/// The `polling` rule for the app's own scripts under public/js (the
/// `.min.js` files there are libraries, left alone).
fn checkScripts(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir, report: *Report) !void {
    var js = root.openDir(io, "public/js", .{ .iterate = true }) catch return;
    defer js.close(io);
    var walker = try js.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".js") or std.mem.endsWith(u8, entry.path, ".min.js")) continue;
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.allocPrint(arena, "public/js/{s}", .{slashPath(entry.path, std.fs.path.sep, &rel_buf)});
        const text = js.readFileAlloc(io, entry.path, arena, .limited(8 * 1024 * 1024)) catch continue;
        try checkPolling(report, path, text);
    }
}

/// The `theme-contrast` rule: a text color of src/theme.css that is hard to
/// read on the color it goes on.
pub fn checkTheme(report: *Report, css: []const u8) !void {
    for (try theme_contrast.problems(report.arena, css)) |p| {
        const scheme = if (p.scheme.len == 0) "" else try std.fmt.allocPrint(report.arena, ", scheme {s}", .{p.scheme});
        try report.add(.err, "src/theme.css", p.line, "theme-contrast", "`{s}` on `{s}` has a contrast of {d:.2} ({t}{s}); text needs 4.5", .{ p.pair.text, p.pair.on, p.ratio, p.mode, scheme }, "make one of the two colors lighter or darker");
    }
}

/// A template file: its path from the project root and its text.
pub const Source = struct { path: []const u8, text: []const u8 };

/// `UserCard`, `user_card`, `user-card` and `UserCard.html` all name the
/// same component.
fn componentKey(alc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (c == '-') {
            try out.append(alc, '_');
        } else if (std.ascii.isUpper(c)) {
            if (i > 0) try out.append(alc, '_');
            try out.append(alc, std.ascii.toLower(c));
        } else try out.append(alc, c);
    }
    return out.toOwnedSlice(alc);
}

/// The `component-props` / `component-required` rules: every call to a
/// component that declares its props, in every template, against the
/// declaration; and `component-no-props`: a component file that is called
/// and declares nothing. A component's file is found by name as Spider finds it
/// (`<BookCard />` is BookCard.html or book_card.html).
pub fn checkComponentProps(report: *Report, templates: []const Source) !void {
    const alc = report.arena;
    var decls: std.StringHashMapUnmanaged(props_decl.Decl) = .{};
    for (templates) |tpl| {
        const d = (props_decl.parse(alc, tpl.text) catch continue) orelse continue; // a bad header is a template-syntax error
        const base = std.fs.path.stem(tpl.path);
        try decls.put(alc, try componentKey(alc, base), d);
    }
    var called: std.StringHashMapUnmanaged(void) = .{};
    // The templates by file name, as written (`AgendaPanel`, `agenda_panel`).
    var stems: std.StringHashMapUnmanaged(void) = .{};
    for (templates) |tpl| try stems.put(alc, std.fs.path.stem(tpl.path), {});
    for (templates) |tpl| {
        if (std.mem.startsWith(u8, tpl.text, "-- doc")) continue;
        var parser = template_parser.Parser.init(alc, tpl.text);
        parser.log_failure = false;
        const parsed = parser.parse() catch continue; // reported by template-syntax
        var cursor: std.StringHashMapUnmanaged(usize) = .{};
        // What the renderer does: a root-level `<Name>...</Name>` with
        // content, under a name no template has, defines an inline
        // component; it is not a call (the calls inside it are).
        for (parsed.nodes) |node| {
            if (node == .component and !node.component.self_closing and node.component.slot_content != null and
                !stems.contains(node.component.name))
            {
                var sp = template_parser.Parser.init(alc, node.component.slot_content.?);
                sp.log_failure = false;
                const inner = sp.parse() catch continue;
                try checkCalls(report, &decls, &cursor, &called, tpl, inner.nodes);
            } else try checkCalls(report, &decls, &cursor, &called, tpl, &.{node});
        }
    }
    // A component file that is called but declares nothing: its calls are
    // not checked, and it sees every name of its caller.
    for (templates) |tpl| {
        if (props_decl.headerLine(tpl.text) != null) continue;
        const key = try componentKey(alc, std.fs.path.stem(tpl.path));
        if (!called.contains(key) or decls.contains(key)) continue;
        try report.add(.warn, tpl.path, 1, "component-no-props", "component <{s}> has no `-- props:` line: c.view does not check its calls, and it reads any name of its caller", .{std.fs.path.stem(tpl.path)}, "start it with `-- props: name!, count: int, ...` (the props it takes; `-- props:` alone when it only takes a slot)");
    }
}

fn checkCalls(report: *Report, decls: *const std.StringHashMapUnmanaged(props_decl.Decl), cursor: *std.StringHashMapUnmanaged(usize), called: *std.StringHashMapUnmanaged(void), tpl: Source, nodes: []const ast.Node) anyerror!void {
    const alc = report.arena;
    for (nodes) |node| switch (node) {
        .if_node => |n| {
            try checkCalls(report, decls, cursor, called, tpl, n.then_body);
            if (n.else_body) |eb| try checkCalls(report, decls, cursor, called, tpl, eb);
        },
        .for_node => |n| try checkCalls(report, decls, cursor, called, tpl, n.body),
        .component => |c| {
            try called.put(alc, try componentKey(alc, c.name), {});
            if (decls.get(try componentKey(alc, c.name))) |decl| {
                const line = try callLine(alc, cursor, tpl.text, c.name);
                for (c.props) |prop| {
                    const message = (try decl.problem(alc, c.name, prop)) orelse continue;
                    try report.add(.err, tpl.path, line, "component-props", "{s}", .{message}, "use what the component's `-- props:` line declares, or declare it there");
                }
                for (decl.props) |declared| {
                    if (!declared.required) continue;
                    var given = false;
                    for (c.props) |prop| {
                        if (std.mem.eql(u8, prop.name, declared.name)) given = true;
                    }
                    if (!given) {
                        try report.add(.warn, tpl.path, line, "component-required", "<{s}> needs prop `{s}` and this call does not give it (fine only if this template's data has a value named `{s}`)", .{ c.name, declared.name, declared.name }, "pass it: <Name prop=\"{ value }\" />");
                    }
                }
            }
            if (c.slot_content) |sc| {
                var sp = template_parser.Parser.init(alc, sc);
                sp.log_failure = false;
                const inner = sp.parse() catch continue;
                try checkCalls(report, decls, cursor, called, tpl, inner.nodes);
            }
        },
        else => {},
    };
}

/// The line of the next `<Name` call in `text` (calls are met in order).
fn callLine(alc: std.mem.Allocator, cursor: *std.StringHashMapUnmanaged(usize), text: []const u8, name: []const u8) !usize {
    const needle = try std.fmt.allocPrint(alc, "<{s}", .{name});
    const from = cursor.get(name) orelse 0;
    const at = std.mem.indexOfPos(u8, text, from, needle) orelse return 1;
    try cursor.put(alc, name, at + needle.len);
    return 1 + std.mem.count(u8, text[0..at], "\n");
}

fn readOrEmpty(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir, path: []const u8) []const u8 {
    return root.readFileAlloc(io, path, arena, .limited(8 * 1024 * 1024)) catch "";
}

fn checkFeatures(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir, report: *Report) !void {
    const registry = readOrEmpty(io, arena, root, "src/features/mod.zig");
    var features = root.openDir(io, "src/features", .{ .iterate = true }) catch return;
    defer features.close(io);
    var it = features.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var dir = features.openDir(io, entry.name, .{}) catch continue;
        defer dir.close(io);
        const has = struct {
            fn f(i: std.Io, d: std.Io.Dir, name: []const u8) bool {
                d.access(i, name, .{}) catch return false;
                return true;
            }
        }.f;
        if (has(io, dir, "mod.zig")) {
            const import = try std.fmt.allocPrint(arena, "\"{s}/mod.zig\"", .{entry.name});
            if (std.mem.indexOf(u8, registry, import) == null) {
                const path = try std.fmt.allocPrint(arena, "src/features/{s}/mod.zig", .{entry.name});
                try report.add(.err, path, 1, "feature-not-registered", "feature '{s}' isn't in src/features/mod.zig: its routes aren't mounted and its tests don't run", .{entry.name}, "add `pub const <name> = @import(\"<name>/mod.zig\");` to src/features/mod.zig");
            }
        }
        if (has(io, dir, "routes.zig") and !has(io, dir, "routes_test.zig")) {
            const path = try std.fmt.allocPrint(arena, "src/features/{s}/routes.zig", .{entry.name});
            try report.add(.warn, path, 1, "routes-test", "feature '{s}' has no routes_test.zig pinning its method/path/access table", .{entry.name}, "add routes_test.zig with spider.testing.expectRoutes(routes.build(), &.{ ... }) and import it from mod.zig's test block");
        }
    }
}

// ── Per-file rules (pure: text in, issues out) ─────────────────────────

const route_methods = [_][]const u8{ ".get(", ".post(", ".put(", ".delete(", ".patch(", ".head(", ".sse(", ".sseWith(", ".ws(" };

fn lineOf(text: []const u8, index: usize) usize {
    return std.mem.count(u8, text[0..index], "\n") + 1;
}

fn isComment(text: []const u8, index: usize) bool {
    var start = index;
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    return std.mem.startsWith(u8, std.mem.trimStart(u8, text[start..index], " \t"), "//");
}

/// Reports each `.get("/path", ...)` & co. in `text` (rule
/// `route-outside-routes`): for the `.zig` files that are not a routes.zig.
/// c.params.get("id") and friends don't start their string with '/', so
/// they don't match; neither do commented-out lines.
pub fn checkRoutesOutside(report: *Report, path: []const u8, text: []const u8) !void {
    for (route_methods) |m| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, m)) |at| {
            from = at + m.len;
            const rest = std.mem.trimStart(u8, text[from..], " \t\r\n");
            if (!std.mem.startsWith(u8, rest, "\"/")) continue;
            if (isComment(text, at)) continue;
            try report.add(.err, path, lineOf(text, at), "route-outside-routes", "route registered here, outside a feature's routes.zig", .{}, "move it to src/features/<feature>/routes.zig (a spider.Group returned by a pub fn): mount(features) mounts it, and its access is declared next to it");
        }
    }
}

fn hasAccessKey(text: []const u8) bool {
    for ([_][]const u8{ ".roles", ".org_roles", ".public", ".authenticated", ".policy" }) |k| {
        if (std.mem.indexOf(u8, text, k) != null) return true;
    }
    return false;
}

/// Whether a route or defaults() call declares access: in the call itself,
/// or through a constant it passes (`const admin = .{ .roles = ... };` in the
/// same file). A config the file can't resolve (a constant from another
/// file) counts as declared: this check stays free of false alarms, and
/// `spider routes --check` checks the running app exactly.
fn declaresAccess(file: []const u8, call: []const u8) bool {
    if (hasAccessKey(call)) return true;
    // The last argument: the config.
    const inner = std.mem.trim(u8, call, "() \t\r\n");
    const last_comma = std.mem.lastIndexOfScalar(u8, inner, ',');
    const arg = std.mem.trim(u8, if (last_comma) |c| inner[c + 1 ..] else inner, " \t\r\n");
    if (arg.len == 0 or arg[0] == '.') return false; // a literal .{...} without access keys
    for (arg) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return true; // other_file.config
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, file, from, "const ")) |at| {
        from = at + 6;
        const rest = file[from..];
        if (!std.mem.startsWith(u8, rest, arg)) continue;
        const after = std.mem.trimStart(u8, rest[arg.len..], " \t");
        if (!std.mem.startsWith(u8, after, "=")) continue;
        const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
        return hasAccessKey(rest[0..end]);
    }
    return true; // not found here: an import or a parameter
}

/// The text of the call starting at `open` (the '('), up to its matching ')'.
fn callText(text: []const u8, open: usize) []const u8 {
    var depth: usize = 0;
    var i = open;
    var in_string = false;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (in_string) {
            if (ch == '\\') i += 1 else if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return text[open .. i + 1];
            },
            else => {},
        }
    }
    return text[open..];
}

/// With auth, every route in a routes.zig must say who may call it: in its
/// own config, or through the `defaults()` of its group. `text` is the
/// file, `path` the name reported. A plain `.sse(` or `.ws(` route is
/// always reported: it takes no config. The check reads the source as
/// text; `spider routes --check` checks the running app exactly.
pub fn checkRouteAccess(report: *Report, path: []const u8, text: []const u8) !void {
    // Each Group.init(...) starts a group; its defaults() applies to the
    // routes after it, up to the next group.
    var groups: std.ArrayListUnmanaged(usize) = .empty;
    defer groups.deinit(report.arena);
    try groups.append(report.arena, 0);
    var g_from: usize = 0;
    while (std.mem.indexOfPos(u8, text, g_from, "Group.init(")) |at| {
        try groups.append(report.arena, at);
        g_from = at + 1;
    }
    try groups.append(report.arena, text.len);

    for (groups.items[0 .. groups.items.len - 1], groups.items[1..]) |start, end| {
        const segment = text[start..end];
        var group_default = false;
        var d_from: usize = 0;
        while (std.mem.indexOfPos(u8, segment, d_from, ".defaults(")) |d| {
            d_from = d + 1;
            if (isComment(segment, d)) continue;
            group_default = declaresAccess(text, callText(segment, d + ".defaults".len));
            break;
        }
        for (route_methods) |m| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, segment, from, m)) |at| {
                from = at + m.len;
                const rest = std.mem.trimStart(u8, segment[from..], " \t\r\n");
                if (!std.mem.startsWith(u8, rest, "\"")) continue;
                if (isComment(segment, at)) continue;
                const call = callText(segment, at + m.len - 1);
                const plain_sse = std.mem.eql(u8, m, ".sse(") or std.mem.eql(u8, m, ".ws(");
                if (!plain_sse and (group_default or declaresAccess(text, call))) continue;
                const fix = if (plain_sse)
                    "use .sseWith(path, handler, .{ ... }) with .authenticated / .roles / .org_roles / .policy"
                else
                    "add .roles / .org_roles / .authenticated (any logged-in user) / .policy or .public to its config, or a defaults(...) to its group";
                try report.add(.err, path, lineOf(text, start + at), "route-access", "route declares no access; with auth, any logged-in user may call it", .{}, fix);
            }
        }
    }
}

// Class tokens of `class="..."` / `:class="..."` attributes on a line.
const ClassIter = struct {
    line: []const u8,
    pos: usize = 0,
    toks: ?std.mem.TokenIterator(u8, .any) = null,

    fn next(it: *ClassIter) ?[]const u8 {
        while (true) {
            if (it.toks) |*toks| {
                if (toks.next()) |tok| return tok;
                it.toks = null;
            }
            const at = std.mem.indexOfPos(u8, it.line, it.pos, "class=\"") orelse return null;
            const start = at + "class=\"".len;
            const end = std.mem.indexOfScalarPos(u8, it.line, start, '"') orelse it.line.len;
            it.pos = end;
            it.toks = std.mem.tokenizeAny(u8, it.line[start..end], " '?:{}()!=&|,");
        }
    }
};

/// A component class of the daisyUI kit (btn, btn-primary, card-body, ...)
/// — templates use ui-* classes instead. Tailwind utilities sharing a word
/// (select-none, table, collapse) aren't.
pub fn isKitClass(token: []const u8) bool {
    if (std.mem.startsWith(u8, token, "ui-")) return false;
    const bases = [_][]const u8{
        "btn",         "card",     "badge",    "menu",      "alert",    "toast",   "navbar",       "drawer",
        "modal",       "dropdown", "tabs",     "stat",      "stats",    "avatar",  "indicator",    "join",
        "fieldset",    "loading",  "progress", "radio",     "checkbox", "toggle",  "rating",       "steps",
        "swap",        "tooltip",  "kbd",      "dock",      "skeleton", "input",   "textarea",     "file-input",
        "breadcrumbs", "timeline", "carousel", "countdown", "label",    "btm-nav", "form-control",
    };
    for (bases) |b| {
        if (std.mem.eql(u8, token, b)) return true;
        if (token.len > b.len and std.mem.startsWith(u8, token, b) and token[b.len] == '-') return true;
    }
    if (std.mem.eql(u8, token, "select")) return true;
    if (std.mem.startsWith(u8, token, "select-")) {
        const rest = token["select-".len..];
        for ([_][]const u8{ "none", "text", "all", "auto" }) |u| {
            if (std.mem.eql(u8, rest, u)) return false;
        }
        return true;
    }
    return false;
}

const icon_sets = [_]struct { prefix: []const u8, set: []const u8 }{
    .{ .prefix = "hero-", .set = "heroicons" },
    .{ .prefix = "lucide-", .set = "lucide" },
    .{ .prefix = "tabler-", .set = "tabler" },
};

fn setActive(styles: []const u8, set: []const u8) bool {
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "../bin/icons/{s}.mjs", .{set}) catch return false;
    return std.mem.indexOf(u8, styles, line) != null;
}

/// HTML boolean attributes: present = on, whatever the value.
const bool_attrs = [_][]const u8{ "disabled", "checked", "selected", "required", "readonly", "hidden", "multiple", "autofocus", "open", "novalidate", "inert" };

/// The template rules for one file: `text` is the template, `path` the name
/// reported. `styles` is the content of `src/styles.css` (which icon sets it
/// loads); `has_ui_layer` says whether the app has a `src/ui.css`, without
/// which the `kit-class` rule and the `ti` icon rule do not apply.
pub fn checkTemplate(report: *Report, path: []const u8, text: []const u8, styles: []const u8, has_ui_layer: bool) !void {
    // A `-- doc` view is Markdown, not a template.
    if (std.mem.startsWith(u8, text, "-- doc")) return;
    try checkTemplateSyntax(report, path, text);
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        var classes: ClassIter = .{ .line = line };
        while (classes.next()) |tok| {
            if (has_ui_layer and isKitClass(tok)) {
                try report.add(.err, path, line_no, "kit-class", "`{s}` is a UI kit class; only src/ui.css may use the kit's classes", .{tok}, "use the ui-* class (ui-btn, ui-input, ui-card, ...) or Tailwind utilities; need a new style? add a ui-* class to src/ui.css");
            }
            if (has_ui_layer and std.mem.eql(u8, tok, "ti")) {
                try report.add(.err, path, line_no, "icon-set", "`ti` is the Tabler webfont, which this app doesn't load", .{}, "use an icon class, e.g. hero-home (spider icons)");
            }
            for (icon_sets) |s| {
                if (!std.mem.startsWith(u8, tok, s.prefix) or tok.len == s.prefix.len) continue;
                // daisyUI's hero component, not an icon.
                if (std.mem.eql(u8, tok, "hero-content") or std.mem.eql(u8, tok, "hero-overlay")) continue;
                if (!setActive(styles, s.set)) {
                    try report.add(.err, path, line_no, "icon-set", "`{s}` is from icon set {s}, which src/styles.css doesn't load: it renders empty", .{ tok, s.set }, "use an icon of an active set (`spider icons`), or `spider icons add <set>`");
                }
            }
        }
        if (std.mem.indexOf(u8, line, " style=\"")) |at| {
            const start = at + " style=\"".len;
            const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse line.len;
            const value = std.mem.trim(u8, line[start..end], " ;");
            // Fine: display:none for Alpine; a value from the data
            // (`width: { pct }%`), which no class can hold; the safe area
            // (`env(safe-area-inset-top)`).
            const from_data = std.mem.indexOfScalar(u8, value, '{') != null;
            const safe_area = std.mem.indexOf(u8, value, "env(") != null;
            if (!std.mem.eql(u8, value, "display:none") and !std.mem.eql(u8, value, "display: none") and !from_data and !safe_area) {
                try report.add(.warn, path, line_no, "inline-style", "inline style=\"{s}\"", .{value}, "use Tailwind utilities or a ui-* class in src/ui.css");
            }
        }
        for (bool_attrs) |name| {
            var needle_buf: [32]u8 = undefined;
            const needle = std.fmt.bufPrint(&needle_buf, " {s}=\"{{", .{name}) catch continue;
            if (std.mem.indexOf(u8, line, needle)) |at| {
                // A component's is written only when the value is true.
                if (inComponentTag(text, @intFromPtr(line.ptr) - @intFromPtr(text.ptr) + at)) continue;
                try report.add(.err, path, line_no, "bool-attr", "`{s}=\"{{ ... }}\"`: a boolean attribute is on whenever it's present, so it stays on when the value is false", .{name}, "write `{{ NAME if (cond) }}` instead, e.g. <input {{ disabled if (locked) }}>");
            }
        }
    }
    try checkInlineSvg(report, path, text);
    try checkPolling(report, path, text);
}

/// Whether the attribute at `at` is in the tag of a component call.
fn inComponentTag(text: []const u8, at: usize) bool {
    const open = std.mem.lastIndexOfScalar(u8, text[0..at], '<') orelse return false;
    return std.ascii.isUpper(text[open + 1]);
}

/// The `inline-svg` rule: an `<svg>` is an icon pasted in, unless its tag
/// says `data-graphic` (a chart, an illustration, a logo).
fn checkInlineSvg(report: *Report, path: []const u8, text: []const u8) !void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "<svg")) |at| {
        from = at + "<svg".len;
        const tag_end = std.mem.indexOfScalarPos(u8, text, from, '>') orelse text.len;
        if (std.mem.indexOf(u8, text[from..tag_end], "data-graphic") != null) continue;
        try report.add(.warn, path, lineOf(text, at), "inline-svg", "SVG markup pasted in the template", .{}, "use an icon class (<span class=\"hero-NAME size-5\"></span>); for a chart, an illustration or a logo, mark it: <svg data-graphic ...>");
    }
}

/// The `polling` rule, for a template or a script: the page asks the server
/// for new data on a timer (`hx-trigger="every 2s"`, a `setInterval` that
/// makes a request) instead of the server pushing each change once, when it
/// happens, over SSE. A timer that makes no request (a clock) is fine.
fn checkPolling(report: *Report, path: []const u8, text: []const u8) !void {
    const fix = "push the changes over SSE: an sseWith route the server emits to (hub.emitHtmlTo), and the page listens (hx-sse:connect, or EventSource in a script)";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "hx-trigger=\"")) |at| {
        from = at + "hx-trigger=\"".len;
        const end = std.mem.indexOfScalarPos(u8, text, from, '"') orelse text.len;
        if (std.mem.indexOf(u8, text[from..end], "every ") == null) continue;
        try report.add(.warn, path, lineOf(text, at), "polling", "`hx-trigger=\"{s}\"` asks the server for new data on a timer", .{text[from..end]}, fix);
    }
    from = 0;
    while (std.mem.indexOfPos(u8, text, from, "setInterval(")) |at| {
        from = at + "setInterval(".len;
        const call = callText(text, from - 1);
        for ([_][]const u8{ "fetch(", "htmx.ajax(", "XMLHttpRequest", "location.reload(" }) |request| {
            if (std.mem.indexOf(u8, call, request) == null) continue;
            try report.add(.warn, path, lineOf(text, at), "polling", "a setInterval that calls {s} asks the server for new data on a timer", .{request}, fix);
            break;
        }
    }
}

/// The `template-syntax` rule: parses the template as a request would,
/// and reports the first syntax error with its line and the fix.
fn checkTemplateSyntax(report: *Report, path: []const u8, text: []const u8) !void {
    var parser = template_parser.Parser.init(report.arena, text);
    parser.log_failure = false;
    _ = parser.parse() catch |err| {
        if (err == error.OutOfMemory) return err;
        const f = (try template_parser.failure(report.arena, text)) orelse return;
        try report.add(.err, path, @max(f.line, 1), "template-syntax", "`{s}`: {s}", .{ f.snippet, f.message }, try report.arena.dupe(u8, f.fix));
    };
}

const t = std.testing;

fn testReport(arena: *std.heap.ArenaAllocator) Report {
    return .{ .arena = arena.allocator() };
}

test "checkRoutesOutside: route registrations, not param/query lookups or comments" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkRoutesOutside(&r, "src/main.zig",
        \\    server
        \\        .get("/", home.index, .{})
        \\        .mount(features);
        \\    const id = c.params.get("id");
        \\    // .post("/old", x, .{}) — commented out
    );
    try t.expectEqual(@as(usize, 1), r.issues.items.len);
    try t.expectEqual(@as(usize, 2), r.issues.items[0].line);
}

test "checkRouteAccess: declared, inherited from defaults(), missing, and plain sse()" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkRouteAccess(&r, "src/features/posts/routes.zig",
        \\pub fn build() spider.Group {
        \\    var g = spider.Group.init("/posts");
        \\    _ = g
        \\        .defaults(.{ .roles = &.{"editor"} })
        \\        .get("", controller.index, .{});
        \\    return g;
        \\}
        \\pub fn open() spider.Group {
        \\    var g = spider.Group.init("/open");
        \\    _ = g
        \\        .get("/a", controller.a, .{ .public = true })
        \\        .get("/b", controller.b, .{ .quiet_log = true })
        \\        .sse("/events", controller.events)
        \\        .sseWith("/live", controller.live, .{ .authenticated = true })
        \\        .post("/:id/edit", controller.edit, .{ .policy = spider.policy("post_owner", isOwner) });
        \\    return g;
        \\}
    );
    try t.expectEqual(@as(usize, 2), r.issues.items.len);
    try t.expectEqual(@as(usize, 12), r.issues.items[0].line); // .get("/b") — order: .get before .sse
    try t.expectEqual(@as(usize, 13), r.issues.items[1].line);
}

test "checkRouteAccess: a commented defaults() doesn't count; configs in constants do" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkRouteAccess(&r, "src/features/posts/routes.zig",
        \\const sa = .{ .org_roles = &.{"super-admin"} };
        \\const quiet = .{ .quiet_log = true };
        \\pub fn build() spider.Group {
        \\    var g = spider.Group.init("/posts");
        \\    _ = g
        \\        // .defaults(.{ .roles = &.{"posts_admin"} })
        \\        .get("", controller.index, .{})
        \\        .get("/a", controller.a, sa)
        \\        .get("/b", controller.b, quiet)
        \\        .get("/c", controller.c, shared.admin_only);
        \\    return g;
        \\}
        \\pub fn admin() spider.Group {
        \\    var g = spider.Group.init("/admin");
        \\    _ = g.defaults(sa).get("/x", controller.x, .{});
        \\    return g;
        \\}
    );
    try t.expectEqual(@as(usize, 2), r.issues.items.len); // "" (commented defaults) and /b (quiet only)
    try t.expectEqual(@as(usize, 7), r.issues.items[0].line);
    try t.expectEqual(@as(usize, 9), r.issues.items[1].line);
}

test "checkTemplate: a style from the data or the safe area, and a marked graphic, are fine" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkTemplate(&r, "src/x.html",
        \\<div class="h-2 bg-primary" style="width: { pct }%"></div>
        \\<span style="background:{ c.pill_bg };color:{ c.pill_fg }">x</span>
        \\<header style="padding-top: env(safe-area-inset-top)"></header>
        \\<svg data-graphic viewBox="0 0 100 40"><path d="M0 0"/></svg>
        \\<svg
        \\  data-graphic
        \\  viewBox="0 0 10 10"></svg>
        \\<p style="color: red">still a warning</p>
        \\<svg viewBox="0 0 24 24"><path d="M0 0"/></svg>
    , "", true);
    try t.expectEqual(@as(usize, 2), r.issues.items.len);
    try t.expectEqualStrings("inline-style", r.issues.items[0].rule);
    try t.expectEqual(@as(usize, 8), r.issues.items[0].line);
    try t.expectEqualStrings("inline-svg", r.issues.items[1].rule);
    try t.expectEqual(@as(usize, 9), r.issues.items[1].line);
}

test "checkPolling: a page that asks the server again and again is reported" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkPolling(&r, "src/x.html",
        \\<div hx-get="/stats" hx-trigger="every 2s">x</div>
        \\<div hx-get="/stats" hx-trigger="load, every 5s"></div>
        \\<div hx-get="/stats" hx-trigger="load"></div>
        \\<div hx-sse:connect="/stats/stream"></div>
    );
    try t.expectEqual(@as(usize, 2), r.issues.items.len);
    try t.expectEqualStrings("polling", r.issues.items[0].rule);
    try t.expectEqual(@as(usize, 1), r.issues.items[0].line);
    try t.expectEqual(@as(usize, 2), r.issues.items[1].line);

    var js = testReport(&arena);
    try checkPolling(&js, "src/x.js",
        \\const clock = () => {};
        \\setInterval(clock, 1000);
        \\setInterval(() => fetch("/stats").then(show), 2000);
    );
    try t.expectEqual(@as(usize, 1), js.issues.items.len);
    try t.expectEqual(@as(usize, 3), js.issues.items[0].line);

    // A timer with no request (a clock) is fine.
    var clock = testReport(&arena);
    try checkPolling(&clock, "src/x.js", "setInterval(tick, 1000);");
    try t.expectEqual(@as(usize, 0), clock.issues.items.len);
}

test "checkTemplate: kit classes, inactive icon sets, inline style and svg" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    const styles = "@plugin \"../bin/icons/heroicons.mjs\";";
    try checkTemplate(&r, "src/x.html",
        \\<button class="ui-btn ui-btn-primary"><span class="hero-home size-5"></span></button>
        \\<button class="btn btn-primary">x</button>
        \\<span class="lucide-house"></span>
        \\<div :class="ok ? 'alert alert-success' : 'ui-alert'" style="display:none"></div>
        \\<div style="color: red"><svg viewBox="0 0 1 1"></svg></div>
        \\<div class="select-none table hero-content"></div>
    , styles, true);
    var counts = std.StringHashMap(usize).init(arena.allocator());
    for (r.issues.items) |i| {
        const gop = try counts.getOrPut(i.rule);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    try t.expectEqual(@as(usize, 4), counts.get("kit-class").?); // btn, btn-primary, alert, alert-success
    try t.expectEqual(@as(usize, 1), counts.get("icon-set").?); // lucide-house
    try t.expectEqual(@as(usize, 1), counts.get("inline-style").?);
    try t.expectEqual(@as(usize, 1), counts.get("inline-svg").?);
    try t.expectEqual(@as(usize, 7), r.issues.items.len);

    // An app from before the UI kit layer: kit classes are its way of styling.
    var r2 = testReport(&arena);
    try checkTemplate(&r2, "src/x.html", "<a class=\"btn\">x</a>", styles, false);
    try t.expectEqual(@as(usize, 0), r2.issues.items.len);
}

test "checkTemplate: bool-attr — a boolean attribute given { expr } stays on when it's false" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkTemplate(&r, "src/x.html",
        \\<input name="q" disabled="{ locked }">
        \\<option value="a" selected="{ item.selected }">a</option>
        \\<input { disabled if (locked) } :disabled="busy" required>
        \\<button disabled>x</button>
        \\<Button label="x" disabled="{ locked }" />
    , "", true);
    try t.expectEqual(@as(usize, 2), r.issues.items.len);
    try t.expectEqualStrings("bool-attr", r.issues.items[0].rule);
    try t.expectEqual(@as(usize, 1), r.issues.items[0].line);
    try t.expectEqual(@as(usize, 2), r.issues.items[1].line);
}

test "checkTheme: theme-contrast — a text color hard to read, with its line" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkTheme(&r, ":root {\n  --color-base-100: #ffffff;\n  --color-base-content: light-dark(#999999, #111111);\n}");
    try t.expectEqual(1, r.issues.items.len);
    try t.expectEqualStrings("`base-content` on `base-100` has a contrast of 2.85 (light); text needs 4.5", r.issues.items[0].message);
    try t.expectEqual(3, r.issues.items[0].line);
}

test "isKitClass" {
    for ([_][]const u8{ "btn", "btn-primary", "card-body", "input-bordered", "select-bordered", "form-control", "btm-nav", "label-text", "menu" }) |c| try t.expect(isKitClass(c));
    for ([_][]const u8{ "ui-btn", "ui-card", "select-none", "table", "collapse", "hero-home", "bg-base-200", "text-error", "flex", "badger" }) |c| try t.expect(!isKitClass(c));
}

test "check: a whole tree (feature not registered, missing routes_test, auth)" {
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "src/main.zig", "server.use(keycloak_auth.middleware()).mount(features);\n" },
        .{ "src/styles.css", "@import \"./ui.css\";\n@plugin \"../bin/icons/heroicons.mjs\";\n" },
        .{ "src/ui.css", "/* spider-ui: daisyui */\n" },
        .{ "src/features/mod.zig", "pub const posts = @import(\"posts/mod.zig\");\n" },
        .{ "src/features/posts/mod.zig", "" },
        .{ "src/features/posts/routes.zig", "var g = spider.Group.init(\"/posts\");\n_ = g.get(\"\", c.index, .{});\n" },
        .{ "src/features/posts/views/index.html", "<a class=\"ui-btn\"><span class=\"hero-home\"></span></a>\n" },
        .{ "src/features/tags/mod.zig", "" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try check(io, arena.allocator(), tmp.dir, &r);
    var rules: [8][]const u8 = undefined;
    for (r.issues.items, 0..) |i, k| rules[k] = i.rule;
    try t.expectEqual(@as(usize, 3), r.issues.items.len);
    try t.expectEqual(@as(usize, 2), r.count(.err)); // tags not registered; posts route without access
    try t.expectEqual(@as(usize, 1), r.count(.warn)); // posts has no routes_test.zig
}

test "check: polling in the app's scripts is reported, a library's is not" {
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "src/main.zig", "" },
        .{ "src/features/mod.zig", "" },
        .{ "public/js/stats.js", "setInterval(() => fetch(\"/stats\"), 2000);\n" },
        .{ "public/js/vendor/htmx.min.js", "setInterval(function(){fetch(u)},1e3);\n" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try check(io, arena.allocator(), tmp.dir, &r);
    try t.expectEqual(@as(usize, 1), r.issues.items.len);
    try t.expectEqualStrings("polling", r.issues.items[0].rule);
    try t.expectEqualStrings("public/js/stats.js", r.issues.items[0].path);
}

test "checkTemplate: template-syntax — a template that does not parse, with the line and the form that works" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    try checkTemplate(&r, "src/features/home/views/rules.html",
        \\<table>
        \\  for (rows) |r| {
        \\  <tr><td>
        \\    <button class="ui-btn { if (r.effect == "allow") "ui-btn-active" }">x</button>
        \\  </td></tr>
        \\  }
        \\</table>
    , "", true);
    try t.expectEqual(@as(usize, 1), r.issues.items.len);
    const i = r.issues.items[0];
    try t.expectEqual(Severity.err, i.severity);
    try t.expectEqualStrings("template-syntax", i.rule);
    try t.expectEqual(@as(usize, 4), i.line);
    try t.expectEqualStrings("`{ if (r.effect == \"allow\") \"ui-btn-active\" }`: an `if` inside { } needs its body in braces", i.message);
    try t.expectEqualStrings("{ \"ui-btn-active\" if (r.effect == \"allow\") } (a class or an attribute), or if (r.effect == \"allow\") { ... }", i.fix);

    // A Markdown view (`-- doc`) is not a template.
    var r2 = testReport(&arena);
    try checkTemplate(&r2, "src/x.html", "-- doc\n# Title { not closed", "", true);
    try t.expectEqual(@as(usize, 0), r2.issues.items.len);
}

test "checkComponentProps: unknown prop and bad literal are errors, a required prop not given is a warning" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    const templates = [_]Source{
        .{ .path = "src/shared/templates/BookCard.html", .text = "-- props: title!, year: int\n<b>{ title }</b>" },
        .{ .path = "src/features/books/views/index.html", .text =
        \\<h1>Shelf</h1>
        \\<BookCard title="A" year="1969" />
        \\<BookCard colour="red" year="x" />
        \\if (on) { <BookCard title="B" /> }
        },
        .{ .path = "src/shared/templates/Plain.html", .text = "<u>{ anything }</u>" },
        .{ .path = "src/features/books/views/other.html", .text = "<Plain whatever=\"ok\" />" },
    };
    try checkComponentProps(&r, &templates);
    try t.expectEqual(@as(usize, 2), r.count(.err));
    try t.expectEqual(@as(usize, 2), r.count(.warn));
    for (r.issues.items) |i| {
        if (std.mem.eql(u8, i.rule, "component-no-props")) {
            // <Plain> is called and declares nothing; the pages are not components.
            try t.expectEqualStrings("src/shared/templates/Plain.html", i.path);
            try t.expectEqual(@as(usize, 1), i.line);
        } else try t.expectEqual(@as(usize, 3), i.line);
    }

    // `-- props:` alone (a component that only takes a slot) declares it.
    var r2 = testReport(&arena);
    try checkComponentProps(&r2, &.{
        .{ .path = "src/shared/templates/Box.html", .text = "-- props:\n<div>{ slot }</div>" },
        .{ .path = "src/features/books/views/index.html", .text = "<Box><p>x</p></Box>" },
    });
    try t.expectEqual(@as(usize, 0), r2.issues.items.len);
}

test "checkComponentProps: a component defined inline is not a call to the file of its snake_case name" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = testReport(&arena);
    // agenda_panel.html defines <AgendaPanel> (rendered with
    // c.viewFragment("agenda_panel", "AgendaPanel", ...)): the renderer
    // takes it as a definition, since no template is named AgendaPanel.
    try checkComponentProps(&r, &.{
        .{ .path = "src/features/agenda/views/agenda_panel.html", .text =
        \\<AgendaPanel>
        \\  <p>{ day }</p>
        \\  <Plain />
        \\</AgendaPanel>
        },
        .{ .path = "src/shared/templates/Plain.html", .text = "<u>{ anything }</u>" },
    });
    // Only the call inside the definition: <Plain> declares nothing.
    try t.expectEqual(@as(usize, 1), r.issues.items.len);
    try t.expectEqualStrings("src/shared/templates/Plain.html", r.issues.items[0].path);
}
