//! `UUID` values: the 16 bytes as a big-endian number with the top bit
//! flipped, stored as `i128`, so that signed comparison is the unsigned
//! order of the bytes (and of the text). Text in, text out, and the bytes
//! of a Parquet `UUID` column.
const std = @import("std");

const top: u128 = 1 << 127;

/// The value of 16 bytes in order.
pub fn fromBytes(bytes: *const [16]u8) i128 {
    return @bitCast(std.mem.readInt(u128, bytes, .big) ^ top);
}

/// The 16 bytes of a value.
pub fn toBytes(v: i128) [16]u8 {
    var out: [16]u8 = undefined;
    std.mem.writeInt(u128, &out, @as(u128, @bitCast(v)) ^ top, .big);
    return out;
}

/// Reads "UUID text": 32 hexadecimal digits in either case, optionally a
/// hyphen after any group of four digits except the last, optionally in
/// braces. Null for anything else, surrounding whitespace included.
pub fn parse(text: []const u8) ?i128 {
    var s = text;
    if (s.len >= 2 and s[0] == '{') {
        if (s[s.len - 1] != '}') return null;
        s = s[1 .. s.len - 1];
    }
    var n: u128 = 0;
    var digits: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '-') {
            // Only after a group of four, never first, last or doubled.
            if (digits == 0 or digits == 32 or digits % 4 != 0 or s[i - 1] == '-') return null;
            continue;
        }
        const d = std.fmt.charToDigit(c, 16) catch return null;
        if (digits == 32) return null;
        n = (n << 4) | d;
        digits += 1;
    }
    if (digits != 32 or s.len == 0 or s[s.len - 1] == '-') return null;
    return @bitCast(n ^ top);
}

/// The text of a value: lower-case digits grouped 8-4-4-4-12.
pub fn write(v: i128, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var buf: [36]u8 = undefined;
    try w.writeAll(format(v, &buf));
}

/// The text of a value in `buf`.
pub fn format(v: i128, buf: *[36]u8) []const u8 {
    const hex = std.fmt.bytesToHex(toBytes(v), .lower);
    var j: usize = 0;
    for (hex, 0..) |c, i| {
        if (i == 8 or i == 12 or i == 16 or i == 20) {
            buf[j] = '-';
            j += 1;
        }
        buf[j] = c;
        j += 1;
    }
    return buf;
}

const testing = std.testing;

fn expectText(expected: []const u8, input: []const u8) !void {
    var buf: [36]u8 = undefined;
    const v = parse(input) orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings(expected, format(v, &buf));
}

test "accepted spellings" {
    const want = "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11";
    try expectText(want, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11");
    try expectText(want, "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11");
    try expectText(want, "{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}");
    try expectText(want, "a0eebc999c0b4ef8bb6d6bb9bd380a11");
    try expectText(want, "{a0eebc999c0b4ef8bb6d6bb9bd380a11}");
    try expectText(want, "a0ee-bc99-9c0b-4ef8-bb6d-6bb9-bd38-0a11");
    try expectText(want, "a0eebc99-9c0b4ef8-bb6d6bb9bd380a11");
}

test "refused spellings" {
    const bad = [_][]const u8{
        "",
        "{}",
        " a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11 ",
        "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1",
        "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a111",
        "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11-",
        "-a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "a0eebc99--9c0b-4ef8-bb6d-6bb9bd380a11",
        "{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}",
        "{{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}}",
        "g0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "a0eeb-c99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "zz",
    };
    for (bad) |s| {
        if (parse(s) != null) {
            std.debug.print("accepted: \"{s}\"\n", .{s});
            return error.TestExpectedNull;
        }
    }
}

test "byte order is value order" {
    const texts = [_][]const u8{
        "00000000-0000-0000-0000-000000000000",
        "00000000-0000-0000-0000-000000000001",
        "7fffffff-ffff-ffff-ffff-ffffffffffff",
        "80000000-0000-0000-0000-000000000000",
        "ffffffff-ffff-ffff-ffff-ffffffffffff",
    };
    var prev: ?i128 = null;
    for (texts) |t| {
        const v = parse(t).?;
        if (prev) |p| try testing.expect(p < v);
        prev = v;
    }
    try testing.expectEqual(std.math.minInt(i128), parse(texts[0]).?);
    try testing.expectEqual(std.math.maxInt(i128), parse(texts[4]).?);
}

test "bytes round-trip" {
    const bytes = [16]u8{ 0xa0, 0xee, 0xbc, 0x99, 0x9c, 0x0b, 0x4e, 0xf8, 0xbb, 0x6d, 0x6b, 0xb9, 0xbd, 0x38, 0x0a, 0x11 };
    const v = fromBytes(&bytes);
    try testing.expectEqual(parse("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11").?, v);
    try testing.expectEqualSlices(u8, &bytes, &toBytes(v));
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try write(v, &aw.writer);
    try testing.expectEqualStrings("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", aw.written());
}
