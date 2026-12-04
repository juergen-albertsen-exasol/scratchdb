//! LZ4 block decoding for `LZ4_RAW` pages (design D12 of binary-lists-lz4):
//! the block format without framing. A block is a sequence of tokens, each
//! with a literal length (4 bits, then bytes of 255 that continue it),
//! the literals, and except for the last sequence a 2-byte little-endian
//! offset (1 to 65,535, within the output written so far) and a match
//! length (4 bits plus 4, continued the same way). Matches may overlap
//! the bytes they copy. Input is untrusted: every length and offset is
//! checked against both buffers, and the output must be filled exactly.
const std = @import("std");

pub const Error = error{Corrupt};

/// Decodes the block `src` into `dst`, which it must fill exactly.
pub fn decode(dst: []u8, src: []const u8) Error!void {
    if (src.len == 0) return if (dst.len == 0) {} else error.Corrupt;
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        if (ip >= src.len) return error.Corrupt;
        const token = src[ip];
        ip += 1;
        var literals: usize = token >> 4;
        if (literals == 15) literals = try length(src, &ip, literals);
        if (literals > src.len - ip or literals > dst.len - op) return error.Corrupt;
        @memcpy(dst[op..][0..literals], src[ip..][0..literals]);
        ip += literals;
        op += literals;
        // The last sequence has literals only.
        if (ip == src.len) break;
        if (src.len - ip < 2) return error.Corrupt;
        const offset: usize = std.mem.readInt(u16, src[ip..][0..2], .little);
        ip += 2;
        if (offset == 0 or offset > op) return error.Corrupt;
        var match: usize = token & 0x0f;
        if (match == 15) match = try length(src, &ip, match);
        match = std.math.add(usize, match, 4) catch return error.Corrupt;
        if (match > dst.len - op) return error.Corrupt;
        const from = op - offset;
        if (offset >= match) {
            @memcpy(dst[op..][0..match], dst[from..][0..match]);
        } else {
            // Overlapping: each byte may be one this match wrote.
            for (0..match) |i| dst[op + i] = dst[from + i];
        }
        op += match;
    }
    if (op != dst.len) return error.Corrupt;
}

/// A length continued by bytes of 255 after `start` (15).
fn length(src: []const u8, ip: *usize, start: usize) Error!usize {
    var n = start;
    while (true) {
        if (ip.* >= src.len) return error.Corrupt;
        const b = src[ip.*];
        ip.* += 1;
        n = std.math.add(usize, n, b) catch return error.Corrupt;
        if (b != 255) return n;
    }
}

const testing = std.testing;

fn expectDecoded(expected: []const u8, src: []const u8) !void {
    const dst = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(dst);
    try decode(dst, src);
    try testing.expectEqualStrings(expected, dst);
}

fn expectCorrupt(len: usize, src: []const u8) !void {
    const dst = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(dst);
    try testing.expectError(error.Corrupt, decode(dst, src));
}

test "literal-only blocks" {
    try expectDecoded("abc", "\x30abc");
    try expectDecoded("", "\x00");
    try expectDecoded("", "");
    // 20 literals: 15 in the token, 5 more in a length byte.
    try expectDecoded("abcdefghijklmnopqrst", "\xf0\x05abcdefghijklmnopqrst");
}

test "matches, also overlapping their source" {
    // "a", then a match of 9 at offset 1 (a run), then an empty last
    // sequence.
    try expectDecoded("aaaaaaaaaa", "\x15a\x01\x00\x00");
    // "abcd", a match of 4 at offset 4, then "e".
    try expectDecoded("abcdabcde", "\x40abcd\x04\x00\x10e");
    // "ab", a match of 4 + 15 + 1 = 20 at offset 2.
    try expectDecoded("ab" ++ "abababababababababab" ++ "z", "\x2fab\x02\x00\x01\x10z");
}

test "truncated and out-of-range blocks" {
    // Literals beyond the input, beyond the output.
    try expectCorrupt(3, "\x30ab");
    try expectCorrupt(2, "\x30abc");
    // A length continued past the input.
    try expectCorrupt(30, "\xf0\xff");
    // An offset cut off, zero, or before the output's start.
    try expectCorrupt(10, "\x15a\x01");
    try expectCorrupt(10, "\x15a\x00\x00\x00");
    try expectCorrupt(10, "\x15a\x02\x00\x00");
    // A match beyond the output; output not filled; a missing last
    // sequence.
    try expectCorrupt(5, "\x15a\x01\x00\x00");
    try expectCorrupt(11, "\x15a\x01\x00\x00");
    try expectCorrupt(10, "\x15a\x01\x00");
    try expectCorrupt(1, "");
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len < 2) return;
    const len = std.mem.readInt(u16, input[0..2], .little) % 4096;
    const dst = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(dst);
    decode(dst, input[2..]) catch |err| switch (err) {
        error.Corrupt => return,
    };
}

test "fuzz: decoding arbitrary blocks never panics" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "\x03\x00\x30abc",
        "\x0a\x00\x15a\x01\x00\x00",
        "\x09\x00\x40abcd\x04\x00\x10e",
        "\x17\x00\x2fab\x02\x00\x01\x10z",
    } });
}
