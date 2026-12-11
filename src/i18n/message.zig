//! Internal: the text of one translation with its values put in. A
//! translation names a value as `{name}` (a letter or `_`, then letters,
//! digits or `_`); any other brace is text.

const std = @import("std");

/// One value given to a translation: `{name}` becomes `value`.
pub const Arg = struct { name: []const u8, value: []const u8 };

/// Writes `text` with each `{name}` replaced by the value of that name in
/// `args`. A name `args` does not have is written as it stands, braces
/// included, so a gap in the translation shows on the page.
pub fn format(w: *std.Io.Writer, text: []const u8, args: []const Arg) std.Io.Writer.Error!void {
    var rest = text;
    while (nextPlaceholder(rest)) |p| {
        try w.writeAll(rest[0..p.start]);
        if (valueOf(args, p.name)) |v| try w.writeAll(v) else try w.writeAll(rest[p.start..p.end]);
        rest = rest[p.end..];
    }
    try w.writeAll(rest);
}

/// The names `text` refers to, in order, each once.
pub fn placeholders(alc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var rest = text;
    while (nextPlaceholder(rest)) |p| {
        rest = rest[p.end..];
        for (names.items) |n| {
            if (std.mem.eql(u8, n, p.name)) break;
        } else try names.append(alc, p.name);
    }
    return names.toOwnedSlice(alc);
}

const Placeholder = struct { start: usize, end: usize, name: []const u8 };

fn nextPlaceholder(text: []const u8) ?Placeholder {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, from, '{')) |open| {
        from = open + 1;
        const close = std.mem.indexOfScalarPos(u8, text, from, '}') orelse return null;
        const name = text[open + 1 .. close];
        if (isName(name)) return .{ .start = open, .end = close + 1, .name = name };
    }
    return null;
}

fn isName(s: []const u8) bool {
    if (s.len == 0 or !(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s[1..]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}

fn valueOf(args: []const Arg, name: []const u8) ?[]const u8 {
    for (args) |a| {
        if (std.mem.eql(u8, a.name, name)) return a.value;
    }
    return null;
}

fn formatted(text: []const u8, args: []const Arg) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try format(&out.writer, text, args);
    return out.toOwnedSlice();
}

test "format puts each value in its place" {
    const out = try formatted("Hello, {name}! You have {count} new {name}.", &.{
        .{ .name = "name", .value = "Ann" },
        .{ .name = "count", .value = "3" },
    });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("Hello, Ann! You have 3 new Ann.", out);
}

test "format leaves other braces and unknown names as they are" {
    const out = try formatted("{ x } {1} {} {missing} {a-b} {", &.{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("{ x } {1} {} {missing} {a-b} {", out);
}

test "placeholders lists each name once" {
    const names = try placeholders(std.testing.allocator, "{a} and {b_2}, { c }, {a} {_d}");
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("a", names[0]);
    try std.testing.expectEqualStrings("b_2", names[1]);
    try std.testing.expectEqualStrings("_d", names[2]);
}
