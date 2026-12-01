//! Which htmx a project uses, 2 or 4, and what differs between them in
//! what the CLI writes and downloads. A project says which one by the
//! script its layouts load: `/js/htmx.min.js` is htmx 2, `/js/htmx4.min.js`
//! is htmx 4, inside `asset_url("...")` or not (projects made before it).
//! Nothing else records it. Keep the leading slash in the templates: a
//! `spider install` of an older CLI looks for exactly that text.
const std = @import("std");

pub const Version = enum {
    two,
    four,

    /// "2" or "4", as given to `spider new --htmx=`.
    pub fn parse(text: []const u8) ?Version {
        if (std.mem.eql(u8, text, "2")) return .two;
        if (std.mem.eql(u8, text, "4")) return .four;
        return null;
    }
};

/// What the generated layouts carry for htmx 2: the line every template of
/// the CLI is written with.
pub const script_two = "<script src=\"{ asset_url(\"/js/htmx.min.js\") }\"></script>";
pub const script_four = "<script src=\"{ asset_url(\"/js/htmx4.min.js\") }\"></script>";

/// The file names in `public/js/`, which is also how a project is read.
pub const file_two = "htmx.min.js";
pub const file_four = "htmx4.min.js";
/// htmx 4's extension for Server-Sent Events (`hx-sse:connect`): fetched
/// when a template loads it.
pub const file_four_sse = "htmx4-sse.min.js";

/// A template of the CLI that loads htmx, for a project on `version`.
pub fn layout(allocator: std.mem.Allocator, template: []const u8, version: Version) ![]u8 {
    if (version == .four) return std.mem.replaceOwned(u8, allocator, template, script_two, script_four);
    return (try withRefusedForms(allocator, template)) orelse allocator.dupe(u8, template);
}

// The one attribute of the generated views that the two versions spell
// differently: "remove the form once its request went well". htmx 4 names
// the event after:request and hands the request over as `ctx`.
const after_request_two = "hx-on::after-request=\"if(event.detail.successful) ";
const after_request_four = "hx-on::after:request=\"if(event.detail.ctx.response.status < 400) ";

/// A view template of the CLI, for a project on `version`.
pub fn view(allocator: std.mem.Allocator, template: []const u8, version: Version) ![]u8 {
    return std.mem.replaceOwned(u8, allocator, template, after_request_two, if (version == .four) after_request_four else after_request_two);
}

/// What makes htmx 2 show the answer of a refused form (422): the form again,
/// with its errors. htmx 4 does without it.
const refused_forms = "<meta name=\"htmx-config\" content='{{\"responseHandling\": [{\"code\": \"422\", \"swap\": true, \"error\": true}, " ++
    "{\"code\": \"204\", \"swap\": false}, {\"code\": \"[23]..\", \"swap\": true}, {\"code\": \"[45]..\", \"swap\": false, \"error\": true}]}}'>";

/// A template that loads htmx 2, with `refused_forms`; null when it loads no
/// htmx 2, or configures it already.
pub fn withRefusedForms(allocator: std.mem.Allocator, text: []const u8) !?[]u8 {
    const script = std.mem.indexOf(u8, text, "/js/" ++ file_two) orelse return null;
    if (std.mem.indexOf(u8, text, "htmx-config") != null) return null;
    const line = if (std.mem.lastIndexOfScalar(u8, text[0..script], '\n')) |i| i + 1 else 0;
    const indent = text[line .. line + (std.mem.indexOfNone(u8, text[line..], " \t") orelse 0)];
    return try std.mem.concat(allocator, u8, &.{ text[0..line], indent, refused_forms, "\n", text[line..] });
}

/// The version the layouts of a project load: htmx 4 when one of them
/// names its file, htmx 2 otherwise (every project made before the choice
/// existed).
pub fn ofLayouts(layouts: []const []const u8) Version {
    for (layouts) |text| {
        if (std.mem.indexOf(u8, text, "/js/" ++ file_four) != null) return .four;
    }
    return .two;
}

/// Whether some layout loads htmx 4's SSE extension.
pub fn wantsSse(layouts: []const []const u8) bool {
    for (layouts) |text| {
        if (std.mem.indexOf(u8, text, "/js/" ++ file_four_sse) != null) return true;
    }
    return false;
}

/// The templates of the project in `project_dir` that may be layouts: every
/// .html file under src/shared. The caller frees each text and the list.
pub fn readLayouts(io: std.Io, allocator: std.mem.Allocator, project_dir: std.Io.Dir) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |text| allocator.free(text);
        out.deinit(allocator);
    }
    var dir = project_dir.openDir(io, "src/shared", .{ .iterate = true }) catch return out.toOwnedSlice(allocator);
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".html")) continue;
        const text = dir.readFileAlloc(io, entry.path, allocator, .limited(1024 * 1024)) catch continue;
        try out.append(allocator, text);
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeLayouts(allocator: std.mem.Allocator, layouts: [][]const u8) void {
    for (layouts) |text| allocator.free(text);
    allocator.free(layouts);
}

/// The version of the project in `project_dir`.
pub fn ofProject(io: std.Io, allocator: std.mem.Allocator, project_dir: std.Io.Dir) Version {
    const layouts = readLayouts(io, allocator, project_dir) catch return .two;
    defer freeLayouts(allocator, layouts);
    return ofLayouts(layouts);
}

const head_tmpl = @embedFile("templates/app/Head.html.template");
const modal_tmpl = @embedFile("templates/ui/Modal.html");

test "Version.parse" {
    try std.testing.expectEqual(@as(?Version, .two), Version.parse("2"));
    try std.testing.expectEqual(@as(?Version, .four), Version.parse("4"));
    try std.testing.expectEqual(@as(?Version, null), Version.parse("3"));
    try std.testing.expectEqual(@as(?Version, null), Version.parse(""));
}

test "the layouts load the htmx the project was made with, and say which one it is" {
    const a = std.testing.allocator;
    for ([_][]const u8{head_tmpl}) |template| {
        // The templates are written for htmx 2: this is what `layout` looks for.
        try std.testing.expect(std.mem.indexOf(u8, template, script_two) != null);

        const two = try layout(a, template, .two);
        defer a.free(two);
        try std.testing.expect(std.mem.indexOf(u8, two, script_two) != null);
        try std.testing.expect(std.mem.indexOf(u8, two, "htmx-config") != null);
        try std.testing.expectEqual(Version.two, ofLayouts(&.{two}));

        const four = try layout(a, template, .four);
        defer a.free(four);
        try std.testing.expect(std.mem.indexOf(u8, four, script_four) != null);
        try std.testing.expect(std.mem.indexOf(u8, four, script_two) == null);
        try std.testing.expectEqual(Version.four, ofLayouts(&.{ two, four }));
    }
    try std.testing.expectEqual(Version.two, ofLayouts(&.{}));
    try std.testing.expect(!wantsSse(&.{script_four}));
    try std.testing.expect(wantsSse(&.{"<script src=\"/js/htmx4-sse.min.js\"></script>"}));
    try std.testing.expect(wantsSse(&.{"<script src=\"{ asset_url(\"/js/htmx4-sse.min.js\") }\"></script>"}));
    // Projects made before asset_url load the file directly.
    try std.testing.expectEqual(Version.four, ofLayouts(&.{"<script src=\"/js/htmx4.min.js\"></script>"}));
    try std.testing.expectEqual(Version.two, ofLayouts(&.{"<script src=\"/js/htmx.min.js\"></script>"}));
}

test "the modal closes after a good request, in the words of each version" {
    const a = std.testing.allocator;
    try std.testing.expect(std.mem.indexOf(u8, modal_tmpl, after_request_two) != null);

    const four = try view(a, modal_tmpl, .four);
    defer a.free(four);
    try std.testing.expect(std.mem.indexOf(u8, four, "hx-on::after:request=\"if(event.detail.ctx.response.status < 400) this.close()\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, four, "after-request") == null);

    const two = try view(a, modal_tmpl, .two);
    defer a.free(two);
    try std.testing.expectEqualStrings(modal_tmpl, two);
}

test "withRefusedForms: before the script of htmx 2, once" {
    const a = std.testing.allocator;
    const two = (try withRefusedForms(a, "<head>\n    " ++ script_two ++ "\n</head>")).?;
    defer a.free(two);
    try std.testing.expect(std.mem.startsWith(u8, two, "<head>\n    <meta name=\"htmx-config\""));
    try std.testing.expect(std.mem.indexOf(u8, two, "'>\n    <script src=") != null);
    try std.testing.expectEqual(null, try withRefusedForms(a, two));
    try std.testing.expectEqual(null, try withRefusedForms(a, script_four));
}

test "ofProject: read from the layouts on disk" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(Version.two, ofProject(io, a, tmp.dir)); // not even a templates folder

    try tmp.dir.createDirPath(io, "src/shared/templates");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/shared/templates/layout.html", .data = "<head>" ++ script_two ++ "</head>" });
    try std.testing.expectEqual(Version.two, ofProject(io, a, tmp.dir));
    try tmp.dir.createDirPath(io, "src/shared/layouts");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/shared/layouts/app.html", .data = "<head>" ++ script_four ++ "</head>" });
    try std.testing.expectEqual(Version.four, ofProject(io, a, tmp.dir));
}
