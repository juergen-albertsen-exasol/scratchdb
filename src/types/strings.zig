//! String functions over UTF-8 slices (design D5 of
//! like-and-string-functions). Positions and lengths count characters
//! (code points; an invalid byte counts as one, see `utf8.zig`). Results
//! that are part of an argument are slices of it; others are allocated in
//! `gpa` (the batch arena), after their length is measured with checked
//! arithmetic: above `utf8.max_len` they fail with `TooLong` before
//! anything is allocated.

const std = @import("std");
const utf8 = @import("utf8.zig");
const case = @import("case.zig");

pub const Error = error{
    OutOfMemory,
    /// The result would be longer than `utf8.max_len` bytes.
    TooLong,
    /// A negative `substring` length or an `overlay` start below 1.
    NegativeLength,
    /// `split_part` with field 0.
    FieldPosition,
    /// `chr` of 0, a negative number, a surrogate or a number above U+10FFFF.
    InvalidCodePoint,
};

fn checkLen(len: u128) Error!usize {
    if (len > utf8.max_len) return error.TooLong;
    return @intCast(len);
}

/// Characters `from` to `to - 1` (1-based, may lie outside `s`).
fn charRange(s: []const u8, from: i128, to: i128) []const u8 {
    const begin: i128 = @max(from, 1);
    if (to <= begin) return "";
    const b = utf8.offset(s, @intCast(@min(begin - 1, s.len)));
    const rest = s[b..];
    const n: usize = @intCast(@min(to - begin, rest.len));
    return rest[0..utf8.offset(rest, n)];
}

// --- substrings ---

/// `substring(s, start[, length])`, as the SQL standard defines it.
pub fn substring(s: []const u8, start: i64, length: ?i64) Error![]const u8 {
    if (length) |n| {
        if (n < 0) return error.NegativeLength;
        return charRange(s, start, @as(i128, start) + n);
    }
    return charRange(s, start, std.math.maxInt(i128));
}

/// `left(s, n)`: the first `n` characters; all but the last `|n|` for a
/// negative `n`.
pub fn left(s: []const u8, n: i64) []const u8 {
    if (n >= 0) return s[0..utf8.offset(s, @intCast(@min(n, s.len)))];
    const drop: usize = @intCast(@min(@abs(n), s.len));
    return s[0..utf8.offsetFromEnd(s, drop)];
}

/// `right(s, n)`: the last `n` characters; all but the first `|n|` for a
/// negative `n`.
pub fn right(s: []const u8, n: i64) []const u8 {
    if (n >= 0) return s[utf8.offsetFromEnd(s, @intCast(@min(n, s.len)))..];
    const drop: usize = @intCast(@min(@abs(n), s.len));
    return s[utf8.offset(s, drop)..];
}

/// `overlay(s PLACING r FROM start [FOR length])`: `substring(s, 1, start
/// - 1) || r || substring(s, start + length)`; `length` defaults to the
/// length of `r`.
pub fn overlay(gpa: std.mem.Allocator, s: []const u8, r: []const u8, start: i64, length: ?i64) Error![]const u8 {
    if (start < 1) return error.NegativeLength;
    const n: i128 = length orelse @intCast(utf8.count(r));
    const head = charRange(s, 1, start);
    const tail = charRange(s, @as(i128, start) + n, std.math.maxInt(i128));
    const len = try checkLen(@as(u128, head.len) + r.len + tail.len);
    const out = try gpa.alloc(u8, len);
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..][0..r.len], r);
    @memcpy(out[head.len + r.len ..], tail);
    return out;
}

/// `split_part(s, delimiter, field)`: the `field`-th part (from the end
/// when negative), `""` when there is none. An empty delimiter leaves `s`
/// as one part.
pub fn splitPart(s: []const u8, delimiter: []const u8, field: i64) Error![]const u8 {
    if (field == 0) return error.FieldPosition;
    if (delimiter.len == 0) return if (field == 1 or field == -1) s else "";
    const parts: i128 = @as(i128, std.mem.count(u8, s, delimiter)) + 1;
    const index: i128 = if (field > 0) field - 1 else parts + field;
    if (index < 0 or index >= parts) return "";
    var it = std.mem.splitSequence(u8, s, delimiter);
    var k: i128 = 0;
    while (it.next()) |part| : (k += 1) {
        if (k == index) return part;
    }
    return "";
}

// --- searching ---

/// `strpos(s, x)`: the position of the first `x` in `s` in characters, 0
/// if there is none, 1 for an empty `x`.
pub fn strpos(s: []const u8, x: []const u8) i64 {
    const at = std.mem.indexOf(u8, s, x) orelse return 0;
    return @intCast(utf8.count(s[0..at]) + 1);
}

pub fn startsWith(s: []const u8, x: []const u8) bool {
    return std.mem.startsWith(u8, s, x);
}

pub fn endsWith(s: []const u8, x: []const u8) bool {
    return std.mem.endsWith(u8, s, x);
}

pub fn contains(s: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, s, x) != null;
}

// --- trimming and padding ---

/// Whether the character `ch` is one of the characters of `set`.
fn inSet(set: []const u8, ch: []const u8) bool {
    var i: usize = 0;
    while (i < set.len) {
        const len = utf8.next(set, i).len;
        if (std.mem.eql(u8, set[i..][0..len], ch)) return true;
        i += len;
    }
    return false;
}

pub const Side = enum { both, leading, trailing };

/// `btrim`, `ltrim`, `rtrim`: `s` without the characters of `set` at the
/// start, the end or both.
pub fn trim(s: []const u8, set: []const u8, side: Side) []const u8 {
    var i: usize = 0;
    if (side != .trailing) {
        while (i < s.len) {
            const len = utf8.next(s, i).len;
            if (!inSet(set, s[i..][0..len])) break;
            i += len;
        }
    }
    if (side == .leading) return s[i..];
    var end = i;
    var j = i;
    while (j < s.len) {
        const len = utf8.next(s, j).len;
        j += len;
        if (!inSet(set, s[j - len .. j])) end = j;
    }
    return s[i..end];
}

/// `lpad`/`rpad(s, n, fill)`: `s` filled to `n` characters with `fill`
/// repeated, or cut to `n` (`max(n, 0)`, also for an empty `fill`).
pub fn pad(gpa: std.mem.Allocator, s: []const u8, n: i64, fill: []const u8, at_left: bool) Error![]const u8 {
    if (n < 1) return "";
    const have = utf8.count(s);
    const want: u64 = @intCast(n);
    if (want <= have) return s[0..utf8.offset(s, @intCast(want))];
    if (fill.len == 0) return s;
    const need = want - have;
    const fill_chars = utf8.count(fill);
    const whole = need / fill_chars;
    const part = utf8.offset(fill, @intCast(need % fill_chars));
    const fill_len = @as(u128, whole) * fill.len + part;
    const len = try checkLen(fill_len + s.len);
    const out = try gpa.alloc(u8, len);
    const filled = if (at_left) out[0 .. len - s.len] else out[s.len..];
    var o: usize = 0;
    while (o + fill.len <= filled.len) : (o += fill.len) @memcpy(filled[o..][0..fill.len], fill);
    @memcpy(filled[o..], fill[0 .. filled.len - o]);
    @memcpy(if (at_left) out[len - s.len ..] else out[0..s.len], s);
    return out;
}

/// `repeat(s, n)`: `s` `n` times, `""` for `n` below 1.
pub fn repeat(gpa: std.mem.Allocator, s: []const u8, n: i64) Error![]const u8 {
    if (n < 1 or s.len == 0) return "";
    const len = try checkLen(@as(u128, s.len) * @as(u64, @intCast(n)));
    const out = try gpa.alloc(u8, len);
    var o: usize = 0;
    while (o < len) : (o += s.len) @memcpy(out[o..][0..s.len], s);
    return out;
}

// --- building and changing ---

/// `replace(s, from, to)`: every `from` in `s` replaced by `to`; an empty
/// `from` replaces nothing.
pub fn replace(gpa: std.mem.Allocator, s: []const u8, from: []const u8, to: []const u8) Error![]const u8 {
    if (from.len == 0) return s;
    const n = std.mem.count(u8, s, from);
    if (n == 0) return s;
    const len = try checkLen(@as(u128, s.len) - @as(u128, n) * from.len + @as(u128, n) * to.len);
    const out = try gpa.alloc(u8, len);
    _ = std.mem.replace(u8, s, from, to, out);
    return out;
}

/// The `k`-th character (0-based) of `s`, if any.
fn charAt(s: []const u8, k: usize) ?[]const u8 {
    const at = utf8.offset(s, k);
    if (at >= s.len) return null;
    return s[at..][0..utf8.next(s, at).len];
}

/// The index of the first character of `set` equal to `ch`.
fn indexInSet(set: []const u8, ch: []const u8) ?usize {
    var i: usize = 0;
    var k: usize = 0;
    while (i < set.len) : (k += 1) {
        const len = utf8.next(set, i).len;
        if (std.mem.eql(u8, set[i..][0..len], ch)) return k;
        i += len;
    }
    return null;
}

/// `translate(s, from, to)`: every character of `s` found in `from`
/// becomes the character at the same position in `to`, or is dropped when
/// `to` is shorter.
pub fn translate(gpa: std.mem.Allocator, s: []const u8, from: []const u8, to: []const u8) Error![]const u8 {
    // Measure, then write.
    var len: u128 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i..][0..utf8.next(s, i).len];
        i += ch.len;
        len += if (indexInSet(from, ch)) |k| (if (charAt(to, k)) |t| t.len else 0) else ch.len;
    }
    const out = try gpa.alloc(u8, try checkLen(len));
    var o: usize = 0;
    i = 0;
    while (i < s.len) {
        const ch = s[i..][0..utf8.next(s, i).len];
        i += ch.len;
        const put: []const u8 = if (indexInSet(from, ch)) |k| (charAt(to, k) orelse "") else ch;
        @memcpy(out[o..][0..put.len], put);
        o += put.len;
    }
    return out;
}

/// `reverse(s)`: the characters of `s` in reverse order.
pub fn reverse(gpa: std.mem.Allocator, s: []const u8) Error![]const u8 {
    const out = try gpa.alloc(u8, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const len = utf8.next(s, i).len;
        @memcpy(out[s.len - i - len ..][0..len], s[i..][0..len]);
        i += len;
    }
    return out;
}

/// Whether a character belongs to a word for `initcap`: ASCII letters and
/// digits and every non-ASCII character (design D7).
fn wordChar(ch: utf8.Char) bool {
    const cp = ch.cp orelse return true;
    return cp >= 0x80 or std.ascii.isAlphanumeric(@intCast(cp));
}

/// `initcap(s)`: the first character of every word upper case, the others
/// lower case.
pub fn initcap(gpa: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var len: u128 = 0;
    var in_word = false;
    var i: usize = 0;
    while (i < s.len) {
        const ch = utf8.next(s, i);
        i += ch.len;
        if (ch.cp) |cp| {
            len += utf8.encodedLen(case.map(cp, if (in_word) .lower else .upper));
        } else len += 1;
        in_word = wordChar(ch);
    }
    const out = try gpa.alloc(u8, try checkLen(len));
    var o: usize = 0;
    in_word = false;
    i = 0;
    while (i < s.len) {
        const ch = utf8.next(s, i);
        if (ch.cp) |cp| {
            o += utf8.encode(case.map(cp, if (in_word) .lower else .upper), out[o..]);
        } else {
            out[o] = s[i];
            o += 1;
        }
        i += ch.len;
        in_word = wordChar(ch);
    }
    return out;
}

// --- character codes ---

/// `ascii(s)`: the code point of the first character, 0 for `""` (an
/// invalid byte gives its value).
pub fn ascii(s: []const u8) i64 {
    if (s.len == 0) return 0;
    const ch = utf8.next(s, 0);
    return ch.cp orelse s[0];
}

/// `chr(n)`: the character with code point `n`.
pub fn chr(gpa: std.mem.Allocator, n: i64) Error![]const u8 {
    if (n <= 0 or n > 0x10FFFF or (n >= 0xD800 and n <= 0xDFFF)) return error.InvalidCodePoint;
    const cp: u21 = @intCast(n);
    const out = try gpa.alloc(u8, utf8.encodedLen(cp));
    _ = utf8.encode(cp, out);
    return out;
}

// --- tests ---

const testing = std.testing;

test "substring" {
    try testing.expectEqualStrings("ell", try substring("hello", 2, 3));
    try testing.expectEqualStrings("ello", try substring("hello", 2, null));
    try testing.expectEqualStrings("本", try substring("日本語", 2, 1));
    try testing.expectEqualStrings("h", try substring("hello", 0, 2));
    try testing.expectEqualStrings("h", try substring("hello", -1, 3));
    try testing.expectEqualStrings("lo", try substring("hello", 4, 10));
    try testing.expectEqualStrings("", try substring("hello", 9, null));
    try testing.expectEqualStrings("", try substring("hello", 2, 0));
    try testing.expectEqualStrings("", try substring("hello", std.math.minInt(i64), std.math.maxInt(i64)));
    try testing.expectEqualStrings("hello", try substring("hello", -5, std.math.maxInt(i64)));
    try testing.expectEqualStrings("", try substring("hello", std.math.maxInt(i64), std.math.maxInt(i64)));
    try testing.expectError(error.NegativeLength, substring("hello", 2, -1));
}

test "left and right" {
    try testing.expectEqualStrings("hé", left("héllo", 2));
    try testing.expectEqualStrings("lo", right("hello", 2));
    try testing.expectEqualStrings("hel", left("hello", -2));
    try testing.expectEqualStrings("llo", right("hello", -2));
    try testing.expectEqualStrings("abc", right("abc", 5));
    try testing.expectEqualStrings("", left("hello", -10));
    try testing.expectEqualStrings("", right("hello", std.math.minInt(i64)));
    try testing.expectEqualStrings("hello", left("hello", std.math.maxInt(i64)));
}

test "overlay" {
    const a = testing.allocator;
    const cases = [_]struct { s: []const u8, r: []const u8, start: i64, n: ?i64, want: []const u8 }{
        .{ .s = "hello", .r = "XX", .start = 2, .n = 3, .want = "hXXo" },
        .{ .s = "hello", .r = "XX", .start = 2, .n = null, .want = "hXXlo" },
        .{ .s = "hello", .r = "XX", .start = 9, .n = 1, .want = "helloXX" },
        .{ .s = "日本語", .r = "x", .start = 2, .n = 1, .want = "日x語" },
    };
    for (cases) |c| {
        const got = try overlay(a, c.s, c.r, c.start, c.n);
        defer a.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
    try testing.expectError(error.NegativeLength, overlay(a, "hello", "XX", 0, 1));
}

test "split_part" {
    try testing.expectEqualStrings("b", try splitPart("a,b,c", ",", 2));
    try testing.expectEqualStrings("c", try splitPart("a,b,c", ",", -1));
    try testing.expectEqualStrings("a", try splitPart("a,b,c", ",", -3));
    try testing.expectEqualStrings("", try splitPart("a,b,c", ",", -4));
    try testing.expectEqualStrings("", try splitPart("a,b", ",", 5));
    try testing.expectEqualStrings("a,b", try splitPart("a,b", "", 1));
    try testing.expectEqualStrings("", try splitPart("a,b", "", 2));
    try testing.expectEqualStrings("", try splitPart("", ",", 1));
    try testing.expectEqualStrings("b", try splitPart("a::b", "::", 2));
    try testing.expectError(error.FieldPosition, splitPart("a,b", ",", 0));
}

test "searching" {
    try testing.expectEqual(@as(i64, 3), strpos("hello", "l"));
    try testing.expectEqual(@as(i64, 0), strpos("abc", "x"));
    try testing.expectEqual(@as(i64, 1), strpos("abc", ""));
    try testing.expectEqual(@as(i64, 2), strpos("héllo", "é"));
    try testing.expectEqual(@as(i64, 3), strpos("日本語", "語"));
    try testing.expect(startsWith("hello", "he"));
    try testing.expect(!startsWith("hello", "lo"));
    try testing.expect(endsWith("hello", "lo"));
    try testing.expect(contains("hello", "ell"));
    try testing.expect(!contains("hello", "xyz"));
    try testing.expect(startsWith("abc", ""));
}

test "trimming" {
    try testing.expectEqualStrings("a", trim("  a  ", " ", .both));
    try testing.expectEqualStrings("a  ", trim("  a  ", " ", .leading));
    try testing.expectEqualStrings("x", trim("xabba", "ab", .trailing));
    try testing.expectEqualStrings("x", trim("abxba", "ab", .both));
    try testing.expectEqualStrings("a", trim("xyxa", "xy", .leading));
    try testing.expectEqualStrings("", trim("xxx", "x", .both));
    try testing.expectEqualStrings("é", trim("日é日", "日", .both));
    try testing.expectEqualStrings("abc", trim("abc", "", .both));
}

test "padding and repeat" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("007", try pad(a, "7", 3, "0", true));
    try testing.expectEqualStrings("700", try pad(a, "7", 3, "0", false));
    try testing.expectEqualStrings("abhéllo", try pad(a, "héllo", 7, "ab", true));
    try testing.expectEqualStrings("hixyx", try pad(a, "hi", 5, "xy", false));
    try testing.expectEqualStrings("hel", try pad(a, "hello", 3, "0", true));
    try testing.expectEqualStrings("ab", try pad(a, "ab", 5, "", true));
    try testing.expectEqualStrings("", try pad(a, "ab", -1, "x", true));
    try testing.expectEqualStrings("日日a", try pad(a, "a", 3, "日", true));
    try testing.expectError(error.TooLong, pad(a, "a", 2000000000, "x", true));
    try testing.expectError(error.TooLong, pad(a, "a", std.math.maxInt(i64), "日本", false));
    try testing.expectEqualStrings("ababab", try repeat(a, "ab", 3));
    try testing.expectEqualStrings("ééé", try repeat(a, "é", 3));
    try testing.expectEqualStrings("", try repeat(a, "ab", 0));
    try testing.expectEqualStrings("", try repeat(a, "ab", -1));
    try testing.expectEqualStrings("", try repeat(a, "", std.math.maxInt(i64)));
    try testing.expectError(error.TooLong, repeat(a, "ab", 600000000));
    try testing.expectError(error.TooLong, repeat(a, "ab", std.math.maxInt(i64)));
}

test "building and changing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("acac", try replace(a, "abab", "b", "c"));
    try testing.expectEqualStrings("abc", try replace(a, "abc", "", "x"));
    try testing.expectEqualStrings("a日日c", try replace(a, "abc", "b", "日日"));
    try testing.expectEqualStrings("xyc", try translate(a, "abc", "ab", "xy"));
    try testing.expectEqualStrings("xd", try translate(a, "abcd", "abc", "x"));
    try testing.expectEqualStrings("hELLo", try translate(a, "héllo", "él", "EL"));
    try testing.expectEqualStrings("b日a", try reverse(a, "a日b"));
    try testing.expectEqualStrings("", try reverse(a, ""));
    try testing.expectEqualStrings("b\xFFa", try reverse(a, "a\xFFb"));
    try testing.expectEqualStrings("Hello World-Foo_Bar 1abc Été", try initcap(a, "hELLO wORLD-foo_bar 1abc éTÉ"));
    try testing.expectEqualStrings("O'Neil Mcdonald", try initcap(a, "o'neil mcdonald"));
    try testing.expectEqualStrings("«a»", try initcap(a, "«a»"));
}

test "character codes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(i64, 65), ascii("A"));
    try testing.expectEqual(@as(i64, 233), ascii("é"));
    try testing.expectEqual(@as(i64, 0), ascii(""));
    try testing.expectEqual(@as(i64, 0xFF), ascii("\xFF"));
    try testing.expectEqualStrings("A", try chr(a, 65));
    try testing.expectEqualStrings("é", try chr(a, 233));
    try testing.expectEqualStrings("日", try chr(a, 26085));
    for ([_]i64{ 0, -1, 0xD800, 0xDFFF, 0x110000, std.math.minInt(i64) }) |n| {
        try testing.expectError(error.InvalidCodePoint, chr(a, n));
    }
}
