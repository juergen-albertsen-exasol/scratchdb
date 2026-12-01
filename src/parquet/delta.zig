//! Delta encodings (design D5 of zig-parquet-encodings).
//!
//! `DELTA_BINARY_PACKED`: a header (block size, miniblocks per block, value
//! count, zigzag first value), then blocks of a zigzag minimum delta, one
//! bit width per miniblock and the miniblocks' deltas bit-packed LSB first.
//! Arithmetic wraps in 64 bits; callers truncate to the column's width.
//! `DELTA_LENGTH_BYTE_ARRAY` is a run of lengths followed by the bytes;
//! `DELTA_BYTE_ARRAY` a run of prefix lengths followed by the suffixes as
//! `DELTA_LENGTH_BYTE_ARRAY`. Input is untrusted: anything that does not
//! fit is `error.Invalid`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{Invalid};

/// Streams the values of one `DELTA_BINARY_PACKED` run.
pub const BinaryDecoder = struct {
    bytes: []const u8,
    pos: usize,
    miniblocks: u32,
    per_miniblock: u32,
    /// Values not yet returned.
    left: u64,
    last: u64,
    first_done: bool = false,
    min_delta: u64 = 0,
    /// The current block's bit widths (in `bytes`) and the miniblock read.
    widths: []const u8 = &.{},
    miniblock: u32 = 0,
    /// Values left in the current miniblock, its start and bit offset.
    mini_left: u32 = 0,
    mini_start: usize = 0,
    mini_bit: usize = 0,
    width: u7 = 0,
    /// Where the run ends: after the header, then after each miniblock
    /// that holds values (including its padding).
    end_pos: usize,

    /// Reads the header. Blocks hold at most 2^20 values (writers use 128
    /// to 1,024), so counts stay small.
    pub fn init(bytes: []const u8) Error!BinaryDecoder {
        var pos: usize = 0;
        const block_size = try uvarint(bytes, &pos);
        const miniblocks = try uvarint(bytes, &pos);
        const total = try uvarint(bytes, &pos);
        const first = try uvarint(bytes, &pos);
        if (block_size == 0 or block_size % 128 != 0 or block_size > 1 << 20) return error.Invalid;
        if (miniblocks == 0 or block_size % miniblocks != 0 or (block_size / miniblocks) % 32 != 0) return error.Invalid;
        return .{
            .bytes = bytes,
            .pos = pos,
            .miniblocks = @intCast(miniblocks),
            .per_miniblock = @intCast(block_size / miniblocks),
            .left = total,
            .last = unzigzag(first),
            .end_pos = pos,
        };
    }

    /// The number of values the header declares.
    pub fn count(d: *const BinaryDecoder) u64 {
        return d.left + @intFromBool(d.first_done);
    }

    /// The next value; `error.Invalid` beyond the declared count.
    pub fn next(d: *BinaryDecoder) Error!u64 {
        if (d.left == 0) return error.Invalid;
        d.left -= 1;
        if (!d.first_done) {
            d.first_done = true;
            return d.last;
        }
        if (d.mini_left == 0) try d.nextMiniblock();
        d.mini_left -= 1;
        const delta = try d.unpack();
        d.last = d.last +% d.min_delta +% delta;
        return d.last;
    }

    fn nextMiniblock(d: *BinaryDecoder) Error!void {
        if (d.miniblock == d.widths.len) {
            // A new block: minimum delta and bit widths.
            d.min_delta = unzigzag(try uvarint(d.bytes, &d.pos));
            if (d.bytes.len - d.pos < d.miniblocks) return error.Invalid;
            d.widths = d.bytes[d.pos..][0..d.miniblocks];
            d.pos += d.miniblocks;
            d.miniblock = 0;
        }
        const width = d.widths[d.miniblock];
        if (width > 64) return error.Invalid;
        d.miniblock += 1;
        d.width = @intCast(width);
        d.mini_left = d.per_miniblock;
        d.mini_start = d.pos;
        d.mini_bit = 0;
        // Miniblocks are padded to their full size; only bytes that hold
        // values are required to be present (checked as they are read).
        const size = @as(usize, d.per_miniblock) * width / 8;
        d.pos = d.mini_start + @min(size, d.bytes.len - d.mini_start);
        d.end_pos = d.pos;
    }

    fn unpack(d: *BinaryDecoder) Error!u64 {
        const w = d.width;
        if (w == 0) return 0;
        const bit = d.mini_bit;
        d.mini_bit += w;
        const first = d.mini_start + bit / 8;
        const stop = d.mini_start + (d.mini_bit + 7) / 8;
        if (stop > d.bytes.len) return error.Invalid;
        // At most 9 bytes: 64 bits starting at any bit offset.
        var window: u128 = 0;
        for (first..stop, 0..) |i, k| window |= @as(u128, d.bytes[i]) << @intCast(k * 8);
        const shifted = window >> @intCast(bit % 8);
        return @truncate(if (w == 64) shifted else shifted & ((@as(u128, 1) << w) - 1));
    }

    /// Where the run ends, once every value has been read.
    pub fn end(d: *const BinaryDecoder) usize {
        return d.end_pos;
    }
};

fn uvarint(bytes: []const u8, pos: *usize) Error!u64 {
    var result: u64 = 0;
    for (0..10) |i| {
        if (pos.* >= bytes.len) return error.Invalid;
        const b = bytes[pos.*];
        pos.* += 1;
        if (i == 9 and b > 1) return error.Invalid;
        result |= @as(u64, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) return result;
    }
    return error.Invalid;
}

fn unzigzag(v: u64) u64 {
    return (v >> 1) ^ (0 -% (v & 1));
}

/// A length from a `DELTA_BINARY_PACKED` run: a non-negative 32-bit value.
fn nextLength(d: *BinaryDecoder) Error!u32 {
    const v: i32 = @bitCast(@as(u32, @truncate(try d.next())));
    return std.math.cast(u32, v) orelse error.Invalid;
}

/// `DELTA_LENGTH_BYTE_ARRAY`: lengths, then the bytes back to back. `init`
/// reads the lengths once to find where the bytes start and to check them;
/// `next` reads them again, so nothing is allocated per page.
pub const LengthDecoder = struct {
    lengths: BinaryDecoder,
    bytes: []const u8,
    pos: usize = 0,
    /// The number of values.
    count: u64,

    /// At most `max` values.
    pub fn init(bytes: []const u8, max: u64) Error!LengthDecoder {
        const lengths: BinaryDecoder = try .init(bytes);
        if (lengths.count() > max) return error.Invalid;
        var check = lengths;
        var total: usize = 0;
        for (0..@intCast(lengths.count())) |_| total = std.math.add(usize, total, try nextLength(&check)) catch return error.Invalid;
        const rest = bytes[check.end()..];
        if (total > rest.len) return error.Invalid;
        return .{ .lengths = lengths, .bytes = rest, .count = lengths.count() };
    }

    /// The next value, pointing into the page.
    pub fn next(d: *LengthDecoder) Error![]const u8 {
        const len = try nextLength(&d.lengths);
        if (len > d.bytes.len - d.pos) return error.Invalid;
        const v = d.bytes[d.pos..][0..len];
        d.pos += len;
        return v;
    }
};

/// `DELTA_BYTE_ARRAY`: prefix lengths, then suffixes as
/// `DELTA_LENGTH_BYTE_ARRAY`; value k is the first `prefix[k]` bytes of
/// value k-1 followed by suffix k. The current value is rebuilt in a buffer
/// of the decoder; a value is never longer than the sum of the suffixes, so
/// the buffer never grows beyond the page.
pub const PrefixDecoder = struct {
    prefixes: BinaryDecoder,
    suffixes: LengthDecoder,
    value: std.ArrayList(u8) = .empty,

    /// At most `max` values; checks every prefix length first.
    pub fn init(bytes: []const u8, max: u64) Error!PrefixDecoder {
        const prefixes: BinaryDecoder = try .init(bytes);
        if (prefixes.count() > max) return error.Invalid;
        var skip = prefixes;
        for (0..@intCast(prefixes.count())) |_| _ = try nextLength(&skip);
        const suffixes: LengthDecoder = try .init(bytes[skip.end()..], max);
        if (suffixes.count != prefixes.count()) return error.Invalid;
        var p = prefixes;
        var s = suffixes.lengths;
        var prev: u64 = 0;
        for (0..@intCast(prefixes.count())) |_| {
            const prefix = try nextLength(&p);
            if (prefix > prev) return error.Invalid;
            prev = prefix + @as(u64, try nextLength(&s));
        }
        return .{ .prefixes = prefixes, .suffixes = suffixes };
    }

    pub fn deinit(d: *PrefixDecoder, gpa: Allocator) void {
        d.value.deinit(gpa);
    }

    /// The next value; valid until the next call.
    pub fn next(d: *PrefixDecoder, gpa: Allocator) (Error || error{OutOfMemory})![]const u8 {
        const prefix = try nextLength(&d.prefixes);
        if (prefix > d.value.items.len) return error.Invalid;
        const suffix = try d.suffixes.next();
        d.value.shrinkRetainingCapacity(prefix);
        try d.value.appendSlice(gpa, suffix);
        return d.value.items;
    }
};

// Tests

const testing = std.testing;

/// Encodes `values` with block size 128 and 4 miniblocks of 32, using the
/// given bit width for every miniblock.
fn encode(buf: []u8, values: []const i64, width: u7) []u8 {
    var w: std.Io.Writer = .fixed(buf);
    const put = struct {
        fn varint(wr: *std.Io.Writer, v: u64) void {
            var x = v;
            while (x >= 0x80) : (x >>= 7) wr.writeByte(@as(u8, @truncate(x)) | 0x80) catch unreachable; // test helper
            wr.writeByte(@truncate(x)) catch unreachable; // test helper
        }
        fn zigzag(v: i64) u64 {
            return @bitCast((v << 1) ^ (v >> 63));
        }
    };
    put.varint(&w, 128);
    put.varint(&w, 4);
    put.varint(&w, values.len);
    put.varint(&w, if (values.len > 0) put.zigzag(values[0]) else 0);
    var i: usize = 1;
    while (i < values.len) {
        const n = @min(128, values.len - i);
        var min: i64 = std.math.maxInt(i64);
        for (i..i + n) |k| min = @min(min, values[k] -% values[k - 1]);
        put.varint(&w, put.zigzag(min));
        for (0..4) |_| w.writeByte(width) catch unreachable; // test helper
        // Every miniblock that holds values, padded to 32 values.
        const minis = (n + 31) / 32;
        var bits: u256 = 0;
        var nbits: u16 = 0;
        for (0..minis * 32) |k| {
            const delta: u64 = if (k < n) @bitCast(values[i + k] -% values[i + k - 1] -% min) else 0;
            bits |= @as(u256, delta) << @intCast(nbits);
            nbits += width;
            while (nbits >= 8) {
                w.writeByte(@truncate(bits)) catch unreachable; // test helper
                bits >>= 8;
                nbits -= 8;
            }
        }
        i += n;
    }
    return w.buffered();
}

fn expectDecoded(bytes: []const u8, expected: []const i64) !void {
    var d: BinaryDecoder = try .init(bytes);
    try testing.expectEqual(expected.len, d.count());
    for (expected) |e| try testing.expectEqual(e, @as(i64, @bitCast(try d.next())));
    try testing.expectError(error.Invalid, d.next());
    try testing.expectEqual(bytes.len, d.end());
}

test "delta binary packed: widths 0, small and 64, wrapping, partial miniblocks" {
    var buf: [4096]u8 = undefined;
    // Width 0: a constant step.
    var steps: [200]i64 = undefined;
    for (&steps, 0..) |*v, i| v.* = 5 + 3 * @as(i64, @intCast(i));
    try expectDecoded(encode(&buf, &steps, 0), &steps);
    // Width 5, last miniblock partly filled (70 values: 69 deltas).
    var small: [70]i64 = undefined;
    for (&small, 0..) |*v, i| v.* = @intCast((i * 7919) % 31);
    try expectDecoded(encode(&buf, &small, 5), &small);
    // Width 64: extremes.
    const extremes = [_]i64{ 0, std.math.minInt(i64), std.math.maxInt(i64), -1, 1, std.math.minInt(i64) };
    try expectDecoded(encode(&buf, &extremes, 64), &extremes);
    // One value, no blocks; no values.
    try expectDecoded(encode(&buf, &.{42}, 3), &.{42});
    try expectDecoded(encode(&buf, &.{}, 3), &.{});
}

test "delta binary packed: INT32 wraps from -2^31 to 2^31-1" {
    // First value -2^31, then two deltas of -1 (minimum delta -1, width 0):
    // in 32 bits the run goes -2^31, 2^31-1, 2^31-2.
    const bytes = [_]u8{ 0x80, 0x01, 0x04, 0x03, 0xff, 0xff, 0xff, 0xff, 0x0f, 0x01, 0, 0, 0, 0 };
    var d: BinaryDecoder = try .init(&bytes);
    var got: [3]i32 = undefined;
    for (&got) |*g| g.* = @bitCast(@as(u32, @truncate(try d.next())));
    try testing.expectEqualSlices(i32, &.{ -2147483648, 2147483647, 2147483646 }, &got);
}

test "delta binary packed: invalid headers and truncated blocks" {
    try testing.expectError(error.Invalid, BinaryDecoder.init(&.{}));
    try testing.expectError(error.Invalid, BinaryDecoder.init(&.{ 0x40, 0x04, 0x01, 0x00 })); // block 64
    try testing.expectError(error.Invalid, BinaryDecoder.init(&.{ 0x80, 0x01, 0x03, 0x01, 0x00 })); // 128/3
    try testing.expectError(error.Invalid, BinaryDecoder.init(&.{ 0x80, 0x01, 0x08, 0x01, 0x00 })); // 16 per miniblock
    // Width 65.
    var d: BinaryDecoder = try .init(&.{ 0x80, 0x01, 0x04, 0x02, 0x00, 0x00, 65, 0, 0, 0 });
    _ = try d.next();
    try testing.expectError(error.Invalid, d.next());
    // Width 8, but no bytes for the deltas.
    var t: BinaryDecoder = try .init(&.{ 0x80, 0x01, 0x04, 0x02, 0x00, 0x00, 8, 0, 0, 0 });
    _ = try t.next();
    try testing.expectError(error.Invalid, t.next());
}

test "delta length and delta byte arrays" {
    // Lengths [2, 1] (first 2, delta -1, width 0), then "abc".
    const lengths = "\x80\x01\x04\x02\x04\x01\x00\x00\x00\x00";
    var l: LengthDecoder = try .init(lengths ++ "abc", 2);
    try testing.expectEqualStrings("ab", try l.next());
    try testing.expectEqualStrings("c", try l.next());
    try testing.expectError(error.Invalid, l.next());
    // More values than the page holds, too few bytes, a negative length.
    try testing.expectError(error.Invalid, LengthDecoder.init(lengths ++ "abc", 1));
    try testing.expectError(error.Invalid, LengthDecoder.init(lengths ++ "ab", 2));
    try testing.expectError(error.Invalid, LengthDecoder.init("\x80\x01\x04\x01\x01", 1));

    // Prefixes [0, 2], suffixes "ab", "c": "ab", "abc".
    const prefixes = "\x80\x01\x04\x02\x00\x04\x00\x00\x00\x00";
    var p: PrefixDecoder = try .init(prefixes ++ lengths ++ "abc", 2);
    defer p.deinit(testing.allocator);
    try testing.expectEqualStrings("ab", try p.next(testing.allocator));
    try testing.expectEqualStrings("abc", try p.next(testing.allocator));
    // A prefix longer than the previous value; a first prefix above 0;
    // different numbers of prefixes and suffixes.
    try testing.expectError(error.Invalid, PrefixDecoder.init("\x80\x01\x04\x02\x00\x06\x00\x00\x00\x00" ++ lengths ++ "abc", 2));
    try testing.expectError(error.Invalid, PrefixDecoder.init("\x80\x01\x04\x02\x02\x00\x00\x00\x00\x00" ++ lengths ++ "abc", 2));
    try testing.expectError(error.Invalid, PrefixDecoder.init("\x80\x01\x04\x01\x00" ++ lengths ++ "abc", 2));
}

fn fuzzBinary(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var d = BinaryDecoder.init(input) catch return;
    for (0..8192) |_| _ = d.next() catch break;
    try testing.expect(d.end() <= input.len);
}

fn fuzzByteArrays(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len == 0) return;
    if (input[0] & 1 == 0) {
        var l = LengthDecoder.init(input[1..], 4096) catch return;
        for (0..@intCast(l.count)) |_| _ = try l.next();
    } else {
        var p = PrefixDecoder.init(input[1..], 4096) catch return;
        defer p.deinit(testing.allocator);
        for (0..@intCast(p.prefixes.count())) |_| {
            const v = try p.next(testing.allocator);
            try testing.expect(v.len <= input.len);
        }
    }
}

test "fuzz: decoding arbitrary delta runs never panics" {
    var buf: [4096]u8 = undefined;
    var values: [300]i64 = undefined;
    for (&values, 0..) |*v, i| v.* = @intCast((i * 7919) % 1000);
    try testing.fuzz({}, fuzzBinary, .{ .corpus = &.{
        encode(&buf, &values, 10),
        "\x80\x01\x04\x03\xff\xff\xff\xff\x0f\x01\x00\x00\x00\x00",
    } });
}

test "fuzz: decoding arbitrary delta byte arrays never panics" {
    // Valid inputs of the tests above (byte 0 picks the decoder).
    try testing.fuzz({}, fuzzByteArrays, .{ .corpus = &.{
        "\x00\x80\x01\x04\x02\x04\x01\x00\x00\x00\x00abc",
        "\x01\x80\x01\x04\x02\x00\x04\x00\x00\x00\x00\x80\x01\x04\x02\x04\x01\x00\x00\x00\x00abc",
    } });
}
