//! Internal: accepts connections and owns each one for its whole life:
//! its memory, its task and its socket. A connection is refused at accept,
//! before it takes anything, when it would pass the connection ceiling or
//! the memory ceiling.
//!
//! One memory block per connection, from a pool: the connection's record
//! (its state and arena) and its buffers. Its kept request memory is
//! reserved in the budget too, so the ceiling holds what the connections
//! may keep, not only what they hold at accept.
//!
//! May import: connection, transport, limits, memory, events, runtime. The rule is enforced by build.zig.
const std = @import("std");
const connection = @import("connection");
const limits = @import("limits");
const memory = @import("memory");
const events = @import("events");

/// What one connection reserves in the memory budget for `given`.
pub fn connectionBytes(given: limits.Limits) u64 {
    return blockBytes(Worker(Sizing).Record, given) + given.request_memory_retain_bytes;
}

/// Only its size matters: a record's size does not depend on the
/// application.
const Sizing = opaque {};

fn blockBytes(comptime Record: type, given: limits.Limits) usize {
    return @sizeOf(Record) + @alignOf(Record) + connection.buffersBytes(given);
}

/// Free blocks the pool keeps for the next connections.
const kept_blocks = 64;

pub fn Worker(comptime App: type) type {
    return struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        app: *App,
        config: limits.Config,
        events: events.Sink,
        budget: memory.Budget,
        pool: memory.Pool(.shared),
        shutdown: connection.Shutdown = .{},
        group: std.Io.Group = .init,
        /// The connections being served, for Shutdown.
        live: ?*Record = null,
        /// A std.Io lock: Shutdown calls into the runtime while holding it.
        lock: std.Io.Mutex = .init,
        open: std.atomic.Value(u32) = .init(0),
        /// Set when Shutdown has begun and no connection is left.
        drained: std.Io.Event = .unset,

        const Self = @This();

        /// One connection, at the start of its block.
        pub const Record = struct {
            connection: connection.H1(App),
            arena: std.heap.ArenaAllocator,
            block: []u8,
            previous: ?*Record = null,
            next: ?*Record = null,
        };

        /// `self` must not move afterwards: the pool points at its budget.
        pub fn init(self: *Self, gpa: std.mem.Allocator, io: std.Io, app: *App, config: limits.Config, sink: events.Sink) void {
            self.* = .{
                .gpa = gpa,
                .io = io,
                .app = app,
                .config = config,
                .events = sink,
                .budget = .{ .limit = config.limits.memory_bytes },
                .pool = undefined,
            };
            self.pool = .{
                .allocator = gpa,
                .block_bytes = blockBytes(Record, config.limits),
                .keep = kept_blocks,
                .budget = &self.budget,
            };
        }

        /// Frees the blocks kept. Call once every connection has ended.
        pub fn deinit(self: *Self) void {
            self.pool.deinit();
        }

        /// Accepts connections until canceled.
        pub fn accept(self: *Self, listener: *std.Io.net.Server) void {
            while (true) {
                const accepted = listener.accept(self.io) catch |err| switch (err) {
                    error.Canceled => return,
                    // Out of descriptors or kernel memory: wait a little
                    // instead of spinning on the same error.
                    else => {
                        self.io.sleep(.fromMilliseconds(10), .awake) catch return;
                        continue;
                    },
                };
                self.take(accepted);
            }
        }

        fn take(self: *Self, accepted: std.Io.net.Stream) void {
            if (self.open.load(.acquire) >= self.config.limits.connections) return self.refuse(accepted, .connections);
            const retain = self.config.limits.request_memory_retain_bytes;
            if (!self.budget.reserve(retain)) return self.refuse(accepted, .memory);
            const block = self.pool.acquire() orelse {
                self.budget.release(retain);
                return self.refuse(accepted, .memory);
            };
            const record = self.place(block, accepted);
            self.join(record);
            self.group.concurrent(self.io, serve, .{ self, record }) catch {
                self.leave(record);
                _ = self.open.fetchSub(1, .seq_cst);
                return self.refuse(accepted, .concurrency);
            };
        }

        fn place(self: *Self, block: []u8, accepted: std.Io.net.Stream) *Record {
            const offset = std.mem.alignForward(usize, @intFromPtr(block.ptr), @alignOf(Record)) - @intFromPtr(block.ptr);
            const record: *Record = @ptrCast(@alignCast(block.ptr + offset));
            const buffers = connection.carveBuffers(block[offset + @sizeOf(Record) ..], self.config.limits);
            record.* = .{ .connection = undefined, .arena = .init(self.gpa), .block = block };
            record.connection = .{
                .io = self.io,
                .tcp = .{ .stream = accepted },
                .app = self.app,
                .options = .{
                    .limits = self.config.limits,
                    .deadlines = self.config.deadlines,
                    .events = self.events,
                    .shutdown = &self.shutdown,
                },
                .buffers = buffers,
                .arena = &record.arena,
            };
            return record;
        }

        fn serve(self: *Self, record: *Record) void {
            record.connection.serve();
            const accepted = record.connection.tcp;
            self.leave(record);
            accepted.close(self.io);
            if (self.open.fetchSub(1, .seq_cst) == 1 and self.shutdown.draining.load(.seq_cst)) self.drained.set(self.io);
        }

        fn refuse(self: *Self, accepted: std.Io.net.Stream, reason: events.RefuseReason) void {
            accepted.close(self.io);
            self.events.emit(.{ .connection_refused = .{ .reason = reason } });
        }

        /// Counts the connection and lists it for Shutdown.
        fn join(self: *Self, record: *Record) void {
            _ = self.open.fetchAdd(1, .seq_cst);
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            record.next = self.live;
            if (self.live) |first| first.previous = record;
            self.live = record;
        }

        /// Unlists the connection and gives its memory back.
        fn leave(self: *Self, record: *Record) void {
            {
                self.lock.lockUncancelable(self.io);
                defer self.lock.unlock(self.io);
                if (record.previous) |previous| previous.next = record.next else self.live = record.next;
                if (record.next) |next| next.previous = record.previous;
            }
            record.arena.deinit();
            self.pool.release(record.block);
            self.budget.release(self.config.limits.request_memory_retain_bytes);
        }

        /// Shutdown begins: responses say Connection: close, idle
        /// connections end. Call after accepting stopped.
        pub fn drain(self: *Self) void {
            self.shutdown.draining.store(true, .seq_cst);
            self.forEach(wakeIfIdle);
            if (self.open.load(.seq_cst) == 0) self.drained.set(self.io);
        }

        /// Waits for the last connection; false when `ms` passed first.
        pub fn waitDrained(self: *Self, ms: i64) bool {
            self.drained.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch return false;
            return true;
        }

        /// Cancels the handlers still running and ends every connection's
        /// waits.
        pub fn cancelLeft(self: *Self) void {
            self.shutdown.trigger.pull(self.io, .canceled);
            self.forEach(interrupt);
        }

        /// Waits for every connection task. The server waits for a stuck
        /// handler: its memory is its own until it returns.
        pub fn wait(self: *Self) void {
            self.group.await(self.io) catch {};
        }

        fn forEach(self: *Self, comptime action: fn (*Record) void) void {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var current = self.live;
            while (current) |record| : (current = record.next) action(record);
        }

        fn wakeIfIdle(record: *Record) void {
            record.connection.wakeIfIdle();
        }

        fn interrupt(record: *Record) void {
            record.connection.interrupt();
        }
    };
}

test {
    _ = connectionBytes;
}
