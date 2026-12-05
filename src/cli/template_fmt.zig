//! Internal: what `spider fmt` does to a template: four spaces per level of
//! elements, components and `if`/`for` blocks, and nothing else. Only the
//! whitespace at the start of a line changes; the rest of each line stays
//! as written. Lines inside `<pre>`, `<textarea>`, `<script>`, `<style>`
//! and comments are kept as they are.

const std = @import("std");

const indent_width = 4;

/// Elements whose content is kept as written: whitespace is content in
/// `pre` and `textarea`, and `script` and `style` hold another language.
const verbatim_elements = [_][]const u8{ "pre", "textarea", "script", "style" };

/// Elements whose children stay at their own level: `<head>` and `<body>`
/// at the left of a page, as Spider's layouts are written.
const flat_elements = [_][]const u8{"html"};

/// Elements that have no closing tag.
const void_elements = [_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr" };

/// `src` indented. The caller owns the result.
pub fn format(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var state: State = .{};
    var lines = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(gpa, '\n');
        first = false;
        try formatLine(gpa, &out, &state, line);
    }
    return out.toOwnedSlice(gpa);
}

/// What is open where a line starts.
const State = struct {
    depth: usize = 0,
    /// An opening or closing tag that goes on to the next line.
    tag: ?Tag = null,
    /// Inside an element whose content is kept as written: its name.
    verbatim: ?[]const u8 = null,
    comment: bool = false,
    /// The `if` / `for` / `else` blocks open, innermost last.
    blocks: [max_blocks]Block = undefined,
    block_count: usize = 0,
    /// The block an `else if (` goes on with.
    chain: ?Block = null,

    const max_blocks = 64;

    const Block = struct {
        /// The level of the line the block starts on.
        at: usize,
        /// Levels a branch leaves open (or closes) for what follows the
        /// block: `if (x) { <div a> } else { <div b> }`, then one `</div>`.
        carried: isize = 0,
    };

    const Tag = struct {
        name: []const u8,
        closing: bool,
        /// Inside an attribute value in these quotes (0: none).
        quote: u8 = 0,
        /// Inside `{ }` (a conditional attribute, `{ attrs }`).
        braces: usize = 0,
        /// The indentation of the line the tag starts on, before and after.
        old_indent: usize,
        new_indent: usize,
    };
};

fn formatLine(gpa: std.mem.Allocator, out: *std.ArrayList(u8), state: *State, line: []const u8) !void {
    const content = std.mem.trimStart(u8, line, " \t");
    const old_indent = line.len - content.len;
    if (state.verbatim != null or state.comment) {
        try out.appendSlice(gpa, line);
        scan(state, line, old_indent, old_indent);
        return;
    }
    if (std.mem.trim(u8, content, " \t\r").len == 0) {
        if (std.mem.endsWith(u8, line, "\r")) try out.append(gpa, '\r');
        return;
    }
    const indent = if (state.tag) |tag|
        // An attribute on a line of its own keeps its place under the tag.
        tag.new_indent + if (old_indent > tag.old_indent) old_indent - tag.old_indent else indent_width
    else
        lineLevel(state, content) * indent_width;
    try out.appendNTimes(gpa, ' ', indent);
    try out.appendSlice(gpa, content);
    scan(state, content, old_indent, indent);
}

/// The level of a line: the one open where it starts, less what it starts
/// by closing. A block's `}` goes back to the level of its `if` / `for`.
fn lineLevel(state: *const State, content: []const u8) usize {
    var level = state.depth;
    var blocks = state.block_count;
    var i: usize = 0;
    while (i < content.len) {
        if (content[i] == ' ' or content[i] == '\t') {
            i += 1;
        } else if (std.mem.startsWith(u8, content[i..], "</")) {
            if (!isOneOf(tagName(content[i + 2 ..]), &flat_elements)) level -|= 1;
            i = if (std.mem.indexOfScalarPos(u8, content, i, '>')) |end| end + 1 else content.len;
        } else if (content[i] == '}') {
            if (blocks > 0) {
                blocks -= 1;
                level = state.blocks[blocks].at;
            } else level -|= 1;
            i += 1;
        } else break;
    }
    return level;
}

/// Follows `s` (one line) from start to end, opening and closing levels.
fn scan(state: *State, s: []const u8, old_indent: usize, new_indent: usize) void {
    var i: usize = 0;
    while (i < s.len) {
        if (state.comment) {
            const end = std.mem.indexOfPos(u8, s, i, "-->") orelse return;
            state.comment = false;
            i = end + 3;
        } else if (state.verbatim) |name| {
            i = closingTagAt(s, i, name) orelse return;
            state.verbatim = null;
        } else if (state.tag != null) {
            i = scanTag(state, s, i);
        } else if (std.mem.startsWith(u8, s[i..], "<!--")) {
            state.comment = true;
            i += 4;
        } else if (s[i] == '<') {
            i = startTag(state, s, i, old_indent, new_indent);
        } else if (s[i] == '{') {
            // `{ name }`, `{{ raw }}`: whole on its line.
            i = braceEnd(s, i) orelse s.len;
        } else if (s[i] == '}') {
            i = closeBlock(state, s, i + 1);
        } else if (keywordAt(s, i, "if (") or keywordAt(s, i, "for (")) {
            i = blockStart(state, s, i);
        } else {
            i += 1;
        }
    }
}

/// `<name` or `</name`: the tag goes on until its `>`, here or on a later
/// line. Anything else after `<` is text.
fn startTag(state: *State, s: []const u8, i: usize, old_indent: usize, new_indent: usize) usize {
    const closing = i + 1 < s.len and s[i + 1] == '/';
    const name_start = i + 1 + @intFromBool(closing);
    const j = name_start + tagName(s[name_start..]).len;
    if (j == name_start or !std.ascii.isAlphabetic(s[name_start])) return i + 1;
    state.tag = .{ .name = s[name_start..j], .closing = closing, .old_indent = old_indent, .new_indent = new_indent };
    return j;
}

/// Inside a tag: up to its `>` (outside quotes and `{ }`), which opens a
/// level unless the tag closes one, closes itself or is a void element.
fn scanTag(state: *State, s: []const u8, from: usize) usize {
    const tag = &state.tag.?;
    var i = from;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (tag.quote != 0) {
            if (c == tag.quote) tag.quote = 0;
        } else if (c == '"' or c == '\'') {
            tag.quote = c;
        } else if (c == '{') {
            tag.braces += 1;
        } else if (c == '}') {
            tag.braces -|= 1;
        } else if (c == '>' and tag.braces == 0) {
            const self_closing = i > 0 and s[i - 1] == '/';
            if (isOneOf(tag.name, &flat_elements)) {
                // No level, open or closed.
            } else if (tag.closing) {
                state.depth -|= 1;
            } else if (!self_closing and !isOneOf(tag.name, &void_elements)) {
                state.depth += 1;
                if (isOneOf(tag.name, &verbatim_elements)) state.verbatim = tag.name;
            }
            state.tag = null;
            return i + 1;
        }
    }
    return s.len;
}

/// `if (...) {` and `for (...) |x| {` open a block; `if` and `for` with no
/// `{` after them are text.
fn blockStart(state: *State, s: []const u8, at: usize) usize {
    var i = (std.mem.indexOfScalarPos(u8, s, at, '(') orelse return s.len) + 1;
    var parens: usize = 1;
    while (i < s.len and parens > 0) : (i += 1) {
        if (s[i] == '(') parens += 1;
        if (s[i] == ')') parens -= 1;
    }
    i = skipSpaces(s, i);
    if (i < s.len and s[i] == '|') {
        i = (std.mem.indexOfScalarPos(u8, s, i + 1, '|') orelse return s.len) + 1;
        i = skipSpaces(s, i);
    }
    if (i < s.len and s[i] == '{') {
        openBlock(state);
        return i + 1;
    }
    state.chain = null;
    return i;
}

fn openBlock(state: *State) void {
    const block: State.Block = state.chain orelse .{ .at = state.depth };
    state.chain = null;
    if (state.block_count < State.max_blocks) {
        state.blocks[state.block_count] = block;
        state.block_count += 1;
    }
    state.depth = block.at + 1;
}

/// A block's `}`, at `from - 1`. `else {` and `else if (...) {` after it
/// open the next branch at the same level.
fn closeBlock(state: *State, s: []const u8, from: usize) usize {
    var block: State.Block = if (state.block_count > 0) blk: {
        state.block_count -= 1;
        break :blk state.blocks[state.block_count];
    } else .{ .at = state.depth -| 1 };
    if (block.carried == 0) block.carried = @as(isize, @intCast(state.depth)) - @as(isize, @intCast(block.at + 1));

    var i = skipSpaces(s, from);
    if (std.mem.startsWith(u8, s[i..], "else")) {
        i = skipSpaces(s, i + 4);
        state.depth = block.at;
        if (i < s.len and s[i] == '{') {
            state.chain = block;
            openBlock(state);
            return i + 1;
        }
        if (keywordAt(s, i, "if (")) {
            state.chain = block;
            return i;
        }
    }
    state.depth = @intCast(@max(0, @as(isize, @intCast(block.at)) + block.carried));
    return from;
}

/// The end of the `{ }` starting at `i` (after its `}`), or null when it goes
/// past the line.
fn braceEnd(s: []const u8, i: usize) ?usize {
    var depth: usize = 0;
    var quote: u8 = 0;
    var j = i;
    while (j < s.len) : (j += 1) {
        const c = s[j];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"') {
            quote = c;
        } else if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return j + 1;
        }
    }
    return null;
}

fn closingTagAt(s: []const u8, from: usize, name: []const u8) ?usize {
    var i = from;
    while (std.mem.indexOfPos(u8, s, i, "</")) |at| {
        const rest = s[at + 2 ..];
        if (rest.len >= name.len and std.ascii.eqlIgnoreCase(rest[0..name.len], name)) return at;
        i = at + 2;
    }
    return null;
}

/// The name a tag starts with (`s` begins after `<` or `</`).
fn tagName(s: []const u8) []const u8 {
    var j: usize = 0;
    while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-' or s[j] == '_' or s[j] == ':' or s[j] == '.')) j += 1;
    return s[0..j];
}

fn keywordAt(s: []const u8, i: usize, word: []const u8) bool {
    if (!std.mem.startsWith(u8, s[i..], word)) return false;
    return i == 0 or !(std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] == '_');
}

fn skipSpaces(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return i;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(name, n)) return true;
    return false;
}

const t = std.testing;

fn expectFormat(src: []const u8, want: []const u8) !void {
    const got = try format(t.allocator, src);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
    // Formatting what is formatted changes nothing.
    const again = try format(t.allocator, got);
    defer t.allocator.free(again);
    try t.expectEqualStrings(got, again);
}

test "elements, components and blocks indent by four spaces" {
    try expectFormat(
        \\-- props: label!, icon = "", ...attrs
        \\<button class="ui-btn" { attrs }>
        \\  if (icon != "") {
        \\  <span class="{ icon } size-5" aria-hidden="true"></span>
        \\  } { label }
        \\</button>
    ,
        \\-- props: label!, icon = "", ...attrs
        \\<button class="ui-btn" { attrs }>
        \\    if (icon != "") {
        \\        <span class="{ icon } size-5" aria-hidden="true"></span>
        \\    } { label }
        \\</button>
    );
}

test "for, else and components with content" {
    try expectFormat(
        \\<ul>
        \\for (books) |book| {
        \\<li><a href="/books/{ book.id }">{ book.title }</a></li>
        \\}
        \\</ul>
        \\if (books.len == 0) {
        \\<EmptyState>
        \\<p>No books.</p>
        \\</EmptyState>
        \\} else {
        \\<Count n="{ books.len }" />
        \\}
    ,
        \\<ul>
        \\    for (books) |book| {
        \\        <li><a href="/books/{ book.id }">{ book.title }</a></li>
        \\    }
        \\</ul>
        \\if (books.len == 0) {
        \\    <EmptyState>
        \\        <p>No books.</p>
        \\    </EmptyState>
        \\} else {
        \\    <Count n="{ books.len }" />
        \\}
    );
}

test "inline blocks, interpolations and void elements open nothing" {
    try expectFormat(
        \\<div>
        \\<p>{ title } if (done) { <b>read</b> }</p>
        \\<input type="text" name="q" { disabled if (busy) } value="{ q }">
        \\<br>
        \\<img src="/a.png" alt="" />
        \\<p x-data="{ open: false }" @click="if (open) { go() }">{ { "a": 1 } }</p>
        \\</div>
    ,
        \\<div>
        \\    <p>{ title } if (done) { <b>read</b> }</p>
        \\    <input type="text" name="q" { disabled if (busy) } value="{ q }">
        \\    <br>
        \\    <img src="/a.png" alt="" />
        \\    <p x-data="{ open: false }" @click="if (open) { go() }">{ { "a": 1 } }</p>
        \\</div>
    );
}

test "attributes on lines of their own keep their place under the tag" {
    try expectFormat(
        \\<section>
        \\<a href="{ href }" target="_blank"
        \\   class="ui-card">
        \\<span>{ title }</span>
        \\</a>
        \\</section>
    ,
        \\<section>
        \\    <a href="{ href }" target="_blank"
        \\       class="ui-card">
        \\        <span>{ title }</span>
        \\    </a>
        \\</section>
    );
}

test "pre, textarea, script, style and comments are kept as written" {
    try expectFormat(
        \\<div>
        \\<pre>
        \\  two spaces
        \\</pre>
        \\<textarea name="t">
        \\ a
        \\</textarea>
        \\<script>
        \\  if (x) {
        \\ y();
        \\  }
        \\</script>
        \\<!--
        \\  <div>
        \\-->
        \\<p>after</p>
        \\</div>
    ,
        \\<div>
        \\    <pre>
        \\  two spaces
        \\</pre>
        \\    <textarea name="t">
        \\ a
        \\</textarea>
        \\    <script>
        \\  if (x) {
        \\ y();
        \\  }
        \\</script>
        \\    <!--
        \\  <div>
        \\-->
        \\    <p>after</p>
        \\</div>
    );
}

test "an element opened in each branch of an if and closed after it" {
    try expectFormat(
        \\<section>
        \\if (warn) {
        \\<div class="a">
        \\} else if (info) {
        \\<div class="b">
        \\} else {
        \\<div class="c">
        \\}
        \\<p>{ text }</p>
        \\</div>
        \\</section>
    ,
        \\<section>
        \\    if (warn) {
        \\        <div class="a">
        \\    } else if (info) {
        \\        <div class="b">
        \\    } else {
        \\        <div class="c">
        \\    }
        \\        <p>{ text }</p>
        \\    </div>
        \\</section>
    );
}

test "a page's head and body stay at the left, as in Spider's layouts" {
    try expectFormat(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\  <head>
        \\  <title>{ title }</title>
        \\  </head>
        \\  <body>
        \\  { slot }
        \\  </body>
        \\</html>
    ,
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\    <title>{ title }</title>
        \\</head>
        \\<body>
        \\    { slot }
        \\</body>
        \\</html>
    );
}

test "blank lines stay, without spaces, and a layout's first lines stay at the left" {
    try expectFormat("extends \"app\"\n\n   \n<main>\n<h1>{ title }</h1>\n</main>\n", "extends \"app\"\n\n\n<main>\n    <h1>{ title }</h1>\n</main>\n");
}

test "text that only looks like a tag or a block changes no level" {
    try expectFormat(
        \\<p>
        \\a < b, and if (you) like it
        \\</p>
        \\<p>{ count }</p>
    ,
        \\<p>
        \\    a < b, and if (you) like it
        \\</p>
        \\<p>{ count }</p>
    );
}
