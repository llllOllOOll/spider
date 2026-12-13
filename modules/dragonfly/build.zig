//! Dragonfly's build: one Zig module per part of the server, each given
//! only the parts it may import. A part cannot reach another one by file
//! path (Zig refuses a file outside its module's folder), so an import that
//! breaks the dependency rules of docs/architecture.md fails to compile.
//! The public API lives in its own folder (src/api/) for the same reason.
const std = @import("std");

/// A part of the server: its folder under src/ and the parts it may import.
const Part = struct {
    name: []const u8,
    imports: []const []const u8,
};

/// The dependency rules. Keep in step with docs/architecture.md.
pub const parts = [_]Part{
    .{ .name = "server", .imports = &.{ "worker", "limits", "memory", "events", "runtime" } },
    .{ .name = "worker", .imports = &.{ "connection", "transport", "limits", "memory", "events", "runtime" } },
    .{ .name = "connection", .imports = &.{ "stream", "codec", "transport", "limits", "memory", "events" } },
    .{ .name = "stream", .imports = &.{ "handler", "limits", "memory", "events" } },
    .{ .name = "transport", .imports = &.{"runtime"} },
    .{ .name = "handler", .imports = &.{} },
    .{ .name = "codec", .imports = &.{} },
    .{ .name = "limits", .imports = &.{} },
    .{ .name = "memory", .imports = &.{} },
    .{ .name = "events", .imports = &.{} },
    .{ .name = "runtime", .imports = &.{} },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    var modules: [parts.len]*std.Build.Module = undefined;
    for (parts, &modules) |part, *module| {
        module.* = b.addModule(b.fmt("dragonfly_{s}", .{part.name}), .{
            .root_source_file = b.path(b.fmt("src/{s}/{s}.zig", .{ part.name, part.name })),
            .target = target,
            .optimize = optimize,
        });
    }
    for (parts, modules) |part, module| {
        for (part.imports) |name| module.addImport(name, modules[indexOf(name)]);
    }

    const root = b.addModule("dragonfly", .{
        .root_source_file = b.path("src/api/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("handler", modules[indexOf("handler")]);
    root.addImport("server", modules[indexOf("server")]);

    const test_step = b.step("test", "Run the tests of every part");
    for (modules ++ [_]*std.Build.Module{root}) |module| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }

    // `zig build fuzz --fuzz=<iterations>`: only the codec has fuzz tests,
    // and the fuzzer refuses a test binary it has nothing to instrument in.
    // LLVM, because the fuzzer's coverage needs its instrumentation.
    const fuzz_step = b.step("fuzz", "Run the codec's tests; with --fuzz, fuzz them");
    const fuzz_test = b.addTest(.{ .root_module = modules[indexOf("codec")], .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_test).step);
}

fn indexOf(name: []const u8) usize {
    for (parts, 0..) |part, i| {
        if (std.mem.eql(u8, part.name, name)) return i;
    }
    std.debug.panic("dragonfly: no part named {s}", .{name});
}
