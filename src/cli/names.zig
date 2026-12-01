//! What a generated feature calls its things, from the name given on the
//! command line: one `product`, many `products`, the type `Product`.

const std = @import("std");

pub const Names = struct {
    /// `order_item`: one record.
    singular: []const u8,
    /// `order_items`: many of them; also the folder, the table and the path.
    plural: []const u8,
    /// `OrderItem`: the type, and where its components' names start.
    type: []const u8,
    /// `order item`, inside a sentence.
    label: []const u8,
    /// `order items`, inside a sentence.
    labels: []const u8,

    /// From one or from many, written in any case. Null when the text is not a
    /// name, or is one the generated code uses for something else.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) !?Names {
        const snake = try snakeCase(arena, text) orelse return null;
        const singular = try singularOf(arena, snake);
        const plural = try pluralOf(arena, singular);
        if (isTaken(singular) or isTaken(plural)) return null;
        return .{
            .singular = singular,
            .plural = plural,
            .type = try typeCase(arena, singular),
            .label = try spaced(arena, singular),
            .labels = try spaced(arena, plural),
        };
    }
};

/// `text` with its first letter in upper case.
pub fn sentence(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, text);
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// Names the generated files declare.
const taken = [_][]const u8{
    "arena",    "c",      "controller", "create", "ctx",   "db",      "delete", "draft", "edit", "error",
    "errors",   "form",   "id",         "index",  "input", "invalid", "long",   "model", "new",  "repository",
    "response", "routes", "saved",      "spider", "sql",   "std",     "update",
};

fn isTaken(name: []const u8) bool {
    for (taken) |word| if (std.mem.eql(u8, word, name)) return true;
    return std.zig.Token.getKeyword(name) != null or std.zig.primitives.isPrimitive(name);
}

/// `OrderItem`, `order-item` and `order item` are `order_item`.
fn snakeCase(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| switch (c) {
        'a'...'z', '0'...'9' => try out.append(arena, c),
        'A'...'Z' => {
            if (i > 0 and std.ascii.isLower(text[i - 1])) try out.append(arena, '_');
            try out.append(arena, std.ascii.toLower(c));
        },
        '-', '_', ' ' => try out.append(arena, '_'),
        else => return null,
    };
    const name = out.items;
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0]) or name[name.len - 1] == '_') return null;
    if (std.mem.indexOf(u8, name, "__") != null) return null;
    return name;
}

fn typeCase(arena: std.mem.Allocator, snake: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.splitScalar(u8, snake, '_');
    while (words.next()) |word| {
        try out.append(arena, std.ascii.toUpper(word[0]));
        try out.appendSlice(arena, word[1..]);
    }
    return out.items;
}

fn spaced(arena: std.mem.Allocator, snake: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, snake);
    std.mem.replaceScalar(u8, out, '_', ' ');
    return out;
}

/// English, by its regular rules.
fn pluralOf(arena: std.mem.Allocator, singular: []const u8) ![]const u8 {
    if (endsInConsonantAnd(singular, 'y')) return std.mem.concat(arena, u8, &.{ singular[0 .. singular.len - 1], "ies" });
    return std.mem.concat(arena, u8, &.{ singular, if (takesEs(singular)) "es" else "s" });
}

fn singularOf(arena: std.mem.Allocator, word: []const u8) ![]const u8 {
    if (!endsWith(word, "s") or takesEs(word)) return word;
    if (word.len > 4 and endsWith(word, "ies")) return std.mem.concat(arena, u8, &.{ word[0 .. word.len - 3], "y" });
    const without_es = word[0..word.len -| 2];
    if (endsWith(word, "es") and takesEs(without_es)) return without_es;
    return word[0 .. word.len - 1];
}

/// Whether the plural of `singular` is written with "es". A word it is true of
/// is a singular: "address" is one, "products" are many.
fn takesEs(singular: []const u8) bool {
    for ([_][]const u8{ "ss", "x", "ch", "sh", "tus", "pus" }) |end| if (endsWith(singular, end)) return true;
    return false;
}

fn endsInConsonantAnd(word: []const u8, last: u8) bool {
    if (word.len < 2 or word[word.len - 1] != last) return false;
    return std.mem.indexOfScalar(u8, "aeiou", word[word.len - 2]) == null;
}

fn endsWith(word: []const u8, end: []const u8) bool {
    return std.mem.endsWith(u8, word, end);
}

const t = std.testing;

fn expectNames(text: []const u8, singular: []const u8, plural: []const u8, type_name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const names = (try Names.parse(arena.allocator(), text)).?;
    try t.expectEqualStrings(singular, names.singular);
    try t.expectEqualStrings(plural, names.plural);
    try t.expectEqualStrings(type_name, names.type);
}

test "one or many, in any case, are the same names" {
    inline for (.{ "product", "products", "Product" }) |text| try expectNames(text, "product", "products", "Product");
    inline for (.{ "OrderItem", "order_items", "order-item" }) |text| try expectNames(text, "order_item", "order_items", "OrderItem");
}

test "plurals that are not just an s" {
    try expectNames("category", "category", "categories", "Category");
    try expectNames("categories", "category", "categories", "Category");
    try expectNames("address", "address", "addresses", "Address");
    try expectNames("addresses", "address", "addresses", "Address");
    try expectNames("boxes", "box", "boxes", "Box");
    try expectNames("branches", "branch", "branches", "Branch");
    try expectNames("status", "status", "statuses", "Status");
    try expectNames("day", "day", "days", "Day");
    try expectNames("house", "house", "houses", "House");
    try expectNames("cases", "case", "cases", "Case");
}

test "what is not a name, and the names the generated code uses, are refused" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "-x", "9lives", "a__b", "a/b", "caf\xc3\xa9", "form", "errors", "error", "tests_", "switch", "model" }) |text| {
        try t.expectEqual(null, try Names.parse(arena.allocator(), text));
    }
}

test "label: as it is read in a sentence" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const names = (try Names.parse(arena.allocator(), "order_item")).?;
    try t.expectEqualStrings("order item", names.label);
    try t.expectEqualStrings("order items", names.labels);
    try t.expectEqualStrings("Order items", try sentence(arena.allocator(), names.labels));
}
