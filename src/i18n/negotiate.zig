//! Internal: which of the app's languages a request gets. A language asked
//! for by name (`?lang=`, the `lang` cookie) is matched with `match`; the
//! browser's list (the Accept-Language header, RFC 9110 section 12.5.4)
//! with `acceptLanguage`, which honours each language's weight (`q=`).

const std = @import("std");

/// The index in `available` of the language `wanted` names, or null.
/// RFC 4647 lookup first: the exact tag, then the tag with its last subtag
/// dropped, until only the language is left (`pt-BR-x-a`, `pt-BR`, `pt`).
/// Then the language alone against each available tag's language, so `pt`
/// and `pt-PT` reach an app that has only `pt-BR`. Case is ignored.
pub fn match(available: []const []const u8, wanted: []const u8) ?usize {
    var tag = std.mem.trim(u8, wanted, " \t");
    if (tag.len == 0 or std.mem.eql(u8, tag, "*")) return null;
    while (true) {
        for (available, 0..) |have, i| {
            if (sameTag(have, tag)) return i;
        }
        const cut = std.mem.lastIndexOfAny(u8, tag, "-_") orelse break;
        tag = tag[0..cut];
        // A one-letter subtag (`x` of private use) goes with the one after it.
        if (std.mem.lastIndexOfAny(u8, tag, "-_")) |prev| {
            if (cut - prev == 2) tag = tag[0..prev];
        }
    }
    for (available, 0..) |have, i| {
        if (sameTag(language(have), tag)) return i;
    }
    return null;
}

/// The index in `available` of the language the browser prefers among
/// those the app has, from an Accept-Language header
/// (`pt-BR,pt;q=0.9,en;q=0.8`): the highest weight wins, and of equal
/// weights the one listed first. A weight of 0 means "not this one". Null
/// when the header names none of them.
pub fn acceptLanguage(available: []const []const u8, header: []const u8) ?usize {
    var best: ?usize = null;
    var best_q: u16 = 0;
    var ranges = std.mem.splitScalar(u8, header, ',');
    // A header longer than any browser sends is read up to this many entries.
    var seen: usize = 0;
    while (ranges.next()) |range| : (seen += 1) {
        if (seen == 32) break;
        var parts = std.mem.splitScalar(u8, range, ';');
        const tag = parts.first();
        var q: u16 = 1000;
        while (parts.next()) |param| q = weight(param) orelse q;
        if (q <= best_q) continue;
        if (match(available, tag)) |i| {
            best = i;
            best_q = q;
        }
    }
    return best;
}

/// The weight of a `q=0.8` parameter in thousandths, or null when the
/// parameter is another one. A malformed weight is 0.
fn weight(param: []const u8) ?u16 {
    const p = std.mem.trim(u8, param, " \t");
    if (p.len < 2 or !(p[0] == 'q' or p[0] == 'Q') or p[1] != '=') return null;
    const value = p[2..];
    if (value.len == 0) return 0;
    var thousandths: u16 = switch (value[0]) {
        '1' => 1000,
        '0' => 0,
        else => return 0,
    };
    if (value.len > 1) {
        if (value[1] != '.' or thousandths == 1000) return thousandths;
        var scale: u16 = 100;
        for (value[2..@min(value.len, 5)]) |ch| {
            if (ch < '0' or ch > '9') return 0;
            thousandths += (ch - '0') * scale;
            scale /= 10;
        }
    }
    return thousandths;
}

fn sameTag(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const nx: u8 = if (x == '_') '-' else std.ascii.toLower(x);
        const ny: u8 = if (y == '_') '-' else std.ascii.toLower(y);
        if (nx != ny) return false;
    }
    return true;
}

fn language(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.indexOfAny(u8, tag, "-_") orelse tag.len];
}

const app_languages: []const []const u8 = &.{ "en", "pt-BR", "fr" };

test "match: exact tag, then shorter, then the language alone" {
    try std.testing.expectEqual(@as(?usize, 1), match(app_languages, "pt-BR"));
    try std.testing.expectEqual(@as(?usize, 1), match(app_languages, "pt-br"));
    try std.testing.expectEqual(@as(?usize, 1), match(app_languages, "pt_BR"));
    try std.testing.expectEqual(@as(?usize, 1), match(app_languages, "pt"));
    try std.testing.expectEqual(@as(?usize, 1), match(app_languages, "pt-PT"));
    try std.testing.expectEqual(@as(?usize, 0), match(app_languages, "en-GB"));
    try std.testing.expectEqual(@as(?usize, 2), match(app_languages, "fr-CA-x-test"));
    try std.testing.expectEqual(@as(?usize, null), match(app_languages, "de"));
    try std.testing.expectEqual(@as(?usize, null), match(app_languages, "*"));
    try std.testing.expectEqual(@as(?usize, null), match(app_languages, ""));
}

test "acceptLanguage: the highest weight among the app's languages" {
    try std.testing.expectEqual(@as(?usize, 1), acceptLanguage(app_languages, "pt-BR,pt;q=0.9,en;q=0.8"));
    try std.testing.expectEqual(@as(?usize, 0), acceptLanguage(app_languages, "de-DE,de;q=0.9,en;q=0.5"));
    try std.testing.expectEqual(@as(?usize, 0), acceptLanguage(app_languages, "pt;q=0.5, en;q=0.9"));
    try std.testing.expectEqual(@as(?usize, 2), acceptLanguage(app_languages, "fr, pt-BR"));
    try std.testing.expectEqual(@as(?usize, 1), acceptLanguage(app_languages, "en;q=0.1, pt;q=0.15"));
    try std.testing.expectEqual(@as(?usize, null), acceptLanguage(app_languages, "de, ja;q=0.5"));
    try std.testing.expectEqual(@as(?usize, null), acceptLanguage(app_languages, "en;q=0, pt;q=0"));
    try std.testing.expectEqual(@as(?usize, null), acceptLanguage(app_languages, ""));
    try std.testing.expectEqual(@as(?usize, 0), acceptLanguage(app_languages, "*, en;q=0.5"));
}

test "weight: thousandths of q, malformed is 0" {
    try std.testing.expectEqual(@as(?u16, 800), weight("q=0.8"));
    try std.testing.expectEqual(@as(?u16, 125), weight(" q=0.125"));
    try std.testing.expectEqual(@as(?u16, 1000), weight("q=1.0"));
    try std.testing.expectEqual(@as(?u16, 0), weight("q=abc"));
    try std.testing.expectEqual(@as(?u16, null), weight("level=1"));
}
