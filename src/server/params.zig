//! Parameter values from Arrow (flight-sql spec, "Prepared statements";
//! design D3 of flight-sql-prepared-statements): the rows of the record
//! batches a `DoPut` carries, one `session.ParameterValue` per column and
//! row. Scalar types only; `Utf8` values are untyped text, read like a
//! quoted literal. The input comes from the network, so every buffer is
//! checked against the array's length before it is read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const session = @import("../session.zig");
const arrow = @import("../wire.zig").arrow;
const SqlType = types.SqlType;
const Value = types.Value;
const datetime = types.datetime;

pub const ParameterValue = session.ParameterValue;

/// Why values could not be read: a type that cannot be a parameter value
/// (`unsupported`, column `column`) or a value out of range (`range`), or
/// buffers that do not fit the arrays (`malformed`).
pub const Problem = union(enum) {
    unsupported: struct { column: usize, type: []const u8 },
    range: struct { column: usize, row: usize },
    malformed,
};

pub const Result = union(enum) {
    /// One slice of values per row; strings point into the batches'
    /// buffers.
    rows: []const []const ParameterValue,
    problem: Problem,
};

/// Reads every row of `batches` (over `fields`) into `arena`.
pub fn rows(arena: Allocator, fields: []const arrow.Field, batches: []const arrow.RecordBatch) Allocator.Error!Result {
    var total: usize = 0;
    for (batches) |b| total = std.math.add(usize, total, b.length) catch return .{ .problem = .malformed };
    for (fields, 0..) |f, c| {
        if (sqlType(f) == null) return .{ .problem = .{ .unsupported = .{ .column = c, .type = typeName(f.type) } } };
    }
    if (total > 1 << 24) return .{ .problem = .malformed };
    const out = try arena.alloc([]ParameterValue, total);
    var r: usize = 0;
    for (batches) |b| {
        if (b.columns.len != fields.len) return .{ .problem = .malformed };
        for (0..b.length) |i| {
            const row = try arena.alloc(ParameterValue, fields.len);
            for (row, fields, b.columns, 0..) |*v, f, a, c| {
                v.* = valueAt(f, a, b.length, i) catch |err| return .{ .problem = switch (err) {
                    error.Malformed => .malformed,
                    error.OutOfRange => .{ .range = .{ .column = c, .row = r } },
                } };
            }
            out[r] = row;
            r += 1;
        }
    }
    return .{ .rows = out };
}

/// The SQL type of a field's values, null for a type that cannot be a
/// parameter value.
fn sqlType(f: arrow.Field) ?SqlType {
    return switch (f.type) {
        .null => .null,
        .bool => .boolean,
        .int => |t| if (t.signed) switch (t.bits) {
            8 => .tinyint,
            16 => .smallint,
            32 => .integer,
            else => .bigint,
        } else switch (t.bits) {
            8 => .smallint,
            16 => .integer,
            32 => .bigint,
            else => .{ .decimal = .{ .precision = 20, .scale = 0 } },
        },
        .float => |p| switch (p) {
            .half => null,
            .single => .real,
            .double => .double,
        },
        .decimal => |d| if (d.precision < 1 or d.precision > 38 or d.scale < 0 or d.scale > d.precision) null else .{ .decimal = .{ .precision = @intCast(d.precision), .scale = @intCast(d.scale) } },
        .utf8 => .varchar,
        .binary => .bytea,
        .fixed_binary => |n| if (n < 0) null else if (n == 16 and isUuid(f)) .uuid else .bytea,
        .date_day => .date,
        .time => .time,
        .timestamp => |t| if (t.zone != null) .timestamptz else .timestamp,
        .interval_month_day_nano => .interval,
        .list, .large_list, .fixed_list, .struct_, .map, .dense_union, .large_utf8, .large_binary => null,
    };
}

fn isUuid(f: arrow.Field) bool {
    const name = f.metaValue("ARROW:extension:name") orelse return false;
    return std.mem.eql(u8, name, "arrow.uuid");
}

/// The Arrow name of a type, for messages.
fn typeName(t: arrow.Type) []const u8 {
    return switch (t) {
        .float => "Float16",
        .decimal => "Decimal128 of this precision",
        .fixed_binary => "FixedSizeBinary",
        .list => "List",
        .large_list => "LargeList",
        .large_utf8 => "LargeUtf8",
        .large_binary => "LargeBinary",
        .fixed_list => "FixedSizeList",
        .struct_ => "Struct",
        .map => "Map",
        .dense_union => "Union",
        else => @tagName(t),
    };
}

const ValueError = error{ Malformed, OutOfRange };

/// The value of row `i` of array `a` (of `len` rows, as its batch).
fn valueAt(f: arrow.Field, a: arrow.Array, len: usize, i: usize) ValueError!ParameterValue {
    if (a.length != len) return error.Malformed;
    const t = sqlType(f) orelse return error.Malformed;
    if (f.type == .null) return .{ .type = .null, .value = .null };
    if (a.buffers.len < 2) return error.Malformed;
    if (a.null_count > 0 and a.buffers[0].len > 0) {
        if (a.buffers[0].len < (len + 7) / 8) return error.Malformed;
        if (!arrow.isValid(a, i)) return .{ .type = .null, .value = .null };
    } else if (a.null_count > 0) return error.Malformed;
    const data = a.buffers[1];
    return switch (f.type) {
        .bool => blk: {
            if (data.len < (len + 7) / 8) return error.Malformed;
            break :blk .{ .type = t, .value = .{ .boolean = data[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0 } };
        },
        .int => |it| .{ .type = t, .value = switch (it.bits) {
            8 => if (it.signed) .{ .int = try fixed(i8, data, len, i) } else .{ .int = try fixed(u8, data, len, i) },
            16 => if (it.signed) .{ .int = try fixed(i16, data, len, i) } else .{ .int = try fixed(u16, data, len, i) },
            32 => if (it.signed) .{ .int = try fixed(i32, data, len, i) } else .{ .int = try fixed(u32, data, len, i) },
            else => if (it.signed) .{ .int = try fixed(i64, data, len, i) } else .{ .decimal = try fixed(u64, data, len, i) },
        } },
        .float => |p| .{ .type = t, .value = .{ .double = if (p == .single) try fixed(f32, data, len, i) else try fixed(f64, data, len, i) } },
        .decimal => .{ .type = t, .value = .{ .decimal = try fixed(i128, data, len, i) } },
        .utf8, .binary => blk: {
            if (a.buffers.len < 3) return error.Malformed;
            const start = try fixed(i32, data, len + 1, i);
            const end = try fixed(i32, data, len + 1, i + 1);
            if (start < 0 or end < start or end > a.buffers[2].len) return error.Malformed;
            const bytes = a.buffers[2][@intCast(start)..@intCast(end)];
            if (f.type == .utf8) {
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.OutOfRange;
                break :blk .{ .type = t, .value = .{ .varchar = bytes }, .untyped = true };
            }
            break :blk .{ .type = t, .value = .{ .varchar = bytes } };
        },
        .fixed_binary => |n| blk: {
            const width: usize = @intCast(n);
            const end = std.math.mul(usize, len, width) catch return error.Malformed;
            if (data.len < end) return error.Malformed;
            const bytes = data[i * width ..][0..width];
            if (t == .uuid) break :blk .{ .type = t, .value = .{ .decimal = types.uuid.fromBytes(bytes[0..16]) } };
            break :blk .{ .type = t, .value = .{ .varchar = bytes } };
        },
        .date_day => blk: {
            const days = try fixed(i32, data, len, i);
            if (!datetime.dateInRange(days)) return error.OutOfRange;
            break :blk .{ .type = t, .value = .{ .int = days } };
        },
        .time => |unit| blk: {
            const raw: i64 = switch (unit) {
                .second, .millisecond => try fixed(i32, data, len, i),
                .microsecond, .nanosecond => try fixed(i64, data, len, i),
            };
            const micros = try toMicros(raw, unit);
            if (micros < 0 or micros > datetime.max_time) return error.OutOfRange;
            break :blk .{ .type = t, .value = .{ .int = micros } };
        },
        .timestamp => |ts| blk: {
            const micros = try toMicros(try fixed(i64, data, len, i), ts.unit);
            if (micros < datetime.min_timestamp or micros > datetime.max_timestamp) return error.OutOfRange;
            break :blk .{ .type = t, .value = .{ .int = micros } };
        },
        .interval_month_day_nano => blk: {
            const end = std.math.mul(usize, len, 16) catch return error.Malformed;
            if (data.len < end) return error.Malformed;
            const e = data[i * 16 ..][0..16];
            const nanos = std.mem.readInt(i64, e[8..16], .little);
            break :blk .{ .type = t, .value = .{ .interval = .{
                .months = std.mem.readInt(i32, e[0..4], .little),
                .days = std.mem.readInt(i32, e[4..8], .little),
                .micros = @intCast(@divFloor(@as(i128, nanos) + 500, 1000)),
            } } };
        },
        else => error.Malformed,
    };
}

/// Element `i` of a buffer of `len` little-endian `T`s.
fn fixed(comptime T: type, data: []const u8, len: usize, i: usize) ValueError!T {
    const size = @sizeOf(T);
    const end = std.math.mul(usize, len, size) catch return error.Malformed;
    if (data.len < end or i >= len) return error.Malformed;
    const bytes = data[i * size ..][0..size];
    return switch (@typeInfo(T)) {
        .float => @bitCast(std.mem.readInt(@Int(.unsigned, @bitSizeOf(T)), bytes, .little)),
        else => std.mem.readInt(T, bytes, .little),
    };
}

/// A time or timestamp of `unit` in microseconds; nanoseconds rounded half
/// up, as Parquet times are.
fn toMicros(raw: i64, unit: arrow.TimeUnit) ValueError!i64 {
    const v: i128 = switch (unit) {
        .second => @as(i128, raw) * 1_000_000,
        .millisecond => @as(i128, raw) * 1000,
        .microsecond => raw,
        .nanosecond => @divFloor(@as(i128, raw) + 500, 1000),
    };
    return std.math.cast(i64, v) orelse error.OutOfRange;
}

const testing = std.testing;

fn le(comptime T: type, comptime values: []const T) [values.len * @sizeOf(T)]u8 {
    var out: [values.len * @sizeOf(T)]u8 = undefined;
    for (values, 0..) |v, i| {
        const U = @Int(.unsigned, @bitSizeOf(T));
        std.mem.writeInt(U, out[i * @sizeOf(T) ..][0..@sizeOf(T)], @bitCast(v), .little);
    }
    return out;
}

fn readOne(arena: Allocator, f: arrow.Field, a: arrow.Array) !Result {
    const batch: arrow.RecordBatch = .{ .length = a.length, .columns = @constCast(&[_]arrow.Array{a}) };
    return rows(arena, &.{f}, &.{batch});
}

test "every supported Arrow type to its parameter value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ints = le(i32, &.{ 7, -2 });
    const r = try readOne(a, .{ .name = "$1", .type = .{ .int = .{ .bits = 32, .signed = true } } }, .{ .length = 2, .buffers = &.{ "", &ints } });
    try testing.expectEqual(@as(usize, 2), r.rows.len);
    try testing.expect(r.rows[0][0].type.eql(.integer));
    try testing.expectEqual(@as(i64, -2), r.rows[1][0].value.int);

    const unsigned = le(u64, &.{std.math.maxInt(u64)});
    const u = try readOne(a, .{ .name = "$1", .type = .{ .int = .{ .bits = 64, .signed = false } } }, .{ .length = 1, .buffers = &.{ "", &unsigned } });
    try testing.expect(u.rows[0][0].type.eql(.{ .decimal = .{ .precision = 20, .scale = 0 } }));
    try testing.expectEqual(@as(i128, std.math.maxInt(u64)), u.rows[0][0].value.decimal);

    // Utf8 with a NULL: untyped text.
    const offsets = le(i32, &.{ 0, 3, 3 });
    const text = try readOne(a, .{ .name = "$1", .type = .utf8 }, .{ .length = 2, .null_count = 1, .buffers = &.{ &.{0b01}, &offsets, "abc" } });
    try testing.expect(text.rows[0][0].untyped);
    try testing.expectEqualStrings("abc", text.rows[0][0].value.varchar);
    try testing.expect(text.rows[1][0].value == .null);

    const doubles = le(f64, &.{1.5});
    try testing.expectEqual(@as(f64, 1.5), (try readOne(a, .{ .name = "$1", .type = .{ .float = .double } }, .{ .length = 1, .buffers = &.{ "", &doubles } })).rows[0][0].value.double);
    const floats = le(f32, &.{0.25});
    const real = try readOne(a, .{ .name = "$1", .type = .{ .float = .single } }, .{ .length = 1, .buffers = &.{ "", &floats } });
    try testing.expect(real.rows[0][0].type.eql(.real));
    try testing.expectEqual(@as(f64, 0.25), real.rows[0][0].value.double);

    const bools: [1]u8 = .{0b10};
    const b = try readOne(a, .{ .name = "$1", .type = .bool }, .{ .length = 2, .buffers = &.{ "", &bools } });
    try testing.expect(!b.rows[0][0].value.boolean);
    try testing.expect(b.rows[1][0].value.boolean);

    const dec = le(i128, &.{125});
    const d = try readOne(a, .{ .name = "$1", .type = .{ .decimal = .{ .precision = 5, .scale = 2 } } }, .{ .length = 1, .buffers = &.{ "", &dec } });
    try testing.expect(d.rows[0][0].type.eql(.{ .decimal = .{ .precision = 5, .scale = 2 } }));
    try testing.expectEqual(@as(i128, 125), d.rows[0][0].value.decimal);

    const days = le(i32, &.{19724});
    try testing.expectEqual(@as(i64, 19724), (try readOne(a, .{ .name = "$1", .type = .date_day }, .{ .length = 1, .buffers = &.{ "", &days } })).rows[0][0].value.int);

    // Units to microseconds; nanoseconds rounded half up.
    const secs = le(i32, &.{3600});
    try testing.expectEqual(@as(i64, 3_600_000_000), (try readOne(a, .{ .name = "$1", .type = .{ .time = .second } }, .{ .length = 1, .buffers = &.{ "", &secs } })).rows[0][0].value.int);
    const nanos = le(i64, &.{ 1_500, 1_499 });
    const ts = try readOne(a, .{ .name = "$1", .type = .{ .timestamp = .{ .unit = .nanosecond } } }, .{ .length = 2, .buffers = &.{ "", &nanos } });
    try testing.expect(ts.rows[0][0].type.eql(.timestamp));
    try testing.expectEqual(@as(i64, 2), ts.rows[0][0].value.int);
    try testing.expectEqual(@as(i64, 1), ts.rows[1][0].value.int);
    const zoned = try readOne(a, .{ .name = "$1", .type = .{ .timestamp = .{ .unit = .microsecond, .zone = "UTC" } } }, .{ .length = 1, .buffers = &.{ "", nanos[0..8] } });
    try testing.expect(zoned.rows[0][0].type.eql(.timestamptz));

    var iv: [16]u8 = undefined;
    std.mem.writeInt(i32, iv[0..4], 1, .little);
    std.mem.writeInt(i32, iv[4..8], 2, .little);
    std.mem.writeInt(i64, iv[8..16], 3_000, .little);
    const interval = try readOne(a, .{ .name = "$1", .type = .interval_month_day_nano }, .{ .length = 1, .buffers = &.{ "", &iv } });
    try testing.expectEqual(@as(i64, 3), interval.rows[0][0].value.interval.micros);
    try testing.expectEqual(@as(i32, 2), interval.rows[0][0].value.interval.days);

    const uuid_bytes: [16]u8 = @splat(0xab);
    const metadata = [_]arrow.KeyValue{.{ .key = "ARROW:extension:name", .value = "arrow.uuid" }};
    const uu = try readOne(a, .{ .name = "$1", .type = .{ .fixed_binary = 16 }, .metadata = &metadata }, .{ .length = 1, .buffers = &.{ "", &uuid_bytes } });
    try testing.expect(uu.rows[0][0].type.eql(.uuid));
    const bin = try readOne(a, .{ .name = "$1", .type = .{ .fixed_binary = 16 } }, .{ .length = 1, .buffers = &.{ "", &uuid_bytes } });
    try testing.expect(bin.rows[0][0].type.eql(.bytea));

    const nulls = try readOne(a, .{ .name = "$1", .type = .null }, .{ .length = 1, .buffers = &.{} });
    try testing.expect(nulls.rows[0][0].value == .null);

    // No batches: no rows.
    try testing.expectEqual(@as(usize, 0), (try rows(a, &.{.{ .name = "$1", .type = .utf8 }}, &.{})).rows.len);
}

test "unsupported types, values out of range and malformed buffers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const child = [_]arrow.Field{.{ .name = "item", .type = .{ .int = .{ .bits = 64, .signed = true } } }};
    const list = try readOne(a, .{ .name = "$1", .type = .list, .children = &child }, .{ .length = 0, .buffers = &.{ "", "" } });
    try testing.expectEqualStrings("List", list.problem.unsupported.type);

    const days = le(i32, &.{std.math.maxInt(i32)});
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .date_day }, .{ .length = 1, .buffers = &.{ "", &days } })).problem == .range);
    const huge = le(i64, &.{std.math.maxInt(i64)});
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .{ .timestamp = .{ .unit = .second } } }, .{ .length = 1, .buffers = &.{ "", &huge } })).problem == .range);
    const offsets = le(i32, &.{ 0, 1 });
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .utf8 }, .{ .length = 1, .buffers = &.{ "", &offsets, "\xff" } })).problem == .range);

    // Values shorter than the length, offsets past the data, a missing
    // validity buffer, too few buffers.
    const short = le(i32, &.{1});
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .{ .int = .{ .bits = 32, .signed = true } } }, .{ .length = 2, .buffers = &.{ "", &short } })).problem == .malformed);
    const far = le(i32, &.{ 0, 9 });
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .utf8 }, .{ .length = 1, .buffers = &.{ "", &far, "abc" } })).problem == .malformed);
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .{ .int = .{ .bits = 32, .signed = true } } }, .{ .length = 1, .null_count = 1, .buffers = &.{ "", &short } })).problem == .malformed);
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .utf8 }, .{ .length = 1, .buffers = &.{ "", &offsets } })).problem == .malformed);
    try testing.expect((try readOne(a, .{ .name = "$1", .type = .{ .int = .{ .bits = 32, .signed = true } } }, .{ .length = 3, .buffers = &.{ "", &short } })).problem == .malformed);
}

fn fuzzRows(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const stream = arrow.readStream(arena_state.allocator(), input) catch return;
    _ = try rows(arena_state.allocator(), stream.fields, stream.batches);
}

test "fuzz: parameter batches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Seeds: a stream of one Int32 and one Utf8 column, two rows.
    const fields = [_]arrow.Field{ .{ .name = "$1", .type = .{ .int = .{ .bits = 32, .signed = true } } }, .{ .name = "$2", .type = .utf8 } };
    const ints = le(i32, &.{ 1, 2 });
    const offsets = le(i32, &.{ 0, 1, 3 });
    const columns = [_]arrow.Array{ .{ .length = 2, .buffers = &.{ "", &ints } }, .{ .length = 2, .buffers = &.{ "", &offsets, "abc" } } };
    var seed: std.ArrayList(u8) = .empty;
    try arrow.writeStream(a, &seed, &fields, &.{&columns}, &.{2});
    try testing.fuzz({}, fuzzRows, .{ .corpus = &.{seed.items} });
}
