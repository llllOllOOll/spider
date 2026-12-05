//! Internal: parses a component call (`<Button label="Save" disabled
//! hx-post="/books/{ id }" />`) into its node. A value is read as it is in an
//! element's attribute: text, `{ }` and `if`, in either kind of quotes.

const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const Node = ast.Node;
const Prop = ast.Prop;

/// Parses the call at `pos` (its `<`) and leaves `pos` after it.
pub fn parse(alc: std.mem.Allocator, template: []const u8, pos: *usize) parser.ParseError!Node {
    const at = template[pos.*..];
    pos.* += 1;

    const name_start = pos.*;
    while (pos.* < template.len and !isNameEnd(template[pos.*])) pos.* += 1;
    const name = try alc.dupe(u8, template[name_start..pos.*]);
    errdefer alc.free(name);

    var props: std.ArrayList(Prop) = .empty;
    errdefer {
        for (props.items) |prop| ast.freeProp(prop, alc);
        props.deinit(alc);
    }
    while (true) {
        parser.skipWhitespace(template, pos);
        if (pos.* >= template.len) return parser.fail(.component_tag, at);
        if (template[pos.*] == '/' or template[pos.*] == '>') break;
        try props.append(alc, try parseProp(alc, template, pos, at));
    }

    const self_closing = template[pos.*] == '/';
    if (self_closing) pos.* += 1;
    if (pos.* < template.len and template[pos.*] == '>') pos.* += 1;

    const slot_content = if (self_closing) null else try slotContent(alc, template, pos, name);
    errdefer if (slot_content) |content| alc.free(content);
    return .{ .component = .{
        .name = name,
        .props = try props.toOwnedSlice(alc),
        .self_closing = self_closing,
        .slot_content = slot_content,
    } };
}

/// What is between the tag just read and its closing one, when there is one,
/// without the line breaks and indentation around it: a call written on
/// lines of its own leaves no blank lines in the page.
fn slotContent(alc: std.mem.Allocator, template: []const u8, pos: *usize, name: []const u8) !?[]const u8 {
    const close_tag = try std.fmt.allocPrint(alc, "</{s}>", .{name});
    defer alc.free(close_tag);
    const end = std.mem.indexOfPos(u8, template, pos.*, close_tag) orelse return null;
    const content = std.mem.trim(u8, template[pos.*..end], " \t\r\n");
    pos.* = end + close_tag.len;
    return if (content.len == 0) null else try alc.dupe(u8, content);
}

fn parseProp(alc: std.mem.Allocator, template: []const u8, pos: *usize, at: []const u8) parser.ParseError!Prop {
    if (std.mem.startsWith(u8, template[pos.*..], spread)) {
        pos.* += spread.len;
        return newProp(alc, "attrs", "attrs", .spread, '"');
    }

    const name_start = pos.*;
    while (pos.* < template.len and isNameChar(template[pos.*])) pos.* += 1;
    const name = template[name_start..pos.*];
    if (name.len == 0) return parser.fail(.component_tag, at);

    const after_name = pos.*;
    parser.skipWhitespace(template, pos);
    if (pos.* >= template.len or template[pos.*] != '=') {
        pos.* = after_name;
        return newProp(alc, name, "true", .bare, '"');
    }
    pos.* += 1;
    parser.skipWhitespace(template, pos);
    if (pos.* >= template.len) return parser.fail(.component_tag, at);

    const is_js = parser.isJsAttributeName(name);
    const quote = template[pos.*];
    if (quote == '{') {
        const close = std.mem.indexOfScalarPos(u8, template, pos.*, '}') orelse return parser.fail(.component_tag, at);
        const expr = wholeExpr(template[pos.* .. close + 1], is_js) orelse return parser.fail(.component_tag, at);
        pos.* = close + 1;
        return newProp(alc, name, expr, .expr, '"');
    }
    if (quote != '"' and quote != '\'') {
        const start = pos.*;
        while (pos.* < template.len and !isNameEnd(template[pos.*])) pos.* += 1;
        if (pos.* == start) return parser.fail(.component_tag, at);
        return newProp(alc, name, template[start..pos.*], .literal, '"');
    }

    const start = pos.* + 1;
    const end = try valueEnd(template, start, quote, is_js) orelse return parser.fail(.component_tag, at);
    const value = template[start..end];
    pos.* = end + 1;

    if (wholeExpr(value, is_js)) |expr| return newProp(alc, name, expr, .expr, quote);
    if (!hasParts(value, is_js)) return newProp(alc, name, value, .literal, quote);
    var prop = try newProp(alc, name, value, .mixed, quote);
    errdefer ast.freeProp(prop, alc);
    prop.parts = if (is_js) try jsParts(alc, value) else try parser.parseTextNodes(alc, value);
    return prop;
}

/// The caller's own extra attributes, handed on.
const spread = "{ attrs }";

fn newProp(alc: std.mem.Allocator, name: []const u8, value: []const u8, form: Prop.Form, quote: u8) !Prop {
    const owned_name = try alc.dupe(u8, name);
    errdefer alc.free(owned_name);
    return .{ .name = owned_name, .value = try alc.dupe(u8, value), .form = form, .quote = quote };
}

/// Where the value that starts at `start` ends: its `quote`, not one inside a
/// `{ }` or the condition of an `if`. Null when it is never closed.
fn valueEnd(template: []const u8, start: usize, quote: u8, is_js: bool) parser.ParseError!?usize {
    var i = start;
    while (i < template.len) {
        const rest = template[i..];
        if (rest[0] == quote) return i;
        if (std.mem.startsWith(u8, rest, "{{")) {
            i = if (std.mem.indexOf(u8, rest, "}}")) |close| i + close + 2 else i + 2;
        } else if (opensExpr(rest, is_js)) {
            i += (std.mem.indexOf(u8, rest, " }") orelse return parser.fail(.unclosed_interpolation, rest)) + 2;
        } else if (!is_js and opensBlock(rest)) {
            i += (parser.closeParen(rest, std.mem.indexOfScalar(u8, rest, '(').? + 1) orelse return parser.fail(.unclosed_paren, rest)) + 1;
        } else i += 1;
    }
    return null;
}

/// `{ name }` and nothing else: the name. `{name}` too.
fn wholeExpr(value: []const u8, is_js: bool) ?[]const u8 {
    if (value.len < 2 or value[0] != '{' or value[value.len - 1] != '}') return null;
    const inner = std.mem.trim(u8, value[1 .. value.len - 1], " \t\r\n");
    if (std.mem.indexOfAny(u8, inner, "{}(?\"") != null) return null;
    return if (is_js and !parser.isPlainExpr(inner)) null else inner;
}

fn hasParts(value: []const u8, is_js: bool) bool {
    for (0..value.len) |i| {
        const rest = value[i..];
        if (std.mem.startsWith(u8, rest, "{{") or opensExpr(rest, is_js)) return true;
        if (!is_js and opensBlock(rest)) return true;
    }
    return false;
}

/// The text and the `{ name }`s of a value that holds JavaScript, whose other
/// braces are the script's.
fn jsParts(alc: std.mem.Allocator, value: []const u8) parser.ParseError![]Node {
    var parts: std.ArrayList(Node) = .empty;
    errdefer {
        for (parts.items) |n| ast.freeNode(n, alc);
        parts.deinit(alc);
    }
    var text_start: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        const rest = value[i..];
        const raw_end = if (std.mem.startsWith(u8, rest, "{{")) std.mem.indexOf(u8, rest, "}}") else null;
        if (raw_end == null and !opensExpr(rest, true)) {
            i += 1;
            continue;
        }
        if (i > text_start) try parts.append(alc, .{ .text = try alc.dupe(u8, value[text_start..i]) });
        if (raw_end) |end| {
            try parts.append(alc, .{ .text = try alc.dupe(u8, rest[1 .. end + 1]) });
            i += end + 2;
        } else {
            const end = std.mem.indexOf(u8, rest, " }").?;
            try parts.append(alc, try parser.exprNode(alc, rest[2..end]));
            i += end + 2;
        }
        text_start = i;
    }
    if (text_start < value.len) try parts.append(alc, .{ .text = try alc.dupe(u8, value[text_start..]) });
    return parts.toOwnedSlice(alc);
}

/// `{ ` at the start of `rest` is the template's: in JavaScript, only around
/// a plain name.
fn opensExpr(rest: []const u8, is_js: bool) bool {
    if (!std.mem.startsWith(u8, rest, "{ ")) return false;
    if (!is_js) return true;
    const close = std.mem.indexOf(u8, rest, " }") orelse return false;
    return close >= 2 and parser.isPlainExpr(rest[2..close]);
}

fn opensBlock(rest: []const u8) bool {
    return std.mem.startsWith(u8, rest, "if (") or std.mem.startsWith(u8, rest, "for (");
}

fn isNameEnd(c: u8) bool {
    return c == '/' or c == '>' or std.ascii.isWhitespace(c);
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_:@.", c) != null;
}

const t = std.testing;

/// Parses `call` and gives its only node; freed by the caller's arena.
fn parseCall(arena: std.mem.Allocator, call: []const u8) !Node {
    var pos: usize = 0;
    const node = try parse(arena, call, &pos);
    try t.expectEqual(call.len, pos);
    return node;
}

fn expectProp(prop: Prop, name: []const u8, value: []const u8, form: Prop.Form) !void {
    try t.expectEqualStrings(name, prop.name);
    try t.expectEqualStrings(value, prop.value);
    try t.expectEqual(form, prop.form);
}

test "a value is text, a name, or text with names in it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const props = (try parseCall(arena.allocator(),
        \\<Card title="Lamp" id="{ id }" href="/lamps/{ id }/edit" label='{ name }-x'
        \\      class="a { "b" if (on) } if (tab == "c") { d }" raw="{{ id }}" n=3 wide={ is_wide } disabled />
    )).component.props;

    try t.expectEqual(9, props.len);
    try expectProp(props[0], "title", "Lamp", .literal);
    try expectProp(props[1], "id", "id", .expr);
    try expectProp(props[2], "href", "/lamps/{ id }/edit", .mixed);
    try expectProp(props[3], "label", "{ name }-x", .mixed);
    try expectProp(props[4], "class", "a { \"b\" if (on) } if (tab == \"c\") { d }", .mixed);
    try expectProp(props[5], "raw", "{{ id }}", .mixed);
    try expectProp(props[6], "n", "3", .literal);
    try expectProp(props[7], "wide", "is_wide", .expr);
    try expectProp(props[8], "disabled", "true", .bare);
    try t.expectEqual(3, props[2].parts.len);
    try t.expectEqual('\'', props[3].quote);
}

test "JavaScript keeps its own braces and gives up plain names only" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const props = (try parseCall(arena.allocator(),
        \\<Card x-data="{ open: false }" @click="if (open) { go('{ id }') }" :class="{ 'on': open }" onclick="{ code }" />
    )).component.props;

    try expectProp(props[0], "x-data", "{ open: false }", .literal);
    try expectProp(props[1], "@click", "if (open) { go('{ id }') }", .mixed);
    try expectProp(props[2], ":class", "{ 'on': open }", .literal);
    try expectProp(props[3], "onclick", "code", .expr);
    try t.expectEqual(3, props[1].parts.len);
}

test "a call with content, and one that hands its attributes on" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const call = (try parseCall(arena.allocator(), "<Box wide { attrs }> <b>x</b> </Box>")).component;

    try t.expect(!call.self_closing);
    try t.expectEqualStrings("<b>x</b>", call.slot_content.?);
    try expectProp(call.props[1], "attrs", "attrs", .spread);
}

test "a tag that cannot be read is an error, not a crash" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "<Card",
        "<Card title",
        "<Card title=",
        "<Card title=\"Lamp",
        "<Card title=\"{ name }-x",
        "<Card title={ name",
        "<Card title={ a if (b) } />",
        "<Card if (on) { wide } />",
        "<Card \"Lamp\" />",
    }) |call| {
        var pos: usize = 0;
        try t.expectError(error.BadComponentTag, parse(arena.allocator(), call, &pos));
    }
}

test "what is parsed is freed" {
    var pos: usize = 0;
    const call = "<Card title=\"{ a }-{ b }\" @click=\"go('{ id }')\" { attrs } wide>text</Card>";
    ast.freeNode(try parse(t.allocator, call, &pos), t.allocator);

    pos = 0;
    try t.expectError(error.BadComponentTag, parse(t.allocator, "<Card title=\"{ a }-b\" wide", &pos));
}
