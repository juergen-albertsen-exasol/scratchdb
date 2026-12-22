//! Recursive-descent parser for one statement, with a Pratt parser for
//! expressions (design D6). Operator precedence, from tightest: `::`, unary
//! `-`/`+`, `* / // %`, `+ -`, `||` and `~ ~* !~ !~*`, `[NOT] BETWEEN`,
//! `[NOT] IN` and `[NOT] LIKE|ILIKE|SIMILAR TO`,
//! comparisons, `IS [NOT] NULL`, `NOT`, `AND`, `OR`. Keywords match case-insensitively; reserved words cannot be
//! unquoted names. The AST is allocated in the arena passed to `parse`.
const std = @import("std");
const ast = @import("ast.zig");
const tokenizer = @import("tokenizer.zig");
const Token = tokenizer.Token;
const Kind = tokenizer.Kind;

pub const Failure = struct {
    position: u32 = 0,
    /// Allocated in the parse arena (or static).
    message: []const u8 = "",
    /// How to fix it, if there is a likely fix.
    hint: ?[]const u8 = null,
};

pub const Error = error{ SyntaxError, OutOfMemory };

/// Parses exactly one statement (without a trailing `;`).
pub fn parse(arena: std.mem.Allocator, source: []const u8, failure: *Failure) Error!ast.Statement {
    var tokens: std.ArrayList(Token) = .empty;
    var tf: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(source, &tf) catch return tokenizerFailure(failure, tf);
    while (true) {
        const token = t.next(&tf) catch return tokenizerFailure(failure, tf);
        try tokens.append(arena, token);
        if (token.kind == .eof) break;
    }
    var p: Parser = .{ .arena = arena, .source = source, .tokens = tokens.items, .failure = failure };
    const statement = try p.statement();
    // Parameters only in a prepared statement (design D2 of
    // statement-parameters).
    if (statement != .prepare) if (p.first_parameter) |at| {
        p.failure.* = .{
            .position = at,
            .message = "parameters ($1, ?) are allowed only in a prepared statement",
            .hint = "PREPARE name AS <statement>, then EXECUTE name(<values>)",
        };
        return error.SyntaxError;
    };
    return statement;
}

/// A statement that may hold parameters, and their number (design D2 of
/// statement-parameters): what `EXECUTE` runs, and what an interface
/// prepares. The rules are those of a statement inside `PREPARE`.
pub const Prepared = struct {
    statement: ast.Statement,
    parameters: u16,
};

pub fn parsePrepared(arena: std.mem.Allocator, source: []const u8, failure: *Failure) Error!Prepared {
    var tokens: std.ArrayList(Token) = .empty;
    var tf: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(source, &tf) catch return tokenizerFailure(failure, tf);
    while (true) {
        const token = t.next(&tf) catch return tokenizerFailure(failure, tf);
        try tokens.append(arena, token);
        if (token.kind == .eof) break;
    }
    var p: Parser = .{ .arena = arena, .source = source, .tokens = tokens.items, .failure = failure };
    const statement = try p.preparedStatement();
    return .{ .statement = statement.*, .parameters = p.max_parameter };
}

/// Parses exactly one query (a view's stored text, design D4 of
/// schemas-and-views), without a trailing `;`.
pub fn parseQuery(arena: std.mem.Allocator, source: []const u8, failure: *Failure) Error!ast.Query {
    var tokens: std.ArrayList(Token) = .empty;
    var tf: tokenizer.Failure = .{};
    var t = tokenizer.Tokenizer.init(source, &tf) catch return tokenizerFailure(failure, tf);
    while (true) {
        const token = t.next(&tf) catch return tokenizerFailure(failure, tf);
        try tokens.append(arena, token);
        if (token.kind == .eof) break;
    }
    var p: Parser = .{ .arena = arena, .source = source, .tokens = tokens.items, .failure = failure };
    const q = try p.query();
    if (p.peek().kind != .eof) return p.unexpected();
    return q;
}

fn tokenizerFailure(failure: *Failure, tf: tokenizer.Failure) Error {
    failure.* = .{ .position = tf.position, .message = tf.message };
    return error.SyntaxError;
}

/// Words that cannot be unquoted names. Includes keywords of clauses that
/// later steps add, so that adding them does not change what parses.
const reserved = [_][]const u8{
    "all",     "and",       "as",        "between", "by",     "case",   "cast",  "create",
    "cross",   "distinct",  "drop",      "else",    "end",    "except", "false", "fetch",
    "for",     "from",      "full",      "group",   "having", "ilike",  "in",    "inner",
    "insert",  "intersect", "into",      "is",      "join",   "left",   "like",  "limit",
    "natural", "not",       "null",      "offset",  "on",     "or",     "order", "outer",
    "over",    "qualify",   "returning", "right",   "select", "then",   "true",  "union",
    "using",   "values",    "when",      "where",   "window", "with",
};

/// Statements and clauses later roadmap steps add; reported as "not
/// supported yet" rather than as a bare syntax error.
const later_statements = [_][]const u8{
    "create", "insert", "drop", "alter",
};
/// Words that open a transaction option after `BEGIN`/`START TRANSACTION`.
const transaction_options = [_][]const u8{ "isolation", "read", "deferrable", "not" };
/// Words after `SHOW` that a later step gives a meaning (step 12).
const later_show = [_][]const u8{ "columns", "functions", "views" };
const set_operators = [_][]const u8{ "union", "intersect", "except" };

/// Whether `word` is reserved: it names something only when quoted.
pub fn isReserved(word: []const u8) bool {
    return isOneOf(word, &reserved);
}

fn isOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |w| {
        if (std.ascii.eqlIgnoreCase(word, w)) return true;
    }
    return false;
}

const Parser = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    tokens: []const Token,
    i: usize = 0,
    failure: *Failure,
    /// The token after the last `ORDER BY`, `LIMIT`, `OFFSET` or `FETCH`
    /// clause a query ended with: a set operator there gets a message about
    /// parentheses (design D2 of set-operations).
    clauses_end: ?usize = null,
    /// The parameters seen so far (design D1 of statement-parameters): the
    /// form of the first, the number of `?`, the highest number, and where
    /// the first one is.
    parameter_form: enum { none, dollar, question } = .none,
    questions: u16 = 0,
    max_parameter: u16 = 0,
    first_parameter: ?u32 = null,

    fn peek(p: *const Parser) Token {
        return p.tokens[p.i];
    }

    fn peekAt(p: *const Parser, offset: usize) Token {
        return p.tokens[@min(p.i + offset, p.tokens.len - 1)];
    }

    fn advance(p: *Parser) Token {
        const token = p.tokens[p.i];
        if (token.kind != .eof) p.i += 1;
        return token;
    }

    fn previousEnd(p: *const Parser) u32 {
        return if (p.i == 0) 0 else p.tokens[p.i - 1].end;
    }

    fn isKeyword(p: *const Parser, token: Token, word: []const u8) bool {
        return token.kind == .identifier and std.ascii.eqlIgnoreCase(token.text(p.source), word);
    }

    fn atKeyword(p: *const Parser, word: []const u8) bool {
        return p.isKeyword(p.peek(), word);
    }

    /// Whether the token `offset` tokens ahead starts a query (`SELECT`,
    /// `VALUES` or `WITH`).
    fn queryAhead(p: *const Parser, offset: usize) bool {
        const token = p.peekAt(offset);
        return p.isKeyword(token, "select") or p.isKeyword(token, "values") or p.isKeyword(token, "with");
    }

    fn eatKeyword(p: *Parser, word: []const u8) bool {
        if (p.atKeyword(word)) {
            _ = p.advance();
            return true;
        }
        return false;
    }

    fn eat(p: *Parser, kind: Kind) bool {
        if (p.peek().kind == kind) {
            _ = p.advance();
            return true;
        }
        return false;
    }

    fn expect(p: *Parser, kind: Kind) Error!Token {
        if (p.peek().kind == kind) return p.advance();
        return p.unexpected();
    }

    fn expectKeyword(p: *Parser, word: []const u8) Error!void {
        if (!p.eatKeyword(word)) return p.unexpected();
    }

    fn fail(p: *Parser, position: u32, comptime fmt: []const u8, args: anytype) Error {
        p.failure.* = .{ .position = position, .message = try std.fmt.allocPrint(p.arena, fmt, args) };
        return error.SyntaxError;
    }

    fn failHint(p: *Parser, position: u32, comptime fmt: []const u8, args: anytype, hint: []const u8) Error {
        p.failure.* = .{ .position = position, .message = try std.fmt.allocPrint(p.arena, fmt, args), .hint = hint };
        return error.SyntaxError;
    }

    /// A syntax error at the current token.
    fn unexpected(p: *Parser) Error {
        const token = p.peek();
        if (token.kind == .eof) return p.fail(token.start, "syntax error at end of input", .{});
        const word = token.text(p.source);
        if (token.kind == .identifier and p.clauses_end == p.i and isOneOf(word, &set_operators)) {
            return p.fail(token.start, "{s} cannot follow ORDER BY, LIMIT, OFFSET or FETCH; put the query before it in parentheses", .{upper(p.arena, word) catch word});
        }
        return p.fail(token.start, "syntax error at or near \"{s}\"", .{word});
    }

    fn statement(p: *Parser) Error!ast.Statement {
        const first = p.peek();
        if (p.isKeyword(first, "create")) return p.create();
        if (p.isKeyword(first, "insert")) return .{ .insert = try p.insert() };
        if (p.isKeyword(first, "delete")) return .{ .delete = try p.delete() };
        if (p.isKeyword(first, "update")) return .{ .update = try p.update() };
        if (p.isKeyword(first, "merge")) return .{ .merge = try p.merge() };
        if (p.isKeyword(first, "drop")) return p.drop();
        if (p.isKeyword(first, "copy")) return .{ .copy = try p.copyStatement() };
        if (p.isKeyword(first, "alter") and p.isKeyword(p.peekAt(1), "user")) return .{ .alter_user = try p.alterUser() };
        if (p.isKeyword(first, "alter") and p.isKeyword(p.peekAt(1), "table")) return .{ .alter_table = try p.alterTable() };
        if (p.isKeyword(first, "grant") or p.isKeyword(first, "revoke")) return .{ .grant = try p.grant() };
        if (first.kind == .identifier and isOneOf(first.text(p.source), &transaction_words)) {
            return .{ .transaction = try p.transaction() };
        }
        if (first.kind == .identifier and isOneOf(first.text(p.source), &later_statements)) {
            return p.fail(first.start, "{s} statements are not supported yet", .{try upper(p.arena, first.text(p.source))});
        }
        if (p.isKeyword(first, "load")) return .{ .load = try p.load() };
        if (p.isKeyword(first, "checkpoint")) {
            _ = p.advance();
            const n = if (p.peek().kind == .eof) null else try p.name();
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .checkpoint = .{ .name = n, .span = .{ .start = first.start, .end = p.previousEnd() } } };
        }
        if (p.isKeyword(first, "attach")) return .{ .attach = try p.attach() };
        if (p.isKeyword(first, "detach")) return .{ .detach = try p.detach() };
        if (p.isKeyword(first, "set")) return .{ .set = try p.set() };
        if (p.isKeyword(first, "show")) {
            if (p.isKeyword(p.peekAt(1), "grants")) {
                p.i += 2;
                const n = if (p.eatKeyword("for")) try p.name() else null;
                if (p.peek().kind != .eof) return p.unexpected();
                return .{ .show_grants = .{ .name = n, .span = .{ .start = first.start, .end = p.previousEnd() } } };
            }
            if (p.isKeyword(p.peekAt(1), "create")) return .{ .show_create = try p.showCreate() };
            if (p.showList()) |kind| {
                _ = p.advance();
                _ = p.advance();
                if (p.peek().kind != .eof) return p.unexpected();
                return .{ .show_list = .{ .kind = kind, .span = .{ .start = first.start, .end = p.previousEnd() } } };
            }
            return .{ .show = try p.settingStatement() };
        }
        if (p.isKeyword(first, "describe")) return .{ .describe = try p.describe() };
        if (p.isKeyword(first, "reset")) return .{ .reset = try p.settingStatement() };
        if (p.isKeyword(first, "prepare")) return .{ .prepare = try p.prepare() };
        if (p.isKeyword(first, "execute")) return .{ .execute = try p.execute() };
        if (p.isKeyword(first, "deallocate")) return .{ .deallocate = try p.deallocate() };
        if (p.isKeyword(first, "kill")) return .{ .kill = try p.kill() };
        if (p.isKeyword(first, "explain")) return .{ .explain = try p.explain() };
        const q = try p.query();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .query = q };
    }

    /// `EXPLAIN [ANALYZE] statement`, `EXPLAIN (option [value], ...)
    /// statement` (design D1 of explain): a `(` that starts a query is
    /// the statement's.
    fn explain(p: *Parser) Error!ast.Explain {
        const first = p.advance();
        var analyze: ?bool = null;
        var timing: ?bool = null;
        var format: ?ast.Explain.Format = null;
        if (p.eatKeyword("analyze")) {
            analyze = true;
        } else if (p.peek().kind == .lparen and !p.queryAhead(1) and p.peekAt(1).kind != .lparen) {
            _ = p.advance();
            while (true) {
                const option = p.peek();
                if (option.kind != .identifier) return p.unexpected();
                _ = p.advance();
                const word = option.text(p.source);
                if (std.ascii.eqlIgnoreCase(word, "analyze") or std.ascii.eqlIgnoreCase(word, "timing")) {
                    const is_analyze = std.ascii.eqlIgnoreCase(word, "analyze");
                    if ((if (is_analyze) analyze else timing) != null) return p.fail(option.start, "EXPLAIN option {s} is given twice", .{try upper(p.arena, word)});
                    const value = try p.explainBool();
                    if (is_analyze) analyze = value else timing = value;
                } else if (std.ascii.eqlIgnoreCase(word, "format")) {
                    if (format != null) return p.fail(option.start, "EXPLAIN option FORMAT is given twice", .{});
                    const v = p.peek();
                    if (p.isKeyword(v, "text")) {
                        format = .text;
                    } else if (p.isKeyword(v, "json")) {
                        format = .json;
                    } else if (v.kind == .identifier) {
                        return p.failHint(v.start, "unknown EXPLAIN format \"{s}\"", .{v.text(p.source)}, "FORMAT takes TEXT or JSON");
                    } else return p.unexpected();
                    _ = p.advance();
                } else {
                    return p.failHint(option.start, "unknown EXPLAIN option \"{s}\"", .{word}, "EXPLAIN takes the options ANALYZE, TIMING and FORMAT");
                }
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
            if (timing != null and analyze != true) return p.fail(first.start, "EXPLAIN option TIMING requires ANALYZE", .{});
        }
        if (p.peek().kind == .eof) return p.unexpected();
        const inner = try p.arena.create(ast.Statement);
        inner.* = try p.statement();
        return .{ .analyze = analyze orelse false, .timing = timing, .format = format orelse .text, .statement = inner, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// The value of a boolean `EXPLAIN` option: `TRUE`, `FALSE`, `ON`,
    /// `OFF`, or none (`TRUE`).
    fn explainBool(p: *Parser) Error!bool {
        const v = p.peek();
        if (v.kind == .comma or v.kind == .rparen) return true;
        if (v.kind == .identifier) {
            const w = v.text(p.source);
            for ([_][]const u8{ "true", "on" }) |t| if (std.ascii.eqlIgnoreCase(w, t)) {
                _ = p.advance();
                return true;
            };
            for ([_][]const u8{ "false", "off" }) |t| if (std.ascii.eqlIgnoreCase(w, t)) {
                _ = p.advance();
                return false;
            };
            return p.failHint(v.start, "invalid value \"{s}\" for an EXPLAIN option", .{w}, "use TRUE, FALSE, ON or OFF");
        }
        return p.unexpected();
    }

    /// `PREPARE name [(type, ...)] AS statement` (design D3 of
    /// statement-parameters).
    fn prepare(p: *Parser) Error!ast.Prepare {
        _ = p.advance();
        const n = try p.name();
        var type_names: std.ArrayList(ast.TypeName) = .empty;
        if (p.eat(.lparen)) {
            while (true) {
                try type_names.append(p.arena, try p.typeName());
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
        }
        try p.expectKeyword("as");
        const start = p.peek().start;
        const inner = try p.preparedStatement();
        if (type_names.items.len > std.math.maxInt(u16)) return p.fail(start, "a prepared statement takes at most 65535 parameters", .{});
        return .{
            .name = n,
            .types = type_names.items,
            .statement = inner,
            .statement_span = .{ .start = start, .end = p.previousEnd() },
            .parameters = @max(p.max_parameter, @as(u16, @intCast(type_names.items.len))),
        };
    }

    /// The statement of `PREPARE` or `parsePrepared`: anything but the
    /// three statements of prepared statements, with parameters only in
    /// queries and DML (design D2 of statement-parameters).
    fn preparedStatement(p: *Parser) Error!*const ast.Statement {
        const first = p.peek();
        for ([_][]const u8{ "prepare", "execute", "deallocate" }) |word| {
            if (p.isKeyword(first, word)) return p.fail(first.start, "{s} cannot be prepared", .{try upper(p.arena, word)});
        }
        const inner = try p.arena.create(ast.Statement);
        inner.* = try p.statement();
        if (p.first_parameter) |at| switch (inner.*) {
            .query, .insert, .update, .delete, .merge => {},
            else => return p.fail(at, "parameters are allowed only in queries, INSERT, UPDATE, DELETE and MERGE", .{}),
        };
        return inner;
    }

    /// `EXECUTE name [(value, ...)]`.
    fn execute(p: *Parser) Error!ast.Execute {
        _ = p.advance();
        const n = try p.name();
        var items: std.ArrayList(*const ast.Expr) = .empty;
        if (p.eat(.lparen)) {
            if (!p.eat(.rparen)) {
                while (true) {
                    try items.append(p.arena, try p.expr(0));
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
            }
        }
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = n, .values = items.items };
    }

    /// `KILL {QUERY | SESSION} <integer>` (design D5 of sessions-and-kill).
    fn kill(p: *Parser) Error!ast.Kill {
        const first = p.advance();
        const target: ast.Kill.Target = if (p.eatKeyword("query")) .query else if (p.eatKeyword("session")) .session else {
            const at = p.peek();
            return p.failHint(at.start, "KILL needs QUERY or SESSION before the id", .{}, "KILL QUERY <id> stops a statement, KILL SESSION <id> ends a session; the ids are in information_schema.queries and information_schema.sessions");
        };
        const at = p.peek();
        if (at.kind != .integer) return p.fail(at.start, "KILL {s} needs the id as an integer", .{if (target == .query) "QUERY" else "SESSION"});
        _ = p.advance();
        const id = std.fmt.parseInt(u64, at.text(p.source), 10) catch return p.fail(at.start, "the id {s} is out of range", .{at.text(p.source)});
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .target = target, .id = id, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `DEALLOCATE [PREPARE] {name | ALL}`.
    fn deallocate(p: *Parser) Error!ast.Deallocate {
        _ = p.advance();
        _ = p.eatKeyword("prepare");
        const n: ?ast.Name = if (p.eatKeyword("all")) null else try p.name();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = n };
    }

    /// A parameter token (design D1 of statement-parameters).
    fn parameter(p: *Parser, token: Token) Error!u16 {
        const text = token.text(p.source);
        const form: @TypeOf(p.parameter_form) = if (text[0] == '?') .question else .dollar;
        if (p.parameter_form != .none and p.parameter_form != form) {
            return p.failHint(token.start, "cannot mix ? and $n parameters in one statement", .{}, "number them all ($1, $2, ...) or write ? for each");
        }
        p.parameter_form = form;
        const n: u16 = if (form == .question) blk: {
            if (p.questions == std.math.maxInt(u16)) return p.fail(token.start, "a prepared statement takes at most 65535 parameters", .{});
            p.questions += 1;
            break :blk p.questions;
        } else blk: {
            const v = std.fmt.parseInt(u32, text[1..], 10) catch std.math.maxInt(u32);
            if (v == 0 or v > std.math.maxInt(u16)) return p.fail(token.start, "parameter {s} is out of range: parameters are numbered from $1 to $65535", .{text});
            break :blk @intCast(v);
        };
        p.max_parameter = @max(p.max_parameter, n);
        if (p.first_parameter == null) p.first_parameter = token.start;
        return n;
    }

    const transaction_words = [_][]const u8{ "begin", "start", "commit", "end", "rollback", "abort", "savepoint", "release" };

    /// A transaction statement (design D8 of transactions). None of its
    /// words is reserved: they are read only as a statement's first word.
    fn transaction(p: *Parser) Error!ast.Transaction {
        const first = p.advance();
        const word = first.text(p.source);
        var kind: ast.Transaction.Kind = undefined;
        if (std.ascii.eqlIgnoreCase(word, "savepoint")) {
            _ = try p.expect(.identifier);
            return p.endTransaction(.{ .kind = .unsupported, .what = "SAVEPOINT" });
        } else if (std.ascii.eqlIgnoreCase(word, "release")) {
            _ = p.eatKeyword("savepoint");
            _ = try p.expect(.identifier);
            return p.endTransaction(.{ .kind = .unsupported, .what = "RELEASE SAVEPOINT" });
        } else if (std.ascii.eqlIgnoreCase(word, "start")) {
            try p.expectKeyword("transaction");
            kind = .begin;
        } else {
            kind = if (std.ascii.eqlIgnoreCase(word, "begin"))
                .begin
            else if (std.ascii.eqlIgnoreCase(word, "commit") or std.ascii.eqlIgnoreCase(word, "end"))
                .commit
            else
                .rollback;
            if (!p.eatKeyword("transaction")) _ = p.eatKeyword("work");
        }
        if (kind == .begin and p.peek().kind == .identifier and isOneOf(p.peek().text(p.source), &transaction_options)) {
            // The options are read, then refused as a whole.
            while (p.peek().kind == .identifier or p.peek().kind == .comma) _ = p.advance();
            return p.endTransaction(.{ .kind = .unsupported, .what = "transaction options" });
        }
        if (kind == .rollback and p.eatKeyword("to")) {
            _ = p.eatKeyword("savepoint");
            _ = try p.expect(.identifier);
            return p.endTransaction(.{ .kind = .unsupported, .what = "ROLLBACK TO SAVEPOINT" });
        }
        return p.endTransaction(.{ .kind = kind });
    }

    fn endTransaction(p: *Parser, t: ast.Transaction) Error!ast.Transaction {
        if (p.peek().kind != .eof) return p.unexpected();
        return t;
    }

    /// `SET [GLOBAL] name {= | TO} {expr | DEFAULT}`, `SET TIME ZONE {expr |
    /// LOCAL | DEFAULT}`.
    fn set(p: *Parser) Error!ast.Set {
        const first = p.advance();
        if (p.atKeyword("time") and p.isKeyword(p.peekAt(1), "zone")) {
            _ = p.advance();
            _ = p.advance();
            var value: ast.Set.Value = undefined;
            if (p.eatKeyword("local")) {
                value = .local;
            } else if (p.eatKeyword("default")) {
                value = .default;
            } else {
                value = .{ .expr = try p.expr(0) };
            }
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .name = "TimeZone", .value = value, .global = false, .span = .{ .start = first.start, .end = p.previousEnd() } };
        }
        const global = p.eatKeyword("global");
        const setting = try p.settingName();
        if (!p.eat(.eq) and !p.eatKeyword("to")) return p.unexpected();
        const value: ast.Set.Value = if (p.eatKeyword("default")) .default else .{ .expr = try p.expr(0) };
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = setting, .value = value, .global = global, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// The listing `SHOW` names, if the word after it is `TABLES`,
    /// `SCHEMAS` or `DATABASES` (design D5 of introspection).
    fn showList(p: *const Parser) ?ast.ShowList.Kind {
        const next = p.peekAt(1);
        if (next.kind != .identifier) return null;
        const word = next.text(p.source);
        if (std.ascii.eqlIgnoreCase(word, "tables")) return .tables;
        if (std.ascii.eqlIgnoreCase(word, "schemas")) return .schemas;
        if (std.ascii.eqlIgnoreCase(word, "databases")) return .databases;
        if (std.ascii.eqlIgnoreCase(word, "all")) return .all;
        if (std.ascii.eqlIgnoreCase(word, "users")) return .users;
        if (std.ascii.eqlIgnoreCase(word, "roles")) return .roles;
        return null;
    }

    /// `DESCRIBE query` or `DESCRIBE from_item`, the latter as `SELECT *
    /// FROM from_item` (design D6 of introspection).
    fn describe(p: *Parser) Error!ast.Describe {
        const first = p.advance();
        const q = try p.arena.create(ast.Query);
        if (p.queryAhead(0) or p.peek().kind == .lparen) {
            q.* = try p.query();
        } else {
            if (p.peek().kind == .eof) return p.unexpected();
            const ref = try p.tableRef();
            const from = try p.arena.alloc(ast.FromItem, 1);
            from[0] = .{ .table = ref };
            const items = try p.arena.alloc(ast.SelectItem, 1);
            items[0] = .{ .star = .{ .span = ref.span } };
            q.* = .{ .body = .{ .select = .{ .items = items, .from = from, .where = null, .span = ref.span } } };
        }
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .query = q, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `SHOW name` or `RESET [GLOBAL] name`.
    fn settingStatement(p: *Parser) Error!ast.SettingName {
        const first = p.advance();
        const next = p.peek();
        if (p.isKeyword(first, "show") and next.kind == .identifier and isOneOf(next.text(p.source), &later_show)) {
            return p.fail(next.start, "SHOW {s} is not supported yet", .{try upper(p.arena, next.text(p.source))});
        }
        // `RESET GLOBAL name`; `RESET global` names a setting `global`.
        const global = p.isKeyword(first, "reset") and p.atKeyword("global") and p.peekAt(1).kind != .eof;
        if (global) _ = p.advance();
        const setting = try p.settingName();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = setting, .span = .{ .start = first.start, .end = p.previousEnd() }, .global = global };
    }

    /// A setting's name: names (reserved words too) or quoted names,
    /// dotted parts joined with `.`.
    fn settingName(p: *Parser) Error![]const u8 {
        var parts: std.ArrayList(u8) = .empty;
        while (true) {
            const token = p.peek();
            switch (token.kind) {
                .identifier => try parts.appendSlice(p.arena, token.text(p.source)),
                .quoted_identifier => try parts.appendSlice(p.arena, try tokenizer.unquote(p.arena, token.text(p.source))),
                else => return p.unexpected(),
            }
            _ = p.advance();
            if (!p.eat(.dot)) return parts.items;
            try parts.append(p.arena, '.');
        }
    }

    /// `LOAD '<path>'`; loading by name comes later (`roadmap/extensions.md`).
    fn load(p: *Parser) Error!ast.Load {
        const first = p.advance();
        const token = p.peek();
        if (token.kind != .string) {
            return p.fail(token.start, "LOAD takes the extension file's path in single quotes, e.g. LOAD 'hello.sdbx'", .{});
        }
        _ = p.advance();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .path = try tokenizer.unquote(p.arena, token.text(p.source)), .span = .{ .start = first.start, .end = token.end } };
    }

    /// `ATTACH [DATABASE] [IF NOT EXISTS] 'path' [AS name]` (design D1 of
    /// attach).
    fn attach(p: *Parser) Error!ast.Attach {
        const first = p.advance();
        _ = p.eatKeyword("database");
        const if_not_exists = p.ifExists(true);
        const token = p.peek();
        if (token.kind != .string) {
            return p.fail(token.start, "ATTACH takes the data directory's path in single quotes, e.g. ATTACH 'sales' AS sales", .{});
        }
        _ = p.advance();
        const n = if (p.eatKeyword("as")) try p.name() else null;
        if (p.peek().kind != .eof) return p.unexpected();
        return .{
            .path = try tokenizer.unquote(p.arena, token.text(p.source)),
            .name = n,
            .if_not_exists = if_not_exists,
            .span = .{ .start = first.start, .end = p.previousEnd() },
        };
    }

    /// `DETACH [DATABASE] [IF EXISTS] name`.
    fn detach(p: *Parser) Error!ast.Detach {
        const first = p.advance();
        // `DETACH database` detaches a catalog named `database`.
        if (p.atKeyword("database") and p.peekAt(1).kind != .eof) _ = p.advance();
        const if_exists = p.ifExists(false);
        const n = try p.name();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = n, .if_exists = if_exists, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `COPY { name | (query) } TO 'path' [[WITH] (option [value], ...)]`
    /// (design D1 of copy-to). None of its words is reserved.
    fn copyStatement(p: *Parser) Error!ast.Copy {
        const first = p.advance();
        const q = try p.arena.create(ast.Query);
        if (p.peek().kind == .lparen) {
            _ = p.advance();
            q.* = try p.query();
            _ = try p.expect(.rparen);
        } else {
            const table = try p.tableName();
            const from = try p.arena.alloc(ast.FromItem, 1);
            from[0] = .{ .table = .{ .kind = .{ .table = table }, .alias = null, .columns = &.{}, .span = table.span } };
            const items = try p.arena.alloc(ast.SelectItem, 1);
            items[0] = .{ .star = .{ .span = table.span } };
            q.* = .{ .body = .{ .select = .{ .items = items, .from = from, .where = null, .span = table.span } } };
        }
        if (p.atKeyword("from")) {
            p.failure.* = .{
                .position = p.peek().start,
                .message = "COPY ... FROM is not supported: COPY writes files",
                .hint = "to read a file, query it: SELECT * FROM 'data.parquet'",
            };
            return error.SyntaxError;
        }
        try p.expectKeyword("to");
        const target = p.peek();
        if (target.kind != .string) {
            return p.fail(target.start, "COPY ... TO takes the target file's path in single quotes, e.g. TO 'out.parquet'", .{});
        }
        _ = p.advance();
        var options: std.ArrayList(ast.CopyOption) = .empty;
        const with = p.atKeyword("with") and p.peekAt(1).kind == .lparen;
        if (with) _ = p.advance();
        if (p.eat(.lparen)) {
            while (true) {
                const option = try p.name();
                var value: ?ast.OptionValue = null;
                const v = p.peek();
                switch (v.kind) {
                    .identifier, .integer, .decimal, .float => {
                        _ = p.advance();
                        value = .{ .text = v.text(p.source), .kind = if (v.kind == .identifier) .word else .number, .span = .{ .start = v.start, .end = v.end } };
                    },
                    .string => {
                        _ = p.advance();
                        value = .{ .text = try tokenizer.unquote(p.arena, v.text(p.source)), .kind = .string, .span = .{ .start = v.start, .end = v.end } };
                    },
                    else => {},
                }
                try options.append(p.arena, .{ .name = option, .value = value });
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
        } else if (with) return p.unexpected();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{
            .query = q,
            .path = try tokenizer.unquote(p.arena, target.text(p.source)),
            .path_span = .{ .start = target.start, .end = target.end },
            .options = options.items,
            .span = .{ .start = first.start, .end = p.previousEnd() },
        };
    }

    /// "CREATE VIEW statements are not supported yet" and the like, at
    /// `word`, the token after `CREATE`/`DROP` (and `OR REPLACE`).
    fn laterObject(p: *Parser, statement_word: []const u8, word: Token) Error {
        if (word.kind != .identifier) return p.unexpected();
        return p.fail(word.start, "{s} {s} statements are not supported yet", .{ statement_word, try upper(p.arena, word.text(p.source)) });
    }

    /// `CREATE [OR REPLACE] [UNIQUE] INDEX` and `DROP INDEX`, refused at
    /// `word` whatever follows (design D1 of no-secondary-indexes);
    /// `statement_word` is what comes before `word`.
    fn noIndexes(p: *Parser, statement_word: []const u8, word: Token) Error {
        const unique = p.isKeyword(word, "unique");
        p.failure.* = .{
            .position = word.start,
            .message = try std.fmt.allocPrint(p.arena, "{s} {s}INDEX: scratchdb has no secondary indexes", .{ statement_word, if (unique) "UNIQUE " else "" }),
            .hint = "columnar scans need no index; declare keys with PRIMARY KEY or UNIQUE in CREATE TABLE",
        };
        return error.SyntaxError;
    }

    /// A table's or view's name: `name`, `schema.name` or
    /// `catalog.schema.name` (design D2 of schemas-and-views).
    fn tableName(p: *Parser) Error!ast.QualifiedName {
        return p.qualifiedAfter(try p.name());
    }

    /// The rest of a table's or view's name after its first part.
    fn qualifiedAfter(p: *Parser, first: ast.Name) Error!ast.QualifiedName {
        var parts: [3]ast.Name = undefined;
        parts[0] = first;
        var n: usize = 1;
        while (p.peek().kind == .dot) {
            if (n == 3) return p.fail(p.peek().start, "a table name has at most three parts: catalog.schema.name", .{});
            _ = p.advance();
            parts[n] = try p.name();
            n += 1;
        }
        const span = first.span.join(parts[n - 1].span);
        return switch (n) {
            1 => .{ .name = parts[0], .span = span },
            2 => .{ .schema = parts[0], .name = parts[1], .span = span },
            else => .{ .catalog = parts[0], .schema = parts[1], .name = parts[2], .span = span },
        };
    }

    /// A schema's name, `name` or `catalog.name`.
    fn schemaName(p: *Parser) Error!struct { catalog: ?ast.Name, name: ast.Name } {
        const first = try p.name();
        if (!p.eat(.dot)) return .{ .catalog = null, .name = first };
        const second = try p.name();
        if (p.peek().kind == .dot) return p.fail(p.peek().start, "a schema name has at most two parts: catalog.name", .{});
        return .{ .catalog = first, .name = second };
    }

    /// `CREATE [OR REPLACE] TABLE|VIEW|SCHEMA ...`; `INDEX` is refused.
    fn create(p: *Parser) Error!ast.Statement {
        const first = p.peek();
        var or_replace = false;
        if (p.isKeyword(p.peekAt(1), "or") and p.isKeyword(p.peekAt(2), "replace")) or_replace = true;
        const word = p.peekAt(if (or_replace) 3 else 1);
        if (p.isKeyword(word, "view")) return .{ .create_view = try p.createView() };
        if (p.isKeyword(word, "user")) {
            if (or_replace) return p.fail(p.peekAt(1).start, "CREATE USER takes no OR REPLACE; use ALTER USER to change a password", .{});
            return .{ .create_user = try p.createUser() };
        }
        if (p.isKeyword(word, "role")) {
            if (or_replace) return p.fail(p.peekAt(1).start, "CREATE ROLE takes no OR REPLACE", .{});
            return .{ .create_role = try p.createRole() };
        }
        if (p.isKeyword(word, "schema")) {
            if (or_replace) return p.fail(p.peekAt(1).start, "CREATE SCHEMA takes no OR REPLACE", .{});
            p.i += 2;
            const if_not_exists = p.ifExists(true);
            const n = try p.schemaName();
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .create_schema = .{ .catalog = n.catalog, .name = n.name, .if_not_exists = if_not_exists, .span = .{ .start = first.start, .end = p.previousEnd() } } };
        }
        return .{ .create_table = try p.createTable() };
    }

    /// `DROP TABLE|VIEW|SCHEMA ...`; `INDEX` is refused.
    fn drop(p: *Parser) Error!ast.Statement {
        const first = p.peek();
        const word = p.peekAt(1);
        if (p.isKeyword(word, "user")) {
            p.i += 2;
            const if_exists = p.ifExists(false);
            const n = try p.name();
            if (p.peek().kind == .comma) return p.fail(p.peek().start, "DROP USER drops one user; write one DROP USER statement per user", .{});
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .drop_user = .{ .name = n, .if_exists = if_exists, .span = .{ .start = first.start, .end = p.previousEnd() } } };
        }
        if (p.isKeyword(word, "role")) {
            p.i += 2;
            const if_exists = p.ifExists(false);
            const n = try p.name();
            if (p.peek().kind == .comma) return p.fail(p.peek().start, "DROP ROLE drops one role; write one DROP ROLE statement per role", .{});
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .drop_role = .{ .name = n, .if_exists = if_exists, .span = .{ .start = first.start, .end = p.previousEnd() } } };
        }
        if (p.isKeyword(word, "view")) {
            p.i += 2;
            const if_exists = p.ifExists(false);
            const n = try p.tableName();
            if (p.peek().kind == .comma) return p.fail(p.peek().start, "DROP VIEW drops one view; write one DROP VIEW statement per view", .{});
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .drop_view = .{ .name = n, .if_exists = if_exists, .span = .{ .start = first.start, .end = p.previousEnd() } } };
        }
        if (p.isKeyword(word, "schema")) {
            p.i += 2;
            const if_exists = p.ifExists(false);
            const n = try p.schemaName();
            if (p.peek().kind == .comma) return p.fail(p.peek().start, "DROP SCHEMA drops one schema; write one DROP SCHEMA statement per schema", .{});
            var cascade = false;
            if (p.eatKeyword("cascade")) {
                cascade = true;
            } else _ = p.eatKeyword("restrict");
            if (p.peek().kind != .eof) return p.unexpected();
            return .{ .drop_schema = .{ .catalog = n.catalog, .name = n.name, .if_exists = if_exists, .cascade = cascade, .span = .{ .start = first.start, .end = p.previousEnd() } } };
        }
        return .{ .drop_table = try p.dropTable() };
    }

    /// `CREATE [OR REPLACE] VIEW [IF NOT EXISTS] name [(columns)] AS query`
    /// (design D2 of schemas-and-views).
    fn createView(p: *Parser) Error!ast.CreateView {
        const first = p.advance();
        var or_replace = false;
        if (p.atKeyword("or")) {
            p.i += 2;
            or_replace = true;
        }
        _ = p.advance(); // VIEW
        const if_token = p.peek();
        const if_not_exists = p.ifExists(true);
        if (or_replace and if_not_exists) {
            return p.fail(if_token.start, "CREATE VIEW takes OR REPLACE or IF NOT EXISTS, not both", .{});
        }
        const n = try p.tableName();
        var columns: []const ast.Name = &.{};
        if (p.peek().kind == .lparen) columns = try p.nameList();
        try p.expectKeyword("as");
        if (!p.queryAhead(0) and p.peek().kind != .lparen) return p.unexpected();
        const start = p.peek().start;
        const q = try p.arena.create(ast.Query);
        q.* = try p.query();
        if (p.peek().kind != .eof) return p.unexpected();
        const end = p.previousEnd();
        return .{ .name = n, .columns = columns, .or_replace = or_replace, .if_not_exists = if_not_exists, .query = q, .query_span = .{ .start = start, .end = end }, .span = .{ .start = first.start, .end = end } };
    }

    /// `CREATE USER [IF NOT EXISTS] name [WITH] PASSWORD 'pw'` (design D1
    /// of users-and-sign-in).
    fn createUser(p: *Parser) Error!ast.CreateUser {
        const first = p.advance();
        _ = p.advance(); // USER
        const if_not_exists = p.ifExists(true);
        const n = try p.name();
        const o = try p.userOptions("CREATE USER");
        const password = o.password orelse return p.fail(p.peek().start, "CREATE USER needs PASSWORD '<password>'", .{});
        return .{ .name = n, .password = password, .admin = o.admin, .if_not_exists = if_not_exists, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `ALTER USER name [WITH] <options>`.
    fn alterUser(p: *Parser) Error!ast.AlterUser {
        const first = p.advance();
        _ = p.advance(); // USER
        const n = try p.name();
        const o = try p.userOptions("ALTER USER");
        if (o.password == null and o.admin == null) return p.fail(p.peek().start, "ALTER USER needs PASSWORD '<password>', ADMIN or NOADMIN", .{});
        return .{ .name = n, .password = o.password, .admin = o.admin, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    const UserOptions = struct { password: ?[]const u8 = null, admin: ?bool = null };

    /// `SHOW CREATE TABLE name` or `SHOW CREATE VIEW name`.
    fn showCreate(p: *Parser) Error!ast.ShowCreate {
        const first = p.advance();
        _ = p.advance(); // CREATE
        const kind: ast.ShowCreate.Kind = if (p.eatKeyword("table")) .table else if (p.eatKeyword("view")) .view else return p.unexpected();
        const n = try p.tableName();
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .kind = kind, .name = n, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `ALTER TABLE [IF EXISTS] name action [, action ...]` (change
    /// alter-table).
    fn alterTable(p: *Parser) Error!ast.AlterTable {
        const first = p.advance();
        _ = p.advance(); // TABLE
        const if_exists = p.ifExists(false);
        const n = try p.tableName();
        var actions: std.ArrayList(ast.AlterAction) = .empty;
        while (true) {
            try actions.append(p.arena, try p.alterAction());
            if (!p.eat(.comma)) break;
        }
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = n, .if_exists = if_exists, .actions = actions.items, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    fn alterAction(p: *Parser) Error!ast.AlterAction {
        const token = p.peek();
        if (p.eatKeyword("add")) {
            const at = p.peek();
            if (p.atKeyword("primary") and p.isKeyword(p.peekAt(1), "key") and p.peekAt(2).kind == .lparen) {
                p.i += 2;
                return .{ .add_key = .{ .primary = true, .columns = try p.nameList(), .span = .{ .start = at.start, .end = p.previousEnd() } } };
            }
            if (p.atKeyword("unique") and p.peekAt(1).kind == .lparen) {
                _ = p.advance();
                return .{ .add_key = .{ .primary = false, .columns = try p.nameList(), .span = .{ .start = at.start, .end = p.previousEnd() } } };
            }
            if (at.kind == .identifier and (p.atKeyword("constraint") or p.atKeyword("check") or (p.atKeyword("foreign") and p.isKeyword(p.peekAt(1), "key")))) {
                return p.unsupportedConstraint(at);
            }
            _ = p.eatKeyword("column");
            const if_not_exists = p.ifExists(true);
            return .{ .add_column = .{ .column = try p.columnDef(), .if_not_exists = if_not_exists } };
        }
        if (p.isKeyword(token, "drop")) {
            _ = p.advance();
            if (p.eatKeyword("constraint")) {
                const if_exists = p.ifExists(false);
                return .{ .drop_constraint = .{ .name = try p.name(), .if_exists = if_exists } };
            }
            _ = p.eatKeyword("column");
            const if_exists = p.ifExists(false);
            return .{ .drop_column = .{ .name = try p.name(), .if_exists = if_exists } };
        }
        if (p.eatKeyword("rename")) {
            // `RENAME TO x`; `RENAME to TO x` renames a column `to`.
            const column_to = p.isKeyword(p.peekAt(1), "to") and p.peekAt(2).kind != .eof and p.peekAt(2).kind != .comma;
            if (p.atKeyword("to") and !column_to) {
                _ = p.advance();
                return .{ .rename_table = try p.name() };
            }
            _ = p.eatKeyword("column");
            const from = try p.name();
            try p.expectKeyword("to");
            return .{ .rename_column = .{ .name = from, .to = try p.name() } };
        }
        if (p.isKeyword(token, "alter")) {
            _ = p.advance();
            _ = p.eatKeyword("column");
            const col = try p.name();
            if (p.atKeyword("set") and p.isKeyword(p.peekAt(1), "data")) {
                p.i += 2;
                try p.expectKeyword("type");
                return p.setType(col);
            }
            if (p.eatKeyword("type")) return p.setType(col);
            if (p.eatKeyword("set")) {
                if (p.eatKeyword("default")) return .{ .set_default = .{ .name = col, .default = try p.expr(0) } };
                if (p.eatKeyword("not")) {
                    try p.expectKeyword("null");
                    return .{ .set_not_null = col };
                }
                return p.unexpected();
            }
            if (p.eatKeyword("drop")) {
                if (p.eatKeyword("default")) return .{ .drop_default = col };
                if (p.eatKeyword("not")) {
                    try p.expectKeyword("null");
                    return .{ .drop_not_null = col };
                }
                return p.unexpected();
            }
            return p.unexpected();
        }
        return p.unexpected();
    }

    /// The rest of `ALTER COLUMN name [SET DATA] TYPE`: a type and an
    /// optional `USING expr`.
    fn setType(p: *Parser, col: ast.Name) Error!ast.AlterAction {
        const type_name = try p.typeName();
        const using: ?*const ast.Expr = if (p.eatKeyword("using")) try p.expr(0) else null;
        return .{ .set_type = .{ .name = col, .type_name = type_name, .using = using } };
    }

    /// `[WITH] <option> ...` up to the statement's end, in any order:
    /// `PASSWORD 'pw'`, `ADMIN`, `NOADMIN`, `SUPERUSER`, `NOSUPERUSER`
    /// (design D5 of privileges-and-roles). A failure never quotes what
    /// stands after `PASSWORD`, which may be a password.
    fn userOptions(p: *Parser, statement_name: []const u8) Error!UserOptions {
        const with = p.eatKeyword("with");
        var o: UserOptions = .{};
        var any = false;
        while (p.peek().kind != .eof) : (any = true) {
            const at = p.peek();
            if (p.eatKeyword("password")) {
                if (o.password != null) return p.fail(at.start, "PASSWORD is given twice", .{});
                const token = p.peek();
                if (token.kind != .string) return p.fail(token.start, "PASSWORD takes the password as a string in single quotes", .{});
                _ = p.advance();
                o.password = try tokenizer.unquote(p.arena, token.text(p.source));
                continue;
            }
            const admin: ?bool = if (p.isKeyword(at, "admin") or p.isKeyword(at, "superuser"))
                true
            else if (p.isKeyword(at, "noadmin") or p.isKeyword(at, "nosuperuser"))
                false
            else
                null;
            if (admin) |value| {
                if (o.admin != null) return p.fail(at.start, "ADMIN, NOADMIN, SUPERUSER and NOSUPERUSER: give one of them", .{});
                _ = p.advance();
                o.admin = value;
                continue;
            }
            if (any) return p.fail(at.start, "{s} takes PASSWORD '<password>', ADMIN or NOADMIN, nothing else", .{statement_name});
            if (with) return p.fail(at.start, "{s} takes PASSWORD '<password>', ADMIN or NOADMIN after WITH", .{statement_name});
            return p.fail(at.start, "{s} takes PASSWORD '<password>', ADMIN or NOADMIN after the user name, nothing else", .{statement_name});
        }
        return o;
    }

    /// `CREATE ROLE [IF NOT EXISTS] name` (design D8 of
    /// privileges-and-roles).
    fn createRole(p: *Parser) Error!ast.CreateRole {
        const first = p.advance();
        _ = p.advance(); // ROLE
        const if_not_exists = p.ifExists(true);
        const n = try p.name();
        if (p.peek().kind != .eof) return p.failHint(p.peek().start, "CREATE ROLE takes a name only", .{}, "a role cannot sign in; CREATE USER makes someone who signs in");
        return .{ .name = n, .if_not_exists = if_not_exists, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `GRANT ... TO ...` and `REVOKE ... FROM ...` (design D4, D8 of
    /// privileges-and-roles): privileges on objects when `ON` follows the
    /// list, else roles.
    fn grant(p: *Parser) Error!ast.Grant {
        const first = p.advance();
        const revoke = p.isKeyword(first, "revoke");
        const verb = if (revoke) "REVOKE" else "GRANT";
        var all = false;
        var words: std.ArrayList(ast.Name) = .empty;
        while (true) {
            if (p.atKeyword("all")) {
                _ = p.advance();
                _ = p.eatKeyword("privileges");
                all = true;
            } else {
                const token = p.peek();
                if (token.kind == .identifier and isOneOf(token.text(p.source), &.{ "select", "insert", "create" })) {
                    _ = p.advance();
                    try words.append(p.arena, .{ .value = token.text(p.source), .quoted = false, .span = .{ .start = token.start, .end = token.end } });
                } else try words.append(p.arena, try p.name());
            }
            if (p.peek().kind == .lparen) return p.fail(p.peek().start, "{s} takes no column list: privileges are granted on whole tables", .{verb});
            if (!p.eat(.comma)) break;
        }
        var g: ast.Grant = .{ .revoke = revoke, .all = all, .grantees = &.{}, .span = undefined };
        if (p.eatKeyword("on")) {
            const privileges = try p.arena.alloc(ast.Privilege, words.items.len);
            for (privileges, words.items) |*o, w| {
                o.* = (if (w.quoted) null else std.meta.stringToEnum(ast.Privilege, try std.ascii.allocLowerString(p.arena, w.value))) orelse
                    return p.fail(w.span.start, "unknown privilege \"{s}\": SELECT, INSERT, UPDATE, DELETE, CREATE or ALL", .{w.value});
            }
            if (all and privileges.len > 0) return p.fail(words.items[0].span.start, "ALL stands alone: it means every privilege", .{});
            g.privileges = privileges;
            g.objects = try p.grantObjects(verb);
        } else {
            if (all) return p.unexpected();
            g.roles = words.items;
        }
        try p.expectKeyword(if (revoke) "from" else "to");
        g.grantees = try p.nameList0();
        if (p.atKeyword("with")) return p.fail(p.peek().start, "{s} takes no WITH options: owners and admins grant, and nothing else is granted on", .{verb});
        if (p.peek().kind != .eof) return p.unexpected();
        g.span = .{ .start = first.start, .end = p.previousEnd() };
        return g;
    }

    /// The objects after `ON`: one kind word (`TABLE`, `SCHEMA`, `CATALOG`,
    /// `DATABASE`, or none for tables), then a list of names.
    fn grantObjects(p: *Parser, verb: []const u8) Error![]const ast.GrantObject {
        var kind: enum { table, schema, catalog } = .table;
        const after = p.peekAt(1);
        const word_follows = (after.kind == .identifier or after.kind == .quoted_identifier) and !p.isKeyword(after, "to") and !p.isKeyword(after, "from");
        if (p.atKeyword("all")) return p.failHint(p.peek().start, "{s} ... ON ALL TABLES IN SCHEMA is not supported", .{verb}, "a grant ON SCHEMA covers every table and view in it, also later ones");
        if (word_follows) {
            if (p.eatKeyword("table")) {
                kind = .table;
            } else if (p.eatKeyword("schema")) {
                kind = .schema;
            } else if (p.eatKeyword("catalog") or p.eatKeyword("database")) {
                kind = .catalog;
            }
        }
        var list: std.ArrayList(ast.GrantObject) = .empty;
        while (true) {
            switch (kind) {
                .table => try list.append(p.arena, .{ .table = try p.tableName() }),
                .schema => {
                    const n = try p.schemaName();
                    try list.append(p.arena, .{ .schema = .{ .catalog = n.catalog, .name = n.name } });
                },
                .catalog => try list.append(p.arena, .{ .catalog = try p.name() }),
            }
            if (!p.eat(.comma)) break;
        }
        return list.items;
    }

    /// One or more names separated by commas, without parentheses.
    fn nameList0(p: *Parser) Error![]const ast.Name {
        var list: std.ArrayList(ast.Name) = .empty;
        while (true) {
            try list.append(p.arena, try p.name());
            if (!p.eat(.comma)) break;
        }
        return list.items;
    }

    /// `IF NOT EXISTS` (`not` false: `IF EXISTS`), consumed if present.
    fn ifExists(p: *Parser, not: bool) bool {
        if (!p.atKeyword("if")) return false;
        if (not) {
            if (!p.isKeyword(p.peekAt(1), "not") or !p.isKeyword(p.peekAt(2), "exists")) return false;
            p.i += 3;
        } else {
            if (!p.isKeyword(p.peekAt(1), "exists")) return false;
            p.i += 2;
        }
        return true;
    }

    /// `CREATE [OR REPLACE] TABLE [IF NOT EXISTS] name (columns and keys)`
    /// or `... AS query` (design D1 of in-memory-tables).
    fn createTable(p: *Parser) Error!ast.CreateTable {
        const first = p.advance();
        var or_replace = false;
        if (p.atKeyword("or") and p.isKeyword(p.peekAt(1), "replace")) {
            p.i += 2;
            or_replace = true;
        }
        const statement_word = if (or_replace) "CREATE OR REPLACE" else "CREATE";
        if (p.atKeyword("index") or (p.atKeyword("unique") and p.isKeyword(p.peekAt(1), "index"))) {
            return p.noIndexes(statement_word, p.peek());
        }
        if (!p.atKeyword("table")) return p.laterObject(statement_word, p.peek());
        _ = p.advance();
        const if_token = p.peek();
        const if_not_exists = p.ifExists(true);
        if (or_replace and if_not_exists) {
            return p.fail(if_token.start, "CREATE TABLE takes OR REPLACE or IF NOT EXISTS, not both", .{});
        }
        var ct: ast.CreateTable = .{ .name = try p.tableName(), .or_replace = or_replace, .if_not_exists = if_not_exists, .span = undefined };
        if (p.eatKeyword("as")) {
            if (!p.queryAhead(0) and p.peek().kind != .lparen) return p.unexpected();
            const q = try p.arena.create(ast.Query);
            q.* = try p.query();
            ct.query = q;
        } else {
            const open = try p.expect(.lparen);
            if (p.peek().kind == .rparen) return p.fail(open.start, "a table needs at least one column", .{});
            var columns: std.ArrayList(ast.ColumnDef) = .empty;
            var keys: std.ArrayList(ast.TableKey) = .empty;
            while (true) {
                const token = p.peek();
                if (p.atKeyword("primary") and p.isKeyword(p.peekAt(1), "key") and p.peekAt(2).kind == .lparen) {
                    p.i += 2;
                    try keys.append(p.arena, .{ .primary = true, .columns = try p.nameList(), .span = .{ .start = token.start, .end = p.previousEnd() } });
                } else if (p.atKeyword("unique") and p.peekAt(1).kind == .lparen) {
                    _ = p.advance();
                    try keys.append(p.arena, .{ .primary = false, .columns = try p.nameList(), .span = .{ .start = token.start, .end = p.previousEnd() } });
                } else if (p.atKeyword("constraint") or p.atKeyword("check") or
                    (p.atKeyword("foreign") and p.isKeyword(p.peekAt(1), "key")))
                {
                    return p.unsupportedConstraint(token);
                } else {
                    try columns.append(p.arena, try p.columnDef());
                }
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
            if (p.atKeyword("as")) return p.fail(p.peek().start, "CREATE TABLE takes either a column list or AS query, not both", .{});
            if (columns.items.len == 0) return p.fail(open.start, "a table needs at least one column", .{});
            ct.columns = columns.items;
            ct.keys = keys.items;
        }
        if (p.peek().kind != .eof) return p.unexpected();
        ct.span = .{ .start = first.start, .end = p.previousEnd() };
        return ct;
    }

    /// `(name, ...)`.
    fn nameList(p: *Parser) Error![]const ast.Name {
        _ = try p.expect(.lparen);
        var names: std.ArrayList(ast.Name) = .empty;
        while (true) {
            try names.append(p.arena, try p.name());
            if (!p.eat(.comma)) break;
        }
        _ = try p.expect(.rparen);
        return names.items;
    }

    fn unsupportedConstraint(p: *Parser, token: Token) Error {
        const word = if (p.isKeyword(token, "foreign")) "FOREIGN KEY" else try upper(p.arena, token.text(p.source));
        return p.fail(token.start, "{s} constraints are not supported", .{word});
    }

    /// `name type [NOT NULL | NULL | DEFAULT expr | PRIMARY KEY | UNIQUE]...`.
    fn columnDef(p: *Parser) Error!ast.ColumnDef {
        const n = try p.name();
        var c: ast.ColumnDef = .{ .name = n, .type_name = try p.typeName(), .span = undefined };
        var nullable = false;
        while (true) {
            const token = p.peek();
            if (p.atKeyword("not") and p.isKeyword(p.peekAt(1), "null")) {
                p.i += 2;
                c.not_null = true;
            } else if (p.eatKeyword("null")) {
                nullable = true;
            } else if (p.eatKeyword("default")) {
                if (c.default != null) return p.fail(token.start, "column \"{s}\" has more than one DEFAULT", .{n.value});
                c.default = try p.defaultExpr();
            } else if (p.atKeyword("primary") and p.isKeyword(p.peekAt(1), "key")) {
                p.i += 2;
                c.primary_key = true;
            } else if (p.eatKeyword("unique")) {
                c.unique = true;
            } else if (isOneOf(token.text(p.source), &.{ "check", "references", "constraint", "collate", "generated" }) and token.kind == .identifier) {
                return p.unsupportedConstraint(token);
            } else break;
        }
        if (nullable and c.not_null) return p.fail(n.span.start, "column \"{s}\" is declared both NULL and NOT NULL", .{n.value});
        c.span = .{ .start = n.span.start, .end = p.previousEnd() };
        return c;
    }

    /// `INSERT INTO name [(columns)] {VALUES ... | query | DEFAULT VALUES}`;
    /// `DEFAULT` is an item of a `VALUES` row.
    /// `INSERT [OR IGNORE | OR REPLACE] INTO name [AS alias] [(columns)]
    /// source [ON CONFLICT ...]` (design D1 of upserts).
    fn insert(p: *Parser) Error!ast.Insert {
        const first = p.advance();
        var or_action: ?ast.Insert.OrAction = null;
        if (p.eatKeyword("or")) {
            if (p.eatKeyword("ignore")) {
                or_action = .ignore;
            } else if (p.eatKeyword("replace")) {
                or_action = .replace;
            } else return p.unexpected();
        }
        try p.expectKeyword("into");
        var ins: ast.Insert = .{ .table = try p.tableName(), .columns = &.{}, .source = undefined, .or_action = or_action, .span = undefined };
        if (p.eatKeyword("as")) ins.alias = try p.name();
        if (p.peek().kind == .lparen and !p.queryAhead(1) and p.peekAt(1).kind != .lparen) ins.columns = try p.nameList();
        if (p.atKeyword("default") and p.isKeyword(p.peekAt(1), "values")) {
            if (ins.columns.len > 0) return p.fail(p.peek().start, "DEFAULT VALUES takes no column list", .{});
            p.i += 2;
            ins.source = .default_values;
        } else if (p.atKeyword("values")) {
            ins.source = .{ .values = try p.insertValues() };
        } else if (p.queryAhead(0) or p.peek().kind == .lparen) {
            const q = try p.arena.create(ast.Query);
            q.* = try p.query();
            ins.source = .{ .query = q };
        } else return p.unexpected();
        if (p.atKeyword("on") and p.isKeyword(p.peekAt(1), "conflict")) {
            const on = p.advance();
            if (or_action != null) return p.fail(on.start, "INSERT OR {s} takes no ON CONFLICT clause", .{if (or_action.? == .ignore) "IGNORE" else "REPLACE"});
            _ = p.advance();
            var target: []const ast.Name = &.{};
            if (p.peek().kind == .lparen) target = try p.nameList();
            try p.expectKeyword("do");
            var action: ast.Insert.OnConflict.Action = .nothing;
            if (!p.eatKeyword("nothing")) {
                try p.expectKeyword("update");
                try p.expectKeyword("set");
                const list = try p.assignments();
                const where = if (p.eatKeyword("where")) try p.expr(0) else null;
                action = .{ .update = .{ .set = list, .where = where } };
            }
            ins.on_conflict = .{ .target = target, .action = action, .span = .{ .start = on.start, .end = p.previousEnd() } };
        }
        if (p.peek().kind != .eof) return p.unexpected();
        ins.span = .{ .start = first.start, .end = p.previousEnd() };
        return ins;
    }

    /// `DELETE FROM name [[AS] alias] [USING items] [WHERE condition]`
    /// (design D1 of delete-and-update).
    fn delete(p: *Parser) Error!ast.Delete {
        const first = p.advance();
        try p.expectKeyword("from");
        var del: ast.Delete = .{ .table = try p.tableName(), .alias = try p.optionalAlias(), .using = &.{}, .where = null, .span = undefined };
        if (p.eatKeyword("using")) del.using = try p.fromItems();
        if (p.eatKeyword("where")) del.where = try p.expr(0);
        if (p.peek().kind != .eof) return p.unexpected();
        del.span = .{ .start = first.start, .end = p.previousEnd() };
        return del;
    }

    /// `UPDATE name [[AS] alias] SET column = {expr | DEFAULT}, ... [FROM
    /// items] [WHERE condition]` (design D1 of delete-and-update). Without
    /// `AS`, `SET` after the name is the clause, not an alias.
    fn update(p: *Parser) Error!ast.Update {
        const first = p.advance();
        var up: ast.Update = .{ .table = try p.tableName(), .alias = null, .set = &.{}, .from = &.{}, .where = null, .span = undefined };
        if (!p.atKeyword("set")) up.alias = try p.optionalAlias();
        try p.expectKeyword("set");
        up.set = try p.assignments();
        if (p.eatKeyword("from")) up.from = try p.fromItems();
        if (p.eatKeyword("where")) up.where = try p.expr(0);
        if (p.peek().kind != .eof) return p.unexpected();
        up.span = .{ .start = first.start, .end = p.previousEnd() };
        return up;
    }

    /// `column = {expr | DEFAULT}, ...` of `UPDATE`, `ON CONFLICT DO
    /// UPDATE` and `MERGE`: `DEFAULT` before `,`, the end, `FROM`, `WHERE`
    /// or `WHEN`.
    fn assignments(p: *Parser) Error![]const ast.Update.Assignment {
        var list: std.ArrayList(ast.Update.Assignment) = .empty;
        while (true) {
            const column = try p.name();
            if (p.peek().kind == .dot) return p.fail(p.peek().start, "a SET column is a column name of the table, without a table name", .{});
            _ = try p.expect(.eq);
            var value: ?*const ast.Expr = null;
            const after = p.peekAt(1);
            if (p.atKeyword("default") and (after.kind == .comma or after.kind == .eof or p.isKeyword(after, "from") or p.isKeyword(after, "where") or p.isKeyword(after, "when"))) {
                _ = p.advance();
            } else value = try p.expr(0);
            try list.append(p.arena, .{ .column = column, .value = value });
            if (!p.eat(.comma)) break;
        }
        return list.items;
    }

    /// `MERGE INTO name [[AS] alias] USING source [[AS] alias [(columns)]]
    /// ON condition` and one or more `WHEN` clauses (design D1 of merge).
    /// The source is one table reference: a join is refused.
    fn merge(p: *Parser) Error!ast.Merge {
        const first = p.advance();
        try p.expectKeyword("into");
        var m: ast.Merge = .{ .table = try p.tableName(), .alias = null, .source = undefined, .condition = undefined, .clauses = &.{}, .span = undefined };
        m.alias = try p.optionalAlias();
        try p.expectKeyword("using");
        m.source = try p.tableRef();
        const after = p.peek();
        if (after.kind == .comma or (after.kind == .identifier and isOneOf(after.text(p.source), &.{ "join", "inner", "left", "right", "full", "cross", "natural" }))) {
            p.failure.* = .{
                .position = after.start,
                .message = try p.arena.dupe(u8, "the source of MERGE is one table, view or subquery, not a join"),
                .hint = "write the join as a subquery: USING (SELECT ... FROM a JOIN b ON ...) AS s",
            };
            return error.SyntaxError;
        }
        try p.expectKeyword("on");
        m.condition = try p.expr(0);
        var clauses: std.ArrayList(ast.Merge.Clause) = .empty;
        while (p.atKeyword("when")) {
            const start = p.advance().start;
            var kind: ast.Merge.Kind = .matched;
            if (!p.eatKeyword("matched")) {
                try p.expectKeyword("not");
                try p.expectKeyword("matched");
                kind = .not_matched;
                if (p.eatKeyword("by")) {
                    if (p.eatKeyword("source")) {
                        kind = .not_matched_by_source;
                    } else if (!p.eatKeyword("target")) return p.unexpected();
                }
            }
            const condition = if (p.eatKeyword("and")) try p.expr(0) else null;
            try p.expectKeyword("then");
            const word = p.peek();
            var action: ast.Merge.Action = undefined;
            if (p.eatKeyword("update")) {
                try p.expectKeyword("set");
                action = .{ .update = try p.assignments() };
            } else if (p.eatKeyword("delete")) {
                action = .delete;
            } else if (p.eatKeyword("insert")) {
                if (p.atKeyword("default") and p.isKeyword(p.peekAt(1), "values")) {
                    p.i += 2;
                    action = .{ .insert = .{ .columns = &.{}, .values = null, .span = .{ .start = word.start, .end = p.previousEnd() } } };
                } else {
                    var columns: []const ast.Name = &.{};
                    if (p.peek().kind == .lparen) columns = try p.nameList();
                    if (!p.atKeyword("values")) return p.unexpected();
                    const v = try p.insertValues();
                    if (v.rows.len != 1) return p.fail(v.span.start, "INSERT in MERGE takes one row of VALUES", .{});
                    action = .{ .insert = .{ .columns = columns, .values = v.rows[0], .span = .{ .start = word.start, .end = p.previousEnd() } } };
                }
            } else if (p.atKeyword("do") and p.isKeyword(p.peekAt(1), "nothing")) {
                p.i += 2;
                action = .nothing;
            } else return p.unexpected();
            const fits = switch (action) {
                .insert => kind == .not_matched,
                .update, .delete => kind != .not_matched,
                .nothing => true,
            };
            if (!fits) {
                const clause = switch (kind) {
                    .matched => "WHEN MATCHED",
                    .not_matched => "WHEN NOT MATCHED",
                    .not_matched_by_source => "WHEN NOT MATCHED BY SOURCE",
                };
                const allowed = if (kind == .not_matched) "INSERT or DO NOTHING" else "UPDATE, DELETE or DO NOTHING";
                return p.fail(word.start, "{s} takes {s}, not {s}", .{ clause, allowed, try upper(p.arena, word.text(p.source)) });
            }
            try clauses.append(p.arena, .{ .kind = kind, .condition = condition, .action = action, .span = .{ .start = start, .end = p.previousEnd() } });
        }
        if (clauses.items.len == 0) {
            if (p.peek().kind != .eof) return p.unexpected();
            return p.fail(p.peek().start, "MERGE needs at least one WHEN clause", .{});
        }
        if (p.peek().kind != .eof) return p.unexpected();
        m.clauses = clauses.items;
        m.span = .{ .start = first.start, .end = p.previousEnd() };
        return m;
    }

    /// `item, ...` of a `FROM` list.
    fn fromItems(p: *Parser) Error![]const ast.FromItem {
        var from: std.ArrayList(ast.FromItem) = .empty;
        while (true) {
            try from.append(p.arena, try p.joinTree());
            if (!p.eat(.comma)) break;
        }
        return from.items;
    }

    /// `VALUES (item, ...), ...` where an item is an expression or `DEFAULT`
    /// (a `DEFAULT` followed by `,` or `)`).
    fn insertValues(p: *Parser) Error!@FieldType(ast.Insert.Source, "values") {
        const start = p.advance().start;
        var rows: std.ArrayList([]const ?*const ast.Expr) = .empty;
        while (true) {
            const open = try p.expect(.lparen);
            var row: std.ArrayList(?*const ast.Expr) = .empty;
            while (true) {
                if (p.atKeyword("default") and (p.peekAt(1).kind == .comma or p.peekAt(1).kind == .rparen)) {
                    _ = p.advance();
                    try row.append(p.arena, null);
                } else try row.append(p.arena, try p.expr(0));
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
            if (rows.items.len > 0 and row.items.len != rows.items[0].len) {
                return p.fail(open.start, "VALUES lists must all be the same length", .{});
            }
            try rows.append(p.arena, row.items);
            if (!p.eat(.comma)) break;
        }
        return .{ .rows = rows.items, .span = .{ .start = start, .end = p.previousEnd() } };
    }

    /// `DROP TABLE [IF EXISTS] name`.
    fn dropTable(p: *Parser) Error!ast.DropTable {
        const first = p.advance();
        if (p.atKeyword("index")) return p.noIndexes("DROP", p.peek());
        if (!p.atKeyword("table")) return p.laterObject("DROP", p.peek());
        _ = p.advance();
        const if_exists = p.ifExists(false);
        const n = try p.tableName();
        if (p.peek().kind == .comma) return p.fail(p.peek().start, "DROP TABLE drops one table; write one DROP TABLE statement per table", .{});
        if (p.peek().kind != .eof) return p.unexpected();
        return .{ .name = n, .if_exists = if_exists, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// An optional `WITH`, a set expression (a `SELECT`, `VALUES` or query
    /// in parentheses, combined by set operators) and the clauses after it:
    /// `ORDER BY`, then `LIMIT` and `OFFSET` in either order, or `OFFSET
    /// ... FETCH ...` (design D1; design D2 of set-operations).
    fn query(p: *Parser) Error!ast.Query {
        const recursive = p.atKeyword("with") and p.isKeyword(p.peekAt(1), "recursive") and p.nameAt(2);
        const with = try p.withClause();
        const body = try p.setExpression(0);
        var q: ast.Query = .{ .with = with, .recursive = recursive, .body = undefined };
        if (p.atKeyword("order") and p.isKeyword(p.peekAt(1), "by")) {
            _ = p.advance();
            _ = p.advance();
            if (p.atKeyword("all")) {
                q.order_all = try p.orderAll();
            } else {
                var items: std.ArrayList(ast.OrderItem) = .empty;
                while (true) {
                    try items.append(p.arena, try p.orderItem());
                    if (!p.eat(.comma)) break;
                }
                q.order_by = items.items;
            }
        }
        var limit_seen = false;
        var fetch_seen = false;
        while (true) {
            const token = p.peek();
            if (p.isKeyword(token, "limit")) {
                if (limit_seen) return p.fail(token.start, "LIMIT is given twice", .{});
                if (fetch_seen) return p.fail(token.start, "LIMIT and FETCH cannot be used together", .{});
                limit_seen = true;
                _ = p.advance();
                if (p.eatKeyword("all")) {
                    q.limit_all = true;
                } else {
                    const count = try p.expr(0);
                    if (p.peek().kind == .comma) {
                        p.failure.* = .{
                            .position = p.peek().start,
                            .message = "LIMIT takes one number; LIMIT <offset>, <count> is not supported",
                            .hint = try std.fmt.allocPrint(p.arena, "write LIMIT <count> OFFSET <offset>, e.g. LIMIT {s} OFFSET {s}", .{ p.peekText(1), count.span.text(p.source) }),
                        };
                        return error.SyntaxError;
                    }
                    q.limit = count;
                }
            } else if (p.isKeyword(token, "offset")) {
                if (q.offset != null) return p.fail(token.start, "OFFSET is given twice", .{});
                _ = p.advance();
                q.offset = try p.expr(0);
                if (!p.eatKeyword("rows")) _ = p.eatKeyword("row");
            } else if (p.isKeyword(token, "fetch")) {
                if (fetch_seen) return p.fail(token.start, "FETCH is given twice", .{});
                if (limit_seen) return p.fail(token.start, "LIMIT and FETCH cannot be used together", .{});
                fetch_seen = true;
                q.fetch = true;
                _ = p.advance();
                if (!p.eatKeyword("first") and !p.eatKeyword("next")) return p.unexpected();
                if (p.atKeyword("row") or p.atKeyword("rows")) {
                    const one = p.peek();
                    q.limit = try p.newExpr(.{ .start = one.start, .end = one.start }, .{ .integer = "1" });
                } else {
                    q.limit = try p.expr(0);
                }
                if (!p.eatKeyword("rows") and !p.eatKeyword("row")) return p.unexpected();
                if (p.atKeyword("with")) return p.fail(p.peek().start, "FETCH ... WITH TIES is not supported", .{});
                try p.expectKeyword("only");
            } else break;
        }
        const clauses = q.order_by.len > 0 or q.order_all != null or q.limit != null or q.offset != null or q.limit_all;
        if (clauses) p.clauses_end = p.i;
        if (with.len == 0 and !clauses) return body.*;
        if (plainQuery(body)) {
            // `(SELECT 1) ORDER BY 1` is `SELECT 1 ORDER BY 1`.
            q.body = body.body;
        } else {
            q.body = .{ .query = body };
        }
        return q;
    }

    /// Whether a query is only its body, without `WITH` or later clauses.
    fn plainQuery(q: *const ast.Query) bool {
        return q.with.len == 0 and q.order_by.len == 0 and q.order_all == null and q.limit == null and q.offset == null and !q.limit_all;
    }

    /// Operands combined by set operators, by precedence climbing:
    /// `INTERSECT` binds tighter than `UNION` and `EXCEPT`, all associate
    /// to the left (design D2 of set-operations).
    fn setExpression(p: *Parser, min_power: u8) Error!*const ast.Query {
        var left = try p.setPrimary();
        while (true) {
            const token = p.peek();
            const op: ast.SetOp = if (p.isKeyword(token, "union"))
                .@"union"
            else if (p.isKeyword(token, "intersect"))
                .intersect
            else if (p.isKeyword(token, "except"))
                .except
            else
                break;
            const power: u8 = if (op == .intersect) 2 else 1;
            if (power < min_power) break;
            _ = p.advance();
            const all = p.eatKeyword("all");
            if (!all) _ = p.eatKeyword("distinct");
            var by_name = false;
            if (p.atKeyword("by")) {
                if (op != .@"union") return p.fail(p.peek().start, "BY NAME is only supported with UNION", .{});
                _ = p.advance();
                try p.expectKeyword("name");
                by_name = true;
            }
            const span: ast.Span = .{ .start = token.start, .end = p.previousEnd() };
            const right = try p.setExpression(power + 1);
            const set_op = try p.arena.create(ast.SetOperation);
            set_op.* = .{ .op = op, .all = all, .by_name = by_name, .left = left, .right = right, .span = span };
            const combined = try p.arena.create(ast.Query);
            combined.* = .{ .body = .{ .set_operation = set_op } };
            left = combined;
        }
        return left;
    }

    /// An operand of a set operation: `SELECT`, `VALUES` or a query in
    /// parentheses (returned as the inner query).
    fn setPrimary(p: *Parser) Error!*const ast.Query {
        const q = try p.arena.create(ast.Query);
        if (p.atKeyword("select")) {
            q.* = .{ .body = .{ .select = try p.select() } };
        } else if (p.atKeyword("values")) {
            q.* = .{ .body = .{ .values = try p.values() } };
        } else if (p.peek().kind == .lparen) {
            _ = p.advance();
            q.* = try p.query();
            _ = try p.expect(.rparen);
        } else return p.unexpected();
        return q;
    }

    /// Whether the token `offset` tokens ahead is a name (a quoted name, or
    /// a word that is not reserved).
    fn nameAt(p: *const Parser, offset: usize) bool {
        const token = p.peekAt(offset);
        return switch (token.kind) {
            .quoted_identifier => true,
            .identifier => !isOneOf(token.text(p.source), &reserved),
            else => false,
        };
    }

    /// `WITH [RECURSIVE] name [(columns)] AS [[NOT] MATERIALIZED] (query),
    /// ...`; empty without `WITH` (design D1 of zig-ctes-subqueries).
    /// `RECURSIVE` is the keyword only before a name, so `WITH recursive AS
    /// (...)` defines a CTE named `recursive` (design D1 of recursive-ctes);
    /// `query` reads the flag.
    fn withClause(p: *Parser) Error![]const ast.Cte {
        if (!p.eatKeyword("with")) return &.{};
        if (p.atKeyword("recursive") and p.nameAt(1)) _ = p.advance();
        var ctes: std.ArrayList(ast.Cte) = .empty;
        while (true) {
            const start = p.peek().start;
            const n = try p.name();
            var columns: std.ArrayList(ast.Name) = .empty;
            if (p.eat(.lparen)) {
                while (true) {
                    try columns.append(p.arena, try p.name());
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
            }
            try p.expectKeyword("as");
            var materialized: ?bool = null;
            if (p.eatKeyword("materialized")) {
                materialized = true;
            } else if (p.atKeyword("not") and p.isKeyword(p.peekAt(1), "materialized")) {
                _ = p.advance();
                _ = p.advance();
                materialized = false;
            }
            _ = try p.expect(.lparen);
            const q = try p.arena.create(ast.Query);
            q.* = try p.query();
            _ = try p.expect(.rparen);
            try ctes.append(p.arena, .{ .name = n, .columns = columns.items, .materialized = materialized, .query = q, .span = .{ .start = start, .end = p.previousEnd() } });
            if (!p.eat(.comma)) break;
        }
        return ctes.items;
    }

    /// A query in parentheses, after the `(` (consumed): the query and the
    /// closing parenthesis.
    fn parenthesizedQuery(p: *Parser) Error!struct { query: *const ast.Query, close: Token } {
        const q = try p.arena.create(ast.Query);
        q.* = try p.query();
        const close = try p.expect(.rparen);
        return .{ .query = q, .close = close };
    }

    /// The text of the token `offset` tokens ahead.
    fn peekText(p: *const Parser, offset: usize) []const u8 {
        return p.peekAt(offset).text(p.source);
    }

    /// `ALL [ASC | DESC] [NULLS FIRST | LAST]` after `ORDER BY`, at `ALL`;
    /// no other key may follow (design D1 of grouping-extensions).
    fn orderAll(p: *Parser) Error!ast.OrderAll {
        const start = p.advance().start;
        var item: ast.OrderAll = .{ .descending = false, .nulls_first = null, .span = undefined };
        if (p.eatKeyword("desc")) {
            item.descending = true;
        } else _ = p.eatKeyword("asc");
        if (p.eatKeyword("nulls")) {
            if (p.eatKeyword("first")) {
                item.nulls_first = true;
            } else if (p.eatKeyword("last")) {
                item.nulls_first = false;
            } else return p.unexpected();
        }
        item.span = .{ .start = start, .end = p.previousEnd() };
        if (p.peek().kind == .comma) return p.fail(p.peek().start, "ORDER BY ALL cannot be combined with other sort keys", .{});
        return item;
    }

    /// `ORDER BY item, ...` at `ORDER`.
    fn orderByList(p: *Parser) Error![]const ast.OrderItem {
        _ = p.advance();
        try p.expectKeyword("by");
        var items: std.ArrayList(ast.OrderItem) = .empty;
        while (true) {
            try items.append(p.arena, try p.orderItem());
            if (!p.eat(.comma)) break;
        }
        return items.items;
    }

    fn orderItem(p: *Parser) Error!ast.OrderItem {
        const e = try p.expr(0);
        var item: ast.OrderItem = .{ .expr = e, .descending = false, .nulls_first = null, .span = e.span };
        if (p.eatKeyword("desc")) {
            item.descending = true;
        } else _ = p.eatKeyword("asc");
        if (p.eatKeyword("nulls")) {
            if (p.eatKeyword("first")) {
                item.nulls_first = true;
            } else if (p.eatKeyword("last")) {
                item.nulls_first = false;
            } else return p.unexpected();
        }
        item.span.end = p.previousEnd();
        return item;
    }

    fn select(p: *Parser) Error!ast.Select {
        const start = p.advance().start;
        var distinct = false;
        var distinct_on: std.ArrayList(*const ast.Expr) = .empty;
        if (p.eatKeyword("distinct")) {
            if (p.eatKeyword("on")) {
                _ = try p.expect(.lparen);
                while (true) {
                    try distinct_on.append(p.arena, try p.expr(0));
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
            } else distinct = true;
        } else _ = p.eatKeyword("all");
        var items: std.ArrayList(ast.SelectItem) = .empty;
        while (true) {
            try items.append(p.arena, try p.selectItem());
            if (!p.eat(.comma)) break;
        }
        var from: std.ArrayList(ast.FromItem) = .empty;
        if (p.eatKeyword("from")) {
            while (true) {
                try from.append(p.arena, try p.joinTree());
                if (!p.eat(.comma)) break;
            }
        }
        var where: ?*const ast.Expr = null;
        if (p.eatKeyword("where")) where = try p.expr(0);
        var group_by: ast.GroupBy = .none;
        if (p.atKeyword("group") and p.isKeyword(p.peekAt(1), "by")) {
            _ = p.advance();
            _ = p.advance();
            if (p.atKeyword("all")) {
                const all = p.advance();
                if (p.peek().kind == .comma or !p.clauseEndAt(p.i)) return p.fail(p.peek().start, "GROUP BY ALL cannot be combined with other grouping elements", .{});
                group_by = .{ .all = .{ .start = all.start, .end = all.end } };
            } else {
                var elements: std.ArrayList(ast.GroupingElement) = .empty;
                while (true) {
                    try elements.append(p.arena, try p.groupingElement(true));
                    if (!p.eat(.comma)) break;
                }
                group_by = .{ .elements = elements.items };
            }
        }
        var having: ?*const ast.Expr = null;
        if (p.eatKeyword("having")) having = try p.expr(0);
        var windows: std.ArrayList(ast.WindowDef) = .empty;
        if (p.eatKeyword("window")) {
            while (true) {
                const n = try p.name();
                try p.expectKeyword("as");
                const open = try p.expect(.lparen);
                try windows.append(p.arena, .{ .name = n, .over = try p.windowSpec(open.start) });
                if (!p.eat(.comma)) break;
            }
        }
        var qualify: ?*const ast.Expr = null;
        if (p.eatKeyword("qualify")) qualify = try p.expr(0);
        return .{
            .distinct = distinct,
            .distinct_on = distinct_on.items,
            .items = items.items,
            .from = from.items,
            .where = where,
            .group_by = group_by,
            .having = having,
            .windows = windows.items,
            .qualify = qualify,
            .span = .{ .start = start, .end = p.previousEnd() },
        };
    }

    /// One element of `GROUP BY`, or an item of `ROLLUP`/`CUBE` (`forms`
    /// false: no nested `ROLLUP`, `CUBE` or `GROUPING SETS`). `ROLLUP (`,
    /// `CUBE (` and `GROUPING SETS (` start their forms; at `(`, the element
    /// is `()`, or a list when its matching `)` is followed by `,`, `)` or
    /// the end of the clause, otherwise an expression such as `(a + b) * 2`
    /// (design D1 of grouping-extensions).
    fn groupingElement(p: *Parser, forms: bool) Error!ast.GroupingElement {
        const token = p.peek();
        if (forms and token.kind == .identifier) {
            const word = token.text(p.source);
            const rollup = std.ascii.eqlIgnoreCase(word, "rollup");
            if ((rollup or std.ascii.eqlIgnoreCase(word, "cube")) and p.peekAt(1).kind == .lparen) {
                _ = p.advance();
                const items = try p.groupingItems(false);
                return if (rollup) .{ .rollup = items } else .{ .cube = items };
            }
            if (std.ascii.eqlIgnoreCase(word, "grouping") and p.isKeyword(p.peekAt(1), "sets") and p.peekAt(2).kind == .lparen) {
                _ = p.advance();
                _ = p.advance();
                return .{ .sets = try p.groupingItems(true) };
            }
        }
        if (token.kind == .lparen and p.peekAt(1).kind == .rparen) {
            _ = p.advance();
            _ = p.advance();
            return .{ .list = &.{} };
        }
        if (p.listAhead()) {
            var keys: std.ArrayList(*const ast.Expr) = .empty;
            try p.listKeys(&keys);
            return .{ .list = keys.items };
        }
        return .{ .expr = try p.expr(0) };
    }

    /// Whether a list of keys starts here: `(` (not `()` and no query)
    /// whose matching `)` ends a grouping element.
    fn listAhead(p: *const Parser) bool {
        if (p.peek().kind != .lparen or p.peekAt(1).kind == .rparen or p.queryAhead(1)) return false;
        const close = p.matchingParen(p.i) orelse return false;
        return p.clauseEndAt(close + 1);
    }

    /// The keys of `(key, ...)`, at `(`; a nested list's keys are taken
    /// in its place, as in PostgreSQL (`((a, b))`, `(a, (b, c))`).
    fn listKeys(p: *Parser, keys: *std.ArrayList(*const ast.Expr)) Error!void {
        _ = p.advance();
        while (true) {
            if (p.listAhead()) {
                try p.listKeys(keys);
            } else try keys.append(p.arena, try p.expr(0));
            if (!p.eat(.comma)) break;
        }
        _ = try p.expect(.rparen);
    }

    /// `( element, ... )` of `ROLLUP`, `CUBE` or `GROUPING SETS`, at `(`.
    fn groupingItems(p: *Parser, forms: bool) Error![]const ast.GroupingElement {
        _ = try p.expect(.lparen);
        var items: std.ArrayList(ast.GroupingElement) = .empty;
        while (true) {
            try items.append(p.arena, try p.groupingElement(forms));
            if (!p.eat(.comma)) break;
        }
        _ = try p.expect(.rparen);
        return items.items;
    }

    /// The index of the `)` that closes the `(` at token `open`; null at
    /// the end of input.
    fn matchingParen(p: *const Parser, open: usize) ?usize {
        var depth: usize = 0;
        var i = open;
        while (i < p.tokens.len) : (i += 1) {
            switch (p.tokens[i].kind) {
                .lparen => depth += 1,
                .rparen => {
                    depth -= 1;
                    if (depth == 0) return i;
                },
                .eof => return null,
                else => {},
            }
        }
        return null;
    }

    /// Whether the token at index `i` ends a `GROUP BY` element: `,`, `)`,
    /// `;`, the end of input, or a word that starts a later clause or a set
    /// operator.
    fn clauseEndAt(p: *const Parser, i: usize) bool {
        const token = p.tokens[@min(i, p.tokens.len - 1)];
        switch (token.kind) {
            .comma, .rparen, .semicolon, .eof => return true,
            .identifier => return isOneOf(token.text(p.source), &.{ "having", "window", "qualify", "order", "limit", "offset", "fetch", "union", "intersect", "except" }),
            else => return false,
        }
    }

    fn selectItem(p: *Parser) Error!ast.SelectItem {
        const token = p.peek();
        if (token.kind == .star) {
            _ = p.advance();
            return .{ .star = .{ .span = .{ .start = token.start, .end = token.end }, .modifiers = try p.starModifiers() } };
        }
        // `t.*`, `s.t.*` or `c.s.t.*`: up to three names, each followed by
        // a dot, then `*`.
        var parts: usize = 0;
        while (parts < 3 and (p.peekAt(2 * parts).kind == .identifier or p.peekAt(2 * parts).kind == .quoted_identifier) and
            p.peekAt(2 * parts + 1).kind == .dot) : (parts += 1)
        {
            if (p.peekAt(2 * parts + 2).kind == .star) {
                var names: [3]ast.Name = undefined;
                for (names[0 .. parts + 1]) |*n| {
                    n.* = try p.name();
                    _ = p.advance();
                }
                const star = p.advance();
                const span: ast.Span = .{ .start = token.start, .end = star.end };
                const modifiers = try p.starModifiers();
                return .{ .qualified_star = switch (parts) {
                    0 => .{ .qualifier = names[0], .span = span, .modifiers = modifiers },
                    1 => .{ .schema = names[0], .qualifier = names[1], .span = span, .modifiers = modifiers },
                    else => .{ .catalog = names[0], .schema = names[1], .qualifier = names[2], .span = span, .modifiers = modifiers },
                } };
            }
        }
        const e = try p.expr(0);
        return .{ .expr = .{ .expr = e, .alias = try p.optionalAlias() } };
    }

    /// `[EXCLUDE ...] [REPLACE ...]` after a star. Neither word is
    /// reserved: a star takes no alias, so after one they can only be
    /// modifiers. `EXCLUDE` counts as one before `(` or a name, `REPLACE`
    /// before `(` or anything that is no clause end.
    fn starModifiers(p: *Parser) Error!ast.StarModifiers {
        var m: ast.StarModifiers = .{};
        if (p.atKeyword("exclude") and (p.peekAt(1).kind == .lparen or p.isNameAt(p.i + 1))) {
            _ = p.advance();
            var names: std.ArrayList(ast.ColumnName) = .empty;
            if (p.eat(.lparen)) {
                while (true) {
                    try names.append(p.arena, try p.columnName());
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
            } else try names.append(p.arena, try p.columnName());
            m.exclude = names.items;
        }
        if (p.atKeyword("replace") and !p.clauseEndAt(p.i + 1)) {
            _ = p.advance();
            var list: std.ArrayList(ast.Replacement) = .empty;
            if (p.eat(.lparen)) {
                while (true) {
                    try list.append(p.arena, try p.replaceItem());
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
            } else try list.append(p.arena, try p.replaceItem());
            m.replace = list.items;
        }
        return m;
    }

    /// Whether the token at `i` can be a name (unreserved or quoted).
    fn isNameAt(p: *const Parser, i: usize) bool {
        const token = p.tokens[@min(i, p.tokens.len - 1)];
        return token.kind == .quoted_identifier or
            (token.kind == .identifier and !isOneOf(token.text(p.source), &reserved));
    }

    /// `name` or `qualifier.name` in `EXCLUDE`.
    fn columnName(p: *Parser) Error!ast.ColumnName {
        const first = try p.name();
        if (p.eat(.dot)) {
            const n = try p.name();
            return .{ .qualifier = first, .name = n, .span = first.span.join(n.span) };
        }
        return .{ .qualifier = null, .name = first, .span = first.span };
    }

    /// `expr AS name` in `REPLACE`.
    fn replaceItem(p: *Parser) Error!ast.Replacement {
        const e = try p.expr(0);
        try p.expectKeyword("as");
        const n = try p.name();
        return .{ .expr = e, .name = .{ .qualifier = null, .name = n, .span = n.span }, .span = e.span.join(n.span) };
    }

    /// `[AS] name`; without `AS`, only a non-reserved name.
    fn optionalAlias(p: *Parser) Error!?ast.Name {
        if (p.eatKeyword("as")) return try p.name();
        const token = p.peek();
        if (token.kind == .quoted_identifier) return try p.name();
        if (token.kind == .identifier and !isOneOf(token.text(p.source), &reserved)) return try p.name();
        return null;
    }

    /// A name after `.` or a struct field's name in a type: reserved
    /// words are names here (`q.inner.d`; design D4 of structs).
    fn fieldName(p: *Parser) Error!ast.Name {
        const token = p.peek();
        if (token.kind != .identifier) return p.name();
        _ = p.advance();
        return .{ .value = token.text(p.source), .quoted = false, .span = .{ .start = token.start, .end = token.end } };
    }

    fn name(p: *Parser) Error!ast.Name {
        const token = p.peek();
        switch (token.kind) {
            .identifier => {
                if (isOneOf(token.text(p.source), &reserved)) return p.unexpected();
                _ = p.advance();
                return .{ .value = token.text(p.source), .quoted = false, .span = .{ .start = token.start, .end = token.end } };
            },
            .quoted_identifier => {
                _ = p.advance();
                return .{
                    .value = try tokenizer.unquote(p.arena, token.text(p.source)),
                    .quoted = true,
                    .span = .{ .start = token.start, .end = token.end },
                };
            },
            else => return p.unexpected(),
        }
    }

    fn values(p: *Parser) Error!ast.Values {
        const start = p.advance().start;
        var rows: std.ArrayList([]const *const ast.Expr) = .empty;
        while (true) {
            const open = try p.expect(.lparen);
            var row: std.ArrayList(*const ast.Expr) = .empty;
            while (true) {
                try row.append(p.arena, try p.expr(0));
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
            if (rows.items.len > 0 and row.items.len != rows.items[0].len) {
                return p.fail(open.start, "VALUES lists must all be the same length", .{});
            }
            try rows.append(p.arena, row.items);
            if (!p.eat(.comma)) break;
        }
        return .{ .rows = rows.items, .span = .{ .start = start, .end = p.previousEnd() } };
    }

    /// One item of a `FROM` list: a primary item followed by any number of
    /// joins, associating left to right (design D1).
    fn joinTree(p: *Parser) Error!ast.FromItem {
        const start = p.peek().start;
        var left = try p.fromPrimary();
        while (true) {
            var kind: ast.JoinKind = .inner;
            var natural = false;
            if (p.eatKeyword("cross")) {
                kind = .cross;
            } else {
                natural = p.eatKeyword("natural");
                if (p.eatKeyword("inner")) {
                    kind = .inner;
                } else if (p.eatKeyword("left")) {
                    kind = .left;
                    _ = p.eatKeyword("outer");
                } else if (p.eatKeyword("right")) {
                    kind = .right;
                    _ = p.eatKeyword("outer");
                } else if (p.eatKeyword("full")) {
                    kind = .full;
                    _ = p.eatKeyword("outer");
                } else if (!natural and !p.atKeyword("join")) break;
            }
            try p.expectKeyword("join");
            const right = try p.fromPrimary();
            const join = try p.arena.create(ast.Join);
            join.* = .{ .kind = kind, .left = left, .right = right, .condition = .none, .span = undefined };
            const cond = p.peek();
            const has_condition = p.atKeyword("on") or p.atKeyword("using");
            if (kind == .cross or natural) {
                if (has_condition) {
                    return p.fail(cond.start, "{s} takes no ON or USING condition", .{if (natural) "NATURAL JOIN" else "CROSS JOIN"});
                }
                if (natural) join.condition = .natural;
            } else if (p.eatKeyword("on")) {
                join.condition = .{ .on = try p.expr(0) };
            } else if (p.eatKeyword("using")) {
                _ = try p.expect(.lparen);
                var names: std.ArrayList(ast.Name) = .empty;
                while (true) {
                    try names.append(p.arena, try p.name());
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
                join.condition = .{ .using = names.items };
            } else {
                p.failure.* = .{
                    .position = cond.start,
                    .message = try std.fmt.allocPrint(p.arena, "{s} needs an ON or USING condition", .{kind.keyword()}),
                    .hint = "to combine every row with every row, write CROSS JOIN",
                };
                return error.SyntaxError;
            }
            join.span = .{ .start = start, .end = p.previousEnd() };
            left = .{ .join = join };
        }
        return left;
    }

    /// A table reference, or a join tree in parentheses.
    fn fromPrimary(p: *Parser) Error!ast.FromItem {
        if (p.peek().kind == .lparen and !p.queryAhead(1)) {
            _ = p.advance();
            const inner = try p.joinTree();
            _ = try p.expect(.rparen);
            if (inner == .join) {
                const token = p.peek();
                if (p.atKeyword("as") or token.kind == .quoted_identifier or
                    (token.kind == .identifier and !isOneOf(token.text(p.source), &reserved)))
                {
                    return p.fail(token.start, "an alias on a parenthesized join is not supported", .{});
                }
            }
            return inner;
        }
        return .{ .table = try p.tableRef() };
    }

    fn tableRef(p: *Parser) Error!ast.TableRef {
        const start = p.peek().start;
        var ref: ast.TableRef = .{ .kind = undefined, .alias = null, .columns = &.{}, .span = undefined };
        // `LATERAL` is a keyword only here, before `(` or a quoted path
        // (design D1 of zig-correlated-subqueries); elsewhere it is a name.
        // `LATERAL f(...)`: table functions are LATERAL anyway.
        if (p.atKeyword("lateral") and p.peekAt(1).kind == .identifier and p.peekAt(2).kind == .lparen) _ = p.advance();
        if (p.atKeyword("lateral") and (p.peekAt(1).kind == .lparen or p.peekAt(1).kind == .string)) {
            const word = p.advance();
            if (p.peek().kind != .lparen or !p.queryAhead(1)) {
                return p.fail(word.start, "LATERAL needs a subquery in parentheses, e.g. LATERAL (SELECT ...)", .{});
            }
            _ = p.advance();
            const copy = try p.arena.create(ast.Query);
            copy.* = try p.query();
            _ = try p.expect(.rparen);
            ref.kind = .{ .subquery = copy };
            ref.lateral = true;
        } else if (p.peek().kind == .lparen) {
            _ = p.advance();
            if (!p.queryAhead(0)) return p.unexpected();
            const q = try p.query();
            if (q.body == .values and plainQuery(&q)) {
                ref.kind = .{ .values = q.body.values };
            } else {
                const copy = try p.arena.create(ast.Query);
                copy.* = q;
                ref.kind = .{ .subquery = copy };
            }
            _ = try p.expect(.rparen);
        } else if (p.peek().kind == .string) {
            const token = p.peek();
            _ = p.advance();
            ref.kind = .{ .path = try tokenizer.unquote(p.arena, token.text(p.source)) };
        } else {
            const n = try p.name();
            if (p.eat(.lparen)) {
                var args: std.ArrayList(*const ast.Expr) = .empty;
                if (!p.eat(.rparen)) {
                    while (true) {
                        try args.append(p.arena, try p.expr(0));
                        if (!p.eat(.comma)) break;
                    }
                    _ = try p.expect(.rparen);
                }
                // `WITH ORDINALITY`: `with` only before `ordinality`.
                const ordinality = p.atKeyword("with") and p.isKeyword(p.peekAt(1), "ordinality");
                if (ordinality) {
                    _ = p.advance();
                    _ = p.advance();
                }
                ref.kind = .{ .function = .{ .name = n, .args = args.items, .ordinality = ordinality } };
            } else {
                ref.kind = .{ .table = try p.qualifiedAfter(n) };
            }
        }
        if (try p.optionalAlias()) |alias| {
            ref.alias = alias;
            if (p.eat(.lparen)) {
                var columns: std.ArrayList(ast.Name) = .empty;
                while (true) {
                    try columns.append(p.arena, try p.name());
                    if (!p.eat(.comma)) break;
                }
                _ = try p.expect(.rparen);
                ref.columns = columns.items;
            }
        }
        ref.span = .{ .start = start, .end = p.previousEnd() };
        return ref;
    }

    fn newExpr(p: *Parser, span: ast.Span, kind: ast.Expr.Kind) Error!*const ast.Expr {
        const e = try p.arena.create(ast.Expr);
        e.* = .{ .span = span, .kind = kind };
        return e;
    }

    const Infix = struct { bp: u8, op: ?ast.BinaryOp };

    /// Binding powers. `BETWEEN` bounds are parsed above `between`, so the
    /// `AND` after the lower bound belongs to `BETWEEN`.
    /// `l[i]` and `l[a:b]`: tighter than `::` (design D5 of list-values).
    const bp_subscript = 13;
    const bp_cast = 12;
    const bp_unary = 11;
    /// `AT TIME ZONE` and `AT LOCAL`: below `::` and unary minus, above
    /// every binary operator (PostgreSQL's precedence).
    const bp_at = 10;
    const bp_between = 6;
    const bp_compare = 5;
    const bp_not = 3;
    const bp_and = 2;

    /// Binding power of the operator at the current token, if any.
    fn infix(p: *const Parser) ?Infix {
        const token = p.peek();
        return switch (token.kind) {
            .double_colon => .{ .bp = bp_cast, .op = null },
            .lbracket => .{ .bp = bp_subscript, .op = null },
            // `.name` after an operand: a struct field (design D4 of structs).
            .dot => if (p.peekAt(1).kind == .identifier or p.peekAt(1).kind == .quoted_identifier) .{ .bp = bp_subscript, .op = null } else null,
            .star => .{ .bp = 9, .op = .mul },
            .slash => .{ .bp = 9, .op = .div },
            .slash_slash => .{ .bp = 9, .op = .int_div },
            .percent => .{ .bp = 9, .op = .mod },
            .plus => .{ .bp = 8, .op = .add },
            .minus => .{ .bp = 8, .op = .sub },
            .concat => .{ .bp = 7, .op = .concat },
            .eq => .{ .bp = 5, .op = .eq },
            .neq => .{ .bp = 5, .op = .neq },
            .lt => .{ .bp = 5, .op = .lt },
            .le => .{ .bp = 5, .op = .le },
            .gt => .{ .bp = 5, .op = .gt },
            .ge => .{ .bp = 5, .op = .ge },
            // PostgreSQL's "any other operator", like `||`.
            .tilde, .tilde_star, .not_tilde, .not_tilde_star => .{ .bp = 7, .op = null },
            .identifier => if (p.isKeyword(token, "at") and ((p.isKeyword(p.peekAt(1), "time") and p.isKeyword(p.peekAt(2), "zone")) or
                p.isKeyword(p.peekAt(1), "local")))
                .{ .bp = bp_at, .op = null }
            else if (isBetweenWord(p, 0) or (p.isKeyword(token, "not") and isBetweenWord(p, 1)))
                .{ .bp = bp_between, .op = null }
            else if (p.isKeyword(token, "is"))
                .{ .bp = 4, .op = null }
            else if (p.isKeyword(token, "and"))
                .{ .bp = 2, .op = .@"and" }
            else if (p.isKeyword(token, "or"))
                .{ .bp = 1, .op = .@"or" }
            else
                null,
            else => null,
        };
    }

    /// The words of operators at `bp_between`.
    /// The token `k` ahead; `SIMILAR` only before `TO`, so it stays an
    /// alias elsewhere.
    fn isBetweenWord(p: *const Parser, k: usize) bool {
        const token = p.peekAt(k);
        return p.isKeyword(token, "between") or p.isKeyword(token, "in") or
            p.isKeyword(token, "like") or p.isKeyword(token, "ilike") or
            (p.isKeyword(token, "similar") and p.isKeyword(p.peekAt(k + 1), "to"));
    }

    /// Parses an expression whose operators bind at least `min_bp`.
    fn expr(p: *Parser, min_bp: u8) Error!*const ast.Expr {
        return p.exprFrom(try p.prefix(), min_bp);
    }

    /// Continues an expression after its first operand `first`.
    fn exprFrom(p: *Parser, first: *const ast.Expr, min_bp: u8) Error!*const ast.Expr {
        var left = first;
        while (p.infix()) |op| {
            if (op.bp < min_bp) break;
            const token = p.advance();
            if (op.bp == bp_subscript and token.kind == .dot) {
                const field = try p.fieldName();
                left = try p.newExpr(.{ .start = left.span.start, .end = field.span.end }, .{ .field = .{ .operand = left, .name = field } });
            } else if (op.bp == bp_subscript) {
                left = try p.subscript(left, token);
            } else if (op.bp == bp_between) {
                left = try p.betweenOrIn(left, token);
            } else if (op.bp == bp_at) {
                if (p.eatKeyword("local")) {
                    left = try p.newExpr(.{ .start = left.span.start, .end = p.previousEnd() }, .{ .at_time_zone = .{ .operand = left, .zone = null } });
                } else {
                    _ = p.advance();
                    _ = p.advance();
                    const zone = try p.expr(bp_at + 1);
                    left = try p.newExpr(left.span.join(zone.span), .{ .at_time_zone = .{ .operand = left, .zone = zone } });
                }
            } else if (op.bp == 7 and op.op == null) {
                // `~`, `~*`, `!~`, `!~*` (design D5 of regular-expressions).
                const right = try p.expr(op.bp + 1);
                left = try p.newExpr(left.span.join(right.span), .{ .like = .{
                    .operand = left,
                    .pattern = right,
                    .escape = null,
                    .negated = token.kind == .not_tilde or token.kind == .not_tilde_star,
                    .kind = if (token.kind == .tilde_star or token.kind == .not_tilde_star) .iregex else .regex,
                } });
            } else if (token.kind == .double_colon) {
                const type_name = try p.typeName();
                left = try p.newExpr(.{ .start = left.span.start, .end = type_name.span.end }, .{ .cast = .{ .operand = left, .type_name = type_name } });
            } else if (op.op) |binary| {
                const quantifier = p.atKeyword("all") or
                    ((p.atKeyword("any") or p.atKeyword("some")) and p.peekAt(1).kind == .lparen);
                if (op.bp == bp_compare and quantifier) {
                    left = try p.quantified(left, binary);
                    continue;
                }
                const right = try p.expr(op.bp + 1);
                left = try p.newExpr(left.span.join(right.span), .{ .binary = .{ .op = binary, .left = left, .right = right } });
            } else {
                // IS [NOT] NULL, and the boolean tests IS [NOT]
                // TRUE/FALSE/UNKNOWN (`unknown` is a word only here).
                const negated = p.eatKeyword("not");
                const word_token = p.peek();
                const is_test: ast.Expr.IsTest = if (p.eatKeyword("null"))
                    .null
                else if (p.eatKeyword("true"))
                    .true
                else if (p.eatKeyword("false"))
                    .false
                else if (p.eatKeyword("unknown"))
                    .unknown
                else {
                    const err = p.unexpected();
                    p.failure.hint = "IS [NOT] is followed by NULL, TRUE, FALSE or UNKNOWN";
                    return err;
                };
                left = try p.newExpr(.{ .start = left.span.start, .end = word_token.end }, .{ .is_null = .{ .operand = left, .negated = negated, .@"test" = is_test } });
            }
        }
        return left;
    }

    /// A column's `DEFAULT` expression (design D1 of in-memory-tables):
    /// arithmetic, `||`, casts, calls and comparisons, but outside
    /// parentheses no operator at or below `BETWEEN`'s power (`LIKE`, `IN`,
    /// `BETWEEN`, `IS`, `NOT`, `AND`, `OR`), as PostgreSQL's `b_expr`; so
    /// the default ends before `NOT NULL` and the other constraints.
    fn defaultExpr(p: *Parser) Error!*const ast.Expr {
        var left = try p.expr(bp_between + 1);
        while (p.infix()) |op| {
            if (op.bp != bp_compare) break;
            const binary = op.op orelse break;
            _ = p.advance();
            if (p.atKeyword("all") or ((p.atKeyword("any") or p.atKeyword("some")) and p.peekAt(1).kind == .lparen)) {
                left = try p.quantified(left, binary);
                continue;
            }
            const right = try p.expr(bp_between + 1);
            left = try p.newExpr(left.span.join(right.span), .{ .binary = .{ .op = binary, .left = left, .right = right } });
        }
        return left;
    }

    /// `ANY|SOME|ALL (query)` after a comparison operator (consumed): a
    /// quantified comparison. Anything but a query in parentheses is an
    /// error, also for `ANY` and `SOME`, which are not reserved.
    fn quantified(p: *Parser, operand: *const ast.Expr, op: ast.BinaryOp) Error!*const ast.Expr {
        const word = p.advance();
        const upper_word = try upper(p.arena, word.text(p.source));
        if (p.peek().kind != .lparen or !p.queryAhead(1)) {
            return p.fail(word.start, "{s} needs a subquery in parentheses, e.g. x {s} {s} (SELECT ...)", .{ upper_word, op.symbol(), upper_word });
        }
        _ = p.advance();
        const sub = try p.parenthesizedQuery();
        return p.newExpr(.{ .start = operand.span.start, .end = sub.close.end }, .{ .quantified = .{
            .operand = operand,
            .op = op,
            .all = p.isKeyword(word, "all"),
            .query = sub.query,
        } });
    }

    /// The rest of `[NOT] BETWEEN ...` or `[NOT] IN (...)` after `first`
    /// (`NOT`, `BETWEEN` or `IN`, already consumed).
    fn betweenOrIn(p: *Parser, operand: *const ast.Expr, first: Token) Error!*const ast.Expr {
        const negated = p.isKeyword(first, "not");
        const word = if (negated) p.advance() else first;
        const similar = p.isKeyword(word, "similar");
        if (similar) _ = p.advance(); // TO
        if (similar or p.isKeyword(word, "like") or p.isKeyword(word, "ilike")) {
            // `[NOT] LIKE pattern [ESCAPE escape]` (design D1 of
            // like-and-string-functions), also `SIMILAR TO` (design D6 of
            // regular-expressions).
            const pattern = try p.expr(bp_between + 1);
            var escape: ?*const ast.Expr = null;
            if (p.eatKeyword("escape")) escape = try p.expr(bp_between + 1);
            const end = if (escape) |e| e.span.end else pattern.span.end;
            return p.newExpr(.{ .start = operand.span.start, .end = end }, .{ .like = .{
                .operand = operand,
                .pattern = pattern,
                .escape = escape,
                .negated = negated,
                .kind = if (similar) .similar else if (p.isKeyword(word, "ilike")) .ilike else .like,
            } });
        }
        if (p.isKeyword(word, "between")) {
            if (p.atKeyword("symmetric") or p.atKeyword("asymmetric")) {
                return p.fail(p.peek().start, "BETWEEN {s} is not supported", .{try upper(p.arena, p.peekText(0))});
            }
            const low = try p.expr(bp_between + 1);
            try p.expectKeyword("and");
            const high = try p.expr(bp_between + 1);
            return p.newExpr(operand.span.join(high.span), .{ .between = .{ .operand = operand, .low = low, .high = high, .negated = negated } });
        }
        const open = try p.expect(.lparen);
        if (p.peek().kind == .rparen) return p.fail(open.start, "IN needs at least one value in its list", .{});
        if (p.queryAhead(0)) {
            const sub = try p.parenthesizedQuery();
            return p.newExpr(.{ .start = operand.span.start, .end = sub.close.end }, .{ .in_subquery = .{ .operand = operand, .query = sub.query, .negated = negated } });
        }
        var items: std.ArrayList(*const ast.Expr) = .empty;
        while (true) {
            try items.append(p.arena, try p.expr(0));
            if (!p.eat(.comma)) break;
        }
        const close = try p.expect(.rparen);
        return p.newExpr(.{ .start = operand.span.start, .end = close.end }, .{ .in_list = .{ .operand = operand, .items = items.items, .negated = negated } });
    }

    fn prefix(p: *Parser) Error!*const ast.Expr {
        const token = p.peek();
        const span: ast.Span = .{ .start = token.start, .end = token.end };
        switch (token.kind) {
            .integer, .decimal, .float => {
                _ = p.advance();
                const digits = token.text(p.source);
                return p.newExpr(span, switch (token.kind) {
                    .integer => .{ .integer = digits },
                    .decimal => .{ .decimal = digits },
                    else => .{ .float = digits },
                });
            },
            .string => {
                _ = p.advance();
                return p.newExpr(span, .{ .string = try tokenizer.unquote(p.arena, token.text(p.source)) });
            },
            .parameter => {
                _ = p.advance();
                return p.newExpr(span, .{ .parameter = try p.parameter(token) });
            },
            .binary_string => {
                _ = p.advance();
                const text = token.text(p.source);
                const digits = text[2 .. text.len - 1];
                if (digits.len % 2 != 0) return p.fail(token.start, "binary string {s} needs two hexadecimal digits per byte", .{text});
                const bytes = try p.arena.alloc(u8, digits.len / 2);
                for (bytes, 0..) |*o, i| {
                    const hi = std.fmt.charToDigit(digits[2 * i], 16) catch return p.fail(token.start, "binary string {s} may hold only hexadecimal digits", .{text});
                    const lo = std.fmt.charToDigit(digits[2 * i + 1], 16) catch return p.fail(token.start, "binary string {s} may hold only hexadecimal digits", .{text});
                    o.* = hi << 4 | lo;
                }
                return p.newExpr(span, .{ .bytes = bytes });
            },
            .minus, .plus => {
                _ = p.advance();
                const operand = try p.expr(bp_unary);
                return p.newExpr(span.join(operand.span), .{ .unary = .{ .op = if (token.kind == .minus) .neg else .plus, .operand = operand } });
            },
            .lparen => {
                _ = p.advance();
                if (p.queryAhead(0)) {
                    const sub = try p.parenthesizedQuery();
                    return p.newExpr(.{ .start = token.start, .end = sub.close.end }, .{ .subquery = sub.query });
                }
                const inner = try p.expr(0);
                const close = try p.expect(.rparen);
                // The parenthesized expression's text includes the parentheses.
                const e = try p.arena.create(ast.Expr);
                e.* = .{ .span = .{ .start = token.start, .end = close.end }, .kind = inner.kind };
                return e;
            },
            .quoted_identifier => return p.columnOrCall(),
            .lbracket => return p.listLiteral(token),
            .lbrace => return p.structLiteral(token),
            .identifier => {
                const word = token.text(p.source);
                // `ARRAY[...]`; elsewhere `array` is a name (design D1 of
                // list-values).
                if (std.ascii.eqlIgnoreCase(word, "array") and p.peekAt(1).kind == .lbracket) {
                    _ = p.advance();
                    const list = try p.listLiteral(p.peek());
                    const e = try p.arena.create(ast.Expr);
                    e.* = .{ .span = .{ .start = token.start, .end = list.span.end }, .kind = list.kind };
                    return e;
                }
                if (std.ascii.eqlIgnoreCase(word, "null")) {
                    _ = p.advance();
                    return p.newExpr(span, .null);
                }
                if (std.ascii.eqlIgnoreCase(word, "true") or std.ascii.eqlIgnoreCase(word, "false")) {
                    _ = p.advance();
                    return p.newExpr(span, .{ .boolean = std.ascii.eqlIgnoreCase(word, "true") });
                }
                if (std.ascii.eqlIgnoreCase(word, "not")) {
                    _ = p.advance();
                    const operand = try p.expr(bp_not);
                    return p.newExpr(span.join(operand.span), .{ .unary = .{ .op = .not, .operand = operand } });
                }
                if (std.ascii.eqlIgnoreCase(word, "exists") and p.peekAt(1).kind == .lparen and p.queryAhead(2)) {
                    _ = p.advance();
                    _ = p.advance();
                    const sub = try p.parenthesizedQuery();
                    return p.newExpr(.{ .start = token.start, .end = sub.close.end }, .{ .exists = sub.query });
                }
                if (std.ascii.eqlIgnoreCase(word, "case")) return p.caseExpr();
                if (std.ascii.eqlIgnoreCase(word, "cast")) return p.castExpr();
                if (isOneOf(word, &.{ "date", "time", "timestamp", "timestamptz" }) and p.peekAt(1).kind == .string) return p.typedLiteral();
                if (isOneOf(word, &.{ "time", "timestamp" }) and p.isKeyword(p.peekAt(1), "with") and
                    p.isKeyword(p.peekAt(2), "time") and p.isKeyword(p.peekAt(3), "zone") and p.peekAt(4).kind == .string) return p.typedLiteral();
                if (std.ascii.eqlIgnoreCase(word, "interval") and p.intervalAhead()) return p.intervalLiteral();
                if (std.ascii.eqlIgnoreCase(word, "extract") and p.peekAt(1).kind == .lparen and
                    p.peekAt(2).kind == .identifier and p.isKeyword(p.peekAt(3), "from")) return p.extract();
                // `MAP {...}`; elsewhere `map` is a name (design D3 of
                // maps).
                if (std.ascii.eqlIgnoreCase(word, "map") and p.peekAt(1).kind == .lbrace) {
                    _ = p.advance();
                    return p.mapLiteral(token);
                }
                // `left(` and `right(` are calls; elsewhere join keywords.
                if (isOneOf(word, &.{ "left", "right" }) and p.peekAt(1).kind == .lparen) {
                    _ = p.advance();
                    return p.callAfterName(.{ .value = word, .quoted = false, .span = span });
                }
                return p.columnOrCall();
            },
            else => return p.unexpected(),
        }
    }

    /// `[e, ...]` at `[` (`open`): a call of `list_value` named by the
    /// bracket (design D1 of list-values).
    fn listLiteral(p: *Parser, open: Token) Error!*const ast.Expr {
        _ = try p.expect(.lbracket);
        var items: std.ArrayList(*const ast.Expr) = .empty;
        if (p.peek().kind != .rbracket) while (true) {
            try items.append(p.arena, try p.expr(0));
            if (!p.eat(.comma)) break;
        };
        const close = try p.expect(.rbracket);
        const call_name: ast.Name = .{ .value = "list_value", .quoted = false, .span = .{ .start = open.start, .end = open.end } };
        return p.newExpr(.{ .start = open.start, .end = close.end }, .{ .call = .{ .name = call_name, .args = items.items, .star = false } });
    }

    /// `{key: value, ...}` at `{` (`open`): a call of `struct_pack` with
    /// the keys as argument names (design D4 of structs); a key is a
    /// string, a name or a quoted name.
    fn structLiteral(p: *Parser, open: Token) Error!*const ast.Expr {
        _ = try p.expect(.lbrace);
        if (p.peek().kind == .rbrace) return p.fail(p.peek().start, "a struct needs at least one field", .{});
        var items: std.ArrayList(*const ast.Expr) = .empty;
        var names: std.ArrayList(ast.Name) = .empty;
        while (true) {
            const key = p.peek();
            const key_name: ast.Name = switch (key.kind) {
                .string => blk: {
                    _ = p.advance();
                    break :blk .{ .value = try tokenizer.unquote(p.arena, key.text(p.source)), .quoted = true, .span = .{ .start = key.start, .end = key.end } };
                },
                .identifier, .quoted_identifier => try p.name(),
                else => return p.unexpected(),
            };
            _ = try p.expect(.colon);
            try names.append(p.arena, key_name);
            try items.append(p.arena, try p.expr(0));
            if (!p.eat(.comma)) break;
        }
        const close = try p.expect(.rbrace);
        const call_name: ast.Name = .{ .value = "struct_pack", .quoted = false, .span = .{ .start = open.start, .end = open.end } };
        return p.newExpr(.{ .start = open.start, .end = close.end }, .{ .call = .{ .name = call_name, .args = items.items, .star = false, .arg_names = names.items } });
    }

    /// `MAP {key: value, ...}` after `MAP` (`word`): a call of `map` with a
    /// list of the keys and a list of the values, `map()` for `MAP {}`
    /// (design D3 of maps).
    fn mapLiteral(p: *Parser, word: Token) Error!*const ast.Expr {
        const open = try p.expect(.lbrace);
        const brace: ast.Span = .{ .start = open.start, .end = open.end };
        var keys: std.ArrayList(*const ast.Expr) = .empty;
        var vals: std.ArrayList(*const ast.Expr) = .empty;
        if (p.peek().kind != .rbrace) while (true) {
            try keys.append(p.arena, try p.expr(0));
            _ = try p.expect(.colon);
            try vals.append(p.arena, try p.expr(0));
            if (!p.eat(.comma)) break;
        };
        const close = try p.expect(.rbrace);
        const span: ast.Span = .{ .start = word.start, .end = close.end };
        const map_name: ast.Name = .{ .value = "map", .quoted = false, .span = .{ .start = word.start, .end = word.end } };
        if (keys.items.len == 0) return p.newExpr(span, .{ .call = .{ .name = map_name, .args = &.{}, .star = false } });
        const list_name: ast.Name = .{ .value = "list_value", .quoted = false, .span = brace };
        const args = try p.arena.alloc(*const ast.Expr, 2);
        args[0] = try p.newExpr(span, .{ .call = .{ .name = list_name, .args = keys.items, .star = false } });
        args[1] = try p.newExpr(span, .{ .call = .{ .name = list_name, .args = vals.items, .star = false } });
        return p.newExpr(span, .{ .call = .{ .name = map_name, .args = args, .star = false } });
    }

    /// `[i]` or `[a:b]` after `operand` (`[` consumed): a call of
    /// `list_extract(operand, i)` or `list_slice(operand, a, b)`, a missing
    /// bound written as `1` or `-1` (the first and last element; design D5
    /// of list-values).
    fn subscript(p: *Parser, operand: *const ast.Expr, open: Token) Error!*const ast.Expr {
        const bracket: ast.Span = .{ .start = open.start, .end = open.end };
        var first: ?*const ast.Expr = null;
        if (p.peek().kind != .colon) first = try p.expr(0);
        if (p.eat(.colon)) {
            const start = first orelse try p.newExpr(bracket, .{ .integer = "1" });
            const end = if (p.peek().kind == .rbracket)
                try p.newExpr(bracket, .{ .unary = .{ .op = .neg, .operand = try p.newExpr(bracket, .{ .integer = "1" }) } })
            else
                try p.expr(0);
            const close = try p.expect(.rbracket);
            const args = try p.arena.alloc(*const ast.Expr, 3);
            args[0] = operand;
            args[1] = start;
            args[2] = end;
            const call_name: ast.Name = .{ .value = "list_slice", .quoted = false, .span = bracket };
            return p.newExpr(.{ .start = operand.span.start, .end = close.end }, .{ .call = .{ .name = call_name, .args = args, .star = false } });
        }
        const close = try p.expect(.rbracket);
        const args = try p.arena.alloc(*const ast.Expr, 2);
        args[0] = operand;
        args[1] = first.?;
        const call_name: ast.Name = .{ .value = "list_extract", .quoted = false, .span = bracket };
        return p.newExpr(.{ .start = operand.span.start, .end = close.end }, .{ .call = .{ .name = call_name, .args = args, .star = false } });
    }

    /// `DATE '...'`, `TIME '...'`, `TIMESTAMP '...'`, `TIMESTAMPTZ '...'`
    /// or `TIMESTAMP WITH TIME ZONE '...'`, at the keyword: a cast of the
    /// string to the type (design D5 of dates-and-times).
    fn typedLiteral(p: *Parser) Error!*const ast.Expr {
        const keyword = p.advance();
        var type_words = try upper(p.arena, keyword.text(p.source));
        if (p.atKeyword("with")) {
            _ = p.advance();
            _ = p.advance();
            _ = p.advance();
            type_words = try std.mem.concat(p.arena, u8, &.{ type_words, " WITH TIME ZONE" });
        }
        const type_end = p.previousEnd();
        const string = p.advance();
        const operand = try p.newExpr(.{ .start = string.start, .end = string.end }, .{ .string = try tokenizer.unquote(p.arena, string.text(p.source)) });
        const type_name: ast.TypeName = .{
            .name = type_words,
            .params = &.{},
            .span = .{ .start = keyword.start, .end = type_end },
        };
        return p.newExpr(.{ .start = keyword.start, .end = string.end }, .{ .cast = .{ .operand = operand, .type_name = type_name } });
    }

    /// The units after `INTERVAL '<number>'` and `INTERVAL <expr>`.
    fn isIntervalUnit(p: *const Parser, token: Token) bool {
        if (token.kind != .identifier) return false;
        return isOneOf(token.text(p.source), &.{
            "year",        "years",        "quarter", "quarters", "month",       "months",
            "week",        "weeks",        "day",     "days",     "hour",        "hours",
            "minute",      "minutes",      "second",  "seconds",  "millisecond", "milliseconds",
            "microsecond", "microseconds",
        });
    }

    /// Whether `INTERVAL` at the current token starts an interval literal:
    /// a string, a number, `(`, or `-` and a number before a unit follow.
    /// Otherwise `interval` is a name.
    fn intervalAhead(p: *const Parser) bool {
        return switch (p.peekAt(1).kind) {
            .string, .integer, .decimal, .float, .lparen => true,
            .minus => switch (p.peekAt(2).kind) {
                .integer, .decimal, .float => p.isIntervalUnit(p.peekAt(3)),
                else => false,
            },
            else => false,
        };
    }

    /// An interval literal, at `INTERVAL` (design D5 of dates-and-times).
    /// After a string a unit is optional (another word is an alias, as in
    /// DuckDB); after a number or an expression it is required.
    fn intervalLiteral(p: *Parser) Error!*const ast.Expr {
        const keyword = p.advance();
        const quoted = p.peek().kind == .string;
        const operand = if (quoted) try p.prefix() else if (p.peek().kind == .lparen) try p.prefix() else try p.expr(bp_unary);
        var unit: ?ast.Name = null;
        const next = p.peek();
        if (p.isIntervalUnit(next)) {
            _ = p.advance();
            unit = .{ .value = next.text(p.source), .quoted = false, .span = .{ .start = next.start, .end = next.end } };
        } else if (!quoted) {
            const found = if (next.kind == .eof) "the end" else next.text(p.source);
            return p.fail(next.start, "INTERVAL {s} needs a unit such as DAY or HOUR, not {s}", .{ operand.span.text(p.source), found });
        }
        return p.newExpr(.{ .start = keyword.start, .end = p.previousEnd() }, .{ .interval = .{ .operand = operand, .unit = unit, .quoted = quoted } });
    }

    /// `EXTRACT(field FROM expr)`, at `EXTRACT`: a call of `date_part`
    /// with the field as a string (its span is the word).
    fn extract(p: *Parser) Error!*const ast.Expr {
        const keyword = p.advance();
        _ = p.advance(); // (
        const field = p.advance();
        _ = p.advance(); // FROM
        const operand = try p.expr(0);
        const close = try p.expect(.rparen);
        const field_expr = try p.newExpr(.{ .start = field.start, .end = field.end }, .{ .string = field.text(p.source) });
        const args = try p.arena.alloc(*const ast.Expr, 2);
        args[0] = field_expr;
        args[1] = operand;
        const call_name: ast.Name = .{ .value = "date_part", .quoted = false, .span = .{ .start = keyword.start, .end = keyword.end } };
        return p.newExpr(.{ .start = keyword.start, .end = close.end }, .{ .call = .{ .name = call_name, .args = args, .star = false } });
    }

    fn columnOrCall(p: *Parser) Error!*const ast.Expr {
        const first = try p.name();
        if (p.peek().kind == .lparen and !first.quoted) return p.callAfterName(first);
        return p.columnAfterName(first);
    }

    /// Whether `BOTH`, `LEADING` or `TRAILING` at the current token (in
    /// `trim(`) is the keyword rather than a column: something other than
    /// an operator, `,` or `)` follows it.
    fn trimSideAhead(p: *const Parser) bool {
        if (!p.atKeyword("both") and !p.atKeyword("leading") and !p.atKeyword("trailing")) return false;
        const next = p.peekAt(1);
        return switch (next.kind) {
            .string, .integer, .decimal, .float, .binary_string, .quoted_identifier, .lparen => true,
            .identifier => !isOneOf(next.text(p.source), &.{ "is", "and", "or", "not", "between", "in", "like", "ilike", "at", "escape" }),
            else => false,
        };
    }

    fn rewritten(p: *Parser, first: ast.Name, name_value: []const u8, args: []const *const ast.Expr) Error!*const ast.Expr {
        const close = try p.expect(.rparen);
        const call_name: ast.Name = .{ .value = name_value, .quoted = false, .span = first.span };
        return p.newExpr(.{ .start = first.span.start, .end = close.end }, .{ .call = .{ .name = call_name, .args = args, .star = false } });
    }

    /// `trim([BOTH | LEADING | TRAILING] [chars] FROM s)` after `trim(`
    /// (and `chars`, if already parsed): `btrim`, `ltrim` or `rtrim(s[,
    /// chars])`.
    fn trimForm(p: *Parser, first: ast.Name, parsed_chars: ?*const ast.Expr) Error!*const ast.Expr {
        var function: []const u8 = "btrim";
        var chars = parsed_chars;
        if (chars == null) {
            if (p.trimSideAhead()) {
                const side = p.advance();
                if (p.isKeyword(side, "leading")) function = "ltrim" else if (p.isKeyword(side, "trailing")) function = "rtrim";
            }
            if (!p.atKeyword("from")) chars = try p.expr(0);
        }
        try p.expectKeyword("from");
        const operand = try p.expr(0);
        const args = try p.arena.alloc(*const ast.Expr, if (chars == null) 1 else 2);
        args[0] = operand;
        if (chars) |c| args[1] = c;
        return p.rewritten(first, function, args);
    }

    /// `substring(s FROM a [FOR n])` or `substring(s FOR n [FROM a])` after
    /// `s`: `substring(s, a[, n])`; without `FROM`, `a` is a `1` that spans
    /// the word `FOR`.
    fn substringForm(p: *Parser, first: ast.Name, operand: *const ast.Expr) Error!*const ast.Expr {
        var start: ?*const ast.Expr = null;
        var length: ?*const ast.Expr = null;
        if (p.eatKeyword("from")) {
            start = try p.expr(0);
            if (p.eatKeyword("for")) length = try p.expr(0);
        } else {
            const for_token = p.advance();
            length = try p.expr(0);
            if (p.eatKeyword("from")) {
                start = try p.expr(0);
            } else {
                start = try p.newExpr(.{ .start = for_token.start, .end = for_token.end }, .{ .integer = "1" });
            }
        }
        const args = try p.arena.alloc(*const ast.Expr, if (length == null) 2 else 3);
        args[0] = operand;
        args[1] = start.?;
        if (length) |n| args[2] = n;
        return p.rewritten(first, "substring", args);
    }

    /// `overlay(s PLACING r FROM a [FOR n])` after `s`: `overlay(s, r, a[,
    /// n])`.
    fn overlayForm(p: *Parser, first: ast.Name, operand: *const ast.Expr) Error!*const ast.Expr {
        _ = p.advance(); // PLACING
        const replacement = try p.expr(0);
        try p.expectKeyword("from");
        const start = try p.expr(0);
        const length: ?*const ast.Expr = if (p.eatKeyword("for")) try p.expr(0) else null;
        const args = try p.arena.alloc(*const ast.Expr, if (length == null) 3 else 4);
        args[0] = operand;
        args[1] = replacement;
        args[2] = start;
        if (length) |n| args[3] = n;
        return p.rewritten(first, "overlay", args);
    }

    /// The call after its name, at `(`. The special forms of `substring`,
    /// `position`, `trim` and `overlay` are rewritten into ordinary calls
    /// (design D1 of like-and-string-functions).
    fn callAfterName(p: *Parser, first: ast.Name) Error!*const ast.Expr {
        {
            _ = p.advance();
            var args: std.ArrayList(*const ast.Expr) = .empty;
            var arg_names: std.ArrayList(ast.Name) = .empty;
            var star = false;
            var distinct = false;
            var all = false;
            const quantifier = p.peek();
            if (p.eatKeyword("distinct")) {
                distinct = true;
            } else if (p.eatKeyword("all")) all = true;
            if ((distinct or all) and p.peek().kind == .star) {
                return p.fail(p.peek().start, "{s} * is not valid in a function call; write {s}(*)", .{ try upper(p.arena, quantifier.text(p.source)), first.value });
            }
            if ((distinct or all) and p.peek().kind == .rparen) return p.unexpected();
            var nulls: ast.Nulls = .default;
            // The first argument when a special form was looked for.
            var first_arg: ?*const ast.Expr = null;
            if (!distinct and !all and p.peek().kind != .star and p.peek().kind != .rparen) {
                const word = first.value;
                if (std.ascii.eqlIgnoreCase(word, "trim")) {
                    if (p.trimSideAhead() or p.atKeyword("from")) return p.trimForm(first, null);
                    const arg = try p.expr(0);
                    if (p.atKeyword("from")) return p.trimForm(first, arg);
                    first_arg = arg;
                } else if (std.ascii.eqlIgnoreCase(word, "substring")) {
                    const arg = try p.expr(0);
                    if (p.atKeyword("from") or p.atKeyword("for")) return p.substringForm(first, arg);
                    first_arg = arg;
                } else if (std.ascii.eqlIgnoreCase(word, "overlay")) {
                    const arg = try p.expr(0);
                    if (p.atKeyword("placing")) return p.overlayForm(first, arg);
                    first_arg = arg;
                } else if (std.ascii.eqlIgnoreCase(word, "position")) {
                    // Above `IN`'s power, so `IN` ends the needle.
                    const arg = try p.expr(bp_between + 1);
                    if (p.eatKeyword("in")) {
                        const haystack = try p.expr(0);
                        const args2 = try p.arena.alloc(*const ast.Expr, 2);
                        args2[0] = haystack;
                        args2[1] = arg;
                        return p.rewritten(first, "strpos", args2);
                    }
                    first_arg = try p.exprFrom(arg, 0);
                }
            }
            if (p.peek().kind == .star and p.peekAt(1).kind == .rparen) {
                _ = p.advance();
                star = true;
            } else if (first_arg != null or p.peek().kind != .rparen) {
                while (true) {
                    // `name := value` (design D4 of structs): every
                    // argument named, or none.
                    if (first_arg == null and (p.peek().kind == .identifier or p.peek().kind == .quoted_identifier) and p.peekAt(1).kind == .colon_equals) {
                        if (args.items.len != arg_names.items.len) return p.fail(p.peek().start, "either every argument of {s} is named or none", .{first.value});
                        try arg_names.append(p.arena, try p.name());
                        _ = p.advance();
                    } else if (arg_names.items.len > 0) return p.fail(p.peek().start, "either every argument of {s} is named or none", .{first.value});
                    const arg = if (first_arg) |a| a else try p.expr(0);
                    first_arg = null;
                    try args.append(p.arena, arg);
                    // IGNORE NULLS / RESPECT NULLS after the last argument.
                    if (p.nullsClause()) |n| {
                        nulls = n;
                        break;
                    }
                    if (!p.eat(.comma)) break;
                }
            }
            // ORDER BY after the last argument (design D5 of ordered-aggregates).
            var order_by: []const ast.OrderItem = &.{};
            if (args.items.len > 0 and nulls == .default and p.atKeyword("order")) order_by = try p.orderByList();
            const close = try p.expect(.rparen);
            var end = close.end;
            const after = p.peek();
            if (p.nullsClause()) |n| {
                if (nulls != .default) return p.fail(after.start, "IGNORE NULLS or RESPECT NULLS is given twice", .{});
                nulls = n;
                end = p.previousEnd();
            }
            var within_group: []const ast.OrderItem = &.{};
            if (p.atKeyword("within") and p.isKeyword(p.peekAt(1), "group") and p.peekAt(2).kind == .lparen) {
                _ = p.advance();
                _ = p.advance();
                _ = p.advance();
                if (!p.atKeyword("order")) return p.unexpected();
                within_group = try p.orderByList();
                end = (try p.expect(.rparen)).end;
            }
            var filter: ?*const ast.Expr = null;
            if (p.atKeyword("filter") and p.peekAt(1).kind == .lparen) {
                _ = p.advance();
                _ = p.advance();
                try p.expectKeyword("where");
                filter = try p.expr(0);
                end = (try p.expect(.rparen)).end;
            }
            var window: ?*const ast.Over = null;
            if (p.atKeyword("over")) {
                const w = try p.over();
                end = w.span.end;
                window = w;
            }
            return p.newExpr(.{ .start = first.span.start, .end = end }, .{ .call = .{ .name = first, .args = args.items, .star = star, .distinct = distinct, .all = all, .over = window, .nulls = nulls, .filter = filter, .order_by = order_by, .within_group = within_group, .arg_names = arg_names.items } });
        }
    }

    /// A column reference after its first name: `name`, `t.name`,
    /// `s.t.name` or `c.s.t.name` (design D2 of schemas-and-views).
    fn columnAfterName(p: *Parser, first: ast.Name) Error!*const ast.Expr {
        var parts: [4]ast.Name = undefined;
        parts[0] = first;
        var n: usize = 1;
        // Parts after the fourth are struct fields, read by `expr` as
        // `.name` after the reference (design D4 of structs).
        while (n < 4 and p.peek().kind == .dot and p.peekAt(1).kind != .star) {
            _ = p.advance();
            parts[n] = try p.fieldName();
            n += 1;
        }
        const span = first.span.join(parts[n - 1].span);
        return p.newExpr(span, .{ .column = switch (n) {
            1 => .{ .qualifier = null, .name = parts[0] },
            2 => .{ .qualifier = parts[0], .name = parts[1] },
            3 => .{ .schema = parts[0], .qualifier = parts[1], .name = parts[2] },
            else => .{ .catalog = parts[0], .schema = parts[1], .qualifier = parts[2], .name = parts[3] },
        } });
    }

    /// `IGNORE NULLS` or `RESPECT NULLS` at the current token, consumed;
    /// null (nothing consumed) unless `NULLS` follows the first word, so
    /// `lag(x) ignore` keeps `ignore` as an alias.
    fn nullsClause(p: *Parser) ?ast.Nulls {
        if (!p.isKeyword(p.peekAt(1), "nulls")) return null;
        const n: ast.Nulls = if (p.atKeyword("ignore")) .ignore else if (p.atKeyword("respect")) .respect else return null;
        _ = p.advance();
        _ = p.advance();
        return n;
    }

    /// `OVER name` or `OVER (window)`, at `OVER` (design D1 of
    /// window-frames).
    fn over(p: *Parser) Error!*const ast.Over {
        const start = p.advance().start;
        if (p.peek().kind == .identifier or p.peek().kind == .quoted_identifier) {
            const n = try p.name();
            const w = try p.arena.create(ast.Over);
            w.* = .{ .base = n, .named_only = true, .span = .{ .start = start, .end = n.span.end } };
            return w;
        }
        _ = try p.expect(.lparen);
        return p.windowSpec(start);
    }

    /// `[name] [PARTITION BY expr, ...] [ORDER BY item, ...] [frame] )`,
    /// after the `(`; the span starts at `start`.
    fn windowSpec(p: *Parser, start: u32) Error!*const ast.Over {
        const w = try p.arena.create(ast.Over);
        w.* = .{ .span = undefined };
        const first = p.peek();
        if (first.kind == .quoted_identifier or (first.kind == .identifier and
            !isOneOf(first.text(p.source), &.{ "partition", "order", "rows", "range", "groups" })))
        {
            w.base = try p.name();
        }
        var partition: std.ArrayList(*const ast.Expr) = .empty;
        var order: std.ArrayList(ast.OrderItem) = .empty;
        if (p.atKeyword("partition")) {
            _ = p.advance();
            try p.expectKeyword("by");
            while (true) {
                try partition.append(p.arena, try p.expr(0));
                if (!p.eat(.comma)) break;
            }
        }
        if (p.atKeyword("order")) {
            _ = p.advance();
            try p.expectKeyword("by");
            while (true) {
                try order.append(p.arena, try p.orderItem());
                if (!p.eat(.comma)) break;
            }
        }
        if (p.atKeyword("rows") or p.atKeyword("range") or p.atKeyword("groups")) w.frame = try p.frame();
        const close = try p.expect(.rparen);
        w.partition = partition.items;
        w.order = order.items;
        w.span = .{ .start = start, .end = close.end };
        return w;
    }

    /// `{ROWS | RANGE | GROUPS} {start | BETWEEN start AND end}
    /// [EXCLUDE ...]`, at the first word; checks the order of the bounds.
    fn frame(p: *Parser) Error!ast.Frame {
        const first = p.advance();
        const units: ast.FrameUnits = if (p.isKeyword(first, "rows")) .rows else if (p.isKeyword(first, "range")) .range else .groups;
        var start: ast.Bound = undefined;
        var end: ast.Bound = undefined;
        if (p.eatKeyword("between")) {
            // The offset stops before AND, which separates the bounds.
            start = try p.frameBound(bp_and + 1);
            try p.expectKeyword("and");
            end = try p.frameBound(0);
        } else {
            start = try p.frameBound(0);
            end = .{ .kind = .current_row, .span = start.span };
        }
        if (start.kind == .unbounded_following) return p.fail(start.span.start, "frame start cannot be UNBOUNDED FOLLOWING", .{});
        if (end.kind == .unbounded_preceding) return p.fail(end.span.start, "frame end cannot be UNBOUNDED PRECEDING", .{});
        if (start.kind == .current_row and end.kind == .preceding) {
            return p.fail(end.span.start, "frame starting from current row cannot have preceding rows", .{});
        }
        if (start.kind == .following and end.kind == .current_row) {
            return p.fail(first.start, "frame starting from following row cannot end with current row", .{});
        }
        if (start.kind == .following and end.kind == .preceding) {
            return p.fail(end.span.start, "frame starting from following row cannot have preceding rows", .{});
        }
        var exclude: ast.FrameExclude = .no_others;
        if (p.eatKeyword("exclude")) {
            if (p.eatKeyword("current")) {
                try p.expectKeyword("row");
                exclude = .current_row;
            } else if (p.eatKeyword("group")) {
                exclude = .group;
            } else if (p.eatKeyword("ties")) {
                exclude = .ties;
            } else if (p.eatKeyword("no")) {
                try p.expectKeyword("others");
            } else return p.unexpected();
        }
        return .{ .units = units, .start = start, .end = end, .exclude = exclude, .span = .{ .start = first.start, .end = p.previousEnd() } };
    }

    /// `UNBOUNDED PRECEDING|FOLLOWING`, `CURRENT ROW` or `offset
    /// PRECEDING|FOLLOWING`, the offset parsed at `min_bp`.
    fn frameBound(p: *Parser, min_bp: u8) Error!ast.Bound {
        const first = p.peek();
        const second = p.peekAt(1);
        if (p.isKeyword(first, "unbounded") and (p.isKeyword(second, "preceding") or p.isKeyword(second, "following"))) {
            _ = p.advance();
            _ = p.advance();
            return .{ .kind = if (p.isKeyword(second, "preceding")) .unbounded_preceding else .unbounded_following, .span = .{ .start = first.start, .end = second.end } };
        }
        if (p.isKeyword(first, "current") and p.isKeyword(second, "row")) {
            _ = p.advance();
            _ = p.advance();
            return .{ .kind = .current_row, .span = .{ .start = first.start, .end = second.end } };
        }
        const offset = try p.expr(min_bp);
        const word = p.peek();
        const kind: ast.BoundKind = if (p.isKeyword(word, "preceding")) .preceding else if (p.isKeyword(word, "following")) .following else return p.unexpected();
        _ = p.advance();
        return .{ .kind = kind, .offset = offset, .span = .{ .start = first.start, .end = word.end } };
    }

    fn caseExpr(p: *Parser) Error!*const ast.Expr {
        const start = p.advance().start;
        var operand: ?*const ast.Expr = null;
        if (!p.atKeyword("when")) operand = try p.expr(0);
        var whens: std.ArrayList(ast.When) = .empty;
        while (p.eatKeyword("when")) {
            const condition = try p.expr(0);
            try p.expectKeyword("then");
            try whens.append(p.arena, .{ .condition = condition, .result = try p.expr(0) });
        }
        if (whens.items.len == 0) return p.unexpected();
        var else_result: ?*const ast.Expr = null;
        if (p.eatKeyword("else")) else_result = try p.expr(0);
        const end_token = p.peek();
        try p.expectKeyword("end");
        return p.newExpr(.{ .start = start, .end = end_token.end }, .{ .case = .{ .operand = operand, .whens = whens.items, .else_result = else_result } });
    }

    fn castExpr(p: *Parser) Error!*const ast.Expr {
        const start = p.advance().start;
        _ = try p.expect(.lparen);
        const operand = try p.expr(0);
        try p.expectKeyword("as");
        const type_name = try p.typeName();
        const close = try p.expect(.rparen);
        return p.newExpr(.{ .start = start, .end = close.end }, .{ .cast = .{ .operand = operand, .type_name = type_name } });
    }

    fn typeName(p: *Parser) Error!ast.TypeName {
        const first = p.peek();
        if (first.kind != .identifier) return p.unexpected();
        _ = p.advance();
        var words: std.ArrayList(u8) = .empty;
        try words.appendSlice(p.arena, first.text(p.source));
        // Names of several words: DOUBLE PRECISION, TIME[STAMP] WITH[OUT]
        // TIME ZONE.
        if (std.ascii.eqlIgnoreCase(first.text(p.source), "double") and p.atKeyword("precision")) {
            _ = p.advance();
            try words.appendSlice(p.arena, " PRECISION");
        }
        if (isOneOf(first.text(p.source), &.{ "time", "timestamp" }) and (p.atKeyword("with") or p.atKeyword("without")) and
            p.isKeyword(p.peekAt(1), "time") and p.isKeyword(p.peekAt(2), "zone"))
        {
            const with = p.advance();
            _ = p.advance();
            _ = p.advance();
            try words.appendSlice(p.arena, if (p.isKeyword(with, "with")) " WITH TIME ZONE" else " WITHOUT TIME ZONE");
        }
        for (words.items) |*c| c.* = std.ascii.toUpper(c.*);
        var params: std.ArrayList(u32) = .empty;
        var fields: std.ArrayList(ast.TypeField) = .empty;
        var map_types: ?*const [2]ast.TypeName = null;
        if (std.mem.eql(u8, words.items, "MAP") and p.peek().kind == .lparen) {
            // `MAP(key type, value type)` (design D1 of maps).
            _ = p.advance();
            const kv = try p.arena.create([2]ast.TypeName);
            kv[0] = try p.typeName();
            _ = try p.expect(.comma);
            kv[1] = try p.typeName();
            _ = try p.expect(.rparen);
            map_types = kv;
        } else if (std.mem.eql(u8, words.items, "STRUCT") and p.peek().kind == .lparen) {
            // `STRUCT(name type, ...)` (design D4 of structs).
            _ = p.advance();
            while (true) {
                const field_name = try p.fieldName();
                try fields.append(p.arena, .{ .name = field_name, .type = try p.typeName() });
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
        } else if (p.eat(.lparen)) {
            while (true) {
                const number = try p.expect(.integer);
                const value = std.fmt.parseInt(u32, number.text(p.source), 10) catch
                    return p.fail(number.start, "type parameter {s} is too large", .{number.text(p.source)});
                try params.append(p.arena, value);
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.rparen);
            // TIMESTAMP(3) WITH TIME ZONE: the precision before the words.
            if (isOneOf(first.text(p.source), &.{ "time", "timestamp" }) and words.items.len == first.text(p.source).len and
                (p.atKeyword("with") or p.atKeyword("without")) and p.isKeyword(p.peekAt(1), "time") and p.isKeyword(p.peekAt(2), "zone"))
            {
                const with = p.advance();
                _ = p.advance();
                _ = p.advance();
                try words.appendSlice(p.arena, if (p.isKeyword(with, "with")) " WITH TIME ZONE" else " WITHOUT TIME ZONE");
            }
        }
        // `[]` after the name: a list type (design D3 of list-values);
        // `[n]` an array type (design D2 of fixed-size-arrays).
        var suffixes: std.ArrayList(?u32) = .empty;
        while (p.peek().kind == .lbracket) {
            const size: ?u32 = if (p.peekAt(1).kind == .rbracket)
                null
            else if (p.peekAt(1).kind == .integer and p.peekAt(2).kind == .rbracket) blk: {
                const number = p.peekAt(1);
                break :blk std.fmt.parseInt(u32, number.text(p.source), 10) catch
                    return p.fail(number.start, "array size {s} is too large", .{number.text(p.source)});
            } else break;
            if (suffixes.items.len == std.math.maxInt(u8)) return p.fail(p.peek().start, "list types may be nested at most {d} levels deep", .{std.math.maxInt(u8)});
            p.i += if (size == null) 2 else 3;
            try suffixes.append(p.arena, size);
        }
        return .{ .name = words.items, .params = params.items, .span = .{ .start = first.start, .end = p.previousEnd() }, .suffixes = suffixes.items, .fields = fields.items, .map_types = map_types };
    }
};

fn upper(arena: std.mem.Allocator, word: []const u8) error{OutOfMemory}![]const u8 {
    const out = try arena.alloc(u8, word.len);
    for (word, out) |c, *o| o.* = std.ascii.toUpper(c);
    return out;
}

const testing = std.testing;

/// Renders an expression as a fully parenthesized string, to test structure.
fn render(w: *std.Io.Writer, source: []const u8, e: *const ast.Expr) std.Io.Writer.Error!void {
    switch (e.kind) {
        .integer, .decimal, .float => |digits| try w.writeAll(digits),
        .string => |s| try w.print("'{s}'", .{s}),
        .bytes => |s| try w.print("X'{x}'", .{s}),
        .boolean => |b| try w.writeAll(if (b) "TRUE" else "FALSE"),
        .null => try w.writeAll("NULL"),
        .parameter => |n| try w.print("${d}", .{n}),
        .column => |c| {
            if (c.catalog) |q| try w.print("{s}.", .{q.value});
            if (c.schema) |q| try w.print("{s}.", .{q.value});
            if (c.qualifier) |q| try w.print("{s}.", .{q.value});
            try w.writeAll(c.name.value);
        },
        .unary => |u| {
            try w.print("({s} ", .{@tagName(u.op)});
            try render(w, source, u.operand);
            try w.writeByte(')');
        },
        .binary => |b| {
            try w.writeByte('(');
            try render(w, source, b.left);
            try w.print(" {s} ", .{b.op.symbol()});
            try render(w, source, b.right);
            try w.writeByte(')');
        },
        .is_null => |n| {
            try w.writeByte('(');
            try render(w, source, n.operand);
            try w.print(" IS {s}{s})", .{ if (n.negated) "NOT " else "", n.@"test".word() });
        },
        .case => |c| {
            try w.writeAll("(CASE");
            if (c.operand) |o| {
                try w.writeByte(' ');
                try render(w, source, o);
            }
            for (c.whens) |wh| {
                try w.writeAll(" WHEN ");
                try render(w, source, wh.condition);
                try w.writeAll(" THEN ");
                try render(w, source, wh.result);
            }
            if (c.else_result) |e2| {
                try w.writeAll(" ELSE ");
                try render(w, source, e2);
            }
            try w.writeAll(" END)");
        },
        .cast => |c| {
            try w.writeAll("CAST(");
            try render(w, source, c.operand);
            try w.print(" AS {s}", .{c.type_name.name});
            for (c.type_name.params, 0..) |param, i| try w.print("{s}{d}", .{ if (i == 0) "(" else ",", param });
            if (c.type_name.params.len > 0) try w.writeByte(')');
            for (c.type_name.suffixes) |size| if (size) |n| try w.print("[{d}]", .{n}) else try w.writeAll("[]");
            try w.writeByte(')');
        },
        .at_time_zone => |a| {
            try w.writeByte('(');
            try render(w, source, a.operand);
            if (a.zone) |z| {
                try w.writeAll(" AT TIME ZONE ");
                try render(w, source, z);
            } else try w.writeAll(" AT LOCAL");
            try w.writeByte(')');
        },
        .field => |f| {
            try render(w, source, f.operand);
            try w.print(".{s}", .{f.name.value});
        },
        .call => |c| {
            try w.print("{s}(", .{c.name.value});
            if (c.distinct) try w.writeAll("DISTINCT ");
            if (c.all) try w.writeAll("ALL ");
            if (c.star) try w.writeByte('*');
            for (c.args, 0..) |arg, i| {
                if (i > 0) try w.writeAll(", ");
                if (c.arg_names.len > 0) try w.print("{s} := ", .{c.arg_names[i].value});
                try render(w, source, arg);
            }
            try w.writeByte(')');
            switch (c.nulls) {
                .default => {},
                .ignore => try w.writeAll(" IGNORE NULLS"),
                .respect => try w.writeAll(" RESPECT NULLS"),
            }
            if (c.filter) |f| {
                try w.writeAll(" FILTER (WHERE ");
                try render(w, source, f);
                try w.writeByte(')');
            }
            if (c.over) |o| {
                try w.writeAll(" OVER ");
                try renderOver(w, source, o);
            }
        },
        .between => |b| {
            try w.writeByte('(');
            try render(w, source, b.operand);
            try w.writeAll(if (b.negated) " NOT BETWEEN " else " BETWEEN ");
            try render(w, source, b.low);
            try w.writeAll(" AND ");
            try render(w, source, b.high);
            try w.writeByte(')');
        },
        .like => |l| {
            try w.writeByte('(');
            try render(w, source, l.operand);
            if (l.kind == .regex or l.kind == .iregex) {
                try w.writeAll(if (l.negated) " !" else " ");
            } else try w.writeAll(if (l.negated) " NOT " else " ");
            try w.writeAll(l.kind.word());
            try w.writeByte(' ');
            try render(w, source, l.pattern);
            if (l.escape) |escape| {
                try w.writeAll(" ESCAPE ");
                try render(w, source, escape);
            }
            try w.writeByte(')');
        },
        .in_list => |l| {
            try w.writeByte('(');
            try render(w, source, l.operand);
            try w.writeAll(if (l.negated) " NOT IN [" else " IN [");
            for (l.items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try render(w, source, item);
            }
            try w.writeAll("])");
        },
        .interval => |i| {
            try w.writeAll("INTERVAL(");
            try render(w, source, i.operand);
            if (i.unit) |u| try w.print(" {s}", .{u.value});
            try w.writeByte(')');
        },
        .subquery => try w.writeAll("(subquery)"),
        .exists => try w.writeAll("EXISTS(subquery)"),
        .in_subquery => |x| {
            try w.writeByte('(');
            try render(w, source, x.operand);
            try w.writeAll(if (x.negated) " NOT IN subquery)" else " IN subquery)");
        },
        .quantified => |x| {
            try w.writeByte('(');
            try render(w, source, x.operand);
            try w.print(" {s} {s} subquery)", .{ x.op.symbol(), if (x.all) "ALL" else "ANY" });
        },
    }
}

fn renderOver(w: *std.Io.Writer, source: []const u8, o: *const ast.Over) std.Io.Writer.Error!void {
    if (o.named_only) return w.writeAll(o.base.?.value);
    try w.writeByte('(');
    var sep: []const u8 = "";
    if (o.base) |b| {
        try w.writeAll(b.value);
        sep = " ";
    }
    if (o.partition.len > 0) {
        try w.print("{s}PARTITION BY ", .{sep});
        sep = " ";
    }
    for (o.partition, 0..) |part, i| {
        if (i > 0) try w.writeAll(", ");
        try render(w, source, part);
    }
    if (o.order.len > 0) {
        try w.print("{s}ORDER BY ", .{sep});
        sep = " ";
    }
    for (o.order, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try render(w, source, item.expr);
        if (item.descending) try w.writeAll(" DESC");
        if (item.nulls_first) |f| try w.writeAll(if (f) " NULLS FIRST" else " NULLS LAST");
    }
    if (o.frame) |f| {
        try w.print("{s}{s} BETWEEN ", .{ sep, switch (f.units) {
            .rows => "ROWS",
            .range => "RANGE",
            .groups => "GROUPS",
        } });
        try renderBound(w, source, f.start);
        try w.writeAll(" AND ");
        try renderBound(w, source, f.end);
        switch (f.exclude) {
            .no_others => {},
            .current_row => try w.writeAll(" EXCLUDE CURRENT ROW"),
            .group => try w.writeAll(" EXCLUDE GROUP"),
            .ties => try w.writeAll(" EXCLUDE TIES"),
        }
    }
    try w.writeByte(')');
}

fn renderBound(w: *std.Io.Writer, source: []const u8, b: ast.Bound) std.Io.Writer.Error!void {
    switch (b.kind) {
        .unbounded_preceding => try w.writeAll("UNBOUNDED PRECEDING"),
        .unbounded_following => try w.writeAll("UNBOUNDED FOLLOWING"),
        .current_row => try w.writeAll("CURRENT ROW"),
        .preceding, .following => {
            try render(w, source, b.offset.?);
            try w.writeAll(if (b.kind == .preceding) " PRECEDING" else " FOLLOWING");
        },
    }
}

fn parseTestQuery(arena: std.mem.Allocator, source: []const u8) !ast.Query {
    var failure: Failure = .{};
    const statement = parse(arena, source, &failure) catch |err| {
        std.debug.print("parse failed: {s}\n", .{failure.message});
        return err;
    };
    return statement.query;
}

fn parseSelect(arena: std.mem.Allocator, source: []const u8) !ast.Select {
    var failure: Failure = .{};
    const statement = parse(arena, source, &failure) catch |err| {
        std.debug.print("parse failed: {s}\n", .{failure.message});
        return err;
    };
    return statement.query.body.select;
}

fn expectExpr(sql_expr: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try std.fmt.allocPrint(arena, "SELECT {s}", .{sql_expr});
    const s = try parseSelect(arena, source);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, source, s.items[0].expr.expr);
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectSyntaxError(source: []const u8, message: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var failure: Failure = .{};
    try testing.expectError(error.SyntaxError, parse(arena_state.allocator(), source, &failure));
    try testing.expectEqualStrings(message, failure.message);
}

test "parameters: numbering, forms and where they are allowed (design D1, D2 of statement-parameters)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};

    const pr = (try parse(arena, "PREPARE q (INTEGER) AS SELECT ? + 1, ? FROM t WHERE a = ?", &failure)).prepare;
    try testing.expectEqualStrings("q", pr.name.value);
    try testing.expectEqual(1, pr.types.len);
    try testing.expectEqual(3, pr.parameters);
    const items = pr.statement.query.body.select.items;
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, "", items[0].expr.expr);
    try render(&w, "", items[1].expr.expr);
    try testing.expectEqualStrings("($1 + 1)$2", w.buffered());

    // The kept text is the statement after AS; more types than numbers.
    const source = "PREPARE r(INT, INT, INT) AS SELECT $2";
    const r = (try parse(arena, source, &failure)).prepare;
    try testing.expectEqualStrings("SELECT $2", source[r.statement_span.start..r.statement_span.end]);
    try testing.expectEqual(3, r.parameters);

    const pp = try parsePrepared(arena, "UPDATE t SET a = $3 WHERE b = $1", &failure);
    try testing.expectEqual(3, pp.parameters);
    try testing.expect(pp.statement == .update);
    try testing.expectEqual(0, (try parsePrepared(arena, "CREATE TABLE t (a INTEGER)", &failure)).parameters);

    const e = (try parse(arena, "EXECUTE q(1, 'a' || 'b')", &failure)).execute;
    try testing.expectEqual(2, e.values.len);
    try testing.expectEqual(0, (try parse(arena, "EXECUTE q", &failure)).execute.values.len);
    try testing.expectEqual(0, (try parse(arena, "execute q()", &failure)).execute.values.len);
    try testing.expect((try parse(arena, "DEALLOCATE PREPARE ALL", &failure)).deallocate.name == null);
    try testing.expectEqualStrings("q", (try parse(arena, "deallocate q", &failure)).deallocate.name.?.value);

    try expectSyntaxError("PREPARE q AS SELECT ? + $1", "cannot mix ? and $n parameters in one statement");
    try expectSyntaxError("PREPARE q AS SELECT $1, ?", "cannot mix ? and $n parameters in one statement");
    try expectSyntaxError("PREPARE q AS SELECT $0", "parameter $0 is out of range: parameters are numbered from $1 to $65535");
    try expectSyntaxError("PREPARE q AS SELECT $99999999999", "parameter $99999999999 is out of range: parameters are numbered from $1 to $65535");
    try expectSyntaxError("SELECT 1 + ?", "parameters ($1, ?) are allowed only in a prepared statement");
    try expectSyntaxError("EXECUTE q($1)", "parameters ($1, ?) are allowed only in a prepared statement");
    try expectSyntaxError("PREPARE q AS SET threads = $1", "parameters are allowed only in queries, INSERT, UPDATE, DELETE and MERGE");
    try expectSyntaxError("PREPARE q AS PREPARE r AS SELECT 1", "PREPARE cannot be prepared");
    try expectSyntaxError("PREPARE q AS execute r", "EXECUTE cannot be prepared");
    try testing.expectError(error.SyntaxError, parsePrepared(arena, "SELECT $1 FROM t; SELECT 2", &failure));
    try testing.expectError(error.SyntaxError, parsePrepared(arena, "DEALLOCATE ALL", &failure));

    // Where the first parameter is.
    try testing.expectError(error.SyntaxError, parse(arena, "SELECT a, $2", &failure));
    try testing.expectEqual(10, failure.position);
    try testing.expect(failure.hint != null);
}

test "COPY: tables, queries, targets and options (design D1 of copy-to)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = (try parseStatement(arena, "COPY s.t TO 'o''ut.parquet'")).copy;
    try testing.expectEqualStrings("o'ut.parquet", t.path);
    try testing.expectEqual(0, t.options.len);
    const from = t.query.body.select.from[0].table.kind.table;
    try testing.expectEqualStrings("s", from.schema.?.value);
    try testing.expectEqualStrings("t", from.name.value);
    try testing.expect(t.query.body.select.items[0] == .star);

    const q = (try parseStatement(arena, "copy (SELECT 1 AS a UNION ALL SELECT 2) to 'x' with (Format 'JSON', OVERWRITE, header FALSE, delimiter ';', n 1.5)")).copy;
    try testing.expect(q.query.body == .set_operation);
    try testing.expectEqual(5, q.options.len);
    try testing.expectEqualStrings("Format", q.options[0].name.value);
    try testing.expectEqualStrings("JSON", q.options[0].value.?.text);
    try testing.expect(q.options[0].value.?.kind == .string);
    try testing.expectEqual(null, q.options[1].value);
    try testing.expect(q.options[2].value.?.kind == .word);
    try testing.expectEqualStrings(";", q.options[3].value.?.text);
    try testing.expect(q.options[4].value.?.kind == .number);
    const w = (try parseStatement(arena, "COPY t TO 'x' (FORMAT parquet)")).copy;
    try testing.expectEqual(1, w.options.len);
    // `copy` and `to` stay names elsewhere.
    _ = (try parseStatement(arena, "SELECT copy, to FROM copy")).query;

    try expectSyntaxError("COPY t FROM 'x.csv'", "COPY ... FROM is not supported: COPY writes files");
    try expectSyntaxError("COPY t TO x", "COPY ... TO takes the target file's path in single quotes, e.g. TO 'out.parquet'");
    try expectSyntaxError("COPY t TO", "COPY ... TO takes the target file's path in single quotes, e.g. TO 'out.parquet'");
    try expectSyntaxError("COPY (SELECT 1) TO 'l.csv' STORED AS CSV", "syntax error at or near \"STORED\"");
    try expectSyntaxError("COPY (SELECT 1) TO 'l.csv' PARTITIONED BY (a)", "syntax error at or near \"PARTITIONED\"");
    try expectSyntaxError("COPY (SELECT 1) TO 'l.csv' OPTIONS ('a' 'b')", "syntax error at or near \"OPTIONS\"");
    try expectSyntaxError("COPY (SELECT 1) TO 'l.csv' (FORMAT csv", "syntax error at end of input");
    try expectSyntaxError("COPY (SELECT 1) TO 'l.csv' WITH", "syntax error at or near \"WITH\"");
    try expectSyntaxError("COPY (SELECT 1) TO 'l.csv' ()", "syntax error at or near \")\"");
}

test "precedence" {
    try expectExpr("1 + 2 * 3", "(1 + (2 * 3))");
    try expectExpr("-2 * 3", "((neg 2) * 3)");
    try expectExpr("'x' || 1 + 2", "('x' || (1 + 2))");
    try expectExpr("NOT 1 = 2 AND 2 = 2", "((not (1 = 2)) AND (2 = 2))");
    try expectExpr("a OR b AND c", "(a OR (b AND c))");
    try expectExpr("1 - 2 - 3", "((1 - 2) - 3)");
    try expectExpr("7 // 2 % 3", "((7 // 2) % 3)");
    try expectExpr("x = 1 IS NULL", "((x = 1) IS NULL)");
    try expectExpr("x IS NOT NULL OR y", "((x IS NOT NULL) OR y)");
    try expectExpr("-x::INT", "(neg CAST(x AS INT))");
    try expectExpr("1 <> 2 AND 3 != 4", "((1 <> 2) AND (3 <> 4))");
    try expectExpr("(1 + 2) * 3", "((1 + 2) * 3)");
}

test "boolean tests: IS [NOT] TRUE/FALSE/UNKNOWN (design D1 of boolean-tests)" {
    try expectExpr("x IS TRUE", "(x IS TRUE)");
    try expectExpr("x IS NOT TRUE", "(x IS NOT TRUE)");
    try expectExpr("x is false", "(x IS FALSE)");
    try expectExpr("x IS NOT FALSE", "(x IS NOT FALSE)");
    try expectExpr("x IS Unknown", "(x IS UNKNOWN)");
    try expectExpr("x IS NOT UNKNOWN", "(x IS NOT UNKNOWN)");
    // Looser than comparisons, tighter than NOT; chained left to right.
    try expectExpr("a = b IS TRUE", "((a = b) IS TRUE)");
    try expectExpr("NOT x IS FALSE", "(not (x IS FALSE))");
    try expectExpr("x IS NULL IS FALSE", "((x IS NULL) IS FALSE)");
    // `unknown` stays a name elsewhere.
    try expectExpr("unknown IS UNKNOWN", "(unknown IS UNKNOWN)");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT b IS NOT TRUE, b IS unknown  , 1";
    const s = try parseSelect(arena_state.allocator(), source);
    try testing.expectEqualStrings("b IS NOT TRUE", s.items[0].expr.expr.span.text(source));
    try testing.expectEqualStrings("b IS unknown", s.items[1].expr.expr.span.text(source));
    try testing.expectEqual(ast.Expr.IsTest.true, s.items[0].expr.expr.kind.is_null.@"test");
    try testing.expect(s.items[0].expr.expr.kind.is_null.negated);

    try expectSyntaxError("SELECT true IS (TRUE)", "syntax error at or near \"(\"");
    try expectSyntaxError("SELECT true IS 1", "syntax error at or near \"1\"");
    try expectSyntaxError("SELECT true IS NOT", "syntax error at end of input");
    try expectSyntaxError("SELECT true IS DISTINCT FROM false", "syntax error at or near \"DISTINCT\"");
}

test "literals, names and calls" {
    try expectExpr("1.5", "1.5");
    try expectExpr("1e20", "1e20");
    try expectExpr("'it''s'", "'it's'");
    try expectExpr("TRUE", "TRUE");
    try expectExpr("null", "NULL");
    try expectExpr("t.x", "t.x");
    try expectExpr("\"x + 1\"", "x + 1");
    try expectExpr("upper('a')", "upper('a')");
    try expectExpr("count(*)", "count(*)");
    try expectExpr("coalesce(NULL, 1, x)", "coalesce(NULL, 1, x)");
    try expectExpr("f()", "f()");
    try expectExpr("X'AB01'", "X'ab01'");
    try expectExpr("x''", "X''");
    try expectSyntaxError("SELECT X'ABC'", "binary string X'ABC' needs two hexadecimal digits per byte");
    try expectSyntaxError("SELECT x'GG'", "binary string x'GG' may hold only hexadecimal digits");
    try expectSyntaxError("SELECT x 'a'", "syntax error at or near \"'a'\"");
}

test "CASE and CAST" {
    try expectExpr("CASE WHEN x > 1 THEN 'a' ELSE 'b' END", "(CASE WHEN (x > 1) THEN 'a' ELSE 'b' END)");
    try expectExpr("CASE x WHEN 1 THEN 'one' END", "(CASE x WHEN 1 THEN 'one' END)");
    try expectExpr("CAST(x AS decimal(4, 2))", "CAST(x AS DECIMAL(4,2))");
    try expectExpr("CAST(x AS double precision)", "CAST(x AS DOUBLE PRECISION)");
    try expectExpr("'2.50'::DECIMAL(4,2)", "CAST('2.50' AS DECIMAL(4,2))");
    try expectExpr("CAST(1 AS whatever)", "CAST(1 AS WHATEVER)");
    try expectExpr("CAST(x AS float(24))", "CAST(x AS FLOAT(24))");
    try expectExpr("x::Real", "CAST(x AS REAL)");
    try expectExpr("CAST(x AS int2)", "CAST(x AS INT2)");
}

test "time zones: typed literals and AT TIME ZONE" {
    try expectExpr("TIMESTAMPTZ '2024-07-01 12:00+02'", "CAST('2024-07-01 12:00+02' AS TIMESTAMPTZ)");
    try expectExpr("timestamp with time zone '2024-07-01'", "CAST('2024-07-01' AS TIMESTAMP WITH TIME ZONE)");
    try expectExpr("x::timestamp(3) with time zone", "CAST(x AS TIMESTAMP WITH TIME ZONE(3))");
    // Below :: and unary minus, above every binary operator.
    try expectExpr("x AT TIME ZONE 'UTC' + y", "((x AT TIME ZONE 'UTC') + y)");
    try expectExpr("a * x AT TIME ZONE z", "(a * (x AT TIME ZONE z))");
    try expectExpr("x::timestamp AT TIME ZONE 'UTC'", "(CAST(x AS TIMESTAMP) AT TIME ZONE 'UTC')");
    try expectExpr("-x AT LOCAL", "((neg x) AT LOCAL)");
    try expectExpr("x AT TIME ZONE 'a' AT TIME ZONE 'b'", "((x AT TIME ZONE 'a') AT TIME ZONE 'b')");
    try expectExpr("x = y AT LOCAL", "(x = (y AT LOCAL))");
    // AT is a name otherwise.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const s = try parseSelect(arena_state.allocator(), "SELECT x at FROM (VALUES (1)) AS t(x)");
    try testing.expectEqualStrings("at", s.items[0].expr.alias.?.value);
}

test "SET, SHOW and RESET" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    for ([_][]const u8{ "SET TimeZone = 'UTC'", "set timezone to 'UTC'", "SET \"TimeZone\" = 'UTC'", "SET TIME ZONE 'UTC'" }) |source| {
        const st = (try parse(arena, source, &failure)).set;
        try testing.expect(std.ascii.eqlIgnoreCase("TimeZone", st.name));
        try testing.expectEqualStrings("UTC", st.value.expr.kind.string);
        try testing.expect(!st.global);
    }
    try testing.expect((try parse(arena, "SET TimeZone TO DEFAULT", &failure)).set.value == .default);
    try testing.expect((try parse(arena, "SET TIME ZONE LOCAL", &failure)).set.value == .local);
    try testing.expect((try parse(arena, "SET TIME ZONE DEFAULT", &failure)).set.value == .default);
    try testing.expect((try parse(arena, "SET GLOBAL TimeZone = 'UTC'", &failure)).set.global);
    try testing.expect((try parse(arena, "SET GLOBAL data_dir = '/x'", &failure)).set.global);
    try testing.expectEqualStrings("a.b.c", (try parse(arena, "SET a.b.c = 1", &failure)).set.name);
    try testing.expectEqualStrings("TimeZone", (try parse(arena, "SHOW TimeZone", &failure)).show.name);
    try testing.expectEqualStrings("timezone", (try parse(arena, "RESET timezone", &failure)).reset.name);
    try testing.expectEqual(ast.ShowList.Kind.all, (try parse(arena, "SHOW ALL", &failure)).show_list.kind);
    try testing.expect((try parse(arena, "RESET GLOBAL timezone", &failure)).reset.global);
    try testing.expectEqualStrings("global", (try parse(arena, "RESET global", &failure)).reset.name);
    try testing.expect(!(try parse(arena, "RESET timezone", &failure)).reset.global);
    try testing.expect((try parse(arena, "SET GLOBAL checkpoint_threshold TO '1MiB'", &failure)).set.global);
    try expectSyntaxError("SHOW COLUMNS", "SHOW COLUMNS is not supported yet");
    try expectSyntaxError("SET TimeZone 'UTC'", "syntax error at or near \"'UTC'\"");
    try expectSyntaxError("SET TimeZone = 'UTC' x", "syntax error at or near \"x\"");
    try expectSyntaxError("SHOW", "syntax error at end of input");
}

test "dates, times and intervals" {
    try expectExpr("DATE '2024-01-01'", "CAST('2024-01-01' AS DATE)");
    try expectExpr("timestamp '2024-01-01 10:00'", "CAST('2024-01-01 10:00' AS TIMESTAMP)");
    try expectExpr("TIME '10:00' + x", "(CAST('10:00' AS TIME) + x)");
    try expectExpr("date", "date");
    try expectExpr("date + 1", "(date + 1)");
    try expectExpr("time(1)", "time(1)");
    try expectExpr("interval", "interval");
    try expectExpr("interval - 1", "(interval - 1)");
    try expectExpr("interval * 2", "(interval * 2)");
    try expectExpr("INTERVAL '1 day'", "INTERVAL('1 day')");
    try expectExpr("INTERVAL '3' DAY", "INTERVAL('3' DAY)");
    try expectExpr("INTERVAL 3 days", "INTERVAL(3 days)");
    try expectExpr("INTERVAL -3 DAY", "INTERVAL((neg 3) DAY)");
    try expectExpr("INTERVAL 1.5 HOUR", "INTERVAL(1.5 HOUR)");
    try expectExpr("INTERVAL (n * 2) HOUR + x", "(INTERVAL((n * 2) HOUR) + x)");
    try expectExpr("ts - INTERVAL '1 day' * 2", "(ts - (INTERVAL('1 day') * 2))");
    try expectExpr("EXTRACT(year FROM d)", "date_part('year', d)");
    try expectExpr("extract(DOW FROM d + 1)", "date_part('DOW', (d + 1))");
    try expectExpr("extract(x)", "extract(x)");
    try expectExpr("CAST(x AS timestamp with time zone)", "CAST(x AS TIMESTAMP WITH TIME ZONE)");
    try expectExpr("x::TIME WITHOUT TIME ZONE", "CAST(x AS TIME WITHOUT TIME ZONE)");
    try expectExpr("CAST(x AS TIMESTAMP(3))", "CAST(x AS TIMESTAMP(3))");
    try expectSyntaxError("SELECT INTERVAL 1 FORTNIGHT", "INTERVAL 1 needs a unit such as DAY or HOUR, not FORTNIGHT");
    try expectSyntaxError("SELECT INTERVAL (1)", "INTERVAL (1) needs a unit such as DAY or HOUR, not the end");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT INTERVAL '1 day' foo, EXTRACT(YEAR FROM d), DATE '2024-01-01' d";
    const s = try parseSelect(arena_state.allocator(), source);
    try testing.expectEqualStrings("foo", s.items[0].expr.alias.?.value);
    try testing.expectEqualStrings("INTERVAL '1 day'", s.items[0].expr.expr.span.text(source));
    try testing.expectEqualStrings("EXTRACT(YEAR FROM d)", s.items[1].expr.expr.span.text(source));
    try testing.expectEqualStrings("YEAR", s.items[1].expr.expr.kind.call.args[0].span.text(source));
    try testing.expectEqualStrings("DATE '2024-01-01'", s.items[2].expr.expr.span.text(source));
}

test "select forms" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const s1 = try parseSelect(arena, "SELECT *, t.*, x AS a, y b, \"z\" FROM (VALUES (1, 'a')) AS t(x, y) WHERE x > 1");
    try testing.expectEqual(5, s1.items.len);
    try testing.expect(s1.items[0] == .star);
    try testing.expectEqualStrings("t", s1.items[1].qualified_star.qualifier.value);
    try testing.expectEqualStrings("a", s1.items[2].expr.alias.?.value);
    try testing.expectEqualStrings("b", s1.items[3].expr.alias.?.value);
    try testing.expect(s1.items[4].expr.alias == null);
    const from = s1.from[0].table;
    try testing.expectEqual(1, from.kind.values.rows.len);
    try testing.expectEqualStrings("t", from.alias.?.value);
    try testing.expectEqual(2, from.columns.len);
    try testing.expect(s1.where != null);

    const s2 = try parseSelect(arena, "SELECT column2 FROM (VALUES (1, 'a')) t");
    try testing.expectEqualStrings("t", s2.from[0].table.alias.?.value);

    const s3 = try parseSelect(arena, "SELECT s.z FROM (SELECT x + 1 AS z FROM (VALUES (1)) AS t(x)) AS s");
    try testing.expect(s3.from[0].table.kind == .subquery);

    const s4 = try parseSelect(arena, "SELECT * FROM missing_table");
    try testing.expectEqualStrings("missing_table", s4.from[0].table.kind.table.name.value);

    const s5 = try parseSelect(arena, "SELECT * FROM 'testdata/people.parquet'");
    try testing.expectEqualStrings("testdata/people.parquet", s5.from[0].table.kind.path);

    const s6 = try parseSelect(arena, "SELECT * FROM read_parquet('x')");
    try testing.expectEqualStrings("read_parquet", s6.from[0].table.kind.function.name.value);

    var failure: Failure = .{};
    const v = try parse(arena, "VALUES (1, 'a'), (2, 'b')", &failure);
    try testing.expectEqual(2, v.query.body.values.rows.len);
}

test "spans cover the text as written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT UPPER(  'a'  ),  1\n+   2, (x)";
    const s = try parseSelect(arena_state.allocator(), source);
    try testing.expectEqualStrings("UPPER(  'a'  )", s.items[0].expr.expr.span.text(source));
    try testing.expectEqualStrings("1\n+   2", s.items[1].expr.expr.span.text(source));
    try testing.expectEqualStrings("(x)", s.items[2].expr.expr.span.text(source));
}

test "syntax errors" {
    try expectSyntaxError("SELEC 1", "syntax error at or near \"SELEC\"");
    try expectSyntaxError("SELECT", "syntax error at end of input");
    try expectSyntaxError("SELECT 1 +", "syntax error at end of input");
    try expectSyntaxError("SELECT (1", "syntax error at end of input");
    try expectSyntaxError("SELECT 'abc", "unterminated string");
    try expectSyntaxError("VALUES (1, 2), (3)", "VALUES lists must all be the same length");
    try expectSyntaxError("SELECT 1 FROM", "syntax error at end of input");
    try expectSyntaxError("SELECT 1 AS qualify", "syntax error at or near \"qualify\"");
    try expectSyntaxError("CREATE MATERIALIZED VIEW v AS SELECT 1", "CREATE MATERIALIZED statements are not supported yet");
    try expectSyntaxError("SELECT CASE END", "syntax error at or near \"END\"");
    try expectSyntaxError("SELECT 1 AS select", "syntax error at or near \"select\"");
    try expectSyntaxError("SELECT 1 2", "syntax error at or near \"2\"");
    try expectSyntaxError("SELECT x IS 1", "syntax error at or near \"1\"");
}

test "transaction statements; their words stay names elsewhere (design D8 of transactions)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, ast.Transaction.Kind, []const u8 }{
        .{ "BEGIN", .begin, "" },
        .{ "begin transaction", .begin, "" },
        .{ "Begin Work", .begin, "" },
        .{ "START TRANSACTION", .begin, "" },
        .{ "COMMIT", .commit, "" },
        .{ "COMMIT WORK", .commit, "" },
        .{ "END TRANSACTION", .commit, "" },
        .{ "end work", .commit, "" },
        .{ "ROLLBACK", .rollback, "" },
        .{ "ABORT TRANSACTION", .rollback, "" },
        .{ "BEGIN ISOLATION LEVEL SERIALIZABLE", .unsupported, "transaction options" },
        .{ "START TRANSACTION READ ONLY", .unsupported, "transaction options" },
        .{ "START TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ WRITE", .unsupported, "transaction options" },
        .{ "BEGIN NOT DEFERRABLE", .unsupported, "transaction options" },
        .{ "SAVEPOINT s", .unsupported, "SAVEPOINT" },
        .{ "RELEASE s", .unsupported, "RELEASE SAVEPOINT" },
        .{ "RELEASE SAVEPOINT s", .unsupported, "RELEASE SAVEPOINT" },
        .{ "ROLLBACK TO s", .unsupported, "ROLLBACK TO SAVEPOINT" },
        .{ "ROLLBACK WORK TO SAVEPOINT s", .unsupported, "ROLLBACK TO SAVEPOINT" },
    };
    for (cases) |case| {
        const t = (try parseStatement(arena, case[0])).transaction;
        try testing.expectEqual(case[1], t.kind);
        try testing.expectEqualStrings(case[2], t.what);
    }
    try expectSyntaxError("START", "syntax error at end of input");
    try expectSyntaxError("START WORK", "syntax error at or near \"WORK\"");
    try expectSyntaxError("COMMIT 1", "syntax error at or near \"1\"");
    try expectSyntaxError("BEGIN foo", "syntax error at or near \"foo\"");
    try expectSyntaxError("SAVEPOINT", "syntax error at end of input");
    _ = (try parseStatement(arena, "SELECT 1 AS \"end\", 2 AS abort, begin FROM commit")).query;
    _ = (try parseStatement(arena, "SELECT CASE WHEN true THEN 1 END AS rollback")).query;
}

fn parseStatement(arena: std.mem.Allocator, source: []const u8) !ast.Statement {
    var failure: Failure = .{};
    return parse(arena, source, &failure) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, failure.message });
        return err;
    };
}

test "CREATE TABLE: columns, constraints in any order, keys, AS query (design D1 of in-memory-tables)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "CREATE TABLE Items (id INTEGER NOT NULL PRIMARY KEY, s VARCHAR(10) UNIQUE NOT NULL DEFAULT 1, d DOUBLE PRECISION DEFAULT 1 + 1 NOT NULL, b BOOLEAN DEFAULT (1 < 2 AND true) UNIQUE, n BIGINT NULL, PRIMARY KEY (id, s), UNIQUE (d))";
    const ct = (try parseStatement(arena, source)).create_table;
    try testing.expectEqualStrings("Items", ct.name.name.value);
    try testing.expect(!ct.or_replace and !ct.if_not_exists and ct.query == null);
    try testing.expectEqual(5, ct.columns.len);
    const id = ct.columns[0];
    try testing.expect(id.not_null and id.primary_key and !id.unique and id.default == null);
    try testing.expectEqualStrings("INTEGER", id.type_name.name);
    const s = ct.columns[1];
    try testing.expect(s.not_null and s.unique and !s.primary_key);
    try testing.expectEqualStrings("1", s.default.?.span.text(source));
    try testing.expectEqualSlices(u32, &.{10}, s.type_name.params);
    const d = ct.columns[2];
    try testing.expectEqualStrings("DOUBLE PRECISION", d.type_name.name);
    try testing.expectEqualStrings("1 + 1", d.default.?.span.text(source));
    try testing.expect(d.not_null);
    try testing.expectEqualStrings("(1 < 2 AND true)", ct.columns[3].default.?.span.text(source));
    try testing.expect(ct.columns[3].unique);
    try testing.expect(!ct.columns[4].not_null);
    try testing.expectEqual(2, ct.keys.len);
    try testing.expect(ct.keys[0].primary);
    try testing.expectEqual(2, ct.keys[0].columns.len);
    try testing.expectEqualStrings("s", ct.keys[0].columns[1].value);
    try testing.expect(!ct.keys[1].primary);

    // A comparison in a default needs no parentheses.
    const cmp = (try parseStatement(arena, "CREATE TABLE t (b BOOLEAN DEFAULT 1 < 2 NOT NULL)")).create_table;
    try testing.expect(cmp.columns[0].not_null);
    try testing.expect(cmp.columns[0].default.?.kind == .binary);

    const r = (try parseStatement(arena, "create or replace table t (a int)")).create_table;
    try testing.expect(r.or_replace and !r.if_not_exists);
    const e = (try parseStatement(arena, "CREATE TABLE IF NOT EXISTS t AS SELECT 1 AS a")).create_table;
    try testing.expect(e.if_not_exists and e.query != null and e.columns.len == 0);
    const p = (try parseStatement(arena, "CREATE TABLE t AS (SELECT 1) UNION ALL SELECT 2 ORDER BY 1")).create_table;
    try testing.expect(p.query.?.body == .set_operation);
    // `if` and `table` are names elsewhere.
    const n = (try parseStatement(arena, "CREATE TABLE if (table INTEGER)")).create_table;
    try testing.expectEqualStrings("if", n.name.name.value);
    try testing.expectEqualStrings("table", n.columns[0].name.value);
}

test "CREATE TABLE errors" {
    try expectSyntaxError("CREATE OR REPLACE TABLE IF NOT EXISTS t (a INTEGER)", "CREATE TABLE takes OR REPLACE or IF NOT EXISTS, not both");
    try expectSyntaxError("CREATE TABLE t ()", "a table needs at least one column");
    try expectSyntaxError("CREATE TABLE t (PRIMARY KEY (a))", "a table needs at least one column");
    try expectSyntaxError("CREATE TABLE t (a INTEGER CHECK (a > 0))", "CHECK constraints are not supported");
    try expectSyntaxError("CREATE TABLE t (a INTEGER REFERENCES u (a))", "REFERENCES constraints are not supported");
    try expectSyntaxError("CREATE TABLE t (a INTEGER, FOREIGN KEY (a) REFERENCES u (a))", "FOREIGN KEY constraints are not supported");
    try expectSyntaxError("CREATE TABLE t (a INTEGER, CONSTRAINT k UNIQUE (a))", "CONSTRAINT constraints are not supported");
    try expectSyntaxError("CREATE TABLE t (a VARCHAR COLLATE \"C\")", "COLLATE constraints are not supported");
    try expectSyntaxError("CREATE TABLE t (a INTEGER NULL NOT NULL)", "column \"a\" is declared both NULL and NOT NULL");
    try expectSyntaxError("CREATE TABLE t (a INTEGER DEFAULT 1 DEFAULT 2)", "column \"a\" has more than one DEFAULT");
    try expectSyntaxError("CREATE TABLE t (a INTEGER DEFAULT 1 IS NULL)", "syntax error at or near \"IS\"");
    try expectSyntaxError("CREATE TABLE t (a BOOLEAN DEFAULT true AND false)", "syntax error at or near \"AND\"");
    try expectSyntaxError("CREATE TABLE t (a BOOLEAN DEFAULT 'a' LIKE 'b')", "syntax error at or near \"LIKE\"");
    try expectSyntaxError("CREATE TABLE t (a BOOLEAN DEFAULT 1 IN (1, 2))", "syntax error at or near \"IN\"");
    try expectSyntaxError("CREATE TABLE t (a BOOLEAN DEFAULT 1 = 1 BETWEEN 0 AND 2)", "syntax error at or near \"BETWEEN\"");
    try expectSyntaxError("CREATE TABLE t (a INTEGER) AS SELECT 1", "CREATE TABLE takes either a column list or AS query, not both");
    try expectSyntaxError("CREATE TABLE t (a)", "syntax error at or near \")\"");
    try expectSyntaxError("CREATE TABLE t", "syntax error at end of input");
    try expectSyntaxError("CREATE UNIQUE i", "CREATE UNIQUE statements are not supported yet");
    try expectSyntaxError("CREATE OR REPLACE SEQUENCE s", "CREATE OR REPLACE SEQUENCE statements are not supported yet");
    try expectSyntaxError("CREATE TABLE t AS 1", "syntax error at or near \"1\"");
}

test "index statements are refused (design D1 of no-secondary-indexes)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { sql: []const u8, message: []const u8, position: u32 }{
        .{ .sql = "CREATE INDEX i ON t (a)", .message = "CREATE INDEX: scratchdb has no secondary indexes", .position = 7 },
        .{ .sql = "create unique index i on t (a)", .message = "CREATE UNIQUE INDEX: scratchdb has no secondary indexes", .position = 7 },
        .{ .sql = "CREATE OR REPLACE INDEX", .message = "CREATE OR REPLACE INDEX: scratchdb has no secondary indexes", .position = 18 },
        .{ .sql = "CREATE OR REPLACE UNIQUE INDEX i ON t USING hnsw (a) WITH (m = 16)", .message = "CREATE OR REPLACE UNIQUE INDEX: scratchdb has no secondary indexes", .position = 18 },
        .{ .sql = "DROP INDEX IF EXISTS i", .message = "DROP INDEX: scratchdb has no secondary indexes", .position = 5 },
    };
    for (cases) |c| {
        var failure: Failure = .{};
        try testing.expectError(error.SyntaxError, parse(arena, c.sql, &failure));
        try testing.expectEqualStrings(c.message, failure.message);
        try testing.expectEqual(c.position, failure.position);
        try testing.expectEqualStrings("columnar scans need no index; declare keys with PRIMARY KEY or UNIQUE in CREATE TABLE", failure.hint.?);
    }
}

test "INSERT and DROP TABLE (design D1 of in-memory-tables)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v = (try parseStatement(arena, "INSERT INTO t (b, a) VALUES (1, DEFAULT), (default, 'x')")).insert;
    try testing.expectEqualStrings("t", v.table.name.value);
    try testing.expectEqual(2, v.columns.len);
    try testing.expectEqualStrings("a", v.columns[1].value);
    const rows = v.source.values.rows;
    try testing.expectEqual(2, rows.len);
    try testing.expect(rows[0][0] != null and rows[0][1] == null and rows[1][0] == null and rows[1][1] != null);
    // `default` is a name inside an expression.
    const named = (try parseStatement(arena, "INSERT INTO t VALUES (default + 1)")).insert;
    try testing.expect(named.source.values.rows[0][0].?.kind == .binary);
    const dv = (try parseStatement(arena, "INSERT INTO t DEFAULT VALUES")).insert;
    try testing.expect(dv.source == .default_values and dv.columns.len == 0);
    const q = (try parseStatement(arena, "INSERT INTO t WITH c AS (SELECT 1) SELECT * FROM c ORDER BY 1 LIMIT 2")).insert;
    try testing.expectEqual(1, q.source.query.with.len);
    try testing.expect(q.source.query.limit != null);
    const pq = (try parseStatement(arena, "INSERT INTO t (a) (SELECT 1)")).insert;
    try testing.expectEqual(1, pq.columns.len);
    try testing.expect(pq.source == .query);
    const pq2 = (try parseStatement(arena, "INSERT INTO t (SELECT 1)")).insert;
    try testing.expectEqual(0, pq2.columns.len);

    const d = (try parseStatement(arena, "DROP TABLE IF EXISTS Items")).drop_table;
    try testing.expect(d.if_exists);
    try testing.expectEqualStrings("Items", d.name.name.value);
    try testing.expect(!(try parseStatement(arena, "drop table t")).drop_table.if_exists);

    try expectSyntaxError("INSERT INTO t (a) DEFAULT VALUES", "DEFAULT VALUES takes no column list");
    try expectSyntaxError("INSERT INTO t VALUES (1, 2), (3)", "VALUES lists must all be the same length");
    try expectSyntaxError("INSERT t VALUES (1)", "syntax error at or near \"t\"");
    try expectSyntaxError("INSERT INTO t", "syntax error at end of input");
    try expectSyntaxError("INSERT INTO t VALUES (1) ORDER BY 1", "syntax error at or near \"ORDER\"");
    try expectSyntaxError("DROP TABLE a, b", "DROP TABLE drops one table; write one DROP TABLE statement per table");
}

test "qualified names: tables, columns and stars (design D2 of schemas-and-views)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = (try parseStatement(arena, "SELECT a.b, a.b.c, a.b.c.d, a.b.c.*, a.b.*, a.* FROM t, s.t, \"C\".s.\"T\" AS x")).query.body.select;
    const two = s.items[0].expr.expr.kind.column;
    try testing.expectEqualStrings("a", two.qualifier.?.value);
    try testing.expect(two.schema == null and two.catalog == null);
    const three = s.items[1].expr.expr.kind.column;
    try testing.expectEqualStrings("a", three.schema.?.value);
    try testing.expectEqualStrings("b", three.qualifier.?.value);
    try testing.expectEqualStrings("c", three.name.value);
    try testing.expect(three.catalog == null);
    const four = s.items[2].expr.expr.kind.column;
    try testing.expectEqualStrings("a", four.catalog.?.value);
    try testing.expectEqualStrings("b", four.schema.?.value);
    try testing.expectEqualStrings("c", four.qualifier.?.value);
    try testing.expectEqualStrings("d", four.name.value);
    try testing.expectEqualStrings("a.b.c.d", s.items[2].expr.expr.span.text("SELECT a.b, a.b.c, a.b.c.d"));
    const star3 = s.items[3].qualified_star;
    try testing.expectEqualStrings("a", star3.catalog.?.value);
    try testing.expectEqualStrings("b", star3.schema.?.value);
    try testing.expectEqualStrings("c", star3.qualifier.value);
    const star2 = s.items[4].qualified_star;
    try testing.expect(star2.catalog == null);
    try testing.expectEqualStrings("a", star2.schema.?.value);
    try testing.expectEqualStrings("b", star2.qualifier.value);
    const star1 = s.items[5].qualified_star;
    try testing.expect(star1.catalog == null and star1.schema == null);
    const t1 = s.from[0].table.kind.table;
    try testing.expect(t1.schema == null and t1.catalog == null);
    const t2 = s.from[1].table.kind.table;
    try testing.expectEqualStrings("s", t2.schema.?.value);
    try testing.expectEqualStrings("t", t2.name.value);
    const t3 = s.from[2].table;
    try testing.expectEqualStrings("C", t3.kind.table.catalog.?.value);
    try testing.expect(t3.kind.table.catalog.?.quoted);
    try testing.expectEqualStrings("T", t3.kind.table.name.value);
    try testing.expectEqualStrings("x", t3.alias.?.value);

    const ins = (try parseStatement(arena, "INSERT INTO s.t (a) VALUES (1)")).insert;
    try testing.expectEqualStrings("s", ins.table.schema.?.value);
    const ct = (try parseStatement(arena, "CREATE TABLE scratchdb.s.t (a INTEGER)")).create_table;
    try testing.expectEqualStrings("scratchdb", ct.name.catalog.?.value);
    const dt = (try parseStatement(arena, "DROP TABLE IF EXISTS s.t")).drop_table;
    try testing.expectEqualStrings("s", dt.name.schema.?.value);

    try expectSyntaxError("SELECT * FROM a.b.c.d", "a table name has at most three parts: catalog.schema.name");
    // A fifth part is a struct field of the four-part reference (design
    // D4 of structs).
    const five = (try parseStatement(arena, "SELECT a.b.c.d.e")).query.body.select.items[0].expr.expr;
    try testing.expectEqualStrings("e", five.kind.field.name.value);
    try testing.expectEqualStrings("a", five.kind.field.operand.kind.column.catalog.?.value);
    try expectSyntaxError("DROP TABLE a.b.c.d", "a table name has at most three parts: catalog.schema.name");
    try expectSyntaxError("SELECT * FROM s.read_parquet('x')", "syntax error at or near \"(\"");
}

test "schemas and views: statements and errors (design D2 of schemas-and-views)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cs = (try parseStatement(arena, "CREATE SCHEMA IF NOT EXISTS scratchdb.Sales")).create_schema;
    try testing.expect(cs.if_not_exists);
    try testing.expectEqualStrings("scratchdb", cs.catalog.?.value);
    try testing.expectEqualStrings("Sales", cs.name.value);
    const cs2 = (try parseStatement(arena, "create schema s")).create_schema;
    try testing.expect(!cs2.if_not_exists and cs2.catalog == null);
    const ds = (try parseStatement(arena, "DROP SCHEMA IF EXISTS s CASCADE")).drop_schema;
    try testing.expect(ds.if_exists and ds.cascade);
    const ds2 = (try parseStatement(arena, "DROP SCHEMA s RESTRICT")).drop_schema;
    try testing.expect(!ds2.if_exists and !ds2.cascade);
    try testing.expect(!(try parseStatement(arena, "DROP SCHEMA s")).drop_schema.cascade);

    const source = "CREATE OR REPLACE VIEW s.v (x, y) AS WITH c AS (SELECT 1 AS a) SELECT a, a FROM c -- note";
    const cv = (try parseStatement(arena, source)).create_view;
    try testing.expect(cv.or_replace and !cv.if_not_exists);
    try testing.expectEqualStrings("s", cv.name.schema.?.value);
    try testing.expectEqualStrings("v", cv.name.name.value);
    try testing.expectEqual(2, cv.columns.len);
    try testing.expectEqual(1, cv.query.with.len);
    try testing.expectEqualStrings("WITH c AS (SELECT 1 AS a) SELECT a, a FROM c", cv.query_span.text(source));
    const cv2 = (try parseStatement(arena, "CREATE VIEW IF NOT EXISTS v AS (SELECT 1) UNION SELECT 2")).create_view;
    try testing.expect(cv2.if_not_exists and cv2.columns.len == 0);
    try testing.expect(cv2.query.body == .set_operation);
    const dv = (try parseStatement(arena, "DROP VIEW IF EXISTS v")).drop_view;
    try testing.expect(dv.if_exists);
    try testing.expectEqualStrings("v", dv.name.name.value);

    // None of the words is reserved.
    const names = (try parseStatement(arena, "SELECT 1 AS schema, 2 AS view, 3 AS cascade, 4 restrict")).query.body.select;
    try testing.expectEqualStrings("restrict", names.items[3].expr.alias.?.value);
    _ = (try parseStatement(arena, "CREATE TABLE view (schema INTEGER, cascade VARCHAR)")).create_table;
    _ = (try parseStatement(arena, "SELECT view.schema FROM view")).query;

    try expectSyntaxError("CREATE OR REPLACE VIEW IF NOT EXISTS v AS SELECT 1", "CREATE VIEW takes OR REPLACE or IF NOT EXISTS, not both");
    try expectSyntaxError("CREATE OR REPLACE SCHEMA s", "CREATE SCHEMA takes no OR REPLACE");
    try expectSyntaxError("CREATE SCHEMA a.b.c", "a schema name has at most two parts: catalog.name");
    try expectSyntaxError("CREATE VIEW v SELECT 1", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("CREATE VIEW v AS 1", "syntax error at or near \"1\"");
    try expectSyntaxError("CREATE VIEW v AS SELECT 1 x y", "syntax error at or near \"y\"");
    try expectSyntaxError("DROP VIEW a, b", "DROP VIEW drops one view; write one DROP VIEW statement per view");
    try expectSyntaxError("DROP SCHEMA a, b", "DROP SCHEMA drops one schema; write one DROP SCHEMA statement per schema");
    try expectSyntaxError("DROP SCHEMA s CASCADE RESTRICT", "syntax error at or near \"RESTRICT\"");
    try expectSyntaxError("DROP SEQUENCE s", "DROP SEQUENCE statements are not supported yet");

    var failure: Failure = .{};
    const q = try parseQuery(arena, "  SELECT 1 AS a ORDER BY a", &failure);
    try testing.expect(q.body == .select and q.order_by.len == 1);
    try testing.expectError(error.SyntaxError, parseQuery(arena, "SELECT 1; SELECT 2", &failure));
}

test "BETWEEN and IN: precedence and forms" {
    try expectExpr("x BETWEEN 1 AND 2 AND y", "((x BETWEEN 1 AND 2) AND y)");
    try expectExpr("x NOT BETWEEN 1 + 1 AND 2 * 3", "(x NOT BETWEEN (1 + 1) AND (2 * 3))");
    try expectExpr("x BETWEEN 0 AND 2 = true", "((x BETWEEN 0 AND 2) = TRUE)");
    try expectExpr("1 = x BETWEEN 0 AND 2", "(1 = (x BETWEEN 0 AND 2))");
    try expectExpr("NOT x IN (1, 2)", "(not (x IN [1, 2]))");
    try expectExpr("x NOT IN (1)", "(x NOT IN [1])");
    try expectExpr("a || b IN ('xa')", "((a || b) IN ['xa'])");
    try expectExpr("x + 1 IN (y, 10) OR z", "(((x + 1) IN [y, 10]) OR z)");
    try expectExpr("x IN (1) IS NULL", "((x IN [1]) IS NULL)");
    try expectExpr("'a' || 'b' BETWEEN 'a' || 'a' AND 'b'", "(('a' || 'b') BETWEEN ('a' || 'a') AND 'b')");
    try expectSyntaxError("SELECT 1 IN ()", "IN needs at least one value in its list");
    try expectSyntaxError("SELECT 1 BETWEEN SYMMETRIC 2 AND 0", "BETWEEN SYMMETRIC is not supported");
    try expectSyntaxError("SELECT 1 BETWEEN 2", "syntax error at end of input");
    try expectSyntaxError("SELECT 1 IN 2", "syntax error at or near \"2\"");
}

test "ORDER BY, LIMIT, OFFSET, FETCH, DISTINCT" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q1 = try parseTestQuery(arena, "SELECT x FROM t ORDER BY x DESC NULLS FIRST, y, 2 ASC NULLS LAST LIMIT 5 OFFSET 2");
    try testing.expectEqual(3, q1.order_by.len);
    try testing.expect(q1.order_by[0].descending);
    try testing.expectEqual(true, q1.order_by[0].nulls_first.?);
    try testing.expectEqualStrings("x DESC NULLS FIRST", q1.order_by[0].span.text("SELECT x FROM t ORDER BY x DESC NULLS FIRST, y, 2 ASC NULLS LAST LIMIT 5 OFFSET 2"));
    try testing.expect(!q1.order_by[1].descending);
    try testing.expectEqual(null, q1.order_by[1].nulls_first);
    try testing.expectEqual(false, q1.order_by[2].nulls_first.?);
    try testing.expectEqualStrings("5", q1.limit.?.kind.integer);
    try testing.expectEqualStrings("2", q1.offset.?.kind.integer);

    const q2 = try parseTestQuery(arena, "SELECT x FROM t OFFSET 1 LIMIT 2");
    try testing.expectEqualStrings("2", q2.limit.?.kind.integer);
    try testing.expectEqualStrings("1", q2.offset.?.kind.integer);

    const q3 = try parseTestQuery(arena, "VALUES (1) OFFSET 1 ROWS FETCH FIRST 2 ROWS ONLY");
    try testing.expect(q3.body == .values);
    try testing.expectEqualStrings("2", q3.limit.?.kind.integer);
    const q4 = try parseTestQuery(arena, "VALUES (1) FETCH NEXT ROW ONLY");
    try testing.expectEqualStrings("1", q4.limit.?.kind.integer);
    try testing.expect(q4.offset == null);
    const q5 = try parseTestQuery(arena, "SELECT 1 LIMIT ALL");
    try testing.expect(q5.limit_all and q5.limit == null);
    const q6 = try parseTestQuery(arena, "SELECT 1 OFFSET 3 ROW");
    try testing.expectEqualStrings("3", q6.offset.?.kind.integer);

    const d = try parseSelect(arena, "SELECT DISTINCT x FROM t");
    try testing.expect(d.distinct);
    const all = try parseSelect(arena, "SELECT ALL x FROM t");
    try testing.expect(!all.distinct);

    // Clauses inside a derived table belong to it.
    const q7 = try parseTestQuery(arena, "SELECT y FROM (VALUES (3), (1) ORDER BY 1 LIMIT 1) AS t ORDER BY y");
    const inner = q7.body.select.from[0].table.kind.subquery;
    try testing.expectEqual(1, inner.order_by.len);
    try testing.expect(inner.limit != null);
    try testing.expectEqual(1, q7.order_by.len);
    try testing.expect(q7.limit == null);
    // A plain VALUES in parentheses stays a VALUES table reference.
    const q8 = try parseSelect(arena, "SELECT * FROM (VALUES (1)) AS t");
    try testing.expect(q8.from[0].table.kind == .values);

    // Context keywords are not reserved.
    const s = try parseSelect(arena, "SELECT 1 AS first, 2 AS rows, 3 last, 4 AS nulls, 5 AS asc, 6 desc, 7 AS only, 8 next, 9 row");
    try testing.expectEqualStrings("first", s.items[0].expr.alias.?.value);
    try testing.expectEqualStrings("rows", s.items[1].expr.alias.?.value);
    try testing.expectEqualStrings("last", s.items[2].expr.alias.?.value);
    try testing.expectEqualStrings("desc", s.items[5].expr.alias.?.value);
    try testing.expectEqualStrings("row", s.items[8].expr.alias.?.value);
}

test "ORDER BY and LIMIT syntax errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var failure: Failure = .{};
    try testing.expectError(error.SyntaxError, parse(arena_state.allocator(), "SELECT x FROM t LIMIT 1, 2", &failure));
    try testing.expect(std.mem.indexOf(u8, failure.message, "LIMIT") != null);
    try testing.expectEqualStrings("write LIMIT <count> OFFSET <offset>, e.g. LIMIT 2 OFFSET 1", failure.hint.?);

    try expectSyntaxError("SELECT x FROM t LIMIT 50%", "syntax error at end of input");
    try expectSyntaxError("SELECT x FROM t LIMIT 50% OFFSET 1", "syntax error at or near \"OFFSET\"");
    try expectSyntaxError("SELECT x FROM t FETCH FIRST 2 ROWS WITH TIES", "FETCH ... WITH TIES is not supported");
    try expectSyntaxError("SELECT x FROM t LIMIT 1 FETCH FIRST 1 ROW ONLY", "LIMIT and FETCH cannot be used together");
    try expectSyntaxError("SELECT x FROM t FETCH FIRST 1 ROW ONLY LIMIT 1", "LIMIT and FETCH cannot be used together");
    try expectSyntaxError("SELECT x FROM t LIMIT 1 LIMIT 2", "LIMIT is given twice");
    try expectSyntaxError("SELECT x FROM t OFFSET 1 OFFSET 2", "OFFSET is given twice");
    try expectSyntaxError("SELECT x FROM t FETCH FIRST 1 ROWS", "syntax error at end of input");
    try expectSyntaxError("SELECT x FROM t ORDER BY x LIMIT 1 ORDER BY x", "syntax error at or near \"ORDER\"");
    try expectSyntaxError("SELECT x FROM t ORDER BY", "syntax error at end of input");
    try expectSyntaxError("SELECT x FROM t ORDER BY x NULLS", "syntax error at end of input");
    try expectSyntaxError("SELECT x FROM t ORDER x", "syntax error at or near \"ORDER\"");
}

test "GROUP BY, HAVING and DISTINCT or ALL in calls" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "SELECT x % 2 AS p, count(*) FROM t WHERE x > 1 GROUP BY p, x + 1 HAVING count(*) > 1 ORDER BY p";
    const q = try parseTestQuery(arena, source);
    const s = q.body.select;
    const keys = s.group_by.elements;
    try testing.expectEqual(2, keys.len);
    try testing.expectEqualStrings("p", keys[0].expr.kind.column.name.value);
    try testing.expectEqualStrings("x + 1", keys[1].expr.span.text(source));
    try testing.expectEqualStrings("count(*) > 1", s.having.?.span.text(source));
    try testing.expect(s.where != null);
    try testing.expectEqual(1, q.order_by.len);

    const h = try parseSelect(arena, "SELECT count(*) FROM t HAVING true");
    try testing.expect(h.group_by == .none);
    try testing.expect(h.having != null);
    const plain = try parseSelect(arena, "SELECT x FROM t");
    try testing.expect(plain.group_by == .none);
    try testing.expect(plain.having == null);

    try expectExpr("count(DISTINCT x)", "count(DISTINCT x)");
    try expectExpr("Sum(ALL x + 1)", "Sum(ALL (x + 1))");
    try expectExpr("count(*)", "count(*)");
    try expectExpr("f(DISTINCT a, b)", "f(DISTINCT a, b)");
    const d = try parseSelect(arena, "SELECT count(DISTINCT x), count(x)");
    try testing.expect(d.items[0].expr.expr.kind.call.distinct);
    try testing.expect(!d.items[0].expr.expr.kind.call.all);
    try testing.expect(!d.items[1].expr.expr.kind.call.distinct);

    try expectSyntaxError("SELECT count(DISTINCT *) FROM t", "DISTINCT * is not valid in a function call; write count(*)");
    try expectSyntaxError("SELECT count(ALL *) FROM t", "ALL * is not valid in a function call; write count(*)");
    try expectSyntaxError("SELECT count(DISTINCT) FROM t", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT x FROM t GROUP BY x GROUP BY x", "syntax error at or near \"GROUP\"");
    try expectSyntaxError("SELECT x FROM t HAVING true HAVING true", "syntax error at or near \"HAVING\"");
    try expectSyntaxError("SELECT x FROM t HAVING true GROUP BY x", "syntax error at or near \"GROUP\"");
    try expectSyntaxError("SELECT x FROM t GROUP BY x WHERE true", "syntax error at or near \"WHERE\"");
    try expectSyntaxError("SELECT x FROM t ORDER BY x GROUP BY x", "syntax error at or near \"GROUP\"");
    try expectSyntaxError("SELECT x FROM t GROUP x", "syntax error at or near \"GROUP\"");
    try expectSyntaxError("SELECT x FROM t GROUP BY", "syntax error at end of input");
    try expectSyntaxError("SELECT x FROM t HAVING", "syntax error at end of input");
}

test "CREATE, ALTER, DROP and SHOW USERS" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    const c = (try parse(arena, "CREATE USER alice PASSWORD 'it''s'", &failure)).create_user;
    try testing.expectEqualStrings("alice", c.name.value);
    try testing.expectEqualStrings("it's", c.password);
    try testing.expect(!c.if_not_exists);
    const c2 = (try parse(arena, "create user if not exists \"Bob\" with password 'pw'", &failure)).create_user;
    try testing.expect(c2.if_not_exists);
    try testing.expect(c2.name.quoted);
    const al = (try parse(arena, "ALTER USER alice WITH PASSWORD 'new'", &failure)).alter_user;
    try testing.expectEqualStrings("new", al.password.?);
    const dr = (try parse(arena, "DROP USER IF EXISTS alice", &failure)).drop_user;
    try testing.expect(dr.if_exists);
    try testing.expectEqualStrings("alice", dr.name.value);
    try testing.expectEqual(ast.ShowList.Kind.users, (try parse(arena, "SHOW USERS", &failure)).show_list.kind);
    // `user` stays a name elsewhere.
    _ = (try parse(arena, "SELECT user FROM t", &failure)).query;
    _ = (try parse(arena, "CREATE TABLE user (a INTEGER)", &failure)).create_table;

    try expectSyntaxError("CREATE USER alice", "CREATE USER needs PASSWORD '<password>'");
    try expectSyntaxError("CREATE USER alice PASSWORD pw", "PASSWORD takes the password as a string in single quotes");
    try expectSyntaxError("CREATE USER alice PASSWORD NULL", "PASSWORD takes the password as a string in single quotes");
    try expectSyntaxError("CREATE USER alice PASSWORD 'pw' 'x'", "CREATE USER takes PASSWORD '<password>', ADMIN or NOADMIN, nothing else");
    try expectSyntaxError("CREATE USER alice WITH LOGIN", "CREATE USER takes PASSWORD '<password>', ADMIN or NOADMIN after WITH");
    try expectSyntaxError("CREATE OR REPLACE USER alice PASSWORD 'x'", "CREATE USER takes no OR REPLACE; use ALTER USER to change a password");
    try expectSyntaxError("ALTER USER alice RENAME TO bob", "ALTER USER takes PASSWORD '<password>', ADMIN or NOADMIN after the user name, nothing else");
    try expectSyntaxError("ALTER USER alice", "ALTER USER needs PASSWORD '<password>', ADMIN or NOADMIN");
    try expectSyntaxError("CREATE USER alice ADMIN", "CREATE USER needs PASSWORD '<password>'");
    try expectSyntaxError("CREATE USER alice PASSWORD 'a' PASSWORD 'b'", "PASSWORD is given twice");
    try expectSyntaxError("CREATE USER alice PASSWORD 'a' ADMIN NOSUPERUSER", "ADMIN, NOADMIN, SUPERUSER and NOSUPERUSER: give one of them");
    const ca = (try parse(arena, "CREATE USER root WITH SUPERUSER PASSWORD 'pw'", &failure)).create_user;
    try testing.expectEqual(true, ca.admin.?);
    const an = (try parse(arena, "ALTER USER root NOADMIN", &failure)).alter_user;
    try testing.expectEqual(false, an.admin.?);
    try testing.expect(an.password == null);
    try expectSyntaxError("DROP USER a, b", "DROP USER drops one user; write one DROP USER statement per user");
    try expectSyntaxError("ALTER VIEW v RENAME TO w", "ALTER statements are not supported yet");
}

test "roles, GRANT, REVOKE, SHOW ROLES and SHOW GRANTS" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    const cr = (try parse(arena, "CREATE ROLE IF NOT EXISTS analyst", &failure)).create_role;
    try testing.expect(cr.if_not_exists);
    try testing.expectEqualStrings("analyst", cr.name.value);
    try testing.expect((try parse(arena, "DROP ROLE IF EXISTS r", &failure)).drop_role.if_exists);
    const g = (try parse(arena, "GRANT SELECT, insert ON TABLE s.t, u TO alice, public", &failure)).grant;
    try testing.expect(!g.revoke);
    try testing.expectEqualSlices(ast.Privilege, &.{ .select, .insert }, g.privileges);
    try testing.expectEqual(2, g.objects.len);
    try testing.expectEqualStrings("t", g.objects[0].table.name.value);
    try testing.expectEqual(2, g.grantees.len);
    const gs = (try parse(arena, "GRANT ALL PRIVILEGES ON SCHEMA c.s TO r", &failure)).grant;
    try testing.expect(gs.all);
    try testing.expectEqualStrings("c", gs.objects[0].schema.catalog.?.value);
    const gc = (try parse(arena, "REVOKE CREATE ON DATABASE scratchdb FROM r", &failure)).grant;
    try testing.expect(gc.revoke);
    try testing.expectEqualStrings("scratchdb", gc.objects[0].catalog.value);
    const gr = (try parse(arena, "GRANT analyst, reader TO alice", &failure)).grant;
    try testing.expectEqual(2, gr.roles.len);
    try testing.expectEqual(0, gr.objects.len);
    // A table named `schema`.
    try testing.expectEqualStrings("schema", (try parse(arena, "GRANT SELECT ON schema TO a", &failure)).grant.objects[0].table.name.value);
    try testing.expectEqual(ast.ShowList.Kind.roles, (try parse(arena, "SHOW ROLES", &failure)).show_list.kind);
    try testing.expectEqualStrings("alice", (try parse(arena, "SHOW GRANTS FOR alice", &failure)).show_grants.name.?.value);
    try testing.expect((try parse(arena, "show grants", &failure)).show_grants.name == null);
    // `grant`, `revoke` and `role` stay names elsewhere.
    _ = (try parse(arena, "SELECT grant, revoke, role FROM t", &failure)).query;

    try expectSyntaxError("GRANT SELECT ON t TO a WITH GRANT OPTION", "GRANT takes no WITH options: owners and admins grant, and nothing else is granted on");
    try expectSyntaxError("GRANT SELECT (a) ON t TO a", "GRANT takes no column list: privileges are granted on whole tables");
    try expectSyntaxError("GRANT SELECT ON ALL TABLES IN SCHEMA public TO a", "GRANT ... ON ALL TABLES IN SCHEMA is not supported");
    try expectSyntaxError("GRANT usage ON SCHEMA s TO a", "unknown privilege \"usage\": SELECT, INSERT, UPDATE, DELETE, CREATE or ALL");
    try expectSyntaxError("GRANT ALL, SELECT ON t TO a", "ALL stands alone: it means every privilege");
    try expectSyntaxError("GRANT SELECT ON t", "syntax error at end of input");
    try expectSyntaxError("REVOKE r TO a", "syntax error at or near \"TO\"");
    try expectSyntaxError("CREATE ROLE r WITH LOGIN", "CREATE ROLE takes a name only");
    try expectSyntaxError("DROP ROLE a, b", "DROP ROLE drops one role; write one DROP ROLE statement per role");
    try expectSyntaxError("SHOW GRANTS FOR", "syntax error at end of input");
}

test "SHOW TABLES, SCHEMAS, DATABASES and DESCRIBE" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    try testing.expectEqual(ast.ShowList.Kind.tables, (try parse(arena, "SHOW TABLES", &failure)).show_list.kind);
    try testing.expectEqual(ast.ShowList.Kind.schemas, (try parse(arena, "show schemas", &failure)).show_list.kind);
    try testing.expectEqual(ast.ShowList.Kind.databases, (try parse(arena, "Show Databases", &failure)).show_list.kind);
    try expectSyntaxError("SHOW TABLES x", "syntax error at or near \"x\"");
    // A quoted name is a setting.
    try testing.expectEqualStrings("tables", (try parse(arena, "SHOW \"tables\"", &failure)).show.name);
    {
        const q = (try parse(arena, "DESCRIBE s.t", &failure)).describe.query;
        const from = q.body.select.from[0].table;
        try testing.expectEqualStrings("t", from.kind.table.name.value);
        try testing.expect(q.body.select.items[0] == .star);
    }
    try testing.expectEqualStrings("x.parquet", (try parse(arena, "DESCRIBE 'x.parquet'", &failure)).describe.query.body.select.from[0].table.kind.path);
    try testing.expect((try parse(arena, "describe read_parquet('a')", &failure)).describe.query.body.select.from[0].table.kind == .function);
    try testing.expect((try parse(arena, "DESCRIBE SELECT 1", &failure)).describe.query.body == .select);
    try testing.expect((try parse(arena, "DESCRIBE VALUES (1)", &failure)).describe.query.body == .values);
    try testing.expect((try parse(arena, "DESCRIBE (SELECT 1)", &failure)).describe.query.body == .select);
    try expectSyntaxError("DESCRIBE", "syntax error at end of input");
    try expectSyntaxError("DESCRIBE t u v", "syntax error at or near \"v\"");
    // `describe` is not reserved.
    const s = try parseSelect(arena, "SELECT describe FROM (VALUES (1)) AS t(describe)");
    try testing.expectEqualStrings("describe", s.items[0].expr.expr.kind.column.name.value);
}

test "CHECKPOINT statements" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    for ([_][]const u8{ "CHECKPOINT", "checkpoint", " Checkpoint " }) |source| {
        try testing.expectEqual(std.meta.Tag(ast.Statement).checkpoint, std.meta.activeTag(try parse(arena, source, &failure)));
    }
    try expectSyntaxError("CHECKPOINT now later", "syntax error at or near \"later\"");
    {
        const st = try parse(arena, "CHECKPOINT sales", &failure);
        try testing.expectEqualStrings("sales", st.checkpoint.name.?.value);
        try testing.expectError(error.SyntaxError, parse(arena, "CHECKPOINT a b", &failure));
    }
    // `checkpoint` is not reserved: it stays a column name.
    const s = try parseSelect(arena, "SELECT checkpoint FROM (VALUES (1)) AS t(checkpoint)");
    try testing.expectEqualStrings("checkpoint", s.items[0].expr.expr.kind.column.name.value);
}

test "LOAD statements" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    for ([_][]const u8{ "LOAD 'dir/hello.sdbx'", "load 'dir/hello.sdbx'", "Load\n  'dir/hello.sdbx'" }) |source| {
        const statement = try parse(arena, source, &failure);
        try testing.expectEqualStrings("dir/hello.sdbx", statement.load.path);
    }
    const quoted = try parse(arena, "LOAD 'it''s.sdbx'", &failure);
    try testing.expectEqualStrings("it's.sdbx", quoted.load.path);
    const hint = "LOAD takes the extension file's path in single quotes, e.g. LOAD 'hello.sdbx'";
    try expectSyntaxError("LOAD hello", hint);
    try expectSyntaxError("LOAD", hint);
    try expectSyntaxError("LOAD \"hello\"", hint);
    try expectSyntaxError("LOAD 'a' 'b'", "syntax error at or near \"'b'\"");
    // `load` is not reserved: it stays a column name.
    const s = try parseSelect(arena, "SELECT load FROM (VALUES (1)) AS t(load)");
    try testing.expectEqualStrings("load", s.items[0].expr.expr.kind.column.name.value);
}

/// Renders a FROM item as a fully parenthesized string, to test structure.
fn renderFrom(w: *std.Io.Writer, item: ast.FromItem) !void {
    switch (item) {
        .table => |t| try w.writeAll(if (t.alias) |a| a.value else if (t.kind == .table) t.kind.table.name.value else "?"),
        .join => |j| {
            try w.writeByte('(');
            try renderFrom(w, j.left);
            try w.print(" {s} ", .{j.kind.keyword()});
            try renderFrom(w, j.right);
            switch (j.condition) {
                .none => {},
                .on => try w.writeAll(" ON"),
                .natural => try w.writeAll(" NATURAL"),
                .using => |names| {
                    try w.writeAll(" USING");
                    for (names) |n| try w.print(" {s}", .{n.value});
                },
            }
            try w.writeByte(')');
        },
    }
}

fn expectFrom(sql: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const s = try parseSelect(arena_state.allocator(), sql);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (s.from, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try renderFrom(&w, item);
    }
    try testing.expectEqualStrings(expected, w.buffered());
}

test "FROM lists and joins: forms, associativity, parentheses" {
    try expectFrom("SELECT * FROM a, b, c", "a, b, c");
    try expectFrom("SELECT * FROM a JOIN b ON true", "(a JOIN b ON)");
    try expectFrom("SELECT * FROM a INNER JOIN b ON true", "(a JOIN b ON)");
    try expectFrom("SELECT * FROM a LEFT JOIN b ON true LEFT OUTER JOIN c USING (x, y)", "((a LEFT JOIN b ON) LEFT JOIN c USING x y)");
    try expectFrom("SELECT * FROM a RIGHT OUTER JOIN b ON true FULL JOIN c ON true FULL OUTER JOIN d ON true", "(((a RIGHT JOIN b ON) FULL JOIN c ON) FULL JOIN d ON)");
    try expectFrom("SELECT * FROM a CROSS JOIN b NATURAL JOIN c NATURAL LEFT JOIN d", "(((a CROSS JOIN b) JOIN c NATURAL) LEFT JOIN d NATURAL)");
    try expectFrom("SELECT * FROM a NATURAL RIGHT JOIN b NATURAL FULL OUTER JOIN c NATURAL INNER JOIN d", "(((a RIGHT JOIN b NATURAL) FULL JOIN c NATURAL) JOIN d NATURAL)");
    try expectFrom("SELECT * FROM a JOIN (b JOIN c ON true) ON true", "(a JOIN (b JOIN c ON) ON)");
    try expectFrom("SELECT * FROM (a JOIN b ON true), c JOIN d ON true", "(a JOIN b ON), (c JOIN d ON)");
    try expectFrom("SELECT * FROM ((VALUES (1)) AS a JOIN (SELECT 1) b ON true)", "(a JOIN b ON)");
    try expectFrom("SELECT * FROM ((VALUES (1)) AS a)", "a");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT * FROM a JOIN b ON a.x = b.y WHERE true";
    const s = try parseSelect(arena_state.allocator(), source);
    const j = s.from[0].join;
    try testing.expectEqualStrings("a JOIN b ON a.x = b.y", j.span.text(source));
    try testing.expectEqualStrings("a.x = b.y", j.condition.on.span.text(source));
    try testing.expect(s.where != null);
    const none = try parseSelect(arena_state.allocator(), "SELECT 1");
    try testing.expectEqual(0, none.from.len);
}

test "join syntax errors" {
    try expectSyntaxError("SELECT * FROM a JOIN b", "JOIN needs an ON or USING condition");
    try expectSyntaxError("SELECT * FROM a LEFT JOIN b WHERE true", "LEFT JOIN needs an ON or USING condition");
    try expectSyntaxError("SELECT * FROM a CROSS JOIN b ON true", "CROSS JOIN takes no ON or USING condition");
    try expectSyntaxError("SELECT * FROM a NATURAL JOIN b USING (x)", "NATURAL JOIN takes no ON or USING condition");
    try expectSyntaxError("SELECT * FROM (a JOIN b ON true) AS j", "an alias on a parenthesized join is not supported");
    try expectSyntaxError("SELECT * FROM (a JOIN b ON true) j", "an alias on a parenthesized join is not supported");
    try expectSyntaxError("SELECT * FROM a JOIN b USING ()", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT * FROM a LEFT b", "syntax error at or near \"b\"");
    try expectSyntaxError("SELECT * FROM a NATURAL CROSS JOIN b", "syntax error at or near \"CROSS\"");
    try expectSyntaxError("SELECT * FROM a,", "syntax error at end of input");
    try expectSyntaxError("SELECT * FROM (a JOIN b ON true", "syntax error at end of input");
    try expectSyntaxError("SELECT * FROM a JOIN", "syntax error at end of input");
}

test "table functions: WITH ORDINALITY and LATERAL before a call (design D1 of unnest-and-series)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    {
        const s = try parseSelect(a, "SELECT * FROM unnest(l, m) WITH ORDINALITY AS u(x, y, i)");
        const f = s.from[0].table;
        try testing.expectEqualStrings("unnest", f.kind.function.name.value);
        try testing.expectEqual(@as(usize, 2), f.kind.function.args.len);
        try testing.expect(f.kind.function.ordinality);
        try testing.expectEqualStrings("u", f.alias.?.value);
        try testing.expectEqual(@as(usize, 3), f.columns.len);
    }
    {
        const s = try parseSelect(a, "SELECT * FROM t, LATERAL generate_series(1, t.x) g");
        const f = s.from[1].table;
        try testing.expectEqualStrings("generate_series", f.kind.function.name.value);
        try testing.expect(!f.kind.function.ordinality);
        try testing.expectEqualStrings("g", f.alias.?.value);
    }
    // `ordinality` and `with` are names elsewhere.
    try expectFrom("SELECT * FROM ordinality", "ordinality");
    try expectFrom("SELECT * FROM f(1) ordinality", "ordinality");
    try expectSyntaxError("SELECT * FROM unnest(l) WITH", "syntax error at or near \"WITH\"");
}

test "LATERAL: before a derived table only; otherwise a name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // After a comma and on the right of a join; VALUES stays a query.
    const s = try parseSelect(a, "SELECT * FROM t, LATERAL (SELECT t.x) AS l JOIN lateral (VALUES (1)) m(v) ON true");
    const j = s.from[1].join;
    try testing.expect(j.left.table.lateral);
    try testing.expect(j.left.table.kind == .subquery);
    try testing.expectEqualStrings("l", j.left.table.alias.?.value);
    try testing.expect(j.right.table.lateral);
    try testing.expect(j.right.table.kind == .subquery);
    try testing.expectEqualStrings("v", j.right.table.columns[0].value);
    try testing.expect(!s.from[0].table.lateral);
    // A derived table without the keyword is not LATERAL.
    const d = try parseSelect(a, "SELECT * FROM t, (SELECT 1) AS l");
    try testing.expect(!d.from[1].table.lateral);
    // Elsewhere lateral is a name: a table, an alias, a column.
    const n = try parseSelect(a, "SELECT lateral.lateral FROM lateral, (VALUES (1)) AS lateral(lateral)");
    try testing.expect(n.from[0].table.kind == .table);
    try testing.expect(!n.from[0].table.lateral);
    try testing.expectEqualStrings("lateral", n.from[1].table.alias.?.value);
    // Errors: LATERAL before anything but a query in parentheses.
    try expectSyntaxError("SELECT * FROM t, LATERAL 'f.parquet'", "LATERAL needs a subquery in parentheses, e.g. LATERAL (SELECT ...)");
    try expectSyntaxError("SELECT * FROM t, LATERAL (t JOIN u ON true)", "LATERAL needs a subquery in parentheses, e.g. LATERAL (SELECT ...)");
    try expectSyntaxError("SELECT * FROM t, LATERAL (SELECT 1", "syntax error at end of input");
}

test "WITH: column lists, MATERIALIZED hints, several CTEs, in derived tables and subqueries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "WITH a(x, y) AS (VALUES (1, 2)), b AS MATERIALIZED (SELECT x FROM a), \"C\" AS NOT MATERIALIZED (WITH d AS (SELECT 1) SELECT * FROM d) SELECT * FROM a ORDER BY 1 LIMIT 1";
    const q = try parseTestQuery(arena, source);
    try testing.expectEqual(3, q.with.len);
    try testing.expectEqualStrings("a", q.with[0].name.value);
    try testing.expectEqual(2, q.with[0].columns.len);
    try testing.expectEqualStrings("y", q.with[0].columns[1].value);
    try testing.expectEqual(null, q.with[0].materialized);
    try testing.expect(q.with[0].query.body == .values);
    try testing.expectEqual(true, q.with[1].materialized.?);
    try testing.expectEqualStrings("C", q.with[2].name.value);
    try testing.expect(q.with[2].name.quoted);
    try testing.expectEqual(false, q.with[2].materialized.?);
    try testing.expectEqual(1, q.with[2].query.with.len);
    try testing.expectEqualStrings("b AS MATERIALIZED (SELECT x FROM a)", q.with[1].span.text(source));
    // ORDER BY and LIMIT belong to the query after WITH.
    try testing.expectEqual(1, q.order_by.len);
    try testing.expect(q.limit != null);

    // Before VALUES; in a derived table (never a plain VALUES reference);
    // in a scalar subquery.
    const v = try parseTestQuery(arena, "WITH a AS (SELECT 1) VALUES (2)");
    try testing.expect(v.body == .values and v.with.len == 1);
    const d = try parseSelect(arena, "SELECT * FROM (WITH a AS (SELECT 1) VALUES (2)) AS t");
    try testing.expectEqual(1, d.from[0].table.kind.subquery.with.len);
    const j = try parseSelect(arena, "SELECT * FROM ((WITH a AS (SELECT 1) SELECT 2) AS t JOIN b ON true)");
    try testing.expect(j.from[0] == .join);
    const sub = try parseSelect(arena, "SELECT (WITH a AS (SELECT 1) SELECT * FROM a)");
    try testing.expectEqual(1, sub.items[0].expr.expr.kind.subquery.with.len);
    // `materialized` and `recursive` stay names elsewhere.
    const names = try parseSelect(arena, "SELECT 1 AS materialized, 2 AS recursive");
    try testing.expectEqualStrings("recursive", names.items[1].expr.alias.?.value);

    // `WITH RECURSIVE` sets the flag; before `AS` or `(`, `recursive` is
    // the CTE's name (design D1 of recursive-ctes).
    const r = try parseTestQuery(arena, "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT * FROM t");
    try testing.expect(r.recursive);
    try testing.expectEqualStrings("t", r.with[0].name.value);
    try testing.expect(r.with[0].query.body == .set_operation);
    const rq = try parseTestQuery(arena, "WITH RECURSIVE \"T\" AS (SELECT 1), u AS (SELECT 2) SELECT 1");
    try testing.expect(rq.recursive and rq.with.len == 2);
    try testing.expectEqualStrings("T", rq.with[0].name.value);
    const plain = try parseTestQuery(arena, "WITH t AS (SELECT 1) SELECT 1");
    try testing.expect(!plain.recursive);
    const named = try parseTestQuery(arena, "WITH recursive AS (SELECT 1) SELECT * FROM recursive");
    try testing.expect(!named.recursive);
    try testing.expectEqualStrings("recursive", named.with[0].name.value);
    const columns = try parseTestQuery(arena, "WITH recursive(x) AS (SELECT 1) SELECT x FROM recursive");
    try testing.expect(!columns.recursive);
    try testing.expectEqualStrings("recursive", columns.with[0].name.value);
    const both = try parseTestQuery(arena, "WITH RECURSIVE recursive AS (SELECT 1) SELECT 1");
    try testing.expect(both.recursive);
    try testing.expectEqualStrings("recursive", both.with[0].name.value);
    const rsub = try parseSelect(arena, "SELECT (WITH RECURSIVE t AS (SELECT 1) SELECT * FROM t)");
    try testing.expect(rsub.items[0].expr.expr.kind.subquery.recursive);
    // `FETCH` is remembered for messages.
    try testing.expect((try parseTestQuery(arena, "SELECT 1 FETCH FIRST ROW ONLY")).fetch);
    try testing.expect(!(try parseTestQuery(arena, "SELECT 1 LIMIT 1")).fetch);
    try expectSyntaxError("WITH RECURSIVE t AS SELECT 1", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("WITH t (SELECT 1) SELECT 1", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("WITH t AS SELECT 1 SELECT 1", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("WITH t AS (SELECT 1)", "syntax error at end of input");
    try expectSyntaxError("WITH t AS (SELECT 1),", "syntax error at end of input");
    try expectSyntaxError("WITH AS (SELECT 1) SELECT 1", "syntax error at or near \"AS\"");
    try expectSyntaxError("WITH t AS NOT (SELECT 1) SELECT 1", "syntax error at or near \"NOT\"");
    try expectSyntaxError("WITH t() AS (SELECT 1) SELECT 1", "syntax error at or near \")\"");
    try expectSyntaxError("WITH t AS (SELECT 1) LOAD 'x'", "syntax error at or near \"LOAD\"");
}

test "subqueries: scalar, EXISTS, IN, quantified; precedence" {
    try expectExpr("(SELECT 1)", "(subquery)");
    try expectExpr("(VALUES (1)) + 1", "((subquery) + 1)");
    try expectExpr("-(SELECT 1) * 2", "((neg (subquery)) * 2)");
    try expectExpr("((SELECT 1))", "(subquery)");
    try expectExpr("EXISTS (SELECT 1) AND NOT EXISTS (VALUES (1))", "(EXISTS(subquery) AND (not EXISTS(subquery)))");
    try expectExpr("x IN (SELECT 1) OR y NOT IN (WITH a AS (SELECT 1) SELECT * FROM a)", "((x IN subquery) OR (y NOT IN subquery))");
    try expectExpr("x + 1 IN (SELECT 1) = true", "(((x + 1) IN subquery) = TRUE)");
    try expectExpr("x > ANY (SELECT 1) AND y = ALL (VALUES (1))", "((x > ANY subquery) AND (y = ALL subquery))");
    try expectExpr("x + 1 <> SOME (SELECT 1)", "((x + 1) <> ANY subquery)");
    try expectExpr("NOT x <= all (SELECT 1)", "(not (x <= ALL subquery))");
    try expectExpr("x = ANY (SELECT 1) IS NULL", "((x = ANY subquery) IS NULL)");
    // Not followed by a query: names and calls as before.
    try expectExpr("exists", "exists");
    try expectExpr("exists(1)", "exists(1)");
    try expectExpr("any + some", "(any + some)");
    try expectExpr("any(x)", "any(x)");
    try expectExpr("x < some", "(x < some)");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT x NOT IN ( SELECT 1 ), 2 >= ALL (SELECT 3), ( SELECT 4 ), EXISTS ( SELECT 5 )";
    const s = try parseSelect(arena_state.allocator(), source);
    try testing.expectEqualStrings("x NOT IN ( SELECT 1 )", s.items[0].expr.expr.span.text(source));
    const q = s.items[1].expr.expr.kind.quantified;
    try testing.expect(q.all);
    try testing.expectEqual(ast.BinaryOp.ge, q.op);
    try testing.expectEqualStrings("2 >= ALL (SELECT 3)", s.items[1].expr.expr.span.text(source));
    try testing.expectEqualStrings("( SELECT 4 )", s.items[2].expr.expr.span.text(source));
    try testing.expectEqualStrings("EXISTS ( SELECT 5 )", s.items[3].expr.expr.span.text(source));

    try expectSyntaxError("SELECT 1 = ANY (1, 2)", "ANY needs a subquery in parentheses, e.g. x = ANY (SELECT ...)");
    try expectSyntaxError("SELECT 1 < some (1)", "SOME needs a subquery in parentheses, e.g. x < SOME (SELECT ...)");
    try expectSyntaxError("SELECT 1 < some 1", "syntax error at or near \"1\"");
    try expectSyntaxError("SELECT 1 = ALL 1", "ALL needs a subquery in parentheses, e.g. x = ALL (SELECT ...)");
    try expectSyntaxError("SELECT 1 + ANY (SELECT 1)", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("SELECT (SELECT 1", "syntax error at end of input");
    try expectSyntaxError("SELECT (SELECT 1) AS", "syntax error at end of input");
    try expectSyntaxError("SELECT 1 IN (SELECT 1, )", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT EXISTS (SELECT 1", "syntax error at end of input");
    try expectSyntaxError("SELECT (SELECT 1 ORDER BY 1 UNION SELECT 2)", "UNION cannot follow ORDER BY, LIMIT, OFFSET or FETCH; put the query before it in parentheses");
}

/// The tree of a query's set operations: `(l OP r)` per operation, `[q]`
/// for a parenthesized query under clauses, `+` after a query with
/// `WITH`, `ORDER BY` or `LIMIT`; a `SELECT` shows its first item.
fn renderSet(w: *std.Io.Writer, source: []const u8, q: *const ast.Query) !void {
    switch (q.body) {
        .select => |sel| try w.writeAll(sel.items[0].expr.expr.span.text(source)),
        .values => try w.writeAll("VALUES"),
        .set_operation => |so| {
            try w.writeAll("(");
            try renderSet(w, source, so.left);
            try w.print(" {s}{s}{s} ", .{ so.op.keyword(), if (so.all) " ALL" else "", if (so.by_name) " BY NAME" else "" });
            try renderSet(w, source, so.right);
            try w.writeAll(")");
        },
        .query => |inner| {
            try w.writeAll("[");
            try renderSet(w, source, inner);
            try w.writeAll("]");
        },
    }
    if (!Parser.plainQuery(q)) try w.writeAll("+");
}

fn expectSet(source: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const q = try parseTestQuery(arena_state.allocator(), source);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try renderSet(&w, source, &q);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "set operations: precedence, associativity, parentheses" {
    try expectSet("SELECT 1 UNION SELECT 2 INTERSECT SELECT 3", "(1 UNION (2 INTERSECT 3))");
    try expectSet("SELECT 1 INTERSECT SELECT 2 UNION SELECT 3", "((1 INTERSECT 2) UNION 3)");
    try expectSet("SELECT 1 UNION ALL SELECT 2 EXCEPT SELECT 3", "((1 UNION ALL 2) EXCEPT 3)");
    try expectSet("SELECT 1 EXCEPT SELECT 2 UNION SELECT 3", "((1 EXCEPT 2) UNION 3)");
    try expectSet("SELECT 1 INTERSECT ALL SELECT 2 INTERSECT SELECT 3", "((1 INTERSECT ALL 2) INTERSECT 3)");
    try expectSet("(SELECT 1 UNION SELECT 2) INTERSECT SELECT 3", "((1 UNION 2) INTERSECT 3)");
    try expectSet("SELECT 1 UNION DISTINCT SELECT 2", "(1 UNION 2)");
    try expectSet("SELECT 1 EXCEPT DISTINCT VALUES (2)", "(1 EXCEPT VALUES)");
    try expectSet("SELECT 1 UNION ALL BY NAME SELECT 2 UNION BY NAME SELECT 3", "((1 UNION ALL BY NAME 2) UNION BY NAME 3)");
    // ORDER BY and LIMIT after the last operand belong to the whole query.
    try expectSet("SELECT 1 UNION SELECT 2 ORDER BY 1 LIMIT 1", "(1 UNION 2)+");
    try expectSet("(SELECT 1 ORDER BY 1 LIMIT 1) UNION ALL (SELECT 2)", "(1+ UNION ALL 2)");
    // Parentheses collapse unless outer clauses apply to them.
    try expectSet("((SELECT 1))", "1");
    try expectSet("((SELECT 1 ORDER BY 1))", "1+");
    try expectSet("(SELECT 1 LIMIT 1) ORDER BY 1", "[1+]+");
    try expectSet("(SELECT 1) ORDER BY 1", "1+");
    try expectSet("WITH a AS (SELECT 1) (SELECT 2 UNION SELECT 3)", "(2 UNION 3)+");
    try expectSet("WITH a AS (SELECT 1) (WITH b AS (SELECT 2) SELECT 3)", "[3+]+");
    try expectSet("SELECT (SELECT 1 UNION SELECT 2) FROM (SELECT 3 INTERSECT (SELECT 4)) AS t", "(SELECT 1 UNION SELECT 2)");
    // MINUS is a column alias, not EXCEPT.
    try expectSyntaxError("SELECT 1 MINUS SELECT 2", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("SELECT 1 INTERSECT BY NAME SELECT 1", "BY NAME is only supported with UNION");
    try expectSyntaxError("SELECT 1 EXCEPT ALL BY NAME SELECT 1", "BY NAME is only supported with UNION");
    try expectSyntaxError("SELECT 1 UNION BY SELECT 1", "syntax error at or near \"SELECT\"");
    try expectSyntaxError("SELECT 1 ORDER BY 1 UNION SELECT 2", "UNION cannot follow ORDER BY, LIMIT, OFFSET or FETCH; put the query before it in parentheses");
    try expectSyntaxError("SELECT 1 LIMIT 1 intersect SELECT 2", "INTERSECT cannot follow ORDER BY, LIMIT, OFFSET or FETCH; put the query before it in parentheses");
    try expectSyntaxError("SELECT 1 OFFSET 1 ROWS EXCEPT SELECT 2", "EXCEPT cannot follow ORDER BY, LIMIT, OFFSET or FETCH; put the query before it in parentheses");
    try expectSyntaxError("SELECT (1 UNION SELECT 2)", "syntax error at or near \"UNION\"");
    try expectSyntaxError("SELECT 1 UNION", "syntax error at end of input");
    try expectSyntaxError("SELECT * FROM ((SELECT 1) UNION SELECT 2) AS t", "syntax error at or near \"UNION\"");
    try expectSyntaxError("(SELECT 1", "syntax error at end of input");
}

const split = @import("split.zig");

test "window calls: OVER, PARTITION BY, ORDER BY, spans; over reserved" {
    try expectExpr("sum(x) OVER ()", "sum(x) OVER ()");
    try expectExpr("row_number() over (partition by a, b + 1 order by c desc nulls first, d)", "row_number() OVER (PARTITION BY a, (b + 1) ORDER BY c DESC NULLS FIRST, d)");
    try expectExpr("count(DISTINCT x) OVER (ORDER BY y NULLS LAST)", "count(DISTINCT x) OVER (ORDER BY y NULLS LAST)");
    try expectExpr("lag(x, 1) OVER (PARTITION BY g) + 1", "(lag(x, 1) OVER (PARTITION BY g) + 1)");
    // The window words are names elsewhere.
    try expectExpr("partition + rows + range + groups", "(((partition + rows) + range) + groups)");
    try expectExpr("sum(x) OVER (ORDER BY rows)", "sum(x) OVER (ORDER BY rows)");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT sum(x)  OVER ( ORDER BY x ) AS s, \"over\"";
    const s = try parseSelect(arena_state.allocator(), source);
    const e = s.items[0].expr.expr;
    try testing.expectEqualStrings("sum(x)  OVER ( ORDER BY x )", e.span.text(source));
    try testing.expectEqualStrings("OVER ( ORDER BY x )", e.kind.call.over.?.span.text(source));
    try testing.expectEqualStrings("over", s.items[1].expr.expr.kind.column.name.value);

    try expectSyntaxError("SELECT 1 over", "syntax error at or near \"over\"");
    try expectSyntaxError("SELECT 1 AS over", "syntax error at or near \"over\"");
    try expectSyntaxError("SELECT sum(x) OVER", "syntax error at end of input");
    try expectSyntaxError("SELECT sum(x) OVER (PARTITION x)", "syntax error at or near \"x\"");
    try expectSyntaxError("SELECT sum(x) OVER (ORDER BY x", "syntax error at end of input");
}

test "named windows: OVER name, a base inside the parentheses, the WINDOW clause" {
    try expectExpr("sum(x) OVER w", "sum(x) OVER w");
    try expectExpr("sum(x) OVER \"W\"", "sum(x) OVER W");
    try expectExpr("sum(x) OVER (w)", "sum(x) OVER (w)");
    try expectExpr("sum(x) OVER (w ORDER BY y)", "sum(x) OVER (w ORDER BY y)");
    try expectExpr("sum(x) OVER (w ROWS 1 PRECEDING)", "sum(x) OVER (w ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)");
    // A window called like a frame word must be quoted.
    try expectExpr("sum(x) OVER (\"rows\" PARTITION BY y)", "sum(x) OVER (rows PARTITION BY y)");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "SELECT sum(x) OVER  w FROM t GROUP BY x HAVING true WINDOW w AS (ORDER BY x), v AS ( w ROWS 2 PRECEDING ) ORDER BY 1";
    const q = try parseTestQuery(arena, source);
    const s = q.body.select;
    try testing.expectEqualStrings("sum(x) OVER  w", s.items[0].expr.expr.span.text(source));
    const o = s.items[0].expr.expr.kind.call.over.?;
    try testing.expect(o.named_only);
    try testing.expectEqualStrings("w", o.base.?.value);
    try testing.expectEqualStrings("OVER  w", o.span.text(source));
    try testing.expectEqual(2, s.windows.len);
    try testing.expectEqualStrings("w", s.windows[0].name.value);
    try testing.expectEqualStrings("(ORDER BY x)", s.windows[0].over.span.text(source));
    try testing.expect(s.windows[0].over.base == null);
    try testing.expectEqualStrings("w", s.windows[1].over.base.?.value);
    try testing.expect(!s.windows[1].over.named_only);
    try testing.expectEqualStrings("ROWS 2 PRECEDING", s.windows[1].over.frame.?.span.text(source));
    try testing.expectEqual(1, q.order_by.len);

    try expectSyntaxError("SELECT x FROM t WINDOW w", "syntax error at end of input");
    try expectSyntaxError("SELECT x FROM t WINDOW w AS ORDER BY x", "syntax error at or near \"ORDER\"");
    try expectSyntaxError("SELECT x FROM t WINDOW AS ()", "syntax error at or near \"AS\"");
    try expectSyntaxError("SELECT x FROM t WINDOW w AS () HAVING true", "syntax error at or near \"HAVING\"");
    try expectSyntaxError("SELECT sum(x) OVER FROM t", "syntax error at or near \"FROM\"");
}

test "DISTINCT ON and QUALIFY: keys, clause order, spans" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "SELECT DISTINCT ON ( g, x  % 2 ) g FROM t GROUP BY g HAVING true WINDOW w AS () QUALIFY  rank() OVER w = 1 ORDER BY 1";
    const q = try parseTestQuery(arena, source);
    const s = q.body.select;
    try testing.expect(!s.distinct);
    try testing.expectEqual(2, s.distinct_on.len);
    try testing.expectEqualStrings("g", s.distinct_on[0].span.text(source));
    try testing.expectEqualStrings("x  % 2", s.distinct_on[1].span.text(source));
    try testing.expectEqualStrings("rank() OVER w = 1", s.qualify.?.span.text(source));
    try testing.expectEqual(1, q.order_by.len);

    const d = try parseSelect(arena, "SELECT DISTINCT x FROM t");
    try testing.expect(d.distinct and d.distinct_on.len == 0 and d.qualify == null);

    try expectSyntaxError("SELECT DISTINCT ON () g FROM t", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT DISTINCT ON g FROM t", "syntax error at or near \"g\"");
    try expectSyntaxError("SELECT g FROM t QUALIFY true HAVING true", "syntax error at or near \"HAVING\"");
    try expectSyntaxError("SELECT g FROM t QUALIFY true WINDOW w AS ()", "syntax error at or near \"WINDOW\"");
    try expectSyntaxError("SELECT g FROM t QUALIFY", "syntax error at end of input");
}

test "star modifiers: EXCLUDE and REPLACE, spans, the words as names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "SELECT * EXCLUDE (a, t.b, \"C\") REPLACE (x  + 1 AS x, 'q' AS \"Y\"), t.* EXCLUDE c REPLACE upper(d) AS d, u.* FROM t";
    const s = try parseSelect(arena, source);
    const star = s.items[0].star;
    try testing.expectEqualStrings("*", star.span.text(source));
    try testing.expectEqual(3, star.modifiers.exclude.len);
    try testing.expectEqualStrings("a", star.modifiers.exclude[0].name.value);
    try testing.expect(star.modifiers.exclude[0].qualifier == null);
    try testing.expectEqualStrings("t", star.modifiers.exclude[1].qualifier.?.value);
    try testing.expectEqualStrings("t.b", star.modifiers.exclude[1].span.text(source));
    try testing.expect(star.modifiers.exclude[2].name.quoted);
    try testing.expectEqual(2, star.modifiers.replace.len);
    try testing.expectEqualStrings("x  + 1 AS x", star.modifiers.replace[0].span.text(source));
    try testing.expectEqualStrings("x  + 1", star.modifiers.replace[0].expr.span.text(source));
    try testing.expectEqualStrings("Y", star.modifiers.replace[1].name.name.value);
    const qs = s.items[1].qualified_star;
    try testing.expectEqualStrings("t.*", qs.span.text(source));
    try testing.expectEqual(1, qs.modifiers.exclude.len);
    try testing.expectEqualStrings("c", qs.modifiers.exclude[0].name.value);
    try testing.expectEqual(1, qs.modifiers.replace.len);
    try testing.expectEqualStrings("upper(d)", qs.modifiers.replace[0].expr.span.text(source));
    try testing.expectEqual(0, s.items[2].qualified_star.modifiers.exclude.len);
    try testing.expectEqual(0, s.items[2].qualified_star.modifiers.replace.len);

    // The words stay names, and replace(...) a call.
    const names_source = "SELECT exclude, replace, 1 AS exclude, 2 replace, replace('a', 'b', 'c') FROM t";
    const names = try parseSelect(arena, names_source);
    try testing.expectEqualStrings("exclude", names.items[0].expr.expr.kind.column.name.value);
    try testing.expectEqualStrings("replace", names.items[1].expr.expr.kind.column.name.value);
    try testing.expectEqualStrings("exclude", names.items[2].expr.alias.?.value);
    try testing.expectEqualStrings("replace", names.items[3].expr.alias.?.value);
    try testing.expectEqualStrings("replace", names.items[4].expr.expr.kind.call.name.value);

    try expectSyntaxError("SELECT * REPLACE (1 x) FROM t", "syntax error at or near \"x\"");
    try expectSyntaxError("SELECT * REPLACE (x + 1 AS x) EXCLUDE (g) FROM t", "syntax error at or near \"EXCLUDE\"");
    try expectSyntaxError("SELECT * EXCLUDE () FROM t", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT * EXCLUDE FROM t", "syntax error at or near \"EXCLUDE\"");
    try expectSyntaxError("SELECT * AS s FROM t", "syntax error at or near \"AS\"");
}

test "window frames: units, bounds, exclusions, spans and order errors" {
    try expectExpr("sum(x) OVER (ORDER BY x ROWS UNBOUNDED PRECEDING)", "sum(x) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)");
    try expectExpr("sum(x) OVER (range current row)", "sum(x) OVER (RANGE BETWEEN CURRENT ROW AND CURRENT ROW)");
    try expectExpr("sum(x) OVER (PARTITION BY g GROUPS 2 PRECEDING)", "sum(x) OVER (PARTITION BY g GROUPS BETWEEN 2 PRECEDING AND CURRENT ROW)");
    try expectExpr("sum(x) OVER (ROWS BETWEEN 1 + 1 PRECEDING AND 3 FOLLOWING)", "sum(x) OVER (ROWS BETWEEN (1 + 1) PRECEDING AND 3 FOLLOWING)");
    try expectExpr("sum(x) OVER (ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING)", "sum(x) OVER (ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING)");
    try expectExpr("sum(x) OVER (ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING)", "sum(x) OVER (ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING)");
    try expectExpr("sum(x) OVER (ROWS BETWEEN (SELECT 1) PRECEDING AND CURRENT ROW)", "sum(x) OVER (ROWS BETWEEN (subquery) PRECEDING AND CURRENT ROW)");
    try expectExpr("sum(x) OVER (ROWS 1 PRECEDING EXCLUDE CURRENT ROW)", "sum(x) OVER (ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE CURRENT ROW)");
    try expectExpr("sum(x) OVER (ROWS 1 PRECEDING exclude group)", "sum(x) OVER (ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE GROUP)");
    try expectExpr("sum(x) OVER (ROWS 1 PRECEDING EXCLUDE TIES)", "sum(x) OVER (ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE TIES)");
    try expectExpr("sum(x) OVER (ROWS 1 PRECEDING EXCLUDE NO OTHERS)", "sum(x) OVER (ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)");
    // The frame words are names elsewhere.
    try expectExpr("unbounded + preceding + current + exclude + ties", "((((unbounded + preceding) + current) + exclude) + ties)");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT sum(x) OVER (ORDER BY x GROUPS BETWEEN 2 PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE TIES)";
    const s = try parseSelect(arena_state.allocator(), source);
    const f = s.items[0].expr.expr.kind.call.over.?.frame.?;
    try testing.expectEqual(.groups, f.units);
    try testing.expectEqual(.ties, f.exclude);
    try testing.expectEqualStrings("GROUPS BETWEEN 2 PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE TIES", f.span.text(source));
    try testing.expectEqualStrings("2 PRECEDING", f.start.span.text(source));
    try testing.expectEqualStrings("2", f.start.offset.?.span.text(source));
    try testing.expectEqualStrings("UNBOUNDED FOLLOWING", f.end.span.text(source));

    try expectSyntaxError("SELECT sum(x) OVER (ROWS UNBOUNDED FOLLOWING)", "frame start cannot be UNBOUNDED FOLLOWING");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED PRECEDING)", "frame end cannot be UNBOUNDED PRECEDING");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS BETWEEN CURRENT ROW AND 1 PRECEDING)", "frame starting from current row cannot have preceding rows");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS 1 FOLLOWING)", "frame starting from following row cannot end with current row");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS BETWEEN 1 FOLLOWING AND CURRENT ROW)", "frame starting from following row cannot end with current row");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS BETWEEN 1 FOLLOWING AND 1 PRECEDING)", "frame starting from following row cannot have preceding rows");
    try expectSyntaxError("SELECT sum(x) OVER (ORDER BY x EXCLUDE CURRENT ROW)", "syntax error at or near \"EXCLUDE\"");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS 1)", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS BETWEEN 1 PRECEDING)", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS CURRENT ROW EXCLUDE)", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS CURRENT ROW EXCLUDE NO)", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT sum(x) OVER (ROWS 1 PRECEDING ORDER BY x)", "syntax error at or near \"ORDER\"");
}

test "IGNORE NULLS and RESPECT NULLS in both places" {
    try expectExpr("lag(x IGNORE NULLS) OVER ()", "lag(x) IGNORE NULLS OVER ()");
    try expectExpr("lag(x, 1, 0 respect nulls) OVER ()", "lag(x, 1, 0) RESPECT NULLS OVER ()");
    try expectExpr("lag(x) IGNORE NULLS OVER w", "lag(x) IGNORE NULLS OVER w");
    try expectExpr("first_value(x) RESPECT NULLS", "first_value(x) RESPECT NULLS");
    // Without NULLS after it, the word is a name (an alias here).
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT lag(x) ignore, lag(y) IGNORE NULLS OVER () AS b";
    const s = try parseSelect(arena_state.allocator(), source);
    try testing.expectEqualStrings("ignore", s.items[0].expr.alias.?.value);
    try testing.expectEqual(.default, s.items[0].expr.expr.kind.call.nulls);
    try testing.expectEqualStrings("lag(y) IGNORE NULLS OVER ()", s.items[1].expr.expr.span.text(source));
    try testing.expectEqual(.ignore, s.items[1].expr.expr.kind.call.nulls);

    try expectSyntaxError("SELECT lag(x IGNORE NULLS) IGNORE NULLS OVER ()", "IGNORE NULLS or RESPECT NULLS is given twice");
    try expectSyntaxError("SELECT lag(x RESPECT NULLS) RESPECT NULLS", "IGNORE NULLS or RESPECT NULLS is given twice");
    try expectSyntaxError("SELECT lag(x IGNORE NULLS, 1) OVER ()", "syntax error at or near \",\"");
}

test "LIKE and ILIKE: precedence, NOT and ESCAPE" {
    try expectExpr("x LIKE 'a%'", "(x LIKE 'a%')");
    try expectExpr("x NOT ILIKE 'a%' ESCAPE '!'", "(x NOT ILIKE 'a%' ESCAPE '!')");
    try expectExpr("x LIKE 'a%' = true", "((x LIKE 'a%') = TRUE)");
    try expectExpr("NOT x LIKE 'a'", "(not (x LIKE 'a'))");
    try expectExpr("'a' || 'b' LIKE 'a' || '%'", "(('a' || 'b') LIKE ('a' || '%'))");
    try expectExpr("x LIKE 'a' AND y ilike 'b' escape ''", "((x LIKE 'a') AND (y ILIKE 'b' ESCAPE ''))");
    try expectExpr("x LIKE y ESCAPE e || 'z'", "(x LIKE y ESCAPE (e || 'z'))");
    try expectSyntaxError("SELECT x LIKE", "syntax error at end of input");
    try expectSyntaxError("SELECT x LIKE 'a' ESCAPE", "syntax error at end of input");
}

test "regular expression operators and SIMILAR TO" {
    try expectExpr("x ~ 'a'", "(x ~ 'a')");
    try expectExpr("x !~* 'a'", "(x !~* 'a')");
    try expectExpr("'a' || 'b' ~ 'ab' || 'c'", "((('a' || 'b') ~ 'ab') || 'c')");
    try expectExpr("x ~ 'a' = true", "((x ~ 'a') = TRUE)");
    try expectExpr("x + 1 ~ y", "((x + 1) ~ y)");
    try expectExpr("x NOT SIMILAR TO 'a%' ESCAPE '#'", "(x NOT SIMILAR TO 'a%' ESCAPE '#')");
    try expectExpr("x similar to 'a' AND y", "((x SIMILAR TO 'a') AND y)");
    try expectSyntaxError("SELECT x ~", "syntax error at end of input");
    try expectSyntaxError("SELECT x SIMILAR 'a'", "syntax error at or near \"'a'\"");
}

test "lists: literals, ARRAY[, subscripts, slices and T[] type names (design D1, D3, D5 of list-values)" {
    try expectExpr("[1, 2, x]", "list_value(1, 2, x)");
    try expectExpr("[]", "list_value()");
    try expectExpr("[[1], []]", "list_value(list_value(1), list_value())");
    try expectExpr("ARRAY[1, 2]", "list_value(1, 2)");
    try expectExpr("array", "array");
    try expectExpr("array + 1", "(array + 1)");
    try expectExpr("l[1]", "list_extract(l, 1)");
    try expectExpr("l[i + 1][2]", "list_extract(list_extract(l, (i + 1)), 2)");
    try expectExpr("l[2:3]", "list_slice(l, 2, 3)");
    try expectExpr("l[2:]", "list_slice(l, 2, (neg 1))");
    try expectExpr("l[:-2]", "list_slice(l, 1, (neg 2))");
    try expectExpr("f(x)[1]", "list_extract(f(x), 1)");
    try expectExpr("[1, 2][1]", "list_extract(list_value(1, 2), 1)");
    // A subscript binds tighter than `::` and arithmetic.
    try expectExpr("l[1]::INTEGER", "CAST(list_extract(l, 1) AS INTEGER)");
    try expectExpr("-l[1] * 2", "((neg list_extract(l, 1)) * 2)");
    try expectExpr("CAST(x AS INTEGER[])", "CAST(x AS INTEGER[])");
    try expectExpr("x::DECIMAL(4,2)[][]", "CAST(x AS DECIMAL(4,2)[][])");
    try expectSyntaxError("SELECT l[1", "syntax error at end of input");
    try expectSyntaxError("SELECT [1, 2", "syntax error at end of input");
}

test "special call forms become ordinary calls" {
    try expectExpr("substring('hello' FROM 2 FOR 3)", "substring('hello', 2, 3)");
    try expectExpr("substring(s FROM 2)", "substring(s, 2)");
    try expectExpr("substring(s FOR 2)", "substring(s, 1, 2)");
    try expectExpr("substring(s FOR 2 FROM 3)", "substring(s, 3, 2)");
    try expectExpr("substring(s, 2, 3)", "substring(s, 2, 3)");
    try expectExpr("position('l' IN 'hello')", "strpos('hello', 'l')");
    try expectExpr("position(a || b IN s || t)", "strpos((s || t), (a || b))");
    try expectExpr("position(x)", "position(x)");
    try expectExpr("position(x = 1, y)", "position((x = 1), y)");
    try expectExpr("trim(BOTH 'x' FROM s)", "btrim(s, 'x')");
    try expectExpr("trim(LEADING FROM s)", "ltrim(s)");
    try expectExpr("trim(trailing 'ab' from s)", "rtrim(s, 'ab')");
    try expectExpr("trim('ab' FROM s)", "btrim(s, 'ab')");
    try expectExpr("trim(FROM s)", "btrim(s)");
    try expectExpr("trim(s)", "trim(s)");
    try expectExpr("trim(both)", "trim(both)");
    try expectExpr("trim(leading || 'x')", "trim((leading || 'x'))");
    try expectExpr("overlay(s PLACING 'XX' FROM 2 FOR 3)", "overlay(s, 'XX', 2, 3)");
    try expectExpr("overlay(s placing r from 2)", "overlay(s, r, 2)");
    try expectExpr("left('abc', 2)", "left('abc', 2)");
    try expectExpr("RIGHT(s, 2) || left(s, 1)", "(RIGHT(s, 2) || left(s, 1))");
    try expectSyntaxError("SELECT trim(LEADING 'x' s)", "syntax error at or near \"s\"");
    try expectSyntaxError("SELECT overlay(s PLACING 'x')", "syntax error at or near \")\"");

    // Column names keep the written text; `left join` still parses.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const source = "SELECT substring('hello' FROM 2 FOR 3) FROM a LEFT JOIN b ON true RIGHT JOIN c ON true";
    const s = try parseSelect(arena_state.allocator(), source);
    try testing.expectEqualStrings("substring('hello' FROM 2 FOR 3)", s.items[0].expr.expr.span.text(source));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    // Splitting and parsing arbitrary text must fail cleanly, never panic or leak.
    const statements = try split.split(testing.allocator, input);
    defer testing.allocator.free(statements);
    for (statements) |s| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var failure: Failure = .{};
        _ = parse(arena_state.allocator(), s.text(input), &failure) catch |err| switch (err) {
            error.SyntaxError => continue,
            else => |e| return e,
        };
    }
}

test "grouping elements: ROLLUP, CUBE, GROUPING SETS, lists and expressions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "SELECT 1 FROM t GROUP BY a, (), (b), (b, c), (a + b) * 2, (a), ROLLUP (a, (b, c)), CUBE (a, ()), GROUPING SETS ((), a, ROLLUP (b), GROUPING SETS ((a, b)))";
    const g = (try parseSelect(arena, source)).group_by.elements;
    try testing.expectEqual(9, g.len);
    try testing.expectEqualStrings("a", g[0].expr.kind.column.name.value);
    try testing.expectEqual(0, g[1].list.len);
    try testing.expectEqual(1, g[2].list.len);
    try testing.expectEqual(2, g[3].list.len);
    try testing.expectEqualStrings("(a + b) * 2", g[4].expr.span.text(source));
    try testing.expectEqual(1, g[5].list.len);
    const r = g[6].rollup;
    try testing.expectEqual(2, r.len);
    try testing.expectEqualStrings("a", r[0].expr.kind.column.name.value);
    try testing.expectEqual(2, r[1].list.len);
    try testing.expectEqual(0, g[7].cube[1].list.len);
    const sets = g[8].sets;
    try testing.expectEqual(4, sets.len);
    try testing.expectEqual(0, sets[0].list.len);
    try testing.expect(sets[1] == .expr);
    try testing.expectEqual(1, sets[2].rollup.len);
    try testing.expectEqual(2, sets[3].sets[0].list.len);

    // The words stay names where they cannot start the forms.
    const names = (try parseSelect(arena, "SELECT rollup, cube FROM t GROUP BY rollup, cube + 1, grouping, sets HAVING true")).group_by.elements;
    try testing.expectEqual(4, names.len);
    try testing.expectEqualStrings("rollup", names[0].expr.kind.column.name.value);
    try testing.expectEqualStrings("cube + 1", names[1].expr.span.text("SELECT rollup, cube FROM t GROUP BY rollup, cube + 1, grouping, sets HAVING true"));
    try testing.expectEqualStrings("grouping", names[2].expr.kind.column.name.value);
    // `grouping(x)` is a call; a parenthesized query is an expression.
    const call = (try parseSelect(arena, "SELECT 1 FROM t GROUP BY grouping(x), (SELECT 1)")).group_by.elements;
    try testing.expect(call[0].expr.kind == .call);
    try testing.expect(call[1].expr.kind == .subquery);
    // A list before a later clause, a set operator or the end of a subquery.
    // Nested lists are flattened into the list around them.
    const nested = (try parseSelect(arena, "SELECT 1 FROM t GROUP BY GROUPING SETS (((a, b)), (a, (b, (c))))")).group_by.elements[0].sets;
    try testing.expectEqual(2, nested[0].list.len);
    try testing.expectEqual(3, nested[1].list.len);
    try expectSyntaxError("SELECT 1 FROM t GROUP BY (a, ())", "syntax error at or near \")\"");
    const before = try parseTestQuery(arena, "SELECT * FROM (SELECT 1 FROM t GROUP BY (a, b)) AS s GROUP BY (a) ORDER BY 1");
    try testing.expectEqual(1, before.body.select.group_by.elements[0].list.len);
    try testing.expectEqual(2, before.body.select.from[0].table.kind.subquery.body.select.group_by.elements[0].list.len);

    try expectSyntaxError("SELECT 1 FROM t GROUP BY ROLLUP (GROUPING SETS (a))", "syntax error at or near \"SETS\"");
    try expectSyntaxError("SELECT 1 FROM t GROUP BY ROLLUP ()", "syntax error at or near \")\"");
    try expectSyntaxError("SELECT 1 FROM t GROUP BY (a, b) + 1", "syntax error at or near \",\"");
}

test "GROUP BY ALL and ORDER BY ALL stand alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "SELECT a FROM t GROUP BY ALL HAVING true ORDER BY ALL DESC NULLS FIRST LIMIT 1";
    const q = try parseTestQuery(arena, source);
    try testing.expectEqualStrings("ALL", q.body.select.group_by.all.text(source));
    const o = q.order_all.?;
    try testing.expect(o.descending);
    try testing.expectEqual(true, o.nulls_first.?);
    try testing.expectEqualStrings("ALL DESC NULLS FIRST", o.span.text(source));
    try testing.expectEqual(0, q.order_by.len);
    const plain = try parseTestQuery(arena, "VALUES (1) ORDER BY ALL");
    try testing.expect(!plain.order_all.?.descending);
    try testing.expectEqual(null, plain.order_all.?.nulls_first);
    // A parenthesized query keeps its ORDER BY ALL under outer clauses.
    const inner = try parseTestQuery(arena, "(SELECT 1 ORDER BY ALL) LIMIT 1");
    try testing.expect(inner.body.query.order_all != null);
    const sub = try parseTestQuery(arena, "SELECT * FROM (SELECT a FROM t GROUP BY ALL) AS s");
    try testing.expect(sub.body.select.from[0].table.kind.subquery.body.select.group_by == .all);

    try expectSyntaxError("SELECT a FROM t GROUP BY ALL, a", "GROUP BY ALL cannot be combined with other grouping elements");
    try expectSyntaxError("SELECT a FROM t GROUP BY ALL a", "GROUP BY ALL cannot be combined with other grouping elements");
    try expectSyntaxError("SELECT a FROM t GROUP BY ALL ROLLUP (a)", "GROUP BY ALL cannot be combined with other grouping elements");
    try expectSyntaxError("SELECT a FROM t ORDER BY ALL, a", "ORDER BY ALL cannot be combined with other sort keys");
    try expectSyntaxError("SELECT a FROM t ORDER BY a, ALL", "syntax error at or near \"ALL\"");
}

test "FILTER clause of calls" {
    try expectExpr("count(*) FILTER (WHERE x > 1)", "count(*) FILTER (WHERE (x > 1))");
    try expectExpr("sum(DISTINCT x) filter (where y) OVER (ORDER BY x)", "sum(DISTINCT x) FILTER (WHERE y) OVER (ORDER BY x)");
    try expectExpr("lag(x) IGNORE NULLS FILTER (WHERE y) OVER ()", "lag(x) IGNORE NULLS FILTER (WHERE y) OVER ()");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "SELECT count(*)  FILTER ( WHERE x > 1 ) , count(*) filter, sum(x) FILTER (WHERE y) OVER  () FROM t";
    const s = try parseSelect(arena, source);
    const e = s.items[0].expr.expr;
    try testing.expectEqualStrings("count(*)  FILTER ( WHERE x > 1 )", e.span.text(source));
    try testing.expectEqualStrings("x > 1", e.kind.call.filter.?.span.text(source));
    try testing.expectEqualStrings("filter", s.items[1].expr.alias.?.value);
    try testing.expect(s.items[1].expr.expr.kind.call.filter == null);
    try testing.expectEqualStrings("sum(x) FILTER (WHERE y) OVER  ()", s.items[2].expr.expr.span.text(source));

    try expectSyntaxError("SELECT count(*) FILTER (x > 1) FROM t", "syntax error at or near \"x\"");
    try expectSyntaxError("SELECT count(*) FILTER (WHERE x > 1 FROM t", "syntax error at or near \"FROM\"");
    try expectSyntaxError("SELECT sum(x) OVER () FILTER (WHERE y) FROM t", "syntax error at or near \"(\"");
}

test "fuzz: splitting and parsing never panic or leak" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        "SELECT 1 + 2 AS three, 'a' || 'b' AS s",
        "EXPLAIN (ANALYZE true, TIMING off, FORMAT json) SELECT 1; EXPLAIN ANALYZE DELETE FROM t; EXPLAIN (SELECT 1)",
        "SELECT x FROM (VALUES (1), (2)) AS t(x) WHERE x > 1; VALUES (1, 'a')",
        "SELECT CASE WHEN x THEN CAST(1 AS DECIMAL(4,2)) ELSE 2::INT END FROM (SELECT 1 AS x) s",
        "SELECT \"a\"\"b\", 'it''s', 1e20, .5, -- c\n /* d */ 7 // 2 % 3",
        "SELECT 'unterminated",
        "SELECT X'AB01', x'', X'ABC', X'GG', x 'a', X'0a' || X'0B'; SELECT X'AB",
        "LOAD 'x'",
        "PREPARE q (INTEGER, VARCHAR[]) AS SELECT ? + 1 FROM t WHERE a = ? LIMIT ?; EXECUTE q(1, '{a}', 2 * 3); DEALLOCATE PREPARE ALL",
        "PREPARE q AS SELECT $2, $65535, $0, $65536, $ 1, $x, ? $1; EXECUTE q; DEALLOCATE q",
        "SELECT x IS NOT UNKNOWN, a = b IS TRUE, NOT c IS FALSE IS NOT NULL, d IS (TRUE), e IS",
        "LOAD x",
        "COPY s.t TO 'a.csv' WITH (FORMAT csv, HEADER false, DELIMITER ';', OVERWRITE); COPY (SELECT 1) TO 'b' (format 'JSON', x 1.5)",
        "COPY t FROM 'a'; COPY (SELECT 1) TO x; COPY t TO 'a' STORED AS CSV; COPY t TO 'a' WITH; COPY t TO 'a' (FORMAT csv",
        "BEGIN; END WORK; ROLLBACK TO SAVEPOINT s; START TRANSACTION READ ONLY; START; COMMIT x",
        "SELECT DISTINCT x, y FROM (VALUES (1, 'a') ORDER BY 1 DESC NULLS FIRST LIMIT 2) AS t ORDER BY y ASC NULLS LAST, 1 LIMIT ALL OFFSET 1",
        "VALUES (1) OFFSET 1 ROWS FETCH NEXT 2 ROWS ONLY",
        "SELECT x FROM t WHERE x NOT BETWEEN 1 AND 2 AND y IN (1, 'a', NULL) OR NOT z NOT IN (3)",
        "SELECT x LIKE 'a%' ESCAPE '!', y NOT ILIKE z, 'a' LIKE, x NOT LIKE 'b' ESCAPE",
        "SELECT substring(s FROM 2 FOR 3), position('a' IN s), trim(LEADING 'x' FROM s), overlay(s PLACING 'y' FROM 1), left(s, 1)",
        "SELECT trim(BOTH FROM), substring(s FOR), position(IN s), overlay(s PLACING)",
        "SELECT 1 LIMIT 1, 2; SELECT 1 IN (); SELECT 1 BETWEEN SYMMETRIC 1 AND 2",
        "SELECT x % 2 AS p, count(*), sum(DISTINCT y), avg(ALL y) FROM t WHERE x > 1 GROUP BY p, 2 HAVING count(*) > 1 ORDER BY max(y) DESC LIMIT 1",
        "SELECT count(DISTINCT *) GROUP BY HAVING; SELECT count(ALL) FROM t GROUP x HAVING",
        "SELECT * FROM a JOIN b ON a.x = b.y LEFT OUTER JOIN c USING (x, y) RIGHT JOIN d ON true FULL OUTER JOIN e ON NULL",
        "SELECT * FROM a NATURAL JOIN b NATURAL LEFT JOIN c CROSS JOIN d, e, 'f.parquet' g, read_parquet('h') AS h(x)",
        "SELECT * FROM a JOIN (b JOIN (c CROSS JOIN d) ON true) ON true, ((VALUES (1)) AS v JOIN (SELECT 1) s USING (x))",
        "SELECT * FROM a JOIN b; SELECT * FROM (a JOIN b ON true) AS j; SELECT * FROM a CROSS JOIN b USING (x); SELECT * FROM a,",
        "WITH a(x) AS (VALUES (1)), b AS MATERIALIZED (SELECT x FROM a), c AS NOT MATERIALIZED (WITH d AS (SELECT 1) SELECT * FROM d) SELECT * FROM a, b, c",
        "SELECT (SELECT (SELECT 1) + x FROM (VALUES (1)) AS t(x)), EXISTS (VALUES (1)) FROM (WITH w AS (SELECT 1) SELECT 2) AS s WHERE 1 IN (SELECT 1 IN (SELECT 1))",
        "SELECT 1 = ANY (SELECT 1), 2 <> ALL (VALUES (1)), 3 < SOME (WITH a AS (SELECT 1) SELECT * FROM a) LIMIT (SELECT 1); SELECT 1 = ANY (1, 2); WITH RECURSIVE r AS (SELECT 1) SELECT 1",
        "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3), u AS MATERIALIZED ((SELECT 1 LIMIT 1) UNION (SELECT n FROM t ORDER BY n)) SELECT * FROM u; WITH recursive AS (SELECT 1) SELECT 1; WITH recursive(x) AS (SELECT 1) SELECT 1; WITH RECURSIVE",
        "SELECT o.x, l.z FROM o, LATERAL (SELECT o.x + y AS z FROM i WHERE i.k = o.x) AS l LEFT JOIN LATERAL (VALUES (l.z)) m(v) ON true, lateral; SELECT * FROM o, LATERAL 'p'",
        "SELECT x FROM o WHERE EXISTS (SELECT 1 FROM i WHERE i.k = o.x AND i.y > (SELECT max(z) FROM j WHERE j.k = i.k AND j.w = o.x)) AND (SELECT sum(o.x)) > 0 ORDER BY (SELECT -o.x) LIMIT 1",
        "SELECT g, row_number() OVER (PARTITION BY g, h ORDER BY x DESC NULLS FIRST, y), sum(sum(x)) OVER (), lag(x, 2, 0) OVER (ORDER BY x) FROM t GROUP BY g ORDER BY rank() OVER (ORDER BY g)",
        "SELECT sum(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW), count(*) OVER w, f() OVER (RANGE UNBOUNDED PRECEDING) FROM t WINDOW w AS (); SELECT 1 over; SELECT x OVER ()",
        "SELECT sum(x) OVER (w ORDER BY y GROUPS BETWEEN 2 PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE TIES), avg(x) OVER (RANGE BETWEEN CURRENT ROW AND 1.5 FOLLOWING EXCLUDE NO OTHERS) FROM t GROUP BY x HAVING true WINDOW w AS (PARTITION BY g), v AS (w ROWS 1 PRECEDING EXCLUDE GROUP) ORDER BY 1",
        "SELECT DATE '2024-01-01' + INTERVAL '1 day', TIME '10:00', TIMESTAMP 'x', INTERVAL 3 DAY, INTERVAL (n) hour, INTERVAL -1.5 seconds, EXTRACT(year FROM d), CAST(x AS TIMESTAMP WITH TIME ZONE), date, interval - 1; SELECT INTERVAL 1 x; SELECT EXTRACT(year FROM)",
        "SELECT 1 UNION ALL SELECT 2 INTERSECT (SELECT 3 ORDER BY 1 LIMIT 1) EXCEPT DISTINCT VALUES (4) ORDER BY 1; ((SELECT 1)) UNION BY NAME SELECT 2; SELECT 1 LIMIT 1 UNION SELECT 2; SELECT 1 INTERSECT BY NAME SELECT 1",
        "SELECT lag(x IGNORE NULLS) OVER w, lead(x, 1) RESPECT NULLS OVER (ORDER BY x ROWS CURRENT ROW EXCLUDE CURRENT ROW), lag(x) ignore, nth_value(x IGNORE NULLS) IGNORE NULLS OVER (), f(x) ignore nulls; SELECT sum(x) OVER (ROWS UNBOUNDED FOLLOWING EXCLUDE)",
        "SELECT a, b, grouping(a, b), count(*) FILTER (WHERE c > 1), sum(c) FILTER (WHERE true) OVER () FROM t GROUP BY a, ROLLUP (b, (c, d)), CUBE ((a + 1) * 2, ()), GROUPING SETS ((), (a), GROUPING SETS (b, ROLLUP (c))) ORDER BY ALL DESC NULLS FIRST",
        "SELECT DISTINCT ON (g, x % 2) g, x FROM t QUALIFY row_number() OVER (PARTITION BY g ORDER BY x) = 1 ORDER BY x; SELECT DISTINCT ON () 1; SELECT DISTINCT ON g; SELECT 1 QUALIFY",
        "SELECT * EXCLUDE (a, t.b, \"C\") REPLACE (x + 1 AS x, 'y' AS y), t.* EXCLUDE c REPLACE upper(d) AS d, 1 AS exclude, replace('a', 'b', 'c') replace FROM t; SELECT * EXCLUDE (); SELECT * REPLACE (1 x); SELECT * EXCLUDE",
        "SELECT rollup, cube, grouping, sets, filter FROM t GROUP BY ALL; SELECT 1 GROUP BY ALL, a; SELECT 1 ORDER BY ALL, 1; SELECT count(*) FILTER (x) FROM t GROUP BY ROLLUP (, (a,), GROUPING SETS",
        "SELECT string_agg(x, ',' ORDER BY y DESC NULLS FIRST, z), percentile_cont(0.5) WITHIN GROUP (ORDER BY x) FILTER (WHERE y), median(x) within FROM t; SELECT f(ORDER BY x); SELECT f(x ORDER BY); SELECT f(x) WITHIN GROUP (x); SELECT f(x) WITHIN GROUP ()",
        "CREATE OR REPLACE TABLE t (id INTEGER NOT NULL PRIMARY KEY, s VARCHAR(10) DEFAULT upper('x') UNIQUE, d DECIMAL(5,2) NULL DEFAULT 1 + 1 NOT NULL, PRIMARY KEY (id), UNIQUE (s, d)); CREATE TABLE IF NOT EXISTS u AS SELECT 1 AS a; CREATE TABLE v (); CREATE TABLE w (a INT CHECK (a > 0), b VARCHAR[])",
        "INSERT INTO t (b, a) VALUES (1, DEFAULT), (DEFAULT, 'x'); INSERT INTO t DEFAULT VALUES; INSERT INTO t WITH c AS (SELECT 1) SELECT * FROM c ORDER BY 1 LIMIT 2; INSERT INTO t (a) DEFAULT VALUES; INSERT t VALUES (1); INSERT INTO s.t VALUES (1)",
        "DROP TABLE t; DROP TABLE IF EXISTS t; DROP TABLE a, b; DROP VIEW v; CREATE OR REPLACE TABLE IF NOT EXISTS t (a INT); CREATE TABLE t (a INT) AS SELECT 1; CREATE INDEX i ON t (a)",
        "CREATE SCHEMA IF NOT EXISTS scratchdb.s; CREATE SCHEMA a.b.c; CREATE OR REPLACE SCHEMA s; DROP SCHEMA IF EXISTS s CASCADE; DROP SCHEMA s RESTRICT; DROP SCHEMA a, b; DROP SCHEMA s CASCADE RESTRICT",
        "CREATE OR REPLACE VIEW s.v (x, y) AS WITH c AS (SELECT 1) SELECT * FROM c; CREATE VIEW IF NOT EXISTS v AS (SELECT 1) UNION SELECT 2; CREATE OR REPLACE VIEW IF NOT EXISTS v AS SELECT 1; CREATE VIEW v SELECT 1; DROP VIEW IF EXISTS c.s.v; DROP VIEW a, b",
        "SELECT a.b, a.b.c, c.s.t.a, c.s.t.*, s.t.*, t.* EXCLUDE (x) FROM scratchdb.public.t, s.t AS x; SELECT a.b.c.d.e; SELECT * FROM a.b.c.d; SELECT a.b.c.d.* FROM t; SELECT 1 AS schema, 2 view, 3 cascade",
    } });
}

test "ORDER BY inside calls and WITHIN GROUP (design D5 of ordered-aggregates)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "SELECT string_agg(x, ',' ORDER BY y DESC, z NULLS FIRST), percentile_disc(0.5)  WITHIN GROUP ( ORDER BY x ) FILTER (WHERE y), count(*) within FROM t";
    const s = try parseSelect(arena, source);
    const first = s.items[0].expr.expr.kind.call;
    try testing.expectEqual(2, first.args.len);
    try testing.expectEqual(2, first.order_by.len);
    try testing.expect(first.order_by[0].descending);
    try testing.expectEqual(true, first.order_by[1].nulls_first.?);
    try testing.expectEqualStrings("z NULLS FIRST", first.order_by[1].span.text(source));
    const second = s.items[1].expr.expr;
    try testing.expectEqualStrings("percentile_disc(0.5)  WITHIN GROUP ( ORDER BY x ) FILTER (WHERE y)", second.span.text(source));
    try testing.expectEqual(1, second.kind.call.within_group.len);
    try testing.expect(second.kind.call.filter != null);
    // `within` stays a name unless `GROUP (` follows.
    try testing.expectEqualStrings("within", s.items[2].expr.alias.?.value);
    try expectSyntaxError("SELECT f(ORDER BY x) FROM t", "syntax error at or near \"ORDER\"");
    try expectSyntaxError("SELECT f(x) WITHIN GROUP (x) FROM t", "syntax error at or near \"x\"");
    try expectSyntaxError("SELECT f(x ORDER BY) FROM t", "syntax error at or near \")\"");
}

test "ATTACH and DETACH statements" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    {
        const st = try parse(arena, "ATTACH DATABASE IF NOT EXISTS 'it''s/dir' AS \"Sales\"", &failure);
        try testing.expectEqualStrings("it's/dir", st.attach.path);
        try testing.expectEqualStrings("Sales", st.attach.name.?.value);
        try testing.expect(st.attach.if_not_exists);
    }
    {
        const st = try parse(arena, "attach 'x'", &failure);
        try testing.expect(st.attach.name == null);
        try testing.expect(!st.attach.if_not_exists);
    }
    try testing.expectError(error.SyntaxError, parse(arena, "ATTACH x", &failure));
    try testing.expectStringStartsWith(failure.message, "ATTACH takes");
    try testing.expectError(error.SyntaxError, parse(arena, "ATTACH 'x' AS y z", &failure));
    {
        const st = try parse(arena, "DETACH DATABASE IF EXISTS o", &failure);
        try testing.expectEqualStrings("o", st.detach.name.value);
        try testing.expect(st.detach.if_exists);
    }
    {
        // A catalog named `database`.
        const st = try parse(arena, "DETACH database", &failure);
        try testing.expectEqualStrings("database", st.detach.name.value);
    }
    try testing.expectError(error.SyntaxError, parse(arena, "DETACH", &failure));
    // Neither word is reserved.
    const s = try parseSelect(arena, "SELECT attach, detach FROM (VALUES (1, 2)) AS t(attach, detach)");
    try testing.expectEqualStrings("detach", s.items[1].expr.expr.kind.column.name.value);
}

test "DELETE and UPDATE (design D1 of delete-and-update)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = (try parseStatement(arena, "DELETE FROM s.t")).delete;
    try testing.expectEqualStrings("s", d.table.schema.?.value);
    try testing.expectEqualStrings("t", d.table.name.value);
    try testing.expect(d.alias == null and d.where == null and d.using.len == 0);
    const du = (try parseStatement(arena, "delete from t AS x USING u, (SELECT 1) AS v(a) WHERE x.a = u.a")).delete;
    try testing.expectEqualStrings("x", du.alias.?.value);
    try testing.expectEqual(2, du.using.len);
    try testing.expect(du.where != null);
    try testing.expectEqualStrings("y", (try parseStatement(arena, "DELETE FROM t y WHERE true")).delete.alias.?.value);

    const u = (try parseStatement(arena, "UPDATE t SET a = a + 1, b = DEFAULT, c = default + 1")).update;
    try testing.expect(u.alias == null and u.from.len == 0 and u.where == null);
    try testing.expectEqual(3, u.set.len);
    try testing.expectEqualStrings("a", u.set[0].column.value);
    try testing.expect(u.set[0].value != null and u.set[1].value == null);
    // `default` is a name inside an expression.
    try testing.expect(u.set[2].value.?.kind == .binary);
    const uf = (try parseStatement(arena, "update t AS x SET a = DEFAULT FROM u WHERE x.a = u.a")).update;
    try testing.expectEqualStrings("x", uf.alias.?.value);
    try testing.expect(uf.set[0].value == null);
    try testing.expectEqual(1, uf.from.len);
    try testing.expect(uf.where != null);
    try testing.expectEqualStrings("y", (try parseStatement(arena, "UPDATE t y SET a = 1")).update.alias.?.value);

    try expectSyntaxError("UPDATE t SET t.a = 1", "a SET column is a column name of the table, without a table name");
    try expectSyntaxError("UPDATE t SET a 1", "syntax error at or near \"1\"");
    try expectSyntaxError("UPDATE t", "syntax error at end of input");
    try expectSyntaxError("DELETE t", "syntax error at or near \"t\"");
    // `delete` and `update` stay names.
    _ = (try parseStatement(arena, "SELECT 1 AS update, 2 AS delete FROM update")).query;
}

test "ON CONFLICT, INSERT OR IGNORE/REPLACE and an INSERT alias (design D1 of upserts)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const n = (try parseStatement(arena, "INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING")).insert;
    try testing.expect(n.alias == null and n.or_action == null);
    try testing.expectEqual(0, n.on_conflict.?.target.len);
    try testing.expect(n.on_conflict.?.action == .nothing);

    const u = (try parseStatement(arena, "insert into s.t as x (a, b) select a, b from u on conflict (a, b) do update set b = excluded.b, c = DEFAULT where x.b <> excluded.b")).insert;
    try testing.expectEqualStrings("x", u.alias.?.value);
    try testing.expectEqual(2, u.columns.len);
    try testing.expect(u.source == .query);
    const oc = u.on_conflict.?;
    try testing.expectEqual(2, oc.target.len);
    try testing.expectEqualStrings("b", oc.target[1].value);
    const up = oc.action.update;
    try testing.expectEqual(2, up.set.len);
    try testing.expect(up.set[0].value != null and up.set[1].value == null);
    try testing.expect(up.where != null);

    const ig = (try parseStatement(arena, "INSERT OR IGNORE INTO t DEFAULT VALUES")).insert;
    try testing.expect(ig.or_action.? == .ignore and ig.on_conflict == null);
    try testing.expect((try parseStatement(arena, "insert or replace into t values (1)")).insert.or_action.? == .replace);

    try expectSyntaxError("INSERT OR REPLACE INTO t VALUES (1) ON CONFLICT DO NOTHING", "INSERT OR REPLACE takes no ON CONFLICT clause");
    try expectSyntaxError("INSERT INTO t x VALUES (1)", "syntax error at or near \"x\"");
    try expectSyntaxError("INSERT OR t INTO t VALUES (1)", "syntax error at or near \"t\"");
    try expectSyntaxError("INSERT INTO t VALUES (1) ON CONFLICT DO", "syntax error at end of input");
    try expectSyntaxError("INSERT INTO t VALUES (1) ON CONFLICT DO UPDATE SET t.a = 1", "a SET column is a column name of the table, without a table name");
    // The words stay names.
    _ = (try parseStatement(arena, "SELECT 1 AS conflict, 2 AS excluded, 3 AS nothing, 4 AS ignore FROM excluded")).query;
}

test "MERGE (design D1 of merge)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = (try parseStatement(arena,
        \\merge into s.t as x using src y on x.id = y.id
        \\when matched and y.v is null then delete
        \\when matched then update set v = y.v, n = DEFAULT
        \\when not matched by target and y.id > 1 then insert (id, v) values (y.id, DEFAULT)
        \\when not matched then insert default values
        \\when not matched by source then do nothing
    )).merge;
    try testing.expectEqualStrings("s", m.table.schema.?.value);
    try testing.expectEqualStrings("x", m.alias.?.value);
    try testing.expectEqualStrings("y", m.source.alias.?.value);
    try testing.expectEqualStrings("src", m.source.kind.table.name.value);
    try testing.expectEqual(5, m.clauses.len);
    try testing.expect(m.clauses[0].kind == .matched and m.clauses[0].condition != null and m.clauses[0].action == .delete);
    const set = m.clauses[1].action.update;
    try testing.expectEqual(2, set.len);
    try testing.expect(set[0].value != null and set[1].value == null);
    try testing.expect(m.clauses[1].condition == null);
    const ins = m.clauses[2].action.insert;
    try testing.expect(m.clauses[2].kind == .not_matched and m.clauses[2].condition != null);
    try testing.expectEqual(2, ins.columns.len);
    try testing.expect(ins.values.?[0] != null and ins.values.?[1] == null);
    const dv = m.clauses[3].action.insert;
    try testing.expect(dv.values == null and dv.columns.len == 0);
    try testing.expect(m.clauses[4].kind == .not_matched_by_source and m.clauses[4].action == .nothing);

    // Sources: VALUES with a column list, a subquery, a path; no alias.
    const v = (try parseStatement(arena, "MERGE INTO t USING (VALUES (1)) AS s(id) ON t.id = s.id WHEN MATCHED THEN DELETE")).merge;
    try testing.expect(v.alias == null);
    try testing.expectEqual(1, v.source.columns.len);
    _ = (try parseStatement(arena, "MERGE INTO t USING (SELECT 1 AS id) ON true WHEN MATCHED THEN DELETE")).merge;
    _ = (try parseStatement(arena, "MERGE INTO t USING 'f.parquet' ON true WHEN NOT MATCHED THEN DO NOTHING")).merge;

    try expectSyntaxError("MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN INSERT VALUES (1)", "WHEN MATCHED takes UPDATE, DELETE or DO NOTHING, not INSERT");
    try expectSyntaxError("MERGE INTO t USING s ON t.id = s.id WHEN NOT MATCHED THEN DELETE", "WHEN NOT MATCHED takes INSERT or DO NOTHING, not DELETE");
    try expectSyntaxError("MERGE INTO t USING s ON t.id = s.id WHEN NOT MATCHED BY SOURCE THEN INSERT DEFAULT VALUES", "WHEN NOT MATCHED BY SOURCE takes UPDATE, DELETE or DO NOTHING, not INSERT");
    try expectSyntaxError("MERGE INTO t USING s ON t.id = s.id", "MERGE needs at least one WHEN clause");
    try expectSyntaxError("MERGE INTO t USING s JOIN u ON s.a = u.a ON true WHEN MATCHED THEN DELETE", "the source of MERGE is one table, view or subquery, not a join");
    try expectSyntaxError("MERGE INTO t USING s, u ON true WHEN MATCHED THEN DELETE", "the source of MERGE is one table, view or subquery, not a join");
    try expectSyntaxError("MERGE INTO t USING s ON true WHEN NOT MATCHED THEN INSERT VALUES (1), (2)", "INSERT in MERGE takes one row of VALUES");
    try expectSyntaxError("MERGE INTO t USING s ON true WHEN NOT MATCHED BY t THEN DO NOTHING", "syntax error at or near \"t\"");
    try expectSyntaxError("MERGE INTO t USING s ON true WHEN MATCHED THEN DELETE x", "syntax error at or near \"x\"");
    // The words stay names.
    _ = (try parseStatement(arena, "SELECT merge, matched, source, target FROM merge AS matched")).query;
}

test "EXPLAIN, EXPLAIN ANALYZE and option lists (design D1 of explain)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    const plain = (try parse(arena, "EXPLAIN SELECT 1", &failure)).explain;
    try testing.expect(!plain.analyze);
    try testing.expectEqual(@as(?bool, null), plain.timing);
    try testing.expectEqual(ast.Explain.Format.text, plain.format);
    _ = plain.statement.query;
    const an = (try parse(arena, "explain analyze INSERT INTO t VALUES (1)", &failure)).explain;
    try testing.expect(an.analyze);
    _ = an.statement.insert;
    const opts = (try parse(arena, "EXPLAIN (analyze, Timing OFF, format JSON) DELETE FROM t", &failure)).explain;
    try testing.expect(opts.analyze);
    try testing.expectEqual(@as(?bool, false), opts.timing);
    try testing.expectEqual(ast.Explain.Format.json, opts.format);
    _ = opts.statement.delete;
    const off = (try parse(arena, "EXPLAIN (ANALYZE false) SELECT 1", &failure)).explain;
    try testing.expect(!off.analyze);
    // A `(` that starts a query is the statement.
    _ = (try parse(arena, "EXPLAIN (SELECT 1)", &failure)).explain.statement.query;
    _ = (try parse(arena, "EXPLAIN ((SELECT 1))", &failure)).explain.statement.query;
    _ = (try parse(arena, "EXPLAIN (WITH c AS (SELECT 1) SELECT * FROM c)", &failure)).explain.statement.query;
    try expectSyntaxError("EXPLAIN (VERBOSE) SELECT 1", "unknown EXPLAIN option \"VERBOSE\"");
    try expectSyntaxError("EXPLAIN (FORMAT xml) SELECT 1", "unknown EXPLAIN format \"xml\"");
    try expectSyntaxError("EXPLAIN (ANALYZE, ANALYZE) SELECT 1", "EXPLAIN option ANALYZE is given twice");
    try expectSyntaxError("EXPLAIN (TIMING false) SELECT 1", "EXPLAIN option TIMING requires ANALYZE");
    try testing.expectError(error.SyntaxError, parse(arena, "EXPLAIN", &failure));
    try testing.expectError(error.SyntaxError, parse(arena, "EXPLAIN (ANALYZE maybe) SELECT 1", &failure));
    try testing.expectError(error.SyntaxError, parse(arena, "EXPLAIN (ANALYZE) ", &failure));
    // Only as a statement's first word.
    _ = (try parse(arena, "SELECT 1 AS explain", &failure)).query;
}

test "KILL QUERY and KILL SESSION (design D5 of sessions-and-kill)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    const q = (try parse(arena, "KILL QUERY 7", &failure)).kill;
    try testing.expectEqual(ast.Kill.Target.query, q.target);
    try testing.expectEqual(@as(u64, 7), q.id);
    const s = (try parse(arena, " kill Session 12 ", &failure)).kill;
    try testing.expectEqual(ast.Kill.Target.session, s.target);
    try testing.expectEqual(@as(u64, 12), s.id);
    try expectSyntaxError("KILL 5", "KILL needs QUERY or SESSION before the id");
    try expectSyntaxError("KILL QUERY", "KILL QUERY needs the id as an integer");
    try expectSyntaxError("KILL QUERY 'x'", "KILL QUERY needs the id as an integer");
    try expectSyntaxError("KILL SESSION 99999999999999999999999", "the id 99999999999999999999999 is out of range");
    try testing.expectError(error.SyntaxError, parse(arena, "KILL QUERY 1 2", &failure));
    // Only as a statement's first word: elsewhere the words are names.
    _ = (try parse(arena, "SELECT 1 AS kill, 2 AS query, 3 AS session", &failure)).query;
}

test "ALTER TABLE and its actions (design D5 of alter-table)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    const source = "ALTER TABLE IF EXISTS s.t ADD COLUMN IF NOT EXISTS b INTEGER NOT NULL DEFAULT 1, ADD c VARCHAR, " ++
        "DROP COLUMN IF EXISTS d, DROP e, RENAME COLUMN f TO g, RENAME h TO i, RENAME TO u, " ++
        "ALTER COLUMN j SET DATA TYPE BIGINT, ALTER k TYPE INTEGER USING length(k), ALTER l SET DEFAULT 2, " ++
        "ALTER l DROP DEFAULT, ALTER m SET NOT NULL, ALTER m DROP NOT NULL, ADD PRIMARY KEY (a, b), ADD UNIQUE (c), " ++
        "DROP CONSTRAINT IF EXISTS t_c_key";
    const at = (try parse(arena, source, &failure)).alter_table;
    try testing.expect(at.if_exists);
    try testing.expectEqualStrings("s", at.name.schema.?.value);
    try testing.expectEqualStrings("t", at.name.name.value);
    const kinds = [_]std.meta.Tag(ast.AlterAction){ .add_column, .add_column, .drop_column, .drop_column, .rename_column, .rename_column, .rename_table, .set_type, .set_type, .set_default, .drop_default, .set_not_null, .drop_not_null, .add_key, .add_key, .drop_constraint };
    try testing.expectEqual(kinds.len, at.actions.len);
    for (kinds, at.actions) |k, action| try testing.expectEqual(k, std.meta.activeTag(action));
    const add = at.actions[0].add_column;
    try testing.expect(add.if_not_exists and add.column.not_null);
    try testing.expectEqualStrings("1", add.column.default.?.span.text(source));
    try testing.expect(at.actions[2].drop_column.if_exists and !at.actions[3].drop_column.if_exists);
    try testing.expectEqualStrings("g", at.actions[4].rename_column.to.value);
    try testing.expectEqualStrings("i", at.actions[5].rename_column.to.value);
    try testing.expectEqualStrings("u", at.actions[6].rename_table.value);
    try testing.expect(at.actions[7].set_type.using == null);
    try testing.expectEqualStrings("length(k)", at.actions[8].set_type.using.?.span.text(source));
    try testing.expect(at.actions[13].add_key.primary and at.actions[13].add_key.columns.len == 2);
    try testing.expect(!at.actions[14].add_key.primary);
    try testing.expect(at.actions[15].drop_constraint.if_exists);
    // `RENAME TO to` renames the table to `to`; `RENAME to TO x` a column.
    try testing.expectEqualStrings("to", (try parse(arena, "ALTER TABLE t RENAME TO to", &failure)).alter_table.actions[0].rename_table.value);
    try testing.expectEqualStrings("x", (try parse(arena, "ALTER TABLE t RENAME to TO x", &failure)).alter_table.actions[0].rename_column.to.value);
    try expectSyntaxError("ALTER TABLE t", "syntax error at end of input");
    try expectSyntaxError("ALTER TABLE t RENAME TO s.u", "syntax error at or near \".\"");
    try expectSyntaxError("ALTER TABLE t ADD CHECK (a > 0)", "CHECK constraints are not supported");
    try expectSyntaxError("ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES u (b)", "FOREIGN KEY constraints are not supported");
    try expectSyntaxError("ALTER TABLE t DROP COLUMN a CASCADE", "syntax error at or near \"CASCADE\"");
}

test "SHOW CREATE TABLE and SHOW CREATE VIEW (design D10 of alter-table)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Failure = .{};
    const st = (try parse(arena, "SHOW CREATE TABLE c.s.t", &failure)).show_create;
    try testing.expectEqual(.table, st.kind);
    try testing.expectEqualStrings("c", st.name.catalog.?.value);
    const sv = (try parse(arena, "show create view v", &failure)).show_create;
    try testing.expectEqual(.view, sv.kind);
    try expectSyntaxError("SHOW CREATE t", "syntax error at or near \"t\"");
}
