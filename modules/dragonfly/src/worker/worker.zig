//! Internal: accepts connections and owns each one for its whole life:
//! its memory, its task and its socket. A connection is refused at accept,
//! before it takes anything, when it would pass the connection ceiling or
//! the memory ceiling.
//!
//! No task is made per request. The handler runs on its connection's task,
//! and the worker's tick, one task for all, looks at every connection: it
//! cancels a request past its deadline, starts watching the peer of a
//! handler that takes long, reports a stuck one. To cancel one connection
//! and no other, each runs as the only task of a group of its own. A task
//! still touches its group as it ends, so a connection never frees its own
//! record: it lists it as finished, and the worker frees it at the next
//! accept or tick.
//!
//! A connection's memory is two blocks, each from a pool: its record (its
//! state and arena), held for its whole life, and its buffers, which a
//! connection waiting long for its next request gives back. The budget
//! counts what is held: the blocks, and the request memory each
//! connection keeps between requests. So the ceiling bounds the
//! connections at work, and idle ones cost a record each.
//!
//! At the connection ceiling a new connection takes the place of one that
//! has waited long for its next request (its buffers given back); it is
//! refused when there is none.
//!
//! A server has one worker or several. Each has its own connections,
//! pools, tick and accept loop, so they contend for little; what the
//! ceilings count is the server's, in `Shared`: the memory budget and the
//! number of connections open.
//!
//! With a placement that pins (`runtime.Placement`), a worker's accept
//! loop, its tick and its connections' tasks all run on one thread: its
//! pools are then that thread's alone and take no lock. The tasks that
//! cancel a connection or watch its peer run wherever the runtime puts
//! them; they touch neither pool.
//!
//! May import: connection, transport, limits, memory, events, runtime. The rule is enforced by build.zig.
const std = @import("std");
const connection = @import("connection");
const limits = @import("limits");
const memory = @import("memory");
const events = @import("events");
const runtime = @import("runtime");

/// What a connection at work holds of the memory budget for `given`,
/// before any request memory it keeps.
pub fn connectionBytes(given: limits.Limits) u64 {
    return recordBlockBytes(Worker(Sizing).Record) + buffersBlockBytes(given);
}

/// The block a connection's buffers are cut from.
pub fn buffersBlockBytes(given: limits.Limits) usize {
    return connection.buffersBytes(given);
}

/// Only its size matters: a record's size does not depend on the
/// application.
const Sizing = opaque {};

fn recordBlockBytes(comptime Record: type) usize {
    return @sizeOf(Record) + @alignOf(Record);
}

/// What the workers of one server count together.
pub const Shared = struct {
    budget: memory.Budget,
    /// Connections open in every worker, against `limits.connections`.
    connections: std.atomic.Value(u32) = .init(0),
};

/// Free blocks each pool keeps for the next connections.
const kept_buffers = 64;
const kept_records = 256;

pub fn Worker(comptime App: type) type {
    return struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        app: *App,
        config: limits.Config,
        events: events.Sink,
        shared: *Shared,
        placement: runtime.Placement,
        /// The socket it accepts from, set by the server before it runs.
        listener: *std.Io.net.Server = undefined,
        records: memory.Pool,
        buffers: memory.Pool,
        /// Connections holding buffers now.
        lent: std.atomic.Value(usize) = .init(0),
        shutdown: connection.Shutdown = .{},
        /// The tasks that cancel a connection each: canceling waits for the
        /// task, and neither the tick nor a peer watch may wait.
        cancelers: std.Io.Group = .init,
        /// Held to add a canceler: the tick and the peer watches do.
        cancelers_lock: std.Io.Mutex = .init,
        /// The connections being served, for the tick and Shutdown.
        live: ?*Record = null,
        /// The connections that ended, their records still to be freed.
        finished: ?*Record = null,
        /// A std.Io lock: Shutdown calls into the runtime while holding it.
        lock: std.Io.Mutex = .init,
        /// Its own connections, for Shutdown: the ceiling counts the
        /// server's (`Shared.connections`).
        open: std.atomic.Value(u32) = .init(0),
        /// Connections it has served since it started.
        accepted: std.atomic.Value(u64) = .init(0),
        /// Set when Shutdown has begun and no connection is left.
        drained: std.Io.Event = .unset,

        const Self = @This();

        /// One connection, at the start of its block.
        pub const Record = struct {
            connection: connection.H1(App),
            arena: std.heap.ArenaAllocator,
            block: []u8,
            /// The block its buffers are cut from; null while they serve
            /// other connections.
            buffers_block: ?[]u8 = null,
            worker: *Self,
            /// The connection's task, alone in it.
            group: std.Io.Group = .init,
            /// A canceler was started for it, and has returned: until then
            /// the group is the canceler's, and the record is not freed.
            canceling: std.atomic.Value(bool) = .init(false),
            canceled: std.atomic.Value(bool) = .init(false),
            previous: ?*Record = null,
            next: ?*Record = null,
        };

        /// `self` and `shared` must not move afterwards.
        pub fn init(self: *Self, gpa: std.mem.Allocator, io: std.Io, app: *App, config: limits.Config, sink: events.Sink, shared: *Shared, placement: runtime.Placement) void {
            // Pinned, only this worker's thread touches its pools.
            const sharing: memory.Sharing = if (placement.pins()) .local else .shared;
            self.* = .{
                .gpa = gpa,
                .io = io,
                .app = app,
                .config = config,
                .events = sink,
                .shared = shared,
                .placement = placement,
                .records = undefined,
                .buffers = undefined,
            };
            self.records = .{
                .allocator = gpa,
                .block_bytes = recordBlockBytes(Record),
                .keep = kept_records,
                .budget = &shared.budget,
                .sharing = sharing,
            };
            self.buffers = .{
                .allocator = gpa,
                .block_bytes = buffersBlockBytes(config.limits),
                .keep = kept_buffers,
                .budget = &shared.budget,
                .sharing = sharing,
            };
        }

        /// Frees the blocks kept. Call once every connection has ended.
        pub fn deinit(self: *Self) void {
            self.records.handOver();
            self.buffers.handOver();
            self.records.deinit();
            self.buffers.deinit();
        }

        /// Accepts connections from `listener` until canceled.
        pub fn accept(self: *Self) void {
            while (true) {
                const accepted = self.listener.accept(self.io) catch |err| switch (err) {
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
            self.reap();
            // Its place is counted before anything else, so the workers
            // together never pass the ceiling by more than the connections
            // on their way out.
            if (self.shared.connections.fetchAdd(1, .seq_cst) >= self.config.limits.connections and !self.closeOneIdle()) {
                return self.refuse(accepted, .connections);
            }
            const block = self.records.acquire() orelse return self.refuse(accepted, .memory);
            const record = self.place(block, accepted);
            // A new connection sends its request at once: it starts with
            // its buffers.
            record.connection.buffers = borrowBuffers(record) orelse {
                self.free(record);
                return self.refuse(accepted, .memory);
            };
            self.join(record);
            self.placement.startHere(self.io, &record.group, Record, serve, record) catch {
                self.unlist(record);
                self.free(record);
                _ = self.open.fetchSub(1, .seq_cst);
                return self.refuse(accepted, .concurrency);
            };
        }

        /// Ends one connection that has waited long for its next request,
        /// to make room at the connection ceiling; false when none has. Its place
        /// is free a moment later, so the count may pass the ceiling by the
        /// connections on their way out. A worker looks at its own
        /// connections only.
        fn closeOneIdle(self: *Self) bool {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var current = self.live;
            while (current) |record| : (current = record.next) {
                if (record.connection.closeIfParked()) return true;
            }
            return false;
        }

        fn place(self: *Self, block: []u8, accepted: std.Io.net.Stream) *Record {
            const offset = std.mem.alignForward(usize, @intFromPtr(block.ptr), @alignOf(Record)) - @intFromPtr(block.ptr);
            const record: *Record = @ptrCast(@alignCast(block.ptr + offset));
            record.* = .{ .connection = undefined, .arena = .init(self.gpa), .block = block, .worker = self };
            record.connection = .{
                .io = self.io,
                .tcp = .{ .stream = accepted },
                .app = self.app,
                .options = .{
                    .limits = self.config.limits,
                    .deadlines = self.config.deadlines,
                    .events = self.events,
                    .shutdown = &self.shutdown,
                    .canceler = .{ .context = record, .cancel = cancelAsked },
                    .lender = .{ .context = record, .borrow = borrowBuffers, .giveBack = takeBuffersBack },
                    .budget = &self.shared.budget,
                },
                .buffers = .none,
                .arena = &record.arena,
            };
            return record;
        }

        /// Buffers for the connection, from the pool. Called at accept and
        /// by the connection's own task.
        fn borrowBuffers(context: *anyopaque) ?connection.Buffers {
            const record: *Record = @ptrCast(@alignCast(context));
            const self = record.worker;
            const block = self.buffers.acquire() orelse return null;
            record.buffers_block = block;
            _ = self.lent.fetchAdd(1, .monotonic);
            return connection.carveBuffers(block, self.config.limits);
        }

        fn takeBuffersBack(context: *anyopaque) void {
            const record: *Record = @ptrCast(@alignCast(context));
            const self = record.worker;
            const block = record.buffers_block orelse return;
            record.buffers_block = null;
            self.buffers.release(block);
            _ = self.lent.fetchSub(1, .monotonic);
        }

        /// Connections holding buffers now.
        pub fn buffersLent(self: *const Self) usize {
            return self.lent.load(.monotonic);
        }

        /// Request memory the open connections keep between requests.
        pub fn requestMemoryKept(self: *Self) usize {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var total: usize = 0;
            var current = self.live;
            while (current) |record| : (current = record.next) total += record.connection.memory_kept.load(.acquire);
            return total;
        }

        fn serve(record: *Record) void {
            const self = record.worker;
            record.connection.serve();
            const accepted = record.connection.tcp;
            self.unlist(record);
            accepted.close(self.io);
            // Listed as finished, the record is the worker's: not touched
            // here again.
            self.listFinished(record);
            _ = self.shared.connections.fetchSub(1, .seq_cst);
            if (self.open.fetchSub(1, .seq_cst) == 1 and self.shutdown.draining.load(.seq_cst)) self.drained.set(self.io);
        }

        /// Looks at every connection, every `tick_ms`, until canceled.
        pub fn tick(self: *Self) void {
            while (true) {
                self.io.sleep(.fromMilliseconds(self.config.deadlines.tick_ms), .awake) catch return;
                self.sweep();
                self.reap();
            }
        }

        fn sweep(self: *Self) void {
            const now = nowMs(self.io);
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var current = self.live;
            while (current) |record| : (current = record.next) {
                if (record.connection.supervise(now)) self.cancel(record);
            }
        }

        /// Cancels the connection's task from a task of its own. The
        /// request's cancelation is claimed already, once: there is one
        /// canceler per record at most.
        fn cancel(self: *Self, record: *Record) void {
            record.canceling.store(true, .seq_cst);
            self.cancelers_lock.lockUncancelable(self.io);
            defer self.cancelers_lock.unlock(self.io);
            self.cancelers.concurrent(self.io, cancelNow, .{ self, record }) catch {
                // No task to cancel from, and canceling here would wait
                // for the connection while it waits for this caller. Its
                // socket waits are ended instead; the handler's flag is set.
                record.canceling.store(false, .seq_cst);
                record.connection.interrupt();
            };
        }

        fn cancelNow(self: *Self, record: *Record) void {
            runtime.keepCancelSignal();
            record.group.cancel(self.io);
            record.canceled.store(true, .seq_cst);
        }

        /// The connection's peer watch asks for its task to be canceled.
        fn cancelAsked(context: *anyopaque) void {
            const record: *Record = @ptrCast(@alignCast(context));
            record.worker.cancel(record);
        }

        fn refuse(self: *Self, accepted: std.Io.net.Stream, reason: events.RefuseReason) void {
            _ = self.shared.connections.fetchSub(1, .seq_cst);
            accepted.close(self.io);
            self.events.emit(.{ .connection_refused = .{ .reason = reason } });
        }

        /// Counts the connection and lists it for Shutdown.
        fn join(self: *Self, record: *Record) void {
            _ = self.open.fetchAdd(1, .seq_cst);
            _ = self.accepted.fetchAdd(1, .monotonic);
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            record.next = self.live;
            if (self.live) |first| first.previous = record;
            self.live = record;
        }

        fn unlist(self: *Self, record: *Record) void {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            if (record.previous) |previous| previous.next = record.next else self.live = record.next;
            if (record.next) |next| next.previous = record.previous;
        }

        fn listFinished(self: *Self, record: *Record) void {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            record.next = self.finished;
            self.finished = record;
        }

        /// Frees the records of the connections that ended. A record whose
        /// canceler has not returned stays for the next time.
        fn reap(self: *Self) void {
            var current = taken: {
                self.lock.lockUncancelable(self.io);
                defer self.lock.unlock(self.io);
                defer self.finished = null;
                break :taken self.finished;
            };
            while (current) |record| {
                current = record.next;
                if (record.canceling.load(.seq_cst) and !record.canceled.load(.seq_cst)) {
                    self.listFinished(record);
                    continue;
                }
                // The task has returned or is about to: the group is
                // waited for before its memory goes.
                const protection = self.io.swapCancelProtection(.blocked);
                record.group.await(self.io) catch {};
                _ = self.io.swapCancelProtection(protection);
                self.free(record);
            }
        }

        fn free(self: *Self, record: *Record) void {
            takeBuffersBack(record);
            record.arena.deinit();
            self.shared.budget.release(record.connection.memory_kept.load(.acquire));
            self.records.release(record.block);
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
            const now = nowMs(self.io);
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var current = self.live;
            while (current) |record| : (current = record.next) {
                if (record.connection.giveUp(now)) self.cancel(record);
                record.connection.interrupt();
            }
        }

        /// Waits for every connection task, after `drain`. The server
        /// waits for a stuck handler: its memory is its own until it
        /// returns.
        pub fn wait(self: *Self) void {
            self.drained.waitUncancelable(self.io);
            self.cancelers.await(self.io) catch {};
        }

        /// Frees the records left, from the server's task. Call after
        /// `wait`, once this worker's tick has ended: no task of its own
        /// is left to touch its pools.
        pub fn finish(self: *Self) void {
            self.records.handOver();
            self.buffers.handOver();
            self.reap();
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
    };
}

fn nowMs(io: std.Io) i64 {
    const now: std.Io.Clock.Timestamp = .now(io, .awake);
    return @intCast(@divFloor(now.raw.nanoseconds, std.time.ns_per_ms));
}

test {
    _ = connectionBytes;
}
