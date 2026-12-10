//! The `RLE`/bit-packed hybrid encoding Parquet uses for definition and
//! repetition levels (and, from step 2.2, dictionary indices): a sequence of
//! runs, each either one value repeated (RLE) or groups of 8 values packed
//! LSB first. Bit widths 0 to 32. Input is untrusted: running out of input
//! is `error.Invalid`.
const std = @import("std");

pub const Error = error{Invalid};

pub const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,
    bit_width: u6,
    /// Values left in the current run.
    left: u32 = 0,
    /// The current run: repeated value, or packed values starting at
    /// `packed_start` (bit offset `packed_bit`).
    rle: bool = true,
    value: u32 = 0,
    packed_start: usize = 0,
    packed_bit: usize = 0,
    /// The current group of 8 packed values, unpacked at once; `group_pos`
    /// is the next one to return (8: none left).
    group: [8]u32 = undefined,
    group_pos: u8 = 8,

    pub fn init(bytes: []const u8, bit_width: u6) Error!Decoder {
        if (bit_width > 32) return error.Invalid;
        return .{ .bytes = bytes, .bit_width = bit_width };
    }

    fn varint(d: *Decoder) Error!u32 {
        var result: u64 = 0;
        for (0..5) |i| {
            if (d.pos >= d.bytes.len) return error.Invalid;
            const b = d.bytes[d.pos];
            d.pos += 1;
            result |= @as(u64, b & 0x7f) << @intCast(i * 7);
            if (b & 0x80 == 0) return std.math.cast(u32, result) orelse error.Invalid;
        }
        return error.Invalid;
    }

    fn nextRun(d: *Decoder) Error!void {
        while (d.left == 0) {
            const h = try d.varint();
            if (h & 1 == 0) {
                d.rle = true;
                d.left = h >> 1;
                const n = (@as(usize, d.bit_width) + 7) / 8;
                if (d.bytes.len - d.pos < n) return error.Invalid;
                var v: u32 = 0;
                for (0..n) |i| v |= @as(u32, d.bytes[d.pos + i]) << @intCast(i * 8);
                d.pos += n;
                if (d.bit_width < 32 and v >> @intCast(d.bit_width) != 0) return error.Invalid;
                d.value = v;
            } else {
                const groups: usize = h >> 1;
                const size = groups * d.bit_width;
                if (d.bytes.len - d.pos < size) return error.Invalid;
                d.rle = false;
                d.left = std.math.cast(u32, groups * 8) orelse return error.Invalid;
                d.packed_start = d.pos;
                d.packed_bit = 0;
                d.group_pos = 8;
                d.pos += size;
            }
        }
    }

    /// The next value.
    pub fn next(d: *Decoder) Error!u32 {
        if (d.left == 0) try d.nextRun();
        d.left -= 1;
        if (d.rle) return d.value;
        const w = d.bit_width;
        if (w == 0) return 0;
        if (d.group_pos == 8) d.unpackGroup();
        d.group_pos += 1;
        return d.group[d.group_pos - 1];
    }

    /// Unpacks the 8 values of `w` bits at bit `packed_bit` (a group
    /// boundary: `w` whole bytes, checked by `nextRun`).
    fn unpackGroup(d: *Decoder) void {
        const w = d.bit_width;
        const start = d.packed_start + d.packed_bit / 8;
        d.packed_bit += @as(usize, w) * 8;
        const mask = (@as(u64, 1) << w) - 1;
        if (d.bytes.len - start >= @as(usize, w) + 8) {
            // Each value lies within 8 bytes read from its first byte.
            inline for (0..8) |k| {
                const bit = k * @as(usize, w);
                const window = std.mem.readInt(u64, d.bytes[start + bit / 8 ..][0..8], .little);
                d.group[k] = @intCast((window >> @intCast(bit % 8)) & mask);
            }
        } else {
            for (0..8) |k| {
                const bit = k * @as(usize, w);
                var window: u64 = 0;
                const first = start + bit / 8;
                const end = start + (bit + w + 7) / 8;
                for (first..end, 0..) |i, n| window |= @as(u64, d.bytes[i]) << @intCast(n * 8);
                d.group[k] = @intCast((window >> @intCast(bit % 8)) & mask);
            }
        }
        d.group_pos = 0;
    }
};

// Tests

const testing = std.testing;

fn expectValues(bytes: []const u8, width: u6, expected: []const u32) !void {
    var d: Decoder = try .init(bytes, width);
    for (expected) |e| try testing.expectEqual(e, try d.next());
}

test "RLE runs" {
    // 3 x 1, then 2 x 0 (bit width 1)
    try expectValues(&.{ 0x06, 0x01, 0x04, 0x00 }, 1, &.{ 1, 1, 1, 0, 0 });
    // bit width 12: value 0x0abc in two bytes
    try expectValues(&.{ 0x04, 0xbc, 0x0a }, 12, &.{ 0xabc, 0xabc });
    // bit width 0: no value bytes
    try expectValues(&.{0x0a}, 0, &.{ 0, 0, 0, 0, 0 });
}

test "bit-packed runs and mixed runs" {
    // One group of 8 values with width 3: 0..7 packed LSB first.
    // bits: 000 100 010 110 001 101 011 111 -> bytes 0x88 0xc6 0xfa
    try expectValues(&.{ 0x03, 0x88, 0xc6, 0xfa }, 3, &.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    // Bit-packed group (width 1: 1,0,1,1,0,0,0,0) then an RLE run of 2 x 1.
    try expectValues(&.{ 0x03, 0x0d, 0x04, 0x01 }, 1, &.{ 1, 0, 1, 1, 0, 0, 0, 0, 1, 1 });
    // Width 32 bit-packed.
    var wide: [1 + 32]u8 = undefined;
    wide[0] = 0x03;
    for (0..8) |i| std.mem.writeInt(u32, wide[1 + i * 4 ..][0..4], @intCast(0xfffffff0 + i), .little);
    try expectValues(&wide, 32, &.{ 0xfffffff0, 0xfffffff1, 0xfffffff2, 0xfffffff3, 0xfffffff4, 0xfffffff5, 0xfffffff6, 0xfffffff7 });
}

test "truncated and invalid input" {
    var d: Decoder = try .init(&.{ 0x02, 0x01 }, 1);
    _ = try d.next();
    try testing.expectError(error.Invalid, d.next());
    var short: Decoder = try .init(&.{ 0x05, 0x88 }, 3); // 2 groups need 6 bytes
    try testing.expectError(error.Invalid, short.next());
    var big: Decoder = try .init(&.{ 0x02, 0x02 }, 1); // value 2 does not fit 1 bit
    try testing.expectError(error.Invalid, big.next());
    try testing.expectError(error.Invalid, Decoder.init(&.{}, 33));
    var zeros: Decoder = try .init(&.{ 0x00, 0x00, 0x00 }, 1); // empty runs, then nothing
    try testing.expectError(error.Invalid, zeros.next());
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len == 0) return;
    var d = try Decoder.init(input[1..], @intCast(input[0] % 33));
    for (0..4096) |_| {
        const v = d.next() catch return;
        if (d.bit_width < 32) try testing.expect(v >> @intCast(d.bit_width) == 0);
    }
}

test "fuzz: decoding arbitrary levels never panics" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        &.{ 1, 0x06, 0x01, 0x04, 0x00 },
        &.{ 3, 0x03, 0x88, 0xc6, 0xfa },
        &.{ 12, 0x04, 0xbc, 0x0a },
    } });
}
