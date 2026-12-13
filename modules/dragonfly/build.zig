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
    /// Whether src/<name>/io_test.zig holds tests over real sockets, run
    /// on the zio runtime (src/test_io) in a module of their own.
    io_tests: bool = false,
    /// Parts the I/O tests import besides the part's own (an application
    /// to serve).
    test_imports: []const []const u8 = &.{},
};

/// The dependency rules. Keep in step with docs/architecture.md.
pub const parts = [_]Part{
    .{ .name = "server", .imports = &.{ "worker", "limits", "memory", "events", "runtime" }, .io_tests = true, .test_imports = &.{"handler"} },
    .{ .name = "worker", .imports = &.{ "connection", "transport", "limits", "memory", "events", "runtime" } },
    .{ .name = "connection", .imports = &.{ "stream", "handler", "codec", "transport", "limits", "memory", "events", "runtime" }, .io_tests = true },
    .{ .name = "stream", .imports = &.{ "handler", "limits", "memory", "events", "runtime" } },
    .{ .name = "transport", .imports = &.{"runtime"}, .io_tests = true },
    .{ .name = "handler", .imports = &.{} },
    .{ .name = "codec", .imports = &.{} },
    .{ .name = "limits", .imports = &.{} },
    .{ .name = "memory", .imports = &.{} },
    .{ .name = "events", .imports = &.{} },
    .{ .name = "runtime", .imports = &.{}, .io_tests = true },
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
    root.addImport("limits", modules[indexOf("limits")]);
    root.addImport("events", modules[indexOf("events")]);

    const test_step = b.step("test", "Run the tests of every part");
    for (modules ++ [_]*std.Build.Module{root}) |module| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    addIoTests(b, test_step, &modules, target, optimize);

    // `zig build fuzz --fuzz=<iterations>`: only the codec has fuzz tests,
    // and the fuzzer refuses a test binary it has nothing to instrument in.
    // LLVM, because the fuzzer's coverage needs its instrumentation.
    const fuzz_step = b.step("fuzz", "Run the codec's tests; with --fuzz, fuzz them");
    const fuzz_test = b.addTest(.{ .root_module = modules[indexOf("codec")], .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_test).step);
}

/// The I/O tests need zio, which only they fetch (a lazy dependency): an
/// application that uses Dragonfly gets the std only.
fn addIoTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    modules: []const *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const zio = b.lazyDependency("zio", .{ .target = target, .optimize = optimize }) orelse return;
    const test_io = b.createModule(.{
        .root_source_file = b.path("src/test_io/test_io.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zio", .module = zio.module("zio") }},
    });
    addPinnedTests(b, test_step, modules, target, optimize);
    for (parts) |part| {
        if (!part.io_tests) continue;
        const module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}/io_test.zig", .{part.name})),
            .target = target,
            .optimize = optimize,
        });
        for (part.imports) |name| module.addImport(name, modules[indexOf(name)]);
        for (part.test_imports) |name| module.addImport(name, modules[indexOf(name)]);
        module.addImport("test_io", test_io);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
}

/// The server once more, on a runtime whose tasks never change thread
/// and with the placement such a runtime allows (src/test_io/pinned.zig):
/// a second build of zio, with its scheduling set to pinned.
fn addPinnedTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    modules: []const *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const zio = b.lazyDependency("zio", .{
        .target = target,
        .optimize = optimize,
        .scheduling = @as([]const u8, "pinned"),
    }) orelse return;
    const test_io = b.createModule(.{
        .root_source_file = b.path("src/test_io/pinned.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zio", .module = zio.module("zio") }},
    });
    const part = parts[indexOf("server")];
    const module = b.createModule(.{
        .root_source_file = b.path("src/server/pinned_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (part.imports) |name| module.addImport(name, modules[indexOf(name)]);
    for (part.test_imports) |name| module.addImport(name, modules[indexOf(name)]);
    module.addImport("test_io", test_io);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
}

fn indexOf(name: []const u8) usize {
    for (parts, 0..) |part, i| {
        if (std.mem.eql(u8, part.name, name)) return i;
    }
    std.debug.panic("dragonfly: no part named {s}", .{name});
}
