//! Parser for SQL logic test files (the sqllogictest format, as far as
//! `tests/slt/` uses it).
//!
//! Records are separated by blank lines; `#` starts a comment line. Supported
//! records: `statement ok`, `statement error [regex]`, `query <types>
//! [nosort|rowsort|valuesort]` with expected rows after `----`, `query error
//! [regex]`, `control substitution on|off`, `halt`, `hash-threshold <n>`
//! (ignored). `onlyif <label>` and `skipif <label>` lines before a record are
//! its conditions. A `session <name>` line before a record (in any order
//! with its conditions, at most one) runs it in the session `<name>` of the
//! file's database (design D9 of transactions); records without one run in
//! the default session. `load <path>` (the rest of the line) closes the
//! file's database and opens a new one with the data directory `<path>`,
//! and `restart` closes it and opens it again (design D12 of
//! data-directory; both named as in DuckDB's runner, `scratchdb` dialect
//! only, conditions allowed, no `session` line). Anything else is an error
//! naming the line.
//!
//! In the `sqlite` dialect (SQLite's corpus, design D11 of
//! in-memory-tables) a query may carry a label after its sort mode
//! (`query I rowsort label-7`), which is ignored, and a condition may end
//! in a `#` comment.
const std = @import("std");

pub const SortMode = enum { nosort, rowsort, valuesort };

/// `scratchdb`: our own `.slt` files; `sqlite`: SQLite's sqllogictest corpus.
pub const Dialect = enum { scratchdb, sqlite };

pub const Condition = struct {
    only_if: bool,
    label: []const u8,
};

pub const Kind = union(enum) {
    /// `statement ok`
    statement_ok,
    /// `statement error <regex>` or `query error <regex>`; empty regex matches
    /// any error.
    expect_error: []const u8,
    query: struct {
        types: []const u8,
        sort: SortMode,
        /// Expected result lines, as written.
        expected: []const []const u8,
    },
    control_substitution: bool,
    halt,
    /// `load <path>`: the path as written (`$__TEST_DIR__` not yet
    /// substituted).
    load: []const u8,
    /// `restart`
    restart,
};

pub const Record = struct {
    /// 1-based line of the record's first line (after its conditions).
    line: usize,
    conditions: []const Condition,
    kind: Kind,
    /// The SQL text; empty for control records.
    sql: []const u8,
    /// The session it runs in (`session <name>`); empty for the default.
    session: []const u8 = "",
};

pub const Failure = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const Error = error{ InvalidFile, OutOfMemory };

/// Parses `source`. Allocations come from `arena` and live as long as it.
/// On `error.InvalidFile`, `failure` names the line and the problem.
pub fn parse(arena: std.mem.Allocator, source: []const u8, failure: *Failure) Error![]const Record {
    return parseDialect(arena, source, failure, .scratchdb);
}

/// `parse` for a dialect.
pub fn parseDialect(arena: std.mem.Allocator, source: []const u8, failure: *Failure, dialect: Dialect) Error![]const Record {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw| try lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));

    var records: std.ArrayList(Record) = .empty;
    var conditions: std.ArrayList(Condition) = .empty;
    // The pending `session <name>` line: its name and line number.
    var session: []const u8 = "";
    var session_line: usize = 0;
    var i: usize = 0;
    while (i < lines.items.len) {
        const line = lines.items[i];
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') {
            if (trimmed.len == 0 and conditions.items.len > 0) {
                return fail(failure, i + 1, "condition without a record");
            }
            if (trimmed.len == 0 and session.len > 0) {
                return fail(failure, i + 1, "session without a record");
            }
            i += 1;
            continue;
        }
        var words = std.mem.tokenizeAny(u8, trimmed, " \t");
        const first = words.next().?;
        const line_no = i + 1;
        i += 1;

        if (eql(first, "onlyif") or eql(first, "skipif")) {
            const label = words.next() orelse return fail(failure, line_no, "condition without a label");
            // The corpus comments some conditions (`skipif mssql  # this is allowed`).
            if (words.next()) |rest| {
                if (dialect != .sqlite or rest[0] != '#') return fail(failure, line_no, "condition takes one label");
            }
            try conditions.append(arena, .{ .only_if = eql(first, "onlyif"), .label = label });
            continue;
        }
        if (dialect == .scratchdb and eql(first, "session")) {
            const name = words.next() orelse return fail(failure, line_no, "session without a name");
            if (words.next() != null) return fail(failure, line_no, "session takes one name");
            if (session.len > 0) return fail(failure, line_no, "a second session line for one record");
            session = name;
            session_line = line_no;
            continue;
        }

        var record: Record = .{
            .line = line_no,
            .conditions = try conditions.toOwnedSlice(arena),
            .kind = undefined,
            .sql = "",
            .session = session,
        };
        const record_session_line = session_line;
        session = "";

        if (eql(first, "statement")) {
            const what = words.next() orelse return fail(failure, line_no, "statement needs ok or error");
            if (eql(what, "ok")) {
                if (words.next() != null) return fail(failure, line_no, "unexpected text after statement ok");
                record.kind = .statement_ok;
            } else if (eql(what, "error")) {
                record.kind = .{ .expect_error = restAfter(trimmed, "error") };
            } else return fail(failure, line_no, "statement needs ok or error");
            const body = collect(lines.items, &i, false);
            if (body.sql.len == 0) return fail(failure, line_no, "statement without SQL");
            record.sql = try std.mem.join(arena, "\n", body.sql);
        } else if (eql(first, "query")) {
            const what = words.next() orelse return fail(failure, line_no, "query needs type letters or error");
            if (eql(what, "error")) {
                record.kind = .{ .expect_error = restAfter(trimmed, "error") };
                const body = collect(lines.items, &i, false);
                if (body.sql.len == 0) return fail(failure, line_no, "query without SQL");
                record.sql = try std.mem.join(arena, "\n", body.sql);
            } else {
                for (what) |c| switch (c) {
                    'I', 'R', 'T', '?' => {},
                    else => return fail(failure, line_no, "type letters must be I, R, T or ?"),
                };
                var sort: SortMode = .nosort;
                if (words.next()) |mode| {
                    sort = std.meta.stringToEnum(SortMode, mode) orelse
                        return fail(failure, line_no, "sort mode must be nosort, rowsort or valuesort");
                }
                // SQLite's corpus labels queries after the sort mode.
                if (dialect == .sqlite) _ = words.next();
                if (words.next() != null) return fail(failure, line_no, "unexpected text after the sort mode");
                const body = collect(lines.items, &i, true);
                if (body.sql.len == 0) return fail(failure, line_no, "query without SQL");
                record.sql = try std.mem.join(arena, "\n", body.sql);
                record.kind = .{ .query = .{ .types = what, .sort = sort, .expected = body.expected } };
            }
        } else if (eql(first, "control")) {
            if (record.session.len > 0) return fail(failure, record_session_line, "session before a control record");
            const what = words.next() orelse "";
            const value = words.next() orelse "";
            if (!eql(what, "substitution") or !(eql(value, "on") or eql(value, "off")) or words.next() != null) {
                return fail(failure, line_no, "only control substitution on|off is supported");
            }
            record.kind = .{ .control_substitution = eql(value, "on") };
        } else if (eql(first, "halt")) {
            if (record.session.len > 0) return fail(failure, record_session_line, "session before a control record");
            record.kind = .halt;
        } else if (dialect == .scratchdb and eql(first, "load")) {
            if (record.session.len > 0) return fail(failure, record_session_line, "session before a control record");
            const path = restAfter(trimmed, "load");
            if (path.len == 0) return fail(failure, line_no, "load without a path");
            record.kind = .{ .load = path };
        } else if (dialect == .scratchdb and eql(first, "restart")) {
            if (record.session.len > 0) return fail(failure, record_session_line, "session before a control record");
            if (words.next() != null) return fail(failure, line_no, "unexpected text after restart");
            record.kind = .restart;
        } else if (eql(first, "hash-threshold")) {
            if (record.conditions.len > 0) return fail(failure, line_no, "condition on hash-threshold");
            if (record.session.len > 0) return fail(failure, record_session_line, "session before a control record");
            continue;
        } else {
            return fail(failure, line_no, "unknown record");
        }
        try records.append(arena, record);
    }
    if (conditions.items.len > 0) return fail(failure, lines.items.len, "condition without a record");
    if (session.len > 0) return fail(failure, session_line, "session without a record");
    return records.toOwnedSlice(arena);
}

const Body = struct {
    sql: []const []const u8,
    expected: []const []const u8,
};

/// Collects SQL lines up to a blank line (or `----` for queries), then the
/// expected lines up to the next blank line. Advances `i` past the body.
fn collect(lines: []const []const u8, i: *usize, is_query: bool) Body {
    const start = i.*;
    while (i.* < lines.len) : (i.* += 1) {
        const line = lines[i.*];
        if (std.mem.trim(u8, line, " \t").len == 0) break;
        if (is_query and eql(line, "----")) break;
    }
    const sql = lines[start..i.*];
    var expected: []const []const u8 = &.{};
    if (i.* < lines.len and eql(lines[i.*], "----")) {
        i.* += 1;
        const result_start = i.*;
        while (i.* < lines.len and lines[i.*].len != 0) : (i.* += 1) {}
        expected = lines[result_start..i.*];
    }
    return .{ .sql = sql, .expected = expected };
}

fn restAfter(line: []const u8, word: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, word).?;
    return std.mem.trim(u8, line[at + word.len ..], " \t");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn fail(failure: *Failure, line: usize, message: []const u8) Error {
    failure.* = .{ .line = line, .message = message };
    return error.InvalidFile;
}

const testing = std.testing;

fn parseTest(arena: *std.heap.ArenaAllocator, source: []const u8) ![]const Record {
    var failure: Failure = .{};
    return parse(arena.allocator(), source, &failure);
}

test "statements, queries and comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try parseTest(&arena,
        \\# spec: something
        \\
        \\statement ok
        \\CREATE TABLE t (a INTEGER)
        \\
        \\statement error Error \[syntax\]:
        \\SELEC 1
        \\
        \\query IT rowsort
        \\SELECT a,
        \\  b FROM t
        \\----
        \\1 x
        \\2 y
        \\
        \\query error Error \[binding\]: .*foo
        \\SELECT foo
        \\
        \\query I
        \\SELECT 1 WHERE false
        \\
    );
    try testing.expectEqual(5, records.len);
    try testing.expect(records[0].kind == .statement_ok);
    try testing.expectEqualStrings("CREATE TABLE t (a INTEGER)", records[0].sql);
    try testing.expectEqual(3, records[0].line);
    try testing.expectEqualStrings("Error \\[syntax\\]:", records[1].kind.expect_error);
    const q = records[2].kind.query;
    try testing.expectEqualStrings("IT", q.types);
    try testing.expectEqual(SortMode.rowsort, q.sort);
    try testing.expectEqualStrings("SELECT a,\n  b FROM t", records[2].sql);
    try testing.expectEqual(2, q.expected.len);
    try testing.expectEqualStrings("2 y", q.expected[1]);
    try testing.expectEqualStrings("Error \\[binding\\]: .*foo", records[3].kind.expect_error);
    try testing.expectEqual(0, records[4].kind.query.expected.len);
}

test "empty error regex, conditions, control records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try parseTest(&arena,
        \\control substitution on
        \\
        \\hash-threshold 8
        \\
        \\onlyif tables
        \\skipif parquet
        \\statement error
        \\SELECT 1
        \\
        \\halt
    );
    try testing.expectEqual(3, records.len);
    try testing.expect(records[0].kind.control_substitution);
    try testing.expectEqualStrings("", records[1].kind.expect_error);
    try testing.expectEqual(2, records[1].conditions.len);
    try testing.expect(records[1].conditions[0].only_if);
    try testing.expectEqualStrings("tables", records[1].conditions[0].label);
    try testing.expect(!records[1].conditions[1].only_if);
    try testing.expect(records[2].kind == .halt);
}

test "the sqlite dialect ignores a label after the sort mode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "query I rowsort label-1\nSELECT 1\n----\n1\n";
    var failure: Failure = .{};
    const records = try parseDialect(arena.allocator(), source, &failure, .sqlite);
    try testing.expectEqual(SortMode.rowsort, records[0].kind.query.sort);
    try testing.expectError(error.InvalidFile, parse(arena.allocator(), source, &failure));
}

test "the sqlite dialect allows a comment after a condition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source = "skipif mssql  # this is allowed\nstatement ok\nSELECT 1\n";
    var failure: Failure = .{};
    const records = try parseDialect(arena.allocator(), source, &failure, .sqlite);
    try testing.expectEqualStrings("mssql", records[0].conditions[0].label);
    try testing.expectError(error.InvalidFile, parse(arena.allocator(), source, &failure));
}

test "session lines name a record's session" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try parseTest(&arena,
        \\session a
        \\statement ok
        \\BEGIN
        \\
        \\onlyif tables
        \\session b
        \\skipif parquet
        \\query I
        \\SELECT 1
        \\----
        \\1
        \\
        \\statement ok
        \\COMMIT
        \\
    );
    try testing.expectEqual(3, records.len);
    try testing.expectEqualStrings("a", records[0].session);
    try testing.expectEqual(2, records[0].line);
    try testing.expectEqualStrings("b", records[1].session);
    try testing.expectEqual(2, records[1].conditions.len);
    try testing.expectEqualStrings("", records[2].session);
}

test "load and restart records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try parseTest(&arena,
        \\load $__TEST_DIR__/my db
        \\
        \\statement ok
        \\CREATE TABLE t (a INTEGER)
        \\
        \\onlyif tables
        \\restart
        \\
    );
    try testing.expectEqual(3, records.len);
    try testing.expectEqualStrings("$__TEST_DIR__/my db", records[0].kind.load);
    try testing.expect(records[2].kind == .restart);
    try testing.expectEqual(1, records[2].conditions.len);
    // Not in the sqlite dialect.
    var failure: Failure = .{};
    try testing.expectError(error.InvalidFile, parseDialect(arena.allocator(), "restart\n", &failure, .sqlite));
}

test "errors name the line" {
    const cases = [_]struct { source: []const u8, line: usize }{
        .{ .source = "statement ok\nSELECT 1\n\nfrobnicate\n", .line = 4 },
        .{ .source = "query X\nSELECT 1\n", .line = 1 },
        .{ .source = "query I sideways\nSELECT 1\n", .line = 1 },
        .{ .source = "onlyif\nstatement ok\nSELECT 1\n", .line = 1 },
        .{ .source = "onlyif tables\n\nstatement ok\nSELECT 1\n", .line = 2 },
        .{ .source = "statement ok\n\n", .line = 1 },
        .{ .source = "control substitution maybe\n", .line = 1 },
        .{ .source = "session a\nsession b\nstatement ok\nSELECT 1\n", .line = 2 },
        .{ .source = "session a\nhalt\n", .line = 1 },
        .{ .source = "statement ok\nSELECT 1\n\nsession a\ncontrol substitution on\n", .line = 4 },
        .{ .source = "session\nstatement ok\nSELECT 1\n", .line = 1 },
        .{ .source = "session a\n\nstatement ok\nSELECT 1\n", .line = 2 },
        .{ .source = "statement ok\nSELECT 1\n\nsession a\n", .line = 5 },
        .{ .source = "statement ok\nSELECT 1\n\nload\n", .line = 4 },
        .{ .source = "load  \n", .line = 1 },
        .{ .source = "session a\nload x\n", .line = 1 },
        .{ .source = "session a\nrestart\n", .line = 1 },
        .{ .source = "restart now\n", .line = 1 },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var failure: Failure = .{};
        try testing.expectError(error.InvalidFile, parse(arena.allocator(), case.source, &failure));
        try testing.expectEqual(case.line, failure.line);
    }
}

test "every file under tests/slt parses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/slt", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".slt")) continue;
        const source = try dir.readFileAlloc(io, entry.path, a, .unlimited);
        var failure: Failure = .{};
        _ = parse(a, source, &failure) catch |err| {
            std.debug.print("{s}:{d}: {s}\n", .{ entry.path, failure.line, failure.message });
            return err;
        };
        count += 1;
    }
    try testing.expect(count > 30);
}
