//! Snappy decompression of raw blocks, the format Parquet's `SNAPPY` codec
//! uses (no framing; design D9): a varint with the uncompressed length, then
//! literals and back-references. Decode only. Every element is checked
//! against input and output, so hostile input fails with `error.Invalid`.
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
