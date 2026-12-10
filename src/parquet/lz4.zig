//! LZ4 block decoding and encoding for `LZ4_RAW` pages (design D12 of
//! binary-lists-lz4; the encoder: design D1 of table-file-layout): the
//! block format without framing. A block is a sequence of tokens, each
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

/// The most bytes `encode` writes for `n` input bytes.
pub fn maxEncodedLen(n: usize) usize {
    return n + n / 255 + 16;
}

const hash_bits = 14;
/// The block format's end rules, which the reference decoder relies on:
/// the last 5 bytes are literals, and no match starts within the last 12.
const last_literals = 5;
const match_limit = 12;

fn hash4(seq: u32) u32 {
    return (seq *% 2654435761) >> (32 - hash_bits);
}

/// Encodes `src` as one block into `dst` (at least `maxEncodedLen`
/// bytes); returns the bytes written. Greedy matches found through a
/// hash table of 4-byte sequences, within 64 KiB; after 64 bytes without
/// a match the search steps faster, as the reference encoder does.
pub fn encode(dst: []u8, src: []const u8) usize {
    std.debug.assert(dst.len >= maxEncodedLen(src.len) and src.len < std.math.maxInt(u32));
    var table: [1 << hash_bits]u32 = @splat(0);
    var out: usize = 0;
    var anchor: usize = 0;
    var i: usize = 0;
    while (i + match_limit <= src.len) {
        const seq = std.mem.readInt(u32, src[i..][0..4], .little);
        const h = hash4(seq);
        // Positions + 1 (0: empty).
        const candidate = table[h];
        table[h] = @intCast(i + 1);
        if (candidate != 0) {
            const c: usize = candidate - 1;
            if (i - c <= std.math.maxInt(u16) and std.mem.readInt(u32, src[c..][0..4], .little) == seq) {
                var len: usize = 4;
                const end = src.len - last_literals;
                while (i + len < end and src[c + len] == src[i + len]) len += 1;
                out += sequence(dst[out..], src[anchor..i], i - c, len);
                i += len;
                anchor = i;
                continue;
            }
        }
        i += 1 + ((i - anchor) >> 6);
    }
    // The last sequence: literals only.
    const lit = src[anchor..];
    dst[out] = @as(u8, @intCast(@min(lit.len, 15))) << 4;
    out += 1;
    out += extraLength(dst[out..], lit.len);
    @memcpy(dst[out..][0..lit.len], lit);
    return out + lit.len;
}

/// A sequence of literals and a match of `len` (at least 4) at `offset`.
fn sequence(dst: []u8, lit: []const u8, offset: usize, len: usize) usize {
    const m = len - 4;
    dst[0] = @as(u8, @intCast(@min(lit.len, 15))) << 4 | @as(u8, @intCast(@min(m, 15)));
    var out: usize = 1;
    out += extraLength(dst[out..], lit.len);
    @memcpy(dst[out..][0..lit.len], lit);
    out += lit.len;
    std.mem.writeInt(u16, dst[out..][0..2], @intCast(offset), .little);
    out += 2;
    return out + extraLength(dst[out..], m);
}

/// The bytes that continue a length of 15 or more in a token.
fn extraLength(dst: []u8, n: usize) usize {
    if (n < 15) return 0;
    var rest = n - 15;
    var out: usize = 0;
    while (rest >= 255) : (rest -= 255) {
        dst[out] = 255;
        out += 1;
    }
    dst[out] = @intCast(rest);
    return out + 1;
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

fn expectRoundTrip(src: []const u8) !void {
    const dst = try testing.allocator.alloc(u8, maxEncodedLen(src.len));
    defer testing.allocator.free(dst);
    const n = encode(dst, src);
    try expectEndRules(dst[0..n], src.len);
    const back = try testing.allocator.alloc(u8, src.len);
    defer testing.allocator.free(back);
    try decode(back, dst[0..n]);
    try testing.expectEqualSlices(u8, src, back);
}

/// Walks the block's sequences: the last one has at least 5 literals
/// (or the input is shorter), and no match starts within the last 12
/// bytes of the output.
fn expectEndRules(block: []const u8, len: usize) !void {
    var ip: usize = 0;
    var op: usize = 0;
    while (true) {
        const token = block[ip];
        ip += 1;
        var literals: usize = token >> 4;
        if (literals == 15) literals = try length(block, &ip, literals);
        ip += literals;
        op += literals;
        if (ip == block.len) {
            try testing.expect(literals >= @min(len, last_literals));
            return;
        }
        try testing.expect(op + match_limit <= len);
        ip += 2;
        var match: usize = token & 0x0f;
        if (match == 15) match = try length(block, &ip, match);
        op += match + 4;
    }
}

test "encode round-trips through decode and keeps the end rules" {
    try expectRoundTrip("");
    try expectRoundTrip("a");
    try expectRoundTrip("abcdabcdabcd");
    try expectRoundTrip("abcdabcdabcdabcdabcdabcdabcd");
    const big = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(big);
    // A long run: matches longer than 15 + 255.
    @memset(big, 'x');
    try expectRoundTrip(big);
    // Incompressible bytes: long literals.
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(big);
    try expectRoundTrip(big);
    // Repeated phrases, and repeats beyond 64 KiB.
    for (big, 0..) |*b, i| b.* = "the quick brown fox "[(i * 7 / 5) % 20];
    try expectRoundTrip(big);
    prng.random().bytes(big[0..70_000]);
    @memcpy(big[70_000..140_000], big[0..70_000]);
    try expectRoundTrip(big[0..140_000]);
    // Every length near the end rules.
    for (0..40) |n| {
        var buf: [40]u8 = undefined;
        @memset(&buf, 'q');
        try expectRoundTrip(buf[0..n]);
    }
}

test "encode compresses repetitive input" {
    var src: [4096]u8 = undefined;
    @memset(&src, 7);
    var dst: [maxEncodedLen(4096)]u8 = undefined;
    try testing.expect(encode(&dst, &src) < 40);
}

fn fuzzRoundTrip(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    try expectRoundTrip(buf[0..smith.slice(&buf)]);
}

test "fuzz: encode round-trips arbitrary input" {
    try testing.fuzz({}, fuzzRoundTrip, .{ .corpus = &.{
        "",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "abcabcabcxyzabcabcabcabcxyzxyz",
    } });
}
