//! Deletion vectors of Iceberg format version 3 (design D6 of
//! deletion-vectors): the positions of a data file's deleted rows as a
//! Roaring bitmap in its portable 64-bit format, framed as a
//! `deletion-vector-v1` blob, and Puffin files that hold such blobs.
//!
//! In memory, a set of positions is a bitset: bit `p % 64` of word
//! `p / 64` is position `p`, as in a Roaring bitmap container.
const std = @import("std");

pub const Error = error{ Corrupt, OutOfMemory };

/// The magic bytes of a deletion vector blob.
const dv_magic = [4]u8{ 0xD1, 0xD3, 0x39, 0x64 };
/// The magic bytes of a Puffin file.
pub const puffin_magic = "PFA1";
/// The field id of the row position column, which deletion vectors name.
pub const position_field = 2147483645;

/// Roaring's cookies (`SERIAL_COOKIE_NO_RUNCONTAINER`, `SERIAL_COOKIE`).
const cookie_no_runs = 12346;
const cookie_runs = 12347;
/// With run containers, offsets are written only from this many
/// containers on (`NO_OFFSET_THRESHOLD`).
const offset_threshold = 4;
/// A container holds 65,536 positions: 1,024 words of a bitset.
const container_words = 1024;
/// Containers of at most this many positions are arrays.
const array_max = 4096;

/// The number of positions in `bits`.
pub fn cardinality(bits: []const u64) u64 {
    var n: u64 = 0;
    for (bits) |w| n += @popCount(w);
    return n;
}

/// A bitset of `rows` positions, all clear.
pub fn empty(a: std.mem.Allocator, rows: u64) error{OutOfMemory}![]u64 {
    const words = try a.alloc(u64, wordsFor(rows));
    @memset(words, 0);
    return words;
}

pub fn wordsFor(rows: u64) usize {
    return @intCast((rows + 63) / 64);
}

pub fn isSet(bits: []const u64, p: u64) bool {
    return bits[@intCast(p / 64)] >> @intCast(p % 64) & 1 == 1;
}

pub fn set(bits: []u64, p: u64) void {
    bits[@intCast(p / 64)] |= @as(u64, 1) << @intCast(p % 64);
}

/// `bits` in Roaring's portable 64-bit format, without run containers.
pub fn serialize(a: std.mem.Allocator, bits: []const u64) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const containers = (bits.len + container_words - 1) / container_words;
    // The 32-bit bitmaps: one per high key with positions.
    var buckets: u64 = 0;
    var last_high: ?usize = null;
    var c: usize = 0;
    while (c < containers) : (c += 1) {
        if (containerCard(bits, c) == 0) continue;
        const high = c / 65536;
        if (last_high != high) buckets += 1;
        last_high = high;
    }
    try putInt(a, &out, u64, buckets);
    var start: usize = 0;
    while (start < containers) {
        const high = start / 65536;
        const end = @min(containers, (high + 1) * 65536);
        var n: u32 = 0;
        for (start..end) |k| if (containerCard(bits, k) > 0) {
            n += 1;
        };
        if (n > 0) {
            try putInt(a, &out, u32, @intCast(high));
            try writeBitmap32(a, &out, bits, start, end, n);
        }
        start = end;
    }
    return out.toOwnedSlice(a);
}

/// The positions in container `c` of `bits`.
fn containerCard(bits: []const u64, c: usize) u32 {
    const lo = c * container_words;
    const hi = @min(bits.len, lo + container_words);
    var n: u32 = 0;
    for (bits[lo..hi]) |w| n += @popCount(w);
    return n;
}

/// The 32-bit portable bitmap of containers `start .. end` (`n` of them
/// not empty).
fn writeBitmap32(a: std.mem.Allocator, out: *std.ArrayList(u8), bits: []const u64, start: usize, end: usize, n: u32) error{OutOfMemory}!void {
    const base = out.items.len;
    try putInt(a, out, u32, cookie_no_runs);
    try putInt(a, out, u32, n);
    for (start..end) |k| {
        const card = containerCard(bits, k);
        if (card == 0) continue;
        try putInt(a, out, u16, @intCast(k % 65536));
        try putInt(a, out, u16, @intCast(card - 1));
    }
    // Offsets from the start of this bitmap.
    var offset: u32 = 8 + 8 * n;
    for (start..end) |k| {
        const card = containerCard(bits, k);
        if (card == 0) continue;
        try putInt(a, out, u32, offset);
        offset += if (card <= array_max) 2 * card else 8 * container_words;
    }
    for (start..end) |k| {
        const card = containerCard(bits, k);
        if (card == 0) continue;
        const lo = k * container_words;
        const hi = @min(bits.len, lo + container_words);
        if (card <= array_max) {
            for (bits[lo..hi], 0..) |w, wi| {
                var word = w;
                while (word != 0) {
                    const bit = @ctz(word);
                    word &= word - 1;
                    try putInt(a, out, u16, @intCast(wi * 64 + bit));
                }
            }
        } else {
            for (0..container_words) |wi| try putInt(a, out, u64, if (lo + wi < hi) bits[lo + wi] else 0);
        }
    }
    std.debug.assert(out.items.len - base == offset);
}

fn putInt(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) error{OutOfMemory}!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(a, &buf);
}

/// Reads a bitmap in Roaring's portable 64-bit format into a bitset of
/// `rows` positions; a position at or beyond `rows` is corrupt.
pub fn deserialize(a: std.mem.Allocator, bytes: []const u8, rows: u64) Error![]u64 {
    const bits = try empty(a, rows);
    var r: Reader = .{ .bytes = bytes };
    const buckets = try r.int(u64);
    var prev_high: ?u32 = null;
    for (0..@intCast(@min(buckets, bytes.len))) |_| {
        const high = try r.int(u32);
        if (prev_high) |p| if (high <= p) return error.Corrupt;
        prev_high = high;
        try readBitmap32(&r, bits, rows, @as(u64, high) << 32);
    }
    if (r.at != bytes.len) return error.Corrupt;
    return bits;
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Corrupt;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

fn readBitmap32(r: *Reader, bits: []u64, rows: u64, base: u64) Error!void {
    const cookie = try r.int(u32);
    var size: u32 = 0;
    var runs: ?[]const u8 = null;
    var offsets = true;
    if (cookie & 0xFFFF == cookie_runs) {
        size = (cookie >> 16) + 1;
        runs = try r.take((size + 7) / 8);
        offsets = size >= offset_threshold;
    } else if (cookie == cookie_no_runs) {
        size = try r.int(u32);
    } else return error.Corrupt;
    if (size > 65536) return error.Corrupt;
    const header = try r.take(4 * @as(usize, size));
    if (offsets) _ = try r.take(4 * @as(usize, size));
    var prev_key: ?u16 = null;
    for (0..size) |i| {
        const key = std.mem.readInt(u16, header[4 * i ..][0..2], .little);
        const card = @as(u32, std.mem.readInt(u16, header[4 * i + 2 ..][0..2], .little)) + 1;
        if (prev_key) |p| if (key <= p) return error.Corrupt;
        prev_key = key;
        const first = base + (@as(u64, key) << 16);
        const is_run = if (runs) |flags| flags[i / 8] >> @intCast(i % 8) & 1 == 1 else false;
        if (is_run) {
            const n = try r.int(u16);
            for (0..n) |_| {
                const start = try r.int(u16);
                const len = @as(u32, try r.int(u16)) + 1;
                if (@as(u32, start) + len > 65536) return error.Corrupt;
                for (0..len) |k| try put(bits, rows, first + start + k);
            }
        } else if (card <= array_max) {
            for (0..card) |_| try put(bits, rows, first + try r.int(u16));
        } else {
            for (0..container_words) |wi| {
                var word = try r.int(u64);
                while (word != 0) {
                    const bit = @ctz(word);
                    word &= word - 1;
                    try put(bits, rows, first + wi * 64 + bit);
                }
            }
        }
    }
}

fn put(bits: []u64, rows: u64, p: u64) Error!void {
    if (p >= rows) return error.Corrupt;
    set(bits, p);
}

/// A `deletion-vector-v1` blob of `bits`: the length of magic and bitmap
/// (4 bytes big-endian), the magic, the bitmap, and a CRC-32 of magic and
/// bitmap (big-endian).
pub fn blob(a: std.mem.Allocator, bits: []const u64) error{OutOfMemory}![]u8 {
    const bitmap = try serialize(a, bits);
    defer a.free(bitmap);
    const out = try a.alloc(u8, 4 + 4 + bitmap.len + 4);
    std.mem.writeInt(u32, out[0..4], @intCast(4 + bitmap.len), .big);
    @memcpy(out[4..8], &dv_magic);
    @memcpy(out[8..][0..bitmap.len], bitmap);
    std.mem.writeInt(u32, out[8 + bitmap.len ..][0..4], std.hash.Crc32.hash(out[4 .. 8 + bitmap.len]), .big);
    return out;
}

/// The positions of a `deletion-vector-v1` blob, as a bitset of `rows`
/// positions.
pub fn readBlob(a: std.mem.Allocator, bytes: []const u8, rows: u64) Error![]u64 {
    if (bytes.len < 12) return error.Corrupt;
    const len = std.mem.readInt(u32, bytes[0..4], .big);
    if (len < 4 or @as(u64, len) + 8 != bytes.len) return error.Corrupt;
    if (!std.mem.eql(u8, bytes[4..8], &dv_magic)) return error.Corrupt;
    const body = bytes[4 .. 4 + len];
    const crc = std.mem.readInt(u32, bytes[4 + len ..][0..4], .big);
    if (std.hash.Crc32.hash(body) != crc) return error.Corrupt;
    return deserialize(a, body[4..], rows);
}

/// A deletion vector to write: the data file it belongs to (its location,
/// as manifests name it) and the positions.
pub const Vector = struct { referenced: []const u8, bits: []const u64 };

/// Where a blob is in its Puffin file, and how many positions it holds.
pub const Placed = struct { offset: i64, size: i64, cardinality: i64 };

/// A Puffin file of one blob per vector (in `a`), and where each is.
pub const Puffin = struct { bytes: []const u8, placed: []const Placed };

pub fn puffin(a: std.mem.Allocator, vectors: []const Vector) error{OutOfMemory}!Puffin {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, puffin_magic);
    const placed = try a.alloc(Placed, vectors.len);
    var blobs: std.json.Array = .init(a);
    for (vectors, placed) |v, *p| {
        const b = try blob(a, v.bits);
        const card = cardinality(v.bits);
        p.* = .{ .offset = @intCast(out.items.len), .size = @intCast(b.len), .cardinality = @intCast(card) };
        try out.appendSlice(a, b);
        var meta: std.json.ObjectMap = .empty;
        try meta.put(a, "type", .{ .string = "deletion-vector-v1" });
        var fields: std.json.Array = .init(a);
        try fields.append(.{ .integer = position_field });
        try meta.put(a, "fields", .{ .array = fields });
        try meta.put(a, "snapshot-id", .{ .integer = -1 });
        try meta.put(a, "sequence-number", .{ .integer = -1 });
        try meta.put(a, "offset", .{ .integer = p.offset });
        try meta.put(a, "length", .{ .integer = p.size });
        var props: std.json.ObjectMap = .empty;
        try props.put(a, "referenced-data-file", .{ .string = v.referenced });
        try props.put(a, "cardinality", .{ .string = try std.fmt.allocPrint(a, "{d}", .{card}) });
        try meta.put(a, "properties", .{ .object = props });
        try blobs.append(.{ .object = meta });
    }
    var footer: std.json.ObjectMap = .empty;
    try footer.put(a, "blobs", .{ .array = blobs });
    var props: std.json.ObjectMap = .empty;
    try props.put(a, "created-by", .{ .string = "scratchdb" });
    try footer.put(a, "properties", .{ .object = props });
    const payload = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = footer }, .{});
    try out.appendSlice(a, puffin_magic);
    try out.appendSlice(a, payload);
    try putInt(a, &out, u32, @intCast(payload.len));
    try out.appendSlice(a, &[4]u8{ 0, 0, 0, 0 });
    try out.appendSlice(a, puffin_magic);
    return .{ .bytes = out.items, .placed = placed };
}

/// The footer payload of a Puffin file (JSON), checked by its magics.
pub fn puffinFooter(bytes: []const u8) Error![]const u8 {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..4], puffin_magic) or !std.mem.eql(u8, bytes[bytes.len - 4 ..], puffin_magic)) return error.Corrupt;
    const len = std.mem.readInt(u32, bytes[bytes.len - 12 ..][0..4], .little);
    if (@as(u64, len) + 4 + 12 + 4 > bytes.len) return error.Corrupt;
    const start = bytes.len - 12 - len;
    if (!std.mem.eql(u8, bytes[start - 4 .. start], puffin_magic)) return error.Corrupt;
    return bytes[start .. bytes.len - 12];
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

test "Roaring bitmaps round-trip: array and bitmap containers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n: u64 = 300_000;
    const bits = try empty(a, n);
    // An array container (container 0), a bitmap container (container 1,
    // 5,000 positions), nothing in container 2, one position in 3+.
    for ([_]u64{ 0, 7, 65_535 }) |p| set(bits, p);
    var p: u64 = 65_536;
    while (p < 65_536 + 10_000) : (p += 2) set(bits, p);
    set(bits, 299_999);
    const bytes = try serialize(a, bits);
    const back = try deserialize(a, bytes, n);
    try testing.expectEqualSlices(u64, bits, back);
    try testing.expectEqual(@as(u64, 3 + 5_000 + 1), cardinality(back));
    // A position beyond the rows is corrupt.
    try testing.expectError(error.Corrupt, deserialize(a, bytes, 299_999));
    // An empty set.
    const none = try empty(a, 10);
    try testing.expectEqualSlices(u64, none, try deserialize(a, try serialize(a, none), 10));
}

test "a bitmap with run containers and a second high key reads back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    // One 32-bit bitmap (high key 0) with run containers: container 0 a
    // run 3..5 and container 1 an array {1}.
    try putInt(a, &b, u64, 1);
    try putInt(a, &b, u32, 0);
    try putInt(a, &b, u32, cookie_runs | (1 << 16)); // two containers
    try b.append(a, 0b01); // container 0 is a run container
    try putInt(a, &b, u16, 0);
    try putInt(a, &b, u16, 2); // cardinality 3
    try putInt(a, &b, u16, 1);
    try putInt(a, &b, u16, 0); // cardinality 1
    // Fewer than four containers: no offsets.
    try putInt(a, &b, u16, 1); // one run
    try putInt(a, &b, u16, 3);
    try putInt(a, &b, u16, 2); // 3, 4, 5
    try putInt(a, &b, u16, 1); // the array: 65,536 + 1
    const bits = try deserialize(a, b.items, 70_000);
    try testing.expectEqual(@as(u64, 4), cardinality(bits));
    for ([_]u64{ 3, 4, 5, 65_537 }) |q| try testing.expect(isSet(bits, q));
    // A position under high key 1 needs that many rows.
    var far: std.ArrayList(u8) = .empty;
    try putInt(a, &far, u64, 1);
    try putInt(a, &far, u32, 1);
    try putInt(a, &far, u32, cookie_no_runs);
    try putInt(a, &far, u32, 1);
    try putInt(a, &far, u16, 0);
    try putInt(a, &far, u16, 0);
    try putInt(a, &far, u32, 16);
    try putInt(a, &far, u16, 9);
    try testing.expectError(error.Corrupt, deserialize(a, far.items, 70_000));
}

test "deletion vector blobs check length, magic and CRC" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bits = try empty(a, 100);
    set(bits, 3);
    set(bits, 99);
    const b = try blob(a, bits);
    try testing.expectEqualSlices(u64, bits, try readBlob(a, b, 100));
    const bad = try a.dupe(u8, b);
    bad[bad.len - 1] ^= 1;
    try testing.expectError(error.Corrupt, readBlob(a, bad, 100));
    const bad_magic = try a.dupe(u8, b);
    bad_magic[5] ^= 1;
    try testing.expectError(error.Corrupt, readBlob(a, bad_magic, 100));
    try testing.expectError(error.Corrupt, readBlob(a, b[0 .. b.len - 1], 100));
}

test "a Puffin file of two blobs reads back by offset and size" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const one = try empty(a, 10);
    set(one, 1);
    const two = try empty(a, 5000);
    for (0..4100) |p| set(two, p);
    const f = try puffin(a, &.{ .{ .referenced = "/t/data/a.parquet", .bits = one }, .{ .referenced = "/t/data/b.parquet", .bits = two } });
    try testing.expectEqual(@as(i64, 4), f.placed[0].offset);
    try testing.expectEqual(@as(i64, 4100), f.placed[1].cardinality);
    for (f.placed, [_][]const u64{ one, two }, [_]u64{ 10, 5000 }) |p, want, rows| {
        const got = try readBlob(a, f.bytes[@intCast(p.offset)..][0..@intCast(p.size)], rows);
        try testing.expectEqualSlices(u64, want, got);
    }
    const footer = try std.json.parseFromSliceLeaky(std.json.Value, a, try puffinFooter(f.bytes), .{});
    const blobs = footer.object.get("blobs").?.array.items;
    try testing.expectEqualStrings("deletion-vector-v1", blobs[1].object.get("type").?.string);
    try testing.expectEqualStrings("/t/data/b.parquet", blobs[1].object.get("properties").?.object.get("referenced-data-file").?.string);
    try testing.expectEqualStrings("4100", blobs[1].object.get("properties").?.object.get("cardinality").?.string);
}
