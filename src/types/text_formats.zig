//! CSV fields and JSON strings, written by the CLI's output formats and by
//! `COPY ... TO` (design D8 of copy-to).
const std = @import("std");
const Writer = std.Io.Writer;

/// A CSV field (RFC 4180): quoted when it is empty (so that only NULL is
/// an empty field), contains `delimiter`, a quote, CR or LF, or starts or
/// ends with white space; quotes inside are doubled.
pub fn writeCsvField(w: *Writer, text: []const u8, delimiter: u8) Writer.Error!void {
    const needs_quotes = text.len == 0 or
        std.mem.indexOfScalar(u8, text, delimiter) != null or
        std.mem.indexOfAny(u8, text, "\"\n\r") != null or
        std.ascii.isWhitespace(text[0]) or std.ascii.isWhitespace(text[text.len - 1]);
    if (!needs_quotes) return w.writeAll(text);
    try w.writeByte('"');
    for (text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

/// A JSON string with the escapes JSON requires.
pub fn writeJsonString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

// Tests

const testing = std.testing;

fn csv(text: []const u8, delimiter: u8) ![]const u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try writeCsvField(&out.writer, text, delimiter);
    return out.toOwnedSlice();
}

test "CSV fields are quoted only when needed" {
    const cases = [_]struct { []const u8, u8, []const u8 }{
        .{ "abc", ',', "abc" },
        .{ "", ',', "\"\"" },
        .{ "a,b", ',', "\"a,b\"" },
        .{ "a,b", ';', "a,b" },
        .{ "a;b", ';', "\"a;b\"" },
        .{ "a\"b", ',', "\"a\"\"b\"" },
        .{ "a\nb", ',', "\"a\nb\"" },
        .{ " x", ',', "\" x\"" },
        .{ "x\t", ',', "\"x\t\"" },
    };
    for (cases) |c| {
        const got = try csv(c[0], c[1]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c[2], got);
    }
}

test "JSON strings escape quotes, backslashes and control characters" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJsonString(&out.writer, "a\"b\\c\nd\x01é");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001é\"", out.written());
}
