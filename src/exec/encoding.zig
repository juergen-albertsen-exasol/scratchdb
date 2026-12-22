//! The bytes of the write-ahead log's records (design D6 of
//! data-directory) and of the sort's spilled runs (design D4 of
//! sort-spills): integers little-endian, strings as a `u32` length and
//! the bytes, types as a tag byte and their parameters, and rows as chunks
//! of at most `batch_size` rows, column by column. `storage` imports it
//! from here; a change to it is a change of the log's format.
//!
//! A chunk is a `u32` row count, then per column the validity bitmap
//! (`ceil(n/64)` `u64` words), then the values: fixed-width values as
//! their bytes (a `memcpy` on little-endian hosts, which every release
//! target is), strings as `n` lengths and then the bytes back to back,
//! intervals field by field, lists as `n` sizes (0 for NULL) and then the
//! child column over all elements, structs as one column per field over
//! the same rows (design D7 of structs). NULL rows carry a value of no
//! meaning.
//!
//! `Encoder` writes through a `std.Io.Writer` and keeps the CRC-32 (unless
//! `checksum` is off, as for runs, which the process that wrote them reads
//! back within the statement) and length of what it wrote. `Decoder` reads through a `std.Io.Reader`
//! within a payload of known length: a length beyond it, an unknown tag or
//! a value out of range is `error.Damaged`, never a panic, and nothing is
//! allocated in proportion to a count the bytes declare without that
//! count first being checked against the bytes that remain.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const SqlType = types.SqlType;
const Vector = vector.Vector;
const StringView = types.StringView;

comptime {
    // Fixed-width values are copied as their in-memory bytes.
    if (builtin.cpu.arch.endian() != .little) @compileError("the write-ahead log assumes a little-endian host");
}

/// Nested list types deeper than this are refused when decoding (the
/// engine makes none so deep; a damaged log must not exhaust the stack).
pub const max_list_depth = 32;

pub const Encoder = struct {
    w: *std.Io.Writer,
    crc: std.hash.Crc32 = .init(),
    /// Whether `crc` is kept.
    checksum: bool = true,
    /// Bytes written.
    len: u64 = 0,

    pub const Error = error{
        WriteFailed,
        OutOfMemory,
        /// A type added at runtime: not stored until extensions add types (`roadmap/extensions.md`).
        AddedType,
        /// A constant vector, which tables never hold.
        ConstantVector,
    };

    pub fn bytes(e: *Encoder, b: []const u8) Error!void {
        try e.w.writeAll(b);
        if (e.checksum) e.crc.update(b);
        e.len += b.len;
    }

    pub fn int(e: *Encoder, comptime T: type, v: T) Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try e.bytes(&buf);
    }

    pub fn string(e: *Encoder, s: []const u8) Error!void {
        try e.int(u32, @intCast(s.len));
        try e.bytes(s);
    }

    pub fn sqlType(e: *Encoder, t: SqlType) Error!void {
        try e.int(u8, @backingInt(tagOf(t) orelse return error.AddedType));
        switch (t) {
            .decimal => |dec| {
                try e.int(u8, dec.precision);
                try e.int(u8, dec.scale);
            },
            .list => |elem| try e.sqlType(elem.*),
            .map => |m| {
                try e.sqlType(m.key);
                try e.sqlType(m.value);
            },
            .array => |x| {
                try e.sqlType(x.element);
                try e.int(u32, x.size);
            },
            .@"struct" => |st| {
                try e.int(u32, @intCast(st.fields.len));
                for (st.fields) |f| {
                    try e.string(f.name);
                    try e.sqlType(f.type);
                }
            },
            else => {},
        }
    }

    /// Rows `from .. from + n` of `columns` as one chunk. `scratch` holds
    /// the row lists of list children until the chunk is written.
    pub fn chunk(e: *Encoder, scratch: std.mem.Allocator, columns: []const Vector, from: u32, n: u32) Error!void {
        try e.int(u32, n);
        const rows = try scratch.alloc(u32, n);
        defer scratch.free(rows);
        for (rows, 0..) |*r, i| r.* = from + @as(u32, @intCast(i));
        for (columns) |*v| try e.column(scratch, v, rows);
    }

    /// The values of `v` at `rows` (ascending).
    fn column(e: *Encoder, scratch: std.mem.Allocator, v: *const Vector, rows: []const u32) Error!void {
        if (v.constant) return error.ConstantVector;
        const n = rows.len;
        var word: u64 = 0;
        for (rows, 0..) |r, i| {
            if (v.isValid(r)) word |= @as(u64, 1) << @intCast(i % 64);
            if (i % 64 == 63 or i == n - 1) {
                try e.int(u64, word);
                word = 0;
            }
        }
        const contiguous = n == 0 or rows[n - 1] - rows[0] == n - 1;
        switch (v.data) {
            .none => {},
            .string => |d| {
                for (rows) |r| try e.int(u32, if (v.isValid(r)) @intCast(d[r].slice().len) else 0);
                for (rows) |r| if (v.isValid(r)) try e.bytes(d[r].slice());
            },
            .interval => |d| for (rows) |r| {
                const iv = if (v.isValid(r)) d[r] else types.Interval{};
                try e.int(i32, iv.months);
                try e.int(i32, iv.days);
                try e.int(i64, iv.micros);
            },
            .@"struct" => |fields| for (fields) |*f| try e.column(scratch, f, rows),
            .list => |l| {
                var total: usize = 0;
                for (rows) |r| {
                    const size = if (v.isValid(r)) l.sizes[r] else 0;
                    try e.int(u32, size);
                    total += size;
                }
                const child_rows = try scratch.alloc(u32, total);
                defer scratch.free(child_rows);
                var k: usize = 0;
                for (rows) |r| {
                    if (!v.isValid(r)) continue;
                    for (0..l.sizes[r]) |j| {
                        child_rows[k] = l.offsets[r] + @as(u32, @intCast(j));
                        k += 1;
                    }
                }
                try e.column(scratch, &l.child.vector, child_rows);
            },
            inline else => |d| {
                if (contiguous) {
                    if (n > 0) try e.bytes(std.mem.sliceAsBytes(d[rows[0]..][0..n]));
                } else {
                    for (rows) |r| try e.bytes(std.mem.asBytes(&d[r]));
                }
            },
        }
    }
};

/// The tag byte of each core type; never renumber (a stored format).
pub const TypeTag = enum(u8) {
    null = 0,
    boolean = 1,
    tinyint = 2,
    smallint = 3,
    integer = 4,
    bigint = 5,
    real = 6,
    double = 7,
    decimal = 8,
    varchar = 9,
    bytea = 10,
    date = 11,
    time = 12,
    timestamp = 13,
    timestamptz = 14,
    interval = 15,
    uuid = 16,
    list = 17,
    @"struct" = 18,
    map = 19,
    array = 20,
};

fn tagOf(t: SqlType) ?TypeTag {
    return switch (t) {
        .added => null,
        inline else => |_, tag| @field(TypeTag, @tagName(tag)),
    };
}

pub const Decoder = struct {
    r: *std.Io.Reader,
    /// Bytes of the payload not read yet.
    remaining: u64,

    pub const Error = error{ Damaged, ReadFailed, OutOfMemory };

    /// Fills `buf` from the payload.
    pub fn read(d: *Decoder, buf: []u8) Error!void {
        if (buf.len > d.remaining) return error.Damaged;
        d.r.readSliceAll(buf) catch |err| return switch (err) {
            error.EndOfStream => error.Damaged,
            error.ReadFailed => error.ReadFailed,
        };
        d.remaining -= buf.len;
    }

    pub fn int(d: *Decoder, comptime T: type) Error!T {
        var buf: [@sizeOf(T)]u8 = undefined;
        try d.read(&buf);
        return std.mem.readInt(T, &buf, .little);
    }

    pub fn boolean(d: *Decoder) Error!bool {
        return switch (try d.int(u8)) {
            0 => false,
            1 => true,
            else => error.Damaged,
        };
    }

    /// A string, allocated in `a`.
    pub fn string(d: *Decoder, a: std.mem.Allocator) Error![]u8 {
        const len = try d.int(u32);
        if (len > d.remaining) return error.Damaged;
        const s = try a.alloc(u8, len);
        errdefer a.free(s);
        try d.read(s);
        return s;
    }

    /// A count of items that take at least `min_bytes` each: refused if
    /// the payload cannot hold them.
    pub fn count(d: *Decoder, comptime T: type, min_bytes: u64) Error!T {
        const n = try d.int(T);
        if (@as(u64, n) * min_bytes > d.remaining) return error.Damaged;
        return n;
    }

    /// A type; list types are interned in `lists`.
    pub fn sqlType(d: *Decoder, lists: *types.ListTypes) Error!SqlType {
        return d.sqlTypeAt(lists, 0);
    }

    fn sqlTypeAt(d: *Decoder, lists: *types.ListTypes, depth: usize) Error!SqlType {
        const tag = std.enums.fromInt(TypeTag, try d.int(u8)) orelse return error.Damaged;
        return switch (tag) {
            .decimal => blk: {
                const p = try d.int(u8);
                const s = try d.int(u8);
                if (p < 1 or p > types.sql_type.max_decimal_precision or s > p) return error.Damaged;
                break :blk .{ .decimal = .{ .precision = p, .scale = s } };
            },
            .list => blk: {
                if (depth >= max_list_depth) return error.Damaged;
                break :blk try lists.of(try d.sqlTypeAt(lists, depth + 1));
            },
            .@"struct" => blk: {
                if (depth >= max_list_depth) return error.Damaged;
                // A name's length and a type's tag at least.
                const n = try d.count(u32, 5);
                if (n == 0) return error.Damaged;
                const gpa = lists.gpa;
                const fields = try gpa.alloc(types.sql_type.StructType.Field, n);
                var done: usize = 0;
                defer {
                    for (fields[0..done]) |f| gpa.free(f.name);
                    gpa.free(fields);
                }
                for (fields) |*f| {
                    const name = try d.string(gpa);
                    f.* = .{ .name = name, .type = .null };
                    done += 1;
                    f.type = try d.sqlTypeAt(lists, depth + 1);
                }
                break :blk try lists.structOf(fields);
            },
            .map => blk: {
                if (depth >= max_list_depth) return error.Damaged;
                const key = try d.sqlTypeAt(lists, depth + 1);
                const value = try d.sqlTypeAt(lists, depth + 1);
                break :blk try lists.mapOf(key, value);
            },
            .array => blk: {
                if (depth >= max_list_depth) return error.Damaged;
                const element = try d.sqlTypeAt(lists, depth + 1);
                const size = try d.int(u32);
                if (size < 1 or size > types.sql_type.max_array_size) return error.Damaged;
                break :blk try lists.arrayOf(element, size);
            },
            inline else => |t| @unionInit(SqlType, @tagName(t), {}),
        };
    }

    /// A chunk of rows of `column_types`, into vectors allocated in `a`
    /// (which must outlive them; strings and list elements point into
    /// it). At most `max_rows` rows.
    pub fn chunk(d: *Decoder, a: std.mem.Allocator, column_types: []const SqlType, max_rows: u32) Error!vector.Batch {
        const n = try d.int(u32);
        if (n > max_rows) return error.Damaged;
        const columns = try a.alloc(Vector, column_types.len);
        for (columns, column_types) |*c, t| c.* = try d.column(a, t, n);
        return .{ .len = n, .columns = columns };
    }

    fn column(d: *Decoder, a: std.mem.Allocator, t: SqlType, n: u32) Error!Vector {
        const words = (@as(u64, n) + 63) / 64;
        // Every row takes at least its validity bit.
        if (words * 8 > d.remaining) return error.Damaged;
        var v = Vector.init(a, t, n) catch return error.OutOfMemory;
        try d.read(std.mem.sliceAsBytes(v.validity));
        // Bits beyond the last row are not rows.
        if (n % 64 != 0) v.validity[words - 1] &= (@as(u64, 1) << @intCast(n % 64)) - 1;
        switch (v.data) {
            .none => {},
            .string => |data| {
                const lengths = try a.alloc(u32, n);
                defer a.free(lengths);
                try d.read(std.mem.sliceAsBytes(lengths));
                for (data, lengths, 0..) |*sv, len, i| {
                    if (!v.isValid(@intCast(i))) {
                        if (len != 0) return error.Damaged;
                        sv.* = StringView.init("");
                        continue;
                    }
                    if (len > d.remaining) return error.Damaged;
                    const bytes = try a.alloc(u8, len);
                    try d.read(bytes);
                    sv.* = StringView.init(bytes);
                }
            },
            .interval => |data| for (data) |*iv| {
                iv.* = .{ .months = try d.int(i32), .days = try d.int(i32), .micros = try d.int(i64) };
            },
            .list => |l| {
                try d.read(std.mem.sliceAsBytes(l.sizes));
                var total: u64 = 0;
                for (l.offsets, l.sizes, 0..) |*offset, size, i| {
                    if (!v.isValid(@intCast(i)) and size != 0) return error.Damaged;
                    // An array holds exactly its size.
                    if (t == .array and v.isValid(@intCast(i)) and size != t.array.size) return error.Damaged;
                    // Offsets stay below 2^32.
                    if (total + size > std.math.maxInt(u32)) return error.Damaged;
                    offset.* = @intCast(total);
                    total += size;
                }
                const child = try d.column(a, t.elementType(), @intCast(total));
                l.child.* = .{ .vector = child, .used = @intCast(total) };
            },
            .@"struct" => |fields| for (fields, t.@"struct".fields) |*f, field| {
                f.* = try d.column(a, field.type, n);
            },
            inline else => |data| {
                const elem_bytes = @sizeOf(std.meta.Elem(@TypeOf(data)));
                if (@as(u64, n) * elem_bytes > d.remaining) return error.Damaged;
                try d.read(std.mem.sliceAsBytes(data));
            },
        }
        return v;
    }
};

// Tests ------------------------------------------------------------------

const testing = std.testing;
const batch_size = vector.batch_size;

/// The rows of `batch` as text, one line per row.
fn render(a: std.mem.Allocator, batch: vector.Batch) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..batch.len) |r| {
        for (batch.columns, 0..) |*c, i| {
            const v = c.get(@intCast(r));
            if (i > 0) try out.appendSlice(a, " | ");
            try out.appendSlice(a, if (v == .null) "NULL" else try types.value.toText(a, v, c.type, .utc));
        }
        try out.append(a, '\n');
    }
    return out.items;
}

fn sliceElement(ctx: *const anyopaque, i: u32) types.Value {
    const elements: *const []const types.Value = @ptrCast(@alignCast(ctx));
    return elements.*[i];
}

/// A list value of `elements`.
fn listValue(elements: *const []const types.Value) types.Value {
    return .{ .list = .{ .ctx = @ptrCast(elements), .get = sliceElement, .offset = 0, .len = @intCast(elements.len) } };
}

/// Encodes rows `from .. from + n` of `columns` and decodes them again.
fn roundTrip(a: std.mem.Allocator, lists: *types.ListTypes, columns: []const Vector, from: u32, n: u32) !vector.Batch {
    var out: std.Io.Writer.Allocating = .init(a);
    var e: Encoder = .{ .w = &out.writer };
    for (columns) |*c| try e.sqlType(c.type);
    try e.chunk(a, columns, from, n);
    try testing.expectEqual(out.written().len, e.len);
    try testing.expectEqual(std.hash.Crc32.hash(out.written()), e.crc.final());
    var in: std.Io.Reader = .fixed(out.written());
    var d: Decoder = .{ .r = &in, .remaining = out.written().len };
    const column_types = try a.alloc(SqlType, columns.len);
    for (column_types, columns) |*t, c| {
        t.* = try d.sqlType(lists);
        try testing.expect(t.eql(c.type));
    }
    const batch = try d.chunk(a, column_types, batch_size);
    try testing.expectEqual(0, d.remaining);
    return batch;
}

test "every type round-trips, NULLs and empty strings included" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lists: types.ListTypes = .init(testing.allocator, testing.io);
    defer lists.deinit();
    const int_list = try lists.of(.integer);
    const nested = try lists.of(int_list);
    const text_list = try lists.of(.varchar);
    const column_types = [_]SqlType{
        .boolean,                                         .tinyint,                                         .smallint, .integer, .bigint, .real,     .double,
        .{ .decimal = .{ .precision = 10, .scale = 2 } }, .{ .decimal = .{ .precision = 38, .scale = 3 } }, .varchar,  .bytea,   .date,   .time,     .timestamp,
        .timestamptz,                                     .interval,                                        .uuid,     int_list, nested,  text_list,
    };
    // Row 0: values; row 1: NULLs; row 2: empty strings and lists, a list
    // with NULL elements.
    const long = "a string longer than twelve bytes";
    const elems_a: []const types.Value = &.{ .{ .int = 1 }, .{ .int = 2 } };
    const elems_b: []const types.Value = &.{ .null, .{ .int = -5 } };
    const texts: []const types.Value = &.{ .{ .varchar = "x" }, .{ .varchar = long } };
    const none: []const types.Value = &.{};
    const values = [3][column_types.len]types.Value{
        .{ .{ .boolean = true }, .{ .int = -8 }, .{ .int = 300 }, .{ .int = 70000 }, .{ .int = 1 << 40 }, .{ .double = 1.5 }, .{ .double = 2.25 }, .{ .decimal = 12345 }, .{ .decimal = 12345678901234567890123 }, .{ .varchar = long }, .{ .varchar = "\x00\xff" }, .{ .int = 19782 }, .{ .int = 45296789000 }, .{ .int = 1709208000500000 }, .{ .int = 1709208000000000 }, .{ .interval = .{ .months = 1, .days = 2, .micros = 3000000 } }, .{ .decimal = 42 }, listValue(&elems_a), .null, listValue(&texts) },
        .{ .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null, .null },
        .{ .{ .boolean = false }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .double = 0 }, .{ .double = -0.5 }, .{ .decimal = 0 }, .{ .decimal = -1 }, .{ .varchar = "" }, .{ .varchar = "" }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .interval = .{} }, .{ .decimal = 0 }, listValue(&elems_b), .null, listValue(&none) },
    };
    var columns: [column_types.len]Vector = undefined;
    for (&columns, column_types, 0..) |*c, t, i| {
        c.* = try Vector.init(a, t, 3);
        for (values, 0..) |row, r| try c.set(a, @intCast(r), row[i]);
    }
    // Lists of lists: [[1, 2]] in row 0, [[], NULL] in row 2.
    var inner = try Vector.init(a, int_list, 2);
    try inner.set(a, 0, listValue(&elems_a));
    try inner.set(a, 1, listValue(&none));
    const outer_a: []const types.Value = &.{inner.get(0)};
    const outer_b: []const types.Value = &.{ inner.get(1), .null };
    try columns[18].set(a, 0, listValue(&outer_a));
    try columns[18].set(a, 2, listValue(&outer_b));
    const before = try render(a, .{ .len = 3, .columns = &columns });
    const batch = try roundTrip(a, &lists, &columns, 0, 3);
    try testing.expectEqualStrings(before, try render(a, batch));
    // A slice of the rows that does not start at row 0.
    const tail = try roundTrip(a, &lists, &columns, 1, 2);
    try testing.expectEqualStrings(before[std.mem.indexOfScalar(u8, before, '\n').? + 1 ..], try render(a, tail));
}

test "a chunk of batch_size rows and one of no rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lists: types.ListTypes = .init(testing.allocator, testing.io);
    defer lists.deinit();
    var ints = try Vector.init(a, .bigint, batch_size);
    var texts = try Vector.init(a, .varchar, batch_size);
    for (0..batch_size) |i| {
        const r: u32 = @intCast(i);
        try ints.set(a, r, if (i % 7 == 0) .null else .{ .int = @intCast(i) });
        try texts.set(a, r, .{ .varchar = try std.fmt.allocPrint(a, "row number {d}", .{i}) });
    }
    const columns = [_]Vector{ ints, texts };
    const full = try roundTrip(a, &lists, &columns, 0, batch_size);
    try testing.expectEqual(batch_size, full.len);
    try testing.expectEqualStrings(try render(a, .{ .len = batch_size, .columns = @constCast(&columns) }), try render(a, full));
    const empty = try roundTrip(a, &lists, &columns, 5, 0);
    try testing.expectEqual(0, empty.len);
}

test "damaged bytes are errors, never panics" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lists: types.ListTypes = .init(testing.allocator, testing.io);
    defer lists.deinit();
    const cases = [_][]const u8{
        // Unknown type tag; a decimal of precision 0; precision above 38.
        "\xee",
        "\x08\x00\x00",
        "\x08\x27\x00",
    };
    for (cases) |bytes| {
        var in: std.Io.Reader = .fixed(bytes);
        var d: Decoder = .{ .r = &in, .remaining = bytes.len };
        try testing.expectError(error.Damaged, d.sqlType(&lists));
    }
    // Lists nested too deeply.
    const deep = @as([max_list_depth + 1]u8, @splat(17)) ++ [_]u8{4};
    var in: std.Io.Reader = .fixed(&deep);
    var d: Decoder = .{ .r = &in, .remaining = deep.len };
    try testing.expectError(error.Damaged, d.sqlType(&lists));
    // A string or chunk longer than the payload; more rows than allowed.
    const chunks = [_]struct { bytes: []const u8, t: SqlType }{
        .{ .bytes = "\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\xff\xff\x00\x00", .t = .varchar },
        .{ .bytes = "\xff\xff\xff\x7f", .t = .integer },
        .{ .bytes = "\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00", .t = .integer },
        // A NULL row with a list size.
        .{ .bytes = "\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00", .t = try lists.of(.integer) },
    };
    for (chunks) |c| {
        var cin: std.Io.Reader = .fixed(c.bytes);
        var cd: Decoder = .{ .r = &cin, .remaining = c.bytes.len };
        try testing.expectError(error.Damaged, cd.chunk(a, &.{c.t}, batch_size));
    }
}
