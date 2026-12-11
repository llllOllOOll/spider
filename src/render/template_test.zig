const std = @import("std");
const Template = @import("template.zig").Template;

test "basic interpolation" {
    const alc = std.testing.allocator;
    const template_str = "Hello { name }!";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const context = .{ .name = "World" };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("Hello World!", result);
}

test "coalescing ?? with missing value" {
    const alc = std.testing.allocator;
    const template_str = "Hello { name ?? \"Guest\" }!";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{}, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("Hello Guest!", result);
}

test "coalescing ?? with present value" {
    const alc = std.testing.allocator;
    const template_str = "Hello { name ?? \"Guest\" }!";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .name = "Seven" }, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("Hello Seven!", result);
}

test "coalescing ?? with empty string" {
    const alc = std.testing.allocator;
    const template_str = "{ title ?? \"Default Title\" }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .title = "" }, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("Default Title", result);
}

test "coalescing ?? with nested field" {
    const alc = std.testing.allocator;
    const template_str = "{ user.name ?? \"Anonymous\" }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{}, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("Anonymous", result);
}

test "if true" {
    const alc = std.testing.allocator;
    const template_str = "if (show) { <p>yes</p> }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const context = .{ .show = true };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("<p>yes</p>", result);
}

test "if false" {
    const alc = std.testing.allocator;
    const template_str = "if (show) { <p>yes</p> }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const context = .{ .show = false };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "if else false" {
    const alc = std.testing.allocator;
    const template_str = "if (x) { yes } else { no }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const context = .{ .x = false };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("no", result);
}

test "for loop" {
    const alc = std.testing.allocator;
    const Item = struct { name: []const u8 };
    const items = &[_]Item{ .{ .name = "A" }, .{ .name = "B" } };
    const template_str = "for (items) |i| { { i.name } }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const context = .{ .items = items };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("AB", result);
}

test "for loop with struct objects" {
    const alc = std.testing.allocator;
    const User = struct { name: []const u8, email: []const u8 };
    const users = &[_]User{
        .{ .name = "Alice", .email = "alice@test.com" },
        .{ .name = "Bob", .email = "bob@test.com" },
    };
    const template_str = "for (users) |user| { { user.name } - { user.email } }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const context = .{ .users = users };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("Alice - alice@test.comBob - bob@test.com", result);
}

test "if inside for body" {
    const alc = std.testing.allocator;
    const Item = struct { name: []const u8, flag: bool };
    const items = &[_]Item{
        .{ .name = "A", .flag = true },
        .{ .name = "B", .flag = false },
    };
    const template_str = "for (items) |i| { if (i.flag) { { i.name } } }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .items = items }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "A") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "B") == null);
}

test "component self-closing" {
    const alc = std.testing.allocator;
    const header_html = "<header>{ title }</header>";
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "Header"), try alc.dupe(u8, header_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    const template_str = "<Header title=\"{ page_title }\" />";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    tmpl.components = components;
    const context = .{ .page_title = "My Page" };
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("<header>My Page</header>", result);
}

test "component with slot" {
    const alc = std.testing.allocator;
    const layout_html = "<div>{ slot }</div>";
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "Layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    const template_str = "<Layout><p>Content</p></Layout>";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    tmpl.components = components;
    const context = .{};
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("<div><p>Content</p></div>", result);
}

test "a component called on lines of its own leaves no blank lines behind" {
    // The slot's content is what is between the tags, without the line
    // breaks and indentation around it; a file's last line break is the
    // editor's, not output.
    const alc = std.testing.allocator;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "Hello"), try alc.dupe(u8, "<h1>Hello</h1>\n{ slot }\n"));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, "<body>\n    <Hello>\n        <p>Text</p>\n    </Hello>\n</body>\n");
    defer tmpl.deinit();
    tmpl.components = components;
    const result = try tmpl.render(.{}, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("<body>\n    <h1>Hello</h1>\n<p>Text</p>\n</body>", result);
}

test "a line that holds only a block's `{` or `}` is not output" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc,
        \\<ul>
        \\    for (items) |i| {
        \\        <li>{ i }</li>
        \\    }
        \\</ul>
        \\if (on) {
        \\    <p>on</p>
        \\} else {
        \\    <p>off</p>
        \\}
        \\<p>{ "x" if (on) }end if (on) { <b>!</b> }</p>
        \\
    );
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .items = &[_][]const u8{ "a", "b" }, .on = false }, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("<ul>\n        <li>a</li>\n        <li>b</li>\n</ul>\n    <p>off</p>\n<p>end </p>", result);
}

test "extends layout" {
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const page_html = "extends \"layout\"\n<p>Page Content</p>";
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;
    const context = .{};
    const result = try tmpl.render(context, alc);
    defer alc.free(result);
    try std.testing.expectEqualStrings("<html><body><p>Page Content</p></body></html>", result);
}

test "if inside for with boolean field" {
    const alc = std.testing.allocator;
    const User = struct { name: []const u8, active: bool };
    const users = &[_]User{
        .{ .name = "Alice", .active = true },
        .{ .name = "Bob", .active = false },
        .{ .name = "Charlie", .active = true },
    };
    const template_str =
        \\for (users) |user| {
        \\    if (user.active) {
        \\        <li class="active">{ user.name }</li>
        \\    } else {
        \\        <li class="inactive">{ user.name }</li>
        \\    }
        \\}
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .users = users }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "class=\"active\">Alice") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "class=\"inactive\">Bob") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "class=\"active\">Charlie") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "class=\"inactive\">Alice") == null);
    try std.testing.expect(std.mem.indexOf(u8, result, "class=\"active\">Bob") == null);
}

test "for loop with string slice - direct capture" {
    const alc = std.testing.allocator;
    const tags = &[_][]const u8{ "zig", "htmx", "spider" };
    const template_str =
        \\for (tags) |tag| {
        \\    <li>{ tag }</li>
        \\}
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .tags = tags }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>zig</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>htmx</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>spider</li>") != null);
}

test "named slots" {
    const alc = std.testing.allocator;
    const layout_str =
        \\<html>
        \\<head><title>{ title }</title></head>
        \\<body>
        \\<header>{ slot_header }</header>
        \\<nav>{ slot_sidebar }</nav>
        \\<main>{ slot }</main>
        \\</body>
        \\</html>
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_str));
    const view_str =
        \\extends "layout"
        \\{ slot_header }
        \\<h1>My Title</h1>
        \\{ slot_sidebar }
        \\<a href="/">Home</a>
        \\<p>Content here</p>
    ;
    var tmpl = try Template.init(alc, view_str);
    defer tmpl.deinit();
    tmpl.components = components;
    const result = try tmpl.render(.{ .title = "Test" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<title>Test</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "My Title") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "Home") != null);
}

test "component slot resolves parent context" {
    const alc = std.testing.allocator;
    const card_str = "<div class=\"card\"><h2>{ title }</h2><div class=\"body\">{ slot }</div></div>";
    var components = std.StringHashMapUnmanaged([]const u8){};
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    try components.put(alc, try alc.dupe(u8, "Card"), try alc.dupe(u8, card_str));
    const template_str =
        \\<Card title="Counter">
        \\<p>Count: { count }</p>
        \\</Card>
        \\<Card title="Users">
        \\<ul>
        \\for (users) |user| {
        \\<li>{ user.name }</li>
        \\}
        \\</ul>
        \\</Card>
    ;
    const User = struct { name: []const u8 };
    const users = &[_]User{ .{ .name = "Alice" }, .{ .name = "Bob" } };
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    tmpl.components = components;
    const result = try tmpl.render(.{ .count = 42, .users = users }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<h2>Counter</h2>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<h2>Users</h2>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "Count: 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>Alice</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>Bob</li>") != null);
}

test "quoted string literal in if body" {
    const alc = std.testing.allocator;
    const template_str =
        \\<span class="{ if (active) { "text-green-400" } else { "text-zinc-500" } }">label</span>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result_true = try tmpl.render(.{ .active = true }, alc);
    defer alc.free(result_true);
    try std.testing.expect(std.mem.indexOf(u8, result_true, "text-green-400") != null);
    const result_false = try tmpl.render(.{ .active = false }, alc);
    defer alc.free(result_false);
    try std.testing.expect(std.mem.indexOf(u8, result_false, "text-zinc-500") != null);
}

test "script tag content not processed as template" {
    const alc = std.testing.allocator;
    const template_str =
        \\<html><head>
        \\<script>
        \\function appState() { return { drawerOpen: false }; }
        \\</script>
        \\</head><body>{ greeting }</body></html>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .greeting = "Hello" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "drawerOpen: false") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "Hello") != null);
}

test "double braces passthrough - single expression" {
    const alc = std.testing.allocator;
    const template_str = "Hello { name }, mode: {{dark}}";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .name = "World" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "Hello World") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "{dark}") != null);
}

test "double braces passthrough - alpine x-data" {
    const alc = std.testing.allocator;
    const template_str = "<div x-data=\"{{open: false}}\">{ slot }</div>";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .slot = "content" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "{open: false}") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "content") != null);
}

test "escaped braces survive extends layout slot re-parsing" {
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const page_html =
        \\extends "layout"
        \\<div x-data="{{ message: 'waiting...' }}">
        \\  <p x-html="message"></p>
        \\</div>
        \\<script>
        \\ws.onmessage = (e) => {{ message = e.data }};
        \\</script>
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;
    const result = try tmpl.render(.{ .message = "Hello" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "{ message: 'waiting...' }") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "{ message = e.data }") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<p x-html=\"message\">") != null);
}

test "else if - single chain with final else" {
    // if + one else if + else: the only supported chaining depth.
    const alc = std.testing.allocator;
    const template_str = "if (s == \"a\") { A } else if (s == \"b\") { B } else { C }";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const ra = try tmpl.render(.{ .s = "a" }, alc);
    defer alc.free(ra);
    try std.testing.expectEqualStrings("A", ra);
    const rb = try tmpl.render(.{ .s = "b" }, alc);
    defer alc.free(rb);
    try std.testing.expectEqualStrings("B", rb);
    const rc = try tmpl.render(.{ .s = "z" }, alc);
    defer alc.free(rc);
    try std.testing.expectEqualStrings("C", rc);
}

test "else if - multiple branches in for loop (status translation)" {
    // Desired: each status value renders its clean translation with no leaked text.
    // Currently FAILS: parseIf handles exactly one else-if; branches beyond the
    // second are split into separate top-level nodes, causing "else " to leak into
    // the output and the else fallback to render for every iteration.
    const alc = std.testing.allocator;
    const Item = struct { status: []const u8 };
    const items = &[_]Item{
        .{ .status = "in_progress" },
        .{ .status = "open" },
        .{ .status = "resolved" },
        .{ .status = "other" },
    };
    const template_str =
        \\for (items) |t| {
        \\<span>if (t.status == "in_progress") { In progress } else if (t.status == "open") { Open } else if (t.status == "resolved") { Resolved } else { { t.status } }</span>
        \\}
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .items = items }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<span>In progress</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<span>Open</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<span>Resolved</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<span>other</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "else") == null);
}

test "coalescing ?? inside HTML attribute" {
    const alc = std.testing.allocator;
    const template_str =
        \\<a class="tab-{ active ?? "default" }">link</a>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .active = "home" }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("<a class=\"tab-home\">link</a>", r1);
    const r2 = try tmpl.render(.{}, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("<a class=\"tab-default\">link</a>", r2);
}

test "?? empty default in HTML attribute - no extra whitespace" {
    const alc = std.testing.allocator;
    // empty-string default, val is empty string
    {
        const tmpl_str =
            \\<a class="prefix-{ val ?? "" }">link</a>
        ;
        var tmpl = try Template.init(alc, tmpl_str);
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .val = "" }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("<a class=\"prefix-\">link</a>", r);
    }
    // empty-string default, val absent
    {
        const tmpl_str =
            \\<a class="prefix-{ val ?? "" }">link</a>
        ;
        var tmpl = try Template.init(alc, tmpl_str);
        defer tmpl.deinit();
        const r = try tmpl.render(.{}, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("<a class=\"prefix-\">link</a>", r);
    }
    // "default" as default, val is empty string — must use default, no space
    {
        const tmpl_str =
            \\<a class="prefix-{ val ?? "default" }">link</a>
        ;
        var tmpl = try Template.init(alc, tmpl_str);
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .val = "" }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("<a class=\"prefix-default\">link</a>", r);
    }
    // same cases inside a for-loop body (uses parseTextNodes path, not parseInterpolation)
    {
        const Item = struct { name: []const u8, cls: []const u8 };
        const items = &[_]Item{
            .{ .name = "x", .cls = "" },
            .{ .name = "y", .cls = "active" },
        };
        const tmpl_str =
            \\for (items) |item| { <a class="tab-{ item.cls ?? "" }">{ item.name }</a> }
        ;
        var tmpl = try Template.init(alc, tmpl_str);
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .items = items }, alc);
        defer alc.free(r);
        // empty cls must produce class="tab-", not "tab- " or "tab- y"
        try std.testing.expect(std.mem.indexOf(u8, r, "<a class=\"tab-\">x</a>") != null);
        try std.testing.expect(std.mem.indexOf(u8, r, "<a class=\"tab-active\">y</a>") != null);
        try std.testing.expect(std.mem.indexOf(u8, r, "tab- ") == null);
    }
}

test "style tag content not processed as template" {
    // CSS rules contain { } which must not be treated as interpolation.
    const alc = std.testing.allocator;
    const template_str =
        \\<html><body>
        \\<style>
        \\.dashboard { padding: 16px; }
        \\.metric-val { font-size: 28px; font-weight: 500; }
        \\</style>
        \\{ greeting }
        \\</body></html>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .greeting = "Hello" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, ".dashboard { padding: 16px; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, ".metric-val { font-size: 28px; font-weight: 500; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "Hello") != null);
}

test "else if - multiple branches at top level (not in for loop)" {
    const alc = std.testing.allocator;
    const template_str =
        \\if (status == "open") { <p>Open</p> }
        \\else if (status == "in_progress") { <p>In progress</p> }
        \\else if (status == "resolved") { <p>Resolved</p> }
        \\else { <p>Other</p> }
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();

    const r1 = try tmpl.render(.{ .status = "open" }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("<p>Open</p>", std.mem.trim(u8, r1, " \n\r\t"));

    const r2 = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("<p>In progress</p>", std.mem.trim(u8, r2, " \n\r\t"));

    const r3 = try tmpl.render(.{ .status = "resolved" }, alc);
    defer alc.free(r3);
    try std.testing.expectEqualStrings("<p>Resolved</p>", std.mem.trim(u8, r3, " \n\r\t"));

    const r4 = try tmpl.render(.{ .status = "other" }, alc);
    defer alc.free(r4);
    try std.testing.expectEqualStrings("<p>Other</p>", std.mem.trim(u8, r4, " \n\r\t"));
}

test "else if - multiple branches with extends layout (real app path)" {
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const page_html =
        \\extends "layout"
        \\if (status == "open") { <p>Open</p> }
        \\else if (status == "in_progress") { <p>In progress</p> }
        \\else if (status == "resolved") { <p>Resolved</p> }
        \\else { <p>Other</p> }
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;

    const r1 = try tmpl.render(.{ .status = "open" }, alc);
    defer alc.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "<p>Open</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "else") == null);

    const r2 = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "<p>In progress</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "else") == null);

    const r3 = try tmpl.render(.{ .status = "resolved" }, alc);
    defer alc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "<p>Resolved</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3, "else") == null);

    const r4 = try tmpl.render(.{ .status = "other" }, alc);
    defer alc.free(r4);
    try std.testing.expect(std.mem.indexOf(u8, r4, "<p>Other</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r4, "else") == null);
}

test "else if - tab-indented else if chains (real file format)" {
    // Real .html files often have tab indentation. The whitespace skip after
    // a then-body must consume \t so that "else if" is still recognised.
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    // Use \t before each else-if to simulate a tab-indented file
    const page_html = "extends \"layout\"\nif (status == \"open\") { <p>Open</p> }\n\telse if (status == \"in_progress\") { <p>In progress</p> }\n\telse if (status == \"resolved\") { <p>Resolved</p> }\n\telse { <p>Other</p> }";
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;

    const r2 = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "In progress") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "else") == null);

    const r3 = try tmpl.render(.{ .status = "resolved" }, alc);
    defer alc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "<p>Resolved</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3, "else") == null);
}

test "else if - inline style: } else if on same line" {
    // Common formatting: closing } of then-block and else if on the same line.
    const alc = std.testing.allocator;
    const template_str =
        \\if (status == "open") {
        \\  <p>Open</p>
        \\} else if (status == "in_progress") {
        \\  <p>In progress</p>
        \\} else if (status == "resolved") {
        \\  <p>Resolved</p>
        \\} else {
        \\  <p>Other</p>
        \\}
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();

    const r1 = try tmpl.render(.{ .status = "open" }, alc);
    defer alc.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "<p>Open</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "else") == null);

    const r2 = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "In progress") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "else") == null);

    const r3 = try tmpl.render(.{ .status = "resolved" }, alc);
    defer alc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "<p>Resolved</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3, "else") == null);

    const r4_inline = try tmpl.render(.{ .status = "other" }, alc);
    defer alc.free(r4_inline);
    try std.testing.expect(std.mem.indexOf(u8, r4_inline, "<p>Other</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r4_inline, "else") == null);
}

test "else if - inline style with HTML before the if block" {
    // Reproduces the real failure: HTML text before the if/else-if chain.
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const page_html =
        \\extends "layout"
        \\<h1>título</h1>
        \\if (status == "open") {
        \\  <p>Open</p>
        \\} else if (status == "in_progress") {
        \\  <p>In progress</p>
        \\} else if (status == "resolved") {
        \\  <p>Resolved</p>
        \\} else {
        \\  <p>Other</p>
        \\}
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;

    const r2 = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "In progress") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "else") == null);

    const r3 = try tmpl.render(.{ .status = "resolved" }, alc);
    defer alc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "<p>Resolved</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3, "else") == null);
}

test "else if - inline style with extends layout and leading indent" {
    // Exact user format: 2-space indent on every line including the } lines,
    // combined with extends "layout". Tests both inline } else if and the extends path.
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const page_html =
        \\extends "layout"
        \\  if (status == "open") {
        \\    <p>Open</p>
        \\  } else if (status == "in_progress") {
        \\    <p>In progress</p>
        \\  } else if (status == "resolved") {
        \\    <p>Resolved</p>
        \\  } else {
        \\    <p>Other</p>
        \\  }
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;

    const r1 = try tmpl.render(.{ .status = "open" }, alc);
    defer alc.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "<p>Open</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "else") == null);

    const r2 = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "In progress") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "else") == null);

    const r3 = try tmpl.render(.{ .status = "resolved" }, alc);
    defer alc.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "<p>Resolved</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3, "else") == null);

    const r4 = try tmpl.render(.{ .status = "other" }, alc);
    defer alc.free(r4);
    try std.testing.expect(std.mem.indexOf(u8, r4, "<p>Other</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r4, "else") == null);
}

test "else if - full user template with three sections" {
    // Exact copy of the user's failing template (three sections in one page).
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const page_html =
        \\extends "layout"
        \\
        \\<h1>else if múltiplo</h1>
        \\if (status == "open") {
        \\  <p>Open</p>
        \\} else if (status == "in_progress") {
        \\  <p>In progress</p>
        \\} else if (status == "resolved") {
        \\  <p>Resolved</p>
        \\} else {
        \\  <p>Other</p>
        \\}
        \\
        \\<h1>depois</h1>
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, page_html);
    defer tmpl.deinit();
    tmpl.components = components;

    const r = try tmpl.render(.{ .status = "in_progress" }, alc);
    defer alc.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "In progress") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "\nelse\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, ">else<") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "Outro") == null);
}

test "double braces with JS methods inside for body" {
    // Regression: {{ }} containing JS method bodies (nested { }) inside a for loop
    // was being split at the second { (which starts with "{ " matching interpolation).
    const alc = std.testing.allocator;
    const Item = struct { id: []const u8, active: bool };
    const items = &[_]Item{
        .{ .id = "a1", .active = true },
        .{ .id = "b2", .active = false },
    };
    const template_str =
        \\for (items) |item| {
        \\  if (item.active) {
        \\    <div x-data="{{ count: 0, inc() { this.count++; }, dec() { if (this.count > 0) { this.count--; } } }}">{ item.id }</div>
        \\  }
        \\}
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .items = items }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "{ count: 0, inc() { this.count++; }, dec() { if (this.count > 0) { this.count--; } } }") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, ">a1<") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "b2") == null);
}

// test "loop.index - 0-based index available inside for" {
//     const alc = std.testing.allocator;
//     const tmpl_str =
//         \\for (items) |item| { <div>{ loop.index }-{ item }</div> }
//     ;
//     var tmpl = try Template.init(alc, tmpl_str);
//     defer tmpl.deinit();
//     const r = try tmpl.render(.{ .items = [_][]const u8{ "Alpha", "Beta", "Gamma" } }, alc);
//     defer alc.free(r);
//     try std.testing.expect(std.mem.indexOf(u8, r, "<div>0-Alpha</div>") != null);
//     try std.testing.expect(std.mem.indexOf(u8, r, "<div>1-Beta</div>") != null);
//     try std.testing.expect(std.mem.indexOf(u8, r, "<div>2-Gamma</div>") != null);
// }

test "loop.index - 0-based index available inside for" {
    const alc = std.testing.allocator;
    const tmpl_str =
        \\for (items) |item| { <div>{ loop.index }-{ item }</div> }
    ;
    var tmpl = try Template.init(alc, tmpl_str);
    defer tmpl.deinit();

    const r = try tmpl.render(.{ .items = [_][]const u8{ "Alpha", "Beta", "Gamma" } }, alc);
    defer alc.free(r);

    try std.testing.expectEqualStrings(
        "<div>0-Alpha</div><div>1-Beta</div><div>2-Gamma</div>",
        r,
    );
}

test "loop.index - correct with struct objects" {
    const alc = std.testing.allocator;
    const tmpl_str =
        \\for (items) |item| { <li>{ loop.index }: { item.name }</li> }
    ;
    var tmpl = try Template.init(alc, tmpl_str);
    defer tmpl.deinit();
    const Item = struct { name: []const u8 };
    const r = try tmpl.render(.{ .items = [_]Item{ .{ .name = "Alice" }, .{ .name = "Bob" } } }, alc);
    defer alc.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "<li>0: Alice</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "<li>1: Bob</li>") != null);
}

test "loop.index - does not leak outside for" {
    const alc = std.testing.allocator;
    const tmpl_str =
        \\for (items) |item| { { item } }
        \\{ loop.index }
    ;
    var tmpl = try Template.init(alc, tmpl_str);
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .items = [_][]const u8{"x"} }, alc);
    defer alc.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "x") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "0") == null);
}

test "logical and operator" {
    const alc = std.testing.allocator;
    // both true → renders
    {
        var tmpl = try Template.init(alc, "if (a and b) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = true, .b = true }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
    // one false → does not render
    {
        var tmpl = try Template.init(alc, "if (a and b) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = true, .b = false }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("", r);
    }
    // both false → does not render
    {
        var tmpl = try Template.init(alc, "if (a and b) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = false, .b = false }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("", r);
    }
}

test "logical or operator" {
    const alc = std.testing.allocator;
    // both false → does not render
    {
        var tmpl = try Template.init(alc, "if (a or b) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = false, .b = false }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("", r);
    }
    // one true → renders
    {
        var tmpl = try Template.init(alc, "if (a or b) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = false, .b = true }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
    // both true → renders
    {
        var tmpl = try Template.init(alc, "if (a or b) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = true, .b = true }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
}

test "logical and with == comparisons" {
    const alc = std.testing.allocator;
    {
        var tmpl = try Template.init(alc,
            \\if (a == "x" and b == "y") { yes }
        );
        defer tmpl.deinit();
        const r1 = try tmpl.render(.{ .a = "x", .b = "y" }, alc);
        defer alc.free(r1);
        try std.testing.expectEqualStrings("yes", r1);
        const r2 = try tmpl.render(.{ .a = "x", .b = "z" }, alc);
        defer alc.free(r2);
        try std.testing.expectEqualStrings("", r2);
    }
}

test "logical or with == comparisons" {
    const alc = std.testing.allocator;
    {
        var tmpl = try Template.init(alc,
            \\if (a == "x" or b == "y") { yes }
        );
        defer tmpl.deinit();
        const r1 = try tmpl.render(.{ .a = "z", .b = "y" }, alc);
        defer alc.free(r1);
        try std.testing.expectEqualStrings("yes", r1);
        const r2 = try tmpl.render(.{ .a = "z", .b = "z" }, alc);
        defer alc.free(r2);
        try std.testing.expectEqualStrings("", r2);
    }
}

test "logical and with numeric comparisons" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "if (count > 0 and count < 10) { yes }");
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .count = 5 }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("yes", r1);
    const r2 = try tmpl.render(.{ .count = 0 }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("", r2);
    const r3 = try tmpl.render(.{ .count = 10 }, alc);
    defer alc.free(r3);
    try std.testing.expectEqualStrings("", r3);
}

test "and/or precedence: and binds tighter than or" {
    const alc = std.testing.allocator;
    // a or (b and c): b=false, c=false, a=true → true
    {
        var tmpl = try Template.init(alc, "if (a or b and c) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = true, .b = false, .c = false }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
    // a or (b and c): a=false, b=true, c=true → true
    {
        var tmpl = try Template.init(alc, "if (a or b and c) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = false, .b = true, .c = true }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
    // a or (b and c): a=false, b=true, c=false → false
    {
        var tmpl = try Template.init(alc, "if (a or b and c) { yes }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .a = false, .b = true, .c = false }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("", r);
    }
}

test "and/or no false positives with embedded substrings" {
    const alc = std.testing.allocator;
    // "standard" contains "and", "order" contains "or" — must not trigger operators
    {
        var tmpl = try Template.init(alc,
            \\if (status == "standard") { yes }
        );
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .status = "standard" }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
    {
        var tmpl = try Template.init(alc,
            \\if (status == "order") { yes }
        );
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .status = "order" }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("yes", r);
    }
}

test "unary not operator - true/false" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "if (!show) { yes }");
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .show = false }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("yes", r1);
    const r2 = try tmpl.render(.{ .show = true }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("", r2);
}

test "unary not operator - double negation" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "if (!!show) { yes }");
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .show = true }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("yes", r1);
    const r2 = try tmpl.render(.{ .show = false }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("", r2);
}

test "unary not operator - precedence with and" {
    const alc = std.testing.allocator;
    // !a and b: a=false negates to true, b=true → renders
    var tmpl = try Template.init(alc, "if (!a and b) { yes }");
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .a = false, .b = true }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("yes", r1);
    // a=true negates to false → does not render regardless of b
    const r2 = try tmpl.render(.{ .a = true, .b = true }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("", r2);
}

test "unary not operator - precedence with or" {
    const alc = std.testing.allocator;
    // !a or b: a=true negates to false, b=false → does not render
    var tmpl = try Template.init(alc, "if (!a or b) { yes }");
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .a = true, .b = false }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("", r1);
    // a=false negates to true → renders regardless of b
    const r2 = try tmpl.render(.{ .a = false, .b = false }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("yes", r2);
}

test "== null / != null: a missing name or a null optional is null" {
    // `null` used to be compared as the text "null": `id != null` was true
    // for a new record, and the form posted to /items//update.
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "if (id != null) {edit} else {new}|if (id == null) {none}");
    defer tmpl.deinit();

    const missing = try tmpl.render(.{}, alc);
    defer alc.free(missing);
    try std.testing.expectEqualStrings("new|none", missing);

    const no_id: ?[]const u8 = null;
    const null_opt = try tmpl.render(.{ .id = no_id }, alc);
    defer alc.free(null_opt);
    try std.testing.expectEqualStrings("new|none", null_opt);

    const some_id: ?[]const u8 = "7";
    const present = try tmpl.render(.{ .id = some_id }, alc);
    defer alc.free(present);
    try std.testing.expectEqualStrings("edit|", present);

    const empty = try tmpl.render(.{ .id = "" }, alc);
    defer alc.free(empty);
    try std.testing.expectEqualStrings("edit|", empty);
}

test "!= null on a field of a loop item" {
    const alc = std.testing.allocator;
    const Move = struct { cost: ?f64 = null };
    const moves = [_]Move{ .{ .cost = 2.5 }, .{} };
    var tmpl = try Template.init(alc, "for (moves) |m| {[if (m.cost != null) {<b>{ m.cost }</b>} else {-}]}");
    defer tmpl.deinit();
    const out = try tmpl.render(.{ .moves = @as([]const Move, &moves) }, alc);
    defer alc.free(out);
    try std.testing.expectEqualStrings("[<b>2.5</b>][-]", out);
}

test "{ list.len } prints the count, as in a condition" {
    const alc = std.testing.allocator;
    const Item = struct { id: []const u8 };
    const items = [_]Item{ .{ .id = "a" }, .{ .id = "b" } };
    var tmpl = try Template.init(alc, "[{ items.len }][{ name.len }][{ none.len }]");
    defer tmpl.deinit();
    const out = try tmpl.render(.{ .items = @as([]const Item, &items), .name = "Ann" }, alc);
    defer alc.free(out);
    try std.testing.expectEqualStrings("[2][3][]", out);
}

test "== / != with a name on the right compares with its value" {
    // The right side used to be taken as text: `loc.id == selected_id`
    // compared with the string "selected_id", and no option was selected.
    const alc = std.testing.allocator;
    const Loc = struct { id: []const u8 };
    const locs = [_]Loc{ .{ .id = "a" }, .{ .id = "b" } };
    var tmpl = try Template.init(alc, "for (locs) |loc| {if (loc.id == selected_id) {[{ loc.id }]} else {{ loc.id }}}|if (count != limit) {differ}|if (count > low) {more}");
    defer tmpl.deinit();
    const out = try tmpl.render(.{ .locs = @as([]const Loc, &locs), .selected_id = "b", .count = 3, .limit = 5, .low = 2 }, alc);
    defer alc.free(out);
    try std.testing.expectEqualStrings("a[b]|differ|more", out);
}

test "== / != with a number, true or false on the right are literals" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "if (n == 0) {zero}|if (on == true) {on}|if (on != false) {not off}|if (t == -1) {minus}");
    defer tmpl.deinit();
    const out = try tmpl.render(.{ .n = 0, .on = true, .t = -1 }, alc);
    defer alc.free(out);
    try std.testing.expectEqualStrings("zero|on|not off|minus", out);
}

test "a function call in a condition is an error, not false" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "if (std.mem.eql(u8, m, \"fin\")) {yes} else {no}");
    defer tmpl.deinit();
    try std.testing.expectError(error.UnsupportedCondition, tmpl.render(.{ .m = "fin" }, alc));

    var cmp = try Template.init(alc, "if (len(items) > 0) {yes}");
    defer cmp.deinit();
    try std.testing.expectError(error.UnsupportedCondition, cmp.render(.{}, alc));

    // Parentheses inside a quoted literal are text.
    var quoted = try Template.init(alc, "if (label == \"a (b)\") {yes}");
    defer quoted.deinit();
    const out = try quoted.render(.{ .label = "a (b)" }, alc);
    defer alc.free(out);
    try std.testing.expectEqualStrings("yes", out);
}

test "unary not operator - does not break != operator" {
    const alc = std.testing.allocator;
    // "!=" contains "!" but never as the leading character of a trimmed
    // condition (there's always a left operand before it), so it must
    // keep working exactly as before this feature was added.
    var tmpl = try Template.init(alc,
        \\if (role != "council") { yes }
    );
    defer tmpl.deinit();
    const r1 = try tmpl.render(.{ .role = "admin" }, alc);
    defer alc.free(r1);
    try std.testing.expectEqualStrings("yes", r1);
    const r2 = try tmpl.render(.{ .role = "council" }, alc);
    defer alc.free(r2);
    try std.testing.expectEqualStrings("", r2);
}

test "list index access [0] in interpolation" {
    const alc = std.testing.allocator;
    const Item = struct { name: []const u8, value: i64 };
    const items = &[_]Item{
        .{ .name = "first", .value = 42 },
        .{ .name = "second", .value = 99 },
    };
    {
        var tmpl = try Template.init(alc, "{ items[0].name }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .items = items }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("first", r);
    }
    {
        var tmpl = try Template.init(alc, "{ items[1].name }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .items = items }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("second", r);
    }
    {
        var tmpl = try Template.init(alc, "{ items[0].value }");
        defer tmpl.deinit();
        const r = try tmpl.render(.{ .items = items }, alc);
        defer alc.free(r);
        try std.testing.expectEqualStrings("42", r);
    }
}

test "call syntax and script-tag attributes work inside if blocks too" {
    // Regression: parseTextNodes (used for if/for bodies) is a separate
    // code path from Parser.parseInterpolation/parseText — both the call
    // dispatch and the script/style attribute-vs-body split need to work
    // there too, not just at the top level.
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc,
        \\if (show) {
        \\  <script src='{ url }'>const x = { ignored };</script>
        \\}
    );
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .show = true, .url = "/app.js" }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings(
        "  <script src='/app.js'>const x = { ignored };</script>\n",
        r,
    );
}

test "call syntax with no registered helper renders empty" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "before[{ no_such_helper(\"app.css\") }]after");
    defer tmpl.deinit();
    const r = try tmpl.render(.{}, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("before[]after", r);
}

test "asset_url is built in: the file's URL (versioned once listen() set the static directory)" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "<link href=\"{ asset_url(\"css/app.css\") }\">");
    defer tmpl.deinit();
    const r = try tmpl.render(.{}, alc);
    defer alc.free(r);
    try std.testing.expect(std.mem.startsWith(u8, r, "<link href=\"/css/app.css"));
}

test "script tag attributes are still interpolated" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "<script src='{ url }'></script>");
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .url = "/app.js" }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("<script src='/app.js'></script>", r);
}

test "script tag body is still raw (not template-processed)" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "<script>const x = { url };</script>");
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .url = "ignored" }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("<script>const x = { url };</script>", r);
}

test "style tag attributes are still interpolated, body stays raw" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "<style data-theme='{ theme }'>[x-cloak] { display: none; }</style>");
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .theme = "dark" }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("<style data-theme='dark'>[x-cloak] { display: none; }</style>", r);
}

test "call syntax does not regress plain variable interpolation" {
    const alc = std.testing.allocator;
    // Names/paths that could superficially resemble a call must still
    // resolve as plain variables when there's no "(" right after them.
    var tmpl = try Template.init(alc, "{ user.name }");
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .user = .{ .name = "Seven" } }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("Seven", r);
}

test "inline component - self-closing invocation" {
    // Define an inline component at root level, then invoke it via self-closing tag.
    const alc = std.testing.allocator;
    const template_str =
        \\<Header>
        \\<h1>{ title }</h1>
        \\</Header>
        \\<div class="page">
        \\<Header title="{ page_title }" />
        \\</div>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .page_title = "My Page" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<h1>My Page</h1>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<div class=\"page\">") != null);
    // The definition block itself should NOT render at the definition site.
    try std.testing.expect(std.mem.indexOf(u8, result, "Header") == null);
}

test "inline component - with slot" {
    // Define an inline component with a { slot }, invoke it with content.
    const alc = std.testing.allocator;
    const template_str =
        \\<Card>
        \\<div class="card"><h2>{ title }</h2><div class="body">{ slot }</div></div>
        \\</Card>
        \\<div>
        \\<Card title="Notice">
        \\<p>Hello</p>
        \\</Card>
        \\</div>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .title = "ignored" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<h2>Notice</h2>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<p>Hello</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<div class=\"card\">") != null);
}

test "inline component - resolves parent context" {
    // The inline component's body resolves variables from the caller's context.
    const alc = std.testing.allocator;
    const template_str =
        \\<List>
        \\<ul>
        \\for (items) |item| {
        \\<li>{ item.name }</li>
        \\}
        \\</ul>
        \\</List>
        \\<List />
    ;
    const Item = struct { name: []const u8 };
    const items = &[_]Item{ .{ .name = "Alice" }, .{ .name = "Bob" } };
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .items = items }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>Alice</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<li>Bob</li>") != null);
}

test "multiple inline components in same file" {
    // Two inline components defined and invoked in one template.
    const alc = std.testing.allocator;
    const template_str =
        \\<Header>
        \\<h1>{ title }</h1>
        \\</Header>
        \\<Footer>
        \\<p>{ copyright }</p>
        \\</Footer>
        \\<Header title="{ page_title }" />
        \\<Footer />
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.render(.{ .page_title = "Welcome", .copyright = "2024" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<h1>Welcome</h1>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "<p>2024</p>") != null);
}

test "inline component does not shadow existing file component" {
    // File component "Title" exists. <Title>...</Title> at root level is an
    // invocation (not a definition) since the name is already registered.
    const alc = std.testing.allocator;
    const file_component = "<h1>FILE: { text }</h1><div>{ slot }</div>";
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "Title"), try alc.dupe(u8, file_component));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    const template_str =
        \\<div><Title>
        \\<p>slot content</p>
        \\</Title></div>
        \\<Title text="{ msg }" />
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    tmpl.components = components;
    const result = try tmpl.render(.{ .msg = "hello" }, alc);
    defer alc.free(result);
    // File component renders (inline does not shadow).
    try std.testing.expect(std.mem.indexOf(u8, result, "FILE: hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "slot content") != null);
}

test "renderFragment renders inline component with for loop and context" {
    // renderFragment("DataList", data) should render the inline component's
    // template with the provided context, without layout or other nodes.
    const alc = std.testing.allocator;
    const template_str =
        \\<DataList>
        \\<ul>
        \\for (items) |item| {
        \\<li>{ item.name }</li>
        \\}
        \\</ul>
        \\</DataList>
        \\<p>other content</p>
    ;
    const Item = struct { name: []const u8 };
    const items = &[_]Item{ .{ .name = "Alice" }, .{ .name = "Bob" } };
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();

    const fragment = try tmpl.renderFragment("DataList", .{ .items = items }, alc);
    defer alc.free(fragment);

    // Fragment must contain the list items from the inline component
    try std.testing.expect(std.mem.indexOf(u8, fragment, "<li>Alice</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, fragment, "<li>Bob</li>") != null);
    // Fragment must NOT contain "other content" (outside the component)
    try std.testing.expect(std.mem.indexOf(u8, fragment, "other content") == null);
}

test "renderFragment resolves context variables" {
    // renderFragment should resolve variables passed via context.
    const alc = std.testing.allocator;
    const template_str =
        \\<Greeting>
        \\<h1>{ message }, { name }!</h1>
        \\</Greeting>
        \\<p>unrelated</p>
    ;
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    const result = try tmpl.renderFragment("Greeting", .{ .message = "Hello", .name = "World" }, alc);
    defer alc.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "<h1>Hello, World!</h1>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "unrelated") == null);
}

test "renderFragment returns error on unknown component" {
    const alc = std.testing.allocator;
    const template_str = "<p>nothing here</p>";
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    try std.testing.expectError(error.ComponentNotFound, tmpl.renderFragment("NonExistent", .{}, alc));
}

test "renderFragment does not include layout" {
    // renderFragment should NOT extend layout, even if the template has extends.
    const alc = std.testing.allocator;
    const layout_html = "<html><body>{ slot }</body></html>";
    const template_str =
        \\extends "layout"
        \\<MyComp>
        \\<p>fragment content</p>
        \\</MyComp>
        \\<p>page content</p>
    ;
    var components = std.StringHashMapUnmanaged([]const u8){};
    try components.put(alc, try alc.dupe(u8, "layout"), try alc.dupe(u8, layout_html));
    defer {
        var iter = components.iterator();
        while (iter.next()) |entry| {
            alc.free(entry.key_ptr.*);
            alc.free(entry.value_ptr.*);
        }
        components.deinit(alc);
    }
    var tmpl = try Template.init(alc, template_str);
    defer tmpl.deinit();
    tmpl.components = components;
    const fragment = try tmpl.renderFragment("MyComp", .{}, alc);
    defer alc.free(fragment);
    // Must contain the fragment content
    try std.testing.expect(std.mem.indexOf(u8, fragment, "fragment content") != null);
    // Must NOT contain layout elements
    try std.testing.expect(std.mem.indexOf(u8, fragment, "<html>") == null);
    try std.testing.expect(std.mem.indexOf(u8, fragment, "<body>") == null);
    try std.testing.expect(std.mem.indexOf(u8, fragment, "page content") == null);
}

test "raw <script> body after leading text inside a for body is not interpolated" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc,
        \\for (items) |i| {
        \\  <p>{ i }</p><script>let o = { a: 1 };</script>
        \\}
    );
    defer tmpl.deinit();
    const items = [_][]const u8{"x"};
    const r = try tmpl.render(.{ .items = &items }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("  <p>x</p><script>let o = { a: 1 };</script>\n", r);
}

test "raw <style> body after leading text inside an if body is not interpolated" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc,
        \\if (show) {
        \\  text <style>.a { color: red; }</style> { name }
        \\}
    );
    defer tmpl.deinit();
    const r = try tmpl.render(.{ .show = true, .name = "n" }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings("  text <style>.a { color: red; }</style> n\n", r);
}

test "{ name if (cond) }: boolean attribute present only when cond holds" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "<input name=\"q\" { disabled if (locked) } { required if (need) }>");
    defer tmpl.deinit();
    const on = try tmpl.render(.{ .locked = true, .need = false }, alc);
    defer alc.free(on);
    try std.testing.expectEqualStrings("<input name=\"q\" disabled >", on);
    const off = try tmpl.render(.{ .locked = false, .need = true }, alc);
    defer alc.free(off);
    try std.testing.expectEqualStrings("<input name=\"q\"  required>", off);
}

test "{ name if (cond) } and { \"class\" if (cond) } read the loop variable inside for and if bodies" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc,
        \\for (items) |o| {<option { selected if (o.on) }>{ o.name }</option><i class="{ "sel" if (o.on) }"></i>}
        \\if (show) {<input { checked if (show) }>}
    );
    defer tmpl.deinit();
    const Item = struct { name: []const u8, on: bool };
    const items = [_]Item{ .{ .name = "a", .on = true }, .{ .name = "b", .on = false } };
    const r = try tmpl.render(.{ .items = &items, .show = true }, alc);
    defer alc.free(r);
    try std.testing.expectEqualStrings(
        "<option selected>a</option><i class=\"sel\"></i><option >b</option><i class=\"\"></i>\n<input checked>",
        r,
    );
}

test "{ \"class\" if (cond) }: conditional class, with comparisons" {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, "<a class=\"ui-btn { \"ui-btn-active\" if (tab == \"home\") }\">x</a>");
    defer tmpl.deinit();
    const on = try tmpl.render(.{ .tab = "home" }, alc);
    defer alc.free(on);
    try std.testing.expectEqualStrings("<a class=\"ui-btn ui-btn-active\">x</a>", on);
    const off = try tmpl.render(.{ .tab = "other" }, alc);
    defer alc.free(off);
    try std.testing.expectEqualStrings("<a class=\"ui-btn \">x</a>", off);
}

// ── Syntax errors: where, what, and the form that works ─────────────────

const parser = @import("parser.zig");

/// Parses `src` without logging and returns what `parser.failure` says.
fn syntaxFailure(alc: std.mem.Allocator, src: []const u8, expected: anyerror) !parser.Failure {
    var p = parser.Parser.init(alc, src);
    p.log_failure = false;
    try std.testing.expectError(expected, p.parse());
    return (try parser.failure(alc, src)) orelse error.NoFailureRecorded;
}

test "syntax error: { if (cond) \"x\" } inside a for names the line, the text and the form that works" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = try syntaxFailure(arena.allocator(),
        \\<table>
        \\  for (rows) |r| {
        \\  <tr><td>
        \\    <button class="badge { if (r.effect == "allow") "badge-success" } badge-sm">x</button>
        \\  </td></tr>
        \\  }
        \\</table>
    , error.ExpectedBrace);
    try std.testing.expectEqual(@as(usize, 4), f.line);
    try std.testing.expectEqualStrings("{ if (r.effect == \"allow\") \"badge-success\" }", f.snippet);
    try std.testing.expectEqualStrings("an `if` inside { } needs its body in braces", f.message);
    try std.testing.expectEqualStrings("{ \"badge-success\" if (r.effect == \"allow\") } (a class or an attribute), or if (r.effect == \"allow\") { ... }", f.fix);
}

test "syntax error: { if (cond) \"a\" else \"b\" } suggests the if/else block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = try syntaxFailure(arena.allocator(),
        \\for (rules) |r| {
        \\<button class="badge { if (r.effect == "allow") "badge-success" else "badge-error" }">x</button>
        \\}
    , error.ExpectedBrace);
    try std.testing.expectEqual(@as(usize, 2), f.line);
    try std.testing.expectEqualStrings("an `if` inside { } needs its body in braces", f.message);
    try std.testing.expectEqualStrings("if (r.effect == \"allow\") { badge-success } else { badge-error }", f.fix);
}

test "syntax error: the forms suggested render as meant inside a for" {
    const alc = std.testing.allocator;
    const Rule = struct { effect: []const u8 };
    const rules = [_]Rule{ .{ .effect = "allow" }, .{ .effect = "deny" } };
    var tmpl = try Template.init(alc,
        \\for (rules) |r| {<b class="{ "ok" if (r.effect == "allow") }|if (r.effect == "allow") { yes } else { no }"></b>}
    );
    defer tmpl.deinit();
    const html = try tmpl.render(.{ .rules = &rules }, alc);
    defer alc.free(html);
    try std.testing.expectEqualStrings("<b class=\"ok|yes\"></b><b class=\"|no\"></b>", html);
}

test "syntax error: block if, for and an unclosed { each say where and how" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const no_body = try syntaxFailure(a, "<p>\nif (ready) <b>go</b>\n</p>", error.ExpectedBrace);
    try std.testing.expectEqual(@as(usize, 2), no_body.line);
    try std.testing.expectEqualStrings("if (ready) <b>go</b>", no_body.snippet);
    try std.testing.expectEqualStrings("`if (...)` needs its body in braces right after the condition", no_body.message);

    const no_capture = try syntaxFailure(a, "<ul>\n\n  for (items) { <li>x</li> }\n</ul>", error.ExpectedCapture);
    try std.testing.expectEqual(@as(usize, 3), no_capture.line);
    try std.testing.expectEqualStrings("for (items) |item| { ... }", no_capture.fix);

    const open_block = try syntaxFailure(a, "<ul>\nfor (items) |it| {\n<li>{ it }</li>\n</ul>", error.UnclosedBrace);
    try std.testing.expectEqual(@as(usize, 2), open_block.line);

    const open_expr = try syntaxFailure(a, "<p>\nHello { name</p>", error.UnclosedInterpolation);
    try std.testing.expectEqual(@as(usize, 2), open_expr.line);
    try std.testing.expectEqualStrings("{ name</p>", open_expr.snippet);

    // Inside a for body too, at its line in the file: `{ it.name}` (no
    // space before the brace) keeps the block balanced but never closes.
    const in_body = try syntaxFailure(a, "for (items) |it| {\n<li>\n{ it.name}</li>\n}", error.UnclosedInterpolation);
    try std.testing.expectEqual(@as(usize, 3), in_body.line);
    try std.testing.expectEqualStrings("{ it.name}</li>", in_body.snippet);
}

test "syntax error: no failure is reported for a template that parsed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try syntaxFailure(arena.allocator(), "{ if (x) \"y\" }", error.ExpectedBrace);
    const good = "<p>{ x }</p>";
    var p = parser.Parser.init(arena.allocator(), good);
    _ = try p.parse();
    try std.testing.expectEqual(@as(?parser.Failure, null), try parser.failure(arena.allocator(), good));
}

test "a field that points to a struct renders the struct's fields" {
    const Book = struct { title: []const u8, year: u32 };
    const book: Book = .{ .title = "Piranesi", .year = 2020 };
    var tmpl = try Template.init(std.testing.allocator, "<p>{ b.title } { b.year }</p>");
    defer tmpl.deinit();
    const out = try tmpl.render(.{ .b = &book }, std.testing.allocator);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("<p>Piranesi 2020</p>", out);
}

const i18n = @import("../i18n/i18n.zig");
const test_catalogs = &i18n.Translations(@import("../i18n/test_source.zig")).catalogs;

/// `src` rendered with `data` for a request in the test catalogs'
/// language `locale` (0 English, 1 Brazilian Portuguese); null: no
/// translations.
fn renderIn(src: []const u8, data: anytype, locale: ?usize) ![]const u8 {
    const alc = std.testing.allocator;
    var tmpl = try Template.init(alc, src);
    defer tmpl.deinit();
    if (locale) |l| tmpl.translator = .{ .catalogs = test_catalogs, .locale = l };
    return tmpl.render(data, alc);
}

fn expectRendered(want: []const u8, src: []const u8, data: anytype, locale: ?usize) !void {
    const out = try renderIn(src, data, locale);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(want, out);
}

test "t(): the key's text in the request's language, its values put in and escaped" {
    const src = "<p>{ t(\"hello\", name: user.name) }</p>";
    const data = .{ .user = .{ .name = "<Ann>" } };
    try expectRendered("<p>Hello, &lt;Ann&gt;!</p>", src, data, 0);
    try expectRendered("<p>Hello (pt-BR), &lt;Ann&gt;!</p>", src, data, 1);
    try expectRendered("Hello (pt-BR), Bea!", "{ t(\"hello\", name: \"Bea\") }", .{}, 1);
}

test "t(): a plural takes the form its count picks in the language" {
    const src = "{ t(\"items\", count: items.len) }";
    try expectRendered("1 item", src, .{ .items = &[_]u8{1} }, 0);
    try expectRendered("0 items", src, .{ .items = &[_]u8{} }, 0);
    try expectRendered("0 item (pt-BR)", src, .{ .items = &[_]u8{} }, 1);
    try expectRendered("3 items (pt-BR)", "{ t(\"items\", count: 3) }", .{}, 1);
    try expectRendered("2 items (pt-BR)", "{ t(\"items\", count: n) }", .{ .n = 2 }, 1);
}

test "t(): a key the language lacks comes in the default language; an unknown key as itself" {
    try expectRendered("Bye", "{ t(\"bye\") }", .{}, 1);
    try expectRendered("nav.none", "{ t(\"nav.none\") }", .{}, 1);
    try expectRendered("hello", "{ t(\"hello\") }", .{}, null);
}

test "locale(): the request's language, nothing without translations" {
    try expectRendered("<html lang=\"pt-BR\">", "<html lang=\"{ locale() }\">", .{}, 1);
    try expectRendered("<html lang=\"\">", "<html lang=\"{ locale() }\">", .{}, null);
}

test "a t() that does not read is a syntax error" {
    try std.testing.expectError(error.BadTranslateCall, Template.init(std.testing.allocator, "{ t(hello) }"));
}
