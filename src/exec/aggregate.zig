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
const spill = @import("spill.zig");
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
    /// One thread's part of a parallel aggregation (design D4 of
    /// parallel-distinct): a `DISTINCT` call only records its new (group,
    /// arguments) pairs in `seen`; its state stays empty.
    collect_distinct: bool = false,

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
    /// The rows of groups that are not in the frozen table (design D3 of
    /// aggregation-spills).
    parts: spill.Partitions = .{ .depth = 0 },
    /// Per group: where its first row was (design D6 of parallel-scans);
    /// filled only while `Aggregate.position` is set.
    first: std.ArrayList(u128) = .empty,
    /// Per aggregate call: the (group id, arguments) pairs of `DISTINCT`
    /// calls of held groups after the freeze (design D1 of
    /// distinct-aggregate-spills); empty until the first is written.
    pairs: []spill.Partitions = &.{},
};

/// No group: a row that is no member of the set, or was spilled.
const no_group = std.math.maxInt(u32);

/// How `Aggregate.addRows` treats rows: groups are added; only rows of
/// held groups stay (the others are spilled); every row is spilled.
const Mode = enum { open, frozen, spill_all };

pub const Aggregate = struct {
    /// Counts what the aggregation holds (`counter`).
    gpa: std.mem.Allocator,
    /// The allocator given to `init`.
    backing: std.mem.Allocator,
    counter: *spill.Counter,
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
    /// Per set: the types of a spilled row (design D3 of
    /// aggregation-spills): the set's keys, every argument of every call
    /// but `grouping()` with its `FILTER`, and with a mask whether the row
    /// updates aggregates.
    row_types: [][]SqlType,
    /// Per aggregate call: for `grouping()`, per argument the indexes of
    /// every key equal to it (several when select-list items repeat an
    /// expression, design D4 of grouping-keys-per-item); empty for the
    /// others.
    grouping_keys: [][][]u32,
    batch_arena: std.heap.ArenaAllocator,
    /// Null: never spills (design D2 of aggregation-spills).
    spilling: ?spill.Spilling = null,
    /// The bytes the groups and states may take; taken at the first push.
    budget: ?usize = null,
    /// The tables are full: rows of new groups are spilled.
    frozen: bool = false,
    /// Some aggregate keeps a value per row (`string_agg`, `array_agg`,
    /// ordered aggregates) and none is `DISTINCT`: once frozen, every row
    /// is spilled, and each partition's pass first takes over the groups
    /// held of that partition (design D3 of aggregation-spills).
    merge_groups: bool = false,
    /// The partitions' file, created on the first spill.
    file: ?spill.SpillFile = null,
    /// Partition passes run (tests).
    passes: usize = 0,
    /// Partitions of `DISTINCT` pairs drained, and the deepest level one
    /// was split to (tests).
    pair_parts: usize = 0,
    pair_depth: u32 = 0,
    /// The position of the current batch's first row (morsel, batch,
    /// row 0) when the aggregation is one thread's part of a parallel
    /// one: every new group records its row's position in `first`
    /// (design D6 of parallel-scans).
    position: ?u128 = null,

    /// Whether per-thread aggregations of `g` can be merged into one
    /// (design D6 of parallel-scans): no call that keeps its rows, no
    /// extension aggregate; `DISTINCT` calls only of functions whose
    /// states combine (design D4 of parallel-distinct).
    pub fn mergeable(g: *const bound.Aggregation) bool {
        if (g.mask != null) return false;
        for (g.aggregates) |*call| {
            if (call.distinct) switch (call.function) {
                .count, .sum, .avg, .min, .max, .bool_and, .bool_or, .stddev_samp, .stddev_pop, .var_samp, .var_pop => {},
                else => return false,
            };
            switch (call.function) {
                .string_agg, .percentile_cont, .percentile_disc, .median, .array_agg, .external => return false,
                .min, .max => if (call.args[0].type.physical() == .list or call.args[0].type.physical() == .@"struct") return false,
                else => {},
            }
        }
        return true;
    }

    /// The bytes the aggregation holds.
    pub fn heldBytes(a: *const Aggregate) usize {
        return a.counter.bytes;
    }

    /// Takes the budget, if the aggregation spills and has none yet.
    pub fn takeBudget(a: *Aggregate) ?usize {
        if (a.spilling) |*sp| if (a.budget == null) {
            a.budget = sp.takeBudget();
        };
        return a.budget;
    }

    /// Freezes the tables when they hold more than the budget (design D3
    /// of aggregation-spills).
    fn checkFreeze(a: *Aggregate) void {
        if (!a.frozen) if (a.budget) |budget| if (a.counter.bytes > if (a.merge_groups) budget / 2 else budget) {
            a.frozen = !a.merge_groups or for (a.sets) |*set| {
                if (set.groups.count() > 1) break true;
            } else false;
        };
    }

    /// Whether the tables are frozen.
    pub fn isFrozen(a: *const Aggregate) bool {
        return a.frozen;
    }

    /// The groups of set `s` of `from` that `first` records, with where
    /// each first appeared.
    pub fn firstSeen(from: *const Aggregate, s: usize) []const u128 {
        return from.sets[s].first.items;
    }

    /// Whether some call is `DISTINCT`.
    pub fn hasDistinct(a: *const Aggregate) bool {
        for (a.aggregation.aggregates) |call| if (call.distinct) return true;
        return false;
    }

    /// Takes over groups `ids` of set `s` of `from`, an aggregation of the
    /// same plan, in this order (design D6 of parallel-scans): a group it
    /// does not hold is added, also when frozen; the states combine, but
    /// for `DISTINCT` calls, whose pairs `feedDistinct` or `DistinctMerge`
    /// take over. Where each group went is written to `map` (by `from`'s
    /// group id), if given. Then it freezes if it holds more than its
    /// budget.
    pub fn absorb(a: *Aggregate, from: *const Aggregate, s: usize, ids: []const u32, map: ?[]u32) Error!void {
        const g = a.aggregation;
        const set = &a.sets[s];
        const src_set = &from.sets[s];
        if (set.keys.len == 0) {
            _ = a.batch_arena.reset(.retain_capacity);
            const ba = a.batch_arena.allocator();
            for (g.aggregates, 0..) |call, i| {
                if (call.function == .grouping or call.distinct) continue;
                try set.states.combine(ba, i, &src_set.states, &.{0}, &.{0});
            }
            if (map) |m| m[0] = 0;
            return;
        }
        const column_types = src_set.groups.column_types;
        var at: usize = 0;
        while (at < ids.len) {
            _ = a.batch_arena.reset(.retain_capacity);
            const ba = a.batch_arena.allocator();
            const src = ids[at..@min(ids.len, at + vector.batch_size)];
            at += src.len;
            const m: u32 = @intCast(src.len);
            const keys = try ba.alloc(Vector, column_types.len);
            for (keys, column_types, 0..) |*col, t, c| {
                col.* = try Vector.init(ba, t, m);
                for (src, 0..) |sid, j| {
                    const r = src_set.groups.row(sid);
                    try col.set(ba, @intCast(j), r.columns[c].get(r.row));
                }
            }
            const dst = try ba.alloc(u32, m);
            const sel = try ba.alloc(u16, m);
            var added: u32 = 0;
            for (dst, 0..) |*d, j| {
                const found = try set.groups.findOrInsert(keys, @intCast(j));
                d.* = found.id;
                if (found.new) {
                    sel[added] = @intCast(j);
                    added += 1;
                }
            }
            try set.groups.commit(keys, sel[0..added]);
            try set.states.grow(ba, set.groups.count());
            if (map) |mp| for (src, dst) |x, y| {
                mp[x] = y;
            };
            for (g.aggregates, 0..) |call, i| {
                if (call.function == .grouping or call.distinct) continue;
                try set.states.combine(ba, i, &src_set.states, src, dst);
            }
        }
        a.checkFreeze();
    }

    /// The number of groups of set `s`.
    pub fn groupCount(a: *const Aggregate, s: usize) u32 {
        const set = &a.sets[s];
        return if (set.keys.len == 0) 1 else set.groups.count();
    }

    /// Adds the (group, arguments) pairs `from`'s `DISTINCT` calls
    /// collected in set `s` to this aggregation's own, on this thread
    /// (design D4 of parallel-distinct): groups through `map` (from
    /// `absorb`), each pair deduplicated and counted as one thread does.
    pub fn feedDistinct(a: *Aggregate, from: *const Aggregate, s: usize, map: []const u32) Error!void {
        const set = &a.sets[s];
        for (a.aggregation.aggregates, 0..) |*call, i| {
            if (!call.distinct) continue;
            const seen = &(from.sets[s].states.states[i].seen orelse continue);
            const total = seen.count();
            var id: u32 = 0;
            while (id < total) {
                _ = a.batch_arena.reset(.retain_capacity);
                const ba = a.batch_arena.allocator();
                const m: u32 = @min(vector.batch_size, total - id);
                const width = call.args.len + @intFromBool(call.filter != null);
                const args = try ba.alloc(Vector, width);
                for (args[0..call.args.len], call.args) |*col, e| col.* = try Vector.init(ba, e.type, m);
                if (call.filter != null) args[call.args.len] = try Vector.initConstant(ba, .boolean, .{ .boolean = true }, m);
                const gids = try ba.alloc(u32, m);
                for (0..m) |j| {
                    const r = seen.row(id + @as(u32, @intCast(j)));
                    gids[j] = map[@intCast(r.columns[0].get(r.row).int)];
                    for (args[0..call.args.len], r.columns[1..]) |*col, *v| try col.set(ba, @intCast(j), v.get(r.row));
                }
                // A frozen level keeps no new pairs of its held groups.
                if (a.frozen) try a.spillPairs(set, i, ba, args, gids) else try set.states.update(ba, i, args, gids);
                id += m;
            }
        }
        a.checkFreeze();
    }

    pub fn init(gpa: std.mem.Allocator, g: *const bound.Aggregation, filter: ?*const bound.Expr, text: []const u8, d: *Diagnostic, subqueries: ?eval_mod.Subqueries) Error!Aggregate {
        const counter = try gpa.create(spill.Counter);
        counter.* = .{ .backing = gpa };
        const ca = counter.allocator();
        var a: Aggregate = .{
            .gpa = ca,
            .backing = gpa,
            .counter = counter,
            .d = d,
            .text = text,
            .subqueries = subqueries,
            .aggregation = g,
            .filter = filter,
            .key_types = &.{},
            .sets = &.{},
            .row_types = &.{},
            .grouping_keys = &.{},
            // Counted too: a batch can take megabytes (strings made per
            // row), and its capacity stays held beside the groups.
            .batch_arena = .init(ca),
        };
        errdefer a.deinit();
        a.key_types = try ca.alloc(SqlType, g.keys.len);
        for (a.key_types, g.keys) |*t, k| t.* = k.type;
        a.grouping_keys = try ca.alloc([][]u32, g.aggregates.len);
        @memset(a.grouping_keys, &.{});
        for (a.grouping_keys, g.aggregates) |*o, call| {
            if (call.function != .grouping) continue;
            o.* = try ca.alloc([]u32, call.args.len);
            @memset(o.*, &.{});
            for (o.*, call.args) |*keys, arg| {
                var n: usize = 0;
                for (g.keys) |key| n += @intFromBool(bound.sameExpr(key, arg));
                if (n == 0) return d.fail(.internal, "grouping() argument is no key: {s}", .{arg.span.text(text)});
                keys.* = try ca.alloc(u32, n);
                n = 0;
                for (g.keys, 0..) |key, i| {
                    if (!bound.sameExpr(key, arg)) continue;
                    keys.*[n] = @intCast(i);
                    n += 1;
                }
            }
        }
        var grows = false;
        var distinct = false;
        for (g.aggregates) |*call| {
            distinct = distinct or call.distinct;
            grows = grows or switch (call.function) {
                .string_agg, .percentile_cont, .percentile_disc, .median, .array_agg => true,
                // Of lists and structs: an ordered state (`State.init`).
                .min, .max => call.args[0].type.physical() == .list or call.args[0].type.physical() == .@"struct",
                else => false,
            };
        }
        a.merge_groups = grows and !distinct;
        const all_keys = try a.batch_arena.allocator().alloc(u32, g.keys.len);
        for (all_keys, 0..) |*k, i| k.* = @intCast(i);
        const set_keys: []const []const u32 = if (g.sets.len == 0) &.{all_keys} else g.sets;
        a.row_types = try ca.alloc([]SqlType, set_keys.len);
        @memset(a.row_types, &.{});
        var arg_count: usize = @intFromBool(g.mask != null);
        for (g.aggregates) |call| {
            if (call.function != .grouping) arg_count += call.args.len + @intFromBool(call.filter != null);
        }
        for (a.row_types, set_keys) |*rt, keys| {
            rt.* = try ca.alloc(SqlType, keys.len + arg_count);
            for (rt.*[0..keys.len], keys) |*t, k| t.* = a.key_types[k];
            var i = keys.len;
            for (g.aggregates) |call| {
                if (call.function == .grouping) continue;
                for (call.args) |arg| {
                    rt.*[i] = arg.type;
                    i += 1;
                }
                if (call.filter != null) {
                    rt.*[i] = .boolean;
                    i += 1;
                }
            }
            if (g.mask != null) rt.*[i] = .boolean;
        }
        a.sets = try ca.alloc(SetState, set_keys.len);
        for (a.sets, set_keys) |*set, keys| {
            const owned = try ca.dupe(u32, keys);
            errdefer ca.free(owned);
            const set_types = try ca.alloc(SqlType, keys.len);
            errdefer ca.free(set_types);
            for (set_types, keys) |*t, k| t.* = a.key_types[k];
            const states = try States.init(ca, g.aggregates, text, d);
            set.* = .{
                .keys = owned,
                .groups = .init(ca, set_types),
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
            set.parts.deinit(a.backing);
            a.freePairs(set);
            set.first.deinit(a.gpa);
        }
        a.gpa.free(a.sets);
        for (a.row_types) |rt| a.gpa.free(rt);
        a.gpa.free(a.row_types);
        for (a.grouping_keys) |args| {
            for (args) |keys| a.gpa.free(keys);
            a.gpa.free(args);
        }
        a.gpa.free(a.grouping_keys);
        a.gpa.free(a.key_types);
        a.batch_arena.deinit();
        if (a.file) |*f| f.deinit();
        a.backing.destroy(a.counter);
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
        if (a.spilling) |*sp| if (a.budget == null) {
            a.budget = sp.takeBudget();
        };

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
        for (a.sets, a.row_types) |*set, rt| {
            const set_keys = try ba.alloc(Vector, set.keys.len);
            for (set_keys, set.keys) |*v, k| v.* = keys[k];
            const members: ?[]const u16 = if (set.skip_masked) kept else null;
            try a.addRows(set, rt, ba, set_keys, n, members, kept, args, if (!a.frozen) .open else if (a.merge_groups) .spill_all else .frozen);
        }
        // In merge mode the held groups stay while partitions are drained,
        // so they get half the budget, each pass the other half.
        a.checkFreeze();
        // Hash aggregation needs all of its input.
        return .more;
    }

    /// Adds rows to `set` (design D3 of aggregation-spills): `set_keys`
    /// are dense over rows `0..n`, `members` the rows that belong to the
    /// set (null: all), `update` the rows that update aggregates (null:
    /// all), over which `args` are dense. When `frozen`, a member row of a
    /// group the table does not hold is written to the set's partitions
    /// instead; with `spill_all`, every member row is.
    fn addRows(a: *Aggregate, set: *SetState, row_types: []const SqlType, ba: std.mem.Allocator, set_keys: []const Vector, n: u32, members: ?[]const u16, update: ?[]const u16, args: []const []Vector, mode: Mode) Error!void {
        const frozen = mode != .open;
        const g = a.aggregation;
        const id_of = try ba.alloc(u32, n);
        @memset(id_of, no_group);
        const count: u32 = if (members) |m| @intCast(m.len) else n;
        const spilled = try ba.alloc(u16, if (frozen) count else 0);
        const hashes = try ba.alloc(u64, spilled.len);
        var spill_count: usize = 0;
        if (set.keys.len == 0) {
            for (0..count) |ii| id_of[if (members) |m| m[ii] else ii] = 0;
        } else if (frozen) {
            for (0..count) |ii| {
                const r: u32 = if (members) |m| m[ii] else @intCast(ii);
                if (mode == .frozen) if (set.groups.find(set_keys, r)) |id| {
                    id_of[r] = id;
                    continue;
                };
                spilled[spill_count] = @intCast(r);
                hashes[spill_count] = hash.hashRow(set_keys, r);
                spill_count += 1;
            }
        } else {
            const sel = try ba.alloc(u16, count);
            var added: u32 = 0;
            for (0..count) |ii| {
                const r: u32 = if (members) |m| m[ii] else @intCast(ii);
                const found = try set.groups.findOrInsert(set_keys, r);
                id_of[r] = found.id;
                if (found.new) {
                    sel[added] = @intCast(r);
                    added += 1;
                }
            }
            try set.groups.commit(set_keys, sel[0..added]);
            try set.states.grow(ba, set.groups.count());
            if (a.position) |base| for (sel[0..added]) |r| try set.first.append(a.gpa, base | r);
        }
        const update_count: u32 = if (update) |u| @intCast(u.len) else n;
        if (update_count > 0) {
            const ids = try ba.alloc(u32, update_count);
            const keep = try ba.alloc(u16, update_count);
            var kept: u32 = 0;
            for (ids, 0..) |*id, j| {
                id.* = id_of[if (update) |u| u[j] else j];
                if (id.* == no_group) continue;
                keep[kept] = @intCast(j);
                kept += 1;
            }
            // Spilled rows update nothing here.
            var update_ids: []const u32 = ids;
            if (kept < update_count) {
                const compact = try ba.alloc(u32, kept);
                for (compact, keep[0..kept]) |*o, j| o.* = ids[j];
                update_ids = compact;
            }
            if (kept > 0) for (args, 0..) |call_args, i| {
                if (g.aggregates[i].function == .grouping) continue;
                // Frozen: a `DISTINCT` call's pairs of held groups are
                // spilled (design D1 of distinct-aggregate-spills).
                const pairs = mode == .frozen and g.aggregates[i].distinct;
                var picked = call_args;
                if (kept < update_count) {
                    const dense = try ba.alloc(Vector, call_args.len);
                    for (dense, call_args) |*p, *v| p.* = try eval_mod.gather(ba, v, .{ .count = kept, .sel = keep[0..kept] });
                    picked = dense;
                }
                if (pairs) try a.spillPairs(set, i, ba, picked, update_ids) else try set.states.update(ba, i, picked, update_ids);
            };
        }
        if (spill_count == 0) return;
        // The spilled rows' columns, all over rows 0..n.
        const columns = try ba.alloc(Vector, row_types.len);
        @memcpy(columns[0..set_keys.len], set_keys);
        var c = set_keys.len;
        for (g.aggregates, args) |call, call_args| {
            if (call.function == .grouping) continue;
            const width = call.args.len + @intFromBool(call.filter != null);
            for (0..width) |t| {
                if (update == null and call_args.len > 0) {
                    columns[c] = call_args[t];
                } else {
                    columns[c] = try Vector.init(ba, row_types[c], n);
                    if (call_args.len > 0) for (update.?, 0..) |r, j| try columns[c].set(ba, r, call_args[t].get(@intCast(j)));
                }
                c += 1;
            }
        }
        if (g.mask != null) {
            columns[c] = try Vector.init(ba, .boolean, n);
            for (0..n) |r| try columns[c].set(ba, @intCast(r), .{ .boolean = update == null });
            if (update) |u| for (u) |r| try columns[c].set(ba, r, .{ .boolean = true });
        }
        if (a.file == null) a.file = .init(a.backing, a.spilling.?);
        try set.parts.add(&a.file.?, ba, columns, spilled[0..spill_count], hashes[0..spill_count]);
    }

    /// Pushes one row per group into `downstream` (design D3), set by set
    /// (design D4 of grouping-extensions): the keys outside a set are
    /// NULL, `grouping()` a constant per set. After spills, the groups of
    /// each partition follow (design D3 of aggregation-spills). Stops
    /// early when `downstream` answers `stop`.
    pub fn finish(a: *Aggregate, downstream: Sink) Error!void {
        if (a.frozen and a.merge_groups) {
            // Each partition's pass takes the groups held of it over.
            for (a.sets, a.row_types) |*set, rt| {
                if (set.keys.len == 0) {
                    if (try a.emit(set, downstream)) return;
                    continue;
                }
                for (&set.parts.lists, 0..) |*list, p| {
                    if (try a.drain(set, rt, list.items, 1, set, p, downstream)) return;
                    list.clearAndFree(a.backing);
                }
                try a.resetSet(set);
            }
            return;
        }
        for (a.sets) |*set| {
            try a.drainPairs(set);
            if (try a.emit(set, downstream)) return;
        }
        if (!a.frozen) return;
        // The groups of memory are passed on: free them for the partitions.
        for (a.sets) |*set| try a.resetSet(set);
        for (a.sets, a.row_types) |*set, rt| {
            for (&set.parts.lists) |*list| {
                if (list.items.len == 0) continue;
                if (try a.drain(set, rt, list.items, 1, null, 0, downstream)) return;
                list.clearAndFree(a.backing);
            }
        }
    }

    /// Empties a set's groups and states.
    fn resetSet(a: *Aggregate, set: *SetState) Error!void {
        const gpa = set.states.gpa;
        set.states.deinit();
        set.states = try States.init(gpa, a.aggregation.aggregates, a.text, a.d);
        const column_types = set.groups.column_types;
        set.groups.deinit();
        set.groups = .init(gpa, column_types);
    }

    /// Aggregates the spilled rows `chunks` of `template`'s set in a pass
    /// of their own at level `depth`, after taking over the groups of
    /// `prior` in partition `part` (merge mode), pushes its groups, then
    /// the partitions it spilled in turn. True when `downstream` said
    /// `stop`.
    fn drain(a: *Aggregate, template: *const SetState, row_types: []const SqlType, chunks: []const spill.Chunk, depth: u32, prior: ?*const SetState, part: usize, downstream: Sink) Error!bool {
        const g = a.aggregation;
        a.passes += 1;
        // The pass's groups and states, counted on their own. In merge
        // mode the groups held above stay: the pass gets what the budget
        // leaves beside everything the aggregation holds, at least an
        // eighth of it.
        var counter: spill.Counter = .{ .backing = a.gpa };
        const pa = counter.allocator();
        const budget = if (a.budget) |b| (if (a.merge_groups) @max(b -| a.counter.bytes, b / 8) else b) else null;
        var pass: SetState = .{
            .keys = template.keys,
            .groups = .init(pa, template.groups.column_types),
            .states = try States.init(pa, g.aggregates, a.text, a.d),
            .skip_masked = false,
            .parts = .{ .depth = depth },
        };
        defer {
            a.freePairs(&pass);
            pass.states.deinit();
            pass.groups.deinit();
            pass.parts.deinit(a.backing);
        }
        if (prior) |from| try a.takeOver(&pass, from, depth - 1, part);
        var frozen = false;
        const k = template.keys.len;
        for (chunks) |chunk| {
            _ = a.batch_arena.reset(.retain_capacity);
            const ba = a.batch_arena.allocator();
            const batch = try a.file.?.read(ba, chunk, row_types);
            const n = batch.len;
            // Rows that update aggregates: all, or those flagged.
            var update: ?[]u16 = null;
            if (g.mask != null) {
                const flags = &batch.columns[batch.columns.len - 1];
                const sel = try ba.alloc(u16, n);
                var m: u32 = 0;
                for (0..n) |r| {
                    const v = flags.get(@intCast(r));
                    if (v != .boolean or !v.boolean) continue;
                    sel[m] = @intCast(r);
                    m += 1;
                }
                if (m < n) update = sel[0..m];
            }
            const args = try ba.alloc([]Vector, g.aggregates.len);
            var c = k;
            for (args, g.aggregates) |*out, call| {
                if (call.function == .grouping) {
                    out.* = &.{};
                    continue;
                }
                const width = call.args.len + @intFromBool(call.filter != null);
                out.* = batch.columns[c .. c + width];
                c += width;
                if (update) |u| {
                    const picked = try ba.alloc(Vector, width);
                    for (picked, out.*) |*p, *v| p.* = try eval_mod.gather(ba, v, .{ .count = @intCast(u.len), .sel = u });
                    out.* = picked;
                }
            }
            try a.addRows(&pass, row_types, ba, batch.columns[0..k], n, null, update, args, if (!frozen) .open else if (a.merge_groups) .spill_all else .frozen);
            // A single group cannot be split by spilling (merge mode).
            if (!frozen and depth < spill.levels and (!a.merge_groups or pass.groups.count() > 1)) if (budget) |b| if (counter.bytes > b) {
                frozen = true;
            };
        }
        if (frozen and a.merge_groups) {
            // Every partition's pass takes this pass's groups of it over.
            for (&pass.parts.lists, 0..) |*list, q| {
                if (try a.drain(template, row_types, list.items, depth + 1, &pass, q, downstream)) return true;
                list.clearAndFree(a.backing);
            }
            return false;
        }
        try a.drainPairs(&pass);
        if (try a.emit(&pass, downstream)) return true;
        try a.resetSet(&pass);
        for (&pass.parts.lists) |*list| {
            if (list.items.len == 0) continue;
            if (try a.drain(template, row_types, list.items, depth + 1, null, 0, downstream)) return true;
            list.clearAndFree(a.backing);
        }
        return false;
    }

    /// Writes the new (group, arguments) pairs of `DISTINCT` call `i` of
    /// held groups to `set.pairs[i]` (design D1 of
    /// distinct-aggregate-spills): `args` (with the `FILTER` vector last)
    /// are dense over the rows, `ids` their groups. Rows the call would
    /// drop and pairs its `seen` table holds are not written.
    fn spillPairs(a: *Aggregate, set: *SetState, i: usize, ba: std.mem.Allocator, args: []const Vector, ids: []const u32) Error!void {
        const call = &a.aggregation.aggregates[i];
        const state = &set.states.states[i];
        const n: u32 = @intCast(ids.len);
        const width = call.args.len;
        const keep_nulls = receivesNulls(call);
        _ = try state.pairTypes(set.states.gpa);
        const columns = try ba.alloc(Vector, width + 1);
        columns[0] = try Vector.init(ba, .bigint, n);
        for (ids, 0..) |id, r| {
            columns[0].data.i64[r] = id;
            columns[0].setValid(@intCast(r), true);
        }
        @memcpy(columns[1..], args[0..width]);
        const rows = try ba.alloc(u16, n);
        const hashes = try ba.alloc(u64, n);
        var m: usize = 0;
        rows: for (0..n) |rr| {
            const r: u32 = @intCast(rr);
            if (call.filter != null) {
                const v = args[width].get(r);
                if (v != .boolean or !v.boolean) continue;
            }
            if (!keep_nulls) for (args[0..width]) |*v| if (!v.isValid(r)) continue :rows;
            if (state.seen) |*t| if (t.find(columns, r) != null) continue;
            rows[m] = @intCast(r);
            hashes[m] = hash.hashRow(columns, r);
            m += 1;
        }
        if (m == 0) return;
        if (set.pairs.len == 0) {
            set.pairs = try a.backing.alloc(spill.Partitions, a.aggregation.aggregates.len);
            @memset(set.pairs, .{ .depth = 0 });
        }
        if (a.file == null) a.file = .init(a.backing, a.spilling.?);
        try set.pairs[i].add(&a.file.?, ba, columns, rows[0..m], hashes[0..m]);
    }

    /// Frees a set's pair partitions.
    fn freePairs(a: *Aggregate, set: *SetState) void {
        for (set.pairs) |*p| p.deinit(a.backing);
        a.backing.free(set.pairs);
        set.pairs = &.{};
    }

    /// Adds the spilled pairs of `set` to its states, call by call and
    /// partition by partition (design D2 of distinct-aggregate-spills);
    /// the `seen` tables are freed first.
    fn drainPairs(a: *Aggregate, set: *SetState) Error!void {
        if (set.pairs.len == 0) return;
        for (set.pairs, set.states.states, 0..) |*parts, *state, i| {
            if (!a.aggregation.aggregates[i].distinct) continue;
            if (state.seen) |*t| t.deinit();
            state.seen = null;
            for (&parts.lists) |*list| {
                if (list.items.len == 0) continue;
                try a.drainPairPart(set, i, list.items, 1);
                list.clearAndFree(a.backing);
            }
        }
        a.freePairs(set);
    }

    /// Counts the pairs `chunks` of call `i` of `set` once each, in a
    /// table of their own; beyond the budget, pairs the table does not
    /// hold go to partitions at level `depth`, drained after it is freed.
    fn drainPairPart(a: *Aggregate, set: *SetState, i: usize, chunks: []const spill.Chunk, depth: u32) Error!void {
        const call = &a.aggregation.aggregates[i];
        const state = &set.states.states[i];
        const pair_types = state.seen_types;
        a.pair_parts += 1;
        a.pair_depth = @max(a.pair_depth, depth);
        // What the budget leaves beside the groups held, at least an
        // eighth of it (as merge mode's passes).
        const budget = if (a.budget) |b| @max(b -| a.counter.bytes, b / 8) else null;
        var counter: spill.Counter = .{ .backing = a.gpa };
        state.seen = .init(counter.allocator(), pair_types);
        defer if (state.seen) |*t| {
            t.deinit();
            state.seen = null;
        };
        var deeper: spill.Partitions = .{ .depth = depth };
        defer deeper.deinit(a.backing);
        var frozen = false;
        for (chunks) |chunk| {
            _ = a.batch_arena.reset(.retain_capacity);
            const ba = a.batch_arena.allocator();
            const batch = try a.file.?.read(ba, chunk, pair_types);
            const n: u32 = @intCast(batch.len);
            if (frozen) {
                const table = &state.seen.?;
                const rows = try ba.alloc(u16, n);
                const hashes = try ba.alloc(u64, n);
                var m: usize = 0;
                for (0..n) |rr| {
                    const r: u32 = @intCast(rr);
                    if (table.find(batch.columns, r) != null) continue;
                    rows[m] = @intCast(r);
                    hashes[m] = hash.hashRow(batch.columns, r);
                    m += 1;
                }
                try deeper.add(&a.file.?, ba, batch.columns, rows[0..m], hashes[0..m]);
                continue;
            }
            const ids = try ba.alloc(u32, n);
            for (ids, 0..) |*id, r| id.* = @intCast(batch.columns[0].get(@intCast(r)).int);
            const args = try ba.alloc(Vector, call.args.len + @intFromBool(call.filter != null));
            @memcpy(args[0..call.args.len], batch.columns[1..]);
            if (call.filter != null) args[call.args.len] = try Vector.initConstant(ba, .boolean, .{ .boolean = true }, n);
            try set.states.update(ba, i, args, ids);
            if (depth < spill.levels) if (budget) |b| if (counter.bytes > b) {
                frozen = true;
            };
        }
        if (state.seen) |*t| t.deinit();
        state.seen = null;
        if (!frozen) return;
        for (&deeper.lists) |*list| {
            if (list.items.len == 0) continue;
            try a.drainPairPart(set, i, list.items, depth + 1);
            list.clearAndFree(a.backing);
        }
    }

    /// Adds the groups of `from` in partition `part` at level `depth` to
    /// `pass`, with their states (`States.combine`).
    fn takeOver(a: *Aggregate, pass: *SetState, from: *const SetState, depth: u32, part: usize) Error!void {
        const g = a.aggregation;
        const column_types = from.groups.column_types;
        const total = from.groups.count();
        var id: u32 = 0;
        while (id < total) {
            _ = a.batch_arena.reset(.retain_capacity);
            const ba = a.batch_arena.allocator();
            // Up to a batch of the partition's groups, their keys copied.
            const src = try ba.alloc(u32, vector.batch_size);
            var m: u32 = 0;
            while (id < total and m < vector.batch_size) : (id += 1) {
                if (spill.partitionOf(from.groups.hashes.items[id], depth) != part) continue;
                src[m] = id;
                m += 1;
            }
            if (m == 0) continue;
            const keys = try ba.alloc(Vector, column_types.len);
            for (keys, column_types, 0..) |*col, t, c| {
                col.* = try Vector.init(ba, t, m);
                for (src[0..m], 0..) |sid, j| {
                    const r = from.groups.row(sid);
                    try col.set(ba, @intCast(j), r.columns[c].get(r.row));
                }
            }
            const dst = try ba.alloc(u32, m);
            const sel = try ba.alloc(u16, m);
            var added: u32 = 0;
            for (dst, 0..) |*d, j| {
                const found = try pass.groups.findOrInsert(keys, @intCast(j));
                d.* = found.id;
                if (found.new) {
                    sel[added] = @intCast(j);
                    added += 1;
                }
            }
            try pass.groups.commit(keys, sel[0..added]);
            try pass.states.grow(ba, pass.groups.count());
            for (g.aggregates, 0..) |call, i| {
                if (call.function == .grouping) continue;
                try pass.states.combine(ba, i, &from.states, src[0..m], dst);
            }
        }
    }

    /// Pushes one row per group of `set`; true when `downstream` said
    /// `stop`.
    fn emit(a: *Aggregate, set: *SetState, downstream: Sink) Error!bool {
        const g = a.aggregation;
        const k = g.keys.len;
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
            if (try downstream.send(&batch) == .stop) return true;
            start += len;
        }
        return false;
    }
};

/// The partitions of a `DistinctMerge`.
pub const distinct_parts = 64;

/// Merges the (group, arguments) pairs that the partial aggregations of
/// several threads collected for their `DISTINCT` calls into a level's
/// states (design D4 of parallel-distinct), in three phases: `bucket`
/// (per call and partial: each pair's partition by the hash of its level
/// group and arguments), `mergePart` (per call and partition: the pairs
/// of every partial deduplicated, each new one updating a state of the
/// call without `DISTINCT`, per group of the partition), then `finish`
/// (each partition's states combined into the level's). The first two
/// may run on several threads, one task each; `finish` runs on one.
pub const DistinctMerge = struct {
    gpa: std.mem.Allocator,
    level: *Aggregate,
    s: usize,
    partials: []const *const Aggregate,
    /// Per partial: its groups' level ids.
    maps: []const []const u32,
    /// The `DISTINCT` calls' indexes.
    calls: []const usize,
    /// Per call: the call without `DISTINCT` and `FILTER`.
    plain: []bound.AggregateCall,
    /// Per call and partial: its pairs ordered by partition.
    buckets: []Bucket,
    /// Per call and partition.
    parts: []Part,
    arena: std.heap.ArenaAllocator,

    const Bucket = struct {
        order: []u32 = &.{},
        /// Per pair (by `order`): its level group.
        groups: []u32 = &.{},
        starts: [distinct_parts + 1]u32 = @splat(0),
    };

    const Part = struct {
        table: ?hash.GroupTable = null,
        table_types: []SqlType = &.{},
        states: ?States = null,
        /// Per group of the partition: its level id.
        level_ids: std.ArrayList(u32) = .empty,
        diag_arena: ?std.heap.ArenaAllocator = null,
        d: Diagnostic = .{ .arena = undefined },
        failed: bool = false,
    };

    /// Merges counted (tests).
    pub var test_merges: std.atomic.Value(usize) = .init(0);

    /// `maps` must outlive the merge; `gpa` must be safe for threads.
    pub fn init(gpa: std.mem.Allocator, level: *Aggregate, s: usize, partials: []const *const Aggregate, maps: []const []const u32) Error!DistinctMerge {
        var m: DistinctMerge = .{
            .gpa = gpa,
            .level = level,
            .s = s,
            .partials = partials,
            .maps = maps,
            .calls = &.{},
            .plain = &.{},
            .buckets = &.{},
            .parts = &.{},
            .arena = .init(gpa),
        };
        errdefer m.arena.deinit();
        const a = m.arena.allocator();
        var calls: std.ArrayList(usize) = .empty;
        for (level.aggregation.aggregates, 0..) |call, i| if (call.distinct) try calls.append(a, i);
        m.calls = calls.items;
        m.plain = try a.alloc(bound.AggregateCall, m.calls.len);
        for (m.plain, m.calls) |*p, i| {
            p.* = level.aggregation.aggregates[i];
            p.distinct = false;
            p.filter = null;
        }
        m.buckets = try a.alloc(Bucket, m.calls.len * partials.len);
        @memset(m.buckets, .{});
        m.parts = try a.alloc(Part, m.calls.len * distinct_parts);
        @memset(m.parts, .{});
        return m;
    }

    pub fn deinit(m: *DistinctMerge) void {
        for (m.buckets) |b| {
            m.gpa.free(b.order);
            m.gpa.free(b.groups);
        }
        for (m.parts) |*p| m.freePart(p);
        m.arena.deinit();
    }

    fn freePart(m: *DistinctMerge, p: *Part) void {
        if (p.table) |*t| t.deinit();
        p.table = null;
        m.gpa.free(p.table_types);
        p.table_types = &.{};
        if (p.states) |*st| st.deinit();
        p.states = null;
        p.level_ids.deinit(m.gpa);
        p.level_ids = .empty;
        if (p.diag_arena) |*da| da.deinit();
        p.diag_arena = null;
    }

    /// Tasks of `bucket`: one per call and partial.
    pub fn bucketTasks(m: *const DistinctMerge) usize {
        return m.buckets.len;
    }

    /// Tasks of `mergePart`: one per call and partition.
    pub fn partTasks(m: *const DistinctMerge) usize {
        return m.parts.len;
    }

    fn seenOf(m: *const DistinctMerge, c: usize, pi: usize) ?*const hash.GroupTable {
        const st = &m.partials[pi].sets[m.s].states.states[m.calls[c]];
        return if (st.seen) |*t| t else null;
    }

    /// Orders the pairs of call `task / partials` of partial `task %
    /// partials` by partition.
    pub fn bucket(m: *DistinctMerge, task: usize) error{OutOfMemory}!void {
        const c = task / m.partials.len;
        const pi = task % m.partials.len;
        const seen = m.seenOf(c, pi) orelse return;
        const b = &m.buckets[task];
        const n = seen.count();
        const part_of = try m.gpa.alloc(u8, n);
        defer m.gpa.free(part_of);
        const group_of = try m.gpa.alloc(u32, n);
        defer m.gpa.free(group_of);
        var counts: [distinct_parts]u32 = @splat(0);
        for (0..n) |k| {
            const r = seen.row(@intCast(k));
            const g = m.maps[pi][@intCast(r.columns[0].get(r.row).int)];
            const h = std.hash.Wyhash.hash(hash.hashRow(r.columns[1..], r.row), std.mem.asBytes(&g));
            const p: u8 = @intCast(h >> 58);
            part_of[k] = p;
            group_of[k] = g;
            counts[p] += 1;
        }
        b.order = try m.gpa.alloc(u32, n);
        b.groups = try m.gpa.alloc(u32, n);
        var at: u32 = 0;
        for (counts, 0..) |cnt, p| {
            b.starts[p] = at;
            at += cnt;
        }
        b.starts[distinct_parts] = at;
        var fill = b.starts;
        for (0..n) |k| {
            const p = part_of[k];
            b.order[fill[p]] = @intCast(k);
            b.groups[fill[p]] = group_of[k];
            fill[p] += 1;
        }
    }

    /// Deduplicates the pairs of call `task / distinct_parts` in partition
    /// `task % distinct_parts` and aggregates the new ones. A failure (an
    /// overflow) is kept in the partition's diagnostic for `failure`.
    pub fn mergePart(m: *DistinctMerge, task: usize) error{OutOfMemory}!void {
        m.mergeInto(task) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Sql => m.parts[task].failed = true,
        };
    }

    fn mergeInto(m: *DistinctMerge, task: usize) Error!void {
        const c = task / distinct_parts;
        const p = task % distinct_parts;
        const part = &m.parts[task];
        const call = &m.plain[c];
        const level = m.level;
        part.diag_arena = .init(m.gpa);
        part.d = .{ .arena = part.diag_arena.?.allocator() };
        part.table_types = try m.gpa.alloc(SqlType, call.args.len + 1);
        part.table_types[0] = .bigint;
        for (part.table_types[1..], call.args) |*t, e| t.* = e.type;
        part.table = .init(m.gpa, part.table_types);
        part.states = States.init(m.gpa, m.plain[c .. c + 1], level.text, &part.d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Sql => {
                part.failed = true;
                return;
            },
        };
        const table = &part.table.?;
        const states = &part.states.?;
        // Level group id → the partition's group.
        var local: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer local.deinit(m.gpa);
        var batch_arena = std.heap.ArenaAllocator.init(m.gpa);
        defer batch_arena.deinit();
        for (0..m.partials.len) |pi| {
            const seen = m.seenOf(c, pi) orelse continue;
            const b = &m.buckets[c * m.partials.len + pi];
            var at = b.starts[p];
            const end = b.starts[p + 1];
            while (at < end) {
                _ = batch_arena.reset(.retain_capacity);
                const ba = batch_arena.allocator();
                const len: u32 = @min(vector.batch_size, end - at);
                const columns = try ba.alloc(Vector, part.table_types.len);
                for (columns, part.table_types) |*col, t| col.* = try Vector.init(ba, t, len);
                for (0..len) |j| {
                    const r = seen.row(b.order[at + j]);
                    try columns[0].set(ba, @intCast(j), .{ .int = b.groups[at + j] });
                    for (columns[1..], r.columns[1..]) |*col, *v| try col.set(ba, @intCast(j), v.get(r.row));
                }
                at += len;
                const sel = try ba.alloc(u16, len);
                var added: u32 = 0;
                for (0..len) |j| {
                    if ((try table.findOrInsert(columns, @intCast(j))).new) {
                        sel[added] = @intCast(j);
                        added += 1;
                    }
                }
                try table.commit(columns, sel[0..added]);
                if (added == 0 or part.failed) continue;
                const ids = try ba.alloc(u32, added);
                for (ids, sel[0..added]) |*id, j| {
                    const g = b.groups[at - len + j];
                    const entry = try local.getOrPut(m.gpa, g);
                    if (!entry.found_existing) {
                        entry.value_ptr.* = @intCast(part.level_ids.items.len);
                        try part.level_ids.append(m.gpa, g);
                    }
                    id.* = entry.value_ptr.*;
                }
                states.grow(ba, @intCast(part.level_ids.items.len)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Sql => {
                        part.failed = true;
                        continue;
                    },
                };
                const args = try ba.alloc(Vector, call.args.len);
                for (args, columns[1..]) |*dst, *src| dst.* = try eval_mod.gather(ba, src, .{ .count = added, .sel = sel[0..added] });
                states.update(ba, 0, args, ids) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Sql => part.failed = true,
                };
            }
        }
        // The pairs are no longer needed.
        table.deinit();
        part.table = null;
    }

    /// The diagnostic of the lowest failing partition, if any.
    pub fn failure(m: *const DistinctMerge) ?*const Diagnostic {
        for (m.parts) |*p| if (p.failed) return &p.d;
        return null;
    }

    /// Combines every partition's states into the level's.
    pub fn finish(m: *DistinctMerge) Error!void {
        _ = test_merges.fetchAdd(1, .monotonic);
        const set = &m.level.sets[m.s];
        var arena = std.heap.ArenaAllocator.init(m.gpa);
        defer arena.deinit();
        for (m.parts, 0..) |*part, task| {
            const states = &(part.states orelse continue);
            const n: u32 = @intCast(part.level_ids.items.len);
            if (n > 0) {
                _ = arena.reset(.retain_capacity);
                const ba = arena.allocator();
                const src = try ba.alloc(u32, n);
                for (src, 0..) |*x, k| x.* = @intCast(k);
                const i = m.calls[task / distinct_parts];
                try set.states.states[i].combine(&set.states, ba, &states.states[0], src, part.level_ids.items);
            }
            m.freePart(part);
        }
    }
};

/// Whether `call` gets rows with a NULL argument.
fn receivesNulls(call: *const bound.AggregateCall) bool {
    return switch (call.function) {
        .external => |f| f.kind.aggregate.flags & abi.aggregate_receive_nulls != 0,
        // `array_agg` keeps NULLs (design D8 of list-values).
        .array_agg => true,
        else => false,
    };
}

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

    /// Copies the rows of groups `src` of `from` to groups `dst`, in
    /// their order in `from` (design D3 of aggregation-spills: the groups
    /// held when an aggregation spilled join their spilled rows).
    fn combine(s: *Ordered, gpa: std.mem.Allocator, storage: std.mem.Allocator, call: *const bound.AggregateCall, from: *const Ordered, src: []const u32, dst: []const u32) Error!void {
        if (src.len == 0) return;
        const target = try gpa.alloc(u32, from.groups);
        defer gpa.free(target);
        @memset(target, no_group);
        for (src, dst) |x, y| target[x] = y;
        var n: u32 = 0;
        for (from.refs.items) |r| n += @intFromBool(target[r.group] != no_group);
        if (n == 0) return;
        const columns = try storage.alloc(Vector, call.args.len);
        for (columns, call.args) |*col, e| col.* = try Vector.init(storage, e.type, n);
        const chunk: u32 = @intCast(s.chunks.items.len);
        try s.chunks.append(gpa, columns);
        try s.refs.ensureUnusedCapacity(gpa, n);
        var i: u32 = 0;
        for (from.refs.items) |r| {
            const g = target[r.group];
            if (g == no_group) continue;
            for (columns, from.chunks.items[r.chunk]) |*col, *v| try col.set(storage, i, v.get(r.row));
            s.refs.appendAssumeCapacity(.{ .group = g, .chunk = chunk, .row = i });
            i += 1;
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
        const receive_nulls = receivesNulls(s.call);
        // Rows with a NULL argument are skipped (unless the function asks
        // for them); with DISTINCT, also rows seen before in their group.
        var rows: Rows = .{ .count = n };
        if (s.call.distinct) {
            rows = try s.distinctRows(a.gpa, ba, args, ids, receive_nulls);
            if (a.collect_distinct) return;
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
            .ordered => |*o| try o.combine(a.gpa, a.storage.allocator(), s.call, &from.kind.ordered, src, dst),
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

    /// The types of a `DISTINCT` call's (group id, arguments) pairs,
    /// made on first use.
    fn pairTypes(s: *State, gpa: std.mem.Allocator) error{OutOfMemory}![]SqlType {
        if (s.seen_types.len == 0) {
            s.seen_types = try gpa.alloc(SqlType, s.call.args.len + 1);
            s.seen_types[0] = .bigint;
            for (s.seen_types[1..], s.call.args) |*t, e| t.* = e.type;
        }
        return s.seen_types;
    }

    /// The rows whose (group, arguments) were not seen before; with
    /// `keep_nulls` false, rows with a NULL argument are left out first.
    fn distinctRows(s: *State, gpa: std.mem.Allocator, ba: std.mem.Allocator, args: []const Vector, ids: []const u32, keep_nulls: bool) Error!Rows {
        const n: u32 = @intCast(ids.len);
        if (s.seen == null) s.seen = .init(gpa, try s.pairTypes(gpa));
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
    // Merged (design D3 of aggregation-spills): group 1 gets group 0's
    // rows too, which stay where they were.
    try st.combine(a, 0, &st, &.{0}, &.{1});
    const merged = try st.finalize(a, 0, 0, 2);
    try testing.expectEqualStrings("2.5", try resultText(a, &merged, 0, .double));
    try testing.expectEqualStrings("3.0", try resultText(a, &merged, 1, .double));
}

// Tests of spilling (design D9 of aggregation-spills)

/// A gauge that never limits: the tests force the budget.
const OpenGauge = struct {
    fn available(_: *anyopaque) usize {
        return std.math.maxInt(usize);
    }
    fn refused(_: *anyopaque) bool {
        return false;
    }
};

/// Collects every row as text, sorted when asked.
const TextRows = struct {
    a: std.mem.Allocator,
    types: []const SqlType,
    rows: std.ArrayList([]const u8) = .empty,

    fn sink(c: *TextRows) Sink {
        return .{ .ctx = c, .push = pushRows };
    }

    fn pushRows(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *TextRows = @ptrCast(@alignCast(ctx));
        for (0..batch.len) |i| {
            var line: std.ArrayList(u8) = .empty;
            for (batch.columns, c.types) |*col, t| {
                const text = resultText(c.a, col, @intCast(i), t) catch return error.OutOfMemory;
                try line.appendSlice(c.a, text);
                try line.append(c.a, '|');
            }
            try c.rows.append(c.a, line.items);
        }
        return .more;
    }

    fn sorted(c: *TextRows) []const []const u8 {
        std.mem.sort([]const u8, c.rows.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        return c.rows.items;
    }
};

/// Runs `g` over `batches` batches of generated rows (key, second key,
/// value, its text, a filter flag, a mask), spilling with `budget` or not
/// at all; returns the rows sorted.
fn runSpillTest(a: std.mem.Allocator, g: *const bound.Aggregation, out_types: []const SqlType, batches: usize, budget: ?usize, dir: []const u8, passes: *usize) ![]const []const u8 {
    return runSpillTestPairs(a, g, out_types, batches, budget, dir, passes, null);
}

/// `runSpillTest`, also giving the pair partitions drained and the
/// deepest level of them (design D2 of distinct-aggregate-spills).
fn runSpillTestPairs(a: std.mem.Allocator, g: *const bound.Aggregation, out_types: []const SqlType, batches: usize, budget: ?usize, dir: []const u8, passes: *usize, pairs: ?*[2]usize) ![]const []const u8 {
    var d: Diagnostic = .{ .arena = a };
    var ag = try Aggregate.init(testing.allocator, g, null, "", &d, null);
    defer ag.deinit();
    var dummy: u8 = 0;
    if (budget) |b| ag.spilling = .{
        .io = testing.io,
        .spill = .{ .dir = dir, .gauge = .{ .ctx = &dummy, .available = OpenGauge.available, .refused = OpenGauge.refused } },
        .d = &d,
        .budget = b,
    };
    const n: u32 = 500;
    for (0..batches) |b| {
        var cols: [6]Vector = undefined;
        cols[0] = try Vector.init(a, .bigint, n);
        cols[1] = try Vector.init(a, .bigint, n);
        cols[2] = try Vector.init(a, .bigint, n);
        cols[3] = try Vector.init(a, .varchar, n);
        cols[4] = try Vector.init(a, .boolean, n);
        cols[5] = try Vector.init(a, .bigint, n);
        for (0..n) |ii| {
            const i: i64 = @intCast(b * n + ii);
            const r: u32 = @intCast(ii);
            try cols[0].set(a, r, if (@mod(i, 13) == 0) .null else .{ .int = @mod(i * 7919, 701) });
            try cols[1].set(a, r, .{ .int = @mod(i, 3) });
            try cols[2].set(a, r, .{ .int = i });
            try cols[3].set(a, r, .{ .varchar = try std.fmt.allocPrint(a, "v{d}", .{i}) });
            try cols[4].set(a, r, .{ .boolean = @mod(i, 4) != 0 });
            try cols[5].set(a, r, if (@mod(i, 11) == 0) .null else .{ .int = 1 });
        }
        const batch: Batch = .{ .len = n, .columns = &cols };
        _ = try ag.sink().send(&batch);
    }
    var out: TextRows = .{ .a = a, .types = out_types };
    try ag.finish(out.sink());
    if (budget != null) try testing.expect(ag.frozen);
    passes.* = ag.passes;
    if (pairs) |p| p.* = .{ ag.pair_parts, ag.pair_depth };
    return out.sorted();
}

test "a spilled aggregation equals the one in memory: grouping sets, a mask, FILTER, DISTINCT, ordered calls" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill.testPath(a, &tmp, "spill");

    const k: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 0 } };
    const k2: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 1 } };
    const v: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 2 } };
    const s: bound.Expr = .{ .type = .varchar, .span = zero_span, .kind = .{ .column = 3 } };
    const f: bound.Expr = .{ .type = .boolean, .span = zero_span, .kind = .{ .column = 4 } };
    const sep: bound.Expr = .{ .type = .varchar, .span = zero_span, .kind = .{ .constant = .{ .varchar = "," } } };
    const keys = [_]*const bound.Expr{ &k, &k2 };
    const v_args = [_]*const bound.Expr{&v};
    const k2_args = [_]*const bound.Expr{&k2};
    const agg_args = [_]*const bound.Expr{ &s, &sep, &v };
    const order = [_]bound.AggregateOrder{.{ .arg = 2, .descending = true, .nulls_first = false }};
    const grouping_args = [_]*const bound.Expr{ &k, &k2 };
    const plain = [_]bound.AggregateCall{
        .{ .function = .count_star, .args = &.{}, .distinct = false, .type = .bigint, .span = zero_span },
        .{ .function = .count, .args = &v_args, .distinct = false, .filter = &f, .type = .bigint, .span = zero_span },
        .{ .function = .min, .args = &v_args, .distinct = false, .type = .bigint, .span = zero_span },
        .{ .function = .count, .args = &k2_args, .distinct = true, .type = .bigint, .span = zero_span },
        .{ .function = .grouping, .args = &grouping_args, .distinct = false, .type = .integer, .span = zero_span },
    };
    const ordered = [_]bound.AggregateCall{
        .{ .function = .count_star, .args = &.{}, .distinct = false, .type = .bigint, .span = zero_span },
        .{ .function = .string_agg, .args = &agg_args, .distinct = false, .type = .varchar, .span = zero_span, .order_by = &order, .required = 2 },
        .{ .function = .string_agg, .args = &agg_args, .distinct = false, .filter = &f, .type = .varchar, .span = zero_span, .order_by = &order, .required = 2 },
        .{ .function = .grouping, .args = &grouping_args, .distinct = false, .type = .integer, .span = zero_span },
    };
    const sets = [_][]const u32{ &.{ 0, 1 }, &.{0}, &.{} };
    for ([_][]const bound.AggregateCall{ &plain, &ordered }) |calls| {
        for ([_]?u32{ null, 5 }) |mask| {
            const g: bound.Aggregation = .{ .keys = &keys, .aggregates = calls, .sets = &sets, .mask = mask, .mask_keys = 1 };
            const out_types = try a.alloc(SqlType, keys.len + calls.len);
            for (out_types[0..keys.len], keys) |*t, e| t.* = e.type;
            for (out_types[keys.len..], calls) |*t, c| t.* = c.type;
            var passes: usize = 0;
            const want = try runSpillTest(a, &g, out_types, 12, null, dir, &passes);
            for ([_]usize{ 1, 64 * 1024 }) |budget| {
                const got = try runSpillTest(a, &g, out_types, 12, budget, dir, &passes);
                try testing.expect(passes > 0);
                try testing.expectEqual(want.len, got.len);
                for (want, got) |x, y| try testing.expectEqualStrings(x, y);
                // The files have no names.
                try testing.expectEqual(0, try spill.testEntries(dir));
            }
        }
    }
}

test "DISTINCT aggregates of held groups spill their pairs and equal the ones in memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try spill.testPath(a, &tmp, "spill");

    const k: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 0 } };
    const k2: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 1 } };
    const v: bound.Expr = .{ .type = .bigint, .span = zero_span, .kind = .{ .column = 2 } };
    const s: bound.Expr = .{ .type = .varchar, .span = zero_span, .kind = .{ .column = 3 } };
    const f: bound.Expr = .{ .type = .boolean, .span = zero_span, .kind = .{ .column = 4 } };
    // Three groups and the empty set: thousands of values per group.
    const keys = [_]*const bound.Expr{&k2};
    const v_args = [_]*const bound.Expr{&v};
    const s_args = [_]*const bound.Expr{&s};
    // `k` is NULL in every 13th row.
    const k_args = [_]*const bound.Expr{&k};
    const calls = [_]bound.AggregateCall{
        .{ .function = .count_star, .args = &.{}, .distinct = false, .type = .bigint, .span = zero_span },
        .{ .function = .count, .args = &v_args, .distinct = true, .filter = &f, .type = .bigint, .span = zero_span },
        .{ .function = .sum, .args = &v_args, .distinct = true, .type = .{ .decimal = .{ .precision = 38, .scale = 0 } }, .span = zero_span },
        .{ .function = .count, .args = &s_args, .distinct = true, .type = .bigint, .span = zero_span },
        .{ .function = .count, .args = &k_args, .distinct = true, .type = .bigint, .span = zero_span },
        .{ .function = .min, .args = &v_args, .distinct = false, .type = .bigint, .span = zero_span },
    };
    const sets = [_][]const u32{ &.{0}, &.{} };
    const g: bound.Aggregation = .{ .keys = &keys, .aggregates = &calls, .sets = &sets };
    const out_types = try a.alloc(SqlType, keys.len + calls.len);
    for (out_types[0..keys.len], keys) |*t, e| t.* = e.type;
    for (out_types[keys.len..], calls) |*t, c| t.* = c.type;
    var passes: usize = 0;
    const want = try runSpillTest(a, &g, out_types, 12, null, dir, &passes);
    try testing.expectEqual(4, want.len);
    for ([_]usize{ 1, 16 * 1024, 64 * 1024 }) |budget| {
        var pairs: [2]usize = .{ 0, 0 };
        const got = try runSpillTestPairs(a, &g, out_types, 12, budget, dir, &passes, &pairs);
        try testing.expect(pairs[0] > 0);
        // A budget of one byte splits every partition again.
        if (budget == 1) try testing.expect(pairs[1] > 1);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |x, y| try testing.expectEqualStrings(x, y);
        try testing.expectEqual(0, try spill.testEntries(dir));
    }
}
