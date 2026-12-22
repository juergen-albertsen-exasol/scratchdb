//! An allocator that counts the bytes it hands out (design D5) and
//! refuses those beyond its limit (design D2 of memory-limit). Every
//! allocation that counts against `memory_limit` goes through the
//! database's accounting allocator. Before refusing, it asks its
//! reclaimer (the table byte cache) to free memory (design D1 of
//! table-byte-cache). It also counts what each statement's threads
//! allocate into the statement's token (design D2 of sessions-and-kill).
const std = @import("std");
const cancel = @import("../exec/cancel.zig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const AccountingAllocator = struct {
    child: Allocator,
    used: std.atomic.Value(usize) = .init(0),
    /// The most bytes it hands out; `no_limit` while none is set.
    limit: std.atomic.Value(usize) = .init(no_limit),
    /// Set when an allocation was refused for the limit; the spill gauge
    /// reads and clears it.
    exceeded: std.atomic.Value(bool) = .init(false),
    /// Allocations refused for the limit so far: a statement that ran out
    /// of memory ran into the limit when it grew while the statement ran
    /// (design D4 of concurrent-queries).
    refusals: std.atomic.Value(u64) = .init(0),
    /// Frees memory that nothing needs (cached chunks) when an allocation
    /// would exceed the limit; set at the allocator's final address.
    reclaimer: ?Reclaimer = null,

    /// `reclaim` frees at least `need` bytes through this allocator if it
    /// can, and returns what it freed; it may allocate nothing.
    pub const Reclaimer = struct {
        ctx: *anyopaque,
        reclaim: *const fn (ctx: *anyopaque, need: usize) usize,
    };

    pub const no_limit = std.math.maxInt(usize);

    pub fn init(child: Allocator) AccountingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *AccountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Counts like `allocator` but never refuses for the limit: for the
    /// small records a statement needs to fail with the limit's message
    /// (its token and its entry in the activity list, design D1 of
    /// sessions-and-kill). Memory from either may be freed through the
    /// other.
    pub fn unlimited(self: *AccountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocUnlimited, .resize = resizeUnlimited, .remap = remapUnlimited, .free = free } };
    }

    /// Bytes currently allocated.
    pub fn bytesUsed(self: *const AccountingAllocator) usize {
        return self.used.load(.monotonic);
    }

    pub fn setLimit(self: *AccountingAllocator, bytes: usize) void {
        self.limit.store(bytes, .monotonic);
    }

    /// Lifts the limit until `resumeLimit` puts back what this returns
    /// (design D7 of memory-limit).
    pub fn suspendLimit(self: *AccountingAllocator) usize {
        return self.limit.swap(no_limit, .monotonic);
    }

    pub fn resumeLimit(self: *AccountingAllocator, saved: usize) void {
        self.limit.store(saved, .monotonic);
    }

    /// Counts `n` more bytes, unless that goes beyond the limit even
    /// after the reclaimer freed what it could: then nothing is counted
    /// and `exceeded` is set.
    fn reserve(self: *AccountingAllocator, n: usize) bool {
        if (self.tryReserve(n)) |missing| {
            const r = self.reclaimer orelse return self.refuse();
            if (r.reclaim(r.ctx, missing) == 0) return self.refuse();
            if (self.tryReserve(n) != null) return self.refuse();
        }
        return true;
    }

    /// Counts `n` more bytes if the limit allows; otherwise the bytes
    /// missing.
    fn tryReserve(self: *AccountingAllocator, n: usize) ?usize {
        const before = self.used.fetchAdd(n, .monotonic);
        const after = std.math.add(usize, before, n) catch std.math.maxInt(usize);
        const limit = self.limit.load(.monotonic);
        if (after <= limit) return null;
        _ = self.used.fetchSub(n, .monotonic);
        return after - limit;
    }

    fn refuse(self: *AccountingAllocator) bool {
        self.exceeded.store(true, .monotonic);
        _ = self.refusals.fetchAdd(1, .monotonic);
        return false;
    }

    /// Asks the reclaimer to free memory until `used` fits the limit, as
    /// far as it can (a lowered limit, design D1 of table-byte-cache).
    pub fn trim(self: *AccountingAllocator) void {
        const r = self.reclaimer orelse return;
        const used = self.bytesUsed();
        const limit = self.limit.load(.monotonic);
        if (used > limit) _ = r.reclaim(r.ctx, used - limit);
    }

    /// Counts `n` more bytes whatever the limit.
    fn reserveAlways(self: *AccountingAllocator, n: usize) bool {
        _ = self.used.fetchAdd(n, .monotonic);
        return true;
    }

    fn allocUnlimited(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        return allocWith(ctx, len, alignment, ret_addr, reserveAlways);
    }

    fn resizeUnlimited(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        return resizeWith(ctx, memory, alignment, new_len, ret_addr, reserveAlways);
    }

    fn remapUnlimited(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return remapWith(ctx, memory, alignment, new_len, ret_addr, reserveAlways);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        return allocWith(ctx, len, alignment, ret_addr, reserve);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        return resizeWith(ctx, memory, alignment, new_len, ret_addr, reserve);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return remapWith(ctx, memory, alignment, new_len, ret_addr, reserve);
    }

    const Reserve = fn (self: *AccountingAllocator, n: usize) bool;

    fn allocWith(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize, comptime reserveFn: Reserve) ?[*]u8 {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        if (!reserveFn(self, len)) return null;
        const p = self.child.rawAlloc(len, alignment, ret_addr) orelse {
            _ = self.used.fetchSub(len, .monotonic);
            return null;
        };
        cancel.countMemory(@intCast(len));
        return p;
    }

    fn resizeWith(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize, comptime reserveFn: Reserve) bool {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (grow > 0 and !reserveFn(self, grow)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
            if (grow > 0) _ = self.used.fetchSub(grow, .monotonic);
            return false;
        }
        if (grow == 0) _ = self.used.fetchSub(memory.len - new_len, .monotonic);
        cancel.countMemory(@as(i64, @intCast(new_len)) - @as(i64, @intCast(memory.len)));
        return true;
    }

    fn remapWith(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize, comptime reserveFn: Reserve) ?[*]u8 {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (grow > 0 and !reserveFn(self, grow)) return null;
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            if (grow > 0) _ = self.used.fetchSub(grow, .monotonic);
            return null;
        };
        if (grow == 0) _ = self.used.fetchSub(memory.len - new_len, .monotonic);
        cancel.countMemory(@as(i64, @intCast(new_len)) - @as(i64, @intCast(memory.len)));
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.used.fetchSub(memory.len, .monotonic);
        cancel.countMemory(-@as(i64, @intCast(memory.len)));
    }
};

test "counts allocations, resizes and frees" {
    var acc = AccountingAllocator.init(std.testing.allocator);
    const a = acc.allocator();
    const buf = try a.alloc(u8, 100);
    try std.testing.expectEqual(100, acc.bytesUsed());
    var list: std.ArrayList(u32) = .empty;
    for (0..1000) |i| try list.append(a, @intCast(i));
    try std.testing.expect(acc.bytesUsed() >= 100 + 4000);
    list.deinit(a);
    a.free(buf);
    try std.testing.expectEqual(0, acc.bytesUsed());
}

test "refuses allocations beyond the limit" {
    var acc = AccountingAllocator.init(std.testing.allocator);
    const a = acc.allocator();
    acc.setLimit(1000);
    const buf = try a.alloc(u8, 600);
    try std.testing.expect(!acc.exceeded.load(.monotonic));
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 500));
    try std.testing.expect(acc.exceeded.load(.monotonic));
    try std.testing.expectEqual(600, acc.bytesUsed());
    // Growth beyond the limit is refused, shrinking never is.
    try std.testing.expect(!a.resize(buf, 1200));
    try std.testing.expectEqual(600, acc.bytesUsed());
    var list: std.ArrayList(u8) = .empty;
    try std.testing.expectError(error.OutOfMemory, list.appendNTimes(a, 'x', 2000));
    list.deinit(a);
    const small = a.realloc(buf, 100) catch buf;
    try std.testing.expect(acc.bytesUsed() <= 600);
    // Suspended, the limit refuses nothing; resumed, it applies again.
    const saved = acc.suspendLimit();
    const big = try a.alloc(u8, 5000);
    acc.resumeLimit(saved);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 1));
    a.free(big);
    a.free(small);
    try std.testing.expectEqual(0, acc.bytesUsed());
}

test "the reclaimer frees memory before a refusal" {
    const Pool = struct {
        a: std.mem.Allocator,
        held: ?[]u8 = null,
        calls: usize = 0,
        fn reclaim(ctx: *anyopaque, need: usize) usize {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.calls += 1;
            _ = need;
            const h = p.held orelse return 0;
            p.a.free(h);
            p.held = null;
            return h.len;
        }
    };
    var acc = AccountingAllocator.init(std.testing.allocator);
    const a = acc.allocator();
    var pool: Pool = .{ .a = a };
    acc.reclaimer = .{ .ctx = &pool, .reclaim = Pool.reclaim };
    acc.setLimit(1000);
    pool.held = try a.alloc(u8, 600);
    // 600 held: 500 more fit only after the reclaimer frees the 600.
    const buf = try a.alloc(u8, 500);
    try std.testing.expectEqual(1, pool.calls);
    try std.testing.expect(!acc.exceeded.load(.monotonic));
    try std.testing.expectEqual(500, acc.bytesUsed());
    // Nothing left to free: refused.
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 600));
    try std.testing.expectEqual(2, pool.calls);
    try std.testing.expect(acc.exceeded.load(.monotonic));
    // A lowered limit trims.
    pool.held = try a.alloc(u8, 300);
    acc.setLimit(600);
    acc.trim();
    try std.testing.expectEqual(500, acc.bytesUsed());
    a.free(buf);
}
