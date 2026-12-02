//! Push pipelines (design D3): a source pushes batches through a chain of
//! operators into a sink. A query is one pipeline: a source (`VALUES`, a
//! single row, or a Parquet scan in `scan.zig`), then per query level a
//! filter (selection vector) and a projection. A derived table does not break the pipeline: its stage pushes
//! into the stage of the query around it.
//!
//! Memory: each stage has an arena that is reset (keeping its capacity) at
//! the start of every batch, so working vectors are reused across batches.
//! A batch pushed downstream is valid only during the push; sinks copy what
//! they keep.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const scan = @import("scan.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Diagnostic = types.Diagnostic;

pub const Error = eval_mod.Error;

/// What execution needs from outside: file access for Parquet scans
/// (design D4 of zig-parquet-file-sets).
pub const Env = struct {
    io: std.Io,
};

pub const Sink = struct {
    ctx: *anyopaque,
    push: *const fn (ctx: *anyopaque, batch: *const Batch) Error!void,
};

/// Runs `plan`, pushing its result batches into `sink`. On error the sink
/// may have received some batches; callers discard them.
pub fn run(gpa: std.mem.Allocator, env: Env, plan: *const bound.Plan, d: *Diagnostic, sink: Sink) Error!void {
    return runQuery(gpa, env, &plan.query, plan.text, d, sink);
}

fn runQuery(gpa: std.mem.Allocator, env: Env, q: *const bound.Query, text: []const u8, d: *Diagnostic, downstream: Sink) Error!void {
    var stage: Stage = .{ .arena = .init(gpa), .query = q, .text = text, .d = d, .downstream = downstream };
    defer stage.arena.deinit();
    const sink = stage.asSink();
    switch (q.source) {
        .one_row => {
            const batch: Batch = .{ .len = 1, .columns = &.{} };
            try sink.push(sink.ctx, &batch);
        },
        .values => |rows| try pushValues(gpa, rows, q.source_types, text, d, sink),
        .query => |inner| try runQuery(gpa, env, inner, text, d, sink),
        .parquet => |p| try scan.push(gpa, .{ .io = env.io }, p, q.source_types, q.filter, d, .{ .ctx = sink.ctx, .push = sink.push }),
    }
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
        try sink.push(sink.ctx, &batch);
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

    fn push(ctx: *anyopaque, input: *const Batch) Error!void {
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
            if (n == 0) return;
            if (n < input.len) rows = .{ .count = n, .sel = sel[0..n] };
        }
        const columns = try a.alloc(Vector, s.query.projections.len);
        for (columns, s.query.projections) |*col, p| col.* = try eval_mod.eval(&ec, p, input, rows);
        const output: Batch = .{ .len = rows.count, .columns = columns };
        try s.downstream.push(s.downstream.ctx, &output);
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

    fn push(ctx: *anyopaque, batch: *const Batch) Error!void {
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
