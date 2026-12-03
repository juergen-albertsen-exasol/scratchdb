//! The subqueries and materialized CTEs of one statement (design D4 of
//! zig-ctes-subqueries). A `Runner` lives as long as the statement runs
//! and holds one result slot per subquery and one row buffer per CTE.
//! Both are filled when first asked for, by running the subquery's or
//! CTE's plan as a pipeline of its own inside the push that asked, so a
//! subquery that no row reaches never runs, and none runs twice.
//!
//! Results: a scalar subquery's value (an error at a second row), whether
//! an `EXISTS` subquery has a row (it stops at the first), or the set of an
//! `IN` or quantified subquery: its distinct non-NULL values in a hash
//! table, whether a row was NULL, the row count and the smallest and
//! largest value. Memory comes from the allocator given to `init` (the
//! session's accounting allocator) and is freed by `deinit`, also after
//! errors.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval = @import("eval.zig");
const hash = @import("hash.zig");
const sort = @import("sort.zig");
const pipeline = @import("pipeline.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const Value = types.Value;

pub const Error = eval.Error;

pub const Runner = struct {
    gpa: std.mem.Allocator,
    plan: *const bound.Plan,
    /// How to run a query; set by the pipeline before the first use.
    exec: *const pipeline.Exec = undefined,
    results: []eval.SubqueryResult,
    /// Per subquery: whether `results` holds its result.
    done: []bool,
    /// Sets built so far (their hash tables need `deinit`).
    sets: std.ArrayList(*eval.SubquerySet) = .empty,
    /// Per CTE slot: its rows, once a materialized CTE ran.
    buffers: []std.ArrayList(Batch),
    filled: []bool,
    /// Scalar values' strings, set bounds and CTE rows.
    storage: std.heap.ArenaAllocator,
    /// Counts runs, for tests.
    runs: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, plan: *const bound.Plan) error{OutOfMemory}!Runner {
        const results = try gpa.alloc(eval.SubqueryResult, plan.subqueries.len);
        errdefer gpa.free(results);
        const done = try gpa.alloc(bool, plan.subqueries.len);
        errdefer gpa.free(done);
        @memset(done, false);
        const buffers = try gpa.alloc(std.ArrayList(Batch), plan.ctes);
        errdefer gpa.free(buffers);
        @memset(buffers, .empty);
        const filled = try gpa.alloc(bool, plan.ctes);
        @memset(filled, false);
        return .{ .gpa = gpa, .plan = plan, .results = results, .done = done, .buffers = buffers, .filled = filled, .storage = .init(gpa) };
    }

    pub fn deinit(r: *Runner) void {
        for (r.sets.items) |set| {
            set.values.deinit();
            r.gpa.destroy(set);
        }
        r.sets.deinit(r.gpa);
        for (r.buffers) |*b| b.deinit(r.gpa);
        r.gpa.free(r.buffers);
        r.gpa.free(r.filled);
        r.gpa.free(r.results);
        r.gpa.free(r.done);
        r.storage.deinit();
    }

    /// What `eval` needs to reach the results.
    pub fn access(r: *Runner) eval.Subqueries {
        return .{ .list = r.plan.subqueries, .ctx = r, .result = result };
    }

    fn result(ctx: *anyopaque, index: u32) Error!*const eval.SubqueryResult {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (!r.done[index]) {
            r.results[index] = try r.run(&r.plan.subqueries[index]);
            r.done[index] = true;
        }
        return &r.results[index];
    }

    fn run(r: *Runner, sub: *const bound.Subquery) Error!eval.SubqueryResult {
        r.runs += 1;
        switch (sub.kind) {
            .scalar => {
                var c: Scalar = .{ .r = r, .sub = sub };
                try pipeline.runQuery(r.exec, sub.query, c.sink());
                return .{ .value = c.value };
            },
            .exists => {
                var c: Exists = .{};
                try pipeline.runQuery(r.exec, sub.query, c.sink());
                return .{ .exists = c.found };
            },
            .in, .quantified => {
                const storage = r.storage.allocator();
                const column_types = try storage.dupe(types.SqlType, &.{sub.query.columns[0].type});
                const bounds = try Vector.init(storage, column_types[0], 2);
                try r.sets.ensureUnusedCapacity(r.gpa, 1);
                const set = try r.gpa.create(eval.SubquerySet);
                set.* = .{ .values = .init(r.gpa, column_types), .has_null = false, .rows = 0, .bounds = bounds };
                // Owned by the runner from here on, also after errors.
                r.sets.appendAssumeCapacity(set);
                var c: Set = .{ .r = r, .set = set, .arena = .init(r.gpa) };
                defer c.arena.deinit();
                try pipeline.runQuery(r.exec, sub.query, c.sink());
                return .{ .set = set };
            },
        }
    }

    /// The rows of a materialized CTE, run on first use (design D4). The
    /// run ignores `stop`: another reference may need every row.
    pub fn cteRows(r: *Runner, cte: *const bound.Cte) Error![]const Batch {
        if (cte.slot >= r.buffers.len) return r.exec.d.fail(.internal, "CTE slot {d} is not in the plan", .{cte.slot});
        if (!r.filled[cte.slot]) {
            r.runs += 1;
            var c: Buffer = .{ .r = r, .rows = &r.buffers[cte.slot], .query = cte.query };
            try pipeline.runQuery(r.exec, cte.query, c.sink());
            r.filled[cte.slot] = true;
        }
        return r.buffers[cte.slot].items;
    }
};

/// Keeps a scalar subquery's one value; a second row is an error.
const Scalar = struct {
    r: *Runner,
    sub: *const bound.Subquery,
    value: Value = .null,
    rows: u64 = 0,

    fn sink(c: *Scalar) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Scalar = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        c.rows += batch.len;
        if (c.rows > 1) {
            const r = c.r;
            return r.exec.d.failHint(.execution, "more than one row returned by the subquery {s}, which is used as a value", .{c.sub.span.text(r.exec.text)}, "add LIMIT 1, or use an aggregate such as max(...) to get one value", .{});
        }
        var v = batch.columns[0].get(0);
        if (v == .varchar) v = .{ .varchar = try c.r.storage.allocator().dupe(u8, v.varchar) };
        c.value = v;
        // Go on: a second row is an error.
        return .more;
    }
};

/// Whether a subquery returns a row; stops at the first.
const Exists = struct {
    found: bool = false,

    fn sink(c: *Exists) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Exists = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        c.found = true;
        return .stop;
    }
};

/// Builds the set of an `IN` or quantified subquery.
const Set = struct {
    r: *Runner,
    set: *eval.SubquerySet,
    /// Per batch.
    arena: std.heap.ArenaAllocator,

    fn sink(c: *Set) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Set = @ptrCast(@alignCast(ctx));
        _ = c.arena.reset(.retain_capacity);
        const set = c.set;
        const column = batch.columns[0..1];
        const x = &column[0];
        const sel = try c.arena.allocator().alloc(u16, batch.len);
        var added: u32 = 0;
        const storage = c.r.storage.allocator();
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            if (!x.isValid(i)) {
                set.has_null = true;
                continue;
            }
            if ((try set.values.findOrInsert(column, i)).new) {
                sel[added] = @intCast(i);
                added += 1;
                // Only a new value can be a new minimum or maximum.
                if (!set.bounds.isValid(0) or sort.orderAt(x, i, &set.bounds, 0) == .lt) try set.bounds.set(storage, 0, x.get(i));
                if (!set.bounds.isValid(1) or sort.orderAt(x, i, &set.bounds, 1) == .gt) try set.bounds.set(storage, 1, x.get(i));
            }
        }
        try set.values.commit(column, sel[0..added]);
        set.rows += batch.len;
        return .more;
    }
};

/// Copies a CTE's rows into its buffer.
const Buffer = struct {
    r: *Runner,
    rows: *std.ArrayList(Batch),
    query: *const bound.Query,

    fn sink(c: *Buffer) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Buffer = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        const a = c.r.storage.allocator();
        const column_types = try a.alloc(types.SqlType, batch.columns.len);
        for (column_types, batch.columns) |*t, col| t.* = col.type;
        const columns = try sort.copyRows(a, column_types, batch.columns, batch.len, null);
        try c.rows.append(c.r.gpa, .{ .len = batch.len, .columns = columns });
        return .more;
    }
};

// Tests: run whole statements with the testing allocator (leaks fail) and
// count the runs of subqueries and CTEs.

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("../plan/binder.zig");

const Outcome = struct {
    rows: u64 = 0,
    /// The first column of the first row, as text.
    first: []const u8 = "",
    runs: u32 = 0,
    ok: bool = true,
};

const Count = struct {
    a: std.mem.Allocator,
    out: *Outcome,
    column_type: types.SqlType,

    fn sink(c: *Count) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Count = @ptrCast(@alignCast(ctx));
        if (c.out.rows == 0 and batch.len > 0) {
            const v = batch.columns[0].get(0);
            c.out.first = if (v == .null) "NULL" else try types.value.toText(c.a, v, c.column_type);
        }
        c.out.rows += batch.len;
        return .more;
    }
};

/// Binds `sql` in `a` and runs it on `gpa`, as `pipeline.run` does but
/// with the runner in reach.
fn runCounted(a: std.mem.Allocator, gpa: std.mem.Allocator, sql: []const u8, d: *types.Diagnostic) !Outcome {
    d.* = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, d);
    var out: Outcome = .{};
    var runner = try Runner.init(gpa, &plan);
    defer runner.deinit();
    const x: pipeline.Exec = .{ .gpa = gpa, .env = .{ .io = testing.io }, .text = sql, .d = d, .runner = &runner };
    runner.exec = &x;
    var c: Count = .{ .a = a, .out = &out, .column_type = plan.query.columns[0].type };
    pipeline.runQuery(&x, &plan.query, c.sink()) catch |err| switch (err) {
        error.Sql => out.ok = false,
        else => |e| return e,
    };
    out.runs = runner.runs;
    return out;
}

fn expectRuns(sql: []const u8, first: []const u8, runs: u32) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = undefined;
    const out = try runCounted(arena_state.allocator(), testing.allocator, sql, &d);
    if (!out.ok) {
        std.debug.print("{s}: {s}\n", .{ sql, d.message });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(first, out.first);
    try testing.expectEqual(runs, out.runs);
}

test "a CTE used twice runs once; inlined CTEs and unused ones are not run by the runner" {
    // Default (used twice) and MATERIALIZED: one run; the rows of both
    // references (5,000 x 5,000 pairs would be slow: filter first).
    try expectRuns("WITH t AS (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM t AS a JOIN t AS b ON a.n = b.n", "5000", 1);
    try expectRuns("WITH t AS MATERIALIZED (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM t", "5000", 1);
    // Inlined: each reference runs the query in place, not through the runner.
    try expectRuns("WITH t AS NOT MATERIALIZED (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM t AS a JOIN t AS b ON a.n = b.n", "5000", 0);
    try expectRuns("WITH t AS (SELECT 1 AS x) SELECT x FROM t", "1", 0);
    try expectRuns("WITH t AS (SELECT 1 / 0 AS x) SELECT 1", "1", 0);
    // A materialized CTE under LIMIT: both references see every row.
    try expectRuns("WITH t AS (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM (SELECT n FROM t LIMIT 3) AS a, (SELECT n FROM t ORDER BY n DESC LIMIT 1) AS b", "3", 1);
    try expectRuns("WITH t AS (SELECT n FROM 'testdata/many_rows.parquet') SELECT b.n FROM (SELECT n FROM t LIMIT 1) AS a, (SELECT n FROM t ORDER BY n DESC LIMIT 1) AS b", "4999", 1);
}

test "a subquery runs once per statement, and only when a row needs it" {
    // Three batches of many_rows reach the subquery: one run.
    try expectRuns("SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE n < (SELECT max(n) FROM 'testdata/many_rows.parquet') - 4000", "999", 1);
    try expectRuns("SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE n IN (SELECT n * 2 FROM 'testdata/many_rows.parquet')", "2500", 1);
    // The same subquery written twice is one.
    try expectRuns("SELECT (SELECT 1) + (SELECT 1)", "2", 1);
    // No row reaches it: no run.
    try expectRuns("SELECT CASE WHEN x > 5 THEN (SELECT 1) ELSE 0 END FROM (VALUES (1), (2)) AS t(x)", "0", 0);
    try expectRuns("SELECT x IN (SELECT 1) FROM (VALUES (1)) AS t(x) WHERE x > 1", "", 0);
    // A row that reaches a filter reaches both sides of its AND.
    try expectRuns("SELECT count(*) FROM (VALUES (1)) AS t(x) WHERE x > 1 AND x IN (SELECT 1)", "0", 1);
    // Nested: the inner one runs when the outer one does.
    try expectRuns("SELECT (SELECT (SELECT 2) * 3)", "6", 2);
    // EXISTS stops at the first row; a scalar subquery reads on to check for a second.
    try expectRuns("SELECT EXISTS (SELECT n FROM 'testdata/many_rows.parquet')", "true", 1);
}

fn expectFailure(sql: []const u8, category: types.Category, fragment: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = undefined;
    const out = try runCounted(arena_state.allocator(), testing.allocator, sql, &d);
    try testing.expect(!out.ok);
    try testing.expectEqual(category, d.category);
    const full = try std.mem.concat(arena_state.allocator(), u8, &.{ d.message, " ", d.hint orelse "" });
    if (std.mem.indexOf(u8, full, fragment) == null) {
        std.debug.print("'{s}' not in '{s}'\n", .{ fragment, full });
        return error.TestUnexpectedResult;
    }
}

test "errors inside and after subqueries leave nothing behind" {
    try expectFailure("SELECT (SELECT n FROM 'testdata/many_rows.parquet') AS v", .execution, "more than one row");
    try expectFailure("SELECT (SELECT 'a string longer than twelve bytes' FROM (VALUES (1), (2)) AS u(y))", .execution, "LIMIT 1");
    try expectFailure("SELECT (SELECT 1 / y FROM (VALUES (0)) AS u(y))", .execution, "division by zero");
    try expectFailure("SELECT x FROM (VALUES (1)) AS t(x) WHERE x IN (SELECT 10 / (n - 4000) FROM 'testdata/many_rows.parquet')", .execution, "division by zero");
    // After sets and a CTE buffer were built, with strings in them.
    try expectFailure("WITH c AS (SELECT s, n FROM 'testdata/many_rows.parquet') SELECT s IN (SELECT s FROM c), n > ALL (SELECT n FROM c), 1 / (n - 7) FROM c", .execution, "division by zero");
    try expectFailure("SELECT s FROM 'testdata/many_rows.parquet' WHERE s IN (SELECT s FROM 'testdata/many_rows.parquet') AND (SELECT y FROM (VALUES (1), (2)) AS u(y)) = 1", .execution, "more than one row");
}

test "out of memory at every allocation of a query with a CTE, a scalar and an IN subquery" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = "WITH c AS (SELECT n, s FROM 'testdata/many_rows.parquet' WHERE n < 300) SELECT count(*), max(a.s) FROM c AS a JOIN c AS b USING (n) WHERE n < (SELECT max(n) FROM c) AND a.s IN (SELECT s FROM c WHERE n % 2 = 0) AND n >= ALL (SELECT 0) AND EXISTS (SELECT 1)";
    var d: types.Diagnostic = undefined;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const out = runCounted(a, failing.allocator(), sql, &d) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(out.ok);
            try testing.expectEqualStrings("128", out.first);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}
