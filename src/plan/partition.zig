//! Hive partition directories (design D1 of zig-hive-partitions): the
//! `key=value` directories of a path, their decoded text, and the type a
//! partition column gets from its values. Pure functions over the path as
//! written; the binder turns their results into columns.
const std = @import("std");
const types = @import("../types.zig");
const SqlType = types.SqlType;

/// The value that stands for NULL, compared before decoding.
pub const null_marker = "__HIVE_DEFAULT_PARTITION__";

pub const Pair = struct {
    /// Decoded; never empty.
    key: []const u8,
    /// Decoded; null for the NULL marker.
    value: ?[]const u8,
};

/// The partition keys and values of `path`, outermost first: every
/// directory (the segments between `/` except the last one) whose name has
/// exactly one `=` with text before it. A key that equals an earlier one
/// case-insensitively is left out (the outermost wins). Strings are slices
/// of `path` or copies in `a`, with invalid UTF-8 replaced by U+FFFD.
pub fn parse(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const Pair {
    var pairs: std.ArrayList(Pair) = .empty;
    const dirs = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
    var it = std.mem.splitScalar(u8, dirs, '/');
    segments: while (it.next()) |segment| {
        if (std.mem.count(u8, segment, "=") != 1) continue;
        const eq = std.mem.indexOfScalar(u8, segment, '=') orelse continue;
        if (eq == 0) continue;
        // Paths need not be UTF-8 (Linux); values are (design D13 of
        // binary-lists-lz4).
        const key = try types.text.sanitizeUtf8(a, try decode(a, segment[0..eq]));
        for (pairs.items) |p| {
            if (std.ascii.eqlIgnoreCase(p.key, key)) continue :segments;
        }
        const raw = segment[eq + 1 ..];
        const value: ?[]const u8 = if (std.mem.eql(u8, raw, null_marker)) null else try types.text.sanitizeUtf8(a, try decode(a, raw));
        try pairs.append(a, .{ .key = key, .value = value });
    }
    return pairs.items;
}

/// `text` with every `%` followed by two hexadecimal digits replaced by the
/// byte they give; anything else stays as written. When the result is not
/// valid UTF-8, `text` itself.
pub fn decode(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '%') == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len);
    var i: usize = 0;
    var changed = false;
    while (i < text.len) {
        if (text[i] == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                out.appendAssumeCapacity(hi.? * 16 + lo.?);
                i += 3;
                changed = true;
                continue;
            }
        }
        out.appendAssumeCapacity(text[i]);
        i += 1;
    }
    if (!changed or !std.unicode.utf8ValidateSlice(out.items)) {
        out.deinit(a);
        return text;
    }
    return out.items;
}

/// The type of a partition column with these values (NULL values left
/// out): `BIGINT` when every one is an integer written as an optional `-`
/// and `0` or digits without a leading `0`, within range; `DATE` when
/// every one is a date that exists written `YYYY-MM-DD`; `TIMESTAMP` when
/// every one is such a date, optionally with a time of two-digit parts
/// (`10:30:00`), and one has a time (design D10 of dates-and-times); else
/// `VARCHAR`, also when there is none.
pub fn inferType(values: []const ?[]const u8) SqlType {
    var any = false;
    var integers = true;
    var dates = true;
    var timestamps = true;
    var any_time = false;
    for (values) |value| {
        const v = value orelse continue;
        any = true;
        if (integers and !isInteger(v)) integers = false;
        if (dates) _ = types.datetime.parseDate(v, .partition) catch {
            dates = false;
        };
        if (timestamps) {
            if (types.datetime.parseTimestamp(v, .partition)) |_| {
                if (types.datetime.hasTime(v)) any_time = true;
            } else |_| timestamps = false;
        }
    }
    if (!any) return .varchar;
    if (integers) return .bigint;
    if (dates) return .date;
    if (timestamps and any_time) return .timestamp;
    return .varchar;
}

/// The value of `text` in a partition column of type `t` (`inferType`
/// accepted it), or null.
pub fn parseValue(text: []const u8, t: SqlType) ?types.Value {
    return switch (t) {
        .bigint => .{ .int = parseInteger(text) orelse return null },
        .date => .{ .int = types.datetime.parseDate(text, .partition) catch return null },
        .timestamp => .{ .int = types.datetime.parseTimestamp(text, .partition) catch return null },
        .varchar => .{ .varchar = text },
        else => null,
    };
}

/// The integer `text` is written as, if it is one `inferType` accepts.
pub fn parseInteger(text: []const u8) ?i64 {
    if (!isInteger(text)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

fn isInteger(text: []const u8) bool {
    const digits = if (text.len > 0 and text[0] == '-') text[1..] else text;
    if (digits.len == 0) return false;
    if (digits[0] == '0' and digits.len > 1) return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    _ = std.fmt.parseInt(i64, text, 10) catch return false;
    return true;
}

// Tests

const testing = std.testing;

fn expectPairs(path: []const u8, expected: []const Pair) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const pairs = try parse(arena_state.allocator(), path);
    try testing.expectEqual(expected.len, pairs.len);
    for (expected, pairs) |e, p| {
        try testing.expectEqualStrings(e.key, p.key);
        if (e.value) |v| try testing.expectEqualStrings(v, p.value.?) else try testing.expectEqual(null, p.value);
    }
}

test "parse: directories with one = and a key" {
    try expectPairs("sales/year=2024/region=eu/part-0.parquet", &.{ .{ .key = "year", .value = "2024" }, .{ .key = "region", .value = "eu" } });
    try expectPairs("/data/year=2024/x.parquet", &.{.{ .key = "year", .value = "2024" }});
    try expectPairs("./a=1/../b=2/x.parquet", &.{ .{ .key = "a", .value = "1" }, .{ .key = "b", .value = "2" } });
    try expectPairs("odd/=1/k=a=b/plain/x.parquet", &.{});
    try expectPairs("k=/x.parquet", &.{.{ .key = "k", .value = "" }});
    try expectPairs("a//b=1//x.parquet", &.{.{ .key = "b", .value = "1" }});
}

test "parse: the file name never counts" {
    try expectPairs("x=1.parquet", &.{});
    try expectPairs("dir/x=1.parquet", &.{});
    try expectPairs("", &.{});
    try expectPairs("a=1/", &.{.{ .key = "a", .value = "1" }});
}

test "parse: the outermost repeated key wins, case-insensitively" {
    try expectPairs("a=1/a=2/x.parquet", &.{.{ .key = "a", .value = "1" }});
    try expectPairs("Year=1/b=2/YEAR=3/x.parquet", &.{ .{ .key = "Year", .value = "1" }, .{ .key = "b", .value = "2" } });
}

test "parse: the NULL marker, keys and values decoded" {
    try expectPairs("y=__HIVE_DEFAULT_PARTITION__/x.parquet", &.{.{ .key = "y", .value = null }});
    try expectPairs("y=NULL/x.parquet", &.{.{ .key = "y", .value = "NULL" }});
    try expectPairs("my%20key=a%2Fb/x.parquet", &.{.{ .key = "my key", .value = "a/b" }});
    // The marker is compared before decoding.
    try expectPairs("y=%5F_HIVE_DEFAULT_PARTITION__/x.parquet", &.{.{ .key = "y", .value = "__HIVE_DEFAULT_PARTITION__" }});
}

test "parse: invalid UTF-8 in keys and values is replaced" {
    try expectPairs("t/region=M\xFCnchen/x.parquet", &.{.{ .key = "region", .value = "M\u{FFFD}nchen" }});
    try expectPairs("t/k\xFF=1/x.parquet", &.{.{ .key = "k\u{FFFD}", .value = "1" }});
    // An escape that would not be UTF-8 stays as written: nothing to replace.
    try expectPairs("t/v=%FF/x.parquet", &.{.{ .key = "v", .value = "%FF" }});
}

fn expectDecoded(text: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try decode(arena_state.allocator(), text));
}

test "decode: escapes in either letter case" {
    try expectDecoded("a%2Fb%20c", "a/b c");
    try expectDecoded("%2f%2F", "//");
    try expectDecoded("%C3%A4", "ä");
    try expectDecoded("%c3%a4x", "äx");
    try expectDecoded("plain", "plain");
    try expectDecoded("", "");
}

test "decode: malformed escapes and + stay as written" {
    try expectDecoded("a%zz", "a%zz");
    try expectDecoded("%", "%");
    try expectDecoded("%4", "%4");
    try expectDecoded("x%4", "x%4");
    try expectDecoded("%%41", "%A");
    try expectDecoded("a+b", "a+b");
}

test "decode: text that would not be UTF-8 stays as written" {
    try expectDecoded("%FF", "%FF");
    try expectDecoded("%C3", "%C3");
    try expectDecoded("ä%FF", "ä%FF");
}

test "inferType" {
    try testing.expectEqual(SqlType.bigint, inferType(&.{ "1", "-3", null, "0" }));
    try testing.expectEqual(SqlType.bigint, inferType(&.{ "-9223372036854775808", "9223372036854775807" }));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"9223372036854775808"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"-9223372036854775809"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{ "1", "01" }));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"-01"}));
    try testing.expectEqual(SqlType.bigint, inferType(&.{"-0"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{""}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"-"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"+1"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"1_000"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"1.5"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{ null, null }));
    try testing.expectEqual(SqlType.varchar, inferType(&.{}));
}

test "dates and timestamps" {
    const day = types.datetime.day_us;
    try testing.expectEqual(SqlType.date, inferType(&.{ "2024-01-15", null, "2024-02-29" }));
    try testing.expectEqual(SqlType.timestamp, inferType(&.{ "2024-01-15 10:30:00", "2024-01-16" }));
    try testing.expectEqual(SqlType.timestamp, inferType(&.{"2024-01-15T10:30:00.5"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{ "2024-02-30", "2024-02-28" }));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"2024-1-5"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{"2024-01-15 10:30"}));
    try testing.expectEqual(SqlType.varchar, inferType(&.{ "2024-01-15", "x" }));
    try testing.expectEqual(SqlType.bigint, inferType(&.{"20240115"}));
    try testing.expectEqual(types.Value{ .int = types.datetime.daysFromCivil(2024, 1, 15) }, parseValue("2024-01-15", .date).?);
    try testing.expectEqual(types.Value{ .int = types.datetime.daysFromCivil(2024, 1, 16) * day }, parseValue("2024-01-16", .timestamp).?);
    try testing.expectEqual(types.Value{ .int = types.datetime.daysFromCivil(2024, 1, 15) * day + 10 * types.datetime.hour_us + 30 * types.datetime.minute_us }, parseValue("2024-01-15 10:30:00", .timestamp).?);
    try testing.expect(parseValue("2024-02-30", .date) == null);
}

test "parseInteger" {
    try testing.expectEqual(@as(?i64, -3), parseInteger("-3"));
    try testing.expectEqual(@as(?i64, std.math.minInt(i64)), parseInteger("-9223372036854775808"));
    try testing.expectEqual(@as(?i64, null), parseInteger("01"));
    try testing.expectEqual(@as(?i64, null), parseInteger("99999999999999999999"));
}

fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pairs = try parse(a, input);
    const valid = std.unicode.utf8ValidateSlice(input);
    for (pairs) |p| {
        try testing.expect(p.key.len > 0);
        if (valid) {
            try testing.expect(std.unicode.utf8ValidateSlice(p.key));
            if (p.value) |v| try testing.expect(std.unicode.utf8ValidateSlice(v));
        }
        if (p.value) |v| _ = inferType(&.{v});
    }
    const decoded = try decode(a, input);
    if (valid) try testing.expect(std.unicode.utf8ValidateSlice(decoded));
}

test "fuzz: parse and decode" {
    try std.testing.fuzz({}, fuzzParse, .{ .corpus = &.{
        "sales/year=2024/region=eu/part-0.parquet",
        "a=1/a=2/A=3/x.parquet",
        "my%20key=a%2Fb%zz%FF%c3%a4/=1/k=a=b/x",
        "y=__HIVE_DEFAULT_PARTITION__/z=/x",
        "/./../a=-9223372036854775808/",
    } });
}
