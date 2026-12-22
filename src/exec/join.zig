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
//! The left input is the probe side: a `Probe` looks up each row (or,
//! without keys, pairs it with every build row), collects candidate pairs
//! in buffers of `batch_size`, gathers them into pair batches (left
//! columns, then right columns), keeps the pairs for which the residual is
//! true, adds the merged `USING` columns and pushes them on. Left and full
//! joins then push the batch's probe rows that matched nothing, with NULL
//! right columns; `finish` pushes the build rows that matched nothing for
//! right and full joins, with NULL left columns.
//!
//! Several threads (design D3–D6 of parallel-joins): a parallel build
//! gives each thread a `Collector`, which copies its rows, keys and the
//! keys' hashes into the thread's arena; `prepareParts` then numbers the
//! collected chunks in source order and `insertPart` fills one of
//! `table_parts` key tables, each by one thread, in row order. During the
//! probe the build side is only read; each thread has its own `Probe`,
//! and the `matched` flags of right and full joins are set atomically.
//!
//! Memory: build chunks, the tables, `heads`, `next` and `matched` come
//! from the allocator given to `init` (the session's accounting
//! allocator, safe for threads) and are freed by `deinit`, also after
//! errors. Pair batches live in a probe's arena, reset per flush.
//!
//! Spilling (design D1–D5 of join-spills, D6 of parallel-joins), when
//! `spilling` is set (joins with keys, not LATERAL, without a kept build
//! side): once the build side holds more than its budget, the join
//! freezes: it writes every build row it holds to one of `spill.fanout`
//! build partitions by the hash of its keys, frees the build side, and
//! writes every later build row there too; every probe row then goes to
//! the probe partition of the same number. Each thread writes to its own
//! `Slot` (file and partitions); a serial join uses slot 0. `drainPair`
//! joins one pair of partitions, from every slot, through a fresh `Join`
//! one level deeper (which may freeze again), so equal keys always meet.
//! If every row held at freezing lands in one partition (one key), the
//! join does not freeze and keeps building in memory.
const std = @import("std");
const cancel_mod = @import("cancel.zig");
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

fn countFreeze() void {
    if (builtin.is_test) _ = @atomicRmw(usize, &test_freezes, .Add, 1, .monotonic);
}

/// The key tables of a parallel build (design D3 of parallel-joins).
pub const table_parts = 64;

/// The key table of a row with hash `h`: the top bits of the hash
/// multiplied by an odd constant, which mixes all its bits (spill
/// partitions take the hash's own top bits, table slots its low bits).
pub fn tablePart(h: u64) u32 {
    return @intCast((h *% 0x9e37_79b9_7f4a_7c15) >> 58);
}

/// Bytes a build row costs in the key table, counted while collecting.
const table_bytes_per_row = 24;

/// A stored build row: chunk and row within it.
const Ref = struct { chunk: u32, row: u32 };

/// One key table with its chains.
const Part = struct {
    table: hash.GroupTable,
    /// Per key id: its first build row (`none` for none).
    heads: std.ArrayList(u32) = .empty,
    /// Per key id: its last build row, so chains keep the build order
    /// (a LATERAL `unnest` returns its elements in order).
    tails: std.ArrayList(u32) = .empty,

    fn deinit(p: *Part, gpa: std.mem.Allocator) void {
        p.table.deinit();
        p.heads.deinit(gpa);
        p.tails.deinit(gpa);
    }

    fn bytes(p: *const Part) usize {
        return p.table.bytesAllocated() + (p.heads.capacity + p.tails.capacity) * @sizeOf(u32);
    }
};

/// The build side's rows and key tables. A join owns its build, or uses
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
    /// The key tables: one for a serial build, `table_parts` after a
    /// parallel one (a row's is `tablePart` of its hash).
    parts: []Part,
    /// Per build row: the next build row with the same key.
    next: std.ArrayList(u32) = .empty,
    /// Parallel builds: per worker, the arena of its collected rows and
    /// keys (the tables adopt the keys).
    arenas: []std.heap.ArenaAllocator = &.{},
    /// The right input has been run into it completely.
    filled: bool = false,

    pub fn init(gpa: std.mem.Allocator, plan: *const bound.Join) error{OutOfMemory}!Build {
        const key_types = try gpa.alloc(SqlType, plan.right_keys.len);
        errdefer gpa.free(key_types);
        for (key_types, plan.right_keys) |*t, k| t.* = k.type;
        const parts = try gpa.alloc(Part, 1);
        parts[0] = .{ .table = .init(gpa, key_types) };
        return .{ .gpa = gpa, .key_types = key_types, .storage = .init(gpa), .parts = parts };
    }

    pub fn deinit(b: *Build) void {
        b.freeRows();
        b.gpa.free(b.parts);
        b.gpa.free(b.key_types);
    }

    fn freeRows(b: *Build) void {
        b.storage.deinit();
        b.chunks.deinit(b.gpa);
        b.refs.deinit(b.gpa);
        for (b.parts) |*p| p.deinit(b.gpa);
        b.next.deinit(b.gpa);
        for (b.arenas) |*a| a.deinit();
        b.gpa.free(b.arenas);
        b.arenas = &.{};
    }

    /// What it holds (design D2 of join-spills).
    pub fn bytesHeld(b: *const Build) usize {
        var n = b.storage.queryCapacity() +
            b.chunks.capacity * @sizeOf([]Vector) +
            b.refs.capacity * @sizeOf(Ref) +
            b.next.capacity * @sizeOf(u32);
        for (b.parts) |*p| n += p.bytes();
        for (b.arenas) |*a| n += a.queryCapacity();
        return n;
    }

    /// Empties it and frees its memory (a frozen join, design D3 of
    /// join-spills); afterwards it has one empty key table.
    fn release(b: *Build) error{OutOfMemory}!void {
        b.freeRows();
        b.storage = .init(b.gpa);
        b.chunks = .empty;
        b.refs = .empty;
        b.next = .empty;
        if (b.parts.len != 1) {
            b.gpa.free(b.parts);
            b.parts = &.{};
            b.parts = try b.gpa.alloc(Part, 1);
        }
        b.parts[0] = .{ .table = .init(b.gpa, b.key_types) };
    }

    /// Empties it for another run (LATERAL joins, design D7); a serial
    /// build (one key table).
    pub fn reset(b: *Build) void {
        _ = b.storage.reset(.retain_capacity);
        b.chunks.clearRetainingCapacity();
        b.refs.clearRetainingCapacity();
        const p = &b.parts[0];
        p.table.deinit();
        p.table = .init(b.gpa, b.key_types);
        p.heads.clearRetainingCapacity();
        p.tails.clearRetainingCapacity();
        b.next.clearRetainingCapacity();
        b.filled = false;
    }

    /// The first build row with the keys of row `i`, or `none`.
    fn lookup(b: *const Build, keys: []const Vector, i: u32) u32 {
        if (b.parts.len == 1) {
            const id = b.parts[0].table.find(keys, i) orelse return none;
            return b.parts[0].heads.items[id];
        }
        const h = hash.hashRow(keys, i);
        const p = &b.parts[tablePart(h)];
        const id = p.table.findHashed(keys, i, h) orelse return none;
        return p.heads.items[id];
    }

    fn rowCount(b: *const Build) u32 {
        return @intCast(b.refs.items.len);
    }
};

/// One thread's spill state (design D6 of parallel-joins): written by one
/// thread at a time.
pub const Slot = struct {
    file: ?*spill.SpillFile = null,
    build_parts: spill.Partitions = .{ .depth = 0 },
    probe_parts: spill.Partitions = .{ .depth = 0 },

    fn deinit(s: *Slot, gpa: std.mem.Allocator) void {
        s.build_parts.deinit(gpa);
        s.probe_parts.deinit(gpa);
        if (s.file) |f| {
            f.deinit();
            gpa.destroy(f);
        }
    }
};

/// A chunk a `Collector` copied (design D3 of parallel-joins).
const Collected = struct {
    /// Morsel and batch number: the order of one thread.
    tag: u64,
    len: u32,
    /// The right columns and the keys, in the worker's arena.
    columns: []Vector,
    keys: []Vector,
    /// Per row: its keys' hash.
    hashes: []u64,
    /// The rows grouped by key table: those of table `p` are
    /// `order[starts[p]..starts[p + 1]]`, in row order; the last group
    /// (`table_parts`) holds rows with a NULL key.
    order: []u16,
    starts: []u32,
};

pub const Join = struct {
    gpa: std.mem.Allocator,
    plan: *const bound.Join,
    text: []const u8,
    d: *Diagnostic,
    subqueries: ?eval_mod.Subqueries,
    /// The statement's zone; set by the pipeline.
    tz: types.timezone.Context = .{},
    /// The statement's cancellation token, checked per buffer of
    /// candidate pairs, so a large nested loop stops (design D2 of
    /// statement-cancellation).
    cancel: ?*cancel_mod.Cancel = null,
    downstream: Sink,
    left_types: []SqlType,
    right_types: []SqlType,
    /// The build side: `owned`, or one the runner keeps.
    b: *Build,
    owned: ?*Build,
    /// Right and full joins: per build row, whether a pair with it matched
    /// (set atomically by probing threads).
    matched: []bool = &.{},
    /// Per pushed batch of the serial build: key values.
    batch_arena: std.heap.ArenaAllocator,
    /// The serial probe: made by `startProbe`.
    own: ?Probe = null,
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
    /// Per worker: spill files and partitions; a serial join uses slot 0.
    slots: []Slot = &.{},

    // A parallel build (design D3, D6 of parallel-joins).
    /// Per worker: the chunks its collector copied.
    collected: []std.ArrayList(Collected) = &.{},
    /// Per worker: hashes and row orders, freed once the tables are built.
    meta: []std.heap.ArenaAllocator = &.{},
    /// Every collected chunk in source order, with its first row id.
    sorted: []Collected = &.{},
    bases: []u32 = &.{},
    /// Bytes the collectors hold.
    held: std.atomic.Value(usize) = .init(0),
    /// Set when the collectors went beyond the budget: they write their
    /// rows to their slots.
    freezing: std.atomic.Value(bool) = .init(false),
    /// The spill partition of the first row collected, and whether rows
    /// of another one came.
    first_spill: std.atomic.Value(u32) = .init(none),
    spread: std.atomic.Value(bool) = .init(false),
    flagged_unsplittable: std.atomic.Value(bool) = .init(false),

    /// `kept` is the runner's build side for a join with `keep_build`.
    pub fn init(gpa: std.mem.Allocator, plan: *const bound.Join, text: []const u8, d: *Diagnostic, subqueries: ?eval_mod.Subqueries, downstream: Sink, kept: ?*Build) Error!Join {
        const left_types = try columnTypes(gpa, plan.left.columns);
        errdefer gpa.free(left_types);
        const right_types = try columnTypes(gpa, plan.right.columns);
        errdefer gpa.free(right_types);
        const slots = try gpa.alloc(Slot, 1);
        errdefer gpa.free(slots);
        slots[0] = .{};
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
            .slots = slots,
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
        if (j.own) |*p| p.deinit();
        for (j.slots) |*s| s.deinit(j.gpa);
        j.gpa.free(j.slots);
        j.freeCollected();
    }

    fn freeCollected(j: *Join) void {
        for (j.collected) |*l| l.deinit(j.gpa);
        j.gpa.free(j.collected);
        j.collected = &.{};
        for (j.meta) |*m| m.deinit();
        j.gpa.free(j.meta);
        j.meta = &.{};
        j.gpa.free(j.sorted);
        j.sorted = &.{};
        j.gpa.free(j.bases);
        j.bases = &.{};
    }

    fn kind(j: *const Join) @TypeOf(j.plan.kind) {
        return j.plan.kind;
    }

    pub fn keepsBuildRows(j: *const Join) bool {
        return j.kind() == .right or j.kind() == .full;
    }

    fn keepsProbeRows(j: *const Join) bool {
        return j.kind() == .left or j.kind() == .full;
    }

    fn contextFor(j: *const Join, a: std.mem.Allocator, d: *Diagnostic) eval_mod.Context {
        return .{ .arena = a, .d = d, .text = j.text, .subqueries = j.subqueries, .tz = j.tz };
    }

    /// Makes room for `n` workers' slots (design D6 of parallel-joins).
    pub fn ensureSlots(j: *Join, n: usize) error{OutOfMemory}!void {
        if (j.slots.len >= n) return;
        const slots = try j.gpa.alloc(Slot, n);
        @memcpy(slots[0..j.slots.len], j.slots);
        for (slots[j.slots.len..]) |*s| s.* = .{};
        j.gpa.free(j.slots);
        j.slots = slots;
    }

    /// Whether the join was stopped by its downstream (serial probe).
    pub fn stopped(j: *const Join) bool {
        return if (j.own) |p| p.stopped else false;
    }

    // Serial build ---------------------------------------------------------

    pub fn buildSink(j: *Join) Sink {
        return .{ .ctx = j, .push = build };
    }

    fn takeBudget(j: *Join) void {
        if (j.spilling) |*sp| if (j.budget == null) {
            j.budget = sp.takeBudget();
        };
    }

    fn build(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const j: *Join = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        j.takeBudget();
        _ = j.batch_arena.reset(.retain_capacity);
        const a = j.batch_arena.allocator();
        if (j.frozen) {
            try j.spillRows(&j.slots[0], .build, a, j.d, batch, j.plan.right_keys, j.keepsBuildRows());
            return .more;
        }
        const ec = j.contextFor(a, j.d);
        const stored = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        const b = j.b;
        const part = &b.parts[0];
        if (j.plan.right_keys.len == 0) {
            for (stored, 0..) |*s, i| s.* = @intCast(i);
            n = batch.len;
            try b.next.appendNTimes(b.gpa, none, n);
        } else {
            const keys = try a.alloc(Vector, j.plan.right_keys.len);
            for (keys, j.plan.right_keys) |*k, e| k.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
            const new = try a.alloc(u16, batch.len);
            var new_count: usize = 0;
            const first: u32 = b.rowCount();
            try b.next.ensureUnusedCapacity(b.gpa, batch.len);
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                if (anyNull(keys[j.plan.null_safe..], i)) {
                    // Never matches: kept only to be emitted unmatched.
                    if (!j.keepsBuildRows()) continue;
                    b.next.appendAssumeCapacity(none);
                } else {
                    const found = try part.table.findOrInsert(keys, i);
                    if (found.new) {
                        new[new_count] = @intCast(i);
                        new_count += 1;
                        try part.heads.append(b.gpa, none);
                        try part.tails.append(b.gpa, none);
                    }
                    const row = first + n;
                    b.next.appendAssumeCapacity(none);
                    if (part.heads.items[found.id] == none) {
                        part.heads.items[found.id] = row;
                    } else b.next.items[part.tails.items[found.id]] = row;
                    part.tails.items[found.id] = row;
                }
                stored[n] = @intCast(i);
                n += 1;
            }
            try part.table.commit(keys, new[0..new_count]);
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

    const Side = enum { build, probe };

    /// Writes the rows of `batch` to the partitions of `side` in `slot` by
    /// the hash of `key_exprs`; rows with a NULL key only when `keep_null`
    /// (they never match). `d` is the writing thread's diagnostic.
    fn spillRows(j: *Join, slot: *Slot, side: Side, a: std.mem.Allocator, d: *Diagnostic, batch: *const Batch, key_exprs: []const *const bound.Expr, keep_null: bool) Error!void {
        const ec = j.contextFor(a, d);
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
        try j.spillHashed(slot, side, a, d, batch.columns, rows[0..n], hashes[0..n]);
    }

    /// Writes rows `rows` of `columns` (hashes given) to `slot`.
    fn spillHashed(j: *Join, slot: *Slot, side: Side, a: std.mem.Allocator, d: *Diagnostic, columns: []const Vector, rows: []const u16, hashes: []const u64) Error!void {
        if (rows.len == 0) return;
        if (slot.file == null) {
            const f = try j.gpa.create(spill.SpillFile);
            var sp = j.spilling.?;
            sp.d = d;
            f.* = .init(j.gpa, sp);
            slot.file = f;
        }
        const f = slot.file.?;
        f.sp.d = d;
        const parts = if (side == .build) &slot.build_parts else &slot.probe_parts;
        parts.depth = j.depth;
        try parts.add(f, a, columns, rows, hashes);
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
            const ec = j.contextFor(a, j.d);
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
            try j.spillRows(&j.slots[0], .build, arena.allocator(), j.d, &batch, j.plan.right_keys, true);
        }
        try b.release();
        j.frozen = true;
        countFreeze();
    }

    /// Joins pair `p` of the partitions of every slot through a join one
    /// level deeper (design D3 of join-spills, D6 of parallel-joins),
    /// whose rows go to `downstream`. `d` and `buffer` (`spill.buffer_size`
    /// bytes) are the calling thread's; `share` divides the budget among
    /// the threads that drain at once. Returns whether downstream said
    /// `stop`.
    pub fn drainPair(j: *Join, p: usize, d: *Diagnostic, downstream: Sink, buffer: []u8, share: usize) Error!bool {
        var builds: usize = 0;
        var probes: usize = 0;
        for (j.slots) |*s| {
            builds += s.build_parts.lists[p].items.len;
            probes += s.probe_parts.lists[p].items.len;
        }
        // Nothing can come out of the pair.
        if (builds == 0 and !(j.keepsProbeRows() and probes > 0)) return false;
        if (probes == 0 and !j.keepsBuildRows()) return false;
        var chunk_arena = std.heap.ArenaAllocator.init(j.gpa);
        defer chunk_arena.deinit();
        var sub = try Join.init(j.gpa, j.plan, j.text, d, j.subqueries, downstream, null);
        defer sub.deinit();
        sub.tz = j.tz;
        sub.cancel = j.cancel;
        if (j.spilling) |sp| {
            var own = sp;
            own.d = d;
            sub.spilling = own;
        }
        if (j.budget) |budget| sub.budget = @max(budget / @max(share, 1), 1);
        sub.depth = j.depth + 1;
        for (j.slots) |*s| for (s.build_parts.lists[p].items) |c| {
            _ = chunk_arena.reset(.retain_capacity);
            const batch = try s.file.?.readInto(buffer, d, chunk_arena.allocator(), c, j.right_types);
            _ = try sub.buildSink().send(&batch);
        };
        try sub.startProbe();
        if (sub.probeNeeded()) probe: for (j.slots) |*s| for (s.probe_parts.lists[p].items) |c| {
            _ = chunk_arena.reset(.retain_capacity);
            const batch = try s.file.?.readInto(buffer, d, chunk_arena.allocator(), c, j.left_types);
            if (try sub.probeSink().send(&batch) == .stop) break :probe;
        };
        try sub.finish();
        return sub.stopped();
    }

    /// Joins every pair of partitions on this thread (a serial join).
    fn drain(j: *Join) Error!void {
        const buffer = try j.gpa.alloc(u8, spill.buffer_size);
        defer j.gpa.free(buffer);
        for (0..spill.fanout) |p| {
            if (try j.drainPair(p, j.d, j.downstream, buffer, 1)) break;
        }
        for (j.slots) |*s| for (&s.build_parts.lists, &s.probe_parts.lists) |*bl, *pl| {
            bl.clearAndFree(j.gpa);
            pl.clearAndFree(j.gpa);
        };
    }

    // Parallel build -------------------------------------------------------

    /// Sets up `workers` collectors' state (design D3 of parallel-joins).
    pub fn startCollecting(j: *Join, workers: usize) error{OutOfMemory}!void {
        std.debug.assert(j.owned != null and j.b.parts.len == 1 and j.b.rowCount() == 0);
        try j.ensureSlots(workers);
        j.takeBudget();
        const b = j.b;
        b.arenas = try j.gpa.alloc(std.heap.ArenaAllocator, workers);
        for (b.arenas) |*a| a.* = .init(j.gpa);
        j.collected = try j.gpa.alloc(std.ArrayList(Collected), workers);
        for (j.collected) |*l| l.* = .empty;
        j.meta = try j.gpa.alloc(std.heap.ArenaAllocator, workers);
        for (j.meta) |*m| m.* = .init(j.gpa);
    }

    /// Writes what worker `w` collected to its slot and frees it (a
    /// freezing join, design D6 of parallel-joins).
    fn spillCollected(j: *Join, w: usize, d: *Diagnostic) Error!void {
        const list = &j.collected[w];
        if (list.items.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(j.gpa);
        defer arena.deinit();
        for (list.items) |c| {
            _ = arena.reset(.retain_capacity);
            const rows = try arena.allocator().alloc(u16, c.len);
            for (rows, 0..) |*r, i| r.* = @intCast(i);
            try j.spillHashed(&j.slots[w], .build, arena.allocator(), d, c.columns, rows, c.hashes);
        }
        list.clearAndFree(j.gpa);
        _ = j.b.arenas[w].reset(.free_all);
        _ = j.meta[w].reset(.free_all);
    }

    /// After the build region: the join freezes if the collectors went
    /// beyond the budget (writing what they still hold), otherwise
    /// numbers the collected chunks in source order and makes the key
    /// tables, which `insertPart` fills.
    pub fn prepareParts(j: *Join) Error!void {
        const b = j.b;
        if (j.freezing.load(.acquire)) {
            for (0..j.collected.len) |w| try j.spillCollected(w, j.d);
            j.freeCollected();
            try b.release();
            j.frozen = true;
            countFreeze();
            return;
        }
        if (j.flagged_unsplittable.load(.acquire)) j.unsplittable = true;
        var count: usize = 0;
        for (j.collected) |l| count += l.items.len;
        j.sorted = try j.gpa.alloc(Collected, count);
        var at: usize = 0;
        for (j.collected) |l| {
            @memcpy(j.sorted[at..][0..l.items.len], l.items);
            at += l.items.len;
        }
        std.mem.sortUnstable(Collected, j.sorted, {}, struct {
            fn less(_: void, x: Collected, y: Collected) bool {
                return x.tag < y.tag;
            }
        }.less);
        j.bases = try j.gpa.alloc(u32, count);
        var rows: u32 = 0;
        try b.chunks.ensureTotalCapacity(b.gpa, count);
        for (j.sorted, j.bases) |c, *base| {
            base.* = rows;
            rows = std.math.add(u32, rows, c.len) catch return j.d.fail(.resources, "the build side of a join holds too many rows", .{});
            b.chunks.appendAssumeCapacity(c.columns);
        }
        try b.refs.ensureTotalCapacity(b.gpa, rows);
        for (j.sorted, 0..) |c, ci| for (0..c.len) |r| b.refs.appendAssumeCapacity(.{ .chunk = @intCast(ci), .row = @intCast(r) });
        try b.next.appendNTimes(b.gpa, none, rows);
        if (j.plan.right_keys.len == 0) return;
        const parts = try b.gpa.alloc(Part, table_parts);
        for (parts) |*p| p.* = .{ .table = .init(b.gpa, b.key_types) };
        b.parts[0].deinit(b.gpa);
        b.gpa.free(b.parts);
        b.parts = parts;
    }

    /// Fills key table `p` with its rows in row order (one thread per
    /// table, design D3 of parallel-joins).
    pub fn insertPart(j: *Join, p: usize) error{OutOfMemory}!void {
        const b = j.b;
        if (b.parts.len != table_parts) return;
        const part = &b.parts[p];
        for (j.sorted, j.bases) |c, base| {
            const rows = c.order[c.starts[p]..c.starts[p + 1]];
            if (rows.len == 0) continue;
            const chunk = try part.table.adopt(c.keys);
            for (rows) |r16| {
                const r: u32 = r16;
                const found = try part.table.insertHashed(chunk, r, c.hashes[r]);
                if (found.new) {
                    try part.heads.append(b.gpa, none);
                    try part.tails.append(b.gpa, none);
                }
                const row = base + r;
                if (part.heads.items[found.id] == none) {
                    part.heads.items[found.id] = row;
                } else b.next.items[part.tails.items[found.id]] = row;
                part.tails.items[found.id] = row;
            }
        }
    }

    /// After every `insertPart`: frees what only the insert needed.
    pub fn partsDone(j: *Join) void {
        for (j.collected) |*l| l.clearAndFree(j.gpa);
        j.gpa.free(j.sorted);
        j.sorted = &.{};
        j.gpa.free(j.bases);
        j.bases = &.{};
        for (j.meta) |*m| _ = m.reset(.free_all);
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
        return j.frozen or j.b.rowCount() > 0 or j.keepsProbeRows();
    }

    /// Called once the build side has ended (for LATERAL joins, after
    /// every build).
    pub fn startProbe(j: *Join) Error!void {
        if (j.own == null) j.own = try Probe.init(j, j.d, 0, j.downstream);
        if (j.keepsBuildRows()) {
            j.gpa.free(j.matched);
            j.matched = &.{};
            j.matched = try j.gpa.alloc(bool, j.b.rowCount());
            @memset(j.matched, false);
        }
    }

    pub fn probeSink(j: *Join) Sink {
        return j.own.?.sink();
    }

    /// Right and full joins: pushes the build rows that matched nothing;
    /// a frozen join joins its partitions.
    pub fn finish(j: *Join) Error!void {
        if (j.frozen) return j.drain();
        if (j.stopped()) return;
        _ = try j.own.?.unmatched();
    }
};

/// A collector of build rows for one worker (design D3 of parallel-joins).
pub const Collector = struct {
    j: *Join,
    d: *Diagnostic,
    w: usize,
    /// Per batch: keys and selections.
    scratch: std.heap.ArenaAllocator,
    /// The position of the next batch.
    morsel: u32 = 0,
    batch_no: u32 = 0,
    /// Bytes this collector added to `Join.held`.
    counted: usize = 0,
    /// Rows it holds.
    rows: usize = 0,

    pub fn init(j: *Join, d: *Diagnostic, w: usize) Collector {
        return .{ .j = j, .d = d, .w = w, .scratch = .init(j.gpa) };
    }

    pub fn deinit(c: *Collector) void {
        c.scratch.deinit();
    }

    pub fn sink(c: *Collector) Sink {
        return .{ .ctx = c, .push = push };
    }

    /// The next batches belong to morsel `m`.
    pub fn startMorsel(c: *Collector, m: u32) void {
        c.morsel = m;
        c.batch_no = 0;
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Collector = @ptrCast(@alignCast(ctx));
        const j = c.j;
        if (batch.len == 0) return .more;
        _ = c.scratch.reset(.retain_capacity);
        const a = c.scratch.allocator();
        if (j.freezing.load(.acquire)) {
            try j.spillCollected(c.w, c.d);
            try j.spillRows(&j.slots[c.w], .build, a, c.d, batch, j.plan.right_keys, j.keepsBuildRows());
            return .more;
        }
        const ec = j.contextFor(a, c.d);
        const key_count = j.plan.right_keys.len;
        const keys = try a.alloc(Vector, key_count);
        for (keys, j.plan.right_keys) |*k, e| k.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
        const sel = try a.alloc(u16, batch.len);
        var n: u32 = 0;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            // Never matches: kept only to be emitted unmatched.
            if (key_count > 0 and anyNull(keys[j.plan.null_safe..], i) and !j.keepsBuildRows()) continue;
            sel[n] = @intCast(i);
            n += 1;
        }
        if (n == 0) return .more;
        const store = j.b.arenas[c.w].allocator();
        const meta = j.meta[c.w].allocator();
        const columns = try sort.copyRows(store, j.right_types, batch.columns, n, sel[0..n]);
        const kept_keys = try sort.copyRows(store, j.b.key_types, keys, n, sel[0..n]);
        const hashes = try meta.alloc(u64, n);
        const groups = try a.alloc(u32, n);
        var counts: [table_parts + 1]u32 = @splat(0);
        var first: u32 = none;
        var spread = false;
        for (0..n) |rr| {
            const r: u32 = @intCast(rr);
            const h = hash.hashRow(kept_keys, r);
            hashes[r] = h;
            const g: u32 = if (key_count > 0 and anyNull(kept_keys[j.plan.null_safe..], r)) table_parts else tablePart(h);
            groups[r] = g;
            counts[g] += 1;
            if (g == table_parts) continue;
            const sp: u32 = @intCast(spill.partitionOf(h, j.depth));
            if (first == none) first = sp else if (first != sp) spread = true;
        }
        const starts = try meta.alloc(u32, table_parts + 2);
        starts[0] = 0;
        for (counts, 0..) |k, g| starts[g + 1] = starts[g] + k;
        const order = try meta.alloc(u16, n);
        var fill: [table_parts + 1]u32 = undefined;
        @memcpy(&fill, starts[0 .. table_parts + 1]);
        for (groups, 0..) |g, r| {
            order[fill[g]] = @intCast(r);
            fill[g] += 1;
        }
        try j.collected[c.w].append(j.gpa, .{
            .tag = (@as(u64, c.morsel) << 32) | c.batch_no,
            .len = n,
            .columns = columns,
            .keys = kept_keys,
            .hashes = hashes,
            .order = order,
            .starts = starts,
        });
        c.batch_no += 1;
        c.rows += n;
        // Whether the rows spread over several spill partitions (design
        // D6 of parallel-joins).
        if (first != none and !j.spread.load(.monotonic)) {
            if (spread) {
                j.spread.store(true, .monotonic);
            } else if (j.first_spill.cmpxchgStrong(none, first, .monotonic, .monotonic)) |seen| {
                if (seen != first) j.spread.store(true, .monotonic);
            }
        }
        if (j.budget) |budget| {
            const now = j.b.arenas[c.w].queryCapacity() + j.meta[c.w].queryCapacity() +
                j.collected[c.w].capacity * @sizeOf(Collected) + table_bytes_per_row * c.rows;
            const total = if (now >= c.counted)
                j.held.fetchAdd(now - c.counted, .monotonic) + (now - c.counted)
            else
                j.held.fetchSub(c.counted - now, .monotonic) - (c.counted - now);
            c.counted = now;
            if (total > budget and j.depth < spill.levels and !j.flagged_unsplittable.load(.monotonic)) {
                if (j.spread.load(.monotonic)) {
                    j.freezing.store(true, .release);
                } else j.flagged_unsplittable.store(true, .monotonic);
            }
        }
        return .more;
    }
};

/// The probe side of a join for one thread (design D4 of parallel-joins):
/// everything that changes per probe batch. The build side is only read,
/// except for `matched`.
pub const Probe = struct {
    j: *Join,
    d: *Diagnostic,
    /// The worker: a frozen join's probe rows go to its slot.
    w: usize,
    downstream: Sink,
    /// Per pushed batch: key values.
    batch_arena: std.heap.ArenaAllocator,
    /// Per flush: pair batches and their results.
    flush_arena: std.heap.ArenaAllocator,
    /// Candidate pairs: probe row and build row id.
    probe_rows: []u16,
    build_rows: []u32,
    pairs: u32 = 0,
    /// Left and full joins: per row of the probe batch, whether it matched.
    probe_matched: []bool,
    /// Downstream said stop.
    stopped: bool = false,

    pub fn init(j: *Join, d: *Diagnostic, w: usize, downstream: Sink) error{OutOfMemory}!Probe {
        const probe_rows = try j.gpa.alloc(u16, vector.batch_size);
        errdefer j.gpa.free(probe_rows);
        const build_rows = try j.gpa.alloc(u32, vector.batch_size);
        errdefer j.gpa.free(build_rows);
        const probe_matched = try j.gpa.alloc(bool, vector.batch_size);
        return .{
            .j = j,
            .d = d,
            .w = w,
            .downstream = downstream,
            .batch_arena = .init(j.gpa),
            .flush_arena = .init(j.gpa),
            .probe_rows = probe_rows,
            .build_rows = build_rows,
            .probe_matched = probe_matched,
        };
    }

    pub fn deinit(p: *Probe) void {
        const gpa = p.j.gpa;
        p.batch_arena.deinit();
        p.flush_arena.deinit();
        gpa.free(p.probe_rows);
        gpa.free(p.build_rows);
        gpa.free(p.probe_matched);
    }

    pub fn sink(p: *Probe) Sink {
        return .{ .ctx = p, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        const j = p.j;
        if (p.stopped) return .stop;
        if (batch.len == 0) return .more;
        _ = p.batch_arena.reset(.retain_capacity);
        const a = p.batch_arena.allocator();
        if (j.frozen) {
            try j.spillRows(&j.slots[p.w], .probe, a, p.d, batch, j.plan.left_keys, j.keepsProbeRows());
            return .more;
        }
        const ec = j.contextFor(a, p.d);
        @memset(p.probe_matched[0..batch.len], false);
        p.pairs = 0;
        const b = j.b;
        const build_count = b.rowCount();
        if (j.plan.left_keys.len > 0) {
            const keys = try a.alloc(Vector, j.plan.left_keys.len);
            for (keys, j.plan.left_keys) |*k, e| k.* = try eval_mod.eval(&ec, e, batch, .{ .count = batch.len });
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                if (anyNull(keys[j.plan.null_safe..], i)) continue;
                var r = b.lookup(keys, i);
                while (r != none) : (r = b.next.items[r]) {
                    if (try p.addPair(batch, i, r) == .stop) return .stop;
                }
            }
        } else {
            for (0..batch.len) |ii| {
                const i: u32 = @intCast(ii);
                for (0..build_count) |r| {
                    if (try p.addPair(batch, i, @intCast(r)) == .stop) return .stop;
                }
            }
        }
        if (try p.flush(batch) == .stop) return .stop;
        if (j.keepsProbeRows()) {
            _ = p.flush_arena.reset(.retain_capacity);
            const fa = p.flush_arena.allocator();
            const sel = try fa.alloc(u16, batch.len);
            var n: u32 = 0;
            for (p.probe_matched[0..batch.len], 0..) |m, i| {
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
                if (try p.emit(fa, &padded, .{ .count = n }) == .stop) return .stop;
            }
        }
        return .more;
    }

    fn addPair(p: *Probe, batch: *const Batch, probe_row: u32, build_row: u32) Error!Flow {
        p.probe_rows[p.pairs] = @intCast(probe_row);
        p.build_rows[p.pairs] = build_row;
        p.pairs += 1;
        if (p.pairs < vector.batch_size) return .more;
        return p.flush(batch);
    }

    /// Checks the collected pairs against the residual and pushes the ones
    /// that match.
    fn flush(p: *Probe, batch: *const Batch) Error!Flow {
        const j = p.j;
        const n = p.pairs;
        if (n == 0) return .more;
        if (j.cancel) |c| try c.check(p.d);
        p.pairs = 0;
        _ = p.flush_arena.reset(.retain_capacity);
        const a = p.flush_arena.allocator();
        const lw = j.left_types.len;
        const pair = try a.alloc(Vector, lw + j.right_types.len);
        const by_probe: Rows = .{ .count = n, .sel = p.probe_rows[0..n] };
        for (pair[0..lw], batch.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, by_probe);
        for (pair[lw..], j.right_types, 0..) |*dst, t, c| dst.* = try gatherBuild(j.b, a, t, c, p.build_rows[0..n]);
        const pair_batch: Batch = .{ .len = n, .columns = pair };
        const ec = j.contextFor(a, p.d);
        const rows = (try aggregate.selectRows(&ec, j.plan.residual, &pair_batch)) orelse return .more;
        for (0..rows.count) |k| {
            const at = rows.index(@intCast(k));
            p.probe_matched[p.probe_rows[at]] = true;
            if (j.matched.len > 0) @atomicStore(bool, &j.matched[p.build_rows[at]], true, .monotonic);
        }
        return p.emit(a, &pair_batch, rows);
    }

    /// Pushes `rows` of a pair batch with the merged columns added.
    fn emit(p: *Probe, a: std.mem.Allocator, pair: *const Batch, rows: Rows) Error!Flow {
        const j = p.j;
        const ec = j.contextFor(a, p.d);
        const width = pair.columns.len;
        const out = try a.alloc(Vector, width + j.plan.merged.len);
        for (out[0..width], pair.columns) |*dst, *src| dst.* = try eval_mod.gather(a, src, rows);
        for (out[width..], j.plan.merged) |*dst, m| dst.* = try eval_mod.eval(&ec, m, pair, rows);
        const batch: Batch = .{ .len = rows.count, .columns = out };
        const flow = try p.downstream.send(&batch);
        if (flow == .stop) p.stopped = true;
        return flow;
    }

    /// Right and full joins: pushes the build rows that matched nothing
    /// (after every probe, design D5 of parallel-joins). Returns `stop`
    /// when downstream said so.
    pub fn unmatched(p: *Probe) Error!Flow {
        const j = p.j;
        if (!j.keepsBuildRows()) return .more;
        var id: u32 = 0;
        const count = j.b.rowCount();
        while (id < count) {
            var n: u32 = 0;
            while (id < count and n < vector.batch_size) : (id += 1) {
                if (j.matched[id]) continue;
                p.build_rows[n] = id;
                n += 1;
            }
            if (n == 0) continue;
            _ = p.flush_arena.reset(.retain_capacity);
            const a = p.flush_arena.allocator();
            const lw = j.left_types.len;
            const pair = try a.alloc(Vector, lw + j.right_types.len);
            for (pair[0..lw], j.left_types) |*dst, t| dst.* = try Vector.initConstant(a, t, .null, n);
            for (pair[lw..], j.right_types, 0..) |*dst, t, c| dst.* = try gatherBuild(j.b, a, t, c, p.build_rows[0..n]);
            const padded: Batch = .{ .len = n, .columns = pair };
            if (try p.emit(a, &padded, .{ .count = n }) == .stop) return .stop;
        }
        return .more;
    }
};

/// Column `c` of the build rows `ids`. String views point into the
/// join's storage, which outlives the push.
fn gatherBuild(b: *const Build, a: std.mem.Allocator, t: SqlType, c: usize, ids: []const u32) Error!Vector {
    var out = try Vector.init(a, t, @intCast(ids.len));
    for (ids, 0..) |id, to| {
        const ref = b.refs.items[id];
        const src = &b.chunks.items[ref.chunk][c];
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

fn anyNull(keys: []const Vector, i: u32) bool {
    for (keys) |*k| {
        if (!k.isValid(i)) return true;
    }
    return false;
}
