//! String views (design D4 of zig-walking-skeleton): 16 bytes per value,
//! up to 12 bytes inline, otherwise length, 4-byte prefix and a pointer to
//! bytes that must outlive the view (Arrow `Utf8View` / Umbra layout).
const std = @import("std");

/// A 16-byte string view (Arrow `Utf8View` / Umbra string layout, with a
/// pointer instead of Arrow's buffer index and offset).
pub const StringView = extern struct {
    len: u32,
    prefix: [4]u8,
    rest: extern union {
        tail: [8]u8,
        ptr: [*]const u8,
    },

    pub const max_inline = 12;

    /// For long strings, `bytes` must outlive the view.
    pub fn init(bytes: []const u8) StringView {
        var v: StringView = .{ .len = @intCast(bytes.len), .prefix = @splat(0), .rest = .{ .tail = @splat(0) } };
        if (bytes.len <= max_inline) {
            const dst: [*]u8 = @ptrCast(&v.prefix);
            @memcpy(dst[0..bytes.len], bytes);
        } else {
            @memcpy(&v.prefix, bytes[0..4]);
            v.rest = .{ .ptr = bytes.ptr };
        }
        return v;
    }

    /// The bytes; for inline strings they live inside the view itself.
    pub fn slice(v: *const StringView) []const u8 {
        if (v.len <= max_inline) {
            const p: [*]const u8 = @ptrCast(&v.prefix);
            return p[0..v.len];
        }
        return v.rest.ptr[0..v.len];
    }

    pub fn eql(a: *const StringView, b: *const StringView) bool {
        // Length and prefix decide most comparisons without the bytes.
        if (a.len != b.len or !std.mem.eql(u8, &a.prefix, &b.prefix)) return false;
        return std.mem.eql(u8, a.slice(), b.slice());
    }

    pub fn order(a: *const StringView, b: *const StringView) std.math.Order {
        const prefix_order = std.mem.order(u8, &a.prefix, &b.prefix);
        if (prefix_order != .eq and @min(a.len, b.len) >= 4) return prefix_order;
        return std.mem.order(u8, a.slice(), b.slice());
    }
};

comptime {
    std.debug.assert(@sizeOf(StringView) == 16);
}

const testing = std.testing;

test "string views: inline and long" {
    const short = StringView.init("hello");
    try testing.expectEqualStrings("hello", short.slice());
    const twelve = StringView.init("exactly12byt");
    try testing.expectEqualStrings("exactly12byt", twelve.slice());
    const long_text = "a longer string, out of line";
    const long = StringView.init(long_text);
    try testing.expectEqualStrings(long_text, long.slice());
    try testing.expectEqualStrings("a lo", &long.prefix);
    try testing.expect(long.eql(&StringView.init(long_text)));
    try testing.expect(!short.eql(&StringView.init("hellp")));
    try testing.expectEqual(std.math.Order.lt, StringView.init("B").order(&StringView.init("a")));
    try testing.expectEqual(std.math.Order.lt, StringView.init("abcdef").order(&StringView.init("abcdeg")));
    try testing.expectEqual(std.math.Order.lt, StringView.init("ab").order(&StringView.init("abc")));
    try testing.expectEqual(std.math.Order.gt, StringView.init("abd longer text").order(&StringView.init("abc longer text")));
}
