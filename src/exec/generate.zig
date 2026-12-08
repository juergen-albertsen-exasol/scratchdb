//! Rows that come from lists and series (design D1 and D3 of
//! unnest-and-series): the table functions `unnest`, `generate_series`
//! and `range` as a source (`push`), and the expansion of a level with
//! `unnest` in its select list (`Expand`), which repeats each row once per
//! element of its longest list.
//!
//! Output batches are built in an arena reset after each push downstream,
//! so a long series or list needs memory for one batch at a time.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Value = types.Value;
const SqlType = types.SqlType;

pub const Error = eval_mod.Error;
pub const Sink = vector.Sink;
pub const Flow = vector.Flow;

/// Builds output batches of at most `batch_size` rows, column by column,
/// and sends each when it is full.
const Out = struct {
    arena: std.heap.ArenaAllocator,
    column_types: []const SqlType,
    columns: []Vector = &.{},
    len: u32 = 0,
    downstream: Sink,

    fn init(gpa: std.mem.Allocator, column_types: []const SqlType, downstream: Sink) Out {
        return .{ .arena = .init(gpa), .column_types = column_types, .downstream = downstream };
    }

    fn deinit(o: *Out) void {
        o.arena.deinit();
    }

    /// The next row's index, after starting a batch if none is open.
    fn row(o: *Out) Error!u32 {
        if (o.columns.len == 0) {
            const a = o.arena.allocator();
            o.columns = try a.alloc(Vector, o.column_types.len);
            for (o.columns, o.column_types) |*c, t| c.* = try Vector.init(a, t, vector.batch_size);
            o.len = 0;
        }
        return o.len;
    }

    fn set(o: *Out, column: usize, r: u32, v: Value) Error!void {
        try o.columns[column].set(o.arena.allocator(), r, v);
    }

    /// Ends the row; sends the batch when it is full.
    fn done(o: *Out) Error!Flow {
        o.len += 1;
        if (o.len < vector.batch_size) return .more;
        return o.flush();
    }

    fn flush(o: *Out) Error!Flow {
        if (o.columns.len == 0 or o.len == 0) return .more;
        for (o.columns) |*c| c.len = o.len;
        const batch: Batch = .{ .len = o.len, .columns = o.columns };
        const flow = try o.downstream.send(&batch);
        o.columns = &.{};
        o.len = 0;
        _ = o.arena.reset(.retain_capacity);
        return flow;
    }
};

/// Runs a table function in `FROM` into `sink`: once over no columns, or
/// once per row of its domain (`domain`, the decorrelated form), each
/// output row then starting with that domain row.
pub fn push(gpa: std.mem.Allocator, ctx: *const eval_mod.Context, g: *const bound.Generate, domain: ?*const Batch, column_types: []const SqlType, sink: Sink) Error!void {
    const empty: Batch = .{ .len = 1, .columns = &.{} };
    const input = domain orelse &empty;
    const pass: usize = if (domain) |d| d.columns.len else 0;
    var args_arena: std.heap.ArenaAllocator = .init(gpa);
    defer args_arena.deinit();
    var ectx = ctx.*;
    ectx.arena = args_arena.allocator();
    const args = try args_arena.allocator().alloc(Vector, g.args.len);
    for (args, g.args) |*v, e| v.* = try eval_mod.eval(&ectx, e, input, .{ .count = input.len });

    var out: Out = .init(gpa, column_types, sink);
    defer out.deinit();
    var gen: Generator = .{ .g = g, .ctx = ctx, .out = &out, .pass = pass, .input = input };
    for (0..input.len) |i| {
        if (try gen.rowsOf(args, @intCast(i)) == .stop) return;
    }
    _ = try out.flush();
}

const Generator = struct {
    g: *const bound.Generate,
    ctx: *const eval_mod.Context,
    out: *Out,
    /// Domain columns before the generated ones.
    pass: usize,
    input: *const Batch,

    /// Starts an output row: the domain row's values first.
    fn begin(gen: *Generator, i: u32) Error!u32 {
        const r = try gen.out.row();
        for (0..gen.pass) |c| try gen.out.set(c, r, gen.input.columns[c].get(i));
        return r;
    }

    /// Ends an output row: its ordinality (`n`, from 1) last.
    fn end(gen: *Generator, r: u32, n: u64) Error!Flow {
        if (gen.g.ordinality) try gen.out.set(gen.out.column_types.len - 1, r, .{ .int = @intCast(n) });
        return gen.out.done();
    }

    fn rowsOf(gen: *Generator, args: []const Vector, i: u32) Error!Flow {
        return switch (gen.g.kind) {
            .unnest => gen.unnestRows(args, i),
            .generate_series, .range => if (gen.g.args[0].type == .bigint) gen.integerSeries(args, i) else gen.timestampSeries(args, i),
        };
    }

    /// The elements of the lists side by side, NULL past a shorter list's
    /// end; no rows when every list is NULL or empty.
    fn unnestRows(gen: *Generator, args: []const Vector, i: u32) Error!Flow {
        var longest: u32 = 0;
        for (args) |*a| {
            const v = a.get(i);
            if (v == .list) longest = @max(longest, v.list.len);
        }
        for (0..longest) |e| {
            const r = try gen.begin(i);
            for (args, 0..) |*a, c| {
                const v = a.get(i);
                const elem: Value = if (v == .list and e < v.list.len) v.list.element(@intCast(e)) else .null;
                try gen.out.set(gen.pass + c, r, elem);
            }
            if (try gen.end(r, e + 1) == .stop) return .stop;
        }
        return .more;
    }

    fn integerSeries(gen: *Generator, args: []const Vector, i: u32) Error!Flow {
        const start = args[0].get(i);
        const stop = args[1].get(i);
        const step = args[2].get(i);
        if (start == .null or stop == .null or step == .null) return .more;
        if (step.int == 0) return gen.ctx.d.fail(.execution, "the step of {s} cannot be 0", .{gen.g.kind.name()});
        const inclusive = gen.g.kind == .generate_series;
        var cur = start.int;
        var n: u64 = 1;
        while (true) : (n += 1) {
            const inside = if (step.int > 0)
                (if (inclusive) cur <= stop.int else cur < stop.int)
            else
                (if (inclusive) cur >= stop.int else cur > stop.int);
            if (!inside) break;
            const r = try gen.begin(i);
            try gen.out.set(gen.pass, r, .{ .int = cur });
            if (try gen.end(r, n) == .stop) return .stop;
            // Past the range of BIGINT the series has ended.
            cur = std.math.add(i64, cur, step.int) catch break;
        }
        return .more;
    }

    /// A timestamp series: the step added again and again (months and
    /// days on the calendar, in the session's zone for `TIMESTAMP WITH
    /// TIME ZONE`), as PostgreSQL and DuckDB do.
    fn timestampSeries(gen: *Generator, args: []const Vector, i: u32) Error!Flow {
        const start = args[0].get(i);
        const stop = args[1].get(i);
        const step = args[2].get(i);
        if (start == .null or stop == .null or step == .null) return .more;
        const length = types.interval.normalized(step.interval);
        if (length == 0) return gen.ctx.d.fail(.execution, "the step of {s} cannot be 0", .{gen.g.kind.name()});
        const zoned = gen.g.args[0].type == .timestamptz;
        var cursor: types.timezone.Cursor = .{ .zone = gen.ctx.tz.zone };
        const inclusive = gen.g.kind == .generate_series;
        var cur = start.int;
        var n: u64 = 1;
        while (true) : (n += 1) {
            const inside = if (length > 0)
                (if (inclusive) cur <= stop.int else cur < stop.int)
            else
                (if (inclusive) cur >= stop.int else cur > stop.int);
            if (!inside) break;
            const r = try gen.begin(i);
            try gen.out.set(gen.pass, r, .{ .int = cur });
            if (try gen.end(r, n) == .stop) return .stop;
            const next = (if (zoned)
                types.timezone.addInterval(&cursor, cur, step.interval)
            else
                types.datetime.addInterval(cur, step.interval)) catch break;
            // A step that does not move in its direction (a month forward
            // and 40 days back) would never end.
            if ((length > 0 and next <= cur) or (length < 0 and next >= cur)) break;
            cur = next;
        }
        return .more;
    }
};

/// The expansion of a level with select-list `unnest` calls (design D3 of
/// unnest-and-series): its input rows are `Unnest.inputs`; each is
/// repeated as often as its longest list among the first `lists`
/// columns, which then hold the elements.
pub const Expand = struct {
    out: Out,
    lists: u32,

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, lists: u32, downstream: Sink) Expand {
        return .{ .out = .init(gpa, column_types, downstream), .lists = lists };
    }

    pub fn deinit(x: *Expand) void {
        x.out.deinit();
    }

    pub fn sink(x: *Expand) Sink {
        return .{ .ctx = x, .push = pushBatch };
    }

    fn pushBatch(ctx: *anyopaque, input: *const Batch) Error!Flow {
        const x: *Expand = @ptrCast(@alignCast(ctx));
        const k = x.lists;
        for (0..input.len) |ii| {
            const i: u32 = @intCast(ii);
            var longest: u32 = 0;
            for (input.columns[0..k]) |*c| {
                const v = c.get(i);
                if (v == .list) longest = @max(longest, v.list.len);
            }
            for (0..longest) |e| {
                const r = try x.out.row();
                for (input.columns[0..k], 0..) |*c, col| {
                    const v = c.get(i);
                    try x.out.set(col, r, if (v == .list and e < v.list.len) v.list.element(@intCast(e)) else .null);
                }
                for (input.columns[k..], k..) |*c, col| try x.out.set(col, r, c.get(i));
                if (try x.out.done() == .stop) return .stop;
            }
        }
        // Rows of this input batch may point into it: send them now.
        return x.out.flush();
    }
};
