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
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const hash = @import("hash.zig");
const sort = @import("sort.zig");
const aggregate = @import("aggregate.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Rows = vector.Rows;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

const none = std.math.maxInt(u32);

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
        _ = j.batch_arena.reset(.retain_capacity);
        const a = j.batch_arena.allocator();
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
        return .more;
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
        return j.b.refs.items.len > 0 or j.keepsProbeRows();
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
