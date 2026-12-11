//! Internal: a translations file as `generate-translations` writes it,
//! for the tests of i18n, Ctx and the template renderer: English (the
//! default) and Brazilian Portuguese, which lacks `bye`.

pub const SourceMessage = struct { zero: ?[]const u8 = null, one: ?[]const u8 = null, two: ?[]const u8 = null, few: ?[]const u8 = null, many: ?[]const u8 = null, other: ?[]const u8 = null };
pub const SourceKey = struct { name: []const u8, plural: bool, placeholders: []const []const u8 };
pub const SourceLocale = struct { tag: []const u8, file: []const u8, messages: []const ?SourceMessage };
pub const source_file = "locales/en.json";
pub const keys = [_]SourceKey{
    .{ .name = "bye", .plural = false, .placeholders = &.{} },
    .{ .name = "hello", .plural = false, .placeholders = &.{"name"} },
    .{ .name = "items", .plural = true, .placeholders = &.{"count"} },
};
pub const locales = [_]SourceLocale{
    .{ .tag = "en", .file = "locales/en.json", .messages = &.{
        .{ .other = "Bye" },
        .{ .other = "Hello, {name}!" },
        .{ .one = "{count} item", .other = "{count} items" },
    } },
    .{ .tag = "pt-BR", .file = "locales/pt-BR.json", .messages = &.{
        null,
        .{ .other = "Hello (pt-BR), {name}!" },
        .{ .one = "{count} item (pt-BR)", .other = "{count} items (pt-BR)" },
    } },
};
