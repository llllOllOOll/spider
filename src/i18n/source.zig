//! Internal (build tool): reads an app's translation files for
//! `generate-translations` and checks them against each other.
//!
//! One JSON file per language, named by its tag (`en.json`, `pt-BR.json`).
//! Keys map to text; nested objects make dotted keys (`{"nav": {"home":
//! "Home"}}` is `nav.home`). A key ending in a CLDR plural form (`_zero`,
//! `_one`, `_two`, `_few`, `_many`, `_other`) is a form of a plural when the
//! same file has its `_other`: `items_one` and `items_other` are the plural
//! `items`. The default language's file has every key; another file may lack
//! some (they show in the default language) but may not add any.

const std = @import("std");
const plural = @import("plural.zig");
const message = @import("message.zig");

/// The texts of one key in one language: one per plural form, or only
/// `other` for a key that is not a plural.
pub const Forms = [6]?[]const u8;

/// One key of a language file.
pub const Entry = struct {
    key: []const u8,
    plural: bool,
    forms: Forms,
};

/// One language file, read.
pub const File = struct {
    /// The language tag, from the file name (`pt_BR.json` is `pt-BR`).
    tag: []const u8,
    /// The file as messages name it (`locales/pt-BR.json`).
    path: []const u8,
    /// Sorted by key.
    entries: []const Entry,

    /// The entry of `key`, or null.
    pub fn find(f: File, key: []const u8) ?Entry {
        const i = std.sort.binarySearch(Entry, f.entries, key, compareKey) orelse return null;
        return f.entries[i];
    }
};

/// A key every language shares, as the default language has it.
pub const Key = struct {
    name: []const u8,
    plural: bool,
    /// The names its text refers to (`count` first for a plural).
    placeholders: []const []const u8,
};

/// What the files say once checked: the keys, and each language's texts in
/// the order of `keys` (null where a language lacks the key).
pub const Checked = struct {
    keys: []const Key,
    /// The default language first, then the others by tag.
    files: []const File,
    texts: []const []const ?Forms,
    /// A line per language that lacks keys, for the build's output.
    missing: []const []const u8,
};

/// Why the files cannot be used, told to `out` before the error.
pub const Error = error{InvalidTranslations} || std.mem.Allocator.Error || std.Io.Writer.Error;

/// The tag a file name gives: `pt_BR.json` is `pt-BR`; null when the name
/// is not `<tag>.json` with a tag of letters, digits and `-` that starts
/// with a two- or three-letter language.
pub fn tagOf(alc: std.mem.Allocator, file_name: []const u8) !?[]const u8 {
    if (!std.mem.endsWith(u8, file_name, ".json")) return null;
    const tag = try alc.dupe(u8, file_name[0 .. file_name.len - ".json".len]);
    for (tag) |*ch| {
        if (ch.* == '_') ch.* = '-';
        if (!(std.ascii.isAlphanumeric(ch.*) or ch.* == '-')) return null;
    }
    const lang = plural.primary(tag);
    if (lang.len < 2 or lang.len > 3) return null;
    for (lang) |ch| if (!std.ascii.isAlphabetic(ch)) return null;
    return tag;
}

/// Reads one language file. A file that is not a JSON object of text (and
/// objects of text), or has a key Spider cannot name, is told to `out`.
pub fn parse(alc: std.mem.Allocator, out: *std.Io.Writer, tag: []const u8, path: []const u8, json: []const u8) Error!File {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alc, json, .{}) catch |err| {
        try out.print("{s}: not valid JSON ({s})\n", .{ path, @errorName(err) });
        return error.InvalidTranslations;
    };
    if (root != .object) {
        try out.print("{s}: a translation file is one JSON object: {{\"key\": \"text\"}}\n", .{path});
        return error.InvalidTranslations;
    }
    var flat: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    try flatten(alc, out, path, "", root.object, &flat);
    return .{ .tag = tag, .path = path, .entries = try group(alc, out, path, &flat) };
}

fn flatten(alc: std.mem.Allocator, out: *std.Io.Writer, path: []const u8, prefix: []const u8, object: std.json.ObjectMap, flat: *std.StringArrayHashMapUnmanaged([]const u8)) Error!void {
    var it = object.iterator();
    while (it.next()) |field| {
        const key = if (prefix.len == 0) field.key_ptr.* else try std.fmt.allocPrint(alc, "{s}.{s}", .{ prefix, field.key_ptr.* });
        if (!validKey(field.key_ptr.*)) {
            try out.print("{s}: key \"{s}\": a key has letters, digits, `_`, `-` and `.`\n", .{ path, key });
            return error.InvalidTranslations;
        }
        switch (field.value_ptr.*) {
            .string => |text| {
                const gop = try flat.getOrPut(alc, key);
                if (gop.found_existing) {
                    try out.print("{s}: key \"{s}\" is given twice\n", .{ path, key });
                    return error.InvalidTranslations;
                }
                gop.value_ptr.* = text;
            },
            .object => |inner| try flatten(alc, out, path, key, inner, flat),
            else => {
                try out.print("{s}: key \"{s}\": a translation is text (or an object of them)\n", .{ path, key });
                return error.InvalidTranslations;
            },
        }
    }
}

fn validKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) return false;
    }
    return true;
}

/// The flat keys as entries: the forms of each plural together.
fn group(alc: std.mem.Allocator, out: *std.Io.Writer, path: []const u8, flat: *std.StringArrayHashMapUnmanaged([]const u8)) Error![]const Entry {
    var entries: std.StringArrayHashMapUnmanaged(Entry) = .empty;
    for (flat.keys(), flat.values()) |key, text| {
        if (pluralBase(flat, key)) |p| {
            const gop = try entries.getOrPut(alc, p.base);
            if (!gop.found_existing) gop.value_ptr.* = .{ .key = p.base, .plural = true, .forms = @splat(null) };
            if (!gop.value_ptr.plural) return clash(out, path, p.base);
            gop.value_ptr.forms[@backingInt(p.form)] = text;
        } else {
            const gop = try entries.getOrPut(alc, key);
            if (gop.found_existing) return clash(out, path, key);
            var forms: Forms = @splat(null);
            forms[@backingInt(plural.Form.other)] = text;
            gop.value_ptr.* = .{ .key = key, .plural = false, .forms = forms };
        }
    }
    const list = try alc.dupe(Entry, entries.values());
    std.mem.sort(Entry, list, {}, lessThan);
    return list;
}

fn clash(out: *std.Io.Writer, path: []const u8, key: []const u8) Error {
    try out.print("{s}: \"{s}\" is both a text and a plural (\"{s}_other\", ...): rename one of them\n", .{ path, key, key });
    return error.InvalidTranslations;
}

const PluralKey = struct { base: []const u8, form: plural.Form };

/// `items_one` as the form `one` of `items`, when the file has `items_other`.
fn pluralBase(flat: *const std.StringArrayHashMapUnmanaged([]const u8), key: []const u8) ?PluralKey {
    const cut = std.mem.lastIndexOfScalar(u8, key, '_') orelse return null;
    const form = plural.Form.fromSuffix(key[cut + 1 ..]) orelse return null;
    const base = key[0..cut];
    if (base.len == 0) return null;
    var buf: [256]u8 = undefined;
    const other = std.fmt.bufPrint(&buf, "{s}_other", .{base}) catch return null;
    if (!flat.contains(other)) return null;
    return .{ .base = base, .form = form };
}

/// Checks every file against the default language's and lists the keys.
/// `files` must hold the default language (`default_tag`).
pub fn check(alc: std.mem.Allocator, out: *std.Io.Writer, files: []const File, default_tag: []const u8) Error!Checked {
    const default_index = for (files, 0..) |f, i| {
        if (std.ascii.eqlIgnoreCase(f.tag, default_tag)) break i;
    } else {
        try out.print("the default language \"{s}\" has no file (found:", .{default_tag});
        for (files) |f| try out.print(" {s}", .{f.path});
        try out.writeAll(")\n");
        return error.InvalidTranslations;
    };
    const default = files[default_index];

    var ordered: std.ArrayList(File) = .empty;
    try ordered.append(alc, default);
    for (files, 0..) |f, i| if (i != default_index) try ordered.append(alc, f);
    std.mem.sort(File, ordered.items[1..], {}, struct {
        fn lt(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.tag, b.tag);
        }
    }.lt);

    const keys = try alc.alloc(Key, default.entries.len);
    for (default.entries, keys) |e, *k| k.* = .{ .name = e.key, .plural = e.plural, .placeholders = try placeholdersOf(alc, e) };

    var texts: std.ArrayList([]const ?Forms) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var problems = false;
    for (ordered.items) |f| {
        const row = try alc.alloc(?Forms, keys.len);
        var lacks: std.ArrayList([]const u8) = .empty;
        for (keys, row) |k, *cell| {
            const e = f.find(k.name) orelse {
                cell.* = null;
                try lacks.append(alc, k.name);
                continue;
            };
            cell.* = e.forms;
        }
        for (f.entries) |e| {
            if (!try fits(alc, out, f, default, e)) problems = true;
        }
        try texts.append(alc, row);
        if (lacks.items.len > 0) try missing.append(alc, try missingLine(alc, f, default, lacks.items));
    }
    if (problems) return error.InvalidTranslations;
    return .{ .keys = keys, .files = ordered.items, .texts = texts.items, .missing = missing.items };
}

/// Whether entry `e` of file `f` matches the default language's key, told
/// to `out` when not.
fn fits(alc: std.mem.Allocator, out: *std.Io.Writer, f: File, default: File, e: Entry) Error!bool {
    const d = default.find(e.key) orelse {
        try out.print("{s}: \"{s}\" is not in {s} (the default language): a typo, or a key to add there first\n", .{ f.path, e.key, default.path });
        return false;
    };
    if (d.plural != e.plural) {
        const what = if (d.plural) "a plural (\"_one\", \"_other\", ...)" else "a text, not a plural";
        try out.print("{s}: \"{s}\" is {s} in {s}\n", .{ f.path, e.key, what, default.path });
        return false;
    }
    var ok = true;
    const allowed = try placeholdersOf(alc, d);
    for (e.forms) |maybe| {
        const text = maybe orelse continue;
        for (try message.placeholders(alc, text)) |name| {
            if (contains(allowed, name)) continue;
            try out.print("{s}: \"{s}\" uses {{{s}}}, which {s} does not give it\n", .{ f.path, e.key, name, default.path });
            ok = false;
        }
    }
    return ok;
}

/// The names a key's texts refer to in the default language; `count` comes
/// first in a plural, which always has it.
fn placeholdersOf(alc: std.mem.Allocator, e: Entry) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (e.plural) try names.append(alc, "count");
    for (e.forms) |maybe| {
        const text = maybe orelse continue;
        for (try message.placeholders(alc, text)) |name| {
            if (!contains(names.items, name)) try names.append(alc, name);
        }
    }
    return names.toOwnedSlice(alc);
}

fn missingLine(alc: std.mem.Allocator, f: File, default: File, lacks: []const []const u8) ![]const u8 {
    var line: std.Io.Writer.Allocating = .init(alc);
    const w = &line.writer;
    try w.print("{s} has no text for {d} key(s) of {s}, shown in {s}:", .{ f.path, lacks.len, default.path, default.tag });
    for (lacks[0..@min(lacks.len, 10)]) |k| try w.print(" {s}", .{k});
    if (lacks.len > 10) try w.writeAll(" ...");
    return line.written();
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn compareKey(key: []const u8, e: Entry) std.math.Order {
    return std.mem.order(u8, key, e.key);
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.key, b.key);
}

const testing = std.testing;

fn parseTest(arena: std.mem.Allocator, tag: []const u8, json: []const u8) !File {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    return parse(arena, &sink.writer, tag, tag, json);
}

test "parse: nested objects make dotted keys, _one/_other make a plural" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try parseTest(arena.allocator(), "en",
        \\{"nav": {"home": "Home"}, "items_one": "{count} item", "items_other": "{count} items",
        \\ "done_one": "Not a plural: no done_other", "title": "Hi"}
    );
    try testing.expectEqual(@as(usize, 4), f.entries.len);
    try testing.expectEqualStrings("Home", f.find("nav.home").?.forms[@backingInt(plural.Form.other)].?);
    const items = f.find("items").?;
    try testing.expect(items.plural);
    try testing.expectEqualStrings("{count} item", items.forms[@backingInt(plural.Form.one)].?);
    try testing.expect(!f.find("done_one").?.plural);
}

test "parse: refuses what is not text, and keys Spider cannot name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidTranslations, parseTest(arena.allocator(), "en", "{\"a\": 1}"));
    try testing.expectError(error.InvalidTranslations, parseTest(arena.allocator(), "en", "[\"a\"]"));
    try testing.expectError(error.InvalidTranslations, parseTest(arena.allocator(), "en", "{\"a b\": \"x\"}"));
    try testing.expectError(error.InvalidTranslations, parseTest(arena.allocator(), "en", "{\"a\": \"x\""));
    try testing.expectError(error.InvalidTranslations, parseTest(arena.allocator(), "en", "{\"n\": \"x\", \"n_one\": \"a\", \"n_other\": \"b\"}"));
}

test "tagOf: the language tag a file name gives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("pt-BR", (try tagOf(a, "pt_BR.json")).?);
    try testing.expectEqualStrings("en", (try tagOf(a, "en.json")).?);
    try testing.expectEqualStrings("zh-Hant", (try tagOf(a, "zh-Hant.json")).?);
    try testing.expectEqual(@as(?[]const u8, null), try tagOf(a, "readme.md"));
    try testing.expectEqual(@as(?[]const u8, null), try tagOf(a, "x.json"));
    try testing.expectEqual(@as(?[]const u8, null), try tagOf(a, "e1.json"));
}

test "check: keys, placeholders, and what each language lacks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const en = try parseTest(a, "en", "{\"hello\": \"Hello, {name}\", \"items_one\": \"one\", \"items_other\": \"{count} items\", \"bye\": \"Bye\"}");
    const pt = try parseTest(a, "pt-BR", "{\"hello\": \"Hello (pt-BR), {name}\", \"items_one\": \"{count} item (pt-BR)\", \"items_other\": \"{count} items (pt-BR)\"}");
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const c = try check(a, &sink.writer, &.{ pt, en }, "en");
    try testing.expectEqualStrings("en", c.files[0].tag);
    try testing.expectEqual(@as(usize, 3), c.keys.len);
    try testing.expectEqualStrings("bye", c.keys[0].name);
    try testing.expectEqualStrings("count", c.keys[2].placeholders[0]);
    try testing.expectEqualStrings("name", c.keys[1].placeholders[0]);
    try testing.expectEqual(@as(?Forms, null), c.texts[1][0]);
    try testing.expectEqual(@as(usize, 1), c.missing.len);
}

test "check: a key, a plural or a name the default language does not have is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const en = try parseTest(a, "en", "{\"hello\": \"Hello, {name}\", \"n_one\": \"one\", \"n_other\": \"many\"}");
    var out: std.Io.Writer.Allocating = .init(a);
    const extra = try parseTest(a, "fr", "{\"helo\": \"Hi (fr)\"}");
    try testing.expectError(error.InvalidTranslations, check(a, &out.writer, &.{ en, extra }, "en"));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"helo\" is not in en") != null);
    const name = try parseTest(a, "fr", "{\"hello\": \"Hello (fr), {nme}\"}");
    try testing.expectError(error.InvalidTranslations, check(a, &out.writer, &.{ en, name }, "en"));
    const shape = try parseTest(a, "fr", "{\"n\": \"x\"}");
    try testing.expectError(error.InvalidTranslations, check(a, &out.writer, &.{ en, shape }, "en"));
    try testing.expectError(error.InvalidTranslations, check(a, &out.writer, &.{en}, "pt"));
}
