//! The join operator (design D5 of zig-joins): a hash join on the
//! condition's key pairs, or a nested-loop join when there are none, for
//! every join kind.
//!
//! The right input is the build side, a pipeline breaker: `buildSink`
//! copies its rows (strings included) into chunks the join owns and, with
//! keys, enters rows whose keys are all non-NULL into a `GroupTable` over
//! the key values; `heads` (per distinct key) and `next` (per build row)
//! chain the rows of one key. Rows with a NULL key never match; they are
//! kept only for right and full joins, which emit them unmatched.
//!
//! The left input is the probe side: `probeSink` looks up each row (or,
//! without keys, pairs it with every build row), collects candidate pairs
//! in buffers of `batch_size`, gathers them into pair batches (left
//! columns, then right columns), keeps the pairs for which the residual is
//! true, adds the merged `USING` columns and pushes them on. Left and full
//! joins then push the batch's probe rows that matched nothing, with NULL
//! right columns; `finish` pushes the build rows that matched nothing for
//! right and full joins, with NULL left columns.
//!
//! Memory: build chunks, the table, `heads`, `next` and `matched` come from
//! the allocator given to `init` (the session's accounting allocator) and
//! are freed by `deinit`, also after errors. Pair batches live in an arena
//! reset per flush.
//!
//! Spilling (design D1–D5 of join-spills), when `spilling` is set (joins
//! with keys, not LATERAL, without a kept build side): once the build side
//! holds more than its budget, the join freezes: it writes every build row
//! it holds to one of `spill.fanout` build partitions by the hash of its
//! keys, frees the build side, and writes every later build row there too;
//! every probe row then goes to the probe partition of the same number.
//! `finish` joins each pair of partitions through a fresh `Join` one level
//! deeper (which may freeze again), so equal keys always meet. If every
//! row held at freezing lands in one partition (one key), the join does
//! not freeze and keeps building in memory.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const hash = @import("hash.zig");
const sort = @import("sort.zig");
const aggregate = @import("aggregate.zig");
const spill = @import("spill.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Rows = vector.Rows;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

const none = std.math.maxInt(u32);

/// Tests: how often a join froze.
pub var test_freezes: usize = 0;

/// A stored build row: chunk and row within it.
const Ref = struct { chunk: u32, row: u32 };

/// The build side's rows and key table. A join owns its build, or uses
/// one the statement's runner keeps across runs (`bound.Join.keep_build`,
/// design D8 of zig-correlated-subqueries): its right input is then
/// uncorrelated, so the rows are the same for every run.
pub const Build = struct {
    gpa: std.mem.Allocator,
    key_types: []SqlType,
    storage: std.heap.ArenaAllocator,
    chunks: std.ArrayList([]Vector) = .empty,
    /// Per build row id: where it is stored.
    refs: std.ArrayList(Ref) = .empty,
    table: hash.GroupTable,
    /// Per key id: its first build row (`none` for none).
    heads: std.ArrayList(u32) = .empty,
    /// Per key id: its last build row, so chains keep the build order
    /// (a LATERAL `unnest` returns its elements in order).
    tails: std.ArrayList(u32) = .empty,
    /// Per build row: the next build row with the same key.
    next: std.ArrayList(u32) = .empty,
    /// The right input has been run into it completely.
    filled: bool = false,

    pub fn init(gpa: std.mem.Allocator, plan: *const bound.Join) error{OutOfMemory}!Build {
        const key_types = try gpa.alloc(SqlType, plan.right_keys.len);
        for (key_types, plan.right_keys) |*t, k| t.* = k.type;
        return .{ .gpa = gpa, .key_types = key_types, .storage = .init(gpa), .table = .init(gpa, key_types) };
    }

    pub fn deinit(b: *Build) void {
        b.storage.deinit();
        b.chunks.deinit(b.gpa);
        b.refs.deinit(b.gpa);
        b.table.deinit();
        b.heads.deinit(b.gpa);
        b.tails.deinit(b.gpa);
        b.next.deinit(b.gpa);
        b.gpa.free(b.key_types);
    }

    /// What it holds (design D2 of join-spills).
    pub fn bytesHeld(b: *const Build) usize {
        return b.storage.queryCapacity() +
            b.chunks.capacity * @sizeOf([]Vector) +
            b.refs.capacity * @sizeOf(Ref) +
            (b.heads.capacity + b.tails.capacity + b.next.capacity) * @sizeOf(u32) +
            b.table.bytesAllocated();
    }

    /// Empties it and frees its memory (a frozen join, design D3 of
    /// join-spills).
    fn release(b: *Build) void {
        b.storage.deinit();
        b.storage = .init(b.gpa);
        b.chunks.clearAndFree(b.gpa);
        b.refs.clearAndFree(b.gpa);
        b.table.deinit();
        b.table = .init(b.gpa, b.key_types);
        b.heads.clearAndFree(b.gpa);
        b.tails.clearAndFree(b.gpa);
        b.next.clearAndFree(b.gpa);
    }

    /// Empties it for another run (LATERAL joins, design D7).
    pub fn reset(b: *Build) void {
        _ = b.storage.reset(.retain_capacity);
        b.chunks.clearRetainingCapacity();
        b.refs.clearRetainingCapacity();
        b.table.deinit();
        b.table = .init(b.gpa, b.key_types);
        b.heads.clearRetainingCapacity();
        b.tails.clearRetainingCapacity();
        b.next.clearRetainingCapacity();
        b.filled = false;
    }
};

pub const Join = struct {
    gpa: std.mem.Allocator,
    plan: *const bound.Join,
    text: []const u8,
    d: *Diagnostic,
    subqueries: ?eval_mod.Subqueries,
    /// The statement's zone; set by the pipeline.
    tz: types.timezone.Context = .{},
    downstream: Sink,
    left_types: []SqlType,
    right_types: []SqlType,
    /// The build side: `owned`, or one the runner keeps.
    b: *Build,
    owned: ?*Build,
    /// Right and full joins: per build row, whether a pair with it matched.
    matched: []bool = &.{},
    /// Per pushed batch: key values.
    batch_arena: std.heap.ArenaAllocator,
    /// Per flush: pair batches and their results.
    flush_arena: std.heap.ArenaAllocator,
    /// Candidate pairs: probe row and build row id.
    probe_rows: []u16 = &.{},
    build_rows: []u32 = &.{},
    pairs: u32 = 0,
    /// Left and full joins: per row of the probe batch, whether it matched.
    probe_matched: []bool = &.{},
    /// Downstream said stop.
    stopped: bool = false,
    /// Null: never spills (design D1 of join-spills).
    spilling: ?spill.Spilling = null,
    /// The bytes the build side may hold; taken at its first push.
    budget: ?usize = null,
    /// The level of partitioning of the spilled rows.
    depth: u32 = 0,
    /// Build side written out: every row goes to the partitions.
    frozen: bool = false,
    /// The rows held at a freeze were all of one partition: never freezes.
    unsplittable: bool = false,
    /// Owned by the top-level join, shared with the deeper ones.
    file: ?*spill.SpillFile = null,
    owns_file: bool = false,
    build_parts: spill.Partitions = .{ .depth = 0 },
    probe_parts: spill.Partitions = .{ .depth = 0 },

    /// `kept` is the runner's build side for a join with `keep_build`.
    pub fn init(gpa: std.mem.Allocator, plan: *const bound.Join, text: []const u8, d: *Diagnostic, subqueries: ?eval_mod.Subqueries, downstream: Sink, kept: ?*Build) Error!Join {
        const left_types = try columnTypes(gpa, plan.left.columns);
        errdefer gpa.free(left_types);
        const right_types = try columnTypes(gpa, plan.right.columns);
        errdefer gpa.free(right_types);
        var owned: ?*Build = null;
        if (kept == null) {
            const b = try gpa.create(Build);
            errdefer gpa.destroy(b);
            b.* = try Build.init(gpa, plan);
            owned = b;
        }
        return .{
            .gpa = gpa,
            .plan = plan,
            .text = text,
            .d = d,
            .subqueries = subqueries,
            .downstream = downstream,
            .left_types = left_types,
            .right_types = right_types,
            .b = kept orelse owned.?,
            .owned = owned,
            .batch_arena = .init(gpa),
            .flush_arena = .init(gpa),
        };
    }

    fn columnTypes(gpa: std.mem.Allocator, columns: []const bound.Column) error{OutOfMemory}![]SqlType {
        const out = try gpa.alloc(SqlType, columns.len);
        for (out, columns) |*t, c| t.* = c.type;
        return out;
    }

    pub fn deinit(j: *Join) void {
        j.gpa.free(j.left_types);
        j.gpa.free(j.right_types);
        if (j.owned) |b| {
            b.deinit();
            j.gpa.destroy(b);
        }
        j.gpa.free(j.matched);
        j.batch_arena.deinit();
        j.flush_arena.deinit();
        j.gpa.free(j.probe_rows);
        j.gpa.free(j.build_rows);
        j.gpa.free(j.probe_matched);
        j.build_parts.deinit(j.gpa);
        j.probe_parts.deinit(j.gpa);
        if (j.owns_file) if (j.file) |f| {
            f.deinit();
            j.gpa.destroy(f);
        };
    }

    fn kind(j: *const Join) @TypeOf(j.plan.kind) {
        return j.plan.kind;
    }

    fn keepsBuildRows(j: *const Join) bool {
        return j.kind() == .right or j.kind() == .full;
    }

    fn keepsProbeRows(j: *const Join) bool {
        return j.kind() == .left or j.kind() == .full;
    }

    fn context(j: *Join, a: std.mem.Allocator) eval_mod.Context {
        return .{ .arena = a, .d = j.d, .text = j.text, .subqueries = j.subqueries, .tz = j.tz };
    }

    // Build ----------------------------------------------------------------

    pub fn buildSink(j: *Join) Sink {
        return .{ .ctx = j, .push = build };
    }

    fn build(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const j: *Join = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        if (j.spilling) |*sp| if (j.budget == null) {
            j.budget = sp.takeBudget();
        };
        _ = j.batch_arena.reset(.retain_capacity);
        const a = j.batch_arena.allocator();
        if (j.frozen) {
            try j.spillRows(&j.build_parts, a, batch, j.plan.right_keys, j.keepsBuildRows());
            return .more;
        }
        const ec = j.context(a);
        const stored = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        const b = j.b;
        if (j.plan.right_keys.len == 0) {
            for (stored, 0..) |*s, i| s.* = @intCast(i);
            n = batch.len;
            try b.next.appendNTimes(b.gpa, none, n);
        } else {
            const keys = try a.alloc(Vector, j.plan.right_keys.len);
            for (keys, j.plan.right_keys) |*k, e| k.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
            const new = try a.alloc(u16, batch.len);
            var new_count: usize = 0;
            const first: u32 = @intCast(b.refs.items.len);
            try b.next.ensureUnusedCapacity(b.gpa, batch.len);
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                if (anyNull(keys[j.plan.null_safe..], i)) {
                    // Never matches: kept only to be emitted unmatched.
                    if (!j.keepsBuildRows()) continue;
                    b.next.appendAssumeCapacity(none);
                } else {
                    const found = try b.table.findOrInsert(keys, i);
                    if (found.new) {
                        new[new_count] = @intCast(i);
                        new_count += 1;
                        try b.heads.append(b.gpa, none);
                        try b.tails.append(b.gpa, none);
                    }
                    const row = first + n;
                    b.next.appendAssumeCapacity(none);
                    if (b.heads.items[found.id] == none) {
                        b.heads.items[found.id] = row;
                    } else b.next.items[b.tails.items[found.id]] = row;
                    b.tails.items[found.id] = row;
                }
                stored[n] = @intCast(i);
                n += 1;
            }
            try b.table.commit(keys, new[0..new_count]);
        }
        if (n == 0) return .more;
        const chunk: u32 = @intCast(b.chunks.items.len);
        try b.chunks.ensureUnusedCapacity(b.gpa, 1);
        b.chunks.appendAssumeCapacity(try sort.copyRows(b.storage.allocator(), j.right_types, batch.columns, n, stored[0..n]));
        try b.refs.ensureUnusedCapacity(b.gpa, n);
        for (0..n) |r| b.refs.appendAssumeCapacity(.{ .chunk = chunk, .row = @intCast(r) });
        if (j.budget) |budget| if (!j.unsplittable and j.depth < spill.levels and b.bytesHeld() > budget) try j.freeze();
        return .more;
    }

    // Spilling -------------------------------------------------------------

    /// Writes the rows of `batch` to `parts` by the hash of `key_exprs`;
    /// rows with a NULL key only when `keep_null` (they never match).
    fn spillRows(j: *Join, parts: *spill.Partitions, a: std.mem.Allocator, batch: *const Batch, key_exprs: []const *const bound.Expr, keep_null: bool) Error!void {
        const ec = j.context(a);
        const keys = try a.alloc(Vector, key_exprs.len);
        for (keys, key_exprs) |*k, e| k.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
        const rows = try a.alloc(u16, batch.len);
        const hashes = try a.alloc(u64, batch.len);
        var n: usize = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            if (!keep_null and anyNull(keys[j.plan.null_safe..], i)) continue;
            rows[n] = @intCast(i);
            hashes[n] = hash.hashRow(keys, i);
            n += 1;
        }
        if (n == 0) return;
        if (j.file == null) {
            const f = try j.gpa.create(spill.SpillFile);
            f.* = .init(j.gpa, j.spilling.?);
            j.file = f;
            j.owns_file = true;
        }
        parts.depth = j.depth;
        try parts.add(j.file.?, a, batch.columns, rows[0..n], hashes[0..n]);
    }

    /// The build side is beyond its budget (design D3 of join-spills):
    /// writes every row it holds to the build partitions and frees it,
    /// unless every row is of one partition.
    fn freeze(j: *Join) Error!void {
        const b = j.b;
        var arena = std.heap.ArenaAllocator.init(j.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Chunks hold rows 0..n-1 in order of `refs`.
        const lens = try j.gpa.alloc(u32, b.chunks.items.len);
        defer j.gpa.free(lens);
        @memset(lens, 0);
        for (b.refs.items) |r| lens[r.chunk] += 1;
        // One key (almost surely): partitioning would not split it.
        var first: ?usize = null;
        var spread = false;
        check: for (b.chunks.items, lens) |chunk, len| {
            _ = arena.reset(.retain_capacity);
            const batch: Batch = .{ .len = len, .columns = chunk };
            const ec = j.context(a);
            const keys = try a.alloc(Vector, j.plan.right_keys.len);
            for (keys, j.plan.right_keys) |*k, e| k.* = try eval_mod.eval(&ec, e, &batch, .{ .count = len });
            for (0..len) |i| {
                const p = spill.partitionOf(hash.hashRow(keys, @intCast(i)), j.depth);
                if (first == null) first = p else if (first.? != p) {
                    spread = true;
                    break :check;
                }
            }
        }
        if (!spread) {
            j.unsplittable = true;
            return;
        }
        for (b.chunks.items, lens) |chunk, len| {
            _ = arena.reset(.retain_capacity);
            const batch: Batch = .{ .len = len, .columns = chunk };
            try j.spillRows(&j.build_parts, arena.allocator(), &batch, j.plan.right_keys, true);
        }
        b.release();
        j.frozen = true;
        if (builtin.is_test) test_freezes += 1;
    }

    /// Joins each pair of partitions through a join one level deeper
    /// (design D3 of join-spills).
    fn drain(j: *Join) Error!void {
        var chunk_arena = std.heap.ArenaAllocator.init(j.gpa);
        defer chunk_arena.deinit();
        for (&j.build_parts.lists, &j.probe_parts.lists) |*build_list, *probe_list| {
            defer {
                build_list.clearAndFree(j.gpa);
                probe_list.clearAndFree(j.gpa);
            }
            if (j.stopped) return;
            // Nothing can come out of the pair.
            if (build_list.items.len == 0 and !(j.keepsProbeRows() and probe_list.items.len > 0)) continue;
            if (probe_list.items.len == 0 and !j.keepsBuildRows()) continue;
            var sub = try Join.init(j.gpa, j.plan, j.text, j.d, j.subqueries, j.downstream, null);
            defer sub.deinit();
            sub.tz = j.tz;
            sub.spilling = j.spilling;
            sub.budget = j.budget;
            sub.depth = j.depth + 1;
            sub.file = j.file;
            for (build_list.items) |c| {
                _ = chunk_arena.reset(.retain_capacity);
                const batch = try j.file.?.read(chunk_arena.allocator(), c, j.right_types);
                _ = try sub.buildSink().send(&batch);
            }
            try sub.startProbe();
            if (sub.probeNeeded()) for (probe_list.items) |c| {
                _ = chunk_arena.reset(.retain_capacity);
                const batch = try j.file.?.read(chunk_arena.allocator(), c, j.left_types);
                if (try sub.probeSink().send(&batch) == .stop) break;
            };
            try sub.finish();
            if (sub.stopped) j.stopped = true;
        }
    }

    /// Whether the build side already holds the right input's rows (a
    /// kept build side from an earlier run).
    pub fn buildReady(j: *const Join) bool {
        return j.b.filled;
    }

    /// Called when the right input has been run into the build side.
    pub fn buildDone(j: *Join) void {
        j.b.filled = true;
    }

    /// Whether the probe side can produce rows: not when an inner, right or
    /// cross join's build side is empty.
    pub fn probeNeeded(j: *const Join) bool {
        return j.frozen or j.b.refs.items.len > 0 or j.keepsProbeRows();
    }

    /// Called once the build side has ended (for LATERAL joins, after
    /// every build).
    pub fn startProbe(j: *Join) Error!void {
        if (j.probe_rows.len == 0) {
            j.probe_rows = try j.gpa.alloc(u16, vector.batch_size);
            j.build_rows = try j.gpa.alloc(u32, vector.batch_size);
            j.probe_matched = try j.gpa.alloc(bool, vector.batch_size);
        }
        if (j.keepsBuildRows()) {
            j.gpa.free(j.matched);
            j.matched = &.{};
            j.matched = try j.gpa.alloc(bool, j.b.refs.items.len);
            @memset(j.matched, false);
        }
    }

    // Probe ----------------------------------------------------------------

    pub fn probeSink(j: *Join) Sink {
        return .{ .ctx = j, .push = probe };
    }

    fn probe(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const j: *Join = @ptrCast(@alignCast(ctx));
        if (j.stopped) return .stop;
        if (batch.len == 0) return .more;
        _ = j.batch_arena.reset(.retain_capacity);
        const a = j.batch_arena.allocator();
        if (j.frozen) {
            try j.spillRows(&j.probe_parts, a, batch, j.plan.left_keys, j.keepsProbeRows());
            return .more;
        }
        const ec = j.context(a);
        @memset(j.probe_matched[0..batch.len], false);
        j.pairs = 0;
        const b = j.b;
        const build_count: u32 = @intCast(b.refs.items.len);
        if (j.plan.left_keys.len > 0) {
            const keys = try a.alloc(Vector, j.plan.left_keys.len);
            for (keys, j.plan.left_keys) |*k, e| k.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                if (anyNull(keys[j.plan.null_safe..], i)) continue;
                const id = b.table.find(keys, i) orelse continue;
                var r = b.heads.items[id];
                while (r != none) : (r = b.next.items[r]) {
                    if (try j.addPair(batch, i, r) == .stop) return .stop;
                }
            }
        } else {
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                for (0..build_count) |r| {
                    if (try j.addPair(batch, i, @intCast(r)) == .stop) return .stop;
                }
            }
        }
        if (try j.flush(batch) == .stop) return .stop;
        if (j.keepsProbeRows()) {
            _ = j.flush_arena.reset(.retain_capacity);
            const fa = j.flush_arena.allocator();
            const sel = try fa.alloc(u16, batch.len);
            var n: u32 = 0;
            for (j.probe_matched[0..batch.len], 0..) |m, i| {
                if (m) continue;
                sel[n] = @intCast(i);
                n += 1;
            }
            if (n > 0) {
                const pair = try fa.alloc(Vector, j.left_types.len + j.right_types.len);
                const rows: Rows = .{ .count = n, .sel = sel[0..n] };
                for (pair[0..j.left_types.len], batch.columns) |*dst, *src| dst.* = try eval_mod.gather(fa, src, rows);
                for (pair[j.left_types.len..], j.right_types) |*dst, t| dst.* = try Vector.initConstant(fa, t, .null, n);
                const padded: Batch = .{ .len = n, .columns = pair };
                if (try j.emit(fa, &padded, .{ .count = n }) == .stop) return .stop;
            }
        }
        return .more;
    }

    fn addPair(j: *Join, batch: *const Batch, probe_row: u32, build_row: u32) Error!Flow {
        j.probe_rows[j.pairs] = @intCast(probe_row);
        j.build_rows[j.pairs] = build_row;
        j.pairs += 1;
        if (j.pairs < vector.batch_size) return .more;
        return j.flush(batch);
    }

    /// Checks the collected pairs against the residual and pushes the ones
    /// that match.
    fn flush(j: *Join, batch: *const Batch) Error!Flow {
        const n = j.pairs;
        if (n == 0) return .more;
        j.pairs = 0;
        _ = j.flush_arena.reset(.retain_capacity);
        const a = j.flush_arena.allocator();
        const lw = j.left_types.len;
        const pair = try a.alloc(Vector, lw + j.right_types.len);
        const by_probe: Rows = .{ .count = n, .sel = j.probe_rows[0..n] };
        for (pair[0..lw], batch.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, by_probe);
        for (pair[lw..], j.right_types, 0..) |*dst, t, c| dst.* = try j.gatherBuild(a, t, c, j.build_rows[0..n]);
        const pair_batch: Batch = .{ .len = n, .columns = pair };
        const ec = j.context(a);
        const rows = (try aggregate.selectRows(&ec, j.plan.residual, &pair_batch)) orelse return .more;
        for (0..rows.count) |k| {
            const p = rows.index(@intCast(k));
            j.probe_matched[j.probe_rows[p]] = true;
            if (j.matched.len > 0) j.matched[j.build_rows[p]] = true;
        }
        return j.emit(a, &pair_batch, rows);
    }

    /// Pushes `rows` of a pair batch with the merged columns added.
    fn emit(j: *Join, a: std.mem.Allocator, pair: *const Batch, rows: Rows) Error!Flow {
        const ec = j.context(a);
        const width = pair.columns.len;
        const out = try a.alloc(Vector, width + j.plan.merged.len);
        for (out[0..width], pair.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, rows);
        for (out[width..], j.plan.merged) |*dst, m| dst.* = try eval_mod.eval(&ec, m, pair, rows);
        const batch: Batch = .{ .len = rows.count, .columns = out };
        const flow = try j.downstream.send(&batch);
        if (flow == .stop) j.stopped = true;
        return flow;
    }

    /// Column `c` of the build rows `ids`. String views point into the
    /// join's storage, which outlives the push.
    fn gatherBuild(j: *const Join, a: std.mem.Allocator, t: SqlType, c: usize, ids: []const u32) Error!Vector {
        var out = try Vector.init(a, t, @intCast(ids.len));
        for (ids, 0..) |id, to| {
            const ref = j.b.refs.items[id];
            const src = &j.b.chunks.items[ref.chunk][c];
            const from = ref.row;
            const valid = src.isValid(from);
            out.setValid(@intCast(to), valid);
            if (!valid) continue;
            switch (src.data) {
                .none => {},
                // Build chunks have children of their own: elements copied.
                .list, .@"struct" => try out.set(a, @intCast(to), src.get(from)),
                inline else => |d, tag| @field(out.data, @tagName(tag))[to] = d[from],
            }
        }
        return out;
    }

    // Finish ---------------------------------------------------------------

    /// Right and full joins: pushes the build rows that matched nothing.
    pub fn finish(j: *Join) Error!void {
        if (j.frozen) return j.drain();
        if (j.stopped or !j.keepsBuildRows()) return;
        var id: u32 = 0;
        const count: u32 = @intCast(j.b.refs.items.len);
        while (id < count) {
            var n: u32 = 0;
            while (id < count and n < vector.batch_size) : (id += 1) {
                if (j.matched[id]) continue;
                j.build_rows[n] = id;
                n += 1;
            }
            if (n == 0) continue;
            _ = j.flush_arena.reset(.retain_capacity);
            const a = j.flush_arena.allocator();
            const lw = j.left_types.len;
            const pair = try a.alloc(Vector, lw + j.right_types.len);
            for (pair[0..lw], j.left_types) |*dst, t| dst.* = try Vector.initConstant(a, t, .null, n);
            for (pair[lw..], j.right_types, 0..) |*dst, t, c| dst.* = try j.gatherBuild(a, t, c, j.build_rows[0..n]);
            const padded: Batch = .{ .len = n, .columns = pair };
            if (try j.emit(a, &padded, .{ .count = n }) == .stop) return;
        }
    }
};

fn anyNull(keys: []const Vector, i: u32) bool {
    for (keys) |*k| {
        if (!k.isValid(i)) return true;
    }
    return false;
}
