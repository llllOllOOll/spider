//! Internal: the budget and the pool.
const std = @import("std");
const Budget = @import("budget.zig").Budget;
const Pool = @import("pool.zig").Pool;

test "a budget refuses what would pass its limit, and takes back what is released" {
    var budget: Budget = .{ .limit = 100 };
    try std.testing.expect(budget.reserve(60));
    try std.testing.expect(!budget.reserve(41));
    try std.testing.expect(budget.reserve(40));
    try std.testing.expectEqual(100, budget.inUse());
    budget.release(60);
    try std.testing.expect(budget.reserve(60));
}

/// Counts the allocations that reach the system.
const Counting = struct {
    child: std.mem.Allocator,
    live: usize = 0,

    fn allocator(counting: *Counting) std.mem.Allocator {
        return .{ .ptr = counting, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const counting: *Counting = @ptrCast(@alignCast(context));
        const memory = counting.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        counting.live += 1;
        return memory;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const counting: *Counting = @ptrCast(@alignCast(context));
        counting.child.rawFree(memory, alignment, ret_addr);
        counting.live -= 1;
    }
};

test "a released block is given again, not allocated again" {
    var counting: Counting = .{ .child = std.testing.allocator };
    var budget: Budget = .{ .limit = 1 << 20 };
    var pool: Pool = .{ .sharing = .local, .allocator = counting.allocator(), .block_bytes = 4096, .keep = 4, .budget = &budget };
    defer pool.deinit();
    const first = pool.acquire().?;
    try std.testing.expectEqual(4096, first.len);
    pool.release(first);
    const again = pool.acquire().?;
    try std.testing.expectEqual(first.ptr, again.ptr);
    try std.testing.expectEqual(1, counting.live);
    pool.release(again);
}

test "the pool refuses a block the budget has no room for" {
    var budget: Budget = .{ .limit = 8192 };
    var pool: Pool = .{ .sharing = .local, .allocator = std.testing.allocator, .block_bytes = 4096, .keep = 4, .budget = &budget };
    defer pool.deinit();
    const a = pool.acquire().?;
    const b = pool.acquire().?;
    try std.testing.expectEqual(null, pool.acquire());
    pool.release(a);
    pool.release(b);
}

test "blocks past the ones it keeps go back to the system, and leave the budget" {
    var counting: Counting = .{ .child = std.testing.allocator };
    var budget: Budget = .{ .limit = 1 << 20 };
    var pool: Pool = .{ .sharing = .local, .allocator = counting.allocator(), .block_bytes = 1024, .keep = 2, .budget = &budget };
    defer pool.deinit();
    var blocks: [5][]u8 = undefined;
    for (&blocks) |*block| block.* = pool.acquire().?;
    try std.testing.expectEqual(5, counting.live);
    try std.testing.expectEqual(5 * 1024, budget.inUse());
    for (blocks) |block| pool.release(block);
    try std.testing.expectEqual(2, counting.live);
    try std.testing.expectEqual(2 * 1024, budget.inUse());
}

fn churn(pool: *Pool) void {
    for (0..2000) |_| {
        const block = pool.acquire() orelse continue;
        block[0] = 1;
        pool.release(block);
    }
}

test "a shared pool survives many threads at once" {
    var budget: Budget = .{ .limit = 1 << 30 };
    var pool: Pool = .{ .allocator = std.heap.smp_allocator, .block_bytes = 512, .keep = 8, .budget = &budget };
    defer pool.deinit();
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, churn, .{&pool});
    for (threads) |thread| thread.join();
    try std.testing.expect(budget.inUse() <= 8 * 512);
}
