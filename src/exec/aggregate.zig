//! Hash aggregation (design D3, D4 of zig-aggregation): the second pipeline
//! breaker. A grouped query level pushes its source's batches here; per
//! batch, the level's `WHERE` selects rows, the keys and aggregate
//! arguments are evaluated on them, every row is found or added in the
//! group table (`hash.GroupTable`, so NULL keys form one group), and each
//! aggregate's state of the row's group is updated with a typed loop.
//! Without keys every row belongs to group 0, with no hashing. When the
//! source has ended, `finish` pushes one row per group (keys, then
//! aggregate results; groups in insertion order) in batches of at most
//! `batch_size` into the level's post-stage.
//!
//! States are struct-of-arrays per aggregate, grown with the group count.
//! `DISTINCT` aggregates have a second group table per aggregate, keyed on
//! (group id, arguments); a row updates the state only when it adds a new
//! entry there. Extension aggregates keep `state_size` bytes per group in
//! one aligned buffer and are called once per batch (`update`) and once
//! per output batch (`finalize`); `deinit` calls their `destroy`.
//!
//! Memory: groups, states and `DISTINCT` tables come from the allocator
//! given to `init` (the session's accounting allocator) and live until
//! `deinit`; per-batch work lives in an arena reset between batches.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval_mod = @import("eval.zig");
const hash = @import("hash.zig");
const external = @import("external.zig");
const sort = @import("sort.zig");
const abi = @import("../plan/functions.zig").abi;
const Vector = vector.Vector;
const Batch = vector.Batch;
const Rows = vector.Rows;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// 10^38: a `DECIMAL(38,s)` sum must stay below it in magnitude.
const decimal_bound: i128 = std.math.pow(i128, 10, 38);

/// The states of a list of aggregate calls, one per group id (design D6
/// of zig-window-functions): hash aggregation keeps one per group, the
/// window operator one per partition.
pub const States = struct {
    gpa: std.mem.Allocator,
    d: *Diagnostic,
    text: []const u8,
    states: []State,
    /// Number of groups whose states exist.
    group_count: u32 = 0,
    /// Owned strings of `min`/`max` over `VARCHAR`.
    storage: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, calls: []const bound.AggregateCall, text: []const u8, d: *Diagnostic) Error!States {
        const states = try gpa.alloc(State, calls.len);
        for (states, calls) |*s, *call| s.* = State.init(gpa, call);
        return .{ .gpa = gpa, .d = d, .text = text, .states = states, .storage = .init(gpa) };
    }

    pub fn deinit(st: *States) void {
        for (st.states) |*s| s.deinit(st.gpa);
        st.gpa.free(st.states);
        st.storage.deinit();
    }

    /// Adds states for groups up to `count`; `ba` serves per-call work.
    pub fn grow(st: *States, ba: std.mem.Allocator, count: u32) Error!void {
        if (count <= st.group_count) return;
        for (st.states) |*s| try s.grow(st.gpa, ba, st.d, count);
        st.group_count = count;
    }

    /// Adds rows to call `i`'s states: `args` are dense over the rows,
    /// `ids` the rows' groups.
    pub fn update(st: *States, ba: std.mem.Allocator, i: usize, args: []const Vector, ids: []const u32) Error!void {
        return st.states[i].update(st, ba, args, ids);
    }

    /// Call `i`'s results of groups `start..start+len`. The states are
    /// left as they are, so more rows may be added afterwards.
    pub fn finalize(st: *States, ba: std.mem.Allocator, i: usize, start: u32, len: u32) Error!Vector {
        return st.states[i].finalize(st, ba, start, len);
    }

    /// Merges group `src[r]` of `from` into group `dst[r]` of this call's
    /// states, for every `r` (design D6 of window-frames). `from` holds the
    /// same calls; it may be `st` itself, then no target is also a source.
    /// The sources stay as they are. Never for `DISTINCT` calls.
    pub fn combine(st: *States, ba: std.mem.Allocator, i: usize, from: *const States, src: []const u32, dst: []const u32) Error!void {
        return st.states[i].combine(st, ba, &from.states[i], src, dst);
    }

    fn tooLong(st: *const States, call: *const bound.AggregateCall) Error {
        return st.d.fail(.execution, "{s}: the result is too long (more than 1 GiB) in {s}", .{ call.function.name(), call.span.text(st.text) });
    }

    fn overflow(st: *const States, call: *const bound.AggregateCall) Error {
        return st.d.failHint(.execution, "overflow in {s}: the result does not fit {f}", .{ call.span.text(st.text), call.type }, "for a DOUBLE sum, check the values; for a DECIMAL sum, scale the values down first", .{});
    }
};

/// One grouping set of a level (design D4 of grouping-extensions): its
/// keys, its group table and its aggregates' states.
const SetState = struct {
    /// Indexes into the level's keys, sorted.
    keys: []const u32,
    groups: hash.GroupTable,
    states: States,
    /// Rows whose mask column is NULL are left out of this set entirely:
    /// it has keys besides the domain keys (design D7).
    skip_masked: bool,
};

pub const Aggregate = struct {
    gpa: std.mem.Allocator,
    d: *Diagnostic,
    text: []const u8,
    subqueries: ?eval_mod.Subqueries,
    /// The statement's zone; set by the pipeline.
    tz: types.timezone.Context = .{},
    aggregation: *const bound.Aggregation,
    /// The level's `WHERE`, over the source's columns.
    filter: ?*const bound.Expr,
    key_types: []SqlType,
    /// One per grouping set; one set of all keys without grouping sets.
    /// The first `sets_ready` are initialized.
    sets: []SetState,
    sets_ready: usize = 0,
    /// Per aggregate call: for `grouping()`, per argument the indexes of
    /// every key equal to it (several when select-list items repeat an
    /// expression, design D4 of grouping-keys-per-item); empty for the
    /// others.
    grouping_keys: [][][]u32,
    batch_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, g: *const bound.Aggregation, filter: ?*const bound.Expr, text: []const u8, d: *Diagnostic, subqueries: ?eval_mod.Subqueries) Error!Aggregate {
        var a: Aggregate = .{
            .gpa = gpa,
            .d = d,
            .text = text,
            .subqueries = subqueries,
            .aggregation = g,
            .filter = filter,
            .key_types = &.{},
            .sets = &.{},
            .grouping_keys = &.{},
            .batch_arena = .init(gpa),
        };
        errdefer a.deinit();
        a.key_types = try gpa.alloc(SqlType, g.keys.len);
        for (a.key_types, g.keys) |*t, k| t.* = k.type;
        a.grouping_keys = try gpa.alloc([][]u32, g.aggregates.len);
        @memset(a.grouping_keys, &.{});
        for (a.grouping_keys, g.aggregates) |*o, call| {
            if (call.function != .grouping) continue;
            o.* = try gpa.alloc([]u32, call.args.len);
            @memset(o.*, &.{});
            for (o.*, call.args) |*keys, arg| {
                var n: usize = 0;
                for (g.keys) |key| n += @intFromBool(bound.sameExpr(key, arg));
                if (n == 0) return d.fail(.internal, "grouping() argument is no key: {s}", .{arg.span.text(text)});
                keys.* = try gpa.alloc(u32, n);
                n = 0;
                for (g.keys, 0..) |key, i| {
                    if (!bound.sameExpr(key, arg)) continue;
                    keys.*[n] = @intCast(i);
                    n += 1;
                }
            }
        }
        const all_keys = try a.batch_arena.allocator().alloc(u32, g.keys.len);
        for (all_keys, 0..) |*k, i| k.* = @intCast(i);
        const set_keys: []const []const u32 = if (g.sets.len == 0) &.{all_keys} else g.sets;
        a.sets = try gpa.alloc(SetState, set_keys.len);
        for (a.sets, set_keys) |*set, keys| {
            const owned = try gpa.dupe(u32, keys);
            errdefer gpa.free(owned);
            const set_types = try gpa.alloc(SqlType, keys.len);
            errdefer gpa.free(set_types);
            for (set_types, keys) |*t, k| t.* = a.key_types[k];
            const states = try States.init(gpa, g.aggregates, text, d);
            set.* = .{
                .keys = owned,
                .groups = .init(gpa, set_types),
                .states = states,
                .skip_masked = g.mask != null and keys.len > g.mask_keys,
            };
            a.sets_ready += 1;
            // Without keys, the one group exists even when no row arrives.
            if (keys.len == 0) try set.states.grow(a.batch_arena.allocator(), 1);
        }
        return a;
    }

    pub fn deinit(a: *Aggregate) void {
        for (a.sets[0..a.sets_ready]) |*set| {
            set.states.deinit();
            a.gpa.free(set.groups.column_types);
            set.groups.deinit();
            a.gpa.free(set.keys);
        }
        a.gpa.free(a.sets);
        for (a.grouping_keys) |args| {
            for (args) |keys| a.gpa.free(keys);
            a.gpa.free(args);
        }
        a.gpa.free(a.grouping_keys);
        a.gpa.free(a.key_types);
        a.batch_arena.deinit();
    }

    pub fn sink(a: *Aggregate) Sink {
        return .{ .ctx = a, .push = push };
    }

    fn push(ctx: *anyopaque, input: *const Batch) Error!Flow {
        const a: *Aggregate = @ptrCast(@alignCast(ctx));
        _ = a.batch_arena.reset(.retain_capacity);
        const ba = a.batch_arena.allocator();
        const ec: eval_mod.Context = .{ .arena = ba, .d = a.d, .text = a.text, .subqueries = a.subqueries, .tz = a.tz };
        const g = a.aggregation;

        const rows = (try selectRows(&ec, a.filter, input)) orelse return .more;
        const n = rows.count;
        const keys = try ba.alloc(Vector, g.keys.len);
        for (keys, g.keys) |*k, e| k.* = try eval_mod.eval(&ec, e, input, rows);
        // Rows whose mask column is NULL (a domain row without matches,
        // design D8 of zig-correlated-subqueries) update no aggregate; in a
        // set with keys besides the domain's they form no group either
        // (design D7 of grouping-extensions). `kept` lists the others.
        var kept: ?[]u16 = null;
        if (g.mask) |m| {
            const mask = &input.columns[m];
            const sel = try ba.alloc(u16, n);
            var k: u32 = 0;
            for (0..n) |ii| {
                if (!mask.isValid(rows.index(@intCast(ii)))) continue;
                sel[k] = @intCast(ii);
                k += 1;
            }
            if (k < n) kept = sel[0..k];
        }
        const update_rows: Rows = if (kept) |sel| .{ .count = @intCast(sel.len), .sel = try absoluteRows(ba, rows, sel) } else rows;
        // Every call's arguments, then its filter, once for all sets.
        const args = try ba.alloc([]Vector, g.aggregates.len);
        for (args, g.aggregates) |*out, *call| {
            if (call.function == .grouping or update_rows.count == 0) {
                out.* = &.{};
                continue;
            }
            out.* = try ba.alloc(Vector, call.args.len + @intFromBool(call.filter != null));
            for (out.*[0..call.args.len], call.args) |*v, e| v.* = try eval_mod.eval(&ec, e, input, update_rows);
            if (call.filter) |f| out.*[call.args.len] = try eval_mod.eval(&ec, f, input, update_rows);
        }
        const ids = try ba.alloc(u32, n);
        const sel = try ba.alloc(u16, n);
        const kept_ids = try ba.alloc(u32, update_rows.count);
        for (a.sets) |*set| {
            // `ids` per row of `rows` (dense), or per kept row when masked
            // rows are left out of the set.
            const positions: ?[]const u16 = if (set.skip_masked) kept else null;
            const count: u32 = if (positions) |p| @intCast(p.len) else n;
            if (set.keys.len == 0) {
                @memset(ids[0..count], 0);
            } else {
                const set_keys = try ba.alloc(Vector, set.keys.len);
                for (set_keys, set.keys) |*v, k| v.* = keys[k];
                var added: u32 = 0;
                for (ids[0..count], 0..) |*id, ii| {
                    const r: u32 = if (positions) |p| p[ii] else @intCast(ii);
                    const found = try set.groups.findOrInsert(set_keys, r);
                    id.* = found.id;
                    if (found.new) {
                        sel[added] = @intCast(r);
                        added += 1;
                    }
                }
                try set.groups.commit(set_keys, sel[0..added]);
                try set.states.grow(ba, set.groups.count());
            }
            if (update_rows.count == 0) continue;
            var update_ids: []const u32 = ids[0..count];
            if (kept != null and positions == null) {
                for (kept_ids, kept.?) |*o, r| o.* = ids[r];
                update_ids = kept_ids;
            }
            for (args, 0..) |call_args, i| {
                if (g.aggregates[i].function == .grouping) continue;
                try set.states.update(ba, i, call_args, update_ids);
            }
        }
        // Hash aggregation needs all of its input.
        return .more;
    }

    /// Pushes one row per group into `downstream` (design D3), set by set
    /// (design D4 of grouping-extensions): the keys outside a set are
    /// NULL, `grouping()` a constant per set. Stops early when
    /// `downstream` answers `stop`.
    pub fn finish(a: *Aggregate, downstream: Sink) Error!void {
        const g = a.aggregation;
        const k = g.keys.len;
        for (a.sets) |*set| {
            const count = set.states.group_count;
            var start: u32 = 0;
            while (start < count) {
                _ = a.batch_arena.reset(.retain_capacity);
                const ba = a.batch_arena.allocator();
                const len = @min(vector.batch_size, count - start);
                const columns = try ba.alloc(Vector, k + g.aggregates.len);
                for (columns[0..k], a.key_types, 0..) |*col, t, c| {
                    col.* = try Vector.init(ba, t, len);
                    const in_set = std.mem.indexOfScalar(u32, set.keys, @intCast(c)) orelse continue;
                    for (0..len) |i| {
                        const r = set.groups.row(start + @as(u32, @intCast(i)));
                        try col.set(ba, @intCast(i), r.columns[in_set].get(r.row));
                    }
                }
                for (columns[k..], g.aggregates, a.grouping_keys, 0..) |*col, call, gk, i| {
                    if (call.function != .grouping) {
                        col.* = try set.states.finalize(ba, i, start, len);
                        continue;
                    }
                    var bits: i64 = 0;
                    // 1 only when no key equal to the argument is in the set.
                    for (gk) |keys| {
                        const in_set = for (keys) |key| {
                            if (std.mem.indexOfScalar(u32, set.keys, key) != null) break true;
                        } else false;
                        bits = (bits << 1) | @intFromBool(!in_set);
                    }
                    col.* = try Vector.initConstant(ba, .integer, .{ .int = bits }, len);
                }
                const batch: Batch = .{ .len = len, .columns = columns };
                if (try downstream.send(&batch) == .stop) return;
                start += len;
            }
        }
    }
};

/// The rows of `input` at positions `sel` of `rows`.
fn absoluteRows(ba: std.mem.Allocator, rows: Rows, sel: []const u16) error{OutOfMemory}![]u16 {
    const out = try ba.alloc(u16, sel.len);
    for (out, sel) |*o, ii| o.* = @intCast(rows.index(ii));
    return out;
}

/// The rows of `input` for which `filter` is true; all rows without a
/// filter; null when none is.
pub fn selectRows(ec: *const eval_mod.Context, filter: ?*const bound.Expr, input: *const Batch) Error!?Rows {
    const f = filter orelse return .{ .count = input.len };
    const keep = try eval_mod.eval(ec, f, input, .{ .count = input.len });
    const sel = try ec.arena.alloc(u16, input.len);
    var n: u32 = 0;
    for (0..input.len) |ii| {
        const i: u32 = @intCast(ii);
        const v = keep.get(i);
        if (v == .boolean and v.boolean) {
            sel[n] = @intCast(i);
            n += 1;
        }
    }
    if (n == 0) return null;
    if (n == input.len) return .{ .count = n };
    return .{ .count = n, .sel = sel[0..n] };
}

/// Per group: a value and whether one was seen.
fn Acc(comptime T: type) type {
    return struct {
        value: std.ArrayList(T) = .empty,
        seen: std.ArrayList(bool) = .empty,

        fn grow(s: *@This(), gpa: std.mem.Allocator, count: u32) error{OutOfMemory}!void {
            const old = s.value.items.len;
            try s.value.resize(gpa, count);
            try s.seen.resize(gpa, count);
            @memset(s.value.items[old..], std.mem.zeroes(T));
            @memset(s.seen.items[old..], false);
        }

        fn deinit(s: *@This(), gpa: std.mem.Allocator) void {
            s.value.deinit(gpa);
            s.seen.deinit(gpa);
        }
    };
}

/// A sum and a count per group.
fn Avg(comptime T: type) type {
    return struct {
        sum: std.ArrayList(T) = .empty,
        count: std.ArrayList(i64) = .empty,

        fn grow(s: *@This(), gpa: std.mem.Allocator, n: u32) error{OutOfMemory}!void {
            const old = s.sum.items.len;
            try s.sum.resize(gpa, n);
            try s.count.resize(gpa, n);
            @memset(s.sum.items[old..], 0);
            @memset(s.count.items[old..], 0);
        }

        fn deinit(s: *@This(), gpa: std.mem.Allocator) void {
            s.sum.deinit(gpa);
            s.count.deinit(gpa);
        }
    };
}

/// Per group: count, mean and the sum of squared differences from the
/// mean, by Welford's method; merged by Chan's formula (design D1 of
/// statistical-aggregates).
const Moments = struct {
    count: std.ArrayList(i64) = .empty,
    mean: std.ArrayList(f64) = .empty,
    m2: std.ArrayList(f64) = .empty,

    fn grow(s: *Moments, gpa: std.mem.Allocator, n: u32) error{OutOfMemory}!void {
        const old = s.count.items.len;
        try s.count.resize(gpa, n);
        try s.mean.resize(gpa, n);
        try s.m2.resize(gpa, n);
        @memset(s.count.items[old..], 0);
        @memset(s.mean.items[old..], 0);
        @memset(s.m2.items[old..], 0);
    }

    fn deinit(s: *Moments, gpa: std.mem.Allocator) void {
        s.count.deinit(gpa);
        s.mean.deinit(gpa);
        s.m2.deinit(gpa);
    }

    /// Adds `x` to group `g`; false when a finite input made the moments
    /// infinite (overflow).
    fn add(s: *Moments, g: u32, x: f64) bool {
        const n = s.count.items[g] + 1;
        const mean = s.mean.items[g];
        const delta = x - mean;
        const new_mean = mean + delta / @as(f64, @floatFromInt(n));
        const m2 = s.m2.items[g] + delta * (x - new_mean);
        s.count.items[g] = n;
        s.mean.items[g] = new_mean;
        s.m2.items[g] = m2;
        return !std.math.isFinite(x) or (std.math.isFinite(new_mean) and std.math.isFinite(m2));
    }

    /// Merges group `x` of `f` into group `y`; false on overflow.
    fn merge(s: *Moments, y: u32, f: *const Moments, x: u32) bool {
        const nb = f.count.items[x];
        if (nb == 0) return true;
        const na = s.count.items[y];
        if (na == 0) {
            s.count.items[y] = nb;
            s.mean.items[y] = f.mean.items[x];
            s.m2.items[y] = f.m2.items[x];
            return true;
        }
        const n = na + nb;
        const fa: f64 = @floatFromInt(na);
        const fb: f64 = @floatFromInt(nb);
        const fnn: f64 = @floatFromInt(n);
        const delta = f.mean.items[x] - s.mean.items[y];
        const before = std.math.isFinite(s.m2.items[y]) and std.math.isFinite(f.m2.items[x]) and std.math.isFinite(delta);
        s.mean.items[y] += delta * fb / fnn;
        s.m2.items[y] += f.m2.items[x] + delta * delta * fa * fb / fnn;
        s.count.items[y] = n;
        return !before or (std.math.isFinite(s.mean.items[y]) and std.math.isFinite(s.m2.items[y]));
    }

    /// The statistic of `f` for group `g`, null with too few values.
    fn result(s: *const Moments, f: bound.AggregateFunction, g: u32) ?f64 {
        const n = s.count.items[g];
        const sample = f == .var_samp or f == .stddev_samp;
        if (n == 0 or (sample and n < 2)) return null;
        const divisor: f64 = @floatFromInt(if (sample) n - 1 else n);
        const v = s.m2.items[g] / divisor;
        return if (f == .stddev_samp or f == .stddev_pop) @sqrt(v) else v;
    }
};

/// The rows of an aggregate whose result depends on their order
/// (`string_agg` with `ORDER BY`, the percentiles, `median`): every row is
/// kept with its group, and sorted by group, keys and arrival before the
/// first `finalize` after an update (design D3 of ordered-aggregates).
const Ordered = struct {
    const Ref = struct { group: u32, chunk: u32, row: u32 };

    /// Copies of the arguments, in the aggregation's storage.
    chunks: std.ArrayList([]Vector) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    groups: u32 = 0,
    /// After sorting: where each group's rows start (`groups + 1` entries).
    starts: std.ArrayList(u32) = .empty,
    sorted: bool = false,

    fn grow(s: *Ordered, gpa: std.mem.Allocator, n: u32) error{OutOfMemory}!void {
        _ = gpa;
        s.groups = n;
        s.sorted = false;
    }

    fn deinit(s: *Ordered, gpa: std.mem.Allocator) void {
        s.chunks.deinit(gpa);
        s.refs.deinit(gpa);
        s.starts.deinit(gpa);
    }

    fn add(s: *Ordered, gpa: std.mem.Allocator, storage: std.mem.Allocator, call: *const bound.AggregateCall, args: []const Vector, rows: Rows, ids: []const u32) Error!void {
        const arg_types = try storage.alloc(SqlType, call.args.len);
        for (arg_types, call.args) |*t, e| t.* = e.type;
        const copy = try sort.copyRows(storage, arg_types, args, rows.count, rows.sel);
        const chunk: u32 = @intCast(s.chunks.items.len);
        try s.chunks.append(gpa, copy);
        try s.refs.ensureUnusedCapacity(gpa, rows.count);
        for (0..rows.count) |i| {
            s.refs.appendAssumeCapacity(.{ .group = ids[rows.index(@intCast(i))], .chunk = chunk, .row = @intCast(i) });
        }
        s.sorted = false;
    }

    const Context = struct { s: *const Ordered, order: []const bound.AggregateOrder };

    fn lessThan(c: Context, x: Ref, y: Ref) bool {
        if (x.group != y.group) return x.group < y.group;
        for (c.order) |k| {
            const a = &c.s.chunks.items[x.chunk][k.arg];
            const b = &c.s.chunks.items[y.chunk][k.arg];
            const av = a.isValid(x.row);
            const bv = b.isValid(y.row);
            if (!av or !bv) {
                if (av == bv) continue;
                return !av == k.nulls_first;
            }
            var ord = sort.orderAt(a, x.row, b, y.row);
            if (k.descending) ord = ord.invert();
            if (ord != .eq) return ord == .lt;
        }
        if (x.chunk != y.chunk) return x.chunk < y.chunk;
        return x.row < y.row;
    }

    fn ensureSorted(s: *Ordered, gpa: std.mem.Allocator, order: []const bound.AggregateOrder) error{OutOfMemory}!void {
        if (s.sorted) return;
        std.sort.pdq(Ref, s.refs.items, Context{ .s = s, .order = order }, lessThan);
        try s.starts.resize(gpa, s.groups + 1);
        @memset(s.starts.items, 0);
        for (s.refs.items) |r| s.starts.items[r.group + 1] += 1;
        for (1..s.starts.items.len) |i| s.starts.items[i] += s.starts.items[i - 1];
        s.sorted = true;
    }

    fn rowsOf(s: *const Ordered, g: u32) []const Ref {
        return s.refs.items[s.starts.items[g]..s.starts.items[g + 1]];
    }

    fn value(s: *const Ordered, r: Ref, arg: u32) types.Value {
        return s.chunks.items[r.chunk][arg].get(r.row);
    }
};

/// The first arguments of a group's rows of an `Ordered` state as a list
/// value (`array_agg`, design D8 of list-values); valid while the state is.
const OrderedRows = struct {
    o: *const Ordered,
    refs: []const Ordered.Ref,

    fn get(ctx: *const anyopaque, i: u32) types.Value {
        const self: *const OrderedRows = @ptrCast(@alignCast(ctx));
        return self.o.value(self.refs[i], 0);
    }

    fn list(self: *const OrderedRows) types.value.ListRef {
        return .{ .ctx = self, .get = get, .offset = 0, .len = @intCast(self.refs.len) };
    }
};

/// Appends `sep` (unless `cur` is empty) and `x` to `cur`, growing its
/// buffer in `storage` by doubling; false when the result would pass the
/// longest string.
fn appendString(storage: std.mem.Allocator, cur: *OwnedString, sep: []const u8, x: []const u8) error{OutOfMemory}!bool {
    const add = (if (cur.len > 0) sep.len else 0) + x.len;
    const need = @as(usize, cur.len) + add;
    if (need > types.utf8.max_len) return false;
    if (need > cur.cap) {
        const cap: u32 = @intCast(@min(@max(need * 2, 16), types.utf8.max_len));
        const buf = try storage.alloc(u8, cap);
        if (cur.len > 0) @memcpy(buf[0..cur.len], cur.slice());
        cur.ptr = buf.ptr;
        cur.cap = cap;
    }
    const p = cur.ptr.?;
    var at: usize = cur.len;
    if (cur.len > 0) {
        @memcpy(p[at .. at + sep.len], sep);
        at += sep.len;
    }
    @memcpy(p[at .. at + x.len], x);
    cur.len = @intCast(need);
    return true;
}

/// `string_agg` without `ORDER BY`: the text per group, and the
/// separator, a constant (design D2 of ordered-aggregates) copied from the
/// first row (window inputs make it a column).
const Concat = struct {
    acc: Acc(OwnedString) = .{},
    sep: []const u8 = "",

    fn grow(s: *Concat, gpa: std.mem.Allocator, n: u32) error{OutOfMemory}!void {
        try s.acc.grow(gpa, n);
    }

    fn deinit(s: *Concat, gpa: std.mem.Allocator) void {
        s.acc.deinit(gpa);
    }
};

/// The order a new value must have against the current one to replace it:
/// `bool_and` is the minimum of booleans, `bool_or` the maximum.
fn wanted(f: bound.AggregateFunction) std.math.Order {
    return switch (f) {
        .min, .bool_and => .lt,
        else => .gt,
    };
}

/// Per group: the sums of an interval's parts, unbounded until `finalize`
/// checks them (design D8 of dates-and-times), and the count for `avg`.
const IntervalSum = struct {
    const Wide = struct { months: i128 = 0, days: i128 = 0, micros: i128 = 0 };

    sum: std.ArrayList(Wide) = .empty,
    count: std.ArrayList(i64) = .empty,

    fn grow(s: *IntervalSum, gpa: std.mem.Allocator, n: u32) error{OutOfMemory}!void {
        const old = s.sum.items.len;
        try s.sum.resize(gpa, n);
        try s.count.resize(gpa, n);
        @memset(s.sum.items[old..], .{});
        @memset(s.count.items[old..], 0);
    }

    fn deinit(s: *IntervalSum, gpa: std.mem.Allocator) void {
        s.sum.deinit(gpa);
        s.count.deinit(gpa);
    }

    /// Adds `x` to group `g`; i128 sums of i32/i64 parts cannot overflow
    /// before 2^63 rows.
    fn add(s: *IntervalSum, g: u32, months: i128, days: i128, micros: i128, count: i64) void {
        const w = &s.sum.items[g];
        w.months += months;
        w.days += days;
        w.micros += micros;
        s.count.items[g] += count;
    }
};

/// A `VARCHAR` minimum or maximum, owned by the aggregate's storage.
const OwnedString = struct {
    ptr: ?[*]u8 = null,
    len: u32 = 0,
    cap: u32 = 0,

    fn slice(s: OwnedString) []const u8 {
        const p = s.ptr orelse return "";
        return p[0..s.len];
    }
};

/// An extension aggregate's states: `stride` bytes per group in one buffer.
const External = struct {
    calls: external.AggregateCalls,
    bytes: std.ArrayListAligned(u8, .fromByteUnits(abi.max_state_align)) = .empty,
    stride: usize,
    /// Groups whose states exist (and get `destroy`).
    count: u32 = 0,

    fn pointers(e: *const External, a: std.mem.Allocator, ids: []const u32) error{OutOfMemory}![]*anyopaque {
        const out = try a.alloc(*anyopaque, ids.len);
        for (out, ids) |*p, id| p.* = @ptrCast(e.bytes.items.ptr + id * e.stride);
        return out;
    }

    fn range(e: *const External, a: std.mem.Allocator, start: u32, len: u32) error{OutOfMemory}![]*anyopaque {
        const out = try a.alloc(*anyopaque, len);
        for (out, 0..) |*p, i| p.* = @ptrCast(e.bytes.items.ptr + (start + i) * e.stride);
        return out;
    }
};

const State = struct {
    call: *const bound.AggregateCall,
    kind: Kind,
    /// For `DISTINCT`: the (group id, arguments) seen so far.
    seen: ?hash.GroupTable = null,
    seen_types: []SqlType = &.{},

    const Kind = union(enum) {
        count: std.ArrayList(i64),
        /// `sum(INTEGER)`: checked `BIGINT`.
        sum_bigint: Acc(i64),
        /// `sum(BIGINT)`, `sum(DECIMAL)`: `DECIMAL(38,s)`.
        sum_decimal: Acc(i128),
        sum_double: Acc(f64),
        avg_decimal: Avg(i128),
        avg_double: Avg(f64),
        /// The variances and standard deviations.
        moments: Moments,
        /// `string_agg` without `ORDER BY`: the text so far per group.
        concat: Concat,
        /// Aggregates over sorted rows.
        ordered: Ordered,
        /// `min`/`max` of integers, decimals and booleans, held as `i128`.
        min_max_int: Acc(i128),
        min_max_double: Acc(f64),
        min_max_string: Acc(OwnedString),
        /// `min`/`max` of `INTERVAL`, ordered by length.
        min_max_interval: Acc(types.Interval),
        /// `sum`/`avg` of `INTERVAL`.
        sum_interval: IntervalSum,
        /// `min`/`max` of NULL: always NULL.
        min_max_null,
        /// `grouping()`: no state; hash aggregation computes it per set
        /// (design D3 of grouping-extensions).
        grouping,
        external: External,
    };

    fn init(gpa: std.mem.Allocator, call: *const bound.AggregateCall) State {
        const arg_type: SqlType = if (call.args.len > 0) call.args[0].type else .null;
        const kind: Kind = switch (call.function) {
            .count_star, .count => .{ .count = .empty },
            .sum => switch (arg_type) {
                .interval => .{ .sum_interval = .{} },
                .integer => .{ .sum_bigint = .{} },
                .double => .{ .sum_double = .{} },
                else => .{ .sum_decimal = .{} },
            },
            .avg => if (arg_type == .interval) .{ .sum_interval = .{} } else if (arg_type == .double) .{ .avg_double = .{} } else .{ .avg_decimal = .{} },
            .stddev_samp, .stddev_pop, .var_samp, .var_pop => .{ .moments = .{} },
            .bool_and, .bool_or => .{ .min_max_int = .{} },
            .string_agg => if (call.order_by.len == 0) .{ .concat = .{} } else .{ .ordered = .{} },
            .percentile_cont, .percentile_disc, .median, .array_agg => .{ .ordered = .{} },
            .min, .max => switch (arg_type.physical()) {
                .none => .min_max_null,
                // Sorted by the binder's order, the first taken (design D8
                // of list-values).
                .list, .@"struct" => .{ .ordered = .{} },
                .f32, .f64 => .{ .min_max_double = .{} },
                .string => .{ .min_max_string = .{} },
                .interval => .{ .min_max_interval = .{} },
                else => .{ .min_max_int = .{} },
            },
            .grouping => .grouping,
            .external => |f| blk: {
                const fns = &f.kind.aggregate;
                break :blk .{ .external = .{
                    .calls = .of(f, gpa),
                    .stride = @max(1, std.mem.alignForward(usize, fns.state_size, fns.state_align)),
                } };
            },
        };
        return .{ .call = call, .kind = kind };
    }

    fn deinit(s: *State, gpa: std.mem.Allocator) void {
        switch (s.kind) {
            .count => |*c| c.deinit(gpa),
            .min_max_null, .grouping => {},
            .external => |*e| {
                if (e.count > 0) {
                    // `destroy` on every state, in slices of pointers on the stack.
                    var buf: [256]*anyopaque = undefined;
                    var start: u32 = 0;
                    while (start < e.count) {
                        const len: u32 = @min(buf.len, e.count - start);
                        for (buf[0..len], 0..) |*p, i| p.* = @ptrCast(e.bytes.items.ptr + (start + i) * e.stride);
                        e.calls.destroy(buf[0..len]);
                        start += len;
                    }
                }
                e.bytes.deinit(gpa);
            },
            inline else => |*x| x.deinit(gpa),
        }
        if (s.seen) |*t| t.deinit();
        gpa.free(s.seen_types);
    }

    fn grow(s: *State, gpa: std.mem.Allocator, ba: std.mem.Allocator, d: *Diagnostic, count: u32) Error!void {
        switch (s.kind) {
            .count => |*c| {
                const old = c.items.len;
                try c.resize(gpa, count);
                @memset(c.items[old..], 0);
            },
            .min_max_null, .grouping => {},
            .external => |*e| {
                const old = e.count;
                try e.bytes.resize(gpa, count * e.stride);
                @memset(e.bytes.items[old * e.stride ..], 0);
                // From here on these states get `destroy`, even if `init` fails.
                e.count = count;
                try e.calls.init(ba, d, try e.range(ba, old, count - old));
            },
            inline else => |*x| try x.grow(gpa, count),
        }
    }

    /// Adds the rows of a batch: `args` are dense over its rows, `ids` the
    /// rows' groups. With a `FILTER`, its vector is the last of `args`:
    /// only rows where it is true go on (design D5 of grouping-extensions).
    fn update(s: *State, a: *States, ba: std.mem.Allocator, all_args: []const Vector, all_ids: []const u32) Error!void {
        if (s.kind == .grouping) return;
        var args = all_args;
        var ids = all_ids;
        if (s.call.filter != null) {
            const keep = &all_args[all_args.len - 1];
            args = all_args[0 .. all_args.len - 1];
            const sel = try ba.alloc(u16, all_ids.len);
            var m: u32 = 0;
            for (0..all_ids.len) |ii| {
                const v = keep.get(@intCast(ii));
                if (v == .boolean and v.boolean) {
                    sel[m] = @intCast(ii);
                    m += 1;
                }
            }
            if (m == 0) return;
            if (m < all_ids.len) {
                const kept: Rows = .{ .count = m, .sel = sel[0..m] };
                const dense = try ba.alloc(Vector, args.len);
                for (dense, args) |*dv, *src| dv.* = try eval_mod.gather(ba, src, kept);
                args = dense;
                const kept_ids = try ba.alloc(u32, m);
                for (kept_ids, sel[0..m]) |*id, r| id.* = all_ids[r];
                ids = kept_ids;
            }
        }
        const n: u32 = @intCast(ids.len);
        const receive_nulls = switch (s.call.function) {
            .external => |f| f.kind.aggregate.flags & abi.aggregate_receive_nulls != 0,
            // `array_agg` keeps NULLs (design D8 of list-values).
            .array_agg => true,
            else => false,
        };
        // Rows with a NULL argument are skipped (unless the function asks
        // for them); with DISTINCT, also rows seen before in their group.
        var rows: Rows = .{ .count = n };
        if (s.call.distinct) {
            rows = try s.distinctRows(a.gpa, ba, args, ids, receive_nulls);
        } else if (!receive_nulls and args.len > 0) {
            // A NULL `ORDER BY` key keeps its row (design D1 of ordered-aggregates).
            rows = try validRows(ba, args[0..@min(args.len, s.call.required orelse args.len)], n);
        }
        if (rows.count == 0) return;
        switch (s.kind) {
            // For count(x), `rows` holds only the rows with a value.
            .count => |*c| for (0..rows.count) |i| {
                c.items[ids[rows.index(@intCast(i))]] += 1;
            },
            .sum_bigint => |*acc| {
                const v = &args[0];
                const data = v.data.i32;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const g = ids[r];
                    const x: i64 = data[slot(v, r)];
                    acc.value.items[g] = std.math.add(i64, acc.value.items[g], x) catch return a.overflow(s.call);
                    acc.seen.items[g] = true;
                }
            },
            .sum_decimal => |*acc| switch (args[0].data) {
                inline .i64, .i128 => |data| {
                    const v = &args[0];
                    for (0..rows.count) |ii| {
                        const r = rows.index(@intCast(ii));
                        const g = ids[r];
                        const sum, const carry = @addWithOverflow(acc.value.items[g], @as(i128, data[slot(v, r)]));
                        if (carry != 0 or sum >= decimal_bound or sum <= -decimal_bound) return a.overflow(s.call);
                        acc.value.items[g] = sum;
                        acc.seen.items[g] = true;
                    }
                },
                else => return a.d.fail(.internal, "sum over {f}", .{args[0].type}),
            },
            .sum_double => |*acc| {
                const v = &args[0];
                const data = v.data.f64;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const g = ids[r];
                    const x = data[slot(v, r)];
                    const old = acc.value.items[g];
                    const sum = old + x;
                    if (std.math.isInf(sum) and !std.math.isInf(old) and !std.math.isInf(x)) return a.overflow(s.call);
                    acc.value.items[g] = sum;
                    acc.seen.items[g] = true;
                }
            },
            .avg_decimal => |*avg| switch (args[0].data) {
                inline .i64, .i128 => |data| {
                    const v = &args[0];
                    for (0..rows.count) |ii| {
                        const r = rows.index(@intCast(ii));
                        const g = ids[r];
                        const sum, const carry = @addWithOverflow(avg.sum.items[g], @as(i128, data[slot(v, r)]));
                        if (carry != 0) return a.overflow(s.call);
                        avg.sum.items[g] = sum;
                        avg.count.items[g] += 1;
                    }
                },
                else => return a.d.fail(.internal, "avg over {f}", .{args[0].type}),
            },
            .avg_double => |*avg| {
                const v = &args[0];
                const data = v.data.f64;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const g = ids[r];
                    const x = data[slot(v, r)];
                    const old = avg.sum.items[g];
                    const sum = old + x;
                    if (std.math.isInf(sum) and !std.math.isInf(old) and !std.math.isInf(x)) return a.overflow(s.call);
                    avg.sum.items[g] = sum;
                    avg.count.items[g] += 1;
                }
            },
            .concat => |*cat| {
                const storage = a.storage.allocator();
                cat.sep = try storage.dupe(u8, args[1].get(rows.index(0)).varchar);
                const sep = cat.sep;
                const acc = &cat.acc;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const g = ids[r];
                    const x = args[0].get(r).varchar;
                    if (!try appendString(storage, &acc.value.items[g], if (acc.seen.items[g]) sep else "", x)) return a.tooLong(s.call);
                    acc.seen.items[g] = true;
                }
            },
            .ordered => |*o| {
                if (s.call.function == .percentile_cont or s.call.function == .percentile_disc or s.call.function == .median) {
                    // A fraction that was not constant when binding.
                    for (0..rows.count) |ii| {
                        const v = args[1].get(rows.index(@intCast(ii))).double;
                        if (!(v >= 0 and v <= 1)) return a.d.fail(.execution, "percentile value {d} is not between 0 and 1", .{v});
                    }
                }
                try o.add(a.gpa, a.storage.allocator(), s.call, args, rows, ids);
            },
            .moments => |*m| {
                const v = &args[0];
                const data = v.data.f64;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    if (!m.add(ids[r], data[slot(v, r)])) return a.overflow(s.call);
                }
            },
            .min_max_int => |*acc| {
                const want = wanted(s.call.function);
                switch (args[0].data) {
                    inline .boolean, .i8, .i16, .i32, .i64, .i128 => |data| {
                        const v = &args[0];
                        for (0..rows.count) |ii| {
                            const r = rows.index(@intCast(ii));
                            const g = ids[r];
                            const x: i128 = data[slot(v, r)];
                            if (!acc.seen.items[g] or std.math.order(x, acc.value.items[g]) == want) {
                                acc.value.items[g] = x;
                                acc.seen.items[g] = true;
                            }
                        }
                    },
                    else => return a.d.fail(.internal, "{s} over {f}", .{ s.call.function.name(), args[0].type }),
                }
            },
            .min_max_double => |*acc| {
                const want = wanted(s.call.function);
                switch (args[0].data) {
                    // A REAL widens exactly; the result narrows back.
                    inline .f32, .f64 => |data| {
                        const v = &args[0];
                        for (0..rows.count) |ii| {
                            const r = rows.index(@intCast(ii));
                            const g = ids[r];
                            const x: f64 = data[slot(v, r)];
                            if (!acc.seen.items[g] or eval_mod.orderDouble(x, acc.value.items[g]) == want) {
                                acc.value.items[g] = x;
                                acc.seen.items[g] = true;
                            }
                        }
                    },
                    else => return a.d.fail(.internal, "{s} over {f}", .{ s.call.function.name(), args[0].type }),
                }
            },
            .min_max_string => |*acc| {
                const want = wanted(s.call.function);
                const v = &args[0];
                const data = v.data.string;
                const storage = a.storage.allocator();
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const g = ids[r];
                    const x = data[slot(v, r)].slice();
                    const cur = &acc.value.items[g];
                    if (acc.seen.items[g] and std.mem.order(u8, x, cur.slice()) != want) continue;
                    try setString(storage, cur, x);
                    acc.seen.items[g] = true;
                }
            },
            .min_max_interval => |*acc| {
                const want = wanted(s.call.function);
                const v = &args[0];
                const data = v.data.interval;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const g = ids[r];
                    const x = data[slot(v, r)];
                    if (!acc.seen.items[g] or types.interval.compare(x, acc.value.items[g]) == want) {
                        acc.value.items[g] = x;
                        acc.seen.items[g] = true;
                    }
                }
            },
            .sum_interval => |*acc| {
                const v = &args[0];
                const data = v.data.interval;
                for (0..rows.count) |ii| {
                    const r = rows.index(@intCast(ii));
                    const x = data[slot(v, r)];
                    acc.add(ids[r], x.months, x.days, x.micros, 1);
                }
            },
            .min_max_null, .grouping => {},
            .external => |*e| {
                const m = rows.count;
                const dense = try ba.alloc(Vector, args.len);
                for (dense, args) |*dv, *src| dv.* = try eval_mod.gather(ba, src, rows);
                const row_ids = try ba.alloc(u32, m);
                for (row_ids, 0..) |*id, i| id.* = ids[rows.index(@intCast(i))];
                try e.calls.update(ba, a.d, dense, try e.pointers(ba, row_ids));
            },
        }
    }

    /// Merges groups `src` of `from` (the same call's state) into groups
    /// `dst` (design D6 of window-frames).
    fn combine(s: *State, a: *States, ba: std.mem.Allocator, from: *const State, src: []const u32, dst: []const u32) Error!void {
        switch (s.kind) {
            .count => |*c| {
                const fc = from.kind.count.items;
                for (src, dst) |x, y| c.items[y] = std.math.add(i64, c.items[y], fc[x]) catch return a.overflow(s.call);
            },
            .sum_bigint => |*acc| {
                const f = &from.kind.sum_bigint;
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    acc.value.items[y] = std.math.add(i64, acc.value.items[y], f.value.items[x]) catch return a.overflow(s.call);
                    acc.seen.items[y] = true;
                }
            },
            .sum_decimal => |*acc| {
                const f = &from.kind.sum_decimal;
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    const sum, const carry = @addWithOverflow(acc.value.items[y], f.value.items[x]);
                    if (carry != 0 or sum >= decimal_bound or sum <= -decimal_bound) return a.overflow(s.call);
                    acc.value.items[y] = sum;
                    acc.seen.items[y] = true;
                }
            },
            .sum_double => |*acc| {
                const f = &from.kind.sum_double;
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    const old = acc.value.items[y];
                    const add = f.value.items[x];
                    const sum = old + add;
                    if (std.math.isInf(sum) and !std.math.isInf(old) and !std.math.isInf(add)) return a.overflow(s.call);
                    acc.value.items[y] = sum;
                    acc.seen.items[y] = true;
                }
            },
            .avg_decimal => |*avg| {
                const f = &from.kind.avg_decimal;
                for (src, dst) |x, y| {
                    if (f.count.items[x] == 0) continue;
                    const sum, const carry = @addWithOverflow(avg.sum.items[y], f.sum.items[x]);
                    if (carry != 0) return a.overflow(s.call);
                    avg.sum.items[y] = sum;
                    avg.count.items[y] = std.math.add(i64, avg.count.items[y], f.count.items[x]) catch return a.overflow(s.call);
                }
            },
            .avg_double => |*avg| {
                const f = &from.kind.avg_double;
                for (src, dst) |x, y| {
                    if (f.count.items[x] == 0) continue;
                    const old = avg.sum.items[y];
                    const add = f.sum.items[x];
                    const sum = old + add;
                    if (std.math.isInf(sum) and !std.math.isInf(old) and !std.math.isInf(add)) return a.overflow(s.call);
                    avg.sum.items[y] = sum;
                    avg.count.items[y] = std.math.add(i64, avg.count.items[y], f.count.items[x]) catch return a.overflow(s.call);
                }
            },
            .concat => |*cat| {
                const f = &from.kind.concat.acc;
                const storage = a.storage.allocator();
                const sep = from.kind.concat.sep;
                const acc = &cat.acc;
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    const text = f.value.items[x].slice();
                    if (!try appendString(storage, &acc.value.items[y], if (acc.seen.items[y]) sep else "", text)) return a.tooLong(s.call);
                    acc.seen.items[y] = true;
                }
            },
            .ordered => return a.d.fail(.internal, "{s} cannot combine groups", .{s.call.function.name()}),
            .moments => |*m| {
                const f = &from.kind.moments;
                for (src, dst) |x, y| {
                    if (!m.merge(y, f, x)) return a.overflow(s.call);
                }
            },
            .min_max_int => |*acc| {
                const f = &from.kind.min_max_int;
                const want = wanted(s.call.function);
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    if (!acc.seen.items[y] or std.math.order(f.value.items[x], acc.value.items[y]) == want) {
                        acc.value.items[y] = f.value.items[x];
                        acc.seen.items[y] = true;
                    }
                }
            },
            .min_max_double => |*acc| {
                const f = &from.kind.min_max_double;
                const want = wanted(s.call.function);
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    if (!acc.seen.items[y] or eval_mod.orderDouble(f.value.items[x], acc.value.items[y]) == want) {
                        acc.value.items[y] = f.value.items[x];
                        acc.seen.items[y] = true;
                    }
                }
            },
            .min_max_string => |*acc| {
                const f = &from.kind.min_max_string;
                const want = wanted(s.call.function);
                const storage = a.storage.allocator();
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    const v = f.value.items[x].slice();
                    const cur = &acc.value.items[y];
                    if (acc.seen.items[y] and std.mem.order(u8, v, cur.slice()) != want) continue;
                    try setString(storage, cur, v);
                    acc.seen.items[y] = true;
                }
            },
            .min_max_interval => |*acc| {
                const f = &from.kind.min_max_interval;
                const want = wanted(s.call.function);
                for (src, dst) |x, y| {
                    if (!f.seen.items[x]) continue;
                    if (!acc.seen.items[y] or types.interval.compare(f.value.items[x], acc.value.items[y]) == want) {
                        acc.value.items[y] = f.value.items[x];
                        acc.seen.items[y] = true;
                    }
                }
            },
            .sum_interval => |*acc| {
                const f = &from.kind.sum_interval;
                for (src, dst) |x, y| {
                    const w = f.sum.items[x];
                    acc.add(y, w.months, w.days, w.micros, f.count.items[x]);
                }
            },
            .min_max_null, .grouping => {},
            .external => |*e| {
                const f = &from.kind.external;
                try e.calls.combine(ba, a.d, try f.pointers(ba, src), try e.pointers(ba, dst));
            },
        }
    }

    /// The rows whose (group, arguments) were not seen before; with
    /// `keep_nulls` false, rows with a NULL argument are left out first.
    fn distinctRows(s: *State, gpa: std.mem.Allocator, ba: std.mem.Allocator, args: []const Vector, ids: []const u32, keep_nulls: bool) Error!Rows {
        const n: u32 = @intCast(ids.len);
        if (s.seen == null) {
            s.seen_types = try gpa.alloc(SqlType, args.len + 1);
            s.seen_types[0] = .bigint;
            for (s.seen_types[1..], s.call.args) |*t, e| t.* = e.type;
            s.seen = .init(gpa, s.seen_types);
        }
        const table = &s.seen.?;
        const columns = try ba.alloc(Vector, args.len + 1);
        columns[0] = try Vector.init(ba, .bigint, n);
        for (ids, 0..) |id, i| {
            columns[0].data.i64[i] = id;
            columns[0].setValid(@intCast(i), true);
        }
        @memcpy(columns[1..], args);
        const sel = try ba.alloc(u16, n);
        var added: u32 = 0;
        rows: for (0..n) |ii| {
            const i: u32 = @intCast(ii);
            if (!keep_nulls) {
                for (args) |*v| if (!v.isValid(i)) continue :rows;
            }
            if ((try table.findOrInsert(columns, i)).new) {
                sel[added] = @intCast(i);
                added += 1;
            }
        }
        try table.commit(columns, sel[0..added]);
        return .{ .count = added, .sel = sel[0..added] };
    }

    /// One result per group `start..start+len`.
    fn finalize(s: *State, a: *States, ba: std.mem.Allocator, start: u32, len: u32) Error!Vector {
        var out = try Vector.init(ba, s.call.type, len);
        switch (s.kind) {
            .count => |c| for (0..len) |i| {
                out.data.i64[i] = c.items[start + i];
                out.setValid(@intCast(i), true);
            },
            .sum_bigint => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                out.data.i64[i] = acc.value.items[start + i];
                out.setValid(@intCast(i), true);
            },
            .sum_decimal => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                out.data.i128[i] = acc.value.items[start + i];
                out.setValid(@intCast(i), true);
            },
            .sum_double => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                out.data.f64[i] = acc.value.items[start + i];
                out.setValid(@intCast(i), true);
            },
            .avg_decimal => |avg| {
                const scale: u8 = switch (s.call.args[0].type) {
                    .decimal => |dt| dt.scale,
                    else => 0,
                };
                const divisor = std.math.pow(f64, 10, @floatFromInt(scale));
                for (0..len) |i| {
                    const count = avg.count.items[start + i];
                    if (count == 0) continue;
                    // One division, so the result is rounded once.
                    const sum: f64 = @floatFromInt(avg.sum.items[start + i]);
                    out.data.f64[i] = sum / (@as(f64, @floatFromInt(count)) * divisor);
                    out.setValid(@intCast(i), true);
                }
            },
            .avg_double => |avg| for (0..len) |i| {
                const count = avg.count.items[start + i];
                if (count == 0) continue;
                out.data.f64[i] = avg.sum.items[start + i] / @as(f64, @floatFromInt(count));
                out.setValid(@intCast(i), true);
            },
            .concat => |cat| for (0..len) |i| {
                const acc = cat.acc;
                if (!acc.seen.items[start + i]) continue;
                try out.set(ba, @intCast(i), .{ .varchar = acc.value.items[start + i].slice() });
            },
            .ordered => |*o| {
                try o.ensureSorted(a.gpa, s.call.order_by);
                for (0..len) |i| {
                    const refs = o.rowsOf(start + @as(u32, @intCast(i)));
                    if (refs.len == 0) continue;
                    // Lives until the result is set (`array_agg`).
                    const rows: OrderedRows = .{ .o = o, .refs = refs };
                    const result: types.Value = switch (s.call.function) {
                        .string_agg => blk: {
                            const sep = o.value(refs[0], 1).varchar;
                            var text: OwnedString = .{};
                            for (refs) |r| {
                                if (!try appendString(ba, &text, sep, o.value(r, 0).varchar)) return a.tooLong(s.call);
                            }
                            break :blk .{ .varchar = text.slice() };
                        },
                        // The first in the binder's order (design D8 of list-values).
                        .min, .max => o.value(refs[0], 0),
                        .array_agg => .{ .list = rows.list() },
                        .percentile_disc => blk: {
                            const fraction = o.value(refs[0], 1).double;
                            const n: f64 = @floatFromInt(refs.len);
                            const k: usize = @intFromFloat(@max(@ceil(fraction * n), 1));
                            break :blk o.value(refs[@min(k, refs.len) - 1], 0);
                        },
                        else => blk: {
                            // Interpolated (percentile_cont, median).
                            const fraction = o.value(refs[0], 1).double;
                            const p = fraction * @as(f64, @floatFromInt(refs.len - 1));
                            const lo: usize = @intFromFloat(@floor(p));
                            const hi: usize = @intFromFloat(@ceil(p));
                            const vlo = o.value(refs[lo], 0).double;
                            const vhi = o.value(refs[hi], 0).double;
                            break :blk .{ .double = if (lo == hi) vlo else vlo + (p - @floor(p)) * (vhi - vlo) };
                        },
                    };
                    try out.set(ba, @intCast(i), result);
                }
            },
            .moments => |*m| for (0..len) |i| {
                const v = m.result(s.call.function, start + @as(u32, @intCast(i))) orelse continue;
                out.data.f64[i] = v;
                out.setValid(@intCast(i), true);
            },
            .min_max_int => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                const x = acc.value.items[start + i];
                switch (out.data) {
                    .boolean => |dst| dst[i] = @intCast(x),
                    .i8 => |dst| dst[i] = @intCast(x),
                    .i16 => |dst| dst[i] = @intCast(x),
                    .i32 => |dst| dst[i] = @intCast(x),
                    .i64 => |dst| dst[i] = @intCast(x),
                    .i128 => |dst| dst[i] = x,
                    else => return a.d.fail(.internal, "{s} of {f}", .{ s.call.function.name(), s.call.type }),
                }
                out.setValid(@intCast(i), true);
            },
            .min_max_double => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                const x = acc.value.items[start + i];
                switch (out.data) {
                    .f32 => |dst| dst[i] = @floatCast(x),
                    .f64 => |dst| dst[i] = x,
                    else => return a.d.fail(.internal, "{s} of {f}", .{ s.call.function.name(), s.call.type }),
                }
                out.setValid(@intCast(i), true);
            },
            .min_max_string => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                try out.set(ba, @intCast(i), .{ .varchar = acc.value.items[start + i].slice() });
            },
            .min_max_interval => |acc| for (0..len) |i| {
                if (!acc.seen.items[start + i]) continue;
                out.data.interval[i] = acc.value.items[start + i];
                out.setValid(@intCast(i), true);
            },
            .sum_interval => |acc| for (0..len) |i| {
                const count = acc.count.items[start + i];
                if (count == 0) continue;
                const w = acc.sum.items[start + i];
                const result = if (s.call.function == .avg)
                    types.interval.divWide(w.months, w.days, w.micros, @floatFromInt(count)) catch return a.overflow(s.call)
                else
                    types.interval.fromWide(w.months, w.days, w.micros) catch return a.overflow(s.call);
                out.data.interval[i] = result;
                out.setValid(@intCast(i), true);
            },
            .min_max_null => {},
            .grouping => return a.d.fail(.internal, "grouping() finalized as an aggregate", .{}),
            .external => |*e| return e.calls.finalize(ba, a.d, try e.range(ba, start, len)),
        }
        return out;
    }
};

/// Copies `x` into `cur`, whose buffer comes from `storage`.
fn setString(storage: std.mem.Allocator, cur: *OwnedString, x: []const u8) error{OutOfMemory}!void {
    if (x.len > cur.cap) {
        // Twice the size, so that growing strings reallocate rarely (design D4).
        const need: u32 = @intCast(x.len);
        const cap = std.math.mul(u32, need, 2) catch need;
        const buf = try storage.alloc(u8, cap);
        cur.* = .{ .ptr = buf.ptr, .len = 0, .cap = cap };
    }
    if (x.len > 0) @memcpy(cur.ptr.?[0..x.len], x);
    cur.len = @intCast(x.len);
}

fn slot(v: *const Vector, row: u32) u32 {
    return if (v.constant) 0 else row;
}

/// The rows where every argument has a value.
fn validRows(ba: std.mem.Allocator, args: []const Vector, n: u32) error{OutOfMemory}!Rows {
    const sel = try ba.alloc(u16, n);
    var m: u32 = 0;
    rows: for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        for (args) |*v| if (!v.isValid(i)) continue :rows;
        sel[m] = @intCast(i);
        m += 1;
    }
    if (m == n) return .{ .count = n };
    return .{ .count = m, .sel = sel[0..m] };
}

// Tests

const testing = std.testing;
const zero_span: bound.Span = .{ .start = 0, .end = 0 };

fn testVector(a: std.mem.Allocator, t: SqlType, values: []const types.Value) !Vector {
    var v = try Vector.init(a, t, @intCast(values.len));
    for (values, 0..) |x, i| try v.set(a, @intCast(i), x);
    return v;
}

fn resultText(a: std.mem.Allocator, v: *const Vector, i: u32, t: SqlType) ![]const u8 {
    const x = v.get(i);
    return if (x == .null) "NULL" else types.value.toText(a, x, t, .utc);
}

/// Groups 0 and 1 of one `States` get `xs` and `ys`; merged into a second
/// `States` (and into group 2 of the first), the result must be that of
/// one group fed both, and the sources must stay as they were.
fn expectCombine(f: bound.AggregateFunction, arg: SqlType, result: SqlType, xs: []const types.Value, ys: []const types.Value, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const e: bound.Expr = .{ .type = arg, .span = zero_span, .kind = .{ .column = 0 } };
    const args = [_]*const bound.Expr{&e};
    const calls = [_]bound.AggregateCall{.{ .function = f, .args = &args, .distinct = false, .type = result, .span = zero_span }};

    var parts = try States.init(testing.allocator, &calls, "", &d);
    defer parts.deinit();
    try parts.grow(a, 3);
    const xv = [_]Vector{try testVector(a, arg, xs)};
    const yv = [_]Vector{try testVector(a, arg, ys)};
    const x_ids = try a.alloc(u32, xs.len);
    @memset(x_ids, 0);
    const y_ids = try a.alloc(u32, ys.len);
    @memset(y_ids, 1);
    try parts.update(a, 0, &xv, x_ids);
    try parts.update(a, 0, &yv, y_ids);
    const before = try parts.finalize(a, 0, 0, 2);

    var merged = try States.init(testing.allocator, &calls, "", &d);
    defer merged.deinit();
    try merged.grow(a, 2);
    try merged.combine(a, 0, &parts, &.{ 0, 1 }, &.{ 0, 0 });
    // An empty group merged in changes nothing.
    try merged.combine(a, 0, &parts, &.{2}, &.{1});
    try parts.combine(a, 0, &parts, &.{ 0, 1 }, &.{ 2, 2 });

    const out = try merged.finalize(a, 0, 0, 2);
    try testing.expectEqualStrings(expected, try resultText(a, &out, 0, result));
    var empty = try States.init(testing.allocator, &calls, "", &d);
    defer empty.deinit();
    try empty.grow(a, 1);
    const nothing = try empty.finalize(a, 0, 0, 1);
    try testing.expectEqualStrings(try resultText(a, &nothing, 0, result), try resultText(a, &out, 1, result));
    const within = try parts.finalize(a, 0, 0, 3);
    try testing.expectEqualStrings(expected, try resultText(a, &within, 2, result));
    // The sources are unchanged.
    for (0..2) |i| try testing.expectEqualStrings(try resultText(a, &before, @intCast(i), result), try resultText(a, &within, @intCast(i), result));
}

test "combine: every built-in state kind" {
    const dec = types.sql_type.decimal;
    const i = struct {
        fn f(x: i64) types.Value {
            return .{ .int = x };
        }
    }.f;
    try expectCombine(.count, .bigint, .bigint, &.{ i(1), .null, i(3) }, &.{i(4)}, "3");
    try expectCombine(.sum, .integer, .bigint, &.{ i(2147483647), i(1) }, &.{ i(5), .null }, "2147483653");
    try expectCombine(.sum, .bigint, dec(38, 0), &.{i(9223372036854775807)}, &.{i(9223372036854775807)}, "18446744073709551614");
    try expectCombine(.sum, dec(5, 2), dec(38, 2), &.{.{ .decimal = 125 }}, &.{ .{ .decimal = -350 }, .null }, "-2.25");
    try expectCombine(.sum, .double, .double, &.{.{ .double = 0.5 }}, &.{.{ .double = 1.25 }}, "1.75");
    try expectCombine(.sum, .bigint, dec(38, 0), &.{.null}, &.{}, "NULL");
    try expectCombine(.avg, .bigint, .double, &.{ i(1), i(2) }, &.{i(6)}, "3.0");
    try expectCombine(.avg, dec(5, 2), .double, &.{.{ .decimal = 100 }}, &.{.{ .decimal = 200 }}, "1.5");
    try expectCombine(.avg, .double, .double, &.{.{ .double = 1 }}, &.{ .{ .double = 2 }, .null }, "1.5");
    try expectCombine(.min, .bigint, .bigint, &.{ i(5), i(3) }, &.{ i(4), i(-2) }, "-2");
    try expectCombine(.max, .boolean, .boolean, &.{.{ .boolean = false }}, &.{.{ .boolean = true }}, "true");
    try expectCombine(.max, dec(5, 2), dec(5, 2), &.{.{ .decimal = 125 }}, &.{.{ .decimal = 120 }}, "1.25");
    try expectCombine(.min, .double, .double, &.{.{ .double = std.math.nan(f64) }}, &.{.{ .double = 2.5 }}, "2.5");
    try expectCombine(.max, .double, .double, &.{.{ .double = std.math.nan(f64) }}, &.{.{ .double = 2.5 }}, "NaN");
    try expectCombine(.max, .varchar, .varchar, &.{ .{ .varchar = "a string longer than twelve" }, .{ .varchar = "b" } }, &.{.{ .varchar = "c string longer than twelve" }}, "c string longer than twelve");
    try expectCombine(.min, .varchar, .varchar, &.{.{ .varchar = "zz" }}, &.{.null}, "zz");
    try expectCombine(.min, .null, .null, &.{.null}, &.{.null}, "NULL");
    try expectCombine(.min, .tinyint, .tinyint, &.{ i(5), i(-128) }, &.{ i(127), .null }, "-128");
    try expectCombine(.max, .smallint, .smallint, &.{i(-3)}, &.{ i(32767), i(1) }, "32767");
    try expectCombine(.max, .real, .real, &.{.{ .double = @as(f32, 1.1) }}, &.{.{ .double = -0.5 }}, "1.1");
    try expectCombine(.min, .real, .real, &.{.{ .double = std.math.nan(f64) }}, &.{.{ .double = 2.5 }}, "2.5");
    try expectCombine(.max, .real, .real, &.{.{ .double = std.math.nan(f64) }}, &.{.{ .double = 2.5 }}, "NaN");
    // Moments merged by Chan's formula (design D1 of statistical-aggregates).
    const dbl = struct {
        fn f(x: f64) types.Value {
            return .{ .double = x };
        }
    }.f;
    try expectCombine(.var_pop, .double, .double, &.{ dbl(1), dbl(2) }, &.{ dbl(3), dbl(4) }, "1.25");
    try expectCombine(.var_samp, .double, .double, &.{ dbl(1), dbl(2) }, &.{ dbl(3), dbl(4), .null }, "1.6666666666666667");
    try expectCombine(.stddev_pop, .double, .double, &.{dbl(5)}, &.{}, "0.0");
    try expectCombine(.stddev_samp, .double, .double, &.{dbl(5)}, &.{.null}, "NULL");
    try expectCombine(.bool_and, .boolean, .boolean, &.{.{ .boolean = true }}, &.{.{ .boolean = false }}, "false");
    try expectCombine(.bool_or, .boolean, .boolean, &.{.{ .boolean = false }}, &.{ .{ .boolean = true }, .null }, "true");
}

test "combine: overflow is an execution error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const text = "sum(x)";
    const span: bound.Span = .{ .start = 0, .end = text.len };
    const e: bound.Expr = .{ .type = types.sql_type.decimal(38, 0), .span = span, .kind = .{ .column = 0 } };
    const args = [_]*const bound.Expr{&e};
    const calls = [_]bound.AggregateCall{.{ .function = .sum, .args = &args, .distinct = false, .type = types.sql_type.decimal(38, 0), .span = span }};
    var st = try States.init(testing.allocator, &calls, text, &d);
    defer st.deinit();
    try st.grow(a, 3);
    const big = std.math.pow(i128, 10, 38) - 1;
    const v = [_]Vector{try testVector(a, types.sql_type.decimal(38, 0), &.{ .{ .decimal = big }, .{ .decimal = 1 } })};
    try st.update(a, 0, &v, &.{ 0, 1 });
    try testing.expectError(error.Sql, st.combine(a, 0, &st, &.{ 0, 1 }, &.{ 2, 2 }));
    try testing.expectEqual(types.Category.execution, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, "overflow in sum(x)") != null);
}

test "update: a trailing FILTER vector drops rows, also with DISTINCT; combine merges what passed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const x: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 0 } };
    const c: bound.Expr = .{ .type = .boolean, .span = zero_span, .kind = .{ .column = 1 } };
    const args = [_]*const bound.Expr{&x};
    const calls = [_]bound.AggregateCall{
        .{ .function = .count, .args = &args, .distinct = false, .filter = &c, .type = .bigint, .span = zero_span },
        .{ .function = .sum, .args = &args, .distinct = true, .filter = &c, .type = types.sql_type.decimal(38, 0), .span = zero_span },
        .{ .function = .count_star, .args = &.{}, .distinct = false, .filter = &c, .type = .bigint, .span = zero_span },
    };
    var st = try States.init(testing.allocator, &calls, "", &d);
    defer st.deinit();
    try st.grow(a, 3);
    const i = struct {
        fn f(v: i64) types.Value {
            return .{ .int = v };
        }
    }.f;
    const t: types.Value = .{ .boolean = true };
    const f: types.Value = .{ .boolean = false };
    // Group 0: 1, 1 and NULL pass; 2 is false, 3 NULL. Group 1: only 6.
    const xs = try testVector(a, .bigint, &.{ i(1), i(1), i(2), .null, i(3), i(5), i(6) });
    const keep = try testVector(a, .boolean, &.{ t, t, f, t, .null, f, t });
    const ids = [_]u32{ 0, 0, 0, 0, 0, 1, 1 };
    for (0..2) |k| try st.update(a, k, &.{ xs, keep }, &ids);
    try st.update(a, 2, &.{keep}, &ids);
    // Nothing passes: the state stays empty.
    const none = try testVector(a, .boolean, &.{ f, .null });
    try st.update(a, 0, &.{ try testVector(a, .bigint, &.{ i(7), i(8) }), none }, &.{ 2, 2 });
    const counts = try st.finalize(a, 0, 0, 3);
    const sums = try st.finalize(a, 1, 0, 2);
    const stars = try st.finalize(a, 2, 0, 2);
    try testing.expectEqualStrings("2", try resultText(a, &counts, 0, .bigint));
    try testing.expectEqualStrings("1", try resultText(a, &counts, 1, .bigint));
    try testing.expectEqualStrings("0", try resultText(a, &counts, 2, .bigint));
    try testing.expectEqualStrings("1", try resultText(a, &sums, 0, calls[1].type));
    try testing.expectEqualStrings("6", try resultText(a, &sums, 1, calls[1].type));
    try testing.expectEqualStrings("3", try resultText(a, &stars, 0, .bigint));
    try testing.expectEqualStrings("1", try resultText(a, &stars, 1, .bigint));
    // States that saw only passing rows merge like any others.
    try st.combine(a, 0, &st, &.{ 0, 1 }, &.{ 2, 2 });
    const merged = try st.finalize(a, 0, 2, 1);
    try testing.expectEqualStrings("3", try resultText(a, &merged, 0, .bigint));
}

test "grouping() has no state" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const x: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 0 } };
    const args = [_]*const bound.Expr{&x};
    const calls = [_]bound.AggregateCall{.{ .function = .grouping, .args = &args, .distinct = false, .type = .integer, .span = zero_span }};
    var st = try States.init(testing.allocator, &calls, "", &d);
    defer st.deinit();
    try st.grow(a, 4);
    try testing.expect(st.states[0].kind == .grouping);
    try st.update(a, 0, &.{try testVector(a, .bigint, &.{.{ .int = 1 }})}, &.{0});
    try testing.expectError(error.Sql, st.finalize(a, 0, 0, 1));
    try testing.expectEqual(types.Category.internal, d.category);
}

test "moments: merging agrees with adding one by one, and overflow is detected" {
    var one: Moments = .{};
    defer one.deinit(testing.allocator);
    var parts: Moments = .{};
    defer parts.deinit(testing.allocator);
    try one.grow(testing.allocator, 1);
    try parts.grow(testing.allocator, 3);
    const xs = [_]f64{ 1e9 + 1, 1e9 + 2, 1e9 + 4, 1e9 + 8, 1e9 + 16 };
    for (xs, 0..) |x, k| {
        try testing.expect(one.add(0, x));
        try testing.expect(parts.add(if (k < 2) 0 else 1, x));
    }
    try testing.expect(parts.merge(2, &parts, 0));
    try testing.expect(parts.merge(2, &parts, 1));
    const expected = one.result(.var_samp, 0).?;
    try testing.expectApproxEqRel(expected, parts.result(.var_samp, 2).?, 1e-7);
    try testing.expectApproxEqRel(@as(f64, 37.2), expected, 1e-7);
    var big: Moments = .{};
    defer big.deinit(testing.allocator);
    try big.grow(testing.allocator, 1);
    try testing.expect(big.add(0, 1e300));
    try testing.expect(!big.add(0, -1e300));
}

test "appendString: separators between values, the length limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s: OwnedString = .{};
    for ([_][]const u8{ "a", "", "bcd", "a long value that makes the buffer grow twice" }) |x| try testing.expect(try appendString(a, &s, ", ", x));
    try testing.expectEqualStrings("a, , bcd, a long value that makes the buffer grow twice", s.slice());
    var big: OwnedString = .{ .ptr = s.ptr, .len = types.utf8.max_len - 1, .cap = s.cap };
    try testing.expect(!try appendString(a, &big, ",", "x"));
}

test "ordered state: rows sorted per group by key and arrival; percentiles" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const x: bound.Expr = .{ .type = .double, .span = zero_span, .kind = .{ .column = 0 } };
    const fraction: bound.Expr = .{ .type = .double, .span = zero_span, .kind = .{ .column = 1 } };
    const args = [_]*const bound.Expr{ &x, &fraction };
    const order = [_]bound.AggregateOrder{.{ .arg = 0, .descending = false, .nulls_first = false }};
    const calls = [_]bound.AggregateCall{
        .{ .function = .percentile_cont, .args = &args, .distinct = false, .type = .double, .span = zero_span, .order_by = &order, .required = 2 },
        .{ .function = .percentile_disc, .args = &args, .distinct = false, .type = .double, .span = zero_span, .order_by = &order, .required = 2 },
    };
    var st = try States.init(testing.allocator, &calls, "", &d);
    defer st.deinit();
    try st.grow(a, 2);
    const dbl = struct {
        fn f(v: f64) types.Value {
            return .{ .double = v };
        }
    }.f;
    const xs = try testVector(a, .double, &.{ dbl(4), dbl(1), .null, dbl(3), dbl(9) });
    const fs = try testVector(a, .double, &.{ dbl(0.5), dbl(0.5), dbl(0.5), dbl(0.5), dbl(0.5) });
    const ids = [_]u32{ 0, 0, 0, 0, 1 };
    for (0..2) |k| try st.update(a, @intCast(k), &.{ xs, fs }, &ids);
    // A second batch after a finalize sorts again.
    const first = try st.finalize(a, 0, 0, 2);
    try testing.expectEqualStrings("3.0", try resultText(a, &first, 0, .double));
    const more = try testVector(a, .double, &.{dbl(2)});
    const more_f = try testVector(a, .double, &.{dbl(0.5)});
    for (0..2) |k| try st.update(a, @intCast(k), &.{ more, more_f }, &.{0});
    const cont = try st.finalize(a, 0, 0, 2);
    const disc = try st.finalize(a, 1, 0, 2);
    try testing.expectEqualStrings("2.5", try resultText(a, &cont, 0, .double));
    try testing.expectEqualStrings("2.0", try resultText(a, &disc, 0, .double));
    try testing.expectEqualStrings("9.0", try resultText(a, &cont, 1, .double));
    try testing.expectError(error.Sql, st.combine(a, 0, &st, &.{0}, &.{1}));
}
