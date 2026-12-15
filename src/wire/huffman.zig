//! The Huffman code of HPACK (RFC 7541, Appendix B): `decode` for header
//! strings a peer sent with the H flag, `encode` for tests and clients that
//! want it. The table below was extracted from the RFC's text, each code
//! checked against its bit string. Decoding walks a binary tree built at
//! compile time from the table; padding must be the top bits of EOS (all
//! ones) and shorter than 8 bits, and EOS itself must not appear.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Code = struct { code: u32, len: u5 };

/// Codes of the symbols 0 to 255 and EOS (256).
pub const codes = [257]Code{
    .{ .code = 0x1ff8, .len = 13 },
    .{ .code = 0x7fffd8, .len = 23 },
    .{ .code = 0xfffffe2, .len = 28 },
    .{ .code = 0xfffffe3, .len = 28 },
    .{ .code = 0xfffffe4, .len = 28 },
    .{ .code = 0xfffffe5, .len = 28 },
    .{ .code = 0xfffffe6, .len = 28 },
    .{ .code = 0xfffffe7, .len = 28 },
    .{ .code = 0xfffffe8, .len = 28 },
    .{ .code = 0xffffea, .len = 24 },
    .{ .code = 0x3ffffffc, .len = 30 },
    .{ .code = 0xfffffe9, .len = 28 },
    .{ .code = 0xfffffea, .len = 28 },
    .{ .code = 0x3ffffffd, .len = 30 },
    .{ .code = 0xfffffeb, .len = 28 },
    .{ .code = 0xfffffec, .len = 28 },
    .{ .code = 0xfffffed, .len = 28 },
    .{ .code = 0xfffffee, .len = 28 },
    .{ .code = 0xfffffef, .len = 28 },
    .{ .code = 0xffffff0, .len = 28 },
    .{ .code = 0xffffff1, .len = 28 },
    .{ .code = 0xffffff2, .len = 28 },
    .{ .code = 0x3ffffffe, .len = 30 },
    .{ .code = 0xffffff3, .len = 28 },
    .{ .code = 0xffffff4, .len = 28 },
    .{ .code = 0xffffff5, .len = 28 },
    .{ .code = 0xffffff6, .len = 28 },
    .{ .code = 0xffffff7, .len = 28 },
    .{ .code = 0xffffff8, .len = 28 },
    .{ .code = 0xffffff9, .len = 28 },
    .{ .code = 0xffffffa, .len = 28 },
    .{ .code = 0xffffffb, .len = 28 },
    .{ .code = 0x14, .len = 6 },
    .{ .code = 0x3f8, .len = 10 },
    .{ .code = 0x3f9, .len = 10 },
    .{ .code = 0xffa, .len = 12 },
    .{ .code = 0x1ff9, .len = 13 },
    .{ .code = 0x15, .len = 6 },
    .{ .code = 0xf8, .len = 8 },
    .{ .code = 0x7fa, .len = 11 },
    .{ .code = 0x3fa, .len = 10 },
    .{ .code = 0x3fb, .len = 10 },
    .{ .code = 0xf9, .len = 8 },
    .{ .code = 0x7fb, .len = 11 },
    .{ .code = 0xfa, .len = 8 },
    .{ .code = 0x16, .len = 6 },
    .{ .code = 0x17, .len = 6 },
    .{ .code = 0x18, .len = 6 },
    .{ .code = 0x0, .len = 5 },
    .{ .code = 0x1, .len = 5 },
    .{ .code = 0x2, .len = 5 },
    .{ .code = 0x19, .len = 6 },
    .{ .code = 0x1a, .len = 6 },
    .{ .code = 0x1b, .len = 6 },
    .{ .code = 0x1c, .len = 6 },
    .{ .code = 0x1d, .len = 6 },
    .{ .code = 0x1e, .len = 6 },
    .{ .code = 0x1f, .len = 6 },
    .{ .code = 0x5c, .len = 7 },
    .{ .code = 0xfb, .len = 8 },
    .{ .code = 0x7ffc, .len = 15 },
    .{ .code = 0x20, .len = 6 },
    .{ .code = 0xffb, .len = 12 },
    .{ .code = 0x3fc, .len = 10 },
    .{ .code = 0x1ffa, .len = 13 },
    .{ .code = 0x21, .len = 6 },
    .{ .code = 0x5d, .len = 7 },
    .{ .code = 0x5e, .len = 7 },
    .{ .code = 0x5f, .len = 7 },
    .{ .code = 0x60, .len = 7 },
    .{ .code = 0x61, .len = 7 },
    .{ .code = 0x62, .len = 7 },
    .{ .code = 0x63, .len = 7 },
    .{ .code = 0x64, .len = 7 },
    .{ .code = 0x65, .len = 7 },
    .{ .code = 0x66, .len = 7 },
    .{ .code = 0x67, .len = 7 },
    .{ .code = 0x68, .len = 7 },
    .{ .code = 0x69, .len = 7 },
    .{ .code = 0x6a, .len = 7 },
    .{ .code = 0x6b, .len = 7 },
    .{ .code = 0x6c, .len = 7 },
    .{ .code = 0x6d, .len = 7 },
    .{ .code = 0x6e, .len = 7 },
    .{ .code = 0x6f, .len = 7 },
    .{ .code = 0x70, .len = 7 },
    .{ .code = 0x71, .len = 7 },
    .{ .code = 0x72, .len = 7 },
    .{ .code = 0xfc, .len = 8 },
    .{ .code = 0x73, .len = 7 },
    .{ .code = 0xfd, .len = 8 },
    .{ .code = 0x1ffb, .len = 13 },
    .{ .code = 0x7fff0, .len = 19 },
    .{ .code = 0x1ffc, .len = 13 },
    .{ .code = 0x3ffc, .len = 14 },
    .{ .code = 0x22, .len = 6 },
    .{ .code = 0x7ffd, .len = 15 },
    .{ .code = 0x3, .len = 5 },
    .{ .code = 0x23, .len = 6 },
    .{ .code = 0x4, .len = 5 },
    .{ .code = 0x24, .len = 6 },
    .{ .code = 0x5, .len = 5 },
    .{ .code = 0x25, .len = 6 },
    .{ .code = 0x26, .len = 6 },
    .{ .code = 0x27, .len = 6 },
    .{ .code = 0x6, .len = 5 },
    .{ .code = 0x74, .len = 7 },
    .{ .code = 0x75, .len = 7 },
    .{ .code = 0x28, .len = 6 },
    .{ .code = 0x29, .len = 6 },
    .{ .code = 0x2a, .len = 6 },
    .{ .code = 0x7, .len = 5 },
    .{ .code = 0x2b, .len = 6 },
    .{ .code = 0x76, .len = 7 },
    .{ .code = 0x2c, .len = 6 },
    .{ .code = 0x8, .len = 5 },
    .{ .code = 0x9, .len = 5 },
    .{ .code = 0x2d, .len = 6 },
    .{ .code = 0x77, .len = 7 },
    .{ .code = 0x78, .len = 7 },
    .{ .code = 0x79, .len = 7 },
    .{ .code = 0x7a, .len = 7 },
    .{ .code = 0x7b, .len = 7 },
    .{ .code = 0x7ffe, .len = 15 },
    .{ .code = 0x7fc, .len = 11 },
    .{ .code = 0x3ffd, .len = 14 },
    .{ .code = 0x1ffd, .len = 13 },
    .{ .code = 0xffffffc, .len = 28 },
    .{ .code = 0xfffe6, .len = 20 },
    .{ .code = 0x3fffd2, .len = 22 },
    .{ .code = 0xfffe7, .len = 20 },
    .{ .code = 0xfffe8, .len = 20 },
    .{ .code = 0x3fffd3, .len = 22 },
    .{ .code = 0x3fffd4, .len = 22 },
    .{ .code = 0x3fffd5, .len = 22 },
    .{ .code = 0x7fffd9, .len = 23 },
    .{ .code = 0x3fffd6, .len = 22 },
    .{ .code = 0x7fffda, .len = 23 },
    .{ .code = 0x7fffdb, .len = 23 },
    .{ .code = 0x7fffdc, .len = 23 },
    .{ .code = 0x7fffdd, .len = 23 },
    .{ .code = 0x7fffde, .len = 23 },
    .{ .code = 0xffffeb, .len = 24 },
    .{ .code = 0x7fffdf, .len = 23 },
    .{ .code = 0xffffec, .len = 24 },
    .{ .code = 0xffffed, .len = 24 },
    .{ .code = 0x3fffd7, .len = 22 },
    .{ .code = 0x7fffe0, .len = 23 },
    .{ .code = 0xffffee, .len = 24 },
    .{ .code = 0x7fffe1, .len = 23 },
    .{ .code = 0x7fffe2, .len = 23 },
    .{ .code = 0x7fffe3, .len = 23 },
    .{ .code = 0x7fffe4, .len = 23 },
    .{ .code = 0x1fffdc, .len = 21 },
    .{ .code = 0x3fffd8, .len = 22 },
    .{ .code = 0x7fffe5, .len = 23 },
    .{ .code = 0x3fffd9, .len = 22 },
    .{ .code = 0x7fffe6, .len = 23 },
    .{ .code = 0x7fffe7, .len = 23 },
    .{ .code = 0xffffef, .len = 24 },
    .{ .code = 0x3fffda, .len = 22 },
    .{ .code = 0x1fffdd, .len = 21 },
    .{ .code = 0xfffe9, .len = 20 },
    .{ .code = 0x3fffdb, .len = 22 },
    .{ .code = 0x3fffdc, .len = 22 },
    .{ .code = 0x7fffe8, .len = 23 },
    .{ .code = 0x7fffe9, .len = 23 },
    .{ .code = 0x1fffde, .len = 21 },
    .{ .code = 0x7fffea, .len = 23 },
    .{ .code = 0x3fffdd, .len = 22 },
    .{ .code = 0x3fffde, .len = 22 },
    .{ .code = 0xfffff0, .len = 24 },
    .{ .code = 0x1fffdf, .len = 21 },
    .{ .code = 0x3fffdf, .len = 22 },
    .{ .code = 0x7fffeb, .len = 23 },
    .{ .code = 0x7fffec, .len = 23 },
    .{ .code = 0x1fffe0, .len = 21 },
    .{ .code = 0x1fffe1, .len = 21 },
    .{ .code = 0x3fffe0, .len = 22 },
    .{ .code = 0x1fffe2, .len = 21 },
    .{ .code = 0x7fffed, .len = 23 },
    .{ .code = 0x3fffe1, .len = 22 },
    .{ .code = 0x7fffee, .len = 23 },
    .{ .code = 0x7fffef, .len = 23 },
    .{ .code = 0xfffea, .len = 20 },
    .{ .code = 0x3fffe2, .len = 22 },
    .{ .code = 0x3fffe3, .len = 22 },
    .{ .code = 0x3fffe4, .len = 22 },
    .{ .code = 0x7ffff0, .len = 23 },
    .{ .code = 0x3fffe5, .len = 22 },
    .{ .code = 0x3fffe6, .len = 22 },
    .{ .code = 0x7ffff1, .len = 23 },
    .{ .code = 0x3ffffe0, .len = 26 },
    .{ .code = 0x3ffffe1, .len = 26 },
    .{ .code = 0xfffeb, .len = 20 },
    .{ .code = 0x7fff1, .len = 19 },
    .{ .code = 0x3fffe7, .len = 22 },
    .{ .code = 0x7ffff2, .len = 23 },
    .{ .code = 0x3fffe8, .len = 22 },
    .{ .code = 0x1ffffec, .len = 25 },
    .{ .code = 0x3ffffe2, .len = 26 },
    .{ .code = 0x3ffffe3, .len = 26 },
    .{ .code = 0x3ffffe4, .len = 26 },
    .{ .code = 0x7ffffde, .len = 27 },
    .{ .code = 0x7ffffdf, .len = 27 },
    .{ .code = 0x3ffffe5, .len = 26 },
    .{ .code = 0xfffff1, .len = 24 },
    .{ .code = 0x1ffffed, .len = 25 },
    .{ .code = 0x7fff2, .len = 19 },
    .{ .code = 0x1fffe3, .len = 21 },
    .{ .code = 0x3ffffe6, .len = 26 },
    .{ .code = 0x7ffffe0, .len = 27 },
    .{ .code = 0x7ffffe1, .len = 27 },
    .{ .code = 0x3ffffe7, .len = 26 },
    .{ .code = 0x7ffffe2, .len = 27 },
    .{ .code = 0xfffff2, .len = 24 },
    .{ .code = 0x1fffe4, .len = 21 },
    .{ .code = 0x1fffe5, .len = 21 },
    .{ .code = 0x3ffffe8, .len = 26 },
    .{ .code = 0x3ffffe9, .len = 26 },
    .{ .code = 0xffffffd, .len = 28 },
    .{ .code = 0x7ffffe3, .len = 27 },
    .{ .code = 0x7ffffe4, .len = 27 },
    .{ .code = 0x7ffffe5, .len = 27 },
    .{ .code = 0xfffec, .len = 20 },
    .{ .code = 0xfffff3, .len = 24 },
    .{ .code = 0xfffed, .len = 20 },
    .{ .code = 0x1fffe6, .len = 21 },
    .{ .code = 0x3fffe9, .len = 22 },
    .{ .code = 0x1fffe7, .len = 21 },
    .{ .code = 0x1fffe8, .len = 21 },
    .{ .code = 0x7ffff3, .len = 23 },
    .{ .code = 0x3fffea, .len = 22 },
    .{ .code = 0x3fffeb, .len = 22 },
    .{ .code = 0x1ffffee, .len = 25 },
    .{ .code = 0x1ffffef, .len = 25 },
    .{ .code = 0xfffff4, .len = 24 },
    .{ .code = 0xfffff5, .len = 24 },
    .{ .code = 0x3ffffea, .len = 26 },
    .{ .code = 0x7ffff4, .len = 23 },
    .{ .code = 0x3ffffeb, .len = 26 },
    .{ .code = 0x7ffffe6, .len = 27 },
    .{ .code = 0x3ffffec, .len = 26 },
    .{ .code = 0x3ffffed, .len = 26 },
    .{ .code = 0x7ffffe7, .len = 27 },
    .{ .code = 0x7ffffe8, .len = 27 },
    .{ .code = 0x7ffffe9, .len = 27 },
    .{ .code = 0x7ffffea, .len = 27 },
    .{ .code = 0x7ffffeb, .len = 27 },
    .{ .code = 0xffffffe, .len = 28 },
    .{ .code = 0x7ffffec, .len = 27 },
    .{ .code = 0x7ffffed, .len = 27 },
    .{ .code = 0x7ffffee, .len = 27 },
    .{ .code = 0x7ffffef, .len = 27 },
    .{ .code = 0x7fffff0, .len = 27 },
    .{ .code = 0x3ffffee, .len = 26 },
    .{ .code = 0x3fffffff, .len = 30 },
};

const eos = 256;

/// The decoding tree: node 0 is the root; `children[n][bit]` is another node,
/// or a symbol with `leaf` set.
const leaf: u16 = 0x8000;
const tree = build: {
    @setEvalBranchQuota(200_000);
    var children: [512][2]u16 = undefined;
    for (&children) |*c| c.* = .{ 0, 0 };
    var count: u16 = 1;
    for (codes, 0..) |c, symbol| {
        var node: u16 = 0;
        var i: u5 = c.len;
        while (i > 1) {
            i -= 1;
            const bit = (c.code >> i) & 1;
            if (children[node][bit] == 0) {
                children[node][bit] = count;
                count += 1;
            }
            node = children[node][bit];
        }
        children[node][c.code & 1] = leaf | symbol;
    }
    break :build children;
};

pub const Error = error{InvalidHuffman};

/// Decodes `input`, appending to `out`.
pub fn decode(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8) (Error || Allocator.Error)!void {
    var node: u16 = 0;
    // Bits taken since the last symbol, and whether they were all ones.
    var pending: u8 = 0;
    var all_ones = true;
    for (input) |byte| {
        var i: u4 = 8;
        while (i > 0) {
            i -= 1;
            const bit: u1 = @truncate(byte >> @intCast(i));
            pending += 1;
            all_ones = all_ones and bit == 1;
            const next = tree[node][bit];
            if (next & leaf != 0) {
                const symbol = next & ~leaf;
                if (symbol == eos) return error.InvalidHuffman;
                try out.append(gpa, @intCast(symbol));
                node = 0;
                pending = 0;
                all_ones = true;
            } else {
                if (next == 0) return error.InvalidHuffman;
                node = next;
            }
        }
    }
    if (pending > 7 or !all_ones) return error.InvalidHuffman;
}

pub fn encodedLen(input: []const u8) usize {
    var bits: usize = 0;
    for (input) |b| bits += codes[b].len;
    return (bits + 7) / 8;
}

/// Encodes `input`, padding the last byte with the top bits of EOS.
pub fn encode(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8) Allocator.Error!void {
    var acc: u64 = 0;
    var bits: u6 = 0;
    for (input) |b| {
        const c = codes[b];
        acc = (acc << c.len) | c.code;
        bits += c.len;
        while (bits >= 8) {
            bits -= 8;
            try out.append(gpa, @truncate(acc >> bits));
        }
        acc &= (@as(u64, 1) << bits) - 1;
    }
    if (bits > 0) try out.append(gpa, @truncate((acc << (8 - bits)) | (@as(u64, 0xff) >> bits)));
}

const testing = std.testing;

test "every byte value round trips" {
    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    var enc: std.ArrayList(u8) = .empty;
    defer enc.deinit(testing.allocator);
    try encode(testing.allocator, &enc, &all);
    try testing.expectEqual(encodedLen(&all), enc.items.len);
    var dec: std.ArrayList(u8) = .empty;
    defer dec.deinit(testing.allocator);
    try decode(testing.allocator, &dec, enc.items);
    try testing.expectEqualSlices(u8, &all, dec.items);
}

test "the examples of RFC 7541 C.4" {
    // C.4.1: "www.example.com"
    var dec: std.ArrayList(u8) = .empty;
    defer dec.deinit(testing.allocator);
    try decode(testing.allocator, &dec, &.{ 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff });
    try testing.expectEqualStrings("www.example.com", dec.items);
    dec.clearRetainingCapacity();
    // C.4.2: "no-cache"
    try decode(testing.allocator, &dec, &.{ 0xa8, 0xeb, 0x10, 0x64, 0x9c, 0xbf });
    try testing.expectEqualStrings("no-cache", dec.items);
    var enc: std.ArrayList(u8) = .empty;
    defer enc.deinit(testing.allocator);
    try encode(testing.allocator, &enc, "custom-key");
    try testing.expectEqualSlices(u8, &.{ 0x25, 0xa8, 0x49, 0xe9, 0x5b, 0xa9, 0x7d, 0x7f }, enc.items);
}

test "bad padding and EOS" {
    var dec: std.ArrayList(u8) = .empty;
    defer dec.deinit(testing.allocator);
    // "0" is 00000 (5 bits); padding with zeros is invalid.
    try testing.expectError(error.InvalidHuffman, decode(testing.allocator, &dec, &.{0x00}));
    // A whole byte of padding (8 ones) after a full symbol.
    try testing.expectError(error.InvalidHuffman, decode(testing.allocator, &dec, &.{ 0x07, 0xff }));
    // EOS: 30 ones.
    try testing.expectError(error.InvalidHuffman, decode(testing.allocator, &dec, &.{ 0xff, 0xff, 0xff, 0xff }));
    // "0" with 3 bits of ones is fine.
    dec.clearRetainingCapacity();
    try decode(testing.allocator, &dec, &.{0x07});
    try testing.expectEqualStrings("0", dec.items);
}
