//! Internal: `generate-translations` run on the files in
//! src/i18n/testdata/good (build.zig wires its output in as
//! `translations_fixture`), read back as an app's translations are.

const std = @import("std");
const spider = @import("spider");
const fixture = spider.i18n.Translations(@import("translations_fixture"));

fn expectText(want: []const u8, comptime key: []const u8, locale: []const u8, args: anytype) !void {
    const c = &fixture.catalogs;
    const out = try fixture.translate(std.testing.allocator, c.match(locale).?, key, args);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(want, out);
}

test "the generated languages: the default first, then the others by tag" {
    const tags = fixture.catalogs.tags;
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqualStrings("en", tags[0]);
    try std.testing.expectEqualStrings("pt-BR", tags[1]);
    try std.testing.expectEqualStrings("ru", tags[2]);
}

test "nested keys, values and plurals, as the files have them" {
    try expectText("Home (pt-BR)", "nav.home", "pt-BR", .{});
    try expectText("Hello, Ann!", "hello", "en", .{ .name = "Ann" });
    try expectText("1 post (pt-BR)", "posts", "pt", .{ .count = 1 });
    try expectText("5 posts", "posts", "en", .{ .count = 5 });
}

test "Russian takes few and many; a key a file lacks comes in English" {
    try expectText("3 posts (ru few)", "posts", "ru", .{ .count = 3 });
    try expectText("11 posts (ru many)", "posts", "ru", .{ .count = 11 });
    try expectText("21 post (ru one)", "posts", "ru", .{ .count = 21 });
    try expectText("Made with care", "footer", "ru", .{});
    try expectText("Made with care", "footer", "pt-BR", .{});
}
