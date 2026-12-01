//! Dictionary indices (design D4 of zig-parquet-encodings): a data page in
//! `PLAIN_DICTIONARY` or `RLE_DICTIONARY` holds a one-byte bit width (at
//! most 32) and then `RLE`/bit-packed hybrid indices into the column
//! chunk's dictionary. The dictionary itself is decoded once per chunk by
//! the column reader (`file.zig`), with the `PLAIN` decoder, into the
//! column's output layout. Input is untrusted: a bad width or an index
//! beyond the dictionary is `error.Invalid`.
const std = @import("std");
const levels = @import("levels.zig");

pub const Error = levels.Error;

pub const Indices = struct {
    decoder: levels.Decoder,
    /// The dictionary's number of entries.
    len: u32,

    pub fn init(bytes: []const u8, len: u32) Error!Indices {
        // A page of only NULLs may hold no indices at all.
        if (bytes.len == 0) return .{ .decoder = try .init(&.{}, 0), .len = len };
        if (bytes[0] > 32) return error.Invalid;
        return .{ .decoder = try .init(bytes[1..], @intCast(bytes[0])), .len = len };
    }

    /// The next index, below the dictionary's length.
    pub fn next(i: *Indices) Error!u32 {
        const v = try i.decoder.next();
        if (v >= i.len) return error.Invalid;
        return v;
    }
};

// Tests

const testing = std.testing;

test "indices: RLE and bit-packed runs, bounds" {
    // Width 2: RLE run of 3 x 2, then a bit-packed group 0..3,0..3.
    var i: Indices = try .init(&.{ 2, 0x06, 0x02, 0x03, 0xe4, 0xe4 }, 4);
    for ([_]u32{ 2, 2, 2, 0, 1, 2, 3, 0, 1, 2, 3 }) |e| try testing.expectEqual(e, try i.next());
    // Index 3 in a dictionary of 3 entries.
    var out: Indices = try .init(&.{ 2, 0x02, 0x03 }, 3);
    try testing.expectError(error.Invalid, out.next());
    // Width 0: every index is 0 (ARROW-GH-43605 writes this).
    var zero: Indices = try .init(&.{ 0, 0x08 }, 1);
    for (0..4) |_| try testing.expectEqual(0, try zero.next());
    try testing.expectError(error.Invalid, Indices.init(&.{ 33, 0x02, 0 }, 3));
    // No bytes: no indices.
    var none: Indices = try .init(&.{}, 3);
    try testing.expectError(error.Invalid, none.next());
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    if (input.len < 2) return;
    var i = Indices.init(input[2..], input[0] | @as(u32, input[1]) << 8) catch return;
    for (0..4096) |_| {
        const v = i.next() catch return;
        try testing.expect(v < i.len);
    }
}

test "fuzz: decoding arbitrary indices never panics" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        &.{ 4, 0, 2, 0x06, 0x02, 0x03, 0xe4, 0xe4 },
        &.{ 1, 0, 0, 0x08 },
    } });
}
