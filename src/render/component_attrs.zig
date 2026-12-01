//! Internal: the extra attributes a component call gives, as nodes to render
//! in the caller's scope. The interpreter, Elroy and the checks of c.view all
//! use them, so `{ attrs }` is the same markup everywhere.

const std = @import("std");
const ast = @import("ast.zig");
const html_attributes = @import("html_attributes.zig");
const props_decl = @import("props_decl.zig");
const Node = ast.Node;

/// What `{ attrs }` stands for in a component declared `decl` and called with
/// `props`: nothing when there are none. The nodes borrow from `props`.
pub fn nodes(arena: std.mem.Allocator, props: []const ast.Prop, decl: props_decl.Decl) ![]const Node {
    var out: std.ArrayList(Node) = .empty;
    for (props) |prop| {
        if (!decl.isAttribute(prop)) continue;
        if (out.items.len > 0) try out.append(arena, .{ .text = " " });
        try append(arena, &out, prop);
    }
    return out.items;
}

fn append(arena: std.mem.Allocator, out: *std.ArrayList(Node), prop: ast.Prop) !void {
    const quote: Node = .{ .text = if (prop.quote == '"') "\"" else "'" };
    switch (prop.form) {
        .spread => try out.append(arena, .{ .interpolation = prop.value }),
        .bare => try out.append(arena, .{ .text = prop.name }),
        .literal => try out.appendSlice(arena, &.{ .{ .text = prop.name }, .{ .text = "=" }, quote, .{ .text = prop.value }, quote }),
        .expr => if (html_attributes.isBoolean(prop.name)) {
            const written = try arena.dupe(Node, &.{.{ .text = prop.name }});
            try out.append(arena, .{ .if_node = .{ .condition = prop.value, .then_body = written, .else_body = null } });
        } else try out.appendSlice(arena, &.{ .{ .text = prop.name }, .{ .text = "=" }, quote, .{ .interpolation = prop.value }, quote }),
        .mixed => {
            try out.appendSlice(arena, &.{ .{ .text = prop.name }, .{ .text = "=" }, quote });
            try out.appendSlice(arena, prop.parts);
            try out.append(arena, quote);
        },
    }
}
