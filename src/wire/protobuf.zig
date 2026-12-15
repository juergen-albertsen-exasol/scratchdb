//! The Protocol Buffers wire format (design D4 of flight-sql-server): a
//! reader that yields fields one by one and skips nothing it does not
//! understand silently (unknown fields are returned like any other, the
//! message decoders ignore them), and a writer that appends fields to a
//! byte list. Only what proto3 messages use: varints, 64- and 32-bit
//! fixed values and length-delimited fields; groups are refused. Every
//! length is checked against the bytes left, so malformed input is an
//! error, never a read past the end.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{Malformed};

pub const Field = struct {
    number: u32,
    value: Value,

    pub const Value = union(enum) {
        varint: u64,
        fixed64: u64,
        bytes: []const u8,
        fixed32: u32,
    };

    /// The field as a length-delimited value (bytes, a string, a nested
    /// message or a packed repeated field).
    pub fn bytes(f: Field) Error![]const u8 {
        return switch (f.value) {
            .bytes => |b| b,
            else => error.Malformed,
        };
    }

    pub fn varint(f: Field) Error!u64 {
        return switch (f.value) {
            .varint => |v| v,
            else => error.Malformed,
        };
    }

    /// An `int64` field (two's complement in a varint).
    pub fn int64(f: Field) Error!i64 {
        return @bitCast(try f.varint());
    }

    /// A `uint32`, `int32` or enum field: the varint's low 32 bits, as
    /// protobuf parsers truncate.
    pub fn uint32(f: Field) Error!u32 {
        return @truncate(try f.varint());
    }

    pub fn boolean(f: Field) Error!bool {
        return try f.varint() != 0;
    }
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    /// The next field, or null at the end of the message.
    pub fn next(r: *Reader) Error!?Field {
        if (r.pos == r.bytes.len) return null;
        const key = try r.readVarint();
        const number = key >> 3;
        if (number == 0 or number > std.math.maxInt(u29)) return error.Malformed;
        const value: Field.Value = switch (@as(u3, @truncate(key))) {
            0 => .{ .varint = try r.readVarint() },
            1 => .{ .fixed64 = std.mem.readInt(u64, (try r.take(8))[0..8], .little) },
            2 => blk: {
                const n = try r.readVarint();
                if (n > r.bytes.len - r.pos) return error.Malformed;
                break :blk .{ .bytes = try r.take(@intCast(n)) };
            },
            5 => .{ .fixed32 = std.mem.readInt(u32, (try r.take(4))[0..4], .little) },
            // Groups (3, 4) are proto2 only; 6 and 7 do not exist.
            else => return error.Malformed,
        };
        return .{ .number = @intCast(number), .value = value };
    }

    fn readVarint(r: *Reader) Error!u64 {
        return varintAt(r.bytes, &r.pos);
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.pos) return error.Malformed;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }
};

/// Reads a varint at `pos.*` and advances it: at most 10 bytes, the tenth
/// holding only the top bit.
pub fn varintAt(bytes: []const u8, pos: *usize) Error!u64 {
    var result: u64 = 0;
    var shift: u32 = 0;
    while (true) {
        if (pos.* == bytes.len) return error.Malformed;
        const b = bytes[pos.*];
        pos.* += 1;
        if (shift == 63 and b > 1) return error.Malformed;
        result |= @as(u64, b & 0x7f) << @intCast(shift);
        if (b & 0x80 == 0) return result;
        shift += 7;
    }
}

/// The values of a repeated varint field: packed (one length-delimited
/// field of varints, proto3's default) or not (one field per value). Call
/// `add` for each occurrence of the field.
pub fn appendVarints(gpa: Allocator, list: *std.ArrayList(u64), f: Field) (Error || Allocator.Error)!void {
    switch (f.value) {
        .varint => |v| try list.append(gpa, v),
        .bytes => |b| {
            var pos: usize = 0;
            while (pos < b.len) try list.append(gpa, try varintAt(b, &pos));
        },
        else => return error.Malformed,
    }
}

pub fn appendVarint(gpa: Allocator, out: *std.ArrayList(u8), value: u64) Allocator.Error!void {
    var v = value;
    while (v >= 0x80) {
        try out.append(gpa, @as(u8, @truncate(v)) | 0x80);
        v >>= 7;
    }
    try out.append(gpa, @intCast(v));
}

/// Appends fields to `out`. Fields with their default value (0, false,
/// empty) are written only when asked to, as proto3 omits them.
pub const Writer = struct {
    gpa: Allocator,
    out: *std.ArrayList(u8),

    fn key(w: Writer, number: u32, wire_type: u3) Allocator.Error!void {
        try appendVarint(w.gpa, w.out, (@as(u64, number) << 3) | wire_type);
    }

    pub fn varint(w: Writer, number: u32, value: u64) Allocator.Error!void {
        if (value == 0) return;
        try w.key(number, 0);
        try appendVarint(w.gpa, w.out, value);
    }

    pub fn int64(w: Writer, number: u32, value: i64) Allocator.Error!void {
        try w.varint(number, @bitCast(value));
    }

    pub fn boolean(w: Writer, number: u32, value: bool) Allocator.Error!void {
        try w.varint(number, @intFromBool(value));
    }

    /// A length-delimited field; empty bytes are omitted unless `always`.
    pub fn bytes(w: Writer, number: u32, value: []const u8) Allocator.Error!void {
        if (value.len == 0) return;
        try w.bytesAlways(number, value);
    }

    /// A length-delimited field written even when empty (an element of a
    /// repeated field, or an embedded message that must be present).
    pub fn bytesAlways(w: Writer, number: u32, value: []const u8) Allocator.Error!void {
        try w.key(number, 2);
        try appendVarint(w.gpa, w.out, value.len);
        try w.out.appendSlice(w.gpa, value);
    }

    /// Starts an embedded message of field `number`: its bytes go to the
    /// returned writer's list, which `end` appends as one field.
    pub fn begin(w: Writer) Nested {
        return .{ .parent = w };
    }

    pub const Nested = struct {
        parent: Writer,
        body: std.ArrayList(u8) = .empty,

        pub fn writer(n: *Nested) Writer {
            return .{ .gpa = n.parent.gpa, .out = &n.body };
        }

        /// Appends the message as field `number` (also when empty) and
        /// frees its buffer.
        pub fn end(n: *Nested, number: u32) Allocator.Error!void {
            defer n.body.deinit(n.parent.gpa);
            try n.parent.bytesAlways(number, n.body.items);
        }

        pub fn deinit(n: *Nested) void {
            n.body.deinit(n.parent.gpa);
        }
    };
};

const testing = std.testing;

test "varints and fields round trip" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const w: Writer = .{ .gpa = testing.allocator, .out = &out };
    try w.varint(1, 150);
    try w.int64(2, -1);
    try w.bytes(3, "testing");
    try w.varint(4, 0); // omitted
    try w.boolean(5, true);
    try w.bytesAlways(6, "");
    // The examples of the protobuf encoding guide: 150 is 08 96 01.
    try testing.expectEqualSlices(u8, &.{ 0x08, 0x96, 0x01 }, out.items[0..3]);
    var r: Reader = .init(out.items);
    var f = (try r.next()).?;
    try testing.expectEqual(@as(u32, 1), f.number);
    try testing.expectEqual(@as(u64, 150), try f.varint());
    f = (try r.next()).?;
    try testing.expectEqual(@as(i64, -1), try f.int64());
    f = (try r.next()).?;
    try testing.expectEqualStrings("testing", try f.bytes());
    f = (try r.next()).?;
    try testing.expectEqual(@as(u32, 5), f.number);
    try testing.expect(try f.boolean());
    f = (try r.next()).?;
    try testing.expectEqual(@as(u32, 6), f.number);
    try testing.expectEqualStrings("", try f.bytes());
    try testing.expectEqual(@as(?Field, null), try r.next());
}

test "nested messages" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const w: Writer = .{ .gpa = testing.allocator, .out = &out };
    var n = w.begin();
    try n.writer().bytes(1, "inner");
    try n.end(2);
    var r: Reader = .init(out.items);
    const f = (try r.next()).?;
    var inner: Reader = .init(try f.bytes());
    try testing.expectEqualStrings("inner", try (try inner.next()).?.bytes());
}

test "packed and unpacked repeated varints" {
    var values: std.ArrayList(u64) = .empty;
    defer values.deinit(testing.allocator);
    // CommandGetSqlInfo { info: [8] } as ADBC sends it (packed).
    var r: Reader = .init(&.{ 0x0a, 0x01, 0x08 });
    try appendVarints(testing.allocator, &values, (try r.next()).?);
    r = .init(&.{ 0x08, 0x00, 0x08, 0x03 });
    while (try r.next()) |f| try appendVarints(testing.allocator, &values, f);
    try testing.expectEqualSlices(u64, &.{ 8, 0, 3 }, values.items);
}

test "malformed input" {
    const bad = [_][]const u8{
        &.{0x08}, // varint missing
        &.{ 0x0a, 0x05, 'a' }, // length beyond the end
        &.{ 0x0b, 0x00 }, // group
        &.{ 0x00, 0x00 }, // field number 0
        &.{ 0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 }, // varint above 64 bits
        &.{ 0x09, 0x00, 0x00 }, // fixed64 cut short
        &.{ 0x0a, 0xff, 0xff, 0xff, 0xff, 0x0f }, // huge length
    };
    for (bad) |input| {
        var r: Reader = .init(input);
        try testing.expectError(error.Malformed, r.next());
    }
    var r: Reader = .init(&.{ 0x08, 0x01 });
    try testing.expectError(error.Malformed, (try r.next()).?.bytes());
    try testing.expectError(error.Malformed, appendVarints(testing.allocator, undefined, .{ .number = 1, .value = .{ .fixed32 = 1 } }));
}

fn fuzzReader(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var r: Reader = .init(input);
    var values: std.ArrayList(u64) = .empty;
    defer values.deinit(testing.allocator);
    while (r.next() catch return) |f| {
        if (f.value == .bytes) {
            try testing.expect(f.value.bytes.len <= input.len);
            var inner: Reader = .init(f.value.bytes);
            while (inner.next() catch null) |_| {}
            appendVarints(testing.allocator, &values, f) catch {};
        }
    }
    try testing.expectEqual(input.len, r.pos);
}

test "fuzz: protobuf reader" {
    try testing.fuzz({}, fuzzReader, .{ .corpus = &.{
        &.{ 0x08, 0x96, 0x01, 0x12, 0x07, 't', 'e', 's', 't', 'i', 'n', 'g' },
        &.{ 0x0a, 0x01, 0x08 },
        &.{ 0x0a, 0x0a, 0x0a, 0x08, 'S', 'E', 'L', 'E', 'C', 'T', ' ', '1' },
    } });
}
