//! Push pipelines (design D3): a source pushes batches through a chain of
//! operators into a sink. A query is one pipeline: a source (`VALUES`, a
//! single row, or a Parquet scan in `scan.zig`), then per query level
//!
//!     filter → project (+ hidden sort keys) → [distinct] → [sort | top-N] → [offset/limit]
//!
//! (design D3 of zig-filters-sorting-limits). A derived table does not
//! break the pipeline: its last operator pushes into the first one of the
//! query around it. The sort is the one breaker: a sink for the level's
//! input, whose `finish` then pushes the sorted rows on.
//!
//! Every push returns a `Flow`: `stop` once a `LIMIT` has its rows. Each
//! operator passes it upstream, and sources stop producing (the Parquet scan
//! before its next row group or file).
//!
//! Memory: each stage has an arena that is reset (keeping its capacity) at
//! the start of every batch, so working vectors are reused across batches.
//! A batch pushed downstream is valid only during the push; sinks copy what
//! they keep. Sort and distinct hold their rows in the allocator given to
//! `run` (the session's accounting allocator).
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const scan = @import("scan.zig");
const sort_mod = @import("sort.zig");
const distinct_mod = @import("distinct.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Diagnostic = types.Diagnostic;

pub const Error = eval_mod.Error;
pub const Sink = vector.Sink;
pub const Flow = vector.Flow;

/// What execution needs from outside: file access for Parquet scans
/// (design D4 of zig-parquet-file-sets).
pub const Env = struct {
    io: std.Io,
};

/// Runs `plan`, pushing its result batches into `sink`. On error the sink
/// may have received some batches; callers discard them.
pub fn run(gpa: std.mem.Allocator, env: Env, plan: *const bound.Plan, d: *Diagnostic, sink: Sink) Error!void {
    return runQuery(gpa, env, &plan.query, plan.text, d, sink);
}

fn runQuery(gpa: std.mem.Allocator, env: Env, q: *const bound.Query, text: []const u8, d: *Diagnostic, downstream: Sink) Error!void {
    const limit = try countValue(gpa, q.limit, "LIMIT", text, d);
    const offset = (try countValue(gpa, q.offset, "OFFSET", text, d)) orelse 0;

    var limit_stage: Limit = .{ .arena = .init(gpa), .downstream = downstream, .limit = limit, .offset = offset };
    defer limit_stage.arena.deinit();
    const tail = if (limit != null or offset > 0) limit_stage.asSink() else downstream;

    const projected = try gpa.alloc(types.SqlType, q.projections.len);
    defer gpa.free(projected);
    for (projected, q.projections) |*t, p| t.* = p.type;

    var sort: ?sort_mod.Sort = null;
    defer if (sort) |*so| so.deinit();
    var head = tail;
    if (q.order.len > 0) {
        // Top-N keeps limit + offset rows; without a limit, every row.
        const keep: ?u64 = if (limit) |n| std.math.add(u64, n, offset) catch null else null;
        sort = .init(gpa, projected, q.order, q.columns.len, keep);
        head = sort.?.sink();
    }
    var distinct: ?distinct_mod.Distinct = null;
    defer if (distinct) |*di| di.deinit();
    if (q.distinct) {
        distinct = .init(gpa, projected, head);
        head = distinct.?.sink();
    }

    var stage: Stage = .{ .arena = .init(gpa), .query = q, .text = text, .d = d, .downstream = head };
    defer stage.arena.deinit();
    const sink = stage.asSink();
    switch (q.source) {
        .one_row => {
            const batch: Batch = .{ .len = 1, .columns = &.{} };
            _ = try sink.send(&batch);
        },
        .values => |rows| try pushValues(gpa, rows, q.source_types, text, d, sink),
        .query => |inner| try runQuery(gpa, env, inner, text, d, sink),
        .parquet => |p| try scan.push(gpa, .{ .io = env.io }, p, q.source_types, q.filter, d, sink),
    }
    if (sort) |*so| try so.finish(tail);
}

/// The value of a `LIMIT` or `OFFSET` expression (constant, `BIGINT`);
/// null for none or NULL.
fn countValue(gpa: std.mem.Allocator, e: ?*const bound.Expr, clause: []const u8, text: []const u8, d: *Diagnostic) Error!?u64 {
    const expr = e orelse return null;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const ctx: eval_mod.Context = .{ .arena = arena_state.allocator(), .d = d, .text = text };
    const one: Batch = .{ .len = 1, .columns = &.{} };
    const v = (try eval_mod.eval(&ctx, expr, &one, .{ .count = 1 })).get(0);
    return switch (v) {
        .null => null,
        .int => |i| if (i < 0)
            d.fail(.binding, "{s} must not be negative, not {d}", .{ clause, i })
        else
            @intCast(i),
        else => d.fail(.internal, "{s} is not a BIGINT", .{clause}),
    };
}

/// Evaluates the constant rows of a `VALUES` list and pushes them in
/// batches of at most `batch_size` rows.
fn pushValues(gpa: std.mem.Allocator, rows: []const []const *const bound.Expr, column_types: []const types.SqlType, text: []const u8, d: *Diagnostic, sink: Sink) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const empty: Batch = .{ .len = 1, .columns = &.{} };
    var start: usize = 0;
    while (start < rows.len) {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const ctx: eval_mod.Context = .{ .arena = a, .d = d, .text = text };
        const end = @min(rows.len, start + vector.batch_size);
        const len: u32 = @intCast(end - start);
        const columns = try a.alloc(Vector, column_types.len);
        for (columns, column_types, 0..) |*col, t, c| {
            col.* = try Vector.init(a, t, len);
            for (rows[start..end], 0..) |row, i| {
                const v = try eval_mod.eval(&ctx, row[c], &empty, .{ .count = 1 });
                try col.set(a, @intCast(i), v.get(0));
            }
        }
        const batch: Batch = .{ .len = len, .columns = columns };
        if (try sink.send(&batch) == .stop) return;
        start = end;
    }
}

/// Filter and projection of one query level.
const Stage = struct {
    arena: std.heap.ArenaAllocator,
    query: *const bound.Query,
    text: []const u8,
    d: *Diagnostic,
    downstream: Sink,

    fn asSink(s: *Stage) Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, input: *const Batch) Error!Flow {
        const s: *Stage = @ptrCast(@alignCast(ctx));
        _ = s.arena.reset(.retain_capacity);
        const a = s.arena.allocator();
        const ec: eval_mod.Context = .{ .arena = a, .d = s.d, .text = s.text };

        var rows: vector.Rows = .{ .count = input.len };
        if (s.query.filter) |filter| {
            const keep = try eval_mod.eval(&ec, filter, input, rows);
            const sel = try a.alloc(u16, input.len);
            var n: u32 = 0;
            for (0..input.len) |ii| {
                const i: u32 = @intCast(ii);
                const v = keep.get(i);
                if (v == .boolean and v.boolean) {
                    sel[n] = @intCast(i);
                    n += 1;
                }
            }
            if (n == 0) return .more;
            if (n < input.len) rows = .{ .count = n, .sel = sel[0..n] };
        }
        const columns = try a.alloc(Vector, s.query.projections.len);
        for (columns, s.query.projections) |*col, p| col.* = try eval_mod.eval(&ec, p, input, rows);
        const output: Batch = .{ .len = rows.count, .columns = columns };
        return s.downstream.send(&output);
    }
};

/// `OFFSET` and `LIMIT` of one query level: skips the first `offset` rows,
/// passes at most `limit` of the rest (cutting batches with a selection),
/// and returns `stop` once it has them (design D3).
const Limit = struct {
    arena: std.heap.ArenaAllocator,
    downstream: Sink,
    limit: ?u64,
    offset: u64,
    skipped: u64 = 0,
    passed: u64 = 0,

    fn asSink(l: *Limit) Sink {
        return .{ .ctx = l, .push = push };
    }

    fn done(l: *const Limit) bool {
        const n = l.limit orelse return false;
        return l.passed >= n;
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const l: *Limit = @ptrCast(@alignCast(ctx));
        if (l.done()) return .stop;
        var start: u32 = 0;
        if (l.skipped < l.offset) {
            start = @intCast(@min(l.offset - l.skipped, batch.len));
            l.skipped += start;
        }
        if (start == batch.len) return .more;
        var take: u32 = batch.len - start;
        if (l.limit) |n| take = @intCast(@min(take, n - l.passed));
        l.passed += take;
        const flow = if (start == 0 and take == batch.len)
            try l.downstream.send(batch)
        else blk: {
            _ = l.arena.reset(.retain_capacity);
            const a = l.arena.allocator();
            const sel = try a.alloc(u16, take);
            for (sel, 0..) |*x, i| x.* = @intCast(start + i);
            const columns = try a.alloc(Vector, batch.columns.len);
            for (columns, batch.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, .{ .count = take, .sel = sel });
            const cut: Batch = .{ .len = take, .columns = columns };
            break :blk try l.downstream.send(&cut);
        };
        if (flow == .stop or l.done()) return .stop;
        return .more;
    }
};

// Tests

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("../plan/binder.zig");

/// Collects batches as text rows; checks that pushed batches respect the
/// batch size.
const TextSink = struct {
    arena: std.mem.Allocator,
    types: []const bound.Column,
    rows: std.ArrayList([]const u8) = .empty,
    batches: usize = 0,

    fn asSink(t: *TextSink) Sink {
        return .{ .ctx = t, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const t: *TextSink = @ptrCast(@alignCast(ctx));
        t.batches += 1;
        std.debug.assert(batch.len <= vector.batch_size);
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            var line: std.ArrayList(u8) = .empty;
            for (batch.columns, t.types, 0..) |*col, c, ci| {
                if (ci > 0) try line.append(t.arena, ' ');
                const v = col.get(i);
                try line.appendSlice(t.arena, if (v == .null) "NULL" else try types.value.toText(t.arena, v, c.type));
            }
            try t.rows.append(t.arena, line.items);
        }
        return .more;
    }
};

const Run = struct {
    arena: std.heap.ArenaAllocator,
    sink: TextSink,
    d: Diagnostic,
    ok: bool,
};

fn runSql(r: *Run, sql: []const u8) !void {
    r.arena = .init(testing.allocator);
    const a = r.arena.allocator();
    r.d = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, &r.d);
    r.sink = .{ .arena = a, .types = plan.query.columns };
    r.ok = true;
    // The pipeline allocates from the testing allocator, so leaks fail the test.
    run(testing.allocator, .{ .io = testing.io }, &plan, &r.d, r.sink.asSink()) catch |err| switch (err) {
        error.Sql => r.ok = false,
        else => |e| return e,
    };
}

test "VALUES over more than one batch" {
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(testing.allocator);
    try sql.appendSlice(testing.allocator, "SELECT x * 2 FROM (VALUES ");
    const n = vector.batch_size + 500;
    for (0..n) |i| try sql.print(testing.allocator, "{s}({d})", .{ if (i == 0) "" else ", ", i });
    try sql.appendSlice(testing.allocator, ") AS t(x) WHERE x % 2 = 0");
    var r: Run = undefined;
    try runSql(&r, sql.items);
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual((n + vector.batch_size - 1) / vector.batch_size, r.sink.batches);
    try testing.expectEqual((n + 1) / 2, r.sink.rows.items.len);
    try testing.expectEqualStrings("0", r.sink.rows.items[0]);
    try testing.expectEqualStrings("4", r.sink.rows.items[1]);
}

test "single-row source, filter, projection, nested queries" {
    var r: Run = undefined;
    try runSql(&r, "SELECT 1 + 2 AS three, 'a' || 'b' AS s");
    try testing.expectEqualStrings("3 ab", r.sink.rows.items[0]);
    r.arena.deinit();

    try runSql(&r, "SELECT 1 AS x WHERE false");
    try testing.expectEqual(0, r.sink.rows.items.len);
    r.arena.deinit();

    try runSql(&r, "SELECT s.z * 10 AS w FROM (SELECT x + 1 AS z FROM (VALUES (1), (2), (3)) AS t(x) WHERE x <> 2) AS s");
    try testing.expectEqual(2, r.sink.rows.items.len);
    try testing.expectEqualStrings("20", r.sink.rows.items[0]);
    try testing.expectEqualStrings("40", r.sink.rows.items[1]);
    r.arena.deinit();

    try runSql(&r, "SELECT y, x FROM (VALUES (1, 'a string longer than twelve'), (2, NULL)) AS t(x, y)");
    try testing.expectEqualStrings("a string longer than twelve 1", r.sink.rows.items[0]);
    try testing.expectEqualStrings("NULL 2", r.sink.rows.items[1]);
    r.arena.deinit();
}

test "an error stops the pipeline" {
    var r: Run = undefined;
    try runSql(&r, "SELECT 10 / x AS q FROM (VALUES (5), (0), (2)) AS t(x)");
    defer r.arena.deinit();
    try testing.expect(!r.ok);
    try testing.expectEqual(types.Category.execution, r.d.category);
}
