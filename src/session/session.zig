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
const parquet_mod = @import("../parquet.zig");
const AccountingAllocator = @import("accounting.zig").AccountingAllocator;
const Extensions = @import("extensions.zig").Extensions;
pub const settings = @import("settings.zig");

const Vector = exec.vector.Vector;
const Batch = exec.vector.Batch;
pub const Column = plan.bound.Column;
pub const Value = types.Value;
pub const Category = types.Category;
pub const Zone = types.Zone;

pub const Database = struct {
    accounting: AccountingAllocator,
    /// File access (Parquet files in `FROM`).
    io: std.Io,
    /// Loaded extensions and the functions they registered (`LOAD`).
    extensions: Extensions = .{},
    /// Type names and the types added at runtime (design D3 of
    /// numeric-types).
    types: types.TypeRegistry = .{},
    /// The zoneinfo directory and the zones loaded from it (design D3 of
    /// time-zones).
    zones: types.Zones,
    /// List types, interned (design D5 of binary-lists-lz4).
    lists: types.ListTypes,
    /// RFC 7932's dictionary for Brotli pages, unpacked on first use
    /// (design D2 of parquet-writers).
    brotli: parquet_mod.brotli.Dictionary,
    /// The settings new sessions start with.
    defaults: settings.Settings,
    /// The tables (design D2 of in-memory-tables), through the accounting
    /// allocator.
    tables: exec.table.Catalog = .{},

    /// How a database is opened (design D4 of time-zones).
    pub const Options = struct {
        /// The operating system's time zone database; must outlive the
        /// database.
        zoneinfo_dir: []const u8 = "/usr/share/zoneinfo",
        /// The time zone new sessions start in; a name that is no zone
        /// falls back to `UTC`.
        time_zone: []const u8 = "UTC",
    };

    /// `backing` provides all memory; the database counts what it uses.
    /// `io` is used to read files and the clock. The result must not be
    /// copied once sessions use it.
    pub fn init(backing: std.mem.Allocator, io: std.Io, options: Options) Database {
        var db: Database = .{
            .accounting = .init(backing),
            .io = io,
            .zones = undefined,
            .lists = undefined,
            // Through `backing`, like the zones: a fixed part of the engine,
            // not counted against `memory_limit`.
            .brotli = .init(backing),
            .defaults = .{ .time_zone = .utc },
        };
        // The zones' arena allocates through `backing`: the accounting
        // allocator would point into this function's copy of the database.
        db.zones = .init(backing, io, options.zoneinfo_dir);
        // Through `backing` too: list types live as long as the database.
        db.lists = .init(backing, io);
        db.defaults.time_zone = db.zones.lookup(options.time_zone) catch .utc;
        return db;
    }

    /// Frees the registries and zones and closes the loaded extensions'
    /// libraries.
    pub fn deinit(db: *Database) void {
        db.tables.deinit(db.allocator());
        db.extensions.deinit(db.allocator());
        db.types.deinit(db.allocator());
        db.zones.deinit();
        db.lists.deinit();
        db.brotli.deinit();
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
        return .{ .db = db, .settings = db.defaults };
    }
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const Column,
    batches: []const Batch,
    row_count: usize,
    /// The zone `TIMESTAMP WITH TIME ZONE` values are shown in: the
    /// session's when the statement ran.
    time_zone: Zone = .utc,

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
    /// `SET` changes them for the session's later statements.
    settings: settings.Settings,

    /// Executes one statement. Only running out of memory while reporting a
    /// failure is returned as an error.
    pub fn execute(s: *Session, text: []const u8) error{OutOfMemory}!Outcome {
        const gpa = s.db.allocator();
        var statement_arena = std.heap.ArenaAllocator.init(gpa);
        defer statement_arena.deinit();
        const a = statement_arena.allocator();
        var d: types.Diagnostic = .{ .arena = a };

        var result: Result = .{ .arena = .init(gpa), .columns = &.{}, .batches = &.{}, .row_count = 0, .time_zone = s.settings.time_zone };
        var ok = false;
        defer if (!ok) result.deinit();

        runStatement(s, a, text, &d, &result) catch |err| switch (err) {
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

fn runStatement(s: *Session, a: std.mem.Allocator, text: []const u8, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const db = s.db;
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
        .query, .create_table, .insert, .drop_table => {},
        // A result without columns and rows.
        .load => |l| return db.extensions.load(gpa, io, l.path, d),
        .set => |set| return settings.set(&db.zones, &s.settings, &db.defaults, set, d),
        .reset => |r| return settings.reset(&s.settings, &db.defaults, r.name, d),
        .show => |show| return showSetting(s, show.name, d, result),
    }
    // The table versions the statement reads, held until it ends (design
    // D2 of in-memory-tables), also after a failure.
    var held: Held = .{ .db = db, .arena = a };
    defer held.release();
    // The statement's start and zone (design D5 of time-zones): one instant
    // and one zone for every part of the statement.
    const now = @divFloor(std.Io.Clock.real.now(io).nanoseconds, 1000);
    const env: plan.binder.Env = .{
        .io = io,
        .functions = &db.extensions.registry,
        .types = &db.types,
        .time_zone = s.settings.time_zone,
        .zones = &db.zones,
        .lists = &db.lists,
        .now = @intCast(now),
        .settings = .{ .ctx = s, .value = settingValue },
        .tables = .{ .ctx = &held, .find = Held.find },
    };
    const exec_env: exec.pipeline.Env = .{ .io = io, .time_zone = s.settings.time_zone, .zones = &db.zones, .brotli = &db.brotli };
    switch (statement) {
        .create_table => |ct| return createTable(db, a, env, exec_env, text, ct, d, result),
        .insert => |ins| {
            const ip = try plan.binder.bindInsert(a, env, text, ins, d);
            const t = db.tables.find(ip.table.name) orelse return d.fail(.internal, "table \"{s}\" vanished", .{ip.table.name});
            return countResult(result, try insertRows(gpa, t, exec_env, &ip.plan, d));
        },
        .drop_table => |dt| {
            if (!db.tables.drop(gpa, dt.name.value) and !dt.if_exists) {
                return d.fail(.binding, "table \"{s}\" does not exist", .{dt.name.value});
            }
            return;
        },
        else => {},
    }
    const p = try plan.binder.bind(a, env, text, statement, d);
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, p.query.columns.len);
    for (columns, p.query.columns) |*c, src| c.* = .{ .name = try ra.dupe(u8, src.name), .type = src.type };
    result.columns = columns;

    var sink: ResultSink = .{ .result = result };
    try exec.pipeline.run(gpa, exec_env, &p, d, sink.asSink());
    result.batches = sink.batches.items;
}

/// The table versions a statement has bound (design D2 of
/// in-memory-tables): each looked-up table's current version, retained
/// until the statement ends.
const Held = struct {
    db: *Database,
    /// The statement's arena.
    arena: std.mem.Allocator,
    versions: std.ArrayList(*exec.table.Version) = .empty,

    fn find(ctx: *anyopaque, name: []const u8) error{OutOfMemory}!?plan.binder.TableInfo {
        const h: *Held = @ptrCast(@alignCast(ctx));
        const t = h.db.tables.find(name) orelse return null;
        const columns = try h.arena.alloc(plan.binder.StoredColumn, t.columns.len);
        for (columns, t.columns) |*o, c| o.* = .{ .name = c.name, .type = c.type, .not_null = c.not_null };
        try h.versions.append(h.arena, t.current);
        t.current.retain();
        return .{ .name = t.name, .columns = columns, .defaults = t.defaults, .version = t.current };
    }

    fn release(h: *Held) void {
        for (h.versions.items) |v| v.release(h.db.allocator());
    }
};

/// Runs an insert's plan into `t` and publishes the rows (design D7 of
/// in-memory-tables); on failure nothing changes. Returns the row count.
fn insertRows(gpa: std.mem.Allocator, t: *exec.table.Table, env: exec.pipeline.Env, p: *const plan.bound.Plan, d: *types.Diagnostic) error{ Sql, OutOfMemory }!u64 {
    var ins = try exec.insert.Insert.begin(gpa, t);
    ins.run(env, p, d) catch |err| {
        ins.abort();
        return err;
    };
    const rows = ins.rows();
    try ins.commit();
    return rows;
}

/// `CREATE TABLE` (design D4, D7, D9 of in-memory-tables).
fn createTable(db: *Database, a: std.mem.Allocator, env: plan.binder.Env, exec_env: exec.pipeline.Env, text: []const u8, ct: sql.ast.CreateTable, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const gpa = db.allocator();
    if (db.tables.find(ct.name.value)) |existing| {
        // IF NOT EXISTS: nothing runs.
        if (ct.if_not_exists) return if (ct.query != null) countResult(result, 0);
        if (!ct.or_replace) return d.fail(.binding, "table \"{s}\" already exists", .{existing.name});
    }
    const def = try plan.binder.bindCreateTable(a, env, text, ct, d);
    const columns = try a.alloc(exec.table.Column, def.columns.len);
    for (columns, def.columns) |*o, c| o.* = .{ .name = c.name, .type = c.type, .not_null = c.not_null };
    const keys = try a.alloc(exec.table.Definition.KeyDefinition, def.keys.len);
    for (keys, def.keys) |*o, k| o.* = .{ .primary = k.primary, .columns = k.columns };
    const t = try exec.table.Table.create(gpa, .{ .name = def.name, .columns = columns, .defaults = def.defaults, .keys = keys });
    var added = false;
    defer if (!added) t.destroy(gpa);
    var rows: u64 = 0;
    if (def.plan) |*p| rows = try insertRows(gpa, t, exec_env, p, d);
    // Replacing destroys the old table; statements holding its version
    // keep reading it.
    try db.tables.put(gpa, t);
    added = true;
    if (def.plan != null) try countResult(result, rows);
}

/// One row of the `BIGINT` column `count`.
fn countResult(result: *Result, rows: u64) error{OutOfMemory}!void {
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, 1);
    columns[0] = .{ .name = "count", .type = .bigint };
    const vectors = try ra.alloc(Vector, 1);
    vectors[0] = try Vector.init(ra, .bigint, 1);
    try vectors[0].set(ra, 0, .{ .int = @intCast(rows) });
    const batches = try ra.alloc(Batch, 1);
    batches[0] = .{ .len = 1, .columns = vectors };
    result.columns = columns;
    result.batches = batches;
    result.row_count = 1;
}

/// `current_setting(name)` for the binder: the value as text, or a
/// `binding` failure for an unknown name.
fn settingValue(ctx: *anyopaque, a: std.mem.Allocator, name: []const u8, d: *types.Diagnostic) error{ Sql, OutOfMemory }![]const u8 {
    const s: *Session = @ptrCast(@alignCast(ctx));
    return settings.value(a, &s.settings, try settings.findOrFail(name, d));
}

/// `SHOW name`: one row of the `VARCHAR` columns `name` and `value`.
fn showSetting(s: *Session, name: []const u8, d: *types.Diagnostic, result: *Result) error{ Sql, OutOfMemory }!void {
    const setting = try settings.findOrFail(name, d);
    const ra = result.arena.allocator();
    const columns = try ra.alloc(Column, 2);
    columns[0] = .{ .name = "name", .type = .varchar };
    columns[1] = .{ .name = "value", .type = .varchar };
    const vectors = try ra.alloc(Vector, 2);
    vectors[0] = try Vector.init(ra, .varchar, 1);
    try vectors[0].set(ra, 0, .{ .varchar = setting.name() });
    vectors[1] = try Vector.init(ra, .varchar, 1);
    try vectors[1].set(ra, 0, .{ .varchar = try settings.value(ra, &s.settings, setting) });
    const batches = try ra.alloc(Batch, 1);
    batches[0] = .{ .len = 1, .columns = vectors };
    result.columns = columns;
    result.batches = batches;
    result.row_count = 1;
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
    var db = Database.init(testing.allocator, testing.io, .{});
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
    var db = Database.init(testing.allocator, testing.io, .{});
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
    // query-execution spec, "SELECT * EXCLUDE and REPLACE" and "DISTINCT ON".
    try expectColumns(&s, "SELECT * EXCLUDE (X, \"y\") FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE x FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * EXCLUDE (g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g", "x BIGINT | y VARCHAR | z BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE (t.g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g", "x BIGINT | y VARCHAR | g BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE (g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) USING (g)", "x BIGINT | y VARCHAR | z BIGINT");
    try expectColumns(&s, "SELECT t.* EXCLUDE (x), u.* FROM (VALUES (1, 3, 'a')) AS t(g, x, y), (VALUES (1, 9)) AS u(g, z)", "g BIGINT | y VARCHAR | g BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT * REPLACE (x * 10 AS x) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g BIGINT | x BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * REPLACE (upper(y) AS y, 'q' AS g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "g VARCHAR | x BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * EXCLUDE (g) REPLACE (x + 1 AS x) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "x BIGINT | y VARCHAR");
    try expectColumns(&s, "SELECT * REPLACE (t.g * 10 AS g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g", "g BIGINT | x BIGINT | y VARCHAR | g BIGINT | z BIGINT");
    try expectColumns(&s, "SELECT * EXCLUDE (g, x, y), 0 AS zero FROM (VALUES (1, 3, 'a')) AS t(g, x, y)", "zero BIGINT");
    try expectColumns(&s, "SELECT 1 AS exclude, replace('ab', 'a', 'c') AS replace", "exclude BIGINT | replace VARCHAR");
    try expectColumns(&s, "SELECT 2 exclude", "exclude BIGINT");
    try expectColumns(&s, "SELECT DISTINCT ON (a) g AS a, x FROM (VALUES (1, 3)) AS t(g, x) ORDER BY a, x", "a BIGINT | x BIGINT");
    try expectColumns(&s, "SELECT DISTINCT ON (g) x FROM (VALUES (1, 3)) AS t(g, x) ORDER BY g % 2", "x BIGINT");
    // Aggregate functions: columns named after their text
    try expectColumns(&s, "SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)", "1 + 2 BIGINT | upper('a') VARCHAR | count(*) BIGINT");
    // GROUP BY: grouping and ordering by expressions; no rows keep their columns
    try expectColumns(&s, "SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2", "x % 2 BIGINT | count(*) BIGINT");
    try expectColumns(&s, "SELECT x, count(*) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY x", "x BIGINT | count(*) BIGINT");
}

test "failures carry category, message and hint" {
    var db = Database.init(testing.allocator, testing.io, .{});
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

fn expectText(s: *Session, text: []const u8, expected: []const u8) !void {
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
            var it = r.rows();
            try testing.expect(it.next());
            try testing.expectEqualStrings(expected, try types.value.toText(arena.allocator(), it.value(0), r.columns[0].type, r.time_zone));
            try testing.expect(!it.next());
        },
    }
}

test "settings are per session" {
    // sql-admin spec, "Settings are per session"; SET returns no columns
    // and no rows, SHOW the columns name and value.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var one = db.session();
    var two = db.session();
    {
        var outcome = try one.execute("SET TimeZone = 'Asia/Tokyo'");
        defer outcome.deinit();
        try testing.expectEqual(0, outcome.result.columns.len);
        try testing.expectEqual(0, outcome.result.row_count);
    }
    try expectColumns(&one, "SHOW TimeZone", "name VARCHAR | value VARCHAR");
    try expectText(&one, "SELECT current_setting('TimeZone')", "Asia/Tokyo");
    try expectText(&two, "SELECT current_setting('TimeZone')", "UTC");
    // A database opened with another default.
    var tokyo = Database.init(testing.allocator, testing.io, .{ .time_zone = "Asia/Tokyo" });
    defer tokyo.deinit();
    var three = tokyo.session();
    try expectText(&three, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00'", "2024-07-01 21:00:00+09");
    // An unknown default falls back to UTC.
    var nowhere = Database.init(testing.allocator, testing.io, .{ .time_zone = "Nowhere/City" });
    defer nowhere.deinit();
    var four = nowhere.session();
    try expectText(&four, "SELECT current_setting('TimeZone')", "UTC");
}

test "without a time zone database" {
    // sql-types spec, "Without a time zone database": offsets and UTC work,
    // names fail with a message naming the directory.
    var db = Database.init(testing.allocator, testing.io, .{ .zoneinfo_dir = ".zig-cache/tmp/no-such-zoneinfo" });
    defer db.deinit();
    var s = db.session();
    try expectText(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE '+02:00'", "2024-07-01 14:00:00");
    try expectText(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'UTC'", "2024-07-01 12:00:00");
    var outcome = try s.execute("SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin'");
    defer outcome.deinit();
    try testing.expectEqual(Category.execution, outcome.failure.category);
    try testing.expect(std.mem.indexOf(u8, outcome.failure.message, "Europe/Berlin") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.failure.message, ".zig-cache/tmp/no-such-zoneinfo") != null);
}

test "AT TIME ZONE binds tighter than + and leaves AT a name" {
    // query-execution spec, "Precedence": the column names.
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    try expectColumns(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' + INTERVAL '1 hour' AS a, x at FROM (VALUES (1)) AS t(x)", "a TIMESTAMP | at BIGINT");
    try expectText(&s, "SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' + INTERVAL '1 hour'", "2024-07-01 15:00:00");
}

test "a type added at runtime" {
    // Design D3 of numeric-types: only Zig code adds types in this step.
    var db = Database.init(testing.allocator, testing.io, .{});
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
    var db = Database.init(testing.allocator, testing.io, .{});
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
        var db = Database.init(failing.allocator(), testing.io, .{});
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

test "A partition directory that is not UTF-8" {
    // parquet-reader spec, "Paths that are not valid UTF-8": the bytes
    // \xFC and \xFF in directory names become U+FFFD in `filename`, keys
    // and values. macOS refuses such names: skipped there.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const parquet = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/glob/a.parquet", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(parquet);
    for ([_][]const u8{ "t/region=M\xFCnchen", "t/k\xFF=1" }) |dir| {
        tmp.dir.createDirPath(io, dir) catch return error.SkipZigTest;
        const file = try std.mem.concat(testing.allocator, u8, &.{ dir, "/a.parquet" });
        defer testing.allocator.free(file);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = parquet });
    }
    var buf: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/t/", .{tmp.sub_path});

    var db = Database.init(testing.allocator, io, .{});
    defer db.deinit();
    var s = db.session();
    var sql_buf: [512]u8 = undefined;
    var outcome = try s.execute(try std.fmt.bufPrint(&sql_buf, "SELECT f, region, filename FROM '{s}region=*/*.parquet'", .{root}));
    defer outcome.deinit();
    try testing.expect(outcome == .result);
    const r = &outcome.result;
    var it = r.rows();
    try testing.expect(it.next());
    try testing.expectEqualStrings("a", it.value(0).varchar);
    try testing.expectEqualStrings("M\u{FFFD}nchen", it.value(1).varchar);
    var want_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}region=M\u{FFFD}nchen/a.parquet", .{root}), it.value(2).varchar);
    try testing.expect(!it.next());

    var keys = try s.execute(try std.fmt.bufPrint(&sql_buf, "SELECT * FROM '{s}k*/*.parquet'", .{root}));
    defer keys.deinit();
    try testing.expect(keys == .result);
    try testing.expectEqual(2, keys.result.columns.len);
    try testing.expectEqualStrings("f", keys.result.columns[0].name);
    try testing.expectEqualStrings("k\u{FFFD}", keys.result.columns[1].name);
    var kit = keys.result.rows();
    try testing.expect(kit.next());
    try testing.expectEqualStrings("a", kit.value(0).varchar);
    try testing.expectEqual(Value{ .int = 1 }, kit.value(1));
}

fn expectOk(s: *Session, text: []const u8) !void {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    if (outcome == .failure) {
        std.debug.print("{s}: {f}\n", .{ text, &outcome.failure });
        return error.TestUnexpectedResult;
    }
}

test "tables: names keep their spelling, scans leave segments unchanged, nothing leaks (design D3 of in-memory-tables)" {
    var db = Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    try expectOk(&s, "CREATE TABLE Items (Id INTEGER, Name VARCHAR, Tags INTEGER)");
    try expectColumns(&s, "SELECT * FROM items", "Id INTEGER | Name VARCHAR | Tags INTEGER");
    try expectColumns(&s, "INSERT INTO ITEMS VALUES (1, 'a string longer than twelve', NULL), (2, 'b', 5)", "count BIGINT");
    try expectColumns(&s, "CREATE TABLE l AS SELECT i FROM 'testdata/lists.parquet'", "count BIGINT");
    try expectColumns(&s, "SELECT * FROM l", "i INTEGER[]");

    // Filters, projections, sorts, joins and aggregates over the table.
    const t = db.tables.find("items").?;
    const segment = t.current.segments[0];
    try expectOk(&s, "SELECT Id * 10, upper(Name), coalesce(Tags, 0) FROM items WHERE Id > 1 OR Name LIKE 'a%'");
    try expectOk(&s, "SELECT a.Id, b.Name FROM items a JOIN items b ON a.Id = b.Id ORDER BY b.Name DESC");
    try expectOk(&s, "SELECT Name, count(*) FROM items GROUP BY Name HAVING count(*) > 0");
    try expectOk(&s, "SELECT DISTINCT Tags FROM items WHERE Tags IS NULL");
    try testing.expectEqual(2, segment.len);
    try testing.expectEqual(Value{ .int = 1 }, segment.columns[0].get(0));
    try testing.expectEqualStrings("a string longer than twelve", segment.columns[1].get(0).varchar);
    try testing.expectEqual(Value.null, segment.columns[2].get(0));
    try testing.expectEqual(Value{ .int = 5 }, segment.columns[2].get(1));
    try testing.expectEqualStrings("b", segment.columns[1].get(1).varchar);

    // Table data counts against the database's memory; dropping frees it.
    const with_tables = db.bytesUsed();
    try expectOk(&s, "DROP TABLE items");
    try expectOk(&s, "DROP TABLE l");
    try testing.expect(db.bytesUsed() < with_tables);
}
