//! The total memory available to the process (design D5 of
//! memory-limit): the machine's memory, lowered on Linux to the
//! container's cgroup limit. `memory_limit` defaults to 80% of it, and a
//! percentage is of it. Every release target is handled here; elsewhere
//! the total is unknown (null).
const std = @import("std");
const builtin = @import("builtin");

/// The total memory in bytes, or null when it cannot be found.
pub fn total(io: std.Io) ?u64 {
    const machine = std.process.totalSystemMemory() catch return null;
    if (builtin.os.tag != .linux) return machine;
    const limit = cgroupLimit(io) orelse return machine;
    return @min(machine, limit);
}

/// The cgroup's memory limit: v2's `memory.max`, else v1's
/// `memory.limit_in_bytes`; null without one.
fn cgroupLimit(io: std.Io) ?u64 {
    var buf: [64]u8 = undefined;
    const dir = std.Io.Dir.cwd();
    if (dir.readFile(io, "/sys/fs/cgroup/memory.max", &buf)) |text| return parseLimit(text) else |_| {}
    if (dir.readFile(io, "/sys/fs/cgroup/memory/memory.limit_in_bytes", &buf)) |text| return parseLimit(text) else |_| {}
    return null;
}

/// A cgroup file's limit: a number of bytes, or `max` (v2) or a number
/// near `maxInt(i64)` (v1's "unlimited", rounded down to pages) for none.
fn parseLimit(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, t, "max")) return null;
    const n = std.fmt.parseInt(u64, t, 10) catch return null;
    if (n == 0 or n >= std.math.maxInt(i64) / 2) return null;
    return n;
}

/// 80% of the total, rounded down: the default limit.
pub fn defaultLimit(total_bytes: u64) u64 {
    return @intCast(@as(u128, total_bytes) * 4 / 5);
}

const testing = std.testing;

test "cgroup limits" {
    try testing.expectEqual(@as(?u64, 2147483648), parseLimit("2147483648\n"));
    try testing.expectEqual(@as(?u64, null), parseLimit("max\n"));
    try testing.expectEqual(@as(?u64, null), parseLimit("9223372036854771712\n"));
    try testing.expectEqual(@as(?u64, null), parseLimit("0"));
    try testing.expectEqual(@as(?u64, null), parseLimit("lots"));
}

test "the default is 80% of the total" {
    try testing.expectEqual(800, defaultLimit(1000));
    try testing.expectEqual(13743895347, defaultLimit(17179869184));
}
