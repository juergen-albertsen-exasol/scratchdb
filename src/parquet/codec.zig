//! Page decompression (design D2 of zig-parquet-encodings): Snappy and
//! `LZ4_RAW` (own decoders, design D12 of binary-lists-lz4), the
//! deprecated `LZ4` codec (Hadoop's framing around LZ4 blocks, or one raw
//! block; design D3 of parquet-writers), Brotli (own decoder, `brotli.zig`), gzip (`std.compress.flate`) and
//! zstd (`std.compress.zstd`), behind one function. The output is exactly the page's uncompressed size;
//! any other size is a corrupt page. Input is untrusted.
//!
//! std's decoders write into a fixed writer over the output buffer
//! ("direct" mode): flate needs no extra room; zstd needs room for one more
//! block past the output (`min(window, zstd.block_size_max)`), so its
//! buffer is allocated with that headroom and shrunk afterwards. std's flate
//! reads but does not check the gzip trailer, so the CRC32 and length of
//! every member are checked here.
const std = @import("std");
const metadata = @import("metadata.zig");
const snappy = @import("snappy.zig");
const lz4 = @import("lz4.zig");
const brotli = @import("brotli.zig");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const zstd = std.compress.zstd;

pub const Error = error{ Corrupt, OutOfMemory };

/// Whether `decompress` reads `codec`.
pub fn supported(codec: metadata.Codec) bool {
    return switch (codec) {
        .uncompressed, .snappy, .gzip, .zstd, .lz4_raw, .lz4, .brotli => true,
        else => false,
    };
}

/// The largest zstd window accepted; frames asking for more are corrupt.
/// Writers compress a page with its size known, which keeps windows small.
const zstd_window_max = zstd.default_window_len;

/// Decompresses `src` into a new buffer of exactly `len` bytes, owned by
/// the caller. `codec` must be `supported` and not `uncompressed`.
/// `dict` is Brotli's static dictionary (`brotli.Dictionary.get`); without
/// it a Brotli page that refers to the dictionary is corrupt.
pub fn decompress(gpa: Allocator, codec: metadata.Codec, src: []const u8, len: usize, dict: ?[]const u8) Error![]u8 {
    switch (codec) {
        .brotli => {
            const buf = try gpa.alloc(u8, len);
            errdefer gpa.free(buf);
            try brotli.decode(gpa, buf, src, dict);
            return buf;
        },
        .snappy => {
            const declared = snappy.decodedLen(src) catch return error.Corrupt;
            if (declared != len) return error.Corrupt;
            const buf = try gpa.alloc(u8, len);
            errdefer gpa.free(buf);
            snappy.decode(buf, src) catch return error.Corrupt;
            return buf;
        },
        .lz4_raw => {
            const buf = try gpa.alloc(u8, len);
            errdefer gpa.free(buf);
            lz4.decode(buf, src) catch return error.Corrupt;
            return buf;
        },
        .lz4 => {
            const buf = try gpa.alloc(u8, len);
            errdefer gpa.free(buf);
            if (!lz4Hadoop(buf, src)) lz4.decode(buf, src) catch return error.Corrupt;
            return buf;
        },
        .gzip => {
            const buf = try gpa.alloc(u8, len);
            errdefer gpa.free(buf);
            try gunzip(src, buf);
            return buf;
        },
        .zstd => {
            const headroom = zstd.block_size_max;
            const total = std.math.add(usize, len, headroom) catch return error.Corrupt;
            var buf = try gpa.alloc(u8, total);
            errdefer gpa.free(buf);
            try unzstd(src, buf, len);
            if (gpa.resize(buf, len)) {
                buf = buf[0..len];
            } else {
                const exact = try gpa.alloc(u8, len);
                @memcpy(exact, buf[0..len]);
                gpa.free(buf);
                buf = exact;
            }
            return buf;
        },
        else => return error.Corrupt,
    }
}

/// A page of the deprecated `LZ4` codec in Hadoop's framing (design D3 of
/// parquet-writers, as Arrow C++'s `Lz4HadoopCodec`): blocks of a 4-byte
/// big-endian decompressed length, a 4-byte big-endian compressed length
/// and that many bytes of one LZ4 block, which together fill `dst` and
/// consume `src` exactly. False when `src` is no such sequence; `dst` is
/// then garbage, and the caller reads `src` as one raw block instead.
fn lz4Hadoop(dst: []u8, src: []const u8) bool {
    var ip: usize = 0;
    var op: usize = 0;
    while (src.len - ip >= 8) {
        const out_len = std.mem.readInt(u32, src[ip..][0..4], .big);
        const in_len = std.mem.readInt(u32, src[ip + 4 ..][0..4], .big);
        ip += 8;
        if (in_len > src.len - ip or out_len > dst.len - op) return false;
        lz4.decode(dst[op..][0..out_len], src[ip..][0..in_len]) catch return false;
        ip += in_len;
        op += out_len;
    }
    // A raw block is never empty, so empty input is no Hadoop page unless
    // the page is empty too.
    return ip == src.len and op == dst.len and (src.len > 0 or dst.len == 0);
}

/// gzip members back to back, filling `dst` exactly.
fn gunzip(src: []const u8, dst: []u8) Error!void {
    var in: std.Io.Reader = .fixed(src);
    var out: std.Io.Writer = .fixed(dst);
    // An empty page is valid only for empty output.
    if (src.len == 0 and dst.len != 0) return error.Corrupt;
    while (in.seek < in.end) {
        const start = out.end;
        var d: flate.Decompress = .init(&in, .gzip, &.{});
        _ = d.reader.streamRemaining(&out) catch return error.Corrupt;
        const member = out.buffered()[start..];
        const trailer = d.container_metadata.gzip;
        if (trailer.crc != std.hash.Crc32.hash(member)) return error.Corrupt;
        if (trailer.count != @as(u32, @truncate(member.len))) return error.Corrupt;
    }
    if (out.end != dst.len) return error.Corrupt;
}

/// zstd frames (skippable ones included) back to back into `buf`, whose
/// first `len` bytes must be filled exactly; the rest is headroom.
fn unzstd(src: []const u8, buf: []u8, len: usize) Error!void {
    var in: std.Io.Reader = .fixed(src);
    var out: std.Io.Writer = .fixed(buf);
    var d: zstd.Decompress = .init(&in, &.{}, .{ .window_len = zstd_window_max, .verify_checksum = false });
    _ = d.reader.streamRemaining(&out) catch return error.Corrupt;
    if (out.end != len) return error.Corrupt;
}

// Tests

const testing = std.testing;

const gzip_hello = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9\xd7\x51\x00\x00\x99\x56\xea\x11\x07\x00\x00\x00";
const gzip_world = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x2b\xcf\x2f\xca\x49\x01\x00\x43\x11\x77\x3a\x05\x00\x00\x00";
const gzip_text = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x5d\xcf\x61\x0a\x80\x20\x0c\x86\xe1\xab\x78\x81\xc0\x69\x9b\x7a\x9c\x10\xff\x15\x41\x65\xe7\x8f\x60\x93\xbe\xfc\xf9\x3e\x4c\xb6\xda\xcf\x6b\xdf\xda\x31\xf9\xf7\xb9\x7b\x59\x7b\x73\xde\xd5\x6f\x26\xcd\x44\x01\x21\x18\x44\xec\xd1\x7a\x60\x84\x59\x21\x08\x76\x1e\x1f\x65\x04\x51\x88\x05\x7b\xb2\x01\x26\x84\xac\xc0\xbf\x55\x8b\x0d\xc8\x0c\x40\x76\xb3\xe0\xaa\x34\x8e\x4e\xe9\x01\xf0\xaf\xed\xb7\x24\x01\x00\x00";
const zstd_hello = "\x28\xb5\x2f\xfd\x20\x07\x39\x00\x00\x68\x65\x6c\x6c\x6f\x2c\x20";
const zstd_world = "\x28\xb5\x2f\xfd\x20\x05\x29\x00\x00\x77\x6f\x72\x6c\x64";
const zstd_empty = "\x28\xb5\x2f\xfd\x20\x00\x01\x00\x00";
const zstd_text = "\x28\xb5\x2f\xfd\x60\x24\x00\x85\x03\x00\xb4\x03\x63\x75\x73\x74\x6f\x6d\x65\x72\x2d\x30\x30\x30\x30\x30\x20\x76\x61\x6c\x75\x65\x20\x30\x20\x31\x31\x31\x32\x32\x33\x33\x32\x35\x34\x32\x36\x35\x31\x33\x38\x36\x33\x39\x37\x31\x35\x31\x38\x35\x39\x36\x34\x31\x30\x36\x31\x31\x31\x37\x37\x16\x00\x90\xa1\xcb\x48\x06\xdc\xc6\xf3\x34\x20\xc4\x65\xfa\x81\x8c\xf1\x94\x0e\xb8\x62\xa7\x44\xe0\x32\x9e\xd2\x01\x57\xec\x94\x08\x5c\xc6\x53\x36\xf0\xca\x4e\x79\xe0\x65\x3c\xa5\x03\xae\xa8\xc7\x6c\x02";
/// A skippable frame of 3 bytes.
const zstd_skippable = "\x50\x2a\x4d\x18\x03\x00\x00\x00abc";

fn text() [292]u8 {
    var buf: [292]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (0..12) |i| {
        if (i > 0) w.writeByte(' ') catch unreachable; // test helper
        w.print("customer-{d:0>5} value {d}", .{ i, i * 7919 % 211 }) catch unreachable; // test helper
    }
    return buf;
}

fn expectDecompressed(codec: metadata.Codec, src: []const u8, expected: []const u8) !void {
    const out = try decompress(testing.allocator, codec, src, expected.len, null);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

test "gzip: one member, several members, dynamic Huffman blocks" {
    try expectDecompressed(.gzip, gzip_hello, "hello, ");
    try expectDecompressed(.gzip, gzip_hello ++ gzip_world, "hello, world");
    try expectDecompressed(.gzip, gzip_text, &text());
}

test "zstd: one frame, several frames, skippable and empty frames" {
    try expectDecompressed(.zstd, zstd_hello, "hello, ");
    try expectDecompressed(.zstd, zstd_hello ++ zstd_world, "hello, world");
    try expectDecompressed(.zstd, zstd_skippable ++ zstd_hello ++ zstd_empty ++ zstd_world, "hello, world");
    try expectDecompressed(.zstd, zstd_empty, "");
    try expectDecompressed(.zstd, zstd_text, &text());
}

test "output must have exactly the page size" {
    const a = testing.allocator;
    try testing.expectError(error.Corrupt, decompress(a, .gzip, gzip_hello, 6, null));
    try testing.expectError(error.Corrupt, decompress(a, .gzip, gzip_hello, 8, null));
    try testing.expectError(error.Corrupt, decompress(a, .zstd, zstd_hello, 6, null));
    try testing.expectError(error.Corrupt, decompress(a, .zstd, zstd_hello, 8, null));
    try testing.expectError(error.Corrupt, decompress(a, .zstd, zstd_empty, 1, null));
}

test "truncated and trailing input" {
    const a = testing.allocator;
    try testing.expectError(error.Corrupt, decompress(a, .gzip, gzip_hello[0 .. gzip_hello.len - 1], 7, null));
    try testing.expectError(error.Corrupt, decompress(a, .gzip, gzip_hello[0 .. gzip_hello.len - 8], 7, null));
    try testing.expectError(error.Corrupt, decompress(a, .gzip, gzip_hello ++ "\x00", 7, null));
    try testing.expectError(error.Corrupt, decompress(a, .gzip, "", 7, null));
    try testing.expectError(error.Corrupt, decompress(a, .zstd, zstd_hello[0 .. zstd_hello.len - 1], 7, null));
    try testing.expectError(error.Corrupt, decompress(a, .zstd, zstd_hello ++ "\x28\xb5", 7, null));
    try testing.expectError(error.Corrupt, decompress(a, .zstd, zstd_text[0 .. zstd_text.len - 3], 292, null));
}

test "gzip trailers are checked" {
    const a = testing.allocator;
    var bad_crc = gzip_hello.*;
    bad_crc[bad_crc.len - 8] ^= 1;
    try testing.expectError(error.Corrupt, decompress(a, .gzip, &bad_crc, 7, null));
    var bad_len = gzip_hello.*;
    bad_len[bad_len.len - 4] ^= 1;
    try testing.expectError(error.Corrupt, decompress(a, .gzip, &bad_len, 7, null));
}

test "a zstd window above the limit is corrupt" {
    // Frame header without single segment: window descriptor 0xf8 asks
    // for 2^41 bytes.
    const big = "\x28\xb5\x2f\xfd\x00\xf8\x01\x00\x00";
    try testing.expectError(error.Corrupt, decompress(testing.allocator, .zstd, big, 0, null));
}

/// The Hadoop framing of one LZ4 block: decompressed and compressed
/// lengths, big-endian.
fn hadoop(comptime out_len: u32, comptime block: []const u8) [8 + block.len]u8 {
    var out: [8 + block.len]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], out_len, .big);
    std.mem.writeInt(u32, out[4..8], block.len, .big);
    @memcpy(out[8..], block);
    return out;
}

const hadoop_abc = hadoop(3, "\x30abc");
/// A match that copies within its own block.
const hadoop_xy = hadoop(8, "\x22xy\x02\x00\x00");
const hadoop_empty = hadoop(0, "\x00");
const hadoop_hi = hadoop(2, "\x20hi");

test "LZ4: Hadoop framing with one and several blocks" {
    try expectDecompressed(.lz4, &hadoop_abc, "abc");
    try expectDecompressed(.lz4, &(hadoop_abc ++ hadoop_xy), "abcxyxyxyxy");
    try expectDecompressed(.lz4, &(hadoop_empty ++ hadoop_hi), "hi");
    try expectDecompressed(.lz4, "", "");
}

test "LZ4: a page that is no Hadoop frame is one raw block" {
    // Old Arrow C++ files: the first bytes do not form consistent lengths.
    try expectDecompressed(.lz4, "\x30abc", "abc");
    try expectDecompressed(.lz4, "\x15a\x01\x00\x00", "aaaaaaaaaa");
    // A frame that fills too little of the page falls back, and fails.
    try testing.expectError(error.Corrupt, decompress(testing.allocator, .lz4, &hadoop_abc, 4, null));
}

test "LZ4: neither framing nor raw block is corrupt" {
    const a = testing.allocator;
    // Declared lengths beyond the input or the page, trailing bytes, a
    // block that decodes to another length, an empty page for output.
    try testing.expectError(error.Corrupt, decompress(a, .lz4, hadoop_abc[0..10], 3, null));
    try testing.expectError(error.Corrupt, decompress(a, .lz4, &(hadoop_abc ++ "\x00".*), 3, null));
    try testing.expectError(error.Corrupt, decompress(a, .lz4, &hadoop(4, "\x30abc"), 4, null));
    try testing.expectError(error.Corrupt, decompress(a, .lz4, "\x40abc", 3, null));
    try testing.expectError(error.Corrupt, decompress(a, .lz4, "", 3, null));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len < 3) return;
    const codec: metadata.Codec = switch (input[0] % 6) {
        0 => .gzip,
        1 => .zstd,
        2 => .snappy,
        3 => .lz4_raw,
        4 => .brotli,
        else => .lz4,
    };
    const len = std.mem.readInt(u16, input[1..3], .little) % 4096;
    const out = decompress(testing.allocator, codec, input[3..], len, null) catch |err| switch (err) {
        error.Corrupt => return,
        else => |e| return e,
    };
    defer testing.allocator.free(out);
    try testing.expectEqual(len, out.len);
}

test "fuzz: decompressing arbitrary input never panics" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "\x00\x07\x00" ++ gzip_hello,
        "\x00\x0c\x00" ++ gzip_hello ++ gzip_world,
        "\x00\x24\x01" ++ gzip_text,
        "\x01\x07\x00" ++ zstd_hello,
        "\x01\x0c\x00" ++ zstd_skippable ++ zstd_hello ++ zstd_world,
        "\x01\x00\x00" ++ zstd_empty,
        "\x01\x24\x01" ++ zstd_text,
        "\x03\x0a\x00\x15a\x01\x00\x00",
        "\x04\x05\x00\x0b\x02\x80xyzzy\x03",
        "\x05\x03\x00" ++ hadoop_abc,
        "\x05\x08\x00" ++ hadoop_xy,
        "\x05\x03\x00\x30abc",
    } });
}
