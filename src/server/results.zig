//! Results to Arrow (flight-sql spec, "Arrow result types" and "Sending
//! results"; design D7 of flight-sql-server): the schema of a `Result`'s
//! columns, the check that every `INTERVAL` fits Arrow's nanoseconds (run
//! over each batch before it is sent), and `Sender`, which cuts batches into
//! chunks of at most 2,048 rows and a body under the message limit and
//! builds each chunk's arrays.
//!
//! Arrays are built from values (`Vector.get`), one recursive function per
//! type, so constant vectors, lists, arrays, structs and maps take the same
//! path; reading vectors' buffers directly is a later optimization.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const session = @import("../session.zig");
const arrow = @import("../wire.zig").arrow;
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;

/// The most rows of a record batch.
pub const max_rows: usize = 2048;

/// The most body bytes of a record batch: gRPC's default receive limit of
/// Go and Java clients (4 MiB) less room for the message's header.
pub const max_body: usize = (4 << 20) - (64 << 10);

pub const Error = error{ TooLarge, OutOfMemory };

/// The fields of a result's columns, in `a`; `zone` names the time zone of
/// `TIMESTAMP WITH TIME ZONE` columns.
pub fn fields(a: Allocator, columns: []const session.Column, zone: []const u8) Allocator.Error![]arrow.Field {
    const out = try a.alloc(arrow.Field, columns.len);
    for (out, columns) |*f, c| f.* = try fieldOf(a, c.name, c.type, zone);
    return out;
}

fn fieldOf(a: Allocator, name: []const u8, t: SqlType, zone: []const u8) Allocator.Error!arrow.Field {
    return switch (t) {
        .null => .{ .name = name, .type = .null },
        .boolean => .{ .name = name, .type = .bool },
        .tinyint => .{ .name = name, .type = .{ .int = .{ .bits = 8, .signed = true } } },
        .smallint => .{ .name = name, .type = .{ .int = .{ .bits = 16, .signed = true } } },
        .integer => .{ .name = name, .type = .{ .int = .{ .bits = 32, .signed = true } } },
        .bigint => .{ .name = name, .type = .{ .int = .{ .bits = 64, .signed = true } } },
        .real => .{ .name = name, .type = .{ .float = .single } },
        .double => .{ .name = name, .type = .{ .float = .double } },
        .decimal => |d| .{ .name = name, .type = .{ .decimal = .{ .precision = d.precision, .scale = d.scale } } },
        .varchar => .{ .name = name, .type = .utf8 },
        .bytea => .{ .name = name, .type = .binary },
        .date => .{ .name = name, .type = .date_day },
        .time => .{ .name = name, .type = .{ .time = .microsecond } },
        .timestamp => .{ .name = name, .type = .{ .timestamp = .{ .unit = .microsecond } } },
        .timestamptz => .{ .name = name, .type = .{ .timestamp = .{ .unit = .microsecond, .zone = zone } } },
        .interval => .{ .name = name, .type = .interval_month_day_nano },
        .uuid => .{ .name = name, .type = .{ .fixed_binary = 16 }, .metadata = &uuid_metadata },
        .added => |added| fieldOf(a, name, added.storage, zone),
        .list => |e| blk: {
            const kids = try a.alloc(arrow.Field, 1);
            kids[0] = try fieldOf(a, "item", e.*, zone);
            break :blk .{ .name = name, .type = .list, .children = kids };
        },
        .array => |arr| blk: {
            const kids = try a.alloc(arrow.Field, 1);
            kids[0] = try fieldOf(a, "item", arr.element, zone);
            break :blk .{ .name = name, .type = .{ .fixed_list = @intCast(arr.size) }, .children = kids };
        },
        .@"struct" => |st| blk: {
            const kids = try a.alloc(arrow.Field, st.fields.len);
            for (kids, st.fields) |*k, sf| k.* = try fieldOf(a, sf.name, sf.type, zone);
            break :blk .{ .name = name, .type = .struct_, .children = kids };
        },
        .map => |m| blk: {
            const entry = try a.alloc(arrow.Field, 2);
            entry[0] = try fieldOf(a, "key", m.key, zone);
            entry[0].nullable = false;
            entry[1] = try fieldOf(a, "value", m.value, zone);
            const kids = try a.alloc(arrow.Field, 1);
            kids[0] = .{ .name = "entries", .nullable = false, .type = .struct_, .children = entry };
            break :blk .{ .name = name, .type = .{ .map = .{} }, .children = kids };
        },
    };
}

const uuid_metadata = [_]arrow.KeyValue{.{ .key = "ARROW:extension:name", .value = "arrow.uuid" }};

/// Fails with `execution` when an `INTERVAL` of the result (nested ones
/// too) holds more microseconds than `i64` nanoseconds can.
pub fn checkIntervals(columns: []const session.Column, batches: []const session.Batch, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    for (columns, 0..) |c, ci| {
        if (!hasInterval(c.type)) continue;
        for (batches) |b| {
            for (0..b.len) |row| try checkValue(c.type, b.columns[ci].get(@intCast(row)), d);
        }
    }
}

fn hasInterval(t: SqlType) bool {
    return switch (t) {
        .interval => true,
        .added => |added| hasInterval(added.storage),
        .list => |e| hasInterval(e.*),
        .array => |arr| hasInterval(arr.element),
        .@"struct" => |st| for (st.fields) |f| {
            if (hasInterval(f.type)) break true;
        } else false,
        .map => |m| hasInterval(m.key) or hasInterval(m.value),
        else => false,
    };
}

fn checkValue(t: SqlType, v: Value, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (v == .null) return;
    switch (t) {
        .interval => _ = nanos(v.interval.micros) orelse return d.failHint(
            .execution,
            "the INTERVAL of {d} microseconds is too large for Arrow's month_day_nano",
            .{v.interval.micros},
            "Arrow holds about 292 years of nanoseconds; use months or days for longer intervals",
            .{},
        ),
        .added => |added| try checkValue(added.storage, v, d),
        .list => |e| for (0..v.list.len) |i| try checkValue(e.*, v.list.element(@intCast(i)), d),
        .array => |arr| for (0..v.list.len) |i| try checkValue(arr.element, v.list.element(@intCast(i)), d),
        .@"struct" => |st| for (st.fields, 0..) |f, i| try checkValue(f.type, v.@"struct".field(@intCast(i)), d),
        .map => |m| for (0..v.list.len) |i| {
            const e = v.list.element(@intCast(i)).@"struct";
            try checkValue(m.key, e.field(0), d);
            try checkValue(m.value, e.field(1), d);
        },
        else => {},
    }
}

fn nanos(micros: i64) ?i64 {
    return std.math.mul(i64, micros, 1000) catch null;
}

/// A chunk of rows as Arrow arrays (in the allocator `next` was given).
pub const Chunk = struct {
    length: usize,
    columns: []arrow.Array,
};

/// Walks batches of a result in chunks for `DoGet`.
pub const Sender = struct {
    columns: []const session.Column,
    batches: []const session.Batch,
    batch: usize = 0,
    row: u32 = 0,
    /// Tests lower it to see results cut.
    limit: usize = max_body,

    /// The next chunk, or null after the last; its arrays live in `a`.
    pub fn next(s: *Sender, a: Allocator) Error!?Chunk {
        const r = s;
        while (s.batch < r.batches.len and s.row >= r.batches[s.batch].len) {
            s.batch += 1;
            s.row = 0;
        }
        if (s.batch == r.batches.len) return null;
        const b = r.batches[s.batch];
        const start = s.row;
        var end = start;
        var bytes: usize = 0;
        while (end < b.len and end - start < max_rows) {
            var row_bytes: usize = 0;
            for (r.columns, b.columns) |c, v| row_bytes += valueBytes(c.type, v.get(end));
            if (end > start and bytes + row_bytes > s.limit) break;
            bytes += row_bytes;
            end += 1;
        }
        s.row = end;
        const length = end - start;
        const columns = try a.alloc(arrow.Array, r.columns.len);
        const values = try a.alloc(Value, length);
        for (columns, r.columns, b.columns) |*out, c, v| {
            for (values, start..) |*x, row| x.* = v.get(@intCast(row));
            out.* = try build(a, c.type, values);
        }
        return .{ .length = length, .columns = columns };
    }
};

/// About the bytes a value takes in Arrow buffers (validity aside).
fn valueBytes(t: SqlType, v: Value) usize {
    return switch (t) {
        .null => 0,
        .boolean => 1,
        .tinyint => 1,
        .smallint => 2,
        .integer, .real, .date => 4,
        .bigint, .double, .time, .timestamp, .timestamptz => 8,
        .decimal, .interval, .uuid => 16,
        .varchar, .bytea => 4 + if (v == .null) 0 else v.varchar.len,
        .added => |added| valueBytes(added.storage, v),
        .list, .array, .map => blk: {
            if (v == .null) break :blk if (t == .array) t.array.size * 8 else 4;
            const element = t.elementType();
            var n: usize = 4;
            for (0..v.list.len) |i| n += 1 + valueBytes(element, v.list.element(@intCast(i)));
            break :blk n;
        },
        .@"struct" => |st| blk: {
            var n: usize = 1;
            for (st.fields, 0..) |f, i| n += valueBytes(f.type, if (v == .null) .null else v.@"struct".field(@intCast(i)));
            break :blk n;
        },
    };
}

/// The validity buffer of `values` and its null count; an empty buffer
/// when nothing is NULL.
fn validity(a: Allocator, values: []const Value) Allocator.Error!struct { []const u8, usize } {
    var nulls: usize = 0;
    for (values) |v| {
        if (v == .null) nulls += 1;
    }
    if (nulls == 0) return .{ "", 0 };
    const bits = try a.alloc(u8, (values.len + 7) / 8);
    @memset(bits, 0);
    for (values, 0..) |v, i| {
        if (v != .null) bits[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    }
    return .{ bits, nulls };
}

fn fixed(a: Allocator, comptime T: type, values: []const Value, comptime get: fn (Value) T) Allocator.Error![]const u8 {
    const out = try a.alloc(u8, values.len * @sizeOf(T));
    for (values, 0..) |v, i| {
        const x: T = if (v == .null) 0 else get(v);
        std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), out[i * @sizeOf(T) ..][0..@sizeOf(T)], @bitCast(x), .little);
    }
    return out;
}

fn asI8(v: Value) i8 {
    return @intCast(v.int);
}
fn asI16(v: Value) i16 {
    return @intCast(v.int);
}
fn asI32(v: Value) i32 {
    return @intCast(v.int);
}
fn asI64(v: Value) i64 {
    return v.int;
}
fn asF32(v: Value) f32 {
    return @floatCast(v.double);
}
fn asF64(v: Value) f64 {
    return v.double;
}
fn asI128(v: Value) i128 {
    return v.decimal;
}

/// The array of `values` of type `t`, in `a`.
pub fn build(a: Allocator, t: SqlType, values: []const Value) Error!arrow.Array {
    const n = values.len;
    if (t == .null) return .{ .length = n, .null_count = n, .buffers = &.{} };
    const bitmap, const nulls = try validity(a, values);
    var bufs: std.ArrayList([]const u8) = .empty;
    try bufs.append(a, bitmap);
    var children: []arrow.Array = &.{};
    switch (t) {
        .null => {},
        .boolean => {
            const bits = try a.alloc(u8, (n + 7) / 8);
            @memset(bits, 0);
            for (values, 0..) |v, i| {
                if (v != .null and v.boolean) bits[i / 8] |= @as(u8, 1) << @intCast(i % 8);
            }
            try bufs.append(a, bits);
        },
        .tinyint => try bufs.append(a, try fixed(a, i8, values, asI8)),
        .smallint => try bufs.append(a, try fixed(a, i16, values, asI16)),
        .integer, .date => try bufs.append(a, try fixed(a, i32, values, asI32)),
        .bigint, .time, .timestamp, .timestamptz => try bufs.append(a, try fixed(a, i64, values, asI64)),
        .real => try bufs.append(a, try fixed(a, f32, values, asF32)),
        .double => try bufs.append(a, try fixed(a, f64, values, asF64)),
        .decimal => try bufs.append(a, try fixed(a, i128, values, asI128)),
        .uuid => {
            const out = try a.alloc(u8, n * 16);
            for (values, 0..) |v, i| {
                const bytes: [16]u8 = if (v == .null) @splat(0) else types.uuid.toBytes(v.decimal);
                @memcpy(out[i * 16 ..][0..16], &bytes);
            }
            try bufs.append(a, out);
        },
        .interval => {
            const out = try a.alloc(u8, n * 16);
            for (values, 0..) |v, i| {
                const iv: types.Interval = if (v == .null) .{} else v.interval;
                std.mem.writeInt(i32, out[i * 16 ..][0..4], iv.months, .little);
                std.mem.writeInt(i32, out[i * 16 + 4 ..][0..4], iv.days, .little);
                // Checked before the batch is sent (`checkIntervals`).
                std.mem.writeInt(i64, out[i * 16 + 8 ..][0..8], nanos(iv.micros) orelse return error.TooLarge, .little);
            }
            try bufs.append(a, out);
        },
        .varchar, .bytea => {
            var total: usize = 0;
            for (values) |v| {
                if (v != .null) total += v.varchar.len;
            }
            if (total > std.math.maxInt(i32)) return error.TooLarge;
            const offsets = try a.alloc(u8, (n + 1) * 4);
            const data = try a.alloc(u8, total);
            var at: usize = 0;
            std.mem.writeInt(i32, offsets[0..4], 0, .little);
            for (values, 0..) |v, i| {
                if (v != .null) {
                    @memcpy(data[at..][0..v.varchar.len], v.varchar);
                    at += v.varchar.len;
                }
                std.mem.writeInt(i32, offsets[(i + 1) * 4 ..][0..4], @intCast(at), .little);
            }
            try bufs.append(a, offsets);
            try bufs.append(a, data);
        },
        .added => |added| return build(a, added.storage, values),
        .list, .map => {
            var elements: std.ArrayList(Value) = .empty;
            const offsets = try a.alloc(u8, (n + 1) * 4);
            std.mem.writeInt(i32, offsets[0..4], 0, .little);
            for (values, 0..) |v, i| {
                if (v != .null) for (0..v.list.len) |k| try elements.append(a, v.list.element(@intCast(k)));
                if (elements.items.len > std.math.maxInt(i32)) return error.TooLarge;
                std.mem.writeInt(i32, offsets[(i + 1) * 4 ..][0..4], @intCast(elements.items.len), .little);
            }
            try bufs.append(a, offsets);
            children = try a.alloc(arrow.Array, 1);
            children[0] = try build(a, t.elementType(), elements.items);
        },
        .array => |arr| {
            var elements: std.ArrayList(Value) = .empty;
            for (values) |v| {
                if (v == .null) {
                    // A NULL row still has `size` slots in the child.
                    try elements.appendNTimes(a, .null, arr.size);
                } else for (0..v.list.len) |k| try elements.append(a, v.list.element(@intCast(k)));
            }
            children = try a.alloc(arrow.Array, 1);
            children[0] = try build(a, arr.element, elements.items);
        },
        .@"struct" => |st| {
            children = try a.alloc(arrow.Array, st.fields.len);
            const field_values = try a.alloc(Value, n);
            for (children, st.fields, 0..) |*c, f, fi| {
                for (field_values, values) |*x, v| x.* = if (v == .null) .null else v.@"struct".field(@intCast(fi));
                c.* = try build(a, f.type, field_values);
            }
        },
    }
    return .{ .length = n, .null_count = nulls, .buffers = bufs.items, .children = children };
}

const testing = std.testing;

/// Runs `text` and returns its result's schema and chunks, read back from
/// an IPC stream our writer made; `limit` cuts chunks.
const Converted = struct {
    arena_state: std.heap.ArenaAllocator,
    stream: arrow.Stream,

    fn deinit(c: *Converted) void {
        c.arena_state.deinit();
    }
};

fn convert(s: *session.Session, text: []const u8, limit: usize) !Converted {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    const r = switch (outcome) {
        .failure => |f| {
            std.debug.print("{s}: {f}\n", .{ text, &f });
            return error.TestUnexpectedResult;
        },
        .result => |*r| r,
    };
    var c: Converted = .{ .arena_state = .init(testing.allocator), .stream = undefined };
    errdefer c.arena_state.deinit();
    const a = c.arena_state.allocator();
    var zone_buf: [64]u8 = undefined;
    const fs = try fields(a, r.columns, try a.dupe(u8, r.time_zone.name(&zone_buf)));
    var sender: Sender = .{ .columns = r.columns, .batches = r.batches, .limit = limit };
    var chunks: std.ArrayList([]const arrow.Array) = .empty;
    var lengths: std.ArrayList(usize) = .empty;
    while (try sender.next(a)) |chunk| {
        try chunks.append(a, chunk.columns);
        try lengths.append(a, chunk.length);
    }
    var out: std.ArrayList(u8) = .empty;
    try arrow.writeStream(a, &out, fs, chunks.items, lengths.items);
    c.stream = try arrow.readStream(a, out.items);
    return c;
}

fn int(comptime T: type, a: arrow.Array, i: usize) T {
    return std.mem.readInt(@Int(.signed, @bitSizeOf(T)), a.buffers[1][i * @sizeOf(T) ..][0..@sizeOf(T)], .little);
}

fn str(a: arrow.Array, i: usize) []const u8 {
    const from: usize = @intCast(int(i32, .{ .length = 0, .buffers = &.{ "", a.buffers[1] } }, i));
    const to: usize = @intCast(int(i32, .{ .length = 0, .buffers = &.{ "", a.buffers[1] } }, i + 1));
    return a.buffers[2][from..to];
}

test "scalar types" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var c = try convert(&s, "SELECT 1 AS i, CAST(2 AS INTEGER) AS n, CAST(1.5 AS DOUBLE) AS f, 1.25 AS d, 'x' AS s, true AS t, DATE '2024-01-02' AS dt, CAST(NULL AS VARCHAR) AS z, NULL AS u", max_body);
    defer c.deinit();
    const f = c.stream.fields;
    const expected = [_]arrow.Type{ .{ .int = .{ .bits = 64, .signed = true } }, .{ .int = .{ .bits = 32, .signed = true } }, .{ .float = .double }, .{ .decimal = .{ .precision = 3, .scale = 2 } }, .utf8, .bool, .date_day, .utf8, .null };
    for (expected, f) |t, field| try testing.expect(t.eql(field.type));
    for (f) |field| try testing.expect(field.nullable);
    const col = c.stream.batches[0].columns;
    try testing.expectEqual(@as(i64, 1), int(i64, col[0], 0));
    try testing.expectEqual(@as(i32, 2), int(i32, col[1], 0));
    try testing.expectEqual(@as(f64, 1.5), @as(f64, @bitCast(int(i64, col[2], 0))));
    try testing.expectEqual(@as(i128, 125), int(i128, col[3], 0));
    try testing.expectEqualStrings("x", str(col[4], 0));
    try testing.expectEqual(@as(u8, 1), col[5].buffers[1][0] & 1);
    try testing.expectEqual(@as(i32, 19724), int(i32, col[6], 0));
    try testing.expect(!arrow.isValid(col[7], 0));
    try testing.expectEqual(@as(usize, 1), col[8].null_count);
}

test "small integers, floats, bytes, dates and times, UUID" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    {
        var c = try convert(&s, "SELECT CAST(-1 AS TINYINT) AS a, CAST(300 AS SMALLINT) AS b, CAST(0.5 AS REAL) AS c, X'00FF' AS d", max_body);
        defer c.deinit();
        const col = c.stream.batches[0].columns;
        try testing.expectEqual(@as(i8, -1), int(i8, col[0], 0));
        try testing.expectEqual(@as(i16, 300), int(i16, col[1], 0));
        try testing.expectEqual(@as(f32, 0.5), @as(f32, @bitCast(int(i32, col[2], 0))));
        try testing.expect(c.stream.fields[3].type == .binary);
        try testing.expectEqualSlices(u8, "\x00\xff", str(col[3], 0));
    }
    {
        var outcome = try s.execute("SET TimeZone = 'Europe/Berlin'");
        outcome.deinit();
        var c = try convert(&s, "SELECT TIME '01:02:03.5' AS t, TIMESTAMP '2024-01-02 03:04:05' AS ts, TIMESTAMPTZ '2024-01-02 03:04:05+00' AS tz, INTERVAL '1 month 2 days 3 seconds' AS iv", max_body);
        defer c.deinit();
        const f = c.stream.fields;
        try testing.expect(f[0].type.eql(.{ .time = .microsecond }));
        try testing.expect(f[1].type.eql(.{ .timestamp = .{ .unit = .microsecond } }));
        try testing.expect(f[2].type.eql(.{ .timestamp = .{ .unit = .microsecond, .zone = "Europe/Berlin" } }));
        try testing.expect(f[3].type == .interval_month_day_nano);
        const col = c.stream.batches[0].columns;
        try testing.expectEqual(@as(i64, 3723500000), int(i64, col[0], 0));
        try testing.expectEqual(@as(i64, 1704164645000000), int(i64, col[1], 0));
        try testing.expectEqual(@as(i64, 1704164645000000), int(i64, col[2], 0));
        const iv = col[3].buffers[1];
        try testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, iv[0..4], .little));
        try testing.expectEqual(@as(i32, 2), std.mem.readInt(i32, iv[4..8], .little));
        try testing.expectEqual(@as(i64, 3000000000), std.mem.readInt(i64, iv[8..16], .little));
    }
    {
        var c = try convert(&s, "SELECT CAST('00112233-4455-6677-8899-aabbccddeeff' AS UUID) AS u", max_body);
        defer c.deinit();
        try testing.expectEqualStrings("arrow.uuid", c.stream.fields[0].metaValue("ARROW:extension:name").?);
        try testing.expectEqualSlices(u8, "\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff", c.stream.batches[0].columns[0].buffers[1]);
    }
}

test "nested types" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var c = try convert(&s, "SELECT ['a', NULL] AS l, CAST([1, 2] AS INTEGER[2]) AS a, {'k': 1, 'v': 'x'} AS s, MAP {'one': 1} AS m, CAST(NULL AS VARCHAR[]) AS n", max_body);
    defer c.deinit();
    const f = c.stream.fields;
    try testing.expect(f[0].type == .list and f[0].children[0].type == .utf8);
    try testing.expectEqual(@as(i32, 2), f[1].type.fixed_list);
    try testing.expect(f[2].type == .struct_);
    try testing.expectEqualStrings("k", f[2].children[0].name);
    try testing.expect(f[2].children[0].type.eql(.{ .int = .{ .bits = 64, .signed = true } }));
    try testing.expect(f[3].type == .map);
    try testing.expect(!f[3].children[0].children[0].nullable);
    const col = c.stream.batches[0].columns;
    // ['a', NULL]
    const items = col[0].children[0];
    try testing.expectEqual(@as(usize, 2), items.length);
    try testing.expectEqualStrings("a", str(items, 0));
    try testing.expect(!arrow.isValid(items, 1));
    // [1, 2]
    try testing.expectEqual(@as(i32, 2), int(i32, col[1].children[0], 1));
    // {k: 1, v: 'x'}
    try testing.expectEqual(@as(i64, 1), int(i64, col[2].children[0], 0));
    try testing.expectEqualStrings("x", str(col[2].children[1], 0));
    // {'one': 1}
    const entries = col[3].children[0];
    try testing.expectEqualStrings("one", str(entries.children[0], 0));
    try testing.expectEqual(@as(i64, 1), int(i64, entries.children[1], 0));
    // A NULL list.
    try testing.expect(!arrow.isValid(col[4], 0));
}

test "intervals too long for nanoseconds" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    inline for (.{ .{ "SELECT INTERVAL '3000000 hours' AS iv", true }, .{ "SELECT [INTERVAL '3000000 hours'] AS iv", true }, .{ "SELECT INTERVAL '2000000 hours' AS iv", false } }) |case| {
        var outcome = try s.execute(case[0]);
        defer outcome.deinit();
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var d: Diagnostic = .{ .arena = arena_state.allocator() };
        if (case[1]) {
            try testing.expectError(error.Sql, checkIntervals(outcome.result.columns, outcome.result.batches, &d));
            try testing.expectEqual(types.Category.execution, d.category);
            try testing.expect(std.mem.indexOf(u8, d.message, "INTERVAL") != null);
        } else try checkIntervals(outcome.result.columns, outcome.result.batches, &d);
    }
}

test "results are cut into batches of at most 2,048 rows and the byte limit" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    {
        var c = try convert(&s, "SELECT i FROM range(5000) AS t(i)", max_body);
        defer c.deinit();
        var total: usize = 0;
        for (c.stream.batches) |b| {
            try testing.expect(b.length <= max_rows);
            total += b.length;
        }
        try testing.expectEqual(@as(usize, 5000), total);
    }
    {
        // 1,000-byte strings and a limit of 10 KB: at most 10 rows each,
        // at least one.
        var c = try convert(&s, "SELECT repeat('x', 1000) AS s FROM range(100)", 10_000);
        defer c.deinit();
        var total: usize = 0;
        for (c.stream.batches) |b| {
            try testing.expect(b.length >= 1 and b.length <= 10);
            total += b.length;
        }
        try testing.expectEqual(@as(usize, 100), total);
        try testing.expectEqual(@as(usize, 1000), str(c.stream.batches[3].columns[0], 0).len);
    }
    {
        var c = try convert(&s, "SELECT 1 AS a WHERE false", max_body);
        defer c.deinit();
        try testing.expectEqual(@as(usize, 1), c.stream.fields.len);
        try testing.expectEqual(@as(usize, 0), c.stream.batches.len);
    }
}
