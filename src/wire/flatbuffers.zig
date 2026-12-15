//! FlatBuffers, as much as Arrow IPC needs (design D4 of flight-sql-server).
//! `Builder` builds a buffer back to front, as the format's own builders
//! do, so every offset points forward; it writes every scalar field, even
//! one equal to its schema default (Arrow's `Date.unit` defaults to
//! milliseconds, so leaving a field out is never what we mean). `Table`
//! reads fields with every offset and length checked against the buffer,
//! so a malformed message is an error, never a panic.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A position in a buffer being built: its distance from the end.
pub const Ref = struct { at: u32 };

pub const Builder = struct {
    gpa: Allocator,
    /// The data occupies `buf[head..]`.
    buf: []u8 = &.{},
    head: usize = 0,
    min_align: usize = 1,
    /// The table being built: its fields' slots and positions.
    fields: std.ArrayList(struct { slot: u16, at: u32 }) = .empty,
    table_start: u32 = 0,

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.gpa.free(b.buf);
        b.fields.deinit(b.gpa);
    }

    fn used(b: *const Builder) u32 {
        return @intCast(b.buf.len - b.head);
    }

    fn reserve(b: *Builder, n: usize) Allocator.Error!void {
        if (b.head >= n) return;
        const size = @max(b.buf.len * 2, b.used() + n, 256);
        const next = try b.gpa.alloc(u8, size);
        const u = b.used();
        @memcpy(next[size - u ..], b.buf[b.head..]);
        b.gpa.free(b.buf);
        b.buf = next;
        b.head = size - u;
    }

    /// Pads so that `additional` more bytes end at a multiple of `size`.
    pub fn alignFor(b: *Builder, size: usize, additional: usize) Allocator.Error!void {
        b.min_align = @max(b.min_align, size);
        const pad = (size - (b.used() + additional) % size) % size;
        try b.reserve(pad + additional);
        b.head -= pad;
        @memset(b.buf[b.head..][0..pad], 0);
    }

    fn pushBytes(b: *Builder, bytes: []const u8) Allocator.Error!void {
        try b.reserve(bytes.len);
        b.head -= bytes.len;
        @memcpy(b.buf[b.head..][0..bytes.len], bytes);
    }

    fn push(b: *Builder, comptime T: type, v: T) Allocator.Error!void {
        try b.alignFor(@sizeOf(T), @sizeOf(T));
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), &bytes, @bitCast(v), .little);
        try b.pushBytes(&bytes);
    }

    /// A uoffset to `target`, written at the next 4-byte slot.
    fn pushOffset(b: *Builder, target: Ref) Allocator.Error!void {
        try b.alignFor(4, 4);
        try b.push(u32, b.used() + 4 - target.at);
    }

    pub fn string(b: *Builder, s: []const u8) Allocator.Error!Ref {
        try b.alignFor(4, s.len + 1);
        try b.pushBytes(&.{0});
        try b.pushBytes(s);
        try b.push(u32, @intCast(s.len));
        return .{ .at = b.used() };
    }

    pub fn offsets(b: *Builder, refs: []const Ref) Allocator.Error!Ref {
        try b.alignFor(4, 4 * refs.len);
        var i = refs.len;
        while (i > 0) {
            i -= 1;
            try b.pushOffset(refs[i]);
        }
        try b.push(u32, @intCast(refs.len));
        return .{ .at = b.used() };
    }

    pub fn scalars(b: *Builder, comptime T: type, values: []const T) Allocator.Error!Ref {
        try b.alignFor(@max(4, @sizeOf(T)), @sizeOf(T) * values.len);
        var i = values.len;
        while (i > 0) {
            i -= 1;
            try b.push(T, values[i]);
        }
        try b.alignFor(4, 4);
        try b.push(u32, @intCast(values.len));
        return .{ .at = b.used() };
    }

    /// A vector of structs given as their bytes (`size` each, aligned to 8).
    pub fn structs(b: *Builder, bytes: []const u8, count: usize) Allocator.Error!Ref {
        try b.alignFor(8, bytes.len);
        try b.pushBytes(bytes);
        try b.push(u32, @intCast(count));
        return .{ .at = b.used() };
    }

    pub fn startTable(b: *Builder) void {
        b.fields.clearRetainingCapacity();
        b.table_start = b.used();
    }

    pub fn add(b: *Builder, slot: u16, comptime T: type, v: T) Allocator.Error!void {
        const U = if (T == bool) u8 else T;
        try b.push(U, if (T == bool) @intFromBool(v) else v);
        try b.fields.append(b.gpa, .{ .slot = slot, .at = b.used() });
    }

    pub fn addOffset(b: *Builder, slot: u16, target: Ref) Allocator.Error!void {
        try b.pushOffset(target);
        try b.fields.append(b.gpa, .{ .slot = slot, .at = b.used() });
    }

    pub fn endTable(b: *Builder) Allocator.Error!Ref {
        try b.push(i32, 0);
        const table = b.used();
        var slots: u16 = 0;
        for (b.fields.items) |f| slots = @max(slots, f.slot + 1);
        var vt: [64]u16 = @splat(0);
        for (b.fields.items) |f| vt[f.slot] = @intCast(table - f.at);
        var i = slots;
        while (i > 0) {
            i -= 1;
            try b.push(u16, vt[i]);
        }
        try b.push(u16, @intCast(table - b.table_start));
        try b.push(u16, (slots + 2) * 2);
        const vtable = b.used();
        std.mem.writeInt(i32, b.buf[b.buf.len - table ..][0..4], @intCast(vtable - table), .little);
        b.fields.clearRetainingCapacity();
        return .{ .at = table };
    }

    /// Writes the root offset and returns the buffer, padded to `alignment`
    /// (owned by the builder).
    pub fn finish(b: *Builder, root: Ref, alignment: usize) Allocator.Error![]const u8 {
        try b.alignFor(@max(b.min_align, alignment), 4);
        try b.pushOffset(root);
        return b.buf[b.head..];
    }
};

pub const Error = error{Malformed};

pub const Table = struct {
    bytes: []const u8,
    pos: usize,

    pub fn root(bytes: []const u8) Error!Table {
        const off = try readInt(u32, bytes, 0);
        return at(bytes, off);
    }

    fn at(bytes: []const u8, pos: usize) Error!Table {
        const t: Table = .{ .bytes = bytes, .pos = pos };
        // Check the table's vtable once.
        const vt = try t.vtable();
        const vt_size = try readInt(u16, bytes, vt);
        if (vt_size < 4 or vt_size % 2 != 0 or vt + vt_size > bytes.len) return error.Malformed;
        return t;
    }

    fn vtable(t: Table) Error!usize {
        const soff = try readInt(i32, t.bytes, t.pos);
        const vt = @as(i64, @intCast(t.pos)) - soff;
        if (vt < 0 or vt > t.bytes.len) return error.Malformed;
        return @intCast(vt);
    }

    /// The position of field `slot`, or null when it is absent.
    fn field(t: Table, slot: u16) Error!?usize {
        const vt = try t.vtable();
        const vt_size = try readInt(u16, t.bytes, vt);
        const entry = 4 + 2 * @as(usize, slot);
        if (entry + 2 > vt_size) return null;
        const off = try readInt(u16, t.bytes, vt + entry);
        if (off == 0) return null;
        return t.pos + off;
    }

    pub fn scalar(t: Table, slot: u16, comptime T: type, default: T) Error!T {
        const p = try t.field(slot) orelse return default;
        if (T == bool) return try readInt(u8, t.bytes, p) != 0;
        return readInt(T, t.bytes, p);
    }

    fn target(t: Table, slot: u16) Error!?usize {
        const p = try t.field(slot) orelse return null;
        const off = try readInt(u32, t.bytes, p);
        const to = @as(u64, p) + off;
        if (to > t.bytes.len) return error.Malformed;
        return @intCast(to);
    }

    pub fn table(t: Table, slot: u16) Error!?Table {
        const to = try t.target(slot) orelse return null;
        return try at(t.bytes, to);
    }

    pub fn string(t: Table, slot: u16) Error!?[]const u8 {
        const to = try t.target(slot) orelse return null;
        return try vectorBytes(t.bytes, to, 1);
    }

    pub fn vector(t: Table, slot: u16, elem_size: usize) Error!?Vector {
        const to = try t.target(slot) orelse return null;
        const bytes = try vectorBytes(t.bytes, to, elem_size);
        return .{ .buf = t.bytes, .start = to + 4, .len = bytes.len / elem_size, .elem_size = elem_size };
    }
};

fn vectorBytes(bytes: []const u8, pos: usize, elem_size: usize) Error![]const u8 {
    const len = try readInt(u32, bytes, pos);
    const size = std.math.mul(u64, len, elem_size) catch return error.Malformed;
    if (size > bytes.len - (pos + 4)) return error.Malformed;
    return bytes[pos + 4 ..][0..@intCast(size)];
}

pub const Vector = struct {
    buf: []const u8,
    start: usize,
    len: usize,
    elem_size: usize,

    pub fn table(v: Vector, i: usize) Error!Table {
        const p = v.start + i * 4;
        const off = try readInt(u32, v.buf, p);
        const to = @as(u64, p) + off;
        if (to > v.buf.len) return error.Malformed;
        return Table.at(v.buf, @intCast(to));
    }

    pub fn string(v: Vector, i: usize) Error![]const u8 {
        const p = v.start + i * 4;
        const off = try readInt(u32, v.buf, p);
        const to = @as(u64, p) + off;
        if (to > v.buf.len) return error.Malformed;
        return vectorBytes(v.buf, @intCast(to), 1);
    }

    pub fn scalar(v: Vector, comptime T: type, i: usize) Error!T {
        return readInt(T, v.buf, v.start + i * @sizeOf(T));
    }

    /// The bytes of struct `i`.
    pub fn bytesOf(v: Vector, i: usize) []const u8 {
        return v.buf[v.start + i * v.elem_size ..][0..v.elem_size];
    }
};

pub fn readInt(comptime T: type, bytes: []const u8, pos: usize) Error!T {
    if (pos > bytes.len or bytes.len - pos < @sizeOf(T)) return error.Malformed;
    const U = @Int(.unsigned, @bitSizeOf(T));
    return @bitCast(std.mem.readInt(U, bytes[pos..][0..@sizeOf(T)], .little));
}

const testing = std.testing;

test "build and read a table with every kind of field" {
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    const name = try b.string("hello");
    b.startTable();
    try b.add(0, i64, 7);
    const child = try b.endTable();
    const kids = try b.offsets(&.{ child, child });
    const nums = try b.scalars(i32, &.{ 1, -2, 3 });
    var st: [32]u8 = undefined;
    std.mem.writeInt(i64, st[0..8], 10, .little);
    std.mem.writeInt(i64, st[8..16], 20, .little);
    std.mem.writeInt(i64, st[16..24], 30, .little);
    std.mem.writeInt(i64, st[24..32], 40, .little);
    const pairs = try b.structs(&st, 2);
    b.startTable();
    try b.add(0, i16, 4);
    try b.add(1, u8, 3);
    try b.addOffset(2, name);
    try b.add(3, bool, true);
    try b.addOffset(4, kids);
    try b.addOffset(5, nums);
    try b.addOffset(7, pairs);
    const root = try b.endTable();
    const bytes = try b.finish(root, 8);
    try testing.expectEqual(@as(usize, 0), bytes.len % 8);

    const t = try Table.root(bytes);
    try testing.expectEqual(@as(i16, 4), try t.scalar(0, i16, 0));
    try testing.expectEqual(@as(u8, 3), try t.scalar(1, u8, 0));
    try testing.expectEqualStrings("hello", (try t.string(2)).?);
    try testing.expect(try t.scalar(3, bool, false));
    const kv = (try t.vector(4, 4)).?;
    try testing.expectEqual(@as(usize, 2), kv.len);
    try testing.expectEqual(@as(i64, 7), try (try kv.table(1)).scalar(0, i64, 0));
    const nv = (try t.vector(5, 4)).?;
    try testing.expectEqual(@as(i32, -2), try nv.scalar(i32, 1));
    // Absent fields: slot 6 inside the vtable, slot 9 beyond it.
    try testing.expectEqual(@as(?[]const u8, null), try t.string(6));
    try testing.expectEqual(@as(i32, 5), try t.scalar(9, i32, 5));
    const pv = (try t.vector(7, 16)).?;
    try testing.expectEqual(@as(i64, 30), std.mem.readInt(i64, pv.bytesOf(1)[0..8], .little));
    try testing.expectEqual(@as(usize, 0), (pv.start) % 8);
}

test "malformed buffers are errors" {
    try testing.expectError(error.Malformed, Table.root(""));
    try testing.expectError(error.Malformed, Table.root("\xff\x00\x00\x00"));
    // Root at 4, soffset pointing before the buffer.
    try testing.expectError(error.Malformed, Table.root("\x04\x00\x00\x00\x10\x00\x00\x00"));
}

fn fuzzTable(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    const t = Table.root(bytes) catch return;
    for (0..8) |slot| {
        const s: u16 = @intCast(slot);
        _ = t.scalar(s, i64, 0) catch {};
        _ = t.string(s) catch {};
        if (t.vector(s, 4) catch null) |v| {
            for (0..@min(v.len, 4)) |i| {
                _ = v.table(i) catch {};
                _ = v.string(i) catch {};
            }
        }
        if (t.table(s) catch null) |inner| _ = inner.scalar(0, i32, 0) catch {};
    }
}

test "fuzz: flatbuffer tables" {
    try testing.fuzz({}, fuzzTable, .{ .corpus = &.{
        "\x0c\x00\x00\x00\x08\x00\x08\x00\x00\x00\x04\x00\x08\x00\x00\x00\x07\x00\x00\x00",
    } });
}
