//! `LIKE` and `ILIKE` patterns (design D3 of like-and-string-functions): a
//! pattern compiles into segments split at unescaped `%`, each a list of
//! literal byte runs and counts of `_`. Matching anchors the first segment
//! at the start and the last at the end, and places every middle segment
//! at its leftmost match: segments have a fixed length in characters, so
//! leftmost placement leaves the most text for the rest and no
//! backtracking is needed (O(|s| × |pattern|) at worst).
//!
//! `_` matches one character (code point; an invalid UTF-8 byte counts as
//! one, see `utf8.zig`); literals compare bytes. `ILIKE` lowers the
//! pattern's characters at compile time (the escape character is
//! recognized as written) and the string with `case.mapString`.

const std = @import("std");
const utf8 = @import("utf8.zig");
const case = @import("case.zig");

pub const Error = error{
    OutOfMemory,
    /// The pattern ends with the escape character.
    TrailingEscape,
    /// The `ESCAPE` value has more than one character.
    LongEscape,
};

pub const Item = union(enum) {
    literal: []const u8,
    /// A run of `_`: this many characters.
    any: u32,
};

pub const Segment = []const Item;

pub const Pattern = struct {
    /// The pattern is `segments[0] % segments[1] % ... % segments[k]`.
    segments: []const Segment,
    kind: Kind,
    insensitive: bool,

    pub const Kind = union(enum) {
        /// No `%`, no `_`: equality.
        exact: []const u8,
        /// `abc%`.
        prefix: []const u8,
        /// `%abc`.
        suffix: []const u8,
        /// `%abc%`.
        contains: []const u8,
        /// Only `%`: every string.
        any,
        general,
    };

    /// Whether `s` matches. For an `ILIKE` pattern, `s` must already be
    /// lowered (`lowerString`).
    pub fn matches(pat: *const Pattern, s: []const u8) bool {
        return switch (pat.kind) {
            .exact => |l| std.mem.eql(u8, s, l),
            .prefix => |l| std.mem.startsWith(u8, s, l),
            .suffix => |l| std.mem.endsWith(u8, s, l),
            .contains => |l| std.mem.indexOf(u8, s, l) != null,
            .any => true,
            .general => general(pat.segments, s),
        };
    }

    /// The literal prefix every matching string starts with, and whether
    /// matching is equality with it (row-group pruning, design D6).
    pub fn literalPrefix(pat: *const Pattern) struct { prefix: []const u8, exact: bool } {
        const first = pat.segments[0];
        const prefix: []const u8 = if (first.len > 0 and first[0] == .literal) first[0].literal else "";
        const exact = pat.segments.len == 1 and for (first) |item| {
            if (item == .any) break false;
        } else true;
        return .{ .prefix = prefix, .exact = exact };
    }
};

/// `s` lowered for an `ILIKE` pattern (returns `s` when nothing changes).
pub fn lowerString(gpa: std.mem.Allocator, s: []const u8) case.Error![]const u8 {
    return case.mapString(gpa, s, .lower);
}

/// Compiles `pattern` with the escape character `escape` (`""`: none; the
/// caller passes `"\\"` when there is no `ESCAPE` clause). Allocates in
/// `gpa` (an arena: nothing is freed separately).
pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, escape: []const u8, insensitive: bool) Error!Pattern {
    const esc: ?Char = switch (utf8.count(escape)) {
        0 => null,
        1 => .{ .bytes = escape },
        else => return error.LongEscape,
    };
    // Unescaped (and, for ILIKE, lowered) literal bytes; lowering grows a
    // character by at most one byte (2 → 3), so twice the pattern is enough.
    const bytes = try gpa.alloc(u8, pattern.len * 2);
    var used: usize = 0;
    var segments: std.ArrayList(Segment) = .empty;
    var items: std.ArrayList(Item) = .empty;
    var literal_start: ?usize = null;

    var i: usize = 0;
    while (i < pattern.len) {
        const ch = utf8.next(pattern, i);
        const text = pattern[i..][0..ch.len];
        i += ch.len;
        var literal = text;
        var cp = ch.cp;
        if (esc != null and std.mem.eql(u8, text, esc.?.bytes)) {
            if (i >= pattern.len) return error.TrailingEscape;
            const escaped = utf8.next(pattern, i);
            literal = pattern[i..][0..escaped.len];
            cp = escaped.cp;
            i += escaped.len;
        } else if (text.len == 1 and (text[0] == '%' or text[0] == '_')) {
            if (literal_start) |start| {
                try items.append(gpa, .{ .literal = bytes[start..used] });
                literal_start = null;
            }
            if (text[0] == '%') {
                try segments.append(gpa, try items.toOwnedSlice(gpa));
            } else if (items.items.len > 0 and items.items[items.items.len - 1] == .any) {
                items.items[items.items.len - 1].any += 1;
            } else try items.append(gpa, .{ .any = 1 });
            continue;
        }
        if (literal_start == null) literal_start = used;
        if (insensitive and cp != null) {
            used += utf8.encode(case.lower(cp.?), bytes[used..]);
        } else {
            @memcpy(bytes[used..][0..literal.len], literal);
            used += literal.len;
        }
    }
    if (literal_start) |start| try items.append(gpa, .{ .literal = bytes[start..used] });
    try segments.append(gpa, try items.toOwnedSlice(gpa));
    const segs = try segments.toOwnedSlice(gpa);
    return .{ .segments = segs, .kind = kindOf(segs), .insensitive = insensitive };
}

const Char = struct { bytes: []const u8 };

/// The literal of a segment of one literal item, `""` for an empty one,
/// null otherwise.
fn onlyLiteral(seg: Segment) ?[]const u8 {
    if (seg.len == 0) return "";
    if (seg.len == 1 and seg[0] == .literal) return seg[0].literal;
    return null;
}

fn kindOf(segs: []const Segment) Pattern.Kind {
    for (segs) |seg| {
        if (onlyLiteral(seg) == null) return .general;
    }
    const first = onlyLiteral(segs[0]).?;
    const last = onlyLiteral(segs[segs.len - 1]).?;
    switch (segs.len) {
        1 => return .{ .exact = first },
        2 => {
            if (first.len == 0 and last.len == 0) return .any;
            if (last.len == 0) return .{ .prefix = first };
            if (first.len == 0) return .{ .suffix = last };
            return .general;
        },
        else => {
            for (segs) |seg| {
                if (onlyLiteral(seg).?.len != 0) break;
            } else return .any;
            if (segs.len == 3 and first.len == 0 and last.len == 0) return .{ .contains = onlyLiteral(segs[1]).? };
            return .general;
        },
    }
}

/// Where `seg` ends when it starts at byte `at` of `s`, or null if it does
/// not match there.
fn matchAt(seg: Segment, s: []const u8, at: usize) ?usize {
    var i = at;
    for (seg) |item| switch (item) {
        .literal => |l| {
            if (!std.mem.startsWith(u8, s[i..], l)) return null;
            i += l.len;
        },
        .any => |n| {
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                if (i >= s.len) return null;
                i += utf8.next(s, i).len;
            }
        },
    };
    return i;
}

/// The length of `seg` in characters, if it has a fixed one: literals
/// count their characters.
fn charLength(seg: Segment) usize {
    var n: usize = 0;
    for (seg) |item| n += switch (item) {
        .literal => |l| utf8.count(l),
        .any => |k| k,
    };
    return n;
}

fn general(segs: []const Segment, s: []const u8) bool {
    if (segs.len == 1) return (matchAt(segs[0], s, 0) orelse return false) == s.len;
    var pos = matchAt(segs[0], s, 0) orelse return false;
    for (segs[1 .. segs.len - 1]) |seg| {
        if (seg.len == 0) continue;
        // Leftmost match at a character boundary at or after `pos`.
        while (true) {
            if (matchAt(seg, s, pos)) |end| {
                pos = end;
                break;
            }
            if (pos >= s.len) return false;
            pos += utf8.next(s, pos).len;
        }
    }
    // The last segment ends at the end: it starts its length in characters
    // before it, which must not be before `pos`.
    const last = segs[segs.len - 1];
    const need = charLength(last);
    const rest = s[pos..];
    const have = utf8.count(rest);
    if (have < need) return false;
    const start = pos + utf8.offset(rest, have - need);
    return (matchAt(last, s, start) orelse return false) == s.len;
}

// --- tests ---

const testing = std.testing;

fn like(s: []const u8, p: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pat = try compile(arena.allocator(), p, "\\", false);
    return pat.matches(s);
}

fn ilike(s: []const u8, p: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pat = try compile(arena.allocator(), p, "\\", true);
    return pat.matches(try lowerString(arena.allocator(), s));
}

test "wildcards" {
    try testing.expect(try like("hello", "h%"));
    try testing.expect(try like("hello", "h_llo"));
    try testing.expect(!try like("hello", "h_lo"));
    try testing.expect(try like("hello", "%ll%"));
    try testing.expect(try like("hello", "hello"));
    try testing.expect(!try like("hello", "Hello"));
    try testing.expect(try like("", "%"));
    try testing.expect(!try like("", "_"));
    try testing.expect(try like("aXbXc", "a%b%c"));
    try testing.expect(try like("abcabc", "%b_a%"));
    try testing.expect(!try like("ab", "a%b%b"));
    try testing.expect(try like("aab", "%ab"));
    try testing.expect(try like("ab", "%%%"));
}

test "an underscore is one character" {
    try testing.expect(try like("日本語", "日_語"));
    try testing.expect(try like("héllo", "h_llo"));
    try testing.expect(!try like("héllo", "h__llo"));
    try testing.expect(try like("héllo", "%_llo"));
    try testing.expect(try like("a\xFFb", "a_b")); // an invalid byte is a character
}

test "escapes" {
    try testing.expect(try like("a_b", "a\\_b"));
    try testing.expect(!try like("axb", "a\\_b"));
    try testing.expect(try like("50%", "50\\%"));
    try testing.expect(!try like("500", "50\\%"));
    try testing.expect(try like("a\\b", "a\\\\b"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try compile(a, "a!%b", "!", false)).matches("a%b"));
    try testing.expect(!(try compile(a, "a!%b", "!", false)).matches("axb"));
    try testing.expect((try compile(a, "a\\b", "!", false)).matches("a\\b"));
    try testing.expect((try compile(a, "C:\\dir\\%", "", false)).matches("C:\\dir\\x"));
    try testing.expect((try compile(a, "aé%", "é", false)).matches("a%"));
    try testing.expectError(error.TrailingEscape, compile(a, "a\\", "\\", false));
    try testing.expectError(error.TrailingEscape, compile(a, "a!", "!", false));
    try testing.expectError(error.LongEscape, compile(a, "a%", "xy", false));
}

test "ILIKE lowers both sides" {
    try testing.expect(try ilike("ABC", "abc"));
    try testing.expect(try ilike("ÄÖÜ", "äöü%"));
    try testing.expect(try ilike("Ǆ", "ǆ"));
    try testing.expect(try ilike("abc", "A%"));
    try testing.expect(try ilike("A_C", "a\\_c"));
    try testing.expect(!try ilike("ABC", "a\\_c"));
    try testing.expect(try ilike("a", "\\A"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The escape character is recognized as written.
    const pat = try compile(arena.allocator(), "X%", "X", true);
    try testing.expect(pat.matches("%"));
    try testing.expect(!pat.matches("x%"));
}

test "fast paths and prefixes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("abc", (try compile(a, "abc", "\\", false)).kind.exact);
    try testing.expectEqualStrings("abc", (try compile(a, "abc%", "\\", false)).kind.prefix);
    try testing.expectEqualStrings("abc", (try compile(a, "%abc", "\\", false)).kind.suffix);
    try testing.expectEqualStrings("a%c", (try compile(a, "%a\\%c%", "\\", false)).kind.contains);
    try testing.expectEqual(Pattern.Kind.any, (try compile(a, "%%", "\\", false)).kind);
    try testing.expectEqual(Pattern.Kind.general, (try compile(a, "a_", "\\", false)).kind);

    const p1 = (try compile(a, "v0!_%", "!", false)).literalPrefix();
    try testing.expectEqualStrings("v0_", p1.prefix);
    try testing.expect(!p1.exact);
    const p2 = (try compile(a, "v00001", "\\", false)).literalPrefix();
    try testing.expectEqualStrings("v00001", p2.prefix);
    try testing.expect(p2.exact);
    const p3 = (try compile(a, "_0000%", "\\", false)).literalPrefix();
    try testing.expectEqualStrings("", p3.prefix);
    const p4 = (try compile(a, "", "\\", false)).literalPrefix();
    try testing.expect(p4.exact);
}

/// A reference matcher: recursion over characters, exponential at worst.
fn naive(p: []const u8, s: []const u8) bool {
    if (p.len == 0) return s.len == 0;
    const c = p[0];
    if (c == '%') {
        var i: usize = 0;
        while (true) {
            if (naive(p[1..], s[i..])) return true;
            if (i >= s.len) return false;
            i += utf8.next(s, i).len;
        }
    }
    if (s.len == 0) return false;
    if (c == '_') return naive(p[1..], s[utf8.next(s, 0).len..]);
    const len = utf8.next(p, 0).len;
    if (!std.mem.startsWith(u8, s, p[0..len])) return false;
    return naive(p[len..], s[len..]);
}

test "the matcher agrees with a naive matcher" {
    var prng = std.Random.DefaultPrng.init(0x11CE);
    const r = prng.random();
    const pattern_chars = [_][]const u8{ "a", "b", "é", "%", "_" };
    const string_chars = [_][]const u8{ "a", "b", "é" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p_buf: [32]u8 = undefined;
    var s_buf: [32]u8 = undefined;
    for (0..20000) |_| {
        _ = arena.reset(.retain_capacity);
        var pl: usize = 0;
        for (0..r.uintLessThan(usize, 8)) |_| {
            const c = pattern_chars[r.uintLessThan(usize, pattern_chars.len)];
            @memcpy(p_buf[pl..][0..c.len], c);
            pl += c.len;
        }
        var sl: usize = 0;
        for (0..r.uintLessThan(usize, 9)) |_| {
            const c = string_chars[r.uintLessThan(usize, string_chars.len)];
            @memcpy(s_buf[sl..][0..c.len], c);
            sl += c.len;
        }
        const p = p_buf[0..pl];
        const s = s_buf[0..sl];
        const pat = try compile(arena.allocator(), p, "", false);
        if (pat.matches(s) != naive(p, s)) {
            std.debug.print("pattern '{s}' string '{s}'\n", .{ p, s });
            return error.TestUnexpectedResult;
        }
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [128]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    // First byte picks the escape, the rest splits into pattern and string.
    if (input.len == 0) return;
    const escape: []const u8 = switch (input[0] % 3) {
        0 => "",
        1 => "\\",
        else => "!",
    };
    const rest = input[1..];
    const cut = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pat = compile(arena.allocator(), rest[0..cut], escape, input[0] & 4 != 0) catch |err| switch (err) {
        error.TrailingEscape, error.LongEscape => return,
        else => |e| return e,
    };
    const s = if (cut < rest.len) rest[cut + 1 ..] else "";
    _ = pat.matches(try lowerString(arena.allocator(), s));
}

test "fuzz: compiling and matching patterns never panic or leak" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "\x01a%b_c\x00aXbYc",
        "\x00%%__%\x00\xC3\xA9\xFF",
        "\x01a\\\x00a",
        "\x02a!%!_!!b\x00a%_!b",
        "\x05%\xC3%\xE6\x97\xA5_\x00\xE6\x97\xA5\xC3",
    } });
}
