//! Translations: an app's texts in each language it offers, and the
//! language each request gets.
//!
//! The app keeps one JSON file per language in a folder (`locales/en.json`,
//! `locales/pt-BR.json`) and names it in build.zig:
//!
//! ```zig
//! spider_build.addTranslations(b, spider_dep, .{ .dir = "locales", .default = "en" });
//! ```
//!
//! A new language is a new file: the build finds it. Handlers use
//! `c.t("key", .{ ... })` and templates `{ t("key", name: value) }`; jobs
//! and mail, outside a request, `spider.i18n.text(alc, "pt-BR", "key", .{ ... })`.

const std = @import("std");
const plural = @import("plural.zig");
const negotiate = @import("negotiate.zig");
const message = @import("message.zig");

/// A CLDR plural form: `zero`, `one`, `two`, `few`, `many`, `other`.
pub const Form = plural.Form;

// internal: one value given to a translation's `{name}`, for the template
// renderer.
pub const Arg = message.Arg;

// internal: writes a translation's text with its values put in (the
// template renderer).
pub const format = message.format;

/// The plural form `count` takes in the language `tag` (CLDR rules for
/// whole numbers; `one` for 1 and `other` for the rest in a language
/// Spider has no rule for).
pub const formFor = plural.formFor;

/// The app's translations, from what `spider.addTranslations` generated.
const app = Translations(@import("spider_translations"));

/// Whether the app has translations (`spider.addTranslations` in build.zig).
pub const enabled = app.present;

/// The app's languages, the default first: what a language menu lists.
/// Empty when the app has no translations.
pub fn locales() []const []const u8 {
    return app.catalogs.tags;
}

/// The app's default language (its first file in `locales()`), or "" when
/// it has no translations.
pub fn defaultLocale() []const u8 {
    return if (app.catalogs.tags.len == 0) "" else app.catalogs.tags[0];
}

/// The text of `key` in the language `tag` (matched as a request's
/// `?lang=` is: `pt` reaches `pt-BR`; an unknown tag gets the default
/// language), with `args`' fields put in. For mail and jobs, which have no
/// request; a handler uses `c.t`. The key and the fields are checked when
/// the app compiles, as for `c.t`. The text is allocated with `alc`.
///
/// ```zig
/// const subject = try spider.i18n.text(arena, user.locale, "mail.welcome_subject", .{ .name = user.name });
/// ```
pub fn text(alc: std.mem.Allocator, tag: []const u8, comptime key: []const u8, args: anytype) ![]const u8 {
    const locale = app.catalogs.match(tag) orelse 0;
    return app.translate(alc, locale, key, args);
}

// internal: the app's catalogs, for Ctx (the request's language) and the
// template renderer (`{ t("key") }`).
pub const app_catalogs: *const Catalogs = &app.catalogs;

// internal: `key` in the app's language number `locale` (an index of
// `locales()`), for Ctx.t.
pub fn translateIn(alc: std.mem.Allocator, locale: usize, comptime key: []const u8, args: anytype) ![]const u8 {
    return app.translate(alc, locale, key, args);
}

// internal: what a template's `{ t("key") }` reads: the catalogs and the
// request's language (an index of `catalogs.tags`).
pub const Translator = struct { catalogs: *const Catalogs, locale: usize };

// internal: what one key of the app is.
pub const Key = struct {
    name: []const u8,
    plural: bool,
    /// The names its texts refer to; `count` first for a plural.
    placeholders: []const []const u8,
};

// internal: one key in one language: a text per plural form (only `other`
// for a key that is not a plural).
pub const Message = struct {
    forms: [6]?[]const u8,

    fn form(m: Message, f: Form) ?[]const u8 {
        return m.forms[@backingInt(f)];
    }
};

// internal: every language of the app, ready at compile time.
pub const Catalogs = struct {
    keys: []const Key,
    /// The language tags, the default first.
    tags: []const []const u8,
    /// Per language (as `tags`), per key (as `keys`): null when the
    /// language lacks the key.
    messages: []const []const ?Message,
    index: std.StaticStringMap(u32),
    /// The default language's file, as messages name it.
    source_file: []const u8,

    // internal: the index of key `name`.
    pub fn find(self: *const Catalogs, name: []const u8) ?u32 {
        return self.index.get(name);
    }

    // internal: the language a tag names (see negotiate.match).
    pub fn match(self: *const Catalogs, tag: []const u8) ?usize {
        return negotiate.match(self.tags, tag);
    }

    // internal: a request's language: `query` (`?lang=`), then `cookie`
    // (`lang`), then the Accept-Language header, then the default.
    pub fn pick(self: *const Catalogs, query: ?[]const u8, cookie: ?[]const u8, accept: ?[]const u8) usize {
        if (query) |q| if (self.match(q)) |i| return i;
        if (cookie) |v| if (self.match(v)) |i| return i;
        if (accept) |h| if (negotiate.acceptLanguage(self.tags, h)) |i| return i;
        return 0;
    }

    // internal: the text of key `key` in language `locale`, in the form
    // `count` takes there (a plural). A language that lacks the key, or the
    // form, gives the default language's text.
    pub fn textOf(self: *const Catalogs, locale: usize, key: u32, count: ?u64) []const u8 {
        if (self.messages[locale][key]) |m| {
            if (formText(m, self.tags[locale], count)) |t| return t;
        }
        const m = self.messages[0][key].?;
        return formText(m, self.tags[0], count) orelse m.form(.other).?;
    }

    fn formText(m: Message, tag: []const u8, count: ?u64) ?[]const u8 {
        const n = count orelse return m.form(.other);
        return m.form(formFor(tag, n)) orelse m.form(.other);
    }
};

// internal: the catalogs of a generated translations file `S` (or of a
// test's own), with `text` checking keys and fields at compile time.
// Without translations (`S` declares no `locales`) the catalogs are empty.
pub fn Translations(comptime S: type) type {
    return struct {
        // internal: whether `S` has translations.
        pub const present = @hasDecl(S, "locales");
        // internal: `S` as Catalogs.
        pub const catalogs: Catalogs = if (present) build(S) else .{
            .keys = &.{},
            .tags = &.{},
            .messages = &.{},
            .index = .initComptime(.{}),
            .source_file = "",
        };

        // internal: `key` in `locale` with `args` put in; see i18n.text.
        pub fn translate(alc: std.mem.Allocator, locale: usize, comptime key: []const u8, args: anytype) ![]const u8 {
            const k = comptime keyOf(key, @TypeOf(args));
            const count: ?u64 = if (comptime catalogs.keys[k].plural) countOf(key, args) else null;
            const t = catalogs.textOf(locale, k, count);
            // The values as text live only until they are written.
            var scratch: std.heap.ArenaAllocator = .init(alc);
            defer scratch.deinit();
            var values: [fieldCount(@TypeOf(args))]Arg = undefined;
            inline for (@typeInfo(@TypeOf(args)).@"struct".field_names, 0..) |name, i| {
                values[i] = .{ .name = name, .value = try argText(scratch.allocator(), @field(args, name)) };
            }
            var buf: std.Io.Writer.Allocating = .init(alc);
            errdefer buf.deinit();
            try message.format(&buf.writer, t, &values);
            return buf.toOwnedSlice();
        }

        fn keyOf(comptime key: []const u8, comptime Args: type) u32 {
            const where = "translation \"" ++ key ++ "\"";
            if (!present) @compileError(where ++ ": the app has no translations; add `spider_build.addTranslations(b, spider_dep, .{ .dir = \"locales\", .default = \"en\" })` to build.zig");
            const k = catalogs.find(key) orelse @compileError(where ++ ": no such key in " ++ catalogs.source_file);
            checkArgs(where, catalogs.keys[k], Args);
            return k;
        }
    };
}

/// The fields `Args` gives against the names key `k` refers to: each one,
/// and no other. Shared by `c.t` and `spider.i18n.text`.
fn checkArgs(comptime where: []const u8, comptime k: Key, comptime Args: type) void {
    if (@typeInfo(Args) != .@"struct") @compileError(where ++ ": the values are a struct literal, `.{ .name = ... }` (`.{}` for none)");
    const fields = @typeInfo(Args).@"struct".field_names;
    for (k.placeholders) |p| {
        if (!hasName(fields, p)) @compileError(where ++ ": needs `." ++ p ++ "` (its text has {" ++ p ++ "}" ++ (if (k.plural and std.mem.eql(u8, p, "count")) ", and it is a plural" else "") ++ ")");
    }
    for (fields) |f| {
        if (!hasName(k.placeholders, f)) @compileError(where ++ ": `." ++ f ++ "` is not in its text (it has: " ++ list(k.placeholders) ++ ")");
    }
}

fn hasName(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn list(comptime names: []const []const u8) []const u8 {
    if (names.len == 0) return "no names";
    var out: []const u8 = "";
    for (names, 0..) |n, i| out = out ++ (if (i == 0) "" else ", ") ++ "{" ++ n ++ "}";
    return out;
}

fn fieldCount(comptime Args: type) usize {
    return @typeInfo(Args).@"struct".field_names.len;
}

fn countOf(comptime key: []const u8, args: anytype) u64 {
    const n = args.count;
    switch (@typeInfo(@TypeOf(n))) {
        .int, .comptime_int => return @intCast(@abs(n)),
        else => @compileError("translation \"" ++ key ++ "\": `.count` is a whole number (it picks the plural form)"),
    }
}

/// A value of a translation's field as text: strings as they are, numbers
/// in decimal, enums by their tag, null as nothing.
fn argText(alc: std.mem.Allocator, value: anytype) ![]const u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| argText(alc, v) else "",
        .int, .comptime_int, .float, .comptime_float => return std.fmt.allocPrint(alc, "{d}", .{value}),
        .bool => return if (value) "true" else "false",
        .@"enum", .enum_literal => return @tagName(value),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return value;
            if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8) return value;
            @compileError("a translation's value is text, a number, a bool or an enum, not " ++ @typeName(T));
        },
        else => @compileError("a translation's value is text, a number, a bool or an enum, not " ++ @typeName(T)),
    }
}

/// `S`'s data as Catalogs, at compile time.
fn build(comptime S: type) Catalogs {
    @setEvalBranchQuota(20_000 + 200 * S.keys.len * S.locales.len);
    const keys = comptime blk: {
        var out: [S.keys.len]Key = undefined;
        for (S.keys, 0..) |k, i| out[i] = .{ .name = k.name, .plural = k.plural, .placeholders = k.placeholders };
        const final = out;
        break :blk &final;
    };
    const tags = comptime blk: {
        var out: [S.locales.len][]const u8 = undefined;
        for (S.locales, 0..) |l, i| out[i] = l.tag;
        const final = out;
        break :blk &final;
    };
    const messages = comptime blk: {
        var out: [S.locales.len][]const ?Message = undefined;
        for (S.locales, 0..) |l, i| {
            var row: [S.keys.len]?Message = undefined;
            for (l.messages, 0..) |maybe, j| row[j] = if (maybe) |m| toMessage(m) else null;
            const final_row = row;
            out[i] = &final_row;
        }
        const final = out;
        break :blk &final;
    };
    const Entry = struct { []const u8, u32 };
    const entries = comptime blk: {
        var out: [S.keys.len]Entry = undefined;
        for (S.keys, 0..) |k, i| out[i] = .{ k.name, i };
        break :blk out;
    };
    return .{
        .keys = keys,
        .tags = tags,
        .messages = messages,
        .index = .initComptime(entries),
        .source_file = if (@hasDecl(S, "source_file")) S.source_file else "the translations",
    };
}

fn toMessage(comptime m: anytype) Message {
    var forms: [6]?[]const u8 = @splat(null);
    for (std.enums.values(Form)) |f| forms[@backingInt(f)] = @field(m, @tagName(f));
    return .{ .forms = forms };
}

const test_app = Translations(@import("test_source.zig"));

test "text: the language's text, with the values put in" {
    const a = std.testing.allocator;
    const en = try test_app.translate(a, 0, "hello", .{ .name = "Ann" });
    defer a.free(en);
    try std.testing.expectEqualStrings("Hello, Ann!", en);
    const pt = try test_app.translate(a, 1, "hello", .{ .name = "Bea" });
    defer a.free(pt);
    try std.testing.expectEqualStrings("Hello (pt-BR), Bea!", pt);
}

test "text: plural forms by the language's rule" {
    const a = std.testing.allocator;
    const cases = [_]struct { locale: usize, n: u32, want: []const u8 }{
        .{ .locale = 0, .n = 0, .want = "0 items" },
        .{ .locale = 0, .n = 1, .want = "1 item" },
        .{ .locale = 1, .n = 0, .want = "0 item (pt-BR)" },
        .{ .locale = 1, .n = 2, .want = "2 items (pt-BR)" },
    };
    for (cases) |c| {
        const out = try test_app.translate(a, c.locale, "items", .{ .count = c.n });
        defer a.free(out);
        try std.testing.expectEqualStrings(c.want, out);
    }
}

test "text: a key the language lacks comes in the default language" {
    const a = std.testing.allocator;
    const out = try test_app.translate(a, 1, "bye", .{});
    defer a.free(out);
    try std.testing.expectEqualStrings("Bye", out);
}

test "Catalogs.pick: ?lang=, then the cookie, then Accept-Language, then the default" {
    const c = &test_app.catalogs;
    try std.testing.expectEqual(@as(usize, 1), c.pick("pt", "en", "en"));
    try std.testing.expectEqual(@as(usize, 0), c.pick("de", "en", "pt-BR"));
    try std.testing.expectEqual(@as(usize, 1), c.pick(null, "pt-BR", "en"));
    try std.testing.expectEqual(@as(usize, 1), c.pick(null, null, "pt-PT,pt;q=0.9,en;q=0.8"));
    try std.testing.expectEqual(@as(usize, 0), c.pick(null, "xx", "de"));
    try std.testing.expectEqual(@as(usize, 0), c.pick(null, null, null));
}

test "argText: numbers, enums, optionals and text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("42", try argText(a, @as(u32, 42)));
    try std.testing.expectEqualStrings("1.5", try argText(a, @as(f64, 1.5)));
    try std.testing.expectEqualStrings("open", try argText(a, @as(enum { open, closed }, .open)));
    try std.testing.expectEqualStrings("", try argText(a, @as(?[]const u8, null)));
    try std.testing.expectEqualStrings("x", try argText(a, "x"));
}

test "without translations the catalogs are empty" {
    const none = Translations(struct {});
    try std.testing.expect(!none.present);
    try std.testing.expectEqual(@as(usize, 0), none.catalogs.tags.len);
}
