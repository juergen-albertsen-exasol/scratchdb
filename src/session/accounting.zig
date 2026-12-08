//! An allocator that counts the bytes it hands out (design D5) and
//! refuses those beyond its limit (design D2 of memory-limit). Every
//! allocation that counts against `memory_limit` goes through the
//! database's accounting allocator.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const AccountingAllocator = struct {
    child: Allocator,
    used: std.atomic.Value(usize) = .init(0),
    /// The most bytes it hands out; `no_limit` while none is set.
    limit: std.atomic.Value(usize) = .init(no_limit),
    /// Set when an allocation was refused for the limit; the session
    /// clears it before each statement.
    exceeded: std.atomic.Value(bool) = .init(false),

    pub const no_limit = std.math.maxInt(usize);

    pub fn init(child: Allocator) AccountingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *AccountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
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

    /// Counts `n` more bytes, unless that goes beyond the limit: then
    /// nothing is counted and `exceeded` is set.
    fn reserve(self: *AccountingAllocator, n: usize) bool {
        const before = self.used.fetchAdd(n, .monotonic);
        const after = std.math.add(usize, before, n) catch std.math.maxInt(usize);
        if (after <= self.limit.load(.monotonic)) return true;
        _ = self.used.fetchSub(n, .monotonic);
        self.exceeded.store(true, .monotonic);
        return false;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.reserve(len)) return null;
        return self.child.rawAlloc(len, alignment, ret_addr) orelse {
            _ = self.used.fetchSub(len, .monotonic);
            return null;
        };
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (grow > 0 and !self.reserve(grow)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
            if (grow > 0) _ = self.used.fetchSub(grow, .monotonic);
            return false;
        }
        if (grow == 0) _ = self.used.fetchSub(memory.len - new_len, .monotonic);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (grow > 0 and !self.reserve(grow)) return null;
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            if (grow > 0) _ = self.used.fetchSub(grow, .monotonic);
            return null;
        };
        if (grow == 0) _ = self.used.fetchSub(memory.len - new_len, .monotonic);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.used.fetchSub(memory.len, .monotonic);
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
