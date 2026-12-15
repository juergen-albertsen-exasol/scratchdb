//! HPACK header compression (RFC 7541; design D3 of flight-sql-server).
//! `Decoder` implements the whole format: the static table, a dynamic
//! table bounded by the size we advertise, integer and string literals,
//! Huffman-coded strings and size updates. `Encoder` writes literal fields
//! without indexing (with a static name index where one exists) and without
//! Huffman coding, which every decoder must accept; it keeps no state, so
//! it never needs a dynamic table.
const std = @import("std");
const Allocator = std.mem.Allocator;
const huffman = @import("huffman.zig");

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Error = error{
    /// A malformed header block: a connection error (`COMPRESSION_ERROR`).
    Compression,
    /// The decoded header list is longer than allowed.
    HeaderListTooLarge,
};

/// The static table (RFC 7541, Appendix A), extracted from the RFC's text;
/// index 1 is `static_table[0]`.
pub const static_table = [61]Header{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

/// The size an entry takes in the dynamic table (RFC 7541, 4.1).
fn entrySize(name: []const u8, value: []const u8) usize {
    return name.len + value.len + 32;
}

pub const Decoder = struct {
    gpa: Allocator,
    /// Newest entry last; each entry's strings are one allocation.
    entries: std.ArrayList(Entry) = .empty,
    size: usize = 0,
    /// The table size the decoder currently allows (changed by size
    /// updates in header blocks, at most `max_size`).
    limit: usize,
    /// What we advertised as `SETTINGS_HEADER_TABLE_SIZE`.
    max_size: usize,

    const Entry = struct { bytes: []u8, name_len: usize };

    pub fn init(gpa: Allocator, max_size: usize) Decoder {
        return .{ .gpa = gpa, .limit = max_size, .max_size = max_size };
    }

    pub fn deinit(d: *Decoder) void {
        for (d.entries.items) |e| d.gpa.free(e.bytes);
        d.entries.deinit(d.gpa);
    }

    fn get(d: *const Decoder, index: u64) Error!Header {
        if (index == 0) return error.Compression;
        if (index <= static_table.len) return static_table[index - 1];
        const dynamic = index - static_table.len;
        if (dynamic > d.entries.items.len) return error.Compression;
        const e = d.entries.items[d.entries.items.len - dynamic];
        return .{ .name = e.bytes[0..e.name_len], .value = e.bytes[e.name_len..] };
    }

    fn evictTo(d: *Decoder, limit: usize) void {
        var drop: usize = 0;
        while (d.size > limit) : (drop += 1) {
            const e = d.entries.items[drop];
            d.size -= e.bytes.len + 32;
            d.gpa.free(e.bytes);
        }
        if (drop > 0) d.entries.replaceRangeAssumeCapacity(0, drop, &.{});
    }

    fn add(d: *Decoder, name: []const u8, value: []const u8) Allocator.Error!void {
        const size = entrySize(name, value);
        if (size > d.limit) {
            // An entry larger than the table empties it (RFC 7541, 4.4).
            d.evictTo(0);
            return;
        }
        d.evictTo(d.limit - size);
        const bytes = try d.gpa.alloc(u8, name.len + value.len);
        errdefer d.gpa.free(bytes);
        @memcpy(bytes[0..name.len], name);
        @memcpy(bytes[name.len..], value);
        try d.entries.append(d.gpa, .{ .bytes = bytes, .name_len = name.len });
        d.size += size;
    }

    /// Decodes one header block into `out`; names and values are copied
    /// into `arena`. `max_list` bounds the decoded list (names, values and
    /// 32 bytes per field, as `SETTINGS_MAX_HEADER_LIST_SIZE` counts): a
    /// longer list is still decoded to its end, so the dynamic table stays
    /// in step with the peer's, and then fails with `HeaderListTooLarge`
    /// (a stream error, not a connection error).
    pub fn decode(d: *Decoder, arena: Allocator, block: []const u8, out: *std.ArrayList(Header), max_list: usize) (Error || Allocator.Error)!void {
        var pos: usize = 0;
        var list_size: usize = 0;
        var fields_seen = false;
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(d.gpa);
        while (pos < block.len) {
            const b = block[pos];
            if (b & 0x80 != 0) {
                const h = try d.get(try integer(block, &pos, 7));
                try emit(arena, out, h, &list_size, max_list);
                fields_seen = true;
            } else if (b & 0xe0 == 0x20) {
                // A size update is allowed only before the first field.
                if (fields_seen) return error.Compression;
                const size = try integer(block, &pos, 5);
                if (size > d.max_size) return error.Compression;
                d.limit = @intCast(size);
                d.evictTo(d.limit);
            } else {
                const indexing = b & 0xc0 == 0x40;
                const prefix: u3 = if (indexing) 6 else 4;
                const name_index = try integer(block, &pos, prefix);
                scratch.clearRetainingCapacity();
                var name: []const u8 = undefined;
                var name_from_scratch = false;
                if (name_index == 0) {
                    try string(d.gpa, block, &pos, &scratch);
                    name_from_scratch = true;
                } else {
                    name = (try d.get(name_index)).name;
                }
                const name_len = scratch.items.len;
                try string(d.gpa, block, &pos, &scratch);
                if (name_from_scratch) name = scratch.items[0..name_len];
                const value = scratch.items[name_len..];
                const h: Header = .{ .name = name, .value = value };
                try emit(arena, out, h, &list_size, max_list);
                if (indexing) try d.add(h.name, h.value);
                fields_seen = true;
            }
        }
        if (list_size > max_list) return error.HeaderListTooLarge;
    }
};

fn emit(arena: Allocator, out: *std.ArrayList(Header), h: Header, list_size: *usize, max_list: usize) Allocator.Error!void {
    list_size.* += entrySize(h.name, h.value);
    if (list_size.* > max_list) return;
    try out.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
}

/// An integer with an N-bit prefix (RFC 7541, 5.1), at most 2^32 - 1.
fn integer(block: []const u8, pos: *usize, prefix: u3) Error!u64 {
    const mask: u8 = (@as(u8, 1) << prefix) - 1;
    var value: u64 = block[pos.*] & mask;
    pos.* += 1;
    if (value < mask) return value;
    var shift: u6 = 0;
    while (true) {
        if (pos.* == block.len) return error.Compression;
        const b = block[pos.*];
        pos.* += 1;
        value += @as(u64, b & 0x7f) << shift;
        if (value > std.math.maxInt(u32)) return error.Compression;
        if (b & 0x80 == 0) return value;
        shift += 7;
        if (shift > 28) return error.Compression;
    }
}

/// A string literal (RFC 7541, 5.2), appended to `out`.
fn string(gpa: Allocator, block: []const u8, pos: *usize, out: *std.ArrayList(u8)) (Error || Allocator.Error)!void {
    if (pos.* == block.len) return error.Compression;
    const huff = block[pos.*] & 0x80 != 0;
    const len = try integer(block, pos, 7);
    if (len > block.len - pos.*) return error.Compression;
    const bytes = block[pos.*..][0..@intCast(len)];
    pos.* += bytes.len;
    if (huff) {
        huffman.decode(gpa, out, bytes) catch |err| switch (err) {
            error.InvalidHuffman => return error.Compression,
            error.OutOfMemory => return error.OutOfMemory,
        };
    } else try out.appendSlice(gpa, bytes);
}

/// Writes header fields as literals without indexing.
pub const Encoder = struct {
    pub fn header(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) Allocator.Error!void {
        const index = nameIndex(name);
        try writeInteger(gpa, out, 0x00, 4, index);
        if (index == 0) try writeString(gpa, out, name);
        try writeString(gpa, out, value);
    }

    /// `:status 200` and the like, as an indexed field when the static
    /// table has the pair.
    pub fn indexed(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) Allocator.Error!void {
        for (static_table, 1..) |h, i| {
            if (std.mem.eql(u8, h.name, name) and std.mem.eql(u8, h.value, value)) {
                return writeInteger(gpa, out, 0x80, 7, i);
            }
        }
        try header(gpa, out, name, value);
    }
};

fn nameIndex(name: []const u8) usize {
    for (static_table, 1..) |h, i| {
        if (std.mem.eql(u8, h.name, name)) return i;
    }
    return 0;
}

fn writeInteger(gpa: Allocator, out: *std.ArrayList(u8), flags: u8, comptime prefix: u4, value: usize) Allocator.Error!void {
    const mask: usize = (1 << prefix) - 1;
    if (value < mask) return out.append(gpa, flags | @as(u8, @intCast(value)));
    try out.append(gpa, flags | @as(u8, @intCast(mask)));
    var v = value - mask;
    while (v >= 0x80) : (v >>= 7) try out.append(gpa, @as(u8, @truncate(v)) | 0x80);
    try out.append(gpa, @intCast(v));
}

fn writeString(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try writeInteger(gpa, out, 0x00, 7, s.len);
    try out.appendSlice(gpa, s);
}

const testing = std.testing;

fn expectBlock(d: *Decoder, block: []const u8, expected: []const Header, table_size: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var out: std.ArrayList(Header) = .empty;
    try d.decode(arena_state.allocator(), block, &out, 16384);
    try testing.expectEqual(expected.len, out.items.len);
    for (expected, out.items) |e, h| {
        try testing.expectEqualStrings(e.name, h.name);
        try testing.expectEqualStrings(e.value, h.value);
    }
    try testing.expectEqual(table_size, d.size);
}

fn hex(comptime s: []const u8) *const [hexLen(s)]u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [hexLen(s)]u8 = undefined;
        var n = 0;
        var i = 0;
        while (i < s.len) {
            if (s[i] == ' ') {
                i += 1;
                continue;
            }
            out[n] = std.fmt.parseInt(u8, s[i..][0..2], 16) catch unreachable;
            n += 1;
            i += 2;
        }
        const final = out;
        break :blk &final;
    };
}

fn hexLen(comptime s: []const u8) usize {
    var n = 0;
    for (s) |c| {
        if (c != ' ') n += 1;
    }
    return n / 2;
}

test "RFC 7541 C.2: literal fields" {
    var d: Decoder = .init(testing.allocator, 4096);
    defer d.deinit();
    // C.2.1 literal with indexing
    try expectBlock(&d, hex("400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572"), &.{.{ .name = "custom-key", .value = "custom-header" }}, 55);
    // C.2.2 literal without indexing
    try expectBlock(&d, hex("040c 2f73 616d 706c 652f 7061 7468"), &.{.{ .name = ":path", .value = "/sample/path" }}, 55);
    // C.2.3 never indexed
    try expectBlock(&d, hex("1008 7061 7373 776f 7264 0673 6563 7265 74"), &.{.{ .name = "password", .value = "secret" }}, 55);
    // C.2.4 indexed
    try expectBlock(&d, hex("82"), &.{.{ .name = ":method", .value = "GET" }}, 55);
}

test "RFC 7541 C.3 and C.4: requests with and without Huffman" {
    inline for (.{
        .{ hex("8286 8441 0f77 7777 2e65 7861 6d70 6c65 2e63 6f6d"), hex("8286 84be 5808 6e6f 2d63 6163 6865"), hex("8287 85bf 400a 6375 7374 6f6d 2d6b 6579 0c63 7573 746f 6d2d 7661 6c75 65") },
        .{ hex("8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff"), hex("8286 84be 5886 a8eb 1064 9cbf"), hex("8287 85bf 4088 25a8 49e9 5ba9 7d7f 8925 a849 e95b b8e8 b4bf") },
    }) |blocks| {
        var d: Decoder = .init(testing.allocator, 4096);
        defer d.deinit();
        try expectBlock(&d, blocks[0], &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":path", .value = "/" },
            .{ .name = ":authority", .value = "www.example.com" },
        }, 57);
        try expectBlock(&d, blocks[1], &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":path", .value = "/" },
            .{ .name = ":authority", .value = "www.example.com" },
            .{ .name = "cache-control", .value = "no-cache" },
        }, 110);
        try expectBlock(&d, blocks[2], &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/index.html" },
            .{ .name = ":authority", .value = "www.example.com" },
            .{ .name = "custom-key", .value = "custom-value" },
        }, 164);
    }
}

test "RFC 7541 C.5: eviction in a table of 256 bytes" {
    var d: Decoder = .init(testing.allocator, 256);
    defer d.deinit();
    try expectBlock(&d, hex("4803 3330 3258 0770 7269 7661 7465 611d 4d6f 6e2c 2032 3120 4f63 7420 3230 3133 2032 303a 3133 3a32 3120 474d 546e 1768 7474 7073 3a2f 2f77 7777 2e65 7861 6d70 6c65 2e63 6f6d"), &.{
        .{ .name = ":status", .value = "302" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
    }, 222);
    try expectBlock(&d, hex("4803 3330 37c1 c0bf"), &.{
        .{ .name = ":status", .value = "307" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
    }, 222);
    try expectBlock(&d, hex("88c1 611d 4d6f 6e2c 2032 3120 4f63 7420 3230 3133 2032 303a 3133 3a32 3220 474d 54c0 5a04 677a 6970 7738 666f 6f3d 4153 444a 4b48 514b 425a 584f 5157 454f 5049 5541 5851 5745 4f49 553b 206d 6178 2d61 6765 3d33 3630 303b 2076 6572 7369 6f6e 3d31"), &.{
        .{ .name = ":status", .value = "200" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:22 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
        .{ .name = "content-encoding", .value = "gzip" },
        .{ .name = "set-cookie", .value = "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1" },
    }, 215);
}

test "RFC 7541 C.6: Huffman-coded responses with eviction" {
    var d: Decoder = .init(testing.allocator, 256);
    defer d.deinit();
    try expectBlock(&d, hex("4882 6402 5885 aec3 771a 4b61 96d0 7abe 9410 54d4 44a8 2005 9504 0b81 66e0 82a6 2d1b ff6e 919d 29ad 1718 63c7 8f0b 97c8 e9ae 82ae 43d3"), &.{
        .{ .name = ":status", .value = "302" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
    }, 222);
    try expectBlock(&d, hex("4883 640e ffc1 c0bf"), &.{
        .{ .name = ":status", .value = "307" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
    }, 222);
    try expectBlock(&d, hex("88c1 6196 d07a be94 1054 d444 a820 0595 040b 8166 e084 a62d 1bff c05a 839b d9ab 77ad 94e7 821d d7f2 e6c7 b335 dfdf cd5b 3960 d5af 2708 7f36 72c1 ab27 0fb5 291f 9587 3160 65c0 03ed 4ee5 b106 3d50 07"), &.{
        .{ .name = ":status", .value = "200" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:22 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
        .{ .name = "content-encoding", .value = "gzip" },
        .{ .name = "set-cookie", .value = "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1" },
    }, 215);
}

test "size updates and errors" {
    var d: Decoder = .init(testing.allocator, 4096);
    defer d.deinit();
    try expectBlock(&d, hex("400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572"), &.{.{ .name = "custom-key", .value = "custom-header" }}, 55);
    // A size update to 0 empties the table.
    try expectBlock(&d, hex("20"), &.{}, 0);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: std.ArrayList(Header) = .empty;
    const bad = [_][]const u8{
        hex("be"), // index 62 into an empty dynamic table
        hex("80"), // index 0
        hex("3fe2 1f"), // size update to 4097, above the maximum
        hex("82 20"), // size update after a field
        hex("400a 6375"), // string cut short
        hex("4081 ff00"), // invalid Huffman (EOS padding too long)
        hex("ff ff ff ff ff 0f"), // integer above 2^32
    };
    for (bad) |block| try testing.expectError(error.Compression, d.decode(a, block, &out, 16384));
    // Too large: decoded to the end anyway, so the entry is in the table.
    var fresh: Decoder = .init(testing.allocator, 4096);
    defer fresh.deinit();
    try testing.expectError(error.HeaderListTooLarge, fresh.decode(a, hex("400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572"), &out, 40));
    try testing.expectEqual(@as(usize, 55), fresh.size);
}

test "the encoder's output decodes" {
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(testing.allocator);
    try Encoder.indexed(testing.allocator, &block, ":status", "200");
    try Encoder.header(testing.allocator, &block, "content-type", "application/grpc");
    try Encoder.header(testing.allocator, &block, "grpc-status", "0");
    try Encoder.header(testing.allocator, &block, "x-long", "v");
    var long: [300]u8 = undefined;
    @memset(&long, 'x');
    try Encoder.header(testing.allocator, &block, "x-longer", &long);
    try testing.expectEqual(@as(u8, 0x88), block.items[0]);
    var d: Decoder = .init(testing.allocator, 4096);
    defer d.deinit();
    try expectBlock(&d, block.items, &.{
        .{ .name = ":status", .value = "200" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "grpc-status", .value = "0" },
        .{ .name = "x-long", .value = "v" },
        .{ .name = "x-longer", .value = &long },
    }, 0);
}

fn fuzzDecoder(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var d: Decoder = .init(testing.allocator, 256);
    defer d.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var out: std.ArrayList(Header) = .empty;
    // Two blocks from one input, so the dynamic table carries over.
    const half = input.len / 2;
    d.decode(arena_state.allocator(), input[0..half], &out, 4096) catch {};
    d.decode(arena_state.allocator(), input[half..], &out, 4096) catch {};
    try testing.expect(d.size <= d.max_size);
}

test "fuzz: HPACK decoder" {
    try testing.fuzz({}, fuzzDecoder, .{ .corpus = &.{
        hex("8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff8286 84be 5886 a8eb 1064 9cbf"),
        hex("4803 3330 3258 0770 7269 7661 7465 611d 4d6f 6e2c 2032 3120 4f63 7420 3230 3133 2032 303a 3133 3a32 3120 474d 546e 1768 7474 7073 3a2f 2f77 7777 2e65 7861 6d70 6c65 2e63 6f6d"),
        hex("3fe1 0140 0a63 7573 746f 6d2d 6b65 790d 6375 7374 6f6d 2d68 6561 6465 72"),
    } });
}
