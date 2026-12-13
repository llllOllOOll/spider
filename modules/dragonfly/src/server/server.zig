//! The server: a configuration checked before any socket opens, the
//! connections it accepts, and Shutdown.
//!
//! May import: worker, limits, memory, events, runtime. The rule is enforced by build.zig.
const std = @import("std");
const worker = @import("worker");
const limits = @import("limits");
const events = @import("events");
const runtime = @import("runtime");

/// Where the server accepts connections.
pub const Listen = union(enum) {
    /// An address it binds; port 0 for any free port.
    address: std.Io.net.IpAddress,
    /// A socket the caller opened (TCP or Unix); the server closes it.
    listener: std.Io.net.Server,
};

/// What the server is told besides its configuration.
pub const Settings = struct {
    listen: Listen,
    /// Where its events go.
    events: events.Sink = .{},
};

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
        io: std.Io,
        listener: std.Io.net.Server,
        listening: bool,
        drain_ms: i64,
        worker: worker.Worker(App),
        /// Shutdown calls so far.
        signals: std.atomic.Value(u32) = .init(0),
        stopping: std.Io.Event = .unset,

        const Self = @This();

        /// Opens the listening socket; `self` must not move afterwards.
        /// Fails when the address cannot be bound.
        pub fn init(self: *Self, gpa: std.mem.Allocator, io: std.Io, app: *App, config: limits.Valid, settings: Settings) !void {
            self.* = .{
                .io = io,
                .listener = switch (settings.listen) {
                    .address => |address| try address.listen(io, .{ .reuse_address = true }),
                    .listener => |listener| listener,
                },
                .listening = true,
                .drain_ms = config.config.deadlines.drain_ms,
                .worker = undefined,
            };
            self.worker.init(gpa, io, app, config.config, settings.events);
        }

        /// The port it listens on.
        pub fn port(self: *const Self) u16 {
            return self.listener.socket.address.getPort();
        }

        /// Serves until Shutdown has finished: accepting stopped and every
        /// connection ended. Fails when the runtime cannot run the accept
        /// loop as a task of its own.
        pub fn run(self: *Self) std.Io.ConcurrentError!void {
            var accepting = try self.io.concurrent(worker.Worker(App).accept, .{ &self.worker, &self.listener });
            var ticking = self.io.concurrent(worker.Worker(App).tick, .{&self.worker}) catch |err| {
                accepting.cancel(self.io);
                return err;
            };
            defer {
                runtime.keepCancelSignal();
                ticking.cancel(self.io);
            }
            self.stopping.waitUncancelable(self.io);
            runtime.keepCancelSignal();
            accepting.cancel(self.io);
            self.listener.deinit(self.io);
            self.listening = false;

            self.worker.drain();
            if (!self.worker.waitDrained(self.drain_ms)) self.worker.cancelLeft();
            self.worker.wait();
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
                self.worker.cancelLeft();
            }
        }

        /// Frees what `init` took. Call after `run` returned.
        pub fn deinit(self: *Self) void {
            if (self.listening) self.listener.deinit(self.io);
            self.worker.deinit();
        }
    };
}
