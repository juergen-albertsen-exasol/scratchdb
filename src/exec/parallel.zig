//! Parallel regions (design D1, D3–D7 of parallel-scans, D1–D8 of
//! parallel-joins): a query level whose source is a Parquet scan or a
//! table, read through a *chain* of steps, runs on up to `Env.threads`
//! threads. A step is a level that only filters and projects, or the
//! probe of a join (whose build side is made before the region). The
//! source is cut into morsels (a Parquet row group; held table segments;
//! a row group of a table's data file); threads take them in order and
//! push each through their own copy of the chain:
//!
//!     morsel → [level: filter → project | join: probe]* → top part
//!
//! The top part is the level's first stage (filter and projection, or its
//! window's inputs) followed by the gate, or a per-thread partial
//! aggregation, or (when neither may run on several threads) the gate
//! alone in front of the level's own operator, or (a join's build) a
//! per-thread collector of build rows.
//!
//! The gate passes batches downstream in morsel order, one push at a time:
//! the thread of the oldest unfinished morsel pushes directly, the others
//! keep copies until their morsel's turn. Downstream operators therefore
//! see exactly the batches of a serial run.
//!
//! A chain with joins runs as *segments* (design D7 of parallel-joins),
//! cut at joins whose build side spilled: the first reads the source, each
//! further one the partition pairs of the spilled join below it. After a
//! segment, its right and full joins push their unmatched build rows
//! through the steps above them (finish morsels, on one thread).
//!
//! Errors are deterministic: a failure in morsel `m` stops handing out
//! morsels after `m`, morsels before it still finish, and the failure of
//! the earliest morsel is the statement's.
//!
//! Memory: every thread allocates from the statement's allocator (the
//! session's accounting allocator, which is safe for threads); each has
//! its own stages, probes, arenas and diagnostic, freed when the region
//! ends. Join operators of a chain live until the chain has run.
const std = @import("std");
const types = @import("../types.zig");
const fs = @import("../fs.zig");
const parquet = @import("../parquet.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const pipeline = @import("pipeline.zig");
const scan = @import("scan.zig");
const stored = @import("stored.zig");
const table_mod = @import("table.zig");
const aggregate_mod = @import("aggregate.zig");
const join_mod = @import("join.zig");
const spill = @import("spill.zig");
const subquery = @import("subquery.zig");
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const Diagnostic = types.Diagnostic;
const Exec = pipeline.Exec;
const Stage = pipeline.Stage;
const Aggregate = aggregate_mod.Aggregate;
const Join = join_mod.Join;

pub const Error = pipeline.Error;

/// Regions run and partial aggregations absorbed early (tests).
pub var test_regions: std.atomic.Value(usize) = .init(0);
pub var test_absorbs: std.atomic.Value(usize) = .init(0);
/// Join builds that ran on several threads (tests).
pub var test_parallel_builds: std.atomic.Value(usize) = .init(0);

/// One step of a chain (design D1 of parallel-joins).
pub const Step = union(enum) {
    /// A level's filter and projections.
    level: *const bound.Query,
    /// The probe of a join.
    join: *const bound.Join,
};

/// The steps threads run between a level and its source (design D4 of
/// parallel-scans).
pub const Chain = struct {
    /// The level whose source the morsels come from.
    scan_level: *const bound.Query,
    /// The steps between the source and the top level, bottom-up (the
    /// first is `scan_level`'s level); empty when the top level reads the
    /// source itself.
    steps: []const Step,

    fn hasJoins(c: Chain) bool {
        for (c.steps) |s| if (s == .join) return true;
        return false;
    }
};

/// The chain below `q`, or null when its source cannot be read by
/// several threads. `steps` is allocated in `a`.
pub fn chainOf(a: std.mem.Allocator, q: *const bound.Query) error{OutOfMemory}!?Chain {
    var steps: std.ArrayList(Step) = .empty;
    var cur = q;
    while (true) {
        switch (cur.source) {
            .parquet => break,
            .table => |t| if (t.positions) return null else break,
            .query => |inner| {
                if (!streaming(inner)) return null;
                try steps.append(a, .{ .level = inner });
                cur = inner;
            },
            .cte => |c| {
                if (c.materialize or !streaming(c.query)) return null;
                try steps.append(a, .{ .level = c.query });
                cur = c.query;
            },
            .join => |j| {
                if (!joinChainable(j) or !streaming(j.left)) return null;
                try steps.append(a, .{ .join = j });
                try steps.append(a, .{ .level = j.left });
                cur = j.left;
            },
            else => return null,
        }
    }
    std.mem.reverse(Step, steps.items);
    return .{ .scan_level = cur, .steps = steps.items };
}

/// Whether threads may probe `j` (design D1 of parallel-joins).
fn joinChainable(j: *const bound.Join) bool {
    if (j.lateral != null or j.keep_build != null) return false;
    return safeAll(j.left_keys) and safeAll(j.right_keys) and safeOpt(j.residual) and safeAll(j.merged);
}

/// Whether a level only filters and projects its rows, with expressions
/// threads may evaluate.
fn streaming(q: *const bound.Query) bool {
    if (q.aggregation != null or q.window != null or q.order.len > 0 or q.distinct or q.distinct_on.len > 0) return false;
    if (q.limit != null or q.offset != null or q.unnest != null or q.qualify != null or q.limit_groups > 0) return false;
    return safeAll(q.projections) and safeOpt(q.filter);
}

/// Whether threads may evaluate `e` (design D4): no subquery (the
/// statement's runner is not safe for threads) and no extension function.
pub fn safe(e: *const bound.Expr) bool {
    return switch (e.kind) {
        .constant, .column => true,
        .neg, .not, .cast => |x| safe(x),
        .arith => |x| safe(x.left) and safe(x.right),
        .compare => |x| safe(x.left) and safe(x.right),
        .logic => |x| safe(x.left) and safe(x.right),
        .concat => |x| safe(x.left) and safe(x.right),
        .temporal => |x| safe(x.left) and safe(x.right),
        .is_null => |x| safe(x.operand),
        .case => |x| blk: {
            for (x.whens) |w| if (!safe(w.condition) or !safe(w.result)) break :blk false;
            break :blk safeOpt(x.else_result);
        },
        .call => |x| safeAll(x.args),
        .in_list => |x| safe(x.operand) and safeAll(x.items),
        .external_call, .subquery, .param, .aggregate, .window => false,
    };
}

fn safeOpt(e: ?*const bound.Expr) bool {
    return if (e) |x| safe(x) else true;
}

pub fn safeAll(es: []const *const bound.Expr) bool {
    for (es) |e| if (!safe(e)) return false;
    return true;
}

/// Whether threads may evaluate the keys, arguments and filters of `g`
/// and the level's `WHERE`, and merge their aggregations (design D6).
fn aggregationSafe(g: *const bound.Aggregation, filter: ?*const bound.Expr) bool {
    if (!Aggregate.mergeable(g) or !safeAll(g.keys) or !safeOpt(filter)) return false;
    for (g.aggregates) |call| {
        if (!safeAll(call.args) or !safeOpt(call.filter)) return false;
    }
    return true;
}

/// The level a region ends in: what follows the chain.
pub const Top = struct {
    /// The level's first stage (filter and projections into its
    /// downstream); used when the level does not aggregate.
    stage: *Stage,
    /// The level's aggregation, if it has one.
    aggregate: ?*Aggregate,
};

/// What the threads do at the end of the chain.
const Mode = union(enum) {
    /// Run the top level's stage, then the gate into its downstream.
    stage: struct { filter: ?*const bound.Expr, projections: []const *const bound.Expr },
    /// The gate straight into `sink` (the top level's own operator).
    gate,
    /// Per-thread partial aggregation, merged into `Top.aggregate`.
    partial,
    /// Run the right input's stage, then a per-thread collector of the
    /// join's build rows (design D3 of parallel-joins).
    collect: struct { join: *Join, filter: ?*const bound.Expr, projections: []const *const bound.Expr },
    /// Nothing comes out: the segment ends in a spilled join's probe.
    none,

    fn gated(m: Mode) bool {
        return m == .stage or m == .gate;
    }
};

/// The morsels of a segment.
const Source = union(enum) {
    parquet: struct { source: bound.Parquet, list: []scan.Morsel },
    table: struct { version: *const table_mod.Version, how: stored.Reading, morsels: stored.Morsels },
    /// The partition pairs of a spilled join (design D6 of
    /// parallel-joins).
    partitions: *Join,
    /// Right and full joins pushing their unmatched build rows: step
    /// indexes in the segment, innermost first (design D5).
    finishes: []const usize,

    fn count(s: *const Source) usize {
        return switch (s.*) {
            .parquet => |p| p.list.len,
            .table => |t| t.morsels.list.len,
            .partitions => spill.fanout,
            .finishes => |f| f.len,
        };
    }

    /// The stored bytes of the largest morsel's row group (every column):
    /// what a thread reading it may hold at once, besides a page.
    fn largestBytes(s: *const Source) u64 {
        var most: u64 = 0;
        switch (s.*) {
            .parquet => |p| for (p.list) |m| {
                most = @max(most, groupBytes(p.source.files[m.file].file.row_groups[m.group]));
            },
            .table => |t| for (t.morsels.list) |m| switch (m) {
                .held => {},
                .stored => |st| {
                    const g = st.file.groupOf(st.first);
                    if (g < st.file.footer.row_groups.len) most = @max(most, groupBytes(st.file.footer.row_groups[g]));
                },
            },
            .partitions, .finishes => {},
        }
        return most;
    }

    fn groupBytes(rg: parquet.metadata.RowGroup) u64 {
        var n: u64 = 0;
        for (rg.columns) |c| n +|= @intCast(@max(c.total_compressed_size, 0));
        return n;
    }

    fn deinit(s: *Source, gpa: std.mem.Allocator) void {
        switch (s.*) {
            .parquet => |p| gpa.free(p.list),
            .table => |*t| t.morsels.deinit(gpa),
            .partitions, .finishes => {},
        }
    }
};

/// Runs the source of `q` and the chain below it on several threads, if
/// it can (see the file's comment); returns false, having run nothing,
/// when it cannot: the caller runs the source as usual.
pub fn tryRun(x: *const Exec, q: *const bound.Query, top: Top) Error!bool {
    if (x.env.threads <= 1) return false;
    var arena_state = std.heap.ArenaAllocator.init(x.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const chain = (try chainOf(a, q)) orelse return false;
    var mode: Mode = .gate;
    var sink: Sink = undefined;
    if (top.aggregate) |ag| {
        if (aggregationSafe(ag.aggregation, q.filter)) mode = .partial;
        sink = ag.sink();
    } else if (safeOpt(top.stage.filter) and safeAll(top.stage.projections)) {
        mode = .{ .stage = .{ .filter = top.stage.filter, .projections = top.stage.projections } };
        sink = top.stage.downstream;
    } else {
        sink = top.stage.asSink();
    }
    return runChain(x, a, q, chain, mode, sink, top.aggregate, chain.hasJoins());
}

/// Builds the right input of `j` into `op` (design D2, D3 of
/// parallel-joins): on several threads when it is a chain, otherwise as
/// one thread does. `op` owns its build side.
pub fn buildJoin(x: *const Exec, j: *const bound.Join, op: *Join) Error!void {
    if (x.env.threads > 1 and op.owned != null and safeAll(j.right_keys) and streaming(j.right)) {
        var arena_state = std.heap.ArenaAllocator.init(x.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        if (try chainOf(a, j.right)) |chain| {
            try op.startCollecting(x.env.threads);
            const mode: Mode = .{ .collect = .{ .join = op, .filter = j.right.filter, .projections = j.right.projections } };
            _ = try runChain(x, a, j.right, chain, mode, nowhere(), null, true);
            try op.prepareParts();
            if (!op.frozen) {
                try forEach(x, join_mod.table_parts, op, Join.insertPart);
                op.partsDone();
            }
            _ = test_parallel_builds.fetchAdd(1, .monotonic);
            return;
        }
    }
    try pipeline.runQuery(x, j.right, op.buildSink());
}

/// A sink nothing reaches: the downstream of a chain's join operators,
/// whose threads push through probes of their own, and of a spilled
/// join's probe.
fn nowhere() Sink {
    const S = struct {
        var unused: u8 = 0;
        fn push(_: *anyopaque, _: *const Batch) Error!Flow {
            return error.Sql;
        }
    };
    return .{ .ctx = &S.unused, .push = S.push };
}

/// Runs a chain (design D7 of parallel-joins): builds its joins, then its
/// segments. Without joins and unless `force`, returns false when a
/// region is not worth it (fewer than two morsels or threads).
fn runChain(x: *const Exec, a: std.mem.Allocator, q: *const bound.Query, chain: Chain, mode: Mode, sink: Sink, aggregate: ?*Aggregate, force: bool) Error!bool {
    const steps = chain.steps;
    const joins = try a.alloc(?*Join, steps.len);
    @memset(joins, null);
    defer for (joins) |op| if (op) |j| {
        j.deinit();
        x.gpa.destroy(j);
    };
    // Builds, outermost first (design D2 of parallel-joins); nothing at
    // or below an empty inner, right or cross join produces rows.
    var empty_at: ?usize = null;
    var i = steps.len;
    while (i > 0) {
        i -= 1;
        const bj = switch (steps[i]) {
            .join => |bj| bj,
            .level => continue,
        };
        const op = try x.gpa.create(Join);
        op.* = Join.init(x.gpa, bj, x.text, x.d, x.runner.access(), nowhere(), null) catch |err| {
            x.gpa.destroy(op);
            return err;
        };
        joins[i] = op;
        op.tz = x.tz();
        if (bj.left_keys.len > 0) op.spilling = x.spilling();
        try buildJoin(x, bj, op);
        try op.startProbe();
        try op.ensureSlots(x.env.threads);
        if (!op.probeNeeded()) {
            empty_at = i;
            break;
        }
    }
    var run: Run = .{ .x = x, .q = q, .chain = chain, .joins = joins, .aggregate = aggregate, .sink = sink };
    // Segments, cut at spilled joins.
    var lo: usize = 0;
    var from_scan = empty_at == null;
    if (empty_at) |e| lo = e + 1;
    var below: ?*Join = null;
    for (lo..steps.len) |s| {
        const op = joins[s] orelse continue;
        if (!op.frozen) continue;
        const go = try run.segment(lo, s + 1, from_scan, below, .none, force);
        if (go == .declined) return false;
        if (go == .stopped) return true;
        from_scan = false;
        below = op;
        lo = s + 1;
    }
    return switch (try run.segment(lo, steps.len, from_scan, below, mode, force)) {
        .declined => false,
        .ran, .stopped => true,
    };
}

/// The state of one chain's run.
const Run = struct {
    x: *const Exec,
    q: *const bound.Query,
    chain: Chain,
    joins: []const ?*Join,
    aggregate: ?*Aggregate,
    sink: Sink,
    /// Morsels of earlier regions: positions of later ones come after.
    base: u32 = 0,

    const Ending = enum { ran, stopped, declined };

    /// Runs steps `lo..hi` over the source (`from_scan`), the partitions
    /// of `below`, or nothing, then the finish morsels of its right and
    /// full joins.
    fn segment(run: *Run, lo: usize, hi: usize, from_scan: bool, below: ?*Join, mode: Mode, force: bool) Error!Ending {
        const x = run.x;
        var source: ?Source = null;
        defer if (source) |*s| s.deinit(x.gpa);
        var threads: usize = x.env.threads;
        if (from_scan) {
            const sl = run.chain.scan_level;
            source = switch (sl.source) {
                .parquet => |p| .{ .parquet = .{ .source = p, .list = try scan.morsels(x.gpa, p, sl.source_types, sl.filter, x.tz()) } },
                .table => |t| .{ .table = .{
                    .version = @ptrCast(@alignCast(t.version)),
                    .how = .{ .read = t.read, .filter = sl.filter, .tz = x.tz(), .cache = x.env.cache },
                    .morsels = try stored.morsels(x.gpa, @ptrCast(@alignCast(t.version)), x.env.morsel_rows),
                } },
                else => return .declined,
            };
            const count = source.?.count();
            if (!force and count < 2) return .declined;
            threads = @min(threads, count);
            if (x.env.spill) |sp| {
                // Under a memory limit, each thread needs room for a
                // morsel's chunks and a page; the threads take at most half
                // of what the limit leaves (design D3 of parallel-scans).
                const per_thread = source.?.largestBytes() +| 2 * 1024 * 1024;
                const room = sp.gauge.available(sp.gauge.ctx) / 2;
                threads = @min(threads, @max(1, room / per_thread));
                if (!force and threads < 2) return .declined;
            }
        } else if (below) |op| {
            source = .{ .partitions = op };
            threads = @min(threads, spill.fanout);
        }
        if (source) |*s| if (s.count() > 0) {
            if (try run.region(lo, hi, s, @max(threads, 1), mode)) return .stopped;
        };
        // Unmatched build rows, innermost first (design D5).
        var finishes: std.ArrayList(usize) = .empty;
        defer finishes.deinit(x.gpa);
        for (lo..hi) |s| {
            const op = run.joins[s] orelse continue;
            if (!op.frozen and op.keepsBuildRows()) try finishes.append(x.gpa, s - lo);
        }
        if (finishes.items.len > 0) {
            var fs_source: Source = .{ .finishes = finishes.items };
            if (try run.region(lo, hi, &fs_source, 1, mode)) return .stopped;
        }
        return .ran;
    }

    /// Runs one region over `source` with steps `lo..hi`; returns whether
    /// downstream said `stop`.
    fn region(run: *Run, lo: usize, hi: usize, source: *const Source, threads: usize, mode: Mode) Error!bool {
        const x = run.x;
        const count = source.count();
        _ = test_regions.fetchAdd(1, .monotonic);
        var arena_state = std.heap.ArenaAllocator.init(x.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var r: Region = .{
            .x = x,
            .q = run.q,
            .steps = run.chain.steps[lo..hi],
            .joins = run.joins[lo..hi],
            .mode = mode,
            .source = source,
            .downstream = run.sink,
            .aggregate = run.aggregate,
            .count = @intCast(count),
            .limit = @intCast(count),
            .base = run.base,
            .threads = threads,
            .scan_types = run.chain.scan_level.source_types,
            .ahead = @intCast(2 * threads),
            .buffers = try a.alloc(Buffer, count),
            .done = try a.alloc(bool, count),
            .partials = try a.alloc(?*Aggregate, threads),
            .failure_arena = .init(x.gpa),
        };
        run.base += @intCast(count);
        defer r.failure_arena.deinit();
        for (r.buffers) |*b| b.* = .{ .arena = .init(x.gpa) };
        defer for (r.buffers) |*b| {
            b.batches.deinit(x.gpa);
            b.arena.deinit();
        };
        @memset(r.done, false);
        @memset(r.partials, null);
        defer for (r.partials) |p| if (p) |agg| destroyPartial(x.gpa, agg);
        if (mode == .partial) {
            const ag = run.aggregate.?;
            // The partials together hold at most half the budget, so the
            // level's aggregation and the partials stay within one and a
            // half of it while the level freezes (design D6 of
            // parallel-scans).
            if (ag.takeBudget()) |budget| r.share = @max(budget / (2 * threads), 1);
            r.raw = ag.isFrozen();
        }

        // The other threads, then the statement's own (design D1).
        const io = x.env.io;
        var group: std.Io.Group = .init;
        for (1..threads) |w| {
            group.concurrent(io, work, .{ &r, w }) catch break;
        }
        work(&r, 0);
        group.await(io) catch {};

        if (r.failure) |f| {
            x.d.category = f.category;
            x.d.message = try x.d.arena.dupe(u8, f.message);
            x.d.hint = if (f.hint) |h| try x.d.arena.dupe(u8, h) else null;
            return f.err;
        }
        if (mode == .partial) try merge(x.gpa, run.aggregate.?, r.partials);
        return r.stop_morsel != null;
    }
};

/// The rows a morsel pushed while it was not the oldest unfinished one.
const Buffer = struct {
    arena: std.heap.ArenaAllocator,
    batches: std.ArrayList(Batch) = .empty,
};

const Failure = struct {
    morsel: u32,
    err: Error,
    category: types.Category,
    message: []const u8,
    hint: ?[]const u8,
};

/// The shared state of one parallel run.
const Region = struct {
    x: *const Exec,
    q: *const bound.Query,
    /// The segment's steps and their joins (null for levels).
    steps: []const Step,
    joins: []const ?*Join,
    mode: Mode,
    source: *const Source,
    /// Where the gate's batches go, or (partial mode) the level's
    /// aggregation's sink for rows pushed once it is frozen.
    downstream: Sink,
    aggregate: ?*Aggregate,
    count: u32,
    /// Added to morsel numbers in collected chunks' positions.
    base: u32,
    threads: usize,
    /// The column types of the scan's source.
    scan_types: []const types.SqlType,

    /// Guards everything below and every push downstream.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// The next morsel to hand out.
    next_take: u32 = 0,
    /// The oldest morsel not yet passed downstream completely.
    next_emit: u32 = 0,
    /// Morsels from here on are not handed out (a failure, design D7).
    limit: u32,
    /// How far ahead of `next_emit` a morsel may be handed out.
    ahead: u32,
    /// Downstream said `stop`, or failed: nothing more is pushed.
    stopped: bool = false,
    /// The morsel whose batch downstream answered with `stop`: later
    /// morsels were read ahead of the limit, so their failures are not
    /// reported (design D7).
    stop_morsel: ?u32 = null,
    done: []bool,
    buffers: []Buffer,
    failure: ?Failure = null,
    failure_arena: std.heap.ArenaAllocator,
    /// Per thread: its partial aggregation, kept for the merge.
    partials: []?*Aggregate,
    /// The bytes a partial aggregation may hold (design D6); null: any.
    share: ?usize = null,
    /// The level's aggregation is frozen: threads push their rows into it.
    raw: bool = false,

    fn lock(r: *Region) void {
        r.mutex.lockUncancelable(r.x.env.io);
    }

    fn unlock(r: *Region) void {
        r.mutex.unlock(r.x.env.io);
    }

    /// The next morsel for a thread, or null when there is none.
    fn take(r: *Region) ?u32 {
        r.lock();
        defer r.unlock();
        while (true) {
            if (r.stopped or r.next_take >= r.limit) return null;
            if (!r.mode.gated() or r.next_take < r.next_emit + r.ahead) break;
            r.cond.waitUncancelable(r.x.env.io, &r.mutex);
        }
        const m = r.next_take;
        r.next_take += 1;
        return m;
    }

    /// Records the failure of morsel `m` from `d` (locked); the earliest
    /// morsel's stays (design D7).
    fn fail(r: *Region, m: u32, err: Error, d: *const Diagnostic, stop: bool) void {
        if (r.stop_morsel) |sm| if (m > sm) return;
        if (stop) r.stopped = true;
        r.limit = @min(r.limit, m);
        if (r.failure) |f| if (f.morsel <= m) return;
        const fa = r.failure_arena.allocator();
        r.failure = .{
            .morsel = m,
            .err = err,
            .category = if (err == error.Sql) d.category else .resources,
            .message = if (err == error.Sql) fa.dupe(u8, d.message) catch "out of memory" else "out of memory",
            .hint = if (err == error.Sql) (if (d.hint) |h| fa.dupe(u8, h) catch null else null) else null,
        };
        if (err == error.OutOfMemory) r.failure.?.err = error.OutOfMemory;
        r.cond.broadcast(r.x.env.io);
    }

    /// Pushes a batch of morsel `m` downstream (locked); a failure is
    /// morsel `m`'s and stops the region.
    fn send(r: *Region, m: u32, batch: *const Batch) Flow {
        if (r.stopped) return .stop;
        const flow = r.downstream.send(batch) catch |err| {
            r.fail(m, err, r.x.d, true);
            return .stop;
        };
        if (flow == .stop) {
            r.stopped = true;
            if (r.stop_morsel == null) {
                r.stop_morsel = m;
                // A later morsel may have failed first.
                if (r.failure) |f| if (f.morsel > m) {
                    r.failure = null;
                };
            }
            r.cond.broadcast(r.x.env.io);
        }
        return flow;
    }

    /// Pushes the batches morsel `m` buffered (locked) and frees them.
    fn flush(r: *Region, m: u32) void {
        const b = &r.buffers[m];
        for (b.batches.items) |*batch| {
            if (r.send(m, batch) == .stop) break;
        }
        b.batches.clearAndFree(r.x.gpa);
        _ = b.arena.reset(.free_all);
    }

    /// Morsel `m` ended without failing (locked): passes downstream what
    /// it and the morsels after it that ended buffered.
    fn finished(r: *Region, m: u32) void {
        r.done[m] = true;
        if (r.mode.gated()) while (r.next_emit < r.count and r.done[r.next_emit]) {
            r.flush(r.next_emit);
            r.next_emit += 1;
        };
        r.cond.broadcast(r.x.env.io);
    }
};

/// The sink at the end of a thread's chain in `stage` and `gate` mode.
const GateSink = struct {
    r: *Region,
    morsel: u32 = 0,

    fn asSink(g: *GateSink) Sink {
        return .{ .ctx = g, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const g: *GateSink = @ptrCast(@alignCast(ctx));
        const r = g.r;
        const m = g.morsel;
        r.lock();
        if (r.stopped) {
            r.unlock();
            return .stop;
        }
        if (m == r.next_emit) {
            defer r.unlock();
            r.flush(m);
            return r.send(m, batch);
        }
        r.unlock();
        // Only this thread touches its morsel's buffer until the morsel
        // ends.
        const b = &r.buffers[m];
        if (batch.len > 0) try b.batches.append(r.x.gpa, try subquery.copyBatch(b.arena.allocator(), batch));
        return .more;
    }
};

/// The sink at the end of a thread's chain in `partial` mode: positions
/// each batch, aggregates it, and keeps the partial within its share
/// (design D6).
const PartialSink = struct {
    r: *Region,
    /// Where `partial` lives: replaced when it is absorbed.
    slot: *?*Aggregate,
    d: *Diagnostic,
    morsel: u32 = 0,
    batch_no: u64 = 0,

    fn asSink(p: *PartialSink) Sink {
        return .{ .ctx = p, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const p: *PartialSink = @ptrCast(@alignCast(ctx));
        const r = p.r;
        if (@atomicLoad(bool, &r.raw, .acquire)) {
            // The level's aggregation is frozen: rows go to it, as with
            // one thread, after what this thread holds.
            r.lock();
            defer r.unlock();
            if (r.stopped) return .stop;
            try p.absorbHeld();
            return r.aggregate.?.sink().send(batch) catch |err| {
                r.fail(p.morsel, err, r.x.d, true);
                return .stop;
            };
        }
        const partial = p.slot.*.?;
        partial.position = (@as(u128, p.morsel) << 64) | (@as(u128, p.batch_no) << 16);
        p.batch_no += 1;
        _ = try partial.sink().send(batch);
        if (r.share) |share| if (partial.heldBytes() > share) {
            r.lock();
            defer r.unlock();
            if (r.stopped) return .stop;
            try p.absorbHeld();
        };
        return .more;
    }

    /// Absorbs this thread's partial into the level's aggregation and
    /// starts an empty one (locked).
    fn absorbHeld(p: *PartialSink) Error!void {
        const r = p.r;
        const partial = p.slot.*.?;
        const level = r.aggregate.?;
        for (partial.sets, 0..) |*set, s| {
            const n: u32 = if (set.keys.len == 0) 1 else set.groups.count();
            const ids = try r.x.gpa.alloc(u32, n);
            defer r.x.gpa.free(ids);
            for (ids, 0..) |*id, i| id.* = @intCast(i);
            level.absorb(partial, s, ids) catch |err| {
                r.fail(p.morsel, err, r.x.d, true);
                return error.Sql;
            };
        }
        _ = test_absorbs.fetchAdd(1, .monotonic);
        destroyPartial(r.x.gpa, partial);
        p.slot.* = null;
        p.slot.* = try newPartial(r, p.d);
        if (level.isFrozen()) @atomicStore(bool, &r.raw, true, .release);
    }
};

fn newPartial(r: *Region, d: *Diagnostic) Error!*Aggregate {
    const x = r.x;
    const ag = r.aggregate.?;
    const p = try x.gpa.create(Aggregate);
    errdefer x.gpa.destroy(p);
    p.* = try Aggregate.init(x.gpa, ag.aggregation, r.q.filter, x.text, d, null);
    p.tz = x.tz();
    p.position = 0;
    return p;
}

fn destroyPartial(gpa: std.mem.Allocator, p: *Aggregate) void {
    p.deinit();
    gpa.destroy(p);
}

/// One thread's copy of a segment's steps (design D1 of parallel-joins).
const Steps = struct {
    stages: []Stage,
    built_stages: usize = 0,
    /// Per step: its probe when it is a join (by step index).
    probes: []?join_mod.Probe,

    fn deinit(s: *Steps, gpa: std.mem.Allocator) void {
        for (s.stages[0..s.built_stages]) |*st| st.arena.deinit();
        gpa.free(s.stages);
        for (s.probes) |*p| if (p.*) |*probe| probe.deinit();
        gpa.free(s.probes);
    }
};

/// One thread's loop: take a morsel, push it through the chain, repeat.
fn work(r: *Region, w: usize) void {
    workOrFail(r, w) catch |err| {
        r.lock();
        defer r.unlock();
        r.fail(0, err, r.x.d, true);
    };
}

fn workOrFail(r: *Region, w: usize) Error!void {
    const x = r.x;
    const gpa = x.gpa;
    var diag_arena = std.heap.ArenaAllocator.init(gpa);
    defer diag_arena.deinit();
    var d: Diagnostic = .{ .arena = diag_arena.allocator() };
    var wx = x.*;
    wx.d = &d;
    var gate: GateSink = .{ .r = r };
    var partial_sink: PartialSink = .{ .r = r, .slot = &r.partials[w], .d = &d };
    if (r.mode == .partial) r.partials[w] = try newPartial(r, &d);
    var collector: ?join_mod.Collector = null;
    defer if (collector) |*c| c.deinit();

    // The chain's steps, outermost first: each pushes into the one
    // after it; `entries[i]` is where step `i`'s rows go.
    const steps = r.steps;
    var copy: Steps = .{
        .stages = try gpa.alloc(Stage, steps.len + 1),
        .probes = try gpa.alloc(?join_mod.Probe, steps.len),
    };
    @memset(copy.probes, null);
    defer copy.deinit(gpa);
    var head: Sink = switch (r.mode) {
        .stage => |st| blk: {
            copy.stages[0] = .{ .arena = .init(gpa), .filter = st.filter, .projections = st.projections, .x = &wx, .downstream = gate.asSink() };
            copy.built_stages = 1;
            break :blk copy.stages[0].asSink();
        },
        .gate => gate.asSink(),
        .partial => partial_sink.asSink(),
        .collect => |c| blk: {
            collector = join_mod.Collector.init(c.join, &d, w);
            copy.stages[0] = .{ .arena = .init(gpa), .filter = c.filter, .projections = c.projections, .x = &wx, .downstream = collector.?.sink() };
            copy.built_stages = 1;
            break :blk copy.stages[0].asSink();
        },
        .none => nowhere(),
    };
    var i = steps.len;
    while (i > 0) {
        i -= 1;
        switch (steps[i]) {
            .level => |level| {
                copy.stages[copy.built_stages] = .{ .arena = .init(gpa), .filter = level.filter, .projections = level.projections, .x = &wx, .downstream = head };
                head = copy.stages[copy.built_stages].asSink();
                copy.built_stages += 1;
            },
            .join => {
                // A join below an empty one was never built: nothing
                // reaches it.
                const op = r.joins[i] orelse continue;
                copy.probes[i] = try join_mod.Probe.init(op, &d, w, head);
                head = copy.probes[i].?.sink();
            },
        }
    }
    var file: ?fs.File = null;
    var file_index: u32 = 0;
    defer if (file) |*h| h.close();
    var buffer: []u8 = &.{};
    defer gpa.free(buffer);
    while (r.take()) |m| {
        gate.morsel = m;
        partial_sink.morsel = m;
        partial_sink.batch_no = 0;
        if (collector) |*c| c.startMorsel(r.base + m);
        const result: Error!Flow = switch (r.source.*) {
            .parquet => |p| blk: {
                if (file != null and file_index != p.list[m].file) {
                    file.?.close();
                    file = null;
                }
                file_index = p.list[m].file;
                break :blk scan.pushMorsel(gpa, .{ .io = x.env.io }, p.source, r.scan_types, x.env.brotli, &d, head, p.list[m], &file);
            },
            .table => |t| stored.pushMorsel(gpa, t.version, t.morsels.list[m], t.how, &d, head),
            .partitions => |op| blk: {
                if (buffer.len == 0) buffer = gpa.alloc(u8, spill.buffer_size) catch |err| break :blk err;
                break :blk if (op.drainPair(m, &d, head, buffer, r.threads)) |stop| (if (stop) Flow.stop else Flow.more) else |err| err;
            },
            .finishes => |list| copy.probes[list[m]].?.unmatched(),
        };
        r.lock();
        defer r.unlock();
        if (result) |_| {
            r.finished(m);
        } else |err| {
            // A failure the gate or the level's aggregation recorded is
            // the region's already.
            if (!r.stopped or r.failure == null or r.failure.?.morsel != m) r.fail(m, err, &d, false);
        }
    }
}

/// Runs `func(ctx, i)` for `i` in `0..n` on up to `threads` threads
/// (design D3 of parallel-joins: the key tables of a build).
pub fn forEach(x: *const Exec, n: usize, ctx: anytype, comptime func: fn (@TypeOf(ctx), usize) error{OutOfMemory}!void) Error!void {
    const Ctx = @TypeOf(ctx);
    const State = struct {
        ctx: Ctx,
        n: usize,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        fn loop(s: *@This()) void {
            while (!s.failed.load(.monotonic)) {
                const i = s.next.fetchAdd(1, .monotonic);
                if (i >= s.n) return;
                func(s.ctx, i) catch {
                    s.failed.store(true, .monotonic);
                    return;
                };
            }
        }
    };
    var state: State = .{ .ctx = ctx, .n = n };
    const io = x.env.io;
    var group: std.Io.Group = .init;
    const threads = @min(x.env.threads, n);
    for (1..threads) |_| {
        group.concurrent(io, State.loop, .{&state}) catch break;
    }
    State.loop(&state);
    group.await(io) catch {};
    if (state.failed.load(.monotonic)) return error.OutOfMemory;
}

/// Merges the partial aggregations into the level's (design D6): per
/// grouping set, every group in the order in which it first appeared.
fn merge(gpa: std.mem.Allocator, level: *Aggregate, partials: []const ?*Aggregate) Error!void {
    const Entry = struct { position: u128, partial: u32, id: u32 };
    for (level.sets, 0..) |*set, s| {
        if (set.keys.len == 0) {
            for (partials) |p| if (p) |agg| try level.absorb(agg, s, &.{0});
            continue;
        }
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(gpa);
        for (partials, 0..) |p, pi| if (p) |agg| {
            for (Aggregate.firstSeen(agg, s), 0..) |pos, id| try entries.append(gpa, .{ .position = pos, .partial = @intCast(pi), .id = @intCast(id) });
        };
        std.mem.sortUnstable(Entry, entries.items, {}, struct {
            fn less(_: void, l: Entry, rr: Entry) bool {
                return l.position < rr.position;
            }
        }.less);
        const ids = try gpa.alloc(u32, entries.items.len);
        defer gpa.free(ids);
        // Runs of one partial's groups, absorbed in order.
        var at: usize = 0;
        while (at < entries.items.len) {
            const pi = entries.items[at].partial;
            var end = at;
            while (end < entries.items.len and entries.items[end].partial == pi) : (end += 1) ids[end] = entries.items[end].id;
            try level.absorb(partials[pi].?, s, ids[at..end]);
            at = end;
        }
    }
}

// Tests

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("../plan/binder.zig");

/// Collects rows as text, and how many batches came.
const Rows = struct {
    a: std.mem.Allocator,
    columns: []const bound.Column,
    rows: std.ArrayList([]const u8) = .empty,
    batches: usize = 0,

    fn asSink(t: *Rows) Sink {
        return .{ .ctx = t, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const t: *Rows = @ptrCast(@alignCast(ctx));
        t.batches += 1;
        for (0..batch.len) |ii| {
            var line: std.ArrayList(u8) = .empty;
            for (batch.columns, t.columns, 0..) |*col, c, ci| {
                if (ci > 0) try line.append(t.a, ' ');
                const v = col.get(@intCast(ii));
                try line.appendSlice(t.a, if (v == .null) "NULL" else try types.value.toText(t.a, v, c.type, .utc));
            }
            try t.rows.append(t.a, line.items);
        }
        return .more;
    }
};

const Outcome = struct { rows: []const []const u8, batches: usize, failed: ?[]const u8 };

/// Runs `sql` with `env`, allocating from the testing allocator (leaks
/// fail the test); rows and messages in `a`.
fn runWith(a: std.mem.Allocator, sql: []const u8, env: pipeline.Env) !Outcome {
    var d: Diagnostic = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, &d);
    var sink: Rows = .{ .a = a, .columns = plan.query.columns };
    pipeline.run(testing.allocator, env, &plan, &d, sink.asSink()) catch |err| switch (err) {
        error.Sql => return .{ .rows = &.{}, .batches = 0, .failed = d.message },
        else => |e| return e,
    };
    return .{ .rows = sink.rows.items, .batches = sink.batches, .failed = null };
}

/// `read_parquet` over `many_rows.parquet` (two row groups) ten times:
/// twenty morsels.
const ten_files = "read_parquet(['testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet', 'testdata/many_rows.parquet'])";

/// `sql` at 4 and 12 threads gives the rows of one thread, in the same
/// order and in as many batches, through a region.
fn expectSameAsSerial(sql: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const want = try runWith(a, sql, .{ .io = testing.io, .threads = 1 });
    if (want.failed) |m| {
        std.debug.print("{s} failed: {s}\n", .{ sql, m });
        return error.TestUnexpectedResult;
    }
    for ([_]u32{ 4, 12 }) |threads| {
        const before = test_regions.load(.monotonic);
        const got = try runWith(a, sql, .{ .io = testing.io, .threads = threads });
        try testing.expect(test_regions.load(.monotonic) > before);
        try testing.expect(got.failed == null);
        try testing.expectEqual(want.rows.len, got.rows.len);
        for (want.rows, got.rows) |x, y| try testing.expectEqualStrings(x, y);
        try testing.expectEqual(want.batches, got.batches);
    }
}

test "a region gives the batches of a serial run, in order" {
    try expectSameAsSerial("SELECT n, s, filename FROM " ++ ten_files ++ " WHERE n % 7 = 3");
    try expectSameAsSerial("SELECT n * 2 AS m, upper(s) FROM " ++ ten_files);
    // Through a derived table and an inlined CTE.
    try expectSameAsSerial("WITH c AS (SELECT n, s FROM " ++ ten_files ++ " WHERE n > 100) SELECT m FROM (SELECT n + 1 AS m FROM c WHERE s IS NOT NULL) AS d WHERE m % 11 = 0");
    // Into operators after the gate: DISTINCT, ORDER BY, a window.
    try expectSameAsSerial("SELECT DISTINCT n % 13 AS k FROM " ++ ten_files);
    try expectSameAsSerial("SELECT n, row_number() OVER () FROM " ++ ten_files ++ " WHERE n % 100 = 0");
}

test "a region: grouped aggregation merges groups in order of first appearance" {
    try expectSameAsSerial("SELECT n % 1000 AS k, count(*), sum(n), min(s), max(s), avg(n), bool_or(s IS NULL) FROM " ++ ten_files ++ " GROUP BY k");
    try expectSameAsSerial("SELECT count(*), count(s), sum(n), min(n), max(n) FROM " ++ ten_files);
    try expectSameAsSerial("SELECT n % 3 AS a, n % 5 AS b, count(*), grouping(n % 3, n % 5) FROM " ++ ten_files ++ " GROUP BY CUBE (n % 3, n % 5) HAVING count(*) > 100");
    try expectSameAsSerial("SELECT count(*) FILTER (WHERE n > 2500), sum(n) FILTER (WHERE s IS NULL) FROM " ++ ten_files ++ " WHERE n > 10");
    // Not mergeable: on one thread behind the region.
    try expectSameAsSerial("SELECT n % 4 AS k, count(DISTINCT n), string_agg(s, ',' ORDER BY n DESC) FILTER (WHERE n < 3) FROM " ++ ten_files ++ " GROUP BY k");
    // No rows at all.
    try expectSameAsSerial("SELECT count(*), sum(n) FROM " ++ ten_files ++ " WHERE n + 0 < 0");
}

test "a region: LIMIT stops it, nothing leaks" {
    try expectSameAsSerial("SELECT n FROM " ++ ten_files ++ " WHERE n % 2 = 1 LIMIT 5 OFFSET 2990");
    try expectSameAsSerial("SELECT n FROM " ++ ten_files ++ " LIMIT 1");
}

test "a region reports the error of the earliest failing morsel" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The first row group fails at its last row, every later one at its
    // first row (a cast); a serial run divides by zero first.
    const sql = "SELECT CASE WHEN n < 3000 THEN 1 / (n - 2999) ELSE CAST(s AS INTEGER) END FROM " ++ ten_files;
    const serial = try runWith(a, sql, .{ .io = testing.io, .threads = 1 });
    try testing.expect(std.mem.indexOf(u8, serial.failed.?, "division by zero") != null);
    const agg = "SELECT sum(CASE WHEN n < 3000 THEN 1 / (n - 2999) ELSE CAST(s AS INTEGER) END) FROM " ++ ten_files ++ " GROUP BY n % 2";
    for (0..20) |_| {
        const got = try runWith(a, sql, .{ .io = testing.io, .threads = 8 });
        try testing.expectEqualStrings(serial.failed.?, got.failed.?);
        const grouped = try runWith(a, agg, .{ .io = testing.io, .threads = 8 });
        try testing.expect(std.mem.indexOf(u8, grouped.failed.?, "division by zero") != null);
    }
}

test "a region with a small budget absorbs partials early and spills, with the rows of one thread" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill.testPath(a, &tmp, "spill");
    const Open = struct {
        fn available(_: *anyopaque) usize {
            return std.math.maxInt(usize);
        }
        fn refused(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const sql = "SELECT n % 1777 AS k, count(*), sum(n), max(s) FROM " ++ ten_files ++ " GROUP BY k";
    const want = try runWith(a, sql, .{ .io = testing.io, .threads = 1 });
    const sorted = struct {
        fn sort(rows: []const []const u8) void {
            std.sort.pdq([]const u8, @constCast(rows), {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.less);
        }
    };
    sorted.sort(want.rows);
    for ([_]usize{ 1, 64 * 1024 }) |budget| {
        var env: pipeline.Env = .{ .io = testing.io, .threads = 4 };
        env.spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = Open.available, .refused = Open.refused } };
        env.spill_budget = budget;
        const before = test_absorbs.load(.monotonic);
        const got = try runWith(a, sql, env);
        try testing.expect(got.failed == null);
        try testing.expect(test_absorbs.load(.monotonic) > before);
        sorted.sort(got.rows);
        try testing.expectEqual(want.rows.len, got.rows.len);
        for (want.rows, got.rows) |x, y| try testing.expectEqualStrings(x, y);
    }
}

/// `many_rows.parquet` (two row groups, `n` 0 to 4999): two morsels.
const one_file = "'testdata/many_rows.parquet'";

/// `sql` gives the rows of one thread at 4 and 12 threads, and at least
/// one join's build ran on several threads.
fn expectParallelJoin(sql: []const u8) !void {
    const before = test_parallel_builds.load(.monotonic);
    try expectSameAsSerial(sql);
    try testing.expect(test_parallel_builds.load(.monotonic) > before);
}

test "joins: probes and builds on several threads give the rows of one thread, in order" {
    try expectParallelJoin("SELECT a.n, b.s, a.filename FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n WHERE a.n % 11 = 3");
    // A key's matches in the order of the right input, whose morsels
    // finish out of order.
    try expectParallelJoin("SELECT a.n, b.n FROM " ++ one_file ++ " AS a JOIN (SELECT n % 10 AS k, n FROM " ++ ten_files ++ ") AS b ON a.n = b.k WHERE a.n < 3");
    // Outer joins: unmatched probe rows in place, unmatched build rows last.
    try expectParallelJoin("SELECT a.n, b.n FROM " ++ ten_files ++ " AS a LEFT JOIN " ++ one_file ++ " AS b ON a.n = b.n + 2500 AND b.n % 3 <> 0 WHERE a.n % 97 = 5");
    try expectParallelJoin("SELECT a.n, b.n, b.s FROM " ++ ten_files ++ " AS a RIGHT JOIN " ++ one_file ++ " AS b ON a.n = b.n + 4000 AND a.s IS NOT NULL");
    try expectParallelJoin("SELECT a.n, b.n FROM " ++ one_file ++ " AS a FULL JOIN (SELECT n * 2 AS n FROM " ++ ten_files ++ " WHERE n % 5 = 0) AS b ON a.n = b.n");
    // USING, a nested-loop join, NULL keys.
    try expectParallelJoin("SELECT n, a.s, b.s FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b USING (n) WHERE n % 100 = 1");
    try expectParallelJoin("SELECT a.n, b.n FROM " ++ ten_files ++ " AS a JOIN (SELECT n FROM " ++ one_file ++ " WHERE n < 3) AS b ON a.n < b.n + 2");
    try expectParallelJoin("SELECT a.n, b.n FROM " ++ ten_files ++ " AS a FULL JOIN " ++ one_file ++ " AS b ON a.s = b.s AND a.n = b.n WHERE a.n IS NULL OR a.n % 500 = 0");
    // Three joins, into partial aggregation and into operators after the gate.
    try expectParallelJoin("SELECT a.n % 7 AS k, count(*), sum(b.n), min(c.s), max(c.n) FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n JOIN " ++ one_file ++ " AS c ON b.n = c.n + 1 GROUP BY k");
    try expectParallelJoin("SELECT DISTINCT a.n % 13 AS k, b.n % 3 FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n");
    try expectParallelJoin("SELECT a.n, b.n FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n LIMIT 7 OFFSET 30000");
    // An empty build side: nothing below it is read.
    try expectSameAsSerial("SELECT count(*), sum(a.n) FROM " ++ ten_files ++ " AS a JOIN (SELECT n FROM " ++ one_file ++ " WHERE n + 0 < 0) AS b ON a.n = b.n");
    try expectSameAsSerial("SELECT a.n, b.n FROM " ++ ten_files ++ " AS a LEFT JOIN (SELECT n FROM " ++ one_file ++ " WHERE n + 0 < 0) AS b ON a.n = b.n WHERE a.n % 1000 = 0");
}

test "joins: the error of the earliest failing morsel across a join" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = "SELECT CASE WHEN a.n < 3000 THEN 1 / (a.n - 2999) ELSE CAST(b.s AS INTEGER) END FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n";
    const serial = try runWith(a, sql, .{ .io = testing.io, .threads = 1 });
    try testing.expect(std.mem.indexOf(u8, serial.failed.?, "division by zero") != null);
    for (0..10) |_| {
        const got = try runWith(a, sql, .{ .io = testing.io, .threads = 8 });
        try testing.expectEqualStrings(serial.failed.?, got.failed.?);
    }
}

test "joins: a small budget spills on several threads, with the rows of one thread" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill.testPath(a, &tmp, "spill");
    const Open = struct {
        fn available(_: *anyopaque) usize {
            return std.math.maxInt(usize);
        }
        fn refused(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const sorted = struct {
        fn sort(rows: []const []const u8) void {
            std.sort.pdq([]const u8, @constCast(rows), {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.less);
        }
    };
    const queries = [_][]const u8{
        "SELECT a.n, b.s FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n WHERE a.n % 7 = 1",
        "SELECT a.n, b.n, b.s FROM " ++ one_file ++ " AS a FULL JOIN (SELECT n + 2500 AS n, s FROM " ++ one_file ++ ") AS b ON a.n = b.n",
        "SELECT a.n, b.n FROM " ++ ten_files ++ " AS a LEFT JOIN " ++ one_file ++ " AS b ON a.n = b.n + 1 AND b.s IS NOT NULL WHERE a.n % 9 = 0",
        "SELECT a.n % 5 AS k, count(*), sum(c.n) FROM " ++ ten_files ++ " AS a JOIN " ++ one_file ++ " AS b ON a.n = b.n JOIN " ++ one_file ++ " AS c ON b.n = c.n GROUP BY k",
    };
    for (queries) |sql| {
        const want = try runWith(a, sql, .{ .io = testing.io, .threads = 1 });
        try testing.expect(want.failed == null);
        sorted.sort(want.rows);
        for ([_]usize{ 1, 64 * 1024 }) |budget| {
            var env: pipeline.Env = .{ .io = testing.io, .threads = 4 };
            env.spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = Open.available, .refused = Open.refused } };
            env.spill_budget = budget;
            const before = join_mod.test_freezes;
            const got = try runWith(a, sql, env);
            if (got.failed) |m| {
                std.debug.print("{s} failed: {s}\n", .{ sql, m });
                return error.TestUnexpectedResult;
            }
            try testing.expect(join_mod.test_freezes > before);
            sorted.sort(got.rows);
            try testing.expectEqual(want.rows.len, got.rows.len);
            for (want.rows, got.rows) |x, y| try testing.expectEqualStrings(x, y);
        }
    }
}

test "chains: what threads may run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { sql: []const u8, levels: ?usize };
    const cases = [_]Case{
        .{ .sql = "SELECT n FROM 'testdata/many_rows.parquet'", .levels = 0 },
        .{ .sql = "SELECT m FROM (SELECT n + 1 AS m FROM 'testdata/many_rows.parquet' WHERE n > 3) AS d", .levels = 1 },
        // A level with LIMIT, ORDER BY or aggregation below ends the chain.
        .{ .sql = "SELECT m FROM (SELECT n AS m FROM 'testdata/many_rows.parquet' LIMIT 3) AS d", .levels = null },
        .{ .sql = "SELECT m FROM (SELECT n AS m FROM 'testdata/many_rows.parquet' ORDER BY 1) AS d", .levels = null },
        .{ .sql = "SELECT c FROM (SELECT count(*) AS c FROM 'testdata/many_rows.parquet') AS d", .levels = null },
        // A subquery in a level below.
        .{ .sql = "SELECT m FROM (SELECT n + (SELECT 1) AS m FROM 'testdata/many_rows.parquet') AS d", .levels = null },
        .{ .sql = "SELECT 1", .levels = null },
        // Through joins: the left input's level and the probe.
        .{ .sql = "SELECT a.n FROM 'testdata/many_rows.parquet' AS a JOIN 'testdata/many_rows.parquet' AS b ON a.n = b.n", .levels = 2 },
        .{ .sql = "SELECT a.n FROM 'testdata/many_rows.parquet' AS a JOIN (SELECT n FROM 'testdata/many_rows.parquet' LIMIT 3) AS b ON a.n = b.n", .levels = 2 },
        // Not through a left input that aggregates, nor a LATERAL join.
        .{ .sql = "SELECT a.c FROM (SELECT count(*) AS c FROM 'testdata/many_rows.parquet') AS a JOIN 'testdata/many_rows.parquet' AS b ON a.c = b.n", .levels = null },
        .{ .sql = "SELECT b.m FROM 'testdata/many_rows.parquet' AS a, LATERAL (SELECT a.n + 1 AS m) AS b", .levels = null },
    };
    for (cases) |c| {
        var d: Diagnostic = .{ .arena = a };
        var failure: parser.Failure = .{};
        const statement = try parser.parse(a, c.sql, &failure);
        const plan = try binder.bind(a, .{ .io = testing.io }, c.sql, statement, &d);
        const chain = try chainOf(a, &plan.query);
        if (c.levels) |n| {
            try testing.expectEqual(n, chain.?.steps.len);
        } else try testing.expect(chain == null);
    }
}
