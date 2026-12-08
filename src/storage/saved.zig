//! The database-wide settings a data directory keeps (design D4 of
//! settings): names and value texts, which `SET GLOBAL` and `RESET
//! GLOBAL` change through the log and checkpoints write into the catalog
//! file. The session layer parses the texts; storage keeps them as they
//! are, also names it does not know.
const std = @import("std");

pub const Saved = struct {
    /// Keys and values owned (allocated with the `gpa` passed to `put`).
    map: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    /// Saves `value` under `name`, or drops `name` for null.
    pub fn put(s: *Saved, gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) error{OutOfMemory}!void {
        if (value) |v| {
            const owned_value = try gpa.dupe(u8, v);
            errdefer gpa.free(owned_value);
            const entry = try s.map.getOrPut(gpa, name);
            if (entry.found_existing) {
                gpa.free(entry.value_ptr.*);
            } else {
                entry.key_ptr.* = gpa.dupe(u8, name) catch |err| {
                    s.map.swapRemoveAt(entry.index);
                    return err;
                };
            }
            entry.value_ptr.* = owned_value;
        } else if (s.map.fetchOrderedRemove(name)) |kv| {
            gpa.free(kv.key);
            gpa.free(kv.value);
        }
    }

    /// A change whose memory is allocated, so that `apply` cannot fail.
    pub const Prepared = struct {
        name: []const u8,
        value: ?[]const u8,

        pub fn discard(p: Prepared, gpa: std.mem.Allocator) void {
            gpa.free(p.name);
            if (p.value) |v| gpa.free(v);
        }
    };

    pub fn prepare(s: *Saved, gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) error{OutOfMemory}!Prepared {
        try s.map.ensureUnusedCapacity(gpa, 1);
        const n = try gpa.dupe(u8, name);
        errdefer gpa.free(n);
        return .{ .name = n, .value = if (value) |v| try gpa.dupe(u8, v) else null };
    }

    /// Takes over `p`'s memory.
    pub fn apply(s: *Saved, gpa: std.mem.Allocator, p: Prepared) void {
        if (p.value) |v| {
            const entry = s.map.getOrPutAssumeCapacity(p.name);
            if (entry.found_existing) {
                gpa.free(p.name);
                gpa.free(entry.value_ptr.*);
            }
            entry.value_ptr.* = v;
        } else {
            if (s.map.fetchOrderedRemove(p.name)) |kv| {
                gpa.free(kv.key);
                gpa.free(kv.value);
            }
            gpa.free(p.name);
        }
    }

    pub fn deinit(s: *Saved, gpa: std.mem.Allocator) void {
        var it = s.map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        s.map.deinit(gpa);
        s.* = .{};
    }
};

test "put, replace and drop" {
    const gpa = std.testing.allocator;
    var s: Saved = .{};
    defer s.deinit(gpa);
    try s.put(gpa, "TimeZone", "UTC");
    try s.put(gpa, "TimeZone", "Asia/Tokyo");
    try s.put(gpa, "checkpoint_threshold", "1024");
    try std.testing.expectEqualStrings("Asia/Tokyo", s.map.get("TimeZone").?);
    try s.put(gpa, "TimeZone", null);
    try s.put(gpa, "nope", null);
    try std.testing.expect(s.map.get("TimeZone") == null);
    try std.testing.expectEqual(1, s.map.count());
}
