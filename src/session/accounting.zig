//! An allocator that counts the bytes it hands out (design D5). Every
//! allocation that counts against the memory limit goes through the
//! database's accounting allocator; step 14 adds the limit itself.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const AccountingAllocator = struct {
    child: Allocator,
    used: std.atomic.Value(usize) = .init(0),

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

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.used.fetchAdd(len, .monotonic);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.account(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.account(memory.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *AccountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.used.fetchSub(memory.len, .monotonic);
    }

    fn account(self: *AccountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len > old_len) {
            _ = self.used.fetchAdd(new_len - old_len, .monotonic);
        } else {
            _ = self.used.fetchSub(old_len - new_len, .monotonic);
        }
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
