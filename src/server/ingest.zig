//! Bulk ingest at the Arrow level (flight-sql spec, "Bulk ingest"; design
//! D1, D5 and D6 of bulk-ingest): the SQL type of each field of the
//! stream's schema, the check of every array of every batch, and readers
//! that hand the values to `session.ingest` as SQL values. The input comes
//! from the network: nothing is read before `check` has passed, and after
//! it no read can fail or leave its buffer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const session = @import("../session.zig");
const arrow = @import("../wire.zig").arrow;
const SqlType = types.SqlType;
const Value = types.Value;
const datetime = types.datetime;
const Ingest = session.ingest;

/// Where a field's type or values went wrong; `path` names the field
/// (`s.a` for a field inside a struct, `l[]` for a list's elements).
pub const Problem = struct {
    kind: Kind,
    path: []const u8,
    /// The Arrow type, for `unsupported`.
    type_name: []const u8 = "",

    pub const Kind = enum {
        /// A type without a SQL type: a `type` error.
        unsupported,
        /// A value out of range for its SQL type: a `type` error.
        range,
        /// A map key that is NULL or repeats: an `execution` error.
        null_key,
        repeated_key,
        /// Buffers that do not fit the arrays: `INVALID_ARGUMENT`.
        malformed,
    };
};

pub fn TypeResult(comptime T: type) type {
    return union(enum) { ok: T, problem: Problem };
}

/// How `columns` maps fields.
pub const Options = struct {
    /// Whether the Arrow `Null` type is the SQL type `NULL` (a result the
    /// client reads, design D3 of cli-client-mode); ingest refuses it.
    null_type: bool = false,
};

/// The SQL columns of the stream's fields, nested types interned in
/// `lists` (thread-safe). Paths and names are slices of `fields` or of
/// `a`.
pub fn columns(a: Allocator, lists: *types.ListTypes, fields: []const arrow.Field, options: Options) Allocator.Error!TypeResult([]Ingest.Column) {
    const out = try a.alloc(Ingest.Column, fields.len);
    for (out, fields) |*o, f| {
        const t = switch (try sqlType(a, lists, f, f.name, options)) {
            .ok => |t| t,
            .problem => |p| return .{ .problem = p },
        };
        o.* = .{ .name = f.name, .type = t, .not_null = !f.nullable };
    }
    return .{ .ok = out };
}

fn unsupported(path: []const u8, name: []const u8) TypeResult(SqlType) {
    return .{ .problem = .{ .kind = .unsupported, .path = path, .type_name = name } };
}

fn sqlType(a: Allocator, lists: *types.ListTypes, f: arrow.Field, path: []const u8, options: Options) Allocator.Error!TypeResult(SqlType) {
    const t: SqlType = switch (f.type) {
        .null => if (options.null_type) .null else return unsupported(path, "Null"),
        .bool => .boolean,
        .int => |it| if (it.signed) switch (it.bits) {
            8 => .tinyint,
            16 => .smallint,
            32 => .integer,
            else => .bigint,
        } else switch (it.bits) {
            8 => .smallint,
            16 => .integer,
            32 => .bigint,
            else => .{ .decimal = .{ .precision = 20, .scale = 0 } },
        },
        .float => |p| switch (p) {
            .half => return unsupported(path, "Float16"),
            .single => .real,
            .double => .double,
        },
        .decimal => |d| if (d.precision < 1 or d.precision > types.sql_type.max_decimal_precision or d.scale < 0 or d.scale > d.precision)
            return unsupported(path, "Decimal128 of this precision and scale")
        else
            .{ .decimal = .{ .precision = @intCast(d.precision), .scale = @intCast(d.scale) } },
        .utf8, .large_utf8 => .varchar,
        .binary, .large_binary => .bytea,
        .fixed_binary => |n| if (n < 0) return malformedType(path) else if (n == 16 and isUuid(f)) .uuid else .bytea,
        .date_day => .date,
        .time => .time,
        .timestamp => |ts| if (ts.zone != null) .timestamptz else .timestamp,
        .interval_month_day_nano => .interval,
        .list, .large_list => blk: {
            const e = switch (try sqlType(a, lists, f.children[0], try std.fmt.allocPrint(a, "{s}[]", .{path}), options)) {
                .ok => |e| e,
                .problem => |p| return .{ .problem = p },
            };
            break :blk try lists.of(e);
        },
        .fixed_list => |n| blk: {
            if (n < 1 or n > types.sql_type.max_array_size) return unsupported(path, "FixedSizeList of this size (an array has 1 to 100000 elements)");
            const e = switch (try sqlType(a, lists, f.children[0], try std.fmt.allocPrint(a, "{s}[]", .{path}), options)) {
                .ok => |e| e,
                .problem => |p| return .{ .problem = p },
            };
            break :blk try lists.arrayOf(e, @intCast(n));
        },
        .struct_ => blk: {
            if (f.children.len == 0) return unsupported(path, "Struct without fields");
            const fields = try a.alloc(types.sql_type.StructType.Field, f.children.len);
            for (fields, f.children) |*o, c| {
                const child_path = try std.fmt.allocPrint(a, "{s}.{s}", .{ path, c.name });
                if (c.name.len == 0) return unsupported(child_path, "Struct with a field without a name");
                o.* = .{ .name = c.name, .type = switch (try sqlType(a, lists, c, child_path, options)) {
                    .ok => |ct| ct,
                    .problem => |p| return .{ .problem = p },
                } };
            }
            break :blk try lists.structOf(fields);
        },
        .map => blk: {
            const entries = f.children[0];
            if (entries.type != .struct_ or entries.children.len != 2) return malformedType(path);
            const key = switch (try sqlType(a, lists, entries.children[0], try std.fmt.allocPrint(a, "{s}.key", .{path}), options)) {
                .ok => |k| k,
                .problem => |p| return .{ .problem = p },
            };
            const value = switch (try sqlType(a, lists, entries.children[1], try std.fmt.allocPrint(a, "{s}.value", .{path}), options)) {
                .ok => |v| v,
                .problem => |p| return .{ .problem = p },
            };
            break :blk try lists.mapOf(key, value);
        },
        .dense_union => return unsupported(path, "Union"),
    };
    return .{ .ok = t };
}

fn malformedType(path: []const u8) TypeResult(SqlType) {
    return .{ .problem = .{ .kind = .malformed, .path = path } };
}

fn isUuid(f: arrow.Field) bool {
    const name = f.metaValue("ARROW:extension:name") orelse return false;
    return std.mem.eql(u8, name, "arrow.uuid");
}

/// One array with what reading it needs; a tree for nested types. `get`
/// reads row `row` of `array` (an index into its own buffers).
const Node = struct {
    field: arrow.Field,
    type: SqlType,
    array: arrow.Array,
    children: []Node = &.{},

    fn valid(n: *const Node, row: usize) bool {
        return arrow.isValid(n.array, row);
    }

    fn data(n: *const Node) []const u8 {
        return n.array.buffers[1];
    }

    fn get(ctx: *const anyopaque, row: u32) Value {
        const n: *const Node = @ptrCast(@alignCast(ctx));
        return n.value(row);
    }

    fn value(n: *const Node, row: u32) Value {
        if (!n.valid(row)) return .null;
        return switch (n.field.type) {
            .null, .dense_union => .null,
            .bool => .{ .boolean = n.data()[row / 8] & (@as(u8, 1) << @intCast(row % 8)) != 0 },
            .int => |it| switch (it.bits) {
                8 => .{ .int = if (it.signed) at(i8, n.data(), row) else at(u8, n.data(), row) },
                16 => .{ .int = if (it.signed) at(i16, n.data(), row) else at(u16, n.data(), row) },
                32 => .{ .int = if (it.signed) at(i32, n.data(), row) else at(u32, n.data(), row) },
                else => if (it.signed) .{ .int = at(i64, n.data(), row) } else .{ .decimal = at(u64, n.data(), row) },
            },
            .float => |p| .{ .double = if (p == .single) at(f32, n.data(), row) else at(f64, n.data(), row) },
            .decimal => .{ .decimal = at(i128, n.data(), row) },
            .utf8, .binary, .large_utf8, .large_binary => blk: {
                const r = n.range(row);
                break :blk .{ .varchar = n.array.buffers[2][r.start..r.end] };
            },
            .fixed_binary => |w| blk: {
                const width: usize = @intCast(w);
                const bytes = n.data()[row * width ..][0..width];
                if (n.type == .uuid) break :blk .{ .decimal = types.uuid.fromBytes(bytes[0..16]) };
                break :blk .{ .varchar = bytes };
            },
            .date_day => .{ .int = at(i32, n.data(), row) },
            .time => |unit| .{ .int = micros(switch (unit) {
                .second, .millisecond => at(i32, n.data(), row),
                .microsecond, .nanosecond => at(i64, n.data(), row),
            }, unit) orelse 0 },
            .timestamp => |ts| .{ .int = micros(at(i64, n.data(), row), ts.unit) orelse 0 },
            .interval_month_day_nano => blk: {
                const e = n.data()[@as(usize, row) * 16 ..][0..16];
                const nanos = std.mem.readInt(i64, e[8..16], .little);
                break :blk .{ .interval = .{
                    .months = std.mem.readInt(i32, e[0..4], .little),
                    .days = std.mem.readInt(i32, e[4..8], .little),
                    .micros = @intCast(@divFloor(@as(i128, nanos) + 500, 1000)),
                } };
            },
            .list, .large_list, .map => blk: {
                const r = n.range(row);
                break :blk .{ .list = .{ .ctx = &n.children[0], .get = get, .offset = @intCast(r.start), .len = @intCast(r.end - r.start) } };
            },
            .fixed_list => |size| .{ .list = .{ .ctx = &n.children[0], .get = get, .offset = row * @as(u32, @intCast(size)), .len = @intCast(size) } },
            .struct_ => .{ .@"struct" = .{ .ctx = n, .get = structField, .row = row } },
        };
    }

    fn structField(ctx: *const anyopaque, i: u32, row: u32) Value {
        const n: *const Node = @ptrCast(@alignCast(ctx));
        return n.children[i].value(row);
    }

    /// Whether offsets are 64-bit.
    fn large(n: *const Node) bool {
        return switch (n.field.type) {
            .large_utf8, .large_binary, .large_list => true,
            else => false,
        };
    }

    fn offset(n: *const Node, i: usize) i64 {
        return if (n.large()) at(i64, n.data(), i) else at(i32, n.data(), i);
    }

    const Range = struct { start: usize, end: usize };

    fn range(n: *const Node, row: usize) Range {
        return .{ .start = @intCast(n.offset(row)), .end = @intCast(n.offset(row + 1)) };
    }

    const checkOffsets = checkOffsetsImpl;
    const checkKeys = checkKeysImpl;
};

/// Element `i` of a buffer of little-endian `T`s (checked before).
fn at(comptime T: type, bytes: []const u8, i: usize) T {
    const size = @sizeOf(T);
    const b = bytes[i * size ..][0..size];
    return switch (@typeInfo(T)) {
        .float => @bitCast(std.mem.readInt(@Int(.unsigned, @bitSizeOf(T)), b, .little)),
        else => std.mem.readInt(T, b, .little),
    };
}

/// A time or timestamp of `unit` in microseconds; nanoseconds rounded half
/// up. Null when it does not fit.
fn micros(raw: i64, unit: arrow.TimeUnit) ?i64 {
    const v: i128 = switch (unit) {
        .second => @as(i128, raw) * 1_000_000,
        .millisecond => @as(i128, raw) * 1000,
        .microsecond => raw,
        .nanosecond => @divFloor(@as(i128, raw) + 500, 1000),
    };
    return std.math.cast(i64, v);
}

const CheckError = error{ Malformed, OutOfRange, NullKey, RepeatedKey };

/// Checks `n`'s array for `len` rows and everything below it.
fn check(n: *const Node, len: usize) CheckError!void {
    const a = n.array;
    if (a.length < len or a.length > std.math.maxInt(u32)) return error.Malformed;
    if (a.buffers.len != n.field.type.bufferCount()) return error.Malformed;
    // A `Null` array has no buffers: every row is NULL.
    if (a.null_count > 0 and n.field.type != .null) {
        if (a.buffers.len == 0 or a.buffers[0].len < (a.length + 7) / 8) return error.Malformed;
    }
    const length = a.length;
    switch (n.field.type) {
        // Only a column `columns` typed `NULL` (`Options.null_type`).
        .null => if (n.type != .null) return error.Malformed,
        .dense_union => return error.Malformed,
        .bool => try need(a.buffers[1], (length + 7) / 8),
        .int => |it| try need(a.buffers[1], length * (it.bits / 8)),
        .float => |p| try need(a.buffers[1], length * @as(usize, if (p == .single) 4 else if (p == .double) 8 else 2)),
        .decimal => {
            try need(a.buffers[1], length * 16);
            const limit = types.decimal.pow10(@intCast(n.type.decimal.precision));
            for (0..length) |i| if (n.valid(i)) {
                const v = at(i128, a.buffers[1], i);
                if (v >= limit or v <= -limit) return error.OutOfRange;
            };
        },
        .utf8, .binary, .large_utf8, .large_binary => {
            try n.checkOffsets(length, a.buffers[2].len);
            if (n.field.type == .utf8 or n.field.type == .large_utf8) {
                for (0..length) |i| if (n.valid(i)) {
                    const r = n.range(i);
                    if (!std.unicode.utf8ValidateSlice(a.buffers[2][r.start..r.end])) return error.OutOfRange;
                };
            }
        },
        .fixed_binary => |w| try need(a.buffers[1], std.math.mul(usize, length, @intCast(w)) catch return error.Malformed),
        .date_day => {
            try need(a.buffers[1], length * 4);
            for (0..length) |i| if (n.valid(i)) {
                if (!datetime.dateInRange(at(i32, a.buffers[1], i))) return error.OutOfRange;
            };
        },
        .time => |unit| {
            const wide = unit == .microsecond or unit == .nanosecond;
            try need(a.buffers[1], length * @as(usize, if (wide) 8 else 4));
            for (0..length) |i| if (n.valid(i)) {
                const raw: i64 = if (wide) at(i64, a.buffers[1], i) else at(i32, a.buffers[1], i);
                const m = micros(raw, unit) orelse return error.OutOfRange;
                if (m < 0 or m > datetime.max_time) return error.OutOfRange;
            };
        },
        .timestamp => |ts| {
            try need(a.buffers[1], length * 8);
            for (0..length) |i| if (n.valid(i)) {
                const m = micros(at(i64, a.buffers[1], i), ts.unit) orelse return error.OutOfRange;
                if (m < datetime.min_timestamp or m > datetime.max_timestamp) return error.OutOfRange;
            };
        },
        .interval_month_day_nano => try need(a.buffers[1], length * 16),
        .list, .large_list, .map => {
            if (n.children.len != 1) return error.Malformed;
            const child = &n.children[0];
            try n.checkOffsets(length, child.array.length);
            const last: usize = @intCast(n.offset(length));
            try check(child, last);
            if (n.field.type == .map) try n.checkKeys(length);
        },
        .fixed_list => |size| {
            if (n.children.len != 1) return error.Malformed;
            try check(&n.children[0], std.math.mul(usize, length, @intCast(size)) catch return error.Malformed);
        },
        .struct_ => {
            if (n.children.len != n.field.children.len) return error.Malformed;
            for (n.children) |*c| try check(c, length);
        },
    }
}

fn need(buffer: []const u8, bytes: usize) CheckError!void {
    if (buffer.len < bytes) return error.Malformed;
}

/// Offsets that start at 0 or more, never decrease and end within `limit`.
fn checkOffsetsImpl(n: *const Node, length: usize, limit: usize) CheckError!void {
    const width: usize = if (n.large()) 8 else 4;
    try need(n.data(), (std.math.add(usize, length, 1) catch return error.Malformed) * width);
    var prev = n.offset(0);
    if (prev < 0) return error.Malformed;
    for (1..length + 1) |i| {
        const o = n.offset(i);
        if (o < prev) return error.Malformed;
        prev = o;
    }
    if (prev > limit or prev > std.math.maxInt(u32)) return error.Malformed;
}

/// No valid map row with a NULL key or a key twice.
fn checkKeysImpl(n: *const Node, length: usize) CheckError!void {
    const entries = &n.children[0];
    if (entries.children.len != 2) return error.Malformed;
    const keys = &entries.children[0];
    for (0..length) |row| if (n.valid(row)) {
        const r = n.range(row);
        for (r.start..r.end) |i| {
            const k = keys.value(@intCast(i));
            if (k == .null) return error.NullKey;
            for (r.start..i) |j| {
                if (types.value.order(keys.type, keys.value(@intCast(j)), k) == .eq) return error.RepeatedKey;
            }
        }
    };
}

/// The batches as readers over `fields`, every array checked first. The
/// readers point into `batches` and `a`.
pub fn readers(a: Allocator, fields: []const arrow.Field, cols: []const Ingest.Column, batches: []const arrow.RecordBatch) Allocator.Error!TypeResult([]Ingest.Batch) {
    const out = try a.alloc(Ingest.Batch, batches.len);
    for (out, batches) |*o, b| {
        if (b.columns.len != fields.len or b.length > std.math.maxInt(u32)) return .{ .problem = .{ .kind = .malformed, .path = "" } };
        const rs = try a.alloc(Ingest.Reader, fields.len);
        for (rs, fields, cols, b.columns) |*r, f, c, arr| {
            const node = try a.create(Node);
            node.* = try buildNode(a, f, c.type, arr);
            check(node, b.length) catch |err| return .{ .problem = .{ .path = f.name, .kind = switch (err) {
                error.Malformed => .malformed,
                error.OutOfRange => .range,
                error.NullKey => .null_key,
                error.RepeatedKey => .repeated_key,
            } } };
            r.* = .{ .ctx = node, .get = Node.get };
        }
        o.* = .{ .len = @intCast(b.length), .columns = rs };
    }
    return .{ .ok = out };
}

/// The node tree of an array; children that do not match the field's are
/// left out, which `check` refuses.
fn buildNode(a: Allocator, f: arrow.Field, t: SqlType, arr: arrow.Array) Allocator.Error!Node {
    var n: Node = .{ .field = f, .type = t, .array = arr };
    if (arr.children.len != f.children.len) return n;
    switch (f.type) {
        .list, .large_list, .fixed_list => if (f.children.len == 1) {
            const kids = try a.alloc(Node, 1);
            kids[0] = try buildNode(a, f.children[0], t.elementType(), arr.children[0]);
            n.children = kids;
        },
        .map => if (f.children.len == 1 and f.children[0].children.len == 2 and arr.children[0].children.len == 2) {
            const kids = try a.alloc(Node, 1);
            kids[0] = try buildNode(a, f.children[0], t.map.entry, arr.children[0]);
            n.children = kids;
        },
        .struct_ => {
            const kids = try a.alloc(Node, f.children.len);
            for (kids, f.children, arr.children, t.@"struct".fields) |*k, cf, ca, st| k.* = try buildNode(a, cf, st.type, ca);
            n.children = kids;
        },
        else => {},
    }
    return n;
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

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    lists: types.ListTypes,

    fn init() Fixture {
        return .{ .arena = .init(testing.allocator), .lists = .init(testing.allocator, testing.io) };
    }

    fn deinit(f: *Fixture) void {
        f.lists.deinit();
        f.arena.deinit();
    }

    /// The values of one column of one batch, or the problem.
    fn read(f: *Fixture, field: arrow.Field, arr: arrow.Array) !TypeResult([]Value) {
        const a = f.arena.allocator();
        const fields = try a.dupe(arrow.Field, &.{field});
        const cols = switch (try columns(a, &f.lists, fields, .{})) {
            .ok => |c| c,
            .problem => |p| return .{ .problem = p },
        };
        const batch: arrow.RecordBatch = .{ .length = arr.length, .columns = try a.dupe(arrow.Array, &.{arr}) };
        const bs = switch (try readers(a, fields, cols, &.{batch})) {
            .ok => |b| b,
            .problem => |p| return .{ .problem = p },
        };
        const out = try a.alloc(Value, arr.length);
        for (out, 0..) |*o, i| o.* = bs[0].columns[0].get(bs[0].columns[0].ctx, @intCast(i));
        return .{ .ok = out };
    }

    fn typeOf(f: *Fixture, field: arrow.Field) ![]const u8 {
        const a = f.arena.allocator();
        const cols = (try columns(a, &f.lists, &.{field}, .{})).ok;
        return std.fmt.allocPrint(a, "{f}", .{cols[0].type});
    }
};

const i64_type: arrow.Type = .{ .int = .{ .bits = 64, .signed = true } };
const i32_type: arrow.Type = .{ .int = .{ .bits = 32, .signed = true } };

test "the SQL type of every Arrow type" {
    var f: Fixture = .init();
    defer f.deinit();
    const cases = [_]struct { arrow.Type, []const u8 }{
        .{ .bool, "BOOLEAN" },
        .{ .{ .int = .{ .bits = 8, .signed = true } }, "TINYINT" },
        .{ .{ .int = .{ .bits = 8, .signed = false } }, "SMALLINT" },
        .{ .{ .int = .{ .bits = 32, .signed = false } }, "BIGINT" },
        .{ .{ .int = .{ .bits = 64, .signed = false } }, "DECIMAL(20,0)" },
        .{ .{ .float = .single }, "REAL" },
        .{ .{ .decimal = .{ .precision = 5, .scale = 2 } }, "DECIMAL(5,2)" },
        .{ .large_utf8, "VARCHAR" },
        .{ .large_binary, "BYTEA" },
        .{ .{ .fixed_binary = 3 }, "BYTEA" },
        .{ .date_day, "DATE" },
        .{ .{ .time = .nanosecond }, "TIME" },
        .{ .{ .timestamp = .{ .unit = .second, .zone = "Europe/Berlin" } }, "TIMESTAMP WITH TIME ZONE" },
        .{ .interval_month_day_nano, "INTERVAL" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], try f.typeOf(.{ .name = "x", .type = c[0] }));
    const item = [_]arrow.Field{.{ .name = "item", .type = .utf8 }};
    try testing.expectEqualStrings("VARCHAR[]", try f.typeOf(.{ .name = "x", .type = .large_list, .children = &item }));
    try testing.expectEqualStrings("VARCHAR[4]", try f.typeOf(.{ .name = "x", .type = .{ .fixed_list = 4 }, .children = &item }));
    const members = [_]arrow.Field{ .{ .name = "a b", .type = i64_type }, .{ .name = "c", .type = .list, .children = &item } };
    try testing.expectEqualStrings("STRUCT(\"a b\" BIGINT, c VARCHAR[])", try f.typeOf(.{ .name = "x", .type = .struct_, .children = &members }));
    const kv = [_]arrow.Field{ .{ .name = "key", .nullable = false, .type = .utf8 }, .{ .name = "value", .type = i32_type } };
    const entries = [_]arrow.Field{.{ .name = "entries", .nullable = false, .type = .struct_, .children = &kv }};
    try testing.expectEqualStrings("MAP(VARCHAR, INTEGER)", try f.typeOf(.{ .name = "x", .type = .{ .map = .{} }, .children = &entries }));
    // Unsupported, named by their path.
    const half = [_]arrow.Field{.{ .name = "h", .type = .{ .float = .half } }};
    const p = (try columns(f.arena.allocator(), &f.lists, &.{.{ .name = "s", .type = .struct_, .children = &half }}, .{})).problem;
    try testing.expectEqual(Problem.Kind.unsupported, p.kind);
    try testing.expectEqualStrings("s.h", p.path);
    try testing.expectEqual(Problem.Kind.unsupported, (try columns(f.arena.allocator(), &f.lists, &.{.{ .name = "n", .type = .null }}, .{})).problem.kind);
    try testing.expectEqual(Problem.Kind.unsupported, (try columns(f.arena.allocator(), &f.lists, &.{.{ .name = "z", .type = .{ .fixed_list = 0 }, .children = &item }}, .{})).problem.kind);
}

test "the Null type is NULL only when asked for (design D3 of cli-client-mode)" {
    var f: Fixture = .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fields = [_]arrow.Field{.{ .name = "n", .type = .null }};
    try testing.expectEqual(Problem.Kind.unsupported, (try columns(a, &f.lists, &fields, .{})).problem.kind);
    const cols = (try columns(a, &f.lists, &fields, .{ .null_type = true })).ok;
    try testing.expect(cols[0].type == .null);
    // A Null array has no buffers; every row reads as NULL.
    const arr: arrow.Array = .{ .length = 3, .null_count = 3, .buffers = &.{} };
    var arrs = [_]arrow.Array{arr};
    const batch: arrow.RecordBatch = .{ .length = 3, .columns = &arrs };
    const bs = (try readers(a, &fields, cols, &.{batch})).ok;
    for (0..3) |i| try testing.expect(bs[0].columns[0].get(bs[0].columns[0].ctx, @intCast(i)) == .null);
    // A list of NULLs (`SELECT [NULL]`).
    const item = [_]arrow.Field{.{ .name = "item", .type = .null }};
    const list_fields = [_]arrow.Field{.{ .name = "l", .type = .list, .children = &item }};
    const list_cols = (try columns(a, &f.lists, &list_fields, .{ .null_type = true })).ok;
    try testing.expectEqualStrings("NULL[]", try std.fmt.allocPrint(a, "{f}", .{list_cols[0].type}));
    const offsets = le(i32, &.{ 0, 2 });
    const child: arrow.Array = .{ .length = 2, .null_count = 2, .buffers = &.{} };
    var kids = [_]arrow.Array{child};
    const list: arrow.Array = .{ .length = 1, .buffers = &.{ &.{}, &offsets }, .children = &kids };
    var lists = [_]arrow.Array{list};
    const lb = (try readers(a, &list_fields, list_cols, &.{.{ .length = 1, .columns = &lists }})).ok;
    const v = lb[0].columns[0].get(lb[0].columns[0].ctx, 0);
    try testing.expectEqual(@as(u32, 2), v.list.len);
    try testing.expect(v.list.element(1) == .null);
    // A Null array under a column of another type is malformed.
    const int_cols = (try columns(a, &f.lists, &.{.{ .name = "x", .type = i64_type }}, .{})).ok;
    try testing.expectEqual(Problem.Kind.malformed, (try readers(a, &fields, int_cols, &.{batch})).problem.kind);
}

test "values of scalar, list, struct and map arrays" {
    var f: Fixture = .init();
    defer f.deinit();
    const ints = le(i64, &.{ 7, -2 });
    const v = (try f.read(.{ .name = "x", .type = i64_type }, .{ .length = 2, .null_count = 1, .buffers = &.{ &.{0b01}, &ints } })).ok;
    try testing.expectEqual(@as(i64, 7), v[0].int);
    try testing.expect(v[1] == .null);

    const u64s = le(u64, &.{std.math.maxInt(u64)});
    try testing.expectEqual(@as(i128, std.math.maxInt(u64)), (try f.read(.{ .name = "x", .type = .{ .int = .{ .bits = 64, .signed = false } } }, .{ .length = 1, .buffers = &.{ "", &u64s } })).ok[0].decimal);

    const large_offsets = le(i64, &.{ 0, 2, 4 });
    const s = (try f.read(.{ .name = "x", .type = .large_utf8 }, .{ .length = 2, .buffers = &.{ "", &large_offsets, "abé" } })).ok;
    try testing.expectEqualStrings("é", s[1].varchar);

    // [[1, 2], []] as List(Int64).
    const offsets = le(i32, &.{ 0, 2, 2 });
    const item = [_]arrow.Field{.{ .name = "item", .type = i64_type }};
    const elems = le(i64, &.{ 1, 2 });
    const l = (try f.read(.{ .name = "x", .type = .list, .children = &item }, .{ .length = 2, .buffers = &.{ "", &offsets }, .children = &.{.{ .length = 2, .buffers = &.{ "", &elems } }} })).ok;
    try testing.expectEqual(@as(u32, 2), l[0].list.len);
    try testing.expectEqual(@as(i64, 2), l[0].list.element(1).int);
    try testing.expectEqual(@as(u32, 0), l[1].list.len);

    // {a: 5} as Struct(a Int64).
    const five = le(i64, &.{5});
    const members = [_]arrow.Field{.{ .name = "a", .type = i64_type }};
    const st = (try f.read(.{ .name = "x", .type = .struct_, .children = &members }, .{ .length = 1, .buffers = &.{""}, .children = &.{.{ .length = 1, .buffers = &.{ "", &five } }} })).ok;
    try testing.expectEqual(@as(i64, 5), st[0].@"struct".field(0).int);

    // {'k': 1, 'k': 2} as Map(Utf8, Int32): a repeated key.
    const kv = [_]arrow.Field{ .{ .name = "key", .nullable = false, .type = .utf8 }, .{ .name = "value", .type = i32_type } };
    const entries = [_]arrow.Field{.{ .name = "entries", .nullable = false, .type = .struct_, .children = &kv }};
    const map_field: arrow.Field = .{ .name = "m", .type = .{ .map = .{} }, .children = &entries };
    const key_offsets = le(i32, &.{ 0, 1, 2 });
    const map_values = le(i32, &.{ 1, 2 });
    const map_offsets = le(i32, &.{ 0, 2 });
    const repeated = try f.read(map_field, .{ .length = 1, .buffers = &.{ "", &map_offsets }, .children = &.{.{ .length = 2, .buffers = &.{""}, .children = &.{ .{ .length = 2, .buffers = &.{ "", &key_offsets, "kk" } }, .{ .length = 2, .buffers = &.{ "", &map_values } } } }} });
    try testing.expectEqual(Problem.Kind.repeated_key, repeated.problem.kind);
    const distinct = (try f.read(map_field, .{ .length = 1, .buffers = &.{ "", &map_offsets }, .children = &.{.{ .length = 2, .buffers = &.{""}, .children = &.{ .{ .length = 2, .buffers = &.{ "", &key_offsets, "kj" } }, .{ .length = 2, .buffers = &.{ "", &map_values } } } }} })).ok;
    try testing.expectEqual(@as(u32, 2), distinct[0].list.len);
    try testing.expectEqual(@as(i64, 2), distinct[0].list.element(1).@"struct".field(1).int);
}

test "malformed buffers and values out of range are refused" {
    var f: Fixture = .init();
    defer f.deinit();
    const short = le(i64, &.{7});
    try testing.expectEqual(Problem.Kind.malformed, (try f.read(.{ .name = "x", .type = i64_type }, .{ .length = 2, .buffers = &.{ "", &short } })).problem.kind);
    // Nulls without a validity buffer.
    try testing.expectEqual(Problem.Kind.malformed, (try f.read(.{ .name = "x", .type = i64_type }, .{ .length = 1, .null_count = 1, .buffers = &.{ "", &short } })).problem.kind);
    // Decreasing offsets, and offsets past the data.
    try testing.expectEqual(Problem.Kind.malformed, (try f.read(.{ .name = "x", .type = .utf8 }, .{ .length = 2, .buffers = &.{ "", &le(i32, &.{ 0, 2, 1 }), "ab" } })).problem.kind);
    try testing.expectEqual(Problem.Kind.malformed, (try f.read(.{ .name = "x", .type = .utf8 }, .{ .length = 1, .buffers = &.{ "", &le(i32, &.{ 0, 9 }), "ab" } })).problem.kind);
    // A list whose last offset passes its child.
    const item = [_]arrow.Field{.{ .name = "item", .type = i64_type }};
    try testing.expectEqual(Problem.Kind.malformed, (try f.read(.{ .name = "x", .type = .list, .children = &item }, .{ .length = 1, .buffers = &.{ "", &le(i32, &.{ 0, 3 }) }, .children = &.{.{ .length = 1, .buffers = &.{ "", &short } }} })).problem.kind);
    // Invalid UTF-8, a decimal beyond its precision, a date after 9999.
    try testing.expectEqual(Problem.Kind.range, (try f.read(.{ .name = "x", .type = .utf8 }, .{ .length = 1, .buffers = &.{ "", &le(i32, &.{ 0, 1 }), "\xff" } })).problem.kind);
    try testing.expectEqual(Problem.Kind.range, (try f.read(.{ .name = "x", .type = .{ .decimal = .{ .precision = 3, .scale = 0 } } }, .{ .length = 1, .buffers = &.{ "", &le(i128, &.{12345}) } })).problem.kind);
    try testing.expectEqual(Problem.Kind.range, (try f.read(.{ .name = "x", .type = .date_day }, .{ .length = 1, .buffers = &.{ "", &le(i32, &.{3_000_000}) } })).problem.kind);
}

fn fuzzBatch(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    var f: Fixture = .init();
    defer f.deinit();
    const item = [_]arrow.Field{.{ .name = "item", .type = .utf8 }};
    const fields = [_]arrow.Field{
        .{ .name = "s", .type = .utf8 },
        .{ .name = "l", .type = .list, .children = &item },
        .{ .name = "d", .type = .{ .decimal = .{ .precision = 5, .scale = 1 } } },
    };
    const length: usize = if (bytes.len > 0) bytes[0] % 8 else 0;
    const third = bytes.len / 3;
    const columns_in = [_]arrow.Array{
        .{ .length = length, .null_count = length / 3, .buffers = &.{ bytes[0..@min(bytes.len, 1)], bytes[0..third], bytes[third..] } },
        .{ .length = length, .buffers = &.{ "", bytes[third..] }, .children = &.{.{ .length = length * 2, .buffers = &.{ "", bytes[0..third], bytes } }} },
        .{ .length = length, .buffers = &.{ "", bytes } },
    };
    const a = f.arena.allocator();
    const cols = (try columns(a, &f.lists, &fields, .{})).ok;
    const batch: arrow.RecordBatch = .{ .length = length, .columns = try a.dupe(arrow.Array, &columns_in) };
    switch (try readers(a, &fields, cols, &.{batch})) {
        .problem => {},
        .ok => |bs| for (bs[0].columns) |r| {
            for (0..length) |i| {
                const v = r.get(r.ctx, @intCast(i));
                if (v == .list) for (0..v.list.len) |k| {
                    _ = v.list.element(@intCast(k));
                };
            }
        },
    }
}

test "fuzz: ingest arrays" {
    try testing.fuzz({}, fuzzBatch, .{ .corpus = &.{
        "\x02\x00\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00ab",
        "\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
    } });
}
