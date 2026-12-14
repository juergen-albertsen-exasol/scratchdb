//! The window operator (design D5 of zig-window-functions, D4–D8 of
//! window-frames): a pipeline breaker between a level's first stage
//! (filter or `HAVING`, then the projection of `Window.inputs`) and its
//! second (the projections). As a sink it copies every pushed row (strings
//! included) into chunks in its own storage and lists the rows in arrival
//! order.
//!
//! `finish` first evaluates the frame offsets, once (design D5). It then
//! computes the calls one *specification* at a time: calls with the same
//! `PARTITION BY` and `ORDER BY` share one sort of row positions (by the
//! partition columns, then the order keys) and one pass that finds
//! partition and peer boundaries (`hash.equalAt` on the partition columns,
//! so NULL equals NULL; `sort.orderAt` on the order keys) and each row's
//! peer group. Each call fills a result column indexed by arrival
//! position:
//! - ranks, `ntile`, `percent_rank` and `cume_dist` from the boundaries;
//! - `lag`/`lead` from the row `offset` positions away within the
//!   partition (with `IGNORE NULLS`: `offset` non-NULL values away);
//! - for the functions over a frame, the frame bounds of every row first
//!   (`computeBounds`, design D4): `[start, end)` in sorted order, then up
//!   to three pieces after the exclusion;
//! - `first_value`, `last_value`, `nth_value` from the pieces;
//! - aggregates through `aggregate.States` (design D6) on one of four
//!   paths: whole partitions (every row, one `finalize` per partition), a
//!   growing frame (rows added as the frame end moves, `finalize` per
//!   distinct end, never resetting), a segment tree of fanout 16 over the
//!   sorted rows (`update` for ragged ends, `combine` for whole nodes, per
//!   output batch), or, for `DISTINCT` over sliding frames, every row of
//!   every frame again.
//!
//! Then the rows go downstream in the last specification's order, in
//! batches of `batch_size`: the input columns, then one column per call.
//! `stop` is honored.
//!
//! Memory: chunks, results and aggregate states come from the allocator
//! given to `init` (the session's accounting allocator) and live until
//! `deinit`; frame bounds, trees and per-row lists of one call live until
//! that call is done; per-batch work lives in arenas reset between
//! batches.
//!
//! Spilling (design D1–D4 of window-spills), when `spilling` is set: once
//! the rows held (with an estimate of what `finish` needs per row) pass
//! the budget, the window freezes: it writes every row it holds to one of
//! `spill.fanout` partitions by the hash of its spill columns (the
//! `PARTITION BY` columns serving the most calls), frees them, and writes
//! every later row there too. A partition holds whole window partitions,
//! so `finish` runs each through a fresh `Window` one level deeper over
//! the calls those columns serve (which may freeze again); calls they do
//! not serve run in a second `Window` over the first one's output, and a
//! last sink puts the result columns back in call order. If every row
//! held at freezing lands in one partition, the window stays in memory.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const ast = @import("../sql/ast.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const sort = @import("sort.zig");
const hash = @import("hash.zig");
const aggregate = @import("aggregate.zig");
const eval_mod = @import("eval.zig");
const spill = @import("spill.zig");
const workers_mod = @import("workers.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// A stored row: chunk and row within it.
const Ref = struct { chunk: u32, row: u32 };

/// Row positions are `u32`; one is kept free.
const max_rows: usize = std.math.maxInt(u32) - 1;

/// What `finish` allocates per row beyond the rows themselves, roughly
/// (design D1 of window-spills): sorted positions, peer groups and frame
/// bounds, plus a result value per call.
const finish_bytes_per_row = 28;
const finish_bytes_per_call = 20;

/// Tests: how often a specification was cut into several ranges.
pub var test_ranges: usize = 0;

/// Tests: how often a window froze.
pub var test_freezes: usize = 0;

/// Tests only: sliding aggregates without `DISTINCT` recompute every frame
/// instead of using the segment tree, to compare the two.
pub var test_force_recompute = false;

/// What the sort of one specification found (design D4 of window-frames).
const Spec = struct {
    /// Row positions in sorted order.
    positions: []const u32,
    /// Partition starts in sorted order, then `n`.
    parts: []const u32,
    /// Peer group starts in sorted order, then `n`; every partition start
    /// is one.
    peers: []const u32,
    /// Per sorted index: its peer group (index into `peers`).
    group_of: []const u32,
};

/// The value of a frame offset, evaluated once (design D5): a row or group
/// count, or a `RANGE` offset in the frame's `range_type`.
const Offset = union(enum) { none, count: u64, int: i128, float: f64, interval: types.Interval };

const Offsets = struct { start: Offset = .none, end: Offset = .none };

/// The order keys of a `RANGE` frame with an offset, per sorted index, in
/// its `range_type`: `DECIMAL(38,s)` values or doubles; for date, time and
/// interval keys (design D9 of dates-and-times) microseconds in `ints`:
/// timestamps (a date's midnight), times, or intervals' lengths.
const RangeKeys = struct {
    valid: []const bool,
    ints: []const i128 = &.{},
    floats: []const f64 = &.{},
    descending: bool,
    kind: Kind = .numeric,
    /// For `TIMESTAMP WITH TIME ZONE` keys: the zone whose local calendar
    /// interval offsets count in (design D9 of time-zones); null for local
    /// keys.
    zone: ?types.Zone = null,

    const Kind = enum { numeric, datetime, time, interval };
};

/// A half-open range of sorted indexes.
const Piece = struct { a: u32, b: u32 };

/// The frames of one call: per sorted index, `[start, end)` (empty when
/// `start >= end`), and the exclusion.
const Frames = struct {
    start: []const u32,
    end: []const u32,
    exclude: ast.FrameExclude,
    spec: *const Spec,

    /// Row `k`'s frame after the exclusion: at most three pieces, in
    /// window order.
    fn pieces(f: *const Frames, k: u32, buf: *[3]Piece) []const Piece {
        return framePieces(f.start[k], f.end[k], k, f.exclude, f.spec, buf);
    }
};

fn framePieces(fs: u32, fe: u32, k: u32, exclude: ast.FrameExclude, spec: *const Spec, buf: *[3]Piece) []const Piece {
    var count: usize = 0;
    if (fs >= fe) return buf[0..0];
    const add = struct {
        fn f(b: *[3]Piece, c: *usize, a: u32, e: u32) void {
            if (a >= e) return;
            b[c.*] = .{ .a = a, .b = e };
            c.* += 1;
        }
    }.f;
    switch (exclude) {
        .no_others => add(buf, &count, fs, fe),
        .current_row => {
            add(buf, &count, fs, @min(fe, k));
            add(buf, &count, @max(fs, k + 1), fe);
        },
        .group, .ties => {
            const g = spec.group_of[k];
            const gs = spec.peers[g];
            const ge = spec.peers[g + 1];
            add(buf, &count, fs, @min(fe, gs));
            if (exclude == .ties and fs <= k and k < fe) add(buf, &count, k, k + 1);
            add(buf, &count, @max(fs, ge), fe);
        },
    }
    return buf[0..count];
}

pub const Window = struct {
    gpa: std.mem.Allocator,
    d: *Diagnostic,
    text: []const u8,
    subqueries: ?eval_mod.Subqueries,
    /// The statement's zone.
    tz: types.timezone.Context,
    window: *const bound.Window,
    input_types: []SqlType,
    storage: std.heap.ArenaAllocator,
    batch_arena: std.heap.ArenaAllocator,
    chunks: std.ArrayList([]Vector) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    /// Null: never spills (design D1 of window-spills).
    spilling: ?spill.Spilling = null,
    /// The bytes the window may hold; taken at its first push.
    budget: ?usize = null,
    /// The level of partitioning of the spilled rows.
    depth: u32 = 0,
    /// Rows written out: every row goes to the partitions.
    frozen: bool = false,
    /// No spill columns, or the rows held at a freeze were all of one
    /// partition: never freezes.
    unsplittable: bool = false,
    /// The input columns rows are partitioned by (design D3); null until
    /// chosen.
    spill_columns: ?[]const u32 = null,
    /// Owned by the top-level window, shared with the deeper ones.
    file: ?*spill.SpillFile = null,
    owns_file: bool = false,
    parts: spill.Partitions = .{ .depth = 0 },
    /// Sorts and computes on several threads (design D5 of
    /// parallel-sort-and-window); null: on this one.
    workers: ?workers_mod.Workers = null,

    pub fn init(gpa: std.mem.Allocator, w: *const bound.Window, text: []const u8, d: *Diagnostic, subqueries: ?eval_mod.Subqueries, tz: types.timezone.Context) Error!Window {
        const input_types = try gpa.alloc(SqlType, w.inputs.len);
        for (input_types, w.inputs) |*t, e| t.* = e.type;
        return .{ .gpa = gpa, .d = d, .text = text, .subqueries = subqueries, .tz = tz, .window = w, .input_types = input_types, .storage = .init(gpa), .batch_arena = .init(gpa) };
    }

    pub fn deinit(w: *Window) void {
        w.gpa.free(w.input_types);
        w.chunks.deinit(w.gpa);
        w.refs.deinit(w.gpa);
        w.storage.deinit();
        w.batch_arena.deinit();
        w.parts.deinit(w.gpa);
        if (w.owns_file) if (w.file) |f| {
            f.deinit();
            w.gpa.destroy(f);
        };
    }

    pub fn sink(w: *Window) Sink {
        return .{ .ctx = w, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const w: *Window = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        if (w.spilling) |*sp| if (w.budget == null) {
            w.budget = sp.takeBudget();
        };
        if (w.frozen) {
            _ = w.batch_arena.reset(.retain_capacity);
            try w.spillRows(w.batch_arena.allocator(), batch);
            return .more;
        }
        if (w.refs.items.len + batch.len > max_rows) {
            return w.d.fail(.resources, "too many rows for a window function: at most {d}", .{max_rows});
        }
        const chunk: u32 = @intCast(w.chunks.items.len);
        try w.chunks.ensureUnusedCapacity(w.gpa, 1);
        try w.refs.ensureUnusedCapacity(w.gpa, batch.len);
        w.chunks.appendAssumeCapacity(try sort.copyRows(w.storage.allocator(), w.input_types, batch.columns, batch.len, null));
        for (0..batch.len) |i| w.refs.appendAssumeCapacity(.{ .chunk = chunk, .row = @intCast(i) });
        if (w.budget) |budget| if (!w.unsplittable and w.depth < spill.levels and w.bytesHeld() > budget) try w.freeze();
        // A window needs all of its input.
        return .more;
    }

    // Spilling -------------------------------------------------------------

    /// The rows held and what `finish` will need for them (design D1 of
    /// window-spills).
    fn bytesHeld(w: *const Window) usize {
        return w.storage.queryCapacity() +
            w.chunks.capacity * @sizeOf([]Vector) +
            w.refs.capacity * @sizeOf(Ref) +
            w.refs.items.len * (finish_bytes_per_row + finish_bytes_per_call * w.window.calls.len);
    }

    /// The partition columns serving the most calls, fewest columns on a
    /// tie (design D3); null when no call has `PARTITION BY`.
    fn chooseColumns(w: *const Window) ?[]const u32 {
        var best: ?[]const u32 = null;
        var best_count: usize = 0;
        for (w.window.calls) |*c| {
            if (c.partition.len == 0) continue;
            var count: usize = 0;
            for (w.window.calls) |*o| {
                if (covers(c.partition, o.partition)) count += 1;
            }
            if (count > best_count or (count == best_count and c.partition.len < best.?.len)) {
                best = c.partition;
                best_count = count;
            }
        }
        return best;
    }

    /// Per row of `batch`, the hash of its spill columns, into `hashes`.
    fn hashRows(w: *const Window, a: std.mem.Allocator, batch: *const Batch, hashes: []u64) error{OutOfMemory}!void {
        const cols = w.spill_columns.?;
        const keys = try a.alloc(Vector, cols.len);
        for (keys, cols) |*k, c| k.* = batch.columns[c];
        for (hashes, 0..) |*h, i| h.* = hash.hashRow(keys, @intCast(i));
    }

    /// Writes every row of `batch` to its partition.
    fn spillRows(w: *Window, a: std.mem.Allocator, batch: *const Batch) Error!void {
        const hashes = try a.alloc(u64, batch.len);
        try w.hashRows(a, batch, hashes);
        const rows = try a.alloc(u16, batch.len);
        for (rows, 0..) |*r, i| r.* = @intCast(i);
        if (w.file == null) {
            const f = try w.gpa.create(spill.SpillFile);
            f.* = .init(w.gpa, w.spilling.?);
            w.file = f;
            w.owns_file = true;
        }
        w.parts.depth = w.depth;
        try w.parts.add(w.file.?, a, batch.columns, rows, hashes);
    }

    /// The rows are beyond the budget (design D1): writes them all to the
    /// partitions and frees them, unless every row is of one partition.
    fn freeze(w: *Window) Error!void {
        if (w.spill_columns == null) w.spill_columns = w.chooseColumns() orelse {
            w.unsplittable = true;
            return;
        };
        var arena = std.heap.ArenaAllocator.init(w.gpa);
        defer arena.deinit();
        // Chunks hold rows 0..n-1 in order of `refs`.
        const lens = try w.gpa.alloc(u32, w.chunks.items.len);
        defer w.gpa.free(lens);
        @memset(lens, 0);
        for (w.refs.items) |r| lens[r.chunk] += 1;
        var first: ?usize = null;
        var spread = false;
        check: for (w.chunks.items, lens) |chunk, len| {
            _ = arena.reset(.retain_capacity);
            const batch: Batch = .{ .len = len, .columns = chunk };
            const hashes = try arena.allocator().alloc(u64, len);
            try w.hashRows(arena.allocator(), &batch, hashes);
            for (hashes) |h| {
                const p = spill.partitionOf(h, w.depth);
                if (first == null) first = p else if (first.? != p) {
                    spread = true;
                    break :check;
                }
            }
        }
        if (!spread) {
            w.unsplittable = true;
            return;
        }
        for (w.chunks.items, lens) |chunk, len| {
            _ = arena.reset(.retain_capacity);
            const batch: Batch = .{ .len = len, .columns = chunk };
            try w.spillRows(arena.allocator(), &batch);
        }
        w.storage.deinit();
        w.storage = .init(w.gpa);
        w.chunks.clearAndFree(w.gpa);
        w.refs.clearAndFree(w.gpa);
        w.frozen = true;
        if (builtin.is_test) test_freezes += 1;
    }

    /// Computes the spilled rows partition by partition (design D2, D3).
    fn drain(w: *Window, downstream: Sink) Error!void {
        const gpa = w.gpa;
        const calls = w.window.calls;
        const cols = w.spill_columns.?;
        const width: u32 = @intCast(w.input_types.len);
        var plans = std.heap.ArenaAllocator.init(gpa);
        defer plans.deinit();
        const pa = plans.allocator();
        // The calls the spill columns serve, and the others.
        var served: std.ArrayList(bound.WindowCall) = .empty;
        var rest: std.ArrayList(bound.WindowCall) = .empty;
        // Per call: its result column in the last stage's output.
        const place = try pa.alloc(u32, calls.len);
        for (calls) |c| {
            if (covers(cols, c.partition)) try served.append(pa, c) else try rest.append(pa, c);
        }
        var si: u32 = 0;
        var ri: u32 = 0;
        for (calls, place) |c, *p| {
            if (covers(cols, c.partition)) {
                p.* = width + si;
                si += 1;
            } else {
                p.* = width + @as(u32, @intCast(served.items.len)) + ri;
                ri += 1;
            }
        }
        const first_plan = try pa.create(bound.Window);
        first_plan.* = .{ .inputs = w.window.inputs, .calls = served.items };

        var watch: Watch = .{ .downstream = downstream };
        var next: ?Window = null;
        defer if (next) |*n| n.deinit();
        var permute: Permute = undefined;
        var into = watch.sink();
        if (rest.items.len > 0) {
            // The second stage: its inputs are the first stage's columns.
            const inputs = try pa.alloc(*const bound.Expr, width + served.items.len);
            @memcpy(inputs[0..width], w.window.inputs);
            for (inputs[width..], served.items, width..) |*e, c, i| {
                const x = try pa.create(bound.Expr);
                x.* = .{ .type = c.type, .span = c.span, .kind = .{ .column = @intCast(i) } };
                e.* = x;
            }
            const next_plan = try pa.create(bound.Window);
            next_plan.* = .{ .inputs = inputs, .calls = rest.items };
            next = try Window.init(gpa, next_plan, w.text, w.d, w.subqueries, w.tz);
            next.?.spilling = w.spilling;
            next.?.workers = w.workers;
            const map = try pa.alloc(u32, width + calls.len);
            for (map[0..width], 0..) |*m, i| m.* = @intCast(i);
            @memcpy(map[width..], place);
            permute = .{ .downstream = watch.sink(), .map = map, .columns = try pa.alloc(Vector, map.len) };
            into = next.?.sink();
        }

        var chunk_arena = std.heap.ArenaAllocator.init(gpa);
        defer chunk_arena.deinit();
        for (&w.parts.lists) |*list| {
            defer list.clearAndFree(gpa);
            if (watch.stopped or list.items.len == 0) continue;
            var sub = try Window.init(gpa, first_plan, w.text, w.d, w.subqueries, w.tz);
            defer sub.deinit();
            sub.spilling = w.spilling;
            sub.workers = w.workers;
            sub.budget = w.budget;
            sub.depth = w.depth + 1;
            sub.file = w.file;
            sub.spill_columns = cols;
            for (list.items) |c| {
                _ = chunk_arena.reset(.retain_capacity);
                const batch = try w.file.?.read(chunk_arena.allocator(), c, w.input_types);
                _ = try sub.sink().send(&batch);
            }
            try sub.finish(into);
        }
        if (next) |*n| if (!watch.stopped) try n.finish(permute.sink());
    }

    fn column(w: *const Window, r: Ref, c: u32) *const Vector {
        return &w.chunks.items[r.chunk][c];
    }

    /// The value of input column `c` at sorted position `pos`.
    fn valueAt(w: *const Window, pos: u32, c: u32) Value {
        const r = w.refs.items[pos];
        return w.column(r, c).get(r.row);
    }

    /// Computes every call and pushes the rows downstream (design D5 of
    /// zig-window-functions, D5 of parallel-sort-and-window): per
    /// specification, sorts row positions, cuts them into ranges of whole
    /// partitions and computes each range as a task, on several threads
    /// with `workers`; then emits the rows in the last specification's
    /// order.
    pub fn finish(w: *Window, downstream: Sink) Error!void {
        if (w.frozen) return w.drain(downstream);
        const n: u32 = @intCast(w.refs.items.len);
        if (n == 0) return;
        const gpa = w.gpa;
        const calls = w.window.calls;
        const offsets = try w.evalOffsets();

        // Per call: its specification and its place among that one's calls.
        const call_spec = try gpa.alloc(u32, calls.len);
        defer gpa.free(call_spec);
        const call_slot = try gpa.alloc(u32, calls.len);
        defer gpa.free(call_slot);
        var specs: std.ArrayList(SpecResult) = .empty;
        defer {
            for (specs.items) |*sr| sr.deinit(gpa);
            specs.deinit(gpa);
        }
        const done = try gpa.alloc(bool, calls.len);
        defer gpa.free(done);
        @memset(done, false);
        for (calls, 0..) |*first, i| {
            if (done[i]) continue;
            var list: std.ArrayList(u32) = .empty;
            errdefer list.deinit(gpa);
            for (calls[i..], i..) |*other, j| {
                if (!done[j] and sameSpec(first, other)) {
                    done[j] = true;
                    call_spec[j] = @intCast(specs.items.len);
                    call_slot[j] = @intCast(list.items.len);
                    try list.append(gpa, @intCast(j));
                }
            }
            try specs.ensureUnusedCapacity(gpa, 1);
            specs.appendAssumeCapacity(.{ .calls = try list.toOwnedSlice(gpa) });
        }

        for (specs.items, 0..) |*sr, si| {
            const first = &calls[sr.calls[0]];
            const positions = try gpa.alloc(u32, n);
            sr.positions = positions;
            for (positions, 0..) |*p, k| p.* = @intCast(k);
            const ctx: SortContext = .{ .w = w, .partition = first.partition, .order = first.order };
            if (w.workers) |wk| {
                if (wk.sort(gpa, u32, positions, ctx, SortContext.lessThan)) w.clearRefusal();
            } else std.sort.pdq(u32, positions, ctx, SortContext.lessThan);
            try w.computeRanges(sr, positions, offsets);
            if (si + 1 < specs.items.len) {
                // Only the last specification's order is needed as such.
                const inverse = try gpa.alloc(u32, n);
                for (positions, 0..) |pos, k| inverse[pos] = @intCast(k);
                sr.inverse = inverse;
                gpa.free(positions);
                sr.positions = null;
            }
        }
        try w.emit(downstream, specs.items, call_spec, call_slot);
    }

    /// A refused buffer of the parallel sort is no failure: clears it.
    fn clearRefusal(w: *Window) void {
        if (w.spilling) |sp| _ = sp.spill.gauge.refused(sp.spill.gauge.ctx);
    }

    /// Cuts the sorted `positions` into ranges of whole partitions and
    /// computes `sr`'s calls over each (design D5 of
    /// parallel-sort-and-window); the first failure, by call and then by
    /// range, is the statement's.
    fn computeRanges(w: *Window, sr: *SpecResult, positions: []const u32, offsets: []const Offsets) Error!void {
        const gpa = w.gpa;
        const calls = w.window.calls;
        const first = &calls[sr.calls[0]];
        const n: u32 = @intCast(positions.len);
        var starts: std.ArrayList(u32) = .empty;
        defer starts.deinit(gpa);
        var start: u32 = 0;
        while (start < n) {
            try starts.append(gpa, start);
            if (first.partition.len == 0 or n - start <= range_rows) break;
            var next = start + range_rows;
            while (next < n and w.samePartition(first.partition, positions[next - 1], positions[next])) next += 1;
            start = next;
        }
        try starts.append(gpa, n);
        if (builtin.is_test and starts.items.len > 2) test_ranges += 1;
        const ranges = try gpa.alloc(Range, starts.items.len - 1);
        sr.ranges = ranges;
        for (ranges, 0..) |*r, i| r.* = .{ .start = starts.items[i], .end = starts.items[i + 1], .d = .{ .arena = undefined } };
        var made: usize = 0;
        errdefer {
            for (ranges[0..made]) |*r| r.deinit();
            sr.ranges = &.{};
            gpa.free(ranges);
        }
        for (ranges) |*r| {
            r.view = w.*;
            r.view.storage = .init(gpa);
            r.view.batch_arena = .init(gpa);
            r.diag_arena = .init(gpa);
            r.d = .{ .arena = r.diag_arena.allocator() };
            made += 1;
        }
        for (ranges) |*r| r.view.d = &r.d;
        const job: RangeJob = .{ .w = w, .sr = sr, .positions = positions, .offsets = offsets };
        // Extension code may not be safe for threads.
        const serial = for (sr.calls) |ci| {
            const c = &calls[ci];
            if (c.function == .aggregate and c.function.aggregate.function == .external) break true;
        } else false;
        if (w.workers != null and !serial and ranges.len > 1) {
            try w.workers.?.forEach(ranges.len, &job, RangeJob.run);
        } else for (0..ranges.len) |i| try RangeJob.run(&job, i);
        var worst: ?*Range = null;
        for (ranges) |*r| {
            const slot = r.failed orelse continue;
            if (worst == null or slot < worst.?.failed.?) worst = r;
        }
        if (worst) |r| {
            if (r.err == error.OutOfMemory) return error.OutOfMemory;
            w.d.category = r.d.category;
            w.d.message = try w.d.arena.dupe(u8, r.d.message);
            w.d.hint = if (r.d.hint) |h| try w.d.arena.dupe(u8, h) else null;
            return error.Sql;
        }
    }

    /// Whether the rows at arrival positions `a` and `b` are of one
    /// partition by `cols`.
    fn samePartition(w: *const Window, cols: []const u32, a: u32, b: u32) bool {
        const ra = w.refs.items[a];
        const rb = w.refs.items[b];
        for (cols) |c| {
            if (!hash.equalAt(w.column(ra, c), ra.row, w.column(rb, c), rb.row)) return false;
        }
        return true;
    }

    /// Computes range `r`'s calls in its view (a task).
    fn computeRange(w: *const Window, r: *Range, sr: *const SpecResult, positions: []const u32, offsets: []const Offsets) Error!void {
        const v = &r.view;
        const gpa = w.gpa;
        const calls = w.window.calls;
        const local = positions[r.start..r.end];
        const group_of = try gpa.alloc(u32, local.len);
        defer gpa.free(group_of);
        var parts: std.ArrayList(u32) = .empty;
        defer parts.deinit(gpa);
        var peers: std.ArrayList(u32) = .empty;
        defer peers.deinit(gpa);
        const first = &calls[sr.calls[0]];
        try v.boundaries(local, first, &parts, &peers, group_of);
        const spec: Spec = .{ .positions = local, .parts = parts.items, .peers = peers.items, .group_of = group_of };
        r.results = try v.storage.allocator().alloc(Vector, sr.calls.len);
        for (r.results, sr.calls) |*res, ci| res.* = try Vector.init(v.storage.allocator(), calls[ci].type, @intCast(local.len));
        for (sr.calls, 0..) |ci, slot| {
            r.failed = @intCast(slot);
            try v.compute(ci, &r.results[slot], &spec, offsets[ci]);
        }
        r.failed = null;
    }

    /// Every frame offset's value (design D5): evaluated once, before any
    /// call is computed; NULL, negative and NaN offsets are errors.
    fn evalOffsets(w: *Window) Error![]Offsets {
        const calls = w.window.calls;
        const out = try w.storage.allocator().alloc(Offsets, calls.len);
        _ = w.batch_arena.reset(.retain_capacity);
        const ec: eval_mod.Context = .{ .arena = w.batch_arena.allocator(), .d = w.d, .text = w.text, .subqueries = w.subqueries, .tz = w.tz };
        for (calls, out) |*c, *o| {
            o.* = .{};
            if (!c.function.usesFrame()) continue;
            o.start = try w.offsetValue(&ec, c.frame.start.offset, "starting");
            o.end = try w.offsetValue(&ec, c.frame.end.offset, "ending");
        }
        return out;
    }

    fn offsetValue(w: *Window, ec: *const eval_mod.Context, e: ?*const bound.Expr, which: []const u8) Error!Offset {
        const expr = e orelse return .none;
        const one: Batch = .{ .len = 1, .columns = &.{} };
        const v = (try eval_mod.eval(ec, expr, &one, .{ .count = 1 })).get(0);
        const text = expr.span.text(w.text);
        switch (v) {
            .null => return w.d.fail(.execution, "frame {s} offset must not be NULL: {s}", .{ which, text }),
            .int => |i| {
                if (i < 0) return w.negative(which, text);
                return .{ .count = @intCast(i) };
            },
            .decimal => |x| {
                if (x < 0) return w.negative(which, text);
                return .{ .int = x };
            },
            .double => |f| {
                if (std.math.isNan(f)) return w.d.fail(.execution, "frame {s} offset must not be NaN: {s}", .{ which, text });
                if (f < 0) return w.negative(which, text);
                return .{ .float = f };
            },
            .interval => |i| {
                if (types.interval.normalized(i) < 0) return w.negative(which, text);
                return .{ .interval = i };
            },
            else => return w.d.fail(.internal, "frame offset {s} has an unexpected type", .{text}),
        }
    }

    fn negative(w: *Window, which: []const u8, text: []const u8) Error {
        return w.d.fail(.execution, "frame {s} offset must not be negative: {s}", .{ which, text });
    }

    /// Partition and peer group starts in sorted order, each list ending
    /// with `n`; every partition start is also a peer group start. Fills
    /// `group_of` with each sorted index's peer group.
    fn boundaries(w: *const Window, positions: []const u32, spec: *const bound.WindowCall, parts: *std.ArrayList(u32), peers: *std.ArrayList(u32), group_of: []u32) Error!void {
        parts.clearRetainingCapacity();
        peers.clearRetainingCapacity();
        const refs = w.refs.items;
        for (positions, 0..) |pos, k| {
            if (k == 0) {
                try parts.append(w.gpa, 0);
                try peers.append(w.gpa, 0);
                group_of[0] = 0;
                continue;
            }
            const prev = refs[positions[k - 1]];
            const cur = refs[pos];
            const new_part = for (spec.partition) |c| {
                if (!hash.equalAt(w.column(prev, c), prev.row, w.column(cur, c), cur.row)) break true;
            } else false;
            if (new_part) {
                try parts.append(w.gpa, @intCast(k));
                try peers.append(w.gpa, @intCast(k));
            } else if (w.orderKeys(spec.order, prev, cur) != .eq) {
                try peers.append(w.gpa, @intCast(k));
            }
            group_of[k] = @intCast(peers.items.len - 1);
        }
        try parts.append(w.gpa, @intCast(positions.len));
        try peers.append(w.gpa, @intCast(positions.len));
    }

    fn orderKeys(w: *const Window, keys: []const bound.SortKey, x: Ref, y: Ref) std.math.Order {
        for (keys) |k| {
            const a = w.column(x, k.column);
            const b = w.column(y, k.column);
            const av = a.isValid(x.row);
            const bv = b.isValid(y.row);
            if (!av or !bv) {
                if (av == bv) continue;
                // One NULL: it goes first only with NULLS FIRST.
                return if (!av == k.nulls_first) .lt else .gt;
            }
            var ord = sort.orderAt(a, x.row, b, y.row);
            if (k.descending) ord = ord.invert();
            if (ord != .eq) return ord;
        }
        return .eq;
    }

    const SortContext = struct {
        w: *const Window,
        partition: []const u32,
        order: []const bound.SortKey,

        fn lessThan(ctx: SortContext, x: u32, y: u32) bool {
            const w = ctx.w;
            const rx = w.refs.items[x];
            const ry = w.refs.items[y];
            // Partitions in any fixed order: ascending, NULLs last.
            for (ctx.partition) |c| {
                const ord = w.orderKeys(&.{.{ .column = c, .descending = false, .nulls_first = false }}, rx, ry);
                if (ord != .eq) return ord == .lt;
            }
            return switch (w.orderKeys(ctx.order, rx, ry)) {
                .lt => true,
                .gt => false,
                // Peers in arrival order (design D1 of
                // parallel-sort-and-window).
                .eq => x < y,
            };
        }
    };

    /// Fills `out` for every row of `spec`, at its sorted index.
    fn compute(w: *Window, ci: u32, out: *Vector, spec: *const Spec, offsets: Offsets) Error!void {
        const call = &w.window.calls[ci];
        const positions = spec.positions;
        const parts = spec.parts;
        const peers = spec.peers;
        switch (call.function) {
            .row_number => for (0..parts.len - 1) |pi| {
                const ps = parts[pi];
                for (ps..parts[pi + 1]) |k| setInt(out, @intCast(k), @intCast(k - ps + 1));
            },
            .rank, .dense_rank => {
                var pi: usize = 0;
                var dense: i64 = 0;
                for (0..peers.len - 1) |gi| {
                    const gs = peers[gi];
                    if (gs == parts[pi]) {
                        dense = 0;
                        pi += 1;
                    }
                    dense += 1;
                    const ps = parts[pi - 1];
                    const v: i64 = if (call.function == .rank) @as(i64, gs) - ps + 1 else dense;
                    for (gs..peers[gi + 1]) |k| setInt(out, @intCast(k), v);
                }
            },
            .lag, .lead => if (call.ignore_nulls) try w.offsetsIgnoringNulls(call, out, spec) else try w.lagLead(call, out, spec),
            .ntile => try w.ntile(call, out, spec),
            .percent_rank, .cume_dist => w.distribution(call, out, spec),
            .first_value, .last_value, .nth_value, .aggregate => {
                const start = try w.gpa.alloc(u32, positions.len);
                defer w.gpa.free(start);
                const end = try w.gpa.alloc(u32, positions.len);
                defer w.gpa.free(end);
                try w.frameBounds(call, spec, offsets, start, end);
                const frames: Frames = .{ .start = start, .end = end, .exclude = call.frame.exclude, .spec = spec };
                if (call.function == .aggregate) {
                    try w.aggregates(call, out, spec, &frames);
                } else {
                    try w.values(call, out, spec, &frames);
                }
            },
        }
    }

    fn lagLead(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec) Error!void {
        const refs = w.refs.items;
        const positions = spec.positions;
        const parts = spec.parts;
        const x_col = call.args[0].kind.column;
        const offset_col = call.args[1].kind.column;
        const default_col: ?u32 = if (call.args.len > 2) call.args[2].kind.column else null;
        for (0..parts.len - 1) |pi| {
            const ps: i64 = parts[pi];
            const pe: i64 = parts[pi + 1];
            for (@intCast(ps)..@intCast(pe)) |k| {
                const pos = positions[k];
                const r = refs[pos];
                const offset_value = w.column(r, offset_col).get(r.row);
                if (offset_value == .null) continue;
                const offset = offset_value.int;
                const here: i64 = @intCast(k);
                const target = (if (call.function == .lag) std.math.sub(i64, here, offset) else std.math.add(i64, here, offset)) catch null;
                if (target) |t| if (t >= ps and t < pe) {
                    const tr = refs[positions[@intCast(t)]];
                    try copySlot(w.storage.allocator(), out, @intCast(k), w.column(tr, x_col), tr.row);
                    continue;
                };
                if (default_col) |dc| try copySlot(w.storage.allocator(), out, @intCast(k), w.column(r, dc), r.row);
            }
        }
    }

    /// The non-NULL rows of argument column `c` (design D8): `nn[k]` is the
    /// number of them before sorted index `k` (`n + 1` entries), `list`
    /// their sorted indexes.
    const NonNull = struct { nn: []u32, list: []u32 };

    fn nonNull(w: *Window, spec: *const Spec, c: u32) Error!NonNull {
        const n = spec.positions.len;
        const nn = try w.gpa.alloc(u32, n + 1);
        errdefer w.gpa.free(nn);
        var count: u32 = 0;
        for (spec.positions, 0..) |pos, k| {
            nn[k] = count;
            const r = w.refs.items[pos];
            if (w.column(r, c).isValid(r.row)) count += 1;
        }
        nn[n] = count;
        const list = try w.gpa.alloc(u32, count);
        var j: u32 = 0;
        for (0..n) |k| {
            if (nn[k + 1] > nn[k]) {
                list[j] = @intCast(k);
                j += 1;
            }
        }
        return .{ .nn = nn, .list = list };
    }

    fn freeNonNull(w: *Window, x: NonNull) void {
        w.gpa.free(x.nn);
        w.gpa.free(x.list);
    }

    /// `lag`/`lead` with `IGNORE NULLS` (design D8): `offset` counts only
    /// rows whose value is not NULL; offset 0 is the current row.
    fn offsetsIgnoringNulls(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec) Error!void {
        const refs = w.refs.items;
        const positions = spec.positions;
        const parts = spec.parts;
        const x_col = call.args[0].kind.column;
        const offset_col = call.args[1].kind.column;
        const default_col: ?u32 = if (call.args.len > 2) call.args[2].kind.column else null;
        const nn = try w.nonNull(spec, x_col);
        defer w.freeNonNull(nn);
        for (0..parts.len - 1) |pi| {
            const ps = parts[pi];
            const pe = parts[pi + 1];
            for (ps..pe) |k| {
                const pos = positions[k];
                const r = refs[pos];
                const offset_value = w.column(r, offset_col).get(r.row);
                if (offset_value == .null) continue;
                const offset: i128 = offset_value.int;
                if (offset == 0) {
                    try copySlot(w.storage.allocator(), out, @intCast(k), w.column(r, x_col), r.row);
                    continue;
                }
                const back = (offset > 0) == (call.function == .lag);
                const distance: i128 = @intCast(@abs(offset));
                const index: i128 = if (back) @as(i128, nn.nn[k]) - distance else @as(i128, nn.nn[k + 1]) + distance - 1;
                if (index >= nn.nn[ps] and index < nn.nn[pe]) {
                    const tr = refs[positions[nn.list[@intCast(index)]]];
                    try copySlot(w.storage.allocator(), out, @intCast(k), w.column(tr, x_col), tr.row);
                    continue;
                }
                if (default_col) |dc| try copySlot(w.storage.allocator(), out, @intCast(k), w.column(r, dc), r.row);
            }
        }
    }

    /// `ntile(n)` (design D8): `n` per row; the first `s % n` buckets get
    /// one row more.
    fn ntile(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec) Error!void {
        const n_col = call.args[0].kind.column;
        const parts = spec.parts;
        for (0..parts.len - 1) |pi| {
            const ps = parts[pi];
            const s: u64 = parts[pi + 1] - ps;
            for (ps..parts[pi + 1]) |k| {
                const pos = spec.positions[k];
                const v = w.valueAt(pos, n_col);
                if (v == .null) continue;
                if (v.int < 1) return w.d.fail(.execution, "argument of ntile must be greater than zero, not {d}", .{v.int});
                const buckets: u64 = @min(@as(u64, @intCast(v.int)), s);
                const q = s / buckets;
                const r = s % buckets;
                const p: u64 = k - ps;
                const bucket = if (p < r * (q + 1)) p / (q + 1) + 1 else r + (p - r * (q + 1)) / q + 1;
                setInt(out, @intCast(k), @intCast(bucket));
            }
        }
    }

    /// `percent_rank()` and `cume_dist()`.
    fn distribution(w: *const Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec) void {
        _ = w;
        const parts = spec.parts;
        for (0..parts.len - 1) |pi| {
            const ps = parts[pi];
            const s: f64 = @floatFromInt(parts[pi + 1] - ps);
            for (ps..parts[pi + 1]) |k| {
                const g = spec.group_of[k];
                const v: f64 = if (call.function == .percent_rank)
                    (if (s == 1) 0.0 else @as(f64, @floatFromInt(spec.peers[g] - ps)) / (s - 1))
                else
                    @as(f64, @floatFromInt(spec.peers[g + 1] - ps)) / s;
                out.data.f64[k] = v;
                out.setValid(@intCast(k), true);
            }
        }
    }

    /// The frame bounds of every row (design D4).
    fn frameBounds(w: *Window, call: *const bound.WindowCall, spec: *const Spec, offsets: Offsets, start: []u32, end: []u32) Error!void {
        const f = call.frame;
        if (f.units == .range and (offsets.start != .none or offsets.end != .none)) {
            const keys = try w.rangeKeys(call, spec);
            defer {
                w.gpa.free(keys.valid);
                w.gpa.free(keys.ints);
                w.gpa.free(keys.floats);
            }
            computeBounds(spec, f, offsets, &keys, start, end);
        } else computeBounds(spec, f, offsets, null, start, end);
    }

    /// The order key of a `RANGE` frame with an offset, per sorted index,
    /// in the frame's `range_type`.
    fn rangeKeys(w: *Window, call: *const bound.WindowCall, spec: *const Spec) Error!RangeKeys {
        const key = call.order[0];
        const n = spec.positions.len;
        const valid = try w.gpa.alloc(bool, n);
        errdefer w.gpa.free(valid);
        const rt = call.frame.range_type;
        switch (rt.family()) {
            .datetime, .time, .interval => {
                const ints = try w.gpa.alloc(i128, n);
                errdefer w.gpa.free(ints);
                for (spec.positions, 0..) |pos, k| {
                    const v = w.valueAt(pos, key.column);
                    valid[k] = v != .null;
                    ints[k] = switch (v) {
                        .null => 0,
                        .int => |i| if (rt == .date) @as(i128, i) * types.datetime.day_us else i,
                        .interval => |i| types.interval.normalized(i),
                        else => return w.d.fail(.internal, "a RANGE key of type {f}", .{w.input_types[key.column]}),
                    };
                }
                const kind: RangeKeys.Kind = switch (rt.family()) {
                    .datetime => .datetime,
                    .time => .time,
                    else => .interval,
                };
                return .{ .valid = valid, .ints = ints, .descending = key.descending, .kind = kind, .zone = if (rt == .timestamptz) w.tz.zone else null };
            },
            else => {},
        }
        const key_scale: u8 = switch (w.input_types[key.column]) {
            .decimal => |dt| dt.scale,
            else => 0,
        };
        if (rt == .double) {
            const floats = try w.gpa.alloc(f64, n);
            errdefer w.gpa.free(floats);
            for (spec.positions, 0..) |pos, k| {
                const v = w.valueAt(pos, key.column);
                valid[k] = v != .null;
                floats[k] = switch (v) {
                    .null => 0,
                    .int => |i| @floatFromInt(i),
                    .decimal => |x| @as(f64, @floatFromInt(x)) / std.math.pow(f64, 10, @floatFromInt(key_scale)),
                    .double => |x| x,
                    else => return w.d.fail(.internal, "a RANGE key of type {f}", .{w.input_types[key.column]}),
                };
            }
            return .{ .valid = valid, .floats = floats, .descending = key.descending };
        }
        const scale = rt.decimal.scale;
        const ints = try w.gpa.alloc(i128, n);
        errdefer w.gpa.free(ints);
        for (spec.positions, 0..) |pos, k| {
            const v = w.valueAt(pos, key.column);
            valid[k] = v != .null;
            const raw: i128 = switch (v) {
                .null => 0,
                .int => |i| i,
                .decimal => |x| x,
                else => return w.d.fail(.internal, "a RANGE key of type {f}", .{w.input_types[key.column]}),
            };
            ints[k] = types.decimal.rescale(raw, key_scale, scale, types.sql_type.max_decimal_precision) catch
                return w.d.fail(.execution, "the RANGE key {s} does not fit {f}", .{ call.span.text(w.text), rt });
        }
        return .{ .valid = valid, .ints = ints, .descending = key.descending };
    }

    /// `first_value`, `last_value` and `nth_value` over the frame pieces
    /// (design D8).
    fn values(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec, frames: *const Frames) Error!void {
        const x_col = call.args[0].kind.column;
        var nn: ?NonNull = null;
        defer if (nn) |x| w.freeNonNull(x);
        if (call.ignore_nulls) nn = try w.nonNull(spec, x_col);
        var buf: [3]Piece = undefined;
        for (spec.positions, 0..) |pos, kk| {
            const k: u32 = @intCast(kk);
            const ps = frames.pieces(k, &buf);
            const target: ?u32 = switch (call.function) {
                .first_value => for (ps) |p| {
                    if (nn) |x| {
                        if (x.nn[p.b] > x.nn[p.a]) break x.list[x.nn[p.a]];
                    } else break p.a;
                } else null,
                .last_value => blk: {
                    var i = ps.len;
                    while (i > 0) {
                        i -= 1;
                        const p = ps[i];
                        if (nn) |x| {
                            if (x.nn[p.b] > x.nn[p.a]) break :blk x.list[x.nn[p.b] - 1];
                        } else break :blk p.b - 1;
                    }
                    break :blk null;
                },
                else => blk: {
                    const v = w.valueAt(pos, call.args[1].kind.column);
                    if (v == .null) break :blk null;
                    if (v.int < 1) return w.d.fail(.execution, "argument of nth_value must be greater than zero, not {d}", .{v.int});
                    var remaining: u64 = @intCast(v.int);
                    for (ps) |p| {
                        const count: u64 = if (nn) |x| x.nn[p.b] - x.nn[p.a] else p.b - p.a;
                        if (remaining <= count) {
                            const r: u32 = @intCast(remaining - 1);
                            break :blk if (nn) |x| x.list[x.nn[p.a] + r] else p.a + r;
                        }
                        remaining -= count;
                    }
                    break :blk null;
                },
            };
            const t = target orelse continue;
            const tr = w.refs.items[spec.positions[t]];
            try copySlot(w.storage.allocator(), out, k, w.column(tr, x_col), tr.row);
        }
    }

    /// An aggregate over the frames (design D6), on one of four paths.
    fn aggregates(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec, frames: *const Frames) Error!void {
        const f = call.frame;
        const agg = &call.function.aggregate;
        if (f.exclude == .no_others) {
            const all_peers = call.order.len == 0 and f.units != .rows;
            if ((f.start.kind == .unbounded_preceding and f.end.kind == .unbounded_following) or all_peers) {
                return w.wholePartitions(call, out, spec);
            }
            if (f.start.kind == .unbounded_preceding) return w.growing(call, out, spec, frames);
        }
        // `string_agg`, `array_agg` and `min`/`max` of lists need each
        // frame's rows in order, which only the per-row path keeps (design
        // D2 of ordered-aggregates, D8 of list-values).
        const ordered = agg.function == .string_agg or agg.function == .array_agg or
            ((agg.function == .min or agg.function == .max) and agg.args.len > 0 and agg.args[0].type.isNested());
        if (agg.distinct or ordered or (builtin.is_test and test_force_recompute)) return w.sliding(call, out, spec, frames, null);
        var tree = try Tree.build(w, call, spec);
        defer tree.deinit();
        return w.sliding(call, out, spec, frames, &tree);
    }

    fn aggregateStates(w: *Window, call: *const bound.WindowCall) Error!aggregate.States {
        return aggregate.States.init(w.gpa, (&call.function.aggregate)[0..1], w.text, w.d);
    }

    /// Path 1: every row, then one result per partition.
    fn wholePartitions(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec) Error!void {
        const positions = spec.positions;
        const parts = spec.parts;
        const partitions: u32 = @intCast(parts.len - 1);
        var states = try w.aggregateStates(call);
        defer states.deinit();
        _ = w.batch_arena.reset(.retain_capacity);
        try states.grow(w.batch_arena.allocator(), partitions);
        const storage = w.storage.allocator();
        var pi: u32 = 0;
        var start: usize = 0;
        while (start < positions.len) {
            _ = w.batch_arena.reset(.retain_capacity);
            const ba = w.batch_arena.allocator();
            const end = @min(positions.len, start + vector.batch_size);
            const ids = try ba.alloc(u32, end - start);
            for (ids, start..) |*id, k| {
                while (k >= parts[pi + 1]) pi += 1;
                id.* = pi;
            }
            try states.update(ba, 0, try w.gatherArgs(ba, call, positions[start..end]), ids);
            start = end;
        }
        var first: u32 = 0;
        while (first < partitions) {
            _ = w.batch_arena.reset(.retain_capacity);
            const ba = w.batch_arena.allocator();
            const len = @min(vector.batch_size, partitions - first);
            const values_out = try states.finalize(ba, 0, first, len);
            for (0..len) |i| {
                const v = values_out.get(@intCast(i));
                const p = first + @as(u32, @intCast(i));
                for (parts[p]..parts[p + 1]) |k| try out.set(storage, @intCast(k), v);
            }
            first += len;
        }
    }

    /// Path 2: the frame starts at the partition's first row and its end
    /// never moves back. Rows are added to the partition's state as the
    /// end moves; the result is read once per distinct end, never
    /// resetting the state (so `finalize` must leave it unchanged).
    fn growing(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec, frames: *const Frames) Error!void {
        const positions = spec.positions;
        const parts = spec.parts;
        var states = try w.aggregateStates(call);
        defer states.deinit();
        _ = w.batch_arena.reset(.retain_capacity);
        try states.grow(w.batch_arena.allocator(), @intCast(parts.len - 1));
        const storage = w.storage.allocator();
        var used: usize = 0;
        for (0..parts.len - 1) |pi_usize| {
            const pi: u32 = @intCast(pi_usize);
            const ps = parts[pi];
            var upto: u32 = ps;
            var value: ?Value = null;
            for (ps..parts[pi + 1]) |k| {
                const fe = @max(frames.end[k], ps);
                if (fe > upto) {
                    // Reset now and then: each step allocates a little. The
                    // value is read again below, so none is kept across it.
                    if (used >= vector.batch_size) {
                        _ = w.batch_arena.reset(.retain_capacity);
                        used = 0;
                    }
                    used += fe - upto + 1;
                    const ba = w.batch_arena.allocator();
                    var start = upto;
                    while (start < fe) {
                        const end = @min(fe, start + vector.batch_size);
                        const ids = try ba.alloc(u32, end - start);
                        @memset(ids, pi);
                        try states.update(ba, 0, try w.gatherArgs(ba, call, positions[start..end]), ids);
                        start = end;
                    }
                    upto = fe;
                    value = null;
                }
                if (value == null) {
                    used += 1;
                    value = (try states.finalize(w.batch_arena.allocator(), 0, pi, 1)).get(0);
                }
                try out.set(storage, @intCast(k), value.?);
            }
        }
    }

    /// Paths 3 and 4: per output batch, one fresh state per row, fed the
    /// frame's rows and (with a tree) its whole nodes, then finalized.
    /// Without a tree (`DISTINCT`), every row of every frame is fed.
    fn sliding(w: *Window, call: *const bound.WindowCall, out: *Vector, spec: *const Spec, frames: *const Frames, tree: ?*const Tree) Error!void {
        const positions = spec.positions;
        const storage = w.storage.allocator();
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        var feed: Feed = .{ .w = w, .call = call, .spec = spec, .scratch = &scratch, .tree = tree };
        defer {
            feed.rows.deinit(w.gpa);
            feed.nodes.deinit(w.gpa);
        }
        var kb: usize = 0;
        while (kb < positions.len) {
            const ke = @min(positions.len, kb + vector.batch_size);
            const len: u32 = @intCast(ke - kb);
            _ = w.batch_arena.reset(.retain_capacity);
            const ba = w.batch_arena.allocator();
            var states = try w.aggregateStates(call);
            defer states.deinit();
            try states.grow(ba, len);
            feed.states = &states;
            feed.rows.clearRetainingCapacity();
            feed.nodes.clearRetainingCapacity();
            var buf: [3]Piece = undefined;
            for (kb..ke) |kk| {
                const k: u32 = @intCast(kk);
                const g: u32 = @intCast(kk - kb);
                for (frames.pieces(k, &buf)) |p| {
                    if (tree) |t| try t.decompose(&feed, p, g) else {
                        for (p.a..p.b) |r| try feed.row(@intCast(r), g);
                    }
                }
            }
            try feed.flush();
            const values_out = try states.finalize(ba, 0, 0, len);
            for (0..len) |i| try out.set(storage, @intCast(kb + i), values_out.get(@intCast(i)));
            kb = ke;
        }
    }

    /// The call's arguments at the rows `positions`, dense.
    fn gatherArgs(w: *const Window, ba: std.mem.Allocator, call: *const bound.WindowCall, positions: []const u32) Error![]Vector {
        const args = try ba.alloc(Vector, call.args.len);
        const m: u32 = @intCast(positions.len);
        for (args, call.args) |*v, e| {
            const c = e.kind.column;
            v.* = try Vector.init(ba, e.type, m);
            for (positions, 0..) |pos, i| {
                const r = w.refs.items[pos];
                try copySlot(ba, v, @intCast(i), w.column(r, c), r.row);
            }
        }
        return args;
    }

    /// Pushes the rows in the last specification's order: the input
    /// columns, then the results, each found through its row's sorted
    /// index in its specification and the range holding it.
    fn emit(w: *Window, downstream: Sink, specs: []const SpecResult, call_spec: []const u32, call_slot: []const u32) Error!void {
        const width = w.input_types.len;
        const calls = w.window.calls;
        const last = specs.len - 1;
        const positions = specs[last].positions.?;
        var start: usize = 0;
        while (start < positions.len) {
            _ = w.batch_arena.reset(.retain_capacity);
            const ba = w.batch_arena.allocator();
            const slice = positions[start..@min(positions.len, start + vector.batch_size)];
            const len: u32 = @intCast(slice.len);
            const columns = try ba.alloc(Vector, width + calls.len);
            for (columns[0..width], w.input_types, 0..) |*col, t, c| {
                col.* = try Vector.init(ba, t, len);
                for (slice, 0..) |pos, i| {
                    const r = w.refs.items[pos];
                    try copySlot(ba, col, @intCast(i), w.column(r, @intCast(c)), r.row);
                }
            }
            for (columns[width..], calls, call_spec, call_slot) |*col, c, si, slot| {
                col.* = try Vector.init(ba, c.type, len);
                const sr = &specs[si];
                for (slice, 0..) |pos, i| {
                    const k: u32 = if (si == last) @intCast(start + i) else sr.inverse.?[pos];
                    const r = sr.rangeOf(k);
                    try copySlot(ba, col, @intCast(i), &r.results[slot], k - r.start);
                }
            }
            const batch: Batch = .{ .len = len, .columns = columns };
            if (try downstream.send(&batch) == .stop) return;
            start += slice.len;
        }
    }
};

/// Rows per range of whole partitions (design D5 of
/// parallel-sort-and-window): a range ends at the first partition start
/// at least this many rows after its own start, so the ranges depend on
/// the rows only.
const range_rows: u32 = 32_768;

/// One range of a specification's sorted rows, computed in a view of the
/// window: a shallow copy sharing its rows, with its own storage (which
/// holds the results), batch arena and diagnostic.
const Range = struct {
    start: u32,
    end: u32,
    view: Window = undefined,
    diag_arena: std.heap.ArenaAllocator = undefined,
    d: Diagnostic,
    /// Per call of the specification: its results at sorted indexes
    /// `start..end`, from 0.
    results: []Vector = &.{},
    /// The call (its place in the specification) that failed, and how.
    failed: ?u32 = null,
    err: Error = error.Sql,

    fn deinit(r: *Range) void {
        r.view.storage.deinit();
        r.view.batch_arena.deinit();
        r.diag_arena.deinit();
    }
};

/// What a specification computed (design D5 of parallel-sort-and-window).
const SpecResult = struct {
    /// Its calls (indexes into the window's calls).
    calls: []const u32,
    /// Sorted arrival positions; kept for the last specification only.
    positions: ?[]u32 = null,
    /// Per arrival position its sorted index; for the others.
    inverse: ?[]u32 = null,
    ranges: []Range = &.{},

    fn deinit(sr: *SpecResult, gpa: std.mem.Allocator) void {
        for (sr.ranges) |*r| r.deinit();
        gpa.free(sr.ranges);
        if (sr.positions) |p| gpa.free(p);
        if (sr.inverse) |i| gpa.free(i);
        gpa.free(sr.calls);
    }

    /// The range holding sorted index `k`.
    fn rangeOf(sr: *const SpecResult, k: u32) *const Range {
        var lo: usize = 0;
        var hi: usize = sr.ranges.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (sr.ranges[mid].start <= k) lo = mid else hi = mid;
        }
        return &sr.ranges[lo];
    }
};

/// The ranges of one specification as tasks.
const RangeJob = struct {
    w: *const Window,
    sr: *SpecResult,
    positions: []const u32,
    offsets: []const Offsets,

    fn run(j: *const RangeJob, i: usize) error{OutOfMemory}!void {
        const r = &j.sr.ranges[i];
        j.w.computeRange(r, j.sr, j.positions, j.offsets) catch |err| {
            if (r.failed == null) r.failed = 0;
            r.err = err;
        };
    }
};

/// Whether every column of `cols` is one of `of`: partitions by `of` lie
/// within partitions by `cols` (design D3 of window-spills).
fn covers(cols: []const u32, of: []const u32) bool {
    if (cols.len == 0) return false;
    for (cols) |c| {
        if (std.mem.indexOfScalar(u32, of, c) == null) return false;
    }
    return true;
}

/// Passes batches on and remembers a `stop`.
const Watch = struct {
    downstream: Sink,
    stopped: bool = false,

    fn sink(x: *Watch) Sink {
        return .{ .ctx = x, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const x: *Watch = @ptrCast(@alignCast(ctx));
        const flow = try x.downstream.send(batch);
        if (flow == .stop) x.stopped = true;
        return flow;
    }
};

/// Passes batches on with their columns in the order `map` names
/// (design D3 of window-spills).
const Permute = struct {
    downstream: Sink,
    map: []const u32,
    columns: []Vector,

    fn sink(x: *Permute) Sink {
        return .{ .ctx = x, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const x: *Permute = @ptrCast(@alignCast(ctx));
        for (x.columns, x.map) |*c, m| c.* = batch.columns[m];
        const out: Batch = .{ .len = batch.len, .columns = x.columns };
        return x.downstream.send(&out);
    }
};

/// What one output batch of a sliding aggregate feeds into its result
/// states: rows (sorted indexes) and tree nodes, each with the result
/// group, buffered and sent in calls of at most `batch_size`.
const Feed = struct {
    w: *Window,
    call: *const bound.WindowCall,
    spec: *const Spec,
    scratch: *std.heap.ArenaAllocator,
    tree: ?*const Tree,
    states: *aggregate.States = undefined,
    rows: std.ArrayList([2]u32) = .empty,
    nodes: std.ArrayList([2]u32) = .empty,

    fn row(f: *Feed, k: u32, g: u32) Error!void {
        if (f.rows.items.len == vector.batch_size) try f.flushRows();
        try f.rows.append(f.w.gpa, .{ k, g });
    }

    fn node(f: *Feed, id: u32, g: u32) Error!void {
        if (f.nodes.items.len == vector.batch_size) try f.flushNodes();
        try f.nodes.append(f.w.gpa, .{ id, g });
    }

    fn flush(f: *Feed) Error!void {
        try f.flushRows();
        try f.flushNodes();
    }

    fn flushRows(f: *Feed) Error!void {
        const m = f.rows.items.len;
        if (m == 0) return;
        defer {
            f.rows.clearRetainingCapacity();
            _ = f.scratch.reset(.retain_capacity);
        }
        const a = f.scratch.allocator();
        const positions = try a.alloc(u32, m);
        const ids = try a.alloc(u32, m);
        for (f.rows.items, positions, ids) |rg, *p, *id| {
            p.* = f.spec.positions[rg[0]];
            id.* = rg[1];
        }
        try f.states.update(a, 0, try f.w.gatherArgs(a, f.call, positions), ids);
    }

    fn flushNodes(f: *Feed) Error!void {
        const m = f.nodes.items.len;
        if (m == 0) return;
        defer {
            f.nodes.clearRetainingCapacity();
            _ = f.scratch.reset(.retain_capacity);
        }
        const a = f.scratch.allocator();
        const src = try a.alloc(u32, m);
        const dst = try a.alloc(u32, m);
        for (f.nodes.items, src, dst) |ng, *s, *d| {
            s.* = ng[0];
            d.* = ng[1];
        }
        try f.states.combine(a, 0, &f.tree.?.states, src, dst);
    }
};

/// A segment tree over the sorted rows of a specification (design D6):
/// level 0 is the rows, level `j + 1` has one state per `fanout` entries of
/// level `j`. All levels live in one `States`, level by level.
const Tree = struct {
    const fanout = 16;
    const max_levels = 9;

    states: aggregate.States,
    /// Levels 1..: the first group id and the number of nodes.
    levels: [max_levels]struct { base: u32, len: u32 } = undefined,
    level_count: u32 = 0,

    fn build(w: *Window, call: *const bound.WindowCall, spec: *const Spec) Error!Tree {
        const n: u32 = @intCast(spec.positions.len);
        var t: Tree = .{ .states = try w.aggregateStates(call) };
        errdefer t.states.deinit();
        var total: u32 = 0;
        var len = n;
        while (len > 1) {
            len = (len + fanout - 1) / fanout;
            t.levels[t.level_count] = .{ .base = total, .len = len };
            t.level_count += 1;
            total += len;
        }
        _ = w.batch_arena.reset(.retain_capacity);
        try t.states.grow(w.batch_arena.allocator(), total);
        if (t.level_count == 0) return t;
        // Level 1 from the rows.
        var start: u32 = 0;
        while (start < n) {
            _ = w.batch_arena.reset(.retain_capacity);
            const ba = w.batch_arena.allocator();
            const end = @min(n, start + vector.batch_size);
            const ids = try ba.alloc(u32, end - start);
            for (ids, start..) |*id, k| id.* = @intCast(k / fanout);
            try t.states.update(ba, 0, try w.gatherArgs(ba, call, spec.positions[start..end]), ids);
            start = end;
        }
        // Each further level from the one below.
        for (1..t.level_count) |j| {
            const below = t.levels[j - 1];
            const here = t.levels[j];
            var i: u32 = 0;
            while (i < below.len) {
                _ = w.batch_arena.reset(.retain_capacity);
                const ba = w.batch_arena.allocator();
                const end = @min(below.len, i + vector.batch_size);
                const src = try ba.alloc(u32, end - i);
                const dst = try ba.alloc(u32, end - i);
                for (src, dst, i..) |*s, *d, x| {
                    s.* = below.base + @as(u32, @intCast(x));
                    d.* = here.base + @as(u32, @intCast(x / fanout));
                }
                try t.states.combine(ba, 0, &t.states, src, dst);
                i = end;
            }
        }
        return t;
    }

    fn deinit(t: *Tree) void {
        t.states.deinit();
    }

    /// Feeds the rows of `p` into group `g`: ragged ends as rows (level 0)
    /// or nodes, whole nodes from the highest level that has them.
    fn decompose(t: *const Tree, f: *Feed, p: Piece, g: u32) Error!void {
        var l = p.a;
        var r = p.b;
        // Level 0: rows.
        while (l < r and l % fanout != 0) : (l += 1) try f.row(l, g);
        while (l < r and r % fanout != 0) {
            r -= 1;
            try f.row(r, g);
        }
        l /= fanout;
        r /= fanout;
        var j: usize = 0;
        while (l < r) : (j += 1) {
            const level = t.levels[j];
            if (j + 1 == t.level_count) {
                // The top level: every node.
                while (l < r) : (l += 1) try f.node(level.base + l, g);
                break;
            }
            while (l < r and l % fanout != 0) : (l += 1) try f.node(level.base + l, g);
            while (l < r and r % fanout != 0) {
                r -= 1;
                try f.node(level.base + r, g);
            }
            l /= fanout;
            r /= fanout;
        }
    }
};

/// The frame `[start, end)` of every sorted index (design D4); `keys` for
/// a `RANGE` frame with an offset.
fn computeBounds(spec: *const Spec, f: bound.Frame, offsets: Offsets, keys: ?*const RangeKeys, start: []u32, end: []u32) void {
    const parts = spec.parts;
    for (0..parts.len - 1) |pi| {
        const ps = parts[pi];
        const pe = parts[pi + 1];
        for (ps..pe) |kk| {
            const k: u32 = @intCast(kk);
            start[k] = simpleBound(spec, f.units, f.start.kind, offsets.start, true, k, ps, pe);
            end[k] = simpleBound(spec, f.units, f.end.kind, offsets.end, false, k, ps, pe);
        }
        if (keys) |rk| {
            if (offsets.start != .none) rangeBounds(spec, rk, f.start.kind, offsets.start, true, ps, pe, start);
            if (offsets.end != .none) rangeBounds(spec, rk, f.end.kind, offsets.end, false, ps, pe, end);
        }
    }
}

/// A bound of row `k` in partition `[ps, pe)` that needs no `RANGE`
/// offset (one with an offset is filled in by `rangeBounds`).
fn simpleBound(spec: *const Spec, units: ast.FrameUnits, kind: ast.BoundKind, offset: Offset, is_start: bool, k: u32, ps: u32, pe: u32) u32 {
    const g = spec.group_of[k];
    switch (kind) {
        .unbounded_preceding => return ps,
        .unbounded_following => return pe,
        .current_row => return switch (units) {
            .rows => if (is_start) k else k + 1,
            else => if (is_start) spec.peers[g] else spec.peers[g + 1],
        },
        .preceding, .following => {},
    }
    const n: u64 = switch (offset) {
        .count => |c| c,
        else => return 0, // RANGE: filled in later
    };
    const preceding = kind == .preceding;
    switch (units) {
        .rows => {
            if (preceding) {
                // Start: row k - n; end: after it.
                const before: u64 = k - ps;
                if (is_start) return if (n > before) ps else @intCast(k - n);
                return if (n > before) ps else @intCast(k + 1 - n);
            }
            const after: u64 = pe - k - 1;
            if (is_start) return if (n > after) pe else @intCast(k + n);
            return if (n > after) pe else @intCast(k + n + 1);
        },
        .groups => {
            const first = spec.group_of[ps];
            const last = spec.group_of[pe - 1];
            if (preceding) {
                const before: u64 = g - first;
                if (is_start) return if (n > before) ps else spec.peers[g - @as(u32, @intCast(n))];
                return if (n > before) ps else spec.peers[g - @as(u32, @intCast(n)) + 1];
            }
            const after: u64 = last - g;
            if (n > after) return pe;
            const target = g + @as(u32, @intCast(n));
            return if (is_start) spec.peers[target] else spec.peers[target + 1];
        },
        .range => return 0,
    }
}

/// Where a `RANGE` bound's target lies: a value, or before or after every
/// key of the partition (in window order).
const Target = union(enum) { int: i128, float: f64, before_all, after_all };

/// The `RANGE` bounds with an offset of partition `[ps, pe)` (design D4):
/// a start is the first row whose key is not before the target, an end
/// the first row whose key is after it, in window order. Targets grow
/// with the rows, so one pointer per bound moves forward only. NULL keys
/// (one peer group at an end of the partition) have their group as the
/// bound and are never within an offset of a non-NULL key.
fn rangeBounds(spec: *const Spec, keys: *const RangeKeys, kind: ast.BoundKind, offset: Offset, is_start: bool, ps: u32, pe: u32, out: []u32) void {
    // The non-NULL keys: [ns, ne).
    var ns = ps;
    while (ns < pe and !keys.valid[ns]) ns += 1;
    var ne = pe;
    while (ne > ns and !keys.valid[ne - 1]) ne -= 1;
    // Toward smaller values: PRECEDING in ascending order, FOLLOWING in
    // descending order.
    const subtract = (kind == .preceding) != keys.descending;
    var p = ns;
    for (ps..pe) |kk| {
        const k: u32 = @intCast(kk);
        if (!keys.valid[k]) {
            const g = spec.group_of[k];
            out[k] = if (is_start) spec.peers[g] else spec.peers[g + 1];
            continue;
        }
        const target = rangeTarget(keys, k, offset, subtract, is_start);
        switch (target) {
            .before_all => {
                out[k] = ns;
                continue;
            },
            .after_all => {
                out[k] = ne;
                continue;
            },
            else => {},
        }
        while (p < ne) : (p += 1) {
            const ord = windowOrder(keys, p, target);
            if (if (is_start) ord != .lt else ord == .gt) break;
        }
        out[k] = p;
    }
}

/// `key[k] - offset` or `key[k] + offset`. A sum beyond `i128` lies before
/// or after every key; so does a NaN sum of non-NaN values (infinity minus
/// infinity), which PostgreSQL counts as within range of every row.
fn rangeTarget(keys: *const RangeKeys, k: u32, offset: Offset, subtract: bool, is_start: bool) Target {
    // In window order: toward smaller values is "before" in ascending
    // order, "after" in descending order.
    const smaller: Target = if (keys.descending) .after_all else .before_all;
    const larger: Target = if (keys.descending) .before_all else .after_all;
    switch (offset) {
        .int => |n| {
            const x = keys.ints[k];
            const r, const carry = if (subtract) @subWithOverflow(x, n) else @addWithOverflow(x, n);
            if (carry != 0) return if (subtract) smaller else larger;
            return .{ .int = r };
        },
        .float => |n| {
            const x = keys.floats[k];
            const r = if (subtract) x - n else x + n;
            if (std.math.isNan(r) and !std.math.isNan(x)) return if (is_start) .before_all else .after_all;
            return .{ .float = r };
        },
        .interval => |i| {
            const x = keys.ints[k];
            switch (keys.kind) {
                // By the calendar; beyond the years 1 to 9999, every row in
                // that direction.
                .datetime => {
                    const step = if (subtract) types.interval.negate(i) catch return smaller else i;
                    const r = if (keys.zone) |zone| blk: {
                        var cursor: types.timezone.Cursor = .{ .zone = zone };
                        break :blk types.timezone.addInterval(&cursor, @intCast(x), step);
                    } else types.datetime.addInterval(@intCast(x), step);
                    return .{ .int = r catch return if (subtract) smaller else larger };
                },
                // Without wrapping around midnight; intervals by length.
                .time, .interval, .numeric => {
                    const n = types.interval.normalized(i);
                    return .{ .int = if (subtract) x - n else x + n };
                },
            }
        },
        else => return .before_all,
    }
}

/// How key `p` compares to `target` in window order.
fn windowOrder(keys: *const RangeKeys, p: u32, target: Target) std.math.Order {
    const ord: std.math.Order = switch (target) {
        .int => |t| std.math.order(keys.ints[p], t),
        .float => |t| eval_mod.orderDouble(keys.floats[p], t),
        // Handled by the caller.
        .before_all => .gt,
        .after_all => .lt,
    };
    return if (keys.descending) ord.invert() else ord;
}

/// Whether two calls share a specification: the same partition columns
/// and order keys.
fn sameSpec(x: *const bound.WindowCall, y: *const bound.WindowCall) bool {
    if (!std.mem.eql(u32, x.partition, y.partition) or x.order.len != y.order.len) return false;
    for (x.order, y.order) |a, b| {
        if (a.column != b.column or a.descending != b.descending or a.nulls_first != b.nulls_first) return false;
    }
    return true;
}

fn setInt(out: *Vector, row: u32, v: i64) void {
    out.data.i64[row] = v;
    out.setValid(row, true);
}

/// Copies the value at row `j` of `src` to row `i` of `dst` (same
/// physical type); string views keep pointing into `src`'s storage. A
/// list's elements are copied into `a`, `dst`'s allocator (chunks and
/// outputs have children of their own).
fn copySlot(a: std.mem.Allocator, dst: *Vector, i: u32, src: *const Vector, j: u32) error{OutOfMemory}!void {
    const valid = src.isValid(j);
    dst.setValid(i, valid);
    if (!valid) return;
    const s = if (src.constant) 0 else j;
    switch (src.data) {
        .none => {},
        .list, .@"struct" => try dst.set(a, i, src.get(j)),
        inline else => |d, tag| @field(dst.data, @tagName(tag))[i] = d[s],
    }
}

// Tests

const testing = std.testing;

/// Two partitions over sorted indexes 0..7: keys 1, 2, 2, 4 and 5, 5, NULL
/// (NULLs last); peer groups {0}, {1, 2}, {3}, {4, 5}, {6}.
const test_spec: Spec = .{
    .positions = &.{ 0, 1, 2, 3, 4, 5, 6 },
    .parts = &.{ 0, 4, 7 },
    .peers = &.{ 0, 1, 3, 4, 6, 7 },
    .group_of = &.{ 0, 1, 1, 2, 3, 3, 4 },
};

fn expectBounds(f: bound.Frame, offsets: Offsets, keys: ?*const RangeKeys, start: []const u32, end: []const u32) !void {
    var s: [7]u32 = undefined;
    var e: [7]u32 = undefined;
    computeBounds(&test_spec, f, offsets, keys, &s, &e);
    try testing.expectEqualSlices(u32, start, &s);
    try testing.expectEqualSlices(u32, end, &e);
}

fn frame(units: ast.FrameUnits, start: ast.BoundKind, end: ast.BoundKind) bound.Frame {
    return .{ .units = units, .start = .{ .kind = start }, .end = .{ .kind = end } };
}

test "frame bounds: ROWS, clipped to the partition" {
    try expectBounds(frame(.rows, .preceding, .following), .{ .start = .{ .count = 1 }, .end = .{ .count = 1 } }, null, &.{ 0, 0, 1, 2, 4, 4, 5 }, &.{ 2, 3, 4, 4, 6, 7, 7 });
    try expectBounds(frame(.rows, .unbounded_preceding, .current_row), .{}, null, &.{ 0, 0, 0, 0, 4, 4, 4 }, &.{ 1, 2, 3, 4, 5, 6, 7 });
    // Both bounds after the row; beyond the partition is empty.
    try expectBounds(frame(.rows, .following, .following), .{ .start = .{ .count = 2 }, .end = .{ .count = 3 } }, null, &.{ 2, 3, 4, 4, 6, 7, 7 }, &.{ 4, 4, 4, 4, 7, 7, 7 });
    // Huge offsets saturate.
    const huge: u64 = std.math.maxInt(u64);
    try expectBounds(frame(.rows, .preceding, .preceding), .{ .start = .{ .count = huge }, .end = .{ .count = 1 } }, null, &.{ 0, 0, 0, 0, 4, 4, 4 }, &.{ 0, 1, 2, 3, 4, 5, 6 });
    try expectBounds(frame(.rows, .current_row, .following), .{ .end = .{ .count = huge } }, null, &.{ 0, 1, 2, 3, 4, 5, 6 }, &.{ 4, 4, 4, 4, 7, 7, 7 });
}

test "frame bounds: GROUPS and CURRENT ROW count peer groups" {
    try expectBounds(frame(.groups, .preceding, .current_row), .{ .start = .{ .count = 1 } }, null, &.{ 0, 0, 0, 1, 4, 4, 4 }, &.{ 1, 3, 3, 4, 6, 6, 7 });
    try expectBounds(frame(.groups, .following, .unbounded_following), .{ .start = .{ .count = 1 } }, null, &.{ 1, 3, 3, 4, 6, 6, 7 }, &.{ 4, 4, 4, 4, 7, 7, 7 });
    try expectBounds(frame(.groups, .preceding, .preceding), .{ .start = .{ .count = 5 }, .end = .{ .count = 1 } }, null, &.{ 0, 0, 0, 0, 4, 4, 4 }, &.{ 0, 1, 1, 3, 4, 4, 6 });
    try expectBounds(frame(.range, .current_row, .current_row), .{}, null, &.{ 0, 1, 1, 3, 4, 4, 6 }, &.{ 1, 3, 3, 4, 6, 6, 7 });
}

test "frame bounds: RANGE offsets, NULL keys, overflow, descending, doubles" {
    const valid = [_]bool{ true, true, true, true, true, true, false };
    const ints = [_]i128{ 1, 2, 2, 4, 5, 5, 0 };
    const asc: RangeKeys = .{ .valid = &valid, .ints = &ints, .descending = false };
    try expectBounds(frame(.range, .preceding, .following), .{ .start = .{ .int = 1 }, .end = .{ .int = 1 } }, &asc, &.{ 0, 0, 0, 3, 4, 4, 6 }, &.{ 3, 3, 3, 4, 6, 6, 7 });
    // An offset beyond i128 includes every non-NULL key in its direction.
    const max = std.math.maxInt(i128);
    try expectBounds(frame(.range, .preceding, .following), .{ .start = .{ .int = max }, .end = .{ .int = max } }, &asc, &.{ 0, 0, 0, 0, 4, 4, 6 }, &.{ 4, 4, 4, 4, 6, 6, 7 });
    try expectBounds(frame(.range, .unbounded_preceding, .preceding), .{ .end = .{ .int = 1 } }, &asc, &.{ 0, 0, 0, 0, 4, 4, 4 }, &.{ 0, 1, 1, 3, 4, 4, 7 });

    // Descending: 4, 2, 2, 1 | 5, 5, NULL; FOLLOWING looks at smaller keys.
    const desc_ints = [_]i128{ 4, 2, 2, 1, 5, 5, 0 };
    const desc: RangeKeys = .{ .valid = &valid, .ints = &desc_ints, .descending = true };
    try expectBounds(frame(.range, .current_row, .following), .{ .end = .{ .int = 2 } }, &desc, &.{ 0, 1, 1, 3, 4, 4, 6 }, &.{ 3, 4, 4, 4, 6, 6, 7 });
    try expectBounds(frame(.range, .preceding, .current_row), .{ .start = .{ .int = 2 } }, &desc, &.{ 0, 0, 0, 1, 4, 4, 6 }, &.{ 1, 3, 3, 4, 6, 6, 7 });

    // Doubles: NaN sorts after every number and is its own group; infinity
    // minus infinity reaches every row.
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const floats = [_]f64{ 1.5, 2.0, 2.0, inf, nan, nan, 0 };
    const spec_f: Spec = .{ .positions = test_spec.positions, .parts = &.{ 0, 7 }, .peers = &.{ 0, 1, 3, 4, 6, 7 }, .group_of = test_spec.group_of };
    const fk: RangeKeys = .{ .valid = &valid, .floats = &floats, .descending = false };
    var s: [7]u32 = undefined;
    var e: [7]u32 = undefined;
    computeBounds(&spec_f, frame(.range, .preceding, .current_row), .{ .start = .{ .float = 1 } }, &fk, &s, &e);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, 3, 4, 4, 6 }, &s);
    computeBounds(&spec_f, frame(.range, .preceding, .following), .{ .start = .{ .float = inf }, .end = .{ .float = 0 } }, &fk, &s, &e);
    // inf - inf: every non-NULL row; NaN rows only see NaN rows.
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0, 4, 4, 6 }, &s);
    try testing.expectEqualSlices(u32, &.{ 1, 3, 3, 4, 6, 6, 7 }, &e);
}

test "frame pieces: the exclusions" {
    var buf: [3]Piece = undefined;
    // Row 1 (peers 1, 2) in the frame 0..4.
    try testing.expectEqualSlices(Piece, &.{.{ .a = 0, .b = 4 }}, framePieces(0, 4, 1, .no_others, &test_spec, &buf));
    try testing.expectEqualSlices(Piece, &.{ .{ .a = 0, .b = 1 }, .{ .a = 2, .b = 4 } }, framePieces(0, 4, 1, .current_row, &test_spec, &buf));
    try testing.expectEqualSlices(Piece, &.{ .{ .a = 0, .b = 1 }, .{ .a = 3, .b = 4 } }, framePieces(0, 4, 1, .group, &test_spec, &buf));
    try testing.expectEqualSlices(Piece, &.{ .{ .a = 0, .b = 1 }, .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 } }, framePieces(0, 4, 1, .ties, &test_spec, &buf));
    // The current row outside its frame stays out with TIES.
    try testing.expectEqualSlices(Piece, &.{.{ .a = 3, .b = 4 }}, framePieces(3, 4, 1, .ties, &test_spec, &buf));
    // Empty frames and fully excluded ones.
    try testing.expectEqual(0, framePieces(2, 2, 1, .no_others, &test_spec, &buf).len);
    try testing.expectEqual(0, framePieces(1, 3, 2, .group, &test_spec, &buf).len);
    try testing.expectEqual(0, framePieces(2, 3, 2, .current_row, &test_spec, &buf).len);
}
