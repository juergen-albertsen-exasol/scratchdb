//! Avro object container files, the subset Iceberg's manifests and
//! manifest lists use (step 10.1, table format spike): schemas parsed from
//! their JSON (primitives, records, arrays, maps, unions, fixed, enums,
//! named references; logical types are read as their underlying type),
//! values decoded into a tree, and files written with one block and the
//! `null` codec. Reading accepts the `null`, `deflate`, `snappy` and
//! `zstandard` codecs. Input is untrusted: every read is bounds-checked,
//! nothing is allocated in proportion to a count the input declares, and
//! the number of decoded values is limited by the input's size.
const std = @import("std");
const snappy = @import("../parquet.zig").snappy;

pub const Error = error{ Corrupt, OutOfMemory };

pub const magic = "Obj\x01";

pub const Schema = union(enum) {
    null,
    boolean,
    int,
    long,
    float,
    double,
    bytes,
    string,
    fixed: usize,
    @"enum": []const []const u8,
    array: *const Schema,
    map: *const Schema,
    @"union": []const Schema,
    record: *const Record,
};

pub const Record = struct {
    name: []const u8,
    fields: []const Field,

    /// The index of the field named `name`.
    pub fn index(r: *const Record, name: []const u8) ?usize {
        for (r.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return i;
        return null;
    }

    /// The index of the field with Iceberg field id `id`.
    pub fn indexById(r: *const Record, id: i32) ?usize {
        for (r.fields, 0..) |f, i| if (f.id == id) return i;
        return null;
    }
};

pub const Field = struct {
    name: []const u8,
    type: Schema,
    /// Iceberg's `field-id` attribute.
    id: ?i32 = null,
};

pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i32,
    long: i64,
    float: f32,
    double: f64,
    bytes: []const u8,
    string: []const u8,
    fixed: []const u8,
    @"enum": u32,
    array: []const Value,
    map: []const MapEntry,
    record: Rec,

    /// The integer of an `int` or `long`.
    pub fn integer(v: Value) ?i64 {
        return switch (v) {
            .int => |i| i,
            .long => |i| i,
            else => null,
        };
    }

    pub fn text(v: Value) ?[]const u8 {
        return switch (v) {
            .string, .bytes, .fixed => |s| s,
            else => null,
        };
    }
};

pub const MapEntry = struct { key: []const u8, value: Value };

pub const Rec = struct {
    schema: *const Record,
    values: []const Value,

    pub fn get(r: Rec, name: []const u8) ?Value {
        return r.values[r.schema.index(name) orelse return null];
    }

    pub fn getById(r: Rec, id: i32) ?Value {
        return r.values[r.schema.indexById(id) orelse return null];
    }
};

// Schemas

const max_depth = 64;

/// Parses a schema from its JSON text; everything lives in `arena`.
pub fn parseSchema(arena: std.mem.Allocator, json_text: []const u8) Error!Schema {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, json_text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Corrupt,
    };
    var p: SchemaParser = .{ .arena = arena };
    return p.parse(root, 0);
}

const SchemaParser = struct {
    arena: std.mem.Allocator,
    /// Named types (records, fixed, enums) seen so far, by name.
    named: std.ArrayList(struct { name: []const u8, schema: Schema }) = .empty,

    fn parse(p: *SchemaParser, v: std.json.Value, depth: usize) Error!Schema {
        if (depth > max_depth) return error.Corrupt;
        switch (v) {
            .string => |s| return p.byName(s),
            .array => |a| {
                const branches = try p.arena.alloc(Schema, a.items.len);
                for (branches, a.items) |*b, item| b.* = try p.parse(item, depth + 1);
                return .{ .@"union" = branches };
            },
            .object => |o| {
                const t = switch (o.get("type") orelse return error.Corrupt) {
                    .string => |s| s,
                    // {"type": {...}} wraps a schema.
                    else => |inner| return p.parse(inner, depth + 1),
                };
                if (std.mem.eql(u8, t, "record") or std.mem.eql(u8, t, "error")) {
                    const name = jsonString(o.get("name")) orelse return error.Corrupt;
                    const record = try p.arena.create(Record);
                    record.* = .{ .name = name, .fields = &.{} };
                    // Registered before its fields: a field may refer to it.
                    try p.named.append(p.arena, .{ .name = name, .schema = .{ .record = record } });
                    const fields_json = switch (o.get("fields") orelse return error.Corrupt) {
                        .array => |a| a.items,
                        else => return error.Corrupt,
                    };
                    const fields = try p.arena.alloc(Field, fields_json.len);
                    for (fields, fields_json) |*f, fj| {
                        const fo = switch (fj) {
                            .object => |x| x,
                            else => return error.Corrupt,
                        };
                        f.* = .{
                            .name = jsonString(fo.get("name")) orelse return error.Corrupt,
                            .type = try p.parse(fo.get("type") orelse return error.Corrupt, depth + 1),
                            .id = if (fo.get("field-id")) |id| switch (id) {
                                .integer => |i| std.math.cast(i32, i) orelse return error.Corrupt,
                                else => return error.Corrupt,
                            } else null,
                        };
                    }
                    record.fields = fields;
                    return .{ .record = record };
                }
                if (std.mem.eql(u8, t, "array")) {
                    const items = try p.arena.create(Schema);
                    items.* = try p.parse(o.get("items") orelse return error.Corrupt, depth + 1);
                    return .{ .array = items };
                }
                if (std.mem.eql(u8, t, "map")) {
                    const values = try p.arena.create(Schema);
                    values.* = try p.parse(o.get("values") orelse return error.Corrupt, depth + 1);
                    return .{ .map = values };
                }
                if (std.mem.eql(u8, t, "fixed")) {
                    const size = switch (o.get("size") orelse return error.Corrupt) {
                        .integer => |i| std.math.cast(usize, i) orelse return error.Corrupt,
                        else => return error.Corrupt,
                    };
                    const s: Schema = .{ .fixed = size };
                    if (jsonString(o.get("name"))) |name| try p.named.append(p.arena, .{ .name = name, .schema = s });
                    return s;
                }
                if (std.mem.eql(u8, t, "enum")) {
                    const symbols_json = switch (o.get("symbols") orelse return error.Corrupt) {
                        .array => |a| a.items,
                        else => return error.Corrupt,
                    };
                    const symbols = try p.arena.alloc([]const u8, symbols_json.len);
                    for (symbols, symbols_json) |*s, sj| s.* = jsonString(sj) orelse return error.Corrupt;
                    const s: Schema = .{ .@"enum" = symbols };
                    if (jsonString(o.get("name"))) |name| try p.named.append(p.arena, .{ .name = name, .schema = s });
                    return s;
                }
                // A primitive with attributes ({"type": "long", "logicalType": ...}).
                return p.byName(t);
            },
            else => return error.Corrupt,
        }
    }

    fn byName(p: *SchemaParser, name: []const u8) Error!Schema {
        const primitives = [_]struct { []const u8, Schema }{
            .{ "null", .null },   .{ "boolean", .boolean }, .{ "int", .int },
            .{ "long", .long },   .{ "float", .float },     .{ "double", .double },
            .{ "bytes", .bytes }, .{ "string", .string },
        };
        for (primitives) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
        // A named type, possibly qualified by a namespace.
        const short = name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| i + 1 else 0..];
        for (p.named.items) |n| {
            if (std.mem.eql(u8, n.name, name) or std.mem.eql(u8, n.name, short)) return n.schema;
        }
        return error.Corrupt;
    }
};

fn jsonString(v: ?std.json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| s,
        else => null,
    };
}

// Decoding

pub const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,
    /// Values that may still be decoded (see the file comment).
    budget: *usize,

    fn take(d: *Decoder, n: usize) Error![]const u8 {
        if (n > d.bytes.len - d.pos) return error.Corrupt;
        defer d.pos += n;
        return d.bytes[d.pos..][0..n];
    }

    pub fn long(d: *Decoder) Error!i64 {
        var raw: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = (try d.take(1))[0];
            if (shift == 63 and b > 1) return error.Corrupt;
            raw |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) break;
            shift += 7;
            if (shift > 63) return error.Corrupt;
        }
        // Zig-zag.
        return @bitCast((raw >> 1) ^ (0 -% (raw & 1)));
    }

    fn length(d: *Decoder) Error!usize {
        const n = try d.long();
        if (n < 0) return error.Corrupt;
        return std.math.cast(usize, n) orelse error.Corrupt;
    }

    fn spend(d: *Decoder) Error!void {
        if (d.budget.* == 0) return error.Corrupt;
        d.budget.* -= 1;
    }

    pub fn value(d: *Decoder, a: std.mem.Allocator, s: Schema, depth: usize) Error!Value {
        if (depth > max_depth) return error.Corrupt;
        try d.spend();
        return switch (s) {
            .null => .null,
            .boolean => switch ((try d.take(1))[0]) {
                0 => .{ .boolean = false },
                1 => .{ .boolean = true },
                else => error.Corrupt,
            },
            .int => .{ .int = std.math.cast(i32, try d.long()) orelse return error.Corrupt },
            .long => .{ .long = try d.long() },
            .float => .{ .float = @bitCast(std.mem.readInt(u32, (try d.take(4))[0..4], .little)) },
            .double => .{ .double = @bitCast(std.mem.readInt(u64, (try d.take(8))[0..8], .little)) },
            .bytes => .{ .bytes = try d.take(try d.length()) },
            .string => .{ .string = try d.take(try d.length()) },
            .fixed => |n| .{ .fixed = try d.take(n) },
            .@"enum" => |symbols| blk: {
                const i = try d.length();
                if (i >= symbols.len) return error.Corrupt;
                break :blk .{ .@"enum" = @intCast(i) };
            },
            .@"union" => |branches| blk: {
                const i = try d.length();
                if (i >= branches.len) return error.Corrupt;
                break :blk try d.value(a, branches[i], depth + 1);
            },
            .record => |r| blk: {
                const values = try a.alloc(Value, r.fields.len);
                for (values, r.fields) |*v, f| v.* = try d.value(a, f.type, depth + 1);
                break :blk .{ .record = .{ .schema = r, .values = values } };
            },
            .array => |items| blk: {
                var list: std.ArrayList(Value) = .empty;
                while (try d.blockCount()) |n| {
                    for (0..n) |_| try list.append(a, try d.value(a, items.*, depth + 1));
                }
                break :blk .{ .array = list.items };
            },
            .map => |values| blk: {
                var list: std.ArrayList(MapEntry) = .empty;
                while (try d.blockCount()) |n| {
                    for (0..n) |_| {
                        const key = try d.take(try d.length());
                        try list.append(a, .{ .key = key, .value = try d.value(a, values.*, depth + 1) });
                    }
                }
                break :blk .{ .map = list.items };
            },
        };
    }

    /// The count of the next block of an array or map; null at the end.
    /// A negative count is followed by the block's size in bytes.
    fn blockCount(d: *Decoder) Error!?usize {
        const n = try d.long();
        if (n == 0) return null;
        if (n < 0) {
            _ = try d.length();
            if (n == std.math.minInt(i64)) return error.Corrupt;
            return @intCast(-n);
        }
        return @intCast(n);
    }
};

pub const File = struct {
    schema: Schema,
    schema_json: []const u8,
    /// The header's metadata, `avro.schema` and `avro.codec` included.
    meta: []const MapEntry,
    records: []const Value,

    pub fn metaValue(f: *const File, key: []const u8) ?[]const u8 {
        for (f.meta) |e| if (std.mem.eql(u8, e.key, key)) return e.value.bytes;
        return null;
    }
};

/// The largest decompressed block accepted.
const max_block_bytes = 64 << 20;

/// Reads a whole object container file; everything lives in `arena` and
/// may point into `bytes`.
pub fn readFile(arena: std.mem.Allocator, bytes: []const u8) Error!File {
    var budget: usize = 1024 + 8 * bytes.len;
    var d: Decoder = .{ .bytes = bytes, .budget = &budget };
    if (!std.mem.eql(u8, try d.take(4), magic)) return error.Corrupt;
    const bytes_schema: Schema = .bytes;
    const meta = (try d.value(arena, .{ .map = &bytes_schema }, 0)).map;
    const sync = try d.take(16);
    var schema_json: ?[]const u8 = null;
    var codec: []const u8 = "null";
    for (meta) |e| {
        if (std.mem.eql(u8, e.key, "avro.schema")) schema_json = e.value.bytes;
        if (std.mem.eql(u8, e.key, "avro.codec")) codec = e.value.bytes;
    }
    const schema = try parseSchema(arena, schema_json orelse return error.Corrupt);
    var records: std.ArrayList(Value) = .empty;
    while (d.pos < bytes.len) {
        const count = try d.length();
        const size = try d.length();
        const raw = try d.take(size);
        if (!std.mem.eql(u8, try d.take(16), sync)) return error.Corrupt;
        const block = try decompress(arena, codec, raw);
        var bd: Decoder = .{ .bytes = block, .budget = &budget };
        for (0..count) |_| try records.append(arena, try bd.value(arena, schema, 0));
        if (bd.pos != block.len) return error.Corrupt;
    }
    return .{ .schema = schema, .schema_json = schema_json.?, .meta = meta, .records = records.items };
}

fn decompress(arena: std.mem.Allocator, codec: []const u8, raw: []const u8) Error![]const u8 {
    if (std.mem.eql(u8, codec, "null")) return raw;
    if (std.mem.eql(u8, codec, "snappy")) {
        // Snappy data, then the CRC32 of the uncompressed bytes, big-endian.
        if (raw.len < 4) return error.Corrupt;
        const data = raw[0 .. raw.len - 4];
        const len = snappy.decodedLen(data) catch return error.Corrupt;
        if (len > max_block_bytes) return error.Corrupt;
        const out = try arena.alloc(u8, len);
        snappy.decode(out, data) catch return error.Corrupt;
        if (std.hash.Crc32.hash(out) != std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .big)) return error.Corrupt;
        return out;
    }
    var in: std.Io.Reader = .fixed(raw);
    var out: std.Io.Writer.Allocating = .init(arena);
    if (std.mem.eql(u8, codec, "deflate")) {
        var flate: std.compress.flate.Decompress = .init(&in, .raw, &.{});
        _ = flate.reader.stream(&out.writer, .limited(max_block_bytes + 1)) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => error.Corrupt,
        };
        if (flate.reader.stream(&out.writer, .limited(1)) catch |err| switch (err) {
            error.EndOfStream => 0,
            error.WriteFailed => return error.OutOfMemory,
            else => return error.Corrupt,
        } != 0) return error.Corrupt;
    } else if (std.mem.eql(u8, codec, "zstandard")) {
        var zstd: std.compress.zstd.Decompress = .init(&in, &.{}, .{ .window_len = std.compress.zstd.default_window_len, .verify_checksum = false });
        _ = zstd.reader.stream(&out.writer, .limited(max_block_bytes + 1)) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => error.Corrupt,
        };
    } else return error.Corrupt;
    const result = out.written();
    if (result.len > max_block_bytes) return error.Corrupt;
    return result;
}

// Encoding

pub const Encoder = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),

    pub fn long(e: Encoder, v: i64) error{OutOfMemory}!void {
        var raw: u64 = @bitCast((v << 1) ^ (v >> 63));
        while (raw >= 0x80) : (raw >>= 7) try e.out.append(e.gpa, @as(u8, @truncate(raw)) | 0x80);
        try e.out.append(e.gpa, @intCast(raw));
    }

    fn bytes(e: Encoder, b: []const u8) error{OutOfMemory}!void {
        try e.long(@intCast(b.len));
        try e.out.appendSlice(e.gpa, b);
    }

    /// Writes `v` as schema `s`; a value that does not fit the schema is
    /// a bug of the caller (`error.Mismatch`).
    pub fn value(e: Encoder, s: Schema, v: Value) error{ OutOfMemory, Mismatch }!void {
        switch (s) {
            .null => if (v != .null) return error.Mismatch,
            .boolean => try e.out.append(e.gpa, @intFromBool(switch (v) {
                .boolean => |b| b,
                else => return error.Mismatch,
            })),
            .int, .long => try e.long(v.integer() orelse return error.Mismatch),
            .float => try e.out.appendSlice(e.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(switch (v) {
                .float => |f| f,
                else => return error.Mismatch,
            })))),
            .double => try e.out.appendSlice(e.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u64, @bitCast(switch (v) {
                .double => |f| f,
                else => return error.Mismatch,
            })))),
            .bytes, .string => try e.bytes(v.text() orelse return error.Mismatch),
            .fixed => |n| {
                const b = v.text() orelse return error.Mismatch;
                if (b.len != n) return error.Mismatch;
                try e.out.appendSlice(e.gpa, b);
            },
            .@"enum" => try e.long(switch (v) {
                .@"enum" => |i| i,
                else => return error.Mismatch,
            }),
            .@"union" => |branches| {
                for (branches, 0..) |b, i| {
                    if (fits(b, v)) {
                        try e.long(@intCast(i));
                        return e.value(b, v);
                    }
                }
                return error.Mismatch;
            },
            .record => |r| {
                const rec = switch (v) {
                    .record => |x| x,
                    else => return error.Mismatch,
                };
                if (rec.values.len != r.fields.len) return error.Mismatch;
                for (r.fields, rec.values) |f, fv| try e.value(f.type, fv);
            },
            .array => |items| {
                const list = switch (v) {
                    .array => |x| x,
                    else => return error.Mismatch,
                };
                if (list.len > 0) {
                    try e.long(@intCast(list.len));
                    for (list) |item| try e.value(items.*, item);
                }
                try e.long(0);
            },
            .map => |values| {
                const entries = switch (v) {
                    .map => |x| x,
                    else => return error.Mismatch,
                };
                if (entries.len > 0) {
                    try e.long(@intCast(entries.len));
                    for (entries) |entry| {
                        try e.bytes(entry.key);
                        try e.value(values.*, entry.value);
                    }
                }
                try e.long(0);
            },
        }
    }
};

/// Whether `v` is written as union branch `s`.
fn fits(s: Schema, v: Value) bool {
    return switch (s) {
        .null => v == .null,
        .boolean => v == .boolean,
        .int, .long => v == .int or v == .long,
        .float => v == .float,
        .double => v == .double,
        .bytes, .string => v == .bytes or v == .string,
        .fixed => |n| v == .fixed and v.fixed.len == n,
        .@"enum" => v == .@"enum",
        .array => v == .array,
        .map => v == .map,
        .record => |r| v == .record and v.record.schema == r,
        .@"union" => false,
    };
}

/// Writes an object container file of `records` in one block, codec
/// `null`, with `schema_json` (the text `schema` was parsed from) and the
/// extra metadata `meta`.
pub fn writeFile(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    schema_json: []const u8,
    schema: Schema,
    meta: []const MapEntry,
    records: []const Value,
    sync: [16]u8,
) error{ OutOfMemory, Mismatch }!void {
    const e: Encoder = .{ .gpa = gpa, .out = out };
    try out.appendSlice(gpa, magic);
    try e.long(@intCast(meta.len + 2));
    try e.bytes("avro.schema");
    try e.bytes(schema_json);
    try e.bytes("avro.codec");
    try e.bytes("null");
    for (meta) |m| {
        try e.bytes(m.key);
        try e.bytes(m.value.text() orelse return error.Mismatch);
    }
    try e.long(0);
    try out.appendSlice(gpa, &sync);
    if (records.len == 0) return;
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    const be: Encoder = .{ .gpa = gpa, .out = &block };
    for (records) |r| try be.value(schema, r);
    try e.long(@intCast(records.len));
    try e.bytes(block.items);
    try out.appendSlice(gpa, &sync);
}

// Tests

const testing = std.testing;

const test_schema =
    \\{"type": "record", "name": "entry", "fields": [
    \\  {"name": "status", "type": "int", "field-id": 0},
    \\  {"name": "snapshot_id", "type": ["null", "long"], "default": null, "field-id": 1},
    \\  {"name": "file", "type": {"type": "record", "name": "r2", "fields": [
    \\    {"name": "path", "type": "string", "field-id": 100},
    \\    {"name": "size", "type": {"type": "long"}, "field-id": 104},
    \\    {"name": "partition", "type": {"type": "record", "name": "r102", "fields": []}, "field-id": 102},
    \\    {"name": "sizes", "type": ["null", {"type": "array", "logicalType": "map", "items":
    \\      {"type": "record", "name": "k117_v118", "fields": [
    \\        {"name": "key", "type": "int", "field-id": 117},
    \\        {"name": "value", "type": "long", "field-id": 118}]}}], "default": null, "field-id": 108},
    \\    {"name": "bound", "type": ["null", "bytes"], "field-id": 125},
    \\    {"name": "ratio", "type": "double"},
    \\    {"name": "flag", "type": "boolean"},
    \\    {"name": "kind", "type": {"type": "enum", "name": "k", "symbols": ["a", "b"]}},
    \\    {"name": "uuid", "type": {"type": "fixed", "name": "u", "size": 4}},
    \\    {"name": "props", "type": {"type": "map", "values": "string"}}]}, "field-id": 2}
    \\]}
;

fn testRecord(a: std.mem.Allocator, schema: Schema, status: i32, path: []const u8) !Value {
    const r = schema.record;
    const file_schema = r.fields[2].type.record;
    const kv = file_schema.fields[3].type.@"union"[1].array.record;
    const pairs = try a.alloc(Value, 2);
    pairs[0] = .{ .record = .{ .schema = kv, .values = try a.dupe(Value, &.{ .{ .int = 1 }, .{ .long = 300 } }) } };
    pairs[1] = .{ .record = .{ .schema = kv, .values = try a.dupe(Value, &.{ .{ .int = 2 }, .{ .long = -5 } }) } };
    const file_values = try a.dupe(Value, &.{
        .{ .string = path },
        .{ .long = 1 << 40 },
        .{ .record = .{ .schema = file_schema.fields[2].type.record, .values = &.{} } },
        .{ .array = pairs },
        .null,
        .{ .double = 0.25 },
        .{ .boolean = true },
        .{ .@"enum" = 1 },
        .{ .fixed = "abcd" },
        .{ .map = try a.dupe(MapEntry, &.{.{ .key = "k", .value = .{ .string = "v" } }}) },
    });
    return .{ .record = .{ .schema = r, .values = try a.dupe(Value, &.{
        .{ .int = status },
        if (status == 1) .null else .{ .long = -7 },
        .{ .record = .{ .schema = file_schema, .values = file_values } },
    }) } };
}

test "a file round-trips through writeFile and readFile" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = try parseSchema(a, test_schema);
    const records = [_]Value{ try testRecord(a, schema, 1, "/t/a.parquet"), try testRecord(a, schema, 2, "/t/b.parquet") };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try writeFile(testing.allocator, &out, test_schema, schema, &.{.{ .key = "format-version", .value = .{ .string = "2" } }}, &records, @splat(7));

    const f = try readFile(a, out.items);
    try testing.expectEqualStrings("2", f.metaValue("format-version").?);
    try testing.expectEqual(@as(usize, 2), f.records.len);
    const r0 = f.records[0].record;
    try testing.expectEqual(@as(i32, 1), r0.getById(0).?.int);
    try testing.expect(r0.get("snapshot_id").? == .null);
    try testing.expectEqual(@as(i64, -7), f.records[1].record.get("snapshot_id").?.long);
    const file = r0.getById(2).?.record;
    try testing.expectEqualStrings("/t/a.parquet", file.getById(100).?.string);
    try testing.expectEqual(@as(i64, 1 << 40), file.getById(104).?.long);
    const sizes = file.getById(108).?.array;
    try testing.expectEqual(@as(usize, 2), sizes.len);
    try testing.expectEqual(@as(i64, -5), sizes[1].record.getById(118).?.long);
    try testing.expect(file.getById(125).? == .null);
    try testing.expectEqual(@as(f64, 0.25), file.get("ratio").?.double);
    try testing.expect(file.get("flag").?.boolean);
    try testing.expectEqual(@as(u32, 1), file.get("kind").?.@"enum");
    try testing.expectEqualStrings("abcd", file.get("uuid").?.fixed);
    try testing.expectEqualStrings("v", file.get("props").?.map[0].value.string);
}

test "zig-zag varints cover the whole range" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const e: Encoder = .{ .gpa = testing.allocator, .out = &out };
    const values = [_]i64{ 0, -1, 1, -64, 64, 1 << 40, std.math.maxInt(i64), std.math.minInt(i64) };
    for (values) |v| try e.long(v);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x01, 0x02, 0x7f, 0x80, 0x01 }, out.items[0..6]);
    var budget: usize = 100;
    var d: Decoder = .{ .bytes = out.items, .budget = &budget };
    for (values) |v| try testing.expectEqual(v, try d.long());
    try testing.expectEqual(out.items.len, d.pos);
}

/// A file written by Apache Avro's Java writer with the deflate codec, as
/// Iceberg's Java writers produce manifests: schema
/// `{"type":"record","name":"r","fields":[{"name":"a","type":"long"},{"name":"s","type":"string"}]}`,
/// records (1, "x") and (-2, "yy").
fn deflateFile(a: std.mem.Allocator) ![]const u8 {
    const schema_json =
        \\{"type":"record","name":"r","fields":[{"name":"a","type":"long"},{"name":"s","type":"string"}]}
    ;
    var block: std.ArrayList(u8) = .empty;
    const e: Encoder = .{ .gpa = a, .out = &block };
    try e.long(1);
    try e.bytes("x");
    try e.long(-2);
    try e.bytes("yy");
    // Deflate with stored blocks: final bit, type 0, LEN, NLEN, bytes.
    var deflated: std.ArrayList(u8) = .empty;
    try deflated.append(a, 0x01);
    const len: u16 = @intCast(block.items.len);
    try deflated.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
    try deflated.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
    try deflated.appendSlice(a, block.items);

    var out: std.ArrayList(u8) = .empty;
    const fe: Encoder = .{ .gpa = a, .out = &out };
    try out.appendSlice(a, magic);
    try fe.long(2);
    try fe.bytes("avro.schema");
    try fe.bytes(schema_json);
    try fe.bytes("avro.codec");
    try fe.bytes("deflate");
    try fe.long(0);
    const sync: [16]u8 = @splat(3);
    try out.appendSlice(a, &sync);
    try fe.long(2);
    try fe.bytes(deflated.items);
    try out.appendSlice(a, &sync);
    return out.items;
}

test "deflate blocks are read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const f = try readFile(a, try deflateFile(a));
    try testing.expectEqual(@as(usize, 2), f.records.len);
    try testing.expectEqual(@as(i64, -2), f.records[1].record.get("a").?.long);
    try testing.expectEqualStrings("yy", f.records[1].record.get("s").?.string);
}

test "corrupt files are refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.Corrupt, readFile(a, ""));
    try testing.expectError(error.Corrupt, readFile(a, "Obj\x02"));
    const good = try deflateFile(a);
    // Truncated anywhere but right after the header (a file without blocks).
    const sync: [16]u8 = @splat(3);
    const header_len = std.mem.indexOf(u8, good, &sync).? + sync.len;
    for (0..good.len) |n| {
        if (n == header_len) continue;
        try testing.expectError(error.Corrupt, readFile(a, good[0..n]));
    }
    try testing.expectEqual(@as(usize, 0), (try readFile(a, good[0..header_len])).records.len);
    // A wrong sync marker after the block.
    const bad = try a.dupe(u8, good);
    bad[bad.len - 1] ^= 1;
    try testing.expectError(error.Corrupt, readFile(a, bad));
    // Schemas that refer to unknown names, or nest too deeply.
    try testing.expectError(error.Corrupt, parseSchema(a, "\"nope\""));
    try testing.expectError(error.Corrupt, parseSchema(a, comptime nested(max_depth + 2)));
}

/// A union nested `n` deep around "int".
fn nested(comptime n: usize) []const u8 {
    comptime {
        var s: []const u8 = "\"int\"";
        for (0..n) |_| s = "[" ++ s ++ "]";
        return s;
    }
}

test "a block of many empty records stays within the budget" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    const e: Encoder = .{ .gpa = a, .out = &out };
    try out.appendSlice(a, magic);
    try e.long(1);
    try e.bytes("avro.schema");
    try e.bytes("{\"type\":\"record\",\"name\":\"r\",\"fields\":[]}");
    try e.long(0);
    const sync: [16]u8 = @splat(0);
    try out.appendSlice(a, &sync);
    try e.long(std.math.maxInt(i64));
    try e.long(0);
    try out.appendSlice(a, &sync);
    try testing.expectError(error.Corrupt, readFile(a, out.items));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    _ = readFile(arena_state.allocator(), input) catch |err| switch (err) {
        error.Corrupt => return,
        error.OutOfMemory => return err,
    };
}

test "fuzz: reading arbitrary files never panics" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const seed = try deflateFile(arena_state.allocator());
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{ seed, magic, "Obj\x01\x02\x16avro.schema\x08\"int\"\x00" } });
}
