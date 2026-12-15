const std = @import("std");
const lib = @import("lib.zig");

const log = lib.log;
const Conn = lib.Conn;
const Result = lib.Result;
const SSLCtx = lib.SSLCtx;
const QueryRow = lib.QueryRow;
const QueryRowUnsafe = lib.QueryRowUnsafe;
const Listener = @import("listener.zig").Listener;

const Thread = std.Thread;
const Allocator = std.mem.Allocator;

const Io = std.Io;

pub const Pool = struct {
    _io: Io,
    _opts: Opts,
    _timeout: u64,
    _conns: []*Conn,
    _available: usize,
    _missing: usize,
    _allocator: Allocator,
    _mutex: Io.Mutex,
    // Callers waiting for a connection, first come first served.
    _waiters: std.DoublyLinkedList,
    _queue: Queue,
    _ssl_ctx: ?*lib.SSLCtx,
    _reconnector: Reconnector,
    _arena: std.heap.ArenaAllocator,

    pub const Opts = struct {
        size: u16 = 10,
        auth: Conn.AuthOpts = .{},
        connect: Conn.Opts = .{},
        /// Longest wait for a connection, in milliseconds: past it the
        /// caller gets error.QueueTimeout.
        timeout: u32 = 10 * std.time.ms_per_s,
        connect_on_init_count: ?u16 = null,
        /// The wait for a connection the pool aims for, in milliseconds.
        /// When even the shortest wait of a whole `queue_interval` was
        /// longer, the pool is overloaded: from then on a caller that has
        /// waited more than twice the target gets error.QueueTimeout at
        /// once, instead of queueing behind work the database cannot do.
        queue_target: u32 = 50,
        /// The window, in milliseconds, over which the shortest wait is
        /// measured against `queue_target`.
        queue_interval: u32 = 2000,
    };

    pub const Stats = struct {
        size: usize,
        available: usize,
        missing: usize,
        in_use: usize,
        waiting: usize,
    };

    pub fn initUri(io: Io, allocator: Allocator, uri: std.Uri, opts: Opts) !*Pool {
        var po = try lib.parseOpts(uri, allocator);
        defer po.deinit();
        po.opts.size = opts.size;
        po.opts.timeout = opts.timeout;
        return Pool.init(io, allocator, po.opts, null);
    }

    pub fn init(io: Io, allocator: Allocator, opts: Opts, err_out: ?*?[]const u8) !*Pool {
        var arena = std.heap.ArenaAllocator.init(allocator);
        const aa = arena.allocator();
        errdefer arena.deinit();

        const pool = try aa.create(Pool);
        const size = opts.size;
        const conns = try aa.alloc(*Conn, size);

        var opts_copy = opts;
        var ssl_ctx: ?*SSLCtx = null;
        if (comptime lib.has_openssl) {
            switch (opts.connect.tls) {
                .off => {},
                else => |tls_config| {
                    if (opts.connect.host) |h| {
                        opts_copy.connect._hostz = try aa.dupeSentinel(u8, h, 0);
                    }
                    ssl_ctx = try lib.initializeSSLContext(tls_config);
                },
            }
        }
        errdefer lib.freeSSLContext(ssl_ctx);
        const connect_on_init_count = opts.connect_on_init_count orelse size;

        pool.* = .{
            ._io = io,
            ._mutex = .init,
            ._waiters = .{},
            ._queue = Queue.init(opts, Io.Timestamp.now(io, .awake).nanoseconds),
            ._conns = conns,
            ._arena = arena,
            ._opts = opts_copy,
            ._ssl_ctx = ssl_ctx,
            ._missing = 0,
            ._allocator = allocator,
            ._available = connect_on_init_count,
            ._reconnector = Reconnector.init(pool),
            ._timeout = @as(u64, @intCast(opts.timeout)) * std.time.ns_per_ms,
        };

        var opened_connections: usize = 0;
        errdefer {
            for (0..opened_connections) |i| {
                conns[i].deinit();
            }
        }

        for (0..connect_on_init_count) |i| {
            conns[i] = try newConnection(pool, true, err_out);
            opened_connections += 1;
        }

        const lazy_start_count = size - connect_on_init_count;
        pool._missing = lazy_start_count;
        for (0..lazy_start_count) |_| {
            try pool._reconnector.reconnect();
        }

        return pool;
    }

    pub fn deinit(self: *Pool) void {
        self._reconnector.stop();
        const allocator = self._allocator;
        for (self._conns) |conn| {
            conn.deinit();
            allocator.destroy(conn);
        }
        lib.freeSSLContext(self._ssl_ctx);
        self._arena.deinit();
    }

    /// A connection from the pool, waiting for one when none is free.
    /// Waiters are served in the order they came. Fails with
    /// error.QueueTimeout when the wait passes `Opts.timeout`, or at once
    /// when the pool is overloaded (see `Opts.queue_target`), and with
    /// error.PoolExhausted when no connection is open at all.
    pub fn acquire(self: *Pool) !*Conn {
        const io = self._io;
        try self._mutex.lock(io);

        if (self._available > 0) {
            // Read with the mutex held: once it is free, a release can put
            // another connection in this slot and another caller take it.
            const index = self._available - 1;
            const conn = self._conns[index];
            self._available = index;
            self._mutex.unlock(io);
            return conn;
        }
        if (self._conns.len - self._missing == 0) {
            self._mutex.unlock(io);
            return error.PoolExhausted;
        }

        lib.metrics.poolEmpty();
        var waiter: Waiter = .{ .sent = nowNs(io) };
        self._waiters.append(&waiter.node);
        const deadline = waiter.sent + @as(i96, self._timeout);

        while (waiter.state == .waiting) {
            // No timer runs beside the pool: the waiters themselves wake at
            // each queue interval to check whether the queue is moving.
            const wake = @min(deadline, self._queue.poll_at);
            self._mutex.unlock(io);
            const waited = waiter.event.waitTimeout(io, .{ .deadline = .{
                .raw = .fromNanoseconds(wake),
                .clock = .awake,
            } });
            self._mutex.lockUncancelable(io);
            if (waiter.state != .waiting) break;

            waited catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    self._waiters.remove(&waiter.node);
                    self._mutex.unlock(io);
                    return error.Canceled;
                },
            };
            const now = nowNs(io);
            if (now >= self._queue.poll_at) self.poll(now);
            if (waiter.state == .waiting and now >= deadline) {
                self._waiters.remove(&waiter.node);
                waiter.state = .dropped;
            }
        }
        self._mutex.unlock(io);

        return switch (waiter.state) {
            .served => waiter.conn.?,
            .dropped => error.QueueTimeout,
            .waiting => unreachable,
        };
    }

    pub fn release(self: *Pool, conn: *Conn) void {
        var conn_to_add = conn;
        const io = self._io;

        if (conn._state != .idle) {
            lib.metrics.poolDirty();
            // conn should always be idle when being released. It's possible we can
            // recover from this (e.g. maybe we just need to read until we get a
            // ReadyForQuery), but we wouldn't want to block for too long. For now,
            // we'll just replace the connection.
            conn.deinit();
            self._allocator.destroy(conn);

            conn_to_add = newConnection(self, true, null) catch |err1| {
                // we failed to create the connection, track it as missing and let
                // the background reconnector try
                self._mutex.lockUncancelable(io);
                self._missing += 1;
                self._mutex.unlock(io);

                self._reconnector.reconnect() catch |err2| {
                    log.err("Re-opening connection failed ({}) and background reconnector failed to start ({})", .{ err1, err2 });
                };
                return;
            };
        }

        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);
        if (self.handOver(conn_to_add, nowNs(io))) return;
        self._conns[self._available] = conn_to_add;
        self._available += 1;
    }

    /// Gives a connection coming back to the pool to the next waiter.
    /// At the start of an interval the first waiter is served and the
    /// queue is marked slow when even the shortest wait of the interval
    /// that ended passed the target; while it is slow, waiters past twice
    /// the target are dropped. false: nobody to give it to. Called with
    /// the mutex held.
    fn handOver(self: *Pool, conn: *Conn, now: i96) bool {
        var queue = &self._queue;
        if (now >= queue.next) {
            queue.slow = queue.delay > queue.target;
            queue.next = now + queue.interval;
            const node = self._waiters.popFirst() orelse {
                queue.delay = 0;
                return false;
            };
            const waiter = Waiter.of(node);
            queue.delay = now - waiter.sent;
            waiter.finish(self._io, .served, conn);
            return true;
        }
        while (self._waiters.popFirst()) |node| {
            const waiter = Waiter.of(node);
            const delay = now - waiter.sent;
            if (queue.slow and delay > 2 * queue.target) {
                waiter.finish(self._io, .dropped, null);
                continue;
            }
            queue.delay = @min(queue.delay, delay);
            waiter.finish(self._io, .served, conn);
            return true;
        }
        queue.delay = 0;
        return false;
    }

    /// What the pool does at each queue interval while callers wait: when
    /// the first waiter has not moved since the last check and the queue
    /// has been slow for a whole interval, every waiter past twice the
    /// target is dropped, even if no connection comes back to wake them.
    /// Called with the mutex held.
    fn poll(self: *Pool, now: i96) void {
        var queue = &self._queue;
        const first = self._waiters.first;
        const head_sent = if (first) |node| Waiter.of(node).sent else now;
        if (first != null and head_sent <= queue.poll_last_sent) {
            const delay = now - head_sent;
            if (now >= queue.next and queue.delay > queue.target) {
                queue.slow = true;
                queue.delay = delay;
                queue.next = now + queue.interval;
                self.dropOlderThan(now - 2 * queue.target);
            } else if (now >= queue.next) {
                queue.slow = false;
                queue.delay = delay;
                queue.next = now + queue.interval;
            }
        }
        queue.poll_last_sent = head_sent;
        queue.poll_at = now + queue.interval;
    }

    fn dropOlderThan(self: *Pool, sent_before: i96) void {
        var node = self._waiters.first;
        while (node) |n| {
            node = n.next;
            const waiter = Waiter.of(n);
            if (waiter.sent >= sent_before) break;
            self._waiters.remove(n);
            waiter.finish(self._io, .dropped, null);
        }
    }

    pub fn newListener(self: *Pool) !Listener {
        var listener = try Listener.open(self._io, self._allocator, self._opts.connect);
        try listener.auth(self._opts.auth);
        return listener;
    }

    pub fn stats(self: *Pool) Stats {
        const io = self._io;
        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);

        const available = self._available;
        const missing = self._missing;
        const size = self._conns.len;

        return .{
            .size = size,
            .available = available,
            .missing = missing,
            .in_use = size - available - missing,
            .waiting = self._waiters.len(),
        };
    }

    pub fn exec(self: *Pool, sql: []const u8, values: anytype) !?i64 {
        return self.execOpts(sql, values, .{});
    }

    pub fn execOpts(self: *Pool, sql: []const u8, values: anytype, opts: Conn.QueryOpts) !?i64 {
        var conn = try self.acquire();
        defer self.release(conn);
        return conn.execOpts(sql, values, opts);
    }

    pub fn query(self: *Pool, sql: []const u8, values: anytype) !*Result {
        return self.queryOpts(sql, values, .{});
    }

    pub fn queryOpts(self: *Pool, sql: []const u8, values: anytype, opts_: Conn.QueryOpts) !*Result {
        var opts = opts_;
        opts.release_conn = true;
        var conn = try self.acquire();
        errdefer self.release(conn);
        return conn.queryOpts(sql, values, opts);
    }

    pub fn row(self: *Pool, sql: []const u8, values: anytype) !?QueryRow {
        return self.rowOpts(sql, values, .{});
    }

    pub fn rowUnsafe(self: *Pool, sql: []const u8, values: anytype) !?QueryRowUnsafe {
        return self.rowUnsafeOpts(sql, values, .{});
    }

    pub fn rowOpts(self: *Pool, sql: []const u8, values: anytype, opts_: Conn.QueryOpts) !?QueryRow {
        var opts = opts_;
        opts.release_conn = true;
        var conn = try self.acquire();
        return conn.rowOpts(sql, values, opts);
    }

    pub fn rowUnsafeOpts(self: *Pool, sql: []const u8, values: anytype, opts_: Conn.QueryOpts) !?QueryRowUnsafe {
        var opts = opts_;
        opts.release_conn = true;
        var conn = try self.acquire();
        return conn.rowUnsafeOpts(sql, values, opts);
    }
};

/// A caller waiting in `Pool.acquire`, on its own stack.
const Waiter = struct {
    node: std.DoublyLinkedList.Node = .{},
    /// When it started waiting (awake clock, nanoseconds).
    sent: i96,
    state: enum { waiting, served, dropped } = .waiting,
    conn: ?*Conn = null,
    event: Io.Event = .unset,

    fn of(node: *std.DoublyLinkedList.Node) *Waiter {
        return @alignCast(@fieldParentPtr("node", node));
    }

    /// Set with the pool's mutex held; the waiter reads it after waking.
    fn finish(waiter: *Waiter, io: Io, state: @TypeOf(waiter.state), conn: ?*Conn) void {
        waiter.state = state;
        waiter.conn = conn;
        waiter.event.set(io);
    }
};

/// The queue's state for telling a slow pool from a busy one (nanoseconds,
/// awake clock), guarded by the pool's mutex.
const Queue = struct {
    target: i96,
    interval: i96,
    /// The shortest wait seen in the current interval.
    delay: i96 = 0,
    slow: bool = false,
    /// When the current interval ends.
    next: i96,
    /// When the waiters next check the queue, and when the first waiter
    /// came at the last check.
    poll_at: i96,
    poll_last_sent: i96,

    fn init(opts: Pool.Opts, now: i96) Queue {
        const interval = @as(i96, opts.queue_interval) * std.time.ns_per_ms;
        return .{
            .target = @as(i96, opts.queue_target) * std.time.ns_per_ms,
            .interval = interval,
            .next = now,
            .poll_at = now + interval,
            .poll_last_sent = now,
        };
    }
};

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

const Reconnector = struct {
    // number of connections that the pool is missing, i.e. how many need to be
    // reconnected
    count: usize,

    // when stop is called, this is set to true
    stopped: bool,

    pool: *Pool,
    mutex: Io.Mutex,

    // the thread, if any, that the monitor is running in
    thread: ?Thread,

    fn init(pool: *Pool) Reconnector {
        return .{
            .pool = pool,
            .count = 0,
            .mutex = .init,
            .stopped = false,
            .thread = null,
        };
    }

    fn run(self: *Reconnector) void {
        const pool = self.pool;
        const io = pool._io;
        const retry_delay = 2 * std.time.ns_per_s;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        loop: while (self.count > 0) {
            const stopped = self.stopped;
            self.mutex.unlock(io);
            if (stopped == true) {
                return;
            }

            const conn = newConnection(pool, false, null) catch {
                std.Io.sleep(io, .fromNanoseconds(retry_delay), .awake) catch {};
                self.mutex.lockUncancelable(io);
                continue :loop;
            };

            // Decrement missing count when successfully recreated
            pool._mutex.lockUncancelable(io);
            std.debug.assert(pool._missing > 0);
            pool._missing -= 1;
            pool._mutex.unlock(io);

            conn.release(); // inserts it into the pool
            self.mutex.lockUncancelable(io);
            self.count -= 1;
        }

        self.thread.?.detach();
        self.thread = null;
    }

    fn stop(self: *Reconnector) void {
        const io = self.pool._io;
        self.mutex.lockUncancelable(io);
        self.stopped = true;
        self.mutex.unlock(io);
        if (self.thread) |*thrd| {
            thrd.join();
        }
    }

    fn reconnect(self: *Reconnector) !void {
        const io = self.pool._io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.count += 1;
        if (self.thread == null) {
            self.thread = try Thread.spawn(.{ .stack_size = 1024 * 1024 }, Reconnector.run, .{self});
        }
    }
};

fn newConnection(pool: *Pool, log_failure: bool, err_out: ?*?[]const u8) !*Conn {
    const opts = &pool._opts;
    const allocator = pool._allocator;
    const io = pool._io;

    const conn = allocator.create(Conn) catch |err| {
        if (log_failure) log.err("connect error: {}", .{err});
        return err;
    };
    errdefer allocator.destroy(conn);

    conn.* = Conn.open(io, allocator, opts.connect) catch |err| {
        if (log_failure) log.err("connect error: {}", .{err});
        return err;
    };
    errdefer conn.deinit();

    conn.auth(opts.auth) catch |err| {
        if (err_out) |out| {
            if (conn.err) |pg_err| {
                out.* = pool._allocator.dupe(u8, pg_err.message) catch null;
            }
        }
        if (log_failure) {
            if (conn.err) |pg_err| {
                log.err("connect error: {s}", .{pg_err.message});
            } else {
                log.err("connect error: {}", .{err});
            }
        }
        return err;
    };
    conn._pool = pool;
    return conn;
}

const t = lib.testing;
test "Pool" {
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = 2,
        .auth = t.authOpts(.{}),
        .connect = .{ .port = t.getTestPort() },
        .connect_on_init_count = 1,
    }, null);
    defer pool.deinit();

    {
        const c1 = try pool.acquire();
        defer pool.release(c1);
        _ = try c1.exec(
            \\ drop table if exists pool_test;
            \\ create table pool_test (id int not null)
        , .{});
    }

    const t1 = try std.Thread.spawn(.{}, testPool, .{pool});
    const t2 = try std.Thread.spawn(.{}, testPool, .{pool});
    const t3 = try std.Thread.spawn(.{}, testPool, .{pool});

    t1.join();
    t2.join();
    t3.join();

    {
        const c1 = try pool.acquire();
        defer c1.release();

        const affected = try c1.exec("delete from pool_test", .{});
        try t.expectEqual(1500, affected.?);
    }
}

test "Pool: Release" {
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = 2,
        .connect = .{ .port = t.getTestPort() },
        .auth = .{
            .database = "postgres",
            .username = "postgres",
            .password = "postgres",
        },
    }, null);
    defer pool.deinit();

    const c1 = try pool.acquire();
    c1._state = .query;
    pool.release(c1);
}

test "Pool: stats" {
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = 3,
        .connect = .{ .port = t.getTestPort() },
        .auth = t.authOpts(.{}),
    }, null);
    defer pool.deinit();

    // Initial state: all connections available
    {
        const s = pool.stats();
        try t.expectEqual(3, s.size);
        try t.expectEqual(3, s.available);
        try t.expectEqual(0, s.missing);
        try t.expectEqual(0, s.in_use);
    }

    // Acquire one connection
    const c1 = try pool.acquire();
    {
        const s = pool.stats();
        try t.expectEqual(3, s.size);
        try t.expectEqual(2, s.available);
        try t.expectEqual(0, s.missing);
        try t.expectEqual(1, s.in_use);
    }

    // Acquire another
    const c2 = try pool.acquire();
    {
        const s = pool.stats();
        try t.expectEqual(3, s.size);
        try t.expectEqual(1, s.available);
        try t.expectEqual(0, s.missing);
        try t.expectEqual(2, s.in_use);
    }

    // Release one
    pool.release(c1);
    {
        const s = pool.stats();
        try t.expectEqual(3, s.size);
        try t.expectEqual(2, s.available);
        try t.expectEqual(0, s.missing);
        try t.expectEqual(1, s.in_use);
    }

    // Release the other
    pool.release(c2);
    {
        const s = pool.stats();
        try t.expectEqual(3, s.size);
        try t.expectEqual(3, s.available);
        try t.expectEqual(0, s.missing);
        try t.expectEqual(0, s.in_use);
    }
}

test "Pool: exec" {
    var pool = try Pool.init(t.io, t.allocator, .{ .size = 1, .connect = .{ .port = t.getTestPort() }, .auth = t.authOpts(.{}) }, null);
    defer pool.deinit();

    {
        const n = try pool.exec("insert into simple_table values ($1), ($2), ($3)", .{ "pool_insert_args_a", "pool_insert_args_b", "pool_insert_args_c" });
        try t.expectEqual(3, n.?);
    }

    {
        // this makes sure the connection was returned to the pool
        const n = try pool.exec("insert into simple_table values ($1)", .{"pool_insert_args_a"});
        try t.expectEqual(1, n.?);
    }
}

test "Pool: Query/Row" {
    var pool = try Pool.init(t.io, t.allocator, .{ .size = 1, .connect = .{ .port = t.getTestPort() }, .auth = t.authOpts(.{}) }, null);
    defer pool.deinit();

    {
        _ = try pool.exec("insert into all_types (id, col_int8, col_text) values ($1, $2, $3)", .{ 100, 1, "val-1" });
        _ = try pool.exec("insert into all_types (id, col_int8, col_text) values ($1, $2, $3)", .{ 101, 2, "val-2" });
    }

    for (0..3) |_| {
        var result = try pool.query("select col_int8, col_text from all_types where id = any($1)", .{[2]i32{ 100, 101 }});
        defer result.deinit();

        const row1 = (try result.nextUnsafe()) orelse unreachable;
        try t.expectEqual(1, row1.get(i64, 0));
        try t.expectString("val-1", row1.get([]u8, 1));

        const row2 = (try result.nextUnsafe()) orelse unreachable;
        try t.expectEqual(2, row2.get(i64, 0));
        try t.expectString("val-2", row2.get([]u8, 1));

        try t.expectEqual(null, result.nextUnsafe());
    }

    for (0..3) |_| {
        var row = try pool.rowUnsafe("select col_int8, col_text from all_types where id = $1", .{101}) orelse unreachable;
        defer row.deinit() catch {};

        try t.expectEqual(2, row.get(i64, 0));
        try t.expectString("val-2", row.get([]u8, 1));
    }
}

test "Pool: Row error" {
    var pool = try Pool.init(t.io, t.allocator, .{ .size = 1, .connect = .{ .port = t.getTestPort() }, .auth = t.authOpts(.{}) }, null);
    defer pool.deinit();

    _ = try pool.rowUnsafe("insert into all_types (id) values ($1)", .{200});

    // This would segfault:
    // https://github.com/karlseguin/pg.zig/issues/34
    try t.expectError(error.PG, pool.rowUnsafe("insert into all_types (id) values ($1)", .{200}));

    try t.expectEqual(1, pool._available);
}

fn testPool(p: *Pool) void {
    for (0..500) |i| {
        const conn = p.acquire() catch unreachable;
        _ = conn.exec("insert into pool_test (id) values ($1)", .{i}) catch unreachable;
        conn.release();
    }
}

test "Pool: a queue that stays slow drops its waiters" {
    // One connection, held well past the queue target: the waiters are
    // dropped with error.QueueTimeout instead of waiting for it.
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = 1,
        .connect = .{ .port = t.getTestPort() },
        .auth = t.authOpts(.{}),
        .queue_target = 10,
        .queue_interval = 50,
    }, null);
    defer pool.deinit();

    const held = try pool.acquire();
    var outcomes: [4]Outcome = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, &outcomes) |*thread, *outcome| {
        thread.* = try std.Thread.spawn(.{}, acquireOnce, .{ pool, outcome });
    }
    sleepMs(400);
    pool.release(held);
    for (threads) |thread| thread.join();

    for (outcomes) |outcome| {
        try t.expectEqual(true, outcome.dropped);
        try t.expectEqual(true, outcome.waited_ms < 400);
    }
    try t.expectEqual(1, pool.stats().available);
}

test "Pool: waiters are served in the order they came" {
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = 1,
        .connect = .{ .port = t.getTestPort() },
        .auth = t.authOpts(.{}),
    }, null);
    defer pool.deinit();

    const held = try pool.acquire();
    var order = Order{};
    var threads: [3]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, acquireInOrder, .{ pool, &order, @as(u8, @intCast(i)) });
        sleepMs(15);
    }
    pool.release(held);
    for (threads) |thread| thread.join();

    try t.expectEqual(3, order.count);
    try t.expectEqual([3]u8{ 0, 1, 2 }, order.seen);
}

test "Pool: a waiter past the pool timeout gets error.QueueTimeout" {
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = 1,
        .connect = .{ .port = t.getTestPort() },
        .auth = t.authOpts(.{}),
        .timeout = 100,
        .queue_target = 1000,
    }, null);
    defer pool.deinit();

    const held = try pool.acquire();
    defer pool.release(held);
    var outcome: Outcome = undefined;
    acquireOnce(pool, &outcome);
    try t.expectEqual(true, outcome.dropped);
    try t.expectEqual(true, outcome.waited_ms >= 100 and outcome.waited_ms < 1000);
    try t.expectEqual(0, pool.stats().waiting);
}

const Outcome = struct { dropped: bool, waited_ms: i64 };

fn acquireOnce(pool: *Pool, outcome: *Outcome) void {
    const start = Io.Timestamp.now(t.io, .awake);
    const conn = pool.acquire();
    outcome.waited_ms = @intCast(start.durationTo(Io.Timestamp.now(t.io, .awake)).toMilliseconds());
    if (conn) |c| {
        outcome.dropped = false;
        pool.release(c);
    } else |err| {
        outcome.dropped = err == error.QueueTimeout;
    }
}

const Order = struct { seen: [3]u8 = .{ 9, 9, 9 }, count: usize = 0 };

fn acquireInOrder(pool: *Pool, order: *Order, i: u8) void {
    const conn = pool.acquire() catch return;
    order.seen[order.count] = i;
    order.count += 1;
    sleepMs(5);
    pool.release(conn);
}

fn sleepMs(ms: i64) void {
    Io.sleep(t.io, .fromMilliseconds(ms), .awake) catch {};
}

test "Pool: a connection is never handed to two callers at once" {
    // Callers that only take and give back connections, as fast as they
    // can: the pool must never give one connection to two of them.
    const size = 4;
    var pool = try Pool.init(t.io, t.allocator, .{
        .size = size,
        .connect = .{ .port = t.getTestPort() },
        .auth = t.authOpts(.{}),
    }, null);
    defer pool.deinit();

    var owners: Owners = .{ .conns = undefined };
    @memcpy(&owners.conns, pool._conns);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, takeAndGiveBack, .{ pool, &owners });
    }
    for (threads) |thread| thread.join();

    try t.expectEqual(0, owners.shared.load(.monotonic));
    try t.expectEqual(size, pool.stats().available);
}

/// Which connections are held, to catch one held by two callers.
const Owners = struct {
    conns: [4]*Conn,
    held: [4]std.atomic.Value(bool) = @splat(.init(false)),
    shared: std.atomic.Value(usize) = .init(0),

    fn slot(owners: *Owners, conn: *Conn) *std.atomic.Value(bool) {
        for (owners.conns, &owners.held) |known, *held| {
            if (known == conn) return held;
        }
        unreachable;
    }
};

fn takeAndGiveBack(pool: *Pool, owners: *Owners) void {
    for (0..200_000) |_| {
        // A connection given twice leaves the pool one short each time,
        // so a broken pool ends with callers that wait in vain.
        const conn = pool.acquire() catch {
            _ = owners.shared.fetchAdd(1, .monotonic);
            return;
        };
        const held = owners.slot(conn);
        if (held.swap(true, .acquire)) {
            // Its other holder gives it back.
            _ = owners.shared.fetchAdd(1, .monotonic);
            continue;
        }
        held.store(false, .release);
        pool.release(conn);
    }
}
