// A component's `-- props:` declaration (render/props_decl.zig) at render
// time: defaults, required props, unknown props and literal types.

const std = @import("std");
const template_mod = @import("template.zig");
const Template = template_mod.Template;
const Strictness = template_mod.Strictness;

const t = std.testing;

const Comps = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .{},

    fn add(self: *Comps, name: []const u8, html: []const u8) !void {
        try self.map.put(t.allocator, try t.allocator.dupe(u8, name), try t.allocator.dupe(u8, html));
    }

    fn deinit(self: *Comps) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            t.allocator.free(e.key_ptr.*);
            t.allocator.free(e.value_ptr.*);
        }
        self.map.deinit(t.allocator);
    }
};

fn render(comps: *Comps, strict: Strictness, src: []const u8, context: anytype) ![]const u8 {
    var tmpl = try Template.initNamed(t.allocator, src, "test/page");
    defer tmpl.deinit();
    tmpl.components = comps.map;
    tmpl.strict = strict;
    return tmpl.render(context, t.allocator);
}

fn expectOk(comps: *Comps, src: []const u8, context: anytype, expected: []const u8) !void {
    inline for (.{ Strictness.off, Strictness.warn, Strictness.@"error" }) |mode| {
        const out = try render(comps, mode, src, context);
        defer t.allocator.free(out);
        try t.expectEqualStrings(expected, out);
    }
}

/// A problem with the props: the same output in `.off` and `.warn`,
/// error.TemplatePropInvalid in `.error`.
fn expectProblem(comps: *Comps, src: []const u8, context: anytype, expected: []const u8) !void {
    inline for (.{ Strictness.off, Strictness.warn }) |mode| {
        const out = try render(comps, mode, src, context);
        defer t.allocator.free(out);
        try t.expectEqualStrings(expected, out);
    }
    try t.expectError(error.TemplatePropInvalid, render(comps, .@"error", src, context));
}

const card =
    \\-- props: title!, year: int, finished: bool = false, size = "md"
    \\<b class="{ size }">{ title } ({ year ?? "?" })if (finished) { ✓ }</b>
;

test "props: the header is not rendered; defaults fill what the call leaves out" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Card", card);
    try expectOk(&comps, "<Card title=\"Piranesi\" />", .{}, "<b class=\"md\">Piranesi (?)</b>");
    try expectOk(&comps, "<Card title=\"A\" year=\"1969\" finished=\"true\" size=\"lg\" />", .{}, "<b class=\"lg\">A (1969)✓</b>");
    try expectOk(&comps, "<Card title=\"A\" finished=\"false\" />", .{}, "<b class=\"md\">A (?)</b>");
}

test "props: a required prop may come from the caller's scope" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Card", card);
    try expectOk(&comps, "<Card />", .{ .title = "from the page" }, "<b class=\"md\">from the page (?)</b>");
    try expectOk(&comps, "<Card title=\"{ name }\" />", .{ .name = "expr" }, "<b class=\"md\">expr (?)</b>");
}

test "props: a required prop nobody gives, an unknown prop, a literal of the wrong type" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Card", card);
    try expectProblem(&comps, "<Card />", .{}, "<b class=\"md\"> (?)</b>");
    try expectProblem(&comps, "<Card title=\"A\" colour=\"red\" />", .{}, "<b class=\"md\">A (?)</b>");
    try expectProblem(&comps, "<Card title=\"A\" year=\"1969x\" />", .{}, "<b class=\"md\">A (1969x)</b>");
    try expectProblem(&comps, "<Card title=\"A\" finished=\"yes\" />", .{}, "<b class=\"md\">A (?)✓</b>");
}

test "props: a default is for when nobody gives the value; the caller's scope does" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Card", card);
    try expectOk(&comps, "<Card />", .{ .title = "T", .size = "xl", .finished = true }, "<b class=\"xl\">T (?)✓</b>");
    try expectOk(&comps, "<Card size=\"sm\" />", .{ .title = "T", .size = "xl" }, "<b class=\"sm\">T (?)</b>");
}

test "props: an optional prop left out is declared, not a name that is not there" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Tag", "-- props: label, note\n<i>{ label }{ note }</i>");
    // `note` is used without being given: declared with no value, so no
    // "name not found" either.
    try expectOk(&comps, "<Tag label=\"x\" />", .{}, "<i>x</i>");
}

test "props: a component that declares its props sees nothing else of its caller" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Badge", "-- props: label\n<i>{ label }|{ theme ?? \"plain\" }|{ slot }</i>");
    // `theme` is the page's, not a prop: the component does not see it.
    try expectOk(&comps, "<Badge label=\"x\" />", .{ .theme = "dark" }, "<i>x|plain|</i>");
    // A declared prop the call leaves out still comes from the caller.
    try expectOk(&comps, "<Badge />", .{ .label = "page", .theme = "dark" }, "<i>page|plain|</i>");
    // The slot content is the caller's markup: it sees the caller's names.
    try expectOk(&comps, "<Badge label=\"x\"><b>{ theme }</b></Badge>", .{ .theme = "dark" }, "<i>x|plain|<b>dark</b></i>");
    // Without the header, the caller's names are in sight as before.
    try comps.add("Open", "<i>{ theme ?? \"plain\" }</i>");
    try expectOk(&comps, "<Open />", .{ .theme = "dark" }, "<i>dark</i>");
}

test "props: a component without the header works as before" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Plain", "<u>{ anything }</u>");
    const out = try render(&comps, .off, "<Plain anything=\"ok\" extra=\"fine\" />", .{});
    defer t.allocator.free(out);
    try t.expectEqualStrings("<u>ok</u>", out);
}

test "props: a header that does not parse is a syntax error of the component" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Bad", "-- props: year: float\n<u>x</u>");
    try t.expectError(error.InvalidPropsHeader, render(&comps, .off, "<Bad />", .{}));
}

test "props: a fragment is rendered as a call `<Name />` from the data: defaults, required props" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Card", card);
    var tmpl = try Template.initNamed(t.allocator, "<p>page</p>", "test/page");
    defer tmpl.deinit();
    tmpl.components = comps.map;
    tmpl.strict = .@"error";
    const out = try tmpl.renderFragment("Card", .{ .title = "Piranesi", .finished = true }, t.allocator);
    defer t.allocator.free(out);
    try t.expectEqualStrings("<b class=\"md\">Piranesi (?)✓</b>", out);
    try t.expectError(error.TemplatePropInvalid, tmpl.renderFragment("Card", .{ .year = 1969 }, t.allocator));
}

const button =
    \\-- props: label!, variant: primary|ghost = "primary", ...attrs
    \\<button class="b-{ variant }" { attrs }>{ label }</button>
;

test "attrs: what the call gives besides the props, in the caller's scope" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Button", button);

    try expectOk(&comps,
        \\<Button label="Delete" variant="ghost" type="submit" hx-post="/books/{ id }" hx-confirm="Delete { name }?" />
    , .{ .id = 7, .name = "a \"b\" <c>" },
        \\<button class="b-ghost" type="submit" hx-post="/books/7" hx-confirm="Delete a &quot;b&quot; &lt;c&gt;?">Delete</button>
    );
    try expectOk(&comps, "<Button label=\"Save\" />", .{}, "<button class=\"b-primary\" >Save</button>");
}

test "attrs: an attribute that is on by being there follows its value" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Button", button);

    try expectOk(&comps, "<Button label=\"a\" disabled=\"{ yes }\" hidden=\"{ no }\" autofocus />", .{ .yes = true, .no = false }, "<button class=\"b-primary\" disabled  autofocus>a</button>");
}

test "attrs: data never adds an attribute nor ends a value" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Button", button);

    try expectOk(&comps, "<Button label=\"a\" title='{ t }' data-x=\"{ t }\" />", .{ .t = "' onclick='x\" onload=\"y" }, "<button class=\"b-primary\" title='&#39; onclick=&#39;x&quot; onload=&quot;y' data-x=\"&#39; onclick=&#39;x&quot; onload=&quot;y\">a</button>");
}

test "attrs: a typo, a class, and a component that takes none are problems" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Button", button);
    try comps.add("Plain", "-- props: label\n<b>{ label }</b>");

    try expectProblem(&comps, "<Button label=\"a\" varaint=\"ghost\" />", .{}, "<button class=\"b-primary\" >a</button>");
    try expectProblem(&comps, "<Button label=\"a\" class=\"mt-4\" />", .{}, "<button class=\"b-primary\" >a</button>");
    try expectProblem(&comps, "<Plain label=\"a\" hx-get=\"/x\" />", .{}, "<b>a</b>");
}

test "one of: a value that is not one of them is a problem, written or from the data" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Button", button);

    const State = enum { primary, ghost };
    try expectOk(&comps, "<Button label=\"a\" variant=\"{ v }\" />", .{ .v = "ghost" }, "<button class=\"b-ghost\" >a</button>");
    try expectOk(&comps, "<Button label=\"a\" variant=\"{ v }\" />", .{ .v = State.ghost }, "<button class=\"b-ghost\" >a</button>");
    try expectProblem(&comps, "<Button label=\"a\" variant=\"gost\" />", .{}, "<button class=\"b-gost\" >a</button>");
    try expectProblem(&comps, "<Button label=\"a\" variant=\"{ v }\" />", .{ .v = "gost" }, "<button class=\"b-gost\" >a</button>");
}

test "a prop is text with names in it, in either quotes, or just there" {
    var comps: Comps = .{};
    defer comps.deinit();
    try comps.add("Card", card);

    try expectOk(&comps, "<Card title=\"{ a }-{ b }\" size='s{ n }' finished />", .{ .a = "<x>", .b = "y", .n = 1 }, "<b class=\"s1\">&lt;x&gt;-y (?)✓</b>");
}
