//! Parquet file metadata (the footer) and page headers: the fields the
//! reader needs, decoded from the Thrift compact protocol, and the mapping
//! of the schema to SQL columns (design D5, D6). Unknown fields are skipped.
const std = @import("std");
const types = @import("../types.zig");
const thrift = @import("thrift.zig");
const SqlType = types.SqlType;

pub const Error = thrift.Error || error{OutOfMemory};

pub const PhysicalType = enum(i32) {
    boolean = 0,
    int32 = 1,
    int64 = 2,
    int96 = 3,
    float = 4,
    double = 5,
    byte_array = 6,
    fixed_len_byte_array = 7,
    _,

    pub fn name(t: PhysicalType) []const u8 {
        return switch (t) {
            .boolean => "BOOLEAN",
            .int32 => "INT32",
            .int64 => "INT64",
            .int96 => "INT96",
            .float => "FLOAT",
            .double => "DOUBLE",
            .byte_array => "BYTE_ARRAY",
            .fixed_len_byte_array => "FIXED_LEN_BYTE_ARRAY",
            _ => "unknown physical type",
        };
    }
};

pub const Repetition = enum(i32) { required = 0, optional = 1, repeated = 2, _ };

pub const Codec = enum(i32) {
    uncompressed = 0,
    snappy = 1,
    gzip = 2,
    lzo = 3,
    brotli = 4,
    lz4 = 5,
    zstd = 6,
    lz4_raw = 7,
    _,

    pub fn name(c: Codec) []const u8 {
        return switch (c) {
            .uncompressed => "UNCOMPRESSED",
            .snappy => "SNAPPY",
            .gzip => "GZIP",
            .lzo => "LZO",
            .brotli => "BROTLI",
            .lz4 => "LZ4",
            .zstd => "ZSTD",
            .lz4_raw => "LZ4_RAW",
            _ => "unknown",
        };
    }
};

pub const Encoding = enum(i32) {
    plain = 0,
    plain_dictionary = 2,
    rle = 3,
    bit_packed = 4,
    delta_binary_packed = 5,
    delta_length_byte_array = 6,
    delta_byte_array = 7,
    rle_dictionary = 8,
    byte_stream_split = 9,
    alp = 10,
    _,

    /// The encoding's name, or `encoding <n>` for one this reader does not
    /// know.
    pub fn format(e: Encoding, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (e.name()) |n| return w.writeAll(n);
        return w.print("encoding {d}", .{@backingInt(e)});
    }

    pub fn name(e: Encoding) ?[]const u8 {
        return switch (e) {
            .plain => "PLAIN",
            .plain_dictionary => "PLAIN_DICTIONARY",
            .rle => "RLE",
            .bit_packed => "BIT_PACKED",
            .delta_binary_packed => "DELTA_BINARY_PACKED",
            .delta_length_byte_array => "DELTA_LENGTH_BYTE_ARRAY",
            .delta_byte_array => "DELTA_BYTE_ARRAY",
            .rle_dictionary => "RLE_DICTIONARY",
            .byte_stream_split => "BYTE_STREAM_SPLIT",
            .alp => "ALP",
            _ => null,
        };
    }
};

pub const PageType = enum(i32) { data_page = 0, index_page = 1, dictionary_page = 2, data_page_v2 = 3, _ };

/// Logical type annotations (the `LogicalType` union); only the parameters
/// the mapping needs are kept.
pub const LogicalType = union(enum) {
    string,
    map,
    list,
    @"enum",
    decimal: struct { scale: i32, precision: i32 },
    date,
    time: TimeType,
    timestamp: TimeType,
    integer: struct { bit_width: i8, signed: bool },
    unknown,
    json,
    bson,
    uuid,
    float16,
    other: i16,
};

pub const TimeUnit = enum { millis, micros, nanos, unknown };

/// The parameters of the `TIME` and `TIMESTAMP` logical types.
pub const TimeType = struct { unit: TimeUnit, utc: bool };

/// Legacy converted types, by their Thrift value.
pub const ConvertedType = enum(i32) {
    utf8 = 0,
    map = 1,
    map_key_value = 2,
    list = 3,
    @"enum" = 4,
    decimal = 5,
    date = 6,
    time_millis = 7,
    time_micros = 8,
    timestamp_millis = 9,
    timestamp_micros = 10,
    uint_8 = 11,
    uint_16 = 12,
    uint_32 = 13,
    uint_64 = 14,
    int_8 = 15,
    int_16 = 16,
    int_32 = 17,
    int_64 = 18,
    json = 19,
    bson = 20,
    interval = 21,
    _,
};

pub const SchemaElement = struct {
    type: ?PhysicalType = null,
    type_length: ?i32 = null,
    repetition: ?Repetition = null,
    name: []const u8 = "",
    num_children: i32 = 0,
    converted: ?ConvertedType = null,
    scale: ?i32 = null,
    precision: ?i32 = null,
    logical: ?LogicalType = null,
};

pub const ColumnChunk = struct {
    type: PhysicalType,
    codec: Codec,
    num_values: i64,
    data_page_offset: i64,
    dictionary_page_offset: ?i64,
    total_compressed_size: i64,
    statistics: Statistics = .{},
};

/// A column chunk's statistics (design D8 of zig-parquet-file-sets); byte
/// slices point into the footer. Absent fields are null. Values are
/// encoded as the physical type stores them; `bounds` decodes them.
pub const Statistics = struct {
    /// Deprecated, in an order some writers got wrong: used only for
    /// `BOOLEAN`, `INT32` and `INT64` (fields 2 and 1).
    min: ?[]const u8 = null,
    max: ?[]const u8 = null,
    null_count: ?i64 = null,
    /// Fields 6 and 5.
    min_value: ?[]const u8 = null,
    max_value: ?[]const u8 = null,
};

pub const RowGroup = struct {
    num_rows: i64,
    /// One per leaf column, in schema order.
    columns: []const ColumnChunk,
};

pub const FileMetaData = struct {
    schema: []const SchemaElement,
    num_rows: i64,
    row_groups: []const RowGroup,
};

pub const DataPageHeader = struct {
    num_values: i32,
    encoding: Encoding,
    definition_level_encoding: Encoding,
};

pub const DictionaryPageHeader = struct {
    num_values: i32,
    encoding: Encoding,
};

pub const DataPageHeaderV2 = struct {
    num_values: i32,
    num_nulls: i32,
    num_rows: i32,
    encoding: Encoding,
    definition_levels_byte_length: i32,
    repetition_levels_byte_length: i32,
    is_compressed: bool = true,
};

pub const PageHeader = struct {
    type: PageType,
    uncompressed_page_size: i32,
    compressed_page_size: i32,
    data_page: ?DataPageHeader = null,
    dictionary_page: ?DictionaryPageHeader = null,
    data_page_v2: ?DataPageHeaderV2 = null,
};

// Decoding ---------------------------------------------------------------

const Reader = thrift.Reader;

fn missing(r: *Reader) thrift.Error {
    return r.fail("a required metadata field is missing");
}

/// Decodes the footer's `FileMetaData`. Strings point into `bytes`.
pub fn decodeFileMetaData(a: std.mem.Allocator, r: *Reader) Error!FileMetaData {
    var schema: ?[]SchemaElement = null;
    var num_rows: ?i64 = null;
    var row_groups: ?[]RowGroup = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        2 => {
            try r.expect(f, .list);
            const l = try listOf(r, .@"struct");
            const s = try a.alloc(SchemaElement, l.len);
            for (s) |*e| e.* = try decodeSchemaElement(r);
            schema = s;
        },
        3 => {
            try r.expect(f, .i64);
            num_rows = try r.readI64();
        },
        4 => {
            try r.expect(f, .list);
            const l = try listOf(r, .@"struct");
            const g = try a.alloc(RowGroup, l.len);
            for (g) |*e| e.* = try decodeRowGroup(a, r);
            row_groups = g;
        },
        else => try r.skip(f.type, false),
    };
    return .{
        .schema = schema orelse return missing(r),
        .num_rows = num_rows orelse return missing(r),
        .row_groups = row_groups orelse return missing(r),
    };
}

fn listOf(r: *Reader, elem: thrift.Type) thrift.Error!thrift.List {
    const l = try r.readList();
    if (l.len > 0 and l.elem != elem) return r.fail("metadata list has an unexpected element type");
    return l;
}

fn decodeSchemaElement(r: *Reader) thrift.Error!SchemaElement {
    var e: SchemaElement = .{};
    var has_name = false;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i32);
            e.type = @fromBackingInt(@intCast(try r.readI32()));
        },
        2 => {
            try r.expect(f, .i32);
            e.type_length = try r.readI32();
        },
        3 => {
            try r.expect(f, .i32);
            e.repetition = @fromBackingInt(@intCast(try r.readI32()));
        },
        4 => {
            try r.expect(f, .binary);
            e.name = try r.readBinary();
            has_name = true;
        },
        5 => {
            try r.expect(f, .i32);
            e.num_children = try r.readI32();
        },
        6 => {
            try r.expect(f, .i32);
            e.converted = @fromBackingInt(@intCast(try r.readI32()));
        },
        7 => {
            try r.expect(f, .i32);
            e.scale = try r.readI32();
        },
        8 => {
            try r.expect(f, .i32);
            e.precision = try r.readI32();
        },
        10 => {
            try r.expect(f, .@"struct");
            e.logical = try decodeLogicalType(r);
        },
        else => try r.skip(f.type, false),
    };
    if (!has_name) return missing(r);
    return e;
}

fn decodeLogicalType(r: *Reader) thrift.Error!?LogicalType {
    var result: ?LogicalType = null;
    try r.beginStruct();
    while (try r.nextField()) |f| {
        if (f.type != .@"struct") {
            try r.skip(f.type, false);
            continue;
        }
        result = switch (f.id) {
            1 => .string,
            2 => .map,
            3 => .list,
            4 => .@"enum",
            5 => {
                result = try decodeDecimal(r);
                continue;
            },
            6 => .date,
            7 => {
                result = .{ .time = try decodeTimeUnit(r) };
                continue;
            },
            8 => {
                result = .{ .timestamp = try decodeTimeUnit(r) };
                continue;
            },
            10 => {
                result = try decodeInteger(r);
                continue;
            },
            11 => .unknown,
            12 => .json,
            13 => .bson,
            14 => .uuid,
            15 => .float16,
            else => .{ .other = f.id },
        };
        try r.skip(.@"struct", false);
    }
    return result;
}

fn decodeDecimal(r: *Reader) thrift.Error!LogicalType {
    var scale: ?i32 = null;
    var precision: ?i32 = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i32);
            scale = try r.readI32();
        },
        2 => {
            try r.expect(f, .i32);
            precision = try r.readI32();
        },
        else => try r.skip(f.type, false),
    };
    return .{ .decimal = .{ .scale = scale orelse return missing(r), .precision = precision orelse return missing(r) } };
}

fn decodeTimeUnit(r: *Reader) thrift.Error!TimeType {
    var unit: TimeUnit = .unknown;
    var utc = false;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => utc = try f.boolean(),
        2 => {
            try r.expect(f, .@"struct");
            try r.beginStruct();
            while (try r.nextField()) |u| {
                unit = switch (u.id) {
                    1 => .millis,
                    2 => .micros,
                    3 => .nanos,
                    else => .unknown,
                };
                try r.skip(u.type, false);
            }
        },
        else => try r.skip(f.type, false),
    };
    return .{ .unit = unit, .utc = utc };
}

fn decodeInteger(r: *Reader) thrift.Error!LogicalType {
    var bit_width: ?i8 = null;
    var signed: ?bool = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i8);
            bit_width = try r.readI8();
        },
        2 => signed = try f.boolean(),
        else => try r.skip(f.type, false),
    };
    return .{ .integer = .{ .bit_width = bit_width orelse return missing(r), .signed = signed orelse return missing(r) } };
}

fn decodeRowGroup(a: std.mem.Allocator, r: *Reader) Error!RowGroup {
    var columns: ?[]ColumnChunk = null;
    var num_rows: ?i64 = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .list);
            const l = try listOf(r, .@"struct");
            const c = try a.alloc(ColumnChunk, l.len);
            for (c) |*e| e.* = try decodeColumnChunk(r);
            columns = c;
        },
        3 => {
            try r.expect(f, .i64);
            num_rows = try r.readI64();
        },
        else => try r.skip(f.type, false),
    };
    return .{ .columns = columns orelse return missing(r), .num_rows = num_rows orelse return missing(r) };
}

fn decodeColumnChunk(r: *Reader) thrift.Error!ColumnChunk {
    var meta: ?ColumnChunk = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .binary);
            _ = try r.readBinary();
            return r.fail("column chunks in other files are not supported");
        },
        3 => {
            try r.expect(f, .@"struct");
            meta = try decodeColumnMetaData(r);
        },
        else => try r.skip(f.type, false),
    };
    return meta orelse missing(r);
}

fn decodeColumnMetaData(r: *Reader) thrift.Error!ColumnChunk {
    var t: ?PhysicalType = null;
    var codec: ?Codec = null;
    var num_values: ?i64 = null;
    var total_compressed_size: ?i64 = null;
    var data_page_offset: ?i64 = null;
    var dictionary_page_offset: ?i64 = null;
    var statistics: Statistics = .{};
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i32);
            t = @fromBackingInt(@intCast(try r.readI32()));
        },
        4 => {
            try r.expect(f, .i32);
            codec = @fromBackingInt(@intCast(try r.readI32()));
        },
        5 => {
            try r.expect(f, .i64);
            num_values = try r.readI64();
        },
        7 => {
            try r.expect(f, .i64);
            total_compressed_size = try r.readI64();
        },
        9 => {
            try r.expect(f, .i64);
            data_page_offset = try r.readI64();
        },
        11 => {
            try r.expect(f, .i64);
            dictionary_page_offset = try r.readI64();
        },
        12 => if (f.type == .@"struct") {
            statistics = try decodeStatistics(r);
        } else try r.skip(f.type, false),
        else => try r.skip(f.type, false),
    };
    return .{
        .type = t orelse return missing(r),
        .codec = codec orelse return missing(r),
        .num_values = num_values orelse return missing(r),
        .total_compressed_size = total_compressed_size orelse return missing(r),
        .data_page_offset = data_page_offset orelse return missing(r),
        .dictionary_page_offset = dictionary_page_offset,
        .statistics = statistics,
    };
}

/// Statistics are an optimization: fields of an unexpected type are
/// skipped as if absent.
fn decodeStatistics(r: *Reader) thrift.Error!Statistics {
    var st: Statistics = .{};
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1, 2, 5, 6 => if (f.type == .binary) {
            const v = try r.readBinary();
            switch (f.id) {
                1 => st.max = v,
                2 => st.min = v,
                5 => st.max_value = v,
                else => st.min_value = v,
            }
        } else try r.skip(f.type, false),
        3 => if (f.type == .i64) {
            const n = try r.readI64();
            st.null_count = if (n >= 0) n else null;
        } else try r.skip(f.type, false),
        else => try r.skip(f.type, false),
    };
    return st;
}

/// A column chunk's bounds, decoded for its SQL type; absent where the
/// statistics do not give them or give them malformed.
pub const Bounds = struct {
    min: ?types.Value = null,
    max: ?types.Value = null,
    null_count: ?u64 = null,
};

/// The bounds of a chunk of column `s`: `min_value`/`max_value`, else the
/// deprecated `min`/`max` for `BOOLEAN`, and for `INT32` and `INT64`
/// without an unsigned annotation (writers before PARQUET-686 wrote them in
/// signed order, wrong for unsigned values). A NaN bound means no bounds.
pub fn bounds(st: Statistics, s: Column.Supported) Bounds {
    var b: Bounds = .{ .null_count = if (st.null_count) |n| @intCast(n) else null };
    // One pair or the other, never mixed.
    const legacy = s.physical == .boolean or
        ((s.physical == .int32 or s.physical == .int64) and !s.integer.isUnsigned());
    const current = st.min_value != null or st.max_value != null;
    const min_bytes = if (current) st.min_value else if (legacy) st.min else null;
    const max_bytes = if (current) st.max_value else if (legacy) st.max else null;
    b.min = if (min_bytes) |m| boundValue(m, s) else null;
    b.max = if (max_bytes) |m| boundValue(m, s) else null;
    if (b.min) |v| if (v == .double and std.math.isNan(v.double)) {
        b.min = null;
        b.max = null;
    };
    if (b.max) |v| if (v == .double and std.math.isNan(v.double)) {
        b.min = null;
        b.max = null;
    };
    return b;
}

/// A bound as a value of the column's type; null if malformed or outside
/// the column's integer annotation. Unsigned columns are read as unsigned.
fn boundValue(bytes: []const u8, s: Column.Supported) ?types.Value {
    if (s.temporal != .none) {
        // INT96 statistics have no defined order: never used.
        const raw: i64 = switch (s.physical) {
            .int32 => if (bytes.len == 4) std.mem.readInt(i32, bytes[0..4], .little) else return null,
            .int64 => if (bytes.len == 8) std.mem.readInt(i64, bytes[0..8], .little) else return null,
            else => return null,
        };
        return .{ .int = temporalValue(s.temporal, raw) orelse return null };
    }
    if (s.type.isInteger() or s.integer != .plain) {
        const unsigned = s.integer.isUnsigned();
        const v: i128 = switch (s.physical) {
            .int32 => if (bytes.len != 4) return null else if (unsigned) std.mem.readInt(u32, bytes[0..4], .little) else std.mem.readInt(i32, bytes[0..4], .little),
            .int64 => if (bytes.len != 8) return null else if (unsigned) std.mem.readInt(u64, bytes[0..8], .little) else std.mem.readInt(i64, bytes[0..8], .little),
            else => return null,
        };
        if (v < s.integer.min() or v > s.integer.max()) return null;
        return if (s.type == .decimal) .{ .decimal = v } else .{ .int = @intCast(v) };
    }
    switch (s.type) {
        .boolean => return if (bytes.len == 1 and bytes[0] <= 1) .{ .boolean = bytes[0] == 1 } else null,
        .tinyint, .smallint, .integer, .bigint => return null,
        .real => return if (bytes.len == 4) .{ .double = @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little))) } else null,
        .double => return if (bytes.len == 8) .{ .double = @bitCast(std.mem.readInt(u64, bytes[0..8], .little)) } else null,
        .varchar => return .{ .varchar = bytes },
        .decimal => |d| {
            const v: i128 = switch (s.physical) {
                .int32 => if (bytes.len == 4) std.mem.readInt(i32, bytes[0..4], .little) else return null,
                .int64 => if (bytes.len == 8) std.mem.readInt(i64, bytes[0..8], .little) else return null,
                .fixed_len_byte_array => if (bytes.len == s.type_length and bytes.len >= 1 and bytes.len <= 16) bigEndian(bytes) else return null,
                else => return null,
            };
            const limit = std.math.pow(i128, 10, d.precision);
            if (v >= limit or v <= -limit) return null;
            return .{ .decimal = v };
        },
        .null, .added, .date, .time, .timestamp, .timestamptz, .interval => return null,
    }
}

/// A big-endian two's complement integer of 1 to 16 bytes.
pub fn bigEndian(bytes: []const u8) i128 {
    var v: u128 = 0;
    for (bytes) |b| v = (v << 8) | b;
    const bits: u8 = @intCast(bytes.len * 8);
    if (bits == 128) return @bitCast(v);
    const shift: u7 = @intCast(128 - @as(u16, bits));
    return @as(i128, @bitCast(v << shift)) >> shift;
}

/// Decodes a page header; `r.pos` ends just after it.
pub fn decodePageHeader(r: *Reader) thrift.Error!PageHeader {
    var t: ?PageType = null;
    var uncompressed: ?i32 = null;
    var compressed: ?i32 = null;
    var data_page: ?DataPageHeader = null;
    var dictionary_page: ?DictionaryPageHeader = null;
    var data_page_v2: ?DataPageHeaderV2 = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i32);
            t = @fromBackingInt(@intCast(try r.readI32()));
        },
        2 => {
            try r.expect(f, .i32);
            uncompressed = try r.readI32();
        },
        3 => {
            try r.expect(f, .i32);
            compressed = try r.readI32();
        },
        5 => {
            try r.expect(f, .@"struct");
            data_page = try decodeDataPageHeader(r);
        },
        7 => {
            try r.expect(f, .@"struct");
            dictionary_page = try decodeDictionaryPageHeader(r);
        },
        8 => {
            try r.expect(f, .@"struct");
            data_page_v2 = try decodeDataPageHeaderV2(r);
        },
        else => try r.skip(f.type, false),
    };
    const h: PageHeader = .{
        .type = t orelse return missing(r),
        .uncompressed_page_size = uncompressed orelse return missing(r),
        .compressed_page_size = compressed orelse return missing(r),
        .data_page = data_page,
        .dictionary_page = dictionary_page,
        .data_page_v2 = data_page_v2,
    };
    if (h.uncompressed_page_size < 0 or h.compressed_page_size < 0) return r.fail("negative page size");
    return h;
}

fn decodeDataPageHeader(r: *Reader) thrift.Error!DataPageHeader {
    var num_values: ?i32 = null;
    var encoding: ?Encoding = null;
    var def: ?Encoding = null;
    var rep: ?Encoding = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i32);
            num_values = try r.readI32();
        },
        2 => {
            try r.expect(f, .i32);
            encoding = @fromBackingInt(@intCast(try r.readI32()));
        },
        3 => {
            try r.expect(f, .i32);
            def = @fromBackingInt(@intCast(try r.readI32()));
        },
        4 => {
            try r.expect(f, .i32);
            rep = @fromBackingInt(@intCast(try r.readI32()));
        },
        else => try r.skip(f.type, false),
    };
    if (rep == null) return missing(r);
    const n = num_values orelse return missing(r);
    if (n < 0) return r.fail("negative number of values in a page");
    return .{ .num_values = n, .encoding = encoding orelse return missing(r), .definition_level_encoding = def orelse return missing(r) };
}

fn decodeDictionaryPageHeader(r: *Reader) thrift.Error!DictionaryPageHeader {
    var num_values: ?i32 = null;
    var encoding: ?Encoding = null;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1 => {
            try r.expect(f, .i32);
            num_values = try r.readI32();
        },
        2 => {
            try r.expect(f, .i32);
            encoding = @fromBackingInt(@intCast(try r.readI32()));
        },
        else => try r.skip(f.type, false),
    };
    const n = num_values orelse return missing(r);
    if (n < 0) return r.fail("negative number of values in a dictionary page");
    return .{ .num_values = n, .encoding = encoding orelse return missing(r) };
}

fn decodeDataPageHeaderV2(r: *Reader) thrift.Error!DataPageHeaderV2 {
    var fields: [6]?i32 = @splat(null);
    var is_compressed = true;
    try r.beginStruct();
    while (try r.nextField()) |f| switch (f.id) {
        1...6 => {
            try r.expect(f, .i32);
            fields[@intCast(f.id - 1)] = try r.readI32();
        },
        7 => is_compressed = try f.boolean(),
        else => try r.skip(f.type, false),
    };
    var v: [6]i32 = undefined;
    for (fields, &v) |field, *x| {
        x.* = field orelse return missing(r);
        if (x.* < 0) return r.fail("a negative count or length in a data page header");
    }
    return .{
        .num_values = v[0],
        .num_nulls = v[1],
        .num_rows = v[2],
        .encoding = @fromBackingInt(v[3]),
        .definition_levels_byte_length = v[4],
        .repetition_levels_byte_length = v[5],
        .is_compressed = is_compressed,
    };
}

// Schema mapping -----------------------------------------------------------

/// A top-level column of the file.
pub const Column = struct {
    name: []const u8,
    kind: union(enum) {
        supported: Supported,
        /// The Parquet type, for messages (`TIMESTAMP(MICROS)`, `LIST`, ...).
        unsupported: []const u8,
    },

    pub const Supported = struct {
        type: SqlType,
        physical: PhysicalType,
        /// The integer annotation of an `INT32`/`INT64` column, whose
        /// values the reader range-checks (and reads as unsigned).
        integer: Integer = .plain,
        /// Byte length of a `FIXED_LEN_BYTE_ARRAY`.
        type_length: u32,
        optional: bool,
        /// Index of the column's chunk in every row group.
        leaf: u32,
        /// For `DATE`, `TIME` and `TIMESTAMP` columns: how the stored
        /// values convert (design D10 of dates-and-times).
        temporal: Temporal = .none,
    };
};

/// A stored date, time or timestamp in the SQL type's unit (days, or
/// microseconds), or null if it is outside the type's range (design D10
/// of dates-and-times). Nanoseconds round half up to the later instant.
pub fn temporalValue(t: Temporal, raw: i64) ?i64 {
    const dt = types.datetime;
    const v: i128 = switch (t) {
        .none, .int96 => return null,
        .date => return if (dt.dateInRange(raw)) raw else null,
        .time_ms, .ts_ms => @as(i128, raw) * 1000,
        .time_us, .ts_us => raw,
        .time_ns, .ts_ns => @divFloor(@as(i128, raw) + 500, 1000),
    };
    const ok = switch (t) {
        .time_ms, .time_us, .time_ns => v >= 0 and v <= dt.max_time,
        else => v >= dt.min_timestamp and v <= dt.max_timestamp,
    };
    return if (ok) @intCast(v) else null;
}

/// An `INT96` timestamp (12 bytes: little-endian nanoseconds of the day,
/// then the Julian day) in microseconds, or null outside the range.
pub fn int96Value(bytes: *const [12]u8) ?i64 {
    const nanos = std.mem.readInt(i64, bytes[0..8], .little);
    const julian = std.mem.readInt(i32, bytes[8..12], .little);
    const v = (@as(i128, julian) - 2_440_588) * types.datetime.day_us + @divFloor(@as(i128, nanos) + 500, 1000);
    if (v < types.datetime.min_timestamp or v > types.datetime.max_timestamp) return null;
    return @intCast(v);
}

/// The storage of a date, time or timestamp column.
pub const Temporal = enum {
    none,
    /// `INT32` days.
    date,
    /// `INT32` milliseconds, `INT64` micro- or nanoseconds since midnight.
    time_ms,
    time_us,
    time_ns,
    /// `INT64` milli-, micro- or nanoseconds since 1970-01-01.
    ts_ms,
    ts_us,
    ts_ns,
    /// `INT96`: nanoseconds of the day and a Julian day.
    int96,
};

/// The integer annotation of a column, as far as its values need checks:
/// `plain` for signed 32/64-bit integers and columns that are no integers.
pub const Integer = enum {
    plain,
    int8,
    int16,
    uint8,
    uint16,
    uint32,
    uint64,

    pub fn isUnsigned(i: Integer) bool {
        return switch (i) {
            .uint8, .uint16, .uint32, .uint64 => true,
            else => false,
        };
    }

    /// The range of values the annotation allows.
    pub fn min(i: Integer) i128 {
        return switch (i) {
            .plain => std.math.minInt(i64),
            .int8 => std.math.minInt(i8),
            .int16 => std.math.minInt(i16),
            .uint8, .uint16, .uint32, .uint64 => 0,
        };
    }

    pub fn max(i: Integer) i128 {
        return switch (i) {
            .plain => std.math.maxInt(i64),
            .int8 => std.math.maxInt(i8),
            .int16 => std.math.maxInt(i16),
            .uint8 => std.math.maxInt(u8),
            .uint16 => std.math.maxInt(u16),
            .uint32 => std.math.maxInt(u32),
            .uint64 => std.math.maxInt(u64),
        };
    }
};

/// Maps the schema's top-level fields to columns. `leaf_count` receives the
/// number of leaf columns (column chunks per row group).
pub fn mapSchema(a: std.mem.Allocator, r: *Reader, schema: []const SchemaElement, leaf_count: *u32) Error![]Column {
    if (schema.len == 0) return r.fail("the schema is empty");
    const root = schema[0];
    if (root.num_children < 0) return r.fail("negative number of schema children");
    const columns = try a.alloc(Column, @intCast(@min(@as(usize, @intCast(root.num_children)), schema.len)));
    var i: usize = 1;
    var leaves: u32 = 0;
    for (columns) |*c| {
        if (i >= schema.len) return r.fail("the schema has fewer elements than it declares");
        const e = schema[i];
        c.name = e.name;
        if (e.num_children < 0) return r.fail("negative number of schema children");
        if (e.num_children > 0) {
            // A group: skip its subtree, counting leaves.
            var pending: usize = @intCast(e.num_children);
            i += 1;
            while (pending > 0) : (pending -= 1) {
                if (i >= schema.len) return r.fail("the schema has fewer elements than it declares");
                const child = schema[i];
                if (child.num_children < 0) return r.fail("negative number of schema children");
                if (child.num_children == 0) {
                    leaves = std.math.add(u32, leaves, 1) catch return r.fail("too many columns");
                } else pending = std.math.add(usize, pending, @intCast(child.num_children)) catch return r.fail("too many columns");
                i += 1;
            }
            c.kind = .{ .unsupported = groupName(e) };
            continue;
        }
        const leaf = leaves;
        leaves = std.math.add(u32, leaves, 1) catch return r.fail("too many columns");
        i += 1;
        const physical = e.type orelse return r.fail("a schema leaf has no type");
        switch (physical) {
            _ => return r.fail("a schema leaf has an invalid physical type"),
            else => {},
        }
        const rep = e.repetition orelse .required;
        if (rep == .repeated) {
            c.kind = .{ .unsupported = try std.fmt.allocPrint(a, "repeated {s}", .{physical.name()}) };
            continue;
        }
        if (rep != .required and rep != .optional) return r.fail("invalid repetition");
        c.kind = switch (try mapType(a, e, physical)) {
            .sql => |t| .{ .supported = .{
                .temporal = temporalOf(e, physical),
                .type = t,
                .physical = physical,
                .integer = if (intAnnotation(e)) |int| integerOf(int) else .plain,
                .type_length = if (e.type_length) |l| std.math.cast(u32, l) orelse 0 else 0,
                .optional = rep == .optional,
                .leaf = leaf,
            } },
            .unsupported => |name| .{ .unsupported = name },
        };
    }
    if (i != schema.len) return r.fail("the schema has more elements than it declares");
    leaf_count.* = leaves;
    return columns;
}

fn groupName(e: SchemaElement) []const u8 {
    if (e.logical) |l| switch (l) {
        .list => return "LIST",
        .map => return "MAP",
        else => {},
    };
    if (e.converted) |c| switch (c) {
        .list => return "LIST",
        .map, .map_key_value => return "MAP",
        else => {},
    };
    return "STRUCT";
}

const Mapped = union(enum) { sql: SqlType, unsupported: []const u8 };

const IntAnnotation = struct { bit_width: i8, signed: bool };

/// The integer annotation of an element, logical or legacy.
fn intAnnotation(e: SchemaElement) ?IntAnnotation {
    if (e.logical) |l| return switch (l) {
        .integer => |int| .{ .bit_width = int.bit_width, .signed = int.signed },
        else => null,
    };
    const c = e.converted orelse return null;
    return switch (c) {
        .int_8 => .{ .bit_width = 8, .signed = true },
        .int_16 => .{ .bit_width = 16, .signed = true },
        .int_32 => .{ .bit_width = 32, .signed = true },
        .int_64 => .{ .bit_width = 64, .signed = true },
        .uint_8 => .{ .bit_width = 8, .signed = false },
        .uint_16 => .{ .bit_width = 16, .signed = false },
        .uint_32 => .{ .bit_width = 32, .signed = false },
        .uint_64 => .{ .bit_width = 64, .signed = false },
        else => null,
    };
}

fn integerOf(int: IntAnnotation) Integer {
    return switch (int.bit_width) {
        8 => if (int.signed) .int8 else .uint8,
        16 => if (int.signed) .int16 else .uint16,
        32 => if (int.signed) .plain else .uint32,
        else => if (int.signed) .plain else .uint64,
    };
}

/// An integer annotation's SQL type (design D1 and D8 of numeric-types):
/// signed widths as themselves, unsigned ones as the next wider signed
/// type, so every value stays exact.
fn mapInteger(a: std.mem.Allocator, int: IntAnnotation, physical: PhysicalType) error{OutOfMemory}!Mapped {
    const want: PhysicalType = if (int.bit_width == 64) .int64 else .int32;
    const t: ?SqlType = switch (int.bit_width) {
        8 => if (int.signed) .tinyint else .smallint,
        16 => if (int.signed) .smallint else .integer,
        32 => if (int.signed) .integer else .bigint,
        64 => if (int.signed) .bigint else types.sql_type.decimal(20, 0),
        else => null,
    };
    const name = if (int.signed) "INT" else "UINT";
    if (t == null) return .{ .unsupported = try std.fmt.allocPrint(a, "{s}{d}", .{ name, int.bit_width }) };
    if (physical != want) return .{ .unsupported = try std.fmt.allocPrint(a, "{s}{d} on {s}", .{ name, int.bit_width, physical.name() }) };
    return .{ .sql = t.? };
}

/// The storage of a column `mapType` maps to `DATE`, `TIME` or
/// `TIMESTAMP`, or `.none`.
fn temporalOf(e: SchemaElement, physical: PhysicalType) Temporal {
    if (e.logical) |l| return switch (l) {
        .date => .date,
        .time => |t| switch (t.unit) {
            .millis => .time_ms,
            .micros => .time_us,
            .nanos => .time_ns,
            .unknown => .none,
        },
        .timestamp => |t| switch (t.unit) {
            .millis => .ts_ms,
            .micros => .ts_us,
            .nanos => .ts_ns,
            .unknown => .none,
        },
        else => .none,
    };
    if (e.converted) |c| return switch (c) {
        .date => .date,
        .time_millis => .time_ms,
        .time_micros => .time_us,
        .timestamp_millis => .ts_ms,
        .timestamp_micros => .ts_us,
        else => .none,
    };
    return if (physical == .int96) .int96 else .none;
}

/// A date, time or timestamp annotation on its physical type, or the
/// reason it is unsupported.
fn mapTemporal(a: std.mem.Allocator, name: []const u8, t: SqlType, physical: PhysicalType, want: PhysicalType) error{OutOfMemory}!Mapped {
    if (physical != want) return .{ .unsupported = try std.fmt.allocPrint(a, "{s} on {s}", .{ name, physical.name() }) };
    return .{ .sql = t };
}

/// A time or timestamp of a unit. Timestamps adjusted to UTC are instants
/// (`TIMESTAMP WITH TIME ZONE`); times adjusted to UTC are read as `TIME`,
/// the time of day in UTC (design D10 of time-zones).
fn mapTime(a: std.mem.Allocator, comptime what: []const u8, t: TimeType, physical: PhysicalType) error{OutOfMemory}!Mapped {
    const sql: SqlType = if (comptime std.mem.eql(u8, what, "TIME")) .time else if (t.utc) .timestamptz else .timestamp;
    const name = try std.fmt.allocPrint(a, what ++ "({s})", .{unitName(t.unit)});
    return switch (t.unit) {
        .unknown => .{ .unsupported = name },
        .millis => mapTemporal(a, name, sql, physical, if (sql == .time) .int32 else .int64),
        .micros, .nanos => mapTemporal(a, name, sql, physical, .int64),
    };
}

fn mapType(a: std.mem.Allocator, e: SchemaElement, physical: PhysicalType) error{OutOfMemory}!Mapped {
    if (e.logical) |l| return switch (l) {
        .string => if (physical == .byte_array) .{ .sql = .varchar } else .{ .unsupported = try std.fmt.allocPrint(a, "STRING on {s}", .{physical.name()}) },
        .decimal => |d| mapDecimal(a, e, physical, d.precision, d.scale),
        .integer => |int| mapInteger(a, .{ .bit_width = int.bit_width, .signed = int.signed }, physical),
        .time => |t| mapTime(a, "TIME", t, physical),
        .timestamp => |t| mapTime(a, "TIMESTAMP", t, physical),
        .map => .{ .unsupported = "MAP" },
        .list => .{ .unsupported = "LIST" },
        .@"enum" => .{ .unsupported = "ENUM" },
        .date => mapTemporal(a, "DATE", .date, physical, .int32),
        .unknown => .{ .unsupported = "UNKNOWN" },
        .json => .{ .unsupported = "JSON" },
        .bson => .{ .unsupported = "BSON" },
        .uuid => .{ .unsupported = "UUID" },
        .float16 => .{ .unsupported = "FLOAT16" },
        .other => |id| .{ .unsupported = try std.fmt.allocPrint(a, "logical type {d}", .{id}) },
    };
    if (e.converted) |c| return switch (c) {
        .utf8 => if (physical == .byte_array) .{ .sql = .varchar } else .{ .unsupported = try std.fmt.allocPrint(a, "UTF8 on {s}", .{physical.name()}) },
        .decimal => mapDecimal(a, e, physical, e.precision orelse -1, e.scale orelse 0),
        .int_8, .int_16, .int_32, .int_64, .uint_8, .uint_16, .uint_32, .uint_64 => mapInteger(a, intAnnotation(e).?, physical),
        // The legacy timestamps are adjusted to UTC by the format's
        // definition: instants (design D10 of time-zones).
        .date => mapTemporal(a, "DATE", .date, physical, .int32),
        .time_millis => mapTemporal(a, "TIME(MILLIS)", .time, physical, .int32),
        .time_micros => mapTemporal(a, "TIME(MICROS)", .time, physical, .int64),
        .timestamp_millis => mapTemporal(a, "TIMESTAMP(MILLIS)", .timestamptz, physical, .int64),
        .timestamp_micros => mapTemporal(a, "TIMESTAMP(MICROS)", .timestamptz, physical, .int64),
        .@"enum" => .{ .unsupported = "ENUM" },
        .json => .{ .unsupported = "JSON" },
        .bson => .{ .unsupported = "BSON" },
        .interval => .{ .unsupported = "INTERVAL" },
        .map, .map_key_value => .{ .unsupported = "MAP" },
        .list => .{ .unsupported = "LIST" },
        _ => .{ .unsupported = try std.fmt.allocPrint(a, "converted type {d}", .{@backingInt(c)}) },
    };
    return switch (physical) {
        .boolean => .{ .sql = .boolean },
        .int32 => .{ .sql = .integer },
        .int64 => .{ .sql = .bigint },
        .float => .{ .sql = .real },
        .double => .{ .sql = .double },
        .int96 => .{ .sql = .timestamp },
        else => .{ .unsupported = physical.name() },
    };
}

fn unitName(u: TimeUnit) []const u8 {
    return switch (u) {
        .millis => "MILLIS",
        .micros => "MICROS",
        .nanos => "NANOS",
        .unknown => "unknown unit",
    };
}

/// Decimal digits a two's complement integer of `n` bytes always holds.
const flba_digits = [_]u8{ 0, 2, 4, 6, 9, 11, 14, 16, 18, 21, 23, 26, 28, 31, 33, 35, 38 };

fn mapDecimal(a: std.mem.Allocator, e: SchemaElement, physical: PhysicalType, precision: i32, scale: i32) error{OutOfMemory}!Mapped {
    const unsupported: Mapped = .{ .unsupported = try std.fmt.allocPrint(a, "DECIMAL({d},{d}) on {s}", .{ precision, scale, physical.name() }) };
    if (precision < 1 or precision > types.sql_type.max_decimal_precision or scale < 0 or scale > precision) return unsupported;
    const fits = switch (physical) {
        .int32 => precision <= 9,
        .int64 => precision <= 18,
        .fixed_len_byte_array => blk: {
            const len = e.type_length orelse break :blk false;
            break :blk len >= 1 and len <= 16 and precision <= flba_digits[@intCast(len)];
        },
        else => false,
    };
    if (!fits) return unsupported;
    return .{ .sql = types.sql_type.decimal(@intCast(precision), @intCast(scale)) };
}

// Tests

const testing = std.testing;

fn element(name: []const u8, physical: ?PhysicalType, rep: Repetition) SchemaElement {
    return .{ .name = name, .type = physical, .repetition = rep };
}

fn expectMapped(e: SchemaElement, expected: ?SqlType, unsupported: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const m = try mapType(arena_state.allocator(), e, e.type.?);
    if (expected) |t| {
        try testing.expect(m == .sql);
        try testing.expect(m.sql.eql(t));
    } else {
        try testing.expect(m == .unsupported);
        try testing.expectEqualStrings(unsupported, m.unsupported);
    }
}

test "type mapping: supported types" {
    const dec = types.sql_type.decimal;
    try expectMapped(element("b", .boolean, .optional), .boolean, "");
    try expectMapped(element("i", .int32, .optional), .integer, "");
    try expectMapped(element("l", .int64, .optional), .bigint, "");
    try expectMapped(element("d", .double, .optional), .double, "");
    var s = element("s", .byte_array, .optional);
    s.logical = .string;
    try expectMapped(s, .varchar, "");
    s.logical = null;
    s.converted = .utf8;
    try expectMapped(s, .varchar, "");
    var i = element("i", .int32, .optional);
    i.logical = .{ .integer = .{ .bit_width = 32, .signed = true } };
    try expectMapped(i, .integer, "");
    i.logical = null;
    i.converted = .int_32;
    try expectMapped(i, .integer, "");
    var d = element("d", .int32, .optional);
    d.logical = .{ .decimal = .{ .precision = 5, .scale = 2 } };
    try expectMapped(d, dec(5, 2), "");
    d.type = .int64;
    d.logical = null;
    d.converted = .decimal;
    d.precision = 18;
    d.scale = 4;
    try expectMapped(d, dec(18, 4), "");
    var f = element("f", .fixed_len_byte_array, .optional);
    f.type_length = 16;
    f.logical = .{ .decimal = .{ .precision = 38, .scale = 10 } };
    try expectMapped(f, dec(38, 10), "");
    f.type_length = 3;
    f.logical = .{ .decimal = .{ .precision = 6, .scale = 0 } };
    try expectMapped(f, dec(6, 0), "");
    try expectMapped(element("f", .float, .optional), .real, "");
}

test "type mapping: integer annotations, logical and legacy" {
    const dec = types.sql_type.decimal;
    const cases = [_]struct { bits: i8, signed: bool, legacy: ConvertedType, physical: PhysicalType, want: SqlType }{
        .{ .bits = 8, .signed = true, .legacy = .int_8, .physical = .int32, .want = .tinyint },
        .{ .bits = 16, .signed = true, .legacy = .int_16, .physical = .int32, .want = .smallint },
        .{ .bits = 32, .signed = true, .legacy = .int_32, .physical = .int32, .want = .integer },
        .{ .bits = 64, .signed = true, .legacy = .int_64, .physical = .int64, .want = .bigint },
        .{ .bits = 8, .signed = false, .legacy = .uint_8, .physical = .int32, .want = .smallint },
        .{ .bits = 16, .signed = false, .legacy = .uint_16, .physical = .int32, .want = .integer },
        .{ .bits = 32, .signed = false, .legacy = .uint_32, .physical = .int32, .want = .bigint },
        .{ .bits = 64, .signed = false, .legacy = .uint_64, .physical = .int64, .want = dec(20, 0) },
    };
    for (cases) |c| {
        var e = element("x", c.physical, .optional);
        e.logical = .{ .integer = .{ .bit_width = c.bits, .signed = c.signed } };
        try expectMapped(e, c.want, "");
        e.logical = null;
        e.converted = c.legacy;
        try expectMapped(e, c.want, "");
        // On the wrong physical type.
        e.type = if (c.physical == .int32) .int64 else .int32;
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{s}{d} on {s}", .{ if (c.signed) "INT" else "UINT", c.bits, e.type.?.name() });
        try expectMapped(e, null, name);
        e.converted = null;
        e.logical = .{ .integer = .{ .bit_width = c.bits, .signed = c.signed } };
        try expectMapped(e, null, name);
    }
    var odd = element("x", .int32, .optional);
    odd.logical = .{ .integer = .{ .bit_width = 12, .signed = true } };
    try expectMapped(odd, null, "INT12");
}

test "date, time and timestamp values and their ranges" {
    const dt = types.datetime;
    try testing.expectEqual(@as(?i64, dt.min_date), temporalValue(.date, dt.min_date));
    try testing.expectEqual(@as(?i64, null), temporalValue(.date, dt.max_date + 1));
    try testing.expectEqual(@as(?i64, 1_500_000), temporalValue(.time_ms, 1500));
    try testing.expectEqual(@as(?i64, dt.max_time), temporalValue(.time_ns, dt.max_time * 1000 - 500));
    try testing.expectEqual(@as(?i64, null), temporalValue(.time_us, dt.max_time + 1));
    try testing.expectEqual(@as(?i64, null), temporalValue(.time_us, -1));
    // Halves round to the later instant, before 1970 too.
    try testing.expectEqual(@as(?i64, 0), temporalValue(.ts_ns, -500));
    try testing.expectEqual(@as(?i64, -1), temporalValue(.ts_ns, -501));
    try testing.expectEqual(@as(?i64, 1), temporalValue(.ts_ns, 500));
    try testing.expectEqual(@as(?i64, 0), temporalValue(.ts_ns, 499));
    try testing.expectEqual(@as(?i64, null), temporalValue(.ts_ms, std.math.maxInt(i64)));
    try testing.expectEqual(@as(?i64, null), temporalValue(.ts_us, dt.min_timestamp - 1));
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64) / 1000 + 1), temporalValue(.ts_ns, std.math.maxInt(i64)));
    var b: [12]u8 = undefined;
    std.mem.writeInt(i64, b[0..8], 60_000_000_000, .little);
    std.mem.writeInt(i32, b[8..12], 2_454_833, .little); // 2009-01-01
    try testing.expectEqual(@as(?i64, (dt.daysFromCivil(2009, 1, 1)) * dt.day_us + 60_000_000), int96Value(&b));
    std.mem.writeInt(i32, b[8..12], 0, .little);
    try testing.expectEqual(@as(?i64, null), int96Value(&b));
}

test "type mapping: dates, times and timestamps" {
    const Case = struct { physical: PhysicalType, logical: ?LogicalType = null, converted: ?ConvertedType = null, want: ?SqlType, temporal: Temporal = .none, name: []const u8 = "" };
    const cases = [_]Case{
        .{ .physical = .int32, .logical = .date, .want = .date, .temporal = .date },
        .{ .physical = .int32, .converted = .date, .want = .date, .temporal = .date },
        .{ .physical = .int32, .logical = .{ .time = .{ .unit = .millis, .utc = false } }, .want = .time, .temporal = .time_ms },
        .{ .physical = .int64, .logical = .{ .time = .{ .unit = .micros, .utc = false } }, .want = .time, .temporal = .time_us },
        .{ .physical = .int64, .logical = .{ .time = .{ .unit = .nanos, .utc = false } }, .want = .time, .temporal = .time_ns },
        .{ .physical = .int32, .converted = .time_millis, .want = .time, .temporal = .time_ms },
        .{ .physical = .int64, .converted = .time_micros, .want = .time, .temporal = .time_us },
        .{ .physical = .int64, .logical = .{ .timestamp = .{ .unit = .millis, .utc = false } }, .want = .timestamp, .temporal = .ts_ms },
        .{ .physical = .int64, .logical = .{ .timestamp = .{ .unit = .micros, .utc = false } }, .want = .timestamp, .temporal = .ts_us },
        .{ .physical = .int64, .logical = .{ .timestamp = .{ .unit = .nanos, .utc = false } }, .want = .timestamp, .temporal = .ts_ns },
        .{ .physical = .int64, .converted = .timestamp_millis, .want = .timestamptz, .temporal = .ts_ms },
        .{ .physical = .int64, .converted = .timestamp_micros, .want = .timestamptz, .temporal = .ts_us },
        .{ .physical = .int96, .want = .timestamp, .temporal = .int96 },
        .{ .physical = .int64, .logical = .{ .timestamp = .{ .unit = .millis, .utc = true } }, .want = .timestamptz, .temporal = .ts_ms },
        .{ .physical = .int64, .logical = .{ .timestamp = .{ .unit = .micros, .utc = true } }, .want = .timestamptz, .temporal = .ts_us },
        .{ .physical = .int64, .logical = .{ .timestamp = .{ .unit = .nanos, .utc = true } }, .want = .timestamptz, .temporal = .ts_ns },
        .{ .physical = .int64, .logical = .{ .time = .{ .unit = .micros, .utc = true } }, .want = .time, .temporal = .time_us },
        .{ .physical = .int32, .logical = .{ .time = .{ .unit = .millis, .utc = true } }, .want = .time, .temporal = .time_ms },
        .{ .physical = .int64, .logical = .date, .want = null, .name = "DATE on INT64" },
        .{ .physical = .int64, .logical = .{ .time = .{ .unit = .millis, .utc = false } }, .want = null, .name = "TIME(MILLIS) on INT64" },
        .{ .physical = .int32, .converted = .timestamp_millis, .want = null, .name = "TIMESTAMP(MILLIS) on INT32" },
    };
    for (cases) |c| {
        var e = element("t", c.physical, .optional);
        e.logical = c.logical;
        e.converted = c.converted;
        try expectMapped(e, c.want, c.name);
        if (c.want != null) try testing.expectEqual(c.temporal, temporalOf(e, c.physical));
    }
}

test "type mapping: unsupported types" {
    try expectMapped(element("x", .byte_array, .optional), null, "BYTE_ARRAY");
    var half = element("x", .fixed_len_byte_array, .optional);
    half.type_length = 2;
    half.logical = .float16;
    try expectMapped(half, null, "FLOAT16");
    var wide = element("x", .fixed_len_byte_array, .optional);
    wide.type_length = 32;
    wide.logical = .{ .decimal = .{ .precision = 40, .scale = 0 } };
    try expectMapped(wide, null, "DECIMAL(40,0) on FIXED_LEN_BYTE_ARRAY");
    var short = element("x", .fixed_len_byte_array, .optional);
    short.type_length = 2;
    short.logical = .{ .decimal = .{ .precision = 9, .scale = 0 } };
    try expectMapped(short, null, "DECIMAL(9,0) on FIXED_LEN_BYTE_ARRAY");
    var on_int = element("x", .int32, .optional);
    on_int.logical = .{ .decimal = .{ .precision = 10, .scale = 0 } };
    try expectMapped(on_int, null, "DECIMAL(10,0) on INT32");
}

test "schema mapping: groups, repeated fields and leaves" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root = element("schema", null, .required);
    root.num_children = 4;
    var list = element("tags", null, .optional);
    list.num_children = 1;
    list.logical = .list;
    var list_group = element("list", null, .repeated);
    list_group.num_children = 1;
    var s = element("s", .byte_array, .optional);
    s.logical = .string;
    var group = element("point", null, .optional);
    group.num_children = 2;
    const schema = [_]SchemaElement{
        root,
        element("id", .int64, .required),
        list,
        list_group,
        element("element", .int32, .optional),
        group,
        element("x", .double, .required),
        element("y", .double, .required),
        s,
    };
    var r: Reader = .init(&.{});
    var leaves: u32 = 0;
    const columns = try mapSchema(a, &r, &schema, &leaves);
    try testing.expectEqual(4, columns.len);
    try testing.expectEqual(5, leaves);
    try testing.expectEqualStrings("id", columns[0].name);
    try testing.expectEqual(0, columns[0].kind.supported.leaf);
    try testing.expect(!columns[0].kind.supported.optional);
    try testing.expectEqualStrings("LIST", columns[1].kind.unsupported);
    try testing.expectEqualStrings("STRUCT", columns[2].kind.unsupported);
    try testing.expectEqual(4, columns[3].kind.supported.leaf);
    try testing.expect(columns[3].kind.supported.optional);

    // Declared children beyond the schema's end.
    var bad_root = root;
    bad_root.num_children = 3;
    try testing.expectError(error.Invalid, mapSchema(a, &r, &.{ bad_root, element("a", .int32, .required) }, &leaves));
    // More elements than declared.
    bad_root.num_children = 1;
    try testing.expectError(error.Invalid, mapSchema(a, &r, &.{ bad_root, element("a", .int32, .required), element("b", .int32, .required) }, &leaves));
    // Repeated primitive.
    const rep = try mapSchema(a, &r, &.{ bad_root, element("a", .int32, .repeated) }, &leaves);
    try testing.expectEqualStrings("repeated INT32", rep[0].kind.unsupported);
}

fn supportedColumn(t: SqlType, physical: PhysicalType, integer: Integer) Column.Supported {
    return .{ .type = t, .physical = physical, .integer = integer, .type_length = 0, .optional = true, .leaf = 0 };
}

test "bounds: unsigned columns ignore the deprecated statistics" {
    // A UINT_32 column holding 1 and 3000000000: a writer before
    // PARQUET-686 compared signed, so its deprecated min is 3000000000
    // (negative as i32) and its max 1.
    const big: u32 = 3000000000;
    const st: Statistics = .{ .min = std.mem.asBytes(&big), .max = std.mem.asBytes(&@as(u32, 1)), .null_count = 0 };
    const u = supportedColumn(.bigint, .int32, .uint32);
    const b = bounds(st, u);
    try testing.expect(b.min == null and b.max == null);
    // The same deprecated bytes on a signed column are used.
    const signed = bounds(st, supportedColumn(.integer, .int32, .plain));
    try testing.expectEqual(types.Value{ .int = -1294967296 }, signed.min.?);
    // min_value/max_value of the unsigned column are read as unsigned.
    const current: Statistics = .{ .min_value = std.mem.asBytes(&@as(u32, 1)), .max_value = std.mem.asBytes(&big) };
    const c = bounds(current, u);
    try testing.expectEqual(types.Value{ .int = 1 }, c.min.?);
    try testing.expectEqual(types.Value{ .int = 3000000000 }, c.max.?);
}

test "bounds: UINT_64, small integers and FLOAT" {
    const top: u64 = std.math.maxInt(u64);
    const u = supportedColumn(types.sql_type.decimal(20, 0), .int64, .uint64);
    const b = bounds(.{ .min_value = std.mem.asBytes(&@as(u64, 0)), .max_value = std.mem.asBytes(&top) }, u);
    try testing.expectEqual(types.Value{ .decimal = 0 }, b.min.?);
    try testing.expectEqual(types.Value{ .decimal = std.math.maxInt(u64) }, b.max.?);
    // A bound outside the annotation's range is no bound.
    const t = supportedColumn(.tinyint, .int32, .int8);
    const tb = bounds(.{ .min_value = std.mem.asBytes(&@as(i32, -128)), .max_value = std.mem.asBytes(&@as(i32, 300)) }, t);
    try testing.expectEqual(types.Value{ .int = -128 }, tb.min.?);
    try testing.expect(tb.max == null);
    const f = supportedColumn(.real, .float, .plain);
    const lo: f32 = -0.0;
    const hi: f32 = 1.1;
    const fb = bounds(.{ .min_value = std.mem.asBytes(&lo), .max_value = std.mem.asBytes(&hi) }, f);
    try testing.expectEqual(@as(f64, @as(f32, 1.1)), fb.max.?.double);
    try testing.expect(fb.min.?.double == 0);
    const nan = std.math.nan(f32);
    const nb = bounds(.{ .min_value = std.mem.asBytes(&nan), .max_value = std.mem.asBytes(&hi) }, f);
    try testing.expect(nb.min == null and nb.max == null);
}
