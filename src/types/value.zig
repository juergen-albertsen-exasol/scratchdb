//! A single SQL value and conversions between all types (query-execution
//! spec, "Casts"). Used for constants at bind time and, row by row, by the
//! cast kernel.
const std = @import("std");
const sql_type = @import("sql_type.zig");
const cast = @import("cast.zig");
const decimal = @import("decimal.zig");
const text = @import("text.zig");
const datetime = @import("datetime.zig");
const interval = @import("interval.zig");
const SqlType = sql_type.SqlType;
const Interval = interval.Interval;

/// A value; its `SqlType` travels separately. Every integer type uses
/// `int`, `REAL` and `DOUBLE` use `double` (every `f32` is exact in `f64`);
/// decimals are scaled integers. `DATE` (days), `TIME` and `TIMESTAMP`
/// (microseconds) use `int` too.
pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i64,
    double: f64,
    decimal: i128,
    varchar: []const u8,
    interval: Interval,

    pub fn isNull(v: Value) bool {
        return v == .null;
    }
};

pub const Error = cast.Error || error{
    /// Date or time text with a time zone (step 5.3).
    TimeZone,
    OutOfMemory,
};

/// Writes the value text of `v` (of type `t`). NULL writes nothing.
pub fn writeText(w: *std.Io.Writer, v: Value, t: SqlType) std.Io.Writer.Error!void {
    switch (v) {
        .null => {},
        .boolean => |b| try text.writeBool(w, b),
        .int => |i| switch (t.base()) {
            .date => try datetime.writeDate(w, i),
            .time => try datetime.writeTime(w, i),
            .timestamp => try datetime.writeTimestamp(w, i),
            else => try text.writeInt(w, i),
        },
        .interval => |i| try interval.write(w, i),
        .double => |d| if (t.base() == .real) try text.writeFloat(f32, w, @floatCast(d)) else try text.writeDouble(w, d),
        .decimal => |d| try text.writeDecimal(w, d, t.base().decimal.scale),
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

/// Whether `CAST` from `from` to `to` exists: between all core types but
/// the date and time types, which convert only to and from `VARCHAR`,
/// `DATE` ↔ `TIMESTAMP` and `TIMESTAMP` → `TIME`; for an added type only
/// from `NULL` and to itself (design D3 of numeric-types).
pub fn castable(from: SqlType, to: SqlType) bool {
    if (from == .null or from.eql(to)) return true;
    if (from == .added or to == .added) return false;
    const temporal_from = isTemporal(from);
    const temporal_to = isTemporal(to);
    if (!temporal_from and !temporal_to) return true;
    if (from == .varchar or to == .varchar) return true;
    return (from == .date and to == .timestamp) or
        (from == .timestamp and to == .date) or
        (from == .timestamp and to == .time);
}

fn isTemporal(t: SqlType) bool {
    return switch (t.family()) {
        .datetime, .time, .interval => true,
        else => false,
    };
}

fn parseError(err: datetime.ParseError) Error {
    return switch (err) {
        error.InvalidText => error.InvalidText,
        error.OutOfRange => error.OutOfRange,
        error.TimeZone => error.TimeZone,
    };
}

/// Converts `v` from type `from` to type `to`. Text input is parsed; numbers
/// are rounded as the spec says; values out of range fail.
pub fn convert(arena: std.mem.Allocator, v: Value, from: SqlType, to: SqlType) Error!Value {
    if (v == .null or from == .null) return .null;
    if (from.eql(to)) return v;
    if (from == .added) return error.OutOfRange;
    if (to != .added and !castable(from, to)) return error.InvalidText;
    switch (to) {
        .null => return .null,
        .added => return error.OutOfRange,
        .varchar => return .{ .varchar = try toText(arena, v, from) },
        .date => return .{ .int = switch (v) {
            .varchar => |s| datetime.parseDate(s, .normal) catch |err| return parseError(err),
            .int => |i| if (from == .timestamp) datetime.timestampDate(i) else i,
            else => return error.InvalidText,
        } },
        .timestamp => return .{ .int = switch (v) {
            .varchar => |s| datetime.parseTimestamp(s, .normal) catch |err| return parseError(err),
            .int => |i| if (from == .date) datetime.dateToTimestamp(@intCast(i)) else i,
            else => return error.InvalidText,
        } },
        .time => return .{ .int = switch (v) {
            .varchar => |s| datetime.parseTime(s) catch |err| return parseError(err),
            .int => |i| if (from == .timestamp) datetime.timestampTime(i) else i,
            else => return error.InvalidText,
        } },
        .interval => return .{ .interval = switch (v) {
            .varchar => |s| interval.parse(s) catch |err| return switch (err) {
                error.InvalidText => error.InvalidText,
                error.OutOfRange => error.OutOfRange,
            },
            .interval => |i| i,
            else => return error.InvalidText,
        } },
        .boolean => return .{ .boolean = switch (v) {
            .varchar => |s| try cast.parseBool(s),
            .int => |i| i != 0,
            .decimal => |d| d != 0,
            .double => |d| d != 0,
            .boolean => |b| b,
            .null => return .null,
            .interval => return error.InvalidText,
        } },
        .tinyint, .smallint, .integer, .bigint => {
            const i: i64 = switch (v) {
                .varchar => |s| try cast.parseInt(i64, s),
                .int => |i| i,
                .decimal => |d| try cast.decimalToInt(i64, d, from.base().decimal.scale),
                .double => |d| try cast.doubleToInt(i64, d),
                .boolean => |b| @intFromBool(b),
                .null => return .null,
                .interval => return error.InvalidText,
            };
            if (!cast.intFits(to, i)) return error.OutOfRange;
            return .{ .int = i };
        },
        .real => return .{ .double = switch (v) {
            .varchar => |s| try cast.parseReal(s),
            .int => |i| cast.intToReal(i),
            .decimal => |d| try cast.decimalToReal(d, from.base().decimal.scale),
            .double => |d| try cast.doubleToReal(d),
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            .null => return .null,
            .interval => return error.InvalidText,
        } },
        .double => return .{ .double = switch (v) {
            .varchar => |s| try cast.parseDouble(s),
            .int => |i| @floatFromInt(i),
            .decimal => |d| cast.decimalToDouble(d, from.base().decimal.scale),
            .double => |d| d,
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            .null => return .null,
            .interval => return error.InvalidText,
        } },
        .decimal => |target| return .{ .decimal = switch (v) {
            .varchar => |s| try cast.parseDecimalAs(s, target),
            .int => |i| try cast.intToDecimal(i, target),
            .decimal => |d| decimal.rescale(d, from.base().decimal.scale, target.scale, target.precision) catch return error.OutOfRange,
            .double => |d| try cast.doubleToDecimal(d, target),
            .boolean => |b| try cast.intToDecimal(@intFromBool(b), target),
            .null => return .null,
            .interval => return error.InvalidText,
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

test "conversions of the small types and REAL" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dec = sql_type.decimal;
    const f32_1_1: f64 = @as(f32, 1.1);

    try testing.expectEqual(Value{ .int = -128 }, try convert(a, .{ .varchar = " -128 " }, .varchar, .tinyint));
    try testing.expectError(error.OutOfRange, convert(a, .{ .int = 128 }, .bigint, .tinyint));
    try testing.expectError(error.OutOfRange, convert(a, .{ .int = 40000 }, .integer, .smallint));
    try testing.expectError(error.OutOfRange, convert(a, .{ .varchar = "32768" }, .varchar, .smallint));
    try testing.expectEqual(Value{ .int = 2 }, try convert(a, .{ .double = 2.5 }, .real, .smallint));
    try testing.expectEqual(Value{ .int = 4 }, try convert(a, .{ .double = 3.5 }, .real, .tinyint));
    try testing.expectError(error.OutOfRange, convert(a, .{ .double = -129.4 }, .real, .tinyint));
    try testing.expectEqual(Value{ .int = -7 }, try convert(a, .{ .decimal = -70 }, dec(2, 1), .tinyint));
    try testing.expectEqual(Value{ .decimal = -70 }, try convert(a, .{ .int = -7 }, .tinyint, dec(4, 1)));
    try testing.expectEqual(Value{ .boolean = true }, try convert(a, .{ .int = 1 }, .tinyint, .boolean));
    try testing.expectEqual(Value{ .int = 1 }, try convert(a, .{ .boolean = true }, .boolean, .smallint));

    try testing.expectEqual(Value{ .double = f32_1_1 }, try convert(a, .{ .decimal = 11 }, dec(2, 1), .real));
    try testing.expectEqual(Value{ .double = f32_1_1 }, try convert(a, .{ .varchar = "1.1" }, .varchar, .real));
    try testing.expectEqual(Value{ .double = f32_1_1 }, try convert(a, .{ .double = 1.1 }, .double, .real));
    try testing.expectEqual(Value{ .double = 16777216 }, try convert(a, .{ .int = 16777217 }, .bigint, .real));
    try testing.expectError(error.OutOfRange, convert(a, .{ .varchar = "1e39" }, .varchar, .real));
    try testing.expectError(error.OutOfRange, convert(a, .{ .double = 1e300 }, .double, .real));
    try testing.expectEqual(Value{ .double = f32_1_1 }, try convert(a, .{ .double = f32_1_1 }, .real, .double));
    try testing.expectEqualStrings("1.1", (try convert(a, .{ .double = f32_1_1 }, .real, .varchar)).varchar);
    try testing.expectEqualStrings("1.100000023841858", (try convert(a, .{ .double = f32_1_1 }, .double, .varchar)).varchar);
    try testing.expectEqualStrings("-128", (try convert(a, .{ .int = -128 }, .tinyint, .varchar)).varchar);
}

test "casts of added types" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const label: sql_type.AddedType = .{ .name = "LABEL", .storage = .varchar };
    const t: SqlType = .{ .added = &label };
    try testing.expect(castable(.null, t));
    try testing.expect(castable(t, t));
    try testing.expect(!castable(.varchar, t));
    try testing.expect(!castable(t, .varchar));
    try testing.expectEqual(Value.null, try convert(a, .null, .null, t));
    try testing.expectEqualStrings("x", (try convert(a, .{ .varchar = "x" }, t, t)).varchar);
    try testing.expectError(error.OutOfRange, convert(a, .{ .varchar = "x" }, .varchar, t));
    try testing.expectError(error.OutOfRange, convert(a, .{ .varchar = "1" }, t, .bigint));
}

test "casts of dates, times and intervals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const day = datetime.day_us;
    const d = (try convert(a, .{ .varchar = " 2024-01-05 " }, .varchar, .date)).int;
    try testing.expectEqual(datetime.daysFromCivil(2024, 1, 5), d);
    try testing.expectEqualStrings("2024-01-05", (try convert(a, .{ .int = d }, .date, .varchar)).varchar);
    try testing.expectEqual(Value{ .int = d * day }, try convert(a, .{ .int = d }, .date, .timestamp));
    try testing.expectEqual(Value{ .int = d }, try convert(a, .{ .int = d * day + day - 1 }, .timestamp, .date));
    try testing.expectEqual(Value{ .int = 10 * datetime.hour_us + 500_000 }, try convert(a, .{ .int = d * day + 10 * datetime.hour_us + 500_000 }, .timestamp, .time));
    try testing.expectEqualStrings("2024-01-05 10:00:00", (try convert(a, (try convert(a, .{ .varchar = "2024-01-05 10:00" }, .varchar, .timestamp)), .timestamp, .varchar)).varchar);
    try testing.expectEqualStrings("10:30:00", (try convert(a, (try convert(a, .{ .varchar = "10:30" }, .varchar, .time)), .time, .varchar)).varchar);
    try testing.expectEqualStrings("1 day 02:00:00", (try convert(a, (try convert(a, .{ .varchar = "1 day 2 hours" }, .varchar, .interval)), .interval, .varchar)).varchar);
    try testing.expectEqual(Value.null, try convert(a, .null, .date, .timestamp));
    try testing.expectError(error.TimeZone, convert(a, .{ .varchar = "2024-01-01 10:00Z" }, .varchar, .timestamp));
    try testing.expectError(error.InvalidText, convert(a, .{ .varchar = "now" }, .varchar, .timestamp));
    try testing.expectError(error.OutOfRange, convert(a, .{ .varchar = "2147483648 days" }, .varchar, .interval));
}

test "refused casts of dates, times and intervals" {
    try testing.expect(castable(.varchar, .date) and castable(.date, .varchar));
    try testing.expect(castable(.varchar, .interval) and castable(.interval, .varchar));
    try testing.expect(castable(.date, .timestamp) and castable(.timestamp, .date) and castable(.timestamp, .time));
    try testing.expect(castable(.null, .interval));
    const refused = [_][2]SqlType{
        .{ .bigint, .date },                     .{ .date, .bigint },     .{ .date, .time },
        .{ .time, .date },                       .{ .time, .timestamp },  .{ .timestamp, .double },
        .{ .boolean, .interval },                .{ .interval, .bigint }, .{ .interval, .time },
        .{ sql_type.decimal(5, 1), .timestamp },
    };
    for (refused) |pair| try testing.expect(!castable(pair[0], pair[1]));
}
