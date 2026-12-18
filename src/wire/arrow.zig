//! Arrow at the Arrow level (design D4 of flight-sql-server): types,
//! fields and arrays as buffers and children, with no SQL types, and the
//! IPC format of schema and record batch messages (metadata version V5,
//! little-endian, no dictionaries, no body compression).
//!
//! The writer makes a message's flatbuffer (`schemaMessage`,
//! `batchMessage`) and lists its body as slices of the arrays' own buffers
//! plus padding, so a `DoGet` sends them without copying; `encapsulate`
//! frames a message as IPC streams and `FlightInfo.schema` hold it. The
//! reader checks every flatbuffer offset and that every buffer lies in its
//! body; it does not check the buffers' contents (offsets within children,
//! union type ids): a reader that hands values on (bulk ingest, step 16.5)
//! must validate them first.
const std = @import("std");
const Allocator = std.mem.Allocator;
const fb = @import("flatbuffers.zig");

pub const TimeUnit = enum(i16) { second = 0, millisecond = 1, microsecond = 2, nanosecond = 3 };

pub const Precision = enum(i16) { half = 0, single = 1, double = 2 };

pub const Type = union(enum) {
    null,
    bool,
    int: struct { bits: u8, signed: bool },
    float: Precision,
    /// 128-bit decimals.
    decimal: struct { precision: i32, scale: i32 },
    utf8,
    binary,
    /// `LargeUtf8` and `LargeBinary`: 64-bit offsets.
    large_utf8,
    large_binary,
    fixed_binary: i32,
    date_day,
    /// 32 bits for seconds and milliseconds, 64 for the others.
    time: TimeUnit,
    timestamp: struct { unit: TimeUnit, zone: ?[]const u8 = null },
    interval_month_day_nano,
    list,
    /// `LargeList`: 64-bit offsets.
    large_list,
    fixed_list: i32,
    struct_,
    map: struct { keys_sorted: bool = false },
    /// The type id of each child.
    dense_union: []const i32,

    pub fn eql(a: Type, b: Type) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .int => |x| x.bits == b.int.bits and x.signed == b.int.signed,
            .float => |x| x == b.float,
            .decimal => |x| x.precision == b.decimal.precision and x.scale == b.decimal.scale,
            .fixed_binary => |x| x == b.fixed_binary,
            .time => |x| x == b.time,
            .timestamp => |x| x.unit == b.timestamp.unit and optEql(x.zone, b.timestamp.zone),
            .fixed_list => |x| x == b.fixed_list,
            .map => |x| x.keys_sorted == b.map.keys_sorted,
            .dense_union => |x| std.mem.eql(i32, x, b.dense_union),
            else => true,
        };
    }

    /// The buffers an array of the type has in IPC.
    pub fn bufferCount(t: Type) usize {
        return switch (t) {
            .null => 0,
            .utf8, .binary, .large_utf8, .large_binary => 3,
            .fixed_list, .struct_ => 1,
            else => 2,
        };
    }
};

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

pub const KeyValue = struct { key: []const u8, value: []const u8 };

pub const Field = struct {
    name: []const u8,
    nullable: bool = true,
    type: Type,
    children: []const Field = &.{},
    metadata: []const KeyValue = &.{},

    /// The value of metadata key `key`.
    pub fn metaValue(f: Field, key: []const u8) ?[]const u8 {
        for (f.metadata) |kv| if (std.mem.eql(u8, kv.key, key)) return kv.value;
        return null;
    }

    pub fn eql(a: Field, b: Field) bool {
        if (!std.mem.eql(u8, a.name, b.name) or a.nullable != b.nullable or !a.type.eql(b.type)) return false;
        if (a.children.len != b.children.len or a.metadata.len != b.metadata.len) return false;
        for (a.children, b.children) |x, y| if (!x.eql(y)) return false;
        for (a.metadata, b.metadata) |x, y| {
            if (!std.mem.eql(u8, x.key, y.key) or !std.mem.eql(u8, x.value, y.value)) return false;
        }
        return true;
    }
};

/// One array: `buffers` as the type has them in IPC (a validity buffer
/// may be empty when `null_count` is 0), children as the field's.
pub const Array = struct {
    length: usize,
    null_count: usize = 0,
    buffers: []const []const u8,
    children: []const Array = &.{},
};

pub const metadata_version: i16 = 4; // V5

const MessageHeader = enum(u8) { none = 0, schema = 1, dictionary_batch = 2, record_batch = 3, _ };

const TypeTag = enum(u8) {
    none = 0,
    null = 1,
    int = 2,
    floating_point = 3,
    binary = 4,
    utf8 = 5,
    bool = 6,
    decimal = 7,
    date = 8,
    time = 9,
    timestamp = 10,
    interval = 11,
    list = 12,
    struct_ = 13,
    @"union" = 14,
    fixed_size_binary = 15,
    fixed_size_list = 16,
    map = 17,
    large_binary = 19,
    large_utf8 = 20,
    large_list = 21,
    _,
};

// --- Writer ---

fn writeType(b: *fb.Builder, t: Type) Allocator.Error!struct { TypeTag, fb.Ref } {
    switch (t) {
        .timestamp => |ts| {
            const zone = if (ts.zone) |z| try b.string(z) else null;
            b.startTable();
            try b.add(0, i16, @backingInt(ts.unit));
            if (zone) |z| try b.addOffset(1, z);
            return .{ .timestamp, try b.endTable() };
        },
        .dense_union => |ids| {
            const v = try b.scalars(i32, ids);
            b.startTable();
            try b.add(0, i16, 1);
            try b.addOffset(1, v);
            return .{ .@"union", try b.endTable() };
        },
        else => {},
    }
    b.startTable();
    const tag: TypeTag = switch (t) {
        .null => .null,
        .bool => .bool,
        .int => |i| blk: {
            try b.add(0, i32, i.bits);
            try b.add(1, bool, i.signed);
            break :blk .int;
        },
        .float => |p| blk: {
            try b.add(0, i16, @backingInt(p));
            break :blk .floating_point;
        },
        .decimal => |d| blk: {
            try b.add(0, i32, d.precision);
            try b.add(1, i32, d.scale);
            try b.add(2, i32, 128);
            break :blk .decimal;
        },
        .utf8 => .utf8,
        .binary => .binary,
        .large_utf8 => .large_utf8,
        .large_binary => .large_binary,
        .fixed_binary => |w| blk: {
            try b.add(0, i32, w);
            break :blk .fixed_size_binary;
        },
        .date_day => blk: {
            try b.add(0, i16, 0);
            break :blk .date;
        },
        .time => |u| blk: {
            try b.add(0, i16, @backingInt(u));
            try b.add(1, i32, if (u == .second or u == .millisecond) 32 else 64);
            break :blk .time;
        },
        .interval_month_day_nano => blk: {
            try b.add(0, i16, 2);
            break :blk .interval;
        },
        .list => .list,
        .large_list => .large_list,
        .fixed_list => |n| blk: {
            try b.add(0, i32, n);
            break :blk .fixed_size_list;
        },
        .struct_ => .struct_,
        .map => |m| blk: {
            try b.add(0, bool, m.keys_sorted);
            break :blk .map;
        },
        .timestamp, .dense_union => unreachable,
    };
    return .{ tag, try b.endTable() };
}

fn writeField(b: *fb.Builder, f: Field) Allocator.Error!fb.Ref {
    const name = try b.string(f.name);
    const tag, const type_ref = try writeType(b, f.type);
    var kids: std.ArrayList(fb.Ref) = .empty;
    defer kids.deinit(b.gpa);
    for (f.children) |c| try kids.append(b.gpa, try writeField(b, c));
    const children = try b.offsets(kids.items);
    var pairs: std.ArrayList(fb.Ref) = .empty;
    defer pairs.deinit(b.gpa);
    for (f.metadata) |kv| {
        const k = try b.string(kv.key);
        const v = try b.string(kv.value);
        b.startTable();
        try b.addOffset(0, k);
        try b.addOffset(1, v);
        try pairs.append(b.gpa, try b.endTable());
    }
    const metadata = if (f.metadata.len > 0) try b.offsets(pairs.items) else null;
    b.startTable();
    try b.addOffset(0, name);
    try b.add(1, bool, f.nullable);
    try b.add(2, u8, @backingInt(tag));
    try b.addOffset(3, type_ref);
    try b.addOffset(5, children);
    if (metadata) |m| try b.addOffset(6, m);
    return b.endTable();
}

fn finishMessage(b: *fb.Builder, header: MessageHeader, header_ref: fb.Ref, body_len: usize) Allocator.Error![]u8 {
    b.startTable();
    try b.add(0, i16, metadata_version);
    try b.add(1, u8, @backingInt(header));
    try b.addOffset(2, header_ref);
    try b.add(3, i64, @intCast(body_len));
    const root = try b.endTable();
    return b.gpa.dupe(u8, try b.finish(root, 8));
}

/// The flatbuffer `Message` of a schema (owned by the caller).
pub fn schemaMessage(gpa: Allocator, fields: []const Field) Allocator.Error![]u8 {
    var b: fb.Builder = .init(gpa);
    defer b.deinit();
    var refs: std.ArrayList(fb.Ref) = .empty;
    defer refs.deinit(gpa);
    for (fields) |f| try refs.append(gpa, try writeField(&b, f));
    const list = try b.offsets(refs.items);
    b.startTable();
    try b.add(0, i16, 0); // little-endian
    try b.addOffset(1, list);
    const schema = try b.endTable();
    return finishMessage(&b, .schema, schema, 0);
}

const zeros: [8]u8 = @splat(0);

/// A record batch message: its flatbuffer and its body as slices of the
/// arrays' buffers and padding.
pub const Batch = struct {
    metadata: []u8,
    parts: []const []const u8,
    body_len: usize,

    pub fn deinit(b: *Batch, gpa: Allocator) void {
        gpa.free(b.metadata);
        gpa.free(b.parts);
    }
};

const Layout = struct {
    nodes: std.ArrayList(u8) = .empty,
    buffers: std.ArrayList(u8) = .empty,
    parts: std.ArrayList([]const u8) = .empty,
    offset: usize = 0,

    fn add(l: *Layout, gpa: Allocator, a: Array) Allocator.Error!void {
        var node: [16]u8 = undefined;
        std.mem.writeInt(i64, node[0..8], @intCast(a.length), .little);
        std.mem.writeInt(i64, node[8..16], @intCast(a.null_count), .little);
        try l.nodes.appendSlice(gpa, &node);
        for (a.buffers) |buf| {
            var entry: [16]u8 = undefined;
            std.mem.writeInt(i64, entry[0..8], @intCast(l.offset), .little);
            std.mem.writeInt(i64, entry[8..16], @intCast(buf.len), .little);
            try l.buffers.appendSlice(gpa, &entry);
            if (buf.len > 0) try l.parts.append(gpa, buf);
            const pad = (8 - buf.len % 8) % 8;
            if (pad > 0) try l.parts.append(gpa, zeros[0..pad]);
            l.offset += buf.len + pad;
        }
        for (a.children) |c| try l.add(gpa, c);
    }
};

pub fn batchMessage(gpa: Allocator, length: usize, columns: []const Array) Allocator.Error!Batch {
    var l: Layout = .{};
    defer l.nodes.deinit(gpa);
    defer l.buffers.deinit(gpa);
    errdefer l.parts.deinit(gpa);
    for (columns) |c| try l.add(gpa, c);
    var b: fb.Builder = .init(gpa);
    defer b.deinit();
    const buffers = try b.structs(l.buffers.items, l.buffers.items.len / 16);
    const nodes = try b.structs(l.nodes.items, l.nodes.items.len / 16);
    b.startTable();
    try b.add(0, i64, @intCast(length));
    try b.addOffset(1, nodes);
    try b.addOffset(2, buffers);
    const batch = try b.endTable();
    const metadata = try finishMessage(&b, .record_batch, batch, l.offset);
    errdefer gpa.free(metadata);
    return .{ .metadata = metadata, .parts = try l.parts.toOwnedSlice(gpa), .body_len = l.offset };
}

/// Appends an encapsulated message: the continuation marker, the padded
/// metadata length, the metadata and the body.
pub fn encapsulate(gpa: Allocator, out: *std.ArrayList(u8), metadata: []const u8, body: []const []const u8) Allocator.Error!void {
    const pad = (8 - (8 + metadata.len) % 8) % 8;
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], 0xffffffff, .little);
    std.mem.writeInt(i32, head[4..8], @intCast(metadata.len + pad), .little);
    try out.appendSlice(gpa, &head);
    try out.appendSlice(gpa, metadata);
    try out.appendSlice(gpa, zeros[0..pad]);
    for (body) |p| try out.appendSlice(gpa, p);
}

/// The end-of-stream marker.
pub const end_of_stream = "\xff\xff\xff\xff\x00\x00\x00\x00";

/// A whole IPC stream (tests, and a client's buffers later).
pub fn writeStream(gpa: Allocator, out: *std.ArrayList(u8), fields: []const Field, batches: []const []const Array, lengths: []const usize) Allocator.Error!void {
    const schema = try schemaMessage(gpa, fields);
    defer gpa.free(schema);
    try encapsulate(gpa, out, schema, &.{});
    for (batches, lengths) |columns, length| {
        var batch = try batchMessage(gpa, length, columns);
        defer batch.deinit(gpa);
        try encapsulate(gpa, out, batch.metadata, batch.parts);
    }
    try out.appendSlice(gpa, end_of_stream);
}

// --- Reader ---

pub const Error = error{ Malformed, Unsupported, OutOfMemory };

pub const Message = struct {
    header: MessageHeader,
    /// The header table (`Schema` or `RecordBatch`).
    table: fb.Table,
    body: []const u8,
};

/// Decodes a flatbuffer `Message` and its body.
pub fn decodeMessage(metadata: []const u8, body: []const u8) Error!Message {
    const m = try fb.Table.root(metadata);
    const version = try m.scalar(0, i16, 0);
    if (version < 3) return error.Unsupported;
    const header: MessageHeader = @fromBackingInt(@intCast(try m.scalar(1, u8, 0)));
    const table = try m.table(2) orelse return error.Malformed;
    const body_len = try m.scalar(3, i64, 0);
    if (body_len < 0 or body_len > body.len) return error.Malformed;
    return .{ .header = header, .table = table, .body = body[0..@intCast(body_len)] };
}

/// Reads the messages of an IPC stream (or one encapsulated message).
pub const StreamReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(r: *StreamReader) Error!?Message {
        if (r.pos == r.bytes.len) return null;
        var len = try fb.readInt(i32, r.bytes, r.pos);
        r.pos += 4;
        if (@as(u32, @bitCast(len)) == 0xffffffff) {
            len = try fb.readInt(i32, r.bytes, r.pos);
            r.pos += 4;
        }
        if (len == 0) return null;
        if (len < 0 or len > r.bytes.len - r.pos) return error.Malformed;
        const metadata = r.bytes[r.pos..][0..@intCast(len)];
        r.pos += @intCast(len);
        const m = try decodeMessage(metadata, r.bytes[r.pos..]);
        r.pos += m.body.len;
        return m;
    }
};

/// The fields of a `Schema` message (in `arena`).
pub fn readSchema(arena: Allocator, m: Message) Error![]Field {
    if (m.header != .schema) return error.Malformed;
    if (try m.table.scalar(0, i16, 0) != 0) return error.Unsupported;
    return readFields(arena, m.table, 1, 0);
}

const max_depth = 64;

fn readFields(arena: Allocator, t: fb.Table, slot: u16, depth: usize) Error![]Field {
    if (depth > max_depth) return error.Malformed;
    const v = try t.vector(slot, 4) orelse return &.{};
    const fields = try arena.alloc(Field, v.len);
    for (fields, 0..) |*f, i| f.* = try readField(arena, try v.table(i), depth);
    return fields;
}

fn readField(arena: Allocator, t: fb.Table, depth: usize) Error!Field {
    if (try t.table(4) != null) return error.Unsupported; // dictionary
    const tag: TypeTag = @fromBackingInt(@intCast(try t.scalar(2, u8, 0)));
    const ty = try t.table(3) orelse return error.Malformed;
    const children = try readFields(arena, t, 5, depth + 1);
    var metadata: []KeyValue = &.{};
    if (try t.vector(6, 4)) |v| {
        metadata = try arena.alloc(KeyValue, v.len);
        for (metadata, 0..) |*kv, i| {
            const e = try v.table(i);
            kv.* = .{ .key = try e.string(0) orelse "", .value = try e.string(1) orelse "" };
        }
    }
    const field_type: Type = switch (tag) {
        .null => .null,
        .bool => .bool,
        .int => blk: {
            const bits = try ty.scalar(0, i32, 0);
            if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Malformed;
            break :blk .{ .int = .{ .bits = @intCast(bits), .signed = try ty.scalar(1, bool, false) } };
        },
        .floating_point => .{ .float = std.enums.fromInt(Precision, try ty.scalar(0, i16, 0)) orelse return error.Malformed },
        .decimal => blk: {
            if (try ty.scalar(2, i32, 128) != 128) return error.Unsupported;
            break :blk .{ .decimal = .{ .precision = try ty.scalar(0, i32, 0), .scale = try ty.scalar(1, i32, 0) } };
        },
        .utf8 => .utf8,
        .binary => .binary,
        .large_utf8 => .large_utf8,
        .large_binary => .large_binary,
        .fixed_size_binary => .{ .fixed_binary = try ty.scalar(0, i32, 0) },
        .date => blk: {
            if (try ty.scalar(0, i16, 1) != 0) return error.Unsupported;
            break :blk .date_day;
        },
        .time => .{ .time = std.enums.fromInt(TimeUnit, try ty.scalar(0, i16, 1)) orelse return error.Malformed },
        .timestamp => .{ .timestamp = .{
            .unit = std.enums.fromInt(TimeUnit, try ty.scalar(0, i16, 0)) orelse return error.Malformed,
            .zone = try ty.string(1),
        } },
        .interval => blk: {
            if (try ty.scalar(0, i16, 0) != 2) return error.Unsupported;
            break :blk .interval_month_day_nano;
        },
        .list => .list,
        .large_list => .large_list,
        .struct_ => .struct_,
        .fixed_size_list => .{ .fixed_list = try ty.scalar(0, i32, 0) },
        .map => .{ .map = .{ .keys_sorted = try ty.scalar(0, bool, false) } },
        .@"union" => blk: {
            if (try ty.scalar(0, i16, 0) != 1) return error.Unsupported;
            const ids = try arena.alloc(i32, children.len);
            if (try ty.vector(1, 4)) |v| {
                if (v.len != children.len) return error.Malformed;
                for (ids, 0..) |*id, i| id.* = try v.scalar(i32, i);
            } else for (ids, 0..) |*id, i| {
                id.* = @intCast(i);
            }
            break :blk .{ .dense_union = ids };
        },
        else => return error.Unsupported,
    };
    const want_children: ?usize = switch (field_type) {
        .list, .large_list, .fixed_list, .map => 1,
        .struct_, .dense_union => null,
        else => 0,
    };
    if (want_children) |n| if (children.len != n) return error.Malformed;
    return .{
        .name = try t.string(0) orelse "",
        .nullable = try t.scalar(1, bool, false),
        .type = field_type,
        .children = children,
        .metadata = metadata,
    };
}

pub const RecordBatch = struct {
    length: usize,
    columns: []Array,
};

/// The arrays of a `RecordBatch` message over `fields` (in `arena`; the
/// buffers point into the message's body).
pub fn readBatch(arena: Allocator, m: Message, fields: []const Field) Error!RecordBatch {
    if (m.header != .record_batch) return error.Malformed;
    if (try m.table.table(3) != null) return error.Unsupported; // compression
    const length = try m.table.scalar(0, i64, 0);
    if (length < 0) return error.Malformed;
    var cursor: Cursor = .{
        .nodes = try m.table.vector(1, 16) orelse return error.Malformed,
        .buffers = try m.table.vector(2, 16) orelse return error.Malformed,
        .body = m.body,
    };
    const columns = try arena.alloc(Array, fields.len);
    for (columns, fields) |*c, f| c.* = try cursor.array(arena, f);
    if (cursor.node != cursor.nodes.len or cursor.buffer != cursor.buffers.len) return error.Malformed;
    return .{ .length = @intCast(length), .columns = columns };
}

const Cursor = struct {
    nodes: fb.Vector,
    buffers: fb.Vector,
    body: []const u8,
    node: usize = 0,
    buffer: usize = 0,

    fn array(c: *Cursor, arena: Allocator, f: Field) Error!Array {
        if (c.node == c.nodes.len) return error.Malformed;
        const n = c.nodes.bytesOf(c.node);
        c.node += 1;
        const length = std.mem.readInt(i64, n[0..8], .little);
        const nulls = std.mem.readInt(i64, n[8..16], .little);
        if (length < 0 or nulls < 0 or nulls > length) return error.Malformed;
        const count = f.type.bufferCount();
        if (c.buffers.len - c.buffer < count) return error.Malformed;
        const bufs = try arena.alloc([]const u8, count);
        for (bufs) |*b| {
            const e = c.buffers.bytesOf(c.buffer);
            c.buffer += 1;
            const off = std.mem.readInt(i64, e[0..8], .little);
            const len = std.mem.readInt(i64, e[8..16], .little);
            if (off < 0 or len < 0 or off > c.body.len or len > c.body.len - @as(usize, @intCast(off))) return error.Malformed;
            b.* = c.body[@intCast(off)..][0..@intCast(len)];
        }
        const kids = try arena.alloc(Array, f.children.len);
        for (kids, f.children) |*k, cf| k.* = try c.array(arena, cf);
        return .{ .length = @intCast(length), .null_count = @intCast(nulls), .buffers = bufs, .children = kids };
    }
};

/// A whole IPC stream: its schema and batches (in `arena`).
pub const Stream = struct {
    fields: []Field,
    batches: []RecordBatch,
};

pub fn readStream(arena: Allocator, bytes: []const u8) Error!Stream {
    var r: StreamReader = .{ .bytes = bytes };
    const first = try r.next() orelse return error.Malformed;
    const fields = try readSchema(arena, first);
    var batches: std.ArrayList(RecordBatch) = .empty;
    while (try r.next()) |m| try batches.append(arena, try readBatch(arena, m, fields));
    return .{ .fields = fields, .batches = batches.items };
}

/// Whether row `i` of an array with a validity buffer is valid.
pub fn isValid(a: Array, i: usize) bool {
    if (a.null_count == 0 or a.buffers.len == 0 or a.buffers[0].len == 0) return true;
    return a.buffers[0][i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
}

const testing = std.testing;

test "the pyarrow scalar stream" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try readStream(a, @embedFile("fixtures/arrow/scalars.arrows"));
    const expected = [_]Type{
        .null,                                                                .bool,
        .{ .int = .{ .bits = 8, .signed = true } },                           .{ .int = .{ .bits = 16, .signed = true } },
        .{ .int = .{ .bits = 32, .signed = true } },                          .{ .int = .{ .bits = 64, .signed = true } },
        .{ .float = .single },                                                .{ .float = .double },
        .{ .decimal = .{ .precision = 5, .scale = 2 } },                      .utf8,
        .binary,                                                              .date_day,
        .{ .time = .microsecond },                                            .{ .timestamp = .{ .unit = .microsecond } },
        .{ .timestamp = .{ .unit = .microsecond, .zone = "Europe/Berlin" } }, .interval_month_day_nano,
        .{ .fixed_binary = 16 },
    };
    try testing.expectEqual(expected.len, s.fields.len);
    for (expected, s.fields) |t, f| try testing.expect(t.eql(f.type));
    try testing.expectEqualStrings("u", s.fields[16].name);
    try testing.expectEqualStrings("arrow.uuid", s.fields[16].metaValue("ARROW:extension:name").?);
    try testing.expectEqual(@as(usize, 1), s.batches.len);
    const cols = s.batches[0].columns;
    try testing.expectEqual(@as(usize, 2), s.batches[0].length);
    try testing.expectEqual(@as(usize, 2), cols[0].null_count);
    try testing.expectEqual(@as(u8, 0xff), cols[2].buffers[1][0]); // int8 -1
    try testing.expect(isValid(cols[2], 0) and !isValid(cols[2], 1));
    try testing.expectEqual(@as(i16, 300), std.mem.readInt(i16, cols[3].buffers[1][0..2], .little));
    try testing.expectEqual(@as(i128, 125), std.mem.readInt(i128, cols[8].buffers[1][0..16], .little));
    try testing.expectEqualStrings("x", cols[9].buffers[2][0..1]);
    try testing.expectEqual(@as(i32, 19724), std.mem.readInt(i32, cols[11].buffers[1][0..4], .little));
    // month_day_nano: months, days (i32), nanoseconds (i64).
    try testing.expectEqual(@as(i64, 3000000000), std.mem.readInt(i64, cols[15].buffers[1][8..16], .little));
    try testing.expectEqual(@as(u8, 0x11), cols[16].buffers[1][1]);
}

test "the pyarrow nested and union streams" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n = try readStream(a, @embedFile("fixtures/arrow/nested.arrows"));
    try testing.expectEqual(@as(usize, 2), n.batches.len);
    try testing.expect(n.fields[0].type == .list);
    try testing.expectEqual(@as(i32, 2), n.fields[1].type.fixed_list);
    try testing.expect(n.fields[2].type == .struct_);
    try testing.expectEqual(@as(usize, 2), n.fields[2].children.len);
    try testing.expect(n.fields[3].type == .map);
    try testing.expect(n.fields[3].children[0].type == .struct_);
    try testing.expectEqual(@as(usize, 1), n.batches[1].length);

    const u = try readStream(a, @embedFile("fixtures/arrow/sql_info.arrows"));
    try testing.expect(u.fields[0].type.eql(.{ .int = .{ .bits = 32, .signed = false } }));
    try testing.expect(!u.fields[0].nullable);
    try testing.expectEqualSlices(i32, &.{ 0, 1, 2, 3, 4, 5 }, u.fields[1].type.dense_union);
    try testing.expectEqualStrings("int32_bitmask", u.fields[1].children[3].name);
    const col = u.batches[0].columns[1];
    try testing.expectEqualSlices(u8, &.{ 0, 1, 3 }, col.buffers[0]);
}

test "our writer round trips the pyarrow streams" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    inline for (.{ "scalars", "nested", "sql_info" }) |name| {
        const s = try readStream(a, @embedFile("fixtures/arrow/" ++ name ++ ".arrows"));
        var cols: std.ArrayList([]const Array) = .empty;
        var lengths: std.ArrayList(usize) = .empty;
        for (s.batches) |b| {
            try cols.append(a, b.columns);
            try lengths.append(a, b.length);
        }
        var out: std.ArrayList(u8) = .empty;
        try writeStream(a, &out, s.fields, cols.items, lengths.items);
        try testing.expectEqual(@as(usize, 0), out.items.len % 8);
        const again = try readStream(a, out.items);
        try testing.expectEqual(s.fields.len, again.fields.len);
        for (s.fields, again.fields) |x, y| try testing.expect(x.eql(y));
        try testing.expectEqual(s.batches.len, again.batches.len);
        for (s.batches, again.batches) |x, y| {
            try testing.expectEqual(x.length, y.length);
            for (x.columns, y.columns) |cx, cy| try expectSameArray(cx, cy);
        }
    }
}

fn expectSameArray(x: Array, y: Array) !void {
    try testing.expectEqual(x.length, y.length);
    try testing.expectEqual(x.null_count, y.null_count);
    try testing.expectEqual(x.buffers.len, y.buffers.len);
    for (x.buffers, y.buffers) |bx, by| try testing.expectEqualSlices(u8, bx, by);
    for (x.children, y.children) |cx, cy| try expectSameArray(cx, cy);
}

test "large strings, binaries and lists round trip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const item = [_]Field{.{ .name = "item", .type = .{ .int = .{ .bits = 64, .signed = true } } }};
    const fields = [_]Field{
        .{ .name = "s", .type = .large_utf8 },
        .{ .name = "b", .type = .large_binary },
        .{ .name = "l", .type = .large_list, .children = &item },
    };
    const offsets = "\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00";
    const values = "\x07\x00\x00\x00\x00\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00";
    const columns = [_]Array{
        .{ .length = 1, .buffers = &.{ "", offsets, "ab" } },
        .{ .length = 1, .buffers = &.{ "", offsets, "\x00\x01" } },
        .{ .length = 1, .buffers = &.{ "", offsets }, .children = &.{.{ .length = 2, .buffers = &.{ "", values } }} },
    };
    var out: std.ArrayList(u8) = .empty;
    try writeStream(a, &out, &fields, &.{&columns}, &.{1});
    const s = try readStream(a, out.items);
    for (fields, s.fields) |x, y| try testing.expect(x.eql(y));
    for (columns, s.batches[0].columns) |x, y| try expectSameArray(x, y);
}

test "the body is the buffers, padded" {
    var batch = try batchMessage(testing.allocator, 3, &.{.{
        .length = 3,
        .null_count = 1,
        .buffers = &.{ "\x05", "\x01\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00" },
    }});
    defer batch.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 8 + 16), batch.body_len);
    try testing.expectEqual(@as(usize, 4), batch.parts.len);
    var total: usize = 0;
    for (batch.parts) |p| total += p.len;
    try testing.expectEqual(batch.body_len, total);
}

test "malformed streams" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.Malformed, readStream(a, ""));
    try testing.expectError(error.Malformed, readStream(a, end_of_stream));
    try testing.expectError(error.Malformed, readStream(a, "\xff\xff\xff\xff\x40\x00\x00\x00"));
    // A batch whose buffer points past its body.
    const good = @embedFile("fixtures/arrow/scalars.arrows");
    const s = try readStream(a, good);
    var out: std.ArrayList(u8) = .empty;
    try writeStream(a, &out, s.fields, &.{s.batches[0].columns}, &.{s.batches[0].length});
    try testing.expectError(error.Malformed, readStream(a, out.items[0 .. out.items.len - 64]));
}

fn fuzzStream(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    _ = readStream(arena_state.allocator(), bytes) catch {};
}

test "fuzz: Arrow IPC reader" {
    try testing.fuzz({}, fuzzStream, .{ .corpus = &.{
        @embedFile("fixtures/arrow/sql_info.arrows"),
    } });
}
