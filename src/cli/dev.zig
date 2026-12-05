//! `spider dev`: build the app, run it, and replace it after every build
//! that succeeds.
//!
//! It supervises two child processes:
//!
//!   * the build: `zig build dev --watch` (incremental where Zig supports
//!     it). Zig watches the sources itself. The app's `dev` build step ends
//!     with `spider-dev-notify`, which writes where the new binary is to the
//!     file named by SPIDER_DEV_BUILT;
//!   * the app: a COPY of that binary. Never the binary itself — the
//!     incremental linker rewrites it in place, a running executable cannot
//!     be written to (`error: FileBusy`), and after that error the watch
//!     build stops rebuilding.
//!
//! A build that fails writes nothing, so the app that is running keeps
//! running; the compiler's errors go to the terminal.
//!
//! The app is started with SPIDER_DEV set. A Debug build of Spider then adds
//! a script to its HTML pages that reloads the browser when the process it
//! was talking to has been replaced (src/modules/dev_reload.zig).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const fs_utils = @import("fs_utils.zig");
const dev_errors = @import("dev_errors.zig");

/// The variable the build's notify tool reads (src/dev_notify_tool.zig).
pub const built_env = "SPIDER_DEV_BUILT";

/// Set for the app, to the path of the reload file: turns on the browser
/// reload in the server (src/modules/dev_reload.zig; Debug builds only).
pub const app_env = "SPIDER_DEV";
/// Set for the app with `--port`: the port listen() uses.
pub const app_port_env = "SPIDER_DEV_PORT";

/// Everything `spider dev` writes, inside the project's build cache.
const state_dir = ".zig-cache/spider-dev";
const built_file = state_dir ++ "/built";
/// Rewritten to ask the running app to reload its browsers.
const reload_file = state_dir ++ "/reload";
const lock_file = state_dir ++ "/pid";

/// What `spider dev` was asked on the command line.
pub const Args = struct {
    /// --port N: the port the app listens on, instead of its own.
    port: ?u16 = null,

    pub const Error = error{ UnknownOption, InvalidPort };

    /// `args` are the ones after `dev`. `bad` receives the offending one.
    pub fn parse(args: []const []const u8, bad: *[]const u8) Error!Args {
        var out: Args = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            const value: []const u8 = if (std.mem.startsWith(u8, arg, "--port=")) arg["--port=".len..] else if (std.mem.eql(u8, arg, "--port")) blk: {
                i += 1;
                if (i == args.len) {
                    bad.* = arg;
                    return error.InvalidPort;
                }
                break :blk args[i];
            } else {
                bad.* = arg;
                return error.UnknownOption;
            };
            const port = std.fmt.parseInt(u16, value, 10) catch 0;
            if (port == 0) {
                bad.* = value;
                return error.InvalidPort;
            }
            out.port = port;
        }
        return out;
    }
};

/// Whether an app's build.zig has the `dev` step `spider dev` builds.
pub fn hasDevStep(build_zig: []const u8) bool {
    return std.mem.indexOf(u8, build_zig, "devStep(") != null or
        std.mem.indexOf(u8, build_zig, "b.step(\"dev\"") != null;
}

const missing_dev_step =
    \\error: this project's build.zig has no `dev` step, which `spider dev` builds.
    \\
    \\Add to build.zig, after the executable (`exe`) is defined:
    \\
    \\    const spider_build = @import("spider");
    \\    _ = spider_build.devStep(b, spider_dep.artifact("spider-dev-notify"), exe, .{});
    \\
    \\With a Tailwind step (`css`), so stylesheet edits are picked up too:
    \\
    \\    const dev = spider_build.devStep(b, spider_dep.artifact("spider-dev-notify"), exe, .{
    \\        .assets = &.{"public/css/app.css"},
    \\    });
    \\    dev.step.dependOn(&css.step);
    \\    spider_build.watchSources(b, css, "src", &.{ ".css", ".html", ".js" });
    \\
    \\It needs Spider 0.9.0 or newer.
    \\
;

pub const Options = struct {
    /// The build command, run in the project root. Null: `zig build dev
    /// --watch`, plus `-fincremental` where Zig supports it.
    build_argv: ?[]const []const u8 = null,
    /// Set from outside (a signal, a test) to make the supervisor stop.
    stop: ?*std.atomic.Value(bool) = null,
    /// No progress lines (tests).
    quiet: bool = false,
    poll_ms: u32 = 30,
    /// How often the set of migrations and templates is checked. When a file
    /// is added, removed or renamed the build is started again: they are
    /// listed when build.zig is configured, and a running `zig build
    /// --watch` never configures again.
    files_check_ms: u32 = 1000,
    /// How long the build gets to exit after being asked to, before it is
    /// killed.
    grace_ms: u32 = 2000,
    /// The same for the app, and short: it is replaced on every build, and
    /// a server holding open connections (a browser's SSE or WebSocket) may
    /// take as long as it is given. Nothing of a development process is
    /// worth waiting for.
    app_grace_ms: u32 = 150,
    /// The port the app is told to listen on (SPIDER_DEV_PORT). Null: the
    /// app's own.
    port: ?u16 = null,
};

pub const Summary = struct {
    /// How many times an app process was started.
    starts: u32 = 0,
    /// How many times the running app was asked to reload its browsers.
    reloads: u32 = 0,
};

/// Incremental compilation is only supported by Zig 0.17 on x86_64 Linux.
pub const incremental_supported = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;

/// The build keeps a cache of its own, apart from the project's
/// `.zig-cache`. Another `zig build` in the project while `spider dev` runs
/// (`zig build test` in a second terminal) used to share it: the watching
/// build then rebuilt everything, and a file saved during that rebuild was
/// compiled half-written and never compiled again, so the app ran without
/// the change until the next save.
pub const build_cache_dir = ".zig-cache/dev";

const default_build_argv: []const []const u8 = if (incremental_supported)
    &.{ "zig", "build", "dev", "--watch", "-fincremental", "--cache-dir", build_cache_dir, "--error-style", "minimal", "--summary", "line" }
else
    &.{ "zig", "build", "dev", "--watch", "--cache-dir", build_cache_dir, "--error-style", "minimal", "--summary", "line" };

test "the build of spider dev has a cache of its own, inside the project's" {
    var found = false;
    for (default_build_argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--cache-dir")) {
            found = true;
            try std.testing.expectEqualStrings(build_cache_dir, default_build_argv[i + 1]);
        }
    }
    try std.testing.expect(found);
    // Inside .zig-cache: already ignored by git, removed with it.
    try std.testing.expect(std.mem.startsWith(u8, build_cache_dir, ".zig-cache/"));
    try std.testing.expect(!std.mem.eql(u8, build_cache_dir, state_dir));
}

var signal_stop: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    signal_stop.store(true, .release);
}

/// The command: supervises the project in the current directory until the
/// build exits or the user interrupts it.
pub fn run(io: Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, args: Args) anyerror!void {
    if (builtin.os.tag == .windows) {
        std.debug.print("error: `spider dev` does not run on Windows yet\n", .{});
        return error.Unsupported;
    }
    const root = fs_utils.findProjectRoot(io) catch {
        std.debug.print("error: no build.zig.zon here or above: run `spider dev` inside a project\n", .{});
        return error.NotAProjectRoot;
    };

    if (root.readFileAlloc(io, "build.zig", gpa, .limited(4 * 1024 * 1024))) |build_zig| {
        defer gpa.free(build_zig);
        if (!hasDevStep(build_zig)) {
            std.debug.print("{s}", .{missing_dev_step});
            return error.NoDevStep;
        }
    } else |_| {}

    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);

    _ = try supervise(io, gpa, root, environ, .{ .stop = &signal_stop, .port = args.port });
}

/// One child process and the task waiting for it to exit.
const Proc = struct {
    child: std.process.Child,
    pid: std.posix.pid_t,
    exited: std.atomic.Value(bool) = .init(false),
    term: std.process.Child.Term = .{ .unknown = 0 },
    waiter: Io.Future(void) = undefined,
    /// The task showing the process's error output, when it is piped.
    output: ?Io.Future(void) = null,

    fn start(io: Io, gpa: std.mem.Allocator, options: std.process.SpawnOptions) !*Proc {
        const proc = try gpa.create(Proc);
        errdefer gpa.destroy(proc);
        proc.* = .{ .child = try std.process.spawn(io, options), .pid = undefined };
        proc.pid = proc.child.id.?;
        // The error output is the task's to read and close, not wait()'s.
        if (proc.child.stderr) |file| {
            proc.child.stderr = null;
            proc.output = io.concurrent(showBuildOutput, .{ io, file }) catch null;
        }
        proc.waiter = io.concurrent(waitFor, .{ io, proc }) catch |err| {
            proc.child.kill(io);
            return err;
        };
        return proc;
    }

    fn waitFor(io: Io, proc: *Proc) void {
        proc.term = proc.child.wait(io) catch .{ .unknown = 0 };
        proc.exited.store(true, .release);
    }

    fn hasExited(proc: *const Proc) bool {
        return proc.exited.load(.acquire);
    }

    /// Asks the process to exit, kills it if it does not within `grace_ms`,
    /// and frees it. Returns once the process is gone.
    fn stop(proc: *Proc, io: Io, gpa: std.mem.Allocator, grace_ms: u32) void {
        if (!proc.hasExited()) {
            std.posix.kill(proc.pid, .TERM) catch {};
            var waited: u32 = 0;
            while (!proc.hasExited() and waited < grace_ms) : (waited += 10) {
                Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
            }
            if (!proc.hasExited()) std.posix.kill(proc.pid, .KILL) catch {};
        }
        proc.waiter.await(io);
        if (proc.output) |*output| output.await(io);
        gpa.destroy(proc);
    }
};

/// Copies the build's error output to ours, a template's error as one line
/// (dev_errors.zig).
fn showBuildOutput(io: Io, file: Io.File) void {
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var filter: dev_errors.Filter = .{};
    while (true) {
        const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                // Longer than the buffer: as it is.
                std.debug.print("{s}", .{reader.interface.buffered()});
                reader.interface.tossBuffered();
                continue;
            },
            else => return,
        } orelse return;
        if (filter.line(std.mem.trimEnd(u8, line, "\r"))) |shown| std.debug.print("{s}\n", .{shown});
    }
}

/// The build `spider dev` watches, its error output going through
/// showBuildOutput.
fn startBuild(io: Io, gpa: std.mem.Allocator, argv: []const []const u8, root: Io.Dir, env: *const std.process.Environ.Map) !*Proc {
    return Proc.start(io, gpa, .{ .argv = argv, .cwd = .{ .dir = root }, .environ_map = env, .stderr = .pipe });
}

/// Whether two files hold the same bytes. This is how a new build is told
/// from the same one reported again: the incremental linker rewrites the
/// binary through a memory mapping, which changes neither its size nor its
/// modification time, so only the contents can tell. Comparing is much
/// cheaper than hashing (about 0.2 s for a 900 MB binary against 2 s) and
/// stops at the first difference. An unreadable file is "not the same".
fn sameContents(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, path_a: []const u8, path_b: []const u8) bool {
    const file_a = dir.openFile(io, path_a, .{}) catch return false;
    defer file_a.close(io);
    const file_b = dir.openFile(io, path_b, .{}) catch return false;
    defer file_b.close(io);
    const stat_a = file_a.stat(io) catch return false;
    const stat_b = file_b.stat(io) catch return false;
    if (stat_a.size != stat_b.size) return false;

    const chunk = 4 * 1024 * 1024;
    const buf = gpa.alloc(u8, 2 * chunk) catch return false;
    defer gpa.free(buf);
    var reader_a = file_a.reader(io, &.{});
    var reader_b = file_b.reader(io, &.{});
    while (true) {
        const n_a = reader_a.interface.readSliceShort(buf[0..chunk]) catch return false;
        const n_b = reader_b.interface.readSliceShort(buf[chunk..]) catch return false;
        if (n_a != n_b) return false;
        if (n_a == 0) return true;
        if (!std.mem.eql(u8, buf[0..n_a], buf[chunk..][0..n_b])) return false;
    }
}

/// Copies `from` to `to` with plain reads and writes, keeping the mode.
/// Not `Dir.copyFile`: on a copy-on-write filesystem (btrfs) that asks the
/// kernel to clone the file, which first has to write out every page the
/// incremental linker just changed through its memory mapping — about two
/// seconds for a 900 MB binary. Reading comes straight from memory.
fn copyBinary(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, from: []const u8, to: []const u8) !void {
    const source = try dir.openFile(io, from, .{});
    defer source.close(io);
    const stat = try source.stat(io);
    const dest = try dir.createFile(io, to, .{ .permissions = stat.permissions });
    defer dest.close(io);

    const buf = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(buf);
    var reader = source.reader(io, &.{});
    var writer = dest.writer(io, &.{});
    while (true) {
        const n = try reader.interface.readSliceShort(buf);
        if (n == 0) break;
        try writer.interface.writeAll(buf[0..n]);
    }
    try writer.interface.flush();
}

/// What the notify tool wrote (src/dev_notify_tool.zig).
pub const Notice = struct {
    /// The built executable.
    exe: []const u8,
    /// A hash of what the page uses besides the binary; "-" when the build
    /// names nothing.
    assets: []const u8,
    /// A hash of the template files' names; "-" when the build names no
    /// template directory.
    template_names: []const u8,

    /// Line 1 is the executable, line 2 a stamp that changes on every
    /// build, line 3 the assets, line 4 the template names.
    pub fn parse(content: []const u8) ?Notice {
        if (std.mem.indexOfScalar(u8, content, '\n') == null) return null;
        var lines = std.mem.splitScalar(u8, content, '\n');
        const exe = std.mem.trim(u8, lines.next() orelse return null, " \r\t");
        if (exe.len == 0) return null;
        _ = lines.next();
        const assets = std.mem.trim(u8, lines.next() orelse "", " \r\t");
        const names = std.mem.trim(u8, lines.next() orelse "", " \r\t");
        return .{
            .exe = exe,
            .assets = if (assets.len == 0) "-" else assets,
            .template_names = if (names.len == 0) "-" else names,
        };
    }
};

fn say(opts: Options, comptime fmt: []const u8, args: anytype) void {
    if (opts.quiet) return;
    std.debug.print("[spider dev] " ++ fmt ++ "\n", args);
}

fn stopRequested(opts: Options) bool {
    return if (opts.stop) |flag| flag.load(.acquire) else false;
}

fn currentPid() std.posix.pid_t {
    return if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
}

/// Refuses to start when another `spider dev` is alive in this project:
/// two incremental builds on one cache crash each other.
fn takeLock(io: Io, gpa: std.mem.Allocator, root: Io.Dir, opts: Options) !void {
    if (root.readFileAlloc(io, lock_file, gpa, .limited(64))) |text| {
        defer gpa.free(text);
        const other = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \r\n\t"), 10) catch 0;
        if (other > 0 and other != currentPid()) {
            // Signal 0: nothing is sent, the call only says if the pid exists.
            if (std.posix.kill(other, @fromBackingInt(@intCast(0)))) |_| {
                if (!opts.quiet) std.debug.print("error: `spider dev` is already running in this project (pid {d})\n", .{other});
                return error.AlreadyRunning;
            } else |_| {}
        }
    } else |_| {}
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}\n", .{currentPid()}) catch unreachable;
    try fs_utils.writeFile(io, root, lock_file, text);
}

/// Runs the build and the app in `root` until the build exits or
/// `opts.stop` is set. Both processes are gone when it returns.
pub fn supervise(
    io: Io,
    gpa: std.mem.Allocator,
    root: Io.Dir,
    environ: *const std.process.Environ.Map,
    opts: Options,
) !Summary {
    try root.createDirPath(io, state_dir);
    try takeLock(io, gpa, root, opts);
    defer root.deleteFile(io, lock_file) catch {};

    // A notice left by an earlier run names a binary that may be gone.
    root.deleteFile(io, built_file) catch {};

    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = root_buf[0..try root.realPath(io, &root_buf)];
    const built_path = try std.fs.path.join(gpa, &.{ root_path, built_file });
    defer gpa.free(built_path);

    var build_env = try environ.clone(gpa);
    defer build_env.deinit();
    try build_env.put(built_env, built_path);

    var app_environ = try environ.clone(gpa);
    defer app_environ.deinit();
    const reload_path = try std.fs.path.join(gpa, &.{ root_path, reload_file });
    defer gpa.free(reload_path);
    try app_environ.put(app_env, reload_path);
    root.deleteFile(io, reload_file) catch {};
    var reloads: u32 = 0;
    var port_buf: [8]u8 = undefined;
    if (opts.port) |port| {
        try app_environ.put(app_port_env, std.fmt.bufPrint(&port_buf, "{d}", .{port}) catch unreachable);
    }

    // Piped, the build would drop its colors: asked for when ours are seen.
    var colored_argv: [default_build_argv.len + 2][]const u8 = undefined;
    @memcpy(colored_argv[0..default_build_argv.len], default_build_argv);
    colored_argv[default_build_argv.len..][0..2].* = .{ "--color", "on" };
    const in_terminal = Io.File.stderr().isTty(io) catch false;
    const build_argv = opts.build_argv orelse if (in_terminal) &colored_argv else default_build_argv;
    say(opts, "building ({s})", .{if (opts.build_argv == null and incremental_supported) "incremental" else "watch"});
    var build = startBuild(io, gpa, build_argv, root, &build_env) catch |err| {
        std.debug.print("error: could not start `{s}`: {s}\n", .{ build_argv[0], @errorName(err) });
        return err;
    };
    defer build.stop(io, gpa, opts.grace_ms);
    var listed_files = listedFilesSignature(io, gpa, root);
    var files_checked = Io.Timestamp.now(io, .awake);

    var summary: Summary = .{};
    var app: ?*Proc = null;
    defer if (app) |proc| proc.stop(io, gpa, opts.app_grace_ms);
    var app_exit_reported = false;
    // The notice the running app was started from.
    var seen: []u8 = try gpa.dupe(u8, "");
    defer gpa.free(seen);
    // The assets the running app's pages were last told about.
    var running_assets: []u8 = try gpa.dupe(u8, "");
    defer gpa.free(running_assets);
    // The template names the running app listed when it started.
    var running_names: []u8 = try gpa.dupe(u8, "");
    defer gpa.free(running_names);
    // The copy the running app executes; deleted when the next one starts.
    var running_copy: ?[]u8 = null;
    defer if (running_copy) |path| {
        root.deleteFile(io, path) catch {};
        gpa.free(path);
    };

    while (!stopRequested(opts)) {
        if (build.hasExited()) {
            say(opts, "the build process ended ({f})", .{build.term});
            break;
        }

        const notice: ?[]u8 = root.readFileAlloc(io, built_file, gpa, .limited(Io.Dir.max_path_bytes + 64)) catch null;
        if (notice) |content| fresh: {
            if (std.mem.eql(u8, content, seen)) {
                gpa.free(content);
                break :fresh;
            }
            gpa.free(seen);
            seen = content;
            const built = Notice.parse(content) orelse break :fresh;
            const noticed = Io.Timestamp.now(io, .awake);
            var compare_ms: i64 = 0;
            const exe = built.exe;
            root.access(io, exe, .{}) catch {
                say(opts, "the build reported {s}, which is not there", .{exe});
                break :fresh;
            };
            // A template was added, removed or renamed: the app listed them
            // when it started, so it is started again (same binary).
            const names_changed = !std.mem.eql(u8, built.template_names, running_names);
            if (app) |proc| {
                if (!proc.hasExited() and !names_changed) {
                    // What the page loads besides the binary changed (a
                    // template read from disk, the stylesheet): the browsers
                    // reload now. Checking the binary comes after, because
                    // it can take seconds (a 900 MB binary that turns out
                    // to be the same has to be read to the end) and a
                    // template edit should not wait for it.
                    if (!std.mem.eql(u8, built.assets, running_assets)) {
                        gpa.free(running_assets);
                        running_assets = try gpa.dupe(u8, built.assets);
                        reloads += 1;
                        var count_buf: [16]u8 = undefined;
                        const count = std.fmt.bufPrint(&count_buf, "{d}\n", .{reloads}) catch unreachable;
                        fs_utils.writeFile(io, root, reload_file, count) catch {};
                        summary.reloads += 1;
                        say(opts, "page changed: reloading the browser", .{});
                    }
                    // The build can report the same binary more than once
                    // (an editor's save is often two file events, so two
                    // builds): that is not a new build.
                    const checking = Io.Timestamp.now(io, .awake);
                    const unchanged = if (running_copy) |copy| sameContents(io, gpa, root, exe, copy) else false;
                    compare_ms = checking.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
                    if (unchanged) break :fresh;
                }
            }

            if (app) |proc| {
                proc.stop(io, gpa, opts.app_grace_ms);
                app = null;
            }
            const stopped = Io.Timestamp.now(io, .awake);
            const copy = try std.fmt.allocPrint(gpa, "{s}/app-{d}", .{ state_dir, summary.starts + 1 });
            errdefer gpa.free(copy);
            copyBinary(io, gpa, root, exe, copy) catch |err| {
                say(opts, "could not copy {s}: {s}", .{ exe, @errorName(err) });
                gpa.free(copy);
                break :fresh;
            };
            if (running_copy) |old| {
                root.deleteFile(io, old) catch {};
                gpa.free(old);
            }
            running_copy = copy;
            gpa.free(running_assets);
            running_assets = try gpa.dupe(u8, built.assets);
            gpa.free(running_names);
            running_names = try gpa.dupe(u8, built.template_names);

            const copy_abs = try std.fs.path.join(gpa, &.{ root_path, copy });
            defer gpa.free(copy_abs);
            app = Proc.start(io, gpa, .{
                .argv = &.{copy_abs},
                .cwd = .{ .dir = root },
                .environ_map = &app_environ,
            }) catch |err| {
                say(opts, "could not start the app: {s}", .{@errorName(err)});
                break :fresh;
            };
            summary.starts += 1;
            app_exit_reported = false;
            // Comparing and copying the binary and stopping the old
            // process: what `spider dev` adds to the build time.
            const copied = Io.Timestamp.now(io, .awake);
            const swap_ms = noticed.durationTo(copied).toMilliseconds();
            const copy_ms = stopped.durationTo(copied).toMilliseconds();
            const stop_ms = swap_ms - copy_ms - compare_ms;
            if (opts.port) |port| {
                say(opts, "app started on http://127.0.0.1:{d} (build {d}, swapped in {d} ms: compare {d}, stop {d}, copy {d})", .{ port, summary.starts, swap_ms, compare_ms, stop_ms, copy_ms });
            } else {
                say(opts, "app started (build {d}, swapped in {d} ms: compare {d}, stop {d}, copy {d})", .{ summary.starts, swap_ms, compare_ms, stop_ms, copy_ms });
            }
        }

        if (app) |proc| {
            if (proc.hasExited() and !app_exit_reported) {
                app_exit_reported = true;
                say(opts, "the app exited ({f}); waiting for the next build", .{proc.term});
            }
        }

        if (files_checked.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() >= opts.files_check_ms) {
            files_checked = Io.Timestamp.now(io, .awake);
            const now_files = listedFilesSignature(io, gpa, root);
            if (now_files != listed_files) {
                listed_files = now_files;
                say(opts, "a template or a migration was added or removed: starting the build again (it lists them when configured)", .{});
                build.stop(io, gpa, opts.grace_ms);
                build = startBuild(io, gpa, build_argv, root, &build_env) catch |err| {
                    std.debug.print("error: could not start `{s}`: {s}\n", .{ build_argv[0], @errorName(err) });
                    return err;
                };
            }
        }

        Io.sleep(io, .fromMilliseconds(opts.poll_ms), .awake) catch break;
    }

    return summary;
}

/// Which files the build lists when it is configured there are, the
/// migrations and the templates (paths only, in any order): a value that
/// changes when one is added, removed or renamed, and not when one is edited.
fn listedFilesSignature(io: Io, gpa: std.mem.Allocator, root: Io.Dir) u64 {
    const extensions = [_][]const u8{ ".sql", ".html", ".md" };
    var sum: u64 = 0;
    var count: u64 = 0;
    for ([_][]const u8{ "src", "views" }) |folder| {
        var dir = root.openDir(io, folder, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = dir.walk(gpa) catch return 0;
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            const is_listed = for (extensions) |extension| {
                if (std.mem.endsWith(u8, entry.basename, extension)) break true;
            } else false;
            if (!is_listed) continue;
            // Order-independent: the walk order is the file system's.
            sum +%= std.hash.Wyhash.hash(0, entry.path);
            count += 1;
        }
    }
    return sum ^ (count *% 0x9E3779B97F4A7C15);
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "Args.parse: --port, and nothing else" {
    var bad: []const u8 = "";
    try testing.expectEqual(@as(?u16, null), (try Args.parse(&.{}, &bad)).port);
    try testing.expectEqual(@as(?u16, 4000), (try Args.parse(&.{ "--port", "4000" }, &bad)).port);
    try testing.expectEqual(@as(?u16, 4001), (try Args.parse(&.{"--port=4001"}, &bad)).port);
    try testing.expectError(error.InvalidPort, Args.parse(&.{ "--port", "abc" }, &bad));
    try testing.expectEqualStrings("abc", bad);
    try testing.expectError(error.InvalidPort, Args.parse(&.{"--port"}, &bad));
    try testing.expectError(error.InvalidPort, Args.parse(&.{"--port=0"}, &bad));
    try testing.expectError(error.UnknownOption, Args.parse(&.{"--watch"}, &bad));
    try testing.expectEqualStrings("--watch", bad);
}

test "hasDevStep: the helper, or a step named dev written by hand" {
    try testing.expect(hasDevStep("    _ = spider_build.devStep(b, tool, exe, .{});\n"));
    try testing.expect(hasDevStep("    const dev = b.step(\"dev\", \"mine\");\n"));
    try testing.expect(!hasDevStep("    const run_step = b.step(\"run\", \"Run the app\");\n"));
    try testing.expect(!hasDevStep(""));
}

test "supervise: --port reaches the app as SPIDER_DEV_PORT" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(
        \\printf '#!/bin/sh\necho "port=$SPIDER_DEV_PORT" > app-port\nwhile :; do sleep 0.05; done\n' > bin-p; chmod +x bin-p
        \\
    ++ script_prelude ++
        \\notify p 1
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    fx.port = 4123;
    try fx.start();
    try fx.expectFile("app-port", "port=4123\n");
    _ = try fx.finish();
}

test "Notice.parse: the executable and the assets" {
    const full = Notice.parse("/p/.zig-cache/o/abc/app\n17\n00ff00ff00ff00ff\n").?;
    try testing.expectEqualStrings("/p/.zig-cache/o/abc/app", full.exe);
    try testing.expectEqualStrings("00ff00ff00ff00ff", full.assets);
    // A build that names no assets, and the two-line notice of an older tool.
    try testing.expectEqualStrings("-", Notice.parse("/p/app\n17\n-\n").?.assets);
    try testing.expectEqualStrings("-", full.template_names);
    try testing.expectEqualStrings("abcd", Notice.parse("/p/app\n17\nffff\nabcd\n").?.template_names);
    try testing.expectEqualStrings("-", Notice.parse("/p/app\n17\n").?.assets);
    try testing.expectEqual(@as(?Notice, null), Notice.parse(""));
    try testing.expectEqual(@as(?Notice, null), Notice.parse("no newline yet"));
    try testing.expectEqual(@as(?Notice, null), Notice.parse("\n17\n"));
}

/// A project directory with a scripted "build": a shell script that plays
/// the notify tool's part, so the supervisor is tested without compiling
/// anything.
const Fixture = struct {
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    stop: std.atomic.Value(bool) = .init(false),
    task: Io.Future(anyerror!Summary) = undefined,
    /// The supervisor task is running and nobody awaited it yet.
    running: bool = false,
    port: ?u16 = null,

    fn init(build_script: []const u8) !*Fixture {
        const io = testing.io;
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.* = .{ .tmp = testing.tmpDir(.{}), .env = try testing.environ.createMap(testing.allocator) };
        try fs_utils.writeFile(io, self.tmp.dir, "build.sh", build_script);
        return self;
    }

    fn start(self: *Fixture) !void {
        self.task = try testing.io.concurrent(superviseForTest, .{self});
        self.running = true;
    }

    fn superviseForTest(self: *Fixture) anyerror!Summary {
        return supervise(testing.io, testing.allocator, self.tmp.dir, &self.env, .{
            .build_argv = &.{ "sh", "build.sh" },
            .stop = &self.stop,
            .quiet = true,
            .poll_ms = 5,
            .files_check_ms = 20,
            .grace_ms = 1000,
            .port = self.port,
        });
    }

    /// Waits until `path` holds exactly `expected` (the scripted apps
    /// append a line when they start).
    fn expectFile(self: *Fixture, path: []const u8, expected: []const u8) !void {
        var waited: u32 = 0;
        while (waited < 5000) : (waited += 10) {
            if (self.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(4096))) |text| {
                defer testing.allocator.free(text);
                if (std.mem.eql(u8, text, expected)) return;
            } else |_| {}
            Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
        }
        const got = self.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(4096)) catch try testing.allocator.dupe(u8, "<missing>");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(expected, got);
    }

    fn finish(self: *Fixture) !Summary {
        self.stop.store(true, .release);
        return self.join();
    }

    /// Waits for the supervisor to return by itself.
    fn join(self: *Fixture) !Summary {
        self.running = false;
        return self.task.await(testing.io);
    }

    fn deinit(self: *Fixture) void {
        // A test that failed halfway: stop the processes it left running.
        if (self.running) _ = self.finish() catch {};
        self.env.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }
};

/// Shell for a scripted build: `app NAME` writes an executable that logs
/// NAME to runs.log and then stays up (a shell loop, so the process keeps
/// the path it was started from in its command line); `notify NAME` is what
/// the notify tool does.
const script_prelude =
    \\app() { printf '#!/bin/sh\necho %s >> runs.log\ncase "$SPIDER_DEV" in */.zig-cache/spider-dev/reload) echo dev=reload-file > app-env;; *) echo "dev=$SPIDER_DEV" > app-env;; esac\nwhile :; do sleep 0.05; done\n' "$1" > "bin-$1"; chmod +x "bin-$1"; }
    \\notify() { printf '%s\n%s\n%s\n%s\n' "$PWD/bin-$1" "$2" "${3:--}" "${4:--}" > "$SPIDER_DEV_BUILT.tmp"; mv "$SPIDER_DEV_BUILT.tmp" "$SPIDER_DEV_BUILT"; }
    \\
;

fn processesRunning(needle: []const u8) !usize {
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "pgrep", "-f", needle } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    return std.mem.count(u8, result.stdout, "\n");
}

test "supervise: starts the app on a build notice and replaces it on the next one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\app two; notify two 2
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    // The app is told it runs under `spider dev`, and where reload
    // requests will show up.
    try fx.expectFile("app-env", "dev=reload-file\n");
    // The app runs from a copy, not from the file the build wrote.
    try fx.tmp.dir.access(testing.io, state_dir ++ "/app-1", .{});

    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile("runs.log", "one\ntwo\n");

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 2), summary.starts);

    // Nothing is left behind: no app, no build, no copies, no lock.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try fx.tmp.dir.realPath(testing.io, &path_buf)];
    try testing.expectEqual(@as(usize, 0), try processesRunning(dir_path));
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(testing.io, state_dir ++ "/app-1", .{}));
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(testing.io, state_dir ++ "/app-2", .{}));
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(testing.io, lock_file, .{}));
}

test "supervise: the same binary reported twice does not restart the app" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\notify one 2
        \\echo again > build-result
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile("build-result", "again\n");
    Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch {};

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 1), summary.starts);
    try fx.expectFile("runs.log", "one\n");
}

test "supervise: same binary, new assets: the app stays and is asked to reload" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1 aaaa
        \\while [ ! -f go ]; do sleep 0.02; done
        \\notify one 2 bbbb
        \\while [ ! -f go2 ]; do sleep 0.02; done
        \\notify one 3 bbbb
        \\echo done > build-result
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    // Nothing to reload yet.
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(testing.io, reload_file, .{}));

    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile(reload_file, "1\n");

    // The same assets again (a save is often two builds): no second request.
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go2", "");
    try fx.expectFile("build-result", "done\n");
    Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch {};
    try fx.expectFile(reload_file, "1\n");

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 1), summary.starts);
    try testing.expectEqual(@as(u32, 1), summary.reloads);
    try fx.expectFile("runs.log", "one\n");
}

test "supervise: same binary, a template added: the app is started again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The fourth field is the hash of the template names.
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1 aaaa n1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\notify one 2 bbbb n2
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    // The same executable runs a second time.
    try fx.expectFile("runs.log", "one\none\n");

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 2), summary.starts);
}

test "supervise: a new binary at the same path, with the same size, restarts the app" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // What an incremental build does: same file, same size, new contents.
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\app two; cat bin-two > bin-one; notify one 2
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile("runs.log", "one\ntwo\n");

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 2), summary.starts);
}

test "supervise: an app that will not stop when asked is replaced anyway, quickly" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The first app ignores SIGTERM, as a server draining its connections
    // would for a while.
    const fx = try Fixture.init(
        \\printf '#!/bin/sh\ntrap "" TERM\necho stubborn >> runs.log\nwhile :; do sleep 0.05; done\n' > bin-stubborn; chmod +x bin-stubborn
        \\
    ++ script_prelude ++
        \\notify stubborn 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\app two; notify two 2
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "stubborn\n");
    const asked = Io.Timestamp.now(testing.io, .awake);
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile("runs.log", "stubborn\ntwo\n");
    const took_ms = asked.durationTo(Io.Timestamp.now(testing.io, .awake)).toMilliseconds();
    // Far below the build's two-second grace.
    try testing.expect(took_ms < 1000);

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 2), summary.starts);
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try fx.tmp.dir.realPath(testing.io, &path_buf)];
    try testing.expectEqual(@as(usize, 0), try processesRunning(dir_path));
}

test "supervise: a build that fails leaves the running app alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A failed build writes no notice: the second "build" only reports.
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\echo failed > build-result
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile("build-result", "failed\n");
    Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch {};

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try fx.tmp.dir.realPath(testing.io, &path_buf)];
    const app_copy = try std.fs.path.join(testing.allocator, &.{ dir_path, state_dir, "app-1" });
    defer testing.allocator.free(app_copy);
    try testing.expectEqual(@as(usize, 1), try processesRunning(app_copy));

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 1), summary.starts);
    try fx.expectFile("runs.log", "one\n");
}

test "supervise: an app that exits by itself is started again by the next build" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(
        \\printf '#!/bin/sh\necho crashed >> runs.log\nexit 3\n' > bin-crash; chmod +x bin-crash
        \\
    ++ script_prelude ++
        \\notify crash 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\app two; notify two 2
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "crashed\n");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    try fx.expectFile("runs.log", "crashed\ntwo\n");

    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 2), summary.starts);
}

test "supervise: returns when the build process ends" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\while [ ! -f go ]; do sleep 0.02; done
        \\exit 1
        \\
    );
    defer fx.deinit();
    try fx.start();

    try fx.expectFile("runs.log", "one\n");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "go", "");
    // Not stopped from outside: the supervisor notices the build is gone.
    const summary = try fx.join();
    try testing.expectEqual(@as(u32, 1), summary.starts);

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try fx.tmp.dir.realPath(testing.io, &path_buf)];
    try testing.expectEqual(@as(usize, 0), try processesRunning(dir_path));
}

test "supervise: a second one in the same project is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\exec sleep 30
        \\
    );
    defer fx.deinit();

    // A live process that is not this one holds the lock.
    var holder = try std.process.spawn(testing.io, .{ .argv = &.{ "sleep", "30" } });
    defer holder.kill(testing.io);
    var buf: [32]u8 = undefined;
    try fx.tmp.dir.createDirPath(testing.io, state_dir);
    try fs_utils.writeFile(testing.io, fx.tmp.dir, lock_file, try std.fmt.bufPrint(&buf, "{d}\n", .{holder.id.?}));

    try testing.expectError(error.AlreadyRunning, Fixture.superviseForTest(fx));
    // The other one's lock is not removed.
    try fx.tmp.dir.access(testing.io, lock_file, .{});
}

test "supervise: a lock left by a dead process is taken over" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\app one; notify one 1
        \\exec sleep 30
        \\
    );
    defer fx.deinit();

    var dead = try std.process.spawn(testing.io, .{ .argv = &.{"true"} });
    const dead_pid = dead.id.?;
    _ = try dead.wait(testing.io);
    var buf: [32]u8 = undefined;
    try fx.tmp.dir.createDirPath(testing.io, state_dir);
    try fs_utils.writeFile(testing.io, fx.tmp.dir, lock_file, try std.fmt.bufPrint(&buf, "{d}\n", .{dead_pid}));

    try fx.start();
    try fx.expectFile("runs.log", "one\n");
    const summary = try fx.finish();
    try testing.expectEqual(@as(u32, 1), summary.starts);
}

test "supervise: a migration file added or removed under src restarts the build, so its list is fresh" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // addMigrations lists the .sql files when build.zig is configured, and a
    // running `zig build --watch` never configures again: the build is
    // started again when the set of files changes. Each start logs a line.
    const fx = try Fixture.init(script_prelude ++
        \\echo b >> builds.log
        \\app one; notify one 1
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(testing.io, "src/core/db/migrations");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "src/core/db/migrations/0001_a.sql", "SELECT 1;\n");
    try fx.start();
    try fx.expectFile("builds.log", "b\n");

    try fs_utils.writeFile(testing.io, fx.tmp.dir, "src/core/db/migrations/0002_b.sql", "SELECT 2;\n");
    try fx.expectFile("builds.log", "b\nb\n");

    // Editing a file the build already has is the watch's job: no restart.
    // Nor does a .sql outside src (a cache, a dump).
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "src/core/db/migrations/0002_b.sql", "SELECT 22;\n");
    try fx.tmp.dir.createDirPath(testing.io, ".zig-cache");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, ".zig-cache/x.sql", "SELECT 3;\n");
    Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    try fx.expectFile("builds.log", "b\nb\n");

    try fx.tmp.dir.deleteFile(testing.io, "src/core/db/migrations/0002_b.sql");
    try fx.expectFile("builds.log", "b\nb\nb\n");

    _ = try fx.finish();
}

test "supervise: a template added or removed restarts the build, so c.view finds it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fx = try Fixture.init(script_prelude ++
        \\echo b >> builds.log
        \\app one; notify one 1
        \\exec sleep 30
        \\
    );
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(testing.io, "src/features/home/views");
    try fx.start();
    try fx.expectFile("builds.log", "b\n");

    try fx.tmp.dir.createDirPath(testing.io, "src/features/books/views");
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "src/features/books/views/page.html", "<p></p>\n");
    try fx.expectFile("builds.log", "b\nb\n");

    // Editing one is the watch's job: no restart.
    try fs_utils.writeFile(testing.io, fx.tmp.dir, "src/features/books/views/page.html", "<b></b>\n");
    Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
    try fx.expectFile("builds.log", "b\nb\n");

    try fx.tmp.dir.deleteFile(testing.io, "src/features/books/views/page.html");
    try fx.expectFile("builds.log", "b\nb\nb\n");

    _ = try fx.finish();
}
