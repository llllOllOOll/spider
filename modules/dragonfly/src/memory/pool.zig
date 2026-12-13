//! Internal: blocks of one size (connection buffers), reused instead of
//! allocated for every connection. The pool keeps at most `keep` free
//! blocks; past them, a released block goes back to the system, so the
//! memory of a burst of connections does not stay after it (W4).
//!
//! Every block it holds, in use or kept free, is reserved in the budget.
//!
//! `.local` has no lock, for a pool only one thread touches (a Worker whose
//! tasks stay on its thread); `.shared` takes a small lock, for tasks that
//! may run on any thread. Which one is said when the pool is made.
const std = @import("std");
const Budget = @import("budget.zig").Budget;

pub const Sharing = enum { local, shared };

pub const Pool = struct {
    allocator: std.mem.Allocator,
    block_bytes: usize,
    /// Free blocks kept for reuse.
    keep: usize,
    budget: *Budget,
    sharing: Sharing = .shared,
    free: ?*Node = null,
    free_count: usize = 0,
    mutex: std.atomic.Mutex = .unlocked,
    /// The thread a `.local` pool is used from, checked in safe builds.
    owner: ?std.Thread.Id = null,

    const Self = @This();

    /// A free block holds the link to the next one.
    const Node = struct { next: ?*Node };
    const alignment: std.mem.Alignment = .of(Node);

    fn enter(pool: *Self) void {
        switch (pool.sharing) {
            .shared => while (!pool.mutex.tryLock()) std.atomic.spinLoopHint(),
            .local => if (std.debug.runtime_safety) {
                const here = std.Thread.getCurrentId();
                if (pool.owner) |owner| std.debug.assert(owner == here) else pool.owner = here;
            },
        }
    }

    fn leave(pool: *Self) void {
        if (pool.sharing == .shared) pool.mutex.unlock();
    }

    /// A `.local` pool passes to the thread that uses it next: for the
    /// one that frees it, once the tasks that used it have ended.
    pub fn handOver(pool: *Self) void {
        pool.owner = null;
    }

    /// A block of `block_bytes`, or null when the budget has no room
    /// (or the system no memory).
    pub fn acquire(pool: *Self) ?[]u8 {
        if (pool.pop()) |block| return block;
        if (!pool.budget.reserve(pool.block_bytes)) return null;
        const block = pool.allocator.alignedAlloc(u8, alignment, pool.block_bytes) catch {
            pool.budget.release(pool.block_bytes);
            return null;
        };
        return block;
    }

    pub fn release(pool: *Self, block: []u8) void {
        if (pool.push(block)) return;
        pool.allocator.free(@as([]align(alignment.toByteUnits()) u8, @alignCast(block)));
        pool.budget.release(pool.block_bytes);
    }

    /// Frees the blocks kept. Blocks still in use are their holders'.
    pub fn deinit(pool: *Self) void {
        while (pool.pop()) |block| {
            pool.allocator.free(@as([]align(alignment.toByteUnits()) u8, @alignCast(block)));
            pool.budget.release(pool.block_bytes);
        }
    }

    fn pop(pool: *Self) ?[]u8 {
        pool.enter();
        defer pool.leave();
        const node = pool.free orelse return null;
        pool.free = node.next;
        pool.free_count -= 1;
        return @as([*]u8, @ptrCast(node))[0..pool.block_bytes];
    }

    fn push(pool: *Self, block: []u8) bool {
        pool.enter();
        defer pool.leave();
        if (pool.free_count == pool.keep) return false;
        const node: *Node = @ptrCast(@alignCast(block.ptr));
        node.* = .{ .next = pool.free };
        pool.free = node;
        pool.free_count += 1;
        return true;
    }
};
