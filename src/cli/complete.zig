//! Tab completion's candidates (cli-shell spec, "Tab completion"; design
//! D2 to D5 of tab-completion): the context comes from
//! `session.completion.context`, names from one query over
//! `information_schema` run through the shell's `Runner` (a local session
//! or a server's client), keywords from the context's lists.
const std = @import("std");
const session = @import("../session.zig");
const shell = @import("shell.zig");
const editor = @import("editor.zig");
const completion = session.completion;
const Candidate = editor.Candidate;
const Completion = editor.Completion;

/// The main catalog, whose `public` schema unqualified names resolve in.
const main_catalog = "scratchdb";

/// Candidates read through `runner`; the editor's `Completer`.
pub const Names = struct {
    runner: shell.Runner,

    pub fn completer(n: *Names) editor.Completer {
        return .{ .ctx = n, .completeFn = completeFn };
    }

    fn completeFn(ctx: *anyopaque, arena: std.mem.Allocator, text: []const u8, cursor: usize) error{OutOfMemory}!Completion {
        const n: *Names = @ptrCast(@alignCast(ctx));
        return complete(arena, n.runner, text, cursor);
    }
};

/// What a name read from `information_schema` is; decides its suffix.
const NameKind = enum { keyword, meta, relation, schema, column, function, setting };

/// The candidates for the word before `cursor` in `text`: matching,
/// sorted ignoring case, without repeats (design D4 to D6).
pub fn complete(arena: std.mem.Allocator, runner: shell.Runner, text: []const u8, cursor: usize) error{OutOfMemory}!Completion {
    const c = try completion.context(arena, text, cursor);
    var found: std.ArrayList(Found) = .empty;
    switch (c.kind) {
        .none => return .{ .start = c.start },
        .meta => for (completion.meta_commands) |m| try add(arena, &found, c.word, m, .meta),
        else => {
            const qualified = c.qualifier.len > 0;
            if (!qualified or c.kind == .setting) {
                for (c.keywords) |k| try add(arena, &found, c.word, try keywordCase(arena, k, c.word), .keyword);
            }
            if (try namesQuery(arena, c)) |query| try readNames(arena, runner, query, c.word, &found);
        },
    }
    return .{ .start = c.start, .candidates = try finish(arena, found.items) };
}

const Found = struct { name: []const u8, kind: NameKind };

fn add(arena: std.mem.Allocator, found: *std.ArrayList(Found), word: []const u8, name: []const u8, kind: NameKind) error{OutOfMemory}!void {
    if (!std.ascii.startsWithIgnoreCase(name, word)) return;
    try found.append(arena, .{ .name = name, .kind = kind });
}

/// A keyword in the case of the typed word (design D2): lower case when
/// the word has a letter and none of its letters is upper case.
fn keywordCase(arena: std.mem.Allocator, keyword: []const u8, word: []const u8) error{OutOfMemory}![]const u8 {
    var letter = false;
    for (word) |ch| {
        if (std.ascii.isUpper(ch)) return keyword;
        if (std.ascii.isLower(ch)) letter = true;
    }
    if (!letter) return keyword;
    return std.ascii.allocLowerString(arena, keyword);
}

/// Sorts, removes repeats (a text found with two kinds keeps the suffix
/// of a space), and makes each name's text and suffix.
fn finish(arena: std.mem.Allocator, found: []Found) error{OutOfMemory}![]const Candidate {
    std.mem.sort(Found, found, {}, struct {
        fn less(_: void, a: Found, b: Found) bool {
            return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.order(u8, a.name, b.name) == .lt,
            };
        }
    }.less);
    var out: std.ArrayList(Candidate) = .empty;
    for (found) |f| {
        // Functions are called by their names, reserved ones too (`left(`).
        const quoted = (f.kind == .relation or f.kind == .schema or f.kind == .column or f.kind == .setting) and completion.needsQuotes(f.name);
        const text = if (quoted) try quote(arena, f.name) else f.name;
        const suffix: []const u8 = switch (f.kind) {
            .meta => "",
            .function => "(",
            .schema => ".",
            else => " ",
        };
        if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1].text, text)) {
            const last = &out.items[out.items.len - 1];
            if (!std.mem.eql(u8, last.suffix, suffix)) last.suffix = " ";
            continue;
        }
        try out.append(arena, .{ .name = f.name, .text = text, .suffix = suffix });
    }
    return out.items;
}

fn quote(arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const inner = try std.mem.replaceOwned(u8, arena, name, "\"", "\"\"");
    return std.fmt.allocPrint(arena, "\"{s}\"", .{inner});
}

/// Runs `query` (rows of a kind letter and a name) and adds the names that
/// match `word`. A failure adds nothing (design D3).
fn readNames(arena: std.mem.Allocator, runner: shell.Runner, query: []const u8, word: []const u8, found: *std.ArrayList(Found)) error{OutOfMemory}!void {
    var outcome = try runner.execute(query);
    defer outcome.deinit();
    const result = switch (outcome) {
        .result => |*r| r,
        .failure => return,
    };
    if (result.columns.len != 2) return;
    var rows = result.rows();
    while (rows.next()) {
        const k = switch (rows.value(0)) {
            .varchar => |s| s,
            else => continue,
        };
        const name = switch (rows.value(1)) {
            .varchar => |s| s,
            else => continue,
        };
        if (k.len != 1) continue;
        const kind: NameKind = switch (k[0]) {
            'r', 't' => if (k[0] == 't') .function else .relation,
            's' => .schema,
            'l' => .column,
            'f' => .function,
            'g' => .setting,
            else => continue,
        };
        try add(arena, found, word, try arena.dupe(u8, name), kind);
    }
}

/// SQL text building the names query.
const Query = struct {
    arena: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    word: []const u8,

    fn part(q: *Query, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        if (q.out.items.len > 0) try q.out.appendSlice(q.arena, "\nUNION ALL ");
        try q.out.print(q.arena, fmt, args);
    }

    /// A string literal of `s`.
    fn lit(q: *Query, s: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(q.arena, "'{s}'", .{try std.mem.replaceOwned(u8, q.arena, s, "'", "''")});
    }

    /// The condition that `column` starts with the word, ignoring case.
    fn prefix(q: *Query, column: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(q.arena, "starts_with(lower({s}), lower({s}))", .{ column, try q.lit(q.word) });
    }

    /// `lower(column) = lower('value')`.
    fn eq(q: *Query, column: []const u8, value: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(q.arena, "lower({s}) = lower({s})", .{ column, try q.lit(value) });
    }

    /// The condition on `table_catalog`, `table_schema` (and with
    /// `name`, `table_name`) that selects what `parts` (one or two names
    /// before the name) qualify, as name resolution does (design D3).
    fn scope(q: *Query, parts: []const []const u8) error{OutOfMemory}![]const u8 {
        return switch (parts.len) {
            0 => std.fmt.allocPrint(q.arena, "table_catalog = '" ++ main_catalog ++ "' AND lower(table_schema) = 'public'", .{}),
            1 => std.fmt.allocPrint(q.arena, "((table_catalog = '" ++ main_catalog ++ "' AND {s}) OR ({s} AND lower(table_schema) = 'public'))", .{ try q.eq("table_schema", parts[0]), try q.eq("table_catalog", parts[0]) }),
            else => std.fmt.allocPrint(q.arena, "{s} AND {s}", .{ try q.eq("table_catalog", parts[0]), try q.eq("table_schema", parts[1]) }),
        };
    }

    /// The condition selecting the relation named by `parts`.
    fn relation(q: *Query, parts: []const []const u8) error{OutOfMemory}![]const u8 {
        if (parts.len == 0 or parts.len > 3) return "false";
        return std.fmt.allocPrint(q.arena, "({s} AND {s})", .{ try q.scope(parts[0 .. parts.len - 1]), try q.eq("table_name", parts[parts.len - 1]) });
    }

    fn tables(q: *Query, qualifier: []const []const u8) error{OutOfMemory}!void {
        try q.part("SELECT 'r', table_name FROM information_schema.tables WHERE {s} AND {s}", .{ try q.scope(qualifier), try q.prefix("table_name") });
    }

    fn columns(q: *Query, conditions: []const []const u8) error{OutOfMemory}!void {
        if (conditions.len == 0) return;
        const any = try std.mem.join(q.arena, " OR ", conditions);
        try q.part("SELECT 'l', column_name FROM information_schema.columns WHERE ({s}) AND {s}", .{ any, try q.prefix("column_name") });
    }
};

/// The query of the names that fit context `c` (design D3), or null when
/// none do.
fn namesQuery(arena: std.mem.Allocator, c: completion.Context) error{OutOfMemory}!?[]const u8 {
    var q: Query = .{ .arena = arena, .word = c.word };
    const qual = c.qualifier;
    switch (c.kind) {
        .none, .meta, .statement => return null,
        .setting, .show => {
            if (qual.len > 0) return null;
            try q.part("SELECT 'g', name FROM information_schema.settings WHERE {s}", .{try q.prefix("name")});
        },
        .relation => {
            try q.tables(qual);
            switch (qual.len) {
                0 => {
                    try q.part("SELECT 's', schema_name FROM information_schema.schemata WHERE catalog_name = '" ++ main_catalog ++ "' AND {s}", .{try q.prefix("schema_name")});
                    try q.part("SELECT 's', catalog_name FROM information_schema.catalogs WHERE catalog_name <> '" ++ main_catalog ++ "' AND {s}", .{try q.prefix("catalog_name")});
                    try q.part("SELECT 't', routine_name FROM information_schema.routines WHERE function_type = 'table' AND {s}", .{try q.prefix("routine_name")});
                },
                1 => try q.part("SELECT 's', schema_name FROM information_schema.schemata WHERE {s} AND {s}", .{ try q.eq("catalog_name", qual[0]), try q.prefix("schema_name") }),
                else => {},
            }
        },
        .names => {
            var conditions: std.ArrayList([]const u8) = .empty;
            switch (qual.len) {
                0 => {
                    for (c.relations) |r| try conditions.append(arena, try q.relation(r.parts));
                    try q.columns(conditions.items);
                    try q.part("SELECT 'f', routine_name FROM information_schema.routines WHERE function_type <> 'table' AND {s}", .{try q.prefix("routine_name")});
                },
                else => {
                    if (qual.len == 1) {
                        for (c.relations) |r| {
                            if (r.alias) |alias| if (std.ascii.eqlIgnoreCase(alias, qual[0])) try conditions.append(arena, try q.relation(r.parts));
                        }
                    }
                    if (conditions.items.len == 0) try conditions.append(arena, try q.relation(qual));
                    try q.columns(conditions.items);
                    try q.tables(qual);
                },
            }
        },
    }
    return q.out.items;
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    db: session.Database,
    s: session.Session,

    fn init(f: *Fixture, setup: []const u8) !void {
        f.db = session.Database.init(testing.allocator, testing.io, .{});
        f.s = f.db.session();
        if (setup.len == 0) return;
        const statements = try session.splitScript(testing.allocator, setup);
        defer testing.allocator.free(statements);
        for (statements) |st| {
            var o = try f.s.execute(st.text(setup));
            defer o.deinit();
            if (o == .failure) {
                std.debug.print("{f}\n", .{&o.failure});
                return error.TestUnexpectedResult;
            }
        }
    }

    fn deinit(f: *Fixture) void {
        f.s.deinit();
        f.db.deinit();
    }

    /// The candidates for the cursor at `|`, as `text+suffix` joined by `,`.
    fn expect(f: *Fixture, marked: []const u8, expected: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cursor = std.mem.indexOfScalar(u8, marked, '|').?;
        const text = try std.mem.concat(a, u8, &.{ marked[0..cursor], marked[cursor + 1 ..] });
        const got = try complete(a, .local(&f.s), text, cursor);
        var out: std.ArrayList(u8) = .empty;
        for (got.candidates, 0..) |cand, i| {
            if (i > 0) try out.append(a, ',');
            try out.appendSlice(a, cand.text);
            try out.appendSlice(a, cand.suffix);
        }
        testing.expectEqualStrings(expected, out.items) catch |err| {
            std.debug.print("in {s}\n", .{marked});
            return err;
        };
    }
};

test "tables, schemas, catalogs and table functions after FROM" {
    var f: Fixture = undefined;
    try f.init("CREATE TABLE orders (customer VARCHAR, amount INTEGER); CREATE TABLE order_lines (a INTEGER); CREATE SCHEMA sales; CREATE TABLE sales.items (a INTEGER); CREATE VIEW ranked AS SELECT 1 AS r");
    defer f.deinit();
    try f.expect("SELECT * FROM ord|", "order_lines ,orders ");
    try f.expect("SELECT * FROM ORD|", "order_lines ,orders ");
    try f.expect("SELECT * FROM ra|", "range(,ranked ");
    try f.expect("SELECT * FROM sal|", "sales.");
    try f.expect("SELECT * FROM sales.|", "items ");
    try f.expect("SELECT * FROM SALES.i|", "items ");
    try f.expect("SELECT * FROM scratchdb.sales.|", "items ");
    try f.expect("SELECT * FROM scratchdb.|", "information_schema.,order_lines ,orders ,public.,ranked ,sales.");
    try f.expect("SELECT * FROM information_schema.sch|", "schemata ");
    try f.expect("SELECT * FROM t, ord|", "order_lines ,orders ");
    try f.expect("SELECT * FROM zz|", "");
}

test "columns, functions and keywords" {
    var f: Fixture = undefined;
    try f.init("CREATE TABLE orders (customer VARCHAR, amount INTEGER); CREATE SCHEMA sales; CREATE TABLE sales.items (price INTEGER, amount INTEGER)");
    defer f.deinit();
    try f.expect("SELECT cu| FROM orders", "cube ,cume_dist(,current ,current_setting(,customer ");
    try f.expect("SELECT am| FROM orders o, sales.items", "amount ");
    try f.expect("SELECT o.| FROM orders o", "amount ,customer ");
    try f.expect("SELECT i.p| FROM orders o, sales.items AS i", "price ");
    try f.expect("SELECT orders.c| FROM orders", "customer ");
    try f.expect("SELECT sales.items.p| FROM sales.items", "price ");
    try f.expect("SELECT upp|", "upper(");
    try f.expect("SELECT cust|", "");
    try f.expect("SELECT lef|", "left "); // the keyword LEFT and the function: a space
    try f.expect("SELECT * FROM orders WHER|", "WHERE ");
    try f.expect("select * from orders wher|", "where ");
    try f.expect("SELECT * FROM orders Wher|", "WHERE ");
    // Aggregates and window functions are functions; repeats of one name
    // (several signatures) come once.
    try f.expect("SELECT row_n|", "row_number(");
    try f.expect("SELECT cou|", "count(");
}

test "statements, settings and meta commands" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    try f.expect("sel|", "select ");
    try f.expect("SEL|", "SELECT ");
    try f.expect("de|", "deallocate ,delete ,describe ,detach ");
    try f.expect("SET time|", "TimeZone ");
    try f.expect("SET GLOBAL mem|", "memory_limit ");
    try f.expect("SET g|", "global ");
    try f.expect("RESET th|", "threads ");
    try f.expect("SHOW tab|", "tables ");
    try f.expect("SHOW t|", "tables ,temp_directory ,threads ,ticket_timeout ,TimeZone ,tls_cert ,tls_key ");
    try f.expect(".he|", ".help");
    try f.expect(".|", ".help,.quit");
    try f.expect("SELECT 'sel|", "");
}

test "names that need quotes, and the open transaction" {
    var f: Fixture = undefined;
    try f.init("CREATE TABLE \"My Table\" (\"zz top\" INTEGER, \"select\" INTEGER, MixedCase INTEGER); BEGIN; CREATE TABLE fresh (a INTEGER)");
    defer f.deinit();
    try f.expect("SELECT * FROM my|", "\"My Table\" ");
    try f.expect("SELECT * FROM fr|", "fresh ");
    try f.expect("SELECT zz| FROM \"My Table\"", "\"zz top\" ");
    try f.expect("SELECT \"My Table\".s| FROM \"My Table\"", "\"select\" ");
    try f.expect("SELECT mixed| FROM \"My Table\"", "MixedCase ");
}

/// A runner whose statements fail.
const Failing = struct {
    fn runner() shell.Runner {
        return .{ .ctx = undefined, .executeFn = execute };
    }

    fn execute(_: *anyopaque, _: []const u8) error{OutOfMemory}!session.Outcome {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        return .{ .failure = .{ .arena = arena, .category = .io, .message = "gone", .hint = null } };
    }
};

test "a failing query gives keywords only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try complete(arena.allocator(), Failing.runner(), "SELECT * FROM t WHER", 20);
    try testing.expectEqual(1, got.candidates.len);
    try testing.expectEqualStrings("WHERE", got.candidates[0].text);
    try testing.expectEqual(16, got.start);
}
