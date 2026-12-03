//! SQL types, their names, physical representation, and the rules for a
//! common type of two values (numeric widening). A type added at runtime
//! (`AddedType`, through the type registry) is a name over a core storage
//! type.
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

/// A type added at runtime (design D3 of numeric-types): a name over a core
/// storage type, which every operator handles as its storage type. Owned by
/// the type registry, which never frees an entry while its database lives.
pub const AddedType = struct {
    /// Upper-case, as `typeof` shows it.
    name: []const u8,
    /// A core type, never itself added.
    storage: SqlType,
};

pub const SqlType = union(enum) {
    /// The type of the `NULL` literal.
    null,
    boolean,
    /// 8-bit integer.
    tinyint,
    /// 16-bit integer.
    smallint,
    /// 32-bit integer.
    integer,
    /// 64-bit integer.
    bigint,
    /// 32-bit IEEE float.
    real,
    double,
    decimal: Decimal,
    varchar,
    /// A type added at runtime.
    added: *const AddedType,

    pub const Family = enum { null, boolean, numeric, text };

    pub fn family(t: SqlType) Family {
        return switch (t) {
            .null => .null,
            .boolean => .boolean,
            .tinyint, .smallint, .integer, .bigint, .real, .double, .decimal => .numeric,
            .varchar => .text,
            .added => |a| a.storage.family(),
        };
    }

    /// The type itself, or for an added type its storage type.
    pub fn base(t: SqlType) SqlType {
        return switch (t) {
            .added => |a| a.storage,
            else => t,
        };
    }

    pub fn isInteger(t: SqlType) bool {
        return switch (t) {
            .tinyint, .smallint, .integer, .bigint => true,
            else => false,
        };
    }

    /// `REAL` or `DOUBLE`.
    pub fn isFloat(t: SqlType) bool {
        return t == .real or t == .double;
    }

    /// The width rank of an integer type, for widening.
    fn integerRank(t: SqlType) u8 {
        return switch (t) {
            .tinyint => 0,
            .smallint => 1,
            .integer => 2,
            else => 3,
        };
    }

    pub fn eql(a: SqlType, b: SqlType) bool {
        return switch (a) {
            .decimal => |d| b == .decimal and d.eql(b.decimal),
            .added => |x| b == .added and x == b.added,
            else => std.meta.activeTag(a) == std.meta.activeTag(b),
        };
    }

    /// The type as a decimal for decimal arithmetic rules: `TINYINT` counts
    /// as `DECIMAL(3,0)`, `SMALLINT` as `DECIMAL(5,0)`, `INTEGER` as
    /// `DECIMAL(10,0)`, `BIGINT` as `DECIMAL(19,0)`.
    pub fn asDecimal(t: SqlType) ?Decimal {
        return switch (t) {
            .tinyint => .{ .precision = 3, .scale = 0 },
            .smallint => .{ .precision = 5, .scale = 0 },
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
            .tinyint => try w.writeAll("TINYINT"),
            .smallint => try w.writeAll("SMALLINT"),
            .integer => try w.writeAll("INTEGER"),
            .bigint => try w.writeAll("BIGINT"),
            .real => try w.writeAll("REAL"),
            .double => try w.writeAll("DOUBLE"),
            .decimal => |d| try w.print("DECIMAL({d},{d})", .{ d.precision, d.scale }),
            .varchar => try w.writeAll("VARCHAR"),
            .added => |a| try w.writeAll(a.name),
        }
    }

    /// How values of the type are stored in vectors (design D4).
    pub fn physical(t: SqlType) Physical {
        return switch (t) {
            .null => .none,
            .boolean => .boolean,
            .tinyint => .i8,
            .smallint => .i16,
            .integer => .i32,
            .bigint => .i64,
            .real => .f32,
            .double => .f64,
            .decimal => |d| if (d.precision <= max_small_decimal_precision) .i64 else .i128,
            .varchar => .string,
            .added => |a| a.storage.physical(),
        };
    }
};

/// Physical storage of one value in a vector.
pub const Physical = enum {
    /// No storage: every value is NULL.
    none,
    /// One byte, 0 or 1.
    boolean,
    i8,
    i16,
    i32,
    i64,
    i128,
    f32,
    f64,
    /// A 16-byte string view.
    string,
};

pub fn decimal(precision: u8, scale: u8) SqlType {
    return .{ .decimal = .{ .precision = precision, .scale = scale } };
}

/// The common type of two values (`CASE` branches, `coalesce`, `VALUES`
/// columns, comparison operands), or null if their families differ.
/// `NULL` adapts to anything; integers widen `TINYINT` → `SMALLINT` →
/// `INTEGER` → `BIGINT` → `DECIMAL` → `DOUBLE`; two `REAL`s stay `REAL`,
/// `REAL` with any other number is `DOUBLE`; two decimals keep the larger
/// integer part and the larger scale, capped at 38 digits. An added type
/// combines only with itself (and `NULL`).
pub fn commonType(a: SqlType, b: SqlType) ?SqlType {
    if (a == .null) return b;
    if (b == .null) return a;
    if (a == .added or b == .added) return if (a.eql(b)) a else null;
    if (a.family() != b.family()) return null;
    if (a.family() != .numeric) return a;
    if (a == .real and b == .real) return .real;
    if (a.isFloat() or b.isFloat()) return .double;
    if (a == .decimal or b == .decimal) {
        const da = a.asDecimal().?;
        const db = b.asDecimal().?;
        const scale = @max(da.scale, db.scale);
        const integer_digits = @max(da.integerDigits(), db.integerDigits());
        const precision: u8 = @min(max_decimal_precision, integer_digits + scale);
        return decimal(@max(precision, scale), scale);
    }
    return if (a.integerRank() >= b.integerRank()) a else b;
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
    try expectName("TINYINT", .tinyint);
    try expectName("SMALLINT", .smallint);
    try expectName("INTEGER", .integer);
    try expectName("REAL", .real);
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
    try testing.expectEqual(Physical.i8, (SqlType{ .tinyint = {} }).physical());
    try testing.expectEqual(Physical.i16, (SqlType{ .smallint = {} }).physical());
    try testing.expectEqual(Physical.f32, (SqlType{ .real = {} }).physical());
}

test "added types" {
    const label: AddedType = .{ .name = "LABEL", .storage = .varchar };
    const other: AddedType = .{ .name = "OTHER", .storage = .varchar };
    const t: SqlType = .{ .added = &label };
    try expectName("LABEL", t);
    try testing.expectEqual(Physical.string, t.physical());
    try testing.expectEqual(SqlType.Family.text, t.family());
    try testing.expect(t.eql(t));
    try testing.expect(!t.eql(.{ .added = &other }));
    try testing.expect(!t.eql(.varchar));
    try testing.expect(commonType(t, .null).?.eql(t));
    try testing.expect(commonType(.null, t).?.eql(t));
    try testing.expect(commonType(t, t).?.eql(t));
    try testing.expect(commonType(t, .varchar) == null);
    try testing.expect(commonType(.varchar, t) == null);
    try testing.expect(commonType(t, .{ .added = &other }) == null);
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
        .{ .a = .tinyint, .b = .smallint, .want = .smallint },
        .{ .a = .smallint, .b = .tinyint, .want = .smallint },
        .{ .a = .tinyint, .b = .integer, .want = .integer },
        .{ .a = .smallint, .b = .bigint, .want = .bigint },
        .{ .a = .tinyint, .b = .tinyint, .want = .tinyint },
        .{ .a = .tinyint, .b = decimal(2, 1), .want = decimal(4, 1) },
        .{ .a = .smallint, .b = decimal(2, 1), .want = decimal(6, 1) },
        .{ .a = .real, .b = .real, .want = .real },
        .{ .a = .real, .b = .tinyint, .want = .double },
        .{ .a = .bigint, .b = .real, .want = .double },
        .{ .a = .real, .b = decimal(2, 1), .want = .double },
        .{ .a = .real, .b = .double, .want = .double },
        .{ .a = .real, .b = .null, .want = .real },
        .{ .a = .real, .b = .varchar, .want = null },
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
