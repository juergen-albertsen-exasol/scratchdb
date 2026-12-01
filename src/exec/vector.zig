//! Vectors and batches (design D4).
//!
//! A vector holds the values of one column for up to `batch_size` rows:
//! a validity bitmap (bit set = value present, 64 rows per word) and the
//! values in the type's physical layout. A constant vector stores one value
//! that stands for every row. Strings are 16-byte views: up to 12 bytes
//! inline, otherwise length, 4-byte prefix and a pointer to bytes owned by
//! the vector's allocator.
const std = @import("std");
const build_options = @import("build_options");
const types = @import("../types.zig");
const SqlType = types.SqlType;
const Value = types.Value;

pub const batch_size: u32 = build_options.batch_size;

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

pub const Data = union(enum) {
    none,
    boolean: []u8,
    i32: []i32,
    i64: []i64,
    i128: []i128,
    f64: []f64,
    string: []StringView,
};

pub const Vector = struct {
    type: SqlType,
    /// Number of rows; 1 storage slot when `constant`.
    len: u32,
    constant: bool,
    validity: []u64,
    data: Data,

    /// A flat vector with `len` rows, all NULL until set.
    pub fn init(a: std.mem.Allocator, t: SqlType, len: u32) error{OutOfMemory}!Vector {
        return initSlots(a, t, len, len, false);
    }

    /// A vector of `len` rows that all have the value `v`.
    pub fn initConstant(a: std.mem.Allocator, t: SqlType, v: Value, len: u32) error{OutOfMemory}!Vector {
        var vec = try initSlots(a, t, len, 1, true);
        try vec.set(a, 0, v);
        return vec;
    }

    fn initSlots(a: std.mem.Allocator, t: SqlType, len: u32, slots: u32, constant: bool) error{OutOfMemory}!Vector {
        const words = (slots + 63) / 64;
        const validity = try a.alloc(u64, words);
        @memset(validity, 0);
        const data: Data = switch (t.physical()) {
            .none => .none,
            .boolean => .{ .boolean = try a.alloc(u8, slots) },
            .i32 => .{ .i32 = try a.alloc(i32, slots) },
            .i64 => .{ .i64 = try a.alloc(i64, slots) },
            .i128 => .{ .i128 = try a.alloc(i128, slots) },
            .f64 => .{ .f64 = try a.alloc(f64, slots) },
            .string => .{ .string = try a.alloc(StringView, slots) },
        };
        return .{ .type = t, .len = len, .constant = constant, .validity = validity, .data = data };
    }

    fn slot(v: *const Vector, row: u32) u32 {
        return if (v.constant) 0 else row;
    }

    pub fn isValid(v: *const Vector, row: u32) bool {
        const s = v.slot(row);
        return (v.validity[s / 64] >> @intCast(s % 64)) & 1 == 1;
    }

    pub fn setValid(v: *Vector, row: u32, valid: bool) void {
        const s = v.slot(row);
        const bit = @as(u64, 1) << @intCast(s % 64);
        if (valid) v.validity[s / 64] |= bit else v.validity[s / 64] &= ~bit;
    }

    /// The value at `row`. Strings point into the vector's storage.
    pub fn get(v: *const Vector, row: u32) Value {
        if (!v.isValid(row)) return .null;
        const s = v.slot(row);
        return switch (v.data) {
            .none => .null,
            .boolean => |d| .{ .boolean = d[s] != 0 },
            .i32 => |d| .{ .int = d[s] },
            .i64 => |d| if (v.type == .decimal) .{ .decimal = d[s] } else .{ .int = d[s] },
            .i128 => |d| .{ .decimal = d[s] },
            .f64 => |d| .{ .double = d[s] },
            .string => |d| .{ .varchar = d[s].slice() },
        };
    }

    /// Sets `row` to `value` (NULL clears the validity bit). Long strings are
    /// copied into `a`, which must outlive the vector's use.
    pub fn set(v: *Vector, a: std.mem.Allocator, row: u32, value: Value) error{OutOfMemory}!void {
        const s = v.slot(row);
        if (value == .null) {
            v.setValid(row, false);
            return;
        }
        v.setValid(row, true);
        switch (v.data) {
            .none => v.setValid(row, false),
            .boolean => |d| d[s] = @intFromBool(value.boolean),
            .i32 => |d| d[s] = @intCast(value.int),
            .i64 => |d| d[s] = if (v.type == .decimal) @intCast(value.decimal) else value.int,
            .i128 => |d| d[s] = value.decimal,
            .f64 => |d| d[s] = value.double,
            .string => |d| {
                const bytes = value.varchar;
                d[s] = StringView.init(if (bytes.len > StringView.max_inline) try a.dupe(u8, bytes) else bytes);
            },
        }
    }
};

/// The rows an operator works on: all rows `0..count` of the input, or the
/// rows listed in `sel` (indexes into the input).
pub const Rows = struct {
    count: u32,
    sel: ?[]const u16 = null,

    pub fn index(r: Rows, i: u32) u32 {
        return if (r.sel) |s| s[i] else i;
    }
};

pub const Batch = struct {
    /// Number of rows.
    len: u32,
    columns: []Vector,
};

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

test "flat vectors with validity" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var v = try Vector.init(a, .bigint, 130);
    try v.set(a, 0, .{ .int = 7 });
    try v.set(a, 129, .{ .int = -1 });
    try testing.expectEqual(Value{ .int = 7 }, v.get(0));
    try testing.expectEqual(Value.null, v.get(1));
    try testing.expectEqual(Value{ .int = -1 }, v.get(129));
    try v.set(a, 0, .null);
    try testing.expectEqual(Value.null, v.get(0));

    var d = try Vector.init(a, types.sql_type.decimal(20, 2), 2);
    try d.set(a, 1, .{ .decimal = 12345 });
    try testing.expectEqual(Value{ .decimal = 12345 }, d.get(1));
    var small = try Vector.init(a, types.sql_type.decimal(5, 2), 1);
    try small.set(a, 0, .{ .decimal = -150 });
    try testing.expectEqual(Value{ .decimal = -150 }, small.get(0));
    try testing.expect(small.data == .i64);

    var s = try Vector.init(a, .varchar, 2);
    var source = "not inline because long".*;
    try s.set(a, 0, .{ .varchar = &source });
    source[0] = 'X'; // the vector owns a copy
    try testing.expectEqualStrings("not inline because long", s.get(0).varchar);

    var n = try Vector.init(a, .null, 3);
    try testing.expectEqual(Value.null, n.get(2));
}

test "constant vectors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try Vector.initConstant(a, .varchar, .{ .varchar = "x" }, 2048);
    try testing.expectEqualStrings("x", c.get(2047).varchar);
    try testing.expectEqual(@as(usize, 1), c.data.string.len);
    const nulls = try Vector.initConstant(a, .bigint, .null, 10);
    try testing.expectEqual(Value.null, nulls.get(9));
}

test "rows with and without selection" {
    const all: Rows = .{ .count = 3 };
    try testing.expectEqual(2, all.index(2));
    const sel = [_]u16{ 0, 5, 9 };
    const some: Rows = .{ .count = 3, .sel = &sel };
    try testing.expectEqual(9, some.index(2));
}
