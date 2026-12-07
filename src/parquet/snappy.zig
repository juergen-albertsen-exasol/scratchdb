//! Snappy decompression of raw blocks, the format Parquet's `SNAPPY` codec
//! uses (no framing; design D9): a varint with the uncompressed length, then
//! literals and back-references. Every element is checked against input
//! and output, so hostile input fails with `error.Invalid`. `encode`
//! compresses (design D7 of copy-to): blocks of 64 KiB, matches found
//! through a hash table of 4-byte sequences.
const std = @import("std");

pub const Error = error{Invalid};

/// The uncompressed length the block declares.
pub fn decodedLen(src: []const u8) Error!usize {
    return (try header(src)).len;
}

const Header = struct { len: usize, size: usize };

fn header(src: []const u8) Error!Header {
    var result: u64 = 0;
    for (0..5) |i| {
        if (i >= src.len) return error.Invalid;
        const b = src[i];
        result |= @as(u64, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) {
            if (result > std.math.maxInt(u32)) return error.Invalid;
            return .{ .len = @intCast(result), .size = i + 1 };
        }
    }
    return error.Invalid;
}

/// Decompresses `src` into `dst`, whose length must equal the declared
/// uncompressed length.
pub fn decode(dst: []u8, src: []const u8) Error!void {
    const h = try header(src);
    if (h.len != dst.len) return error.Invalid;
    var in: usize = h.size;
    var out: usize = 0;
    while (in < src.len) {
        const tag = src[in];
        in += 1;
        switch (@as(u2, @truncate(tag))) {
            0 => { // literal
                var len: usize = tag >> 2;
                if (len >= 60) {
                    const n = len - 59; // 1..4 length bytes
                    if (src.len - in < n) return error.Invalid;
                    len = std.mem.readVarInt(u32, src[in..][0..n], .little);
                    in += n;
                }
                len += 1;
                if (src.len - in < len or dst.len - out < len) return error.Invalid;
                @memcpy(dst[out..][0..len], src[in..][0..len]);
                in += len;
                out += len;
            },
            1 => { // copy, 1-byte offset
                if (src.len - in < 1) return error.Invalid;
                const len: usize = ((tag >> 2) & 7) + 4;
                const offset: usize = (@as(usize, tag >> 5) << 8) | src[in];
                in += 1;
                try copy(dst, &out, offset, len);
            },
            2 => { // copy, 2-byte offset
                if (src.len - in < 2) return error.Invalid;
                const offset: usize = std.mem.readInt(u16, src[in..][0..2], .little);
                in += 2;
                try copy(dst, &out, offset, @as(usize, tag >> 2) + 1);
            },
            3 => { // copy, 4-byte offset
                if (src.len - in < 4) return error.Invalid;
                const offset: usize = std.mem.readInt(u32, src[in..][0..4], .little);
                in += 4;
                try copy(dst, &out, offset, @as(usize, tag >> 2) + 1);
            },
        }
    }
    if (out != dst.len) return error.Invalid;
}

/// Copies `len` bytes from `offset` bytes back; overlapping copies repeat
/// the pattern, so they go forward byte by byte.
fn copy(dst: []u8, out: *usize, offset: usize, len: usize) Error!void {
    const o = out.*;
    if (offset == 0 or offset > o or dst.len - o < len) return error.Invalid;
    const from = o - offset;
    if (offset >= len) {
        @memcpy(dst[o..][0..len], dst[from..][0..len]);
    } else {
        for (0..len) |i| dst[o + i] = dst[from + i];
    }
    out.* = o + len;
}

/// The most bytes `encode` writes for `n` input bytes.
pub fn maxEncodedLen(n: usize) usize {
    return 32 + n + n / 6;
}

const block_size = 1 << 16;
const hash_bits = 14;

fn hash4(bytes: []const u8) u32 {
    const v = std.mem.readInt(u32, bytes[0..4], .little);
    return (v *% 0x1e35a7bd) >> (32 - hash_bits);
}

/// Compresses `src` into `dst`, which holds at least
/// `maxEncodedLen(src.len)` bytes; returns the compressed length. `src`
/// is at most 4 GiB - 1 (the length header is a 32-bit varint).
pub fn encode(dst: []u8, src: []const u8) usize {
    std.debug.assert(dst.len >= maxEncodedLen(src.len) and src.len <= std.math.maxInt(u32));
    var out: usize = 0;
    var v: u64 = src.len;
    while (v >= 0x80) : (v >>= 7) {
        dst[out] = @as(u8, @truncate(v)) | 0x80;
        out += 1;
    }
    dst[out] = @truncate(v);
    out += 1;
    var table: [1 << hash_bits]u16 = undefined;
    var start: usize = 0;
    while (start < src.len) : (start += block_size) {
        const block = src[start..@min(src.len, start + block_size)];
        @memset(&table, 0);
        out += encodeBlock(dst[out..], block, &table);
    }
    return out;
}

/// One block of at most 64 KiB: offsets fit 16 bits. The table holds
/// positions + 1 (0: empty).
fn encodeBlock(dst: []u8, src: []const u8, table: *[1 << hash_bits]u16) usize {
    var out: usize = 0;
    var literal_start: usize = 0;
    var i: usize = 0;
    // A match needs 4 bytes to hash.
    while (src.len >= 4 and i <= src.len - 4) {
        const h = hash4(src[i..]);
        const candidate = table[h];
        table[h] = @intCast(i + 1);
        if (candidate != 0) {
            const c: usize = candidate - 1;
            if (std.mem.eql(u8, src[c..][0..4], src[i..][0..4])) {
                var len: usize = 4;
                while (i + len < src.len and src[c + len] == src[i + len]) len += 1;
                out += emitLiteral(dst[out..], src[literal_start..i]);
                out += emitCopy(dst[out..], i - c, len);
                i += len;
                literal_start = i;
                continue;
            }
        }
        i += 1;
    }
    out += emitLiteral(dst[out..], src[literal_start..]);
    return out;
}

fn emitLiteral(dst: []u8, lit: []const u8) usize {
    if (lit.len == 0) return 0;
    const n = lit.len - 1;
    var out: usize = 0;
    if (n < 60) {
        dst[0] = @as(u8, @intCast(n)) << 2;
        out = 1;
    } else {
        const bytes: usize = if (n < 1 << 8) 1 else if (n < 1 << 16) 2 else if (n < 1 << 24) 3 else 4;
        dst[0] = @as(u8, @intCast(59 + bytes)) << 2;
        for (0..bytes) |k| dst[1 + k] = @truncate(n >> @intCast(k * 8));
        out = 1 + bytes;
    }
    @memcpy(dst[out..][0..lit.len], lit);
    return out + lit.len;
}

/// Copies with 2-byte offsets (`offset` < 64 KiB), at most 64 bytes each;
/// a remainder shorter than 4 is avoided by splitting 60 + rest.
fn emitCopy(dst: []u8, offset: usize, length: usize) usize {
    var out: usize = 0;
    var len = length;
    while (len > 0) {
        const n: usize = if (len > 64) (if (len - 64 < 4) 60 else 64) else len;
        dst[out] = @as(u8, @intCast(n - 1)) << 2 | 2;
        std.mem.writeInt(u16, dst[out + 1 ..][0..2], @intCast(offset), .little);
        out += 3;
        len -= n;
    }
    return out;
}

// Tests

const testing = std.testing;

fn expectDecodes(expected: []const u8, src: []const u8) !void {
    const dst = try testing.allocator.alloc(u8, try decodedLen(src));
    defer testing.allocator.free(dst);
    try decode(dst, src);
    try testing.expectEqualStrings(expected, dst);
}

fn expectInvalid(src: []const u8) !void {
    const len = decodedLen(src) catch return;
    if (len > 1 << 16) return;
    const dst = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(dst);
    try testing.expectError(error.Invalid, decode(dst, src));
}

test "literals with short and long lengths" {
    try expectDecodes("", &.{0x00});
    try expectDecodes("abc", &.{ 0x03, 0x08, 'a', 'b', 'c' });
    // Literal of 61 bytes: tag 60 << 2 means one length byte (61 - 1 = 60).
    var src: [3 + 61]u8 = undefined;
    src[0] = 61;
    src[1] = 60 << 2;
    src[2] = 60;
    for (src[3..], 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    try expectDecodes(src[3..], &src);
    // Two length bytes (tag 61 << 2).
    // Two length bytes (tag 61 << 2): 300 bytes, length - 1 = 299 = 0x012b.
    var two: [5 + 300]u8 = undefined;
    two[0..5].* = .{ 0xac, 0x02, 61 << 2, 0x2b, 0x01 };
    @memset(two[5..], 'x');
    try expectDecodes(two[5..], &two);
    try expectInvalid(two[0 .. two.len - 1]);
}

test "copies with 1-, 2- and 4-byte offsets, overlapping" {
    // "abcd" then copy1 len 4 offset 4 -> "abcdabcd"
    try expectDecodes("abcdabcd", &.{ 0x08, 0x0c, 'a', 'b', 'c', 'd', 0x01, 0x04 });
    // "ab" then copy2 len 6 offset 2 (overlapping) -> "abababab"
    try expectDecodes("abababab", &.{ 0x08, 0x04, 'a', 'b', (5 << 2) | 2, 0x02, 0x00 });
    // "a" then copy4 len 3 offset 1 -> "aaaa"
    try expectDecodes("aaaa", &.{ 0x04, 0x00, 'a', (2 << 2) | 3, 0x01, 0x00, 0x00, 0x00 });
}

test "invalid blocks" {
    try testing.expectError(error.Invalid, decodedLen(&.{}));
    try testing.expectError(error.Invalid, decodedLen(&.{ 0xff, 0xff, 0xff, 0xff, 0xff }));
    try expectInvalid(&.{ 0x04, 0x08, 'a', 'b' }); // literal past the input
    try expectInvalid(&.{ 0x02, 0x08, 'a', 'b', 'c' }); // literal past the output
    try expectInvalid(&.{ 0x08, 0x00, 'a', 0x01, 0x00 }); // offset 0
    try expectInvalid(&.{ 0x08, 0x00, 'a', 0x01, 0x02 }); // offset beyond output
    try expectInvalid(&.{ 0x05, 0x08, 'a', 'b', 'c' }); // output shorter than declared
    try expectInvalid(&.{ 0x04, 0x00, 'a', 0x02 }); // truncated copy
    var dst: [3]u8 = undefined;
    try testing.expectError(error.Invalid, decode(&dst, &.{ 0x02, 0x04, 'a', 'b' })); // wrong dst length
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    const len = decodedLen(input) catch return;
    if (len > 1 << 16) return;
    const dst = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(dst);
    decode(dst, input) catch |err| switch (err) {
        error.Invalid => return,
    };
}

test "fuzz: decoding arbitrary blocks never panics" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        &.{ 0x08, 0x0c, 'a', 'b', 'c', 'd', 0x01, 0x04 },
        &.{ 0x08, 0x04, 'a', 'b', (5 << 2) | 2, 0x02, 0x00 },
        &.{ 0x04, 0x00, 'a', (2 << 2) | 3, 0x01, 0x00, 0x00, 0x00 },
    } });
}

fn expectRoundTrip(src: []const u8) !void {
    const dst = try testing.allocator.alloc(u8, maxEncodedLen(src.len));
    defer testing.allocator.free(dst);
    const n = encode(dst, src);
    try testing.expectEqual(src.len, try decodedLen(dst[0..n]));
    const back = try testing.allocator.alloc(u8, src.len);
    defer testing.allocator.free(back);
    try decode(back, dst[0..n]);
    try testing.expectEqualSlices(u8, src, back);
}

test "encode round-trips through decode" {
    try expectRoundTrip("");
    try expectRoundTrip("a");
    try expectRoundTrip("abc");
    try expectRoundTrip("abcdabcdabcdabcdabcd");
    const big = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(big);
    // A long run across the 64 KiB block boundaries.
    @memset(big, 'x');
    try expectRoundTrip(big);
    // Incompressible bytes (long literals with 2- and 3-byte lengths).
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(big);
    try expectRoundTrip(big);
    // Repeated phrases with varying distances.
    for (big, 0..) |*b, i| b.* = "the quick brown fox "[(i * 7 / 5) % 20];
    try expectRoundTrip(big);
    // A match whose length leaves 1..3 bytes after a 64-byte copy.
    for (65..72) |len| {
        var buf: [200]u8 = undefined;
        @memset(&buf, 0);
        @memcpy(buf[0..4], "wxyz");
        @memset(buf[4..][0..len], 'q');
        try expectRoundTrip(buf[0 .. 4 + len + 3]);
    }
}

test "encode compresses repetitive input" {
    var src: [4096]u8 = undefined;
    @memset(&src, 7);
    var dst: [maxEncodedLen(4096)]u8 = undefined;
    try testing.expect(encode(&dst, &src) < 300);
}

fn fuzzRoundTrip(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    try expectRoundTrip(buf[0..smith.slice(&buf)]);
}

test "fuzz: encode round-trips arbitrary input" {
    try testing.fuzz({}, fuzzRoundTrip, .{ .corpus = &.{
        "",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "abcabcabcxyzabcabc",
    } });
}
