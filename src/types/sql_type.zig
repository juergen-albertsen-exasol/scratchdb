//! SQL types, their names, physical representation, and the rules for a
//! common type of two values (numeric widening, `DATE` to `TIMESTAMP`, both
//! to `TIMESTAMP WITH TIME ZONE`). A type added at runtime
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

/// A struct type's fields (design D1 of structs): at least one, names
/// unique ASCII case-insensitively, spelling kept. Interned with list
/// types (`registry.ListTypes`).
pub const StructType = struct {
    fields: []const Field,

    pub const Field = struct {
        name: []const u8,
        type: SqlType,
    };

    /// The index of the field `name`: the exact spelling first, then
    /// ASCII case-insensitively.
    pub fn find(st: *const StructType, name: []const u8) ?u32 {
        for (st.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        for (st.fields, 0..) |f, i| if (std.ascii.eqlIgnoreCase(f.name, name)) return @intCast(i);
        return null;
    }

    /// Same names (case-insensitively) in the same order and `eql` types.
    pub fn eql(a: *const StructType, b: *const StructType) bool {
        if (a == b) return true;
        if (a.fields.len != b.fields.len) return false;
        for (a.fields, b.fields) |x, y| {
            if (!std.ascii.eqlIgnoreCase(x.name, y.name) or !x.type.eql(y.type)) return false;
        }
        return true;
    }

    /// Same names (case-insensitively) in the same order.
    pub fn sameNames(a: *const StructType, b: *const StructType) bool {
        if (a.fields.len != b.fields.len) return false;
        for (a.fields, b.fields) |x, y| if (!std.ascii.eqlIgnoreCase(x.name, y.name)) return false;
        return true;
    }
};

/// A map type (design D1 of maps): its key and value types and the
/// entry type `STRUCT(key K, value V)`, whose list a map value is.
/// Interned with list types (`registry.ListTypes.mapOf`).
pub const MapType = struct {
    key: SqlType,
    value: SqlType,
    /// `STRUCT(key K, value V)`, interned.
    entry: SqlType,

    pub fn eql(a: *const MapType, b: *const MapType) bool {
        return a == b or (a.key.eql(b.key) and a.value.eql(b.value));
    }
};

/// A fixed-size array type `T[n]` (design D1 of fixed-size-arrays): every
/// non-NULL value holds exactly `size` elements. Interned with list types
/// (`registry.ListTypes.arrayOf`).
pub const ArrayType = struct {
    element: SqlType,
    size: u32,

    pub fn eql(a: *const ArrayType, b: *const ArrayType) bool {
        return a == b or (a.size == b.size and a.element.eql(b.element));
    }
};

/// The sizes an array type may have, as in DuckDB (design D1 of
/// fixed-size-arrays).
pub const max_array_size = 100_000;

/// Writes a field name as a type name shows it: plain lower-case names
/// as they are, others in double quotes with `"` doubled.
pub fn writeFieldName(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    const plain = name.len > 0 and !std.ascii.isDigit(name[0]) and for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) break false;
    } else true;
    if (plain) return w.writeAll(name);
    try w.writeByte('"');
    for (name) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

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
    /// A string of bytes; stored like `VARCHAR` (string views), a family of
    /// its own.
    bytea,
    /// Days since 1970-01-01 (`i32`), years 1 to 9999.
    date,
    /// Microseconds since midnight (`i64`), 0 to 24:00:00.
    time,
    /// Microseconds since 1970-01-01 00:00:00 (`i64`), no time zone.
    timestamp,
    /// An instant: microseconds since 1970-01-01 00:00:00 UTC (`i64`),
    /// shown in the session's time zone.
    timestamptz,
    /// Months, days and microseconds kept apart (`interval.Interval`).
    interval,
    /// A 128-bit identifier (`i128`): its 16 bytes as a big-endian number
    /// with the top bit flipped, so signed order is byte order
    /// (`types/uuid.zig`). A family of its own.
    uuid,
    /// A type added at runtime.
    added: *const AddedType,
    /// A list of elements of the type pointed to (`INTEGER[]`). Element
    /// types are interned (`registry.ListTypes`) so they outlive statements.
    list: *const SqlType,
    /// A struct of named fields (design D1 of structs).
    @"struct": *const StructType,
    /// A map: a list of key/value entries with unique, non-NULL keys
    /// (design D1 of maps).
    map: *const MapType,
    /// A fixed-size array (design D1 of fixed-size-arrays): a list layout
    /// whose values all hold `size` elements.
    array: *const ArrayType,

    /// `datetime` holds `DATE`, `TIMESTAMP` and `TIMESTAMP WITH TIME
    /// ZONE`, which combine; `TIME` and `INTERVAL` combine only with
    /// themselves.
    pub const Family = enum { null, boolean, numeric, text, binary, datetime, time, interval, uuid, list, @"struct", map, array };

    pub fn family(t: SqlType) Family {
        return switch (t) {
            .null => .null,
            .boolean => .boolean,
            .tinyint, .smallint, .integer, .bigint, .real, .double, .decimal => .numeric,
            .varchar => .text,
            .bytea => .binary,
            .date, .timestamp, .timestamptz => .datetime,
            .time => .time,
            .interval => .interval,
            .uuid => .uuid,
            .added => |a| a.storage.family(),
            .list => .list,
            .@"struct" => .@"struct",
            .map => .map,
            .array => .array,
        };
    }

    /// Whether the type is a list, a struct, a map or an array.
    pub fn isNested(t: SqlType) bool {
        return t == .list or t == .@"struct" or t == .map or t == .array;
    }

    /// Whether values of the type are lists: a list or an array.
    pub fn isListLike(t: SqlType) bool {
        return t == .list or t == .array;
    }

    /// The type of the child vector of a list layout: a list's elements,
    /// a map's entries (design D1 of maps).
    pub fn elementType(t: SqlType) SqlType {
        return switch (t) {
            .list => |e| e.*,
            .map => |m| m.entry,
            .array => |a| a.element,
            else => .null,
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
            .list => |e| b == .list and e.eql(b.list.*),
            .@"struct" => |st| b == .@"struct" and st.eql(b.@"struct"),
            .map => |m| b == .map and m.eql(b.map),
            .array => |x| b == .array and x.eql(b.array),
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
            .bytea => try w.writeAll("BYTEA"),
            .date => try w.writeAll("DATE"),
            .time => try w.writeAll("TIME"),
            .timestamp => try w.writeAll("TIMESTAMP"),
            .timestamptz => try w.writeAll("TIMESTAMP WITH TIME ZONE"),
            .interval => try w.writeAll("INTERVAL"),
            .uuid => try w.writeAll("UUID"),
            .added => |a| try w.writeAll(a.name),
            .list => |e| try writeSuffixed(w, e.*, 0),
            .array => |a| try writeSuffixed(w, a.element, a.size),
            .@"struct" => |st| {
                try w.writeAll("STRUCT(");
                for (st.fields, 0..) |f, i| {
                    if (i > 0) try w.writeAll(", ");
                    try writeFieldName(w, f.name);
                    try w.print(" {f}", .{f.type});
                }
                try w.writeByte(')');
            },
            .map => |m| try w.print("MAP({f}, {f})", .{ m.key, m.value }),
        }
    }

    /// `element` followed by `[]` (size 0) or `[size]`: the suffixes of
    /// nested lists and arrays come after the innermost element type's
    /// name, outermost last (`INTEGER[][3]` is an array of 3 lists).
    fn writeSuffixed(w: *std.Io.Writer, element: SqlType, size: u32) std.Io.Writer.Error!void {
        try w.print("{f}", .{element});
        if (size == 0) try w.writeAll("[]") else try w.print("[{d}]", .{size});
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
            .varchar, .bytea => .string,
            .date => .i32,
            .time, .timestamp, .timestamptz => .i64,
            .interval => .interval,
            .uuid => .i128,
            .added => |a| a.storage.physical(),
            .list, .map, .array => .list,
            .@"struct" => .@"struct",
        };
    }

    /// The element type of a list type, through every nesting level.
    pub fn leaf(t: SqlType) SqlType {
        var x = t;
        while (x == .list) x = x.list.*;
        return x;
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
    /// An `interval.Interval`: months, days, microseconds (16 bytes).
    interval,
    /// Offsets and sizes into a child vector of the element type (Arrow's
    /// `ListView` layout).
    list,
    /// A vector per field, with the struct's row slots (Arrow's struct
    /// layout; design D2 of structs).
    @"struct",
};

pub fn decimal(precision: u8, scale: u8) SqlType {
    return .{ .decimal = .{ .precision = precision, .scale = scale } };
}

/// The common type of two values (`CASE` branches, `coalesce`, `VALUES`
/// columns, comparison operands), or null if their families differ.
/// `NULL` adapts to anything; integers widen `TINYINT` → `SMALLINT` →
/// `INTEGER` → `BIGINT` → `DECIMAL` → `DOUBLE`; two `REAL`s stay `REAL`,
/// `REAL` with any other number is `DOUBLE`; two decimals keep the larger
/// integer part and the larger scale, capped at 38 digits. `DATE` and
/// `TIMESTAMP` combine to `TIMESTAMP`, and either with `TIMESTAMP WITH TIME
/// ZONE` to `TIMESTAMP WITH TIME ZONE` (the conversion depends on the
/// session's zone; the binder makes it an explicit cast). An added type
/// combines only with itself (and `NULL`). Two list types combine to the
/// list of their elements' common type when that is one of the two
/// (`INTEGER[]` and `BIGINT[]`, `NULL[]` and any list); a list type that
/// would need a new element type needs `registry.commonType`, which
/// interns it (design D2 of list-values). A list and a non-list never
/// combine. Two struct types with the same field names combine likewise
/// when one of them is the common type (design D1 of structs).
pub fn commonType(a: SqlType, b: SqlType) ?SqlType {
    if (a == .null) return b;
    if (b == .null) return a;
    if (a == .map and b == .map) {
        // Keys and values combine (design D1 of maps).
        const k = commonType(a.map.key, b.map.key) orelse return null;
        const v = commonType(a.map.value, b.map.value) orelse return null;
        if (k.eql(a.map.key) and v.eql(a.map.value)) return a;
        if (k.eql(b.map.key) and v.eql(b.map.value)) return b;
        return null;
    }
    if (a == .@"struct" and b == .@"struct") {
        if (!a.@"struct".sameNames(b.@"struct")) return null;
        var a_wins = true;
        var b_wins = true;
        for (a.@"struct".fields, b.@"struct".fields) |x, y| {
            const c = commonType(x.type, y.type) orelse return null;
            if (!c.eql(x.type)) a_wins = false;
            if (!c.eql(y.type)) b_wins = false;
        }
        if (a_wins) return a;
        if (b_wins) return b;
        return null;
    }
    if (a == .list and b == .list) {
        const e = commonType(a.list.*, b.list.*) orelse return null;
        if (e.eql(a.list.*)) return a;
        if (e.eql(b.list.*)) return b;
        return null;
    }
    if (a.isListLike() and b.isListLike()) {
        // Arrays of one size keep it; otherwise a list (design D4 of
        // fixed-size-arrays).
        const e = commonType(a.elementType(), b.elementType()) orelse return null;
        if (a == .array and b == .array and a.array.size == b.array.size) {
            if (e.eql(a.array.element)) return a;
            if (e.eql(b.array.element)) return b;
            return null;
        }
        if (a == .list and e.eql(a.list.*)) return a;
        if (b == .list and e.eql(b.list.*)) return b;
        return null;
    }
    if (a == .added or b == .added or a.isNested() or b.isNested()) return if (a.eql(b)) a else null;
    if (a.family() != b.family()) return null;
    if (a.family() == .datetime) {
        if (a == .date and b == .date) return .date;
        return if (a == .timestamptz or b == .timestamptz) .timestamptz else .timestamp;
    }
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
    try expectName("BYTEA", .bytea);
    try expectName("DATE", .date);
    try expectName("TIME", .time);
    try expectName("TIMESTAMP", .timestamp);
    try expectName("TIMESTAMP WITH TIME ZONE", .timestamptz);
    try expectName("INTERVAL", .interval);
    try expectName("UUID", .uuid);
}

test "physical representation" {
    try testing.expectEqual(Physical.i64, decimal(18, 2).physical());
    try testing.expectEqual(Physical.i128, decimal(19, 0).physical());
    try testing.expectEqual(Physical.i32, (SqlType{ .integer = {} }).physical());
    try testing.expectEqual(Physical.string, (SqlType{ .varchar = {} }).physical());
    try testing.expectEqual(Physical.string, (SqlType{ .bytea = {} }).physical());
    try testing.expectEqual(Physical.boolean, (SqlType{ .boolean = {} }).physical());
    try testing.expectEqual(Physical.i8, (SqlType{ .tinyint = {} }).physical());
    try testing.expectEqual(Physical.i16, (SqlType{ .smallint = {} }).physical());
    try testing.expectEqual(Physical.f32, (SqlType{ .real = {} }).physical());
    try testing.expectEqual(Physical.i32, (SqlType{ .date = {} }).physical());
    try testing.expectEqual(Physical.i64, (SqlType{ .time = {} }).physical());
    try testing.expectEqual(Physical.i64, (SqlType{ .timestamp = {} }).physical());
    try testing.expectEqual(Physical.i64, (SqlType{ .timestamptz = {} }).physical());
    try testing.expectEqual(Physical.interval, (SqlType{ .interval = {} }).physical());
    try testing.expectEqual(Physical.i128, (SqlType{ .uuid = {} }).physical());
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

test "list types" {
    const int: SqlType = .integer;
    const big: SqlType = .bigint;
    const ints: SqlType = .{ .list = &int };
    const ints2: SqlType = .{ .list = &int };
    const bigs: SqlType = .{ .list = &big };
    const nested: SqlType = .{ .list = &bigs };
    try expectName("INTEGER[]", ints);
    try expectName("BIGINT[][]", nested);
    try testing.expectEqual(Physical.list, nested.physical());
    try testing.expectEqual(SqlType.Family.list, ints.family());
    try testing.expect(ints.eql(ints2) and !ints.eql(bigs) and !ints.eql(.integer) and !nested.eql(bigs));
    try testing.expect(commonType(ints, ints2).?.eql(ints));
    try testing.expect(commonType(.null, nested).?.eql(nested));
    try testing.expect(commonType(ints, bigs).?.eql(bigs));
    try testing.expect(commonType(ints, nested) == null);
    try testing.expect(commonType(ints, .integer) == null);
    try testing.expect(commonType(.varchar, ints) == null);
    try testing.expect(nested.leaf().eql(.bigint));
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
        .{ .a = .date, .b = .date, .want = .date },
        .{ .a = .date, .b = .timestamp, .want = .timestamp },
        .{ .a = .timestamp, .b = .date, .want = .timestamp },
        .{ .a = .timestamp, .b = .timestamp, .want = .timestamp },
        .{ .a = .date, .b = .null, .want = .date },
        .{ .a = .timestamptz, .b = .timestamptz, .want = .timestamptz },
        .{ .a = .date, .b = .timestamptz, .want = .timestamptz },
        .{ .a = .timestamptz, .b = .timestamp, .want = .timestamptz },
        .{ .a = .timestamptz, .b = .time, .want = null },
        .{ .a = .timestamptz, .b = .varchar, .want = null },
        .{ .a = .time, .b = .time, .want = .time },
        .{ .a = .interval, .b = .interval, .want = .interval },
        .{ .a = .date, .b = .time, .want = null },
        .{ .a = .timestamp, .b = .time, .want = null },
        .{ .a = .time, .b = .interval, .want = null },
        .{ .a = .date, .b = .interval, .want = null },
        .{ .a = .date, .b = .bigint, .want = null },
        .{ .a = .date, .b = .varchar, .want = null },
        .{ .a = .interval, .b = .boolean, .want = null },
        .{ .a = .bytea, .b = .bytea, .want = .bytea },
        .{ .a = .bytea, .b = .null, .want = .bytea },
        .{ .a = .bytea, .b = .varchar, .want = null },
        .{ .a = .varchar, .b = .bytea, .want = null },
        .{ .a = .bigint, .b = .bytea, .want = null },
        .{ .a = .uuid, .b = .uuid, .want = .uuid },
        .{ .a = .null, .b = .uuid, .want = .uuid },
        .{ .a = .uuid, .b = .varchar, .want = null },
        .{ .a = .uuid, .b = .bytea, .want = null },
        .{ .a = decimal(38, 0), .b = .uuid, .want = null },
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
