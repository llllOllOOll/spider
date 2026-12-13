//! The server: a configuration checked before any socket opens, the
//! connections it accepts, and Shutdown.
//!
//! It serves with one worker or several (`Settings.workers`). Each worker
//! accepts for itself: on Linux, bound to an address, every worker has a
//! listening socket of its own on the same port and the kernel shares the
//! connections out. A socket the caller opened gets one more on its
//! address for every other worker, when it was opened so that this is
//! allowed. Elsewhere, and when it is not, the workers accept from one
//! socket.
//!
//! May import: worker, limits, memory, events, runtime. The rule is enforced by build.zig.
const std = @import("std");
const builtin = @import("builtin");
const worker = @import("worker");
const limits = @import("limits");
const memory = @import("memory");
const events = @import("events");
const runtime = @import("runtime");

/// Where the server accepts connections.
pub const Listen = union(enum) {
    /// An address it binds; port 0 for any free port.
    address: std.Io.net.IpAddress,
    /// A socket the caller opened (TCP or Unix); the server closes it.
    listener: std.Io.net.Server,
};

/// Where the server's tasks run, for an embedder whose runtime keeps a
/// task on its thread (see `Settings.placement`).
pub const Placement = runtime.Placement;

/// What the server is told besides its configuration.
pub const Settings = struct {
    listen: Listen,
    /// Where its events go.
    events: events.Sink = .{},
    /// How many workers serve; each accepts connections and owns the ones
    /// it accepted. 0 counts as 1.
    workers: usize = 1,
    /// Where the tasks run, when the runtime lets the embedder say: each
    /// worker then keeps to one thread, worker N on thread N, and shares
    /// nothing it has to lock. Give as many threads as workers.
    placement: Placement = .{},
};

/// Whether each worker gets a listening socket of its own on the port:
/// where the kernel shares new connections out among them.
const socket_per_worker = builtin.os.tag == .linux;

/// A server for the application type `App`, whose `serve(*App, *Request,
/// *Response) !void` answers every request.
///
/// ```zig
/// var server: dragonfly.server.Server(App) = undefined;
/// try server.init(gpa, io, &app, try limits.validate(.{}), .{ .listen = .{ .address = address } });
/// defer server.deinit();
/// try server.run(); // until another task calls server.shutdown()
/// ```
pub fn Server(comptime App: type) type {
    return struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        /// One for every worker, or one they all accept from.
        listeners: []std.Io.net.Server,
        listening: bool,
        drain_ms: i64,
        shared: worker.Shared,
        workers: []Worker,
        tasks: []Tasks,
        placement: runtime.Placement,
        /// Shutdown calls so far.
        signals: std.atomic.Value(u32) = .init(0),
        stopping: std.Io.Event = .unset,

        const Self = @This();
        const Worker = worker.Worker(App);

        /// A worker's two tasks while the server runs, each alone in its
        /// group: accepting ends before the worker drains, the tick after.
        const Tasks = struct {
            accepting: std.Io.Group = .init,
            ticking: std.Io.Group = .init,
        };

        /// Opens the listening sockets; `self` must not move afterwards.
        /// Fails when the address cannot be bound.
        pub fn init(self: *Self, gpa: std.mem.Allocator, io: std.Io, app: *App, config: limits.Valid, settings: Settings) !void {
            const count = @max(settings.workers, 1);
            const workers = try gpa.alloc(Worker, count);
            errdefer gpa.free(workers);
            const tasks = try gpa.alloc(Tasks, count);
            errdefer gpa.free(tasks);
            const listeners = try open(gpa, io, settings.listen, count);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .listeners = listeners,
                .listening = true,
                .drain_ms = config.config.deadlines.drain_ms,
                .shared = .{ .budget = .{ .limit = config.config.limits.memory_bytes } },
                .workers = workers,
                .tasks = tasks,
                .placement = settings.placement,
            };
            for (workers, tasks, 0..) |*each, *task, index| {
                each.init(gpa, io, app, config.config, settings.events, &self.shared, settings.placement);
                each.listener = self.listenerOf(index);
                task.* = .{};
            }
        }

        /// The sockets the workers accept from: one each where the kernel
        /// shares connections out, one for all otherwise.
        fn open(gpa: std.mem.Allocator, io: std.Io, listen: Listen, workers: usize) ![]std.Io.net.Server {
            const address = switch (listen) {
                .address => |address| address,
                .listener => |listener| {
                    if (siblings(gpa, io, listener, workers)) |listeners| return listeners;
                    const listeners = try gpa.alloc(std.Io.net.Server, 1);
                    listeners[0] = listener;
                    return listeners;
                },
            };
            const listeners = try gpa.alloc(std.Io.net.Server, if (socket_per_worker) workers else 1);
            errdefer gpa.free(listeners);
            var opened: usize = 0;
            errdefer for (listeners[0..opened]) |*listener| listener.deinit(io);
            // The first socket decides the port when any free one was
            // asked for; the others bind the same.
            var bound = address;
            for (listeners) |*listener| {
                listener.* = try bound.listen(io, .{ .reuse_address = true });
                bound = listener.socket.address;
                opened += 1;
            }
            return listeners;
        }

        /// The caller's socket and one more on its address for every other
        /// worker; null when that cannot be done (one worker, a system
        /// that would not share the connections out, a Unix socket, a
        /// socket opened without address reuse) and all accept from it.
        fn siblings(gpa: std.mem.Allocator, io: std.Io, first: std.Io.net.Server, workers: usize) ?[]std.Io.net.Server {
            if (!socket_per_worker or workers == 1) return null;
            const address = first.socket.address;
            if (address.getPort() == 0) return null;
            const listeners = gpa.alloc(std.Io.net.Server, workers) catch return null;
            listeners[0] = first;
            var opened: usize = 1;
            for (listeners[1..]) |*listener| {
                listener.* = address.listen(io, .{ .reuse_address = true }) catch {
                    for (listeners[1..opened]) |*extra| extra.deinit(io);
                    gpa.free(listeners);
                    return null;
                };
                opened += 1;
            }
            return listeners;
        }

        fn listenerOf(self: *Self, index: usize) *std.Io.net.Server {
            return &self.listeners[if (self.listeners.len == 1) 0 else index];
        }

        /// The port it listens on.
        pub fn port(self: *const Self) u16 {
            return self.listeners[0].socket.address.getPort();
        }

        /// Serves until Shutdown has finished: accepting stopped and every
        /// connection ended. Fails when the runtime cannot run a worker's
        /// accept loop or tick as a task of its own.
        pub fn run(self: *Self) std.Io.ConcurrentError!void {
            var started: usize = 0;
            errdefer self.stopTasks(started);
            for (self.workers, self.tasks, 0..) |*each, *tasks, index| {
                try self.placement.startOn(self.io, index, &tasks.accepting, Worker, Worker.accept, each);
                started += 1;
                try self.placement.startOn(self.io, index, &tasks.ticking, Worker, Worker.tick, each);
            }
            self.stopping.waitUncancelable(self.io);
            runtime.keepCancelSignal();
            for (self.tasks) |*tasks| tasks.accepting.cancel(self.io);
            self.closeListeners();

            for (self.workers) |*each| each.drain();
            if (!self.drainedWithin(self.drain_ms)) self.cancelLeft();
            for (self.workers) |*each| each.wait();
            runtime.keepCancelSignal();
            for (self.tasks) |*tasks| tasks.ticking.cancel(self.io);
            for (self.workers) |*each| each.finish();
        }

        /// Ends the tasks of the first `started` workers: `run` could not
        /// start them all. A group with no task ends at once.
        fn stopTasks(self: *Self, started: usize) void {
            runtime.keepCancelSignal();
            for (self.tasks[0..started]) |*tasks| {
                tasks.accepting.cancel(self.io);
                tasks.ticking.cancel(self.io);
            }
        }

        /// Waits for every worker's last connection; false when `ms`
        /// passed first. The workers share the one deadline.
        fn drainedWithin(self: *Self, ms: i64) bool {
            const began: std.Io.Clock.Timestamp = .now(self.io, .awake);
            for (self.workers) |*each| {
                const passed = began.durationTo(.now(self.io, .awake)).raw.toMilliseconds();
                if (!each.waitDrained(@max(ms - passed, 0))) return false;
            }
            return true;
        }

        fn cancelLeft(self: *Self) void {
            for (self.workers) |*each| each.cancelLeft();
        }

        fn closeListeners(self: *Self) void {
            for (self.listeners) |*listener| listener.deinit(self.io);
            self.listening = false;
        }

        /// Shutdown, from any task. The first call stops accepting,
        /// answers the requests in flight with Connection: close and ends
        /// the idle connections; the requests left when
        /// `deadlines.drain_ms` passes are canceled. A second call cancels
        /// them at once.
        pub fn shutdown(self: *Self) void {
            if (self.signals.fetchAdd(1, .acq_rel) == 0) {
                self.stopping.set(self.io);
            } else {
                self.cancelLeft();
            }
        }

        /// Connections open now, in every worker.
        pub fn connectionsOpen(self: *const Self) u32 {
            return self.shared.connections.load(.acquire);
        }

        /// Connections holding buffers now.
        pub fn buffersLent(self: *const Self) usize {
            var total: usize = 0;
            for (self.workers) |*each| total += each.buffersLent();
            return total;
        }

        /// Request memory the open connections keep between requests.
        pub fn requestMemoryKept(self: *Self) usize {
            var total: usize = 0;
            for (self.workers) |*each| total += each.requestMemoryKept();
            return total;
        }

        /// Bytes held of `limits.memory_bytes`.
        pub fn memoryInUse(self: *const Self) u64 {
            return self.shared.budget.inUse();
        }

        /// Frees what `init` took. Call after `run` returned.
        pub fn deinit(self: *Self) void {
            if (self.listening) self.closeListeners();
            for (self.workers) |*each| each.deinit();
            self.gpa.free(self.listeners);
            self.gpa.free(self.tasks);
            self.gpa.free(self.workers);
        }
    };
}
