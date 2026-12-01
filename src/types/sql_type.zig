//! SQL types, their names, physical representation, and the rules for a
//! common type of two values (numeric widening).
const std = @import("std");

pub const max_decimal_precision = 38;
/// Decimals up to this precision are stored as `i64`, wider ones as `i128`.
pub const max_small_decimal_precision = 18;

pub const Decimal = struct {
    precision: u8,
    scale: u8,

    pub fn eql(a: Decimal, b: Decimal) bool {
        return a.precision == b.precision and a.scale == b.scale;
    }

    pub fn integerDigits(d: Decimal) u8 {
        return d.precision - d.scale;
    }
};

pub const SqlType = union(enum) {
    /// The type of the `NULL` literal.
    null,
    boolean,
    /// 32-bit integer.
    integer,
    /// 64-bit integer.
    bigint,
    double,
    decimal: Decimal,
    varchar,

    pub const Family = enum { null, boolean, numeric, text };

    pub fn family(t: SqlType) Family {
        return switch (t) {
            .null => .null,
            .boolean => .boolean,
            .integer, .bigint, .double, .decimal => .numeric,
            .varchar => .text,
        };
    }

    pub fn isInteger(t: SqlType) bool {
        return t == .integer or t == .bigint;
    }

    pub fn eql(a: SqlType, b: SqlType) bool {
        return switch (a) {
            .decimal => |d| b == .decimal and d.eql(b.decimal),
            else => std.meta.activeTag(a) == std.meta.activeTag(b),
        };
    }

    /// The type as a decimal for decimal arithmetic rules: `INTEGER` counts
    /// as `DECIMAL(10,0)`, `BIGINT` as `DECIMAL(19,0)`.
    pub fn asDecimal(t: SqlType) ?Decimal {
        return switch (t) {
            .integer => .{ .precision = 10, .scale = 0 },
            .bigint => .{ .precision = 19, .scale = 0 },
            .decimal => |d| d,
            else => null,
        };
    }

    /// The SQL type name users see (`typeof`, error messages).
    pub fn format(t: SqlType, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t) {
            .null => try w.writeAll("NULL"),
            .boolean => try w.writeAll("BOOLEAN"),
            .integer => try w.writeAll("INTEGER"),
            .bigint => try w.writeAll("BIGINT"),
            .double => try w.writeAll("DOUBLE"),
            .decimal => |d| try w.print("DECIMAL({d},{d})", .{ d.precision, d.scale }),
            .varchar => try w.writeAll("VARCHAR"),
        }
    }

    /// How values of the type are stored in vectors (design D4).
    pub fn physical(t: SqlType) Physical {
        return switch (t) {
            .null => .none,
            .boolean => .boolean,
            .integer => .i32,
            .bigint => .i64,
            .double => .f64,
            .decimal => |d| if (d.precision <= max_small_decimal_precision) .i64 else .i128,
            .varchar => .string,
        };
    }
};

/// Physical storage of one value in a vector.
pub const Physical = enum {
    /// No storage: every value is NULL.
    none,
    /// One byte, 0 or 1.
    boolean,
    i32,
    i64,
    i128,
    f64,
    /// A 16-byte string view.
    string,
};

pub fn decimal(precision: u8, scale: u8) SqlType {
    return .{ .decimal = .{ .precision = precision, .scale = scale } };
}

/// The common type of two values (`CASE` branches, `coalesce`, `VALUES`
/// columns, comparison operands), or null if their families differ.
/// `NULL` adapts to anything; numbers widen `INTEGER` → `BIGINT` →
/// `DECIMAL` → `DOUBLE`; two decimals keep the larger integer part and the
/// larger scale, capped at 38 digits.
pub fn commonType(a: SqlType, b: SqlType) ?SqlType {
    if (a == .null) return b;
    if (b == .null) return a;
    if (a.family() != b.family()) return null;
    if (a.family() != .numeric) return a;
    if (a == .double or b == .double) return .double;
    if (a == .decimal or b == .decimal) {
        const da = a.asDecimal().?;
        const db = b.asDecimal().?;
        const scale = @max(da.scale, db.scale);
        const integer_digits = @max(da.integerDigits(), db.integerDigits());
        const precision: u8 = @min(max_decimal_precision, integer_digits + scale);
        return decimal(@max(precision, scale), scale);
    }
    if (a == .bigint or b == .bigint) return .bigint;
    return .integer;
}

const testing = std.testing;

fn expectName(expected: []const u8, t: SqlType) !void {
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{t});
    try testing.expectEqualStrings(expected, w.buffered());
}

test "type names" {
    try expectName("NULL", .null);
    try expectName("BOOLEAN", .boolean);
    try expectName("INTEGER", .integer);
    try expectName("BIGINT", .bigint);
    try expectName("DOUBLE", .double);
    try expectName("DECIMAL(2,1)", decimal(2, 1));
    try expectName("DECIMAL(38,0)", decimal(38, 0));
    try expectName("VARCHAR", .varchar);
}

test "physical representation" {
    try testing.expectEqual(Physical.i64, decimal(18, 2).physical());
    try testing.expectEqual(Physical.i128, decimal(19, 0).physical());
    try testing.expectEqual(Physical.i32, (SqlType{ .integer = {} }).physical());
    try testing.expectEqual(Physical.string, (SqlType{ .varchar = {} }).physical());
    try testing.expectEqual(Physical.boolean, (SqlType{ .boolean = {} }).physical());
}

test "common types" {
    const cases = [_]struct { a: SqlType, b: SqlType, want: ?SqlType }{
        .{ .a = .null, .b = .varchar, .want = .varchar },
        .{ .a = .integer, .b = .null, .want = .integer },
        .{ .a = .integer, .b = .bigint, .want = .bigint },
        .{ .a = .bigint, .b = decimal(2, 1), .want = decimal(20, 1) },
        .{ .a = decimal(3, 2), .b = decimal(5, 1), .want = decimal(6, 2) },
        .{ .a = decimal(38, 0), .b = decimal(2, 1), .want = decimal(38, 1) },
        .{ .a = decimal(2, 1), .b = .double, .want = .double },
        .{ .a = .boolean, .b = .boolean, .want = .boolean },
        .{ .a = .bigint, .b = .varchar, .want = null },
        .{ .a = .boolean, .b = .integer, .want = null },
    };
    for (cases) |case| {
        const got = commonType(case.a, case.b);
        if (case.want) |want| {
            try testing.expect(got != null and got.?.eql(want));
        } else {
            try testing.expect(got == null);
        }
    }
}
