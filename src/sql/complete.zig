//! What Tab completes in the interactive shell (cli-shell spec, "Tab
//! completion"; design D1, D2 and D8 of tab-completion): the word before
//! the cursor, the kind of names that fit where it stands, its qualifier,
//! the relations its statement names, and the keywords to offer. Worked
//! out over the tokenizer, not the parser: a statement being typed is
//! usually incomplete.
const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const parser = @import("parser.zig");
const Token = tokenizer.Token;

pub const Kind = enum {
    /// Nothing to complete: inside a string, quoted name, comment or
    /// number, or an empty word with only blanks before it on its line.
    none,
    /// A meta command: the word includes its `.`.
    meta,
    /// The first word of a statement.
    statement,
    /// A table, view, schema, catalog or table function.
    relation,
    /// A setting's name after `SET` or `RESET`.
    setting,
    /// The word after `SHOW`.
    show,
    /// Columns, functions and keywords.
    names,
};

/// A table or view the statement names: one to three name parts, unquoted,
/// and its alias.
pub const Relation = struct {
    parts: []const []const u8,
    alias: ?[]const u8 = null,
};

pub const Context = struct {
    kind: Kind,
    /// Byte offset where the word starts; the word ends at the cursor.
    start: usize,
    word: []const u8,
    /// The names before the word, each followed by `.` (unquoted).
    qualifier: []const []const u8 = &.{},
    /// The relations of the word's statement, before and after it.
    relations: []const Relation = &.{},
    /// The keywords to offer, upper case.
    keywords: []const []const u8 = &.{},
};

pub const meta_commands = [_][]const u8{ ".help", ".quit" };

pub const statement_keywords = [_][]const u8{
    "ABORT",   "ATTACH",   "BEGIN",    "CHECKPOINT", "COMMIT",  "COPY",   "CREATE", "DEALLOCATE",
    "DELETE",  "DESCRIBE", "DETACH",   "DROP",       "EXECUTE", "INSERT", "LOAD",   "MERGE",
    "PREPARE", "RESET",    "ROLLBACK", "SELECT",     "SET",     "SHOW",   "START",  "UPDATE",
    "VALUES",  "WITH",
};

/// Keywords offered among columns and functions: clause words, operators
/// spelled as words, and type names.
pub const keywords = [_][]const u8{
    "ALL",        "AND",       "ANY",       "ARRAY",     "AS",        "ASC",       "AT",           "BETWEEN",
    "BIGINT",     "BOOLEAN",   "BY",        "BYTEA",     "CASCADE",   "CASE",      "CAST",         "CONFLICT",
    "CROSS",      "CUBE",      "CURRENT",   "DATE",      "DECIMAL",   "DEFAULT",   "DESC",         "DISTINCT",
    "DO",         "DOUBLE",    "ELSE",      "END",       "ESCAPE",    "EXCEPT",    "EXCLUDE",      "EXISTS",
    "FALSE",      "FETCH",     "FILTER",    "FIRST",     "FOLLOWING", "FROM",      "FULL",         "GROUP",
    "GROUPING",   "GROUPS",    "HAVING",    "IF",        "IGNORE",    "ILIKE",     "IN",           "INNER",
    "INTEGER",    "INTERSECT", "INTERVAL",  "INTO",      "IS",        "JOIN",      "KEY",          "LAST",
    "LATERAL",    "LEFT",      "LIKE",      "LIMIT",     "MAP",       "MATCHED",   "MATERIALIZED", "NATURAL",
    "NOT",        "NOTHING",   "NULL",      "NULLS",     "OFFSET",    "ON",        "OR",           "ORDER",
    "ORDINALITY", "OUTER",     "OVER",      "OVERWRITE", "PARTITION", "PRECEDING", "PRIMARY",      "QUALIFY",
    "RANGE",      "REAL",      "RECURSIVE", "REPLACE",   "RESPECT",   "RESTRICT",  "RIGHT",        "ROLLUP",
    "ROW",        "ROWS",      "SCHEMA",    "SELECT",    "SETS",      "SIMILAR",   "SMALLINT",     "STRUCT",
    "TABLE",      "THEN",      "TIME",      "TIMESTAMP", "TINYINT",   "TO",        "TRUE",         "UNBOUNDED",
    "UNION",      "UNIQUE",    "UNKNOWN",   "USING",     "UUID",      "VALUES",    "VARCHAR",      "VIEW",
    "WHEN",       "WHERE",     "WINDOW",    "WITH",      "WITHIN",    "ZONE",
};

pub const show_words = [_][]const u8{ "ALL", "DATABASES", "SCHEMAS", "TABLES" };
pub const set_words = [_][]const u8{ "GLOBAL", "LOCAL", "SESSION" };
pub const reset_words = [_][]const u8{ "ALL", "GLOBAL", "SESSION" };

/// Words before a name that make it a relation.
const relation_words = [_][]const u8{ "from", "join", "into", "update", "table", "view", "describe" };
/// Words after which a relation of the statement is read.
const source_words = [_][]const u8{ "from", "join", "update", "into" };
/// Clause words: the nearest one before a comma says whether the comma is
/// in a `FROM` list; none of them is an alias.
const clause_words = [_][]const u8{ "from", "where", "group", "having", "order", "select", "on", "using", "set", "values", "limit", "offset", "window", "qualify", "union", "intersect", "except", "returning", "fetch", "join" };
/// Words after a relation that are no alias.
const not_alias = [_][]const u8{ "inner", "left", "right", "full", "cross", "natural", "outer", "lateral", "with", "as", "default", "by", "matched", "when", "then" };

/// The completion context of `text` with the cursor at byte `cursor`.
/// Allocates the qualifier and relations from `arena`.
pub fn context(arena: std.mem.Allocator, text: []const u8, cursor: usize) error{OutOfMemory}!Context {
    var start = cursor;
    while (start > 0 and isNameChar(text[start - 1])) start -= 1;
    const word = text[start..cursor];
    const none: Context = .{ .kind = .none, .start = start, .word = word };

    // A meta command: the buffer's first non-blank character is `.` and the
    // word follows it directly.
    const first = std.mem.indexOfNone(u8, text, " \t\r\n") orelse text.len;
    if (first < text.len and text[first] == '.') {
        if (start == first + 1) return .{ .kind = .meta, .start = first, .word = text[first..cursor] };
        return none;
    }
    if (word.len > 0 and std.ascii.isDigit(word[0])) return none;
    if (word.len == 0) {
        const line = if (std.mem.lastIndexOfScalar(u8, text[0..cursor], '\n')) |i| i + 1 else 0;
        if (std.mem.indexOfNone(u8, text[line..cursor], " \t\r") == null) return none;
    }

    // The tokens before the cursor; the last must be the word, or, for an
    // empty word, end before blanks only.
    var before: std.ArrayList(Token) = .empty;
    if (!try tokenize(arena, text[0..cursor], &before)) return none;
    var prev = before.items;
    if (word.len > 0) {
        if (prev.len == 0) return none;
        const last = prev[prev.len - 1];
        if (last.kind != .identifier or last.start != start or last.end != cursor) return none;
        prev = prev[0 .. prev.len - 1];
    } else {
        const end = if (prev.len > 0) prev[prev.len - 1].end else 0;
        if (std.mem.indexOfNone(u8, text[end..cursor], " \t\r\n") != null) return none;
    }

    // The statement: after the last `;`.
    var stmt_start: usize = 0;
    for (prev, 0..) |t, i| {
        if (t.kind == .semicolon) stmt_start = i + 1;
    }
    prev = prev[stmt_start..];
    const stmt_offset: usize = if (stmt_start > 0) before.items[stmt_start - 1].end else 0;

    // The qualifier: names each followed by `.`, right before the word.
    var qualifier: std.ArrayList([]const u8) = .empty;
    var q_end = prev.len;
    while (qualifier.items.len < 2 and q_end >= 2 and prev[q_end - 1].kind == .dot and isName(prev[q_end - 2])) {
        try qualifier.insert(arena, 0, try unquote(arena, text, prev[q_end - 2]));
        q_end -= 2;
    }
    const lead = prev[0..q_end];

    // The relations of the whole statement (after the cursor too).
    var all: std.ArrayList(Token) = .empty;
    _ = try tokenize(arena, text[stmt_offset..], &all);
    for (all.items) |*t| {
        t.start += @intCast(stmt_offset);
        t.end += @intCast(stmt_offset);
    }
    var stmt_tokens = all.items;
    for (stmt_tokens, 0..) |t, i| {
        if (t.kind == .semicolon and t.start >= cursor) {
            stmt_tokens = stmt_tokens[0..i];
            break;
        }
    }
    const relations = try relationsOf(arena, text, stmt_tokens);

    var c: Context = .{ .kind = .names, .start = start, .word = word, .qualifier = qualifier.items, .relations = relations, .keywords = &keywords };
    if (lead.len == 0) {
        if (qualifier.items.len > 0) return none;
        c.kind = .statement;
        c.keywords = &statement_keywords;
        return c;
    }
    const head = lead[0];
    if (isWord(text, head, "set") or isWord(text, head, "reset")) {
        var only_scope = true;
        for (lead[1..]) |t| {
            if (!(isWord(text, t, "global") or isWord(text, t, "session") or isWord(text, t, "local"))) only_scope = false;
        }
        if (only_scope) {
            c.kind = .setting;
            c.keywords = if (lead.len > 1 or qualifier.items.len > 0) &.{} else if (isWord(text, head, "set")) &set_words else &reset_words;
            return c;
        }
    }
    if (isWord(text, head, "show") and lead.len == 1 and qualifier.items.len == 0) {
        c.kind = .show;
        c.keywords = &show_words;
        return c;
    }
    const before_word = lead[lead.len - 1];
    if (isOneOf(text, before_word, &relation_words) or (before_word.kind == .comma and inFromList(text, lead[0 .. lead.len - 1]))) {
        c.kind = .relation;
        c.keywords = &.{};
    }
    return c;
}

/// Appends the tokens of `text` to `out`; false when `text` ends inside a
/// string, quoted name or block comment. Stops at any other failure.
fn tokenize(arena: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Token)) error{OutOfMemory}!bool {
    var failure: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(text, &failure) catch return false;
    while (true) {
        const token = t.next(&failure) catch return !failure.incomplete;
        if (token.kind == .eof) return true;
        try out.append(arena, token);
    }
}

/// Whether the nearest clause word before the end of `tokens`, at the
/// depth of parentheses of the end, is `FROM`.
fn inFromList(text: []const u8, tokens: []const Token) bool {
    var depth: usize = 0;
    var i = tokens.len;
    while (i > 0) {
        i -= 1;
        const t = tokens[i];
        switch (t.kind) {
            .rparen => depth += 1,
            .lparen => {
                if (depth == 0) return false;
                depth -= 1;
            },
            .identifier => if (depth == 0 and isOneOf(text, t, &clause_words)) return isWord(text, t, "from") or isWord(text, t, "join"),
            else => {},
        }
    }
    return false;
}

/// The relations `tokens` name (design D1): after `FROM`, `JOIN`,
/// `UPDATE` or `INTO`, and after a comma in a `FROM` list, a name of one
/// to three parts not followed by `(`, with its alias.
fn relationsOf(arena: std.mem.Allocator, text: []const u8, tokens: []const Token) error{OutOfMemory}![]const Relation {
    var out: std.ArrayList(Relation) = .empty;
    // Per depth of parentheses: whether its last clause word is `FROM`.
    var in_from: std.ArrayList(bool) = .empty;
    try in_from.append(arena, false);
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const t = tokens[i];
        const top = &in_from.items[in_from.items.len - 1];
        var starts = false;
        switch (t.kind) {
            .lparen => {
                try in_from.append(arena, false);
                continue;
            },
            .rparen => {
                if (in_from.items.len > 1) in_from.items.len -= 1;
                continue;
            },
            .comma => starts = top.*,
            .identifier => {
                if (isOneOf(text, t, &clause_words)) top.* = isWord(text, t, "from") or isWord(text, t, "join");
                if (isOneOf(text, t, &source_words)) starts = true;
            },
            else => {},
        }
        if (!starts) continue;
        // The name.
        var j = i + 1;
        var parts: std.ArrayList([]const u8) = .empty;
        while (j < tokens.len and isName(tokens[j]) and !isOneOf(text, tokens[j], &clause_words) and !isOneOf(text, tokens[j], &not_alias)) {
            try parts.append(arena, try unquote(arena, text, tokens[j]));
            j += 1;
            if (parts.items.len < 3 and j + 1 < tokens.len and tokens[j].kind == .dot) {
                j += 1;
            } else break;
        }
        if (parts.items.len == 0) continue;
        // A table function; after `INTO`, a column list follows.
        if (j < tokens.len and tokens[j].kind == .lparen and !isWord(text, t, "into")) continue;
        var rel: Relation = .{ .parts = parts.items };
        var k = j;
        if (k < tokens.len and isWord(text, tokens[k], "as")) k += 1;
        if (k < tokens.len and isName(tokens[k]) and !isOneOf(text, tokens[k], &clause_words) and !isOneOf(text, tokens[k], &not_alias)) {
            rel.alias = try unquote(arena, text, tokens[k]);
        }
        try out.append(arena, rel);
        i = j - 1;
    }
    return out.items;
}

fn isName(t: Token) bool {
    return t.kind == .identifier or t.kind == .quoted_identifier;
}

/// The name a token stands for: an identifier as written, a quoted name
/// without its quotes and with `""` as `"`.
fn unquote(arena: std.mem.Allocator, text: []const u8, t: Token) error{OutOfMemory}![]const u8 {
    const raw = t.text(text);
    if (t.kind != .quoted_identifier) return raw;
    return std.mem.replaceOwned(u8, arena, raw[1 .. raw.len - 1], "\"\"", "\"");
}

fn isWord(text: []const u8, t: Token, word: []const u8) bool {
    return t.kind == .identifier and std.ascii.eqlIgnoreCase(t.text(text), word);
}

fn isOneOf(text: []const u8, t: Token, words: []const []const u8) bool {
    for (words) |w| if (isWord(text, t, w)) return true;
    return false;
}

/// A character of an unquoted name, as the tokenizer reads them.
pub fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Whether `name` must be written in double quotes (design D5): it is
/// empty, starts with a digit, holds a character no unquoted name has, or
/// is a reserved word.
pub fn needsQuotes(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return true;
    for (name) |c| if (!isNameChar(c)) return true;
    return parser.isReserved(name);
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

/// The context with the cursor at `|` in `marked`.
fn at(arena: std.mem.Allocator, marked: []const u8) !Context {
    const cursor = std.mem.indexOfScalar(u8, marked, '|').?;
    const text = try std.mem.concat(arena, u8, &.{ marked[0..cursor], marked[cursor + 1 ..] });
    return context(arena, text, cursor);
}

fn expectKind(marked: []const u8, kind: Kind, word: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const c = try at(arena.allocator(), marked);
    testing.expectEqual(kind, c.kind) catch |err| {
        std.debug.print("in {s}\n", .{marked});
        return err;
    };
    if (kind != .none) try testing.expectEqualStrings(word, c.word);
}

test "kinds" {
    try expectKind("sel|", .statement, "sel");
    try expectKind("|", .none, "");
    try expectKind("SELECT 1; up|", .statement, "up");
    try expectKind("SELECT * FROM or|", .relation, "or");
    try expectKind("SELECT * FROM |", .relation, "");
    for ([_][]const u8{ "SELECT * FROM a JOIN b|", "INSERT INTO b|", "UPDATE b|", "DROP TABLE b|", "DROP VIEW b|", "DESCRIBE b|", "SELECT * FROM a, b|", "SELECT * FROM a x, (SELECT 1) y, b|" }) |m| try expectKind(m, .relation, "b");
    try expectKind("SELECT a, b| FROM t", .names, "b");
    try expectKind("SELECT f(a, b|", .names, "b");
    try expectKind("SELECT * FROM t WHERE a IN (1, b|", .names, "b");
    try expectKind("SELECT * FROM t GROUP BY a, b|", .names, "b");
    try expectKind("SET mem|", .setting, "mem");
    try expectKind("set global mem|", .setting, "mem");
    try expectKind("RESET th|", .setting, "th");
    try expectKind("SET x = |", .names, "");
    try expectKind("SHOW ta|", .show, "ta");
    try expectKind("SHOW tables WHERE |", .names, "");
    try expectKind("SELECT up|", .names, "up");
    try expectKind("UPDATE t SET a|", .names, "a");
    try expectKind(".he|", .meta, ".he");
    try expectKind("  .|", .meta, ".");
}

test "nothing to complete" {
    try expectKind("SELECT 'se|", .none, "");
    try expectKind("SELECT concat('a', 'se|", .none, "");
    try expectKind("SELECT \"se|", .none, "");
    try expectKind("SELECT 1 /* se|", .none, "");
    try expectKind("SELECT 1 -- se|", .none, "");
    try expectKind("SELECT 1 -- |", .none, "");
    try expectKind("SELECT 12|", .none, "");
    try expectKind("SELECT 1e|", .none, "");
    try expectKind("SELECT\n|", .none, "");
    try expectKind("SELECT\n   |", .none, "");
    try expectKind("   |", .none, "");
    try expectKind("SELECT 'a|b'", .none, "");
    try expectKind("SELECT 1 .he|", .names, "he");
}

test "qualifiers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const c = try at(a, "SELECT * FROM sales.it|");
        try testing.expectEqual(Kind.relation, c.kind);
        try testing.expectEqual(1, c.qualifier.len);
        try testing.expectEqualStrings("sales", c.qualifier[0]);
        try testing.expectEqualStrings("it", c.word);
    }
    {
        const c = try at(a, "SELECT \"My \"\"x\"\"\".main.|");
        try testing.expectEqual(Kind.names, c.kind);
        try testing.expectEqual(2, c.qualifier.len);
        try testing.expectEqualStrings("My \"x\"", c.qualifier[0]);
        try testing.expectEqualStrings("main", c.qualifier[1]);
        try testing.expectEqualStrings("", c.word);
    }
}

fn expectRelations(marked: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try at(a, marked);
    var got: std.ArrayList([]const u8) = .empty;
    for (c.relations) |r| {
        const name = try std.mem.join(a, ".", r.parts);
        try got.append(a, if (r.alias) |al| try std.fmt.allocPrint(a, "{s} {s}", .{ name, al }) else name);
    }
    testing.expectEqual(expected.len, got.items.len) catch |err| {
        std.debug.print("in {s}: {any}\n", .{ marked, got.items });
        return err;
    };
    for (expected, got.items) |e, g| try testing.expectEqualStrings(e, g);
}

test "relations of the statement" {
    try expectRelations("SELECT cu| FROM orders", &.{"orders"});
    try expectRelations("SELECT o.| FROM orders o JOIN items AS i ON o.a = i.a", &.{ "orders o", "items i" });
    try expectRelations("SELECT | FROM s.t, c.s.u x, \"My T\" WHERE a", &.{ "s.t", "c.s.u x", "My T" });
    try expectRelations("SELECT | FROM orders LEFT JOIN items USING (a)", &.{ "orders", "items" });
    try expectRelations("SELECT | FROM orders WHERE a, b", &.{"orders"});
    try expectRelations("SELECT | FROM range(3) r, t", &.{"t"});
    try expectRelations("SELECT | FROM (SELECT a FROM inner_t) d, outer_t", &.{ "inner_t", "outer_t" });
    try expectRelations("SELECT 1 FROM first; SELECT | FROM second; SELECT 2 FROM third", &.{"second"});
    try expectRelations("UPDATE t SET a = | FROM u", &.{ "t", "u" });
    try expectRelations("INSERT INTO t (a, b) SELECT | FROM u", &.{ "t", "u" });
}

test "names that need quotes" {
    for ([_][]const u8{ "", "1a", "My Table", "a-b", "a\"b", "select", "WHERE" }) |n| try testing.expect(needsQuotes(n));
    for ([_][]const u8{ "orders", "MyTable", "_x1", "héllo", "count" }) |n| try testing.expect(!needsQuotes(n));
}

test "keywords per kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(&statement_keywords, (try at(a, "s|")).keywords.ptr);
    try testing.expectEqual(0, (try at(a, "SELECT * FROM t|")).keywords.len);
    try testing.expectEqual(&set_words, (try at(a, "SET g|")).keywords.ptr);
    try testing.expectEqual(0, (try at(a, "SET GLOBAL m|")).keywords.len);
    try testing.expectEqual(&reset_words, (try at(a, "RESET a|")).keywords.ptr);
    try testing.expectEqual(&show_words, (try at(a, "SHOW t|")).keywords.ptr);
    try testing.expectEqual(&keywords, (try at(a, "SELECT a FROM t W|")).keywords.ptr);
    // The lists are sorted and upper case, so candidates come out sorted.
    for ([_][]const []const u8{ &statement_keywords, &keywords, &show_words, &set_words, &reset_words }) |list| {
        for (list, 0..) |w, i| {
            for (w) |ch| try testing.expect(!std.ascii.isLower(ch));
            if (i > 0) try testing.expect(std.mem.order(u8, list[i - 1], w) == .lt);
        }
    }
}
