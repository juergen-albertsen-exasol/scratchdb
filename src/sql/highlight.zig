//! What the interactive shell colors (cli-shell spec, "Syntax
//! highlighting"; design D1 and D4 of syntax-highlighting): the spans of
//! keywords, type names, strings, numbers and comments in a buffer, worked out over
//! the tokenizer with comments on. A statement being typed is often
//! unfinished: an unclosed string or comment colors the rest, and a
//! character the tokenizer cannot read is skipped.
const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const complete = @import("complete.zig");

pub const Class = enum { keyword, type, string, number, comment };

/// The keywords that name a built-in type, colored apart (design D2 of
/// highlight-colors).
const type_names = [_][]const u8{
    "BIGINT", "BOOLEAN",  "BYTEA", "DATE",      "DECIMAL", "DOUBLE", "INTEGER", "INTERVAL",
    "REAL",   "SMALLINT", "TIME",  "TIMESTAMP", "TINYINT", "UUID",   "VARCHAR",
};

/// Whether `word` is a type name, ignoring ASCII case.
pub fn isTypeName(word: []const u8) bool {
    for (type_names) |k| {
        if (std.ascii.eqlIgnoreCase(k, word)) return true;
    }
    return false;
}

pub const Span = struct {
    start: usize,
    end: usize,
    class: Class,
};

/// Whether `word` is one of the keywords Tab completion offers, ignoring
/// ASCII case (design D1).
pub fn isKeyword(word: []const u8) bool {
    for (complete.statement_keywords) |k| {
        if (std.ascii.eqlIgnoreCase(k, word)) return true;
    }
    for (complete.keywords) |k| {
        if (std.ascii.eqlIgnoreCase(k, word)) return true;
    }
    return false;
}

/// Appends the colored spans of `text` to `out`, in text order. Text that
/// is not valid UTF-8 gets none.
pub fn spans(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Span)) error{OutOfMemory}!void {
    var failure: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(text, &failure) catch return;
    t.comments = true;
    while (true) {
        const token = t.next(&failure) catch {
            const at = failure.position;
            if (failure.incomplete) {
                // The rest is the token that started at `at`.
                const class: ?Class = switch (text[at]) {
                    '\'', 'x', 'X' => .string,
                    '/' => .comment,
                    else => null,
                };
                if (class) |c| try out.append(gpa, .{ .start = at, .end = text.len, .class = c });
                return;
            }
            // Go on after the character that failed.
            var pos: usize = @max(t.pos, at + 1);
            while (pos < text.len and text[pos] & 0xc0 == 0x80) pos += 1;
            t.pos = @intCast(pos);
            continue;
        };
        const class: Class = switch (token.kind) {
            .eof => return,
            .identifier => if (isTypeName(token.text(text))) .type else if (isKeyword(token.text(text))) .keyword else continue,
            .string, .binary_string => .string,
            .integer, .decimal, .float => .number,
            .comment => .comment,
            else => continue,
        };
        try out.append(gpa, .{ .start = token.start, .end = token.end, .class = class });
    }
}

const testing = std.testing;

/// `text` with each span written as `<class:text>`.
fn marked(text: []const u8) ![]u8 {
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(testing.allocator);
    try spans(testing.allocator, text, &list);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var pos: usize = 0;
    for (list.items) |s| {
        try out.appendSlice(testing.allocator, text[pos..s.start]);
        try out.print(testing.allocator, "<{s}:{s}>", .{ @tagName(s.class), text[s.start..s.end] });
        pos = s.end;
    }
    try out.appendSlice(testing.allocator, text[pos..]);
    return out.toOwnedSlice(testing.allocator);
}

fn expectMarked(text: []const u8, expected: []const u8) !void {
    const got = try marked(text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "keywords in any case, also in place of names" {
    try expectMarked("select date, upper(x) FROM t", "<keyword:select> <type:date>, upper(x) <keyword:FROM> t");
    try expectMarked("Prepare CHECKPOINT varchar zone", "<keyword:Prepare> <keyword:CHECKPOINT> <type:varchar> <keyword:zone>");
    // Words of SET and SHOW, functions and names stay plain.
    try expectMarked("global tables count x_1", "global tables count x_1");
    try testing.expect(isKeyword("SeLeCt"));
    try testing.expect(!isKeyword("selec"));
}

test "type names" {
    try expectMarked("CAST(x AS Integer), INTERVAL 3 DAY", "<keyword:CAST>(x <keyword:AS> <type:Integer>), <type:INTERVAL> <number:3> DAY");
    try expectMarked("BIGINT BOOLEAN BYTEA DECIMAL DOUBLE REAL SMALLINT TIME TIMESTAMP TINYINT UUID", "<type:BIGINT> <type:BOOLEAN> <type:BYTEA> <type:DECIMAL> <type:DOUBLE> <type:REAL> <type:SMALLINT> <type:TIME> <type:TIMESTAMP> <type:TINYINT> <type:UUID>");
    // Constructors and `ZONE` stay keywords; aliases outside the list stay plain.
    try expectMarked("ARRAY MAP STRUCT ROW ZONE int text", "<keyword:ARRAY> <keyword:MAP> <keyword:STRUCT> <keyword:ROW> <keyword:ZONE> int text");
    // Every type name is a keyword of completion's list.
    for (type_names) |t| try testing.expect(isKeyword(t));
}

test "strings, numbers and comments" {
    try expectMarked("SELECT 'a''b', X'0a', x'', 42 -- note", "<keyword:SELECT> <string:'a''b'>, <string:X'0a'>, <string:x''>, <number:42> <comment:-- note>");
    try expectMarked("1.5 .5 1. 1e3 2.5E-3 /* c */+1", "<number:1.5> <number:.5> <number:1.> <number:1e3> <number:2.5E-3> <comment:/* c */>+<number:1>");
    try expectMarked("-- one\n-- two", "<comment:-- one>\n<comment:-- two>");
}

test "quoted names, operators and parameters stay plain" {
    try expectMarked("\"Select\" $1 ? :: || <>", "\"Select\" $1 ? :: || <>");
}

test "unclosed tokens color the rest" {
    try expectMarked("SELECT 'ab", "<keyword:SELECT> <string:'ab>");
    try expectMarked("SELECT 'a\nb", "<keyword:SELECT> <string:'a\nb>");
    try expectMarked("SELECT X'ab", "<keyword:SELECT> <string:X'ab>");
    try expectMarked("1 /* open\nselect", "<number:1> <comment:/* open\nselect>");
    try expectMarked("SELECT \"Na me from", "<keyword:SELECT> \"Na me from");
}

test "unreadable characters are skipped" {
    try expectMarked("SELECT # 1", "<keyword:SELECT> # <number:1>");
    try expectMarked("a | b ! $ from \"\" 2", "a | b ! $ <keyword:from> \"\" <number:2>");
}

test "empty text" {
    try expectMarked("", "");
    try expectMarked("   \n", "   \n");
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const text = buf[0..smith.slice(&buf)];
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(testing.allocator);
    try spans(testing.allocator, text, &list);
    const valid = std.unicode.utf8ValidateSlice(text);
    var pos: usize = 0;
    for (list.items) |s| {
        try testing.expect(valid);
        try testing.expect(pos <= s.start and s.start < s.end and s.end <= text.len);
        try testing.expect(text[s.start] & 0xc0 != 0x80);
        try testing.expect(s.end == text.len or text[s.end] & 0xc0 != 0x80);
        pos = s.end;
    }
}

test "fuzz: spans stay in order and on character boundaries" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "SELECT 'a', 1.5e3 -- c\n/* d */ FROM t",
        "SELECT 'unclosed",
        "x'ab /* \"q # $ | ! \xc3\xa9",
        "\xff\xfe select",
    } });
}
