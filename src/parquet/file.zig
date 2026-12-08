//! An opened Parquet file and its column readers (design D2, D7, D10; D3
//! and D5 of zig-parquet-file-sets).
//!
//! `File.open` checks the magic bytes, decodes the footer from the file's
//! last bytes and maps the schema; the file's data stays where it is, and
//! `File.chunkRange` says which bytes a column chunk takes. A
//! `ColumnReader` walks one column chunk's pages, given the chunk's bytes (data page v1
//! and v2, dictionary pages; uncompressed, Snappy, gzip or zstd) and decodes
//! their values in any supported encoding into arrays the caller provides
//! (design D3 to D6 of zig-parquet-encodings). Everything the file says is checked before use; errors
//! fill the diagnostic with category `io`.
const std = @import("std");
const types = @import("../types.zig");
const thrift = @import("thrift.zig");
const metadata = @import("metadata.zig");
const codec = @import("codec.zig");
const brotli_mod = @import("brotli.zig");
const levels = @import("levels.zig");
const delta = @import("delta.zig");
const dictionary = @import("dictionary.zig");
const Diagnostic = types.Diagnostic;
const StringView = types.StringView;
const Allocator = std.mem.Allocator;

pub const Error = error{ Sql, OutOfMemory };

pub const Column = metadata.Column;
pub const RowGroup = metadata.RowGroup;

/// The byte range of a column chunk in its file.
pub const Range = struct {
    offset: u64,
    len: usize,
};

/// How many of a file's last bytes are read first: footers are usually
/// smaller, so one read gets them (design D3 of zig-parquet-file-sets).
pub const tail_size = 64 * 1024;

pub const File = struct {
    /// The path as written in SQL, for messages.
    path: []const u8,
    size: u64,
    columns: []const Column,
    row_groups: []const RowGroup,

    /// How many bytes at the end of a file of `size` bytes hold the
    /// footer, its length and the magic, read from `tail`, the file's last
    /// bytes (at least 8).
    pub fn footerSize(path: []const u8, tail: []const u8, size: u64, d: *Diagnostic) Error!u64 {
        const magic = "PAR1";
        if (size < 12 or tail.len < 8 or !std.mem.eql(u8, tail[tail.len - 4 ..], magic)) {
            return d.fail(.io, "\"{s}\" is not a Parquet file", .{path});
        }
        const footer_len = std.mem.readInt(u32, tail[tail.len - 8 ..][0..4], .little);
        if (footer_len > size - 12) return corrupt(d, path, "footer length out of range");
        return @as(u64, footer_len) + 8;
    }

    /// Opens a file of `size` bytes from `tail`, its last bytes, which must
    /// include the whole footer (`footerSize`). `a` holds the metadata,
    /// which points into `tail`; `path` and `tail` must outlive the file.
    /// List types are interned in `lists` (without it, allocated in `a`).
    pub fn open(a: Allocator, path: []const u8, tail: []const u8, size: u64, lists: ?*types.ListTypes, d: *Diagnostic) Error!File {
        const magic = "PAR1";
        const footer_size = try footerSize(path, tail, size, d);
        if (footer_size > tail.len or tail.len > size) return corrupt(d, path, "the footer was not read completely");
        // The leading magic is checked when the bytes include it; chunk
        // offsets must lie after it in any case.
        if (tail.len == size and !std.mem.eql(u8, tail[0..4], magic)) {
            return d.fail(.io, "\"{s}\" is not a Parquet file", .{path});
        }
        const data_end = size - footer_size;
        var r: thrift.Reader = .init(tail[tail.len - footer_size .. tail.len - 8]);
        const meta = metadata.decodeFileMetaData(a, &r) catch |err| switch (err) {
            error.Invalid => return corrupt(d, path, r.why),
            error.OutOfMemory => return error.OutOfMemory,
        };
        var leaf_count: u32 = 0;
        const columns = metadata.mapSchema(a, &r, meta.schema, &leaf_count, lists) catch |err| switch (err) {
            error.Invalid => return corrupt(d, path, r.why),
            error.OutOfMemory => return error.OutOfMemory,
        };
        for (meta.row_groups) |rg| {
            if (rg.num_rows < 0) return corrupt(d, path, "negative number of rows");
            if (rg.columns.len != leaf_count) return corrupt(d, path, "a row group does not have one column chunk per column");
            for (rg.columns) |c| {
                if (c.num_values < 0) return corrupt(d, path, "negative number of values");
                if (c.num_values == 0) continue;
                const start = chunkStart(c);
                if (start < 4 or c.total_compressed_size < 0 or c.total_compressed_size > data_end or start > data_end - @as(u64, @intCast(c.total_compressed_size))) {
                    return corrupt(d, path, "a column chunk lies outside the file");
                }
                if (std.math.cast(usize, c.total_compressed_size) == null) return corrupt(d, path, "a column chunk is too large");
            }
        }
        return .{ .path = path, .size = size, .columns = columns, .row_groups = meta.row_groups };
    }

    /// Opens a file held completely in memory (tests, fuzzing).
    pub fn openWhole(a: Allocator, path: []const u8, bytes: []const u8, d: *Diagnostic) Error!File {
        return open(a, path, bytes, bytes.len, null, d);
    }

    /// The bytes of column `column`'s chunk in `row_group`; empty for a
    /// chunk without values (never read). Checked against the file size
    /// by `open`.
    pub fn chunkRange(f: *const File, row_group: usize, column: usize) Range {
        return f.leafRange(row_group, f.columns[column].kind.supported.leaf);
    }

    /// The bytes of leaf `leaf`'s chunk in `row_group` (the fields of a
    /// struct column are leaves of their own).
    pub fn leafRange(f: *const File, row_group: usize, leaf: u32) Range {
        const chunk = f.row_groups[row_group].columns[leaf];
        if (chunk.num_values <= 0) return .{ .offset = 0, .len = 0 };
        return .{ .offset = chunkStart(chunk), .len = @intCast(chunk.total_compressed_size) };
    }

    /// The bytes of a chunk sliced out of the whole file (tests, fuzzing).
    pub fn chunkOf(f: *const File, bytes: []const u8, row_group: usize, column: usize) []const u8 {
        const range = f.chunkRange(row_group, column);
        return bytes[@intCast(range.offset)..][0..range.len];
    }
};

fn chunkStart(c: metadata.ColumnChunk) u64 {
    if (c.dictionary_page_offset) |o| if (o >= 4 and o < c.data_page_offset) return @intCast(o);
    return if (c.data_page_offset < 0) 0 else @intCast(c.data_page_offset);
}

fn corrupt(d: *Diagnostic, path: []const u8, detail: []const u8) Error {
    return d.fail(.io, "\"{s}\" is not a valid Parquet file: {s}", .{ path, detail });
}

/// Values in an SQL type's physical layout (`SqlType.physical`).
pub const Values = union(enum) {
    boolean: []u8,
    i8: []i8,
    i16: []i16,
    i32: []i32,
    i64: []i64,
    i128: []i128,
    f32: []f32,
    f64: []f64,
    string: []StringView,
    interval: []types.Interval,
};

/// Where a column reader puts values: a validity bitmap (bits set for
/// present values; the caller clears it) and the values.
pub const Output = struct {
    validity: []u64,
    data: Values,
};

/// A batch of a list column (design D10 of binary-lists-lz4), in Arrow's
/// `ListView` layout per nesting level: `levels[0]` has one entry per row,
/// `levels[k + 1]` one per element of the lists of `levels[k]`, and the
/// elements of the innermost lists are `leaf_len` values of `leaf`.
pub const Lists = struct {
    levels: []const ListLevel,
    leaf: Output,
    leaf_len: u32,
};

pub const ListLevel = struct {
    offsets: []u32,
    sizes: []u32,
    validity: []u64,
    len: u32,
};

/// A list batch being assembled from levels.
const ListBuild = struct {
    a: Allocator,
    shape: *const metadata.ListShape,
    offsets: [][]u32 = &.{},
    sizes: [][]u32 = &.{},
    valid: [][]u64 = &.{},
    lens: []u32 = &.{},
    leaf_len: u32 = 0,
    /// Whether each leaf slot of the current page segment holds a value.
    present: std.ArrayList(bool) = .empty,

    fn depth(b: *const ListBuild) usize {
        return b.shape.present.len;
    }

    fn push(b: *ListBuild, k: usize, offset: u32) Allocator.Error!void {
        const n = b.lens[k];
        if (n == b.offsets[k].len) {
            const capacity = @max(16, n * 2);
            b.offsets[k] = try grow(u32, b.a, b.offsets[k], capacity);
            b.sizes[k] = try grow(u32, b.a, b.sizes[k], capacity);
            const words = try b.a.alloc(u64, (capacity + 63) / 64);
            @memset(words, 0);
            @memcpy(words[0..b.valid[k].len], b.valid[k]);
            b.valid[k] = words;
        }
        b.offsets[k][n] = offset;
        b.sizes[k][n] = 0;
        b.lens[k] = n + 1;
    }

    /// A new list at level `k`, its elements starting after those so far.
    fn newEntry(b: *ListBuild, k: usize) Allocator.Error!void {
        try b.push(k, if (k + 1 < b.depth()) b.lens[k + 1] else b.leaf_len);
    }

    fn last(b: *const ListBuild, k: usize) u32 {
        return b.lens[k] - 1;
    }

    fn setValid(b: *ListBuild, k: usize) void {
        const i = b.last(k);
        b.valid[k][i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    fn isValid(b: *const ListBuild, k: usize) bool {
        const i = b.last(k);
        return (b.valid[k][i / 64] >> @intCast(i % 64)) & 1 == 1;
    }

    /// One more element in the current list at level `k`: a new list at
    /// level `k + 1`, or a leaf slot.
    fn addElement(b: *ListBuild, k: usize) Allocator.Error!void {
        b.sizes[k][b.last(k)] += 1;
        if (k + 1 < b.depth()) try b.newEntry(k + 1);
    }
};

fn grow(comptime T: type, a: Allocator, old: []T, capacity: usize) Allocator.Error![]T {
    const new = try a.alloc(T, capacity);
    @memcpy(new[0..old.len], old);
    return new;
}

/// Bits needed for levels up to `max`.
fn levelWidth(max: u8) u6 {
    return if (max == 0) 0 else @intCast(std.math.log2_int(u8, max) + 1);
}

/// How values are decoded: physical type × output layout.
const Kind = enum {
    boolean,
    int32,
    int64,
    /// `INT32` values in a `BIGINT` table column.
    int32_int64,
    /// Integers with an annotation the reader checks (8/16-bit, unsigned)
    /// or widened to a decimal: read as unsigned where the annotation says
    /// so, checked against its range, then stored in the field the suffix
    /// names (`dec64`/`dec128`: scaled to the table column's decimal).
    int32_to_i8,
    int32_to_i16,
    int32_to_i32,
    int32_to_i64,
    int32_to_dec64,
    int32_to_dec128,
    int64_to_dec64,
    int64_to_dec128,
    float,
    /// `FLOAT` values in a `DOUBLE` table column.
    float_double,
    double,
    string,
    /// Binary columns (`BYTEA`): no UTF-8 check.
    bytes,
    flba_bytes,
    int32_dec64,
    int32_dec128,
    int64_dec64,
    int64_dec128,
    flba_dec64,
    flba_dec128,
    /// Dates, times and timestamps (design D10 of dates-and-times),
    /// range-checked: `INT32` days as `DATE` or (a combined schema) as
    /// `TIMESTAMP`, `INT32` milliseconds of a `TIME`, `INT64` values in the
    /// column's unit (`Column.Supported.temporal`), and `INT96`.
    int32_date,
    int32_date_ts,
    int32_time_ms,
    int64_temporal,
    int96_ts,
    /// `FIXED_LEN_BYTE_ARRAY(16)` `UUID`s (`types.uuid.fromBytes`) and
    /// `FIXED_LEN_BYTE_ARRAY(12)` intervals (months, days, milliseconds;
    /// months and days range-checked).
    flba_uuid,
    flba_interval,

    fn physical(k: Kind) metadata.PhysicalType {
        return switch (k) {
            .boolean => .boolean,
            .int32, .int32_int64, .int32_dec64, .int32_dec128 => .int32,
            .int32_to_i8, .int32_to_i16, .int32_to_i32, .int32_to_i64, .int32_to_dec64, .int32_to_dec128 => .int32,
            .int64, .int64_dec64, .int64_dec128, .int64_to_dec64, .int64_to_dec128 => .int64,
            .float, .float_double => .float,
            .double => .double,
            .string, .bytes => .byte_array,
            .flba_dec64, .flba_dec128, .flba_bytes, .flba_uuid, .flba_interval => .fixed_len_byte_array,
            .int32_date, .int32_date_ts, .int32_time_ms => .int32,
            .int64_temporal => .int64,
            .int96_ts => .int96,
        };
    }

    /// The `Values` field values of this kind go to.
    fn field(k: Kind) std.meta.Tag(Values) {
        return switch (k) {
            .boolean => .boolean,
            .int32_to_i8 => .i8,
            .int32_to_i16 => .i16,
            .int32, .int32_to_i32, .int32_date => .i32,
            .int32_date_ts, .int32_time_ms, .int64_temporal, .int96_ts => .i64,
            .int64, .int32_int64, .int32_to_i64, .int32_dec64, .int64_dec64, .flba_dec64, .int32_to_dec64, .int64_to_dec64 => .i64,
            .int32_dec128, .int64_dec128, .flba_dec128, .int32_to_dec128, .int64_to_dec128, .flba_uuid => .i128,
            .flba_interval => .interval,
            .float => .f32,
            .float_double, .double => .f64,
            .string, .bytes, .flba_bytes => .string,
        };
    }
};

/// The element type of a `Values` field.
fn Elem(comptime field: std.meta.Tag(Values)) type {
    return std.meta.Elem(@FieldType(Values, @tagName(field)));
}

/// A physical type's values as decoded, before conversion to the output.
fn Raw(comptime p: metadata.PhysicalType) type {
    return switch (p) {
        .boolean => bool,
        .int32 => i32,
        .int64 => i64,
        .float => f32,
        .double => f64,
        else => []const u8,
    };
}

/// How the current page's values are encoded (design D6).
const ValueDecoder = union(enum) {
    plain,
    dictionary: dictionary.Indices,
    rle_boolean: levels.Decoder,
    delta_binary: delta.BinaryDecoder,
    delta_length: delta.LengthDecoder,
    delta_byte_array: delta.PrefixDecoder,
    byte_stream_split: struct { n: usize, index: usize = 0, width: usize },
};

/// Whether a value decoder applies to a physical type (design D5).
fn applies(tag: std.meta.Tag(ValueDecoder), p: metadata.PhysicalType) bool {
    return switch (tag) {
        .plain, .dictionary => true,
        .rle_boolean => p == .boolean,
        .delta_binary => p == .int32 or p == .int64,
        .delta_length => p == .byte_array,
        .delta_byte_array => p == .byte_array or p == .fixed_len_byte_array,
        .byte_stream_split => p == .int32 or p == .int64 or p == .float or p == .double or p == .fixed_len_byte_array,
    };
}

/// A column chunk's dictionary: its values decoded once, in the output
/// layout, and the decompressed page they may point into.
const Dictionary = struct {
    values: Values,
    len: u32,
    page: ?[]u8,
};

/// Reads one column chunk of one row group, page by page.
pub const ColumnReader = struct {
    file: *const File,
    name: []const u8,
    column: Column.Supported,
    kind: Kind,
    /// 10^precision for decimals: values must be smaller in magnitude.
    decimal_limit: i128 = 0,
    /// For decimals read into a table column of a larger scale: 10^(scale
    /// difference), multiplied into every value.
    scale_factor: i128 = 1,
    /// For the `*_to_*` kinds: whether raw values are unsigned, and the
    /// range the column's integer annotation allows.
    unsigned: bool = false,
    int_min: i128 = 0,
    int_max: i128 = 0,
    codec: metadata.Codec,
    /// The dictionary for Brotli pages, set by whoever opens the reader.
    brotli: ?*brotli_mod.Dictionary = null,
    gpa: Allocator,
    d: *Diagnostic,
    /// The chunk's bytes (`File.chunkRange`); the caller keeps them alive
    /// while the reader and the values read from it are used.
    chunk: []const u8,
    /// Next page header and the end of the chunk, in `chunk`.
    pos: usize,
    end: usize,
    chunk_values_left: i64,
    /// Whether a data page has been read (a dictionary page must come first).
    seen_data_page: bool = false,
    dictionary: ?Dictionary = null,
    /// The current page: values (NULLs included) left and in total, present
    /// values read, and the NULL count a v2 header declares.
    page_left: u32 = 0,
    page_values: u32 = 0,
    page_present: u32 = 0,
    page_nulls: ?u32 = null,
    /// Whether the current page has definition levels (optional columns).
    has_levels: bool = false,
    def_levels: levels.Decoder = undefined,
    values: []const u8 = &.{},
    value_pos: usize = 0,
    decoder: ValueDecoder = .plain,
    /// The current page's decompressed bytes, owned.
    page_buf: ?[]u8 = null,
    /// Long `DELTA_BYTE_ARRAY` strings, copied so they outlive the page
    /// (`rebuilt_used` bytes of `rebuilt` are taken).
    rebuilt: ?[]u8 = null,
    rebuilt_used: usize = 0,
    /// Buffers batches may still reference: finished pages and full
    /// `rebuilt` buffers.
    retired: std.ArrayList([]u8) = .empty,
    /// One `FIXED_LEN_BYTE_ARRAY` value gathered from `BYTE_STREAM_SPLIT`.
    gathered: [16]u8 = undefined,
    /// For a list column: its levels, the current page's repetition
    /// levels, the next (repetition, definition) pair when already decoded
    /// (the start of the next batch's first row), and while values are
    /// decoded, which leaf slots hold one.
    shape: ?*const metadata.ListShape = null,
    rep_levels: levels.Decoder = undefined,
    pending: ?Level = null,
    list_present: ?[]const bool = null,
    list_pos: usize = 0,
    /// Whether a row has been read from the chunk (the first repetition
    /// level must be 0).
    started_rows: bool = false,
    /// While `readLevels` runs: where each value's definition level goes
    /// (struct fields, design D6 of structs).
    levels_out: ?[]u8 = null,
    levels_pos: usize = 0,

    const Level = struct { rep: u32, def: u32 };

    /// A reader of column `column` in `row_group` over `chunk`, the bytes
    /// `File.chunkRange` names, producing values of type `output`: the
    /// column's own type, or a wider one (`BIGINT` for `INTEGER`, a decimal
    /// with at least as many integer digits and as large a scale).
    pub fn init(file: *const File, column: usize, row_group: usize, chunk: []const u8, output: types.SqlType, gpa: Allocator, d: *Diagnostic) Error!ColumnReader {
        const col = file.columns[column];
        return initLeaf(file, col.name, col.kind.supported, row_group, chunk, output, gpa, d);
    }

    /// A reader of one leaf `s` (a column, or a field of a struct column
    /// named `name`) in `row_group` over `chunk` (`File.leafRange`).
    pub fn initLeaf(file: *const File, name: []const u8, leaf_column: metadata.Column.Supported, row_group: usize, chunk: []const u8, output: types.SqlType, gpa: Allocator, d: *Diagnostic) Error!ColumnReader {
        // A list column is read as its leaf, into its leaf type.
        var s = leaf_column;
        s.type = s.type.leaf();
        const rg = file.row_groups[row_group];
        const meta = rg.columns[s.leaf];
        if (meta.type != s.physical) return corrupt(d, file.path, "a column chunk's type differs from the schema");
        if (if (s.list != null) meta.num_values < rg.num_rows else meta.num_values != rg.num_rows) {
            return corrupt(d, file.path, "a column chunk's number of values differs from its row group's");
        }
        const kind = kindOf(s, output.leaf()) orelse
            return d.fail(.internal, "column \"{s}\" of \"{s}\" cannot be read as {f}", .{ name, file.path, output });
        var r: ColumnReader = .{
            .file = file,
            .name = name,
            .column = s,
            .kind = kind,
            .codec = meta.codec,
            .gpa = gpa,
            .d = d,
            .chunk = chunk,
            .pos = 0,
            .end = 0,
            .chunk_values_left = meta.num_values,
            .shape = s.list,
        };
        const leaf_output = output.leaf();
        r.unsigned = s.integer.isUnsigned();
        r.int_min = s.integer.min();
        r.int_max = s.integer.max();
        if (s.type == .decimal) {
            r.decimal_limit = std.math.pow(i128, 10, s.type.decimal.precision);
            r.scale_factor = std.math.pow(i128, 10, leaf_output.decimal.scale - s.type.decimal.scale);
        } else if (leaf_output == .decimal) {
            r.scale_factor = std.math.pow(i128, 10, leaf_output.decimal.scale);
        }
        if (meta.num_values == 0) return r;
        if (!codec.supported(meta.codec)) {
            return r.failUnsupported("compression codec {s}", .{meta.codec.name()});
        }
        if (chunk.len != @as(u64, @intCast(meta.total_compressed_size))) return corrupt(d, file.path, "internal: a column chunk of the wrong size");
        r.end = chunk.len;
        return r;
    }

    /// A reader over a file held completely in memory, producing the
    /// column's own type (tests, fuzzing).
    pub fn initWhole(file: *const File, bytes: []const u8, column: usize, row_group: usize, gpa: Allocator, d: *Diagnostic) Error!ColumnReader {
        return init(file, column, row_group, file.chunkOf(bytes, row_group, column), file.columns[column].kind.supported.type, gpa, d);
    }

    pub fn deinit(r: *ColumnReader) void {
        r.endPage() catch {};
        if (r.rebuilt) |b| r.gpa.free(b);
        r.rebuilt = null;
        r.releaseRetired();
        r.retired.deinit(r.gpa);
        if (r.dictionary) |dict| {
            freeValues(r.gpa, dict.values);
            if (dict.page) |p| r.gpa.free(p);
        }
        r.dictionary = null;
    }

    /// Frees pages finished before the last `read`; call once nothing
    /// references the values read so far.
    pub fn releaseRetired(r: *ColumnReader) void {
        for (r.retired.items) |b| r.gpa.free(b);
        r.retired.clearRetainingCapacity();
    }

    fn failUnsupported(r: *ColumnReader, comptime what: []const u8, args: anytype) Error {
        const detail = try std.fmt.allocPrint(r.d.arena, what, args);
        return r.d.fail(.io, "\"{s}\": column \"{s}\" uses {s}, which is not supported yet", .{ r.file.path, r.name, detail });
    }

    /// A date, time or timestamp outside its type's range (decided
    /// 2026-12-03): `execution`, naming the column.
    fn failRange(r: *ColumnReader) Error {
        return r.d.fail(.execution, "\"{s}\": column \"{s}\" has a value out of range for {f}", .{ r.file.path, r.name, r.column.type });
    }

    fn failCorrupt(r: *ColumnReader, detail: []const u8) Error {
        return r.d.fail(.io, "\"{s}\" is not a valid Parquet file: column \"{s}\": {s}", .{ r.file.path, r.name, detail });
    }

    /// Reads the next `n` values into `out` at slots `at..at + n`, and
    /// each one's definition level into `levels[0..n]`.
    pub fn readLevels(r: *ColumnReader, n: u32, out: Output, at: u32, lv: []u8) Error!void {
        r.levels_out = lv;
        r.levels_pos = 0;
        defer r.levels_out = null;
        try r.read(n, out, at);
    }

    /// Reads the next `n` values into `out` at slots `at..at + n`.
    pub fn read(r: *ColumnReader, n: u32, out: Output, at: u32) Error!void {
        var done: u32 = 0;
        while (done < n) {
            if (r.page_left == 0) try r.nextPage();
            const count = @min(n - done, r.page_left);
            switch (r.kind) {
                inline else => |k| switch (r.decoder) {
                    inline else => |_, tag| try r.decode(k, tag, count, out, at + done),
                },
            }
            done += count;
            r.page_left -= count;
            if (r.page_left == 0) try r.finishPage();
        }
    }

    /// Reads the next `n` rows of a list column (design D10 of
    /// binary-lists-lz4), allocating the batch's levels and values in `a`.
    /// A row's values may continue on the next page; reading stops before
    /// the value that starts row `n + 1`, which stays for the next call.
    pub fn readLists(r: *ColumnReader, a: Allocator, n: u32) Error!Lists {
        const shape = r.shape orelse return r.failCorrupt("internal: lists read from a flat column");
        const depth = shape.present.len;
        var b: ListBuild = .{ .a = a, .shape = shape };
        b.offsets = try a.alloc([]u32, depth);
        b.sizes = try a.alloc([]u32, depth);
        b.valid = try a.alloc([]u64, depth);
        b.lens = try a.alloc(u32, depth);
        for (b.offsets, b.sizes, b.valid, b.lens) |*o, *z, *v, *l| {
            o.* = &.{};
            z.* = &.{};
            v.* = &.{};
            l.* = 0;
        }
        var leaf: Output = .{ .validity = &.{}, .data = try allocValues(a, r.kind.field(), 0) };
        var segment_start: u32 = 0;
        var rows: u32 = 0;
        while (true) {
            if (r.pending == null) {
                if (r.page_left == 0) {
                    // The page's values go before the page is released.
                    try r.flushLeaf(&b, &leaf, &segment_start);
                    try r.finishPage();
                    if (r.chunk_values_left <= 0) break;
                    try r.nextPage();
                    continue;
                }
                r.pending = try r.nextLevels(shape);
            }
            const lv = r.pending.?;
            if (lv.rep == 0) {
                if (rows == n) break;
                rows += 1;
            } else if (rows == 0 and b.lens[0] == 0 and !r.started_rows) {
                return r.failCorrupt("the first repetition level of a column chunk is not 0");
            }
            r.pending = null;
            r.started_rows = true;
            try r.assemble(&b, lv);
        }
        try r.flushLeaf(&b, &leaf, &segment_start);
        if (rows != n) return r.failCorrupt("fewer rows in pages than the row group declares");
        const result = try a.alloc(ListLevel, depth);
        for (result, b.offsets, b.sizes, b.valid, b.lens) |*l, o, z, v, len| {
            l.* = .{ .offsets = o, .sizes = z, .validity = v, .len = len };
        }
        return .{ .levels = result, .leaf = leaf, .leaf_len = b.leaf_len };
    }

    /// The next (repetition, definition) pair of the current page.
    fn nextLevels(r: *ColumnReader, shape: *const metadata.ListShape) Error!Level {
        const rep = r.rep_levels.next() catch return r.failCorrupt("invalid repetition levels");
        const def = r.def_levels.next() catch return r.failCorrupt("invalid definition levels");
        if (rep > shape.present.len) return r.failCorrupt("a repetition level exceeds the column's nesting");
        if (def > shape.max_def) return r.failCorrupt("a definition level exceeds the column's maximum");
        r.page_left -= 1;
        return .{ .rep = rep, .def = def };
    }

    /// One value's levels into the lists (the Dremel assembly): a
    /// repetition level of 0 starts a row; otherwise the list at level
    /// `rep - 1` gets an element. Below that, the definition level says
    /// where the lists end: NULL, empty, or holding an element.
    fn assemble(r: *ColumnReader, b: *ListBuild, lv: Level) Error!void {
        const shape = b.shape;
        const depth = b.depth();
        var k: usize = 0;
        if (lv.rep == 0) {
            try b.newEntry(0);
        } else {
            const p: usize = lv.rep - 1;
            if (b.lens[p] == 0 or !b.isValid(p) or b.sizes[p][b.last(p)] == 0 or lv.def <= shape.present[p]) {
                return r.failCorrupt("a repetition level continues a list that has no elements");
            }
            try b.addElement(p);
            if (p + 1 == depth) return r.leafSlot(b, lv.def);
            k = p + 1;
        }
        while (true) {
            if (lv.def < shape.present[k]) return;
            b.setValid(k);
            if (lv.def == shape.present[k]) return;
            try b.addElement(k);
            if (k + 1 == depth) return r.leafSlot(b, lv.def);
            k += 1;
        }
    }

    fn leafSlot(r: *ColumnReader, b: *ListBuild, def: u32) Error!void {
        const shape = b.shape;
        const is_value = def == shape.max_def;
        if (!is_value and !(shape.element_optional and def + 1 == shape.max_def)) {
            return r.failCorrupt("a definition level between a list and its element");
        }
        try b.present.append(b.a, is_value);
        b.leaf_len = std.math.add(u32, b.leaf_len, 1) catch return error.OutOfMemory;
    }

    /// Decodes the values of the leaf slots assembled since the last
    /// flush, from the current page.
    fn flushLeaf(r: *ColumnReader, b: *ListBuild, leaf: *Output, segment_start: *u32) Error!void {
        const count: u32 = @intCast(b.present.items.len);
        if (count == 0) return;
        const need = segment_start.* + count;
        const have: usize = switch (leaf.data) {
            inline else => |x| x.len,
        };
        if (need > have) {
            const capacity = @max(need, have * 2, 64);
            const values = try allocValues(b.a, r.kind.field(), capacity);
            switch (leaf.data) {
                inline else => |old, tag| @memcpy(@field(values, @tagName(tag))[0..segment_start.*], old[0..segment_start.*]),
            }
            const validity = try b.a.alloc(u64, (capacity + 63) / 64);
            @memset(validity, 0);
            @memcpy(validity[0..leaf.validity.len], leaf.validity);
            leaf.* = .{ .validity = validity, .data = values };
        }
        r.list_present = b.present.items;
        r.list_pos = 0;
        defer r.list_present = null;
        switch (r.kind) {
            inline else => |k| switch (r.decoder) {
                inline else => |_, tag| try r.decode(k, tag, count, leaf.*, segment_start.*),
            },
        }
        segment_start.* = need;
        b.present.clearRetainingCapacity();
    }

    /// Releases the current page: its buffer is retired (batches may point
    /// into it), its decoder's state freed.
    fn endPage(r: *ColumnReader) Allocator.Error!void {
        switch (r.decoder) {
            .delta_byte_array => |*p| p.deinit(r.gpa),
            else => {},
        }
        r.decoder = .plain;
        if (r.page_buf) |b| {
            r.page_buf = null;
            r.retired.append(r.gpa, b) catch |err| {
                r.gpa.free(b);
                return err;
            };
        }
    }

    /// Checks what can only be checked once a page's values are read.
    fn finishPage(r: *ColumnReader) Error!void {
        if (r.page_nulls) |nulls| {
            if (r.page_values - r.page_present != nulls) return r.failCorrupt("a page's number of NULLs differs from its header");
        }
        switch (r.decoder) {
            .byte_stream_split => |b| if (b.index != b.n) return r.failCorrupt("a page holds more values than it declares"),
            else => {},
        }
    }

    fn nextPage(r: *ColumnReader) Error!void {
        try r.endPage();
        while (true) {
            if (r.chunk_values_left <= 0 or r.pos >= r.end) return r.failCorrupt("fewer values in pages than the column chunk declares");
            var tr: thrift.Reader = .init(r.chunk[r.pos..r.end]);
            const h = metadata.decodePageHeader(&tr) catch return r.failCorrupt(tr.why);
            const body_start = r.pos + tr.pos;
            const size: usize = @intCast(h.compressed_page_size);
            if (size > r.end - body_start) return r.failCorrupt("a page extends beyond its column chunk");
            const body = r.chunk[body_start..][0..size];
            r.pos = body_start + size;
            switch (h.type) {
                .data_page => if (try r.startPageV1(h, body)) return,
                .data_page_v2 => if (try r.startPageV2(h, body)) return,
                .dictionary_page => try r.readDictionary(h, body),
                .index_page => {},
                _ => return r.failUnsupported("page type {d}", .{@backingInt(h.type)}),
            }
        }
    }

    /// `src` decompressed to `len` bytes; the buffer is stored in `slot`.
    fn decompress(r: *ColumnReader, src: []const u8, len: usize, slot: *?[]u8) Error![]const u8 {
        if (r.codec == .uncompressed) return src;
        var words: ?[]const u8 = null;
        if (r.codec == .brotli) {
            const dict = r.brotli orelse return r.d.fail(.internal, "no dictionary for Brotli pages", .{});
            words = dict.get() catch |err| switch (err) {
                error.Corrupt => return r.d.fail(.internal, "the embedded Brotli dictionary is corrupt", .{}),
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        const buf = codec.decompress(r.gpa, r.codec, src, len, words) catch |err| switch (err) {
            error.Corrupt => {
                const detail = try std.fmt.allocPrint(r.d.arena, "invalid {s} data", .{r.codec.name()});
                return r.failCorrupt(detail);
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        slot.* = buf;
        return buf;
    }

    /// A data page of format version 1 (design D3); false for a page
    /// without values.
    fn startPageV1(r: *ColumnReader, h: metadata.PageHeader, body: []const u8) Error!bool {
        const dp = h.data_page orelse return r.failCorrupt("a data page has no data page header");
        if (dp.num_values > r.chunk_values_left) return r.failCorrupt("more values in pages than the column chunk declares");
        r.seen_data_page = true;
        if (dp.num_values == 0) return false;
        var data = try r.decompress(body, @intCast(h.uncompressed_page_size), &r.page_buf);
        if (r.shape) |shape| {
            // Repetition levels, then definition levels, each with a
            // 4-byte length.
            r.has_levels = false;
            r.rep_levels = try r.levelSection(&data, levelWidth(@intCast(shape.present.len)), "repetition");
            if (dp.definition_level_encoding != .rle) {
                return r.failUnsupported("definition level encoding {f}", .{dp.definition_level_encoding});
            }
            r.def_levels = try r.levelSection(&data, levelWidth(shape.max_def), "definition");
            try r.startValues(dp.encoding, data, @intCast(dp.num_values), null);
            return true;
        }
        r.has_levels = r.column.max_def > 0;
        if (r.has_levels) {
            // Repetition levels never occur (flat columns), so their
            // encoding is ignored; old writers name BIT_PACKED there.
            if (dp.definition_level_encoding != .rle) {
                return r.failUnsupported("definition level encoding {f}", .{dp.definition_level_encoding});
            }
            if (data.len < 4) return r.failCorrupt("a page is too short for its definition levels");
            const len = std.mem.readInt(u32, data[0..4], .little);
            if (len > data.len - 4) return r.failCorrupt("definition levels extend beyond their page");
            r.def_levels = levels.Decoder.init(data[4..][0..len], levelWidth(r.column.max_def)) catch return r.failCorrupt("invalid definition levels");
            data = data[4 + len ..];
        }
        try r.startValues(dp.encoding, data, @intCast(dp.num_values), null);
        return true;
    }

    /// A section of levels with a 4-byte length at the start of `data`,
    /// which moves past it.
    fn levelSection(r: *ColumnReader, data: *[]const u8, width: u6, comptime what: []const u8) Error!levels.Decoder {
        if (data.len < 4) return r.failCorrupt("a page is too short for its " ++ what ++ " levels");
        const len = std.mem.readInt(u32, data.*[0..4], .little);
        if (len > data.len - 4) return r.failCorrupt(what ++ " levels extend beyond their page");
        const dec = levels.Decoder.init(data.*[4..][0..len], width) catch return r.failCorrupt("invalid " ++ what ++ " levels");
        data.* = data.*[4 + len ..];
        return dec;
    }

    /// A data page of format version 2 (design D3): levels before the
    /// values, outside compression.
    fn startPageV2(r: *ColumnReader, h: metadata.PageHeader, body: []const u8) Error!bool {
        const v = h.data_page_v2 orelse return r.failCorrupt("a data page has no data page header");
        if (v.num_values > r.chunk_values_left) return r.failCorrupt("more values in pages than the column chunk declares");
        r.seen_data_page = true;
        if (v.num_values == 0) return false;
        if (r.shape == null and v.num_rows != v.num_values) return r.failCorrupt("a data page's number of rows differs from its number of values");
        if (v.num_nulls > v.num_values) return r.failCorrupt("a data page has more NULLs than values");
        // Flat columns have no repetition levels; some writers still store
        // a few bytes of them (rle_boolean_encoding), which are skipped.
        const rep_len: usize = @intCast(v.repetition_levels_byte_length);
        const def_len: usize = @intCast(v.definition_levels_byte_length);
        const levels_len = rep_len + def_len;
        if (levels_len > body.len or levels_len > h.uncompressed_page_size) return r.failCorrupt("levels extend beyond their page");
        const section = body[levels_len..];
        const values_size: usize = @as(usize, @intCast(h.uncompressed_page_size)) - levels_len;
        const data: []const u8 = if (!v.is_compressed or r.codec == .uncompressed)
            section
        else if (section.len == 0) blk: {
            // An empty compressed section is not decompressed (it is not
            // a valid stream for every codec).
            if (values_size != 0) return r.failCorrupt("a page has no values section");
            break :blk &.{};
        } else try r.decompress(section, values_size, &r.page_buf);
        if (r.shape) |shape| {
            r.has_levels = false;
            r.rep_levels = levels.Decoder.init(body[0..rep_len], levelWidth(@intCast(shape.present.len))) catch return r.failCorrupt("invalid repetition levels");
            r.def_levels = levels.Decoder.init(body[rep_len..levels_len], levelWidth(shape.max_def)) catch return r.failCorrupt("invalid definition levels");
        } else {
            r.has_levels = r.column.max_def > 0;
            if (r.has_levels) {
                r.def_levels = levels.Decoder.init(body[rep_len..levels_len], levelWidth(r.column.max_def)) catch return r.failCorrupt("invalid definition levels");
            }
        }
        try r.startValues(v.encoding, data, @intCast(v.num_values), @intCast(v.num_nulls));
        return true;
    }

    fn startValues(r: *ColumnReader, encoding: metadata.Encoding, data: []const u8, num_values: u32, nulls: ?u32) Error!void {
        r.values = data;
        r.value_pos = 0;
        r.decoder = try r.valueDecoder(encoding, data, num_values);
        r.page_left = num_values;
        r.page_values = num_values;
        r.page_present = 0;
        r.page_nulls = nulls;
        r.chunk_values_left -= num_values;
    }

    /// The decoder for a page's values (design D5).
    fn valueDecoder(r: *ColumnReader, encoding: metadata.Encoding, data: []const u8, num_values: u32) Error!ValueDecoder {
        const p = r.column.physical;
        const tag: std.meta.Tag(ValueDecoder) = switch (encoding) {
            .plain => .plain,
            .plain_dictionary, .rle_dictionary => .dictionary,
            .rle => .rle_boolean,
            .delta_binary_packed => .delta_binary,
            .delta_length_byte_array => .delta_length,
            .delta_byte_array => .delta_byte_array,
            .byte_stream_split => .byte_stream_split,
            else => return r.failUnsupported("encoding {f}", .{encoding}),
        };
        if (!applies(tag, p)) return r.failUnsupported("encoding {f} for {s}", .{ encoding, p.name() });
        const bad = "invalid encoded values";
        return switch (tag) {
            .plain => .plain,
            .dictionary => {
                const dict = r.dictionary orelse return r.failCorrupt("a dictionary-encoded page without a dictionary page");
                return .{ .dictionary = dictionary.Indices.init(data, dict.len) catch return r.failCorrupt("invalid dictionary indices") };
            },
            .rle_boolean => {
                if (data.len < 4) return r.failCorrupt("a page is too short for its values");
                const len = std.mem.readInt(u32, data[0..4], .little);
                if (len > data.len - 4) return r.failCorrupt("values extend beyond their page");
                return .{ .rle_boolean = levels.Decoder.init(data[4..][0..len], 1) catch return r.failCorrupt(bad) };
            },
            .delta_binary => {
                const dec = delta.BinaryDecoder.init(data) catch return r.failCorrupt(bad);
                if (dec.count() > num_values) return r.failCorrupt(bad);
                return .{ .delta_binary = dec };
            },
            .delta_length => .{ .delta_length = delta.LengthDecoder.init(data, num_values) catch return r.failCorrupt(bad) },
            .delta_byte_array => .{ .delta_byte_array = delta.PrefixDecoder.init(data, num_values) catch return r.failCorrupt(bad) },
            .byte_stream_split => {
                const width: usize = switch (p) {
                    .int32, .float => 4,
                    .int64, .double => 8,
                    else => r.column.type_length,
                };
                if (width == 0 or data.len % width != 0) return r.failCorrupt("byte-stream-split values do not fill their page");
                return .{ .byte_stream_split = .{ .n = data.len / width, .width = width } };
            },
        };
    }

    /// The chunk's dictionary page (design D4): decoded once, with the
    /// `PLAIN` decoder, into the output layout.
    fn readDictionary(r: *ColumnReader, h: metadata.PageHeader, body: []const u8) Error!void {
        if (r.dictionary != null or r.seen_data_page) return r.failCorrupt("a dictionary page that is not the column chunk's first page");
        const dp = h.dictionary_page orelse return r.failCorrupt("a dictionary page has no dictionary page header");
        if (dp.encoding != .plain and dp.encoding != .plain_dictionary) {
            return r.failUnsupported("dictionary encoding {f}", .{dp.encoding});
        }
        var page: ?[]u8 = null;
        errdefer if (page) |b| r.gpa.free(b);
        const data = try r.decompress(body, @intCast(h.uncompressed_page_size), &page);
        const n: u32 = @intCast(dp.num_values);
        // Every value takes at least one bit: no allocation beyond the page.
        if (n > data.len * 8) return r.failCorrupt("a dictionary page has fewer values than it declares");
        const values = try allocValues(r.gpa, r.kind.field(), n);
        errdefer freeValues(r.gpa, values);
        const validity = try r.gpa.alloc(u64, (n + 63) / 64);
        defer r.gpa.free(validity);
        r.values = data;
        r.value_pos = 0;
        r.has_levels = false;
        r.decoder = .plain;
        switch (r.kind) {
            inline else => |k| try r.decode(k, .plain, n, .{ .validity = validity, .data = values }, 0),
        }
        r.dictionary = .{ .values = values, .len = n, .page = page };
    }

    fn present(r: *ColumnReader) Error!bool {
        if (r.list_present) |buf| {
            if (r.list_pos >= buf.len) return r.failCorrupt("internal: more list values than slots");
            r.list_pos += 1;
            return buf[r.list_pos - 1];
        }
        if (!r.has_levels) {
            if (r.levels_out) |out| {
                out[r.levels_pos] = 0;
                r.levels_pos += 1;
            }
            return true;
        }
        const level = r.def_levels.next() catch return r.failCorrupt("invalid definition levels");
        if (level > r.column.max_def) return r.failCorrupt("a definition level exceeds the column's maximum");
        if (r.levels_out) |out| {
            out[r.levels_pos] = @intCast(level);
            r.levels_pos += 1;
        }
        return level == r.column.max_def;
    }

    fn bytesOf(r: *ColumnReader, len: usize) Error![]const u8 {
        if (len > r.values.len - r.value_pos) return r.failCorrupt("a page has fewer values than it declares");
        const bytes = r.values[r.value_pos..][0..len];
        r.value_pos += len;
        return bytes;
    }

    /// A decimal checked against the file column's precision, rescaled to
    /// the output's scale. The output type has room for the scale factor
    /// (design D5 of zig-parquet-file-sets); the multiplication is checked
    /// all the same.
    fn checkDecimal(r: *ColumnReader, v: i128) Error!i128 {
        if (v >= r.decimal_limit or v <= -r.decimal_limit) return r.failCorrupt("a decimal value exceeds its precision");
        if (r.scale_factor == 1) return v;
        return std.math.mul(i128, v, r.scale_factor) catch r.failCorrupt("internal: a rescaled decimal overflows");
    }

    /// An integer of an annotated column: read as unsigned if the annotation
    /// is, checked against its range, and scaled for a decimal output.
    fn checkInt(r: *ColumnReader, v: anytype) Error!i128 {
        const U = @Int(.unsigned, @bitSizeOf(@TypeOf(v)));
        const x: i128 = if (r.unsigned) @as(U, @bitCast(v)) else v;
        if (x < r.int_min or x > r.int_max) return r.failCorrupt("an integer value exceeds its annotation's range");
        if (r.scale_factor == 1) return x;
        return std.math.mul(i128, x, r.scale_factor) catch r.failCorrupt("internal: a rescaled integer overflows");
    }

    fn decode(r: *ColumnReader, comptime kind: Kind, comptime tag: std.meta.Tag(ValueDecoder), n: u32, out: Output, at: u32) Error!void {
        const field = comptime kind.field();
        if (out.data != field) return r.failCorrupt("internal: output of the wrong type");
        const dst = @field(out.data, @tagName(field));
        for (at..at + n) |slot| {
            if (!try r.present()) continue;
            r.page_present += 1;
            out.validity[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
            dst[slot] = if (tag == .dictionary) try r.fromDictionary(kind) else try r.convert(kind, try r.raw(kind.physical(), tag));
        }
    }

    fn fromDictionary(r: *ColumnReader, comptime kind: Kind) Error!Elem(kind.field()) {
        const i = r.decoder.dictionary.next() catch return r.failCorrupt("invalid dictionary indices");
        const dict = r.dictionary orelse return r.failCorrupt("a dictionary-encoded page without a dictionary page");
        if (dict.values != kind.field()) return r.failCorrupt("internal: dictionary of the wrong type");
        return @field(dict.values, @tagName(kind.field()))[i];
    }

    /// The next value as its physical type stores it.
    fn raw(r: *ColumnReader, comptime p: metadata.PhysicalType, comptime tag: std.meta.Tag(ValueDecoder)) Error!Raw(p) {
        if (comptime !applies(tag, p)) return r.failCorrupt("internal: encoding for the wrong type");
        const fewer = "a page has fewer values than it declares";
        switch (tag) {
            .plain => return switch (p) {
                .boolean => {
                    // Bit-packed, LSB first; value_pos counts bits here.
                    const byte = r.value_pos / 8;
                    if (byte >= r.values.len) return r.failCorrupt(fewer);
                    const bit = (r.values[byte] >> @intCast(r.value_pos % 8)) & 1 == 1;
                    r.value_pos += 1;
                    return bit;
                },
                .int32 => std.mem.readInt(i32, (try r.bytesOf(4))[0..4], .little),
                .int64 => std.mem.readInt(i64, (try r.bytesOf(8))[0..8], .little),
                .float => @bitCast(std.mem.readInt(u32, (try r.bytesOf(4))[0..4], .little)),
                .double => @bitCast(std.mem.readInt(u64, (try r.bytesOf(8))[0..8], .little)),
                .int96 => r.bytesOf(12),
                .byte_array => {
                    const len = std.mem.readInt(u32, (try r.bytesOf(4))[0..4], .little);
                    return r.bytesOf(len);
                },
                else => r.bytesOf(r.column.type_length),
            },
            .rle_boolean => return (r.decoder.rle_boolean.next() catch return r.failCorrupt(fewer)) == 1,
            .delta_binary => {
                const v = r.decoder.delta_binary.next() catch return r.failCorrupt(fewer);
                return if (p == .int32) @bitCast(@as(u32, @truncate(v))) else @bitCast(v);
            },
            .delta_length => return r.decoder.delta_length.next() catch r.failCorrupt(fewer),
            .delta_byte_array => {
                const v = r.decoder.delta_byte_array.next(r.gpa) catch |err| switch (err) {
                    error.Invalid => return r.failCorrupt(fewer),
                    error.OutOfMemory => return error.OutOfMemory,
                };
                // The decoder reuses its buffer: long strings are copied
                // into one that outlives the batch.
                if (p == .byte_array and v.len > StringView.max_inline) return r.keep(v);
                return v;
            },
            .byte_stream_split => {
                const b = &r.decoder.byte_stream_split;
                if (b.index >= b.n) return r.failCorrupt(fewer);
                const i = b.index;
                b.index += 1;
                if (p == .fixed_len_byte_array) {
                    for (r.gathered[0..b.width], 0..) |*g, j| g.* = r.values[j * b.n + i];
                    return r.gathered[0..b.width];
                }
                var v: u64 = 0;
                for (0..b.width) |j| v |= @as(u64, r.values[j * b.n + i]) << @intCast(j * 8);
                return switch (p) {
                    .int32, .float => @bitCast(@as(u32, @truncate(v))),
                    else => @bitCast(v),
                };
            },
            .dictionary => return r.failCorrupt("internal: dictionary indices read as values"),
        }
    }

    /// Copies `v` into the reader's buffer of kept strings.
    fn keep(r: *ColumnReader, v: []const u8) Error![]const u8 {
        if (r.rebuilt == null or r.rebuilt.?.len - r.rebuilt_used < v.len) {
            if (r.rebuilt) |b| try r.retired.append(r.gpa, b[0..r.rebuilt_used]);
            r.rebuilt = null;
            r.rebuilt = try r.gpa.alloc(u8, @max(64 * 1024, v.len));
            r.rebuilt_used = 0;
        }
        const dst = r.rebuilt.?[r.rebuilt_used..][0..v.len];
        @memcpy(dst, v);
        r.rebuilt_used += v.len;
        return dst;
    }

    /// A physical value converted to the output layout, with the checks
    /// the column's SQL type needs.
    fn convert(r: *ColumnReader, comptime kind: Kind, v: Raw(kind.physical())) Error!Elem(kind.field()) {
        return switch (kind) {
            .boolean => @intFromBool(v),
            .int32, .int64, .float, .double => v,
            .int32_int64, .float_double => v,
            .int32_to_i8, .int32_to_i16, .int32_to_i32, .int32_to_i64, .int32_to_dec64, .int32_to_dec128, .int64_to_dec64, .int64_to_dec128 => {
                const x = try r.checkInt(v);
                return std.math.cast(Elem(kind.field()), x) orelse r.failCorrupt("internal: an integer does not fit its output");
            },
            .string => {
                if (!std.unicode.utf8ValidateSlice(v)) {
                    return r.d.fail(.io, "\"{s}\": column \"{s}\" contains a string that is not valid UTF-8", .{ r.file.path, r.name });
                }
                return StringView.init(v);
            },
            .bytes => StringView.init(v),
            .flba_bytes => {
                if (v.len != r.column.type_length) return r.failCorrupt("a value's length differs from its column's");
                // Delta and byte-stream-split decoders reuse their buffer.
                const reused = r.decoder == .delta_byte_array or r.decoder == .byte_stream_split;
                return StringView.init(if (reused and v.len > StringView.max_inline) try r.keep(v) else v);
            },
            .int32_dec64, .int64_dec64 => @intCast(try r.checkDecimal(v)),
            .int32_dec128, .int64_dec128 => try r.checkDecimal(v),
            .flba_dec64, .flba_dec128 => {
                if (v.len != r.column.type_length) return r.failCorrupt("a value's length differs from its column's");
                const d = try r.checkDecimal(bigEndian(v));
                return if (kind == .flba_dec64) @intCast(d) else d;
            },
            .int32_date => @intCast(metadata.temporalValue(.date, v) orelse return r.failRange()),
            .int32_date_ts => (metadata.temporalValue(.date, v) orelse return r.failRange()) * types.datetime.day_us,
            .int32_time_ms => metadata.temporalValue(.time_ms, v) orelse r.failRange(),
            .int64_temporal => metadata.temporalValue(r.column.temporal, v) orelse r.failRange(),
            .int96_ts => {
                if (v.len != 12) return r.failCorrupt("an INT96 value is not 12 bytes");
                return metadata.int96Value(v[0..12]) orelse r.failRange();
            },
            .flba_uuid => {
                if (v.len != 16) return r.failCorrupt("a value's length differs from its column's");
                return types.uuid.fromBytes(v[0..16]);
            },
            .flba_interval => {
                if (v.len != 12) return r.failCorrupt("a value's length differs from its column's");
                const months = std.mem.readInt(u32, v[0..4], .little);
                const days = std.mem.readInt(u32, v[4..8], .little);
                const millis = std.mem.readInt(u32, v[8..12], .little);
                return .{
                    .months = std.math.cast(i32, months) orelse return r.failRange(),
                    .days = std.math.cast(i32, days) orelse return r.failRange(),
                    .micros = @as(i64, millis) * 1000,
                };
            },
        };
    }
};

fn allocValues(gpa: Allocator, field: std.meta.Tag(Values), n: usize) Allocator.Error!Values {
    return switch (field) {
        inline else => |t| @unionInit(Values, @tagName(t), try gpa.alloc(Elem(t), n)),
    };
}

fn freeValues(gpa: Allocator, v: Values) void {
    switch (v) {
        inline else => |s| gpa.free(s),
    }
}

const bigEndian = metadata.bigEndian;

/// How a column of the file is decoded into values of type `output`; null
/// if `output` is not the column's type or a lossless widening of it
/// (design D8 of numeric-types): a wider integer, a decimal with room for
/// every value, `DOUBLE` for `REAL`.
fn kindOf(s: Column.Supported, output: types.SqlType) ?Kind {
    if (s.temporal != .none) {
        // A date also reads as its midnight, for a combined schema.
        if (s.type == .date and output == .timestamp) return .int32_date_ts;
        if (!s.type.eql(output)) return null;
        return switch (s.temporal) {
            .date => .int32_date,
            .time_ms => .int32_time_ms,
            .int96 => .int96_ts,
            else => .int64_temporal,
        };
    }
    const checked = s.integer != .plain;
    if (s.type == .real) return switch (output) {
        .real => .float,
        .double => .float_double,
        else => null,
    };
    if (s.type.isInteger() or (s.type == .decimal and checked)) {
        const from = s.type.asDecimal().?;
        if (output.isInteger()) {
            const to = output.asDecimal().?;
            if (to.precision < from.precision) return null;
            if (s.physical == .int64) return if (output == .bigint and !checked) .int64 else null;
            if (!checked) return if (output == .integer) .int32 else .int32_int64;
            return switch (output) {
                .tinyint => .int32_to_i8,
                .smallint => .int32_to_i16,
                .integer => .int32_to_i32,
                else => .int32_to_i64,
            };
        }
        if (output == .decimal) {
            const to = output.decimal;
            if (to.integerDigits() < from.integerDigits()) return null;
            const wide = to.precision > types.sql_type.max_small_decimal_precision;
            if (s.physical == .int64) return if (wide) .int64_to_dec128 else .int64_to_dec64;
            return if (wide) .int32_to_dec128 else .int32_to_dec64;
        }
        return null;
    }
    if (s.type.eql(output)) return switch (s.type) {
        .decimal => |dec| decimalKind(s.physical, dec),
        .boolean => .boolean,
        .double => .double,
        .varchar => .string,
        .bytea => if (s.physical == .byte_array) .bytes else .flba_bytes,
        .uuid => .flba_uuid,
        .interval => .flba_interval,
        else => null,
    };
    if (s.type == .decimal and output == .decimal) {
        const from = s.type.decimal;
        const to = output.decimal;
        if (to.scale < from.scale or to.integerDigits() < from.integerDigits()) return null;
        return decimalKind(s.physical, to);
    }
    return null;
}

fn decimalKind(physical: metadata.PhysicalType, output: types.Decimal) Kind {
    const wide = output.precision > types.sql_type.max_small_decimal_precision;
    return switch (physical) {
        .int32 => if (wide) .int32_dec128 else .int32_dec64,
        .int64 => if (wide) .int64_dec128 else .int64_dec64,
        else => if (wide) .flba_dec128 else .flba_dec64,
    };
}

// Tests

const testing = std.testing;

test "big-endian decimals" {
    try testing.expectEqual(-1, bigEndian(&.{0xff}));
    try testing.expectEqual(258, bigEndian(&.{ 0x01, 0x02 }));
    try testing.expectEqual(-2, bigEndian(&.{ 0xff, 0xff, 0xfe }));
    var sixteen: [16]u8 = @splat(0xff);
    try testing.expectEqual(-1, bigEndian(&sixteen));
    sixteen[0] = 0x7f;
    try testing.expectEqual(std.math.maxInt(i128), bigEndian(&sixteen));
}

/// One column read completely, for tests (also the writer's).
pub const ReadColumn = struct {
    valid: []bool,
    out: Output,
};

/// A file read completely, for tests (also the writer's).
pub const TestFile = struct {
    arena_state: std.heap.ArenaAllocator,
    d: Diagnostic,
    file: File,
    bytes: []const u8,

    pub fn deinit(t: *TestFile) void {
        t.arena_state.deinit();
    }

    /// Reads every row of column `c` in steps of `step` rows.
    pub fn readAll(t: *TestFile, c: usize, step: u32) Error!ReadColumn {
        const a = t.arena_state.allocator();
        var rows: usize = 0;
        for (t.file.row_groups) |rg| rows += @intCast(rg.num_rows);
        const s = t.file.columns[c].kind.supported;
        const out: Output = .{
            .validity = try a.alloc(u64, (rows + 63) / 64),
            .data = switch (s.type.physical()) {
                .boolean => .{ .boolean = try a.alloc(u8, rows) },
                .i8 => .{ .i8 = try a.alloc(i8, rows) },
                .i16 => .{ .i16 = try a.alloc(i16, rows) },
                .i32 => .{ .i32 = try a.alloc(i32, rows) },
                .i64 => .{ .i64 = try a.alloc(i64, rows) },
                .i128 => .{ .i128 = try a.alloc(i128, rows) },
                .f32 => .{ .f32 = try a.alloc(f32, rows) },
                .f64 => .{ .f64 = try a.alloc(f64, rows) },
                .string => .{ .string = try a.alloc(StringView, rows) },
                .interval => .{ .interval = try a.alloc(types.Interval, rows) },
                .none, .list, .@"struct" => unreachable,
            },
        };
        @memset(out.validity, 0);
        var at: u32 = 0;
        for (0..t.file.row_groups.len) |g| {
            // Pages are freed as the reader goes; strings of Snappy pages must
            // be copied before that, so tests keep retired pages until the end.
            var r: ColumnReader = try .initWhole(&t.file, t.bytes, c, g, testing.allocator, &t.d);
            defer r.deinit();
            var left: u32 = @intCast(t.file.row_groups[g].num_rows);
            while (left > 0) {
                const n = @min(step, left);
                const before = at;
                try r.read(n, out, at);
                at += n;
                left -= n;
                if (out.data == .string) for (before..at) |i| {
                    if ((out.validity[i / 64] >> @intCast(i % 64)) & 1 == 0) continue;
                    const v = &out.data.string[i];
                    v.* = StringView.init(try a.dupe(u8, v.slice()));
                };
                r.releaseRetired();
            }
        }
        const valid = try a.alloc(bool, rows);
        for (valid, 0..) |*v, i| v.* = (out.validity[i / 64] >> @intCast(i % 64)) & 1 == 1;
        return .{ .valid = valid, .out = out };
    }
};

pub fn openFixture(t: *TestFile, path: []const u8, bytes: []const u8) Error!void {
    t.arena_state = .init(testing.allocator);
    t.d = .{ .arena = t.arena_state.allocator() };
    t.bytes = bytes;
    t.file = try File.openWhole(t.arena_state.allocator(), path, bytes, &t.d);
}

pub fn columnIndex(f: *const File, name: []const u8) usize {
    for (f.columns, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, name)) return i;
    }
    unreachable; // test helper
}

test "people.parquet: schema and values" {
    var t: TestFile = undefined;
    try openFixture(&t, "people.parquet", @embedFile("fixtures/people.parquet"));
    defer t.deinit();
    try testing.expectEqual(3, t.file.columns.len);
    try testing.expectEqualStrings("id", t.file.columns[0].name);
    try testing.expect(t.file.columns[0].kind.supported.type == .integer);
    try testing.expect(!t.file.columns[0].kind.supported.optional);
    try testing.expect(t.file.columns[1].kind.supported.type == .varchar);
    try testing.expect(t.file.columns[2].kind.supported.optional);

    const id = try t.readAll(0, 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, id.out.data.i32);
    try testing.expectEqualSlices(bool, &.{ true, true, true }, id.valid);
    const name = try t.readAll(1, 2);
    try testing.expectEqualStrings("alice", name.out.data.string[0].slice());
    try testing.expectEqualStrings("carol", name.out.data.string[2].slice());
    const age = try t.readAll(2, 1);
    try testing.expectEqualSlices(bool, &.{ true, false, true }, age.valid);
    try testing.expectEqual(34, age.out.data.i32[0]);
    try testing.expectEqual(27, age.out.data.i32[2]);
}

test "uncompressed and empty files" {
    var t: TestFile = undefined;
    try openFixture(&t, "people_uncompressed.parquet", @embedFile("fixtures/people_uncompressed.parquet"));
    const name = try t.readAll(1, 3);
    try testing.expectEqualStrings("bob", name.out.data.string[1].slice());
    t.deinit();

    try openFixture(&t, "empty.parquet", @embedFile("fixtures/empty.parquet"));
    defer t.deinit();
    try testing.expectEqual(3, t.file.columns.len);
    const id = try t.readAll(0, 2048);
    try testing.expectEqual(0, id.valid.len);
}

test "types.parquet: every supported type" {
    var t: TestFile = undefined;
    try openFixture(&t, "types.parquet", @embedFile("fixtures/types.parquet"));
    defer t.deinit();
    const f = &t.file;
    const b = try t.readAll(columnIndex(f, "b"), 2048);
    try testing.expectEqualSlices(u8, &.{ 1, 0 }, b.out.data.boolean[0..2]);
    try testing.expectEqualSlices(bool, &.{ true, true, false }, b.valid);
    const i = try t.readAll(columnIndex(f, "i"), 2048);
    try testing.expectEqualSlices(i32, &.{ std.math.minInt(i32), std.math.maxInt(i32) }, i.out.data.i32[0..2]);
    const l = try t.readAll(columnIndex(f, "l"), 2048);
    try testing.expectEqualSlices(i64, &.{ std.math.minInt(i64), std.math.maxInt(i64) }, l.out.data.i64[0..2]);
    const dbl = try t.readAll(columnIndex(f, "d"), 2048);
    try testing.expectEqualSlices(f64, &.{ -1.5, 2.25 }, dbl.out.data.f64[0..2]);
    const s = try t.readAll(columnIndex(f, "s"), 2048);
    try testing.expectEqualStrings("", s.out.data.string[0].slice());
    try testing.expectEqualStrings("a string longer than twelve bytes", s.out.data.string[1].slice());
    const d1 = try t.readAll(columnIndex(f, "d1"), 2048);
    try testing.expectEqualSlices(i64, &.{ -99999, 12345 }, d1.out.data.i64[0..2]);
    const d2 = try t.readAll(columnIndex(f, "d2"), 2048);
    try testing.expectEqualSlices(i64, &.{ -123456789012345678, 1 }, d2.out.data.i64[0..2]);
    const d3 = try t.readAll(columnIndex(f, "d3"), 2048);
    try testing.expectEqualSlices(i128, &.{ -12345678901234567890123456780123456789, 1 }, d3.out.data.i128[0..2]);
    try testing.expectEqualSlices(bool, &.{ true, true, false }, d3.valid);
}

test "many_rows.parquet: row groups, pages and NULLs in odd steps" {
    var t: TestFile = undefined;
    try openFixture(&t, "many_rows.parquet", @embedFile("fixtures/many_rows.parquet"));
    defer t.deinit();
    try testing.expectEqual(2, t.file.row_groups.len);
    const n = try t.readAll(0, 777);
    for (n.out.data.i64, 0..) |v, i| try testing.expectEqual(@as(i64, @intCast(i)), v);
    const s = try t.readAll(1, 333);
    var buf: [64]u8 = undefined;
    for (s.valid, s.out.data.string, 0..) |valid, *v, i| {
        try testing.expectEqual(i % 7 != 0, valid);
        if (!valid) continue;
        const expected = try std.fmt.bufPrint(&buf, "value {d}{s}", .{ i, if (i % 3 == 0) " with a long tail" else "" });
        try testing.expectEqualStrings(expected, v.slice());
    }
}

fn expectReadError(fixture: []const u8, bytes: []const u8, column: []const u8, fragments: []const []const u8) !void {
    var t: TestFile = undefined;
    try openFixture(&t, fixture, bytes);
    defer t.deinit();
    try testing.expectError(error.Sql, t.readAll(columnIndex(&t.file, column), 2048));
    try testing.expectEqual(types.Category.io, t.d.category);
    for (fragments) |f| {
        if (std.mem.indexOf(u8, t.d.message, f) == null) {
            std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ t.d.message, f });
            return error.TestUnexpectedResult;
        }
    }
}

test "unsupported encodings and codecs, invalid UTF-8" {
    try expectReadError("unknown_encoding.parquet", @embedFile("fixtures/unknown_encoding.parquet"), "name", &.{ "unknown_encoding.parquet", "\"name\"", "ALP" });
    try expectReadError("people_lzo.parquet", @embedFile("fixtures/people_lzo.parquet"), "name", &.{ "people_lzo.parquet", "LZO" });
    try expectReadError("bad_utf8.parquet", @embedFile("fixtures/bad_utf8.parquet"), "s", &.{ "\"s\"", "UTF-8" });
    // The other columns of unknown_encoding.parquet read.
    var t: TestFile = undefined;
    try openFixture(&t, "unknown_encoding.parquet", @embedFile("fixtures/unknown_encoding.parquet"));
    defer t.deinit();
    const age = try t.readAll(2, 2048);
    try testing.expectEqualSlices(bool, &.{ true, false, true }, age.valid);
}

test "encoding names" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("ALP", try std.fmt.bufPrint(&buf, "{f}", .{metadata.Encoding.alp}));
    try testing.expectEqualStrings("RLE_DICTIONARY", try std.fmt.bufPrint(&buf, "{f}", .{metadata.Encoding.rle_dictionary}));
    try testing.expectEqualStrings("encoding 42", try std.fmt.bufPrint(&buf, "{f}", .{@as(metadata.Encoding, @fromBackingInt(42))}));
}

/// The page headers of one column chunk, for tests.
fn pageHeaders(t: *const TestFile, column: usize, row_group: usize, out: []metadata.PageHeader) ![]metadata.PageHeader {
    const chunk = t.file.chunkOf(t.bytes, row_group, column);
    var pos: usize = 0;
    var n: usize = 0;
    while (pos < chunk.len) : (n += 1) {
        var tr: thrift.Reader = .init(chunk[pos..]);
        out[n] = try metadata.decodePageHeader(&tr);
        pos += tr.pos + @as(usize, @intCast(out[n].compressed_page_size));
    }
    return out[0..n];
}

test "page headers: v1, v2 and dictionary pages of the fixtures" {
    var buf: [64]metadata.PageHeader = undefined;
    var t: TestFile = undefined;
    try openFixture(&t, "encodings.parquet", @embedFile("fixtures/encodings.parquet"));
    var pages = pageHeaders(&t, columnIndex(&t.file, "i_dict"), 0, &buf) catch |err| {
        t.deinit();
        return err;
    };
    try testing.expectEqual(metadata.PageType.dictionary_page, pages[0].type);
    try testing.expectEqual(metadata.Encoding.plain, pages[0].dictionary_page.?.encoding);
    try testing.expect(pages.len >= 2);
    for (pages[1..]) |h| {
        try testing.expectEqual(metadata.PageType.data_page, h.type);
        try testing.expectEqual(metadata.Encoding.rle_dictionary, h.data_page.?.encoding);
    }
    pages = try pageHeaders(&t, columnIndex(&t.file, "s_dba"), 1, &buf);
    try testing.expectEqual(metadata.Encoding.delta_byte_array, pages[0].data_page.?.encoding);
    t.deinit();

    try openFixture(&t, "encodings_v2.parquet", @embedFile("fixtures/encodings_v2.parquet"));
    defer t.deinit();
    try testing.expectEqual(metadata.Codec.zstd, t.file.row_groups[0].columns[0].codec);
    pages = try pageHeaders(&t, columnIndex(&t.file, "i_bss"), 0, &buf);
    var values: i32 = 0;
    var nulls: i32 = 0;
    for (pages) |h| {
        try testing.expectEqual(metadata.PageType.data_page_v2, h.type);
        const v = h.data_page_v2.?;
        try testing.expectEqual(metadata.Encoding.byte_stream_split, v.encoding);
        try testing.expectEqual(v.num_values, v.num_rows);
        try testing.expectEqual(0, v.repetition_levels_byte_length);
        try testing.expect(v.definition_levels_byte_length > 0);
        values += v.num_values;
        nulls += v.num_nulls;
    }
    // Rows 0..599: NULL where n % 11 = 0.
    try testing.expectEqual(600, values);
    try testing.expectEqual(55, nulls);
}

test "gzip and zstd pages" {
    for ([_][]const u8{ @embedFile("fixtures/people_gzip.parquet"), @embedFile("fixtures/people_zstd.parquet") }) |bytes| {
        var t: TestFile = undefined;
        try openFixture(&t, "people.parquet", bytes);
        defer t.deinit();
        const name = try t.readAll(1, 2);
        try testing.expectEqualStrings("alice", name.out.data.string[0].slice());
        try testing.expectEqualStrings("carol", name.out.data.string[2].slice());
        const age = try t.readAll(2, 1);
        try testing.expectEqualSlices(bool, &.{ true, false, true }, age.valid);
    }
}

test "dictionary pages: people_dictionary.parquet" {
    var t: TestFile = undefined;
    try openFixture(&t, "people_dictionary.parquet", @embedFile("fixtures/people_dictionary.parquet"));
    defer t.deinit();
    const id = try t.readAll(0, 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, id.out.data.i32);
    const name = try t.readAll(1, 1);
    try testing.expectEqualStrings("bob", name.out.data.string[1].slice());
    const age = try t.readAll(2, 2);
    try testing.expectEqualSlices(bool, &.{ true, false, true }, age.valid);
    try testing.expectEqual(27, age.out.data.i32[2]);
}

test "dictionary_fallback.parquet: a dictionary chunk that falls back to PLAIN" {
    var t: TestFile = undefined;
    try openFixture(&t, "dictionary_fallback.parquet", @embedFile("fixtures/dictionary_fallback.parquet"));
    defer t.deinit();
    var buf: [256]metadata.PageHeader = undefined;
    const pages = try pageHeaders(&t, 1, 0, &buf);
    try testing.expectEqual(metadata.PageType.dictionary_page, pages[0].type);
    try testing.expectEqual(metadata.Encoding.rle_dictionary, pages[1].data_page.?.encoding);
    try testing.expectEqual(metadata.Encoding.plain, pages[pages.len - 1].data_page.?.encoding);
    for ([_]u32{ 1, 2048 }) |step| {
        const s = try t.readAll(1, step);
        var text: [64]u8 = undefined;
        for (s.out.data.string, 0..) |*v, i| {
            try testing.expectEqualStrings(try std.fmt.bufPrint(&text, "unique string number {d}", .{i}), v.slice());
        }
    }
}

/// Every column with a suffix equals the column of its stem (values and
/// NULLs), read in steps of `step`.
fn expectEncodingsAgree(bytes: []const u8, step: u32) !void {
    var t: TestFile = undefined;
    try openFixture(&t, "encodings.parquet", bytes);
    defer t.deinit();
    const f = &t.file;
    try testing.expectEqual(27, f.columns.len);
    var compared: usize = 0;
    for (f.columns, 0..) |c, ci| {
        const underscore = std.mem.indexOfScalar(u8, c.name, '_') orelse continue;
        if (std.mem.eql(u8, c.name, "r_dict")) continue;
        const plain = try t.readAll(columnIndex(f, c.name[0..underscore]), 2048);
        const other = try t.readAll(ci, step);
        try testing.expectEqualSlices(bool, plain.valid, other.valid);
        switch (plain.out.data) {
            .string => |p| for (p, other.out.data.string, plain.valid) |*a, *b, v| {
                if (v) try testing.expectEqualStrings(a.slice(), b.slice());
            },
            inline else => |p, tag| for (p, @field(other.out.data, @tagName(tag)), plain.valid) |a, b, v| {
                if (v) try testing.expectEqual(a, b);
            },
        }
        compared += 1;
    }
    try testing.expectEqual(18, compared);
}

test "encodings.parquet: every encoding agrees with PLAIN (v1 Snappy, v2 zstd)" {
    for ([_]u32{ 1, 7, 2048 }) |step| {
        try expectEncodingsAgree(@embedFile("fixtures/encodings.parquet"), step);
        try expectEncodingsAgree(@embedFile("fixtures/encodings_v2.parquet"), step);
    }
}

test "encodings.parquet: values of the extremes and of each stem" {
    var t: TestFile = undefined;
    try openFixture(&t, "encodings_v2.parquet", @embedFile("fixtures/encodings_v2.parquet"));
    defer t.deinit();
    const f = &t.file;
    const i = try t.readAll(columnIndex(f, "i_delta"), 2048);
    try testing.expectEqualSlices(i32, &.{ std.math.minInt(i32), std.math.maxInt(i32), -6259 }, i.out.data.i32[1..4]);
    try testing.expect(!i.valid[0] and !i.valid[11]);
    const l = try t.readAll(columnIndex(f, "l_bss"), 2048);
    try testing.expectEqualSlices(i64, &.{ std.math.minInt(i64), std.math.maxInt(i64), -6259000043813 }, l.out.data.i64[1..4]);
    const x = try t.readAll(columnIndex(f, "x_bss"), 2048);
    try testing.expectEqual(-99999999999999999999999999999999999999, x.out.data.i128[1]);
    try testing.expectEqual(5619753035841975303528, x.out.data.i128[17]);
    const y = try t.readAll(columnIndex(f, "y_delta"), 2048);
    try testing.expectEqualSlices(i64, &.{ -999999999, 999999999, -6259 }, y.out.data.i64[1..4]);
    const b = try t.readAll(columnIndex(f, "b_rle"), 3);
    try testing.expectEqualSlices(bool, &.{ false, true, true, true, true, false }, b.valid[0..6]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0 }, b.out.data.boolean[1..5]);
    const r = try t.readAll(columnIndex(f, "r_dict"), 2048);
    try testing.expectEqualStrings("apac", r.out.data.string[998].slice());
    const s = try t.readAll(columnIndex(f, "s_dba"), 5);
    try testing.expectEqualStrings("customer-00000-with a tail beyond twelve bytes", s.out.data.string[2].slice());
    try testing.expectEqualStrings("", s.out.data.string[4].slice());
}

// Hand-made files ----------------------------------------------------------

/// A Thrift compact protocol writer for hand-made test files.
const ThriftWriter = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    last: [8]i16 = @splat(0),
    depth: usize = 0,

    fn byte(t: *ThriftWriter, b: u8) void {
        t.buf[t.len] = b;
        t.len += 1;
    }
    fn varint(t: *ThriftWriter, v: u64) void {
        var x = v;
        while (x >= 0x80) : (x >>= 7) t.byte(@as(u8, @truncate(x)) | 0x80);
        t.byte(@truncate(x));
    }
    fn zigzag(t: *ThriftWriter, v: i64) void {
        t.varint(@bitCast((v << 1) ^ (v >> 63)));
    }
    fn field(t: *ThriftWriter, id: i16, ty: u8) void {
        t.byte(@as(u8, @intCast(id - t.last[t.depth])) << 4 | ty);
        t.last[t.depth] = id;
    }
    fn int(t: *ThriftWriter, id: i16, v: i64) void {
        t.field(id, 5);
        t.zigzag(v);
    }
    fn long(t: *ThriftWriter, id: i16, v: i64) void {
        t.field(id, 6);
        t.zigzag(v);
    }
    fn boolean(t: *ThriftWriter, id: i16, v: bool) void {
        t.field(id, if (v) 1 else 2);
    }
    fn binary(t: *ThriftWriter, id: i16, v: []const u8) void {
        t.field(id, 8);
        t.varint(v.len);
        for (v) |b| t.byte(b);
    }
    fn begin(t: *ThriftWriter, id: i16) void {
        t.field(id, 12);
        t.depth += 1;
        t.last[t.depth] = 0;
    }
    fn list(t: *ThriftWriter, id: i16, n: u8) void {
        t.field(id, 9);
        t.byte(n << 4 | 12);
    }
    /// Starts a struct element of a list.
    fn element(t: *ThriftWriter) void {
        t.depth += 1;
        t.last[t.depth] = 0;
    }
    fn end(t: *ThriftWriter) void {
        t.byte(0);
        t.depth -= 1;
    }
    fn bytes(t: *const ThriftWriter) []const u8 {
        return t.buf[0..t.len];
    }
};

const PageSpec = union(enum) {
    v1: struct { values: u32, encoding: metadata.Encoding, def: metadata.Encoding = .rle },
    v2: struct { values: u32, nulls: u32, rows: ?u32 = null, encoding: metadata.Encoding, def_len: u32, rep_len: u32 = 0, compressed: bool = true, uncompressed: ?u32 = null },
    dictionary: struct { values: u32, encoding: metadata.Encoding = .plain },
};

const HandPage = struct { spec: PageSpec, body: []const u8 };

const HandColumn = struct {
    physical: metadata.PhysicalType,
    optional: bool = false,
    /// UTF8 for strings, DECIMAL(4,0) for FIXED_LEN_BYTE_ARRAY(2).
    converted: ?metadata.ConvertedType = null,
    codec: metadata.Codec = .uncompressed,
    /// A repeated primitive: a list column (levels of width 1 each).
    repeated: bool = false,
};

/// A file of one column "c" and one row group of `rows` rows.
fn handMade(buf: []u8, col: HandColumn, rows: u32, pages: []const HandPage) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("PAR1") catch unreachable; // test helper
    for (pages) |page| {
        var t: ThriftWriter = .{};
        switch (page.spec) {
            .v1 => |v| {
                t.int(1, 0);
                t.int(2, @intCast(page.body.len));
                t.int(3, @intCast(page.body.len));
                t.begin(5);
                t.int(1, v.values);
                t.int(2, @backingInt(v.encoding));
                t.int(3, @backingInt(v.def));
                t.int(4, @backingInt(metadata.Encoding.bit_packed));
                t.end();
            },
            .v2 => |v| {
                t.int(1, 3);
                t.int(2, v.uncompressed orelse @intCast(page.body.len));
                t.int(3, @intCast(page.body.len));
                t.begin(8);
                t.int(1, v.values);
                t.int(2, v.nulls);
                t.int(3, v.rows orelse v.values);
                t.int(4, @backingInt(v.encoding));
                t.int(5, v.def_len);
                t.int(6, v.rep_len);
                t.boolean(7, v.compressed);
                t.end();
            },
            .dictionary => |v| {
                t.int(1, 2);
                t.int(2, @intCast(page.body.len));
                t.int(3, @intCast(page.body.len));
                t.begin(7);
                t.int(1, v.values);
                t.int(2, @backingInt(v.encoding));
                t.end();
            },
        }
        t.byte(0);
        w.writeAll(t.bytes()) catch unreachable; // test helper
        w.writeAll(page.body) catch unreachable; // test helper
    }
    const data_end = w.end;
    var t: ThriftWriter = .{};
    t.int(1, 2);
    t.list(2, 2);
    t.element();
    t.binary(4, "schema");
    t.int(5, 1);
    t.end();
    t.element();
    t.int(1, @backingInt(col.physical));
    if (col.physical == .fixed_len_byte_array) t.int(2, 2);
    t.int(3, if (col.repeated) 2 else if (col.optional) 1 else 0);
    t.binary(4, "c");
    if (col.converted) |c| {
        t.int(6, @backingInt(c));
        if (c == .decimal) {
            t.int(7, 0);
            t.int(8, 4);
        }
    }
    t.end();
    t.long(3, rows);
    t.list(4, 1);
    t.element();
    t.list(1, 1);
    t.element();
    t.begin(3);
    t.int(1, @backingInt(col.physical));
    t.int(4, @backingInt(col.codec));
    // A list column has a value per level, at least one per row.
    var values: u32 = 0;
    for (pages) |page| values += switch (page.spec) {
        .v1 => |v| v.values,
        .v2 => |v| v.values,
        .dictionary => 0,
    };
    t.long(5, if (col.repeated) @max(values, rows) else rows);
    t.long(7, @intCast(data_end - 4));
    t.long(9, 4);
    t.end();
    t.end();
    t.long(3, rows);
    t.end();
    t.byte(0);
    w.writeAll(t.bytes()) catch unreachable; // test helper
    w.writeInt(u32, @intCast(t.len), .little) catch unreachable; // test helper
    w.writeAll("PAR1") catch unreachable; // test helper
    return w.buffered();
}

fn expectHandError(col: HandColumn, rows: u32, pages: []const HandPage, fragment: []const u8) !void {
    var buf: [4096]u8 = undefined;
    try expectReadError("hand.parquet", handMade(&buf, col, rows, pages), "c", &.{ "hand.parquet", fragment });
}

fn readHand(col: HandColumn, rows: u32, pages: []const HandPage, step: u32) !ReadColumn {
    var buf: [4096]u8 = undefined;
    var t: TestFile = undefined;
    try openFixture(&t, "hand.parquet", handMade(&buf, col, rows, pages));
    const c = try t.readAll(0, step);
    // The arena holds the result; leak-free because `hand_arena` owns it.
    const a = hand_arena.allocator();
    const out: ReadColumn = .{
        .valid = try a.dupe(bool, c.valid),
        .out = .{ .validity = try a.dupe(u64, c.out.validity), .data = switch (c.out.data) {
            .string => |v| blk: {
                const copy = try a.alloc(StringView, v.len);
                for (copy, v) |*dst, *src| dst.* = StringView.init(try a.dupe(u8, src.slice()));
                break :blk .{ .string = copy };
            },
            inline else => |v, tag| @unionInit(Values, @tagName(tag), try a.dupe(std.meta.Elem(@TypeOf(v)), v)),
        } },
    };
    t.deinit();
    return out;
}

var hand_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

const i32x2 = "\x01\x00\x00\x00\x02\x00\x00\x00";

/// Writes row `i` of level `k` of `lists` as list text (`INTEGER`,
/// `BIGINT` and string leaves).
fn writeListRow(w: *std.Io.Writer, lists: Lists, k: usize, i: u32) !void {
    const level = lists.levels[k];
    if ((level.validity[i / 64] >> @intCast(i % 64)) & 1 == 0) return w.writeAll("NULL");
    try w.writeByte('[');
    for (0..level.sizes[i]) |j| {
        if (j > 0) try w.writeAll(", ");
        const e: u32 = level.offsets[i] + @as(u32, @intCast(j));
        if (k + 1 < lists.levels.len) {
            try writeListRow(w, lists, k + 1, e);
            continue;
        }
        if ((lists.leaf.validity[e / 64] >> @intCast(e % 64)) & 1 == 0) {
            try w.writeAll("NULL");
            continue;
        }
        switch (lists.leaf.data) {
            .i32 => |x| try w.print("{d}", .{x[e]}),
            .i64 => |x| try w.print("{d}", .{x[e]}),
            .string => |x| try w.print("'{s}'", .{x[e].slice()}),
            else => return error.TestUnexpectedResult,
        }
    }
    try w.writeByte(']');
}

/// Reads list column `c` of every row group in steps of `step` rows, as
/// the text of each row.
fn readListText(t: *TestFile, c: usize, step: u32) ![]const []const u8 {
    const a = t.arena_state.allocator();
    var rows: std.ArrayList([]const u8) = .empty;
    for (0..t.file.row_groups.len) |g| {
        var r: ColumnReader = try .initWhole(&t.file, t.bytes, c, g, testing.allocator, &t.d);
        defer r.deinit();
        var left: u32 = @intCast(t.file.row_groups[g].num_rows);
        while (left > 0) {
            const n = @min(step, left);
            const lists = try r.readLists(a, n);
            try testing.expectEqual(n, lists.levels[0].len);
            for (0..n) |i| {
                var out: std.Io.Writer.Allocating = .init(a);
                try writeListRow(&out.writer, lists, 0, @intCast(i));
                try rows.append(a, out.written());
            }
            r.releaseRetired();
            left -= n;
        }
    }
    return rows.items;
}

fn expectListRows(path: []const u8, bytes: []const u8, column: []const u8, expected: []const []const u8) !void {
    for ([_]u32{ 1, 3, 2048 }) |step| {
        var t: TestFile = undefined;
        try openFixture(&t, path, bytes);
        defer t.deinit();
        const c = for (t.file.columns, 0..) |col, i| {
            if (std.mem.eql(u8, col.name, column)) break i;
        } else return error.TestUnexpectedResult;
        const rows = try readListText(&t, c, step);
        try testing.expectEqual(expected.len, rows.len);
        for (expected, rows) |want, got| try testing.expectEqualStrings(want, got);
    }
}

test "list columns: every element type, NULL and empty lists, nesting" {
    const bytes = @embedFile("fixtures/lists.parquet");
    try expectListRows("lists.parquet", bytes, "i", &.{ "[1, 2, 3]", "[]", "NULL", "[NULL, -5]" });
    try expectListRows("lists.parquet", bytes, "s", &.{ "['a', 'b c']", "[]", "NULL", "[NULL, 'it's', '']" });
    try expectListRows("lists.parquet", bytes, "nn", &.{ "[[1], [2, 3]]", "[]", "NULL", "[NULL, [], [NULL]]" });
    try expectListRows("lists.parquet", bytes, "r", &.{ "[1]", "[]", "[2, 3]", "[4]" });
    const legacy = @embedFile("fixtures/lists_legacy.parquet");
    try expectListRows("lists_legacy.parquet", legacy, "two", &.{ "[1, 2]", "[]", "NULL" });
    try expectListRows("lists_legacy.parquet", legacy, "bare", &.{ "[1, 2]", "[]", "[3]" });
}

test "list columns over many pages and row groups, in batches of any size" {
    var expected: [5000][]const u8 = undefined;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (&expected, 0..) |*e, n| {
        if (n % 11 == 0) {
            e.* = "NULL";
            continue;
        }
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.writeByte('[');
        for (0..n % 7) |k| try out.writer.print("{s}{d}", .{ if (k > 0) ", " else "", n + k });
        try out.writer.writeByte(']');
        e.* = out.written();
    }
    try expectListRows("lists_long.parquet", @embedFile("fixtures/lists_long.parquet"), "l", &expected);
    try expectListRows("lists_long_v2.parquet", @embedFile("fixtures/lists_long_v2.parquet"), "l", &expected);
    try expectListRows("lists_long_lz4.parquet", @embedFile("fixtures/lists_long_lz4.parquet"), "l", &expected);
}

test "hand-made list pages: rows across pages, inconsistent levels" {
    const list: HandColumn = .{ .physical = .int32, .repeated = true };
    // Levels (rep, def): (0,1) (1,1) | (0,0) | (0,1): [1, 2], [], [3],
    // the first row's second value and the next rows on a second page.
    // Each level is one RLE run of width 1.
    const first = "\x02\x00\x00\x00\x02\x00" ++ "\x02\x00\x00\x00\x02\x01" ++ "\x01\x00\x00\x00";
    const second = "\x06\x00\x00\x00\x02\x01\x02\x00\x02\x00" ++ "\x06\x00\x00\x00\x02\x01\x02\x00\x02\x01" ++ "\x02\x00\x00\x00\x03\x00\x00\x00";
    const pages = [_]HandPage{
        .{ .spec = .{ .v1 = .{ .values = 1, .encoding = .plain } }, .body = first },
        .{ .spec = .{ .v1 = .{ .values = 3, .encoding = .plain } }, .body = second },
    };
    for ([_]u32{ 1, 2, 2048 }) |step| {
        var buf: [4096]u8 = undefined;
        var t: TestFile = undefined;
        try openFixture(&t, "hand.parquet", handMade(&buf, list, 3, &pages));
        defer t.deinit();
        const rows = try readListText(&t, 0, step);
        try testing.expectEqual(3, rows.len);
        try testing.expectEqualStrings("[1, 2]", rows[0]);
        try testing.expectEqualStrings("[]", rows[1]);
        try testing.expectEqualStrings("[3]", rows[2]);
    }
    // The first repetition level is 1.
    try expectListError(list, 1, &.{.{ .spec = .{ .v1 = .{ .values = 1, .encoding = .plain } }, .body = "\x02\x00\x00\x00\x02\x01" ++ "\x02\x00\x00\x00\x02\x01" ++ "\x01\x00\x00\x00" }}, "first repetition level");
    // A repetition level continues an empty list: (0,0) (1,1).
    try expectListError(list, 1, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .plain } }, .body = "\x04\x00\x00\x00\x02\x00\x02\x01" ++ "\x04\x00\x00\x00\x02\x00\x02\x01" ++ "\x01\x00\x00\x00" }}, "no elements");
    // Fewer rows in the pages than the row group declares.
    try expectListError(list, 2, &.{.{ .spec = .{ .v1 = .{ .values = 1, .encoding = .plain } }, .body = "\x02\x00\x00\x00\x02\x00" ++ "\x02\x00\x00\x00\x02\x01" ++ "\x01\x00\x00\x00" }}, "fewer");
    // A level beyond the column's maximum (width 1 allows 1; RLE value 2
    // is out of the width and invalid).
    try expectListError(list, 1, &.{.{ .spec = .{ .v1 = .{ .values = 1, .encoding = .plain } }, .body = "\x02\x00\x00\x00\x02\x00" ++ "\x02\x00\x00\x00\x02\x02" ++ "\x01\x00\x00\x00" }}, "definition levels");
}

fn expectListError(col: HandColumn, rows: u32, pages: []const HandPage, fragment: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var t: TestFile = undefined;
    try openFixture(&t, "hand.parquet", handMade(&buf, col, rows, pages));
    defer t.deinit();
    try testing.expectError(error.Sql, readListText(&t, 0, 2048));
    try testing.expectEqual(types.Category.io, t.d.category);
    if (std.mem.indexOf(u8, t.d.message, fragment) == null) {
        std.debug.print("'{s}' not in: {s}\n", .{ fragment, t.d.message });
        return error.TestUnexpectedResult;
    }
}

test "hand-made pages: the builder reads back" {
    const r = try readHand(.{ .physical = .int32 }, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .plain } }, .body = i32x2 }}, 1);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, r.out.data.i32);
}

test "data page v1 framing: level encodings" {
    // Required column: BIT_PACKED level encodings are ignored.
    const ok = try readHand(.{ .physical = .int32 }, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .plain, .def = .bit_packed } }, .body = i32x2 }}, 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, ok.out.data.i32);
    // Optional column: BIT_PACKED definition levels are not supported.
    try expectHandError(.{ .physical = .int32, .optional = true }, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .plain, .def = .bit_packed } }, .body = "\x00\x00\x00\x00" ++ i32x2 }}, "definition level encoding BIT_PACKED");
}

test "data page v2 framing" {
    const opt: HandColumn = .{ .physical = .int32, .optional = true };
    // Levels: RLE run of 2 x 1 (bit width 1), then the values.
    const levels_2 = "\x04\x01";
    const page: PageSpec = .{ .v2 = .{ .values = 2, .nulls = 0, .encoding = .plain, .def_len = 2 } };
    const ok = try readHand(opt, 2, &.{.{ .spec = page, .body = levels_2 ++ i32x2 }}, 1);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, ok.out.data.i32);
    // Repetition levels of a flat column are skipped.
    var with_rep = page;
    with_rep.v2.rep_len = 2;
    const rep = try readHand(opt, 2, &.{.{ .spec = with_rep, .body = "\x00\x00" ++ levels_2 ++ i32x2 }}, 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, rep.out.data.i32);
    // Values not compressed although the chunk is Snappy.
    var raw = page;
    raw.v2.compressed = false;
    const plain = try readHand(.{ .physical = .int32, .optional = true, .codec = .snappy }, 2, &.{.{ .spec = raw, .body = levels_2 ++ i32x2 }}, 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, plain.out.data.i32);
    // Snappy chunk whose page has an empty compressed section, all NULL.
    const nulls = try readHand(.{ .physical = .int32, .optional = true, .codec = .snappy }, 2, &.{.{ .spec = .{ .v2 = .{ .values = 2, .nulls = 2, .encoding = .plain, .def_len = 2, .uncompressed = 2 } }, .body = "\x04\x00" }}, 2048);
    try testing.expectEqualSlices(bool, &.{ false, false }, nulls.valid);

    var wrong_nulls = page;
    wrong_nulls.v2.nulls = 1;
    try expectHandError(opt, 2, &.{.{ .spec = wrong_nulls, .body = levels_2 ++ i32x2 }}, "number of NULLs");
    var wrong_rows = page;
    wrong_rows.v2.rows = 1;
    try expectHandError(opt, 2, &.{.{ .spec = wrong_rows, .body = levels_2 ++ i32x2 }}, "number of rows");
    var long_levels = page;
    long_levels.v2.def_len = 20;
    try expectHandError(opt, 2, &.{.{ .spec = long_levels, .body = levels_2 ++ i32x2 }}, "levels extend beyond their page");
    try expectHandError(.{ .physical = .int32, .optional = true, .codec = .snappy }, 2, &.{.{ .spec = .{ .v2 = .{ .values = 2, .nulls = 0, .encoding = .plain, .def_len = 2, .uncompressed = 10 } }, .body = levels_2 }}, "no values section");
    var too_many = page;
    too_many.v2.nulls = 3;
    try expectHandError(opt, 2, &.{.{ .spec = too_many, .body = levels_2 ++ i32x2 }}, "more NULLs than values");
}

test "dictionary pages: placement, indices and encodings" {
    const col: HandColumn = .{ .physical = .int32 };
    const dict: HandPage = .{ .spec = .{ .dictionary = .{ .values = 2 } }, .body = i32x2 };
    // Bit width 1, RLE run of 3 x index 1.
    const data: HandPage = .{ .spec = .{ .v1 = .{ .values = 3, .encoding = .rle_dictionary } }, .body = "\x01\x06\x01" };
    const ok = try readHand(col, 3, &.{ dict, data }, 2);
    try testing.expectEqualSlices(i32, &.{ 2, 2, 2 }, ok.out.data.i32);
    // The dictionary page's old name for PLAIN is accepted too.
    const old: HandPage = .{ .spec = .{ .dictionary = .{ .values = 2, .encoding = .plain_dictionary } }, .body = i32x2 };
    _ = try readHand(col, 3, &.{ old, data }, 2048);

    const first: HandPage = .{ .spec = .{ .v1 = .{ .values = 1, .encoding = .plain } }, .body = i32x2[0..4] };
    const two: HandPage = .{ .spec = .{ .v1 = .{ .values = 2, .encoding = .rle_dictionary } }, .body = "\x01\x04\x01" };
    try expectHandError(col, 3, &.{ first, dict, two }, "not the column chunk's first page");
    try expectHandError(col, 3, &.{ dict, dict, data }, "not the column chunk's first page");
    try expectHandError(col, 3, &.{data}, "without a dictionary page");
    try expectHandError(col, 3, &.{ dict, .{ .spec = data.spec, .body = "\x02\x06\x02" } }, "invalid dictionary indices");
    try expectHandError(col, 3, &.{ dict, .{ .spec = data.spec, .body = "\x21\x06\x01" } }, "invalid dictionary indices");
    try expectHandError(col, 3, &.{ .{ .spec = .{ .dictionary = .{ .values = 2, .encoding = .rle } }, .body = i32x2 }, data }, "dictionary encoding RLE");
    try expectHandError(col, 3, &.{ .{ .spec = .{ .dictionary = .{ .values = 3 } }, .body = "\x01" }, data }, "fewer values than it declares");
}

test "byte-stream-split pages whose sizes do not match" {
    const col: HandColumn = .{ .physical = .int32 };
    // Streams of 2 values: bytes 01 02 | 00 00 | 00 00 | 00 00 -> 1, 2.
    const bss = "\x01\x02\x00\x00\x00\x00\x00\x00";
    const ok = try readHand(col, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .byte_stream_split } }, .body = bss }}, 1);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, ok.out.data.i32);
    try expectHandError(col, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .byte_stream_split } }, .body = bss[0..7] }}, "do not fill their page");
    try expectHandError(col, 3, &.{.{ .spec = .{ .v1 = .{ .values = 3, .encoding = .byte_stream_split } }, .body = bss }}, "fewer values than it declares");
    try expectHandError(col, 1, &.{.{ .spec = .{ .v1 = .{ .values = 1, .encoding = .byte_stream_split } }, .body = bss }}, "more values than it declares");
}

test "encodings on physical types they do not apply to" {
    const page = struct {
        fn of(comptime e: metadata.Encoding) []const HandPage {
            return &.{.{ .spec = .{ .v1 = .{ .values = 1, .encoding = e } }, .body = "\x00\x00\x00\x00\x00\x00\x00\x00" }};
        }
    };
    try expectHandError(.{ .physical = .double }, 1, page.of(.delta_binary_packed), "encoding DELTA_BINARY_PACKED for DOUBLE");
    try expectHandError(.{ .physical = .byte_array, .converted = .utf8 }, 1, page.of(.byte_stream_split), "encoding BYTE_STREAM_SPLIT for BYTE_ARRAY");
    try expectHandError(.{ .physical = .int32 }, 1, page.of(.rle), "encoding RLE for INT32");
    try expectHandError(.{ .physical = .fixed_len_byte_array, .converted = .decimal }, 1, page.of(.delta_length_byte_array), "encoding DELTA_LENGTH_BYTE_ARRAY for FIXED_LEN_BYTE_ARRAY");
    try expectHandError(.{ .physical = .boolean }, 1, page.of(.delta_byte_array), "encoding DELTA_BYTE_ARRAY for BOOLEAN");
    try expectHandError(.{ .physical = .int64 }, 1, page.of(.bit_packed), "encoding BIT_PACKED");
    try expectHandError(.{ .physical = .int64 }, 1, page.of(@fromBackingInt(42)), "encoding 42");
}

test "delta byte array pages with invalid prefix lengths" {
    // Prefix lengths [0, 3] (delta 3, width 0), suffixes "ab", "c": the
    // second value would take 3 bytes of a 2-byte value.
    const prefixes = "\x80\x01\x04\x02\x00\x06\x00\x00\x00\x00";
    const suffix_lengths = "\x80\x01\x04\x02\x04\x01\x00\x00\x00\x00";
    const col: HandColumn = .{ .physical = .byte_array, .converted = .utf8 };
    try expectHandError(col, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .delta_byte_array } }, .body = prefixes ++ suffix_lengths ++ "abc" }}, "invalid encoded values");
    // Prefix lengths [0, 2] read: "ab", "abc".
    const good = "\x80\x01\x04\x02\x00\x04\x00\x00\x00\x00";
    const r = try readHand(col, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .delta_byte_array } }, .body = good ++ suffix_lengths ++ "abc" }}, 1);
    try testing.expectEqualStrings("ab", r.out.data.string[0].slice());
    try testing.expectEqualStrings("abc", r.out.data.string[1].slice());
}

fn fuzzPage(_: void, smith: *testing.Smith) anyerror!void {
    var input_buf: [256]u8 = undefined;
    const input = input_buf[0..smith.slice(&input_buf)];
    if (input.len < 4) return;
    const columns = [_]HandColumn{
        .{ .physical = .boolean, .optional = true },
        .{ .physical = .int32 },
        .{ .physical = .int64, .optional = true },
        .{ .physical = .double },
        .{ .physical = .byte_array, .converted = .utf8, .optional = true },
        .{ .physical = .fixed_len_byte_array, .converted = .decimal },
        .{ .physical = .int32, .optional = true, .codec = .zstd },
        .{ .physical = .byte_array, .converted = .utf8, .codec = .gzip },
        .{ .physical = .int32, .repeated = true },
        .{ .physical = .byte_array, .converted = .utf8, .repeated = true, .codec = .lz4_raw },
    };
    const encodings = [_]metadata.Encoding{ .plain, .rle_dictionary, .rle, .delta_binary_packed, .delta_length_byte_array, .delta_byte_array, .byte_stream_split };
    const col = columns[input[0] % columns.len];
    const encoding = encodings[input[1] % encodings.len];
    const values: u32 = input[2] % 40;
    const body = input[4..];
    var pages: [2]HandPage = undefined;
    var n: usize = 0;
    if (encoding == .rle_dictionary) {
        const split = @min(body.len, input[3] % 32);
        pages[0] = .{ .spec = .{ .dictionary = .{ .values = input[3] % 5 } }, .body = body[0..split] };
        pages[1] = .{ .spec = .{ .v1 = .{ .values = values, .encoding = encoding } }, .body = body[split..] };
        n = 2;
    } else if (input[3] & 1 == 0) {
        pages[0] = .{ .spec = .{ .v1 = .{ .values = values, .encoding = encoding } }, .body = body };
        n = 1;
    } else {
        const def_len = @min(body.len, (input[3] >> 1) % 16);
        pages[0] = .{ .spec = .{ .v2 = .{ .values = values, .nulls = (input[3] >> 5) % 4, .encoding = encoding, .def_len = def_len, .compressed = input[3] & 0x10 != 0 } }, .body = body };
        n = 1;
    }
    var buf: [4096]u8 = undefined;
    var t: TestFile = undefined;
    openFixture(&t, "fuzz.parquet", handMade(&buf, col, values, pages[0..n])) catch |err| {
        t.deinit();
        return if (err == error.Sql) {} else err;
    };
    defer t.deinit();
    for ([_]u32{ 1, 2048 }) |step| {
        if (col.repeated) {
            _ = readListText(&t, 0, step) catch |err| switch (err) {
                error.Sql => {},
                else => |e| return e,
            };
        } else _ = t.readAll(0, step) catch |err| switch (err) {
            error.Sql => {},
            else => |e| return e,
        };
    }
}

test "fuzz: hand-made pages of every encoding never panic" {
    try testing.fuzz({}, fuzzPage, .{
        .corpus = &.{
            // A list of INT32 (a repeated column), levels (0,1) (1,1):
            // one row [1, 2].
            &.{ 8, 0, 2, 0, 4, 0, 0, 0, 2, 0, 2, 1, 4, 0, 0, 0, 2, 1, 2, 1, 1, 0, 0, 0, 2, 0, 0, 0 },
            // INT32 byte-stream-split, 2 values.
            &.{ 1, 6, 2, 0, 1, 2, 0, 0, 0, 0, 0, 0 },
            // INT32 dictionary: 2 entries, 3 indices.
            &.{ 1, 1, 3, 8, 1, 0, 0, 0, 2, 0, 0, 0, 1, 6, 1 },
            // Optional INT64 in a v2 page, levels "\x04\x01".
            &.{ 2, 0, 2, 5, 4, 1, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0 },
            // Strings, delta byte array "ab", "abc".
            &.{ 4, 5, 2, 0, 0x80, 0x01, 0x04, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x80, 0x01, 0x04, 0x02, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00, 'a', 'b', 'c' },
        },
    });
}

test "events.parquet: a timestamp column in microseconds" {
    var t: TestFile = undefined;
    try openFixture(&t, "events.parquet", @embedFile("fixtures/events.parquet"));
    defer t.deinit();
    try testing.expectEqual(metadata.Temporal.ts_us, t.file.columns[1].kind.supported.temporal);
    const id = try t.readAll(0, 2048);
    try testing.expectEqualSlices(i64, &.{ 1, 2 }, id.out.data.i64);
    const ts = try t.readAll(1, 1);
    try testing.expect(ts.valid[0] and !ts.valid[1]);
    try testing.expectEqual(types.datetime.daysFromCivil(2024, 1, 1) * types.datetime.day_us, ts.out.data.i64[0]);
}

test "temporal.parquet: every unit, rounding and the range" {
    var t: TestFile = undefined;
    try openFixture(&t, "temporal.parquet", @embedFile("fixtures/temporal.parquet"));
    defer t.deinit();
    const dt = types.datetime;
    const d = try t.readAll(0, 2);
    try testing.expectEqual(@as(i32, @intCast(dt.daysFromCivil(2024, 1, 15))), d.out.data.i32[0]);
    try testing.expectEqual(dt.min_date, d.out.data.i32[1]);
    try testing.expect(!d.valid[2]);
    const t_ms = try t.readAll(1, 3);
    try testing.expectEqual(10 * dt.hour_us + 1_500_000, t_ms.out.data.i64[0]);
    const t_ns = try t.readAll(3, 3);
    try testing.expectEqual(10 * dt.hour_us + 1_500_001, t_ns.out.data.i64[0]);
    try testing.expectEqual(dt.max_time, t_ns.out.data.i64[1]);
    const ts_ns = try t.readAll(6, 3);
    // 1969-12-31 23:59:59.999999500 rounds up to 1970.
    try testing.expectEqual(0, ts_ns.out.data.i64[1]);
    // Adjusted to UTC: an instant (design D10 of time-zones).
    try testing.expect(t.file.columns[7].kind.supported.type == .timestamptz);
    const ts_utc = try t.readAll(7, 3);
    try testing.expectEqual(dt.daysFromCivil(2024, 1, 15) * dt.day_us + 10 * dt.hour_us, ts_utc.out.data.i64[0]);
}

test "zoned.parquet: instants, legacy timestamps and UTC times" {
    var t: TestFile = undefined;
    try openFixture(&t, "zoned.parquet", @embedFile("fixtures/zoned.parquet"));
    defer t.deinit();
    const dt = types.datetime;
    const noon = dt.daysFromCivil(2024, 7, 1) * dt.day_us + 12 * dt.hour_us;
    // ts, ts_ms, ts_ns, t_utc, legacy_ms, legacy_us, h
    const want = [_]types.SqlType{ .timestamptz, .timestamptz, .timestamptz, .time, .timestamptz, .timestamptz };
    for (want, 0..) |w, c| try testing.expect(t.file.columns[c].kind.supported.type.eql(w));
    try testing.expect(t.file.columns[6].kind == .unsupported);
    const legacy_ms = try t.readAll(4, 3);
    try testing.expectEqual(noon + 123_000, legacy_ms.out.data.i64[0]);
    try testing.expectEqual(0, legacy_ms.out.data.i64[1]);
    try testing.expect(!legacy_ms.valid[2]);
    const legacy_us = try t.readAll(5, 3);
    try testing.expectEqual(noon + 123_456, legacy_us.out.data.i64[0]);
    try testing.expectEqual(-dt.second_us, legacy_us.out.data.i64[1]);
    const t_utc = try t.readAll(3, 3);
    try testing.expectEqual(10 * dt.hour_us + 1_500_000, t_utc.out.data.i64[0]);
}

test "temporal_range.parquet: values outside the range fail with execution" {
    var t: TestFile = undefined;
    try openFixture(&t, "temporal_range.parquet", @embedFile("fixtures/temporal_range.parquet"));
    defer t.deinit();
    for ([_]usize{ 0, 1 }) |c| {
        try testing.expectError(error.Sql, t.readAll(c, 2048));
        try testing.expectEqual(types.Category.execution, t.d.category);
        try testing.expect(std.mem.indexOf(u8, t.d.message, "out of range") != null);
    }
}

test "uuid.parquet and interval.parquet: UUID and INTERVAL columns" {
    var t: TestFile = undefined;
    try openFixture(&t, "uuid.parquet", @embedFile("fixtures/uuid.parquet"));
    defer t.deinit();
    const u = try t.readAll(columnIndex(&t.file, "u"), 2);
    try testing.expectEqualSlices(bool, &.{ true, true, true, false, true }, u.valid);
    const id = types.uuid.parse("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11").?;
    try testing.expectEqual(id, u.out.data.i128[0]);
    try testing.expectEqual(std.math.minInt(i128), u.out.data.i128[1]);
    try testing.expectEqual(std.math.maxInt(i128), u.out.data.i128[2]);
    try testing.expectEqual(id, u.out.data.i128[4]);

    var ti: TestFile = undefined;
    try openFixture(&ti, "interval.parquet", @embedFile("fixtures/interval.parquet"));
    defer ti.deinit();
    const iv = try ti.readAll(columnIndex(&ti.file, "iv"), 3);
    try testing.expectEqualSlices(bool, &.{ true, true, true, true, false }, iv.valid);
    const want = [_]types.Interval{
        .{ .months = 1, .days = 2, .micros = 3_000_000 },
        .{},
        .{ .months = 14, .days = 0, .micros = 86_400_000_000 },
        // The largest milliseconds, 2^32 - 1.
        .{ .months = 0, .days = 0, .micros = 4_294_967_295_000 },
    };
    for (want, iv.out.data.interval[0..4]) |w, g| try testing.expect(w.eqlParts(g));
}

test "interval_range.parquet: months or days beyond INTEGER fail with execution" {
    var t: TestFile = undefined;
    try openFixture(&t, "interval_range.parquet", @embedFile("fixtures/interval_range.parquet"));
    defer t.deinit();
    try testing.expectError(error.Sql, t.readAll(columnIndex(&t.file, "iv"), 2048));
    try testing.expectEqual(types.Category.execution, t.d.category);
    try testing.expect(std.mem.indexOf(u8, t.d.message, "\"iv\"") != null);
    try testing.expect(std.mem.indexOf(u8, t.d.message, "out of range") != null);
}

fn expectOpenError(bytes: []const u8, fragment: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, File.openWhole(arena_state.allocator(), "f.parquet", bytes, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, fragment) != null);
    try testing.expect(std.mem.indexOf(u8, d.message, "f.parquet") != null);
}

test "files that are not Parquet or are corrupt" {
    try expectOpenError("", "is not a Parquet file");
    try expectOpenError("PAR1PAR1", "is not a Parquet file");
    try expectOpenError("this is plain text, not a Parquet file\n", "is not a Parquet file");
    try expectOpenError("PAR1\x00\x00\x00\x00\xff\x00\x00\x00PAR1", "footer length out of range");
    try expectOpenError(@embedFile("fixtures/corrupt.parquet"), "is not a valid Parquet file");
    // A chunk offset pointing beyond the data: patch people.parquet's footer
    // by truncating the data before it.
    const people = @embedFile("fixtures/people.parquet");
    const footer_len = std.mem.readInt(u32, people[people.len - 8 ..][0..4], .little);
    const footer = people[people.len - 8 - footer_len ..];
    var shifted: [4096]u8 = undefined;
    const bytes = shifted[0 .. 4 + footer.len];
    @memcpy(bytes[0..4], "PAR1");
    @memcpy(bytes[4..], footer);
    try expectOpenError(bytes, "outside the file");
}

/// Mutates one fixture and reads one of its columns. Input: byte 0 picks
/// the fixture (bits 0-1, and bit 3 for the fifth) and the step (bit 2:
/// 2,048 rows, else 7), byte 1
/// the column among the supported ones, then (3-byte position, value)
/// quadruples each overwrite one byte. One column per run keeps a run cheap
/// on the 27-column fixtures; the fuzzer reaches every column across runs.
fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const sources = [_][]const u8{
        @embedFile("fixtures/people.parquet"),
        @embedFile("fixtures/types.parquet"),
        @embedFile("fixtures/encodings.parquet"),
        @embedFile("fixtures/encodings_v2.parquet"),
        @embedFile("fixtures/numeric.parquet"),
    };
    var mutations: [66]u8 = undefined;
    const m = mutations[0..smith.slice(&mutations)];
    if (m.len < 2) return;
    const source = sources[((m[0] & 3) | ((m[0] & 8) >> 1)) % sources.len];
    const step: u32 = if (m[0] & 4 != 0) 2048 else 7;
    const bytes = try testing.allocator.dupe(u8, source);
    defer testing.allocator.free(bytes);
    var i: usize = 2;
    while (i + 4 <= m.len) : (i += 4) {
        const pos = std.mem.readInt(u24, m[i..][0..3], .little) % bytes.len;
        bytes[pos] = m[i + 3];
    }
    var t: TestFile = undefined;
    openFixture(&t, "fuzz.parquet", bytes) catch |err| switch (err) {
        error.Sql => {
            t.deinit();
            return;
        },
        else => |e| {
            t.deinit();
            return e;
        },
    };
    defer t.deinit();
    var rows: u64 = 0;
    for (t.file.row_groups) |rg| rows += @intCast(rg.num_rows);
    if (rows > 1 << 16) return; // mutated row counts: avoid huge buffers
    var supported: usize = 0;
    for (t.file.columns) |c| supported += @intFromBool(c.kind == .supported);
    if (supported == 0) return;
    var pick = m[1] % supported;
    for (t.file.columns, 0..) |c, ci| {
        if (c.kind != .supported) continue;
        if (pick > 0) {
            pick -= 1;
            continue;
        }
        _ = t.readAll(ci, step) catch |err| switch (err) {
            error.Sql => {},
            else => |e| return e,
        };
        return;
    }
}

test "fuzz: opening and reading mutated files never panics or leaks" {
    try testing.fuzz({}, fuzzOne, .{
        .corpus = &.{
            &.{ 0, 1, 0x10, 0x00, 0x00, 0x00 },
            &.{ 5, 7, 0x20, 0x01, 0x00, 0xff, 0x40, 0x00, 0x00, 0x15 },
            &.{ 2, 13, 0x00, 0x10, 0x00, 0x07 },
            &.{ 7, 20, 0x00, 0x20, 0x01, 0x00 },
            &.{ 3, 26, 0x00, 0x18, 0x00, 0x00 },
            // numeric.parquet: its UINT_64 and FLOAT columns.
            &.{ 8, 5, 0x40, 0x00, 0x00, 0xff },
            &.{ 12, 6, 0x60, 0x00, 0x00, 0x7f },
        },
    });
}

// Statistics -----------------------------------------------------------------

fn boundsOf(t: *const TestFile, row_group: usize, name: []const u8) metadata.Bounds {
    const c = t.file.columns[columnIndex(&t.file, name)].kind.supported;
    return metadata.bounds(t.file.row_groups[row_group].columns[c.leaf].statistics, c);
}

test "statistics: pruning.parquet" {
    var t: TestFile = undefined;
    try openFixture(&t, "pruning.parquet", @embedFile("fixtures/pruning.parquet"));
    defer t.deinit();
    try testing.expectEqual(2, t.file.row_groups.len);
    const n0 = boundsOf(&t, 0, "n");
    try testing.expectEqual(0, n0.min.?.int);
    try testing.expectEqual(999, n0.max.?.int);
    try testing.expectEqual(0, n0.null_count.?);
    try testing.expectEqual(1000, boundsOf(&t, 1, "n").min.?.int);
    const s = boundsOf(&t, 1, "s");
    try testing.expectEqualStrings("v01000", s.min.?.varchar);
    try testing.expectEqualStrings("v01999", s.max.?.varchar);
    const d = boundsOf(&t, 0, "d");
    try testing.expectEqual(0.0, d.min.?.double); // written as -0.0
    try testing.expectEqual(499.5, d.max.?.double);
    const x = boundsOf(&t, 1, "x");
    try testing.expectEqual(1000 * 10_000_000_000, x.min.?.decimal);
    try testing.expectEqual(1999 * 10_000_000_000, x.max.?.decimal);
    const b = boundsOf(&t, 1, "b");
    try testing.expectEqual(false, b.min.?.boolean);
    try testing.expectEqual(false, b.max.?.boolean);
    // An all-NULL chunk: no bounds, every value NULL.
    const z = boundsOf(&t, 1, "z");
    try testing.expect(z.min == null and z.max == null);
    try testing.expectEqual(1000, z.null_count.?);
    // The chunk ranges of the damaged row group lie within the file.
    const r = t.file.chunkRange(1, columnIndex(&t.file, "n"));
    try testing.expect(r.offset > 4 and r.offset + r.len < t.bytes.len);
    try testing.expectEqual(0xAB, t.bytes[@intCast(r.offset)]);
}

test "statistics: absent, and deprecated ones only where their order is right" {
    var t: TestFile = undefined;
    try openFixture(&t, "encodings.parquet", @embedFile("fixtures/encodings.parquet"));
    const none = boundsOf(&t, 0, "i");
    try testing.expect(none.min == null and none.max == null and none.null_count == null);
    t.deinit();

    // parquet-mr 1.8 writes only the deprecated min and max.
    try openFixture(&t, "int32_decimal.parquet", @embedFile("fixtures/parquet-testing/int32_decimal.parquet"));
    const st = t.file.row_groups[0].columns[0].statistics;
    try testing.expect(st.min_value == null and st.min != null);
    const i = boundsOf(&t, 0, "value");
    try testing.expectEqual(100, i.min.?.decimal); // DECIMAL(4,2) 1.00
    try testing.expectEqual(2400, i.max.?.decimal);
    t.deinit();

    try openFixture(&t, "fixed_length_decimal.parquet", @embedFile("fixtures/parquet-testing/fixed_length_decimal.parquet"));
    defer t.deinit();
    try testing.expect(t.file.row_groups[0].columns[0].statistics.min != null);
    const flba = boundsOf(&t, 0, "value");
    try testing.expect(flba.min == null and flba.max == null);
}

test "statistics: malformed bounds count as absent" {
    const int32: Column.Supported = .{ .type = .integer, .physical = .int32, .type_length = 0, .optional = true, .leaf = 0 };
    const three = metadata.bounds(.{ .min_value = "\x01\x00\x00", .max_value = "\x02\x00\x00\x00" }, int32);
    try testing.expect(three.min == null);
    try testing.expectEqual(2, three.max.?.int);
    const negative_nulls = metadata.bounds(.{ .null_count = null }, int32);
    try testing.expect(negative_nulls.null_count == null);
    // A pair is never mixed: min_value with a deprecated max gives no max.
    const mixed = metadata.bounds(.{ .min_value = "\x01\x00\x00\x00", .max = "\x09\x00\x00\x00" }, int32);
    try testing.expect(mixed.max == null);
    const double: Column.Supported = .{ .type = .double, .physical = .double, .type_length = 0, .optional = true, .leaf = 0 };
    const nan: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, @bitCast(std.math.nan(f64))));
    const one: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, @bitCast(@as(f64, 1))));
    const with_nan = metadata.bounds(.{ .min_value = &one, .max_value = &nan }, double);
    try testing.expect(with_nan.min == null and with_nan.max == null);
    // Deprecated statistics of strings and doubles are ignored.
    try testing.expect(metadata.bounds(.{ .min = &one, .max = &one }, double).min == null);
    const string: Column.Supported = .{ .type = .varchar, .physical = .byte_array, .type_length = 0, .optional = true, .leaf = 0 };
    try testing.expect(metadata.bounds(.{ .min = "a", .max = "b" }, string).min == null);
    // Booleans: one byte, 0 or 1.
    const boolean: Column.Supported = .{ .type = .boolean, .physical = .boolean, .type_length = 0, .optional = true, .leaf = 0 };
    try testing.expect(metadata.bounds(.{ .min_value = "\x02", .max_value = "\x01" }, boolean).min == null);
    // Decimals beyond their precision.
    const dec: Column.Supported = .{ .type = types.sql_type.decimal(2, 0), .physical = .int32, .type_length = 0, .optional = true, .leaf = 0 };
    try testing.expect(metadata.bounds(.{ .min_value = "\x64\x00\x00\x00", .max_value = "\x01\x00\x00\x00" }, dec).min == null);
}

// Widening -------------------------------------------------------------------

test "reading into a wider table type: INT32 as BIGINT, decimals rescaled" {
    var t: TestFile = undefined;
    try openFixture(&t, "2024.parquet", @embedFile("fixtures/evolve/2024.parquet"));
    defer t.deinit();
    const a = t.arena_state.allocator();
    const read = struct {
        fn column(tf: *TestFile, c: usize, output: types.SqlType, out: Output) !void {
            @memset(out.validity, 0);
            var r: ColumnReader = try .init(&tf.file, c, 0, tf.file.chunkOf(tf.bytes, 0, c), output, testing.allocator, &tf.d);
            defer r.deinit();
            try r.read(2, out, 0);
        }
    };
    var validity: [1]u64 = undefined;
    const ids = try a.alloc(i64, 2);
    try read.column(&t, 0, .bigint, .{ .validity = &validity, .data = .{ .i64 = ids } });
    try testing.expectEqualSlices(i64, &.{ 1, 2 }, ids);
    // DECIMAL(9,2) into DECIMAL(18,4) (i64) and DECIMAL(38,10) (i128).
    const narrow = try a.alloc(i64, 2);
    try read.column(&t, 2, types.sql_type.decimal(18, 4), .{ .validity = &validity, .data = .{ .i64 = narrow } });
    try testing.expectEqualSlices(i64, &.{ 105000, 200000 }, narrow);
    const wide = try a.alloc(i128, 2);
    try read.column(&t, 2, types.sql_type.decimal(38, 10), .{ .validity = &validity, .data = .{ .i128 = wide } });
    try testing.expectEqualSlices(i128, &.{ 105000000000, 200000000000 }, wide);
    // Narrowing or another type is refused.
    try testing.expectError(error.Sql, ColumnReader.init(&t.file, 2, 0, t.file.chunkOf(t.bytes, 0, 2), types.sql_type.decimal(18, 1), testing.allocator, &t.d));
    try testing.expectError(error.Sql, ColumnReader.init(&t.file, 2, 0, t.file.chunkOf(t.bytes, 0, 2), types.sql_type.decimal(9, 4), testing.allocator, &t.d));
    try testing.expectError(error.Sql, ColumnReader.init(&t.file, 0, 0, t.file.chunkOf(t.bytes, 0, 0), .double, testing.allocator, &t.d));
}

fn le32(comptime values: []const i32) [values.len * 4]u8 {
    var out: [values.len * 4]u8 = undefined;
    for (values, 0..) |v, i| std.mem.writeInt(i32, out[i * 4 ..][0..4], v, .little);
    return out;
}

test "integer annotations: values are range-checked and read as unsigned" {
    const plain2 = PageSpec{ .v1 = .{ .values = 2, .encoding = .plain } };
    const t8 = try readHand(.{ .physical = .int32, .converted = .int_8 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ -128, 127 }) }}, 1);
    try testing.expectEqualSlices(i8, &.{ -128, 127 }, t8.out.data.i8);
    const t16 = try readHand(.{ .physical = .int32, .converted = .int_16 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ -32768, 32767 }) }}, 1);
    try testing.expectEqualSlices(i16, &.{ -32768, 32767 }, t16.out.data.i16);
    const u8s = try readHand(.{ .physical = .int32, .converted = .uint_8 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ 0, 255 }) }}, 1);
    try testing.expectEqualSlices(i16, &.{ 0, 255 }, u8s.out.data.i16);
    const u16s = try readHand(.{ .physical = .int32, .converted = .uint_16 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ 0, 65535 }) }}, 1);
    try testing.expectEqualSlices(i32, &.{ 0, 65535 }, u16s.out.data.i32);
    // UINT_32: the raw -1 is 4294967295.
    const u32s = try readHand(.{ .physical = .int32, .converted = .uint_32 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ 0, -1 }) }}, 1);
    try testing.expectEqualSlices(i64, &.{ 0, 4294967295 }, u32s.out.data.i64);
    // UINT_64 as DECIMAL(20,0): the raw -1 is 18446744073709551615.
    var u64_body: [16]u8 = undefined;
    std.mem.writeInt(i64, u64_body[0..8], 1, .little);
    std.mem.writeInt(i64, u64_body[8..16], -1, .little);
    const u64s = try readHand(.{ .physical = .int64, .converted = .uint_64 }, 2, &.{.{ .spec = plain2, .body = &u64_body }}, 1);
    try testing.expectEqualSlices(i128, &.{ 1, std.math.maxInt(u64) }, u64s.out.data.i128);
    // Raw values outside the annotation's range: a corrupt file.
    try expectHandError(.{ .physical = .int32, .converted = .int_8 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ 1, 300 }) }}, "range");
    try expectHandError(.{ .physical = .int32, .converted = .int_16 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ -32769, 1 }) }}, "range");
    try expectHandError(.{ .physical = .int32, .converted = .uint_8 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ 1, -1 }) }}, "range");
    try expectHandError(.{ .physical = .int32, .converted = .uint_16 }, 2, &.{.{ .spec = plain2, .body = &le32(&.{ 65536, 1 }) }}, "range");
    // Through a dictionary, every entry is checked.
    try expectHandError(.{ .physical = .int32, .converted = .int_8 }, 2, &.{
        .{ .spec = .{ .dictionary = .{ .values = 2 } }, .body = &le32(&.{ 1, 200 }) },
        .{ .spec = .{ .v1 = .{ .values = 2, .encoding = .rle_dictionary } }, .body = "\x01\x04\x00" },
    }, "range");
}

test "FLOAT columns: as REAL, and widened to DOUBLE" {
    var body: [8]u8 = undefined;
    std.mem.writeInt(u32, body[0..4], @bitCast(@as(f32, 1.1)), .little);
    std.mem.writeInt(u32, body[4..8], @bitCast(-std.math.floatMax(f32)), .little);
    const col: HandColumn = .{ .physical = .float };
    const pages = [_]HandPage{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .plain } }, .body = &body }};
    const r = try readHand(col, 2, &pages, 1);
    try testing.expectEqualSlices(f32, &.{ 1.1, -std.math.floatMax(f32) }, r.out.data.f32);
    // Byte-stream-split FLOAT: the bytes of the two values, by byte position.
    var split: [8]u8 = undefined;
    for (0..4) |j| {
        split[j * 2] = body[j];
        split[j * 2 + 1] = body[4 + j];
    }
    const bss = try readHand(col, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .byte_stream_split } }, .body = &split }}, 1);
    try testing.expectEqualSlices(f32, r.out.data.f32, bss.out.data.f32);

    var buf: [4096]u8 = undefined;
    var t: TestFile = undefined;
    try openFixture(&t, "hand.parquet", handMade(&buf, col, 2, &pages));
    defer t.deinit();
    var validity: [1]u64 = .{0};
    var out: [2]f64 = undefined;
    var reader: ColumnReader = try .init(&t.file, 0, 0, t.file.chunkOf(t.bytes, 0, 0), .double, testing.allocator, &t.d);
    defer reader.deinit();
    try reader.read(2, .{ .validity = &validity, .data = .{ .f64 = &out } }, 0);
    try testing.expectEqual(@as(f64, @as(f32, 1.1)), out[0]);
    // A FLOAT is never read as an exact type.
    try testing.expectError(error.Sql, ColumnReader.init(&t.file, 0, 0, t.file.chunkOf(t.bytes, 0, 0), types.sql_type.decimal(38, 10), testing.allocator, &t.d));
}

test "small and unsigned integers into wider table types" {
    var buf: [4096]u8 = undefined;
    var t: TestFile = undefined;
    const body = le32(&.{ -128, 127 });
    try openFixture(&t, "hand.parquet", handMade(&buf, .{ .physical = .int32, .converted = .int_8 }, 2, &.{.{ .spec = .{ .v1 = .{ .values = 2, .encoding = .plain } }, .body = &body }}));
    defer t.deinit();
    const chunk = t.file.chunkOf(t.bytes, 0, 0);
    var validity: [1]u64 = .{0};
    inline for (.{ .{ types.SqlType.smallint, "i16" }, .{ types.SqlType.integer, "i32" }, .{ types.SqlType.bigint, "i64" } }) |c| {
        var out: [2]std.meta.Elem(@FieldType(Values, c[1])) = undefined;
        var r: ColumnReader = try .init(&t.file, 0, 0, chunk, c[0], testing.allocator, &t.d);
        defer r.deinit();
        try r.read(2, .{ .validity = &validity, .data = @unionInit(Values, c[1], &out) }, 0);
        try testing.expectEqual(-128, out[0]);
        try testing.expectEqual(127, out[1]);
    }
    // TINYINT as DECIMAL(5,2): scaled.
    var dec: [2]i64 = undefined;
    var r: ColumnReader = try .init(&t.file, 0, 0, chunk, types.sql_type.decimal(5, 2), testing.allocator, &t.d);
    defer r.deinit();
    try r.read(2, .{ .validity = &validity, .data = .{ .i64 = &dec } }, 0);
    try testing.expectEqualSlices(i64, &.{ -12800, 12700 }, &dec);
    // Not into a narrower decimal or a REAL.
    try testing.expectError(error.Sql, ColumnReader.init(&t.file, 0, 0, chunk, types.sql_type.decimal(4, 2), testing.allocator, &t.d));
    try testing.expectError(error.Sql, ColumnReader.init(&t.file, 0, 0, chunk, .real, testing.allocator, &t.d));
}

test "widened dictionary columns: the dictionary is converted once" {
    var t: TestFile = undefined;
    try openFixture(&t, "people_dictionary.parquet", @embedFile("fixtures/people_dictionary.parquet"));
    defer t.deinit();
    var validity: [1]u64 = .{0};
    var out: [3]i64 = undefined;
    var r: ColumnReader = try .init(&t.file, 2, 0, t.file.chunkOf(t.bytes, 0, 2), .bigint, testing.allocator, &t.d);
    defer r.deinit();
    try r.read(3, .{ .validity = &validity, .data = .{ .i64 = &out } }, 0);
    try testing.expectEqual(0b101, validity[0]);
    try testing.expectEqual(34, out[0]);
    try testing.expectEqual(27, out[2]);
    try testing.expect(r.dictionary.?.values == .i64);
}

test "a footer read from the tail; files whose footer is not complete" {
    const people = @embedFile("fixtures/people.parquet");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const need = try File.footerSize("p.parquet", people[people.len - 8 ..], people.len, &d);
    const f = try File.open(a, "p.parquet", people[people.len - need ..], people.len, null, &d);
    try testing.expectEqual(3, f.columns.len);
    try testing.expectEqual(people.len, f.size);
    try testing.expectError(error.Sql, File.open(a, "p.parquet", people[people.len - need + 1 ..], people.len, null, &d));
    try testing.expect(std.mem.indexOf(u8, d.message, "p.parquet") != null);
    // A size that does not fit the chunk offsets.
    try testing.expectError(error.Sql, File.open(a, "p.parquet", people[people.len - need ..], need + 4, null, &d));
    try testing.expect(std.mem.indexOf(u8, d.message, "outside the file") != null);
}
