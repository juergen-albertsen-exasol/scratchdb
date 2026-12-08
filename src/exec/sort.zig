//! The sort (design D4 of zig-filters-sorting-limits): a pipeline breaker.
//! As a sink it copies every pushed row (strings included) into its own
//! storage; `finish` orders the rows and pushes them downstream in batches
//! of `batch_size`, without the hidden key columns, honoring `stop`.
//!
//! With a row budget (`ORDER BY ... LIMIT n OFFSET m` keeps `n + m` rows)
//! it is a top-N sort: a binary max-heap of the best rows so far, so a row
//! not smaller than the heap's largest is dropped, and storage is compacted
//! when more than half of the stored rows are dead.
//!
//! Order: per key, NULLs first or last as the key says (independent of the
//! direction), then the order `<` uses (numbers numerically, NaN above
//! every number and equal to NaN, -0.0 equal to 0.0, strings by byte,
//! `false < true`), reversed for `DESC`. Rows equal in every key come in no
//! particular order.
//!
//! Memory: from the allocator given to `init` (the session's accounting
//! allocator), held until `deinit`.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval = @import("eval.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;

pub const Error = error{ Sql, OutOfMemory };

/// A stored row: chunk and row within it.
const Ref = struct { chunk: u32, row: u32 };

pub const Sort = struct {
    gpa: std.mem.Allocator,
    /// Types of all columns, hidden keys included.
    column_types: []const SqlType,
    keys: []const bound.SortKey,
    /// The leading columns `finish` emits.
    visible: usize,
    /// For top-N: the number of rows to keep. Null keeps every row.
    keep: ?u64,
    storage: std.heap.ArenaAllocator,
    /// Copies of the pushed batches (allocated in `storage`).
    chunks: std.ArrayList([]Vector) = .empty,
    /// Every stored row (full sort), or the heap (top-N).
    refs: std.ArrayList(Ref) = .empty,
    /// Rows in `chunks`, live or dead.
    stored: usize = 0,

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, keys: []const bound.SortKey, visible: usize, keep: ?u64) Sort {
        return .{ .gpa = gpa, .column_types = column_types, .keys = keys, .visible = visible, .keep = keep, .storage = .init(gpa) };
    }

    pub fn deinit(s: *Sort) void {
        s.chunks.deinit(s.gpa);
        s.refs.deinit(s.gpa);
        s.storage.deinit();
    }

    pub fn sink(s: *Sort) Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *Sort = @ptrCast(@alignCast(ctx));
        if (batch.len == 0 or s.keep == 0) return .more;
        const chunk: u32 = @intCast(s.chunks.items.len);
        try s.chunks.append(s.gpa, try copyRows(s.storage.allocator(), s.column_types, batch.columns, batch.len, null));
        s.stored += batch.len;
        if (s.keep) |keep| {
            for (0..batch.len) |i| try s.offer(keep, .{ .chunk = chunk, .row = @intCast(i) });
            if (s.stored > vector.batch_size and s.stored - s.refs.items.len > s.refs.items.len) try s.compact();
        } else {
            try s.refs.ensureUnusedCapacity(s.gpa, batch.len);
            for (0..batch.len) |i| s.refs.appendAssumeCapacity(.{ .chunk = chunk, .row = @intCast(i) });
        }
        return .more;
    }

    /// Top-N: keeps `r` if it is among the `keep` smallest rows so far.
    fn offer(s: *Sort, keep: u64, r: Ref) error{OutOfMemory}!void {
        const heap = &s.refs;
        if (heap.items.len < keep) {
            try heap.append(s.gpa, r);
            var i = heap.items.len - 1;
            while (i > 0) {
                const parent = (i - 1) / 2;
                if (s.order(heap.items[parent], heap.items[i]) != .lt) break;
                std.mem.swap(Ref, &heap.items[parent], &heap.items[i]);
                i = parent;
            }
            return;
        }
        if (s.order(r, heap.items[0]) != .lt) return;
        heap.items[0] = r;
        const n = heap.items.len;
        var i: usize = 0;
        while (true) {
            var largest = i;
            for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |child| {
                if (child < n and s.order(heap.items[child], heap.items[largest]) == .gt) largest = child;
            }
            if (largest == i) break;
            std.mem.swap(Ref, &heap.items[i], &heap.items[largest]);
            i = largest;
        }
    }

    /// Copies the live rows into fresh storage and frees the old one.
    fn compact(s: *Sort) error{OutOfMemory}!void {
        var fresh = std.heap.ArenaAllocator.init(s.gpa);
        errdefer fresh.deinit();
        const live = s.refs.items;
        const columns = try fresh.allocator().alloc(Vector, s.column_types.len);
        for (columns, s.column_types, 0..) |*col, t, c| {
            col.* = try Vector.init(fresh.allocator(), t, @intCast(live.len));
            for (live, 0..) |r, i| try col.set(fresh.allocator(), @intCast(i), s.chunks.items[r.chunk][c].get(r.row));
        }
        s.chunks.clearRetainingCapacity();
        try s.chunks.append(s.gpa, columns);
        for (live, 0..) |*r, i| r.* = .{ .chunk = 0, .row = @intCast(i) };
        s.stored = live.len;
        s.storage.deinit();
        s.storage = fresh;
    }

    /// Orders the rows and pushes them downstream; stops when it says so.
    pub fn finish(s: *Sort, downstream: Sink) Error!void {
        std.sort.pdq(Ref, s.refs.items, s, lessThan);
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        var start: usize = 0;
        while (start < s.refs.items.len) {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const refs = s.refs.items[start..@min(s.refs.items.len, start + vector.batch_size)];
            const n: u32 = @intCast(refs.len);
            const columns = try a.alloc(Vector, s.visible);
            for (columns, s.column_types[0..s.visible], 0..) |*col, t, c| {
                col.* = try Vector.init(a, t, n);
                for (refs, 0..) |r, i| try col.set(a, @intCast(i), s.chunks.items[r.chunk][c].get(r.row));
            }
            const batch: Batch = .{ .len = n, .columns = columns };
            if (try downstream.send(&batch) == .stop) return;
            start += refs.len;
        }
    }

    fn lessThan(s: *const Sort, x: Ref, y: Ref) bool {
        return s.order(x, y) == .lt;
    }

    fn order(s: *const Sort, x: Ref, y: Ref) std.math.Order {
        for (s.keys) |k| {
            const a = &s.chunks.items[x.chunk][k.column];
            const b = &s.chunks.items[y.chunk][k.column];
            const av = a.isValid(x.row);
            const bv = b.isValid(y.row);
            if (!av or !bv) {
                if (av == bv) continue;
                // One NULL: it goes first only with NULLS FIRST.
                return if (!av == k.nulls_first) .lt else .gt;
            }
            var ord = orderAt(a, x.row, b, y.row);
            if (k.descending) ord = ord.invert();
            if (ord != .eq) return ord;
        }
        return .eq;
    }
};

/// The order of two non-NULL values of the same type, as `<` orders them.
pub fn orderAt(a: *const Vector, i: u32, b: *const Vector, j: u32) std.math.Order {
    const x = if (a.constant) 0 else i;
    const y = if (b.constant) 0 else j;
    return switch (a.data) {
        .none => .eq,
        .boolean => |d| std.math.order(d[x], b.data.boolean[y]),
        .i8 => |d| std.math.order(d[x], b.data.i8[y]),
        .i16 => |d| std.math.order(d[x], b.data.i16[y]),
        .i32 => |d| std.math.order(d[x], b.data.i32[y]),
        .i64 => |d| std.math.order(d[x], b.data.i64[y]),
        .i128 => |d| std.math.order(d[x], b.data.i128[y]),
        .f32 => |d| eval.orderDouble(d[x], b.data.f32[y]),
        .f64 => |d| eval.orderDouble(d[x], b.data.f64[y]),
        .string => |d| d[x].order(&b.data.string[y]),
        .interval => |d| types.interval.compare(d[x], b.data.interval[y]),
        .list, .@"struct" => types.value.order(a.type, a.get(i), b.get(j)),
    };
}

/// Flat copies of the first `len` rows of `columns` (or the rows `sel`
/// lists), long strings copied into `a`.
pub fn copyRows(a: std.mem.Allocator, column_types: []const SqlType, columns: []const Vector, len: u32, sel: ?[]const u16) error{OutOfMemory}![]Vector {
    const out = try a.alloc(Vector, columns.len);
    for (out, columns, column_types) |*dst, *src, t| {
        dst.* = try Vector.init(a, t, len);
        for (0..len) |ii| {
            const i: u32 = @intCast(ii);
            const from: u32 = if (sel) |s| s[i] else i;
            try dst.set(a, i, src.get(from));
        }
    }
    return out;
}

// Tests

const testing = std.testing;
const Value = types.Value;

/// Collects pushed rows as values (copied).
const Collect = struct {
    a: std.mem.Allocator,
    rows: std.ArrayList([]Value) = .empty,
    batches: usize = 0,
    stop_after: ?usize = null,

    fn sink(c: *Collect) Sink {
        return .{ .ctx = c, .push = pushRows };
    }

    fn pushRows(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        if (batch.len > vector.batch_size) return error.Sql;
        c.batches += 1;
        for (0..batch.len) |ii| {
            const row = try c.a.alloc(Value, batch.columns.len);
            for (row, batch.columns) |*v, *col| {
                v.* = col.get(@intCast(ii));
                if (v.* == .varchar) v.* = .{ .varchar = try c.a.dupe(u8, v.varchar) };
            }
            try c.rows.append(c.a, row);
        }
        if (c.stop_after) |n| if (c.batches >= n) return .stop;
        return .more;
    }
};

const test_types = [_]SqlType{ .bigint, .integer, .double, .varchar, .boolean, types.sql_type.decimal(30, 2), types.sql_type.decimal(10, 2), .tinyint, .smallint, .real };

/// A row of every test type from a seed; about one value in eight NULL,
/// few distinct values so that keys tie.
fn testRow(r: std.Random, out: []Value) void {
    const strings = [_][]const u8{ "a", "B", "ä", "a string longer than twelve", "a string longer than twelve!", "", "10", "9" };
    const doubles = [_]f64{ -1.5, -0.0, 0.0, 2.25, std.math.nan(f64), 1e300, -std.math.inf(f64) };
    for (out, 0..) |*v, c| {
        if (r.uintLessThan(u8, 8) == 0) {
            v.* = .null;
            continue;
        }
        v.* = switch (c) {
            0 => .{ .int = r.intRangeAtMost(i64, -50, 50) * 1_000_000_007 },
            1 => .{ .int = r.intRangeAtMost(i32, -20, 20) },
            2 => .{ .double = doubles[r.uintLessThan(usize, doubles.len)] },
            3 => .{ .varchar = strings[r.uintLessThan(usize, strings.len)] },
            4 => .{ .boolean = r.boolean() },
            5 => .{ .decimal = @as(i128, r.intRangeAtMost(i64, -100, 100)) * 10_000_000_000_000_000_000 },
            6 => .{ .decimal = r.intRangeAtMost(i64, -300, 300) },
            7 => .{ .int = r.intRangeAtMost(i8, -128, 127) },
            8 => .{ .int = r.intRangeAtMost(i16, -32768, 32767) },
            // REAL values (exact in f64), NaN and signed zeros included.
            else => .{ .double = @as(f32, @floatCast(doubles[r.uintLessThan(usize, doubles.len - 2)])) },
        };
    }
}

/// The reference order of two non-NULL values of one type.
fn refOrder(x: Value, y: Value) std.math.Order {
    return switch (x) {
        .int => |i| std.math.order(i, y.int),
        .decimal => |i| std.math.order(i, y.decimal),
        .double => |d| eval.orderDouble(d, y.double),
        .varchar => |s| std.mem.order(u8, s, y.varchar),
        .boolean => |b| std.math.order(@intFromBool(b), @intFromBool(y.boolean)),
        .interval => |i| types.interval.compare(i, y.interval),
        .null, .list, .@"struct" => .eq,
    };
}

fn refCompare(keys: []const bound.SortKey, x: []const Value, y: []const Value) std.math.Order {
    for (keys) |k| {
        const a = x[k.column];
        const b = y[k.column];
        if (a == .null or b == .null) {
            if (a == .null and b == .null) continue;
            return if ((a == .null) == k.nulls_first) .lt else .gt;
        }
        var ord = refOrder(a, b);
        if (k.descending) ord = ord.invert();
        if (ord != .eq) return ord;
    }
    return .eq;
}

/// Pushes `rows` random rows in batches of varying size into `s`.
fn feed(a: std.mem.Allocator, s: *Sort, seed: u64, rows: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var left = rows;
    while (left > 0) {
        const n: u32 = @intCast(@min(left, r.intRangeAtMost(usize, 1, vector.batch_size)));
        const columns = try a.alloc(Vector, test_types.len);
        for (columns, test_types) |*col, t| col.* = try Vector.init(a, t, n);
        const row = try a.alloc(Value, test_types.len);
        for (0..n) |i| {
            testRow(r, row);
            for (columns, row) |*col, v| try col.set(a, @intCast(i), v);
        }
        const batch: Batch = .{ .len = n, .columns = columns };
        try testing.expectEqual(Flow.more, try s.sink().send(&batch));
        left -= n;
    }
}

test "full sort over several batches: every type, both directions, NULL placement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 3 * vector.batch_size + 17;
    for (0..test_types.len) |c| {
        for ([_]bool{ false, true }) |descending| {
            for ([_]bool{ false, true }) |nulls_first| {
                // The key column, then the first column as a tie breaker.
                const keys = [_]bound.SortKey{
                    .{ .column = @intCast(c), .descending = descending, .nulls_first = nulls_first },
                    .{ .column = 0, .descending = !descending, .nulls_first = !nulls_first },
                };
                var s = Sort.init(testing.allocator, &test_types, &keys, test_types.len, null);
                defer s.deinit();
                try feed(a, &s, c, rows);
                var out: Collect = .{ .a = a };
                try s.finish(out.sink());
                try testing.expectEqual(rows, out.rows.items.len);
                try testing.expectEqual((rows + vector.batch_size - 1) / vector.batch_size, out.batches);
                for (out.rows.items[1..], 0..) |row, i| {
                    try testing.expect(refCompare(&keys, out.rows.items[i], row) != .gt);
                }
            }
        }
    }
}

test "hidden columns are dropped and stop is honored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{.{ .column = 6, .descending = false, .nulls_first = false }};
    var s = Sort.init(testing.allocator, &test_types, &keys, 2, null);
    defer s.deinit();
    try feed(a, &s, 99, 2 * vector.batch_size + 1);
    var out: Collect = .{ .a = a, .stop_after = 1 };
    try s.finish(out.sink());
    try testing.expectEqual(1, out.batches);
    try testing.expectEqual(2, out.rows.items[0].len);
}

test "the output width: hidden keys dropped, or kept in sorted order for DISTINCT ON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{.{ .column = 6, .descending = true, .nulls_first = false }};
    for ([_]usize{ 2, test_types.len }) |width| {
        var s = Sort.init(testing.allocator, &test_types, &keys, width, null);
        defer s.deinit();
        try feed(a, &s, 99, vector.batch_size + 5);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try testing.expectEqual(vector.batch_size + 5, out.rows.items.len);
        for (out.rows.items) |row| try testing.expectEqual(width, row.len);
        if (width == test_types.len) {
            for (out.rows.items[1..], 0..) |row, i| try testing.expect(refCompare(&keys, out.rows.items[i], row) != .gt);
        }
    }
}

test "top-N equals the first rows of the full sort, with ties and NULLs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 4 * vector.batch_size + 3;
    // Few distinct values in columns 1 and 4: many ties.
    const keys = [_]bound.SortKey{
        .{ .column = 4, .descending = true, .nulls_first = true },
        .{ .column = 1, .descending = false, .nulls_first = false },
    };
    for ([_]u64{ 0, 1, 7, 100, vector.batch_size + 5, rows + 10 }) |keep| {
        var full = Sort.init(testing.allocator, &test_types, &keys, test_types.len, null);
        defer full.deinit();
        try feed(a, &full, 5, rows);
        var all: Collect = .{ .a = a };
        try full.finish(all.sink());

        var top = Sort.init(testing.allocator, &test_types, &keys, test_types.len, keep);
        defer top.deinit();
        try feed(a, &top, 5, rows);
        // Compaction keeps storage near the budget.
        try testing.expect(top.stored <= @max(2 * keep, vector.batch_size + keep) + vector.batch_size);
        var some: Collect = .{ .a = a };
        try top.finish(some.sink());

        const expect = @min(keep, rows);
        try testing.expectEqual(expect, some.rows.items.len);
        // Ties may come in any order: compare the keys.
        for (some.rows.items, all.rows.items[0..expect]) |x, y| {
            try testing.expectEqual(std.math.Order.eq, refCompare(&keys, x, y));
        }
    }
}
