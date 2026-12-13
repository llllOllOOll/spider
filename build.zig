const std = @import("std");

/// Which `std.Io` implementation `Server.listen()` constructs.
/// `.zio` is the default: fibers on an event loop (epoll on Linux, kqueue
/// on macOS and the BSDs, IOCP on Windows), a few threads for any number
/// of connections. `.threaded` is `std.Io.Threaded`: one thread per open
/// connection, kept by the pool after it closes; fine for a few hundred
/// connections, but around a thousand at once new ones wait in its queue
/// and the threads' memory stays. See `docs/adr/0001-io-backend.md`.
const IoBackend = enum { threaded, zio };
/// The HTTP server under `Server.listen()`: std's (`core/app.zig`'s
/// handleConnection) or Dragonfly (`modules/dragonfly`, `core/dragonfly_server.zig`).
const HttpServer = enum { std, dragonfly };
/// zio's event loop on Linux (`-Dzio_linux_backend`); other systems keep zio's own.
const ZioLinuxBackend = enum { epoll, io_uring, auto };
/// How zio shares tasks among its threads (`-Dzio_scheduling`): moved to
/// whichever is free, or each kept on the thread it started on.
const ZioScheduling = enum { work_stealing, pinned };

/// Where the templates of an app that declares `spider_templates` come from.
///
/// `.auto` (the default): read from disk (`views_dir`) in a Debug build, so
/// an edit shows on the next request with no compile and no restart, and
/// embedded in the binary in a release build, which is then all a deploy
/// needs. `.embedded` and `.disk` force one or the other in every build.
///
///     // an app's build.zig
///     const spider_dep = b.dependency("spider", .{ .optimize = optimize, .templates = .embedded });
///
/// It follows the `optimize` the app passes to the dependency: an app that
/// does not pass it builds Spider in Debug, hence from disk.
pub const Templates = enum { auto, embedded, disk };

/// For `spider.testing.expectAllTestsDiscovered`: a module listing the files
/// under `dir` (relative to the calling build root, the directory of the
/// module's root file) that declare `test "..."` blocks, with the test-name
/// prefix Zig gives each. Paths under `dir` starting with any of `exclude`
/// are skipped (e.g. subdirectories that are modules of their own).
///
/// The scan is a build step that runs on every build: done while build.zig
/// is configured it would go stale (Zig caches that phase until build.zig
/// changes), so a new test file would never be noticed.
///
///     // an app's build.zig
///     const spider_build = @import("spider");
///     const tool = spider_dep.artifact("spider-test-manifest");
///     features_mod.addImport("test_manifest", spider_build.testManifest(b, tool, "src/features", &.{}));
pub fn testManifest(b: *std.Build, tool: *std.Build.Step.Compile, dir: []const u8, exclude: []const []const u8) *std.Build.Module {
    const run = b.addRunArtifact(tool);
    run.has_side_effects = true;
    // The first one of a build also prunes the project's .zig-cache: Zig
    // never removes old outputs, and each build of an app leaves a copy of
    // its binary (src/cli/build_cache.zig; SPIDER_KEEP_ZIG_CACHE=1 turns it off).
    // Once per project: this file is also the build script of the spider
    // dependency, whose own calls must not use up the app's.
    if (prune_cache_requested != b) {
        prune_cache_requested = b;
        run.setEnvironmentVariable("SPIDER_PRUNE_CACHE", "1");
        run.setCwd(b.path("."));
    }
    run.addDirectoryArg(b.path(dir));
    const out = run.addOutputFileArg("test_manifest.zig");
    run.addArg(dir);
    for (exclude) |e| run.addArg(e);
    return b.createModule(.{ .root_source_file = out });
}

var prune_cache_requested: ?*std.Build = null;

pub const DevOptions = struct {
    /// Files, relative to the build root, that the page uses besides the
    /// binary and that a build can change (the generated stylesheet). When
    /// only these changed, `spider dev` reloads the browser without
    /// restarting the app.
    assets: []const []const u8 = &.{},
    /// The directory with the app's templates, relative to the build root.
    /// In a Debug build templates are read from disk (see `Templates`), so
    /// an edited template is not part of the binary: naming the directory
    /// here makes the edit rerun this step and count as a change of the
    /// page.
    templates: ?[]const u8 = null,
};

/// The `dev` build step `spider dev` runs (`zig build dev --watch`): builds
/// `exe` and then runs `tool`, which tells the supervisor where the new
/// binary is. Runs after every successful build, not after a failed one.
/// Outside `spider dev` the tool does nothing, so `zig build dev` is just a
/// build.
///
/// Returns the notifying step, for whatever else must be finished before
/// the browser reloads:
///
///     // an app's build.zig
///     const spider_build = @import("spider");
///     const dev = spider_build.devStep(b, spider_dep.artifact("spider-dev-notify"), exe, .{
///         .assets = &.{"public/css/app.css"},
///     });
///     dev.step.dependOn(&css.step);
pub fn devStep(b: *std.Build, tool: *std.Build.Step.Compile, exe: *std.Build.Step.Compile, options: DevOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(tool);
    // Not cached: when `spider dev` starts on an up-to-date project nothing
    // is rebuilt, and it still needs to be told where the binary is. (Nor
    // could Zig's cache be trusted with it: the incremental linker rewrites
    // the binary without changing its size or modification time.)
    run.has_side_effects = true;
    run.addArtifactArg(exe);
    for (options.assets) |asset| run.addArg(asset);
    if (options.templates) |dir| {
        run.addArg(b.fmt("--templates={s}", .{dir}));
        watchSources(b, run, dir, &.{ ".html", ".md" });
    }
    run.setCwd(b.path("."));
    const step = b.step("dev", "Build the app for `spider dev`");
    step.dependOn(&run.step);
    return run;
}

/// The app's templates, for `c.view` and for release builds: runs
/// Spider's template generator on every `*.html` and `*.md` file under `dir`
/// (relative to the build root, searched recursively) and hands the result
/// to the `spider` module. The app declares nothing in its main.zig: with
/// this call `c.view` checks each view's data against its template
/// when the app compiles, and a release build embeds the templates (and
/// renders the ones Elroy compiled) instead of reading them from disk.
///
///     // an app's build.zig
///     const spider_build = @import("spider");
///     spider_build.addTemplates(b, spider_dep, "views");
///
/// The generator runs on every build: it is quick, and a template edit has
/// to reach the manifest `c.view` reads. It lists the templates that render
/// with the interpreter instead of the compiled code, and why
/// (`addTemplatesWith` can make that an error).
pub fn addTemplates(b: *std.Build, spider_dep: *std.Build.Dependency, dir: []const u8) void {
    addTemplatesWith(b, spider_dep, .{ .dir = dir });
}

/// What `addTemplatesWith` takes.
pub const TemplateOptions = struct {
    /// The folder of templates, relative to the build root.
    dir: []const u8,
    /// Fail the build when a template is not compiled: it would render
    /// with the interpreter in a release build (the same HTML, slower).
    /// The build names each one, with the file and line that stopped it.
    require_compiled: bool = false,
};

/// `addTemplates` with options:
///
///     // an app's build.zig
///     @import("spider").addTemplatesWith(b, spider_dep, .{ .dir = "src", .require_compiled = true });
pub fn addTemplatesWith(b: *std.Build, spider_dep: *std.Build.Dependency, options: TemplateOptions) void {
    const dir = options.dir;
    const spider_mod = spider_dep.module("spider");
    const gen = b.addRunArtifact(spider_dep.artifact("generate-templates"));
    gen.has_side_effects = true;
    gen.addDirectoryArg(b.path(dir));
    const index = gen.addOutputFileArg("embedded_templates.zig");
    gen.addArg(dir); // how the check's messages name the files
    if (options.require_compiled) gen.addArg("--require-compiled");

    // The generated file embeds each template by its path under `dir`, and
    // @embedFile only reaches files under the module's own directory: the
    // templates are copied next to it.
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path(dir), "", .{ .include_extensions = &.{ ".html", ".md" } });
    const root_file = files.addCopyFile(index, "embedded_templates.zig");
    spider_mod.addImport("spider_templates", b.createModule(.{
        .root_source_file = root_file,
        .imports = &.{.{ .name = "spider", .module = spider_mod }},
    }));
}

/// The app's static files (every file under `dir`, relative to the build
/// root, e.g. `"public"`) embedded in the binary, so that a release build
/// is all a deploy, or a desktop app, needs: no `public/` beside it. They
/// follow the build option `templates`: read from disk in a Debug build
/// (a CSS edit shows on the next request), embedded in a release build.
/// They are served for the `static_dir` that names the same directory
/// (`./public` and `public` are the same); another directory (`staticAt`)
/// is still read from disk. The list is made when the app builds; when a
/// step of the build writes into `dir` (a compiled stylesheet), make the
/// returned step wait for it.
///
///     // an app's build.zig
///     const spider_build = @import("spider");
///     spider_build.addStatic(b, spider_dep, "public").dependOn(&tailwind.step);
pub fn addStatic(b: *std.Build, spider_dep: *std.Build.Dependency, dir: []const u8) *std.Build.Step {
    const gen = b.addRunArtifact(spider_dep.artifact("spider-static-index"));
    gen.has_side_effects = true;
    gen.addDirectoryArg(b.path(dir));
    const index = gen.addOutputFileArg("embedded_static.zig");
    gen.addArg(dir);

    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path(dir), "", .{});
    files.step.dependOn(&gen.step);
    const root_file = files.addCopyFile(index, "embedded_static.zig");
    spider_dep.module("spider").addImport("spider_static", b.createModule(.{ .root_source_file = root_file }));
    return &gen.step;
}

/// Where an app's translations are (`addTranslations`).
pub const TranslationOptions = struct {
    /// The folder of language files, relative to the build root: one
    /// `<tag>.json` per language (`en.json`, `pt-BR.json`).
    dir: []const u8 = "locales",
    /// The language whose file has every key, and that a request gets when
    /// it asks for none of the others.
    default: []const u8,
};

/// The app's translations, for `c.t`, `{ t("key") }` in templates and
/// `spider.i18n`: runs Spider's translations generator on every `*.json`
/// directly in `options.dir` and hands the result to the `spider` module.
/// A new language is a new file in the folder. The build fails, naming the
/// file and the key, when a file is not valid, or another language has a
/// key, a plural or a `{name}` the default language's file does not; a
/// language that lacks keys of the default is reported and shows them in
/// the default language.
///
///     // an app's build.zig
///     const spider_build = @import("spider");
///     spider_build.addTranslations(b, spider_dep, .{ .dir = "locales", .default = "en" });
pub fn addTranslations(b: *std.Build, spider_dep: *std.Build.Dependency, options: TranslationOptions) void {
    const gen = b.addRunArtifact(spider_dep.artifact("generate-translations"));
    gen.has_side_effects = true;
    gen.addDirectoryArg(b.path(options.dir));
    gen.addArg(options.default);
    const out = gen.addOutputFileArg("spider_translations.zig");
    gen.addArg(options.dir); // how the messages name the files
    watchSources(b, gen, options.dir, &.{".json"});
    spider_dep.module("spider").addImport("spider_translations", b.createModule(.{ .root_source_file = out }));
}

/// The app's own migrations, embedded in the binary: a module whose `all`
/// is a `[]const spider.Migration` with every `*.sql` file directly in `dir`
/// (relative to the build root), sorted by name, each named after its file
/// without `.sql`. Hand it to `server.migrations(...)`; `spider migrate`
/// (`SPIDER_MIGRATE=1`) then applies them after the modules' ones, and the
/// binary is all a deploy needs to migrate. A new file is picked up on the
/// next build (the build script is configured again).
///
///     // an app's build.zig
///     const spider_build = @import("spider");
///     exe.root_module.addImport("migrations", spider_build.addMigrations(b, spider_dep, "src/core/db/migrations"));
///     // main.zig
///     _ = server.migrations(@import("migrations").all);
pub fn addMigrations(b: *std.Build, spider_dep: *std.Build.Dependency, dir: []const u8) *std.Build.Module {
    return migrationsModule(b, spider_dep.module("spider"), dir);
}

fn migrationsModule(b: *std.Build, spider_mod: *std.Build.Module, dir: []const u8) *std.Build.Module {
    const io = b.graph.io;
    const arena = b.graph.arena;
    b.dependOnDirectoryContents(b.path(dir));

    var names: std.ArrayList([]const u8) = .empty;
    var root = b.root.openDir(io, dir, .{ .iterate = true }) catch |err|
        std.debug.panic("addMigrations: cannot open {s}: {s}", .{ dir, @errorName(err) });
    defer root.close(io);
    var it = root.iterate();
    while (it.next(io) catch |err| std.debug.panic("addMigrations: cannot list {s}: {s}", .{ dir, @errorName(err) })) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sql")) continue;
        names.append(arena, arena.dupe(u8, entry.name) catch @panic("OOM")) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);

    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    w.print(
        \\//! Generated by spider.addMigrations from {f}: every *.sql file, by name.
        \\const spider = @import("spider");
        \\
        \\/// The app's migrations, in the order they run.
        \\pub const all: []const spider.Migration = &.{{
        \\
    , .{std.zig.fmtString(dir)}) catch @panic("OOM");
    for (names.items) |name| {
        w.print("    .{{ .name = \"{f}\", .sql = @embedFile(\"sql/{f}\") }},\n", .{
            std.zig.fmtString(name[0 .. name.len - ".sql".len]), std.zig.fmtString(name),
        }) catch @panic("OOM");
    }
    w.writeAll("};\n") catch @panic("OOM");

    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path(dir), "sql", .{ .include_extensions = &.{".sql"} });
    const index = files.add("migrations.zig", src.written());
    return b.createModule(.{
        .root_source_file = index,
        .imports = &.{.{ .name = "spider", .module = spider_mod }},
    });
}

/// Declares every file under `dir` (relative to the build root, searched
/// recursively) whose name ends with one of `extensions` as an input of
/// `run`: `zig build --watch` then reruns the step when one of them changes,
/// and skips it when none did. New, removed and renamed files are noticed
/// too (the build script is configured again).
///
///     // Tailwind reads the stylesheets and looks for class names everywhere
///     spider_build.watchSources(b, css, "src", &.{ ".css", ".html", ".js" });
pub fn watchSources(b: *std.Build, run: *std.Build.Step.Run, dir: []const u8, extensions: []const []const u8) void {
    const io = b.graph.io;
    const arena = b.graph.arena;
    b.dependOnDirectoryContents(b.path(dir));
    var root = b.root.openDir(io, dir, .{ .iterate = true }) catch return;
    defer root.close(io);
    var walker = root.walk(arena) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        const sub_path = std.fs.path.join(arena, &.{ dir, entry.path }) catch @panic("OOM");
        switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(b.path(sub_path)),
            .file => for (extensions) |ext| {
                if (std.mem.endsWith(u8, entry.basename, ext)) {
                    run.addFileInput(b.path(sub_path));
                    break;
                }
            },
            else => {},
        }
    }
}

/// Makes every compile step reachable from `step` wait for `prune`, but
/// the compile of the tool that prunes.
fn pruneBeforeCompiles(
    b: *std.Build,
    step: *std.Build.Step,
    prune: *std.Build.Step,
    tool: *std.Build.Step,
    seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void),
) void {
    if (step == prune or step == tool) return;
    if (seen.contains(step)) return;
    seen.put(b.allocator, step, {}) catch @panic("OOM");
    for (step.dependencies.items) |dep| pruneBeforeCompiles(b, dep, prune, tool, seen);
    if (step.tag == .compile) step.dependOn(prune);
}

/// Installs the app's executable in zig-out/bin. In a release build its
/// debug info goes to a separate file next to it, `<name>.debug`, which the
/// binary is linked to (.gnu_debuglink): the binary that ships is small and
/// still names the functions in a crash's stack trace; with `<name>.debug`
/// beside it the trace has files and lines again, so keep that file with
/// each release. A release build keeps its debug info for this (ReleaseSmall
/// would drop it, and a crash would print no stack trace at all).
///
/// The split uses `llvm-objcopy` (any target), else the system `objcopy`
/// (same architecture as the build machine only). With neither, the debug
/// info stays inside the binary. `-Ddebug-info=true` keeps it inside too.
/// In a Debug build the executable is installed as it is. The split is for
/// ELF binaries (Linux, the BSDs): for Windows the executable is installed
/// as Zig builds it (`<name>.exe`, its debug info in `<name>.pdb`), and for
/// macOS likewise.
pub fn installApp(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const keep = b.option(bool, "debug-info", "Keep the debug info inside the release binary (default: a separate <app>.debug file)") orelse false;
    const mode = exe.root_module.optimize orelse .debug;
    if (mode == .debug) {
        b.installArtifact(exe);
        return;
    }
    exe.root_module.strip = false;
    if (keep or exe.rootModuleTarget().ofmt != .elf) {
        b.installArtifact(exe);
        return;
    }
    const native = exe.rootModuleTarget().cpu.arch == b.graph.host.result.cpu.arch;
    const tool = b.findProgram(.{ .names = &.{"llvm-objcopy"} }) orelse
        (if (native) b.findProgram(.{ .names = &.{"objcopy"} }) else null) orelse {
        b.installArtifact(exe);
        return;
    };
    const debug_name = b.fmt("{s}.debug", .{exe.name});
    const keep_debug = b.addSystemCommand(&.{ tool, "--only-keep-debug" });
    keep_debug.addArtifactArg(exe);
    const debug_file = keep_debug.addOutputFileArg(debug_name);
    const strip = b.addSystemCommand(&.{ tool, "--strip-debug" });
    strip.addPrefixedFileArg("--add-gnu-debuglink=", debug_file);
    strip.addArtifactArg(exe);
    const bin = strip.addOutputFileArg(exe.name);
    b.getInstallStep().dependOn(&b.addInstallBinFile(bin, exe.name).step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(debug_file, debug_name).step);
}

pub fn build(b: *std.Build) void {
    // Spider's own build prunes its .zig-cache from a step of its own that
    // every top-level step runs (end of this function): its test steps do
    // not all go through testManifest().
    prune_cache_requested = b;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const with_pg = b.option(bool, "pg", "Enable PostgreSQL support") orelse false;
    const with_r2 = b.option(bool, "r2", "Enable Cloudflare R2 support") orelse false;
    const with_sqlite = b.option(bool, "sqlite", "Enable SQLite support") orelse false;
    const with_mssql = b.option(bool, "mssql", "Enable Microsoft SQL Server support") orelse false;
    const with_qrcode = b.option(bool, "qrcode", "Enable QR code generation") orelse false;
    const with_xlsx = b.option(bool, "xlsx", "Enable Excel .xlsx export") orelse false;
    const io_backend = b.option(
        IoBackend,
        "io_backend",
        "I/O backend for Server.listen(): zio (default, fibers on an event loop) or threaded (one thread per connection)",
    ) orelse .zio;

    const http_server = b.option(
        HttpServer,
        "server",
        "The HTTP server under Server.listen(): std (default) or dragonfly (modules/dragonfly)",
    ) orelse .std;

    const zio_scheduling = b.option(
        ZioScheduling,
        "zio_scheduling",
        "How zio shares tasks among threads: work_stealing (default) or pinned (a task stays on its thread; with -Dserver=dragonfly, one worker per thread)",
    ) orelse .work_stealing;

    const build_options = b.addOptions();
    build_options.addOption(IoBackend, "io_backend", io_backend);
    build_options.addOption(ZioScheduling, "zio_scheduling", zio_scheduling);
    build_options.addOption(HttpServer, "server", http_server);
    // Whether spider.pg is part of this build (module migrations need it).
    build_options.addOption(bool, "pg", with_pg);
    const templates = b.option(
        Templates,
        "templates",
        "Where an app's templates come from: auto (default: disk in a Debug build, embedded in a release build), embedded, disk",
    ) orelse .auto;
    build_options.addOption(bool, "templates_from_disk", switch (templates) {
        .auto => optimize == .debug,
        .embedded => false,
        .disk => true,
    });
    const build_options_mod = build_options.createModule();

    const pacman_dep = b.dependency("pacman", .{});
    const dragonfly_dep = b.dependency("dragonfly", .{ .target = target, .optimize = optimize });
    const pg_dep = b.dependency("pg", .{ .target = target, .optimize = optimize });
    const zqlite_dep = b.dependency("zqlite", .{ .target = target, .optimize = optimize });

    const mod = b.addModule("spider", .{
        .root_source_file = b.path("src/spider.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "pacman", .module = pacman_dep.module("pacman") },
            .{ .name = "pg", .module = pg_dep.module("pg") },
            .{ .name = "spider_build_options", .module = build_options_mod },
            .{ .name = "dragonfly", .module = dragonfly_dep.module("dragonfly") },
        },
    });

    if (io_backend == .zio) {
        // zio is a lazy dependency (see build.zig.zon). b.dependency() on
        // one that is not fetched yet ends this configure pass; Zig fetches
        // it and configures again, within the same `zig build`.
        //
        // On Linux, forces epoll instead of zio's own default (io_uring):
        // io_uring_setup() comes back EPERM under Docker's default seccomp
        // profile (io_uring syscalls aren't in its allowlist). A minimal
        // zio-only reproduction in a container crashed within seconds with
        // io_uring and ran clean with epoll. epoll is allowed by every
        // seccomp profile in practice, at the cost of io_uring's lower
        // per-syscall overhead.
        // Other systems keep zio's default (kqueue, IOCP).
        //
        // `-Dzio_linux_backend=io_uring|auto` overrides it, to measure the
        // backends against each other (`auto` tries io_uring and falls back
        // to epoll when the kernel refuses it).
        const zio_linux_backend = b.option(
            ZioLinuxBackend,
            "zio_linux_backend",
            "zio's event loop on Linux: epoll (default), io_uring, or auto (io_uring, falling back to epoll)",
        ) orelse .epoll;
        const zio_dep = b.dependency("zio", .{
            .target = target,
            .optimize = optimize,
            .backend = @as(?[]const u8, if (target.result.os.tag == .linux) switch (zio_linux_backend) {
                .epoll => "epoll",
                .io_uring => "io_uring",
                .auto => "linux",
            } else null),
            .scheduling = @as([]const u8, @tagName(zio_scheduling)),
        });
        mod.addImport("zio", zio_dep.module("zio"));
    }

    if (with_pg) {
        const pg_module_dep = b.lazyDependency("spider_pg", .{
            .target = target,
            .optimize = optimize,
        }) orelse unreachable;
        const spider_pg = pg_module_dep.module("spider_pg");
        spider_pg.addImport("spider", mod);
        mod.addImport("spider_pg", spider_pg);
    }

    if (with_sqlite) {
        if (b.lazyDependency("spider_sqlite", .{ .target = target, .optimize = optimize })) |dep| {
            const spider_sqlite = dep.module("spider_sqlite");
            spider_sqlite.addImport("spider", mod);
            mod.addImport("spider_sqlite", spider_sqlite);
        }
    }

    if (with_mssql) {
        if (b.lazyDependency("spider_mssql", .{ .target = target, .optimize = optimize })) |dep| {
            const spider_mssql = dep.module("spider_mssql");
            spider_mssql.addImport("spider", mod);
            mod.addImport("spider_mssql", spider_mssql);
        }
    }

    if (with_r2) {
        if (b.lazyDependency("spider_r2", .{ .target = target, .optimize = optimize })) |dep| {
            const spider_r2 = dep.module("spider_r2");
            spider_r2.addImport("spider", mod);
            spider_r2.addImport("pacman", pacman_dep.module("pacman"));
            mod.addImport("spider_r2", spider_r2);
        }
    }

    if (with_qrcode) {
        // Unlike pg/r2/sqlite, this module has no dependency on
        // spider's own Ctx/Response types (it only produces a module
        // matrix), so it does not need `spider_qrcode.addImport("spider", mod)`.
        if (b.lazyDependency("spider_qrcode", .{ .target = target, .optimize = optimize })) |dep| {
            const spider_qrcode = dep.module("spider_qrcode");
            mod.addImport("spider_qrcode", spider_qrcode);
        }
    }

    if (with_xlsx) {
        // Same as qrcode: std only, no dependency on spider's types.
        if (b.lazyDependency("spider_xlsx", .{ .target = target, .optimize = optimize })) |dep| {
            const spider_xlsx = dep.module("spider_xlsx");
            mod.addImport("spider_xlsx", spider_xlsx);
        }
    }

    // Default spider_config fallback for projects without spider.config.zig
    const default_cfg = b.addWriteFiles();
    const default_cfg_file = default_cfg.add("spider_config.zig",
        \\const spider = @import("spider");
        \\pub const is_default = true;
        \\pub const config = spider.Config{};
        \\
    );
    const default_cfg_mod = b.createModule(.{
        .root_source_file = default_cfg_file,
        .imports = &.{
            .{ .name = "spider", .module = mod },
        },
    });
    mod.addImport("spider_config", default_cfg_mod);

    // Default template_helpers fallback for projects without their own
    // helpers module. Apps override this by calling mod.addImport with a
    // real template_helpers.zig — see render/renderer.zig's .call case.
    const default_helpers = b.addWriteFiles();
    const default_helpers_file = default_helpers.add("template_helpers.zig",
        \\// No custom template helpers registered — any { name(...) } call in
        \\// a template renders empty (see render/renderer.zig's .call case).
        \\
    );
    const default_helpers_mod = b.createModule(.{
        .root_source_file = default_helpers_file,
    });
    mod.addImport("template_helpers", default_helpers_mod);

    // Default spider_templates for apps that do not call addTemplates() (or
    // that declare `pub const spider_templates` in main.zig instead).
    const default_templates = b.addWriteFiles();
    const default_templates_file = default_templates.add("spider_templates.zig",
        \\// No templates registered: the app's build.zig did not call
        \\// spider.addTemplates (see build.zig in Spider).
        \\
    );
    mod.addImport("spider_templates", b.createModule(.{ .root_source_file = default_templates_file }));
    // Default spider_static for apps that do not call addStatic(): their
    // static files are always read from disk.
    const default_static_file = default_templates.add("spider_static.zig",
        \\// No static files embedded: the app's build.zig did not call
        \\// spider.addStatic (see build.zig in Spider).
        \\
    );
    mod.addImport("spider_static", b.createModule(.{ .root_source_file = default_static_file }));
    // Default spider_translations for apps that do not call addTranslations().
    const default_translations_file = default_templates.add("spider_translations.zig",
        \\// No translations: the app's build.zig did not call
        \\// spider.addTranslations (see build.zig in Spider).
        \\
    );
    mod.addImport("spider_translations", b.createModule(.{ .root_source_file = default_translations_file }));

    // spider CLI — `spider new <app_name>`
    const cli_exe = b.addExecutable(.{
        .name = "spider",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "pg", .module = pg_dep.module("pg") },
                .{ .name = "zqlite", .module = zqlite_dep.module("zqlite") },
            },
        }),
    });
    b.installArtifact(cli_exe);

    // generate-templates — apps run it while they build
    // (spider_dep.artifact("generate-templates")), so it is built for the
    // machine that builds, not for the app's target.
    const gen_exe = b.addExecutable(.{
        .name = "generate-templates",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/generate_templates.zig"),
            .target = b.graph.host,
            // It runs on every build of an app and parses every template
            // (render/manifest.zig): unoptimized it took ~10 s on 561
            // templates, ReleaseSafe 0.3 s. Built once, then cached.
            .optimize = .ReleaseSafe,
        }),
    });
    b.installArtifact(gen_exe);

    // generate-translations — build tool behind addTranslations(), built
    // for the machine that builds.
    const translations_tool = b.addExecutable(.{
        .name = "generate-translations",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/generate_translations.zig"),
            .target = b.graph.host,
        }),
    });
    b.installArtifact(translations_tool); // apps: spider_dep.artifact("generate-translations")

    // spider-static-index — build tool behind addStatic().
    const static_index_tool = b.addExecutable(.{
        .name = "spider-static-index",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/static_index_tool.zig"),
            .target = b.graph.host,
        }),
    });
    b.installArtifact(static_index_tool); // apps: spider_dep.artifact("spider-static-index")

    // spider-dev-notify — build tool behind devStep(), for `spider dev`.
    const dev_notify_tool = b.addExecutable(.{
        .name = "spider-dev-notify",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dev_notify_tool.zig"),
            .target = b.graph.host,
        }),
    });
    b.installArtifact(dev_notify_tool); // apps: spider_dep.artifact("spider-dev-notify")

    // tests — existing module tests. test_manifest lets the discovery test
    // in src/spider.zig fail when a file's tests aren't part of this binary.
    const manifest_tool = b.addExecutable(.{
        .name = "spider-test-manifest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_manifest_tool.zig"),
            .target = b.graph.host,
        }),
    });
    b.installArtifact(manifest_tool); // apps: spider_dep.artifact("spider-test-manifest")
    mod.addImport("test_manifest", testManifest(b, manifest_tool, "src", &.{ "cli/", "generate_templates.zig" }));
    cli_exe.root_module.addImport("test_manifest", testManifest(b, manifest_tool, "src/cli", &.{"templates/"}));
    cli_exe.root_module.addImport("spider_testing", b.createModule(.{ .root_source_file = b.path("src/testing.zig") }));
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    // A long list of real migration files, embedded the way addMigrations
    // embeds an app's: the compile-time checks of Server.migrations and of
    // spider.module must take any number of them, of any size
    // (migrations_large_test.zig).
    {
        const arena = b.graph.arena;
        const files = b.addWriteFiles();
        var index: std.ArrayList(u8) = .empty;
        index.appendSlice(arena, "//! Generated by build.zig for migrations_large_test.zig.\nconst spider = @import(\"spider\");\npub const all: []const spider.Migration = &.{\n") catch @panic("OOM");
        for (0..400) |i| {
            const name = b.fmt("{d:0>4}_add_columns_to_table_{d}", .{ i + 1, i });
            var sql: std.ArrayList(u8) = .empty;
            sql.appendSlice(arena, "-- migrate:up\n") catch @panic("OOM");
            for (0..30) |c| sql.print(arena, "ALTER TABLE table_{d} ADD COLUMN column_{d} integer NOT NULL DEFAULT 0;\n", .{ i, c }) catch @panic("OOM");
            sql.appendSlice(arena, "-- migrate:down\nSELECT 1;\n") catch @panic("OOM");
            _ = files.add(b.fmt("sql/{s}.sql", .{name}), sql.items);
            index.print(arena, "    .{{ .name = \"{s}\", .sql = @embedFile(\"sql/{s}.sql\") }},\n", .{ name, name }) catch @panic("OOM");
        }
        index.appendSlice(arena, "};\n") catch @panic("OOM");
        const large_test = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("migrations_large_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "spider", .module = mod },
                .{ .name = "large_migrations", .module = b.createModule(.{
                    .root_source_file = files.add("migrations.zig", index.items),
                    .imports = &.{.{ .name = "spider", .module = mod }},
                }) },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(large_test).step);
    }
    // Every pub name of the library says `///` (API, goes to the reference)
    // or `// internal:` (see src/doc_check.zig). The CLI, the tests and the
    // copies of other projects' code are not part of the API.
    const doc_check_tool = b.addExecutable(.{
        .name = "spider-doc-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/doc_check_tool.zig"),
            .target = b.graph.host,
        }),
    });
    const run_doc_check = b.addRunArtifact(doc_check_tool);
    run_doc_check.has_side_effects = true;
    run_doc_check.addDirectoryArg(b.path("."));
    run_doc_check.addArgs(&.{
        "src",                   "modules/pg/src",     "modules/sqlite/src", "modules/pacman/src",
        "modules/r2/src",        "modules/qrcode/src", "modules/xlsx/src",   "modules/mssql/src",
        "modules/dragonfly/src", "--skip",             "src/cli/",           "--skip",
        "/std_http/",            "--skip",             "/pg_driver_impl/",   "--skip",
        "/templates/",
    });
    test_step.dependOn(&run_doc_check.step);
    // spider.version (src/version.zig) says the version of build.zig.zon.
    const version_check_tool = b.addExecutable(.{
        .name = "spider-version-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/version_check_tool.zig"),
            .target = b.graph.host,
        }),
    });
    const run_version_check = b.addRunArtifact(version_check_tool);
    run_version_check.has_side_effects = true;
    run_version_check.addDirectoryArg(b.path("."));
    test_step.dependOn(&run_version_check.step);
    // CLI argument handling (src/cli/args.zig, via src/cli/main.zig's test block).
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cli_exe.root_module })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gen_exe.root_module })).step);

    // spider.xlsx is opt-in. Without -Dxlsx=true the module is not part
    // of the build at all, and that is checked here: the probe, which
    // only touches spider.xlsx, must fail to compile for lack of the
    // module. With -Dxlsx=true the same probe runs as a test.
    const xlsx_probe = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("xlsx_optional_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "spider", .module = mod }},
        }),
    });
    if (with_xlsx) {
        test_step.dependOn(&b.addRunArtifact(xlsx_probe).step);
    } else {
        xlsx_probe.expect_errors = .{ .contains = "no module named 'spider_xlsx' available within module 'spider'" };
        test_step.dependOn(&xlsx_probe.step);
    }

    // test-zio-backend — integration test for the zio io_backend: starts a
    // real Server.listen() and hits it with real concurrent HTTP requests.
    // Only exists with the zio backend (the default), since it can't build
    // against a `mod` that doesn't have `zio` wired in. Has side effects
    // (binds a TCP listener), so it's a separate step from `test`.
    if (io_backend == .zio) {
        const zio_backend_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("zio_backend_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "spider", .module = mod },
                    .{ .name = "pacman", .module = pacman_dep.module("pacman") },
                },
            }),
        });
        const run_zio_backend_test = b.addRunArtifact(zio_backend_test);
        run_zio_backend_test.has_side_effects = true;
        const test_zio_backend_step = b.step("test-zio-backend", "Run zio io_backend integration test (the default backend)");
        test_zio_backend_step.dependOn(&run_zio_backend_test.step);
    }

    // Only in Spider's own build: e2e/ is not part of the package
    // (build.zig.zon .paths), and its fixture folder is listed while this
    // file is configured (addMigrations), which an app's build must not do.
    if (b.isRoot()) {
        // test-e2e — real-socket tests against Server.listen() (the backend
        // of -Dio_backend). Has side effects (binds TCP listeners), so it's a separate
        // step from `test`.
        const e2e_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("e2e_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "spider", .module = mod },
                    .{ .name = "test_app_migrations", .module = migrationsModule(b, mod, "e2e/fixtures/app_migrations") },
                    .{ .name = "spider_build_options", .module = build_options_mod },
                },
            }),
        });
        const run_e2e_test = b.addRunArtifact(e2e_test);
        run_e2e_test.has_side_effects = true;
        const test_e2e_step = b.step("test-e2e", "Run end-to-end tests against a real listening Server");
        test_e2e_step.dependOn(&run_e2e_test.step);

        // bench-render — the template engine on a catalog page, single
        // thread (src/render/render_bench.zig). Use -Doptimize=ReleaseFast.
        const bench_render = b.addExecutable(.{
            .name = "spider-bench-render",
            .root_module = b.createModule(.{
                .root_source_file = b.path("render_bench_main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "spider", .module = mod }},
            }),
        });
        const run_bench_render = b.addRunArtifact(bench_render);
        run_bench_render.has_side_effects = true;
        b.step("bench-render", "Benchmark the template engine (use -Doptimize=ReleaseFast)").dependOn(&run_bench_render.step);

        // Elroy parity: the templates of src/render/elroy/fixtures.zig are
        // compiled by Elroy at build time and rendered both ways in
        // elroy_parity_test.zig (part of `zig build test`).
        const elroy_fixture_gen = b.addExecutable(.{
            .name = "spider-elroy-fixture-gen",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/elroy_fixture_gen.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
            }),
        });
        const run_elroy_gen = b.addRunArtifact(elroy_fixture_gen);
        const elroy_fixtures_src = run_elroy_gen.addOutputFileArg("elroy_fixtures.zig");
        const parity_translations_run = b.addRunArtifact(translations_tool);
        parity_translations_run.addDirectoryArg(b.path("src/i18n/testdata/good"));
        parity_translations_run.addArg("en");
        const parity_translations = parity_translations_run.addOutputFileArg("spider_translations.zig");
        const elroy_parity = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("elroy_parity_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "spider", .module = mod },
                    .{ .name = "elroy_fixtures", .module = b.createModule(.{
                        .root_source_file = elroy_fixtures_src,
                        .imports = &.{.{ .name = "spider", .module = mod }},
                    }) },
                    // Translations the cases render with (en, pt-BR, ru).
                    .{ .name = "translations_fixture", .module = b.createModule(.{ .root_source_file = parity_translations }) },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(elroy_parity).step);
    }

    // generate-templates lists what Elroy left to the interpreter, by
    // cause, and with --require-compiled ends the build.
    {
        const listed = b.addRunArtifact(gen_exe);
        listed.addDirectoryArg(b.path("src/render/elroy/testdata/fallback"));
        _ = listed.addOutputFileArg("embedded_templates.zig");
        listed.addArg("views");
        listed.expectStdErrMatch("(3 of 7 compiled by Elroy)");
        listed.expectStdErrMatch("4 template(s) render with the interpreter (the same HTML, slower):\n" ++
            "  views/Nav.html:2: `count()`: a condition that calls a function (an error in the interpreter too)\n" ++
            "    Nav, app, home\n" ++
            "  views/greeting.html:2: `ready()`: a condition that calls a function (an error in the interpreter too)\n" ++
            "    greeting\n");
        test_step.dependOn(&listed.step);

        const required = b.addRunArtifact(gen_exe);
        required.addDirectoryArg(b.path("src/render/elroy/testdata/fallback"));
        _ = required.addOutputFileArg("embedded_templates.zig");
        required.addArg("views");
        required.addArg("--require-compiled");
        required.expectExitCode(1);
        required.expectStdErrMatch("error: 4 template(s) are not compiled by Elroy");
        test_step.dependOn(&required.step);

        const clean = b.addRunArtifact(gen_exe);
        clean.addDirectoryArg(b.path("src/render/elroy/testdata/compiled"));
        _ = clean.addOutputFileArg("embedded_templates.zig");
        clean.addArg("views");
        clean.addArg("--require-compiled");
        clean.expectStdErrMatch("(2 of 2 compiled by Elroy)");
        test_step.dependOn(&clean.step);
    }

    // generate-translations on real files: the output of the good ones read
    // back as an app's translations (i18n_generator_test.zig), and the build
    // refused, with the file and the key, for the others.
    {
        const run_good = b.addRunArtifact(translations_tool);
        run_good.addDirectoryArg(b.path("src/i18n/testdata/good"));
        run_good.addArg("en");
        const generated = run_good.addOutputFileArg("spider_translations.zig");
        run_good.addArg("locales");
        run_good.expectStdErrMatch("locales/ru.json has no text for 4 key(s) of locales/en.json, shown in en: footer hello nav.home nav.posts");
        const generator_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("i18n_generator_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "spider", .module = mod },
                    .{ .name = "translations_fixture", .module = b.createModule(.{ .root_source_file = generated }) },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(generator_test).step);

        const refused = [_]struct { dir: []const u8, says: []const u8 }{
            .{ .dir = "unknown_key", .says = "locales/pt-BR.json: \"helo\" is not in locales/en.json (the default language)" },
            .{ .dir = "unknown_key", .says = "locales/pt-BR.json: \"hello\" uses {nme}, which locales/en.json does not give it" },
            .{ .dir = "bad_name", .says = "locales/english.json: the file name is not a language tag" },
        };
        for (refused) |r| {
            const run_bad = b.addRunArtifact(translations_tool);
            run_bad.addDirectoryArg(b.path(b.fmt("src/i18n/testdata/{s}", .{r.dir})));
            run_bad.addArg("en");
            _ = run_bad.addOutputFileArg("spider_translations.zig");
            run_bad.addArg("locales");
            run_bad.expectExitCode(1);
            run_bad.expectStdErrMatch(r.says);
            test_step.dependOn(&run_bad.step);
        }
    }

    // test-pacman — the HTTP client's own tests (modules/pacman). Most of
    // them call httpbingo.org, so they need network access.
    const pacman_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("modules/pacman/src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_pacman_test = b.addRunArtifact(pacman_test);
    run_pacman_test.has_side_effects = true;
    const test_pacman_step = b.step("test-pacman", "Run the HTTP client tests (needs network access)");
    test_pacman_step.dependOn(&run_pacman_test.step);

    // test-pacman-local — the HTTP client against scripted local servers
    // (timeouts, cut bodies, oversized responses). No network needed. Runs
    // on the backend chosen with -Dio_backend: zio by default, threaded
    // with -Dio_backend=threaded.
    {
        const local_opts = b.addOptions();
        local_opts.addOption(bool, "zio", io_backend == .zio);
        const local_mod = b.createModule(.{
            .root_source_file = b.path("modules/pacman/local_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "pacman", .module = pacman_dep.module("pacman") },
            },
        });
        local_mod.addOptions("local_test_options", local_opts);
        if (io_backend == .zio) {
            const zio_local_dep = b.dependency("zio", .{
                .target = target,
                .optimize = optimize,
                .backend = @as(?[]const u8, "epoll"),
            });
            local_mod.addImport("zio", zio_local_dep.module("zio"));
        }
        const pacman_local_test = b.addTest(.{ .root_module = local_mod });
        const run_pacman_local_test = b.addRunArtifact(pacman_local_test);
        run_pacman_local_test.has_side_effects = true;
        const test_pacman_local_step = b.step("test-pacman-local", "Run the HTTP client tests against scripted local servers (no network)");
        test_pacman_local_step.dependOn(&run_pacman_local_test.step);
    }

    // test-pg — pg wrapper integration tests (requires PostgreSQL)
    const pg_lib_mod = pg_dep.module("pg");

    const spider_core_mod = b.createModule(.{
        .root_source_file = b.path("src/spider_core_for_pg.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const pg_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("pg_test_root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "pg", .module = pg_lib_mod },
                .{ .name = "spider", .module = spider_core_mod },
            },
        }),
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });
    const run_pg_tests = b.addRunArtifact(pg_test);
    run_pg_tests.has_side_effects = true;
    const test_pg_step = b.step("test-pg", "Run pg wrapper integration tests");
    test_pg_step.dependOn(&run_pg_tests.step);

    // test-sqlite — sqlite wrapper tests (uses :memory:, no external DB needed)
    const zqlite_mod = zqlite_dep.module("zqlite");

    const sqlite_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("modules/sqlite/src/sqlite.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zqlite", .module = zqlite_mod },
                // sqlite.zig reads its settings through spider.env; the
                // tests get a stub that answers every key with its default.
                .{ .name = "spider", .module = b.createModule(.{
                    .root_source_file = b.path("modules/sqlite/src/test_env_stub.zig"),
                }) },
            },
        }),
    });
    const run_sqlite_tests = b.addRunArtifact(sqlite_test);
    const test_sqlite_step = b.step("test-sqlite", "Run sqlite tests");
    test_sqlite_step.dependOn(&run_sqlite_tests.step);

    // test-mssql — the SQL Server module's tests: unit tests, then the ones
    // that need a server, found through the MSSQL_* variables (a disposable
    // one: `docker compose -f docker-compose.mssql.yml up -d`). The driver's
    // own unit tests run too.
    const test_mssql_step = b.step("test-mssql", "Run the SQL Server module tests (requires SQL Server)");
    if (b.lazyDependency("mssql", .{ .target = target, .optimize = optimize })) |mssql_dep| {
        const mssql_driver = mssql_dep.module("mssql");
        const mssql_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("modules/mssql/src/mssql.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "mssql", .module = mssql_driver },
                    // Only spider.env is used: the pg tests' core shim has it.
                    .{ .name = "spider", .module = spider_core_mod },
                },
            }),
            .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
        });
        const run_mssql_tests = b.addRunArtifact(mssql_test);
        run_mssql_tests.has_side_effects = true;
        test_mssql_step.dependOn(&run_mssql_tests.step);
        const run_driver_tests = b.addRunArtifact(b.addTest(.{ .root_module = mssql_driver }));
        test_mssql_step.dependOn(&run_driver_tests.step);
    }

    // test-r2 — the R2 module's unit tests (signing, addresses, config;
    // nothing reaches the network). The module takes `*spider.Ctx` in its
    // API, so its tests get the real `spider` module.
    const r2_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("modules/r2/src/r2.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "spider", .module = mod },
                .{ .name = "pacman", .module = pacman_dep.module("pacman") },
            },
        }),
    });
    const test_r2_step = b.step("test-r2", "Run R2 module tests (no network)");
    test_r2_step.dependOn(&b.addRunArtifact(r2_test).step);

    // test-xlsx — the xlsx module's own unit tests (std only). They are
    // not part of `test`: the default build does not compile the module.
    const xlsx_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("modules/xlsx/src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_xlsx_step = b.step("test-xlsx", "Run xlsx module tests");
    test_xlsx_step.dependOn(&b.addRunArtifact(xlsx_test).step);

    // test-qrcode — the QR code module's own unit tests (std only), not
    // part of `test` for the same reason.
    const qrcode_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("modules/qrcode/src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_qrcode_step = b.step("test-qrcode", "Run QR code module tests");
    test_qrcode_step.dependOn(&b.addRunArtifact(qrcode_test).step);

    // test-dragonfly — the server package's own tests (std only). Its
    // build gives each part only the parts it may import, so this step
    // also proves the dependency rules of modules/dragonfly/docs/architecture.md.
    const test_dragonfly_step = b.step("test-dragonfly", "Run the Dragonfly server package tests");
    test_dragonfly_step.dependOn(&dragonfly_dep.builder.top_level_steps.get("test").?.step);

    // Every step (test, test-pg, test-sqlite, test-e2e, ...) first prunes
    // the cache: Zig never removes old outputs, and the suites run all day.
    const prune = b.addRunArtifact(manifest_tool);
    prune.has_side_effects = true;
    prune.setEnvironmentVariable("SPIDER_PRUNE_CACHE", "1");
    prune.setCwd(b.path("."));
    // Before any compile: one that ran first could find its cached output
    // removed under it (a removed output only costs a compile when the
    // cache is checked after the pruning).
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (b.top_level_steps.values()) |top| {
        if (std.mem.eql(u8, top.step.name, "uninstall")) continue;
        top.step.dependOn(&prune.step);
        pruneBeforeCompiles(b, &top.step, &prune.step, &manifest_tool.step, &seen);
    }
}
