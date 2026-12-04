//! Unicode simple case mapping (one code point to one code point) for
//! `upper`, `lower`, `ILIKE` and `initcap`, over the generated table in
//! `unicode_case.zig` (design D4 of like-and-string-functions). ASCII maps
//! by arithmetic, everything else by binary search over ranges.

const std = @import("std");
const table = @import("unicode_case.zig");
const utf8 = @import("utf8.zig");

pub const Direction = enum { upper, lower };

pub const Error = error{ OutOfMemory, TooLong };

pub fn upper(cp: u21) u21 {
    if (cp < 0x80) return std.ascii.toUpper(@intCast(cp));
    return lookup(&table.upper, cp);
}

pub fn lower(cp: u21) u21 {
    if (cp < 0x80) return std.ascii.toLower(@intCast(cp));
    return lookup(&table.lower, cp);
}

pub fn map(cp: u21, dir: Direction) u21 {
    return if (dir == .upper) upper(cp) else lower(cp);
}

fn lookup(ranges: []const table.Range, cp: u21) u21 {
    // The last range starting at or before cp.
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ranges[mid].start <= cp) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return cp;
    const r = ranges[lo - 1];
    const off = cp - r.start;
    if (off % r.stride != 0 or off / r.stride >= r.count) return cp;
    return @intCast(@as(i32, cp) + r.delta);
}

/// `s` with every character mapped; invalid UTF-8 bytes are kept. Returns
/// `s` itself when nothing changes, else a string allocated once (its
/// length is measured first); `TooLong` above `utf8.max_len` bytes.
pub fn mapString(gpa: std.mem.Allocator, s: []const u8, dir: Direction) Error![]const u8 {
    var ascii = true;
    for (s) |c| if (c >= 0x80) {
        ascii = false;
        break;
    };
    if (ascii) {
        const changes = for (s) |c| {
            if ((if (dir == .upper) std.ascii.toUpper(c) else std.ascii.toLower(c)) != c) break true;
        } else false;
        if (!changes) return s;
        const out = try gpa.alloc(u8, s.len);
        for (s, out) |c, *o| o.* = if (dir == .upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
        return out;
    }
    var len: usize = 0;
    var changes = false;
    var i: usize = 0;
    while (i < s.len) {
        const ch = utf8.next(s, i);
        i += ch.len;
        if (ch.cp) |cp| {
            const m = map(cp, dir);
            if (m != cp) changes = true;
            len += utf8.encodedLen(m);
        } else len += 1;
    }
    if (!changes) return s;
    if (len > utf8.max_len) return error.TooLong;
    const out = try gpa.alloc(u8, len);
    var o: usize = 0;
    i = 0;
    while (i < s.len) {
        const ch = utf8.next(s, i);
        if (ch.cp) |cp| {
            o += utf8.encode(map(cp, dir), out[o..]);
        } else {
            out[o] = s[i];
            o += 1;
        }
        i += ch.len;
    }
    return out;
}

fn expectMapped(dir: Direction, in: []const u8, want: []const u8) !void {
    const got = try mapString(std.testing.allocator, in, dir);
    defer if (got.ptr != in.ptr) std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "spot checks from the spec" {
    try expectMapped(.upper, "é", "É");
    try expectMapped(.lower, "ÉTÉ", "été");
    try expectMapped(.upper, "ß", "ß");
    try expectMapped(.lower, "İ", "i");
    try expectMapped(.upper, "ǆ", "Ǆ");
    try expectMapped(.lower, "ǅ", "ǆ");
    try expectMapped(.upper, "ǅ", "Ǆ");
    try expectMapped(.upper, "ı", "I");
    try expectMapped(.upper, "日本", "日本");
    try expectMapped(.lower, "ÄÖÜ", "äöü");
    try expectMapped(.upper, "ɐ", "Ɐ"); // grows from 2 to 3 bytes
    try expectMapped(.lower, "АБВ", "абв");
    try expectMapped(.upper, "āăą", "ĀĂĄ");
}

test "every ASCII letter" {
    for ('a'..'z' + 1) |c| {
        try std.testing.expectEqual(@as(u21, @intCast(c - 32)), upper(@intCast(c)));
        try std.testing.expectEqual(@as(u21, @intCast(c)), lower(@intCast(c - 32)));
    }
    try std.testing.expectEqual(@as(u21, '1'), upper('1'));
}

test "invalid UTF-8 bytes are kept" {
    try expectMapped(.upper, "a\xFFé\xC3", "A\xFFÉ\xC3");
    try expectMapped(.lower, "\xFF", "\xFF");
}

test "every mapping of the table is idempotent" {
    var mapped: usize = 0;
    for ([_][]const table.Range{ &table.upper, &table.lower }, [_]Direction{ .upper, .lower }) |ranges, dir| {
        for (ranges) |r| {
            var k: u32 = 0;
            while (k < r.count) : (k += 1) {
                const cp: u21 = @intCast(r.start + k * r.stride);
                const m = map(cp, dir);
                try std.testing.expect(m != cp);
                try std.testing.expectEqual(m, map(m, dir));
                mapped += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1479 + 1462), mapped);
}
