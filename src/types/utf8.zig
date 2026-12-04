//! Tolerant UTF-8 stepping for string functions. A `VARCHAR` from a Parquet
//! file may hold invalid UTF-8: every byte that does not start a valid
//! sequence counts as one character of its own and is kept as it is
//! (design D9 of like-and-string-functions), so nothing here fails.

const std = @import("std");

/// One character at a position: its code point (null for an invalid byte)
/// and its length in bytes.
pub const Char = struct { cp: ?u21, len: u3 };

/// The character that starts at byte `i` (`i < s.len`).
pub fn next(s: []const u8, i: usize) Char {
    const lead = s[i];
    if (lead < 0x80) return .{ .cp = lead, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(lead) catch return .{ .cp = null, .len = 1 };
    if (i + len > s.len) return .{ .cp = null, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i..][0..len]) catch return .{ .cp = null, .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// The longest string value: 1 GiB, PostgreSQL's limit for a text value.
/// Functions whose result grows fail with `TooLong` above it before
/// allocating.
pub const max_len: usize = 1 << 30;

/// The number of bytes `cp` takes in UTF-8.
pub fn encodedLen(cp: u21) u3 {
    if (cp < 0x80) return 1;
    if (cp < 0x800) return 2;
    if (cp < 0x10000) return 3;
    return 4;
}

/// Writes `cp` into `out` (at least `encodedLen(cp)` bytes) and returns
/// its length. Callers pass valid code points (no surrogates).
pub fn encode(cp: u21, out: []u8) u3 {
    const len = encodedLen(cp);
    switch (len) {
        1 => out[0] = @intCast(cp),
        2 => {
            out[0] = @intCast(0xC0 | (cp >> 6));
            out[1] = @intCast(0x80 | (cp & 0x3F));
        },
        3 => {
            out[0] = @intCast(0xE0 | (cp >> 12));
            out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            out[2] = @intCast(0x80 | (cp & 0x3F));
        },
        else => {
            out[0] = @intCast(0xF0 | (cp >> 18));
            out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
            out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            out[3] = @intCast(0x80 | (cp & 0x3F));
        },
    }
    return len;
}

/// The number of characters of `s`.
pub fn count(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += next(s, i).len;
    return n;
}

/// The byte offset of character `chars` (0-based) of `s`, or `s.len` if
/// `s` has fewer characters.
pub fn offset(s: []const u8, chars: usize) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < chars) : (n += 1) i += next(s, i).len;
    return i;
}

/// The byte offset where the last `chars` characters of `s` start (0 if
/// `s` has fewer). Walks forward, since invalid bytes make stepping
/// backwards ambiguous.
pub fn offsetFromEnd(s: []const u8, chars: usize) usize {
    const total = count(s);
    return if (chars >= total) 0 else offset(s, total - chars);
}

test "valid and invalid sequences" {
    try std.testing.expectEqual(Char{ .cp = 'a', .len = 1 }, next("a", 0));
    try std.testing.expectEqual(Char{ .cp = 0xE9, .len = 2 }, next("é", 0));
    try std.testing.expectEqual(Char{ .cp = 0x65E5, .len = 3 }, next("日", 0));
    try std.testing.expectEqual(Char{ .cp = null, .len = 1 }, next("\xC3", 0));
    try std.testing.expectEqual(Char{ .cp = null, .len = 1 }, next("\xFF", 0));
    try std.testing.expectEqual(Char{ .cp = null, .len = 1 }, next("\xED\xA0\x80", 0)); // surrogate
    try std.testing.expectEqual(@as(usize, 5), count("héllo"));
    try std.testing.expectEqual(@as(usize, 3), count("a\xC3b"));
    try std.testing.expectEqual(@as(usize, 3), offset("héllo", 2));
    try std.testing.expectEqual(@as(usize, 6), offset("héllo", 9));
    try std.testing.expectEqual(@as(usize, 3), offsetFromEnd("héllo", 3));
    try std.testing.expectEqual(@as(usize, 0), offsetFromEnd("ab", 3));
}

test "encode agrees with std" {
    for ([_]u21{ 0, 'a', 0x7F, 0x80, 0xE9, 0x7FF, 0x800, 0x65E5, 0xFFFF, 0x10000, 0x10FFFF }) |cp| {
        var mine: [4]u8 = undefined;
        var theirs: [4]u8 = undefined;
        const n = encode(cp, &mine);
        const m = try std.unicode.utf8Encode(cp, &theirs);
        try std.testing.expectEqualSlices(u8, theirs[0..m], mine[0..n]);
    }
}
