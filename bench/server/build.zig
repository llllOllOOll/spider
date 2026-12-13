//! The app the server benchmark loads: Spider with nothing but two routes,
//! so what is measured is the server path, not an app.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const spider_dep = b.dependency("spider", .{
        .target = target,
        .optimize = optimize,
        .io_backend = b.option(enum { zio, threaded }, "io_backend", "zio (default) or threaded") orelse .zio,
        .zio_linux_backend = b.option(enum { epoll, io_uring, auto }, "zio_linux_backend", "epoll (default), io_uring or auto") orelse .epoll,
        .server = b.option(enum { std, dragonfly }, "server", "the HTTP server under listen(): std (default) or dragonfly") orelse .std,
        .zio_scheduling = b.option(enum { work_stealing, pinned }, "zio_scheduling", "work_stealing (default) or pinned") orelse .work_stealing,
    });
    const exe = b.addExecutable(.{
        .name = "bench-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "spider", .module = spider_dep.module("spider") }},
        }),
    });
    b.installArtifact(exe);
}
