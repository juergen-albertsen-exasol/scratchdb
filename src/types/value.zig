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
const uuid = @import("uuid.zig");
const timezone = @import("timezone.zig");
const SqlType = sql_type.SqlType;
const Zone = timezone.Zone;
const Interval = interval.Interval;

/// A value; its `SqlType` travels separately. Every integer type uses
/// `int`, `REAL` and `DOUBLE` use `double` (every `f32` is exact in `f64`);
/// decimals are scaled integers. `DATE` (days), `TIME`, `TIMESTAMP` and
/// `TIMESTAMP WITH TIME ZONE` (microseconds) use `int` too, `UUID`
/// (`types/uuid.zig`) uses `decimal`. `varchar` holds
/// the bytes of `VARCHAR` and `BYTEA` values alike (one string layout).
pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i64,
    double: f64,
    decimal: i128,
    varchar: []const u8,
    interval: Interval,
    list: ListRef,
    @"struct": StructRef,

    pub fn isNull(v: Value) bool {
        return v == .null;
    }
};

/// A list value: `len` elements from `offset` on in a child vector, read
/// through `get` (the vector lives in `exec`, which `types` cannot name).
/// Valid as long as the vector it points into, like a `varchar` slice.
pub const ListRef = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, index: u32) Value,
    offset: u32,
    len: u32,

    pub fn element(l: ListRef, i: u32) Value {
        return l.get(l.ctx, l.offset + i);
    }
};

/// A struct value (design D2 of structs): row `row` of a struct vector,
/// its fields read through `get` (the vector lives in `exec`). Valid as
/// long as the vector it points into.
pub const StructRef = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, field: u32, row: u32) Value,
    row: u32,

    pub fn field(s: StructRef, i: u32) Value {
        return s.get(s.ctx, i, s.row);
    }
};

pub const Error = cast.Error || error{
    /// Date or time text with a time zone, for a type without one.
    TimeZone,
    OutOfMemory,
};

/// Writes the value text of `v` (of type `t`); a `TIMESTAMP WITH TIME
/// ZONE` in `zone`. NULL writes nothing.
pub fn writeText(w: *std.Io.Writer, v: Value, t: SqlType, zone: Zone) std.Io.Writer.Error!void {
    switch (v) {
        .null => {},
        .boolean => |b| try text.writeBool(w, b),
        .int => |i| switch (t.base()) {
            .date => try datetime.writeDate(w, i),
            .time => try datetime.writeTime(w, i),
            .timestamp => try datetime.writeTimestamp(w, i),
            .timestamptz => try timezone.writeTimestampTz(w, i, zone),
            else => try text.writeInt(w, i),
        },
        .interval => |i| try interval.write(w, i),
        .double => |d| if (t.base() == .real) try text.writeFloat(f32, w, @floatCast(d)) else try text.writeDouble(w, d),
        .decimal => |d| if (t.base() == .uuid) try uuid.write(d, w) else try text.writeDecimal(w, d, t.base().decimal.scale),
        .varchar => |s| if (t.base() == .bytea) try text.writeBytea(w, s) else try w.writeAll(s),
        .list => |l| if (t == .map) try writeMap(w, l, t.map, zone) else try writeList(w, l, t.elementType(), zone),
        .@"struct" => |st| try writeStruct(w, st, t.@"struct", zone),
    }
}

/// A map as `{key=value, ...}` (sql-types spec, "Map text"), keys and
/// values as list elements (design D5 of maps).
fn writeMap(w: *std.Io.Writer, l: ListRef, m: *const sql_type.MapType, zone: Zone) std.Io.Writer.Error!void {
    try w.writeByte('{');
    for (0..l.len) |i| {
        if (i > 0) try w.writeAll(", ");
        const entry = l.element(@intCast(i)).@"struct";
        try writeElement(w, entry.field(0), m.key, zone);
        try w.writeByte('=');
        try writeElement(w, entry.field(1), m.value, zone);
    }
    try w.writeByte('}');
}

/// A struct as its literal (sql-types spec, "Struct text"): `{'name':
/// value, ...}`, values as list elements.
fn writeStruct(w: *std.Io.Writer, st: StructRef, t: *const sql_type.StructType, zone: Zone) std.Io.Writer.Error!void {
    try w.writeByte('{');
    for (t.fields, 0..) |f, i| {
        if (i > 0) try w.writeAll(", ");
        try writeQuoted(w, f.name);
        try w.writeAll(": ");
        try writeElement(w, st.field(@intCast(i)), f.type, zone);
    }
    try w.writeByte('}');
}

/// `s` as a quoted SQL string, `'` doubled.
fn writeQuoted(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('\'');
    for (s) |c| {
        if (c == '\'') try w.writeByte('\'');
        try w.writeByte(c);
    }
    try w.writeByte('\'');
}

/// A list element or struct field: NULL as `NULL`; numbers, booleans,
/// lists and structs as their text; anything else quoted.
fn writeElement(w: *std.Io.Writer, e: Value, t: SqlType, zone: Zone) std.Io.Writer.Error!void {
    const quoted = switch (t.family()) {
        .numeric, .boolean, .list, .@"struct", .map, .array, .null => false,
        else => true,
    };
    if (e == .null) {
        try w.writeAll("NULL");
    } else if (!quoted) {
        try writeText(w, e, t, zone);
    } else if (e == .varchar and t.base() != .bytea) {
        // Only text can hold a quote; other value text never does.
        try writeQuoted(w, e.varchar);
    } else {
        try w.writeByte('\'');
        try writeText(w, e, t, zone);
        try w.writeByte('\'');
    }
}

/// A list as its SQL literal (sql-types spec, "List text"): numbers,
/// booleans and lists as their text, every other element as a quoted SQL
/// string with `'` doubled, NULL as `NULL`.
fn writeList(w: *std.Io.Writer, l: ListRef, element: SqlType, zone: Zone) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (0..l.len) |i| {
        if (i > 0) try w.writeAll(", ");
        try writeElement(w, l.element(@intCast(i)), element, zone);
    }
    try w.writeByte(']');
}

/// The value text of `v`, allocated in `arena`; a `TIMESTAMP WITH TIME
/// ZONE` in `zone`.
pub fn toText(arena: std.mem.Allocator, v: Value, t: SqlType, zone: Zone) error{OutOfMemory}![]const u8 {
    if (v == .varchar and t.base() != .bytea) return v.varchar;
    var out: std.Io.Writer.Allocating = .init(arena);
    writeText(&out.writer, v, t, zone) catch return error.OutOfMemory;
    return out.written();
}

/// Orders doubles totally, as PostgreSQL and DuckDB do: NaN equals NaN and
/// sorts above every other value, -0.0 equals +0.0. (`std.math.order`
/// reaches `unreachable` on NaN, which a Parquet file can hold.)
pub fn orderDouble(x: f64, y: f64) std.math.Order {
    const x_nan = std.math.isNan(x);
    const y_nan = std.math.isNan(y);
    if (x_nan or y_nan) return std.math.order(@intFromBool(x_nan), @intFromBool(y_nan));
    return std.math.order(x, y);
}

/// The order of two non-NULL values of the same type `t`, as `<` orders
/// them (design D7 of list-values): doubles totally (`orderDouble`),
/// intervals by length, lists element by element, a prefix first, NULL
/// elements equal to each other and after every value.
pub fn order(t: SqlType, x: Value, y: Value) std.math.Order {
    return switch (x) {
        .null => .eq,
        .boolean => |b| std.math.order(@intFromBool(b), @intFromBool(y.boolean)),
        .int => |i| std.math.order(i, y.int),
        .decimal => |i| std.math.order(i, y.decimal),
        .double => |d| orderDouble(d, y.double),
        .varchar => |v| std.mem.order(u8, v, y.varchar),
        .interval => |i| interval.compare(i, y.interval),
        // A map as the list of its entries (design D2 of maps).
        .list => |l| orderLists(t.elementType(), l, y.list),
        .@"struct" => |st| orderStructs(t.@"struct", st, y.@"struct"),
    };
}

/// Field by field in declared order, NULL fields equal to each other and
/// after every value (design D3 of structs).
fn orderStructs(t: *const sql_type.StructType, x: StructRef, y: StructRef) std.math.Order {
    for (t.fields, 0..) |f, k| {
        const i: u32 = @intCast(k);
        const a = x.field(i);
        const b = y.field(i);
        if (a == .null or b == .null) {
            if (a == .null and b == .null) continue;
            return if (a == .null) .gt else .lt;
        }
        const ord = order(f.type, a, b);
        if (ord != .eq) return ord;
    }
    return .eq;
}

fn orderLists(element: SqlType, x: ListRef, y: ListRef) std.math.Order {
    const n = @min(x.len, y.len);
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const a = x.element(i);
        const b = y.element(i);
        if (a == .null or b == .null) {
            if (a == .null and b == .null) continue;
            return if (a == .null) .gt else .lt;
        }
        const ord = order(element, a, b);
        if (ord != .eq) return ord;
    }
    return std.math.order(x.len, y.len);
}

/// Checks list text for the list type `t` at bind time (design D4 of
/// list-values): every element splits and converts. `InvalidText` and
/// the conversion errors as `convert` gives them.
pub fn checkListText(arena: std.mem.Allocator, s: []const u8, t: SqlType, tz: timezone.Context) Error!void {
    const elements = text.splitList(arena, s) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidText => error.InvalidText,
    };
    // An array's text has exactly its size of elements (design D3 of
    // fixed-size-arrays).
    if (t == .array and elements.len != t.array.size) return error.InvalidText;
    const element = t.elementType();
    for (elements) |e| switch (e) {
        .null => {},
        .text => |et| try checkElementText(arena, et, element, tz),
    };
}

fn checkElementText(arena: std.mem.Allocator, s: []const u8, t: SqlType, tz: timezone.Context) Error!void {
    switch (t) {
        .list, .array => try checkListText(arena, s, t, tz),
        .@"struct" => _ = try structFields(arena, s, t.@"struct", tz),
        .map => _ = try mapTexts(arena, s, t.map, tz),
        else => _ = try convert(arena, .{ .varchar = s }, .varchar, t, tz),
    }
}

/// Struct text split and matched to the fields of `t` (sql-types spec,
/// "Struct type names and casts"): per field its text, or null where the
/// text lacks the field or has `NULL`. Every field's text is checked as
/// `checkListText` checks elements. An unknown or repeated key is
/// `InvalidText`.
pub fn structFields(arena: std.mem.Allocator, s: []const u8, t: *const sql_type.StructType, tz: timezone.Context) Error![]?[]const u8 {
    const entries = text.splitStruct(arena, s) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidText => error.InvalidText,
    };
    const out = try arena.alloc(?[]const u8, t.fields.len);
    const seen = try arena.alloc(bool, t.fields.len);
    @memset(out, null);
    @memset(seen, false);
    for (entries) |e| {
        const i = t.find(e.key) orelse return error.InvalidText;
        if (seen[i]) return error.InvalidText;
        seen[i] = true;
        switch (e.value) {
            .null => {},
            .text => |v| {
                try checkElementText(arena, v, t.fields[i].type, tz);
                out[i] = v;
            },
        }
    }
    return out;
}

/// Map text split into its entries (sql-types spec, "Map type names and
/// casts"), every key's and value's text checked as `checkListText`
/// checks elements. NULL and repeated keys are not checked here: they are
/// `execution` errors when the map is built (design D3 of maps).
pub fn mapTexts(arena: std.mem.Allocator, s: []const u8, m: *const sql_type.MapType, tz: timezone.Context) Error![]text.MapEntry {
    const entries = text.splitMap(arena, s) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidText => error.InvalidText,
    };
    for (entries) |e| {
        if (e.key == .text) try checkElementText(arena, e.key.text, m.key, tz);
        if (e.value == .text) try checkElementText(arena, e.value.text, m.value, tz);
    }
    return entries;
}

/// Whether `CAST` from `from` to `to` exists: between all core types but
/// the date and time types, which convert only to and from `VARCHAR`,
/// `DATE` ↔ `TIMESTAMP`, `TIMESTAMP` → `TIME`, `DATE`/`TIMESTAMP` ↔
/// `TIMESTAMP WITH TIME ZONE` and that → `TIME`; for an added type only
/// from `NULL` and to itself (design D3 of numeric-types).
pub fn castable(from: SqlType, to: SqlType) bool {
    if (from == .null or from.eql(to)) return true;
    if (from == .added or to == .added) return false;
    // A list to `VARCHAR`, from `VARCHAR` (list text), and to another list
    // type whose elements it converts to (design D4 of list-values).
    if (from.isListLike() or to.isListLike()) {
        if (to == .varchar or from == .varchar) return true;
        if (!from.isListLike() or !to.isListLike()) return false;
        // Arrays of another size never convert (design D3 of
        // fixed-size-arrays); a list's length is checked per value.
        if (from == .array and to == .array and from.array.size != to.array.size) return false;
        return castable(from.elementType(), to.elementType());
    }
    // Maps likewise; between map types whose keys and values convert
    // (design D5 of maps).
    if (from == .map or to == .map) {
        if (to == .varchar or from == .varchar) return true;
        return from == .map and to == .map and castable(from.map.key, to.map.key) and castable(from.map.value, to.map.value);
    }
    // Structs likewise; between struct types with the same field names,
    // matched by name (design D5 of structs).
    if (from == .@"struct" or to == .@"struct") {
        if (to == .varchar or from == .varchar) return true;
        if (from != .@"struct" or to != .@"struct") return false;
        const a = from.@"struct";
        const b = to.@"struct";
        if (a.fields.len != b.fields.len) return false;
        for (b.fields) |f| {
            const i = a.find(f.name) orelse return false;
            if (!castable(a.fields[i].type, f.type)) return false;
        }
        return true;
    }
    // `BYTEA` only to and from `VARCHAR`.
    if (from == .bytea or to == .bytea) return from == .varchar or to == .varchar;
    // `UUID` likewise.
    if (from == .uuid or to == .uuid) return from == .varchar or to == .varchar;
    const temporal_from = isTemporal(from);
    const temporal_to = isTemporal(to);
    if (!temporal_from and !temporal_to) return true;
    if (from == .varchar or to == .varchar) return true;
    return (from == .date and to == .timestamp) or
        (from == .timestamp and to == .date) or
        (from == .timestamp and to == .time) or
        (from == .timestamptz and (to == .date or to == .timestamp or to == .time)) or
        ((from == .date or from == .timestamp) and to == .timestamptz);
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

/// `TIMESTAMP WITH TIME ZONE` text: a zone it names, else the context's
/// zone (see the sql-types spec, "Timestamps with time zone"). An unknown
/// zone is invalid text.
pub fn parseTimestampTz(s: []const u8, tz: timezone.Context) Error!i64 {
    const p = datetime.parseTimestampZone(s, .normal) catch |err| return parseError(err);
    const zone: Zone = if (p.zone) |z| switch (z) {
        .utc => .utc,
        .offset => |o| .{ .fixed = o },
        .name => |n| tz.lookup(n) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidText,
    } else tz.zone;
    const utc = zone.toUtc(p.local);
    if (!datetime.timestampInRange(utc)) return error.OutOfRange;
    return utc;
}

/// A local time made an instant in `zone`, checked against the range.
fn localToInstant(local: i64, zone: Zone) Error!i64 {
    const utc = zone.toUtc(local);
    if (!datetime.timestampInRange(utc)) return error.OutOfRange;
    return utc;
}

/// An instant's local time in `zone`, checked against the range.
fn instantToLocal(utc: i64, zone: Zone) Error!i64 {
    const local = zone.toLocal(utc);
    if (!datetime.timestampInRange(local)) return error.OutOfRange;
    return local;
}

/// Converts `v` from type `from` to type `to`. Text input is parsed; numbers
/// are rounded as the spec says; values out of range fail. `TIMESTAMP WITH
/// TIME ZONE` values convert to and from local times in `tz.zone`.
pub fn convert(arena: std.mem.Allocator, v: Value, from: SqlType, to: SqlType, tz: timezone.Context) Error!Value {
    if (v == .null or from == .null) return .null;
    if (from.eql(to)) return v;
    if (from == .added) return error.OutOfRange;
    if (to != .added and !castable(from, to)) return error.InvalidText;
    switch (to) {
        .null => return .null,
        .added => return error.OutOfRange,
        .list, .@"struct", .map, .array => return error.InvalidText,
        .varchar => return .{ .varchar = try toText(arena, v, from, tz.zone) },
        .bytea => return .{ .varchar = text.parseBytea(arena, v.varchar) catch |err| return switch (err) {
            error.InvalidText => error.InvalidText,
            error.OutOfMemory => error.OutOfMemory,
        } },
        .date => return .{ .int = switch (v) {
            .varchar => |s| datetime.parseDate(s, .normal) catch |err| return parseError(err),
            .int => |i| switch (from) {
                .timestamp => datetime.timestampDate(i),
                .timestamptz => datetime.timestampDate(try instantToLocal(i, tz.zone)),
                else => i,
            },
            else => return error.InvalidText,
        } },
        .timestamp => return .{ .int = switch (v) {
            .varchar => |s| datetime.parseTimestamp(s, .normal) catch |err| return parseError(err),
            .int => |i| switch (from) {
                .date => datetime.dateToTimestamp(@intCast(i)),
                .timestamptz => try instantToLocal(i, tz.zone),
                else => i,
            },
            else => return error.InvalidText,
        } },
        .timestamptz => return .{ .int = switch (v) {
            .varchar => |s| try parseTimestampTz(s, tz),
            .int => |i| switch (from) {
                .date => try localToInstant(datetime.dateToTimestamp(@intCast(i)), tz.zone),
                .timestamp => try localToInstant(i, tz.zone),
                else => i,
            },
            else => return error.InvalidText,
        } },
        .time => return .{ .int = switch (v) {
            .varchar => |s| datetime.parseTime(s) catch |err| return parseError(err),
            .int => |i| switch (from) {
                .timestamp => datetime.timestampTime(i),
                .timestamptz => datetime.timestampTime(tz.zone.toLocal(i)),
                else => i,
            },
            else => return error.InvalidText,
        } },
        .uuid => return .{ .decimal = switch (v) {
            .varchar => |s| uuid.parse(s) orelse return error.InvalidText,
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
            .interval, .list, .@"struct" => return error.InvalidText,
        } },
        .tinyint, .smallint, .integer, .bigint => {
            const i: i64 = switch (v) {
                .varchar => |s| try cast.parseInt(i64, s),
                .int => |i| i,
                .decimal => |d| try cast.decimalToInt(i64, d, from.base().decimal.scale),
                .double => |d| try cast.doubleToInt(i64, d),
                .boolean => |b| @intFromBool(b),
                .null => return .null,
                .interval, .list, .@"struct" => return error.InvalidText,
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
            .interval, .list, .@"struct" => return error.InvalidText,
        } },
        .double => return .{ .double = switch (v) {
            .varchar => |s| try cast.parseDouble(s),
            .int => |i| @floatFromInt(i),
            .decimal => |d| cast.decimalToDouble(d, from.base().decimal.scale),
            .double => |d| d,
            .boolean => |b| @floatFromInt(@intFromBool(b)),
            .null => return .null,
            .interval, .list, .@"struct" => return error.InvalidText,
        } },
        .decimal => |target| return .{ .decimal = switch (v) {
            .varchar => |s| try cast.parseDecimalAs(s, target),
            .int => |i| try cast.intToDecimal(i, target),
            .decimal => |d| decimal.rescale(d, from.base().decimal.scale, target.scale, target.precision) catch return error.OutOfRange,
            .double => |d| try cast.doubleToDecimal(d, target),
            .boolean => |b| try cast.intToDecimal(@intFromBool(b), target),
            .null => return .null,
            .interval, .list, .@"struct" => return error.InvalidText,
        } },
    }
}

const testing = std.testing;

/// `convert` in UTC, without zone names.
fn conv(a: std.mem.Allocator, v: Value, from: SqlType, to: SqlType) Error!Value {
    return convert(a, v, from, to, .{});
}

test "conversions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dec = sql_type.decimal;

    try testing.expectEqual(Value{ .int = 42 }, try conv(a, .{ .varchar = " 42 " }, .varchar, .integer));
    try testing.expectError(error.OutOfRange, conv(a, .{ .int = 3000000000 }, .bigint, .integer));
    try testing.expectEqual(Value{ .decimal = 250 }, try conv(a, .{ .varchar = "2.50" }, .varchar, dec(4, 2)));
    try testing.expectEqual(Value{ .double = 1000 }, try conv(a, .{ .varchar = "1e3" }, .varchar, .double));
    try testing.expectEqual(Value{ .boolean = true }, try conv(a, .{ .varchar = "Yes" }, .varchar, .boolean));
    try testing.expectEqual(Value{ .int = 2 }, try conv(a, .{ .double = 2.5 }, .double, .integer));
    try testing.expectEqual(Value{ .int = 3 }, try conv(a, .{ .decimal = 25 }, dec(2, 1), .integer));
    try testing.expectEqual(Value{ .decimal = 13 }, try conv(a, .{ .decimal = 125 }, dec(3, 2), dec(3, 1)));
    try testing.expectEqual(Value{ .decimal = 50 }, try conv(a, .{ .int = 5 }, .bigint, dec(3, 1)));
    try testing.expectEqual(Value{ .boolean = false }, try conv(a, .{ .int = 0 }, .bigint, .boolean));
    try testing.expectEqual(Value{ .int = 1 }, try conv(a, .{ .boolean = true }, .boolean, .bigint));
    try testing.expectEqual(Value.null, try conv(a, .null, .null, .integer));
    try testing.expectEqualStrings("1.50", (try conv(a, .{ .decimal = 150 }, dec(3, 2), .varchar)).varchar);
    try testing.expectEqualStrings("3.0", (try conv(a, .{ .double = 3 }, .double, .varchar)).varchar);
    try testing.expectEqualStrings("false", (try conv(a, .{ .boolean = false }, .boolean, .varchar)).varchar);
    try testing.expectError(error.InvalidText, conv(a, .{ .varchar = "abc" }, .varchar, .integer));
    try testing.expectEqual(Value{ .double = 0.5 }, try conv(a, .{ .decimal = 5 }, dec(1, 1), .double));
}

test "conversions of the small types and REAL" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dec = sql_type.decimal;
    const f32_1_1: f64 = @as(f32, 1.1);

    try testing.expectEqual(Value{ .int = -128 }, try conv(a, .{ .varchar = " -128 " }, .varchar, .tinyint));
    try testing.expectError(error.OutOfRange, conv(a, .{ .int = 128 }, .bigint, .tinyint));
    try testing.expectError(error.OutOfRange, conv(a, .{ .int = 40000 }, .integer, .smallint));
    try testing.expectError(error.OutOfRange, conv(a, .{ .varchar = "32768" }, .varchar, .smallint));
    try testing.expectEqual(Value{ .int = 2 }, try conv(a, .{ .double = 2.5 }, .real, .smallint));
    try testing.expectEqual(Value{ .int = 4 }, try conv(a, .{ .double = 3.5 }, .real, .tinyint));
    try testing.expectError(error.OutOfRange, conv(a, .{ .double = -129.4 }, .real, .tinyint));
    try testing.expectEqual(Value{ .int = -7 }, try conv(a, .{ .decimal = -70 }, dec(2, 1), .tinyint));
    try testing.expectEqual(Value{ .decimal = -70 }, try conv(a, .{ .int = -7 }, .tinyint, dec(4, 1)));
    try testing.expectEqual(Value{ .boolean = true }, try conv(a, .{ .int = 1 }, .tinyint, .boolean));
    try testing.expectEqual(Value{ .int = 1 }, try conv(a, .{ .boolean = true }, .boolean, .smallint));

    try testing.expectEqual(Value{ .double = f32_1_1 }, try conv(a, .{ .decimal = 11 }, dec(2, 1), .real));
    try testing.expectEqual(Value{ .double = f32_1_1 }, try conv(a, .{ .varchar = "1.1" }, .varchar, .real));
    try testing.expectEqual(Value{ .double = f32_1_1 }, try conv(a, .{ .double = 1.1 }, .double, .real));
    try testing.expectEqual(Value{ .double = 16777216 }, try conv(a, .{ .int = 16777217 }, .bigint, .real));
    try testing.expectError(error.OutOfRange, conv(a, .{ .varchar = "1e39" }, .varchar, .real));
    try testing.expectError(error.OutOfRange, conv(a, .{ .double = 1e300 }, .double, .real));
    try testing.expectEqual(Value{ .double = f32_1_1 }, try conv(a, .{ .double = f32_1_1 }, .real, .double));
    try testing.expectEqualStrings("1.1", (try conv(a, .{ .double = f32_1_1 }, .real, .varchar)).varchar);
    try testing.expectEqualStrings("1.100000023841858", (try conv(a, .{ .double = f32_1_1 }, .double, .varchar)).varchar);
    try testing.expectEqualStrings("-128", (try conv(a, .{ .int = -128 }, .tinyint, .varchar)).varchar);
}

test "casts of BYTEA" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("\xab\x01", (try conv(a, .{ .varchar = "\\xAB01" }, .varchar, .bytea)).varchar);
    try testing.expectEqualStrings("abc", (try conv(a, .{ .varchar = "abc" }, .varchar, .bytea)).varchar);
    try testing.expectEqualStrings("\\x616263", (try conv(a, .{ .varchar = "abc" }, .bytea, .varchar)).varchar);
    try testing.expectEqualStrings("\\x", try toText(a, .{ .varchar = "" }, .bytea, .utc));
    try testing.expectError(error.InvalidText, conv(a, .{ .varchar = "\\xabc" }, .varchar, .bytea));
    try testing.expect(castable(.varchar, .bytea) and castable(.bytea, .varchar) and castable(.null, .bytea));
    try testing.expect(!castable(.bigint, .bytea) and !castable(.bytea, .integer) and !castable(.bytea, .date) and !castable(.boolean, .bytea));
}

test "casts of UUID" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text_in = "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11";
    const v = try conv(a, .{ .varchar = text_in }, .varchar, .uuid);
    try testing.expectEqual(uuid.parse(text_in).?, v.decimal);
    try testing.expectEqualStrings("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", (try conv(a, v, .uuid, .varchar)).varchar);
    try testing.expectError(error.InvalidText, conv(a, .{ .varchar = " a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11" }, .varchar, .uuid));
    try testing.expect(castable(.varchar, .uuid) and castable(.uuid, .varchar) and castable(.null, .uuid));
    try testing.expect(!castable(.bigint, .uuid) and !castable(.uuid, .bytea) and !castable(.bytea, .uuid) and !castable(.uuid, sql_type.decimal(38, 0)));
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
    try testing.expectEqual(Value.null, try conv(a, .null, .null, t));
    try testing.expectEqualStrings("x", (try conv(a, .{ .varchar = "x" }, t, t)).varchar);
    try testing.expectError(error.OutOfRange, conv(a, .{ .varchar = "x" }, .varchar, t));
    try testing.expectError(error.OutOfRange, conv(a, .{ .varchar = "1" }, t, .bigint));
}

test "casts of dates, times and intervals" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const day = datetime.day_us;
    const d = (try conv(a, .{ .varchar = " 2024-01-05 " }, .varchar, .date)).int;
    try testing.expectEqual(datetime.daysFromCivil(2024, 1, 5), d);
    try testing.expectEqualStrings("2024-01-05", (try conv(a, .{ .int = d }, .date, .varchar)).varchar);
    try testing.expectEqual(Value{ .int = d * day }, try conv(a, .{ .int = d }, .date, .timestamp));
    try testing.expectEqual(Value{ .int = d }, try conv(a, .{ .int = d * day + day - 1 }, .timestamp, .date));
    try testing.expectEqual(Value{ .int = 10 * datetime.hour_us + 500_000 }, try conv(a, .{ .int = d * day + 10 * datetime.hour_us + 500_000 }, .timestamp, .time));
    try testing.expectEqualStrings("2024-01-05 10:00:00", (try conv(a, (try conv(a, .{ .varchar = "2024-01-05 10:00" }, .varchar, .timestamp)), .timestamp, .varchar)).varchar);
    try testing.expectEqualStrings("10:30:00", (try conv(a, (try conv(a, .{ .varchar = "10:30" }, .varchar, .time)), .time, .varchar)).varchar);
    try testing.expectEqualStrings("1 day 02:00:00", (try conv(a, (try conv(a, .{ .varchar = "1 day 2 hours" }, .varchar, .interval)), .interval, .varchar)).varchar);
    try testing.expectEqual(Value.null, try conv(a, .null, .date, .timestamp));
    try testing.expectError(error.TimeZone, conv(a, .{ .varchar = "2024-01-01 10:00Z" }, .varchar, .timestamp));
    try testing.expectError(error.InvalidText, conv(a, .{ .varchar = "now" }, .varchar, .timestamp));
    try testing.expectError(error.OutOfRange, conv(a, .{ .varchar = "2147483648 days" }, .varchar, .interval));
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

test "casts of timestamps with time zone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ny: timezone.Context = .{ .zone = .{ .fixed = -4 * 3600 } };
    const utc_2am = datetime.daysFromCivil(2024, 7, 1) * datetime.day_us + 2 * datetime.hour_us;
    const t: Value = .{ .int = utc_2am };
    try testing.expectEqual(Value{ .int = datetime.daysFromCivil(2024, 6, 30) }, try convert(a, t, .timestamptz, .date, ny));
    try testing.expectEqual(Value{ .int = 22 * datetime.hour_us }, try convert(a, t, .timestamptz, .time, ny));
    try testing.expectEqual(Value{ .int = utc_2am - 4 * datetime.hour_us }, try convert(a, t, .timestamptz, .timestamp, ny));
    try testing.expectEqual(t, try convert(a, .{ .int = utc_2am - 4 * datetime.hour_us }, .timestamp, .timestamptz, ny));
    try testing.expectEqualStrings("2024-06-30 22:00:00-04", (try convert(a, t, .timestamptz, .varchar, ny)).varchar);
    try testing.expectEqual(t, try convert(a, .{ .varchar = "2024-07-01 02:00Z" }, .varchar, .timestamptz, ny));
    try testing.expectEqual(t, try convert(a, .{ .varchar = "2024-06-30 22:00" }, .varchar, .timestamptz, ny));
    try testing.expectEqual(t, try convert(a, .{ .varchar = "2024-07-01 04:00:00 +02" }, .varchar, .timestamptz, ny));
    try testing.expectError(error.InvalidText, convert(a, .{ .varchar = "2024-07-01 02:00 Mars/Olympus" }, .varchar, .timestamptz, ny));
    try testing.expectError(error.OutOfRange, convert(a, .{ .varchar = "0001-01-01 00:00:00+01" }, .varchar, .timestamptz, ny));
    try testing.expectError(error.OutOfRange, convert(a, .{ .int = datetime.max_timestamp }, .timestamptz, .timestamp, .{ .zone = .{ .fixed = 3600 } }));
    try testing.expect(castable(.date, .timestamptz) and castable(.timestamptz, .time) and castable(.varchar, .timestamptz));
    try testing.expect(!castable(.time, .timestamptz) and !castable(.timestamptz, .bigint) and !castable(.bigint, .timestamptz) and !castable(.timestamptz, .interval));
}

const TestList = struct {
    values: []const Value,

    fn get(ctx: *const anyopaque, i: u32) Value {
        const self: *const TestList = @ptrCast(@alignCast(ctx));
        return self.values[i];
    }

    fn ref(self: *const TestList) Value {
        return .{ .list = .{ .ctx = self, .get = get, .offset = 0, .len = @intCast(self.values.len) } };
    }
};

test "order of values, lists included" {
    // sql-types spec, "List comparison and ordering" (design D7 of list-values).
    const big: SqlType = .bigint;
    const ints: SqlType = .{ .list = &big };
    const a: TestList = .{ .values = &.{ .{ .int = 1 }, .{ .int = 2 } } };
    const b: TestList = .{ .values = &.{ .{ .int = 1 }, .{ .int = 3 } } };
    const c: TestList = .{ .values = &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 0 } } };
    const n1: TestList = .{ .values = &.{ .{ .int = 1 }, .null } };
    const n2: TestList = .{ .values = &.{ .{ .int = 1 }, .null } };
    const empty: TestList = .{ .values = &.{} };
    try testing.expectEqual(std.math.Order.lt, order(ints, a.ref(), b.ref()));
    try testing.expectEqual(std.math.Order.lt, order(ints, a.ref(), c.ref()));
    try testing.expectEqual(std.math.Order.eq, order(ints, n1.ref(), n2.ref()));
    try testing.expectEqual(std.math.Order.lt, order(ints, a.ref(), n1.ref()));
    try testing.expectEqual(std.math.Order.lt, order(ints, empty.ref(), a.ref()));
    try testing.expectEqual(std.math.Order.gt, order(.double, .{ .double = std.math.nan(f64) }, .{ .double = 1 }));
    try testing.expectEqual(std.math.Order.eq, order(.double, .{ .double = -0.0 }, .{ .double = 0.0 }));
    try testing.expectEqual(std.math.Order.lt, order(.varchar, .{ .varchar = "a" }, .{ .varchar = "b" }));
}

test "casts of lists" {
    const int: SqlType = .integer;
    const dbl: SqlType = .double;
    const date: SqlType = .date;
    const nul: SqlType = .null;
    try testing.expect(castable(.{ .list = &int }, .{ .list = &dbl }));
    try testing.expect(castable(.varchar, .{ .list = &int }));
    try testing.expect(castable(.{ .list = &int }, .varchar));
    try testing.expect(!castable(.{ .list = &date }, .{ .list = &int }));
    try testing.expect(!castable(.{ .list = &int }, .integer));
    try testing.expect(!castable(.integer, .{ .list = &int }));
    try testing.expect(castable(.{ .list = &nul }, .{ .list = &date }));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tz: timezone.Context = .{ .zone = .utc };
    try checkListText(arena.allocator(), "[1, NULL]", .{ .list = &int }, tz);
    try testing.expectError(error.InvalidText, checkListText(arena.allocator(), "[1, x]", .{ .list = &int }, tz));
    try testing.expectError(error.InvalidText, checkListText(arena.allocator(), "[1", .{ .list = &int }, tz));
}

const TestStruct = struct {
    values: []const Value,

    fn get(ctx: *const anyopaque, field: u32, row: u32) Value {
        _ = row;
        const self: *const TestStruct = @ptrCast(@alignCast(ctx));
        return self.values[field];
    }

    fn ref(self: *const TestStruct) Value {
        return .{ .@"struct" = .{ .ctx = self, .get = get, .row = 0 } };
    }
};

test "structs: order, text and casts" {
    // sql-types spec, "Struct comparison and ordering", "Struct text",
    // "Struct type names and casts" (design D3, D5 of structs).
    const text_t: SqlType = .varchar;
    const int_t: SqlType = .integer;
    const ints: SqlType = .{ .list = &int_t };
    const st: sql_type.StructType = .{ .fields = &.{ .{ .name = "a", .type = .integer }, .{ .name = "b", .type = text_t }, .{ .name = "c", .type = ints } } };
    const t: SqlType = .{ .@"struct" = &st };
    const l: TestList = .{ .values = &.{ .{ .int = 1 }, .null } };
    const x: TestStruct = .{ .values = &.{ .{ .int = 1 }, .{ .varchar = "it's" }, l.ref() } };
    const y: TestStruct = .{ .values = &.{ .{ .int = 1 }, .null, .null } };
    const z: TestStruct = .{ .values = &.{ .{ .int = 0 }, .null, .null } };
    try testing.expectEqual(std.math.Order.lt, order(t, x.ref(), y.ref()));
    try testing.expectEqual(std.math.Order.gt, order(t, x.ref(), z.ref()));
    try testing.expectEqual(std.math.Order.eq, order(t, y.ref(), y.ref()));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try testing.expectEqualStrings("{'a': 1, 'b': 'it''s', 'c': [1, NULL]}", try toText(ar, x.ref(), t, .utc));
    try testing.expectEqualStrings("{'a': 1, 'b': NULL, 'c': NULL}", try toText(ar, y.ref(), t, .utc));
    const tz: timezone.Context = .{ .zone = .utc };
    const fields = try structFields(ar, "{c: [2], 'a': 5}", &st, tz);
    try testing.expectEqualStrings("5", fields[0].?);
    try testing.expectEqual(@as(?[]const u8, null), fields[1]);
    try testing.expectEqualStrings("[2]", fields[2].?);
    for ([_][]const u8{ "{d: 1}", "{a: 1, a: 2}", "{a: x}", "{a: 1", "a: 1" }) |bad| {
        try testing.expectError(error.InvalidText, structFields(ar, bad, &st, tz));
    }
    const renamed: sql_type.StructType = .{ .fields = &.{ .{ .name = "C", .type = .varchar }, .{ .name = "b", .type = .varchar }, .{ .name = "a", .type = .bigint } } };
    const other: sql_type.StructType = .{ .fields = &.{.{ .name = "a", .type = .integer }} };
    try testing.expect(castable(t, .{ .@"struct" = &renamed }));
    try testing.expect(!castable(t, .{ .@"struct" = &other }));
    try testing.expect(castable(t, .varchar));
    try testing.expect(castable(.varchar, t));
    try testing.expect(!castable(t, .integer));
}
