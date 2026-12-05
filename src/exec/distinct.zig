//! `SELECT DISTINCT` (design D5 of zig-filters-sorting-limits): a streaming
//! hash set over all columns of a query level's output (`hash.GroupTable`),
//! or over chosen key columns for `DISTINCT ON` (design D4 of
//! row-selection-conveniences), passing on only the first `width` columns.
//! Each pushed row is probed; a row not seen before is copied into the
//! set's storage and passed downstream (through a selection), so the first
//! row of each group is the one kept. Rows are duplicates when every column
//! is not distinct (`hash.zig`: NULL equals NULL, NaN equals NaN, -0.0
//! equals 0.0). Memory O(distinct rows), from the allocator given to
//! `init`.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const eval = @import("eval.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;

pub const Error = error{ Sql, OutOfMemory };

pub const Distinct = struct {
    downstream: Sink,
    rows: hash.GroupTable,
    /// Per batch: the vectors pushed downstream.
    batch_arena: std.heap.ArenaAllocator,
    /// The columns that decide; empty: the leading ones.
    key_columns: []const u32 = &.{},
    /// The leading columns passed downstream; null: all of them.
    width: ?usize = null,

    /// `key_types` are the types of the first columns of each batch, the
    /// ones that decide; further columns travel along with the first row
    /// of each group (design D6 of set-operations).
    pub fn init(gpa: std.mem.Allocator, key_types: []const SqlType, downstream: Sink) Distinct {
        return .{ .downstream = downstream, .rows = .init(gpa, key_types), .batch_arena = .init(gpa) };
    }

    /// `DISTINCT ON`: the columns `key_columns` (of types `key_types`)
    /// decide, and only the first `width` columns go downstream.
    pub fn initOn(gpa: std.mem.Allocator, key_types: []const SqlType, key_columns: []const u32, width: usize, downstream: Sink) Distinct {
        var d = init(gpa, key_types, downstream);
        d.key_columns = key_columns;
        d.width = width;
        return d;
    }

    pub fn deinit(s: *Distinct) void {
        s.rows.deinit();
        s.batch_arena.deinit();
    }

    pub fn sink(s: *Distinct) Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *Distinct = @ptrCast(@alignCast(ctx));
        _ = s.batch_arena.reset(.retain_capacity);
        const a = s.batch_arena.allocator();
        const sel = try a.alloc(u16, batch.len);
        const keys = if (s.key_columns.len == 0) batch.columns[0..s.rows.column_types.len] else blk: {
            const picked = try a.alloc(Vector, s.key_columns.len);
            for (picked, s.key_columns) |*dst, c| dst.* = batch.columns[c];
            break :blk picked;
        };
        const width = s.width orelse batch.columns.len;
        var n: u32 = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            if ((try s.rows.findOrInsert(keys, i)).new) {
                sel[n] = @intCast(i);
                n += 1;
            }
        }
        if (n == 0) return .more;
        // Keep the new rows, then pass them on.
        try s.rows.commit(keys, sel[0..n]);
        if (n == batch.len) {
            if (width == batch.columns.len) return s.downstream.send(batch);
            const narrow: Batch = .{ .len = batch.len, .columns = batch.columns[0..width] };
            return s.downstream.send(&narrow);
        }
        const columns = try a.alloc(Vector, width);
        for (columns, batch.columns[0..width]) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
        const out: Batch = .{ .len = n, .columns = columns };
        return s.downstream.send(&out);
    }
};

// Tests

const testing = std.testing;
const Value = types.Value;

const Collect = struct {
    a: std.mem.Allocator,
    rows: std.ArrayList([]Value) = .empty,

    fn sink(c: *Collect) Sink {
        return .{ .ctx = c, .push = pushRows };
    }

    fn pushRows(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        for (0..batch.len) |ii| {
            const row = try c.a.alloc(Value, batch.columns.len);
            for (row, batch.columns) |*v, *col| {
                v.* = col.get(@intCast(ii));
                if (v.* == .varchar) v.* = .{ .varchar = try c.a.dupe(u8, v.varchar) };
            }
            try c.rows.append(c.a, row);
        }
        return .more;
    }
};

test "distinct rows over several batches: NULLs, NaN, signed zeros, first row kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const column_types = [_]SqlType{ .double, .varchar };
    var out: Collect = .{ .a = a };
    var d = Distinct.init(testing.allocator, &column_types, out.sink());
    defer d.deinit();
    const nan = std.math.nan(f64);
    const long = "a string longer than twelve";
    // (d, s): the first rows (up to 1,000) of each batch cycle through 5 distinct
    // rows, the rest are new numbers, so the table grows.
    const cycle = [_]struct { ?f64, ?[]const u8 }{
        .{ nan, long }, .{ -nan, long }, .{ 0.0, "x" }, .{ -0.0, "x" }, .{ null, null }, .{ null, long }, .{ 1.5, null },
    };
    var total_distinct: usize = 5;
    for (0..3) |b| {
        const len: u32 = vector.batch_size;
        const cycled = @min(1000, len / 2);
        var dv = try Vector.init(a, .double, len);
        var sv = try Vector.init(a, .varchar, len);
        for (0..len) |ii| {
            const i: u32 = @intCast(ii);
            if (ii < cycled) {
                const c = cycle[ii % cycle.len];
                try dv.set(a, i, if (c[0]) |x| .{ .double = x } else .null);
                try sv.set(a, i, if (c[1]) |x| .{ .varchar = x } else .null);
            } else {
                // Distinct in every batch: 100 + row + batch offset.
                try dv.set(a, i, .{ .double = @floatFromInt(100 + ii + b * len) });
                try sv.set(a, i, .{ .varchar = long });
            }
        }
        const columns = [_]Vector{ dv, sv };
        const batch: Batch = .{ .len = len, .columns = @constCast(&columns) };
        try testing.expectEqual(Flow.more, try d.sink().send(&batch));
    }
    total_distinct += 3 * (vector.batch_size - @min(1000, vector.batch_size / 2));
    try testing.expectEqual(total_distinct, out.rows.items.len);
    // The first rows of the first batch come first, in input order; the
    // NaN row is the first one pushed.
    try testing.expect(std.math.isNan(out.rows.items[0][0].double));
    try testing.expectEqual(@as(f64, 0.0), out.rows.items[1][0].double);
    try testing.expect(!std.math.signbit(out.rows.items[1][0].double));
    try testing.expectEqual(Value.null, out.rows.items[2][0]);
    try testing.expectEqual(Value.null, out.rows.items[2][1]);
    try testing.expectEqualStrings(long, out.rows.items[3][1].varchar);
    try testing.expectEqual(@as(f64, 1.5), out.rows.items[4][0].double);
}

test "a stop from downstream is passed on" {
    const Stop = struct {
        fn push(_: *anyopaque, _: *const Batch) Error!Flow {
            return .stop;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const column_types = [_]SqlType{.bigint};
    var dummy: u8 = 0;
    var d = Distinct.init(testing.allocator, &column_types, .{ .ctx = &dummy, .push = Stop.push });
    defer d.deinit();
    var v = try Vector.init(a, .bigint, 2);
    try v.set(a, 0, .{ .int = 1 });
    try v.set(a, 1, .{ .int = 1 });
    const columns = [_]Vector{v};
    const batch: Batch = .{ .len = 2, .columns = @constCast(&columns) };
    try testing.expectEqual(Flow.stop, try d.sink().send(&batch));
}

test "only the key columns decide; the others come from the first row of each group" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Key: a double; carried: its text, which tells -0.0 from 0.0 (a
    // hidden ORDER BY key of a set operation, design D6 of set-operations).
    const key_types = [_]SqlType{.double};
    var out: Collect = .{ .a = a };
    var d = Distinct.init(testing.allocator, &key_types, out.sink());
    defer d.deinit();
    var kv = try Vector.init(a, .double, 4);
    var tv = try Vector.init(a, .varchar, 4);
    for ([_]f64{ 0.0, -0.0, 1.0, -0.0 }, [_][]const u8{ "0.0", "-0.0", "1.0", "-0.0 again" }, 0..) |k, t, i| {
        try kv.set(a, @intCast(i), .{ .double = k });
        try tv.set(a, @intCast(i), .{ .varchar = t });
    }
    const columns = [_]Vector{ kv, tv };
    const batch: Batch = .{ .len = 4, .columns = @constCast(&columns) };
    try testing.expectEqual(Flow.more, try d.sink().send(&batch));
    try testing.expectEqual(2, out.rows.items.len);
    try testing.expectEqual(2, out.rows.items[0].len);
    try testing.expectEqualStrings("0.0", out.rows.items[0][1].varchar);
    try testing.expectEqualStrings("1.0", out.rows.items[1][1].varchar);
}

test "DISTINCT ON: keys that are not the leading columns, a width that drops the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Columns (v, k1, k2): keys k2 and k1 (in that order), width 1.
    const key_types = [_]SqlType{ .varchar, .bigint };
    var out: Collect = .{ .a = a };
    var d = Distinct.initOn(testing.allocator, &key_types, &.{ 2, 1 }, 1, out.sink());
    defer d.deinit();
    const vs = [_]i64{ 10, 11, 12, 13, 14, 15 };
    const k1 = [_]?i64{ 1, 1, 2, null, null, 1 };
    const k2 = [_]?[]const u8{ "a", "a", "a", null, null, "b" };
    for (0..2) |half| {
        var v = try Vector.init(a, .bigint, 3);
        var c1 = try Vector.init(a, .bigint, 3);
        var c2 = try Vector.init(a, .varchar, 3);
        for (0..3) |j| {
            const i = half * 3 + j;
            try v.set(a, @intCast(j), .{ .int = vs[i] });
            try c1.set(a, @intCast(j), if (k1[i]) |x| .{ .int = x } else .null);
            try c2.set(a, @intCast(j), if (k2[i]) |x| .{ .varchar = x } else .null);
        }
        const columns = [_]Vector{ v, c1, c2 };
        const batch: Batch = .{ .len = 3, .columns = @constCast(&columns) };
        try testing.expectEqual(Flow.more, try d.sink().send(&batch));
    }
    // (1, a) first at 10, (2, a) at 12, (NULL, NULL) at 13, (1, b) at 15.
    try testing.expectEqual(4, out.rows.items.len);
    for (out.rows.items, [_]i64{ 10, 12, 13, 15 }) |row, want| {
        try testing.expectEqual(1, row.len);
        try testing.expectEqual(want, row[0].int);
    }
}

test "DISTINCT ON: a batch of new rows only is passed on narrowed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key_types = [_]SqlType{.bigint};
    var out: Collect = .{ .a = a };
    var d = Distinct.initOn(testing.allocator, &key_types, &.{1}, 1, out.sink());
    defer d.deinit();
    var v = try Vector.init(a, .bigint, 2);
    var k = try Vector.init(a, .bigint, 2);
    try v.set(a, 0, .{ .int = 7 });
    try v.set(a, 1, .{ .int = 8 });
    try k.set(a, 0, .{ .int = 1 });
    try k.set(a, 1, .{ .int = 2 });
    const columns = [_]Vector{ v, k };
    const batch: Batch = .{ .len = 2, .columns = @constCast(&columns) };
    try testing.expectEqual(Flow.more, try d.sink().send(&batch));
    try testing.expectEqual(2, out.rows.items.len);
    try testing.expectEqual(1, out.rows.items[0].len);
    try testing.expectEqual(@as(i64, 8), out.rows.items[1][0].int);
}
