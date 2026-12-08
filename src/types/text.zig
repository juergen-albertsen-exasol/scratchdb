//! Value text: how values are written wherever they are shown as text
//! (query-execution spec, "Value text"). `CAST(... AS VARCHAR)`, `||`, the
//! CLI formats and the SLT runner all use these functions.
const std = @import("std");

pub const Writer = std.Io.Writer;

pub fn writeBool(w: *Writer, v: bool) Writer.Error!void {
    try w.writeAll(if (v) "true" else "false");
}

pub fn writeInt(w: *Writer, v: anytype) Writer.Error!void {
    try w.print("{d}", .{v});
}

/// A decimal with exactly `scale` digits after the point and at least one
/// digit before it: 150 at scale 2 is `1.50`, -5 at scale 1 is `-0.5`.
pub fn writeDecimal(w: *Writer, v: i128, scale: u8) Writer.Error!void {
    if (v < 0) try w.writeByte('-');
    const magnitude: u128 = @abs(v);
    var digits_buf: [40]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{magnitude}) catch unreachable;
    if (scale == 0) return w.writeAll(digits);
    if (digits.len <= scale) {
        try w.writeAll("0.");
        try w.splatByteAll('0', scale - digits.len);
        return w.writeAll(digits);
    }
    try w.writeAll(digits[0 .. digits.len - scale]);
    try w.writeByte('.');
    try w.writeAll(digits[digits.len - scale ..]);
}

/// A `DOUBLE`: `writeFloat(f64, ...)`.
pub fn writeDouble(w: *Writer, x: f64) Writer.Error!void {
    return writeFloat(f64, w, x);
}

/// The shortest digits that read back to the same value of type `F` (`f32`
/// for `REAL`, `f64` for `DOUBLE`); plain notation with at least one
/// fractional digit when 1e-4 ≤ |x| < 1e16, otherwise exponent notation
/// with a sign and at least two exponent digits.
pub fn writeFloat(comptime F: type, w: *Writer, x: F) Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll("NaN");
    if (std.math.isInf(x)) return w.writeAll(if (x < 0) "-Infinity" else "Infinity");
    var buf: [64]u8 = undefined;
    // Shortest round-trip digits as "d.ddde<exp>".
    const sci = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch unreachable;
    var rest = sci;
    if (rest[0] == '-') {
        try w.writeByte('-');
        rest = rest[1..];
    }
    const e_at = std.mem.indexOfScalar(u8, rest, 'e').?;
    const exponent = std.fmt.parseInt(i32, rest[e_at + 1 ..], 10) catch unreachable;
    var digits_buf: [32]u8 = undefined;
    var n: usize = 0;
    for (rest[0..e_at]) |c| {
        if (c != '.') {
            digits_buf[n] = c;
            n += 1;
        }
    }
    const digits = digits_buf[0..n];

    if (digits.len == 1 and digits[0] == '0') return w.writeAll("0.0");

    if (exponent >= -4 and exponent < 16) {
        if (exponent < 0) {
            try w.writeAll("0.");
            try w.splatByteAll('0', @intCast(-exponent - 1));
            return w.writeAll(digits);
        }
        const int_len: usize = @intCast(exponent + 1);
        if (digits.len <= int_len) {
            try w.writeAll(digits);
            try w.splatByteAll('0', int_len - digits.len);
            return w.writeAll(".0");
        }
        try w.writeAll(digits[0..int_len]);
        try w.writeByte('.');
        return w.writeAll(digits[int_len..]);
    }
    try w.writeByte(digits[0]);
    if (digits.len > 1) {
        try w.writeByte('.');
        try w.writeAll(digits[1..]);
    }
    try w.writeAll(if (exponent < 0) "e-" else "e+");
    const abs_exp: u32 = @abs(exponent);
    if (abs_exp < 10) try w.writeByte('0');
    try w.print("{d}", .{abs_exp});
}

/// A `BYTEA` value: `\x` and two lower-case hexadecimal digits per byte
/// (PostgreSQL's hex format; sql-types spec, "Binary string text").
pub fn writeBytea(w: *Writer, bytes: []const u8) Writer.Error!void {
    try w.writeAll("\\x");
    const digits = "0123456789abcdef";
    for (bytes) |c| {
        try w.writeByte(digits[c >> 4]);
        try w.writeByte(digits[c & 0x0f]);
    }
}

/// Text as `BYTEA`: after `\x`, two hexadecimal digits per byte (either
/// case, nothing else); any other text is its own bytes, returned as is.
pub fn parseBytea(arena: std.mem.Allocator, s: []const u8) error{ InvalidText, OutOfMemory }![]const u8 {
    if (!std.mem.startsWith(u8, s, "\\x")) return s;
    const hex = s[2..];
    if (hex.len % 2 != 0) return error.InvalidText;
    const out = try arena.alloc(u8, hex.len / 2);
    for (out, 0..) |*o, i| {
        const hi = std.fmt.charToDigit(hex[2 * i], 16) catch return error.InvalidText;
        const lo = std.fmt.charToDigit(hex[2 * i + 1], 16) catch return error.InvalidText;
        o.* = hi << 4 | lo;
    }
    return out;
}

/// `bytes`, or when it is not valid UTF-8, a copy in `a` with every
/// maximal invalid subsequence replaced by U+FFFD (Unicode's "substitution
/// of maximal subparts", as Rust's `to_string_lossy` and the WHATWG decoder
/// do): a byte that cannot start a sequence is one replacement, a
/// truncated sequence is one replacement for all its bytes.
pub fn sanitizeUtf8(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = try .initCapacity(a, bytes.len + 8);
    var i: usize = 0;
    while (i < bytes.len) {
        const lead = bytes[i];
        const len: usize = switch (lead) {
            0x00...0x7f => 1,
            0xc2...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf4 => 4,
            else => 0,
        };
        var k: usize = 1;
        if (len > 1) {
            while (k < len and i + k < bytes.len and continues(lead, k, bytes[i + k])) k += 1;
        }
        if (len != 0 and k == len) {
            try out.appendSlice(a, bytes[i..][0..len]);
        } else {
            try out.appendSlice(a, "\u{FFFD}");
        }
        i += k;
    }
    return out.items;
}

/// Whether `b` may be byte `pos` (1 to 3) of a sequence led by `lead`
/// (Unicode's table of well-formed byte sequences).
fn continues(lead: u8, pos: usize, b: u8) bool {
    if (pos == 1) return switch (lead) {
        0xe0 => b >= 0xa0 and b <= 0xbf,
        0xed => b >= 0x80 and b <= 0x9f,
        0xf0 => b >= 0x90 and b <= 0xbf,
        0xf4 => b >= 0x80 and b <= 0x8f,
        else => b >= 0x80 and b <= 0xbf,
    };
    return b >= 0x80 and b <= 0xbf;
}

/// One element of list text (design D4 of list-values): NULL, or its
/// text: a quoted element without its quotes (`''` made `'`), a nested
/// list with its brackets, an unquoted element trimmed.
pub const ListElement = union(enum) {
    null,
    text: []const u8,
};

/// Splits list text (`[1, NULL, 'a,b', [2]]`, the form "List text" writes)
/// into its elements; blanks around elements and the brackets are
/// ignored. Fails with `InvalidText` when the text is no list.
pub fn splitList(arena: std.mem.Allocator, s: []const u8) error{ InvalidText, OutOfMemory }![]ListElement {
    var i: usize = 0;
    skipBlanks(s, &i);
    if (i >= s.len or s[i] != '[') return error.InvalidText;
    i += 1;
    var out: std.ArrayList(ListElement) = .empty;
    skipBlanks(s, &i);
    if (i < s.len and s[i] == ']') {
        i += 1;
    } else while (true) {
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        try out.append(arena, try elementText(arena, s, &i, ']', ']'));
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        if (s[i] == ']') {
            i += 1;
            break;
        }
        if (s[i] != ',') return error.InvalidText;
        i += 1;
    }
    skipBlanks(s, &i);
    if (i != s.len) return error.InvalidText;
    return out.items;
}

/// One element at `s[i.*]` (blanks skipped), ending before `,`, `end` or
/// `also`: a quoted string without its quotes, a nested list, struct or
/// map with its brackets, or unquoted text trimmed (`NULL` in any case is
/// NULL).
fn elementText(arena: std.mem.Allocator, s: []const u8, i: *usize, end: u8, also: u8) error{ InvalidText, OutOfMemory }!ListElement {
    switch (s[i.*]) {
        '\'' => return .{ .text = try quotedText(arena, s, i) },
        '[', '{' => {
            const start = i.*;
            try skipNested(s, i);
            return .{ .text = s[start..i.*] };
        },
        ',', ']', '}' => return error.InvalidText,
        else => {
            const start = i.*;
            while (i.* < s.len and s[i.*] != ',' and s[i.*] != end and s[i.*] != also) : (i.* += 1) {
                if (s[i.*] == '[' or s[i.*] == '{' or s[i.*] == '\'') return error.InvalidText;
            }
            const t = std.mem.trim(u8, s[start..i.*], " \t\r\n");
            return if (std.ascii.eqlIgnoreCase(t, "null")) .null else .{ .text = t };
        },
    }
}

/// A quoted string at `s[i.*] == '\''`, `''` made `'`.
fn quotedText(arena: std.mem.Allocator, s: []const u8, i: *usize) error{ InvalidText, OutOfMemory }![]const u8 {
    i.* += 1;
    var bytes: std.ArrayList(u8) = .empty;
    while (true) {
        if (i.* >= s.len) return error.InvalidText;
        if (s[i.*] == '\'') {
            if (i.* + 1 < s.len and s[i.* + 1] == '\'') {
                try bytes.append(arena, '\'');
                i.* += 2;
                continue;
            }
            i.* += 1;
            return bytes.items;
        }
        try bytes.append(arena, s[i.*]);
        i.* += 1;
    }
}

/// One field of struct text: its key and its value as a list element.
pub const StructEntry = struct {
    key: []const u8,
    value: ListElement,
};

/// Splits struct text (`{'a': 1, b: 'x'}`, the form "Struct text"
/// writes) into its fields (design D3 of structs): a key is a quoted
/// string or unquoted text up to `:`, trimmed; a value as a list element.
/// `{}` has no fields. Fails with `InvalidText` when the text is no struct.
pub fn splitStruct(arena: std.mem.Allocator, s: []const u8) error{ InvalidText, OutOfMemory }![]StructEntry {
    var i: usize = 0;
    skipBlanks(s, &i);
    if (i >= s.len or s[i] != '{') return error.InvalidText;
    i += 1;
    var out: std.ArrayList(StructEntry) = .empty;
    skipBlanks(s, &i);
    if (i < s.len and s[i] == '}') {
        i += 1;
    } else while (true) {
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        const key = if (s[i] == '\'') try quotedText(arena, s, &i) else blk: {
            const start = i;
            while (i < s.len and s[i] != ':') : (i += 1) {
                if (s[i] == ',' or s[i] == '}' or s[i] == '{' or s[i] == '[') return error.InvalidText;
            }
            break :blk std.mem.trim(u8, s[start..i], " \t\r\n");
        };
        if (key.len == 0) return error.InvalidText;
        skipBlanks(s, &i);
        if (i >= s.len or s[i] != ':') return error.InvalidText;
        i += 1;
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        try out.append(arena, .{ .key = key, .value = try elementText(arena, s, &i, '}', '}') });
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        if (s[i] == '}') {
            i += 1;
            break;
        }
        if (s[i] != ',') return error.InvalidText;
        i += 1;
    }
    skipBlanks(s, &i);
    if (i != s.len) return error.InvalidText;
    return out.items;
}

/// One entry of map text: its key and value as list elements.
pub const MapEntry = struct {
    key: ListElement,
    value: ListElement,
};

/// Splits map text (`{'a'=1, b=NULL}`, the form "Map text" writes) into
/// its entries (design D5 of maps): a key as a list element ending before
/// `=`, a value as a list element. `{}` has no entries. Fails with
/// `InvalidText` when the text is no map.
pub fn splitMap(arena: std.mem.Allocator, s: []const u8) error{ InvalidText, OutOfMemory }![]MapEntry {
    var i: usize = 0;
    skipBlanks(s, &i);
    if (i >= s.len or s[i] != '{') return error.InvalidText;
    i += 1;
    var out: std.ArrayList(MapEntry) = .empty;
    skipBlanks(s, &i);
    if (i < s.len and s[i] == '}') {
        i += 1;
    } else while (true) {
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        const key = try elementText(arena, s, &i, '}', '=');
        if (key == .text and key.text.len == 0) return error.InvalidText;
        skipBlanks(s, &i);
        if (i >= s.len or s[i] != '=') return error.InvalidText;
        i += 1;
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        try out.append(arena, .{ .key = key, .value = try elementText(arena, s, &i, '}', '}') });
        skipBlanks(s, &i);
        if (i >= s.len) return error.InvalidText;
        if (s[i] == '}') {
            i += 1;
            break;
        }
        if (s[i] != ',') return error.InvalidText;
        i += 1;
    }
    skipBlanks(s, &i);
    if (i != s.len) return error.InvalidText;
    return out.items;
}

fn skipBlanks(s: []const u8, i: *usize) void {
    while (i.* < s.len and std.ascii.isWhitespace(s[i.*])) i.* += 1;
}

/// Moves past a nested list or struct at `s[i.*]` (`[` or `{`), quotes
/// respected; brackets of both kinds count.
fn skipNested(s: []const u8, i: *usize) error{InvalidText}!void {
    var depth: usize = 0;
    while (i.* < s.len) {
        const c = s[i.*];
        i.* += 1;
        switch (c) {
            '[', '{' => depth += 1,
            ']', '}' => {
                depth -= 1;
                if (depth == 0) return;
            },
            '\'' => {
                while (true) {
                    if (i.* >= s.len) return error.InvalidText;
                    const q = s[i.*];
                    i.* += 1;
                    if (q == '\'') {
                        if (i.* < s.len and s[i.*] == '\'') {
                            i.* += 1;
                            continue;
                        }
                        break;
                    }
                }
            },
            else => {},
        }
    }
    return error.InvalidText;
}

const testing = std.testing;

test "invalid UTF-8 replaced by maximal subparts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = "\u{FFFD}";
    const valid = "M\u{FC}nchen \u{20AC} \u{1F600}";
    try testing.expect((try sanitizeUtf8(a, valid)).ptr == valid.ptr);
    try testing.expectEqualStrings("M" ++ r ++ "nchen", try sanitizeUtf8(a, "M\xFCnchen"));
    try testing.expectEqualStrings("k" ++ r, try sanitizeUtf8(a, "k\xFF"));
    // A truncated three-byte sequence is one replacement.
    try testing.expectEqualStrings("a" ++ r ++ "b", try sanitizeUtf8(a, "a\xE2\x82b"));
    try testing.expectEqualStrings(r, try sanitizeUtf8(a, "\xE2\x82"));
    // Continuation bytes alone, overlong leads and surrogates: one each.
    try testing.expectEqualStrings(r ++ r, try sanitizeUtf8(a, "\x80\xBF"));
    try testing.expectEqualStrings(r ++ r, try sanitizeUtf8(a, "\xC0\xAF"));
    try testing.expectEqualStrings(r ++ r ++ r, try sanitizeUtf8(a, "\xED\xA0\x80"));
    try testing.expectEqualStrings(r ++ "x", try sanitizeUtf8(a, "\xF0\x9F\x98x"));
    try testing.expectEqualStrings(r ++ r ++ r ++ r, try sanitizeUtf8(a, "\xF5\x80\x80\x80"));
}

test "BYTEA text" {
    try expectText("\\xab0161", writeBytea, .{"\xab\x01a"});
    try expectText("\\x", writeBytea, .{""});
    try expectText("\\x00ff", writeBytea, .{"\x00\xff"});
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualSlices(u8, "\xab\x01", try parseBytea(a, "\\xAB01"));
    try testing.expectEqualSlices(u8, "\xab\x01", try parseBytea(a, "\\xab01"));
    try testing.expectEqualSlices(u8, "", try parseBytea(a, "\\x"));
    try testing.expectEqualSlices(u8, "abc", try parseBytea(a, "abc"));
    try testing.expectEqualSlices(u8, "", try parseBytea(a, ""));
    try testing.expectEqualSlices(u8, " \\xab", try parseBytea(a, " \\xab"));
    try testing.expectEqualSlices(u8, "\\X01", try parseBytea(a, "\\X01"));
    try testing.expectError(error.InvalidText, parseBytea(a, "\\xabc"));
    try testing.expectError(error.InvalidText, parseBytea(a, "\\xzz"));
    try testing.expectError(error.InvalidText, parseBytea(a, "\\x ab"));
}

fn expectText(expected: []const u8, comptime f: anytype, args: anytype) !void {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try @call(.auto, f, .{&w} ++ args);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "integers and booleans" {
    try expectText("0", writeInt, .{@as(i64, 0)});
    try expectText("-9223372036854775808", writeInt, .{@as(i64, std.math.minInt(i64))});
    try expectText("true", writeBool, .{true});
    try expectText("false", writeBool, .{false});
}

test "decimals keep their scale" {
    try expectText("1.50", writeDecimal, .{ 150, 2 });
    try expectText("-0.5", writeDecimal, .{ -5, 1 });
    try expectText("0.50", writeDecimal, .{ 50, 2 });
    try expectText("3.500000", writeDecimal, .{ 3500000, 6 });
    try expectText("0.0000001", writeDecimal, .{ 1, 7 });
    try expectText("0.000", writeDecimal, .{ 0, 3 });
    try expectText("42", writeDecimal, .{ 42, 0 });
    try expectText("-99999999999999999999999999999999999999", writeDecimal, .{ -(std.math.pow(i128, 10, 38) - 1), 0 });
}

test "doubles: shortest digits and notation thresholds" {
    var a: f64 = 0.1;
    _ = &a;
    try expectText("0.30000000000000004", writeDouble, .{a + 0.2});
    try expectText("3.0", writeDouble, .{@as(f64, 3)});
    try expectText("-2.5", writeDouble, .{@as(f64, -2.5)});
    try expectText("0.25", writeDouble, .{@as(f64, 0.25)});
    try expectText("0.0", writeDouble, .{@as(f64, 0)});
    try expectText("1000000000000000.0", writeDouble, .{@as(f64, 1e15)});
    try expectText("1e+16", writeDouble, .{@as(f64, 1e16)});
    try expectText("1.2345678901234568e+17", writeDouble, .{@as(f64, 123456789012345678.0)});
    try expectText("1e+20", writeDouble, .{@as(f64, 1e20)});
    try expectText("0.0001", writeDouble, .{@as(f64, 1e-4)});
    try expectText("1e-05", writeDouble, .{@as(f64, 1e-5)});
    try expectText("1e-07", writeDouble, .{@as(f64, 1e-7)});
    try expectText("1.5e-100", writeDouble, .{@as(f64, 1.5e-100)});
    try expectText("1.7976931348623157e+308", writeDouble, .{std.math.floatMax(f64)});
    try expectText("0.3333333333333333", writeDouble, .{@as(f64, 1.0 / 3.0)});
}

fn writeReal(w: *Writer, x: f32) Writer.Error!void {
    return writeFloat(f32, w, x);
}

test "reals: shortest digits of the f32" {
    try expectText("1.1", writeReal, .{@as(f32, 1.1)});
    try expectText("3.0", writeReal, .{@as(f32, 3)});
    try expectText("16777216.0", writeReal, .{@as(f32, 16777216)});
    try expectText("1e-05", writeReal, .{@as(f32, 1e-5)});
    try expectText("1e+16", writeReal, .{@as(f32, 1e16)});
    try expectText("-3.4028235e+38", writeReal, .{-std.math.floatMax(f32)});
    try expectText("0.0", writeReal, .{@as(f32, 0)});
    try expectText("-0.5", writeReal, .{@as(f32, -0.5)});
    try expectText("0.1", writeReal, .{@as(f32, 0.1)});
    try expectText("NaN", writeReal, .{std.math.nan(f32)});
    try expectText("Infinity", writeReal, .{std.math.inf(f32)});
    try expectText("-Infinity", writeReal, .{-std.math.inf(f32)});
    // The same value as a DOUBLE has more digits.
    try expectText("1.100000023841858", writeDouble, .{@as(f64, @as(f32, 1.1))});
}

fn expectSplit(expected: []const ?[]const u8, s: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try splitList(arena.allocator(), s);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| {
        if (e) |t| try testing.expectEqualStrings(t, g.text) else try testing.expect(g == .null);
    }
}

test "list text: elements" {
    // sql-types spec, "List type names and casts" (design D4 of list-values).
    try expectSplit(&.{}, "[]");
    try expectSplit(&.{}, "  [ ]  ");
    try expectSplit(&.{ "1", null, "-3" }, "[1, NULL, -3]");
    try expectSplit(&.{ "it's", null, "b c", "" }, "['it''s', null, b c , '']");
    try expectSplit(&.{ "[1]", "[]", null }, "[[1], [], NULL]");
    try expectSplit(&.{ "['a,b', 'c]']", "NULL" }, "[['a,b', 'c]'], 'NULL']");
    try expectSplit(&.{"x"}, "[x]");
}

test "list text: malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "1, 2", "[1, 2", "[1] 2", "[1,,2]", "[,]", "[1,]", "['a' b]", "['a", "[[1]", "[a[b]]", "[a'b]" }) |bad| {
        try testing.expectError(error.InvalidText, splitList(a, bad));
    }
}

test "struct text" {
    // sql-types spec, "Struct type names and casts" (design D5 of structs).
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try splitStruct(a, " { 'a b': 1, c : NULL, d: {e: [1, 2]}, 'f': 'it''s' } ");
    try testing.expectEqual(4, e.len);
    try testing.expectEqualStrings("a b", e[0].key);
    try testing.expectEqualStrings("1", e[0].value.text);
    try testing.expectEqualStrings("c", e[1].key);
    try testing.expect(e[1].value == .null);
    try testing.expectEqualStrings("{e: [1, 2]}", e[2].value.text);
    try testing.expectEqualStrings("it's", e[3].value.text);
    // `{}` is a struct with every field missing (NULL).
    try testing.expectEqual(0, (try splitStruct(a, "{ }")).len);
    for ([_][]const u8{ "", "{a}", "{a: 1", "{a: 1,}", "{a: 1} x", "{: 1}", "[a: 1]" }) |bad| {
        try testing.expectError(error.InvalidText, splitStruct(a, bad));
    }
}

test "map text" {
    // sql-types spec, "Map text" (design D5 of maps).
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try splitMap(a, " { 'a=b' = 1, c = NULL, NULL = [1, 2], 'd' = {'x'=1}, 2='it''s' } ");
    try testing.expectEqual(5, e.len);
    try testing.expectEqualStrings("a=b", e[0].key.text);
    try testing.expectEqualStrings("1", e[0].value.text);
    try testing.expectEqualStrings("c", e[1].key.text);
    try testing.expect(e[1].value == .null);
    try testing.expect(e[2].key == .null);
    try testing.expectEqualStrings("[1, 2]", e[2].value.text);
    try testing.expectEqualStrings("{'x'=1}", e[3].value.text);
    try testing.expectEqualStrings("2", e[4].key.text);
    try testing.expectEqualStrings("it's", e[4].value.text);
    try testing.expectEqual(0, (try splitMap(a, "{ }")).len);
    for ([_][]const u8{ "", "{a}", "{a = 1", "{a = 1,}", "{a = 1} x", "{= 1}", "[a = 1]", "{a: 1}" }) |bad| {
        try testing.expectError(error.InvalidText, splitMap(a, bad));
    }
}
