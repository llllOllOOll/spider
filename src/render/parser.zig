//! Internal: the template parser. Turns template source into the nodes of
//! ast.zig, with the layout named by `extends` and the components defined
//! inline.

const std = @import("std");
const translate_call = @import("translate_call.zig");
const props_decl = @import("props_decl.zig");
const builtin = @import("builtin");
const ast = @import("ast.zig");
const component_tag = @import("component_tag.zig");
const Node = ast.Node;

fn isUpperCase(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

fn withoutLastLineBreak(s: []const u8) []const u8 {
    if (std.mem.endsWith(u8, s, "\r\n")) return s[0 .. s.len - 2];
    if (std.mem.endsWith(u8, s, "\n")) return s[0 .. s.len - 1];
    return s;
}

/// The body of an `if` / `for` block. A block written on lines of its own
/// leaves no blank lines: the rest of the line its `{` ends and the
/// indentation of the line its `}` starts are not part of the body when
/// they hold nothing else. Otherwise the body is trimmed of its spaces.
fn blockBody(body: []const u8) []const u8 {
    const first_break = std.mem.indexOfScalar(u8, body, '\n') orelse return trimWhitespace(body);
    var b = if (isBlank(body[0..first_break])) body[first_break + 1 ..] else std.mem.trimStart(u8, body, " ");
    const last_break = std.mem.lastIndexOfScalar(u8, b, '\n');
    if (last_break != null and isBlank(b[last_break.? + 1 ..])) {
        b = b[0 .. last_break.? + 1];
    } else {
        b = std.mem.trimEnd(u8, b, " ");
    }
    return b;
}

/// What the lines around the block at `start` (an `if (` or a `for (`),
/// ending at `end` (after its last `}`), leave out: the indentation before
/// it when its `... {` is alone on its line, and the rest of the line after
/// it, line break included, when its `}` is.
const BlockLines = struct { before: usize, after: usize };

fn blockLines(str: []const u8, start: usize, end: usize) BlockLines {
    const brace = openingBrace(str, start) orelse return .{ .before = 0, .after = 0 };
    const line_start = lineStart(str, start);
    const opens_alone = isBlank(str[line_start..start]) and isBlank(lineAfter(str, brace + 1));
    const close = end - 1;
    const closes_alone = str[close] == '}' and isBlank(str[lineStart(str, close)..close]) and isBlank(lineAfter(str, end));
    const after_line = if (std.mem.indexOfScalarPos(u8, str, end, '\n')) |nl| nl + 1 else str.len;
    return .{
        .before = if (opens_alone) start - line_start else 0,
        .after = if (closes_alone) after_line - end else 0,
    };
}

/// The `{` that opens the body of the `if (` / `for (` at `start`.
fn openingBrace(str: []const u8, start: usize) ?usize {
    var i = std.mem.indexOfScalarPos(u8, str, start, '(') orelse return null;
    var depth: usize = 0;
    while (i < str.len) : (i += 1) {
        if (str[i] == '(') depth += 1;
        if (str[i] == ')') {
            depth -= 1;
            if (depth == 0) break;
        }
    }
    i += 1;
    while (i < str.len and (str[i] == ' ' or str[i] == '\t')) i += 1;
    if (i < str.len and str[i] == '|') {
        i = (std.mem.indexOfScalarPos(u8, str, i + 1, '|') orelse return null) + 1;
        while (i < str.len and (str[i] == ' ' or str[i] == '\t')) i += 1;
    }
    return if (i < str.len and str[i] == '{') i else null;
}

fn lineStart(str: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, str[0..at], '\n')) |nl| nl + 1 else 0;
}

fn lineAfter(str: []const u8, from: usize) []const u8 {
    return str[from .. std.mem.indexOfScalarPos(u8, str, from, '\n') orelse str.len];
}

fn isBlank(s: []const u8) bool {
    for (s) |c| if (c != ' ' and c != '\t' and c != '\r') return false;
    return true;
}

/// Appends the block `node`, parsed from `start` to `pos.*`, leaving out
/// the lines it is alone on (see blockLines).
fn appendBlock(alc: std.mem.Allocator, nodes: *std.ArrayList(Node), str: []const u8, start: usize, pos: *usize, node: Node) !void {
    const lines = blockLines(str, start, pos.*);
    if (lines.before > 0 and nodes.items.len > 0 and nodes.items[nodes.items.len - 1] == .text) {
        const last = &nodes.items[nodes.items.len - 1];
        const text = last.text;
        if (text.len >= lines.before) {
            if (text.len == lines.before) {
                alc.free(text);
                _ = nodes.pop();
            } else {
                last.* = .{ .text = try alc.dupe(u8, text[0 .. text.len - lines.before]) };
                alc.free(text);
            }
        }
    }
    try nodes.append(alc, node);
    pos.* += lines.after;
}

pub fn trimWhitespace(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < s.len and s[start] == ' ') start += 1;
    while (end > start and s[end - 1] == ' ') end -= 1;
    return s[start..end];
}

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

// Recognizes `name("literal", "literal")` — an identifier immediately
// followed by '(', ending in ')' as the trimmed expression's last byte, with
// comma-separated string-literal arguments only. Returns null (not an error)
// for anything else — including malformed/partial call-like text — so the
// caller falls back to the existing variable-interpolation path unchanged.
fn tryParseCall(alc: std.mem.Allocator, expr: []const u8) !?Node {
    if (expr.len == 0 or !isIdentStart(expr[0])) return null;

    var i: usize = 1;
    while (i < expr.len and isIdentChar(expr[i])) : (i += 1) {}
    if (i >= expr.len or expr[i] != '(') return null;
    if (expr[expr.len - 1] != ')') return null;

    const name = expr[0..i];
    const args_text = trimWhitespace(expr[i + 1 .. expr.len - 1]);

    var args: std.ArrayList([]const u8) = .empty;
    var ok = true;

    if (args_text.len > 0) {
        var it = std.mem.splitScalar(u8, args_text, ',');
        while (it.next()) |raw_arg| {
            const arg = trimWhitespace(raw_arg);
            if (arg.len < 2 or arg[0] != '"' or arg[arg.len - 1] != '"') {
                ok = false;
                break;
            }
            try args.append(alc, try alc.dupe(u8, arg[1 .. arg.len - 1]));
        }
    }

    if (!ok) {
        for (args.items) |a| alc.free(a);
        args.deinit(alc);
        return null;
    }

    return Node{ .call = .{
        .name = try alc.dupe(u8, name),
        .args = try args.toOwnedSlice(alc),
    } };
}

/// Index just past the "-->" closing the HTML comment that starts at `start`
/// (which must point at "<!--"), or `str.len` when it is never closed —
/// browsers also treat an unterminated comment as running to the end.
pub fn commentEnd(str: []const u8, start: usize) usize {
    const body = start + "<!--".len;
    if (body > str.len) return str.len;
    const close = std.mem.indexOfPos(u8, str, body, "-->") orelse return str.len;
    return close + "-->".len;
}

/// Given `start` just past a block's opening '{', returns the index of the
/// matching '}' or null. HTML comments are skipped, so braces inside
/// `<!-- ... -->` don't unbalance if/for bodies.
fn findBlockEnd(str: []const u8, start: usize) ?usize {
    var i = start;
    var depth: usize = 1;
    while (i < str.len) {
        if (std.mem.startsWith(u8, str[i..], "<!--")) {
            i = commentEnd(str, i);
            continue;
        }
        switch (str[i]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
        i += 1;
    }
    return null;
}

pub const Parser = struct {
    alc: std.mem.Allocator,
    template: []const u8,
    pos: usize,
    // Set while scanning a <script>/<style> opening tag whose closing '>'
    // hasn't been reached yet, or while skipping its raw body verbatim.
    // Lives on the Parser (not a parseText-local) because parseText may
    // `break` mid-attribute-scan to hand off an interpolation found inside
    // the opening tag's attributes — a later parseText call must remember
    // it's still inside that tag to correctly skip the body afterward.
    raw_skip_close: ?[]const u8 = null,
    /// The template's name in the log line of a syntax error, when known.
    name: ?[]const u8 = null,
    /// Log a syntax error with its line and the fix (spider check reports
    /// it itself and turns this off).
    log_failure: bool = true,
    /// Whether a position is inside a JavaScript attribute, read once
    /// along the template.
    js_scan: JsAttributeScan = .{},

    /// The last line break of `template` is not output: it is the one an
    /// editor ends every file with, and a component would leave it as a
    /// blank line where it is called.
    pub fn init(alc: std.mem.Allocator, template: []const u8) Parser {
        return Parser{ .alc = alc, .template = withoutLastLineBreak(template), .pos = 0 };
    }

    pub const Parsed = struct { nodes: []Node, layout: ?[]const u8, inline_components: std.StringHashMapUnmanaged([]const u8) };

    /// Parses the whole template. On a syntax error, `failure()` says where
    /// and why, and the error is logged (unless `log_failure` is off).
    pub fn parse(p: *Parser) !Parsed {
        last_kind = null;
        return p.parseAll() catch |err| {
            if (p.log_failure) logFailure(p.template, p.name);
            return err;
        };
    }

    fn parseAll(p: *Parser) !Parsed {
        var nodes: std.ArrayList(Node) = .empty;
        errdefer nodes.deinit(p.alc);

        var inline_components = std.StringHashMapUnmanaged([]const u8){};
        errdefer {
            var iter = inline_components.iterator();
            while (iter.next()) |entry| {
                p.alc.free(entry.key_ptr.*);
                p.alc.free(entry.value_ptr.*);
            }
            inline_components.deinit(p.alc);
        }

        var layout_name: ?[]const u8 = null;

        // A component's `-- props: ...` line (render/props_decl.zig) is a
        // declaration, not markup: checked here, then skipped.
        if (props_decl.headerLine(p.template) != null) {
            var buf: [16 * 1024]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            _ = props_decl.parse(fba.allocator(), p.template) catch return fail(.props_header, props_decl.headerLine(p.template).?);
            p.pos = props_decl.bodyStart(p.template);
        }

        if (std.mem.startsWith(u8, p.template[p.pos..], "extends ")) {
            p.pos += 8;

            if (p.pos < p.template.len and p.template[p.pos] == '"') {
                p.pos += 1;
                const name_start = p.pos;
                while (p.pos < p.template.len and p.template[p.pos] != '"') p.pos += 1;
                if (p.pos < p.template.len) {
                    layout_name = try p.alc.dupe(u8, p.template[name_start..p.pos]);
                    p.pos += 1;
                }
            }

            while (p.pos < p.template.len and p.template[p.pos] != '\n') p.pos += 1;
            if (p.pos < p.template.len) p.pos += 1;
        }

        while (p.pos < p.template.len) {
            const rest = p.template[p.pos..];
            const block = std.mem.startsWith(u8, rest, "if (") or std.mem.startsWith(u8, rest, "for (");
            const in_js = block and p.js_scan.at(p.template, p.pos);
            if (!in_js and std.mem.startsWith(u8, p.template[p.pos..], "if (")) {
                const start = p.pos;
                const node = try p.parseIf();
                try appendBlock(p.alc, &nodes, p.template, start, &p.pos, node);
            } else if (!in_js and std.mem.startsWith(u8, p.template[p.pos..], "for (")) {
                const start = p.pos;
                const node = try p.parseFor();
                try appendBlock(p.alc, &nodes, p.template, start, &p.pos, node);
            } else if (opensInterpolation(&p.js_scan, p.template, p.pos)) {
                const node = try p.parseInterpolation();
                try nodes.append(p.alc, node);
            } else if (p.template[p.pos] == '<' and p.pos + 1 < p.template.len and isUpperCase(p.template[p.pos + 1])) {
                const node = try p.parseComponent();
                try nodes.append(p.alc, node);
            } else {
                const node = try p.parseText();
                try nodes.append(p.alc, node);
            }
        }

        return .{ .nodes = try nodes.toOwnedSlice(p.alc), .layout = layout_name, .inline_components = inline_components };
    }

    fn parseComponent(p: *Parser) !Node {
        return component_tag.parse(p.alc, p.template, &p.pos);
    }

    fn parseIf(p: *Parser) !Node {
        return parseIfNode(p.alc, p.template, &p.pos);
    }

    fn parseFor(p: *Parser) !Node {
        const at = p.template[p.pos..];
        p.pos += 5;

        const iter_start = p.pos;
        var paren_depth: usize = 0;
        while (p.pos < p.template.len) {
            if (p.template[p.pos] == '(') paren_depth += 1;
            if (p.template[p.pos] == ')' and paren_depth == 0) break;
            if (p.template[p.pos] == ')') paren_depth -= 1;
            p.pos += 1;
        }
        if (p.pos >= p.template.len) return fail(.unclosed_paren, at);
        const iterable = try p.alc.dupe(u8, p.template[iter_start..p.pos]);
        p.pos += 1;

        while (p.pos < p.template.len and p.template[p.pos] == ' ') p.pos += 1;

        if (p.pos >= p.template.len or p.template[p.pos] != '|') return fail(.expected_capture, at);
        p.pos += 1;
        const cap_start = p.pos;
        while (p.pos < p.template.len and p.template[p.pos] != '|') p.pos += 1;
        if (p.pos >= p.template.len) return fail(.unclosed_capture, at);
        const capture = try p.alc.dupe(u8, p.template[cap_start..p.pos]);
        p.pos += 1;

        while (p.pos < p.template.len and p.template[p.pos] == ' ') p.pos += 1;

        if (p.pos >= p.template.len or p.template[p.pos] != '{') return fail(.for_brace, at);
        p.pos += 1;

        const body_start = p.pos;
        p.pos = findBlockEnd(p.template, body_start) orelse return fail(.unclosed_block, at);

        const body_str = blockBody(p.template[body_start..p.pos]);
        p.pos += 1;

        const body = try parseTextNodes(p.alc, body_str);

        return Node{ .for_node = .{ .iterable = iterable, .capture = capture, .body = body } };
    }

    fn parseInterpolation(p: *Parser) !Node {
        const at = p.template[p.pos..];
        p.pos += 2;

        const expr_start = p.pos;
        var depth: usize = 0;
        while (p.pos < p.template.len) {
            if (p.template[p.pos] == '{') {
                depth += 1;
                p.pos += 1;
            } else if (std.mem.startsWith(u8, p.template[p.pos..], " }")) {
                if (depth == 0) break;
                depth -= 1;
                p.pos += 2;
            } else {
                p.pos += 1;
            }
        }
        if (p.pos >= p.template.len) return fail(.unclosed_interpolation, at);
        const expr_raw = p.template[expr_start..p.pos];
        p.pos += 2;

        return exprNode(p.alc, expr_raw);
    }

    fn parseText(p: *Parser) !Node {
        const start = p.pos;
        while (p.pos < p.template.len) {
            // <script>/<style> bodies are raw — never template-processed,
            // since real JS/CSS commonly contains literal '{'/'}'. The
            // OPENING tag's own attributes are not part of that body, so
            // they still go through the normal scan below (this is what
            // lets something like <script src='{ asset_url(...) }'> work).
            if (p.raw_skip_close) |close_tag| {
                if (p.template[p.pos] == '>') {
                    p.pos += 1;
                    while (p.pos < p.template.len) {
                        if (std.mem.startsWith(u8, p.template[p.pos..], close_tag)) {
                            p.pos += close_tag.len;
                            break;
                        }
                        p.pos += 1;
                    }
                    p.raw_skip_close = null;
                    continue;
                }
            } else if (std.mem.startsWith(u8, p.template[p.pos..], "<!--")) {
                // Verbatim, never template-processed (see parseTextNodes).
                if (p.pos > start) break;
                p.pos = commentEnd(p.template, p.pos);
                return Node{ .text = try p.alc.dupe(u8, p.template[start..p.pos]) };
            } else if (std.mem.startsWith(u8, p.template[p.pos..], "<script")) {
                p.raw_skip_close = "</script>";
            } else if (std.mem.startsWith(u8, p.template[p.pos..], "<style")) {
                p.raw_skip_close = "</style>";
            }
            if (std.mem.startsWith(u8, p.template[p.pos..], "{{")) {
                if (p.pos > start) break;
                p.pos += 2;
                const raw_start = p.pos;
                while (p.pos < p.template.len) {
                    if (std.mem.startsWith(u8, p.template[p.pos..], "}}")) break;
                    p.pos += 1;
                }
                const raw = p.template[raw_start..p.pos];
                if (p.pos < p.template.len) p.pos += 2;
                const literal = try p.alc.alloc(u8, 1 + raw.len + 1);
                @memcpy(literal[0..1], "{");
                @memcpy(literal[1..][0..raw.len], raw);
                @memcpy(literal[1 + raw.len ..][0..1], "}");
                return Node{ .text = literal };
            }
            const remaining = p.template[p.pos..];
            if ((std.mem.startsWith(u8, remaining, "if (") or std.mem.startsWith(u8, remaining, "for (")) and
                !p.js_scan.at(p.template, p.pos)) break;
            if (opensInterpolation(&p.js_scan, p.template, p.pos)) break;
            if (p.template[p.pos] == '<' and p.pos + 1 < p.template.len and isUpperCase(p.template[p.pos + 1])) break;
            p.pos += 1;
        }
        const text = try p.alc.dupe(u8, p.template[start..p.pos]);
        return Node{ .text = text };
    }
};

/// Whether a position is inside the quoted value of an attribute that
/// holds JavaScript: `on…` (onclick), `hx-on…`, `@event`, Alpine's `x-…`
/// and `:bind`. There `if (` and `for (` are the script's, not the
/// template's: `hx-on::after-request="if (event.detail.successful) { … }"`
/// used to lose its code. `{ expr }` is still a template interpolation
/// there. In any other attribute (`class="step if (current) { active }"`)
/// and in text, `if` / `for` are the template's, as always.
///
/// A parser asks at every step, walking forward: each answer resumes the
/// scan where the last one stopped, so a template is read once, not once
/// per question (that made parsing quadratic). A position before the last
/// one starts over from the beginning. `{ … }` and `{{ … }}` are skipped,
/// so the quotes inside an interpolation are not taken for the attribute's.
pub const JsAttributeScan = struct {
    str: []const u8 = "",
    /// The next character to read.
    i: usize = 0,
    /// The first position the state below answers for: the start of the
    /// interpolation the scan just skipped, else `i`.
    valid_from: usize = 0,
    /// Where an interpolation that is never closed starts: past it, false.
    unclosed_at: ?usize = null,
    in_tag: bool = false,
    quote: u8 = 0,
    js: bool = false,

    pub fn at(scan: *JsAttributeScan, str: []const u8, pos: usize) bool {
        if (str.ptr != scan.str.ptr or str.len != scan.str.len or pos < scan.valid_from) scan.* = .{ .str = str };
        if (scan.unclosed_at) |unclosed| if (pos > unclosed) return false;
        while (scan.i < pos and scan.i < str.len) {
            const rest = str[scan.i..];
            const close_text: ?[]const u8 = if (std.mem.startsWith(u8, rest, "{{")) "}}" else if (std.mem.startsWith(u8, rest, "{ ")) " }" else null;
            if (close_text) |close_with| {
                const close = std.mem.indexOfPos(u8, str, scan.i + 2, close_with) orelse {
                    scan.unclosed_at = scan.i;
                    return false;
                };
                scan.valid_from = scan.i;
                scan.i = close + 2;
                continue;
            }
            scan.step(str[scan.i]);
            scan.i += 1;
            scan.valid_from = scan.i;
        }
        return scan.quote != 0 and scan.js;
    }

    fn step(scan: *JsAttributeScan, ch: u8) void {
        const str = scan.str;
        const i = scan.i;
        if (scan.quote != 0) {
            if (ch == scan.quote) {
                scan.quote = 0;
                scan.js = false;
            }
        } else if (!scan.in_tag) {
            if (ch == '<' and i + 1 < str.len and std.ascii.isAlphabetic(str[i + 1])) scan.in_tag = true;
        } else if (ch == '>') {
            scan.in_tag = false;
        } else if (ch == '"' or ch == '\'') {
            scan.quote = ch;
            scan.js = isJsAttributeName(attributeNameBefore(str, i));
        }
    }
};

/// The attribute name before the `=` that precedes the quote at `quote_at`.
fn attributeNameBefore(str: []const u8, quote_at: usize) []const u8 {
    var j = quote_at;
    while (j > 0 and str[j - 1] == ' ') j -= 1;
    if (j == 0 or str[j - 1] != '=') return "";
    j -= 1;
    while (j > 0 and str[j - 1] == ' ') j -= 1;
    const end = j;
    while (j > 0) : (j -= 1) {
        const c = str[j - 1];
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '@' or c == '.')) break;
    }
    return str[j..end];
}

/// `{ ` at `pos` starts a template interpolation. Inside a JavaScript
/// attribute only a plain one does (`{ id }`, `{ user.name }`,
/// `{ title ?? "x" }`); any other `{ ... }` there is the script's own block
/// (`if (open) { open = false }`) and stays text.
fn opensInterpolation(scan: *JsAttributeScan, str: []const u8, pos: usize) bool {
    if (!std.mem.startsWith(u8, str[pos..], "{ ")) return false;
    if (!scan.at(str, pos)) return true;
    const close = std.mem.indexOfPos(u8, str, pos + 2, " }") orelse return false;
    return isPlainExpr(str[pos + 2 .. close]);
}

/// A name or a path (`a`, `a.b`, `a[0].b`), with an optional `?? "default"`.
pub fn isPlainExpr(expr_raw: []const u8) bool {
    var expr = std.mem.trim(u8, expr_raw, " ");
    if (std.mem.indexOf(u8, expr, " ?? ")) |i| {
        const def = std.mem.trim(u8, expr[i + 4 ..], " ");
        if (def.len < 2 or def[0] != '"' or def[def.len - 1] != '"') return false;
        expr = expr[0..i];
    }
    if (expr.len == 0 or !(std.ascii.isAlphabetic(expr[0]) or expr[0] == '_')) return false;
    for (expr) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '[' or c == ']')) return false;
    }
    return true;
}

pub fn isJsAttributeName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '@' or name[0] == ':') return true;
    if (std.mem.startsWith(u8, name, "x-") or std.mem.startsWith(u8, name, "hx-on")) return true;
    return name.len > 2 and std.ascii.startsWithIgnoreCase(name, "on");
}

pub fn skipWhitespace(template: []const u8, pos: *usize) void {
    while (pos.* < template.len and (template[pos.*] == ' ' or template[pos.*] == '\n' or template[pos.*] == '\r' or template[pos.*] == '\t')) pos.* += 1;
}

// Parses one complete if/else-if*/else? chain from str[pos.*..].
// On entry pos.* points at "if (". On return pos.* is past the chain.
// Handles arbitrary-depth else if chains via recursion.
pub const ParseError = error{ BadComponentTag, UnclosedParen, ExpectedBrace, UnclosedBrace, UnclosedInterpolation, UnclosedCapture, ExpectedCapture, InvalidPropsHeader, BadTranslateCall } || std.mem.Allocator.Error;

pub fn parseIfNode(alc: std.mem.Allocator, str: []const u8, pos: *usize) ParseError!Node {
    const at = str[pos.*..];
    pos.* += 4; // skip "if ("

    const cond_start = pos.*;
    var paren_depth: usize = 0;
    while (pos.* < str.len) {
        if (str[pos.*] == '(') paren_depth += 1;
        if (str[pos.*] == ')' and paren_depth == 0) break;
        if (str[pos.*] == ')') paren_depth -= 1;
        pos.* += 1;
    }
    if (pos.* >= str.len) return fail(.unclosed_paren, at);
    const condition = try alc.dupe(u8, str[cond_start..pos.*]);
    pos.* += 1; // skip ')'

    while (pos.* < str.len and str[pos.*] == ' ') pos.* += 1;
    if (pos.* >= str.len or str[pos.*] != '{') return fail(.if_brace, at);
    pos.* += 1; // skip '{'

    const then_start = pos.*;
    pos.* = findBlockEnd(str, then_start) orelse return fail(.unclosed_block, at);
    const then_body = try parseTextNodes(alc, blockBody(str[then_start..pos.*]));
    pos.* += 1; // skip '}'

    // Up to an `else`, if one follows; what follows otherwise is the caller's.
    var else_body: ?[]Node = null;
    const after_then = pos.*;
    while (pos.* < str.len and (str[pos.*] == ' ' or str[pos.*] == '\t' or str[pos.*] == '\n' or str[pos.*] == '\r')) pos.* += 1;

    if (pos.* + 9 <= str.len and std.mem.eql(u8, str[pos.* .. pos.* + 9], "else if (")) {
        pos.* += 5; // skip "else " to land on "if ("
        const nested = try parseIfNode(alc, str, pos);
        var nested_nodes = try alc.alloc(Node, 1);
        nested_nodes[0] = nested;
        else_body = nested_nodes;
    } else if (pos.* + 6 <= str.len and std.mem.eql(u8, str[pos.* .. pos.* + 6], "else {")) {
        const else_at = str[pos.*..];
        pos.* += 6; // skip "else {"
        const else_start = pos.*;
        pos.* = findBlockEnd(str, else_start) orelse return fail(.unclosed_block, else_at);
        const else_str = blockBody(str[else_start..pos.*]);
        pos.* += 1; // skip '}'
        else_body = try parseTextNodes(alc, else_str);
    } else {
        pos.* = after_then;
    }

    return Node{ .if_node = .{ .condition = condition, .then_body = then_body, .else_body = else_body } };
}

/// The node for what a `{ ... }` holds, at the top of a template and in the
/// body of an `if` or a `for` alike (the body of a `for` once ignored the
/// `{ word if (cond) }` sugar, so a loop variable never set it).
pub fn exprNode(alc: std.mem.Allocator, expr_raw: []const u8) ParseError!Node {
    const trimmed_expr = trimWhitespace(expr_raw);
    // `{ disabled if (locked) }` / `{ "ui-btn-active" if (tab == "home") }`:
    // the word or string only when the condition holds — boolean
    // attributes and conditional classes (`disabled="{ x }"` would print
    // "false" and stay disabled). Sugar for `if (cond) { "text" }`.
    if (suffixIf(trimmed_expr)) |s| {
        const synthesized = try std.fmt.allocPrint(alc, "if ({s}) {{ \"{s}\" }}", .{ s.cond, s.text });
        defer alc.free(synthesized);
        var sub_pos: usize = 0;
        return parseIfNode(alc, synthesized, &sub_pos);
    }
    // If the expression is an if/else block, parse and return it directly.
    if (std.mem.startsWith(u8, trimmed_expr, "if (")) {
        // `{ if (cond) "x" }`: no braces around the body, a form Spider
        // never had (inside a for it once printed nothing, silently).
        if (closeParen(trimmed_expr, 4)) |close| {
            const rest = std.mem.trimStart(u8, trimmed_expr[close + 1 ..], " \t\r\n");
            if (rest.len == 0 or rest[0] != '{') return fail(.inline_if, trimmed_expr);
        }
        var sub_pos: usize = 0;
        return parseIfNode(alc, trimmed_expr, &sub_pos);
    }

    const translation = translate_call.parse(alc, trimmed_expr) catch |err| switch (err) {
        error.BadTranslateCall => return fail(.translate_call, trimmed_expr),
        else => |e| return e,
    };
    if (translation) |node| return node;

    if (try tryParseCall(alc, trimmed_expr)) |call_node| {
        return call_node;
    }

    if (std.mem.indexOf(u8, expr_raw, " ?? ")) |idx| {
        const expr = trimWhitespace(expr_raw[0..idx]);
        const default_raw = trimWhitespace(expr_raw[idx + 4 ..]);
        const default_val = if (default_raw.len >= 2 and default_raw[0] == '"' and default_raw[default_raw.len - 1] == '"')
            default_raw[1 .. default_raw.len - 1]
        else
            default_raw;
        return Node{ .interpolation_with_default = .{
            .expr = try alc.dupe(u8, expr),
            .default = try alc.dupe(u8, default_val),
        } };
    }

    return Node{ .interpolation = try alc.dupe(u8, expr_raw) };
}

pub fn parseTextNodes(alc: std.mem.Allocator, str: []const u8) ParseError![]Node {
    // FIX: If the entire content is a quoted string literal, emit it as plain text without quotes.
    const trimmed = trimWhitespace(str);
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        const inner = trimmed[1 .. trimmed.len - 1];
        var nodes: std.ArrayList(Node) = .empty;
        try nodes.append(alc, Node{ .text = try alc.dupe(u8, inner) });
        return nodes.toOwnedSlice(alc);
    }

    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(alc);

    var pos: usize = 0;
    var js_scan: JsAttributeScan = .{};
    // Same rationale as Parser.raw_skip_close (see parseText): <script>/
    // <style> bodies are raw, but their opening tag's own attributes still
    // go through normal interpolation handling. This is a plain local var
    // (not a struct field) because parseTextNodes processes its whole
    // input in one call, unlike the top-level Parser loop.
    var raw_skip_close: ?[]const u8 = null;
    while (pos < str.len) {
        if (raw_skip_close) |close_tag| {
            if (str[pos] == '>') {
                const skip_start = pos;
                pos += 1;
                while (pos < str.len) {
                    if (std.mem.startsWith(u8, str[pos..], close_tag)) {
                        pos += close_tag.len;
                        break;
                    }
                    pos += 1;
                }
                try nodes.append(alc, Node{ .text = try alc.dupe(u8, str[skip_start..pos]) });
                raw_skip_close = null;
                continue;
            }
        }
        const remaining = str[pos..];
        // HTML comments are emitted verbatim and never template-processed:
        // a component tag mentioned in a comment must not become a real
        // include (a component documenting itself recursed forever).
        if (raw_skip_close == null and std.mem.startsWith(u8, remaining, "<!--")) {
            const end = commentEnd(str, pos);
            try nodes.append(alc, Node{ .text = try alc.dupe(u8, str[pos..end]) });
            pos = end;
            continue;
        }
        if (std.mem.startsWith(u8, remaining, "{{")) {
            pos += 2;
            const raw_start = pos;
            while (pos < str.len) {
                if (std.mem.startsWith(u8, str[pos..], "}}")) break;
                pos += 1;
            }
            const raw = str[raw_start..pos];
            if (pos < str.len) pos += 2;
            const literal = try alc.alloc(u8, 1 + raw.len + 1);
            @memcpy(literal[0..1], "{");
            @memcpy(literal[1..][0..raw.len], raw);
            @memcpy(literal[1 + raw.len ..][0..1], "}");
            try nodes.append(alc, Node{ .text = literal });
            continue;
        }
        if (opensInterpolation(&js_scan, str, pos)) {
            pos += 2;
            const expr_start = pos;
            while (pos < str.len) {
                if (std.mem.startsWith(u8, str[pos..], " }")) break;
                pos += 1;
            }
            if (pos >= str.len) return fail(.unclosed_interpolation, remaining);
            const expr_raw = str[expr_start..pos];
            pos += 2;
            try nodes.append(alc, try exprNode(alc, expr_raw));
        } else if (std.mem.startsWith(u8, remaining, "{ slot }")) {
            try nodes.append(alc, Node{ .interpolation = try alc.dupe(u8, "slot") });
            pos += "{ slot }".len;
        } else if (std.mem.startsWith(u8, remaining, "if (") and !js_scan.at(str, pos)) {
            const start = pos;
            const node = try parseIfNode(alc, str, &pos);
            try appendBlock(alc, &nodes, str, start, &pos, node);
        } else if (std.mem.startsWith(u8, remaining, "for (") and !js_scan.at(str, pos)) {
            const start = pos;
            const at = remaining;
            pos += 5;
            const iter_start = pos;
            var paren_depth: usize = 0;
            while (pos < str.len) {
                if (str[pos] == '(') paren_depth += 1;
                if (str[pos] == ')' and paren_depth == 0) break;
                if (str[pos] == ')') paren_depth -= 1;
                pos += 1;
            }
            if (pos >= str.len) return fail(.unclosed_paren, at);
            const iterable = try alc.dupe(u8, str[iter_start..pos]);
            pos += 1;
            while (pos < str.len and str[pos] == ' ') pos += 1;
            if (pos >= str.len or str[pos] != '|') return fail(.expected_capture, at);
            pos += 1;
            const cap_start = pos;
            while (pos < str.len and str[pos] != '|') pos += 1;
            if (pos >= str.len) return fail(.unclosed_capture, at);
            const capture = try alc.dupe(u8, str[cap_start..pos]);
            pos += 1;
            while (pos < str.len and str[pos] == ' ') pos += 1;
            if (pos >= str.len or str[pos] != '{') return fail(.for_brace, at);
            pos += 1;
            const body_start = pos;
            pos = findBlockEnd(str, body_start) orelse return fail(.unclosed_block, at);
            // A body on one line is kept as written here (unlike at the top).
            const raw_body = str[body_start..pos];
            const body_str = if (std.mem.indexOfScalar(u8, raw_body, '\n') != null) blockBody(raw_body) else raw_body;
            pos += 1;
            const body = try parseTextNodes(alc, body_str);
            try appendBlock(alc, &nodes, str, start, &pos, Node{ .for_node = .{ .iterable = iterable, .capture = capture, .body = body } });
        } else if (pos < str.len and str[pos] == '<' and pos + 1 < str.len and isUpperCase(str[pos + 1])) {
            const node = try component_tag.parse(alc, str, &pos);
            try nodes.append(alc, node);
        } else {
            const start = pos;
            if (raw_skip_close == null) {
                if (std.mem.startsWith(u8, remaining, "<script")) {
                    raw_skip_close = "</script>";
                } else if (std.mem.startsWith(u8, remaining, "<style")) {
                    raw_skip_close = "</style>";
                }
            }
            while (pos < str.len) {
                const r = str[pos..];
                if (raw_skip_close != null and str[pos] == '>') break;
                // Stop right before a <script>/<style> that isn't at the start
                // of this chunk, so the next chunk begins at the tag and the
                // raw-body detection above actually sees it. Without this, text
                // like "\n  <script>...{ x }...</script>" scanned straight past
                // the tag and the JS body got interpolated.
                if (pos > start and raw_skip_close == null and
                    (std.mem.startsWith(u8, r, "<script") or std.mem.startsWith(u8, r, "<style") or
                        std.mem.startsWith(u8, r, "<!--"))) break;
                if (std.mem.startsWith(u8, r, "{{")) break;
                if (opensInterpolation(&js_scan, str, pos)) break;
                if (std.mem.startsWith(u8, r, "{ slot }")) break;
                if ((std.mem.startsWith(u8, r, "if (") or std.mem.startsWith(u8, r, "for (")) and
                    !js_scan.at(str, pos)) break;
                if (pos < str.len and str[pos] == '<' and pos + 1 < str.len and isUpperCase(str[pos + 1])) break;
                pos += 1;
            }
            if (pos > start) {
                const text = try alc.dupe(u8, str[start..pos]);
                try nodes.append(alc, Node{ .text = text });
            }
        }
    }

    return nodes.toOwnedSlice(alc);
}

/// `NAME if (COND)` or `"TEXT" if (COND)` -> .{ text, cond }. NAME is an
/// attribute-like word (letters, digits, - _ : @ .); TEXT has no quotes.
fn suffixIf(expr: []const u8) ?struct { text: []const u8, cond: []const u8 } {
    const marker = " if (";
    const at = std.mem.indexOf(u8, expr, marker) orelse return null;
    if (expr.len == 0 or expr[expr.len - 1] != ')') return null;
    const head = expr[0..at];
    const cond = expr[at + marker.len .. expr.len - 1];
    if (cond.len == 0) return null;
    if (head.len >= 2 and head[0] == '"' and head[head.len - 1] == '"') {
        const text = head[1 .. head.len - 1];
        if (std.mem.indexOfScalar(u8, text, '"') != null) return null;
        return .{ .text = text, .cond = cond };
    }
    if (head.len == 0) return null;
    for (head) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == ':' or ch == '@' or ch == '.')) return null;
    }
    return .{ .text = head, .cond = cond };
}

// ── Syntax errors: where, what, and the form that works ─────────────────

/// What a syntax error was, for its message.
pub const Kind = enum {
    component_tag,
    inline_if,
    if_brace,
    for_brace,
    unclosed_block,
    unclosed_interpolation,
    unclosed_paren,
    expected_capture,
    unclosed_capture,
    props_header,
    translate_call,
};

// The last syntax error on this thread: what, and the text from where the
// construct starts (a slice of the source being parsed). Set just before
// the error is returned, read right after by failure(): parsing never
// yields, so nothing else runs on this thread in between.
threadlocal var last_kind: ?Kind = null;
threadlocal var last_at: []const u8 = "";

pub fn fail(kind: Kind, at: []const u8) ParseError {
    last_kind = kind;
    last_at = at;
    return switch (kind) {
        .component_tag => error.BadComponentTag,
        .inline_if, .if_brace, .for_brace => error.ExpectedBrace,
        .unclosed_block => error.UnclosedBrace,
        .unclosed_interpolation => error.UnclosedInterpolation,
        .unclosed_paren => error.UnclosedParen,
        .expected_capture => error.ExpectedCapture,
        .unclosed_capture => error.UnclosedCapture,
        .props_header => error.InvalidPropsHeader,
        .translate_call => error.BadTranslateCall,
    };
}

/// The index of the `)` closing the `(` just before `from`, or null.
pub fn closeParen(str: []const u8, from: usize) ?usize {
    var depth: usize = 0;
    var i = from;
    while (i < str.len) : (i += 1) {
        switch (str[i]) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return i;
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// A syntax error explained: `line` in the source (1-based; 0 when the
/// failing text is not in it), the text that failed, what is wrong, and
/// the form that works.
pub const Failure = struct {
    line: usize,
    snippet: []const u8,
    message: []const u8,
    fix: []const u8,
};

/// Explains the syntax error of the last `Parser.parse` of `source` on
/// this thread, or null when that parse succeeded (or failed only for
/// memory). Strings are allocated with `alc` or point into `source`.
pub fn failure(alc: std.mem.Allocator, source: []const u8) !?Failure {
    const kind = last_kind orelse return null;
    const src_start = @intFromPtr(source.ptr);
    const at_start = @intFromPtr(last_at.ptr);
    // Text the parser built itself (the `{ x if (c) }` sugar) is not in
    // the source: no line and no snippet, but still what is wrong.
    const in_source = at_start >= src_start and at_start + last_at.len <= src_start + source.len;
    const offset = at_start -% src_start;
    const line = if (in_source) 1 + std.mem.count(u8, source[0..offset], "\n") else 0;
    const rest = if (in_source) restOfLine(source[offset..]) else "";
    return switch (kind) {
        .component_tag => .{ .line = line, .snippet = rest, .message = "this component call is not closed, or has something that is not `name=\"value\"`", .fix = "<Name prop=\"text\" other=\"{ value }\" flag />  (an `if` goes around the call, or inside a value)" },
        .inline_if => .{
            .line = line,
            .snippet = if (in_source) try std.fmt.allocPrint(alc, "{{ {s} }}", .{last_at}) else "",
            .message = "an `if` inside { } needs its body in braces",
            .fix = if (in_source) try inlineIfFix(alc, last_at) else "{ \"text\" if (cond) }, or if (cond) { ... } else { ... }",
        },
        .if_brace => .{ .line = line, .snippet = rest, .message = "`if (...)` needs its body in braces right after the condition", .fix = "if (cond) { ... } else { ... }" },
        .for_brace => .{ .line = line, .snippet = rest, .message = "`for (...) |item|` needs its body in braces", .fix = "for (items) |item| { ... }" },
        .unclosed_block => .{ .line = line, .snippet = rest, .message = "the `{` of this block is never closed", .fix = "close the block with `}`" },
        .unclosed_interpolation => .{ .line = line, .snippet = rest, .message = "`{ ` is never closed with ` }`", .fix = "close it with ` }` (a space, then the brace); to print braces, write {{ ... }}" },
        .unclosed_paren => .{ .line = line, .snippet = rest, .message = "the `(` of this `if` or `for` is never closed", .fix = "close the condition with `)`" },
        .expected_capture => .{ .line = line, .snippet = rest, .message = "`for (...)` needs a name for each item", .fix = "for (items) |item| { ... }" },
        .unclosed_capture => .{ .line = line, .snippet = rest, .message = "the item name of this `for` is not closed with `|`", .fix = "for (items) |item| { ... }" },
        .translate_call => .{
            .line = line,
            .snippet = if (in_source) try std.fmt.allocPrint(alc, "{{ {s} }}", .{last_at}) else "",
            .message = "this translation is not `t(\"key\")` with `name: value` after it",
            .fix = "{ t(\"nav.home\") }, { t(\"hello\", name: user.name) }, { t(\"items\", count: posts.len) }  (a value is a name, \"text\" or a number)",
        },
        .props_header => .{ .line = line, .snippet = rest, .message = "this `-- props:` line does not declare props the way Spider reads them", .fix = "-- props: name!, title, year: int, done: bool = false, size = \"md\"  (`!` required; types string, int, bool or a list of values, `small|large`; a default must fit its type; `...attrs` at the end takes extra attributes)" },
    };
}

/// The text up to the end of its line, at most 120 bytes.
fn restOfLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    return std.mem.trimEnd(u8, text[0..@min(end, 120)], " \t");
}

/// The form that works for `if (COND) BODY` written inside `{ }`:
/// `"x"` -> `{ "x" if (COND) }`; `"a" else "b"` -> the if/else block.
fn inlineIfFix(alc: std.mem.Allocator, expr: []const u8) ![]const u8 {
    const close = closeParen(expr, 4) orelse return "if (cond) { ... } else { ... }";
    const cond = expr[4..close];
    const body = std.mem.trim(u8, expr[close + 1 ..], " \t\r\n");
    if (quoted(body)) |text| {
        return std.fmt.allocPrint(alc, "{{ \"{s}\" if ({s}) }} (a class or an attribute), or if ({s}) {{ ... }}", .{ text, cond, cond });
    }
    if (std.mem.indexOf(u8, body, " else ")) |e| {
        if (quoted(std.mem.trim(u8, body[0..e], " "))) |a| {
            if (quoted(std.mem.trim(u8, body[e + " else ".len ..], " "))) |b| {
                return std.fmt.allocPrint(alc, "if ({s}) {{ {s} }} else {{ {s} }}", .{ cond, a, b });
            }
        }
    }
    return std.fmt.allocPrint(alc, "if ({s}) {{ ... }} else {{ ... }}", .{cond});
}

/// The text of a `"..."` literal with no quote inside, or null.
fn quoted(s: []const u8) ?[]const u8 {
    if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') return null;
    const inner = s[1 .. s.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '"') != null) return null;
    return inner;
}

/// Logs the last syntax error of `source`, with `name` when known:
/// `template "posts/index", line 5: { ... }: what is wrong` and the fix.
fn logFailure(source: []const u8, name: ?[]const u8) void {
    var buf: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const f = (failure(fba.allocator(), source) catch return) orelse return;
    // warn under `zig test`: the test runner fails any test that logs at err.
    const log = if (builtin.is_test) std.log.warn else std.log.err;
    var where_buf: [160]u8 = undefined;
    const where = if (name) |n|
        (if (f.line > 0) std.fmt.bufPrint(&where_buf, "template \"{s}\", line {d}", .{ n, f.line }) else std.fmt.bufPrint(&where_buf, "template \"{s}\"", .{n})) catch "template"
    else if (f.line > 0)
        std.fmt.bufPrint(&where_buf, "template, line {d}", .{f.line}) catch "template"
    else
        "template";
    log("{s}: {s}: {s}\n    fix: {s}", .{ where, f.snippet, f.message, f.fix });
}

test "JsAttributeScan walking forward answers as a scan from the start" {
    const sources = [_][]const u8{
        \\<form hx-on::after-request="if (event.detail.successful) { document.getElementById('m').close(); }">x</form>
        ,
        \\<a hx-on:click="if (ok) { go('{ id }') }" class="a { cls }">x { name } if (on) { <b>y</b> }</a>
        ,
        \\<p title='{ t ?? "x" }' @click="open = !open">{{ raw }} <i x-show="a > b">z</i></p>
        ,
        \\<b onclick="f('{ unclosed')">x</b> <i @click="g()">y</i>
        ,
        \\<b x-data="{ a: 1 }">{{ never closed
    };
    for (sources) |src| {
        var scan: JsAttributeScan = .{};
        for (0..src.len + 1) |pos| {
            var fresh: JsAttributeScan = .{};
            try std.testing.expectEqual(fresh.at(src, pos), scan.at(src, pos));
            try std.testing.expectEqual(scanFromStart(src, pos), scan.at(src, pos));
        }
        // Asking again further back starts over and still agrees.
        try std.testing.expectEqual(scanFromStart(src, src.len / 3), scan.at(src, src.len / 3));
    }
}

/// The scan from the start, as it was before JsAttributeScan: the reference
/// for the test above.
fn scanFromStart(str: []const u8, pos: usize) bool {
    var i: usize = 0;
    var in_tag = false;
    var quote: u8 = 0;
    var js = false;
    while (i < pos and i < str.len) {
        const rest = str[i..];
        if (std.mem.startsWith(u8, rest, "{{")) {
            const close = std.mem.indexOfPos(u8, str, i + 2, "}}") orelse return false;
            i = close + 2;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "{ ")) {
            const close = std.mem.indexOfPos(u8, str, i + 2, " }") orelse return false;
            if (close + 2 > pos) return quote != 0 and js;
            i = close + 2;
            continue;
        }
        const ch = str[i];
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
                js = false;
            }
        } else if (!in_tag) {
            if (ch == '<' and i + 1 < str.len and std.ascii.isAlphabetic(str[i + 1])) in_tag = true;
        } else if (ch == '>') {
            in_tag = false;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
            js = isJsAttributeName(attributeNameBefore(str, i));
        }
        i += 1;
    }
    return quote != 0 and js;
}
