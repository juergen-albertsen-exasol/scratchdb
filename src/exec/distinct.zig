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
//!
//! Spilling (design D4 of aggregation-spills), when `spilling` is set:
//! once the set holds more than its budget, it is frozen. A row found in
//! it is dropped as before; any other row is written to one of
//! `spill.fanout` partitions by its keys' hash, since it may repeat a row
//! that is there too. `finish` frees the set, then runs each partition
//! through a fresh `Distinct` one level deeper, which passes its new rows
//! downstream (and may spill again). Every row of a key not in the frozen
//! set goes to the same partition in input order, so the first row of
//! each group is still the one kept; only the order of the groups
//! changes. Not for a `Distinct` whose output order matters (after a
//! sort, in a recursive CTE).
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const eval = @import("eval.zig");
const spill = @import("spill.zig");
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
    /// Null: never spills.
    spilling: ?spill.Spilling = null,
    /// The bytes the set may hold; taken at the first push.
    budget: ?usize = null,
    /// The level of partitioning of this set's spilled rows.
    depth: u32 = 0,
    /// Set full: rows not in it are spilled.
    frozen: bool = false,
    /// Downstream said `stop`.
    stopped: bool = false,
    /// The file of the partitions, created on the first spill; owned by
    /// the top-level set and shared with the deeper ones.
    file: ?*spill.SpillFile = null,
    owns_file: bool = false,
    parts: spill.Partitions = .{ .depth = 0 },
    /// The types of every column of the spilled rows.
    row_types: []SqlType = &.{},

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
        const gpa = s.rows.gpa;
        s.parts.deinit(gpa);
        gpa.free(s.row_types);
        if (s.owns_file) if (s.file) |f| {
            f.deinit();
            gpa.destroy(f);
        };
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
        if (s.spilling) |*sp| if (s.budget == null) {
            s.budget = sp.takeBudget();
        };
        if (s.frozen) {
            try s.spillRows(a, batch, keys);
            return .more;
        }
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
        if (s.budget) |budget| if (s.depth < spill.levels and s.rows.bytesAllocated() > budget) {
            s.frozen = true;
        };
        const flow = if (n == batch.len) blk: {
            if (width == batch.columns.len) break :blk try s.downstream.send(batch);
            const narrow: Batch = .{ .len = batch.len, .columns = batch.columns[0..width] };
            break :blk try s.downstream.send(&narrow);
        } else blk: {
            const columns = try a.alloc(Vector, width);
            for (columns, batch.columns[0..width]) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
            const out: Batch = .{ .len = n, .columns = columns };
            break :blk try s.downstream.send(&out);
        };
        if (flow == .stop) s.stopped = true;
        return flow;
    }

    /// Frozen: drops the rows the set holds, spills the others.
    fn spillRows(s: *Distinct, a: std.mem.Allocator, batch: *const Batch, keys: []const Vector) Error!void {
        const rows = try a.alloc(u16, batch.len);
        const hashes = try a.alloc(u64, batch.len);
        var n: usize = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            if (s.rows.find(keys, i) != null) continue;
            rows[n] = @intCast(i);
            hashes[n] = hash.hashRow(keys, i);
            n += 1;
        }
        if (n == 0) return;
        const gpa = s.rows.gpa;
        if (s.row_types.len == 0 and batch.columns.len > 0) {
            s.row_types = try gpa.alloc(SqlType, batch.columns.len);
            for (s.row_types, batch.columns) |*t, c| t.* = c.type;
        }
        if (s.file == null) {
            const f = try gpa.create(spill.SpillFile);
            f.* = .init(gpa, s.spilling.?);
            s.file = f;
            s.owns_file = true;
        }
        s.parts.depth = s.depth;
        try s.parts.add(s.file.?, a, batch.columns, rows[0..n], hashes[0..n]);
    }

    /// Passes on the distinct rows of the spilled ones (design D4 of
    /// aggregation-spills); nothing without spills or after a `stop`.
    pub fn finish(s: *Distinct) Error!void {
        if (s.file == null or s.stopped) return;
        const gpa = s.rows.gpa;
        // The frozen set is no longer needed.
        const key_types = s.rows.column_types;
        s.rows.deinit();
        s.rows = .init(gpa, key_types);
        var chunk_arena = std.heap.ArenaAllocator.init(gpa);
        defer chunk_arena.deinit();
        for (&s.parts.lists) |*list| {
            if (list.items.len == 0) continue;
            var sub = Distinct.init(gpa, key_types, s.downstream);
            defer sub.deinit();
            sub.key_columns = s.key_columns;
            sub.width = s.width;
            sub.spilling = s.spilling;
            sub.budget = s.budget;
            sub.depth = s.depth + 1;
            sub.file = s.file;
            for (list.items) |c| {
                _ = chunk_arena.reset(.retain_capacity);
                const batch = try s.file.?.read(chunk_arena.allocator(), c, s.row_types);
                if (try sub.sink().send(&batch) == .stop) {
                    s.stopped = true;
                    return;
                }
            }
            try sub.finish();
            if (sub.stopped) {
                s.stopped = true;
                return;
            }
            list.clearAndFree(gpa);
        }
    }
};

/// One thread's filter in front of a parallel region's gate (design D1 of
/// parallel-distinct): drops a row whose key this thread passed on
/// before, so the level's `Distinct` behind the gate sees fewer rows. A
/// thread's rows come in source order, so a dropped row is never the
/// first of its group. The table is cleared beyond `max_bytes`; after a
/// clear, a filter that dropped fewer than one row in eight turns itself
/// off. Every column is passed on.
pub const Local = struct {
    downstream: Sink,
    rows: hash.GroupTable,
    batch_arena: std.heap.ArenaAllocator,
    /// The columns that decide; empty: the leading ones.
    key_columns: []const u32,
    /// Rows seen and dropped since the last clear.
    seen: u64 = 0,
    dropped: u64 = 0,
    /// Turned off: rows pass unchanged.
    off: bool = false,

    pub const max_bytes: usize = 4 << 20;

    /// Rows dropped by every filter (tests).
    pub var test_dropped: std.atomic.Value(usize) = .init(0);

    pub fn init(gpa: std.mem.Allocator, key_types: []const SqlType, key_columns: []const u32, downstream: Sink) Local {
        return .{ .downstream = downstream, .rows = .init(gpa, key_types), .batch_arena = .init(gpa), .key_columns = key_columns };
    }

    pub fn deinit(l: *Local) void {
        l.rows.deinit();
        l.batch_arena.deinit();
    }

    pub fn sink(l: *Local) Sink {
        return .{ .ctx = l, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const l: *Local = @ptrCast(@alignCast(ctx));
        if (l.off or batch.len == 0) return l.downstream.send(batch);
        _ = l.batch_arena.reset(.retain_capacity);
        const a = l.batch_arena.allocator();
        const keys = if (l.key_columns.len == 0) batch.columns[0..l.rows.column_types.len] else blk: {
            const picked = try a.alloc(Vector, l.key_columns.len);
            for (picked, l.key_columns) |*dst, c| dst.* = batch.columns[c];
            break :blk picked;
        };
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            if ((try l.rows.findOrInsert(keys, i)).new) {
                sel[n] = @intCast(i);
                n += 1;
            }
        }
        try l.rows.commit(keys, sel[0..n]);
        l.seen += batch.len;
        l.dropped += batch.len - n;
        if (batch.len > n) _ = test_dropped.fetchAdd(batch.len - n, .monotonic);
        if (l.rows.bytesAllocated() > max_bytes) {
            // Values barely repeat: the level's `Distinct` does the work.
            l.off = l.dropped * 8 < l.seen;
            l.seen = 0;
            l.dropped = 0;
            const key_types = l.rows.column_types;
            const gpa = l.rows.gpa;
            l.rows.deinit();
            l.rows = .init(gpa, key_types);
        }
        if (n == batch.len) return l.downstream.send(batch);
        if (n == 0) return .more;
        const columns = try a.alloc(Vector, batch.columns.len);
        for (columns, batch.columns) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
        const out: Batch = .{ .len = n, .columns = columns };
        return l.downstream.send(&out);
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

// Tests of spilling (design D9 of aggregation-spills)

const OpenGauge = struct {
    fn available(_: *anyopaque) usize {
        return std.math.maxInt(usize);
    }
    fn refused(_: *anyopaque) bool {
        return false;
    }
};

/// Pushes rows (key, carried) with many repeats through `d`.
fn feedRepeats(a: std.mem.Allocator, d: *Distinct, batches: usize) !void {
    const n: u32 = 600;
    for (0..batches) |b| {
        var key = try Vector.init(a, .varchar, n);
        var carried = try Vector.init(a, .bigint, n);
        for (0..n) |ii| {
            const i: i64 = @intCast(b * n + ii);
            const r: u32 = @intCast(ii);
            try key.set(a, r, if (@mod(i, 17) == 0) .null else .{ .varchar = try std.fmt.allocPrint(a, "key {d}", .{@mod(i * 31, 997)}) });
            try carried.set(a, r, .{ .int = i });
        }
        const columns = [_]Vector{ key, carried };
        const batch: Batch = .{ .len = n, .columns = @constCast(&columns) };
        try testing.expectEqual(Flow.more, try d.sink().send(&batch));
    }
}

fn rowLessThan(_: void, x: []Value, y: []Value) bool {
    if (x[0] == .null or y[0] == .null) return x[0] == .null and y[0] != .null;
    return std.mem.order(u8, x[0].varchar, y[0].varchar) == .lt;
}

test "a spilled DISTINCT keeps the first row of every group, as in memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: types.Diagnostic = .{ .arena = a };
    const dir = try spill.testPath(a, &tmp, "spill");
    const key_types = [_]SqlType{.varchar};
    var dummy: u8 = 0;

    var want: Collect = .{ .a = a };
    var plain = Distinct.init(testing.allocator, &key_types, want.sink());
    defer plain.deinit();
    try feedRepeats(a, &plain, 8);
    try plain.finish();

    for ([_]usize{ 1, 16 * 1024 }) |budget| {
        var got: Collect = .{ .a = a };
        var d = Distinct.init(testing.allocator, &key_types, got.sink());
        defer d.deinit();
        d.spilling = .{ .io = testing.io, .spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = OpenGauge.available, .refused = OpenGauge.refused } }, .d = &diag, .budget = budget };
        try feedRepeats(a, &d, 8);
        try testing.expect(d.frozen);
        try testing.expectEqual(0, try spill.testEntries(dir));
        try d.finish();
        try testing.expectEqual(want.rows.items.len, got.rows.items.len);
        std.mem.sort([]Value, want.rows.items, {}, rowLessThan);
        std.mem.sort([]Value, got.rows.items, {}, rowLessThan);
        for (want.rows.items, got.rows.items) |x, y| {
            try testing.expectEqual(x[1].int, y[1].int);
            if (x[0] == .null) try testing.expect(y[0] == .null) else try testing.expectEqualStrings(x[0].varchar, y[0].varchar);
        }
    }
}

test "a spilled DISTINCT stops when downstream says so, also while draining" {
    const Stop = struct {
        seen: usize = 0,
        fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.seen += batch.len;
            return if (s.seen > 1000) .stop else .more;
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: types.Diagnostic = .{ .arena = a };
    const dir = try spill.testPath(a, &tmp, "spill");
    const key_types = [_]SqlType{.bigint};
    var dummy: u8 = 0;
    var stop: Stop = .{};
    var d = Distinct.init(testing.allocator, &key_types, .{ .ctx = &stop, .push = Stop.push });
    defer d.deinit();
    d.spilling = .{ .io = testing.io, .spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = OpenGauge.available, .refused = OpenGauge.refused } }, .d = &diag, .budget = 1 };
    const n: u32 = 500;
    for (0..4) |b| {
        var v = try Vector.init(a, .bigint, n);
        for (0..n) |i| try v.set(a, @intCast(i), .{ .int = @intCast(b * n + i) });
        const columns = [_]Vector{v};
        const batch: Batch = .{ .len = n, .columns = @constCast(&columns) };
        _ = try d.sink().send(&batch);
    }
    try d.finish();
    try testing.expect(stop.seen > 1000 and stop.seen <= 1500);
}

test "Local drops only later rows of a key, clears beyond its bytes and turns off when few rows repeat" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key_types = [_]SqlType{.bigint};
    var out: Collect = .{ .a = a };
    var l = Local.init(testing.allocator, &key_types, &.{}, out.sink());
    defer l.deinit();
    // (key, carried): keys 1, 2, 1, 3, 2 then 3, 4.
    const keys = [_][]const i64{ &.{ 1, 2, 1, 3, 2 }, &.{ 3, 4 } };
    var carried: i64 = 0;
    for (keys) |ks| {
        var k = try Vector.init(a, .bigint, @intCast(ks.len));
        var c = try Vector.init(a, .bigint, @intCast(ks.len));
        for (ks, 0..) |x, i| {
            try k.set(a, @intCast(i), .{ .int = x });
            try c.set(a, @intCast(i), .{ .int = carried });
            carried += 1;
        }
        const columns = [_]Vector{ k, c };
        const batch: Batch = .{ .len = @intCast(ks.len), .columns = @constCast(&columns) };
        try testing.expectEqual(Flow.more, try l.sink().send(&batch));
    }
    // The first row of each key, with its carried column.
    try testing.expectEqual(4, out.rows.items.len);
    for (out.rows.items, [_][2]i64{ .{ 1, 0 }, .{ 2, 1 }, .{ 3, 3 }, .{ 4, 6 } }) |row, want| {
        try testing.expectEqual(want[0], row[0].int);
        try testing.expectEqual(want[1], row[1].int);
    }
    // Distinct keys only: the table outgrows its bytes, is cleared and
    // turns off; later repeats pass unchanged.
    var next: i64 = 100;
    while (!l.off) {
        const n: u32 = vector.batch_size;
        var k = try Vector.init(a, .bigint, n);
        for (0..n) |i| {
            try k.set(a, @intCast(i), .{ .int = next });
            next += 1;
        }
        const columns = [_]Vector{ k, k };
        const batch: Batch = .{ .len = n, .columns = @constCast(&columns) };
        _ = try l.sink().send(&batch);
        try testing.expect(next < 10_000_000);
    }
    try testing.expectEqual(0, l.rows.count());
    const before = out.rows.items.len;
    var k = try Vector.init(a, .bigint, 3);
    for (0..3) |i| try k.set(a, @intCast(i), .{ .int = 1 });
    const columns = [_]Vector{ k, k };
    const batch: Batch = .{ .len = 3, .columns = @constCast(&columns) };
    _ = try l.sink().send(&batch);
    try testing.expectEqual(before + 3, out.rows.items.len);
}
