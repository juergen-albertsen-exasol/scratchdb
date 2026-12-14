//! The Parquet writer (design D5 of copy-to): one file of row groups of at
//! most `row_group_rows` rows, every column `OPTIONAL`, data pages v1 with
//! RLE/bit-packed definition levels, with min/max and null-count
//! statistics per column chunk. `Options` choose the codec (Snappy or
//! `LZ4_RAW`) and whether chunks are dictionary encoded (design D2 of
//! table-file-layout: `RLE_DICTIONARY` pages after a `PLAIN` dictionary
//! page, falling back to `PLAIN` pages); without, values are `PLAIN`. It knows
//! nothing of vectors: the caller appends values column by column, then
//! calls `endRows`. A row group is buffered (compressed) until it is
//! complete; `finish` writes the footer.
//!
//! Row groups are encoded by an `Encoder` into a `Group` of bytes that a
//! `Writer` appends at the file's end (design D2 of parallel-writes), so
//! the row groups of one file can be encoded on several threads and
//! written in order; the `Writer`'s own `append*` functions use its own
//! encoder.
const std = @import("std");
const metadata = @import("metadata.zig");
const thrift = @import("thrift.zig");
const snappy = @import("snappy.zig");
const lz4 = @import("lz4.zig");

pub const Error = std.Io.Writer.Error || error{OutOfMemory};

/// Rows per row group: DuckDB's default, 60 batches of 2,048 rows.
pub const row_group_rows: u32 = 122_880;
/// A page ends once its values take this many bytes.
pub const page_bytes: usize = 1 << 20;
/// String bounds longer than this are left out of the statistics.
pub const max_bound_bytes: usize = 64;
/// A chunk's dictionary holds at most this many bytes of `PLAIN` values
/// (parquet-mr's and Arrow's default dictionary page limit).
pub const dictionary_bytes: usize = 1 << 20;

pub const Codec = enum {
    snappy,
    lz4_raw,

    fn parquetCodec(c: Codec) metadata.Codec {
        return switch (c) {
            .snappy => .snappy,
            .lz4_raw => .lz4_raw,
        };
    }
};

/// How a file is written: `COPY TO` uses the defaults, table files
/// `LZ4_RAW` with dictionaries (design D7 of table-file-layout).
pub const Options = struct {
    codec: Codec = .snappy,
    dictionary: bool = false,
};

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

/// The dictionary of a column chunk (design D2 of table-file-layout).
const Dictionary = struct {
    /// Whether values go into the dictionary; false for booleans, without
    /// the option, and once the chunk fell back to `PLAIN` pages.
    active: bool,
    /// Whether the chunk's first page is still open: its values are kept
    /// in `PLAIN` form too, to choose its encoding when it closes.
    first_page: bool = true,
    /// Whether a page of the chunk is dictionary encoded, so the chunk
    /// needs its dictionary page.
    used: bool = false,
    /// Each value's `PLAIN` bytes (keys in `keys`) and its index.
    map: std.StringHashMapUnmanaged(u32) = .empty,
    keys: std.heap.ArenaAllocator,
    /// The entries in `PLAIN` form, in index order.
    bytes: std.ArrayList(u8) = .empty,
    count: u32 = 0,
    /// The current page's indexes, one per non-NULL value.
    indexes: std.ArrayList(u32) = .empty,

    fn reset(d: *Dictionary, active: bool) void {
        d.active = active;
        d.first_page = true;
        d.used = false;
        d.map.clearRetainingCapacity();
        _ = d.keys.reset(.retain_capacity);
        d.bytes.clearRetainingCapacity();
        d.count = 0;
        d.indexes.clearRetainingCapacity();
    }

    fn deinit(d: *Dictionary, gpa: std.mem.Allocator) void {
        d.map.deinit(gpa);
        d.keys.deinit();
        d.bytes.deinit(gpa);
        d.indexes.deinit(gpa);
    }
};

const Column = struct {
    spec: ColumnSpec,
    /// The current page: one definition level per row, and the values in
    /// `PLAIN` form (booleans one byte each, packed when the page ends),
    /// unless the dictionary takes them (then only on the first page).
    levels: std.ArrayList(u8) = .empty,
    values: std.ArrayList(u8) = .empty,
    /// The current page's values in `PLAIN` bytes, whatever the encoding.
    page_plain: usize = 0,
    dict: Dictionary,
    /// Finished pages of the current row group: headers and compressed
    /// bodies.
    pages: std.ArrayList(u8) = .empty,
    /// The dictionary page of the row group taken last.
    dict_page: std.ArrayList(u8) = .empty,
    /// Whether `pages` (and `dict_page`) belong to a taken row group:
    /// cleared when the next page closes.
    pages_taken: bool = false,
    /// Bytes of the current chunk before and after compression, headers
    /// included.
    uncompressed: i64 = 0,
    compressed: i64 = 0,
    num_values: i64 = 0,
    stats: Stats = .{},

    fn deinit(c: *Column, gpa: std.mem.Allocator) void {
        c.dict.deinit(gpa);
        c.levels.deinit(gpa);
        c.values.deinit(gpa);
        c.pages.deinit(gpa);
        c.dict_page.deinit(gpa);
        c.stats.deinit(gpa);
    }
};

/// One column chunk of an encoded row group: its dictionary page (empty
/// when it has none) and data pages, its sizes and statistics. The pages
/// are the encoder's, borrowed until its next row group starts.
const Chunk = struct {
    dict_page: []const u8 = &.{},
    pages: []const u8 = &.{},
    dictionary: bool = false,
    num_values: i64 = 0,
    uncompressed: i64 = 0,
    compressed: i64 = 0,
    stats: Stats = .{},
};

/// An encoded row group (design D2 of parallel-writes): its column chunks'
/// pages, ready to be appended to a file at any offset. An `Encoder`
/// fills it; a `Writer` appends it before the encoder gets more rows (the
/// pages are the encoder's, so a row group's pages are held once, with
/// the capacity they keep from row group to row group).
pub const Group = struct {
    rows: u32 = 0,
    chunks: []Chunk,

    pub fn init(gpa: std.mem.Allocator, columns: usize) error{OutOfMemory}!Group {
        const chunks = try gpa.alloc(Chunk, columns);
        for (chunks) |*c| c.* = .{};
        return .{ .chunks = chunks };
    }

    pub fn deinit(g: *Group, gpa: std.mem.Allocator) void {
        for (g.chunks) |*c| c.stats.deinit(gpa);
        gpa.free(g.chunks);
    }
};

/// Encodes the rows of one row group at a time (design D2 of
/// parallel-writes): the caller appends values column by column, calls
/// `endRows`, and `take`s the encoded group when it is full or the input
/// ends. Encoders of one file's row groups may run on different threads;
/// a row group's bytes depend only on its rows.
pub const Encoder = struct {
    gpa: std.mem.Allocator,
    columns: []Column,
    options: Options,
    /// Rows of the current row group.
    group_rows: u32 = 0,
    /// Scratch buffers for page bodies.
    body: std.ArrayList(u8) = .empty,
    packed_body: std.ArrayList(u8) = .empty,
    /// A string value's `PLAIN` bytes, as a dictionary key.
    key: std.ArrayList(u8) = .empty,

    /// `specs` must outlive the encoder.
    pub fn init(gpa: std.mem.Allocator, specs: []const ColumnSpec, options: Options) error{OutOfMemory}!Encoder {
        const columns = try gpa.alloc(Column, specs.len);
        for (columns, specs) |*c, s| c.* = .{ .spec = s, .dict = .{ .active = dictionaryFor(options, s.type), .keys = .init(gpa) } };
        return .{ .gpa = gpa, .columns = columns, .options = options };
    }

    pub fn deinit(e: *Encoder) void {
        for (e.columns) |*c| c.deinit(e.gpa);
        e.gpa.free(e.columns);
        e.body.deinit(e.gpa);
        e.packed_body.deinit(e.gpa);
        e.key.deinit(e.gpa);
    }

    /// Rows that still fit the current row group.
    pub fn rowsLeft(e: *const Encoder) u32 {
        return row_group_rows - e.group_rows;
    }

    pub fn appendNull(e: *Encoder, col: usize) Error!void {
        const c = &e.columns[col];
        try c.levels.append(e.gpa, 0);
        c.stats.null_count += 1;
    }

    /// A non-NULL value in `PLAIN` form: into the dictionary while it is
    /// active, which it leaves when the value would grow it beyond
    /// `dictionary_bytes` (the page so far closes first).
    fn present(e: *Encoder, c: *Column, bytes: []const u8) Error!void {
        const gpa = e.gpa;
        if (c.dict.active) dict: {
            const d = &c.dict;
            const index = d.map.get(bytes) orelse blk: {
                if (d.bytes.items.len + bytes.len > dictionary_bytes) {
                    try e.closePage(c);
                    d.active = false;
                    break :dict;
                }
                try d.map.ensureUnusedCapacity(gpa, 1);
                try d.bytes.appendSlice(gpa, bytes);
                const key = try d.keys.allocator().dupe(u8, bytes);
                d.map.putAssumeCapacity(key, d.count);
                d.count += 1;
                break :blk d.count - 1;
            };
            try d.indexes.append(gpa, index);
            try c.levels.append(gpa, 1);
            c.page_plain += bytes.len;
            if (d.first_page) try c.values.appendSlice(gpa, bytes);
            return;
        }
        try c.levels.append(gpa, 1);
        try c.values.appendSlice(gpa, bytes);
        c.page_plain += bytes.len;
    }

    pub fn appendBool(e: *Encoder, col: usize, v: bool) Error!void {
        const c = &e.columns[col];
        try e.present(c, &.{@intFromBool(v)});
        c.stats.int(@intFromBool(v));
        try e.pageCheck(c);
    }

    /// `int8`, `int16`, `int32`, `date` and decimals of precision ≤ 9.
    pub fn appendI32(e: *Encoder, col: usize, v: i32) Error!void {
        const c = &e.columns[col];
        try e.present(c, &std.mem.toBytes(std.mem.nativeToLittle(i32, v)));
        c.stats.int(v);
        try e.pageCheck(c);
    }

    /// `int64`, times, timestamps and decimals of precision ≤ 18.
    pub fn appendI64(e: *Encoder, col: usize, v: i64) Error!void {
        const c = &e.columns[col];
        try e.present(c, &std.mem.toBytes(std.mem.nativeToLittle(i64, v)));
        c.stats.int(v);
        try e.pageCheck(c);
    }

    /// Decimals of precision > 18: 16 bytes, big-endian two's complement.
    pub fn appendI128(e: *Encoder, col: usize, v: i128) Error!void {
        const c = &e.columns[col];
        try e.present(c, &std.mem.toBytes(std.mem.nativeToBig(i128, v)));
        c.stats.int(v);
        try e.pageCheck(c);
    }

    pub fn appendF32(e: *Encoder, col: usize, v: f32) Error!void {
        const c = &e.columns[col];
        try e.present(c, &std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(v))));
        c.stats.float(v);
        try e.pageCheck(c);
    }

    pub fn appendF64(e: *Encoder, col: usize, v: f64) Error!void {
        const c = &e.columns[col];
        try e.present(c, &std.mem.toBytes(std.mem.nativeToLittle(u64, @bitCast(v))));
        c.stats.float(v);
        try e.pageCheck(c);
    }

    /// `string` and `binary`; at most 2 GiB per value.
    pub fn appendBytes(e: *Encoder, col: usize, v: []const u8) Error!void {
        const c = &e.columns[col];
        const len: u32 = @intCast(v.len);
        if (c.dict.active) {
            e.key.clearRetainingCapacity();
            try e.key.appendSlice(e.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
            try e.key.appendSlice(e.gpa, v);
            try e.present(c, e.key.items);
        } else {
            try c.levels.append(e.gpa, 1);
            try c.values.appendSlice(e.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
            try c.values.appendSlice(e.gpa, v);
            c.page_plain += 4 + v.len;
        }
        try c.stats.bytes(e.gpa, v);
        try e.pageCheck(c);
    }

    /// `uuid` (16 bytes) and `interval` (12 bytes); no bounds.
    pub fn appendFixed(e: *Encoder, col: usize, v: []const u8) Error!void {
        const c = &e.columns[col];
        std.debug.assert(v.len == c.spec.type.typeLength().?);
        try e.present(c, v);
        try e.pageCheck(c);
    }

    fn pageCheck(e: *Encoder, c: *Column) Error!void {
        if (c.page_plain >= page_bytes) try e.closePage(c);
    }

    /// Ends `n` rows, every column having got one value per row. `n` is
    /// at most `rowsLeft()`.
    pub fn endRows(e: *Encoder, n: u32) void {
        std.debug.assert(n <= e.rowsLeft());
        e.group_rows += n;
    }

    /// Encodes the current row group into `g` (whose earlier content is
    /// replaced) and starts the next one.
    pub fn take(e: *Encoder, g: *Group) Error!void {
        std.debug.assert(g.chunks.len == e.columns.len);
        g.rows = e.group_rows;
        for (e.columns, g.chunks) |*c, *ch| {
            try e.closePage(c);
            // A column without a page in this row group (no rows).
            if (c.pages_taken) {
                c.pages.clearRetainingCapacity();
                c.pages_taken = false;
            }
            c.dict_page.clearRetainingCapacity();
            ch.dictionary = c.dict.used;
            if (ch.dictionary) {
                const sizes = try e.dictionaryPage(c, &c.dict_page);
                c.uncompressed += sizes[0];
                c.compressed += sizes[1];
            }
            // Borrowed until the next page of the column closes.
            ch.dict_page = c.dict_page.items;
            ch.pages = c.pages.items;
            c.pages_taken = true;
            ch.num_values = c.num_values;
            ch.uncompressed = c.uncompressed;
            ch.compressed = c.compressed;
            std.mem.swap(Stats, &ch.stats, &c.stats);
            c.stats.reset();
            c.uncompressed = 0;
            c.compressed = 0;
            c.num_values = 0;
            c.dict.reset(dictionaryFor(e.options, c.spec.type));
        }
        e.group_rows = 0;
    }

    /// Encodes the current page of `c` (levels, values), compresses it and
    /// appends it with its header to the chunk's pages. The chunk's first
    /// page keeps its dictionary only if the dictionary and the indexes
    /// take fewer bytes than the `PLAIN` values (design D2 of
    /// table-file-layout).
    fn closePage(e: *Encoder, c: *Column) Error!void {
        const count = c.levels.items.len;
        if (count == 0) return;
        if (c.pages_taken) {
            c.pages.clearRetainingCapacity();
            c.pages_taken = false;
        }
        const gpa = e.gpa;
        e.body.clearRetainingCapacity();
        try e.body.appendNTimes(gpa, 0, 4);
        try encodeLevels(gpa, &e.body, c.levels.items);
        const levels_len: u32 = @intCast(e.body.items.len - 4);
        std.mem.writeInt(u32, e.body.items[0..4], levels_len, .little);
        const d = &c.dict;
        var encoding: metadata.Encoding = .plain;
        if (d.active) {
            const values_start = e.body.items.len;
            const width = bitWidth(d.count);
            try e.body.append(gpa, width);
            try encodeHybrid(gpa, &e.body, d.indexes.items, width);
            const first = d.first_page;
            d.first_page = false;
            if (first and d.bytes.items.len + (e.body.items.len - values_start) >= c.values.items.len) {
                // The dictionary saves nothing: `PLAIN` pages for the chunk.
                e.body.shrinkRetainingCapacity(values_start);
                d.reset(false);
                try e.body.appendSlice(gpa, c.values.items);
            } else {
                d.used = true;
                encoding = .rle_dictionary;
            }
            d.indexes.clearRetainingCapacity();
        } else if (c.spec.type == .boolean) {
            // Bit-packed, least significant bit first.
            const vals = c.values.items;
            var i: usize = 0;
            while (i < vals.len) : (i += 8) {
                var b: u8 = 0;
                for (vals[i..@min(vals.len, i + 8)], 0..) |v, k| b |= v << @intCast(k);
                try e.body.append(gpa, b);
            }
        } else {
            try e.body.appendSlice(gpa, c.values.items);
        }
        const body = e.body.items;
        const compressed = try e.compress(body);

        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(gpa);
        var t: thrift.Writer = .init(gpa, &header);
        t.beginStruct();
        try t.fieldI32(1, @backingInt(metadata.PageType.data_page));
        try t.fieldI32(2, @intCast(body.len));
        try t.fieldI32(3, @intCast(compressed.len));
        try t.fieldStruct(5);
        try t.fieldI32(1, @intCast(count));
        try t.fieldI32(2, @backingInt(encoding));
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
        c.page_plain = 0;
    }

    /// `body` compressed with the file's codec, in `packed_body`.
    fn compress(e: *Encoder, body: []const u8) Error![]const u8 {
        switch (e.options.codec) {
            .snappy => {
                try e.packed_body.resize(e.gpa, snappy.maxEncodedLen(body.len));
                return e.packed_body.items[0..snappy.encode(e.packed_body.items, body)];
            },
            .lz4_raw => {
                try e.packed_body.resize(e.gpa, lz4.maxEncodedLen(body.len));
                return e.packed_body.items[0..lz4.encode(e.packed_body.items, body)];
            },
        }
    }

    /// Appends the dictionary page of `c`'s chunk, header and compressed
    /// body, to `out`; returns its bytes (header included), uncompressed
    /// and compressed.
    fn dictionaryPage(e: *Encoder, c: *Column, out: *std.ArrayList(u8)) Error!struct { i64, i64 } {
        const gpa = e.gpa;
        const body = c.dict.bytes.items;
        const compressed = try e.compress(body);
        const before = out.items.len;
        var t: thrift.Writer = .init(gpa, out);
        t.beginStruct();
        try t.fieldI32(1, @backingInt(metadata.PageType.dictionary_page));
        try t.fieldI32(2, @intCast(body.len));
        try t.fieldI32(3, @intCast(compressed.len));
        try t.fieldStruct(7);
        try t.fieldI32(1, @intCast(c.dict.count));
        try t.fieldI32(2, @backingInt(metadata.Encoding.plain));
        try t.endStruct();
        try t.endStruct();
        const header_len = out.items.len - before;
        try out.appendSlice(gpa, compressed);
        return .{ @intCast(header_len + body.len), @intCast(out.items.len - before) };
    }
};

/// What the file holds of one column so far.
const FileColumn = struct {
    values: i64 = 0,
    size: i64 = 0,
    stats: Stats = .{},
};

/// A Parquet file (design D5 of copy-to, D2 of parallel-writes): row
/// groups are appended in order, either encoded by the writer's own
/// `enc` (the `append*` functions and `endRows`, which writes a full row
/// group) or encoded elsewhere (`addGroup`).
pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    specs: []const ColumnSpec,
    created_by: []const u8,
    options: Options,
    enc: Encoder,
    /// The row group `enc` encodes into.
    group: Group,
    files: []FileColumn,
    /// Bytes written to `out` so far.
    pos: u64 = 0,
    /// Rows of the file.
    total_rows: i64 = 0,
    /// Each finished row group's `RowGroup` struct, serialized.
    row_groups: std.ArrayList(u8) = .empty,
    row_group_count: usize = 0,

    /// Writes the magic bytes; `specs` and `created_by` must outlive the
    /// writer.
    pub fn init(gpa: std.mem.Allocator, out: *std.Io.Writer, specs: []const ColumnSpec, created_by: []const u8, options: Options) Error!Writer {
        var enc = try Encoder.init(gpa, specs, options);
        errdefer enc.deinit();
        var group = try Group.init(gpa, specs.len);
        errdefer group.deinit(gpa);
        const files = try gpa.alloc(FileColumn, specs.len);
        for (files) |*f| f.* = .{};
        var w: Writer = .{ .gpa = gpa, .out = out, .specs = specs, .created_by = created_by, .options = options, .enc = enc, .group = group, .files = files };
        errdefer w.deinit();
        try w.write("PAR1");
        return w;
    }

    pub fn deinit(w: *Writer) void {
        for (w.files) |*f| f.stats.deinit(w.gpa);
        w.gpa.free(w.files);
        w.enc.deinit();
        w.group.deinit(w.gpa);
        w.row_groups.deinit(w.gpa);
    }

    fn write(w: *Writer, bytes: []const u8) Error!void {
        try w.out.writeAll(bytes);
        w.pos += bytes.len;
    }

    /// The whole file's statistics of column `col`; complete after
    /// `finish`.
    pub fn summary(w: *const Writer, col: usize) Summary {
        const f = &w.files[col];
        const s = &f.stats;
        const bounded = s.has and s.bytes_ok and switch (w.specs[col].type) {
            .uuid, .interval => false,
            else => true,
        };
        return .{
            .values = f.values,
            .nulls = s.null_count,
            .size = f.size,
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
        return w.enc.rowsLeft();
    }

    pub fn appendNull(w: *Writer, col: usize) Error!void {
        return w.enc.appendNull(col);
    }
    pub fn appendBool(w: *Writer, col: usize, v: bool) Error!void {
        return w.enc.appendBool(col, v);
    }
    pub fn appendI32(w: *Writer, col: usize, v: i32) Error!void {
        return w.enc.appendI32(col, v);
    }
    pub fn appendI64(w: *Writer, col: usize, v: i64) Error!void {
        return w.enc.appendI64(col, v);
    }
    pub fn appendI128(w: *Writer, col: usize, v: i128) Error!void {
        return w.enc.appendI128(col, v);
    }
    pub fn appendF32(w: *Writer, col: usize, v: f32) Error!void {
        return w.enc.appendF32(col, v);
    }
    pub fn appendF64(w: *Writer, col: usize, v: f64) Error!void {
        return w.enc.appendF64(col, v);
    }
    pub fn appendBytes(w: *Writer, col: usize, v: []const u8) Error!void {
        return w.enc.appendBytes(col, v);
    }
    pub fn appendFixed(w: *Writer, col: usize, v: []const u8) Error!void {
        return w.enc.appendFixed(col, v);
    }

    /// Ends `n` rows, every column having got one value per row; a full
    /// row group is written. `n` is at most `rowsLeft()`.
    pub fn endRows(w: *Writer, n: u32) Error!void {
        w.enc.endRows(n);
        if (w.enc.group_rows == row_group_rows) try w.flushOwn();
    }

    fn flushOwn(w: *Writer) Error!void {
        try w.enc.take(&w.group);
        try w.addGroup(&w.group);
    }

    /// Ends the file: the last row group of `enc` and the footer. `out` is
    /// not flushed.
    pub fn finish(w: *Writer) Error!void {
        if (w.enc.group_rows > 0) try w.flushOwn();
        var meta: std.ArrayList(u8) = .empty;
        defer meta.deinit(w.gpa);
        var t: thrift.Writer = .init(w.gpa, &meta);
        t.beginStruct();
        try t.fieldI32(1, 1);
        try t.fieldList(2, .@"struct", w.specs.len + 1);
        t.beginStruct();
        try t.fieldBinary(4, "schema");
        try t.fieldI32(5, @intCast(w.specs.len));
        try t.endStruct();
        for (w.specs) |s| try schemaElement(&t, s);
        try t.fieldI64(3, w.total_rows);
        try t.fieldList(4, .@"struct", w.row_group_count);
        try meta.appendSlice(w.gpa, w.row_groups.items);
        try t.fieldBinary(6, w.created_by);
        try t.endStruct();
        try w.write(meta.items);
        try w.write(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(meta.items.len))));
        try w.write("PAR1");
    }

    /// Appends the encoded row group `g` (of an encoder with the writer's
    /// specs and options; not empty) and records its metadata. Row groups
    /// of `enc` not yet ended would be out of order: the caller uses one
    /// way or the other.
    pub fn addGroup(w: *Writer, g: *const Group) Error!void {
        if (g.rows == 0) return;
        const gpa = w.gpa;
        const group_start = w.pos;
        var t: thrift.Writer = .init(gpa, &w.row_groups);
        t.beginStruct();
        try t.fieldList(1, .@"struct", w.specs.len);
        var total_uncompressed: i64 = 0;
        var total_compressed: i64 = 0;
        for (g.chunks, w.specs, w.files) |*ch, spec, *f| {
            const offset: i64 = @intCast(w.pos);
            try w.write(ch.dict_page);
            const data_offset: i64 = @intCast(w.pos);
            try w.write(ch.pages);
            total_uncompressed += ch.uncompressed;
            total_compressed += ch.compressed;
            // ColumnChunk
            t.beginStruct();
            try t.fieldI64(2, offset);
            try t.fieldStruct(3);
            try t.fieldI32(1, @backingInt(spec.type.physical()));
            try t.fieldList(2, .i32, if (ch.dictionary) 3 else 2);
            try t.listI32(@backingInt(metadata.Encoding.plain));
            try t.listI32(@backingInt(metadata.Encoding.rle));
            if (ch.dictionary) try t.listI32(@backingInt(metadata.Encoding.rle_dictionary));
            try t.fieldList(3, .binary, 1);
            try t.binary(spec.name);
            try t.fieldI32(4, @backingInt(w.options.codec.parquetCodec()));
            try t.fieldI64(5, ch.num_values);
            try t.fieldI64(6, ch.uncompressed);
            try t.fieldI64(7, ch.compressed);
            try t.fieldI64(9, data_offset);
            if (ch.dictionary) try t.fieldI64(11, offset);
            try t.fieldStruct(12);
            try t.fieldI64(3, ch.stats.null_count);
            if (ch.stats.has) try writeBounds(&t, &ch.stats, spec.type);
            try t.endStruct();
            try t.endStruct();
            try t.endStruct();
            f.values += ch.num_values;
            f.size += ch.compressed;
            try f.stats.merge(gpa, &ch.stats, spec.type);
        }
        try t.fieldI64(2, total_uncompressed);
        try t.fieldI64(3, g.rows);
        try t.fieldI64(5, @intCast(group_start));
        try t.fieldI64(6, total_compressed);
        try t.endStruct();
        w.row_group_count += 1;
        w.total_rows += g.rows;
    }
};

/// `max_value` (5) and `min_value` (6) in `PLAIN` form.
fn writeBounds(t: *thrift.Writer, s: *const Stats, ty: WriteType) Error!void {
    var min_buf: [16]u8 = undefined;
    var max_buf: [16]u8 = undefined;
    var min: []const u8 = undefined;
    var max: []const u8 = undefined;
    switch (ty.physical()) {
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
            if (ty != .decimal) return;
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

fn dictionaryFor(options: Options, t: WriteType) bool {
    return options.dictionary and t != .boolean;
}

/// The bit width of indexes below `count`, at least 1.
fn bitWidth(count: u32) u8 {
    if (count <= 2) return 1;
    return @intCast(32 - @clz(count - 1));
}

/// `values` of `width` bits (1 to 32) in the RLE/bit-packed hybrid: a run
/// of at least 8 equal values that starts at a group boundary is an RLE
/// run (the value in `ceil(width / 8)` bytes), everything else bit-packed
/// groups of 8 (the last one padded with zeros).
pub fn encodeHybrid(gpa: std.mem.Allocator, out: *std.ArrayList(u8), values: []const u32, width: u8) error{OutOfMemory}!void {
    std.debug.assert(width >= 1 and width <= 32);
    var pending: usize = 0;
    var i: usize = 0;
    while (i < values.len) {
        if ((i - pending) % 8 == 0) {
            var run: usize = 1;
            while (i + run < values.len and values[i + run] == values[i]) run += 1;
            if (run >= 8) {
                try packGroups(gpa, out, values[pending..i], width);
                try varint(gpa, out, run << 1);
                var v = values[i];
                for (0..(width + 7) / 8) |_| {
                    try out.append(gpa, @truncate(v));
                    v >>= 8;
                }
                i += run;
                pending = i;
                continue;
            }
            // No run here: the whole group goes bit-packed.
            i += @min(8, values.len - i);
            continue;
        }
        i += 1;
    }
    try packGroups(gpa, out, values[pending..], width);
}

fn packGroups(gpa: std.mem.Allocator, out: *std.ArrayList(u8), values: []const u32, width: u8) error{OutOfMemory}!void {
    if (values.len == 0) return;
    const groups = (values.len + 7) / 8;
    try varint(gpa, out, groups << 1 | 1);
    const bytes = try out.addManyAsSlice(gpa, groups * width);
    @memset(bytes, 0);
    var acc: u64 = 0;
    var bits: u6 = 0;
    var at: usize = 0;
    for (0..groups * 8) |k| {
        const v: u64 = if (k < values.len) values[k] else 0;
        acc |= v << bits;
        bits += @intCast(width);
        while (bits >= 8) {
            bytes[at] = @truncate(acc);
            at += 1;
            acc >>= 8;
            bits -= 8;
        }
    }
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
    try roundTripWith(t, specs, fill, .{});
}

fn roundTripWith(t: *file.TestFile, specs: []const ColumnSpec, fill: *const fn (w: *Writer) Error!void, options: Options) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, specs, "scratchdb test", options);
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
    for (0..w.specs.len) |c| try w.appendNull(c);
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
    var w: Writer = try .init(testing.allocator, &out.writer, &specs, "scratchdb test", .{});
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
    var w: Writer = try .init(testing.allocator, &out.writer, &.{.{ .name = "s", .type = .string }}, "scratchdb test", .{});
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

/// What a column chunk's pages are, for tests: the dictionary page's
/// number of entries (null without one) and each data page's encoding.
pub const ChunkPages = struct {
    dictionary: ?i32,
    encodings: []const metadata.Encoding,
};

/// Walks the pages of `chunk` in the file `bytes` (allocating from `a`,
/// an arena). For tests of files the writer wrote.
pub fn chunkPages(a: std.mem.Allocator, bytes: []const u8, chunk: metadata.ColumnChunk) !ChunkPages {
    var pos: usize = @intCast(chunk.dictionary_page_offset orelse chunk.data_page_offset);
    const end = pos + @as(usize, @intCast(chunk.total_compressed_size));
    var dictionary: ?i32 = null;
    var encodings: std.ArrayList(metadata.Encoding) = .empty;
    while (pos < end) {
        var r: thrift.Reader = .init(bytes[pos..end]);
        const h = try metadata.decodePageHeader(&r);
        pos += r.pos + @as(usize, @intCast(h.compressed_page_size));
        if (h.dictionary_page) |dp| dictionary = dp.num_values;
        if (h.data_page) |dp| try encodings.append(a, dp.encoding);
    }
    return .{ .dictionary = dictionary, .encodings = encodings.items };
}

const levels_mod = @import("levels.zig");

test "the hybrid encoding reads back at every bit width (table-file-layout)" {
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var values: [1000]u32 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (1..33) |w| {
        const width: u8 = @intCast(w);
        const max: u64 = (@as(u64, 1) << @intCast(w)) - 1;
        // Runs of random length, some of them long enough for RLE runs.
        var i: usize = 0;
        while (i < values.len) {
            const v: u32 = @intCast(rand.uintAtMost(u64, max));
            const run = @min(values.len - i, rand.uintAtMost(usize, 20) + 1);
            @memset(values[i..][0..run], v);
            i += run;
        }
        for (&[_]usize{ 0, 1, 7, 8, 9, 1000 }) |n| {
            out.clearRetainingCapacity();
            try encodeHybrid(testing.allocator, &out, values[0..n], width);
            var d: levels_mod.Decoder = try .init(out.items, @intCast(width));
            for (values[0..n]) |v| try testing.expectEqual(v, try d.next());
        }
    }
    // 20 equal values: one RLE run, the value in one byte.
    out.clearRetainingCapacity();
    try encodeHybrid(testing.allocator, &out, &(@as([20]u32, @splat(5))), 3);
    try testing.expectEqualSlices(u8, &.{ 40, 5 }, out.items);
}

const dict_options: Options = .{ .codec = .lz4_raw, .dictionary = true };

fn fillDictionary(w: *Writer) Error!void {
    // 3,000 rows: few distinct strings and ints (dictionary), unique
    // ints (no dictionary), booleans (never), NULLs everywhere.
    var buf: [32]u8 = undefined;
    for (0..3000) |i| {
        if (i % 10 == 0) {
            for (0..4) |c| try w.appendNull(c);
        } else {
            try w.appendBytes(0, std.fmt.bufPrint(&buf, "status {d}", .{i % 4}) catch unreachable);
            try w.appendI64(1, @intCast(i % 3));
            try w.appendI64(2, @intCast(i));
            try w.appendBool(3, i % 2 == 0);
        }
        try w.endRows(1);
    }
}

test "dictionary chunks read back; unique values fall back after the first page (table-file-layout)" {
    var t: file.TestFile = undefined;
    try roundTripWith(&t, &.{ .{ .name = "s", .type = .string }, .{ .name = "k", .type = .int64 }, .{ .name = "id", .type = .int64 }, .{ .name = "b", .type = .boolean } }, fillDictionary, dict_options);
    defer freeRoundTrip(&t);
    const a = t.arena_state.allocator();
    const rg = t.file.row_groups[0];
    for (rg.columns) |c| try testing.expectEqual(metadata.Codec.lz4_raw, c.codec);
    const s = try chunkPages(a, t.bytes, rg.columns[0]);
    try testing.expectEqual(4, s.dictionary.?);
    try testing.expectEqualSlices(metadata.Encoding, &.{.rle_dictionary}, s.encodings);
    try testing.expectEqual(3, (try chunkPages(a, t.bytes, rg.columns[1])).dictionary.?);
    const id = try chunkPages(a, t.bytes, rg.columns[2]);
    try testing.expectEqual(null, id.dictionary);
    try testing.expectEqualSlices(metadata.Encoding, &.{.plain}, id.encodings);
    try testing.expectEqual(null, (try chunkPages(a, t.bytes, rg.columns[3])).dictionary);
    const sv = try t.readAll(0, 777);
    const kv = try t.readAll(1, 500);
    const iv = try t.readAll(2, 2048);
    const bv = try t.readAll(3, 100);
    for (0..3000) |i| {
        try testing.expectEqual(i % 10 != 0, sv.valid[i]);
        if (i % 10 == 0) continue;
        var buf: [32]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "status {d}", .{i % 4}), sv.out.data.string[i].slice());
        try testing.expectEqual(@as(i64, @intCast(i % 3)), kv.out.data.i64[i]);
        try testing.expectEqual(@as(i64, @intCast(i)), iv.out.data.i64[i]);
        try testing.expectEqual(@intFromBool(i % 2 == 0), bv.out.data.boolean[i]);
    }
}

const x50 = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";

fn fillGrowing(w: *Writer) Error!void {
    // 50,000 strings of about 55 bytes, each twice in a row: the first
    // page halves its size through the dictionary, which then grows
    // beyond `dictionary_bytes`.
    var buf: [64]u8 = undefined;
    for (0..50_000) |i| {
        try w.appendBytes(0, std.fmt.bufPrint(&buf, "{s}{d}", .{ x50, i - i % 2 }) catch unreachable);
        try w.endRows(1);
    }
}

test "a dictionary beyond 1 MiB falls back to PLAIN pages (table-file-layout)" {
    var t: file.TestFile = undefined;
    try roundTripWith(&t, &.{.{ .name = "s", .type = .string }}, fillGrowing, dict_options);
    defer freeRoundTrip(&t);
    const a = t.arena_state.allocator();
    const pages = try chunkPages(a, t.bytes, t.file.row_groups[0].columns[0]);
    try testing.expect(pages.dictionary.? > 10_000 and pages.dictionary.? < 25_000);
    try testing.expectEqual(metadata.Encoding.rle_dictionary, pages.encodings[0]);
    try testing.expectEqual(metadata.Encoding.plain, pages.encodings[pages.encodings.len - 1]);
    const s = try t.readAll(0, 2048);
    var buf: [64]u8 = undefined;
    for (s.out.data.string, 0..) |v, i| {
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s}{d}", .{ x50, i - i % 2 }), v.slice());
    }
}

const test_floats = [_]f64{ 0.0, -0.0, std.math.nan(f64), 0.0, -0.0, std.math.nan(f64), 1.5, 1.5, 1.5, 1.5 };

fn fillNullsAndFloats(w: *Writer) Error!void {
    // A column of NULLs only; floats whose bits differ though they
    // compare equal (or never do): 0.0 and -0.0, NaN.
    for (0..1000) |i| {
        try w.appendNull(0);
        try w.appendF64(1, test_floats[i % test_floats.len]);
        try w.endRows(1);
    }
}

test "a column of NULLs and floats by their bits (table-file-layout)" {
    var t: file.TestFile = undefined;
    try roundTripWith(&t, &.{ .{ .name = "n", .type = .int32 }, .{ .name = "f", .type = .double } }, fillNullsAndFloats, dict_options);
    defer freeRoundTrip(&t);
    const a = t.arena_state.allocator();
    const rg = t.file.row_groups[0];
    try testing.expectEqual(null, (try chunkPages(a, t.bytes, rg.columns[0])).dictionary);
    try testing.expectEqual(4, (try chunkPages(a, t.bytes, rg.columns[1])).dictionary.?);
    const n = try t.readAll(0, 2048);
    for (n.valid) |v| try testing.expect(!v);
    const f = try t.readAll(1, 333);
    for (f.out.data.f64, 0..) |v, i| {
        const e = test_floats[i % test_floats.len];
        if (std.math.isNan(e)) {
            try testing.expect(std.math.isNan(v));
        } else {
            try testing.expectEqual(@as(u64, @bitCast(e)), @as(u64, @bitCast(v)));
        }
    }
}

test "COPY TO's defaults: Snappy and PLAIN (table-file-layout D7)" {
    var t: file.TestFile = undefined;
    try roundTrip(&t, &.{ .{ .name = "s", .type = .string }, .{ .name = "k", .type = .int64 }, .{ .name = "id", .type = .int64 }, .{ .name = "b", .type = .boolean } }, fillDictionary);
    defer freeRoundTrip(&t);
    const a = t.arena_state.allocator();
    for (t.file.row_groups[0].columns) |c| {
        try testing.expectEqual(metadata.Codec.snappy, c.codec);
        const pages = try chunkPages(a, t.bytes, c);
        try testing.expectEqual(null, pages.dictionary);
        for (pages.encodings) |e| try testing.expectEqual(metadata.Encoding.plain, e);
    }
}

/// Row `r` of the test file of `encoderBytes`: a number, a string of few
/// values, a NULL every seventh row.
fn appendEncoderRow(e: *Encoder, r: usize) Error!void {
    try e.appendI64(0, @intCast(r * 3));
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "v{d}", .{r % 1000}) catch return error.OutOfMemory;
    try e.appendBytes(1, s);
    if (r % 7 == 0) try e.appendNull(2) else try e.appendF64(2, @floatFromInt(r));
}

const encoder_specs = [_]ColumnSpec{
    .{ .name = "n", .type = .int64 },
    .{ .name = "s", .type = .string },
    .{ .name = "f", .type = .double },
};

test "row groups of separate encoders give the writer's bytes (parallel-writes D2)" {
    const rows = 2 * row_group_rows + 1000;
    for ([_]Options{ .{}, .{ .codec = .lz4_raw, .dictionary = true } }) |options| {
        // The writer's own encoder.
        var own: std.Io.Writer.Allocating = .init(testing.allocator);
        defer own.deinit();
        {
            var w: Writer = try .init(testing.allocator, &own.writer, &encoder_specs, "scratchdb test", options);
            defer w.deinit();
            var r: usize = 0;
            while (r < rows) {
                const n = @min(rows - r, w.rowsLeft());
                for (r..r + n) |k| try appendEncoderRow(&w.enc, k);
                try w.endRows(@intCast(n));
                r += n;
            }
            try w.finish();
        }
        // One encoder per row group, the groups taken first and appended
        // afterwards.
        var apart: std.Io.Writer.Allocating = .init(testing.allocator);
        defer apart.deinit();
        {
            var w: Writer = try .init(testing.allocator, &apart.writer, &encoder_specs, "scratchdb test", options);
            defer w.deinit();
            // The groups borrow their encoders' pages: all kept until the
            // groups are appended.
            var groups: [3]Group = undefined;
            var encoders: [3]Encoder = undefined;
            for (&groups, &encoders, 0..) |*g, *e, i| {
                e.* = try Encoder.init(testing.allocator, &encoder_specs, options);
                g.* = try Group.init(testing.allocator, encoder_specs.len);
                const from = i * row_group_rows;
                const to = @min(rows, from + row_group_rows);
                for (from..to) |k| try appendEncoderRow(e, k);
                e.endRows(@intCast(to - from));
                try e.take(g);
            }
            defer for (&groups, &encoders) |*g, *e| {
                g.deinit(testing.allocator);
                e.deinit();
            };
            for (&groups) |*g| try w.addGroup(g);
            try w.finish();
        }
        try testing.expectEqualSlices(u8, own.written(), apart.written());
        try testing.expectEqual(@as(usize, 3), countGroups(apart.written()));
    }
}

/// The row groups a file's footer lists.
fn countGroups(bytes: []const u8) usize {
    var t: file.TestFile = undefined;
    file.openFixture(&t, "g.parquet", bytes) catch return 0;
    defer t.deinit();
    return t.file.row_groups.len;
}
