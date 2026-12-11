//! Internal: reads `{ t("key", name: value, ...) }`, a translation in a
//! template (i18n/i18n.zig). The key is a quoted string; each value is a
//! data path (`user.name`, `posts.len`), a quoted string or a whole number.

const std = @import("std");
const ast = @import("ast.zig");

/// The translation `expr` (the text between `{ ` and ` }`) calls for, or
/// null when `expr` is not a call of `t`. `error.BadTranslateCall` when it
/// is one that does not read as above.
pub fn parse(alc: std.mem.Allocator, expr: []const u8) !?ast.Node {
    if (!std.mem.startsWith(u8, expr, "t(")) return null;
    if (expr.len < 3 or expr[expr.len - 1] != ')') return error.BadTranslateCall;
    var items = Items{ .rest = expr[2 .. expr.len - 1] };
    const key_text = items.next() orelse return error.BadTranslateCall;
    const key = quoted(key_text) orelse return error.BadTranslateCall;
    if (!isKey(key)) return error.BadTranslateCall;

    var args: std.ArrayList(ast.TranslateArg) = .empty;
    errdefer {
        for (args.items) |a| {
            alc.free(a.name);
            alc.free(a.value);
        }
        args.deinit(alc);
    }
    while (items.next()) |item| {
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse return error.BadTranslateCall;
        const name = std.mem.trim(u8, item[0..colon], " ");
        const value = std.mem.trim(u8, item[colon + 1 ..], " ");
        if (!isName(name)) return error.BadTranslateCall;
        for (args.items) |a| if (std.mem.eql(u8, a.name, name)) return error.BadTranslateCall;
        const arg: ast.TranslateArg = if (quoted(value)) |text|
            .{ .name = name, .value = text, .literal = true }
        else if (isNumber(value))
            .{ .name = name, .value = value, .literal = true }
        else if (isPath(value))
            .{ .name = name, .value = value, .literal = false }
        else
            return error.BadTranslateCall;
        const owned_name = try alc.dupe(u8, arg.name);
        errdefer alc.free(owned_name);
        try args.append(alc, .{ .name = owned_name, .value = try alc.dupe(u8, arg.value), .literal = arg.literal });
    }
    const owned_key = try alc.dupe(u8, key);
    errdefer alc.free(owned_key);
    return .{ .translate = .{ .key = owned_key, .args = try args.toOwnedSlice(alc) } };
}

/// The comma-separated parts of the call, commas in quotes kept.
const Items = struct {
    rest: []const u8,
    done: bool = false,

    fn next(it: *Items) ?[]const u8 {
        if (it.done) return null;
        var in_quotes = false;
        for (it.rest, 0..) |ch, i| {
            if (ch == '"') in_quotes = !in_quotes;
            if (ch == ',' and !in_quotes) {
                const item = it.rest[0..i];
                it.rest = it.rest[i + 1 ..];
                return std.mem.trim(u8, item, " ");
            }
        }
        it.done = true;
        return std.mem.trim(u8, it.rest, " ");
    }
};

/// The text of `"text"` (with no quote inside), or null.
fn quoted(s: []const u8) ?[]const u8 {
    if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') return null;
    const text = s[1 .. s.len - 1];
    if (std.mem.indexOfScalar(u8, text, '"') != null) return null;
    return text;
}

fn isKey(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) return false;
    return true;
}

fn isName(s: []const u8) bool {
    if (s.len == 0 or !(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

fn isNumber(s: []const u8) bool {
    const digits = if (std.mem.startsWith(u8, s, "-")) s[1..] else s;
    if (digits.len == 0) return false;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn isPath(s: []const u8) bool {
    if (s.len == 0 or !(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '[' or ch == ']')) return false;
    return true;
}

fn expectParsed(expr: []const u8, key: []const u8, args: []const ast.TranslateArg) !void {
    const node = (try parse(std.testing.allocator, expr)).?;
    defer ast.freeNode(node, std.testing.allocator);
    try std.testing.expectEqualStrings(key, node.translate.key);
    try std.testing.expectEqual(args.len, node.translate.args.len);
    for (args, node.translate.args) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.value, got.value);
        try std.testing.expectEqual(want.literal, got.literal);
    }
}

test "t(...): the key and each value" {
    try expectParsed("t(\"nav.home\")", "nav.home", &.{});
    try expectParsed("t(\"hello\", name: user.name)", "hello", &.{.{ .name = "name", .value = "user.name", .literal = false }});
    try expectParsed("t( \"items\" , count: posts.len, where: \"here, there\", n: -3 )", "items", &.{
        .{ .name = "count", .value = "posts.len", .literal = false },
        .{ .name = "where", .value = "here, there", .literal = true },
        .{ .name = "n", .value = "-3", .literal = true },
    });
}

test "t(...) that does not read is an error; other names are not calls of t" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(?ast.Node, null), try parse(a, "title"));
    try std.testing.expectEqual(@as(?ast.Node, null), try parse(a, "t.title"));
    try std.testing.expectEqual(@as(?ast.Node, null), try parse(a, "total(\"x\")"));
    try std.testing.expectError(error.BadTranslateCall, parse(a, "t(hello)"));
    try std.testing.expectError(error.BadTranslateCall, parse(a, "t(\"a b\")"));
    try std.testing.expectError(error.BadTranslateCall, parse(a, "t(\"x\", name)"));
    try std.testing.expectError(error.BadTranslateCall, parse(a, "t(\"x\", n: 1, n: 2)"));
    try std.testing.expectError(error.BadTranslateCall, parse(a, "t(\"x\", n: a + b)"));
    try std.testing.expectError(error.BadTranslateCall, parse(a, "t()"));
}
