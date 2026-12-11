//! Internal: the plural form a whole number takes in a language, by the
//! Unicode CLDR cardinal rules (https://cldr.unicode.org/index/cldr-spec/plural-rules).
//! A translation gives one text per form its language has (`items_one`,
//! `items_other`, ...); `formFor` says which of them a count picks.
//! Only whole numbers: counts of things.

const std = @import("std");

/// A CLDR plural category. Every language has `other`; the rest depend on
/// the language.
pub const Form = enum {
    zero,
    one,
    two,
    few,
    many,
    other,

    /// The form a key suffix names: `_one` is `.one`.
    pub fn fromSuffix(suffix: []const u8) ?Form {
        return std.meta.stringToEnum(Form, suffix);
    }
};

/// The form `n` takes in the language of `tag` (a BCP 47 tag such as
/// `pt-BR`). A language without a rule here takes `one` for 1 and `other`
/// for the rest.
pub fn formFor(tag: []const u8, n: u64) Form {
    return rules(ruleOf(tag), n);
}

const Rule = enum {
    /// One form only: Japanese, Chinese, Korean, ...
    none,
    /// `one` for 1: English, German, Dutch, ...
    one_is_1,
    /// `one` for 1, `many` for a whole million: Spanish, Italian, Catalan.
    one_is_1_million,
    /// `one` for 0 and 1, `many` for a whole million: French, Brazilian Portuguese.
    one_is_0_or_1_million,
    /// `one` for 0 and 1: Hindi, Bengali, Persian.
    one_is_0_or_1,
    /// Russian, Ukrainian, Belarusian.
    east_slavic,
    polish,
    /// Czech, Slovak.
    west_slavic,
    /// Croatian, Serbian, Bosnian.
    south_slavic,
    slovenian,
    arabic,
    hebrew,
    romanian,
    lithuanian,
    latvian,
    irish,
    welsh,
    /// `one` for 1, 21, 31, ... but not 11: Icelandic, Macedonian.
    ends_in_1,
};

fn ruleOf(tag: []const u8) Rule {
    const lang = primary(tag);
    const Entry = struct { []const u8, Rule };
    const table = std.StaticStringMap(Rule).initComptime([_]Entry{
        .{ "ja", .none },             .{ "zh", .none },             .{ "ko", .none },                  .{ "vi", .none },
        .{ "th", .none },             .{ "id", .none },             .{ "ms", .none },                  .{ "lo", .none },
        .{ "my", .none },             .{ "km", .none },             .{ "yo", .none },                  .{ "es", .one_is_1_million },
        .{ "it", .one_is_1_million }, .{ "ca", .one_is_1_million }, .{ "fr", .one_is_0_or_1_million }, .{ "pt", .one_is_0_or_1_million },
        .{ "hi", .one_is_0_or_1 },    .{ "bn", .one_is_0_or_1 },    .{ "fa", .one_is_0_or_1 },         .{ "gu", .one_is_0_or_1 },
        .{ "kn", .one_is_0_or_1 },    .{ "zu", .one_is_0_or_1 },    .{ "am", .one_is_0_or_1 },         .{ "ru", .east_slavic },
        .{ "uk", .east_slavic },      .{ "be", .east_slavic },      .{ "pl", .polish },                .{ "cs", .west_slavic },
        .{ "sk", .west_slavic },      .{ "hr", .south_slavic },     .{ "sr", .south_slavic },          .{ "bs", .south_slavic },
        .{ "sl", .slovenian },        .{ "ar", .arabic },           .{ "he", .hebrew },                .{ "ro", .romanian },
        .{ "lt", .lithuanian },       .{ "lv", .latvian },          .{ "ga", .irish },                 .{ "cy", .welsh },
        .{ "is", .ends_in_1 },        .{ "mk", .ends_in_1 },
    });
    var buf: [8]u8 = undefined;
    if (lang.len > buf.len) return .one_is_1;
    const lower = std.ascii.lowerString(&buf, lang);
    // European Portuguese counts 0 as plural, unlike Brazilian.
    if (std.mem.eql(u8, lower, "pt") and isRegion(tag, "PT")) return .one_is_1_million;
    return table.get(lower) orelse .one_is_1;
}

fn rules(rule: Rule, n: u64) Form {
    const n10 = n % 10;
    const n100 = n % 100;
    const million = n != 0 and n % 1_000_000 == 0;
    return switch (rule) {
        .none => .other,
        .one_is_1 => if (n == 1) .one else .other,
        .one_is_1_million => if (n == 1) .one else if (million) .many else .other,
        .one_is_0_or_1_million => if (n <= 1) .one else if (million) .many else .other,
        .one_is_0_or_1 => if (n <= 1) .one else .other,
        .east_slavic, .polish => slavic(rule, n, n10, n100),
        .west_slavic => if (n == 1) .one else if (n >= 2 and n <= 4) .few else .other,
        .south_slavic => if (n10 == 1 and n100 != 11) .one else if (n10 >= 2 and n10 <= 4 and !(n100 >= 12 and n100 <= 14)) .few else .other,
        .slovenian => switch (n100) {
            1 => .one,
            2 => .two,
            3, 4 => .few,
            else => .other,
        },
        .arabic => if (n == 0) .zero else if (n == 1) .one else if (n == 2) .two else if (n100 >= 3 and n100 <= 10) .few else if (n100 >= 11) .many else .other,
        .hebrew => if (n == 1) .one else if (n == 2) .two else .other,
        .romanian => if (n == 1) .one else if (n == 0 or (n100 >= 2 and n100 <= 19)) .few else .other,
        .lithuanian => if (n10 == 1 and !(n100 >= 11 and n100 <= 19)) .one else if (n10 >= 2 and !(n100 >= 11 and n100 <= 19)) .few else .other,
        .latvian => if (n10 == 0 or (n100 >= 11 and n100 <= 19)) .zero else if (n10 == 1 and n100 != 11) .one else .other,
        .irish => if (n == 1) .one else if (n == 2) .two else if (n >= 3 and n <= 6) .few else if (n >= 7 and n <= 10) .many else .other,
        .welsh => switch (n) {
            0 => .zero,
            1 => .one,
            2 => .two,
            3 => .few,
            6 => .many,
            else => .other,
        },
        .ends_in_1 => if (n10 == 1 and n100 != 11) .one else .other,
    };
}

/// Russian and Polish share `few` (2-4, not 12-14) and differ on `one`:
/// Russian's is 1, 21, 31, ... (not 11), Polish's is 1 alone.
fn slavic(rule: Rule, n: u64, n10: u64, n100: u64) Form {
    const one = if (rule == .polish) n == 1 else n10 == 1 and n100 != 11;
    if (one) return .one;
    if (n10 >= 2 and n10 <= 4 and !(n100 >= 12 and n100 <= 14)) return .few;
    return .many;
}

/// The language subtag of a tag: `pt` of `pt-BR`.
pub fn primary(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.indexOfAny(u8, tag, "-_") orelse tag.len];
}

fn isRegion(tag: []const u8, region: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, tag, "-_");
    _ = it.next();
    while (it.next()) |sub| {
        if (std.ascii.eqlIgnoreCase(sub, region)) return true;
    }
    return false;
}

test "English and German: one for 1, other for the rest" {
    try std.testing.expectEqual(Form.other, formFor("en", 0));
    try std.testing.expectEqual(Form.one, formFor("en", 1));
    try std.testing.expectEqual(Form.other, formFor("en-US", 2));
    try std.testing.expectEqual(Form.one, formFor("de", 1));
    try std.testing.expectEqual(Form.other, formFor("de", 21));
}

test "Brazilian Portuguese counts 0 as one, European Portuguese does not" {
    try std.testing.expectEqual(Form.one, formFor("pt-BR", 0));
    try std.testing.expectEqual(Form.one, formFor("pt", 1));
    try std.testing.expectEqual(Form.other, formFor("pt-BR", 2));
    try std.testing.expectEqual(Form.other, formFor("pt-PT", 0));
    try std.testing.expectEqual(Form.one, formFor("pt-PT", 1));
    try std.testing.expectEqual(Form.many, formFor("pt-BR", 2_000_000));
}

test "French, Spanish: many for a whole million" {
    try std.testing.expectEqual(Form.one, formFor("fr", 0));
    try std.testing.expectEqual(Form.many, formFor("fr", 1_000_000));
    try std.testing.expectEqual(Form.other, formFor("fr", 1_000_001));
    try std.testing.expectEqual(Form.other, formFor("es", 0));
    try std.testing.expectEqual(Form.many, formFor("es", 3_000_000));
}

test "Russian: one, few and many by the last digits" {
    try std.testing.expectEqual(Form.one, formFor("ru", 1));
    try std.testing.expectEqual(Form.one, formFor("ru", 21));
    try std.testing.expectEqual(Form.many, formFor("ru", 11));
    try std.testing.expectEqual(Form.few, formFor("ru", 3));
    try std.testing.expectEqual(Form.many, formFor("ru", 13));
    try std.testing.expectEqual(Form.many, formFor("ru", 5));
    try std.testing.expectEqual(Form.many, formFor("uk", 0));
}

test "Polish: one is 1 alone" {
    try std.testing.expectEqual(Form.one, formFor("pl", 1));
    try std.testing.expectEqual(Form.many, formFor("pl", 21));
    try std.testing.expectEqual(Form.few, formFor("pl", 22));
    try std.testing.expectEqual(Form.many, formFor("pl", 12));
}

test "Arabic has all six forms" {
    try std.testing.expectEqual(Form.zero, formFor("ar", 0));
    try std.testing.expectEqual(Form.one, formFor("ar", 1));
    try std.testing.expectEqual(Form.two, formFor("ar", 2));
    try std.testing.expectEqual(Form.few, formFor("ar", 5));
    try std.testing.expectEqual(Form.many, formFor("ar", 11));
    try std.testing.expectEqual(Form.other, formFor("ar", 100));
}

test "languages with one form, and an unknown language" {
    try std.testing.expectEqual(Form.other, formFor("ja", 1));
    try std.testing.expectEqual(Form.other, formFor("zh-Hant", 1));
    try std.testing.expectEqual(Form.one, formFor("xx", 1));
    try std.testing.expectEqual(Form.other, formFor("xx", 2));
}
