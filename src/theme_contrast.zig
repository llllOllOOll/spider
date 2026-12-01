//! Internal: the contrast of an app's theme (src/theme.css), for the
//! `theme-contrast` rule of `spider check`. It reads colors written in hex,
//! one or a light and a dark one (`light-dark(#fff, #111)`), in the theme and
//! in each `[data-scheme="..."]` block, which falls back to the theme.

const std = @import("std");

/// What WCAG 2 AA asks of text.
const enough = 4.5;

const Mode = enum { light, dark };

/// A pair of colors a template puts text in and on.
const Pair = struct { text: []const u8, on: []const u8 };

const pairs = [_]Pair{
    .{ .text = "base-content", .on = "base-100" },
    .{ .text = "base-content", .on = "base-200" },
    .{ .text = "base-content", .on = "base-300" },
    .{ .text = "primary", .on = "base-100" },
    .{ .text = "primary", .on = "base-200" },
    .{ .text = "error", .on = "base-100" },
    .{ .text = "error", .on = "base-200" },
    .{ .text = "primary-content", .on = "primary" },
    .{ .text = "secondary-content", .on = "secondary" },
    .{ .text = "accent-content", .on = "accent" },
    .{ .text = "neutral-content", .on = "neutral" },
    .{ .text = "info-content", .on = "info" },
    .{ .text = "success-content", .on = "success" },
    .{ .text = "warning-content", .on = "warning" },
    .{ .text = "error-content", .on = "error" },
};

/// A pair that is hard to read.
pub const Problem = struct {
    pair: Pair,
    mode: Mode,
    /// "" for the theme itself.
    scheme: []const u8,
    ratio: f64,
    /// The line of the text color, or of the one it is on when the scheme
    /// only changes that.
    line: usize,
};

/// Every pair of `css` under what is enough, scheme by scheme.
pub fn problems(arena: std.mem.Allocator, css: []const u8) ![]const Problem {
    var out: std.ArrayList(Problem) = .empty;
    try checkScheme(arena, &out, css, .{ .name = "", .block = "" });

    const marker = "[data-scheme=\"";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, css, from, marker)) |at| {
        const name_start = at + marker.len;
        const name_end = std.mem.indexOfScalarPos(u8, css, name_start, '"') orelse break;
        const block_end = std.mem.indexOfScalarPos(u8, css, at, '}') orelse break;
        try checkScheme(arena, &out, css, .{ .name = css[name_start..name_end], .block = css[at..block_end] });
        from = block_end;
    }
    return out.items;
}

const Scheme = struct { name: []const u8, block: []const u8 };

fn checkScheme(arena: std.mem.Allocator, out: *std.ArrayList(Problem), css: []const u8, scheme: Scheme) !void {
    for (pairs) |pair| {
        const text = find(css, scheme, pair.text) orelse continue;
        const on = find(css, scheme, pair.on) orelse continue;
        // The theme's own pair was checked with the theme.
        if (scheme.name.len > 0 and !text.of_scheme and !on.of_scheme) continue;
        for ([_]Mode{ .light, .dark }) |mode| {
            const ratio = contrast(text.rgb(mode), on.rgb(mode));
            if (ratio >= enough) continue;
            const shown = if (scheme.name.len == 0 or text.of_scheme) text else on;
            try out.append(arena, .{ .pair = pair, .mode = mode, .scheme = scheme.name, .ratio = ratio, .line = shown.line });
        }
    }
}

const Color = struct {
    light: [3]u8,
    dark: [3]u8,
    line: usize,
    of_scheme: bool,

    fn rgb(self: Color, mode: Mode) [3]u8 {
        return if (mode == .light) self.light else self.dark;
    }
};

/// The color `name` of a scheme, or the theme's; null when neither has it, or
/// it is not written in hex.
fn find(css: []const u8, scheme: Scheme, name: []const u8) ?Color {
    var buffer: [64]u8 = undefined;
    const declaration = std.fmt.bufPrint(&buffer, "--color-{s}:", .{name}) catch return null;
    const in_scheme = std.mem.indexOf(u8, scheme.block, declaration);
    const source = if (in_scheme != null) scheme.block else css;
    const at = in_scheme orelse std.mem.indexOf(u8, css, declaration) orelse return null;

    const value_start = at + declaration.len;
    const value_end = std.mem.indexOfAnyPos(u8, source, value_start, ";}\n") orelse source.len;
    const value = std.mem.trim(u8, source[value_start..value_end], " ");
    const offset = @intFromPtr(source.ptr) - @intFromPtr(css.ptr) + at;
    return parse(value, 1 + std.mem.count(u8, css[0..offset], "\n"), in_scheme != null);
}

fn parse(value: []const u8, line: usize, of_scheme: bool) ?Color {
    const function = "light-dark(";
    if (!std.mem.startsWith(u8, value, function)) {
        const one = hex(value) orelse return null;
        return .{ .light = one, .dark = one, .line = line, .of_scheme = of_scheme };
    }
    const inner = std.mem.trimEnd(u8, value[function.len..], ") ");
    const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return null;
    return .{
        .light = hex(std.mem.trim(u8, inner[0..comma], " ")) orelse return null,
        .dark = hex(std.mem.trim(u8, inner[comma + 1 ..], " ")) orelse return null,
        .line = line,
        .of_scheme = of_scheme,
    };
}

/// `#1a2b3c` or `#abc`.
fn hex(text: []const u8) ?[3]u8 {
    if (text.len == 0 or text[0] != '#') return null;
    const digits = text[1..];
    if (digits.len != 3 and digits.len != 6) return null;
    var rgb: [3]u8 = undefined;
    for (&rgb, 0..) |*byte, i| {
        const pair = if (digits.len == 6) digits[i * 2 ..][0..2].* else [2]u8{ digits[i], digits[i] };
        byte.* = std.fmt.parseInt(u8, &pair, 16) catch return null;
    }
    return rgb;
}

/// The contrast ratio of WCAG 2, from 1 to 21.
fn contrast(a: [3]u8, b: [3]u8) f64 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

fn luminance(rgb: [3]u8) f64 {
    const weights = [3]f64{ 0.2126, 0.7152, 0.0722 };
    var sum: f64 = 0;
    for (rgb, weights) |byte, weight| {
        const c = @as(f64, @floatFromInt(byte)) / 255;
        sum += weight * if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4);
    }
    return sum;
}

const t = std.testing;

test "contrast: black on white is 21, a color on itself is 1" {
    try t.expectApproxEqAbs(21, contrast(.{ 0, 0, 0 }, .{ 255, 255, 255 }), 0.01);
    try t.expectApproxEqAbs(1, contrast(.{ 9, 9, 9 }, .{ 9, 9, 9 }), 0.01);
}

test "problems: a pair hard to read, in the mode and the scheme it is, with its line" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const found = try problems(arena.allocator(),
        \\:root {
        \\  --color-base-100: light-dark(#fff, #111111);
        \\  --color-base-content: light-dark(#222222, #333333);
        \\  --color-primary: #0b6e4f;
        \\  --color-primary-content: #ffffff;
        \\  --color-info: oklch(0.7 0.1 200);
        \\  --color-info-content: #ffffff;
        \\}
        \\[data-scheme="ocean"] {
        \\  --color-primary: light-dark(#1b5fa8, #7cb8f5);
        \\}
    );

    try t.expectEqual(3, found.len);
    try t.expectEqualStrings("base-content", found[0].pair.text);
    try t.expectEqual(Mode.dark, found[0].mode);
    try t.expectEqual(3, found[0].line);
    try t.expectEqualStrings("", found[0].scheme);
    // White on the theme's green reads; green on a black page does not.
    try t.expectEqualStrings("primary", found[1].pair.text);
    try t.expectEqualStrings("primary-content", found[2].pair.text);
    try t.expectEqualStrings("ocean", found[2].scheme);
    try t.expectEqual(10, found[2].line);
}

test "problems: the theme Spider gives has none" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(0, (try problems(arena.allocator(), @embedFile("cli/templates/ui/theme.css"))).len);
}
