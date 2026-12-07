//! Iceberg's table schema (step 10.1): primitive types, columns with field
//! ids, their JSON form in table metadata, their Parquet write types, and
//! the single-value binary form of bounds in manifests. Nested types
//! (struct, list, map) are not supported yet.
const std = @import("std");
const parquet = @import("../parquet.zig");
const WriteType = parquet.writer.WriteType;

pub const Type = union(enum) {
    boolean,
    int,
    long,
    float,
    double,
    decimal: struct { precision: u8, scale: u8 },
    date,
    time,
    timestamp,
    timestamptz,
    string,
    uuid,
    binary,

    /// The Iceberg type a Parquet write type is stored as; null for
    /// types Iceberg has none for (intervals). Small integers widen to
    /// `int`.
    pub fn fromWrite(t: WriteType) ?Type {
        return switch (t) {
            .boolean => .boolean,
            .int8, .int16, .int32 => .int,
            .int64 => .long,
            .float => .float,
            .double => .double,
            .decimal => |d| .{ .decimal = .{ .precision = d.precision, .scale = d.scale } },
            .string => .string,
            .binary => .binary,
            .date => .date,
            .time_us => .time,
            .timestamp_us => .timestamp,
            .timestamptz_us => .timestamptz,
            .uuid => .uuid,
            .interval => null,
        };
    }

    pub fn writeType(t: Type) WriteType {
        return switch (t) {
            .boolean => .boolean,
            .int => .int32,
            .long => .int64,
            .float => .float,
            .double => .double,
            .decimal => |d| .{ .decimal = .{ .precision = d.precision, .scale = d.scale } },
            .date => .date,
            .time => .time_us,
            .timestamp => .timestamp_us,
            .timestamptz => .timestamptz_us,
            .string => .string,
            .uuid => .uuid,
            .binary => .binary,
        };
    }

    /// The type's name in table metadata.
    pub fn format(t: Type, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t) {
            .decimal => |d| try w.print("decimal({d}, {d})", .{ d.precision, d.scale }),
            else => try w.writeAll(@tagName(t)),
        }
    }

    /// Parses a type name of table metadata; null for types not supported.
    pub fn parse(name: []const u8) ?Type {
        inline for (.{ "boolean", "int", "long", "float", "double", "date", "time", "timestamp", "timestamptz", "string", "uuid", "binary" }) |n| {
            if (std.mem.eql(u8, name, n)) return @field(Type, n);
        }
        if (std.mem.startsWith(u8, name, "decimal(") and std.mem.endsWith(u8, name, ")")) {
            var parts = std.mem.splitScalar(u8, name["decimal(".len .. name.len - 1], ',');
            const p = std.fmt.parseInt(u8, std.mem.trim(u8, parts.next() orelse return null, " "), 10) catch return null;
            const s = std.fmt.parseInt(u8, std.mem.trim(u8, parts.next() orelse return null, " "), 10) catch return null;
            if (parts.next() != null or p == 0 or p > 38 or s > p) return null;
            return .{ .decimal = .{ .precision = p, .scale = s } };
        }
        return null;
    }

    /// The SQL type name scratchdb reads the type as.
    pub fn sqlName(t: Type, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return switch (t) {
            .boolean => "BOOLEAN",
            .int => "INTEGER",
            .long => "BIGINT",
            .float => "REAL",
            .double => "DOUBLE",
            .decimal => |d| try std.fmt.allocPrint(a, "DECIMAL({d},{d})", .{ d.precision, d.scale }),
            .date => "DATE",
            .time => "TIME",
            .timestamp => "TIMESTAMP",
            .timestamptz => "TIMESTAMPTZ",
            .string => "VARCHAR",
            .uuid => "UUID",
            .binary => "BYTEA",
        };
    }

    pub fn eql(a: Type, b: Type) bool {
        return std.meta.eql(a, b);
    }
};

pub const Column = struct {
    id: i32,
    name: []const u8,
    required: bool = false,
    type: Type,
};

pub const Schema = struct {
    id: i32,
    columns: []const Column,

    pub fn find(s: Schema, name: []const u8) ?Column {
        for (s.columns) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    pub fn sameColumns(a: Schema, b: Schema) bool {
        if (a.columns.len != b.columns.len) return false;
        for (a.columns, b.columns) |x, y| {
            if (x.id != y.id or x.required != y.required or !x.type.eql(y.type) or !std.mem.eql(u8, x.name, y.name)) return false;
        }
        return true;
    }

    /// The schema as a JSON value of table metadata.
    pub fn toJson(s: Schema, a: std.mem.Allocator) error{OutOfMemory}!std.json.Value {
        var fields: std.json.Array = .init(a);
        for (s.columns) |c| {
            var f: std.json.ObjectMap = .empty;
            try f.put(a, "id", .{ .integer = c.id });
            try f.put(a, "name", .{ .string = c.name });
            try f.put(a, "required", .{ .bool = c.required });
            try f.put(a, "type", .{ .string = try std.fmt.allocPrint(a, "{f}", .{c.type}) });
            try fields.append(.{ .object = f });
        }
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "type", .{ .string = "struct" });
        try o.put(a, "schema-id", .{ .integer = s.id });
        try o.put(a, "fields", .{ .array = fields });
        return .{ .object = o };
    }

    pub const ParseError = error{ OutOfMemory, Invalid, Unsupported };

    /// A schema of table metadata. `unsupported` names the first column
    /// whose type is not supported.
    pub fn fromJson(a: std.mem.Allocator, v: std.json.Value, unsupported: *[]const u8) ParseError!Schema {
        const o = switch (v) {
            .object => |x| x,
            else => return error.Invalid,
        };
        const id = integerField(o, "schema-id") orelse 0;
        const fields = switch (o.get("fields") orelse return error.Invalid) {
            .array => |x| x.items,
            else => return error.Invalid,
        };
        const columns = try a.alloc(Column, fields.len);
        for (columns, fields) |*c, f| {
            const fo = switch (f) {
                .object => |x| x,
                else => return error.Invalid,
            };
            const name = stringField(fo, "name") orelse return error.Invalid;
            const type_name = stringField(fo, "type") orelse {
                unsupported.* = name;
                return error.Unsupported;
            };
            c.* = .{
                .id = std.math.cast(i32, integerField(fo, "id") orelse return error.Invalid) orelse return error.Invalid,
                .name = name,
                .required = if (fo.get("required")) |r| switch (r) {
                    .bool => |b| b,
                    else => return error.Invalid,
                } else false,
                .type = Type.parse(type_name) orelse {
                    unsupported.* = name;
                    return error.Unsupported;
                },
            };
        }
        return .{ .id = std.math.cast(i32, id) orelse return error.Invalid, .columns = columns };
    }
};

pub fn integerField(o: std.json.ObjectMap, key: []const u8) ?i64 {
    return switch (o.get(key) orelse return null) {
        .integer => |i| i,
        else => null,
    };
}

pub fn stringField(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (o.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// A column's lower and upper bound in Iceberg's single-value binary form
/// (little-endian numbers, big-endian minimal two's-complement decimals,
/// raw bytes for strings and binary), from a Parquet writer's summary;
/// null when the summary has none.
pub fn bounds(a: std.mem.Allocator, t: Type, s: parquet.writer.Summary) error{OutOfMemory}!?[2][]const u8 {
    if (!s.has_bounds) return null;
    var out: [2][]const u8 = undefined;
    for (&out, [_]bool{ false, true }) |*b, upper| {
        const int = if (upper) s.int_max else s.int_min;
        const float = if (upper) s.float_max else s.float_min;
        b.* = switch (t) {
            .boolean => try a.dupe(u8, &.{@intCast(int)}),
            .int, .date => try a.dupe(u8, &std.mem.toBytes(std.mem.nativeToLittle(i32, @intCast(int)))),
            .long, .time, .timestamp, .timestamptz => try a.dupe(u8, &std.mem.toBytes(std.mem.nativeToLittle(i64, @intCast(int)))),
            .float => try a.dupe(u8, &std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(@as(f32, @floatCast(float)))))),
            .double => try a.dupe(u8, &std.mem.toBytes(std.mem.nativeToLittle(u64, @bitCast(float)))),
            .decimal => try minimalBigEndian(a, int),
            .string, .binary => try a.dupe(u8, if (upper) s.bytes_max else s.bytes_min),
            .uuid => return null,
        };
    }
    return out;
}

/// `v` in as few big-endian two's-complement bytes as hold it.
fn minimalBigEndian(a: std.mem.Allocator, v: i128) error{OutOfMemory}![]const u8 {
    const full = std.mem.toBytes(std.mem.nativeToBig(i128, v));
    var start: usize = 0;
    // Drop a leading byte while the next one keeps the sign.
    while (start < 15) : (start += 1) {
        const lead = full[start];
        const next_sign = full[start + 1] & 0x80 != 0;
        if (!((lead == 0 and !next_sign) or (lead == 0xff and next_sign))) break;
    }
    return a.dupe(u8, full[start..]);
}

// Tests

const testing = std.testing;

test "type names round-trip" {
    const names = [_][]const u8{ "boolean", "int", "long", "float", "double", "decimal(10, 2)", "date", "time", "timestamp", "timestamptz", "string", "uuid", "binary" };
    for (names) |n| {
        const t = Type.parse(n).?;
        var buf: [32]u8 = undefined;
        try testing.expectEqualStrings(n, try std.fmt.bufPrint(&buf, "{f}", .{t}));
    }
    try testing.expectEqual(Type{ .decimal = .{ .precision = 38, .scale = 0 } }, Type.parse("decimal(38,0)").?);
    try testing.expectEqual(null, Type.parse("decimal(39, 0)"));
    try testing.expectEqual(null, Type.parse("decimal(5, 6)"));
    try testing.expectEqual(null, Type.parse("fixed[16]"));
    try testing.expectEqual(null, Type.parse("variant"));
}

test "a schema round-trips through JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s: Schema = .{ .id = 3, .columns = &.{
        .{ .id = 1, .name = "id", .required = true, .type = .long },
        .{ .id = 2, .name = "price", .type = .{ .decimal = .{ .precision = 12, .scale = 2 } } },
    } };
    const text = try std.json.Stringify.valueAlloc(a, try s.toJson(a), .{});
    try testing.expectEqualStrings(
        \\{"type":"struct","schema-id":3,"fields":[{"id":1,"name":"id","required":true,"type":"long"},{"id":2,"name":"price","required":false,"type":"decimal(12, 2)"}]}
    , text);
    var unsupported: []const u8 = "";
    const back = try Schema.fromJson(a, try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}), &unsupported);
    try testing.expect(back.sameColumns(s));
    try testing.expectEqual(3, back.id);
    const nested =
        \\{"type":"struct","schema-id":0,"fields":[{"id":1,"name":"tags","required":false,"type":{"type":"list","element-id":2,"element":"string","element-required":false}}]}
    ;
    try testing.expectError(error.Unsupported, Schema.fromJson(a, try std.json.parseFromSliceLeaky(std.json.Value, a, nested, .{}), &unsupported));
    try testing.expectEqualStrings("tags", unsupported);
}

test "bounds in single-value binary form" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s: parquet.writer.Summary = .{ .values = 2, .nulls = 0, .size = 1, .has_bounds = true, .int_min = -2, .int_max = 300, .float_min = 1.5, .float_max = 2.5, .bytes_min = "ab", .bytes_max = "b" };
    try testing.expectEqualSlices(u8, &.{ 0xfe, 0xff, 0xff, 0xff }, (try bounds(a, .int, s)).?[0]);
    try testing.expectEqualSlices(u8, &.{ 0x2c, 0x01, 0, 0, 0, 0, 0, 0 }, (try bounds(a, .long, s)).?[1]);
    try testing.expectEqualSlices(u8, &.{0xfe}, (try bounds(a, .{ .decimal = .{ .precision = 10, .scale = 2 } }, s)).?[0]);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x2c }, (try bounds(a, .{ .decimal = .{ .precision = 10, .scale = 2 } }, s)).?[1]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0xc0, 0x3f }, (try bounds(a, .float, s)).?[0]);
    try testing.expectEqualStrings("ab", (try bounds(a, .string, s)).?[0]);
    try testing.expectEqual(null, try bounds(a, .uuid, s));
    s.int_max = 128;
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x80 }, (try bounds(a, .{ .decimal = .{ .precision = 10, .scale = 2 } }, s)).?[1]);
    s.int_min = -129;
    try testing.expectEqualSlices(u8, &.{ 0xff, 0x7f }, (try bounds(a, .{ .decimal = .{ .precision = 10, .scale = 2 } }, s)).?[0]);
    s.has_bounds = false;
    try testing.expectEqual(null, try bounds(a, .long, s));
}
