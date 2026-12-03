//! The session layer every interface goes through (design D2, D5).
//!
//! A `Database` is opened once per process and owns the accounting
//! allocator; `Session`s execute SQL against it. `execute` runs one
//! statement and returns either a `Result` (named, typed columns and the
//! rows, in batches) or a `Failure` (category, message, hint). Scripts are
//! split with `splitScript`, so every interface splits statements the same
//! way.
const std = @import("std");
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const plan = @import("../plan.zig");
const exec = @import("../exec.zig");
const AccountingAllocator = @import("accounting.zig").AccountingAllocator;
const Extensions = @import("extensions.zig").Extensions;

const Vector = exec.vector.Vector;
const Batch = exec.vector.Batch;
pub const Column = plan.bound.Column;
pub const Value = types.Value;
pub const Category = types.Category;

pub const Database = struct {
    accounting: AccountingAllocator,
    /// File access (Parquet files in `FROM`).
    io: std.Io,
    /// Loaded extensions and the functions they registered (`LOAD`).
    extensions: Extensions = .{},
    /// Type names and the types added at runtime (design D3 of
    /// numeric-types).
    types: types.TypeRegistry = .{},

    /// `backing` provides all memory; the database counts what it uses.
    /// `io` is used to read files.
    pub fn init(backing: std.mem.Allocator, io: std.Io) Database {
        return .{ .accounting = .init(backing), .io = io };
    }

    /// Frees the registries and closes the loaded extensions' libraries.
    pub fn deinit(db: *Database) void {
        db.extensions.deinit(db.allocator());
        db.types.deinit(db.allocator());
        db.* = undefined;
    }

    pub fn allocator(db: *Database) std.mem.Allocator {
        return db.accounting.allocator();
    }

    /// Bytes the database's allocations currently use.
    pub fn bytesUsed(db: *const Database) usize {
        return db.accounting.bytesUsed();
    }

    pub fn session(db: *Database) Session {
        return .{ .db = db };
    }
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const Column,
    batches: []const Batch,
    row_count: usize,

    pub fn deinit(r: *Result) void {
        r.arena.deinit();
    }

    /// Visits rows in order: `next` returns false after the last row.
    pub const Rows = struct {
        result: *const Result,
        batch: usize = 0,
        row: u32 = 0,
        started: bool = false,

        pub fn next(it: *Rows) bool {
            if (it.started) it.row += 1;
            it.started = true;
            while (it.batch < it.result.batches.len and it.row >= it.result.batches[it.batch].len) {
                it.batch += 1;
                it.row = 0;
            }
            return it.batch < it.result.batches.len;
        }

        /// The value of column `c` in the current row.
        pub fn value(it: *const Rows, c: usize) Value {
            return it.result.batches[it.batch].columns[c].get(it.row);
        }
    };

    pub fn rows(r: *const Result) Rows {
        return .{ .result = r };
    }
};

pub const Failure = struct {
    arena: std.heap.ArenaAllocator,
    category: Category,
    message: []const u8,
    hint: ?[]const u8,

    pub fn deinit(f: *Failure) void {
        f.arena.deinit();
    }

    /// `Error [<category>]: <message>`, and the hint on its own line.
    pub fn format(f: *const Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("Error [{s}]: {s}", .{ @tagName(f.category), f.message });
        if (f.hint) |h| try w.print("\nHint: {s}", .{h});
    }
};

pub const Outcome = union(enum) {
    result: Result,
    failure: Failure,

    pub fn deinit(o: *Outcome) void {
        switch (o.*) {
            .result => |*r| r.deinit(),
            .failure => |*f| f.deinit(),
        }
    }
};

pub const Statement = sql.split.Statement;

/// Splits a script into statements (see `sql.split`). Free with `gpa`.
pub fn splitScript(gpa: std.mem.Allocator, script: []const u8) error{OutOfMemory}![]Statement {
    return sql.split.split(gpa, script);
}

/// For the interactive shell: the offset just past the last complete
/// statement in `text` (see `sql.split.complete`), 0 if there is none.
pub fn completeScript(text: []const u8) usize {
    return sql.split.complete(text);
}

pub const Session = struct {
    db: *Database,

    /// Executes one statement. Only running out of memory while reporting a
    /// failure is returned as an error.
    pub fn execute(s: *Session, text: []const u8) error{OutOfMemory}!Outcome {
        const gpa = s.db.allocator();
        var statement_arena = std.heap.ArenaAllocator.init(gpa);
        defer statement_arena.deinit();
        const a = statement_arena.allocator();
        var d: types.Diagnostic = .{ .arena = a };

        var result: Result = .{ .arena = .init(gpa), .columns = &.{}, .batches = &.{}, .row_count = 0 };
        var ok = false;
        defer if (!ok) result.deinit();

        runStatement(s.db, a, text, &d, &result) catch |err| switch (err) {
            error.Sql => return fail(gpa, d.category, d.message, d.hint),
            // Reporting must not allocate: memory has just run out.
            error.OutOfMemory => return .{ .failure = .{ .arena = .init(gpa), .category = .resources, .message = "out of memory", .hint = null } },
        };
        ok = true;
        return .{ .result = result };
    }
};

fn fail(gpa: std.mem.Allocator, category: Category, message: []const u8, hint: ?[]const u8) error{OutOfMemory}!Outcome {
    var f: Failure = .{ .arena = .init(gpa), .category = category, .message = undefined, .hint = null };
    errdefer f.arena.deinit();
    const a = f.arena.allocator();
    f.message = try a.dupe(u8, message);
    if (hint) |h| f.hint = try a.dupe(u8, h);
    return .{ .failure = f };
}

fn runStatement(db: *Database, a: std.mem.Allocator, text: []const u8, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const gpa = db.allocator();
    const io = db.io;
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, text, &failure) catch |err| switch (err) {
        error.SyntaxError => return if (failure.hint) |h|
            d.failHint(.syntax, "{s}", .{failure.message}, "{s}", .{h})
        else
            d.fail(.syntax, "{s}", .{failure.message}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    switch (statement) {
        .query => {},
        // A result without columns and rows.
        .load => |l| return db.extensions.load(gpa, io, l.path, d),
    }
    const p = try plan.binder.bind(a, .{ .io = io, .functions = &db.extensions.registry, .types = &db.types }, text, statement, d);
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, p.query.columns.len);
    for (columns, p.query.columns) |*c, src| c.* = .{ .name = try ra.dupe(u8, src.name), .type = src.type };
    result.columns = columns;

    var sink: ResultSink = .{ .result = result };
    try exec.pipeline.run(gpa, .{ .io = io }, &p, d, sink.asSink());
    result.batches = sink.batches.items;
}

/// Copies every pushed batch into the result's arena.
const ResultSink = struct {
    result: *Result,
    batches: std.ArrayList(Batch) = .empty,

    fn asSink(s: *ResultSink) exec.pipeline.Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) exec.pipeline.Error!exec.pipeline.Flow {
        const s: *ResultSink = @ptrCast(@alignCast(ctx));
        const ra = s.result.arena.allocator();
        const columns = try ra.alloc(Vector, batch.columns.len);
        for (columns, batch.columns, s.result.columns) |*dst, *src, c| {
            dst.* = try Vector.init(ra, c.type, batch.len);
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                try dst.set(ra, i, src.get(i));
            }
        }
        try s.batches.append(ra, .{ .len = batch.len, .columns = columns });
        s.result.row_count += batch.len;
        return .more;
    }
};

// Tests -------------------------------------------------------------------

const testing = std.testing;

fn columnSummary(a: std.mem.Allocator, r: *const Result) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.columns, 0..) |c, i| try out.print(a, "{s}{s} {f}", .{ if (i == 0) "" else " | ", c.name, c.type });
    return out.items;
}

fn expectColumns(s: *Session, text: []const u8, expected: []const u8) !void {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    switch (outcome) {
        .failure => |f| {
            std.debug.print("{s}: {f}\n", .{ text, &f });
            return error.TestUnexpectedResult;
        },
        .result => |*r| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try testing.expectEqualStrings(expected, try columnSummary(arena.allocator(), r));
        },
    }
}

test "results have named, typed columns and rows" {
    var db = Database.init(testing.allocator, testing.io);
    defer db.deinit();
    var s = db.session();
    var outcome = try s.execute("SELECT y, x FROM (VALUES (1, 'a'), (2, 'a string longer than twelve')) AS t(x, y)");
    defer outcome.deinit();
    const r = &outcome.result;
    try testing.expectEqual(2, r.row_count);
    var it = r.rows();
    try testing.expect(it.next());
    try testing.expectEqualStrings("a", it.value(0).varchar);
    try testing.expectEqual(Value{ .int = 1 }, it.value(1));
    try testing.expect(it.next());
    try testing.expectEqualStrings("a string longer than twelve", it.value(0).varchar);
    try testing.expect(!it.next());
}

test "column names and types through the session API" {
    var db = Database.init(testing.allocator, testing.io);
    defer db.deinit();
    var s = db.session();
    // query-execution: Empty result keeps its columns
    try expectColumns(&s, "SELECT 1 AS x WHERE false", "x BIGINT");
    // Result column names
    try expectColumns(&s, "SELECT 1 + 2, upper('a'), x * 2 FROM (VALUES (1)) AS t(x)", "1 + 2 BIGINT | upper('a') VARCHAR | x * 2 BIGINT");
    try expectColumns(&s, "SELECT UPPER(  'a'  ),  1\n+   2", "UPPER( 'a' ) VARCHAR | 1 + 2 BIGINT");
    try expectColumns(&s, "SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)", "x BIGINT | y BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT 1 + 1, 1 + 1, 1 + 1", "1 + 1 BIGINT | 1 + 1_1 BIGINT | 1 + 1_2 BIGINT");
    try expectColumns(&s, "SELECT \"x + 1\" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s", "x + 1 BIGINT");
    // Name matching
    try expectColumns(&s, "SELECT customerid, CUSTOMERID AS c FROM (SELECT 1 AS CustomerID) AS t", "CustomerID BIGINT | c BIGINT");
    // Execute SQL queries without tables
    try expectColumns(&s, "SELECT 1 + 2 AS three, 'a' || 'b' AS s", "three BIGINT | s VARCHAR");
    try expectColumns(&s, "VALUES (1, 'a'), (2, 'b')", "column1 BIGINT | column2 VARCHAR");
    try expectColumns(&s, "SELECT t.*, 0 AS z FROM (VALUES (1, 'a')) AS t(x, y)", "x BIGINT | y VARCHAR | z BIGINT");
    // Aggregate functions: columns named after their text
    try expectColumns(&s, "SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)", "1 + 2 BIGINT | upper('a') VARCHAR | count(*) BIGINT");
    // GROUP BY: grouping and ordering by expressions; no rows keep their columns
    try expectColumns(&s, "SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2", "x % 2 BIGINT | count(*) BIGINT");
    try expectColumns(&s, "SELECT x, count(*) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY x", "x BIGINT | count(*) BIGINT");
}

test "failures carry category, message and hint" {
    var db = Database.init(testing.allocator, testing.io);
    defer db.deinit();
    var s = db.session();
    const cases = [_]struct { text: []const u8, category: Category, fragment: []const u8, hint: ?[]const u8 }{
        .{ .text = "SELEC 1", .category = .syntax, .fragment = "SELEC", .hint = null },
        .{ .text = "SELECT foo", .category = .binding, .fragment = "\"foo\"", .hint = null },
        .{ .text = "SELECT CAST('abc' AS INTEGER)", .category = .type, .fragment = "abc", .hint = null },
        .{ .text = "SELECT x / 0 FROM (VALUES (1)) AS t(x)", .category = .execution, .fragment = "division by zero", .hint = "NULLIF" },
    };
    for (cases) |case| {
        var outcome = try s.execute(case.text);
        defer outcome.deinit();
        const f = outcome.failure;
        try testing.expectEqual(case.category, f.category);
        try testing.expect(std.mem.indexOf(u8, f.message, case.fragment) != null);
        if (case.hint) |h| try testing.expect(std.mem.indexOf(u8, f.hint.?, h) != null);
    }
    var outcome = try s.execute("SELECT 1 / 0");
    defer outcome.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{&outcome.failure});
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "Error [execution]: division by zero in 1 / 0\nHint: "));
}

test "a type added at runtime" {
    // Design D3 of numeric-types: only Zig code adds types in this step.
    var db = Database.init(testing.allocator, testing.io);
    defer db.deinit();
    _ = try db.types.add(db.allocator(), "label", .varchar);
    try testing.expectError(error.NameTaken, db.types.add(db.allocator(), "INTEGER", .bigint));
    try testing.expectError(error.NameTaken, db.types.add(db.allocator(), "Label", .bigint));
    var s = db.session();
    {
        var outcome = try s.execute("SELECT typeof(CAST(NULL AS label)) AS t, CAST(NULL AS label) AS v");
        defer outcome.deinit();
        try expectColumns(&s, "SELECT CAST(NULL AS label) AS v", "v LABEL");
        var it = outcome.result.rows();
        try testing.expect(it.next());
        try testing.expectEqualStrings("LABEL", it.value(0).varchar);
        try testing.expectEqual(Value.null, it.value(1));
    }
    const failures = [_]struct { []const u8, Category, []const u8 }{
        .{ "SELECT CAST('x' AS label)", .type, "LABEL" },
        .{ "SELECT CAST(CAST(NULL AS label) AS VARCHAR)", .type, "LABEL" },
        .{ "SELECT CAST(NULL AS label) = 'x'", .type, "LABEL" },
        .{ "SELECT CAST(NULL AS label(3))", .type, "LABEL" },
    };
    for (failures) |f| {
        var outcome = try s.execute(f[0]);
        defer outcome.deinit();
        try testing.expectEqual(f[1], outcome.failure.category);
        try testing.expect(std.mem.indexOf(u8, outcome.failure.message, f[2]) != null);
    }
}

test "statement memory is released" {
    var db = Database.init(testing.allocator, testing.io);
    defer db.deinit();
    var s = db.session();
    try testing.expectEqual(0, db.bytesUsed());
    var outcome = try s.execute("SELECT x || ' and a long suffix' FROM (VALUES ('a'), ('b')) AS t(x)");
    // Only the result remains allocated.
    try testing.expect(db.bytesUsed() > 0);
    outcome.deinit();
    try testing.expectEqual(0, db.bytesUsed());
    var failed = try s.execute("SELECT 10 / x FROM (VALUES (5), (0)) AS t(x)");
    failed.deinit();
    try testing.expectEqual(0, db.bytesUsed());
}

test "running out of memory is a resources failure" {
    // Fail an allocation in the middle of execution; the failure itself is
    // still reported (its strings are small and allocated after the failure).
    var fail_index: usize = 1;
    var saw_resources = false;
    while (fail_index < 200) : (fail_index += 7) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var db = Database.init(failing.allocator(), testing.io);
        var s = db.session();
        var outcome = s.execute("SELECT x * 2 FROM (VALUES (1), (2), (3)) AS t(x)") catch continue;
        defer outcome.deinit();
        if (outcome == .failure) {
            try testing.expectEqual(Category.resources, outcome.failure.category);
            saw_resources = true;
        }
    }
    try testing.expect(saw_resources);
}
