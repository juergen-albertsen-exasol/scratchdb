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
//!
//! Spilling (design D5 of aggregation-spills), when `spilling` is set:
//! once the build side holds more than its budget, it is frozen. A right
//! row found in it is counted as before; any other is written to one of
//! `spill.fanout` build partitions by its hash. A left row found in the
//! table is decided as before; any other is written to the probe
//! partition of the same number. `finish` frees the table, then runs each
//! pair of partitions through a fresh `SetOp` one level deeper (which may
//! spill again). Equal rows always meet in the same pair.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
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
    /// Null: never spills.
    spilling: ?spill.Spilling = null,
    /// Its `EXPLAIN ANALYZE` counter, for the threads that count or probe
    /// for it (design D3 of explain).
    counter: ?*@import("profile.zig").Counter = null,
    /// The bytes the build side may hold; taken at its first push.
    budget: ?usize = null,
    /// The level of partitioning of the spilled rows.
    depth: u32 = 0,
    /// Build side full: rows not in it are spilled, left and right.
    frozen: bool = false,
    /// Downstream said `stop`.
    stopped: bool = false,
    /// Owned by the top-level operator, shared with the deeper ones.
    file: ?*spill.SpillFile = null,
    owns_file: bool = false,
    build_parts: spill.Partitions = .{ .depth = 0 },
    probe_parts: spill.Partitions = .{ .depth = 0 },

    /// `op` is `intersect` or `except`.
    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, op: bound.SetOp, all: bool, downstream: Sink) SetOp {
        std.debug.assert(op != .@"union");
        return .{ .gpa = gpa, .op = op, .all = all, .downstream = downstream, .rows = .init(gpa, column_types), .batch_arena = .init(gpa) };
    }

    pub fn deinit(s: *SetOp) void {
        s.rows.deinit();
        s.counts.deinit(s.gpa);
        s.batch_arena.deinit();
        s.build_parts.deinit(s.gpa);
        s.probe_parts.deinit(s.gpa);
        if (s.owns_file) if (s.file) |f| {
            f.deinit();
            s.gpa.destroy(f);
        };
    }

    pub fn buildSink(s: *SetOp) Sink {
        return .{ .ctx = s, .push = build };
    }

    /// Whether the left input must run: `INTERSECT` with an empty right
    /// input has no rows.
    pub fn probeNeeded(s: *const SetOp) bool {
        return s.op == .except or s.rows.count() > 0 or s.frozen;
    }

    pub fn probeSink(s: *SetOp) Sink {
        return .{ .ctx = s, .push = probe };
    }

    fn build(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *SetOp = @ptrCast(@alignCast(ctx));
        _ = s.batch_arena.reset(.retain_capacity);
        const a = s.batch_arena.allocator();
        if (s.spilling) |*sp| if (s.budget == null) {
            s.budget = sp.takeBudget();
        };
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        if (s.frozen) {
            const hashes = try a.alloc(u64, batch.len);
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                if (s.rows.find(batch.columns, i)) |id| {
                    s.counts.items[id] += 1;
                    continue;
                }
                sel[n] = @intCast(i);
                hashes[n] = hash.hashRow(batch.columns, i);
                n += 1;
            }
            try s.spillRows(&s.build_parts, a, batch, sel[0..n], hashes[0..n]);
            return .more;
        }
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
        if (s.budget) |budget| if (s.depth < spill.levels and s.rows.bytesAllocated() + s.counts.capacity * @sizeOf(u64) > budget) {
            s.frozen = true;
        };
        return .more;
    }

    fn spillRows(s: *SetOp, parts: *spill.Partitions, a: std.mem.Allocator, batch: *const Batch, rows: []const u16, hashes: []const u64) Error!void {
        if (rows.len == 0) return;
        if (s.file == null) {
            const f = try s.gpa.create(spill.SpillFile);
            f.* = .init(s.gpa, s.spilling.?);
            s.file = f;
            s.owns_file = true;
        }
        parts.depth = s.depth;
        try parts.add(s.file.?, a, batch.columns, rows, hashes);
    }

    /// Runs the spilled partitions (design D5 of aggregation-spills);
    /// nothing without spills or after a `stop`.
    pub fn finish(s: *SetOp) Error!void {
        if (!s.frozen or s.stopped) return;
        const column_types = s.rows.column_types;
        s.rows.deinit();
        s.rows = .init(s.gpa, column_types);
        s.counts.clearAndFree(s.gpa);
        var chunk_arena = std.heap.ArenaAllocator.init(s.gpa);
        defer chunk_arena.deinit();
        for (&s.build_parts.lists, &s.probe_parts.lists) |*build_list, *probe_list| {
            if (probe_list.items.len == 0) continue;
            var sub = SetOp.init(s.gpa, column_types, s.op, s.all, s.downstream);
            defer sub.deinit();
            sub.spilling = s.spilling;
            sub.budget = s.budget;
            sub.depth = s.depth + 1;
            sub.file = s.file;
            for (build_list.items) |c| {
                _ = chunk_arena.reset(.retain_capacity);
                const batch = try s.file.?.read(chunk_arena.allocator(), c, column_types);
                _ = try sub.buildSink().send(&batch);
            }
            if (sub.probeNeeded()) {
                for (probe_list.items) |c| {
                    _ = chunk_arena.reset(.retain_capacity);
                    const batch = try s.file.?.read(chunk_arena.allocator(), c, column_types);
                    if (try sub.probeSink().send(&batch) == .stop) {
                        s.stopped = true;
                        return;
                    }
                }
                try sub.finish();
                if (sub.stopped) {
                    s.stopped = true;
                    return;
                }
            }
            build_list.clearAndFree(s.gpa);
            probe_list.clearAndFree(s.gpa);
        }
    }

    /// Takes the budget, if the operator spills and has none yet.
    pub fn takeBudget(s: *SetOp) ?usize {
        if (s.spilling) |*sp| if (s.budget == null) {
            s.budget = sp.takeBudget();
        };
        return s.budget;
    }

    /// Adds one thread's counted rows (design D3 of parallel-distinct): a
    /// row it holds gets the count added, any other is added with its
    /// count, as if the rows had been pushed into `buildSink`. Frozen, a
    /// row not held is spilled, `count` times for `ALL`, once otherwise.
    pub fn absorb(s: *SetOp, l: *const Local) Error!void {
        _ = s.takeBudget();
        const total = l.rows.count();
        var id: u32 = 0;
        while (id < total) {
            _ = s.batch_arena.reset(.retain_capacity);
            const a = s.batch_arena.allocator();
            // The ids of one chunk come one after another.
            const chunk = l.rows.refs.items[id].chunk;
            const columns = l.rows.chunks.items[chunk];
            const first = id;
            while (id < total and l.rows.refs.items[id].chunk == chunk) id += 1;
            if (!s.frozen) {
                const sel = try a.alloc(u16, id - first);
                var n: u32 = 0;
                for (first..id) |k| {
                    const r = l.rows.refs.items[k].row;
                    const c = l.counts.items[k];
                    const found = try s.rows.findOrInsert(columns, r);
                    if (found.new) {
                        sel[n] = @intCast(r);
                        n += 1;
                        try s.counts.append(s.gpa, c);
                    } else s.counts.items[found.id] += c;
                }
                try s.rows.commit(columns, sel[0..n]);
                if (s.budget) |budget| if (s.depth < spill.levels and s.rows.bytesAllocated() + s.counts.capacity * @sizeOf(u64) > budget) {
                    s.frozen = true;
                };
                continue;
            }
            // Frozen: rows not held go to the build partitions, in pieces
            // of at most a batch.
            const rows = try a.alloc(u16, vector.batch_size);
            const hashes = try a.alloc(u64, vector.batch_size);
            var n: usize = 0;
            for (first..id) |k| {
                const r = l.rows.refs.items[k].row;
                const c = l.counts.items[k];
                if (s.rows.find(columns, r)) |found| {
                    s.counts.items[found] += c;
                    continue;
                }
                const h = hash.hashRow(columns, r);
                var copies: u64 = if (s.all) c else 1;
                while (copies > 0) : (copies -= 1) {
                    if (n == rows.len) {
                        try s.spillRows(&s.build_parts, a, &.{ .len = 0, .columns = columns }, rows[0..n], hashes[0..n]);
                        n = 0;
                    }
                    rows[n] = @intCast(r);
                    hashes[n] = h;
                    n += 1;
                }
            }
            try s.spillRows(&s.build_parts, a, &.{ .len = 0, .columns = columns }, rows[0..n], hashes[0..n]);
        }
    }

    fn probe(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *SetOp = @ptrCast(@alignCast(ctx));
        _ = s.batch_arena.reset(.retain_capacity);
        const a = s.batch_arena.allocator();
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        // Frozen: rows not in the table go to the probe partitions.
        const spilled = try a.alloc(u16, if (s.frozen) batch.len else 0);
        const hashes = try a.alloc(u64, spilled.len);
        var m: usize = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            const id = s.rows.find(batch.columns, i);
            if (s.frozen and id == null) {
                spilled[m] = @intCast(i);
                hashes[m] = hash.hashRow(batch.columns, i);
                m += 1;
                continue;
            }
            const count: ?*u64 = if (id) |k| &s.counts.items[k] else null;
            const c = if (count) |p| p.* else 0;
            const pass = if (s.op == .intersect) c > 0 else c == 0;
            if (s.all and c > 0) count.?.* -= 1;
            if (pass) {
                sel[n] = @intCast(i);
                n += 1;
            }
        }
        try s.spillRows(&s.probe_parts, a, batch, spilled[0..m], hashes[0..m]);
        if (n == 0) return .more;
        const flow = if (n == batch.len) try s.downstream.send(batch) else blk: {
            const columns = try a.alloc(Vector, batch.columns.len);
            for (columns, batch.columns) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
            const out: Batch = .{ .len = n, .columns = columns };
            break :blk try s.downstream.send(&out);
        };
        if (flow == .stop) s.stopped = true;
        return flow;
    }
};

/// One thread's counts of build rows (design D3 of parallel-distinct): the
/// distinct rows of its morsels with how often each came, absorbed into
/// the operator by `SetOp.absorb`.
pub const Local = struct {
    rows: hash.GroupTable,
    counts: std.ArrayList(u64) = .empty,
    batch_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType) Local {
        return .{ .rows = .init(gpa, column_types), .batch_arena = .init(gpa) };
    }

    pub fn deinit(l: *Local) void {
        l.rows.deinit();
        l.counts.deinit(l.rows.gpa);
        l.batch_arena.deinit();
    }

    /// The bytes the table and counts hold.
    pub fn bytes(l: *const Local) usize {
        return l.rows.bytesAllocated() + l.counts.capacity * @sizeOf(u64);
    }

    /// Empties the table, keeping nothing.
    pub fn reset(l: *Local) void {
        const gpa = l.rows.gpa;
        const column_types = l.rows.column_types;
        l.rows.deinit();
        l.counts.clearAndFree(gpa);
        l.rows = .init(gpa, column_types);
    }

    /// Counts the rows of `batch`.
    pub fn add(l: *Local, batch: *const Batch) Error!void {
        _ = l.batch_arena.reset(.retain_capacity);
        const a = l.batch_arena.allocator();
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        const gpa = l.rows.gpa;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            const found = try l.rows.findOrInsert(batch.columns, i);
            if (found.new) {
                sel[n] = @intCast(i);
                n += 1;
                try l.counts.append(gpa, 1);
            } else l.counts.items[found.id] += 1;
        }
        try l.rows.commit(batch.columns, sel[0..n]);
    }
};

/// One thread's probe of an operator whose build side is complete and not
/// frozen, for `INTERSECT` and `EXCEPT` without `ALL` (design D2 of
/// parallel-distinct): it only reads the operator, so several threads may
/// probe it at once. Passing rows go downstream as a selection.
pub const Reader = struct {
    op: *const SetOp,
    downstream: Sink,
    batch_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, op: *const SetOp, downstream: Sink) Reader {
        std.debug.assert(!op.all and !op.frozen);
        return .{ .op = op, .downstream = downstream, .batch_arena = .init(gpa) };
    }

    pub fn deinit(r: *Reader) void {
        r.batch_arena.deinit();
    }

    pub fn sink(r: *Reader) Sink {
        return .{ .ctx = r, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const r: *Reader = @ptrCast(@alignCast(ctx));
        _ = r.batch_arena.reset(.retain_capacity);
        const a = r.batch_arena.allocator();
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        const s = r.op;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            const c: u64 = if (s.rows.find(batch.columns, i)) |id| s.counts.items[id] else 0;
            const pass = if (s.op == .intersect) c > 0 else c == 0;
            if (pass) {
                sel[n] = @intCast(i);
                n += 1;
            }
        }
        if (n == 0) return .more;
        if (n == batch.len) return r.downstream.send(batch);
        const columns = try a.alloc(Vector, batch.columns.len);
        for (columns, batch.columns) |*dst, *src| dst.* = try eval.gather(a, src, .{ .count = n, .sel = sel[0..n] });
        const out: Batch = .{ .len = n, .columns = columns };
        return r.downstream.send(&out);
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

// Tests of spilling (design D9 of aggregation-spills)

const OpenGauge = struct {
    fn available(_: *anyopaque) usize {
        return std.math.maxInt(usize);
    }
    fn refused(_: *anyopaque) bool {
        return false;
    }
};

/// Runs `op` over right rows `i % right_mod` (i < right_n) and left rows
/// `i % left_mod` (i < left_n), with NULLs, and returns the sorted values.
fn runSpilledSetOp(a: std.mem.Allocator, op: bound.SetOp, all: bool, spilling: ?spill.Spilling) ![]const ?i64 {
    const column_types = [_]SqlType{ .bigint, .varchar };
    var out: Collect = .{ .a = a };
    var s = SetOp.init(testing.allocator, &column_types, op, all, out.sink());
    defer s.deinit();
    s.spilling = spilling;
    const sides = [_]struct { n: usize, m: i64 }{ .{ .n = 3000, .m = 700 }, .{ .n = 4000, .m = 900 } };
    for (sides, 0..) |side, which| {
        var i: usize = 0;
        while (i < side.n) {
            const len: u32 = @intCast(@min(500, side.n - i));
            var x = try Vector.init(a, .bigint, len);
            var t = try Vector.init(a, .varchar, len);
            for (0..len) |j| {
                const v: i64 = @mod(@as(i64, @intCast(i + j)), side.m);
                try x.set(a, @intCast(j), if (@mod(v, 50) == 0) .null else .{ .int = v });
                try t.set(a, @intCast(j), .{ .varchar = if (@mod(v, 2) == 0) "even" else "odd" });
            }
            const columns = [_]Vector{ x, t };
            const batch: Batch = .{ .len = len, .columns = @constCast(&columns) };
            _ = try (if (which == 0) s.buildSink() else s.probeSink()).send(&batch);
            i += len;
        }
    }
    try s.finish();
    if (spilling != null) try testing.expect(s.frozen);
    const values = try a.alloc(?i64, out.rows.items.len);
    for (values, out.rows.items) |*v, row| v.* = if (row[0] == .null) null else row[0].int;
    std.mem.sort(?i64, values, {}, struct {
        fn lt(_: void, x: ?i64, y: ?i64) bool {
            if (x == null or y == null) return x == null and y != null;
            return x.? < y.?;
        }
    }.lt);
    return values;
}

test "spilled INTERSECT and EXCEPT, with and without ALL, equal the ones in memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: types.Diagnostic = .{ .arena = a };
    const dir = try spill.testPath(a, &tmp, "spill");
    var dummy: u8 = 0;
    for ([_]bound.SetOp{ .intersect, .except }) |op| {
        for ([_]bool{ false, true }) |all| {
            const want = try runSpilledSetOp(a, op, all, null);
            for ([_]usize{ 1, 8 * 1024 }) |budget| {
                const got = try runSpilledSetOp(a, op, all, .{ .io = testing.io, .spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = OpenGauge.available, .refused = OpenGauge.refused } }, .d = &diag, .budget = budget });
                try testing.expectEqualSlices(?i64, want, got);
                try testing.expectEqual(0, try spill.testEntries(dir));
            }
        }
    }
}

/// Runs `op` over the right and left rows of `runSpilledSetOp`, the right
/// ones counted by two thread tables absorbed into the operator, the left
/// ones through a `Reader` when it may probe; returns the sorted values.
fn runAbsorbedSetOp(a: std.mem.Allocator, op: bound.SetOp, all: bool, spilling: ?spill.Spilling) ![]const ?i64 {
    const column_types = [_]SqlType{ .bigint, .varchar };
    var out: Collect = .{ .a = a };
    var s = SetOp.init(testing.allocator, &column_types, op, all, out.sink());
    defer s.deinit();
    s.spilling = spilling;
    var locals = [_]Local{ .init(testing.allocator, &column_types), .init(testing.allocator, &column_types) };
    defer for (&locals) |*l| l.deinit();
    const sides = [_]struct { n: usize, m: i64 }{ .{ .n = 3000, .m = 700 }, .{ .n = 4000, .m = 900 } };
    for (sides, 0..) |side, which| {
        var i: usize = 0;
        var reader: ?Reader = null;
        defer if (reader) |*r| r.deinit();
        if (which == 1) {
            for (&locals) |*l| try s.absorb(l);
            if (!all and !s.frozen) reader = .init(testing.allocator, &s, s.downstream);
        }
        while (i < side.n) {
            const len: u32 = @intCast(@min(500, side.n - i));
            var x = try Vector.init(a, .bigint, len);
            var t = try Vector.init(a, .varchar, len);
            for (0..len) |j| {
                const v: i64 = @mod(@as(i64, @intCast(i + j)), side.m);
                try x.set(a, @intCast(j), if (@mod(v, 50) == 0) .null else .{ .int = v });
                try t.set(a, @intCast(j), .{ .varchar = if (@mod(v, 2) == 0) "even" else "odd" });
            }
            const columns = [_]Vector{ x, t };
            const batch: Batch = .{ .len = len, .columns = @constCast(&columns) };
            if (which == 0) {
                // Alternate batches between the two thread tables.
                try locals[(i / 500) % 2].add(&batch);
            } else if (reader) |*r| {
                _ = try r.sink().send(&batch);
            } else _ = try s.probeSink().send(&batch);
            i += len;
        }
    }
    try s.finish();
    if (spilling != null) try testing.expect(s.frozen);
    const values = try a.alloc(?i64, out.rows.items.len);
    for (values, out.rows.items) |*v, row| v.* = if (row[0] == .null) null else row[0].int;
    std.mem.sort(?i64, values, {}, struct {
        fn lt(_: void, x: ?i64, y: ?i64) bool {
            if (x == null or y == null) return x == null and y != null;
            return x.? < y.?;
        }
    }.lt);
    return values;
}

test "thread tables absorbed into the operator and read-only probes equal one thread, also frozen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: types.Diagnostic = .{ .arena = a };
    const dir = try spill.testPath(a, &tmp, "spill");
    var dummy: u8 = 0;
    for ([_]bound.SetOp{ .intersect, .except }) |op| {
        for ([_]bool{ false, true }) |all| {
            const want = try runSpilledSetOp(a, op, all, null);
            try testing.expectEqualSlices(?i64, want, try runAbsorbedSetOp(a, op, all, null));
            for ([_]usize{ 1, 8 * 1024 }) |budget| {
                const got = try runAbsorbedSetOp(a, op, all, .{ .io = testing.io, .spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = OpenGauge.available, .refused = OpenGauge.refused } }, .d = &diag, .budget = budget });
                try testing.expectEqualSlices(?i64, want, got);
                try testing.expectEqual(0, try spill.testEntries(dir));
            }
        }
    }
}
