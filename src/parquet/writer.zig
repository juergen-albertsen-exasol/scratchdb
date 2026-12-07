//! The Parquet writer (design D5 of copy-to): one file of row groups of at
//! most `row_group_rows` rows, every column `OPTIONAL`, data pages v1 with
//! `PLAIN` values and RLE/bit-packed definition levels, Snappy-compressed,
//! with min/max and null-count statistics per column chunk. It knows
//! nothing of vectors: the caller appends values column by column, then
//! calls `endRows`. A row group is buffered (compressed) until it is
//! complete; `finish` writes the footer.
const std = @import("std");
const metadata = @import("metadata.zig");
const thrift = @import("thrift.zig");
const snappy = @import("snappy.zig");

pub const Error = std.Io.Writer.Error || error{OutOfMemory};

/// Rows per row group: DuckDB's default, 60 batches of 2,048 rows.
pub const row_group_rows: u32 = 122_880;
/// A page ends once its values take this many bytes.
pub const page_bytes: usize = 1 << 20;
/// String bounds longer than this are left out of the statistics.
pub const max_bound_bytes: usize = 64;

/// What a column holds, which fixes its physical type and annotations.
pub const WriteType = union(enum) {
    boolean,
    int8,
    int16,
    int32,
    int64,
    float,
    double,
    decimal: struct { precision: u8, scale: u8 },
    string,
    binary,
    date,
    time_us,
    timestamp_us,
    timestamptz_us,
    uuid,
    interval,

    pub fn physical(t: WriteType) metadata.PhysicalType {
        return switch (t) {
            .boolean => .boolean,
            .int8, .int16, .int32, .date => .int32,
            .int64, .time_us, .timestamp_us, .timestamptz_us => .int64,
            .float => .float,
            .double => .double,
            .decimal => |d| if (d.precision <= 9) .int32 else if (d.precision <= 18) .int64 else .fixed_len_byte_array,
            .string, .binary => .byte_array,
            .uuid, .interval => .fixed_len_byte_array,
        };
    }

    fn typeLength(t: WriteType) ?i32 {
        return switch (t) {
            .uuid => 16,
            .interval => 12,
            .decimal => if (t.physical() == .fixed_len_byte_array) 16 else null,
            else => null,
        };
    }
};

pub const ColumnSpec = struct {
    name: []const u8,
    type: WriteType,
    /// The schema element's `field_id`, which Iceberg maps columns by.
    field_id: ?i32 = null,
};

/// What the whole file holds of one column, for table formats that keep
/// statistics per file (Iceberg's manifests). Bounds are typed as the
/// statistics are; `bytes_min`/`bytes_max` live as long as the writer.
pub const Summary = struct {
    /// Values including NULLs, NULLs, and the column's bytes in the file
    /// (compressed, page headers included).
    values: i64,
    nulls: i64,
    size: i64,
    /// Whether the bounds below are known: false when the column has no
    /// non-NULL value (no NaN-free one for floats), for UUIDs and
    /// intervals, and for strings longer than `max_bound_bytes`.
    has_bounds: bool,
    int_min: i128,
    int_max: i128,
    float_min: f64,
    float_max: f64,
    bytes_min: []const u8,
    bytes_max: []const u8,
};

/// Statistics of a column chunk, kept typed until written.
const Stats = struct {
    null_count: i64 = 0,
    has: bool = false,
    int_min: i128 = 0,
    int_max: i128 = 0,
    float_min: f64 = 0,
    float_max: f64 = 0,
    /// String bounds; `bytes_ok` false once a value was too long.
    bytes_min: std.ArrayList(u8) = .empty,
    bytes_max: std.ArrayList(u8) = .empty,
    bytes_ok: bool = true,

    /// Adds a row group's statistics to the file's.
    fn merge(s: *Stats, gpa: std.mem.Allocator, chunk: *const Stats, t: WriteType) error{OutOfMemory}!void {
        s.null_count += chunk.null_count;
        if (!chunk.bytes_ok) s.bytes_ok = false;
        if (!chunk.has) return;
        switch (t.physical()) {
            .float, .double => {
                s.float(chunk.float_min);
                s.float(chunk.float_max);
            },
            .byte_array => if (s.bytes_ok) {
                try s.bytes(gpa, chunk.bytes_min.items);
                try s.bytes(gpa, chunk.bytes_max.items);
            },
            else => {
                s.int(chunk.int_min);
                s.int(chunk.int_max);
            },
        }
    }

    fn reset(s: *Stats) void {
        s.null_count = 0;
        s.has = false;
        s.bytes_min.clearRetainingCapacity();
        s.bytes_max.clearRetainingCapacity();
        s.bytes_ok = true;
    }

    fn deinit(s: *Stats, gpa: std.mem.Allocator) void {
        s.bytes_min.deinit(gpa);
        s.bytes_max.deinit(gpa);
    }

    fn int(s: *Stats, v: i128) void {
        if (!s.has) {
            s.int_min = v;
            s.int_max = v;
            s.has = true;
        } else {
            s.int_min = @min(s.int_min, v);
            s.int_max = @max(s.int_max, v);
        }
    }

    fn float(s: *Stats, v: f64) void {
        if (std.math.isNan(v)) return;
        if (!s.has) {
            s.float_min = v;
            s.float_max = v;
            s.has = true;
        } else {
            s.float_min = @min(s.float_min, v);
            s.float_max = @max(s.float_max, v);
        }
    }

    fn bytes(s: *Stats, gpa: std.mem.Allocator, v: []const u8) error{OutOfMemory}!void {
        if (!s.bytes_ok) return;
        if (v.len > max_bound_bytes) {
            s.bytes_ok = false;
            return;
        }
        if (!s.has or std.mem.order(u8, v, s.bytes_min.items) == .lt) {
            s.bytes_min.clearRetainingCapacity();
            try s.bytes_min.appendSlice(gpa, v);
        }
        if (!s.has or std.mem.order(u8, v, s.bytes_max.items) == .gt) {
            s.bytes_max.clearRetainingCapacity();
            try s.bytes_max.appendSlice(gpa, v);
        }
        s.has = true;
    }
};

const Column = struct {
    spec: ColumnSpec,
    /// The current page: one definition level per row, and the values in
    /// `PLAIN` form (booleans one byte each, packed when the page ends).
    levels: std.ArrayList(u8) = .empty,
    values: std.ArrayList(u8) = .empty,
    /// Finished pages of the current row group: headers and compressed
    /// bodies.
    pages: std.ArrayList(u8) = .empty,
    /// Bytes of the current chunk before and after compression, headers
    /// included.
    uncompressed: i64 = 0,
    compressed: i64 = 0,
    num_values: i64 = 0,
    stats: Stats = .{},
    /// The whole file's values, compressed bytes and statistics.
    file_values: i64 = 0,
    file_size: i64 = 0,
    file_stats: Stats = .{},

    fn deinit(c: *Column, gpa: std.mem.Allocator) void {
        c.levels.deinit(gpa);
        c.values.deinit(gpa);
        c.pages.deinit(gpa);
        c.stats.deinit(gpa);
        c.file_stats.deinit(gpa);
    }
};

pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    columns: []Column,
    created_by: []const u8,
    /// Bytes written to `out` so far.
    pos: u64 = 0,
    /// Rows of the current row group, and of the file.
    group_rows: u32 = 0,
    total_rows: i64 = 0,
    /// Each finished row group's `RowGroup` struct, serialized.
    row_groups: std.ArrayList(u8) = .empty,
    row_group_count: usize = 0,
    /// Scratch buffers for page bodies.
    body: std.ArrayList(u8) = .empty,
    packed_body: std.ArrayList(u8) = .empty,

    /// Writes the magic bytes; `columns` and `created_by` must outlive the
    /// writer.
    pub fn init(gpa: std.mem.Allocator, out: *std.Io.Writer, specs: []const ColumnSpec, created_by: []const u8) Error!Writer {
        const columns = try gpa.alloc(Column, specs.len);
        for (columns, specs) |*c, s| c.* = .{ .spec = s };
        var w: Writer = .{ .gpa = gpa, .out = out, .columns = columns, .created_by = created_by };
        errdefer w.deinit();
        try w.write("PAR1");
        return w;
    }

    pub fn deinit(w: *Writer) void {
        for (w.columns) |*c| c.deinit(w.gpa);
        w.gpa.free(w.columns);
        w.row_groups.deinit(w.gpa);
        w.body.deinit(w.gpa);
        w.packed_body.deinit(w.gpa);
    }

    fn write(w: *Writer, bytes: []const u8) Error!void {
        try w.out.writeAll(bytes);
        w.pos += bytes.len;
    }

    /// The whole file's statistics of column `col`; complete after
    /// `finish`.
    pub fn summary(w: *const Writer, col: usize) Summary {
        const c = &w.columns[col];
        const s = &c.file_stats;
        const bounded = s.has and s.bytes_ok and switch (c.spec.type) {
            .uuid, .interval => false,
            else => true,
        };
        return .{
            .values = c.file_values,
            .nulls = s.null_count,
            .size = c.file_size,
            .has_bounds = bounded,
            .int_min = s.int_min,
            .int_max = s.int_max,
            .float_min = s.float_min,
            .float_max = s.float_max,
            .bytes_min = s.bytes_min.items,
            .bytes_max = s.bytes_max.items,
        };
    }

    /// Rows that still fit the current row group.
    pub fn rowsLeft(w: *const Writer) u32 {
        return row_group_rows - w.group_rows;
    }

    pub fn appendNull(w: *Writer, col: usize) Error!void {
        const c = &w.columns[col];
        try c.levels.append(w.gpa, 0);
        c.stats.null_count += 1;
    }

    fn present(w: *Writer, c: *Column, bytes: []const u8) Error!void {
        try c.levels.append(w.gpa, 1);
        try c.values.appendSlice(w.gpa, bytes);
    }

    pub fn appendBool(w: *Writer, col: usize, v: bool) Error!void {
        const c = &w.columns[col];
        try w.present(c, &.{@intFromBool(v)});
        c.stats.int(@intFromBool(v));
        try w.pageCheck(c);
    }

    /// `int8`, `int16`, `int32`, `date` and decimals of precision ≤ 9.
    pub fn appendI32(w: *Writer, col: usize, v: i32) Error!void {
        const c = &w.columns[col];
        try w.present(c, &std.mem.toBytes(std.mem.nativeToLittle(i32, v)));
        c.stats.int(v);
        try w.pageCheck(c);
    }

    /// `int64`, times, timestamps and decimals of precision ≤ 18.
    pub fn appendI64(w: *Writer, col: usize, v: i64) Error!void {
        const c = &w.columns[col];
        try w.present(c, &std.mem.toBytes(std.mem.nativeToLittle(i64, v)));
        c.stats.int(v);
        try w.pageCheck(c);
    }

    /// Decimals of precision > 18: 16 bytes, big-endian two's complement.
    pub fn appendI128(w: *Writer, col: usize, v: i128) Error!void {
        const c = &w.columns[col];
        try w.present(c, &std.mem.toBytes(std.mem.nativeToBig(i128, v)));
        c.stats.int(v);
        try w.pageCheck(c);
    }

    pub fn appendF32(w: *Writer, col: usize, v: f32) Error!void {
        const c = &w.columns[col];
        try w.present(c, &std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(v))));
        c.stats.float(v);
        try w.pageCheck(c);
    }

    pub fn appendF64(w: *Writer, col: usize, v: f64) Error!void {
        const c = &w.columns[col];
        try w.present(c, &std.mem.toBytes(std.mem.nativeToLittle(u64, @bitCast(v))));
        c.stats.float(v);
        try w.pageCheck(c);
    }

    /// `string` and `binary`; at most 2 GiB per value.
    pub fn appendBytes(w: *Writer, col: usize, v: []const u8) Error!void {
        const c = &w.columns[col];
        const len: u32 = @intCast(v.len);
        try c.levels.append(w.gpa, 1);
        try c.values.appendSlice(w.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try c.values.appendSlice(w.gpa, v);
        try c.stats.bytes(w.gpa, v);
        try w.pageCheck(c);
    }

    /// `uuid` (16 bytes) and `interval` (12 bytes); no bounds.
    pub fn appendFixed(w: *Writer, col: usize, v: []const u8) Error!void {
        const c = &w.columns[col];
        std.debug.assert(v.len == c.spec.type.typeLength().?);
        try w.present(c, v);
        try w.pageCheck(c);
    }

    fn pageCheck(w: *Writer, c: *Column) Error!void {
        if (c.values.items.len >= page_bytes) try w.closePage(c);
    }

    /// Ends `n` rows, every column having got one value per row; a full
    /// row group is written. `n` is at most `rowsLeft()`.
    pub fn endRows(w: *Writer, n: u32) Error!void {
        std.debug.assert(n <= w.rowsLeft());
        w.group_rows += n;
        w.total_rows += n;
        if (w.group_rows == row_group_rows) try w.flushRowGroup();
    }

    /// Ends the file: the last row group and the footer. `out` is not
    /// flushed.
    pub fn finish(w: *Writer) Error!void {
        if (w.group_rows > 0) try w.flushRowGroup();
        var meta: std.ArrayList(u8) = .empty;
        defer meta.deinit(w.gpa);
        var t: thrift.Writer = .init(w.gpa, &meta);
        t.beginStruct();
        try t.fieldI32(1, 1);
        try t.fieldList(2, .@"struct", w.columns.len + 1);
        t.beginStruct();
        try t.fieldBinary(4, "schema");
        try t.fieldI32(5, @intCast(w.columns.len));
        try t.endStruct();
        for (w.columns) |*c| try schemaElement(&t, c.spec);
        try t.fieldI64(3, w.total_rows);
        try t.fieldList(4, .@"struct", w.row_group_count);
        try meta.appendSlice(w.gpa, w.row_groups.items);
        try t.fieldBinary(6, w.created_by);
        try t.endStruct();
        try w.write(meta.items);
        try w.write(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(meta.items.len))));
        try w.write("PAR1");
    }

    /// Encodes the current page of `c` (levels, values), compresses it and
    /// appends it with its header to the chunk's pages.
    fn closePage(w: *Writer, c: *Column) Error!void {
        const count = c.levels.items.len;
        if (count == 0) return;
        const gpa = w.gpa;
        w.body.clearRetainingCapacity();
        try w.body.appendNTimes(gpa, 0, 4);
        try encodeLevels(gpa, &w.body, c.levels.items);
        const levels_len: u32 = @intCast(w.body.items.len - 4);
        std.mem.writeInt(u32, w.body.items[0..4], levels_len, .little);
        if (c.spec.type == .boolean) {
            // Bit-packed, least significant bit first.
            const vals = c.values.items;
            var i: usize = 0;
            while (i < vals.len) : (i += 8) {
                var b: u8 = 0;
                for (vals[i..@min(vals.len, i + 8)], 0..) |v, k| b |= v << @intCast(k);
                try w.body.append(gpa, b);
            }
        } else {
            try w.body.appendSlice(gpa, c.values.items);
        }
        const body = w.body.items;
        try w.packed_body.resize(gpa, snappy.maxEncodedLen(body.len));
        const compressed = w.packed_body.items[0..snappy.encode(w.packed_body.items, body)];

        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(gpa);
        var t: thrift.Writer = .init(gpa, &header);
        t.beginStruct();
        try t.fieldI32(1, @backingInt(metadata.PageType.data_page));
        try t.fieldI32(2, @intCast(body.len));
        try t.fieldI32(3, @intCast(compressed.len));
        try t.fieldStruct(5);
        try t.fieldI32(1, @intCast(count));
        try t.fieldI32(2, @backingInt(metadata.Encoding.plain));
        try t.fieldI32(3, @backingInt(metadata.Encoding.rle));
        try t.fieldI32(4, @backingInt(metadata.Encoding.rle));
        try t.endStruct();
        try t.endStruct();

        try c.pages.appendSlice(gpa, header.items);
        try c.pages.appendSlice(gpa, compressed);
        c.uncompressed += @intCast(header.items.len + body.len);
        c.compressed += @intCast(header.items.len + compressed.len);
        c.num_values += @intCast(count);
        c.levels.clearRetainingCapacity();
        c.values.clearRetainingCapacity();
    }

    /// Writes every column chunk of the current row group and records the
    /// row group's metadata.
    fn flushRowGroup(w: *Writer) Error!void {
        const gpa = w.gpa;
        var t: thrift.Writer = .init(gpa, &w.row_groups);
        t.beginStruct();
        try t.fieldList(1, .@"struct", w.columns.len);
        var total_uncompressed: i64 = 0;
        var total_compressed: i64 = 0;
        const group_start = w.pos;
        for (w.columns) |*c| {
            try w.closePage(c);
            const offset: i64 = @intCast(w.pos);
            try w.write(c.pages.items);
            total_uncompressed += c.uncompressed;
            total_compressed += c.compressed;
            // ColumnChunk
            t.beginStruct();
            try t.fieldI64(2, offset);
            try t.fieldStruct(3);
            try t.fieldI32(1, @backingInt(c.spec.type.physical()));
            try t.fieldList(2, .i32, 2);
            try t.listI32(@backingInt(metadata.Encoding.plain));
            try t.listI32(@backingInt(metadata.Encoding.rle));
            try t.fieldList(3, .binary, 1);
            try t.binary(c.spec.name);
            try t.fieldI32(4, @backingInt(metadata.Codec.snappy));
            try t.fieldI64(5, c.num_values);
            try t.fieldI64(6, c.uncompressed);
            try t.fieldI64(7, c.compressed);
            try t.fieldI64(9, offset);
            try t.fieldStruct(12);
            try t.fieldI64(3, c.stats.null_count);
            if (c.stats.has) try writeBounds(&t, c);
            try t.endStruct();
            try t.endStruct();
            try t.endStruct();
            c.file_values += c.num_values;
            c.file_size += c.compressed;
            try c.file_stats.merge(gpa, &c.stats, c.spec.type);
            c.pages.clearRetainingCapacity();
            c.uncompressed = 0;
            c.compressed = 0;
            c.num_values = 0;
            c.stats.reset();
        }
        try t.fieldI64(2, total_uncompressed);
        try t.fieldI64(3, w.group_rows);
        try t.fieldI64(5, @intCast(group_start));
        try t.fieldI64(6, total_compressed);
        try t.endStruct();
        w.row_group_count += 1;
        w.group_rows = 0;
    }
};

/// `max_value` (5) and `min_value` (6) in `PLAIN` form.
fn writeBounds(t: *thrift.Writer, c: *Column) Error!void {
    const s = &c.stats;
    var min_buf: [16]u8 = undefined;
    var max_buf: [16]u8 = undefined;
    var min: []const u8 = undefined;
    var max: []const u8 = undefined;
    switch (c.spec.type.physical()) {
        .boolean => {
            min_buf[0] = @intCast(s.int_min);
            max_buf[0] = @intCast(s.int_max);
            min = min_buf[0..1];
            max = max_buf[0..1];
        },
        .int32 => {
            std.mem.writeInt(i32, min_buf[0..4], @intCast(s.int_min), .little);
            std.mem.writeInt(i32, max_buf[0..4], @intCast(s.int_max), .little);
            min = min_buf[0..4];
            max = max_buf[0..4];
        },
        .int64 => {
            std.mem.writeInt(i64, min_buf[0..8], @intCast(s.int_min), .little);
            std.mem.writeInt(i64, max_buf[0..8], @intCast(s.int_max), .little);
            min = min_buf[0..8];
            max = max_buf[0..8];
        },
        .float => {
            std.mem.writeInt(u32, min_buf[0..4], @bitCast(@as(f32, @floatCast(s.float_min))), .little);
            std.mem.writeInt(u32, max_buf[0..4], @bitCast(@as(f32, @floatCast(s.float_max))), .little);
            min = min_buf[0..4];
            max = max_buf[0..4];
        },
        .double => {
            std.mem.writeInt(u64, min_buf[0..8], @bitCast(s.float_min), .little);
            std.mem.writeInt(u64, max_buf[0..8], @bitCast(s.float_max), .little);
            min = min_buf[0..8];
            max = max_buf[0..8];
        },
        .byte_array => {
            if (!s.bytes_ok) return;
            min = s.bytes_min.items;
            max = s.bytes_max.items;
        },
        .fixed_len_byte_array => {
            // Decimals only; UUIDs and intervals get no bounds.
            if (c.spec.type != .decimal) return;
            std.mem.writeInt(i128, &min_buf, s.int_min, .big);
            std.mem.writeInt(i128, &max_buf, s.int_max, .big);
            min = &min_buf;
            max = &max_buf;
        },
        else => return,
    }
    try t.fieldBinary(5, max);
    try t.fieldBinary(6, min);
}

/// A leaf of the schema: physical type, repetition, name, converted and
/// logical type.
fn schemaElement(t: *thrift.Writer, spec: ColumnSpec) Error!void {
    const ty = spec.type;
    t.beginStruct();
    try t.fieldI32(1, @backingInt(ty.physical()));
    if (ty.typeLength()) |len| try t.fieldI32(2, len);
    try t.fieldI32(3, @backingInt(metadata.Repetition.optional));
    try t.fieldBinary(4, spec.name);
    const converted: ?metadata.ConvertedType = switch (ty) {
        .int8 => .int_8,
        .int16 => .int_16,
        .int32 => .int_32,
        .int64 => .int_64,
        .decimal => .decimal,
        .string => .utf8,
        .date => .date,
        // A converted TIME_MICROS/TIMESTAMP_MICROS means adjusted to UTC,
        // so naive times and timestamps carry only the logical type, as
        // pyarrow writes them.
        .timestamptz_us => .timestamp_micros,
        .interval => .interval,
        else => null,
    };
    if (converted) |cv| try t.fieldI32(6, @backingInt(cv));
    if (ty == .decimal) {
        try t.fieldI32(7, ty.decimal.scale);
        try t.fieldI32(8, ty.decimal.precision);
    }
    if (spec.field_id) |id| try t.fieldI32(9, id);
    switch (ty) {
        .boolean, .float, .double, .binary, .interval => {},
        .int8, .int16, .int32, .int64 => {
            try t.fieldStruct(10);
            try t.fieldStruct(10);
            try t.fieldI8(1, switch (ty) {
                .int8 => 8,
                .int16 => 16,
                .int32 => 32,
                else => 64,
            });
            try t.fieldBool(2, true);
            try t.endStruct();
            try t.endStruct();
        },
        .decimal => |d| {
            try t.fieldStruct(10);
            try t.fieldStruct(5);
            try t.fieldI32(1, d.scale);
            try t.fieldI32(2, d.precision);
            try t.endStruct();
            try t.endStruct();
        },
        .string => try emptyLogical(t, 1),
        .date => try emptyLogical(t, 6),
        .uuid => try emptyLogical(t, 14),
        .time_us, .timestamp_us, .timestamptz_us => {
            try t.fieldStruct(10);
            try t.fieldStruct(if (ty == .time_us) 7 else 8);
            try t.fieldBool(1, ty == .timestamptz_us);
            try t.fieldStruct(2);
            try t.fieldStruct(2); // MICROS
            try t.endStruct();
            try t.endStruct();
            try t.endStruct();
            try t.endStruct();
        },
    }
    try t.endStruct();
}

/// `logicalType` (10) set to the union member `id`, an empty struct.
fn emptyLogical(t: *thrift.Writer, id: i16) Error!void {
    try t.fieldStruct(10);
    try t.fieldStruct(id);
    try t.endStruct();
    try t.endStruct();
}

/// Definition levels of bit width 1 in the RLE/bit-packed hybrid: a run of
/// at least 8 equal levels that starts at a group boundary is an RLE run,
/// everything else bit-packed groups of 8 (the last one padded).
pub fn encodeLevels(gpa: std.mem.Allocator, out: *std.ArrayList(u8), levels: []const u8) error{OutOfMemory}!void {
    var pending: usize = 0; // start of levels not yet written
    var i: usize = 0;
    while (i < levels.len) {
        if ((i - pending) % 8 == 0) {
            var run: usize = 1;
            while (i + run < levels.len and levels[i + run] == levels[i]) run += 1;
            if (run >= 8) {
                try bitPacked(gpa, out, levels[pending..i]);
                try varint(gpa, out, run << 1);
                try out.append(gpa, levels[i]);
                i += run;
                pending = i;
                continue;
            }
        }
        i += 1;
    }
    try bitPacked(gpa, out, levels[pending..]);
}

fn bitPacked(gpa: std.mem.Allocator, out: *std.ArrayList(u8), levels: []const u8) error{OutOfMemory}!void {
    if (levels.len == 0) return;
    const groups = (levels.len + 7) / 8;
    try varint(gpa, out, groups << 1 | 1);
    var i: usize = 0;
    while (i < levels.len) : (i += 8) {
        var b: u8 = 0;
        for (levels[i..@min(levels.len, i + 8)], 0..) |v, k| b |= v << @intCast(k);
        try out.append(gpa, b);
    }
}

fn varint(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: usize) error{OutOfMemory}!void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try out.append(gpa, @as(u8, @truncate(v)) | 0x80);
    try out.append(gpa, @truncate(v));
}

// Tests

const testing = std.testing;
const file = @import("file.zig");
const types = @import("../types.zig");

/// Writes a file with `specs` through `fill`, then opens it.
fn roundTrip(t: *file.TestFile, specs: []const ColumnSpec, fill: *const fn (w: *Writer) Error!void) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, specs, "scratchdb test");
    defer w.deinit();
    try fill(&w);
    try w.finish();
    const bytes = try testing.allocator.dupe(u8, out.written());
    errdefer testing.allocator.free(bytes);
    try file.openFixture(t, "w.parquet", bytes);
}

fn freeRoundTrip(t: *file.TestFile) void {
    testing.allocator.free(t.bytes);
    t.deinit();
}

fn fillAll(w: *Writer) Error!void {
    // Row 0: values; row 1: NULLs; row 2: other values.
    try w.appendBool(0, true);
    try w.appendI32(1, -8);
    try w.appendI32(2, 300);
    try w.appendI32(3, std.math.minInt(i32));
    try w.appendI64(4, std.math.maxInt(i64));
    try w.appendF32(5, 1.5);
    try w.appendF64(6, -2.25);
    try w.appendI32(7, 12345);
    try w.appendI64(8, -123456789012345);
    try w.appendI128(9, -12345678901234567890123456789);
    try w.appendBytes(10, "a string longer than twelve bytes");
    try w.appendBytes(11, &.{ 0, 0xff });
    try w.appendI32(12, 19724);
    try w.appendI64(13, 3_600_000_001);
    try w.appendI64(14, 1_700_000_000_000_001);
    try w.appendI64(15, -1);
    try w.appendFixed(16, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });
    try w.appendFixed(17, &.{ 1, 0, 0, 0, 2, 0, 0, 0, 0xe8, 0x03, 0, 0 });
    for (0..w.columns.len) |c| try w.appendNull(c);
    try w.appendBool(0, false);
    try w.appendI32(1, 7);
    try w.appendI32(2, -300);
    try w.appendI32(3, 5);
    try w.appendI64(4, 0);
    try w.appendF32(5, std.math.nan(f32));
    try w.appendF64(6, std.math.nan(f64));
    try w.appendI32(7, -1);
    try w.appendI64(8, 1);
    try w.appendI128(9, 1);
    try w.appendBytes(10, "");
    try w.appendBytes(11, "");
    try w.appendI32(12, 0);
    try w.appendI64(13, 0);
    try w.appendI64(14, 0);
    try w.appendI64(15, 0);
    try w.appendFixed(16, &@as([16]u8, @splat(0)));
    try w.appendFixed(17, &@as([12]u8, @splat(0)));
    try w.endRows(3);
}

const all_specs = [_]ColumnSpec{
    .{ .name = "bo", .type = .boolean },
    .{ .name = "i8", .type = .int8 },
    .{ .name = "i16", .type = .int16 },
    .{ .name = "i32", .type = .int32 },
    .{ .name = "i64", .type = .int64 },
    .{ .name = "f", .type = .float },
    .{ .name = "d", .type = .double },
    .{ .name = "d5", .type = .{ .decimal = .{ .precision = 5, .scale = 2 } } },
    .{ .name = "d15", .type = .{ .decimal = .{ .precision = 15, .scale = 2 } } },
    .{ .name = "d30", .type = .{ .decimal = .{ .precision = 30, .scale = 2 } } },
    .{ .name = "s", .type = .string },
    .{ .name = "b", .type = .binary },
    .{ .name = "da", .type = .date },
    .{ .name = "t", .type = .time_us },
    .{ .name = "ts", .type = .timestamp_us },
    .{ .name = "tz", .type = .timestamptz_us },
    .{ .name = "u", .type = .uuid },
    .{ .name = "iv", .type = .interval },
};

test "every write type reads back as its SQL type" {
    var t: file.TestFile = undefined;
    try roundTrip(&t, &all_specs, fillAll);
    defer freeRoundTrip(&t);
    const f = &t.file;
    const expected = [_]types.SqlType{ .boolean, .tinyint, .smallint, .integer, .bigint, .real, .double, .{ .decimal = .{ .precision = 5, .scale = 2 } }, .{ .decimal = .{ .precision = 15, .scale = 2 } }, .{ .decimal = .{ .precision = 30, .scale = 2 } }, .varchar, .bytea, .date, .time, .timestamp, .timestamptz, .uuid, .interval };
    try testing.expectEqual(expected.len, f.columns.len);
    for (f.columns, expected, all_specs) |c, e, s| {
        try testing.expectEqualStrings(s.name, c.name);
        try testing.expect(c.kind.supported.type.eql(e));
        try testing.expect(c.kind.supported.optional);
    }
    const valid = [_]bool{ true, false, true };
    const bo = try t.readAll(0, 2048);
    try testing.expectEqualSlices(bool, &valid, bo.valid);
    try testing.expectEqual(1, bo.out.data.boolean[0]);
    try testing.expectEqual(0, bo.out.data.boolean[2]);
    try testing.expectEqual(-8, (try t.readAll(1, 2048)).out.data.i8[0]);
    try testing.expectEqual(-300, (try t.readAll(2, 2048)).out.data.i16[2]);
    try testing.expectEqual(std.math.minInt(i32), (try t.readAll(3, 2048)).out.data.i32[0]);
    try testing.expectEqual(std.math.maxInt(i64), (try t.readAll(4, 2048)).out.data.i64[0]);
    try testing.expectEqual(1.5, (try t.readAll(5, 2048)).out.data.f32[0]);
    try testing.expect(std.math.isNan((try t.readAll(6, 2048)).out.data.f64[2]));
    try testing.expectEqual(12345, (try t.readAll(7, 2048)).out.data.i64[0]);
    try testing.expectEqual(-123456789012345, (try t.readAll(8, 2048)).out.data.i64[0]);
    try testing.expectEqual(-12345678901234567890123456789, (try t.readAll(9, 2048)).out.data.i128[0]);
    const s = try t.readAll(10, 2048);
    try testing.expectEqualSlices(bool, &valid, s.valid);
    try testing.expectEqualStrings("a string longer than twelve bytes", s.out.data.string[0].slice());
    try testing.expectEqualStrings("", s.out.data.string[2].slice());
    try testing.expectEqualSlices(u8, &.{ 0, 0xff }, (try t.readAll(11, 2048)).out.data.string[0].slice());
    try testing.expectEqual(19724, (try t.readAll(12, 2048)).out.data.i32[0]);
    try testing.expectEqual(3_600_000_001, (try t.readAll(13, 2048)).out.data.i64[0]);
    try testing.expectEqual(1_700_000_000_000_001, (try t.readAll(14, 2048)).out.data.i64[0]);
    try testing.expectEqual(-1, (try t.readAll(15, 2048)).out.data.i64[0]);
    const u = try t.readAll(16, 2048);
    try testing.expectEqual(types.uuid.fromBytes(&.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }), u.out.data.i128[0]);
    const iv = (try t.readAll(17, 2048)).out.data.interval[0];
    try testing.expect(iv.eqlParts(.{ .months = 1, .days = 2, .micros = 1_000_000 }));
}

test "statistics: bounds, null counts, NaN left out" {
    var t: file.TestFile = undefined;
    try roundTrip(&t, &all_specs, fillAll);
    defer freeRoundTrip(&t);
    const f = &t.file;
    const rg = f.row_groups[0];
    try testing.expectEqual(3, rg.num_rows);
    const b = struct {
        fn of(fl: *const file.File, g: metadata.RowGroup, c: usize) metadata.Bounds {
            return metadata.bounds(g.columns[c].statistics, fl.columns[c].kind.supported);
        }
    };
    const i16b = b.of(f, rg, 2);
    try testing.expectEqual(-300, i16b.min.?.int);
    try testing.expectEqual(300, i16b.max.?.int);
    try testing.expectEqual(1, i16b.null_count.?);
    const fb = b.of(f, rg, 5);
    try testing.expectEqual(1.5, fb.min.?.double);
    try testing.expectEqual(1.5, fb.max.?.double);
    const d30 = b.of(f, rg, 9);
    try testing.expectEqual(-12345678901234567890123456789, d30.min.?.decimal);
    try testing.expectEqual(1, d30.max.?.decimal);
    // A bound longer than 64 bytes would be left out; these are short.
    const s = b.of(f, rg, 10);
    try testing.expectEqualStrings("", s.min.?.varchar);
    const bo = b.of(f, rg, 0);
    try testing.expect(!bo.min.?.boolean and bo.max.?.boolean);
    try testing.expectEqual(null, b.of(f, rg, 16).min);
    try testing.expectEqual(null, b.of(f, rg, 17).min);
}

fn fillMany(w: *Writer) Error!void {
    // 300,000 rows: every 7th NULL, long strings so pages split.
    var buf: [128]u8 = undefined;
    var row: u32 = 0;
    while (row < 300_000) {
        const n = @min(w.rowsLeft(), 2048, 300_000 - row);
        for (row..row + n) |i| {
            try w.appendI64(0, @intCast(i));
            if (i % 7 == 0) {
                try w.appendNull(1);
            } else {
                const len: usize = if (i % 3 == 0) 100 else 10;
                @memset(buf[0..len], @intCast('a' + i % 26));
                try w.appendBytes(1, buf[0..len]);
            }
        }
        try w.endRows(n);
        row += n;
    }
}

test "row groups, pages, long strings and statistics" {
    var t: file.TestFile = undefined;
    try roundTrip(&t, &.{ .{ .name = "n", .type = .int64 }, .{ .name = "s", .type = .string } }, fillMany);
    defer freeRoundTrip(&t);
    const f = &t.file;
    try testing.expectEqual(3, f.row_groups.len);
    const sizes = [_]i64{ 122_880, 122_880, 54_240 };
    for (f.row_groups, sizes, 0..) |rg, size, g| {
        try testing.expectEqual(size, rg.num_rows);
        const nb = metadata.bounds(rg.columns[0].statistics, f.columns[0].kind.supported);
        try testing.expectEqual(@as(i64, @intCast(g)) * 122_880, nb.min.?.int);
        try testing.expectEqual(@as(i64, @intCast(g)) * 122_880 + size - 1, nb.max.?.int);
        // Strings of 100 bytes: no bounds.
        try testing.expectEqual(null, metadata.bounds(rg.columns[1].statistics, f.columns[1].kind.supported).min);
    }
    const n = try t.readAll(0, 1000);
    for (n.out.data.i64, 0..) |v, i| try testing.expectEqual(@as(i64, @intCast(i)), v);
    const s = try t.readAll(1, 777);
    for (s.valid, s.out.data.string, 0..) |valid, v, i| {
        try testing.expectEqual(i % 7 != 0, valid);
        if (!valid) continue;
        try testing.expectEqual(@as(usize, if (i % 3 == 0) 100 else 10), v.slice().len);
        try testing.expectEqual(@as(u8, @intCast('a' + i % 26)), v.slice()[0]);
    }
}

test "field ids and the file's summary over several row groups" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const specs = [_]ColumnSpec{
        .{ .name = "n", .type = .int64, .field_id = 7 },
        .{ .name = "s", .type = .string, .field_id = 8 },
    };
    var w: Writer = try .init(testing.allocator, &out.writer, &specs, "scratchdb test");
    defer w.deinit();
    try fillMany(&w);
    try w.finish();
    // Strings of 100 bytes in every row group: no bounds for the file.
    const n = w.summary(0);
    try testing.expectEqual(300_000, n.values);
    try testing.expectEqual(0, n.nulls);
    try testing.expect(n.has_bounds);
    try testing.expectEqual(0, n.int_min);
    try testing.expectEqual(299_999, n.int_max);
    const s = w.summary(1);
    try testing.expectEqual(300_000, s.values);
    try testing.expectEqual(42_858, s.nulls);
    try testing.expect(!s.has_bounds);
    try testing.expect(n.size > 0 and s.size > n.size);

    const bytes = out.written();
    const footer_len = std.mem.readInt(u32, bytes[bytes.len - 8 ..][0..4], .little);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var r: thrift.Reader = .init(bytes[bytes.len - 8 - footer_len .. bytes.len - 8]);
    const meta = try metadata.decodeFileMetaData(arena_state.allocator(), &r);
    try testing.expectEqual(null, meta.schema[0].field_id);
    try testing.expectEqual(7, meta.schema[1].field_id);
    try testing.expectEqual(8, meta.schema[2].field_id);
}

test "a string bound summary spans row groups" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, &.{.{ .name = "s", .type = .string }}, "scratchdb test");
    defer w.deinit();
    const words = [_][]const u8{ "m", "b", "z", "k" };
    var row: usize = 0;
    while (row < 2 * row_group_rows) : (row += 1) {
        try w.appendBytes(0, words[(row / row_group_rows) * 2 + row % 2]);
        try w.endRows(1);
    }
    try w.finish();
    const s = w.summary(0);
    try testing.expect(s.has_bounds);
    try testing.expectEqualStrings("b", s.bytes_min);
    try testing.expectEqualStrings("z", s.bytes_max);
}

fn fillNothing(_: *Writer) Error!void {}

test "an empty file has no row groups" {
    var t: file.TestFile = undefined;
    try roundTrip(&t, &.{.{ .name = "a", .type = .int32 }}, fillNothing);
    defer freeRoundTrip(&t);
    try testing.expectEqual(0, t.file.row_groups.len);
    try testing.expectEqual(1, t.file.columns.len);
}

test "definition levels: RLE runs and bit-packed groups" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // Fewer than 8 levels: one bit-packed group.
    try encodeLevels(testing.allocator, &out, &.{ 1, 0, 1 });
    try testing.expectEqualSlices(u8, &.{ 0x03, 0b101 }, out.items);
    out.clearRetainingCapacity();
    // 20 ones: one RLE run.
    try encodeLevels(testing.allocator, &out, &(@as([20]u8, @splat(1))));
    try testing.expectEqualSlices(u8, &.{ 40, 1 }, out.items);
    out.clearRetainingCapacity();
    // 8 mixed, then 10 zeros: a bit-packed group, then a run.
    const mixed = [_]u8{ 1, 0, 1, 0, 1, 0, 1, 0 } ++ @as([10]u8, @splat(0));
    try encodeLevels(testing.allocator, &out, &mixed);
    try testing.expectEqualSlices(u8, &.{ 0x03, 0b01010101, 20, 0 }, out.items);
}
