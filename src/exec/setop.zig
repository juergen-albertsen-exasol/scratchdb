//! `INTERSECT` and `EXCEPT` (design D7 of set-operations). The right input
//! is the build side: its rows go into a `hash.GroupTable` keyed by all
//! columns (rows are equal when every column is not distinct, as for
//! `DISTINCT`: NULL equals NULL), with a count per distinct row. The left
//! input is the probe side: per row, the count `c` of the equal right row
//! (0 when there is none) decides:
//!
//!     INTERSECT ALL   passes when c > 0, then c -= 1
//!     INTERSECT       passes when c > 0 (the level's distinct removes repeats)
//!     EXCEPT ALL      passes when c == 0, otherwise c -= 1
//!     EXCEPT          passes when c == 0 (the level's distinct removes repeats)
//!
//! Passing rows leave as a selection of the probe batch. `UNION` needs no
//! operator: both inputs run into the level (`pipeline.zig`).
//!
//! Memory: the table and the counts come from the allocator given to
//! `init` (the session's accounting allocator), O(distinct right rows),
//! freed by `deinit`, also after errors.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const eval = @import("eval.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;

pub const Error = error{ Sql, OutOfMemory };

pub const SetOp = struct {
    gpa: std.mem.Allocator,
    op: bound.SetOp,
    all: bool,
    downstream: Sink,
    rows: hash.GroupTable,
    /// Per distinct right row (group id): how many right rows are left to
    /// match.
    counts: std.ArrayList(u64) = .empty,
    /// Per batch: the selection and the vectors pushed downstream.
    batch_arena: std.heap.ArenaAllocator,

    /// `op` is `intersect` or `except`.
    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, op: bound.SetOp, all: bool, downstream: Sink) SetOp {
        std.debug.assert(op != .@"union");
        return .{ .gpa = gpa, .op = op, .all = all, .downstream = downstream, .rows = .init(gpa, column_types), .batch_arena = .init(gpa) };
    }

    pub fn deinit(s: *SetOp) void {
        s.rows.deinit();
        s.counts.deinit(s.gpa);
        s.batch_arena.deinit();
    }

    pub fn buildSink(s: *SetOp) Sink {
        return .{ .ctx = s, .push = build };
    }

    /// Whether the left input must run: `INTERSECT` with an empty right
    /// input has no rows.
    pub fn probeNeeded(s: *const SetOp) bool {
        return s.op == .except or s.rows.count() > 0;
    }

    pub fn probeSink(s: *SetOp) Sink {
        return .{ .ctx = s, .push = probe };
    }

    fn build(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *SetOp = @ptrCast(@alignCast(ctx));
        _ = s.batch_arena.reset(.retain_capacity);
        const sel = try s.batch_arena.allocator().alloc(u16, batch.len);
        var n: u32 = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            const found = try s.rows.findOrInsert(batch.columns, i);
            if (found.new) {
                sel[n] = @intCast(i);
                n += 1;
                try s.counts.append(s.gpa, 1);
            } else s.counts.items[found.id] += 1;
        }
        try s.rows.commit(batch.columns, sel[0..n]);
        return .more;
    }

    fn probe(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *SetOp = @ptrCast(@alignCast(ctx));
        _ = s.batch_arena.reset(.retain_capacity);
        const a = s.batch_arena.allocator();
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            const id = s.rows.find(batch.columns, i);
            const count: ?*u64 = if (id) |k| &s.counts.items[k] else null;
            const c = if (count) |p| p.* else 0;
            const pass = if (s.op == .intersect) c > 0 else c == 0;
            if (s.all and c > 0) count.?.* -= 1;
            if (pass) {
                sel[n] = @intCast(i);
                n += 1;
            }
        }
        if (n == 0) return .more;
        if (n == batch.len) return s.downstream.send(batch);
        const columns = try a.alloc(Vector, batch.columns.len);
        for (columns, batch.columns) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
        const out: Batch = .{ .len = n, .columns = columns };
        return s.downstream.send(&out);
    }
};

// Tests

const testing = std.testing;
const Value = types.Value;

const Collect = struct {
    a: std.mem.Allocator,
    rows: std.ArrayList([2]Value) = .empty,

    fn sink(c: *Collect) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        for (0..batch.len) |i| {
            var row: [2]Value = undefined;
            for (&row, batch.columns) |*v, *col| {
                v.* = col.get(@intCast(i));
                if (v.* == .varchar) v.* = .{ .varchar = try c.a.dupe(u8, v.varchar) };
            }
            try c.rows.append(c.a, row);
        }
        return .more;
    }
};

/// Pushes `len` rows of (k, s) through `sink` in batches of at most
/// `batch_size`: k is `f(i)` (NULL for null), s the text of k.
fn pushRows(a: std.mem.Allocator, sink: Sink, len: usize, f: *const fn (usize) ?i64) !void {
    var start: usize = 0;
    while (start < len) {
        const n: u32 = @intCast(@min(vector.batch_size, len - start));
        var kv = try Vector.init(a, .bigint, n);
        var sv = try Vector.init(a, .varchar, n);
        for (0..n) |ii| {
            const i: u32 = @intCast(ii);
            if (f(start + ii)) |k| {
                try kv.set(a, i, .{ .int = k });
                try sv.set(a, i, .{ .varchar = try std.fmt.allocPrint(a, "value number {d}", .{k}) });
            } else {
                try kv.set(a, i, .null);
                try sv.set(a, i, .null);
            }
        }
        const columns = [_]Vector{ kv, sv };
        const batch: Batch = .{ .len = n, .columns = @constCast(&columns) };
        _ = try sink.send(&batch);
        start += n;
    }
}

/// Left: i % 1000 for i < 3 × batch_size (each value about 6 times), NULL
/// every 7th row; right: 0, 0, 1, ..., 499 (0 twice) and two NULLs.
fn left(i: usize) ?i64 {
    return if (i % 7 == 3) null else @intCast(i % 1000);
}

fn right(i: usize) ?i64 {
    return switch (i) {
        0, 1 => 0,
        2, 3 => null,
        else => @intCast(i - 3),
    };
}

const right_len = 4 + 499;

fn runSetOp(a: std.mem.Allocator, op: bound.SetOp, all: bool, right_rows: usize) ![]const [2]Value {
    const column_types = [_]SqlType{ .bigint, .varchar };
    var out: Collect = .{ .a = a };
    var s = SetOp.init(testing.allocator, &column_types, op, all, out.sink());
    defer s.deinit();
    try pushRows(a, s.buildSink(), right_rows, right);
    if (s.probeNeeded()) try pushRows(a, s.probeSink(), 3 * vector.batch_size, left);
    return out.rows.items;
}

/// How often the left input has `k` (null for NULL).
fn leftCount(k: ?i64) usize {
    var n: usize = 0;
    for (0..3 * vector.batch_size) |i| {
        if (std.meta.eql(left(i), k)) n += 1;
    }
    return n;
}

fn countOf(rows: []const [2]Value, k: ?i64) !usize {
    var n: usize = 0;
    for (rows) |r| {
        const v: ?i64 = if (r[0] == .null) null else r[0].int;
        if (std.meta.eql(v, k)) {
            // The text column travels with its key.
            if (k) |x| {
                var buf: [32]u8 = undefined;
                try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "value number {d}", .{x}), r[1].varchar);
            } else try testing.expectEqual(Value.null, r[1]);
            n += 1;
        }
    }
    return n;
}

test "INTERSECT ALL and EXCEPT ALL count rows over several batches, NULLs equal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const intersect_all = try runSetOp(a, .intersect, true, right_len);
    const except_all = try runSetOp(a, .except, true, right_len);
    // The right input has 0 and NULL twice, 1..499 once, 500..999 never.
    for ([_]?i64{ null, 0, 1, 250, 499, 500, 999 }) |k| {
        const m = leftCount(k);
        const n: usize = if (k == null or k.? == 0) 2 else if (k.? <= 499) 1 else 0;
        try testing.expectEqual(@min(m, n), try countOf(intersect_all, k));
        try testing.expectEqual(m - @min(m, n), try countOf(except_all, k));
    }
    // Every left row is in exactly one of the two results.
    try testing.expectEqual(3 * vector.batch_size, intersect_all.len + except_all.len);
}

test "INTERSECT and EXCEPT without ALL pass every matching row (the level removes repeats)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const intersect = try runSetOp(a, .intersect, false, right_len);
    const except = try runSetOp(a, .except, false, right_len);
    for ([_]?i64{ null, 0, 1, 499, 500, 999 }) |k| {
        const in_right = k == null or k.? <= 499;
        try testing.expectEqual(if (in_right) leftCount(k) else 0, try countOf(intersect, k));
        try testing.expectEqual(if (in_right) 0 else leftCount(k), try countOf(except, k));
    }
}

test "an empty right input: INTERSECT skips the left input, EXCEPT passes it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqual(0, (try runSetOp(a, .intersect, true, 0)).len);
    try testing.expectEqual(0, (try runSetOp(a, .intersect, false, 0)).len);
    try testing.expectEqual(3 * vector.batch_size, (try runSetOp(a, .except, true, 0)).len);
    try testing.expectEqual(3 * vector.batch_size, (try runSetOp(a, .except, false, 0)).len);
}
