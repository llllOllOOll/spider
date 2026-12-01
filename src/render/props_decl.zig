//! Internal: a component's declared props, from an optional first line:
//!
//!     -- props: id!, title!, year: int, finished: bool = false, size: sm|lg = "sm", ...attrs
//!
//! `!` marks a required prop; `: string|int|bool` a type, and any other words
//! joined by `|` the values it takes; `= value` a default (a quoted string, a
//! number, true or false), used when neither the call nor the caller's scope
//! gives the value. `...attrs` lets the call give attributes of HTML, htmx and
//! Alpine besides the props, which the component writes with `{ attrs }`.
//! A component without the line declares nothing and works as before. The
//! parser skips the line; the renderer and `spider check` read it here.

const std = @import("std");
const ast = @import("ast.zig");
const html_attributes = @import("html_attributes.zig");

pub const header = "-- props:";

pub const Kind = enum { any, string, int, bool, one_of };

pub const Prop = struct {
    name: []const u8,
    required: bool = false,
    kind: Kind = .any,
    /// The values of a `one_of` prop as written: `sm|lg`.
    values: []const u8 = "",
    /// The default as written, quotes removed for a string.
    default: ?[]const u8 = null,

    /// True when the literal `text` (a prop written `name="text"`) is a
    /// value of this prop's type.
    pub fn accepts(self: Prop, text: []const u8) bool {
        return switch (self.kind) {
            .any, .string => true,
            .int => blk: {
                _ = std.fmt.parseInt(i64, text, 10) catch break :blk false;
                break :blk true;
            },
            .bool => std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false"),
            .one_of => isOneOf(self.values, text),
        };
    }

    /// What the prop takes, for messages: "int", "one of sm|lg".
    pub fn typeName(self: Prop, alc: std.mem.Allocator) ![]const u8 {
        if (self.kind != .one_of) return alc.dupe(u8, @tagName(self.kind));
        return std.fmt.allocPrint(alc, "one of {s}", .{self.values});
    }
};

/// Whether `text` is one of `values` (`sm|lg`).
pub fn isOneOf(values: []const u8, text: []const u8) bool {
    var it = std.mem.splitScalar(u8, values, '|');
    while (it.next()) |value| if (std.mem.eql(u8, value, text)) return true;
    return false;
}

pub const Decl = struct {
    props: []const Prop,
    /// `...attrs`: a call may give attributes besides the props.
    attrs: bool = false,

    pub fn get(self: Decl, name: []const u8) ?Prop {
        for (self.props) |p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }

    /// Whether the call's `prop` is an extra attribute, not a prop.
    pub fn isAttribute(self: Decl, prop: ast.Prop) bool {
        if (!self.attrs) return false;
        return prop.form == .spread or (self.get(prop.name) == null and html_attributes.isAttribute(prop.name));
    }

    /// "a, b, c", for messages.
    pub fn names(self: Decl, alc: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.props, 0..) |p, i| {
            if (i > 0) try out.appendSlice(alc, ", ");
            try out.appendSlice(alc, p.name);
        }
        return out.toOwnedSlice(alc);
    }

    /// What is wrong with `prop` in a call of `component`, or null.
    pub fn problem(self: Decl, alc: std.mem.Allocator, component: []const u8, prop: ast.Prop) !?[]const u8 {
        if (self.isAttribute(prop)) return null;
        if (prop.form == .spread)
            return try std.fmt.allocPrint(alc, "<{s}> takes no extra attributes: its `-- props:` line has no `...attrs`", .{component});
        const declared = self.get(prop.name) orelse {
            if (self.attrs and std.mem.eql(u8, prop.name, "class"))
                return try std.fmt.allocPrint(alc, "<{s}> has no prop `class`: declare `class = \"\"` and write it where the classes go", .{component});
            const known = try self.names(alc);
            defer alc.free(known);
            const what = if (self.attrs) "prop or attribute" else "prop";
            return try std.fmt.allocPrint(alc, "<{s}> has no {s} `{s}` (it declares: {s})", .{ component, what, prop.name, known });
        };
        const fits = switch (prop.form) {
            .literal, .bare => declared.accepts(prop.value),
            // Text with `{ }` in it is never a number or true/false.
            .mixed => declared.kind != .int and declared.kind != .bool,
            // A value's type is checked by c.view.
            .expr, .spread => true,
        };
        if (fits) return null;
        const type_name = try declared.typeName(alc);
        defer alc.free(type_name);
        return try std.fmt.allocPrint(alc, "prop `{s}` of <{s}> is {s}; \"{s}\" is not", .{ prop.name, component, type_name, prop.value });
    }
};

pub const Error = error{ InvalidPropsHeader, OutOfMemory };

/// The declaration at the start of `src`, or null when there is none.
/// Leading blank lines are allowed before it. The strings point into `src`.
pub fn parse(alc: std.mem.Allocator, src: []const u8) Error!?Decl {
    const line = headerLine(src) orelse return null;
    var props: std.ArrayList(Prop) = .empty;
    var attrs = false;
    var items = std.mem.splitScalar(u8, line[header.len..], ',');
    while (items.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t\r");
        if (item.len == 0) continue;
        if (std.mem.eql(u8, item, "...attrs")) {
            attrs = true;
            continue;
        }
        var p: Prop = .{ .name = "" };
        var rest = item;
        if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
            var def = std.mem.trim(u8, rest[eq + 1 ..], " ");
            if (def.len >= 2 and def[0] == '"' and def[def.len - 1] == '"') def = def[1 .. def.len - 1];
            p.default = def;
            rest = std.mem.trim(u8, rest[0..eq], " ");
        }
        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
            const kind = std.mem.trim(u8, rest[colon + 1 ..], " ");
            if (std.mem.indexOfScalar(u8, kind, '|') != null) {
                if (!isValueList(kind)) return error.InvalidPropsHeader;
                p.kind = .one_of;
                p.values = kind;
            } else {
                p.kind = std.meta.stringToEnum(Kind, kind) orelse return error.InvalidPropsHeader;
                if (p.kind == .one_of) return error.InvalidPropsHeader;
            }
            rest = std.mem.trim(u8, rest[0..colon], " ");
        }
        if (std.mem.endsWith(u8, rest, "!")) {
            p.required = true;
            rest = rest[0 .. rest.len - 1];
        }
        if (rest.len == 0) return error.InvalidPropsHeader;
        for (rest) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return error.InvalidPropsHeader;
        p.name = rest;
        if (p.default) |d| if (!p.accepts(d)) return error.InvalidPropsHeader;
        try props.append(alc, p);
    }
    return .{ .props = try props.toOwnedSlice(alc), .attrs = attrs };
}

/// `sm|lg`: words joined by `|`, with no spaces.
fn isValueList(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '|');
    while (it.next()) |value| {
        if (value.len == 0) return false;
        for (value) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

/// The `-- props:` line (without its newline), or null.
pub fn headerLine(src: []const u8) ?[]const u8 {
    const start = std.mem.indexOfNone(u8, src, " \t\r\n") orelse return null;
    if (!std.mem.startsWith(u8, src[start..], header)) return null;
    const end = std.mem.indexOfScalarPos(u8, src, start, '\n') orelse src.len;
    return std.mem.trimEnd(u8, src[start..end], "\r");
}

/// Where the template continues after the header line (0 without one).
pub fn bodyStart(src: []const u8) usize {
    const line = headerLine(src) orelse return 0;
    const end = @intFromPtr(line.ptr) - @intFromPtr(src.ptr) + line.len;
    return if (end < src.len and src[end] == '\n') end + 1 else end;
}

const t = std.testing;

test "parse: required, typed, defaults; none without the line" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = (try parse(a, "\n-- props: id!, title!, year: int, finished: bool = false, size = \"md\"\n<b>{ title }</b>")).?;
    try t.expectEqual(@as(usize, 5), d.props.len);
    try t.expect(d.get("id").?.required);
    try t.expectEqual(Kind.int, d.get("year").?.kind);
    try t.expectEqualStrings("false", d.get("finished").?.default.?);
    try t.expectEqualStrings("md", d.get("size").?.default.?);
    try t.expect(!d.get("size").?.required);
    try t.expect(d.get("nope") == null);
    try t.expect((try parse(a, "<b>no header</b>")) == null);
    try t.expectEqualStrings("<b>{ title }</b>", ("\n-- props: id!, title!, year: int, finished: bool = false, size = \"md\"\n<b>{ title }</b>")[bodyStart("\n-- props: id!, title!, year: int, finished: bool = false, size = \"md\"\n<b>{ title }</b>")..]);
}

test "parse: a header that does not make sense is an error" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.InvalidPropsHeader, parse(arena.allocator(), "-- props: year: float"));
    try t.expectError(error.InvalidPropsHeader, parse(arena.allocator(), "-- props: year: int = abc"));
    try t.expectError(error.InvalidPropsHeader, parse(arena.allocator(), "-- props: !"));
    try t.expectError(error.InvalidPropsHeader, parse(arena.allocator(), "-- props: a-b"));
}

test "parse: the values a prop takes, and the attributes besides the props" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = (try parse(a, "-- props: label!, variant: primary|ghost = \"primary\", ...attrs")).?;

    try t.expectEqual(2, d.props.len);
    try t.expect(d.attrs);
    try t.expect(d.get("variant").?.accepts("ghost"));
    try t.expect(!d.get("variant").?.accepts("gost"));
    for ([_][]const u8{ "a: x| y", "a: |x", "a: x|", "a: x|y = \"z\"", "a: one_of", "...rest" }) |bad| {
        try t.expectError(error.InvalidPropsHeader, parse(a, try std.fmt.allocPrint(a, "-- props: {s}", .{bad})));
    }
}

fn expectProblem(line: []const u8, prop: ast.Prop, expected: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const decl = (try parse(arena.allocator(), line)).?;
    const found = try decl.problem(arena.allocator(), "Button", prop);
    if (expected) |e| try t.expectEqualStrings(e, found orelse "") else try t.expectEqual(null, found);
}

test "problem: what a call may give" {
    const button = "-- props: label!, variant: primary|ghost = \"primary\", wide: bool = false, ...attrs";
    try expectProblem(button, .{ .name = "variant", .value = "ghost" }, null);
    try expectProblem(button, .{ .name = "variant", .value = "gost" }, "prop `variant` of <Button> is one of primary|ghost; \"gost\" is not");
    try expectProblem(button, .{ .name = "varaint", .value = "ghost" }, "<Button> has no prop or attribute `varaint` (it declares: label, variant, wide)");
    try expectProblem(button, .{ .name = "wide", .value = "true", .form = .bare }, null);
    try expectProblem(button, .{ .name = "wide", .value = "{ a }b", .form = .mixed }, "prop `wide` of <Button> is bool; \"{ a }b\" is not");
    try expectProblem(button, .{ .name = "hx-post", .value = "/x" }, null);
    try expectProblem(button, .{ .name = "class", .value = "mt-4" }, "<Button> has no prop `class`: declare `class = \"\"` and write it where the classes go");
    try expectProblem(button, .{ .name = "attrs", .value = "attrs", .form = .spread }, null);
    try expectProblem("-- props: label", .{ .name = "hx-post", .value = "/x" }, "<Button> has no prop `hx-post` (it declares: label)");
    try expectProblem("-- props: label", .{ .name = "attrs", .value = "attrs", .form = .spread }, "<Button> takes no extra attributes: its `-- props:` line has no `...attrs`");
}

test "accepts: literal values by type" {
    const year: Prop = .{ .name = "year", .kind = .int };
    try t.expect(year.accepts("1969"));
    try t.expect(!year.accepts("1969x"));
    const done: Prop = .{ .name = "done", .kind = .bool };
    try t.expect(done.accepts("true") and done.accepts("false") and !done.accepts("yes"));
}
