//! Typed request extractors: an alternative to the classic `fn(*Ctx) !Response`
//! handler signature. A handler may instead take `Path(T, "name")`, `Form(T)`
//! `Loaded(T)` and `WsHub(path)` parameters (in any order, mixed with `*Ctx`);
//! `buildAutoWrapper` in `core/handler.zig` fills them in before calling it.

const std = @import("std");
const Hub = @import("../ws/hub.zig").Hub;

/// A handler parameter filled from a `:name` segment of the route, already
/// converted: an integer type, an enum or `[]const u8`.
///
/// ```zig
/// fn show(c: *spider.Ctx, id: spider.Path(i64, "id")) !spider.Response {
///     return c.json(.{ .id = id.value }, .{});
/// }
/// ```
///
/// A value that is not a `T` (`/posts/abc` for an integer, a number that
/// does not fit in `T`, or a name that is not a tag of the enum) never
/// reaches the handler: the request fails with `error.InvalidPathParam`,
/// a 404 (there is no such resource). A route whose path has no `:name`
/// segment of that name is refused when it is registered (the server
/// panics at startup, naming the route and the parameter). Integers are
/// read in base 10; an enum by its tag name (`/reports/weekly` for
/// `enum { daily, weekly }`); a `[]const u8` is the segment
/// percent-decoded (`Ann%20Reed` is "Ann Reed").
pub fn Path(comptime T: type, comptime name: []const u8) type {
    switch (@typeInfo(T)) {
        .int, .@"enum" => {},
        else => if (T != []const u8) @compileError(
            "spider.Path: unsupported type `" ++ @typeName(T) ++
                "` — only integer types, enums and []const u8 are supported",
        ),
    }

    return struct {
        // internal: how the server tells the extractors apart.
        pub const spider_kind = .path;
        // internal: the type the extractor carries.
        pub const Inner = T;
        // internal: the route segment this one reads.
        pub const param_name = name;
        value: T,
    };
}

/// A handler parameter filled from the submitted form, as `Ctx.parseForm`
/// would:
///
/// ```zig
/// const Input = struct { title: []const u8 = "", body: []const u8 = "" };
///
/// fn create(c: *spider.Ctx, form: spider.Form(Input)) !spider.Response {
///     return c.json(.{ .title = form.value.title }, .{});
/// }
/// ```
///
/// An error of `parseForm` (`error.InvalidNumber` for a number field
/// holding text) is the request's error, and the handler is not called. A
/// request without a body is a form with no fields.
pub fn Form(comptime T: type) type {
    return struct {
        // internal: how the server tells the extractors apart.
        pub const spider_kind = .form;
        // internal: the type the extractor carries.
        pub const Inner = T;
        value: T,
    };
}

/// The resource the route's `spider.resourcePolicy(name, T, ...)` loaded and
/// allowed: `fn edit(post: spider.Loaded(Post), c: *spider.Ctx)`, then
/// `post.value`, a `*T` that lives in the request arena. A route without
/// such a policy fails with error.ResourceNotLoaded (a 500: the route is
/// wired wrong).
pub fn Loaded(comptime T: type) type {
    return struct {
        // internal: how the server tells the extractors apart.
        pub const spider_kind = .loaded;
        // internal: the type the extractor carries.
        pub const Inner = T;
        value: *T,
    };
}

/// The hub of the WebSocket route at `path` (`server.ws` or `wsWith`), for
/// an ordinary handler that tells that route's sockets something.
///
/// ```zig
/// fn post(c: *spider.Ctx, chat: spider.WsHub("/chat")) !spider.Response {
///     chat.value.broadcast("new message");
///     return c.text("sent", .{});
/// }
/// ```
///
/// `listen()` refuses to start (`error.WsRouteMissing`, the route and the
/// path in the log) while a handler takes the hub of a path that no
/// WebSocket route serves, so a request never finds it missing. The
/// socket handler itself sends through its `*spider.Ws`.
pub fn WsHub(comptime path: []const u8) type {
    return struct {
        // internal: how the server tells the extractors apart.
        pub const spider_kind = .ws_hub;
        // internal: the WebSocket route whose hub this is.
        pub const ws_path = path;
        value: *Hub,
    };
}
