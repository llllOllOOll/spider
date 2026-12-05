//! Internal: what `spider dev` shows of the build's error output. A
//! template's error (c.view checks the data against the template when the
//! app compiles) arrives as a Zig compile error: the line of Spider that
//! raised it, that line's code, where it was called from and a reference
//! trace, around the one line that matters. Only that line is shown, as
//! `file:line: message`. Everything else passes as it is.

const std = @import("std");

pub const Filter = struct {
    /// Inside the report of a template's error, up to its last line.
    skipping: bool = false,
    buf: [4096]u8 = undefined,

    /// What to print for `raw` (one line, without its line break), or null
    /// to leave it out.
    pub fn line(f: *Filter, raw: []const u8) ?[]const u8 {
        const text = withoutColors(raw, &f.buf);
        if (templateError(text)) |message| {
            f.skipping = true;
            return message;
        }
        if (!f.skipping) return raw;
        // One more problem of the same view, on a line of its own.
        const trimmed = std.mem.trim(u8, text, " \t");
        if (isTemplateMessage(trimmed)) return trimmed;
        if (isCompileErrorCount(trimmed)) {
            f.skipping = false;
            return null;
        }
        // An error of another kind: shown whole, from here.
        if (std.mem.indexOf(u8, text, ": error: ") != null) {
            f.skipping = false;
            return raw;
        }
        return null;
    }
};

/// The message of a template's error on `text`, or null.
fn templateError(text: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, "error: ") orelse return null;
    const message = text[at + "error: ".len ..];
    return if (isTemplateMessage(message)) message else null;
}

/// `views/home.html:7: view "home": ...`, or `view "home", line 7: ...`
/// when the view's file is not known.
fn isTemplateMessage(message: []const u8) bool {
    if (std.mem.startsWith(u8, message, "view \"")) return true;
    const colon = std.mem.indexOf(u8, message, ": ") orelse return false;
    const place = message[0..colon];
    const line_colon = std.mem.lastIndexOfScalar(u8, place, ':') orelse return false;
    const file = place[0..line_colon];
    const number = place[line_colon + 1 ..];
    if (number.len == 0) return false;
    for (number) |c| if (!std.ascii.isDigit(c)) return false;
    return std.mem.endsWith(u8, file, ".html") or std.mem.endsWith(u8, file, ".md");
}

/// `error: 1 compilation errors`, the last line of the compiler's report.
fn isCompileErrorCount(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "error: ")) return false;
    const rest = text["error: ".len..];
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
    return i > 0 and std.mem.startsWith(u8, rest[i..], " compilation error");
}

/// `raw` without its terminal colors (`ESC [ ... m`), in `buf` when it had
/// any.
fn withoutColors(raw: []const u8, buf: []u8) []const u8 {
    if (std.mem.indexOfScalar(u8, raw, 0x1b) == null) return raw;
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len and n < buf.len) {
        if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '[') {
            i += 2;
            while (i < raw.len and raw[i] != 'm') i += 1;
            i += 1;
        } else {
            buf[n] = raw[i];
            n += 1;
            i += 1;
        }
    }
    return buf[0..n];
}

const t = std.testing;

fn shown(input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(t.allocator);
    var f: Filter = .{};
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |l| {
        if (f.line(l)) |kept| {
            try out.appendSlice(t.allocator, kept);
            try out.append(t.allocator, '\n');
        }
    }
    return out.toOwnedSlice(t.allocator);
}

test "a template's error is one line: file, line and message" {
    const got = try shown(
        \\compile exe shelf debug native 1 errors
        \\/home/u/spider/src/render/check_view.zig:107:52: error: src/features/home/views/index.html:8: view "home/index": prop `year` of <BookCard> is int; "nineteen" is not
        \\                                                       src/features/home/views/index.html:9: view "home/index": `shelf_name`: the data has no field `shelf_name` (it has: no fields)
        \\    if (problemsAs(Data, label, file, uses)) |msg| @compileError(msg);
        \\                                                   ^~~~~~~~~~~~~~~~~~
        \\/home/u/spider/src/core/context.zig:486:31: note: called at comptime here
        \\            check_view.checkAs(@TypeOf(data), "view \"" ++ name ++ "\"", fileOf(&k), @field(T.spider_manifest, &k));
        \\            ~~~~~~~~~~~~~~~~~~^~~~~~~~~~~~
        \\referenced by:
        \\    index: src/features/home/controller.zig:4:18
        \\    10 reference(s) hidden; use '-freference-trace=13' to see all references
        \\error: 1 compilation errors
        \\watching 12 directories, 2 processes
    );
    defer t.allocator.free(got);
    try t.expectEqualStrings(
        \\compile exe shelf debug native 1 errors
        \\src/features/home/views/index.html:8: view "home/index": prop `year` of <BookCard> is int; "nineteen" is not
        \\src/features/home/views/index.html:9: view "home/index": `shelf_name`: the data has no field `shelf_name` (it has: no fields)
        \\watching 12 directories, 2 processes
        \\
    , got);
}

test "a Zig error passes as it is, colors and all" {
    const zig_error = "src/main.zig:3:5: \x1b[1;31merror: \x1b[0muse of undeclared identifier 'x'\n    x = 1;\n    ^\nerror: 1 compilation errors";
    const got = try shown(zig_error);
    defer t.allocator.free(got);
    try t.expectEqualStrings(zig_error ++ "\n", got);
}

test "a template's error in colors is found, and shown without them" {
    const got = try shown("/s/check_view.zig:107:52: \x1b[1;31merror: \x1b[0mviews/home.html:2: view \"home\": `x`: the data has no field `x`\n    code\nerror: 1 compilation errors");
    defer t.allocator.free(got);
    try t.expectEqualStrings("views/home.html:2: view \"home\": `x`: the data has no field `x`\n", got);
}

test "after a template's error, an error of another kind is shown whole" {
    const got = try shown("/s/check_view.zig:1:1: error: views/a.html:2: view \"a\": `x`: no\n    code\nsrc/main.zig:3:5: error: use of undeclared identifier 'y'\n    y = 1;\nerror: 2 compilation errors");
    defer t.allocator.free(got);
    try t.expectEqualStrings("views/a.html:2: view \"a\": `x`: no\nsrc/main.zig:3:5: error: use of undeclared identifier 'y'\n    y = 1;\nerror: 2 compilation errors\n", got);
}
