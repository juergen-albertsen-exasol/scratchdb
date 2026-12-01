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
