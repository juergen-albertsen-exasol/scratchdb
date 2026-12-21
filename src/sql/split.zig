//! Splits a script into statements at `;` outside strings, quoted names and
//! comments, using the tokenizer so every interface splits the same way.
//! Statements without tokens (empty, or only comments) are dropped. If the
//! text cannot be tokenized, the rest of it from the current statement on
//! becomes the last statement, so the statements before it still run and the
//! syntax error is reported when that one executes.
const std = @import("std");
const tokenizer = @import("tokenizer.zig");

pub const Statement = struct {
    /// Byte range in the script, from the first to the last token.
    start: u32,
    end: u32,

    pub fn text(s: Statement, script: []const u8) []const u8 {
        return script[s.start..s.end];
    }
};

pub fn split(gpa: std.mem.Allocator, script: []const u8) error{OutOfMemory}![]Statement {
    var statements: std.ArrayList(Statement) = .empty;
    errdefer statements.deinit(gpa);
    var failure: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(script, &failure) catch {
        if (std.mem.trim(u8, script, " \t\r\n").len > 0) {
            try statements.append(gpa, .{ .start = 0, .end = @intCast(@min(script.len, std.math.maxInt(u32))) });
        }
        return statements.toOwnedSlice(gpa);
    };
    var current: ?Statement = null;
    while (true) {
        const token = t.next(&failure) catch {
            // Everything from the current statement (or the failure) on.
            const start = if (current) |c| c.start else failure.position;
            try statements.append(gpa, .{ .start = start, .end = @intCast(script.len) });
            break;
        };
        switch (token.kind) {
            .eof => {
                if (current) |c| try statements.append(gpa, c);
                break;
            },
            .semicolon => {
                if (current) |c| try statements.append(gpa, c);
                current = null;
            },
            else => {
                if (current) |*c| {
                    c.end = token.end;
                } else {
                    current = .{ .start = token.start, .end = token.end };
                }
            },
        }
    }
    return statements.toOwnedSlice(gpa);
}

/// For the interactive shell: the byte offset just past the last `;` that
/// ends a statement in `text`, or 0 if there is none. Text that ends inside
/// a string, quoted name or block comment is incomplete, so only `;` before
/// it count. Other tokenizer errors do not hide the `;` after them; the
/// error is reported when that statement runs. Text that is not valid UTF-8
/// counts as complete when it ends with `;`, so it runs and fails.
pub fn complete(text: []const u8) usize {
    var failure: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(text, &failure) catch {
        const trimmed = std.mem.trimEnd(u8, text, " \t\r\n");
        return if (std.mem.endsWith(u8, trimmed, ";")) trimmed.len else 0;
    };
    var end: usize = 0;
    while (true) {
        const token = t.next(&failure) catch {
            if (failure.incomplete) return end;
            // The tokenizer has moved past the bad token; go on from there.
            continue;
        };
        switch (token.kind) {
            .eof => return end,
            .semicolon => end = token.end,
            else => {},
        }
    }
}

/// For the interactive shell's history file (cli-shell spec, "History
/// file"; design D6 of saved-history): whether a statement of `text`
/// carries a secret, so the shell never writes it to disk: `CREATE USER`
/// or `ALTER USER` with the word `PASSWORD`, or `CREATE [OR REPLACE]
/// [PERSISTENT | TEMPORARY | TEMP] SECRET`. Words are identifier tokens
/// (strings and comments are none), compared ASCII case-insensitively.
/// Text that ends inside a string, quoted name or block comment counts as
/// containing `PASSWORD` from there on.
pub fn carriesSecret(text: []const u8) bool {
    var failure: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(text, &failure) catch return false;
    var scan: SecretScan = .{};
    while (true) {
        const token = t.next(&failure) catch {
            if (failure.incomplete) {
                scan.password = true;
                return scan.secret();
            }
            continue;
        };
        switch (token.kind) {
            .eof => return scan.secret(),
            .semicolon => {
                if (scan.secret()) return true;
                scan = .{};
            },
            else => scan.add(if (token.kind == .identifier) token.text(text) else ""),
        }
    }
}

/// The first tokens of one statement (identifiers by their text, others
/// as ""), and whether a later identifier is `PASSWORD`.
const SecretScan = struct {
    words: [5][]const u8 = .{ "", "", "", "", "" },
    count: usize = 0,
    password: bool = false,

    fn add(s: *SecretScan, word: []const u8) void {
        if (s.count > 0 and std.ascii.eqlIgnoreCase(word, "password")) s.password = true;
        if (s.count < s.words.len) s.words[s.count] = word;
        s.count += 1;
    }

    fn is(s: *const SecretScan, i: usize, word: []const u8) bool {
        return i < s.words.len and std.ascii.eqlIgnoreCase(s.words[i], word);
    }

    fn secret(s: *const SecretScan) bool {
        if ((s.is(0, "create") or s.is(0, "alter")) and s.is(1, "user")) return s.password;
        if (!s.is(0, "create")) return false;
        var i: usize = 1;
        if (s.is(i, "or") and s.is(i + 1, "replace")) i += 2;
        if (s.is(i, "persistent") or s.is(i, "temporary") or s.is(i, "temp")) i += 1;
        return s.is(i, "secret");
    }
};

const testing = std.testing;

fn expectSplit(script: []const u8, expected: []const []const u8) !void {
    const statements = try split(testing.allocator, script);
    defer testing.allocator.free(statements);
    try testing.expectEqual(expected.len, statements.len);
    for (expected, statements) |e, s| try testing.expectEqualStrings(e, s.text(script));
}

test "splits at semicolons" {
    try expectSplit("SELECT 1 AS a; SELECT 2 AS b", &.{ "SELECT 1 AS a", "SELECT 2 AS b" });
    try expectSplit("SELECT 1;", &.{"SELECT 1"});
    try expectSplit("  SELECT\n  1  ;\n", &.{"SELECT\n  1"});
}

test "semicolons in strings, quoted names and comments" {
    try expectSplit("SELECT 'x;y' AS s; -- a; comment", &.{"SELECT 'x;y' AS s"});
    try expectSplit("SELECT 1 AS \"a;b\"; /* ; */ SELECT 2", &.{ "SELECT 1 AS \"a;b\"", "SELECT 2" });
    try expectSplit("SELECT X';' AS b; SELECT x'0a'", &.{ "SELECT X';' AS b", "SELECT x'0a'" });
}

test "empty statements are dropped" {
    try expectSplit("", &.{});
    try expectSplit(" ; ;; -- nothing\n", &.{});
    try expectSplit(";SELECT 1;;", &.{"SELECT 1"});
}

test "untokenizable rest becomes the last statement" {
    try expectSplit("SELECT 1 AS a; SELECT 'abc; SELECT 3", &.{ "SELECT 1 AS a", "SELECT 'abc; SELECT 3" });
    try expectSplit("SELECT 1; SELEC 2; SELECT 3", &.{ "SELECT 1", "SELEC 2", "SELECT 3" });
    try expectSplit("SELECT \xff", &.{"SELECT \xff"});
}

test "complete finds the end of the last complete statement" {
    try testing.expectEqual(0, complete(""));
    try testing.expectEqual(0, complete("SELECT 1"));
    try testing.expectEqual(9, complete("SELECT 1;"));
    try testing.expectEqual(9, complete("SELECT 1; SELECT 2"));
    try testing.expectEqual(19, complete("SELECT 1; SELECT 2;  \n"));
    try testing.expectEqual(1, complete(";"));
}

test "complete ignores semicolons in strings, quoted names and comments" {
    try testing.expectEqual(0, complete("SELECT 'a;b'"));
    try testing.expectEqual(0, complete("SELECT 1 AS \"a;b\""));
    try testing.expectEqual(0, complete("SELECT 1 -- ;"));
    try testing.expectEqual(0, complete("SELECT 1 /* ; */"));
    try testing.expectEqual(13, complete("SELECT 'a;b';"));
}

test "complete stops before unterminated input" {
    try testing.expectEqual(9, complete("SELECT 1; SELECT 'x;"));
    try testing.expectEqual(9, complete("SELECT 1; SELECT \"x;"));
    try testing.expectEqual(9, complete("SELECT 1; /* x;"));
    try testing.expectEqual(0, complete("SELECT 'x;\ny"));
    try testing.expectEqual(15, complete("SELECT 'x;\ny' ;"));
}

test "complete counts semicolons after other tokenizer errors" {
    try testing.expectEqual(13, complete("SELECT 1 ? 2;"));
    try testing.expectEqual(10, complete("SELECT \"\";"));
    try testing.expectEqual(9, complete("SELECT \xff;"));
    try testing.expectEqual(0, complete("SELECT \xff"));
}

test "carriesSecret finds statements with secrets" {
    try testing.expect(carriesSecret("CREATE USER bob WITH PASSWORD 'x';"));
    try testing.expect(carriesSecret("alter user bob password 'y'"));
    try testing.expect(!carriesSecret("CREATE USER bob;"));
    try testing.expect(carriesSecret("CREATE OR REPLACE PERSISTENT SECRET s (TYPE s3)"));
    try testing.expect(carriesSecret("create temp secret s (TYPE s3);"));
    try testing.expect(carriesSecret("CREATE TEMPORARY SECRET s (TYPE s3)"));
    try testing.expect(carriesSecret("CREATE SECRET (TYPE s3)"));
    // Strings, comments and quoted names are no words.
    try testing.expect(!carriesSecret("SELECT 'password' AS p;"));
    try testing.expect(!carriesSecret("-- create secret s\nSELECT 1;"));
    try testing.expect(!carriesSecret("CREATE USER bob \"password\";"));
    try testing.expect(!carriesSecret("CREATE TABLE secret (a INT);"));
    try testing.expect(!carriesSecret("SELECT password FROM users;"));
    // Any statement of the buffer counts; PASSWORD belongs to its statement.
    try testing.expect(carriesSecret("SELECT 1; CREATE USER a PASSWORD 'p'; SELECT 2;"));
    try testing.expect(!carriesSecret("CREATE USER a; SELECT password FROM t;"));
    // An unclosed string after the words: PASSWORD may hide in it.
    try testing.expect(carriesSecret("CREATE USER a WITH 'unclosed"));
    try testing.expect(!carriesSecret("SELECT 'unclosed"));
    try testing.expect(!carriesSecret(""));
}
