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

    fn overflow(st: *const States, call: *const bound.AggregateCall) Error {
        return st.d.failHint(.execution, "overflow in {s}: the result does not fit {f}", .{ call.span.text(st.text), call.type }, "for a DOUBLE sum, check the values; for a DECIMAL sum, scale the values down first", .{});
    }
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
    groups: hash.GroupTable,
    /// The aggregates' states; `states.group_count` is the number of
    /// groups (also without keys: then 1).
    states: States,
    batch_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, g: *const bound.Aggregation, filter: ?*const bound.Expr, text: []const u8, d: *Diagnostic, subqueries: ?eval_mod.Subqueries) Error!Aggregate {
        const key_types = try gpa.alloc(SqlType, g.keys.len);
        errdefer gpa.free(key_types);
        for (key_types, g.keys) |*t, k| t.* = k.type;
        var states = try States.init(gpa, g.aggregates, text, d);
        errdefer states.deinit();
        var batch_arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer batch_arena.deinit();
        // Without keys, the one group exists even when no row arrives.
        if (g.keys.len == 0) try states.grow(batch_arena.allocator(), 1);
        return .{
            .gpa = gpa,
            .d = d,
            .text = text,
            .subqueries = subqueries,
            .aggregation = g,
            .filter = filter,
            .key_types = key_types,
            .groups = .init(gpa, key_types),
            .states = states,
            .batch_arena = batch_arena,
        };
    }

    pub fn deinit(a: *Aggregate) void {
        a.states.deinit();
        a.gpa.free(a.key_types);
        a.groups.deinit();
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

        const rows = (try selectRows(&ec, a.filter, input)) orelse return .more;
        const n = rows.count;
        const ids = try ba.alloc(u32, n);
        if (a.aggregation.keys.len == 0) {
            @memset(ids, 0);
        } else {
            const keys = try ba.alloc(Vector, a.aggregation.keys.len);
            for (keys, a.aggregation.keys) |*k, e| k.* = try eval_mod.eval(&ec, e, input, rows);
            const sel = try ba.alloc(u16, n);
            var added: u32 = 0;
            for (ids, 0..) |*id, ii| {
                const found = try a.groups.findOrInsert(keys, @intCast(ii));
                id.* = found.id;
                if (found.new) {
                    sel[added] = @intCast(ii);
                    added += 1;
                }
            }
            try a.groups.commit(keys, sel[0..added]);
            try a.states.grow(ba, a.groups.count());
        }
        // Rows whose mask column is NULL (a domain row without matches,
        // design D8 of zig-correlated-subqueries) form their group only.
        var update_rows = rows;
        var update_ids: []const u32 = ids;
        if (a.aggregation.mask) |m| {
            const mask = &input.columns[m];
            const sel = try ba.alloc(u16, n);
            const kept_ids = try ba.alloc(u32, n);
            var k: u32 = 0;
            for (0..n) |ii| {
                const r = rows.index(@intCast(ii));
                if (!mask.isValid(r)) continue;
                sel[k] = @intCast(r);
                kept_ids[k] = ids[ii];
                k += 1;
            }
            if (k == 0) return .more;
            update_rows = .{ .count = k, .sel = sel[0..k] };
            update_ids = kept_ids[0..k];
        }
        for (a.aggregation.aggregates, 0..) |*call, i| {
            const args = try ba.alloc(Vector, call.args.len);
            for (args, call.args) |*v, e| v.* = try eval_mod.eval(&ec, e, input, update_rows);
            try a.states.update(ba, i, args, update_ids);
        }
        // Hash aggregation needs all of its input.
        return .more;
    }

    /// Pushes one row per group into `downstream` (design D3). Stops early
    /// when `downstream` answers `stop`.
    pub fn finish(a: *Aggregate, downstream: Sink) Error!void {
        const k = a.aggregation.keys.len;
        const count = a.states.group_count;
        var start: u32 = 0;
        while (start < count) {
            _ = a.batch_arena.reset(.retain_capacity);
            const ba = a.batch_arena.allocator();
            const len = @min(vector.batch_size, count - start);
            const columns = try ba.alloc(Vector, k + a.states.states.len);
            for (columns[0..k], a.key_types, 0..) |*col, t, c| {
                col.* = try Vector.init(ba, t, len);
                for (0..len) |i| {
                    const r = a.groups.row(start + @as(u32, @intCast(i)));
                    try col.set(ba, @intCast(i), r.columns[c].get(r.row));
                }
            }
            for (columns[k..], 0..) |*col, i| col.* = try a.states.finalize(ba, i, start, len);
            const batch: Batch = .{ .len = len, .columns = columns };
            if (try downstream.send(&batch) == .stop) return;
            start += len;
        }
    }
};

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
            .min, .max => switch (arg_type.physical()) {
                .none => .min_max_null,
                .f32, .f64 => .{ .min_max_double = .{} },
                .string => .{ .min_max_string = .{} },
                .interval => .{ .min_max_interval = .{} },
                else => .{ .min_max_int = .{} },
            },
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
            .min_max_null => {},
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
            .min_max_null => {},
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
    /// rows' groups.
    fn update(s: *State, a: *States, ba: std.mem.Allocator, args: []const Vector, ids: []const u32) Error!void {
        const n: u32 = @intCast(ids.len);
        const receive_nulls = switch (s.call.function) {
            .external => |f| f.kind.aggregate.flags & abi.aggregate_receive_nulls != 0,
            else => false,
        };
        // Rows with a NULL argument are skipped (unless the function asks
        // for them); with DISTINCT, also rows seen before in their group.
        var rows: Rows = .{ .count = n };
        if (s.call.distinct) {
            rows = try s.distinctRows(a.gpa, ba, args, ids, receive_nulls);
        } else if (!receive_nulls and args.len > 0) {
            rows = try validRows(ba, args, n);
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
            .min_max_int => |*acc| {
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
            .min_max_null => {},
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
            .min_max_int => |*acc| {
                const f = &from.kind.min_max_int;
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
                const want: std.math.Order = if (s.call.function == .min) .lt else .gt;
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
            .min_max_null => {},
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
