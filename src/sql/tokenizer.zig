//! SQL tokenizer. Produces tokens with byte spans into the source text;
//! keywords are identifiers here and are recognized case-insensitively by the
//! parser. Comments (`-- ...` and `/* ... */`) and whitespace are skipped,
//! unless `Tokenizer.comments` asks for comments (the shell's highlighting).
const std = @import("std");

pub const Kind = enum {
    identifier,
    /// `"name"`; the span includes the quotes, `""` stands for one quote.
    quoted_identifier,
    /// Digits only: `42`.
    integer,
    /// Digits with a decimal point: `1.5`, `.5`, `1.`.
    decimal,
    /// A number with an exponent: `1e20`, `2.5E-3`.
    float,
    /// `'text'`; the span includes the quotes, `''` stands for one quote.
    string,
    /// `X'AB01'` or `x'ab01'` (no space before the quote); the span
    /// includes the letter and the quotes. The parser checks the digits.
    binary_string,
    plus,
    minus,
    star,
    slash,
    slash_slash,
    percent,
    concat,
    eq,
    neq,
    lt,
    le,
    gt,
    ge,
    /// `~`, `~*`, `!~`, `!~*`: regular expression matches.
    tilde,
    tilde_star,
    not_tilde,
    not_tilde_star,
    lparen,
    rparen,
    /// `[` and `]`: only the parser's message for list columns uses them
    /// so far (design D1 of in-memory-tables).
    lbracket,
    rbracket,
    comma,
    dot,
    semicolon,
    double_colon,
    /// `:` alone: slices `l[a:b]` (design D5 of list-values), and the
    /// keys of struct literals.
    colon,
    /// `{` and `}`: struct literals (design D4 of structs).
    lbrace,
    rbrace,
    /// `:=`: named arguments (`struct_pack(a := 1)`).
    colon_equals,
    /// `?` or `$` followed by digits (`$12`): a statement parameter
    /// (design D1 of statement-parameters).
    parameter,
    /// `-- ...` (without its line break) or `/* ... */`; only with
    /// `Tokenizer.comments` (design D4 of syntax-highlighting).
    comment,
    eof,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,

    pub fn text(t: Token, source: []const u8) []const u8 {
        return source[t.start..t.end];
    }
};

/// Where and why tokenizing failed.
pub const Failure = struct {
    position: u32 = 0,
    message: []const u8 = "",
    /// The text ended inside a string, quoted name or block comment: more
    /// input could make it valid (the interactive shell keeps reading).
    incomplete: bool = false,
};

pub const Error = error{SyntaxError};

pub const Tokenizer = struct {
    source: []const u8,
    pos: u32 = 0,
    /// Return comments as `comment` tokens instead of skipping them.
    comments: bool = false,

    /// Fails with a syntax error if `source` is not valid UTF-8.
    pub fn init(source: []const u8, failure: *Failure) Error!Tokenizer {
        if (source.len > std.math.maxInt(u32)) return fail(failure, 0, "statement too long");
        if (!std.unicode.utf8ValidateSlice(source)) {
            var i: usize = 0;
            while (i < source.len) {
                const n = std.unicode.utf8ByteSequenceLength(source[i]) catch break;
                if (i + n > source.len or !std.unicode.utf8ValidateSlice(source[i .. i + n])) break;
                i += n;
            }
            return fail(failure, @intCast(i), "invalid UTF-8 in SQL text");
        }
        return .{ .source = source };
    }

    pub fn next(t: *Tokenizer, failure: *Failure) Error!Token {
        if (try t.skipSpaceAndComments(failure)) |comment| return comment;
        const s = t.source;
        const start = t.pos;
        if (t.pos >= s.len) return .{ .kind = .eof, .start = start, .end = start };
        const c = s[t.pos];
        t.pos += 1;
        const kind: Kind = switch (c) {
            'x', 'X' => if (t.eat('\'')) blk: {
                try t.quoted('\'', start, failure, "unterminated binary string");
                break :blk .binary_string;
            } else blk: {
                while (t.pos < s.len and isIdentChar(s[t.pos])) t.pos += 1;
                break :blk .identifier;
            },
            'a'...'w', 'y', 'z', 'A'...'W', 'Y', 'Z', '_', 0x80...0xff => blk: {
                while (t.pos < s.len and isIdentChar(s[t.pos])) t.pos += 1;
                break :blk .identifier;
            },
            '0'...'9' => t.number(),
            '.' => if (t.pos < s.len and std.ascii.isDigit(s[t.pos])) blk: {
                t.pos -= 1;
                break :blk t.number();
            } else .dot,
            '\'' => blk: {
                try t.quoted('\'', start, failure, "unterminated string");
                break :blk .string;
            },
            '"' => blk: {
                try t.quoted('"', start, failure, "unterminated quoted name");
                if (t.pos - start == 2) return fail(failure, start, "empty quoted name");
                break :blk .quoted_identifier;
            },
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => if (t.eat('/')) .slash_slash else .slash,
            '%' => .percent,
            '|' => if (t.eat('|')) .concat else return fail(failure, start, "unexpected character \"|\""),
            '=' => .eq,
            '!' => if (t.eat('='))
                .neq
            else if (t.eat('~'))
                (if (t.eat('*')) .not_tilde_star else .not_tilde)
            else
                return fail(failure, start, "unexpected character \"!\""),
            '~' => if (t.eat('*')) .tilde_star else .tilde,
            '<' => if (t.eat('=')) .le else if (t.eat('>')) .neq else .lt,
            '>' => if (t.eat('=')) .ge else .gt,
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            ',' => .comma,
            ';' => .semicolon,
            ':' => if (t.eat(':')) .double_colon else if (t.eat('=')) .colon_equals else .colon,
            '?' => .parameter,
            '$' => if (t.pos < s.len and std.ascii.isDigit(s[t.pos])) blk: {
                while (t.pos < s.len and std.ascii.isDigit(s[t.pos])) t.pos += 1;
                break :blk .parameter;
            } else return fail(failure, start, "unexpected character \"$\""),
            '{' => .lbrace,
            '}' => .rbrace,
            else => return fail(failure, start, "unexpected character"),
        };
        return .{ .kind = kind, .start = start, .end = t.pos };
    }

    fn eat(t: *Tokenizer, c: u8) bool {
        if (t.pos < t.source.len and t.source[t.pos] == c) {
            t.pos += 1;
            return true;
        }
        return false;
    }

    /// Called at the first digit or a leading `.`.
    fn number(t: *Tokenizer) Kind {
        const s = t.source;
        var kind: Kind = .integer;
        while (t.pos < s.len and std.ascii.isDigit(s[t.pos])) t.pos += 1;
        if (t.pos < s.len and s[t.pos] == '.') {
            kind = .decimal;
            t.pos += 1;
            while (t.pos < s.len and std.ascii.isDigit(s[t.pos])) t.pos += 1;
        }
        if (t.pos < s.len and (s[t.pos] == 'e' or s[t.pos] == 'E')) {
            var p = t.pos + 1;
            if (p < s.len and (s[p] == '+' or s[p] == '-')) p += 1;
            if (p < s.len and std.ascii.isDigit(s[p])) {
                while (p < s.len and std.ascii.isDigit(s[p])) p += 1;
                t.pos = p;
                kind = .float;
            }
        }
        return kind;
    }

    fn quoted(t: *Tokenizer, quote: u8, start: u32, failure: *Failure, message: []const u8) Error!void {
        const s = t.source;
        while (t.pos < s.len) {
            if (s[t.pos] == quote) {
                if (t.pos + 1 < s.len and s[t.pos + 1] == quote) {
                    t.pos += 2;
                    continue;
                }
                t.pos += 1;
                return;
            }
            t.pos += 1;
        }
        return failIncomplete(failure, start, message);
    }

    /// Skips blanks and comments; with `comments`, stops after a comment
    /// and returns it.
    fn skipSpaceAndComments(t: *Tokenizer, failure: *Failure) Error!?Token {
        const s = t.source;
        while (t.pos < s.len) {
            const c = s[t.pos];
            const start = t.pos;
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0b' or c == '\x0c') {
                t.pos += 1;
                continue;
            } else if (c == '-' and t.pos + 1 < s.len and s[t.pos + 1] == '-') {
                while (t.pos < s.len and s[t.pos] != '\n') t.pos += 1;
            } else if (c == '/' and t.pos + 1 < s.len and s[t.pos + 1] == '*') {
                const end = std.mem.indexOfPos(u8, s, t.pos + 2, "*/") orelse
                    return failIncomplete(failure, start, "unterminated comment");
                t.pos = @intCast(end + 2);
            } else break;
            if (t.comments) return .{ .kind = .comment, .start = start, .end = t.pos };
        }
        return null;
    }
};

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn fail(failure: *Failure, position: u32, message: []const u8) Error {
    failure.* = .{ .position = position, .message = message };
    return error.SyntaxError;
}

fn failIncomplete(failure: *Failure, position: u32, message: []const u8) Error {
    failure.* = .{ .position = position, .message = message, .incomplete = true };
    return error.SyntaxError;
}

/// The value of a string or quoted-name token: quotes removed, doubled
/// quotes collapsed. Allocates only when there is something to collapse.
pub fn unquote(arena: std.mem.Allocator, token_text: []const u8) error{OutOfMemory}![]const u8 {
    const quote = token_text[0];
    const inner = token_text[1 .. token_text.len - 1];
    const doubled = [2]u8{ quote, quote };
    if (std.mem.indexOf(u8, inner, &doubled) == null) return inner;
    return std.mem.replaceOwned(u8, arena, inner, &doubled, doubled[0..1]);
}

const testing = std.testing;

fn expectKinds(source: []const u8, expected: []const Kind) !void {
    var failure: Failure = .{};
    var t = try Tokenizer.init(source, &failure);
    for (expected) |kind| {
        const token = try t.next(&failure);
        try testing.expectEqual(kind, token.kind);
    }
    try testing.expectEqual(Kind.eof, (try t.next(&failure)).kind);
}

fn expectFailure(source: []const u8, position: u32, message: []const u8) !void {
    try expectFailureKind(source, position, message, false);
}

fn expectIncomplete(source: []const u8, position: u32, message: []const u8) !void {
    try expectFailureKind(source, position, message, true);
}

fn expectFailureKind(source: []const u8, position: u32, message: []const u8, incomplete: bool) !void {
    var failure: Failure = .{};
    const result = blk: {
        var t = Tokenizer.init(source, &failure) catch |err| break :blk err;
        while (true) {
            const token = t.next(&failure) catch |err| break :blk err;
            if (token.kind == .eof) return error.TestExpectedError;
        }
    };
    try testing.expectEqual(error.SyntaxError, result);
    try testing.expectEqual(position, failure.position);
    try testing.expectEqualStrings(message, failure.message);
    try testing.expectEqual(incomplete, failure.incomplete);
}

test "identifiers, keywords and quoted names" {
    try expectKinds("SELECT select_1 Ünïcode \"Na\"\"me\"", &.{ .identifier, .identifier, .identifier, .quoted_identifier });
    var failure: Failure = .{};
    var t = try Tokenizer.init("  sElEcT  x", &failure);
    const token = try t.next(&failure);
    try testing.expectEqualStrings("sElEcT", token.text(t.source));
    try testing.expectEqual(2, token.start);
}

test "numbers" {
    try expectKinds("42 1.5 .5 1. 1e20 2.5E-3 1e+5", &.{ .integer, .decimal, .decimal, .decimal, .float, .float, .float });
    // `1e` is the integer 1 followed by the identifier e
    try expectKinds("1e", &.{ .integer, .identifier });
    try expectKinds("t.x", &.{ .identifier, .dot, .identifier });
}

test "strings" {
    try expectKinds("'abc' 'it''s' ''", &.{ .string, .string, .string });
    const arena = testing.allocator;
    const v = try unquote(arena, "'it''s'");
    defer arena.free(v);
    try testing.expectEqualStrings("it's", v);
    try testing.expectEqualStrings("abc", try unquote(arena, "'abc'"));
    try testing.expectEqualStrings("", try unquote(arena, "''"));
}

test "binary strings" {
    try expectKinds("X'AB01' x'' X 'a' xy'a' x", &.{ .binary_string, .binary_string, .identifier, .string, .identifier, .string, .identifier });
    try expectIncomplete("SELECT X'AB", 7, "unterminated binary string");
    var failure: Failure = .{};
    var t = try Tokenizer.init("x'0a'", &failure);
    try testing.expectEqualStrings("x'0a'", (try t.next(&failure)).text(t.source));
}

test "operators" {
    try expectKinds("+ - * / // % || = <> != < <= > >= ( ) , . ; ::", &.{
        .plus, .minus, .star, .slash, .slash_slash, .percent, .concat, .eq,  .neq,       .neq,
        .lt,   .le,    .gt,   .ge,    .lparen,      .rparen,  .comma,  .dot, .semicolon, .double_colon,
    });
    try expectKinds("~ ~* !~ !~* a~b", &.{ .tilde, .tilde_star, .not_tilde, .not_tilde_star, .identifier, .tilde, .identifier });
    try expectKinds("1-2", &.{ .integer, .minus, .integer });
    try expectKinds("x::INT", &.{ .identifier, .double_colon, .identifier });
}

test "parameters" {
    try expectKinds("? $1 $12 ?? a=?", &.{ .parameter, .parameter, .parameter, .parameter, .parameter, .identifier, .eq, .parameter });
    try expectKinds("'?' \"$1\" -- ? $1\n/* ? */", &.{ .string, .quoted_identifier });
    var failure: Failure = .{};
    var t = try Tokenizer.init("$123+1", &failure);
    try testing.expectEqualStrings("$123", (try t.next(&failure)).text(t.source));
}

test "comments as tokens" {
    var failure: Failure = .{};
    const source = "SELECT -- a\n 1 /* b */+2--c";
    var t = try Tokenizer.init(source, &failure);
    t.comments = true;
    const expected = [_]struct { Kind, []const u8 }{
        .{ .identifier, "SELECT" }, .{ .comment, "-- a" }, .{ .integer, "1" },
        .{ .comment, "/* b */" },   .{ .plus, "+" },       .{ .integer, "2" },
        .{ .comment, "--c" },
    };
    for (expected) |e| {
        const token = try t.next(&failure);
        try testing.expectEqual(e[0], token.kind);
        try testing.expectEqualStrings(e[1], token.text(source));
    }
    try testing.expectEqual(Kind.eof, (try t.next(&failure)).kind);
    // Without the option they are skipped, as before.
    try expectKinds(source, &.{ .identifier, .integer, .plus, .integer });
    // An unclosed block comment still fails as incomplete.
    var u = try Tokenizer.init("1 /* x", &failure);
    u.comments = true;
    _ = try u.next(&failure);
    try testing.expectError(error.SyntaxError, u.next(&failure));
    try testing.expect(failure.incomplete);
    try testing.expectEqual(2, failure.position);
}

test "comments and whitespace" {
    try expectKinds("SELECT -- a comment; with semicolon\n 1 /* block\n comment */ + 2", &.{ .identifier, .integer, .plus, .integer });
    try expectKinds("1 -- comment at the end", &.{.integer});
}

test "syntax errors" {
    try expectIncomplete("SELECT 'abc", 7, "unterminated string");
    try expectIncomplete("SELECT \"abc", 7, "unterminated quoted name");
    try expectIncomplete("SELECT /* x", 7, "unterminated comment");
    try expectFailure("SELECT 1 # 2", 9, "unexpected character");
    try expectFailure("SELECT $x", 7, "unexpected character \"$\"");
    try expectFailure("SELECT $", 7, "unexpected character \"$\"");
    try expectFailure("SELECT \"\"", 7, "empty quoted name");
    try expectFailure("SELECT 'a\xffb'", 9, "invalid UTF-8 in SQL text");
}
