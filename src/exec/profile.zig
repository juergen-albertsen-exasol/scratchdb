//! The counters of `EXPLAIN ANALYZE` (design D3 of explain): per operator
//! of a bound plan, the rows it put out and its own time, summed over
//! every run and thread.
//!
//! A counter is found by a key: the address of a bound object (a query
//! level, a join, a subquery, a CTE) and the operator (`Op`). Counters are
//! made when operators are made, under a mutex; afterwards they are only
//! updated, with atomics. An operator without a counter never ran.
//!
//! Time is measured at the edges between operators: an `Edge` in front of
//! a sink adds the time of each push to the consumer's `incl_ns` and to the
//! producer's `down_ns` (and the rows to the producer's `rows`). Breakers'
//! `finish` and sources add their elapsed time to their own `incl_ns`; an
//! operator's own time is `incl_ns - down_ns`.
const std = @import("std");
const vector = @import("vector.zig");
const bound = @import("../plan/bound.zig");
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const Error = error{ Sql, OutOfMemory };

/// The operators a counter belongs to.
pub const Op = enum {
    /// A level's leaf source (Parquet, table, `VALUES`, one row, table
    /// functions, domains, working tables).
    scan,
    /// A level's first stage: filter and projections.
    stage,
    aggregate,
    window,
    /// The stage after the window (`QUALIFY`, projections).
    post,
    /// The `unnest` expansion and the stage after it.
    expand,
    final,
    distinct,
    sort,
    distinct_on,
    limit,
    join,
    setop,
    recursive,
    cte,
    /// The rows a subquery returned to the expression that ran it.
    subquery,
    /// A write's sink.
    write,
};

pub const Key = struct { at: usize, op: Op };

pub const Counter = struct {
    rows: std.atomic.Value(u64) = .init(0),
    incl_ns: std.atomic.Value(u64) = .init(0),
    down_ns: std.atomic.Value(u64) = .init(0),
    /// For a scan: the most threads a region read it with, and its
    /// morsels.
    threads: std.atomic.Value(u32) = .init(0),
    morsels: std.atomic.Value(u32) = .init(0),

    pub fn addTime(c: *Counter, ns: u64) void {
        _ = c.incl_ns.fetchAdd(ns, .monotonic);
    }

    /// The operator's own time.
    pub fn ownNs(c: *const Counter) u64 {
        const incl = c.incl_ns.load(.monotonic);
        const down = c.down_ns.load(.monotonic);
        return if (incl > down) incl - down else 0;
    }

    pub fn region(c: *Counter, threads: usize, morsels: usize) void {
        _ = c.threads.fetchMax(@intCast(@min(threads, std.math.maxInt(u32))), .monotonic);
        _ = c.morsels.fetchAdd(@intCast(@min(morsels, std.math.maxInt(u32))), .monotonic);
    }
};

pub const Profile = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    counters: std.AutoHashMapUnmanaged(Key, *Counter) = .empty,
    /// The first plan `pipeline.run` ran: the statement's (design D5).
    /// A copy: callers hold plans on their stack, and the parts it points
    /// to live in the statement's arena.
    plan: ?bound.Plan = null,
    /// The address of that plan's top query, which its counters are keyed
    /// by (the copy's differs).
    root: ?*const anyopaque = null,
    /// Bytes written to temporary files (design D4).
    written: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Profile {
        return .{ .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(p: *Profile) void {
        p.arena.deinit();
    }

    /// The counter of `op` of the bound object at `at`, made on first use.
    pub fn counter(p: *Profile, at: *const anyopaque, op: Op) error{OutOfMemory}!*Counter {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        const a = p.arena.allocator();
        const entry = try p.counters.getOrPut(a, .{ .at = @intFromPtr(at), .op = op });
        if (!entry.found_existing) {
            const c = a.create(Counter) catch |err| {
                _ = p.counters.remove(.{ .at = @intFromPtr(at), .op = op });
                return err;
            };
            c.* = .{};
            entry.value_ptr.* = c;
        }
        return entry.value_ptr.*;
    }

    /// The counter of `op` at `at`, if it was made (after the run).
    pub fn find(p: *const Profile, at: *const anyopaque, op: Op) ?*const Counter {
        return p.counters.get(.{ .at = @intFromPtr(at), .op = op });
    }

    pub fn now(p: *const Profile) u64 {
        const ns = std.Io.Clock.awake.now(p.io).nanoseconds;
        return if (ns > 0) @intCast(ns) else 0;
    }

    /// Adds the time since `start` to `c`'s own time.
    pub fn since(p: *const Profile, c: ?*Counter, start: u64) void {
        const cc = c orelse return;
        const end = p.now();
        cc.addTime(end -| start);
    }
};

/// A sink in front of `downstream` that measures each push (see the
/// file's comment).
pub const Edge = struct {
    profile: *const Profile,
    /// The operator that pushes (its rows and downstream time).
    from: ?*Counter,
    /// The operator pushed into (its inclusive time).
    to: ?*Counter,
    /// Count the rows into `to` as well (a subquery's counter).
    to_rows: bool = false,
    downstream: Sink,

    pub fn sink(e: *Edge) Sink {
        return .{ .ctx = e, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const e: *Edge = @ptrCast(@alignCast(ctx));
        const start = e.profile.now();
        const flow = e.downstream.send(batch);
        const dt = e.profile.now() -| start;
        if (e.from) |f| {
            _ = f.rows.fetchAdd(batch.len, .monotonic);
            _ = f.down_ns.fetchAdd(dt, .monotonic);
        }
        if (e.to) |t| {
            _ = t.incl_ns.fetchAdd(dt, .monotonic);
            if (e.to_rows) _ = t.rows.fetchAdd(batch.len, .monotonic);
        }
        return flow;
    }
};

/// `downstream` behind `e` when profiling and either counter is set;
/// otherwise `downstream` itself.
pub fn wrap(p: ?*Profile, e: *Edge, from: ?*Counter, to: ?*Counter, downstream: Sink) Sink {
    const profile = p orelse return downstream;
    if (from == null and to == null) return downstream;
    e.* = .{ .profile = profile, .from = from, .to = to, .downstream = downstream };
    return e.sink();
}

/// As `wrap`, with the rows counted into `to` (a subquery's counter).
pub fn wrapInto(p: ?*Profile, e: *Edge, to: ?*Counter, downstream: Sink) Sink {
    const profile = p orelse return downstream;
    const t = to orelse return downstream;
    e.* = .{ .profile = profile, .from = null, .to = t, .to_rows = true, .downstream = downstream };
    return e.sink();
}

test "edges add rows and times" {
    const testing = std.testing;
    var p = Profile.init(testing.allocator, testing.io);
    defer p.deinit();
    var key: u8 = 0;
    const a = try p.counter(&key, .scan);
    const b = try p.counter(&key, .stage);
    try testing.expect(a == try p.counter(&key, .scan));
    const S = struct {
        var unused: u8 = 0;
        fn push(_: *anyopaque, _: *const Batch) Error!Flow {
            return .more;
        }
    };
    var e: Edge = undefined;
    const s = wrap(&p, &e, a, b, .{ .ctx = &S.unused, .push = S.push });
    const batch: Batch = .{ .len = 7, .columns = &.{} };
    _ = try s.send(&batch);
    _ = try s.send(&batch);
    try testing.expectEqual(14, a.rows.load(.monotonic));
    try testing.expectEqual(a.down_ns.load(.monotonic), b.incl_ns.load(.monotonic));
    try testing.expect(p.find(&key, .window) == null);
    try testing.expect(wrap(null, &e, a, b, s).ctx == s.ctx);
}
