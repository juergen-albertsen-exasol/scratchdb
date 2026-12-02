//! `SELECT DISTINCT` (design D5 of zig-filters-sorting-limits): a streaming
//! hash set over all columns of a query level's output. Each pushed row is
//! hashed and probed; a row not seen before is copied into the set's
//! storage and passed downstream (through a selection), so the first row of
//! each group is the one kept. Rows are duplicates when every column is not
//! distinct (`hash.zig`: NULL equals NULL, NaN equals NaN, -0.0 equals
//! 0.0). Open addressing with linear probing over row numbers and stored
//! hashes, grown at 50% load. Memory O(distinct rows), from the allocator
//! given to `init`.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const sort = @import("sort.zig");
const eval = @import("eval.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;

pub const Error = error{ Sql, OutOfMemory };

/// A stored row; `chunk == pending` means row `row` of the batch being
/// pushed.
const Ref = struct { chunk: u32, row: u32 };
const pending = std.math.maxInt(u32);

pub const Distinct = struct {
    gpa: std.mem.Allocator,
    column_types: []const SqlType,
    downstream: Sink,
    storage: std.heap.ArenaAllocator,
    /// Per batch: the vectors pushed downstream.
    batch_arena: std.heap.ArenaAllocator,
    chunks: std.ArrayList([]Vector) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    hashes: std.ArrayList(u64) = .empty,
    /// Index + 1 into `refs`; 0 is empty.
    table: []u32 = &.{},

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, downstream: Sink) Distinct {
        return .{ .gpa = gpa, .column_types = column_types, .downstream = downstream, .storage = .init(gpa), .batch_arena = .init(gpa) };
    }

    pub fn deinit(s: *Distinct) void {
        s.chunks.deinit(s.gpa);
        s.refs.deinit(s.gpa);
        s.hashes.deinit(s.gpa);
        s.gpa.free(s.table);
        s.storage.deinit();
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
        var n: u32 = 0;
        const first_new = s.refs.items.len;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            try s.reserve(s.refs.items.len + 1);
            const h = hash.hashRow(batch.columns, i);
            const mask = s.table.len - 1;
            var pos = h & mask;
            while (s.table[pos] != 0) : (pos = (pos + 1) & mask) {
                const k = s.table[pos] - 1;
                if (s.hashes.items[k] != h) continue;
                const r = s.refs.items[k];
                const columns = if (r.chunk == pending) batch.columns else s.chunks.items[r.chunk];
                if (hash.equalRows(columns, r.row, batch.columns, i)) break;
            } else {
                try s.refs.append(s.gpa, .{ .chunk = pending, .row = i });
                try s.hashes.append(s.gpa, h);
                s.table[pos] = @intCast(s.refs.items.len);
                sel[n] = @intCast(i);
                n += 1;
            }
        }
        if (n == 0) return .more;
        // Keep the new rows, then point their entries at the copies.
        const chunk: u32 = @intCast(s.chunks.items.len);
        try s.chunks.append(s.gpa, try sort.copyRows(s.storage.allocator(), s.column_types, batch.columns, n, sel[0..n]));
        for (s.refs.items[first_new..], 0..) |*r, j| r.* = .{ .chunk = chunk, .row = @intCast(j) };
        if (n == batch.len) return s.downstream.send(batch);
        const columns = try a.alloc(Vector, batch.columns.len);
        for (columns, batch.columns) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
        const out: Batch = .{ .len = n, .columns = columns };
        return s.downstream.send(&out);
    }

    /// Grows the table so that `count` entries keep it at most half full.
    fn reserve(s: *Distinct, count: usize) error{OutOfMemory}!void {
        if (count * 2 <= s.table.len) return;
        const size = hash.tableSize(count);
        const table = try s.gpa.alloc(u32, size);
        @memset(table, 0);
        for (s.hashes.items, 0..) |h, k| {
            var pos = h & (size - 1);
            while (table[pos] != 0) pos = (pos + 1) & (size - 1);
            table[pos] = @intCast(k + 1);
        }
        s.gpa.free(s.table);
        s.table = table;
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
