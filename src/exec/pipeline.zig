//! Push pipelines (design D3): a source pushes batches through a chain of
//! operators into a sink. A query is one pipeline: a source (`VALUES`, a
//! single row, a Parquet scan in `scan.zig`, or a table's segments, each
//! pushed as a batch over its own vectors), then per query level
//!
//!     filter → project (+ hidden sort keys) → [distinct] → [sort | top-N] → [offset/limit]
//!
//! (design D3 of zig-filters-sorting-limits). `DISTINCT ON` (design D4 of
//! row-selection-conveniences) takes distinct's place without `ORDER BY`
//! and follows a full sort with it: `→ sort → distinct on → [offset/limit]`. A derived table does not
//! break the pipeline: its last operator pushes into the first one of the
//! query around it. A grouped level (design D3 of zig-aggregation) runs as
//!
//!     filter → aggregate   ...source done...   aggregate.finish →
//!         HAVING → project (+ hidden sort keys) → [distinct] → [sort | top-N] → [offset/limit]
//!
//! A level with window functions (design D5 of zig-window-functions) runs
//!
//!     filter → [aggregate → HAVING] → project(window inputs) → window
//!         ...source done...   window.finish → [QUALIFY] → project → [distinct] → [sort | top-N] → [offset/limit]
//!
//! A join source (design D5 of zig-joins) runs its right input into the
//! join's build side first, then pushes its left input through the join
//! into the level.
//!
//! A CTE source (design D4 of zig-ctes-subqueries) runs the CTE's query in
//! place when it is inlined, or pushes the rows its first run kept when
//! it is materialized. Subqueries in expressions run through the
//! statement's `subquery.Runner`, as pipelines of their own, when an
//! expression first needs them.
//!
//! A recursive CTE's source (design D5 of recursive-ctes) runs its
//! starting part once, then its recursive part again and again, each run
//! reading the rows the previous one added (a `.working` source, the
//! runner's working table of the CTE's slot), until a run adds none or the
//! run limit (`Env.recursion_limit`) is reached:
//!
//!     starting part ─┐
//!     recursive part ┴→ [distinct, UNION] → rounds (copy as next working table) → level
//!
//! Rows go downstream in the push that made them, so a `stop` ends the
//! recursion. Before each run, the CTEs materialized and the build sides
//! kept inside the recursive part are reset; its pipelines allocate from
//! an arena reset per run.
//!
//! Sort, hash aggregation, the window and the join's build side are the breakers: sinks for their input whose
//! `finish` pushes their rows on once the source has ended.
//!
//! Every push returns a `Flow`: `stop` once a `LIMIT` has its rows. Each
//! operator passes it upstream, and sources stop producing (the Parquet scan
//! before its next row group or file).
//!
//! A statement can be cancelled (design D2 of statement-cancellation):
//! every stage, the statement's sink and each run of a recursive part
//! check its token (`Env.cancel`) and fail with `cancelled`.
//!
//! Memory: each stage has an arena that is reset (keeping its capacity) at
//! the start of every batch, so working vectors are reused across batches.
//! A batch pushed downstream is valid only during the push; sinks copy what
//! they keep. Sort, distinct and aggregation hold their rows in the
//! allocator given to `run` (the session's accounting allocator).
const std = @import("std");
const types = @import("../types.zig");
const parquet = @import("../parquet.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const scan = @import("scan.zig");
const stored = @import("stored.zig");
const sort_mod = @import("sort.zig");
const spill_mod = @import("spill.zig");
const cache_mod = @import("cache.zig");
const distinct_mod = @import("distinct.zig");
const aggregate_mod = @import("aggregate.zig");
const join_mod = @import("join.zig");
const window_mod = @import("window.zig");
const setop_mod = @import("setop.zig");
const subquery = @import("subquery.zig");
const hash = @import("hash.zig");
const table_mod = @import("table.zig");
const generate = @import("generate.zig");
const parallel = @import("parallel.zig");
const cancel_mod = @import("cancel.zig");
const profile_mod = @import("profile.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Diagnostic = types.Diagnostic;

pub const Error = eval_mod.Error;
pub const Sink = vector.Sink;
pub const Flow = vector.Flow;

/// What execution needs from outside: file access for Parquet scans
/// (design D4 of zig-parquet-file-sets).
pub const Env = struct {
    io: std.Io,
    /// The statement's time zone (design D5 of time-zones).
    time_zone: types.Zone = .utc,
    /// Zone names for zones computed per row; without them only `UTC`,
    /// `Z` and offsets exist.
    zones: ?*types.Zones = null,
    /// The dictionary for Brotli pages (design D2 of parquet-writers);
    /// without it a Brotli page fails with `internal`.
    brotli: ?*parquet.brotli.Dictionary = null,
    /// The most runs of a recursive CTE's recursive part (design D5 of
    /// recursive-ctes); lowered by unit tests, a setting in step 12.
    recursion_limit: u64 = default_recursion_limit,
    /// Spilling of sorts, aggregation, `DISTINCT` and set operations
    /// (design D7 of sort-spills, D2 of aggregation-spills); null: none.
    spill: ?spill_mod.Spill = null,
    /// Tests: every hash operator's and sort's budget instead of half of
    /// what the gauge says.
    spill_budget: ?usize = null,
    /// The table byte cache that table scans read through (change
    /// table-byte-cache); null: none.
    cache: ?*cache_mod.Cache = null,
    /// The most threads a query uses (design D2 of parallel-scans).
    threads: u32 = 1,
    /// The rows of held table segments one morsel takes (design D3 of
    /// parallel-scans); tests lower it.
    morsel_rows: u32 = default_morsel_rows,
    /// The memory limit's gauge, whenever a limit is set: writers keep
    /// fewer blocks in flight when it leaves little (design D3 of
    /// parallel-writes); null: no limit.
    gauge: ?spill_mod.Gauge = null,
    /// The statement's cancellation token (design D1 of
    /// statement-cancellation), checked between batches; null: never
    /// cancelled.
    cancel: ?*cancel_mod.Cancel = null,
    /// The counters of `EXPLAIN ANALYZE` (design D3 of explain); null:
    /// none, and no operator is measured.
    profile: ?*profile_mod.Profile = null,
};

pub const default_recursion_limit: u64 = 1_000_000;

/// As many rows as a row group of a table's data file.
pub const default_morsel_rows: u32 = 122_880;

/// What every query of a statement runs with.
pub const Exec = struct {
    gpa: std.mem.Allocator,
    env: Env,
    /// The statement's SQL text, which spans point into.
    text: []const u8,
    d: *Diagnostic,
    runner: *subquery.Runner,

    /// An expression context over `arena`.
    pub fn context(x: *const Exec, arena: std.mem.Allocator) eval_mod.Context {
        return .{ .arena = arena, .d = x.d, .text = x.text, .subqueries = x.runner.access(), .tz = x.tz() };
    }

    /// What a hash operator needs to spill; null when the session does
    /// not spill (design D2 of aggregation-spills).
    pub fn spilling(x: *const Exec) ?spill_mod.Spilling {
        const sp = x.env.spill orelse return null;
        return .{ .io = x.env.io, .spill = sp, .d = x.d, .budget = x.env.spill_budget };
    }

    /// Fails with `cancelled` when the statement should stop (design D2
    /// of statement-cancellation).
    pub fn check(x: *const Exec) Error!void {
        if (x.env.cancel) |c| try c.check(x.d);
    }

    /// The counter of `op` at `at` when profiling (design D3 of explain).
    pub fn counter(x: *const Exec, at: *const anyopaque, op: profile_mod.Op) error{OutOfMemory}!?*profile_mod.Counter {
        const p = x.env.profile orelse return null;
        return try p.counter(at, op);
    }

    /// A time to measure from: 0 without a profile.
    pub fn start(x: *const Exec) u64 {
        const p = x.env.profile orelse return 0;
        return p.now();
    }

    /// Adds the time since `t` to `c` when profiling.
    pub fn since(x: *const Exec, c: ?*profile_mod.Counter, t: u64) void {
        const p = x.env.profile orelse return;
        p.since(c, t);
    }

    /// The statement's zone and the zones to look names up in.
    pub fn tz(x: *const Exec) types.timezone.Context {
        return .{ .zone = x.env.time_zone, .zones = x.env.zones };
    }
};

/// Runs `plan`, pushing its result batches into `sink`. On error the sink
/// may have received some batches; callers discard them.
pub fn run(gpa: std.mem.Allocator, env: Env, plan: *const bound.Plan, d: *Diagnostic, sink: Sink) Error!void {
    var runner = try subquery.Runner.init(gpa, plan);
    defer runner.deinit();
    const x: Exec = .{ .gpa = gpa, .env = env, .text = plan.text, .d = d, .runner = &runner };
    runner.exec = &x;
    // The statement's plan is the first one run (design D5 of explain).
    if (env.profile) |p| {
        if (p.plan == null) {
            p.plan = plan.*;
            p.root = &plan.query;
        }
    }
    if (env.cancel == null) return runQuery(&x, &plan.query, sink);
    var checked: Checked = .{ .x = &x, .downstream = sink };
    return runQuery(&x, &plan.query, checked.asSink());
}

/// The statement's sink behind a check (design D2 of
/// statement-cancellation): before each batch, and when the sink says
/// `stop`, so that a consumer stopped by the deadline fails the statement
/// instead of ending it with fewer rows.
const Checked = struct {
    x: *const Exec,
    downstream: Sink,

    fn asSink(c: *Checked) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Checked = @ptrCast(@alignCast(ctx));
        try c.x.check();
        // The rows of `information_schema.queries` (design D2 of
        // sessions-and-kill).
        if (c.x.env.cancel) |token| _ = token.rows.fetchAdd(batch.len, .monotonic);
        const flow = try c.downstream.send(batch);
        if (flow == .stop) try c.x.check();
        return flow;
    }
};

/// Runs one query of the statement (also a subquery's or a CTE's). With
/// `Env.profile`, every connection between its operators goes through a
/// `profile.Edge` (design D3 of explain).
pub fn runQuery(x: *const Exec, q: *const bound.Query, downstream: Sink) Error!void {
    const gpa = x.gpa;
    const pr = x.env.profile;
    const limit = try countValue(x, q.limit, "LIMIT");
    const offset = (try countValue(x, q.offset, "OFFSET")) orelse 0;

    // The edges between the operators (unused without a profile).
    var e_limit: profile_mod.Edge = undefined;
    var e_don: profile_mod.Edge = undefined;
    var e_sort: profile_mod.Edge = undefined;
    var e_distinct: profile_mod.Edge = undefined;
    var e_final: profile_mod.Edge = undefined;
    var e_expand: profile_mod.Edge = undefined;
    var e_post: profile_mod.Edge = undefined;
    var e_window: profile_mod.Edge = undefined;
    var e_stage: profile_mod.Edge = undefined;
    var e_source: profile_mod.Edge = undefined;
    var e_cte: profile_mod.Edge = undefined;
    var e_top_down: profile_mod.Edge = undefined;
    var e_top_stage: profile_mod.Edge = undefined;
    var e_top_aggregate: profile_mod.Edge = undefined;
    const has_limit = limit != null or offset > 0;
    const c_limit = if (has_limit) try x.counter(q, .limit) else null;
    const c_don = if (q.distinct_on.len > 0) try x.counter(q, .distinct_on) else null;
    const c_sort = if (q.order.len > 0) try x.counter(q, .sort) else null;
    const c_distinct = if (q.distinct) try x.counter(q, .distinct) else null;
    const c_final = if (q.unnest != null) try x.counter(q, .final) else null;
    const c_expand = if (q.unnest != null) try x.counter(q, .expand) else null;
    const c_post = if (q.window != null) try x.counter(q, .post) else null;
    const c_window = if (q.window != null) try x.counter(q, .window) else null;
    const c_stage = try x.counter(q, .stage);
    const c_aggregate = if (q.aggregation != null) try x.counter(q, .aggregate) else null;

    var limit_stage: Limit = .{ .arena = .init(gpa), .key_arena = .init(gpa), .downstream = profile_mod.wrap(pr, &e_limit, c_limit, null, downstream), .limit = limit, .offset = offset, .groups = q.limit_groups };
    defer {
        limit_stage.arena.deinit();
        limit_stage.key_arena.deinit();
    }
    const tail = if (has_limit) limit_stage.asSink() else downstream;
    const tail_c = if (has_limit) c_limit else null;

    const projected = try gpa.alloc(types.SqlType, q.projections.len);
    defer gpa.free(projected);
    for (projected, q.projections) |*t, p| t.* = p.type;

    // DISTINCT ON (design D4 of row-selection-conveniences): its keys
    // decide, its hidden keys are dropped; after the sort when there is
    // ORDER BY, so the first row per key in ORDER BY order is kept.
    var distinct_on: ?distinct_mod.Distinct = null;
    defer if (distinct_on) |*di| di.deinit();
    const on_types = try gpa.alloc(types.SqlType, q.distinct_on.len);
    defer gpa.free(on_types);
    for (on_types, q.distinct_on) |*t, k| t.* = projected[k];
    var after_sort = tail;
    var after_sort_c = tail_c;
    if (q.distinct_on.len > 0 and q.order.len > 0) {
        distinct_on = .initOn(gpa, on_types, q.distinct_on, q.columns.len, profile_mod.wrap(pr, &e_don, c_don, tail_c, tail));
        after_sort = distinct_on.?.sink();
        after_sort_c = c_don;
    }

    var sort: ?sort_mod.Sort = null;
    defer if (sort) |*so| so.deinit();
    var head = after_sort;
    var head_c = after_sort_c;
    if (q.order.len > 0) {
        // Top-N keeps limit + offset rows; without a limit, every row.
        // With a limit per group (design D8 of zig-correlated-subqueries)
        // or DISTINCT ON, every row; under DISTINCT ON the sort passes on
        // every projection.
        const keep: ?u64 = if (q.limit_groups > 0 or q.distinct_on.len > 0) null else if (limit) |n| std.math.add(u64, n, offset) catch null else null;
        sort = try .init(gpa, projected, q.order, if (q.distinct_on.len > 0) projected.len else q.columns.len, keep);
        if (x.env.spill) |sp| sort.?.spilling = .{ .io = x.env.io, .spill = sp, .d = x.d, .budget = x.env.spill_budget };
        if (x.env.threads > 1) sort.?.workers = parallel.workersOf(x);
        head = sort.?.sink();
        head_c = c_sort;
    } else if (q.distinct_on.len > 0) {
        // Without ORDER BY the order of the groups is free, so it spills
        // (design D4 of aggregation-spills).
        distinct_on = .initOn(gpa, on_types, q.distinct_on, q.columns.len, profile_mod.wrap(pr, &e_don, c_don, tail_c, tail));
        distinct_on.?.spilling = x.spilling();
        head = distinct_on.?.sink();
        head_c = c_don;
    }
    const sort_out = profile_mod.wrap(pr, &e_sort, c_sort, after_sort_c, after_sort);
    var distinct: ?distinct_mod.Distinct = null;
    defer if (distinct) |*di| di.deinit();
    if (q.distinct) {
        // Only the output columns decide; hidden sort keys travel along
        // (design D6 of set-operations).
        distinct = .init(gpa, projected[0..q.columns.len], profile_mod.wrap(pr, &e_distinct, c_distinct, head_c, head));
        distinct.?.spilling = x.spilling();
        head = distinct.?.sink();
        head_c = c_distinct;
    }

    // Without grouping: filter and projection. With grouping: the filter
    // runs in the aggregate, HAVING and projection after it. With a
    // window (design D5 of zig-window-functions): filter or HAVING and the
    // window's inputs, the window, then the projections.
    // QUALIFY filters the window's rows before the projections.
    // Select-list unnest (design D3 of unnest-and-series): the level
    // projects the expansion's inputs, the expansion repeats the rows, and
    // the projections run over its row.
    var final: Stage = .{ .arena = .init(gpa), .filter = null, .projections = q.projections, .x = x, .downstream = profile_mod.wrap(pr, &e_final, c_final, head_c, head) };
    defer final.arena.deinit();
    var expand: ?generate.Expand = null;
    defer if (expand) |*ex| ex.deinit();
    var level_projections = q.projections;
    var projected_head = head;
    var projected_c = head_c;
    const expanded = try gpa.alloc(types.SqlType, if (q.unnest) |u| u.inputs.len else 0);
    defer gpa.free(expanded);
    if (q.unnest) |u| {
        for (expanded, u.inputs, 0..) |*t, e, i| t.* = if (i < u.lists and e.type == .list) e.type.list.* else e.type;
        expand = .init(gpa, expanded, u.lists, profile_mod.wrap(pr, &e_expand, c_expand, c_final, final.asSink()));
        level_projections = u.inputs;
        projected_head = expand.?.sink();
        projected_c = c_expand;
    }
    var post: Stage = .{ .arena = .init(gpa), .filter = q.qualify, .projections = level_projections, .x = x, .downstream = profile_mod.wrap(pr, &e_post, c_post, projected_c, projected_head) };
    defer post.arena.deinit();
    var window: ?window_mod.Window = null;
    defer if (window) |*wi| wi.deinit();
    if (q.window) |w| {
        window = try window_mod.Window.init(gpa, w, x.text, x.d, x.runner.access(), x.tz());
        window.?.spilling = x.spilling();
        if (x.env.threads > 1) window.?.workers = parallel.workersOf(x);
    }
    const stage_down = if (window) |*wi| wi.sink() else projected_head;
    const stage_down_c = if (window != null) c_window else projected_c;
    var stage: Stage = .{
        .arena = .init(gpa),
        .filter = if (q.aggregation != null) q.having else q.filter,
        .projections = if (q.window) |w| w.inputs else level_projections,
        .x = x,
        .downstream = profile_mod.wrap(pr, &e_stage, c_stage, stage_down_c, stage_down),
    };
    defer stage.arena.deinit();
    var aggregate: ?aggregate_mod.Aggregate = null;
    defer if (aggregate) |*ag| ag.deinit();
    var sink = stage.asSink();
    var sink_c = c_stage;
    if (q.aggregation) |g| {
        aggregate = try aggregate_mod.Aggregate.init(gpa, g, q.filter, x.text, x.d, x.runner.access());
        aggregate.?.tz = x.tz();
        aggregate.?.spilling = x.spilling();
        sink = aggregate.?.sink();
        sink_c = c_aggregate;
    }
    // A source that threads can read runs as a parallel region (design
    // D4 of parallel-scans); otherwise on this thread. When the stage
    // feeds the level's DISTINCT, threads drop repeats first (design D1 of
    // parallel-distinct).
    var top: parallel.Top = .{ .stage = &stage, .aggregate = if (aggregate) |*ag| ag else null };
    if (pr != null) {
        // The region's threads count the stage's rows themselves; what
        // reaches the level's operators is their input (design D3 of
        // explain).
        top.downstream = profile_mod.wrap(pr, &e_top_down, null, stage_down_c, stage_down);
        top.stage_entry = profile_mod.wrap(pr, &e_top_stage, null, c_stage, stage.asSink());
        if (aggregate) |*ag| top.aggregate_entry = profile_mod.wrap(pr, &e_top_aggregate, null, c_aggregate, ag.sink());
    }
    if (q.aggregation == null and q.window == null and q.unnest == null) {
        // The stage feeds the sort: threads sort their rows themselves
        // (design D3 of parallel-sort-and-window).
        if (!q.distinct) if (sort) |*so| {
            top.sort = so;
        };
        if (q.distinct) {
            top.distinct = .{ .key_types = projected[0..q.columns.len], .key_columns = &.{} };
        } else if (q.distinct_on.len > 0 and q.order.len == 0) {
            top.distinct = .{ .key_types = on_types, .key_columns = q.distinct_on };
        }
    }
    // The source's counter: a leaf source's own, a CTE's (design D3 of
    // explain); a source that is a query of its own has its operators'.
    const source_c: ?*profile_mod.Counter = switch (q.source) {
        .one_row, .values, .parquet, .table, .domain, .working, .generate => try x.counter(q, .scan),
        .cte => |c| try x.counter(c, .cte),
        .query, .join, .set_operation, .recursive => null,
    };
    const source_sink = profile_mod.wrap(pr, &e_source, source_c, sink_c, sink);
    const leaf_start = x.start();
    if (!try parallel.tryRun(x, q, top)) {
        switch (q.source) {
            .one_row => {
                const batch: Batch = .{ .len = 1, .columns = &.{} };
                _ = try source_sink.send(&batch);
            },
            .values => |rows| try pushValues(x, rows, q.source_types, source_sink),
            .query => |inner| try runQuery(x, inner, source_sink),
            .parquet => |p| try scan.push(gpa, .{ .io = x.env.io }, p, q.source_types, q.filter, x.tz(), x.env.brotli, x.d, source_sink),
            .table => |table_scan| {
                // Each held segment as a batch over its own vectors (design D3
                // of in-memory-tables): operators never write into input
                // batches. Stored rows are read from their files (design D3 of
                // tables-from-files); with positions (DML), nothing is pruned.
                const version: *const table_mod.Version = @ptrCast(@alignCast(table_scan.version));
                try stored.push(gpa, version, .{ .read = table_scan.read, .filter = q.filter, .positions = table_scan.positions, .tz = x.tz(), .cache = x.env.cache }, x.d, source_sink);
            },
            .join => |j| try runJoin(x, j, source_sink),
            .domain => |slot| _ = try source_sink.send(try x.runner.domain(slot)),
            .cte => |c| if (c.materialize) {
                for (try x.runner.cteRows(c)) |*batch| {
                    if (try source_sink.send(batch) == .stop) break;
                }
            } else try runQuery(x, c.query, profile_mod.wrap(pr, &e_cte, null, source_c, source_sink)),
            .set_operation => |so| try runSetOperation(x, q, so, top, source_sink),
            .recursive => |r| try runRecursive(x, r, source_sink),
            .working => |slot| for (try x.runner.workingRows(slot)) |*batch| {
                if (try source_sink.send(batch) == .stop) break;
            },
            .generate => |g| {
                const ctx = x.context(gpa);
                const domain = if (g.domain) |slot| try x.runner.domain(slot) else null;
                try generate.push(gpa, &ctx, g, domain, q.source_types, source_sink);
            },
        }
        // A leaf source's own time is the whole push minus what it pushed
        // into (the edge counted that); an inlined CTE's is its edges'.
        if (q.source != .cte or q.source.cte.materialize) x.since(source_c, leaf_start);
    }
    if (aggregate) |*ag| {
        var e_aggregate_out: profile_mod.Edge = undefined;
        const t = x.start();
        try ag.finish(profile_mod.wrap(pr, &e_aggregate_out, c_aggregate, c_stage, stage.asSink()));
        x.since(c_aggregate, t);
    }
    if (window) |*wi| {
        const t = x.start();
        try wi.finish(profile_mod.wrap(pr, &e_window, c_window, c_post, post.asSink()));
        x.since(c_window, t);
    }
    // Spilled rows of DISTINCT come after everything above has ended.
    if (distinct) |*di| {
        const t = x.start();
        try di.finish();
        x.since(c_distinct, t);
    }
    if (q.order.len == 0) if (distinct_on) |*di| {
        const t = x.start();
        try di.finish();
        x.since(c_don, t);
    };
    if (sort) |*so| {
        const t = x.start();
        try so.finish(sort_out);
        x.since(c_sort, t);
    }
}

/// Runs a set operation (design D7 of set-operations), the source of
/// level `q`: `UNION` runs both inputs into `sink` (the level's distinct
/// removes duplicates), stopping when it says `stop`; `INTERSECT` and
/// `EXCEPT` run the right input into the operator's build side, then the
/// left one through it. Operands threads can read run as parallel
/// regions that end in `q`'s first stage (`top`), the probe of
/// `INTERSECT` and `EXCEPT` without `ALL` on every thread (design D2, D3
/// of parallel-distinct).
fn runSetOperation(x: *const Exec, q: *const bound.Query, so: *const bound.SetOperation, top: parallel.Top, sink_in: Sink) Error!void {
    const pr = x.env.profile;
    const c_setop = try x.counter(so, .setop);
    var e_out: profile_mod.Edge = undefined;
    var e_left: profile_mod.Edge = undefined;
    var e_right: profile_mod.Edge = undefined;
    const sink = profile_mod.wrap(pr, &e_out, c_setop, null, sink_in);
    if (so.op == .@"union") {
        var watch: StopWatch = .{ .downstream = sink };
        if (try parallel.tryRunOperand(x, q, so.left, null, top)) |stopped| {
            if (stopped) return;
        } else {
            try runQuery(x, so.left, profile_mod.wrap(pr, &e_left, null, c_setop, watch.asSink()));
            if (watch.stopped) return;
        }
        if (try parallel.tryRunOperand(x, q, so.right, null, top) == null) try runQuery(x, so.right, profile_mod.wrap(pr, &e_right, null, c_setop, watch.asSink()));
        return;
    }
    var op = setop_mod.SetOp.init(x.gpa, q.source_types, so.op, so.all, sink);
    defer op.deinit();
    op.spilling = x.spilling();
    op.counter = c_setop;
    try parallel.buildSetOp(x, so.right, &op);
    if (!op.probeNeeded()) return;
    if (!so.all and !op.frozen) {
        if (try parallel.tryRunOperand(x, q, so.left, &op, top) != null) return;
    }
    try runQuery(x, so.left, profile_mod.wrap(pr, &e_left, null, c_setop, op.probeSink()));
    const t = x.start();
    try op.finish();
    x.since(c_setop, t);
}

/// Runs a recursive CTE (design D5 of recursive-ctes): the starting part
/// once, then the recursive part with the rows the previous run added as
/// its working table, until a run adds none. Every row goes downstream in
/// the push that made it, so an inlined CTE stops when its reader says
/// `stop`. With `UNION`, one `Distinct` over all runs passes on only rows
/// not seen before.
fn runRecursive(x: *const Exec, r: *const bound.Recursive, sink_in: Sink) Error!void {
    const pr = x.env.profile;
    const c_rec = try x.counter(r, .recursive);
    var e_out: profile_mod.Edge = undefined;
    var e_in: profile_mod.Edge = undefined;
    const sink = profile_mod.wrap(pr, &e_out, c_rec, null, sink_in);
    const column_types = try x.gpa.alloc(types.SqlType, r.anchor.columns.len);
    defer x.gpa.free(column_types);
    for (column_types, r.anchor.columns) |*t, c| t.* = c.type;
    var rounds: Rounds = .{ .gpa = x.gpa, .downstream = sink, .arenas = .{ .init(x.gpa), .init(x.gpa) } };
    defer rounds.deinit();
    var head = rounds.asSink();
    var distinct: ?distinct_mod.Distinct = null;
    defer if (distinct) |*di| di.deinit();
    if (!r.all) {
        distinct = .init(x.gpa, column_types, head);
        head = distinct.?.sink();
    }
    head = profile_mod.wrap(pr, &e_in, null, c_rec, head);
    // An outer run of the same CTE (a recursive CTE inside its own
    // recursive part's subtree runs again per outer run) gets its working
    // table back.
    const saved = try x.runner.setWorking(r.slot, null);
    defer _ = x.runner.setWorking(r.slot, saved) catch {};
    try runQuery(x, r.anchor, head);
    // The recursive part's pipelines allocate from an arena that each run
    // resets: everything they hold is freed when the run ends, and a
    // million short runs do not each allocate and free their buffers.
    var step_arena = std.heap.ArenaAllocator.init(x.gpa);
    defer step_arena.deinit();
    var step_exec = x.*;
    step_exec.gpa = step_arena.allocator();
    // The arena is not safe for threads (design D4 of parallel-scans).
    step_exec.env.threads = 1;
    var runs: u64 = 0;
    while (!rounds.stopped and rounds.batches[rounds.next].items.len > 0) {
        try x.check();
        if (runs == x.env.recursion_limit) {
            return x.d.failHint(.execution, "recursive query \"{s}\" did not end after {d} runs of its recursive part", .{ r.name, runs }, "add a condition to its recursive part that stops it, e.g. WHERE n < 100", .{});
        }
        runs += 1;
        rounds.advance();
        _ = try x.runner.setWorking(r.slot, rounds.batches[rounds.next ^ 1].items);
        try x.runner.resetSlots(r.cte_slots, r.kept_builds);
        _ = step_arena.reset(.retain_capacity);
        try runQuery(&step_exec, r.step, head);
    }
}

/// The rows of a recursive CTE's current and next run: each batch pushed
/// is copied into the next run's arena and passed on. The two arenas
/// alternate, so memory holds two runs at a time.
const Rounds = struct {
    gpa: std.mem.Allocator,
    downstream: Sink,
    arenas: [2]std.heap.ArenaAllocator,
    batches: [2]std.ArrayList(Batch) = .{ .empty, .empty },
    /// The index of the run being filled; the other one is the working
    /// table being read.
    next: u1 = 0,
    stopped: bool = false,

    fn deinit(r: *Rounds) void {
        for (&r.arenas, &r.batches) |*a, *b| {
            a.deinit();
            b.deinit(r.gpa);
        }
    }

    fn asSink(r: *Rounds) Sink {
        return .{ .ctx = r, .push = push };
    }

    /// The run filled last becomes the working table; the one before it
    /// is freed and filled next.
    fn advance(r: *Rounds) void {
        r.next ^= 1;
        _ = r.arenas[r.next].reset(.retain_capacity);
        r.batches[r.next].clearRetainingCapacity();
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const r: *Rounds = @ptrCast(@alignCast(ctx));
        if (batch.len > 0) {
            try r.batches[r.next].append(r.gpa, try subquery.copyBatch(r.arenas[r.next].allocator(), batch));
        }
        const flow = try r.downstream.send(batch);
        if (flow == .stop) r.stopped = true;
        return flow;
    }
};

/// Passes batches on and remembers whether the downstream said `stop`.
const StopWatch = struct {
    downstream: Sink,
    stopped: bool = false,

    fn asSink(w: *StopWatch) Sink {
        return .{ .ctx = w, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const w: *StopWatch = @ptrCast(@alignCast(ctx));
        const flow = try w.downstream.send(batch);
        if (flow == .stop) w.stopped = true;
        return flow;
    }
};

/// Runs a join source (design D5 of zig-joins): the right input into the
/// join's build side, then the left input through its probe side into
/// `sink`, then the unmatched build rows of right and full joins.
fn runJoin(x: *const Exec, j: *const bound.Join, sink_in: Sink) Error!void {
    const pr = x.env.profile;
    const c_join = try x.counter(j, .join);
    var e_out: profile_mod.Edge = undefined;
    var e_build: profile_mod.Edge = undefined;
    var e_probe: profile_mod.Edge = undefined;
    const sink = profile_mod.wrap(pr, &e_out, c_join, null, sink_in);
    if (j.lateral) |slot| return runLateral(x, j, slot, sink, c_join);
    // A kept build side is filled by the first run only (design D8 of
    // zig-correlated-subqueries).
    const kept = if (j.keep_build) |slot| try x.runner.keptBuild(slot, j) else null;
    var op = try join_mod.Join.init(x.gpa, j, x.text, x.d, x.runner.access(), sink, kept);
    op.tz = x.tz();
    op.cancel = x.env.cancel;
    defer op.deinit();
    // Joins with keys and a build side of their own spill (design D1 of
    // join-spills).
    if (kept == null and j.left_keys.len > 0) op.spilling = x.spilling();
    if (!op.buildReady()) {
        // An own build side may be built by several threads (design D3
        // of parallel-joins).
        if (kept == null) try parallel.buildJoin(x, j, &op, c_join) else try runQuery(x, j.right, profile_mod.wrap(pr, &e_build, null, c_join, op.buildSink()));
        if (kept != null) {
            op.buildDone();
            x.runner.kept_fills += 1;
        }
    }
    try op.startProbe();
    if (op.probeNeeded()) try runQuery(x, j.left, profile_mod.wrap(pr, &e_probe, null, c_join, op.probeSink()));
    const t = x.start();
    try op.finish();
    x.since(c_join, t);
}

/// A LATERAL join (design D7 of zig-correlated-subqueries): per batch of
/// the left input, its distinct parameter tuples (the first `null_safe`
/// left keys) become the domain of the decorrelated right input, which
/// runs into a fresh build side; then the batch is probed.
fn runLateral(x: *const Exec, j: *const bound.Join, slot: u32, sink: Sink, c_join: ?*profile_mod.Counter) Error!void {
    var op = try join_mod.Join.init(x.gpa, j, x.text, x.d, x.runner.access(), sink, null);
    op.tz = x.tz();
    op.cancel = x.env.cancel;
    defer op.deinit();
    var dep: Dependent = .{ .x = x, .j = j, .slot = slot, .op = &op, .arena = .init(x.gpa), .counter = c_join };
    defer dep.arena.deinit();
    var e_probe: profile_mod.Edge = undefined;
    try runQuery(x, j.left, profile_mod.wrap(x.env.profile, &e_probe, null, c_join, dep.asSink()));
}

const Dependent = struct {
    x: *const Exec,
    j: *const bound.Join,
    slot: u32,
    op: *join_mod.Join,
    /// Per batch: the parameters and the domain.
    arena: std.heap.ArenaAllocator,
    counter: ?*profile_mod.Counter = null,

    fn asSink(dep: *Dependent) Sink {
        return .{ .ctx = dep, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const dep: *Dependent = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        _ = dep.arena.reset(.retain_capacity);
        const a = dep.arena.allocator();
        const x = dep.x;
        const ec = x.context(a);
        const p = dep.j.null_safe;
        const params = try a.alloc(Vector, p);
        const param_types = try a.alloc(types.SqlType, p);
        for (params, param_types, dep.j.left_keys[0..p]) |*v, *t, e| {
            v.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
            t.* = e.type;
        }
        var tuples = hash.GroupTable.init(x.gpa, param_types);
        defer tuples.deinit();
        const sel = try a.alloc(u16, batch.len);
        var fresh: u32 = 0;
        for (0..batch.len) |i| {
            if ((try tuples.findOrInsert(params, @intCast(i))).new) {
                sel[fresh] = @intCast(i);
                fresh += 1;
            }
        }
        try tuples.commit(params, sel[0..fresh]);
        const columns = try a.alloc(Vector, p);
        for (columns, params) |*dst, *src| dst.* = try eval_mod.gather(a, src, .{ .count = fresh, .sel = sel[0..fresh] });
        dep.op.b.reset();
        try x.runner.setDomain(dep.slot, .{ .len = fresh, .columns = columns });
        defer x.runner.domains[dep.slot] = null;
        // The right input runs inside the join's push: its time is its
        // operators', not the join's own (design D3 of explain).
        const t = x.start();
        try runQuery(x, dep.j.right, dep.op.buildSink());
        if (dep.counter) |c| _ = c.down_ns.fetchAdd(x.start() -| t, .monotonic);
        try dep.op.startProbe();
        return dep.op.probeSink().send(batch);
    }
};

/// The value of a `LIMIT` or `OFFSET` expression (constant, `BIGINT`);
/// null for none or NULL.
fn countValue(x: *const Exec, e: ?*const bound.Expr, clause: []const u8) Error!?u64 {
    const expr = e orelse return null;
    const d = x.d;
    var arena_state = std.heap.ArenaAllocator.init(x.gpa);
    defer arena_state.deinit();
    const ctx = x.context(arena_state.allocator());
    const one: Batch = .{ .len = 1, .columns = &.{} };
    const v = (try eval_mod.eval(&ctx, expr, &one, .{ .count = 1 })).get(0);
    return switch (v) {
        .null => null,
        .int => |i| if (i < 0)
            d.fail(.binding, "{s} must not be negative, not {d}", .{ clause, i })
        else
            @intCast(i),
        else => d.fail(.internal, "{s} is not a BIGINT", .{clause}),
    };
}

/// Evaluates the constant rows of a `VALUES` list and pushes them in
/// batches of at most `batch_size` rows.
fn pushValues(x: *const Exec, rows: []const []const *const bound.Expr, column_types: []const types.SqlType, sink: Sink) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(x.gpa);
    defer arena_state.deinit();
    const empty: Batch = .{ .len = 1, .columns = &.{} };
    var start: usize = 0;
    while (start < rows.len) {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const ctx = x.context(a);
        const end = @min(rows.len, start + vector.batch_size);
        const len: u32 = @intCast(end - start);
        const columns = try a.alloc(Vector, column_types.len);
        for (columns, column_types, 0..) |*col, t, c| {
            col.* = try Vector.init(a, t, len);
            for (rows[start..end], 0..) |row, i| {
                const v = try eval_mod.eval(&ctx, row[c], &empty, .{ .count = 1 });
                try col.set(a, @intCast(i), v.get(0));
            }
        }
        const batch: Batch = .{ .len = len, .columns = columns };
        if (try sink.send(&batch) == .stop) return;
        start = end;
    }
}

/// Filter and projection of one query level (after aggregation: `HAVING`
/// and projection over the grouped rows).
pub const Stage = struct {
    arena: std.heap.ArenaAllocator,
    filter: ?*const bound.Expr,
    projections: []const *const bound.Expr,
    x: *const Exec,
    downstream: Sink,

    pub fn asSink(s: *Stage) Sink {
        return .{ .ctx = s, .push = push };
    }

    fn push(ctx: *anyopaque, input: *const Batch) Error!Flow {
        const s: *Stage = @ptrCast(@alignCast(ctx));
        try s.x.check();
        _ = s.arena.reset(.retain_capacity);
        const a = s.arena.allocator();
        const ec = s.x.context(a);

        const rows = (try aggregate_mod.selectRows(&ec, s.filter, input)) orelse return .more;
        const columns = try a.alloc(Vector, s.projections.len);
        for (columns, s.projections) |*col, p| col.* = try eval_mod.eval(&ec, p, input, rows);
        const output: Batch = .{ .len = rows.count, .columns = columns };
        return s.downstream.send(&output);
    }
};

/// `OFFSET` and `LIMIT` of one query level: skips the first `offset` rows,
/// passes at most `limit` of the rest (cutting batches with a selection),
/// and returns `stop` once it has them (design D3).
const Limit = struct {
    arena: std.heap.ArenaAllocator,
    downstream: Sink,
    limit: ?u64,
    offset: u64,
    skipped: u64 = 0,
    passed: u64 = 0,
    /// Count per group of the first `groups` columns (design D8 of
    /// zig-correlated-subqueries): rows arrive sorted by them.
    groups: u32 = 0,
    /// The current group's key (one row per column), in `key_arena`.
    key: ?[]Vector = null,
    key_arena: std.heap.ArenaAllocator,

    fn asSink(l: *Limit) Sink {
        return .{ .ctx = l, .push = push };
    }

    fn done(l: *const Limit) bool {
        const n = l.limit orelse return false;
        return l.passed >= n;
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const l: *Limit = @ptrCast(@alignCast(ctx));
        if (l.groups > 0) return l.pushGrouped(batch);
        if (l.done()) return .stop;
        var start: u32 = 0;
        if (l.skipped < l.offset) {
            start = @intCast(@min(l.offset - l.skipped, batch.len));
            l.skipped += start;
        }
        if (start == batch.len) return .more;
        var take: u32 = batch.len - start;
        if (l.limit) |n| take = @intCast(@min(take, n - l.passed));
        l.passed += take;
        const flow = if (start == 0 and take == batch.len)
            try l.downstream.send(batch)
        else blk: {
            _ = l.arena.reset(.retain_capacity);
            const a = l.arena.allocator();
            const sel = try a.alloc(u16, take);
            for (sel, 0..) |*x, i| x.* = @intCast(start + i);
            const columns = try a.alloc(Vector, batch.columns.len);
            for (columns, batch.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, .{ .count = take, .sel = sel });
            const cut: Batch = .{ .len = take, .columns = columns };
            break :blk try l.downstream.send(&cut);
        };
        if (flow == .stop or l.done()) return .stop;
        return .more;
    }

    /// Per group: skips `offset` rows and passes at most `limit`; never
    /// stops the source, since a later group may follow.
    fn pushGrouped(l: *Limit, batch: *const Batch) Error!Flow {
        _ = l.arena.reset(.retain_capacity);
        const a = l.arena.allocator();
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        const keys = batch.columns[0..l.groups];
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            const same = if (l.key) |k| hash.equalRows(keys, i, k, 0) else false;
            if (!same) {
                _ = l.key_arena.reset(.retain_capacity);
                const ka = l.key_arena.allocator();
                const k = try ka.alloc(Vector, l.groups);
                for (k, keys) |*dst, *src| {
                    dst.* = try Vector.init(ka, src.type, 1);
                    try dst.set(ka, 0, src.get(i));
                }
                l.key = k;
                l.skipped = 0;
                l.passed = 0;
            }
            if (l.skipped < l.offset) {
                l.skipped += 1;
                continue;
            }
            if (l.done()) continue;
            l.passed += 1;
            sel[n] = @intCast(i);
            n += 1;
        }
        if (n == 0) return .more;
        const columns = try a.alloc(Vector, batch.columns.len);
        for (columns, batch.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, .{ .count = n, .sel = sel[0..n] });
        const cut: Batch = .{ .len = n, .columns = columns };
        return l.downstream.send(&cut);
    }
};

// Tests

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("../plan/binder.zig");

/// Collects batches as text rows; checks that pushed batches respect the
/// batch size.
const TextSink = struct {
    arena: std.mem.Allocator,
    types: []const bound.Column,
    rows: std.ArrayList([]const u8) = .empty,
    batches: usize = 0,

    fn asSink(t: *TextSink) Sink {
        return .{ .ctx = t, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const t: *TextSink = @ptrCast(@alignCast(ctx));
        t.batches += 1;
        std.debug.assert(batch.len <= vector.batch_size);
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            var line: std.ArrayList(u8) = .empty;
            for (batch.columns, t.types, 0..) |*col, c, ci| {
                if (ci > 0) try line.append(t.arena, ' ');
                const v = col.get(i);
                try line.appendSlice(t.arena, if (v == .null) "NULL" else try types.value.toText(t.arena, v, c.type, .utc));
            }
            try t.rows.append(t.arena, line.items);
        }
        return .more;
    }
};

const Run = struct {
    arena: std.heap.ArenaAllocator,
    sink: TextSink,
    d: Diagnostic,
    ok: bool,
};

fn runSql(r: *Run, sql: []const u8) !void {
    return runSqlIn(r, sql, .{ .io = testing.io });
}

fn runSqlIn(r: *Run, sql: []const u8, env: Env) !void {
    r.arena = .init(testing.allocator);
    const a = r.arena.allocator();
    r.d = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, &r.d);
    r.sink = .{ .arena = a, .types = plan.query.columns };
    r.ok = true;
    // The pipeline allocates from the testing allocator, so leaks fail the test.
    run(testing.allocator, env, &plan, &r.d, r.sink.asSink()) catch |err| switch (err) {
        error.Sql => r.ok = false,
        else => |e| return e,
    };
}

test "VALUES over more than one batch" {
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(testing.allocator);
    try sql.appendSlice(testing.allocator, "SELECT x * 2 FROM (VALUES ");
    const n = vector.batch_size + 500;
    for (0..n) |i| try sql.print(testing.allocator, "{s}({d})", .{ if (i == 0) "" else ", ", i });
    try sql.appendSlice(testing.allocator, ") AS t(x) WHERE x % 2 = 0");
    var r: Run = undefined;
    try runSql(&r, sql.items);
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual((n + vector.batch_size - 1) / vector.batch_size, r.sink.batches);
    try testing.expectEqual((n + 1) / 2, r.sink.rows.items.len);
    try testing.expectEqualStrings("0", r.sink.rows.items[0]);
    try testing.expectEqualStrings("4", r.sink.rows.items[1]);
}

test "single-row source, filter, projection, nested queries" {
    var r: Run = undefined;
    try runSql(&r, "SELECT 1 + 2 AS three, 'a' || 'b' AS s");
    try testing.expectEqualStrings("3 ab", r.sink.rows.items[0]);
    r.arena.deinit();

    try runSql(&r, "SELECT 1 AS x WHERE false");
    try testing.expectEqual(0, r.sink.rows.items.len);
    r.arena.deinit();

    try runSql(&r, "SELECT s.z * 10 AS w FROM (SELECT x + 1 AS z FROM (VALUES (1), (2), (3)) AS t(x) WHERE x <> 2) AS s");
    try testing.expectEqual(2, r.sink.rows.items.len);
    try testing.expectEqualStrings("20", r.sink.rows.items[0]);
    try testing.expectEqualStrings("40", r.sink.rows.items[1]);
    r.arena.deinit();

    try runSql(&r, "SELECT y, x FROM (VALUES (1, 'a string longer than twelve'), (2, NULL)) AS t(x, y)");
    try testing.expectEqualStrings("a string longer than twelve 1", r.sink.rows.items[0]);
    try testing.expectEqualStrings("NULL 2", r.sink.rows.items[1]);
    r.arena.deinit();
}

test "an error stops the pipeline" {
    var r: Run = undefined;
    try runSql(&r, "SELECT 10 / x AS q FROM (VALUES (5), (0), (2)) AS t(x)");
    defer r.arena.deinit();
    try testing.expect(!r.ok);
    try testing.expectEqual(types.Category.execution, r.d.category);
}

/// `SELECT <select> FROM (VALUES (0), (1), ... (n-1)) AS t(x) <rest>`.
fn runOverRange(r: *Run, select: []const u8, n: usize, rest: []const u8) !void {
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(testing.allocator);
    try sql.print(testing.allocator, "SELECT {s} FROM (VALUES ", .{select});
    for (0..n) |i| try sql.print(testing.allocator, "{s}({d})", .{ if (i == 0) "" else ", ", i });
    try sql.print(testing.allocator, ") AS t(x) {s}", .{rest});
    // The plan's text must outlive the run: keep it in the run's arena.
    const text = try std.heap.page_allocator.dupe(u8, sql.items);
    defer std.heap.page_allocator.free(text);
    try runSql(r, text);
}

test "aggregation: more groups than a batch, output in batches, no leaks" {
    var r: Run = undefined;
    // Group 0 gets three rows, the others two.
    const groups = 2098;
    const n = 2 * groups + 1;
    try runOverRange(&r, "x % 2098 AS k, count(*) AS c, min(x) AS lo, max(x), sum(x)", n, "GROUP BY x % 2098 ORDER BY 1");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual(groups, r.sink.rows.items.len);
    try testing.expectEqualStrings("0 3 0 4196 6294", r.sink.rows.items[0]);
    try testing.expectEqualStrings("2097 2 2097 4195 6292", r.sink.rows.items[groups - 1]);
}

test "aggregation: long string keys and min/max strings across batches" {
    var r: Run = undefined;
    const n = 2 * vector.batch_size + 7;
    try runOverRange(&r, "'a key longer than twelve bytes ' || (x % 3) AS k, count(*) AS c, min('value ' || x) AS lo, max('v' || x || ' with a long tail') AS hi", n, "GROUP BY k ORDER BY k");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual(3, r.sink.rows.items.len);
    const per = (n + 2) / 3;
    var expected: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "a key longer than twelve bytes 0 {d} value 0 v999 with a long tail", .{per}), r.sink.rows.items[0]);
    try testing.expect(std.mem.startsWith(u8, r.sink.rows.items[2], "a key longer than twelve bytes 2 "));
}

test "aggregation: DISTINCT per group across batches" {
    var r: Run = undefined;
    try runOverRange(&r, "x % 3 AS k, count(DISTINCT x % 10) AS d, sum(DISTINCT x % 10) AS s, count(x % 10) AS c", 3 * vector.batch_size, "GROUP BY k ORDER BY k");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual(3, r.sink.rows.items.len);
    var expected: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "0 10 45 {d}", .{vector.batch_size}), r.sink.rows.items[0]);
}

test "aggregation: a stop during finish ends the output; LIMIT without ORDER BY" {
    var r: Run = undefined;
    try runOverRange(&r, "x % 3000 AS k, count(*)", 3 * vector.batch_size, "GROUP BY k LIMIT 2");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual(2, r.sink.rows.items.len);
    try testing.expectEqual(1, r.sink.batches);
}

test "aggregation: one group without keys, also over no rows" {
    var r: Run = undefined;
    try runSql(&r, "SELECT count(*), count(x), sum(x), avg(x), min(x), max(x), sum(DISTINCT x) FROM (VALUES (1)) AS t(x) WHERE x > 5");
    try testing.expect(r.ok);
    try testing.expectEqual(1, r.sink.rows.items.len);
    try testing.expectEqualStrings("0 0 NULL NULL NULL NULL NULL", r.sink.rows.items[0]);
    r.arena.deinit();
    // With keys, no rows give no groups.
    try runSql(&r, "SELECT x, count(*) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY x");
    try testing.expect(r.ok);
    try testing.expectEqual(0, r.sink.rows.items.len);
    r.arena.deinit();
    // HAVING drops the one group.
    try runSql(&r, "SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING count(*) > 1");
    try testing.expectEqual(0, r.sink.rows.items.len);
    r.arena.deinit();
}

fn expectAggError(sql: []const u8, fragments: []const []const u8) !void {
    var r: Run = undefined;
    try runSql(&r, sql);
    defer r.arena.deinit();
    if (r.ok) {
        std.debug.print("expected an error for {s}\n", .{sql});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(types.Category.execution, r.d.category);
    for (fragments) |f| {
        if (std.mem.indexOf(u8, r.d.message, f) == null) {
            std.debug.print("'{s}' not in: {s}\n", .{ f, r.d.message });
            return error.TestUnexpectedResult;
        }
    }
}

fn expectAggRow(sql: []const u8, expected: []const u8) !void {
    var r: Run = undefined;
    try runSql(&r, sql);
    defer r.arena.deinit();
    if (!r.ok) {
        std.debug.print("{s} failed: {s}\n", .{ sql, r.d.message });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(1, r.sink.rows.items.len);
    try testing.expectEqualStrings(expected, r.sink.rows.items[0]);
}

test "aggregation kernels: overflow at the boundaries" {
    const max38 = "99999999999999999999999999999999999999";
    // DECIMAL(38,0) sums stay below 10^38 in magnitude.
    try expectAggRow("SELECT sum(x) FROM (VALUES (CAST('" ++ max38 ++ "' AS DECIMAL(38,0))), (0)) AS t(x)", max38);
    try expectAggError("SELECT sum(x) FROM (VALUES (CAST('" ++ max38 ++ "' AS DECIMAL(38,0))), (1)) AS t(x)", &.{ "overflow", "sum(x)", "DECIMAL(38,0)" });
    try expectAggError("SELECT sum(x) FROM (VALUES (CAST('-" ++ max38 ++ "' AS DECIMAL(38,0))), (-1)) AS t(x)", &.{ "overflow", "sum" });
    // BIGINT sums widen; INTEGER sums are BIGINT.
    try expectAggRow("SELECT sum(x), sum(-x) FROM (VALUES (9223372036854775807), (9223372036854775807)) AS t(x)", "18446744073709551614 -18446744073709551614");
    try expectAggRow("SELECT sum(CAST(x AS INTEGER)) FROM (VALUES (2147483647), (2147483647), (2147483647)) AS t(x)", "6442450941");
    // DOUBLE sums fail when they become infinite; NaN input passes through.
    try expectAggError("SELECT sum(x) FROM (VALUES (CAST('1e308' AS DOUBLE)), (CAST('1e308' AS DOUBLE))) AS t(x)", &.{ "overflow", "sum" });
    try expectAggError("SELECT avg(x) FROM (VALUES (CAST('-1e308' AS DOUBLE)), (CAST('-1e308' AS DOUBLE))) AS t(x)", &.{ "overflow", "avg" });
    try expectAggRow("SELECT sum(d), avg(d) FROM 'testdata/nan.parquet'", "NaN NaN");
    // An error leaves nothing behind (the run uses the testing allocator).
    try expectAggError("SELECT x, sum(10 / (x - 1)) FROM (VALUES (1), (2)) AS t(x) GROUP BY x", &.{"division by zero"});
}

test "aggregation kernels: -0.0, decimals, booleans, avg of decimals" {
    // -0.0 and 0.0 are one group; min/max keep the first of equal values.
    try expectAggRow("SELECT count(*), min(x), max(x) FROM (VALUES (CAST('-0' AS DOUBLE)), (CAST('0' AS DOUBLE))) AS t(x) GROUP BY x", "2 -0.0 -0.0");
    try expectAggRow("SELECT min(x), max(x), sum(x), avg(x) FROM (VALUES (1.25), (-3.50), (2)) AS t(x)", "-3.50 2.00 -0.25 -0.08333333333333333");
    try expectAggRow("SELECT min(b), max(b), count(b) FROM (VALUES (true), (NULL), (true)) AS t(b)", "true true 2");
    try expectAggRow("SELECT min(CAST(x AS INTEGER)), max(CAST(x AS INTEGER)) FROM (VALUES (-5), (7)) AS t(x)", "-5 7");
    try expectAggRow("SELECT min(NULL), max(NULL), count(NULL), sum(NULL) FROM (VALUES (1)) AS t(x)", "NULL NULL 0 NULL");
}

const functions = @import("../plan/functions.zig");
const abi = functions.abi;

/// A raw C-ABI aggregate: each state allocates 8 bytes from the host on
/// its first row; `destroy` frees them. `data` points to a `FakeMode`.
const FakeAggregate = struct {
    const Mode = enum { ok, fail_update, fail_finalize, fail_combine };

    fn mode(data: ?*anyopaque) Mode {
        return @as(*const Mode, @ptrCast(@alignCast(data.?))).*;
    }

    fn fail(ctx: *abi.Context, msg: []const u8) abi.Status {
        ctx.api.set_error(ctx, msg.ptr, msg.len);
        return .failed;
    }

    fn update(data: ?*anyopaque, ctx: *abi.Context, _: [*]const abi.ArrowArray, _: u32, rows: i64, states: [*]const *anyopaque) callconv(.c) abi.Status {
        for (states[0..@intCast(rows)]) |st| {
            const p: *?[*]u8 = @ptrCast(@alignCast(st));
            if (p.* == null) p.* = ctx.api.alloc(ctx, 8, 1) orelse return fail(ctx, "no memory");
        }
        if (mode(data) == .fail_update) return fail(ctx, "update broke");
        return .ok;
    }

    fn finalize(data: ?*anyopaque, ctx: *abi.Context, _: [*]const *anyopaque, count: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
        if (mode(data) == .fail_finalize) return fail(ctx, "finalize broke");
        // Every value NULL: views of zeros, a validity bitmap of zeros.
        const Static = struct {
            var views: [vector.batch_size]abi.View = std.mem.zeroes([vector.batch_size]abi.View);
            var validity: [vector.batch_size / 8 + 1]u8 = @splat(0);
            var sizes: [1]i64 = .{0};
            var buffers: [3]?*const anyopaque = .{ &validity, &views, &sizes };
            fn release(a: *abi.ArrowArray) callconv(.c) void {
                a.release = null;
            }
        };
        out.* = .{ .length = count, .null_count = count, .offset = 0, .n_buffers = 3, .n_children = 0, .buffers = &Static.buffers, .children = null, .dictionary = null, .release = Static.release, .private_data = null };
        return .ok;
    }

    /// A target without memory allocates it, as on its first row.
    fn combine(data: ?*anyopaque, ctx: *abi.Context, _: [*]const *const anyopaque, targets: [*]const *anyopaque, count: u64) callconv(.c) abi.Status {
        for (targets[0..@intCast(count)]) |st| {
            const p: *?[*]u8 = @ptrCast(@alignCast(st));
            if (p.* == null) p.* = ctx.api.alloc(ctx, 8, 1) orelse return fail(ctx, "no memory");
        }
        if (mode(data) == .fail_combine) return fail(ctx, "combine broke");
        return .ok;
    }

    fn destroy(_: ?*anyopaque, ctx: *abi.Context, states: [*]const *anyopaque, count: u64) callconv(.c) void {
        for (states[0..@intCast(count)]) |st| {
            const p: *?[*]u8 = @ptrCast(@alignCast(st));
            if (p.*) |m| ctx.api.free(ctx, m, 8, 1);
            p.* = null;
        }
    }

    const fns: abi.AggregateFns = .{ .state_size = @sizeOf(?[*]u8), .state_align = @alignOf(?[*]u8), .flags = 0, .init = null, .update = update, .finalize = finalize, .combine = combine, .destroy = destroy };
};

/// Binds `sql` with `registry` (plan and messages in `a`) and runs it on `gpa`.
fn runWith(a: std.mem.Allocator, gpa: std.mem.Allocator, registry: *const functions.Registry, sql: []const u8, d: *Diagnostic) !bool {
    d.* = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io, .functions = registry }, sql, statement, d);
    var sink: TextSink = .{ .arena = a, .types = plan.query.columns };
    run(gpa, .{ .io = testing.io }, &plan, d, sink.asSink()) catch |err| switch (err) {
        error.Sql => return false,
        else => |e| return e,
    };
    return true;
}

test "extension aggregates: destroy after success, update and finalize errors, out of memory" {
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var mode: FakeAggregate.Mode = .ok;
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "fake",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = FakeAggregate.fns },
        .data = &mode,
        .path = "fake.sdbx",
    }));
    const sql = "SELECT n % 3000 AS k, fake(s) FROM 'testdata/many_rows.parquet' GROUP BY k";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = undefined;
    // Every path frees the states' memory (testing allocator).
    try testing.expect(try runWith(a, testing.allocator, &registry, sql, &d));
    mode = .fail_update;
    try testing.expect(!try runWith(a, testing.allocator, &registry, sql, &d));
    try testing.expectEqualStrings("function fake failed: update broke", d.message);
    mode = .fail_finalize;
    try testing.expect(!try runWith(a, testing.allocator, &registry, sql, &d));
    try testing.expectEqualStrings("function fake failed: finalize broke", d.message);

    // Out of memory at every allocation of a grouped query with built-in,
    // DISTINCT and extension aggregates: an error, never a leak.
    mode = .ok;
    const all = "SELECT n % 50 AS k, count(*), sum(n), avg(n), min(s), max(s), count(DISTINCT s), fake(s) FROM 'testdata/many_rows.parquet' GROUP BY k HAVING count(*) > 0 ORDER BY k";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const ok = runWith(a, failing.allocator(), &registry, all, &d) catch |err| switch (err) {
            error.OutOfMemory => false,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(ok);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

test "extension aggregates in a correlated subquery: masked rows update no state" {
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var mode: FakeAggregate.Mode = .ok;
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "fake",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = FakeAggregate.fns },
        .data = &mode,
        .path = "fake.sdbx",
    }));
    // Outer rows from 2000 on have no match: their groups come from the
    // domain's left join only (mask), so they allocate nothing.
    const sql = "SELECT count(*), count((SELECT fake(b.s) FROM 'testdata/many_rows.parquet' AS b WHERE b.n = a.n + 3000)) FROM 'testdata/many_rows.parquet' AS a";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = undefined;
    try testing.expect(try runWith(a, testing.allocator, &registry, sql, &d));
    mode = .fail_finalize;
    try testing.expect(!try runWith(a, testing.allocator, &registry, sql, &d));
    try testing.expectEqualStrings("function fake failed: finalize broke", d.message);
}

test "grouping sets: more groups than a batch in every set, the empty set, a stop during finish" {
    var r: Run = undefined;
    // 4197 rows: 2098 (k, j) groups, 2098 k groups, one total.
    try runOverRange(&r, "x % 2098 AS k, x % 2 AS j, count(*) AS c, grouping(x % 2098, x % 2) AS g", 2 * 2098 + 1, "GROUP BY ROLLUP (k, j) ORDER BY g, k, j");
    try testing.expect(r.ok);
    try testing.expectEqual(2 * 2098 + 1, r.sink.rows.items.len);
    try testing.expect(r.sink.batches > 2);
    try testing.expectEqualStrings("0 0 3 0", r.sink.rows.items[0]);
    try testing.expectEqualStrings("2097 NULL 2 1", r.sink.rows.items[2 * 2098 - 1]);
    try testing.expectEqualStrings("NULL NULL 4197 3", r.sink.rows.items[2 * 2098]);
    r.arena.deinit();
    // Over no rows only the empty sets give rows, one each.
    try runSql(&r, "SELECT x, count(*), sum(x) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY GROUPING SETS ((x), (), ())");
    try testing.expect(r.ok);
    try testing.expectEqual(2, r.sink.rows.items.len);
    try testing.expectEqualStrings("NULL 0 NULL", r.sink.rows.items[1]);
    r.arena.deinit();
    // LIMIT stops the output inside the first set.
    try runOverRange(&r, "x % 3000 AS k, count(*)", 3 * vector.batch_size, "GROUP BY CUBE (k) LIMIT 2");
    try testing.expect(r.ok);
    try testing.expectEqual(2, r.sink.rows.items.len);
    try testing.expectEqual(1, r.sink.batches);
    r.arena.deinit();
}

test "grouping sets and FILTER with extension aggregates: every set's states destroyed, out of memory" {
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var mode: FakeAggregate.Mode = .ok;
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "fake",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = FakeAggregate.fns },
        .data = &mode,
        .path = "fake.sdbx",
    }));
    var counting: CountingAggregate.Data = .{};
    var counting_nulls_fns = CountingAggregate.fns;
    counting_nulls_fns.flags = abi.aggregate_receive_nulls;
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "counting_nulls",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = counting_nulls_fns },
        .data = &counting,
        .path = "counting.sdbx",
    }));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = undefined;
    // An aggregate that receives NULLs still sees only the rows that pass:
    // 2500 even n, 358 of them with a NULL s.
    try testing.expect(try runWith(a, testing.allocator, &registry, "SELECT counting_nulls(s) FILTER (WHERE n % 2 = 0) FROM 'testdata/many_rows.parquet'", &d));
    try testing.expectEqual(2500, counting.counts_read);

    const sql = "SELECT n % 50 AS k, n % 3 AS j, grouping(n % 50, n % 3), count(*) FILTER (WHERE n > 10), count(DISTINCT s) FILTER (WHERE n % 2 = 0), fake(s), fake(s) FILTER (WHERE n < 100) FROM 'testdata/many_rows.parquet' GROUP BY CUBE (k, j) ORDER BY 1, 2";
    try testing.expect(try runWith(a, testing.allocator, &registry, sql, &d));
    mode = .fail_finalize;
    try testing.expect(!try runWith(a, testing.allocator, &registry, sql, &d));
    try testing.expectEqualStrings("function fake failed: finalize broke", d.message);
    mode = .ok;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const ok = runWith(a, failing.allocator(), &registry, sql, &d) catch |err| switch (err) {
            error.OutOfMemory => false,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(ok);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

test "window: several batches, two specifications, output in batches" {
    var r: Run = undefined;
    const n = 2 * vector.batch_size + 7;
    try runOverRange(&r, "x, row_number() OVER (ORDER BY x DESC) AS rn, rank() OVER (PARTITION BY x % 3 ORDER BY x // 10) AS rk, dense_rank() OVER (PARTITION BY x % 3 ORDER BY x // 10) AS dr, count(*) OVER (PARTITION BY x % 3) AS c", n, "ORDER BY x");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual(n, r.sink.rows.items.len);
    var expected: [128]u8 = undefined;
    // x = 0: last in DESC order; first of its partition (x % 3 = 0).
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "0 {d} 1 1 {d}", .{ n, (n + 2) / 3 }), r.sink.rows.items[0]);
    // x = 12: partition 0 holds 0, 3, 6, 9 (x // 10 = 0), then 12 ranks 5th, dense 2nd.
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "12 {d} 5 2 {d}", .{ n - 12, (n + 2) / 3 }), r.sink.rows.items[12]);
    r.arena.deinit();

    // A stop while the window emits: LIMIT without ORDER BY.
    try runOverRange(&r, "x, row_number() OVER (ORDER BY x) AS rn", 3 * vector.batch_size, "LIMIT 2");
    try testing.expect(r.ok);
    try testing.expectEqual(2, r.sink.rows.items.len);
    try testing.expectEqual(1, r.sink.batches);
    r.arena.deinit();

    // No rows: no output, also for whole-partition aggregates.
    try runOverRange(&r, "count(*) OVER (), x", 10, "WHERE x > 100");
    try testing.expect(r.ok);
    try testing.expectEqual(0, r.sink.rows.items.len);
}

test "window: lag and lead over long strings across batches; offsets per row" {
    var r: Run = undefined;
    const n = 2 * vector.batch_size + 3;
    try runOverRange(&r, "x, lag('a string longer than twelve ' || x, 2048, 'none') OVER (ORDER BY x) AS p, lead(x, x % 3 - 1) OVER (PARTITION BY x % 2 ORDER BY x) AS q", n, "ORDER BY x");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    // lead with offset -1 in partition x % 2 = 0 is the previous even x.
    try testing.expectEqualStrings("0 none NULL", r.sink.rows.items[0]);
    try testing.expectEqualStrings("1 none 1", r.sink.rows.items[1]);
    try testing.expectEqualStrings("2 none 4", r.sink.rows.items[2]);
    try testing.expectEqualStrings("3 none 1", r.sink.rows.items[3]);
    var expected: [128]u8 = undefined;
    // x = 4098: x % 3 = 0, so the offset is -1: the even x before it.
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d} a string longer than twelve {d} {d}", .{ n - 1, n - 1 - 2048, n - 3 }), r.sink.rows.items[n - 1]);
}

test "window: aggregates over whole partitions and the default frame, DISTINCT, strings" {
    var r: Run = undefined;
    const n = 2 * vector.batch_size + 1;
    try runOverRange(&r, "x, sum(x) OVER (ORDER BY x // 2) AS s, count(DISTINCT x % 10) OVER (ORDER BY x) AS d, max('v' || x || ' with a long tail') OVER (PARTITION BY x % 2) AS m, avg(x) OVER (PARTITION BY x % 2 ORDER BY x NULLS FIRST) AS a", n, "ORDER BY x");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    // Peers (x // 2 equal) share the running sum: rows 0 and 1 both see 0 + 1.
    try testing.expectEqualStrings("0 1 1 v998 with a long tail 0.0", r.sink.rows.items[0]);
    try testing.expectEqualStrings("1 1 2 v999 with a long tail 1.0", r.sink.rows.items[1]);
    try testing.expectEqualStrings("2 6 3 v998 with a long tail 1.0", r.sink.rows.items[2]);
    var expected: [128]u8 = undefined;
    const last = n - 1;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d} {d} 10 v998 with a long tail {d}.0", .{ last, last * (last + 1) / 2, last / 2 }), r.sink.rows.items[last]);
}

/// A C-ABI aggregate that counts rows per state; `finalize` counts its
/// calls and adds up the counts it reads, and returns NULLs.
const CountingAggregate = struct {
    const Data = struct { finalize_calls: usize = 0, counts_read: i64 = 0 };

    fn update(_: ?*anyopaque, _: *abi.Context, _: [*]const abi.ArrowArray, _: u32, rows: i64, states: [*]const *anyopaque) callconv(.c) abi.Status {
        for (states[0..@intCast(rows)]) |st| {
            const p: *i64 = @ptrCast(@alignCast(st));
            p.* += 1;
        }
        return .ok;
    }

    fn finalize(data: ?*anyopaque, _: *abi.Context, states: [*]const *anyopaque, count: i64, out: *abi.ArrowArray) callconv(.c) abi.Status {
        const dt: *Data = @ptrCast(@alignCast(data.?));
        dt.finalize_calls += 1;
        for (states[0..@intCast(count)]) |st| dt.counts_read += @as(*const i64, @ptrCast(@alignCast(st))).*;
        return FakeAggregate.finalize(@ptrCast(@constCast(&FakeAggregate.Mode.ok)), undefined, states, count, out);
    }

    fn combine(_: ?*anyopaque, _: *abi.Context, sources: [*]const *const anyopaque, targets: [*]const *anyopaque, count: u64) callconv(.c) abi.Status {
        for (sources[0..@intCast(count)], targets[0..@intCast(count)]) |src, dst| {
            const t: *i64 = @ptrCast(@alignCast(dst));
            t.* += @as(*const i64, @ptrCast(@alignCast(src))).*;
        }
        return .ok;
    }

    fn destroy(_: ?*anyopaque, _: *abi.Context, _: [*]const *anyopaque, _: u64) callconv(.c) void {}

    const fns: abi.AggregateFns = .{ .state_size = @sizeOf(i64), .state_align = @alignOf(i64), .flags = 0, .init = null, .update = update, .finalize = finalize, .combine = combine, .destroy = destroy };
};

test "window: extension aggregates get finalize once per peer group, states kept" {
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var data: CountingAggregate.Data = .{};
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "counting",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = CountingAggregate.fns },
        .data = &data,
        .path = "counting.sdbx",
    }));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = undefined;
    // 5000 rows in 7 partitions; peers: equal n // 10 (10 rows each, 500 groups,
    // split over the partitions: every group of 10 falls into all 7).
    try testing.expect(try runWith(a, testing.allocator, &registry, "SELECT counting(CAST(n AS VARCHAR)) OVER (PARTITION BY n % 7 ORDER BY n // 10) FROM 'testdata/many_rows.parquet'", &d));
    // One call per peer group: (partition, n // 10) pairs.
    var groups: usize = 0;
    var running: i64 = 0;
    for (0..7) |p| {
        var count: i64 = 0;
        for (0..500) |g| {
            var in_group: i64 = 0;
            for (g * 10..g * 10 + 10) |v| {
                if (v % 7 == p) in_group += 1;
            }
            if (in_group == 0) continue;
            groups += 1;
            count += in_group;
            running += count;
        }
    }
    try testing.expectEqual(groups, data.finalize_calls);
    // Each call read the partition's running count: never reset, never doubled.
    try testing.expectEqual(running, data.counts_read);

    // Whole partitions: one finalize for all of them.
    data = .{};
    try testing.expect(try runWith(a, testing.allocator, &registry, "SELECT counting(CAST(n AS VARCHAR)) OVER (PARTITION BY n % 7) FROM 'testdata/many_rows.parquet'", &d));
    try testing.expectEqual(1, data.finalize_calls);
    try testing.expectEqual(5000, data.counts_read);
}

test "window: errors and out of memory leave nothing behind" {
    // An error in a window argument in a later batch (first stage).
    var r: Run = undefined;
    try runOverRange(&r, "sum(10 / (x - 3000)) OVER ()", 3 * vector.batch_size, "");
    try testing.expect(!r.ok);
    try testing.expectEqual(types.Category.execution, r.d.category);
    r.arena.deinit();
    // Overflow in a running sum (in finish).
    try expectAggError("SELECT sum(x) OVER (ORDER BY x) FROM (VALUES (CAST('1e308' AS DOUBLE)), (CAST('1e308' AS DOUBLE)), (1)) AS t(x)", &.{ "overflow", "sum" });

    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var mode: FakeAggregate.Mode = .ok;
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "fake",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = FakeAggregate.fns },
        .data = &mode,
        .path = "fake.sdbx",
    }));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = undefined;
    mode = .fail_finalize;
    try testing.expect(!try runWith(a, testing.allocator, &registry, "SELECT fake(s) OVER (ORDER BY n) FROM 'testdata/many_rows.parquet'", &d));
    try testing.expectEqualStrings("function fake failed: finalize broke", d.message);

    // Out of memory at every allocation: partitions, two specifications,
    // lag over strings, a DISTINCT window aggregate, an extension aggregate.
    mode = .ok;
    const all = "SELECT n, row_number() OVER (PARTITION BY n % 5 ORDER BY s), lag(s, 3, 'none') OVER (PARTITION BY n % 5 ORDER BY s), count(DISTINCT s) OVER (ORDER BY n // 100), fake(s) OVER (PARTITION BY n % 3) FROM 'testdata/many_rows.parquet' ORDER BY n LIMIT 10";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const ok = runWith(a, failing.allocator(), &registry, all, &d) catch |err| switch (err) {
            error.OutOfMemory => false,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(ok);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

/// A random frame clause with bounds in a valid order (and offsets below
/// `max_offset`).
fn randomFrame(buf: []u8, rnd: std.Random, max_offset: u32) ![]const u8 {
    const units = [_][]const u8{ "ROWS", "GROUPS", "RANGE" };
    const excludes = [_][]const u8{ "", " EXCLUDE CURRENT ROW", " EXCLUDE GROUP", " EXCLUDE TIES", " EXCLUDE NO OTHERS" };
    // Start: 0 UNBOUNDED PRECEDING, 1 n PRECEDING, 2 CURRENT ROW, 3 n FOLLOWING.
    const start = rnd.uintLessThan(u32, 4);
    // End: 1 n PRECEDING, 2 CURRENT ROW, 3 n FOLLOWING, 4 UNBOUNDED FOLLOWING; not before the start.
    const end = @max(@max(start, 1), rnd.uintLessThan(u32, 5));
    var sb: [2][32]u8 = undefined;
    const texts = [_][]const u8{
        "UNBOUNDED PRECEDING",
        try std.fmt.bufPrint(&sb[0], "{d} PRECEDING", .{rnd.uintLessThan(u32, max_offset)}),
        "CURRENT ROW",
        try std.fmt.bufPrint(&sb[1], "{d} FOLLOWING", .{rnd.uintLessThan(u32, max_offset)}),
        "UNBOUNDED FOLLOWING",
    };
    return std.fmt.bufPrint(buf, "{s} BETWEEN {s} AND {s}{s}", .{ units[rnd.uintLessThan(usize, 3)], texts[start], texts[end], excludes[rnd.uintLessThan(usize, excludes.len)] });
}

test "window: the segment tree agrees with recomputing every frame" {
    const aggregates = [_][]const u8{
        "count(*)",                                             "count(CASE WHEN x % 5 = 0 THEN NULL ELSE x END)",
        "sum(x)",                                               "sum(CAST(x AS INTEGER))",
        "sum(CAST(x AS DECIMAL(10,2)) / 4)",                    "sum(CAST(x AS DOUBLE) / 8)",
        "avg(x)",                                               "avg(CAST(x AS DECIMAL(10,2)))",
        "avg(CAST(x AS DOUBLE))",                               "min(x % 7)",
        "max(CAST(x AS DECIMAL(10,2)) / 3)",                    "min(CAST(x AS DOUBLE) / 8)",
        "max('value ' || (x * 7 % 13) || ' with a long tail')", "min('v' || x)",
        "max(x % 3 = 1)",                                       "min(NULL)",
    };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    defer window_mod.test_force_recompute = false;
    var select: std.ArrayList(u8) = .empty;
    defer select.deinit(testing.allocator);
    for (0..12) |_| {
        select.clearRetainingCapacity();
        try select.appendSlice(testing.allocator, "x");
        for (aggregates) |agg| {
            var fb: [160]u8 = undefined;
            try select.print(testing.allocator, ", {s} OVER (PARTITION BY x % 3 ORDER BY x // 4 {s})", .{ agg, try randomFrame(&fb, rnd, 12) });
        }
        // Four levels: 16^3 < 700 rows per... the tree spans all partitions.
        var tree: Run = undefined;
        window_mod.test_force_recompute = false;
        try runOverRange(&tree, select.items, 700, "ORDER BY x");
        defer tree.arena.deinit();
        var again: Run = undefined;
        window_mod.test_force_recompute = true;
        try runOverRange(&again, select.items, 700, "ORDER BY x");
        defer again.arena.deinit();
        if (!tree.ok or !again.ok) {
            std.debug.print("{s}: {s}{s}\n", .{ select.items, tree.d.message, again.d.message });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(tree.sink.rows.items.len, again.sink.rows.items.len);
        for (tree.sink.rows.items, again.sink.rows.items) |x, y| try testing.expectEqualStrings(y, x);
    }
}

test "window: DISTINCT over sliding frames across batches" {
    var r: Run = undefined;
    // Two batches and a few rows (of the default size).
    const n = 4103;
    try runOverRange(&r, "x, count(DISTINCT x % 10) OVER (ORDER BY x ROWS BETWEEN 4 PRECEDING AND 5 FOLLOWING) AS c, sum(DISTINCT x % 10) OVER (ORDER BY x ROWS BETWEEN 4 PRECEDING AND 5 FOLLOWING EXCLUDE CURRENT ROW) AS s, count(DISTINCT CASE WHEN x % 4 = 0 THEN NULL ELSE x % 4 END) OVER (ORDER BY x ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS d", n, "ORDER BY x");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    // Interior rows see ten consecutive values: every digit, the current one excluded from s.
    try testing.expectEqualStrings("0 6 15 2", r.sink.rows.items[0]);
    try testing.expectEqualStrings("2047 10 38 1", r.sink.rows.items[2047]);
    try testing.expectEqualStrings("2048 10 37 2", r.sink.rows.items[2048]);
    var expected: [64]u8 = undefined;
    // The last row: 4098..4102, digits 8, 9, 0, 1, 2; without its own 2.
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d} 5 {d} 0", .{ n - 1, 8 + 9 + 0 + 1 }), r.sink.rows.items[n - 1]);
}

test "window: value and distribution functions, IGNORE NULLS, across batches" {
    var r: Run = undefined;
    const n = 4103;
    // v is NULL where x % 3 = 0.
    const v = "CASE WHEN x % 3 = 0 THEN NULL ELSE x END";
    try runOverRange(&r, "x, first_value(x) OVER (ORDER BY x ROWS BETWEEN 2048 PRECEDING AND 1 PRECEDING) AS f, last_value(" ++ v ++ ") IGNORE NULLS OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND 1 FOLLOWING EXCLUDE GROUP) AS l, nth_value(" ++ v ++ ", 3) IGNORE NULLS OVER (ORDER BY x ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS t, lag(" ++ v ++ ", 1000) IGNORE NULLS OVER (ORDER BY x) AS g, lead(" ++ v ++ ", 2, -1) IGNORE NULLS OVER (ORDER BY x) AS h, ntile(3) OVER (PARTITION BY x % 2 ORDER BY x) AS b, cume_dist() OVER (ORDER BY x // 2) AS c", n, "ORDER BY x");
    defer r.arena.deinit();
    try testing.expect(r.ok);
    // x = 0: no row before; the last non-NULL up to x = 1, without x = 0, is 1;
    // the third non-NULL from 0 on is 4; no 1000th before; two non-NULLs on is 2.
    var expected: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "0 NULL 1 4 NULL 2 1 {d}", .{@as(f64, 2) / n}), r.sink.rows.items[0]);
    // x = 2049 (NULL: a multiple of 3): frame 1..2048; the last non-NULL
    // up to 2050 without 2049 is 2050; from 2049 on: 2050, 2051, 2053;
    // 1000 non-NULLs back span 549..2048, the first being 550; two on: 2051.
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "2049 1 2050 2053 550 2051 2 {d}", .{@as(f64, 2050) / n}), r.sink.rows.items[2049]);
    // The last row: n - 1 = 4102 (odd x: 2051 rows, the last in bucket 3).
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d} {d} 4100 NULL 2602 -1 3 1.0", .{ n - 1, n - 1 - 2048 }), r.sink.rows.items[n - 1]);
}

test "window frames: errors and out of memory leave nothing behind" {
    // Offsets are checked once, before any row is computed.
    try expectAggError("SELECT sum(x) OVER (ORDER BY x ROWS (SELECT -1) PRECEDING) FROM (VALUES (1)) AS t(x)", &.{ "frame starting offset", "negative" });
    try expectAggError("SELECT sum(x) OVER (ORDER BY x ROWS BETWEEN CURRENT ROW AND (SELECT NULL) FOLLOWING) FROM (VALUES (1)) AS t(x)", &.{ "frame ending offset", "NULL" });
    try expectAggError("SELECT nth_value(x, x - 1) OVER () FROM (VALUES (1)) AS t(x)", &.{ "nth_value", "greater than zero" });
    try expectAggError("SELECT ntile(x - 2) OVER () FROM (VALUES (1)) AS t(x)", &.{ "ntile", "greater than zero" });
    // Overflow in a sliding sum: while the tree is built, and in its combine.
    try expectAggError("SELECT sum(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE NO OTHERS) FROM (VALUES (CAST('1e308' AS DOUBLE)), (CAST('1e308' AS DOUBLE)), (1)) AS t(x)", &.{ "overflow", "sum" });

    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    var mode: FakeAggregate.Mode = .ok;
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "fake",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .aggregate = FakeAggregate.fns },
        .data = &mode,
        .path = "fake.sdbx",
    }));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = undefined;
    // An extension's combine fails: the statement fails, every state is destroyed.
    mode = .fail_combine;
    const sliding = "SELECT fake(s) OVER (ORDER BY n ROWS BETWEEN 20 PRECEDING AND 20 FOLLOWING) FROM 'testdata/many_rows.parquet'";
    try testing.expect(!try runWith(a, testing.allocator, &registry, sliding, &d));
    try testing.expectEqualStrings("function fake failed: combine broke", d.message);
    try testing.expectEqual(types.Category.execution, d.category);
    mode = .ok;
    try testing.expect(try runWith(a, testing.allocator, &registry, sliding, &d));

    // Out of memory at every allocation: a sliding sum, a DISTINCT sliding
    // count, an extension aggregate over a sliding frame, RANGE with NULL
    // keys, nth_value IGNORE NULLS and EXCLUDE TIES.
    // Over 120 rows: a segment tree of two levels.
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(a, "SELECT n, sum(n) OVER (ORDER BY n ROWS BETWEEN 3 PRECEDING AND 2 FOLLOWING), count(DISTINCT s) OVER (ORDER BY n ROWS BETWEEN 5 PRECEDING AND 5 FOLLOWING), fake(s) OVER (PARTITION BY n % 2 ORDER BY n ROWS BETWEEN 30 PRECEDING AND 1 PRECEDING), count(*) OVER (ORDER BY CASE WHEN n % 7 = 0 THEN NULL ELSE n // 10 END RANGE BETWEEN 2 PRECEDING AND 1 FOLLOWING), nth_value(s, 2) IGNORE NULLS OVER (ORDER BY n ROWS BETWEEN 3 PRECEDING AND 3 FOLLOWING), max(s) OVER (ORDER BY n // 3 GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE TIES) FROM (SELECT n, CASE WHEN n % 7 = 0 THEN NULL ELSE 'value ' || n || ' with a long tail' END AS s FROM (VALUES ");
    for (0..120) |i| try sql.print(a, "{s}({d})", .{ if (i == 0) "" else ", ", i });
    try sql.appendSlice(a, ") AS t(n)) AS u ORDER BY n LIMIT 10");
    const all = sql.items;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const ok = runWith(a, failing.allocator(), &registry, all, &d) catch |err| switch (err) {
            error.OutOfMemory => false,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(ok);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

fn expectJoinRows(sql: []const u8, expected: []const []const u8) !void {
    var r: Run = undefined;
    try runSql(&r, sql);
    defer r.arena.deinit();
    if (!r.ok) {
        std.debug.print("{s} failed: {s}\n", .{ sql, r.d.message });
        return error.TestUnexpectedResult;
    }
    const rows = r.sink.rows.items;
    std.sort.pdq([]const u8, rows, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |e, row| try testing.expectEqualStrings(e, row);
}

test "join build side: duplicate keys spread over several batches, NULL keys" {
    // many_rows.parquet arrives in batches of at most 2,048 rows; every key
    // n % 3 occurs in each of them.
    try expectJoinRows("SELECT a.k, count(*), count(b.s), min(b.n), max(b.n) FROM (VALUES (0), (1), (2), (NULL)) AS a(k) JOIN 'testdata/many_rows.parquet' AS b ON a.k = b.n % 3 GROUP BY a.k", &.{
        "0 1667 1428 0 4998",
        "1 1667 1429 1 4999",
        "2 1666 1428 2 4997",
    });
    // NULL build keys are kept for right and full joins only.
    try expectJoinRows("SELECT a.k, b.k FROM (VALUES (1), (NULL)) AS a(k) FULL JOIN (VALUES (NULL), (1), (NULL)) AS b(k) ON a.k = b.k", &.{ "1 1", "NULL NULL", "NULL NULL", "NULL NULL" });
    try expectJoinRows("SELECT count(*) FROM (VALUES (1), (NULL)) AS a(k) JOIN (VALUES (NULL), (1), (NULL)) AS b(k) ON a.k = b.k", &.{"1"});
}

test "join probe: output longer than one batch for every join kind, hash and nested loop" {
    var r: Run = undefined;
    // 5,000 x 3 pairs; the right side 3 rows, so one probe batch yields
    // several output batches.
    try runSql(&r, "SELECT a.n, b.k FROM 'testdata/many_rows.parquet' AS a CROSS JOIN (VALUES (1), (2), (3)) AS b(k)");
    try testing.expect(r.ok);
    try testing.expectEqual(15000, r.sink.rows.items.len);
    try testing.expect(r.sink.batches > 15000 / vector.batch_size);
    r.arena.deinit();
    const kinds = [_][]const u8{ "JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN" };
    // Hash join with a residual: keys n % 10, residual a.n = b.n as two
    // comparisons; probe rows without a match (odd n, n % 10 = 5) and a
    // build row without one (4999). Expected values from DuckDB 2.0.1.
    const expected_hash = [_][]const u8{ "1500 1500 1500", "3000 3000 1500", "1501 1500 1501", "3001 3000 1501" };
    for (kinds, expected_hash) |kind, expected| {
        var sql: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(&sql, "SELECT count(*), count(a.n), count(b.n) FROM (SELECT n FROM 'testdata/many_rows.parquet' WHERE n % 10 < 6) AS a {s} (SELECT n FROM 'testdata/many_rows.parquet' WHERE n % 10 < 5 AND n % 2 = 0 OR n = 4999) AS b ON a.n % 10 = b.n % 10 AND a.n <= b.n AND a.n >= b.n", .{kind});
        try expectJoinRows(text, &.{expected});
    }
    // Nested loop (no equality): the same pairs (expected values from DuckDB).
    const expected_loop = expected_hash;
    for (kinds, expected_loop) |kind, expected| {
        var sql: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(&sql, "SELECT count(*), count(a.n), count(b.n) FROM (SELECT n FROM 'testdata/many_rows.parquet' WHERE n % 10 < 6) AS a {s} (SELECT n FROM (VALUES (0), (2), (4)) AS v(m), 'testdata/many_rows.parquet' WHERE n % 10 = m OR n = 4999 AND m = 0) AS b ON a.n <= b.n AND a.n >= b.n", .{kind});
        try expectJoinRows(text, &.{expected});
    }
}

test "join: stop from LIMIT during probe and finish; empty build skips the probe side" {
    var r: Run = undefined;
    try runSql(&r, "SELECT a.n FROM 'testdata/many_rows.parquet' AS a JOIN 'testdata/many_rows.parquet' AS b ON a.n % 100 = b.n % 100 LIMIT 3");
    try testing.expect(r.ok);
    try testing.expectEqual(3, r.sink.rows.items.len);
    r.arena.deinit();
    // The unmatched build rows of a right join, cut by LIMIT in finish.
    try runSql(&r, "SELECT b.n FROM (VALUES (-1)) AS a(k) RIGHT JOIN 'testdata/many_rows.parquet' AS b ON a.k = b.n LIMIT 2100");
    try testing.expect(r.ok);
    try testing.expectEqual(2100, r.sink.rows.items.len);
    r.arena.deinit();
    // The probe side (whose second row group cannot be read) is not run
    // when an inner, right or cross join's build side is empty ...
    for ([_][]const u8{ "JOIN", "RIGHT JOIN" }) |kind| {
        var sql: [256]u8 = undefined;
        try runSql(&r, try std.fmt.bufPrint(&sql, "SELECT count(*) FROM 'testdata/pruning.parquet' AS p {s} (SELECT 1 AS n WHERE false) AS e ON p.n = e.n", .{kind}));
        try testing.expect(r.ok);
        try testing.expectEqualStrings("0", r.sink.rows.items[0]);
        r.arena.deinit();
    }
    try runSql(&r, "SELECT count(*) FROM 'testdata/pruning.parquet' AS p CROSS JOIN (SELECT 1 AS n WHERE false) AS e");
    try testing.expect(r.ok);
    r.arena.deinit();
    // ... but it is for a left join.
    try runSql(&r, "SELECT count(*) FROM 'testdata/pruning.parquet' AS p LEFT JOIN (SELECT 1 AS n WHERE false) AS e ON p.n = e.n");
    try testing.expect(!r.ok);
    try testing.expectEqual(types.Category.io, r.d.category);
    r.arena.deinit();
}

test "join: errors in the residual and out of memory leave nothing behind" {
    var r: Run = undefined;
    try runSql(&r, "SELECT * FROM (VALUES (1), (0)) AS a(x) JOIN 'testdata/many_rows.parquet' AS b ON a.x = b.n % 2 AND 10 / a.x > b.n");
    defer r.arena.deinit();
    try testing.expect(!r.ok);
    try testing.expectEqual(types.Category.execution, r.d.category);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = "SELECT l.k, count(*), max(r.y) FROM (VALUES (1, 'a'), (2, 'b'), (NULL, 'n')) AS l(k, x) FULL JOIN (VALUES (2, 'a string longer than twelve'), (3, 'd'), (NULL, 'm')) AS r(k, y) USING (k) LEFT JOIN 'testdata/people.parquet' AS p ON p.id = k AND p.name > r.y GROUP BY l.k";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var d: Diagnostic = .{ .arena = a };
        var failure: parser.Failure = .{};
        const statement = try parser.parse(a, sql, &failure);
        const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, &d);
        var sink: TextSink = .{ .arena = a, .types = plan.query.columns };
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const ok = if (run(failing.allocator(), .{ .io = testing.io }, &plan, &d, sink.asSink())) true else |err| switch (err) {
            error.OutOfMemory => false,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(ok);
            try testing.expectEqual(3, sink.rows.items.len);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

// Join spills (design D6 of join-spills)

/// A gauge that never limits: the tests force the budget.
const OpenGauge = struct {
    fn available(_: *anyopaque) usize {
        return std.math.maxInt(usize);
    }
    fn refused(_: *anyopaque) bool {
        return false;
    }
};

/// The rows of `sql`, sorted; spilling into `dir` with `budget` when set.
fn sortedRows(a: std.mem.Allocator, sql: []const u8, dir: []const u8, budget: ?usize) ![]const []const u8 {
    var dummy: u8 = 0;
    var env: Env = .{ .io = testing.io };
    if (budget) |b| {
        env.spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = OpenGauge.available, .refused = OpenGauge.refused } };
        env.spill_budget = b;
    }
    var r: Run = undefined;
    try runSqlIn(&r, sql, env);
    defer r.arena.deinit();
    if (!r.ok) {
        std.debug.print("{s} failed: {s}\n", .{ sql, r.d.message });
        return error.TestUnexpectedResult;
    }
    const rows = try a.alloc([]const u8, r.sink.rows.items.len);
    for (rows, r.sink.rows.items) |*dst, src| dst.* = try a.dupe(u8, src);
    std.sort.pdq([]const u8, rows, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    return rows;
}

/// `sql` spilled at budgets of 1 byte and 64 KiB gives the rows it gives
/// in memory; returns how often joins froze.
fn expectSpilledJoin(sql: []const u8) !usize {
    return expectSpilled(sql, &join_mod.test_freezes);
}

/// `sql` spilled at budgets of 1 byte and 64 KiB gives the rows it gives
/// in memory; returns how much `freezes` grew.
fn expectSpilled(sql: []const u8, freezes: *const usize) !usize {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill_mod.testPath(a, &tmp, "spill");
    const want = try sortedRows(a, sql, dir, null);
    const before = freezes.*;
    for ([_]usize{ 1, 64 * 1024 }) |budget| {
        const got = try sortedRows(a, sql, dir, budget);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |x, y| try testing.expectEqualStrings(x, y);
        // The files have no names (no directory when nothing spilled).
        try testing.expectEqual(0, spill_mod.testEntries(dir) catch |err| switch (err) {
            error.FileNotFound => 0,
            else => return err,
        });
    }
    return freezes.* - before;
}

test "a spilled join equals the one in memory: every kind, NULL keys, a residual, USING, duplicate keys" {
    const a_side = "(SELECT generate_series AS g, CASE WHEN generate_series % 10 = 0 THEN NULL ELSE generate_series % 1500 END AS k, 'a' || generate_series AS s FROM generate_series(1, 6000))";
    const b_side = "(SELECT generate_series AS g, CASE WHEN generate_series % 7 = 0 THEN NULL ELSE generate_series % 2000 + 700 END AS k, [generate_series] AS l FROM generate_series(1, 5000))";
    for ([_][]const u8{ "JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN" }) |kind| {
        var buf: [1024]u8 = undefined;
        const on = try std.fmt.bufPrint(&buf, "SELECT a.g, a.k, a.s, b.g, b.k, b.l FROM {s} a {s} {s} b ON a.k = b.k AND a.g % 3 <> b.g % 3", .{ a_side, kind, b_side });
        try testing.expect(try expectSpilledJoin(on) > 0);
        var buf2: [1024]u8 = undefined;
        const using = try std.fmt.bufPrint(&buf2, "SELECT k, a.g, b.g FROM {s} a {s} {s} b USING (k)", .{ a_side, kind, b_side });
        try testing.expect(try expectSpilledJoin(using) > 0);
    }
}

test "a spilled join: null-safe keys of a decorrelated subquery, LIMIT, one key that does not split" {
    // Correlated subqueries join over NULL-safe domain keys.
    _ = try expectSpilledJoin("SELECT a.k, (SELECT count(*) FROM (SELECT generate_series % 300 AS k FROM generate_series(1, 6000)) b WHERE b.k = a.k) FROM (SELECT CASE WHEN generate_series % 5 = 0 THEN NULL ELSE generate_series END AS k FROM generate_series(1, 4000)) a");
    // A stop from LIMIT while pairs run.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill_mod.testPath(a, &tmp, "spill");
    const before = join_mod.test_freezes;
    const limited = try sortedRows(a, "SELECT a.g FROM (SELECT generate_series AS g FROM generate_series(1, 9000)) a JOIN (SELECT generate_series AS g FROM generate_series(1, 9000)) b ON a.g = b.g LIMIT 5", dir, 1);
    try testing.expectEqual(5, limited.len);
    try testing.expect(join_mod.test_freezes > before);
    // Every build row of one key: no freeze, the join stays in memory.
    try testing.expectEqual(0, try expectSpilledJoin("SELECT count(*), sum(b.v) FROM (SELECT 1 AS k) a JOIN (SELECT 1 AS k, generate_series AS v FROM generate_series(1, 9000)) b ON a.k = b.k"));
}

// Window spills (design D5 of window-spills)

const window_rows = "(SELECT generate_series AS g, CASE WHEN generate_series % 13 = 0 THEN NULL ELSE generate_series % 400 END AS k, CASE WHEN generate_series % 5 = 0 THEN NULL ELSE generate_series END AS v, 's' || generate_series AS s FROM generate_series(1, 6000))";

test "a spilled window equals the one in memory: ranks, offsets, values, frames, DISTINCT, QUALIFY" {
    const freezes = &window_mod.test_freezes;
    try testing.expect(try expectSpilled("SELECT g, row_number() OVER w, rank() OVER (PARTITION BY k ORDER BY g % 7), dense_rank() OVER (PARTITION BY k ORDER BY g % 7), ntile(3) OVER w, percent_rank() OVER w, cume_dist() OVER w, " ++
        "lag(v, 2) IGNORE NULLS OVER w, lead(v, 1, -1) OVER w, first_value(v) IGNORE NULLS OVER (w ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), last_value(s) OVER (w ROWS BETWEEN CURRENT ROW AND 2 FOLLOWING), nth_value(s, 2) OVER w, " ++
        "sum(v) OVER (w ROWS BETWEEN 3 PRECEDING AND 1 FOLLOWING), avg(v) OVER (w RANGE BETWEEN 1000 PRECEDING AND CURRENT ROW), count(*) OVER (w GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW), max(v) OVER w, " ++
        "count(DISTINCT v % 4) OVER (PARTITION BY k), sum(DISTINCT v % 3) OVER (w ROWS BETWEEN 4 PRECEDING AND CURRENT ROW), string_agg(s, ',') OVER (w ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) " ++
        "FROM " ++ window_rows ++ " WINDOW w AS (PARTITION BY k ORDER BY g)", freezes) > 0);
    try testing.expect(try expectSpilled("SELECT g, k FROM " ++ window_rows ++ " QUALIFY row_number() OVER (PARTITION BY k ORDER BY g DESC) <= 2", freezes) > 0);
}

test "a spilled window: stages for other partitions and none, LIMIT, one partition that does not split" {
    const freezes = &window_mod.test_freezes;
    // Three stages: by k, then by g % 7, then the whole input.
    try testing.expect(try expectSpilled("SELECT g, row_number() OVER (PARTITION BY k ORDER BY g), sum(v) OVER (PARTITION BY g % 7), lag(g) OVER (PARTITION BY k, g % 3 ORDER BY g), count(*) OVER (), rank() OVER (PARTITION BY g % 7 ORDER BY v DESC) FROM " ++ window_rows, freezes) > 1);
    // A stop from LIMIT while partitions run.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill_mod.testPath(a, &tmp, "spill");
    const before = freezes.*;
    const limited = try sortedRows(a, "SELECT g, row_number() OVER (PARTITION BY k ORDER BY g), count(*) OVER (PARTITION BY g % 2) FROM " ++ window_rows ++ " LIMIT 5", dir, 1);
    try testing.expectEqual(5, limited.len);
    try testing.expect(freezes.* > before);
    // Every row in one partition: no freeze, the window stays in memory.
    try testing.expectEqual(0, try expectSpilled("SELECT g, row_number() OVER (PARTITION BY g % 1 ORDER BY g) FROM " ++ window_rows, freezes));
}
