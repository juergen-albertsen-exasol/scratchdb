//! A reader for the Thrift compact protocol, the encoding of Parquet's file
//! metadata and page headers (design D6). Decoders walk a struct field by
//! field with `nextField` and skip what they do not know with `skip`. All
//! input is untrusted: every read is bounds-checked, varints are limited to
//! 10 bytes and nesting to `max_depth`, and failures return
//! `error.Invalid` with a reason in `Reader.why`.
const std = @import("std");

pub const Error = error{Invalid};

/// Nesting limit for structs and lists, skipped ones included.
pub const max_depth = 32;

/// Wire types of the compact protocol.
pub const Type = enum(u4) {
    stop = 0,
    bool_true = 1,
    bool_false = 2,
    i8 = 3,
    i16 = 4,
    i32 = 5,
    i64 = 6,
    double = 7,
    binary = 8,
    list = 9,
    set = 10,
    map = 11,
    @"struct" = 12,
    uuid = 13,
    _,
};

pub const Field = struct {
    id: i16,
    type: Type,

    /// The value of a boolean field, which is stored in its type.
    pub fn boolean(f: Field) Error!bool {
        return switch (f.type) {
            .bool_true => true,
            .bool_false => false,
            else => error.Invalid,
        };
    }
};

pub const List = struct {
    elem: Type,
    len: u32,
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,
    depth: u8 = 0,
    /// Last field id per open struct (field ids are delta-encoded).
    last_id: [max_depth]i16 = @splat(0),
    /// Why decoding failed; static text.
    why: []const u8 = "",

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    pub fn fail(r: *Reader, why: []const u8) Error {
        r.why = why;
        return error.Invalid;
    }

    fn byte(r: *Reader) Error!u8 {
        if (r.pos >= r.bytes.len) return r.fail("unexpected end of metadata");
        const b = r.bytes[r.pos];
        r.pos += 1;
        return b;
    }

    pub fn varint(r: *Reader) Error!u64 {
        var result: u64 = 0;
        var i: u6 = 0;
        while (i < 10) : (i += 1) {
            const b = try r.byte();
            if (i == 9 and b > 1) return r.fail("varint too long");
            result |= @as(u64, b & 0x7f) << (i * 7);
            if (b & 0x80 == 0) return result;
        }
        return r.fail("varint too long");
    }

    fn zigzag(r: *Reader) Error!i64 {
        const v = try r.varint();
        return @as(i64, @intCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
    }

    pub fn readI64(r: *Reader) Error!i64 {
        return r.zigzag();
    }

    pub fn readI32(r: *Reader) Error!i32 {
        return std.math.cast(i32, try r.zigzag()) orelse r.fail("i32 out of range");
    }

    pub fn readI16(r: *Reader) Error!i16 {
        return std.math.cast(i16, try r.zigzag()) orelse r.fail("i16 out of range");
    }

    pub fn readI8(r: *Reader) Error!i8 {
        return @bitCast(try r.byte());
    }

    /// Bytes of a binary or string value; they point into the input.
    pub fn readBinary(r: *Reader) Error![]const u8 {
        const len = try r.varint();
        if (len > r.bytes.len - r.pos) return r.fail("binary value longer than the metadata");
        const start = r.pos;
        r.pos += @intCast(len);
        return r.bytes[start..r.pos];
    }

    /// Enters a struct; call `nextField` until it returns null.
    pub fn beginStruct(r: *Reader) Error!void {
        if (r.depth >= max_depth) return r.fail("metadata nested too deeply");
        r.last_id[r.depth] = 0;
        r.depth += 1;
    }

    /// The next field of the current struct, or null at its end (which
    /// leaves the struct).
    pub fn nextField(r: *Reader) Error!?Field {
        if (r.depth == 0) return r.fail("field outside a struct");
        const b = try r.byte();
        if (b == 0) {
            r.depth -= 1;
            return null;
        }
        const t: Type = @fromBackingInt(@intCast(@as(u4, @truncate(b))));
        const delta: u4 = @truncate(b >> 4);
        const slot = &r.last_id[r.depth - 1];
        const id: i16 = if (delta != 0)
            std.math.add(i16, slot.*, delta) catch return r.fail("field id out of range")
        else
            try r.readI16();
        slot.* = id;
        return .{ .id = id, .type = t };
    }

    /// A list or set header. Every element takes at least one byte (booleans
    /// too, in lists), so the length is checked against the remaining bytes
    /// and callers may allocate `len` elements.
    pub fn readList(r: *Reader) Error!List {
        const h = try r.byte();
        const elem: Type = @fromBackingInt(@intCast(@as(u4, @truncate(h))));
        var len: u64 = h >> 4;
        if (len == 15) len = try r.varint();
        if (len > r.bytes.len - r.pos) return r.fail("list longer than the metadata");
        return .{ .elem = elem, .len = @intCast(len) };
    }

    /// Skips a value of type `t`. `in_list` tells whether it is a list
    /// element: there booleans take a byte, in a field they take none.
    pub fn skip(r: *Reader, t: Type, in_list: bool) Error!void {
        switch (t) {
            .bool_true, .bool_false => if (in_list) {
                _ = try r.byte();
            },
            .i8 => _ = try r.byte(),
            .i16, .i32, .i64 => _ = try r.varint(),
            .double => {
                if (r.bytes.len - r.pos < 8) return r.fail("unexpected end of metadata");
                r.pos += 8;
            },
            .uuid => {
                if (r.bytes.len - r.pos < 16) return r.fail("unexpected end of metadata");
                r.pos += 16;
            },
            .binary => _ = try r.readBinary(),
            .list, .set => {
                const l = try r.readList();
                try r.enter();
                defer r.depth -= 1;
                for (0..l.len) |_| try r.skip(l.elem, true);
            },
            .map => {
                const len = try r.varint();
                if (len == 0) return;
                if (len > r.bytes.len - r.pos) return r.fail("map longer than the metadata");
                const kv = try r.byte();
                const k: Type = @fromBackingInt(@intCast(@as(u4, @truncate(kv >> 4))));
                const v: Type = @fromBackingInt(@intCast(@as(u4, @truncate(kv))));
                try r.enter();
                defer r.depth -= 1;
                for (0..@intCast(len)) |_| {
                    try r.skip(k, true);
                    try r.skip(v, true);
                }
            },
            .@"struct" => {
                try r.beginStruct();
                while (try r.nextField()) |f| try r.skip(f.type, false);
            },
            .stop, _ => return r.fail("invalid type in metadata"),
        }
    }

    fn enter(r: *Reader) Error!void {
        if (r.depth >= max_depth) return r.fail("metadata nested too deeply");
        r.depth += 1;
    }

    /// Fails unless the field has wire type `t` (i32 fields may not be sent
    /// as i64, and so on).
    pub fn expect(r: *Reader, f: Field, t: Type) Error!void {
        if (f.type != t) return r.fail("metadata field has an unexpected type");
    }
};

// Tests

const testing = std.testing;

test "varints, zigzag and limits" {
    var r: Reader = .init(&.{ 0x96, 0x01, 0x03, 0x04 });
    try testing.expectEqual(150, try r.varint());
    try testing.expectEqual(-2, try r.readI64());
    try testing.expectEqual(2, try r.readI32());
    try testing.expectError(error.Invalid, r.varint());

    var long: Reader = .init(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 });
    try testing.expectError(error.Invalid, long.varint());
    var max: Reader = .init(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 });
    try testing.expectEqual(std.math.maxInt(u64), try max.varint());
    var big: Reader = .init(&.{ 0x80, 0x80, 0x80, 0x80, 0x10 }); // 2^32 as i32
    try testing.expectError(error.Invalid, big.readI32());
}

test "struct fields: deltas, long ids, booleans, binary, stop" {
    // field 1 i32 = 5; field 3 binary "ab"; field 4 bool true;
    // field 300 (long form) i64 = -1; stop
    const bytes = [_]u8{ 0x15, 0x0a, 0x28, 0x02, 'a', 'b', 0x11, 0x06, 0xd8, 0x04, 0x01, 0x00 };
    var r: Reader = .init(&bytes);
    try r.beginStruct();
    var f = (try r.nextField()).?;
    try testing.expectEqual(Field{ .id = 1, .type = .i32 }, f);
    try testing.expectEqual(5, try r.readI32());
    f = (try r.nextField()).?;
    try testing.expectEqual(3, f.id);
    try testing.expectEqualStrings("ab", try r.readBinary());
    f = (try r.nextField()).?;
    try testing.expectEqual(4, f.id);
    try testing.expect(try f.boolean());
    f = (try r.nextField()).?;
    try testing.expectEqual(Field{ .id = 300, .type = .i64 }, f);
    try testing.expectEqual(-1, try r.readI64());
    try testing.expectEqual(null, try r.nextField());
    try testing.expectEqual(0, r.depth);
}

test "skipping every wire type" {
    // A struct with: list<i32>[3], map<binary,i8>{1}, double, nested struct
    // with a bool field, set<bool>[2], uuid; then field 9 i32 = 7.
    const bytes = [_]u8{
        0x19, 0x35, 0x02, 0x04, 0x06, // field 1 list of 3 i32
        0x1b, 0x01, 0x83, 0x01, 'k', 0x7f, // field 2 map, 1 entry binary->i8
        0x17, 0, 0, 0, 0, 0, 0, 0xf0, 0x3f, // field 3 double
        0x1c, 0x11, 0x00, // field 4 struct { field 1 bool true }
        0x1a, 0x21, 0x01, 0x02, // field 5 set of 2 bools
        0x1d, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, // field 6 uuid
        0x35, 0x0e, // field 9 i32 = 7
        0x00,
    };
    var r: Reader = .init(&bytes);
    try r.beginStruct();
    while (try r.nextField()) |f| {
        if (f.id == 9) {
            try testing.expectEqual(7, try r.readI32());
        } else try r.skip(f.type, false);
    }
    try testing.expectEqual(bytes.len, r.pos);
}

test "lists and binaries longer than the input fail" {
    var l: Reader = .init(&.{ 0xf5, 0xff, 0x01 });
    try testing.expectError(error.Invalid, l.readList());
    var b: Reader = .init(&.{ 0x05, 'a' });
    try testing.expectError(error.Invalid, b.readBinary());
    var m: Reader = .init(&.{ 0x1b, 0x7f, 0x88 });
    try m.beginStruct();
    const f = (try m.nextField()).?;
    try testing.expectError(error.Invalid, m.skip(f.type, false));
}

test "nesting is limited" {
    // 40 nested structs: field 1 of type struct, again and again.
    var bytes: [41]u8 = undefined;
    @memset(bytes[0..40], 0x1c);
    bytes[40] = 0;
    var r: Reader = .init(&bytes);
    try testing.expectError(error.Invalid, r.skip(.@"struct", false));
    // Nested lists count too.
    var lists: [40]u8 = undefined;
    @memset(&lists, 0x19);
    var rl: Reader = .init(&lists);
    try testing.expectError(error.Invalid, rl.skip(.list, false));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var r: Reader = .init(input);
    // Skipping a struct of arbitrary bytes fails cleanly or succeeds.
    r.skip(.@"struct", false) catch |err| switch (err) {
        error.Invalid => return,
    };
    try testing.expect(r.pos <= input.len);
}

test "fuzz: skipping arbitrary metadata never panics" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        &.{ 0x19, 0x35, 0x02, 0x04, 0x06, 0x00 },
        &.{ 0x1c, 0x1c, 0x1c, 0x15, 0x02, 0x00, 0x00, 0x00, 0x00 },
        &.{ 0x1b, 0x01, 0x83, 0x01, 'k', 0x7f, 0x00 },
    } });
}
