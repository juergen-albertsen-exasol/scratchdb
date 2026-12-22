//! The subqueries and materialized CTEs of one statement (design D4 of
//! zig-ctes-subqueries). A `Runner` lives as long as the statement runs
//! and holds one result slot per subquery and one row buffer per CTE.
//! Both are filled when first asked for, by running the subquery's or
//! CTE's plan as a pipeline of its own inside the push that asked, so a
//! subquery that no row reaches never runs, and none runs twice.
//!
//! Results: a scalar subquery's value (an error at a second row), whether
//! an `EXISTS` subquery has a row (it stops at the first), or the set of an
//! `IN` or quantified subquery: its distinct non-NULL values in a hash
//! table, whether a row was NULL, the row count and the smallest and
//! largest value. Memory comes from the allocator given to `init` (the
//! session's accounting allocator) and is freed by `deinit`, also after
//! errors.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval = @import("eval.zig");
const hash = @import("hash.zig");
const sort = @import("sort.zig");
const pipeline = @import("pipeline.zig");
const join = @import("join.zig");
const profile = @import("profile.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const Value = types.Value;

pub const Error = eval.Error;

pub const Runner = struct {
    gpa: std.mem.Allocator,
    plan: *const bound.Plan,
    /// How to run a query; set by the pipeline before the first use.
    exec: *const pipeline.Exec = undefined,
    results: []eval.SubqueryResult,
    /// Per subquery: whether `results` holds its result.
    done: []bool,
    /// Sets built so far (their hash tables need `deinit`).
    sets: std.ArrayList(*eval.SubquerySet) = .empty,
    /// Per CTE slot: its rows, once a materialized CTE ran, in the slot's
    /// arena (so a recursive CTE's runs can reset them).
    buffers: []std.ArrayList(Batch),
    buffer_arenas: []std.heap.ArenaAllocator,
    filled: []bool,
    /// Per CTE slot: a recursive CTE's working table, the rows its previous
    /// run added, while it runs (design D5 of recursive-ctes).
    working: []?[]const Batch,
    /// Scalar values' strings, set bounds and CTE rows.
    storage: std.heap.ArenaAllocator,
    /// Counts runs, for tests.
    runs: u32 = 0,
    /// Counts fills of kept build sides, for tests.
    kept_fills: u32 = 0,
    /// Per domain slot: the rows a decorrelated query reads while it runs
    /// (design D6 of zig-correlated-subqueries).
    domains: []?Batch,
    /// Per kept build slot: the build side, once created (design D8).
    kept: []?*join.Build,
    /// Per subquery: a correlated one's tuples and entries, once used.
    correlated: []?*Correlated,

    pub fn init(gpa: std.mem.Allocator, plan: *const bound.Plan) error{OutOfMemory}!Runner {
        const results = try gpa.alloc(eval.SubqueryResult, plan.subqueries.len);
        errdefer gpa.free(results);
        const done = try gpa.alloc(bool, plan.subqueries.len);
        errdefer gpa.free(done);
        @memset(done, false);
        const buffers = try gpa.alloc(std.ArrayList(Batch), plan.ctes);
        errdefer gpa.free(buffers);
        @memset(buffers, .empty);
        const buffer_arenas = try gpa.alloc(std.heap.ArenaAllocator, plan.ctes);
        errdefer gpa.free(buffer_arenas);
        for (buffer_arenas) |*a| a.* = .init(gpa);
        const filled = try gpa.alloc(bool, plan.ctes);
        errdefer gpa.free(filled);
        @memset(filled, false);
        const working = try gpa.alloc(?[]const Batch, plan.ctes);
        errdefer gpa.free(working);
        @memset(working, null);
        const domains = try gpa.alloc(?Batch, plan.domains);
        errdefer gpa.free(domains);
        @memset(domains, null);
        const kept = try gpa.alloc(?*join.Build, plan.kept_builds);
        errdefer gpa.free(kept);
        @memset(kept, null);
        const correlated = try gpa.alloc(?*Correlated, plan.subqueries.len);
        @memset(correlated, null);
        return .{ .gpa = gpa, .plan = plan, .results = results, .done = done, .buffers = buffers, .buffer_arenas = buffer_arenas, .filled = filled, .working = working, .storage = .init(gpa), .domains = domains, .kept = kept, .correlated = correlated };
    }

    pub fn deinit(r: *Runner) void {
        for (r.sets.items) |set| {
            set.values.deinit();
            r.gpa.destroy(set);
        }
        r.sets.deinit(r.gpa);
        for (r.buffers) |*b| b.deinit(r.gpa);
        r.gpa.free(r.buffers);
        for (r.buffer_arenas) |*a| a.deinit();
        r.gpa.free(r.buffer_arenas);
        r.gpa.free(r.filled);
        r.gpa.free(r.working);
        r.gpa.free(r.results);
        r.gpa.free(r.done);
        for (r.kept) |k| if (k) |b| {
            b.deinit();
            r.gpa.destroy(b);
        };
        r.gpa.free(r.kept);
        r.gpa.free(r.domains);
        for (r.correlated) |c| if (c) |x| {
            x.deinit(r.gpa);
            r.gpa.destroy(x);
        };
        r.gpa.free(r.correlated);
        r.storage.deinit();
    }

    /// What `eval` needs to reach the results.
    pub fn access(r: *Runner) eval.Subqueries {
        return .{ .list = r.plan.subqueries, .ctx = r, .result = result, .correlated = correlatedEntries };
    }

    /// The kept build side of `slot` for join `j`, created on first use.
    pub fn keptBuild(r: *Runner, slot: u32, j: *const bound.Join) Error!*join.Build {
        if (slot >= r.kept.len) return r.exec.d.fail(.internal, "kept build slot {d} is not in the plan", .{slot});
        if (r.kept[slot]) |b| return b;
        const b = try r.gpa.create(join.Build);
        errdefer r.gpa.destroy(b);
        b.* = try join.Build.init(r.gpa, j);
        r.kept[slot] = b;
        return b;
    }

    /// The rows of domain slot `slot` while its query runs.
    pub fn domain(r: *Runner, slot: u32) Error!*const Batch {
        if (slot >= r.domains.len) return r.exec.d.fail(.internal, "domain slot {d} is not in the plan", .{slot});
        if (r.domains[slot]) |*b| return b;
        return r.exec.d.fail(.internal, "domain slot {d} has no rows", .{slot});
    }

    /// Sets (or clears) the rows of a domain slot.
    pub fn setDomain(r: *Runner, slot: u32, rows: ?Batch) Error!void {
        if (slot >= r.domains.len) return r.exec.d.fail(.internal, "domain slot {d} is not in the plan", .{slot});
        r.domains[slot] = rows;
    }

    fn correlatedEntries(ctx: *anyopaque, index: u32, args: []const Vector, n: u32, arena: std.mem.Allocator) Error!eval.Lookup {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        const sub = &r.plan.subqueries[index];
        const c = r.correlated[index] orelse blk: {
            const x = try r.gpa.create(Correlated);
            x.* = .{ .tuples = .init(r.gpa, sub.params) };
            r.correlated[index] = x;
            break :blk x;
        };
        // Each row's tuple; the new ones form the domain.
        const ids = try arena.alloc(u32, n);
        const sel = try arena.alloc(u16, n);
        var fresh: u32 = 0;
        for (ids, 0..) |*id, ii| {
            const i: u32 = @intCast(ii);
            const found = try c.tuples.findOrInsert(args, i);
            id.* = found.id;
            if (found.new) {
                sel[fresh] = @intCast(i);
                fresh += 1;
            }
        }
        try c.tuples.commit(args, sel[0..fresh]);
        try c.grow(r.gpa, c.tuples.count());
        if (fresh > 0) {
            const columns = try arena.alloc(Vector, args.len);
            for (columns, args) |*dst, *src| dst.* = try eval.gather(arena, src, .{ .count = fresh, .sel = sel[0..fresh] });
            try r.setDomain(sub.domain, .{ .len = fresh, .columns = columns });
            defer r.domains[sub.domain] = null;
            r.runs += 1;
            var collector: Collector = .{ .r = r, .sub = sub, .c = c, .arena = .init(r.gpa) };
            defer collector.arena.deinit();
            var e: profile.Edge = undefined;
            try pipeline.runQuery(r.exec, sub.query, try r.measured(sub, &e, collector.sink()));
        }
        return .{ .ids = ids, .entries = &c.entries };
    }

    fn result(ctx: *anyopaque, index: u32) Error!*const eval.SubqueryResult {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (!r.done[index]) {
            r.results[index] = try r.run(&r.plan.subqueries[index]);
            r.done[index] = true;
        }
        return &r.results[index];
    }

    fn run(r: *Runner, sub: *const bound.Subquery) Error!eval.SubqueryResult {
        r.runs += 1;
        switch (sub.kind) {
            .scalar => {
                var c: Scalar = .{ .r = r, .sub = sub };
                var e: profile.Edge = undefined;
                try pipeline.runQuery(r.exec, sub.query, try r.measured(sub, &e, c.sink()));
                return .{ .value = c.value };
            },
            .exists => {
                var c: Exists = .{};
                var e: profile.Edge = undefined;
                try pipeline.runQuery(r.exec, sub.query, try r.measured(sub, &e, c.sink()));
                return .{ .exists = c.found };
            },
            .in, .quantified => {
                const storage = r.storage.allocator();
                const column_types = try storage.dupe(types.SqlType, &.{sub.query.columns[0].type});
                const bounds = try Vector.init(storage, column_types[0], 2);
                try r.sets.ensureUnusedCapacity(r.gpa, 1);
                const set = try r.gpa.create(eval.SubquerySet);
                set.* = .{ .values = .init(r.gpa, column_types), .has_null = false, .rows = 0, .bounds = bounds };
                // Owned by the runner from here on, also after errors.
                r.sets.appendAssumeCapacity(set);
                var c: Set = .{ .r = r, .set = set, .arena = .init(r.gpa) };
                defer c.arena.deinit();
                var e: profile.Edge = undefined;
                try pipeline.runQuery(r.exec, sub.query, try r.measured(sub, &e, c.sink()));
                return .{ .set = set };
            },
        }
    }

    /// `sink` behind an edge into the subquery's `EXPLAIN ANALYZE` counter
    /// (design D3 of explain).
    fn measured(r: *Runner, sub: *const bound.Subquery, e: *profile.Edge, sink: Sink) error{OutOfMemory}!Sink {
        const p = r.exec.env.profile orelse return sink;
        return profile.wrapInto(p, e, try p.counter(sub, .subquery), sink);
    }

    /// The rows of a materialized CTE, run on first use (design D4). The
    /// run ignores `stop`: another reference may need every row.
    pub fn cteRows(r: *Runner, cte: *const bound.Cte) Error![]const Batch {
        if (cte.slot >= r.buffers.len) return r.exec.d.fail(.internal, "CTE slot {d} is not in the plan", .{cte.slot});
        if (!r.filled[cte.slot]) {
            r.runs += 1;
            var c: Buffer = .{ .r = r, .rows = &r.buffers[cte.slot], .arena = r.buffer_arenas[cte.slot].allocator() };
            try pipeline.runQuery(r.exec, cte.query, c.sink());
            r.filled[cte.slot] = true;
        }
        return r.buffers[cte.slot].items;
    }

    /// The working table of a recursive CTE's slot while it runs.
    pub fn workingRows(r: *Runner, slot: u32) Error![]const Batch {
        if (slot >= r.working.len) return r.exec.d.fail(.internal, "CTE slot {d} is not in the plan", .{slot});
        return r.working[slot] orelse r.exec.d.fail(.internal, "CTE slot {d} has no working table", .{slot});
    }

    /// Sets (or clears) the working table of a slot; returns the old one.
    pub fn setWorking(r: *Runner, slot: u32, rows: ?[]const Batch) Error!?[]const Batch {
        if (slot >= r.working.len) return r.exec.d.fail(.internal, "CTE slot {d} is not in the plan", .{slot});
        const old = r.working[slot];
        r.working[slot] = rows;
        return old;
    }

    /// Forgets the materialized CTEs and kept build sides of the slot
    /// ranges `[first, end)`, those bound inside a recursive part, so the
    /// next run fills them from its own working table (design D5 of
    /// recursive-ctes).
    pub fn resetSlots(r: *Runner, cte_slots: [2]u32, kept_builds: [2]u32) Error!void {
        if (cte_slots[1] > r.buffers.len or kept_builds[1] > r.kept.len or cte_slots[0] > cte_slots[1] or kept_builds[0] > kept_builds[1]) {
            return r.exec.d.fail(.internal, "slot ranges are not in the plan", .{});
        }
        for (cte_slots[0]..cte_slots[1]) |slot| {
            if (!r.filled[slot]) continue;
            r.buffers[slot].clearRetainingCapacity();
            _ = r.buffer_arenas[slot].reset(.retain_capacity);
            r.filled[slot] = false;
        }
        for (r.kept[kept_builds[0]..kept_builds[1]]) |*k| if (k.*) |b| {
            b.deinit();
            r.gpa.destroy(b);
            k.* = null;
        };
    }
};

/// A copy of `batch` in `a`, strings and lists included: for rows kept
/// beyond the push (CTE buffers, a recursive CTE's working tables).
pub fn copyBatch(a: std.mem.Allocator, batch: *const Batch) error{OutOfMemory}!Batch {
    const column_types = try a.alloc(types.SqlType, batch.columns.len);
    for (column_types, batch.columns) |*t, col| t.* = col.type;
    const columns = try sort.copyRows(a, column_types, batch.columns, batch.len, null);
    return .{ .len = batch.len, .columns = columns };
}

/// A correlated subquery's state for the statement (design D6): its
/// parameter tuples (NULL is a value) and an entry per tuple.
const Correlated = struct {
    tuples: hash.GroupTable,
    entries: eval.Entries = .{},
    set_types: [2]types.SqlType = undefined,

    fn deinit(c: *Correlated, gpa: std.mem.Allocator) void {
        c.tuples.deinit();
        const e = &c.entries;
        e.rows.deinit(gpa);
        e.values.deinit(gpa);
        e.has_null.deinit(gpa);
        e.distinct.deinit(gpa);
        e.first.deinit(gpa);
        e.min.deinit(gpa);
        e.max.deinit(gpa);
        if (e.set) |*t| t.deinit();
    }

    /// Adds empty entries up to `count`.
    fn grow(c: *Correlated, gpa: std.mem.Allocator, count: u32) error{OutOfMemory}!void {
        const e = &c.entries;
        const old = e.rows.items.len;
        if (count <= old) return;
        try e.rows.appendNTimes(gpa, 0, count - old);
        try e.values.appendNTimes(gpa, .null, count - old);
        try e.has_null.appendNTimes(gpa, false, count - old);
        try e.distinct.appendNTimes(gpa, 0, count - old);
        try e.first.appendNTimes(gpa, .null, count - old);
        try e.min.appendNTimes(gpa, .null, count - old);
        try e.max.appendNTimes(gpa, .null, count - old);
    }
};

/// Collects the rows of a decorrelated subquery into the entries of
/// their domain tuples (its first columns).
const Collector = struct {
    r: *Runner,
    sub: *const bound.Subquery,
    c: *Correlated,
    /// Per batch.
    arena: std.heap.ArenaAllocator,

    fn sink(c: *Collector) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn own(c: *Collector, t: types.SqlType, v: Value) error{OutOfMemory}!Value {
        return vector.ownValue(c.r.storage.allocator(), t, v);
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Collector = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        _ = c.arena.reset(.retain_capacity);
        const a = c.arena.allocator();
        const r = c.r;
        const p = c.sub.params.len;
        const keys = batch.columns[0..p];
        const e = &c.c.entries;
        const ids = try a.alloc(u32, batch.len);
        for (ids, 0..) |*id, ii| {
            id.* = c.c.tuples.find(keys, @intCast(ii)) orelse return r.exec.d.fail(.internal, "a row of the subquery {s} has no outer values", .{c.sub.span.text(r.exec.text)});
        }
        switch (c.sub.kind) {
            .scalar => for (ids, 0..) |id, ii| {
                if (e.rows.items[id] > 0) {
                    return r.exec.d.failHint(.execution, "more than one row returned by the subquery {s}, which is used as a value", .{c.sub.span.text(r.exec.text)}, "add LIMIT 1, or use an aggregate such as max(...) to get one value", .{});
                }
                e.rows.items[id] = 1;
                e.values.items[id] = try c.own(batch.columns[p].type, batch.columns[p].get(@intCast(ii)));
            },
            .exists => for (ids) |id| {
                e.rows.items[id] += 1;
            },
            .in, .quantified => {
                const x = &batch.columns[p];
                if (e.set == null) {
                    c.c.set_types = .{ .bigint, x.type };
                    e.set = .init(r.gpa, &c.c.set_types);
                }
                const set = &e.set.?;
                var id_vector = try Vector.init(a, .bigint, batch.len);
                for (ids, 0..) |id, i| try id_vector.set(a, @intCast(i), .{ .int = id });
                const pair = [_]Vector{ id_vector, x.* };
                const sel = try a.alloc(u16, batch.len);
                var added: u32 = 0;
                for (ids, 0..) |id, ii| {
                    const i: u32 = @intCast(ii);
                    e.rows.items[id] += 1;
                    if (!x.isValid(i)) {
                        e.has_null.items[id] = true;
                        continue;
                    }
                    if (!(try set.findOrInsert(&pair, i)).new) continue;
                    sel[added] = @intCast(i);
                    added += 1;
                    const v = x.get(i);
                    e.distinct.items[id] += 1;
                    if (e.distinct.items[id] == 1) {
                        const owned = try c.own(x.type, v);
                        e.first.items[id] = owned;
                        e.min.items[id] = owned;
                        e.max.items[id] = owned;
                        continue;
                    }
                    var one = try Vector.init(a, x.type, 2);
                    try one.set(a, 0, e.min.items[id]);
                    try one.set(a, 1, e.max.items[id]);
                    if (sort.orderAt(x, i, &one, 0) == .lt) e.min.items[id] = try c.own(x.type, v);
                    if (sort.orderAt(x, i, &one, 1) == .gt) e.max.items[id] = try c.own(x.type, v);
                }
                try set.commit(&pair, sel[0..added]);
            },
        }
        return .more;
    }
};

/// Keeps a scalar subquery's one value; a second row is an error.
const Scalar = struct {
    r: *Runner,
    sub: *const bound.Subquery,
    value: Value = .null,
    rows: u64 = 0,

    fn sink(c: *Scalar) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Scalar = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        c.rows += batch.len;
        if (c.rows > 1) {
            const r = c.r;
            return r.exec.d.failHint(.execution, "more than one row returned by the subquery {s}, which is used as a value", .{c.sub.span.text(r.exec.text)}, "add LIMIT 1, or use an aggregate such as max(...) to get one value", .{});
        }
        c.value = try vector.ownValue(c.r.storage.allocator(), batch.columns[0].type, batch.columns[0].get(0));
        // Go on: a second row is an error.
        return .more;
    }
};

/// Whether a subquery returns a row; stops at the first.
const Exists = struct {
    found: bool = false,

    fn sink(c: *Exists) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Exists = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        c.found = true;
        return .stop;
    }
};

/// Builds the set of an `IN` or quantified subquery.
const Set = struct {
    r: *Runner,
    set: *eval.SubquerySet,
    /// Per batch.
    arena: std.heap.ArenaAllocator,

    fn sink(c: *Set) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Set = @ptrCast(@alignCast(ctx));
        _ = c.arena.reset(.retain_capacity);
        const set = c.set;
        const column = batch.columns[0..1];
        const x = &column[0];
        const sel = try c.arena.allocator().alloc(u16, batch.len);
        var added: u32 = 0;
        const storage = c.r.storage.allocator();
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            if (!x.isValid(i)) {
                set.has_null = true;
                continue;
            }
            if ((try set.values.findOrInsert(column, i)).new) {
                sel[added] = @intCast(i);
                added += 1;
                // Only a new value can be a new minimum or maximum.
                if (!set.bounds.isValid(0) or sort.orderAt(x, i, &set.bounds, 0) == .lt) try set.bounds.set(storage, 0, x.get(i));
                if (!set.bounds.isValid(1) or sort.orderAt(x, i, &set.bounds, 1) == .gt) try set.bounds.set(storage, 1, x.get(i));
            }
        }
        try set.values.commit(column, sel[0..added]);
        set.rows += batch.len;
        return .more;
    }
};

/// Copies a CTE's rows into its buffer.
const Buffer = struct {
    r: *Runner,
    rows: *std.ArrayList(Batch),
    arena: std.mem.Allocator,

    fn sink(c: *Buffer) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Buffer = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        try c.rows.append(c.r.gpa, try copyBatch(c.arena, batch));
        return .more;
    }
};

// Tests: run whole statements with the testing allocator (leaks fail) and
// count the runs of subqueries and CTEs.

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("../plan/binder.zig");

const Outcome = struct {
    rows: u64 = 0,
    /// The first column of the first row, as text.
    first: []const u8 = "",
    runs: u32 = 0,
    kept_fills: u32 = 0,
    ok: bool = true,
};

const Count = struct {
    a: std.mem.Allocator,
    out: *Outcome,
    column_type: types.SqlType,

    fn sink(c: *Count) Sink {
        return .{ .ctx = c, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Count = @ptrCast(@alignCast(ctx));
        if (c.out.rows == 0 and batch.len > 0) {
            const v = batch.columns[0].get(0);
            c.out.first = if (v == .null) "NULL" else try types.value.toText(c.a, v, c.column_type, .utc);
        }
        c.out.rows += batch.len;
        return .more;
    }
};

/// Binds `sql` in `a` and runs it on `gpa`, as `pipeline.run` does but
/// with the runner in reach.
fn runCounted(a: std.mem.Allocator, gpa: std.mem.Allocator, sql: []const u8, d: *types.Diagnostic) !Outcome {
    return runLimited(a, gpa, sql, d, pipeline.default_recursion_limit);
}

/// `runCounted` with a lower limit for recursive CTEs.
fn runLimited(a: std.mem.Allocator, gpa: std.mem.Allocator, sql: []const u8, d: *types.Diagnostic, recursion_limit: u64) !Outcome {
    d.* = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, d);
    var out: Outcome = .{};
    var runner = try Runner.init(gpa, &plan);
    defer runner.deinit();
    const x: pipeline.Exec = .{ .gpa = gpa, .env = .{ .io = testing.io, .recursion_limit = recursion_limit }, .text = sql, .d = d, .runner = &runner };
    runner.exec = &x;
    var c: Count = .{ .a = a, .out = &out, .column_type = plan.query.columns[0].type };
    pipeline.runQuery(&x, &plan.query, c.sink()) catch |err| switch (err) {
        error.Sql => out.ok = false,
        else => |e| return e,
    };
    out.runs = runner.runs;
    out.kept_fills = runner.kept_fills;
    return out;
}

fn expectRuns(sql: []const u8, first: []const u8, runs: u32) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = undefined;
    const out = try runCounted(arena_state.allocator(), testing.allocator, sql, &d);
    if (!out.ok) {
        std.debug.print("{s}: {s}\n", .{ sql, d.message });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(first, out.first);
    try testing.expectEqual(runs, out.runs);
}

test "a CTE used twice runs once; inlined CTEs and unused ones are not run by the runner" {
    // Default (used twice) and MATERIALIZED: one run; the rows of both
    // references (5,000 x 5,000 pairs would be slow: filter first).
    try expectRuns("WITH t AS (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM t AS a JOIN t AS b ON a.n = b.n", "5000", 1);
    try expectRuns("WITH t AS MATERIALIZED (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM t", "5000", 1);
    // Inlined: each reference runs the query in place, not through the runner.
    try expectRuns("WITH t AS NOT MATERIALIZED (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM t AS a JOIN t AS b ON a.n = b.n", "5000", 0);
    try expectRuns("WITH t AS (SELECT 1 AS x) SELECT x FROM t", "1", 0);
    try expectRuns("WITH t AS (SELECT 1 / 0 AS x) SELECT 1", "1", 0);
    // A materialized CTE under LIMIT: both references see every row.
    try expectRuns("WITH t AS (SELECT n FROM 'testdata/many_rows.parquet') SELECT count(*) FROM (SELECT n FROM t LIMIT 3) AS a, (SELECT n FROM t ORDER BY n DESC LIMIT 1) AS b", "3", 1);
    try expectRuns("WITH t AS (SELECT n FROM 'testdata/many_rows.parquet') SELECT b.n FROM (SELECT n FROM t LIMIT 1) AS a, (SELECT n FROM t ORDER BY n DESC LIMIT 1) AS b", "4999", 1);
}

test "a subquery runs once per statement, and only when a row needs it" {
    // Three batches of many_rows reach the subquery: one run.
    try expectRuns("SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE n < (SELECT max(n) FROM 'testdata/many_rows.parquet') - 4000", "999", 1);
    try expectRuns("SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE n IN (SELECT n * 2 FROM 'testdata/many_rows.parquet')", "2500", 1);
    // The same subquery written twice is one.
    try expectRuns("SELECT (SELECT 1) + (SELECT 1)", "2", 1);
    // No row reaches it: no run.
    try expectRuns("SELECT CASE WHEN x > 5 THEN (SELECT 1) ELSE 0 END FROM (VALUES (1), (2)) AS t(x)", "0", 0);
    try expectRuns("SELECT x IN (SELECT 1) FROM (VALUES (1)) AS t(x) WHERE x > 1", "", 0);
    // A row that reaches a filter reaches both sides of its AND.
    try expectRuns("SELECT count(*) FROM (VALUES (1)) AS t(x) WHERE x > 1 AND x IN (SELECT 1)", "0", 1);
    // Nested: the inner one runs when the outer one does.
    try expectRuns("SELECT (SELECT (SELECT 2) * 3)", "6", 2);
    // EXISTS stops at the first row; a scalar subquery reads on to check for a second.
    try expectRuns("SELECT EXISTS (SELECT n FROM 'testdata/many_rows.parquet')", "true", 1);
}

fn expectFailure(sql: []const u8, category: types.Category, fragment: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = undefined;
    const out = try runCounted(arena_state.allocator(), testing.allocator, sql, &d);
    try testing.expect(!out.ok);
    try testing.expectEqual(category, d.category);
    const full = try std.mem.concat(arena_state.allocator(), u8, &.{ d.message, " ", d.hint orelse "" });
    if (std.mem.indexOf(u8, full, fragment) == null) {
        std.debug.print("'{s}' not in '{s}'\n", .{ fragment, full });
        return error.TestUnexpectedResult;
    }
}

test "errors inside and after subqueries leave nothing behind" {
    try expectFailure("SELECT (SELECT n FROM 'testdata/many_rows.parquet') AS v", .execution, "more than one row");
    try expectFailure("SELECT (SELECT 'a string longer than twelve bytes' FROM (VALUES (1), (2)) AS u(y))", .execution, "LIMIT 1");
    try expectFailure("SELECT (SELECT 1 / y FROM (VALUES (0)) AS u(y))", .execution, "division by zero");
    try expectFailure("SELECT x FROM (VALUES (1)) AS t(x) WHERE x IN (SELECT 10 / (n - 4000) FROM 'testdata/many_rows.parquet')", .execution, "division by zero");
    // After sets and a CTE buffer were built, with strings in them.
    try expectFailure("WITH c AS (SELECT s, n FROM 'testdata/many_rows.parquet') SELECT s IN (SELECT s FROM c), n > ALL (SELECT n FROM c), 1 / (n - 7) FROM c", .execution, "division by zero");
    try expectFailure("SELECT s FROM 'testdata/many_rows.parquet' WHERE s IN (SELECT s FROM 'testdata/many_rows.parquet') AND (SELECT y FROM (VALUES (1), (2)) AS u(y)) = 1", .execution, "more than one row");
}

test "out of memory at every allocation of a query with a CTE, a scalar and an IN subquery" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = "WITH c AS (SELECT n, s FROM 'testdata/many_rows.parquet' WHERE n < 300) SELECT count(*), max(a.s) FROM c AS a JOIN c AS b USING (n) WHERE n < (SELECT max(n) FROM c) AND a.s IN (SELECT s FROM c WHERE n % 2 = 0) AND n >= ALL (SELECT 0) AND EXISTS (SELECT 1)";
    var d: types.Diagnostic = undefined;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const out = runCounted(a, failing.allocator(), sql, &d) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(out.ok);
            try testing.expectEqualStrings("128", out.first);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

const many = "'testdata/many_rows.parquet'";

fn expectCorrelated(sql: []const u8, first: []const u8, runs: u32, kept_fills: u32) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: types.Diagnostic = undefined;
    const out = try runCounted(arena_state.allocator(), testing.allocator, sql, &d);
    if (!out.ok) {
        std.debug.print("{s}: {s}\n", .{ sql, d.message });
        return error.TestUnexpectedResult;
    }
    if (!std.mem.eql(u8, first, out.first) or runs != out.runs or kept_fills != out.kept_fills) {
        std.debug.print("{s}\n  got {s}, {d} runs, {d} fills\n", .{ sql, out.first, out.runs, out.kept_fills });
        return error.TestUnexpectedResult;
    }
}

test "correlated subqueries: one run per batch with new tuples; kept build sides filled once" {
    // many_rows arrives in three batches; m = n % 3 brings every tuple in
    // the first, so the later batches run nothing. (The parameter is the
    // outer column, so correlating on a.n % 3 would bring new tuples.)
    try expectCorrelated("SELECT count(*) FROM (SELECT n % 3 AS m FROM " ++ many ++ ") AS a WHERE EXISTS (SELECT 1 FROM (VALUES (0), (1)) AS i(k) WHERE i.k = a.m)", "3334", 1, 1);
    // New tuples in every batch: three runs, the inner side built once.
    try expectCorrelated("SELECT count(*) FROM " ++ many ++ " AS a WHERE EXISTS (SELECT 1 FROM " ++ many ++ " AS b WHERE b.n = a.n * 2)", "2500", 3, 1);
    // No row reaches the subquery: no run.
    try expectCorrelated("SELECT count(CASE WHEN a.n < 0 THEN (SELECT b.n FROM " ++ many ++ " AS b WHERE b.n = a.n) END) FROM " ++ many ++ " AS a", "0", 0, 0);
    // NULL outer values are tuples like any other; domain keys match NULL
    // with NULL, an ordinary key does not.
    try expectCorrelated("SELECT count(*) FROM (VALUES (NULL), (1)) AS o(x) WHERE EXISTS (SELECT 1 FROM (VALUES (NULL), (1)) AS i(k) WHERE i.k = o.x)", "1", 1, 1);
    try expectCorrelated("SELECT (SELECT count(*) FROM (SELECT o.x AS v) AS l JOIN (SELECT o.x AS w) AS r ON true) FROM (VALUES (NULL)) AS o(x)", "1", 1, 0);
    // LIMIT per outer row over groups that span sorted batches.
    try expectCorrelated("SELECT sum((SELECT y FROM (SELECT b.n AS y FROM " ++ many ++ " AS b WHERE b.n % 100 = a.n % 100 ORDER BY b.n DESC LIMIT 1 OFFSET 1) AS t)) FROM " ++ many ++ " AS a", "24247500", 3, 1);
    // LATERAL: per left batch, with left rows NULL-extended.
    try expectCorrelated("SELECT count(*), count(l.n), sum(l.n) FROM " ++ many ++ " AS a LEFT JOIN LATERAL (SELECT b.n FROM " ++ many ++ " AS b WHERE b.n = a.n * 2 + 1 OR b.n = a.n * 3) AS l ON true", "6666", 0, 1);
}

test "errors in correlated subqueries and LATERAL inputs leave nothing behind" {
    // In a later batch.
    try expectFailure("SELECT count(*) FROM " ++ many ++ " AS a WHERE (SELECT 10 / (b.n - 4000) FROM " ++ many ++ " AS b WHERE b.n = a.n) > 0", .execution, "division by zero");
    try expectFailure("SELECT (SELECT b.s FROM " ++ many ++ " AS b WHERE b.n % 1000 = a.n % 1000) FROM " ++ many ++ " AS a", .execution, "more than one row");
    try expectFailure("SELECT count(*) FROM " ++ many ++ " AS a, LATERAL (SELECT 10 / (a.n - 3000) AS q) AS l", .execution, "division by zero");
    try expectFailure("SELECT count(*) FROM " ++ many ++ " AS a WHERE a.s IN (SELECT b.s FROM " ++ many ++ " AS b WHERE b.n = a.n AND 1 / (b.n - 2500) > -5)", .execution, "division by zero");
}

test "out of memory at every allocation of a query with correlated subqueries and a LATERAL join" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = "SELECT count(*), max(l.m) FROM (SELECT n, s FROM " ++ many ++ " WHERE n < 100) AS a, LATERAL (SELECT max(b.s) AS m FROM " ++ many ++ " AS b WHERE b.n = a.n + 1) AS l WHERE a.n < (SELECT max(c.n) FROM " ++ many ++ " AS c WHERE c.n % 7 = a.n % 7) AND a.s IN (SELECT d.s FROM " ++ many ++ " AS d WHERE d.n = a.n) AND EXISTS (SELECT 1 FROM (VALUES (a.n)) AS v(x) WHERE x >= 0)";
    var d: types.Diagnostic = undefined;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const out = runCounted(a, failing.allocator(), sql, &d) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(out.ok);
            try testing.expectEqualStrings("85", out.first);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}

test "recursive CTEs: the limit counts runs of the recursive part (design D5 of recursive-ctes)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: types.Diagnostic = undefined;
    // 999 runs add rows, run 1,000 adds none: within the limit.
    const ok = try runLimited(a, testing.allocator, "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 1000) SELECT count(*) FROM t", &d, 1000);
    try testing.expect(ok.ok);
    try testing.expectEqualStrings("1000", ok.first);
    // Run 1,000 still adds a row: run 1,001 would be needed. With UNION
    // and strings too, leaving nothing behind.
    const sqls = [_][]const u8{
        "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 1001) SELECT count(*) FROM t",
        "WITH RECURSIVE t(n, s) AS (SELECT 1, 'a string longer than twelve bytes' UNION SELECT n + 1, s FROM t) SELECT count(*) FROM t",
        "WITH RECURSIVE t(n) AS MATERIALIZED (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3",
    };
    for (sqls) |sql| {
        const out = try runLimited(a, testing.allocator, sql, &d, 1000);
        try testing.expect(!out.ok);
        try testing.expectEqual(types.Category.execution, d.category);
        try testing.expect(std.mem.indexOf(u8, d.message, "\"t\" did not end after 1000 runs") != null);
    }
    // An outer LIMIT stops an inlined recursion long before the limit.
    const stopped = try runLimited(a, testing.allocator, "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3", &d, 1000);
    try testing.expect(stopped.ok);
    try testing.expectEqual(3, stopped.rows);
}

test "recursive CTEs: materialized CTEs and kept build sides inside the recursive part are refilled every run (design D5 of recursive-ctes)" {
    // Three runs of the recursive part, each materializing u from its own
    // working table (the last one finds no row with n < 3).
    try expectCorrelated("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH u AS MATERIALIZED (SELECT n FROM t) SELECT a.n + 1 FROM u AS a JOIN u AS b ON a.n = b.n WHERE a.n < 3)) SELECT count(*) FROM t", "3", 3, 0);
    // A LATERAL input over the working table: its build side refilled per run.
    try expectCorrelated("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT s.m FROM (VALUES (1)) AS v(x), LATERAL (SELECT n + x AS m FROM t WHERE n < 3) AS s) SELECT count(*) FROM t", "3", 0, 3);
    // A materialized CTE outside the recursive part runs once.
    try expectCorrelated("WITH RECURSIVE c AS MATERIALIZED (SELECT 3 AS k), t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t, c WHERE n < k) SELECT count(*) FROM t", "3", 1, 0);
    // A recursive CTE inside the recursive part, run again per outer run.
    // t is 1, 4, 7, 10: each run counts w up from n by two.
    try expectCorrelated("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH RECURSIVE w(k, base) AS MATERIALIZED (SELECT n, n FROM t WHERE n < 10 UNION ALL SELECT k + 1, base FROM w WHERE k < base + 2) SELECT max(k) + 1 FROM w HAVING count(*) > 0)) SELECT max(n) FROM t", "10", 4, 0);
}

test "out of memory at every allocation of a recursive CTE with UNION, an inner materialized CTE and a join" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sql = "WITH RECURSIVE e(a, b) AS (VALUES (1, 2), (2, 3), (3, 1), (3, 4)), r(n, s) AS (SELECT 1, 'a string longer than twelve bytes' UNION (WITH u AS MATERIALIZED (SELECT n, s FROM r) SELECT e.b, u.s FROM u JOIN e ON e.a = u.n)) SELECT count(*) FROM r";
    var d: types.Diagnostic = undefined;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const out = runCounted(a, failing.allocator(), sql, &d) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => |e| return e,
        };
        if (!failing.has_induced_failure) {
            try testing.expect(out.ok);
            try testing.expectEqualStrings("4", out.first);
            break;
        }
    }
    try testing.expect(fail_index > 10);
}
