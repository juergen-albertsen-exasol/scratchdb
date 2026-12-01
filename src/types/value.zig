//! A single SQL value and conversions between all types (query-execution
//! spec, "Casts"). Used for constants at bind time and, row by row, by the
//! cast kernel.
const std = @import("std");
const sql_type = @import("sql_type.zig");
const cast = @import("cast.zig");
const decimal = @import("decimal.zig");
const text = @import("text.zig");
const SqlType = sql_type.SqlType;

/// A value; its `SqlType` travels separately. `INTEGER` and `BIGINT` both
/// use `int`; decimals are scaled integers.
pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i64,
    double: f64,
    decimal: i128,
    varchar: []const u8,

    pub fn isNull(v: Value) bool {
        return v == .null;
    }
};

pub const Error = cast.Error || error{OutOfMemory};

/// Writes the value text of `v` (of type `t`). NULL writes nothing.
pub fn writeText(w: *std.Io.Writer, v: Value, t: SqlType) std.Io.Writer.Error!void {
    switch (v) {
        .null => {},
        .boolean => |b| try text.writeBool(w, b),
        .int => |i| try text.writeInt(w, i),
        .double => |d| try text.writeDouble(w, d),
        .decimal => |d| try text.writeDecimal(w, d, t.decimal.scale),
        .varchar => |s| try w.writeAll(s),
    }
}

/// The value text of `v`, allocated in `arena`.
pub fn toText(arena: std.mem.Allocator, v: Value, t: SqlType) error{OutOfMemory}![]const u8 {
    if (v == .varchar) return v.varchar;
    var out: std.Io.Writer.Allocating = .init(arena);
    writeText(&out.writer, v, t) catch return error.OutOfMemory;
    return out.written();
}

/// Converts `v` from type `from` to type `to`. Text input is parsed; numbers
/// are rounded as the spec says; values out of range fail.
pub fn convert(arena: std.mem.Allocator, v: Value, from: SqlType, to: SqlType) Error!Value {
    if (v == .null or from == .null) return .null;
    if (from.eql(to)) return v;
    switch (to) {
        .null => return .null,
        .varchar => return .{ .varchar = try toText(arena, v, from) },
        .boolean => return .{ .boolean = switch (v) {
            .varchar => |s| try cast.parseBool(s),
            .int => |i| i != 0,
            .decimal => |d| d != 0,
            .double => |d| d != 0,
            .boolean => |b| b,
            .null => unreachable,
        } },
        .integer, .bigint => {
            const i: i64 = switch (v) {
                .varchar => |s| if (to == .integer) try cast.parseInt(i32, s) else try cast.parseInt(i64, s),
                .int => |i| i,
                .decimal => |d| try cast.decimalToInt(i64, d, from.decimal.scale),
                .double => |d| try cast.doubleToInt(i64, d),
                .boolean => |b| @intFromBool(b),
                .null => unreachable,
            };
            if (to == .integer and std.math.cast(i32, i) == null) return error.OutOfRange;
            return .{ .int = i };
        },
        .double => return .{ .double = switch (v) {
            .varchar => |s| try cast.parseDouble(s),
            .int => |i| @floatFromInt(i),
            .decimal => |d| cast.decimalToDouble(d, from.decimal.scale),
            .double => |d| d,
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            .null => unreachable,
        } },
        .decimal => |target| return .{ .decimal = switch (v) {
            .varchar => |s| try cast.parseDecimalAs(s, target),
            .int => |i| try cast.intToDecimal(i, target),
            .decimal => |d| decimal.rescale(d, from.decimal.scale, target.scale, target.precision) catch return error.OutOfRange,
            .double => |d| try cast.doubleToDecimal(d, target),
            .boolean => |b| try cast.intToDecimal(@intFromBool(b), target),
            .null => unreachable,
        } },
    }
}

const testing = std.testing;

test "conversions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dec = sql_type.decimal;

    try testing.expectEqual(Value{ .int = 42 }, try convert(a, .{ .varchar = " 42 " }, .varchar, .integer));
    try testing.expectError(error.OutOfRange, convert(a, .{ .int = 3000000000 }, .bigint, .integer));
    try testing.expectEqual(Value{ .decimal = 250 }, try convert(a, .{ .varchar = "2.50" }, .varchar, dec(4, 2)));
    try testing.expectEqual(Value{ .double = 1000 }, try convert(a, .{ .varchar = "1e3" }, .varchar, .double));
    try testing.expectEqual(Value{ .boolean = true }, try convert(a, .{ .varchar = "Yes" }, .varchar, .boolean));
    try testing.expectEqual(Value{ .int = 2 }, try convert(a, .{ .double = 2.5 }, .double, .integer));
    try testing.expectEqual(Value{ .int = 3 }, try convert(a, .{ .decimal = 25 }, dec(2, 1), .integer));
    try testing.expectEqual(Value{ .decimal = 13 }, try convert(a, .{ .decimal = 125 }, dec(3, 2), dec(3, 1)));
    try testing.expectEqual(Value{ .decimal = 50 }, try convert(a, .{ .int = 5 }, .bigint, dec(3, 1)));
    try testing.expectEqual(Value{ .boolean = false }, try convert(a, .{ .int = 0 }, .bigint, .boolean));
    try testing.expectEqual(Value{ .int = 1 }, try convert(a, .{ .boolean = true }, .boolean, .bigint));
    try testing.expectEqual(Value.null, try convert(a, .null, .null, .integer));
    try testing.expectEqualStrings("1.50", (try convert(a, .{ .decimal = 150 }, dec(3, 2), .varchar)).varchar);
    try testing.expectEqualStrings("3.0", (try convert(a, .{ .double = 3 }, .double, .varchar)).varchar);
    try testing.expectEqualStrings("false", (try convert(a, .{ .boolean = false }, .boolean, .varchar)).varchar);
    try testing.expectError(error.InvalidText, convert(a, .{ .varchar = "abc" }, .varchar, .integer));
    try testing.expectEqual(Value{ .double = 0.5 }, try convert(a, .{ .decimal = 5 }, dec(1, 1), .double));
}
