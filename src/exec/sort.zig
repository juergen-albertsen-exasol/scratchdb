//! The sort (design D4 of zig-filters-sorting-limits): a pipeline breaker.
//! As a sink it copies every pushed row (strings included) into its own
//! storage; `finish` orders the rows and pushes them downstream in batches
//! of `batch_size`, without the hidden key columns, honoring `stop`.
//!
//! With a row budget (`ORDER BY ... LIMIT n OFFSET m` keeps `n + m` rows)
//! it is a top-N sort: a binary max-heap of the best rows so far, so a row
//! not smaller than the heap's largest is dropped, and storage is compacted
//! when more than half of the stored rows are dead.
//!
//! Spilling (design D5 and D6 of sort-spills), when the session allows it
//! (`spilling`): at its first push the sort takes a budget of half the
//! memory the limit leaves (at least 1 MiB). When the rows it holds take
//! more, or when copying a batch was refused for the limit, it sorts them,
//! writes them to a temporary file as a run (chunks of `batch_size` rows in
//! the log's encoding, `encoding.zig`) and frees them; a sort holding no
//! more than one batch never spills. A top-N sort cuts each run to its
//! first `n + m` rows and, from its first spill on, collects rows as a full
//! sort does. `finish` writes the rows still held as the last run, so that
//! what comes after the sort (a result, `COPY`) gets their memory, then
//! merges the runs with a k-way merge over one decoded chunk per run; when
//! the runs are too many for the budget, groups of them are first merged
//! into runs in a second file, the two files alternating.
//!
//! Order: per key, NULLs first or last as the key says (independent of the
//! direction), then the order `<` uses (numbers numerically, NaN above
//! every number and equal to NaN, -0.0 equal to 0.0, strings by byte,
//! `false < true`), reversed for `DESC`. Rows equal in every key come in
//! the order of their *positions* (design D1 of parallel-sort-and-window):
//! the order is total. In memory a chunk keeps the position of its first
//! row (`Pos.base`, the row added), or one per row after a compaction; a
//! spilled run holds them as a hidden `BIGINT` column after the sort's
//! columns, with an ascending key after the query's keys. On one thread a
//! position counts the rows pushed; a parallel region sets `position`
//! before each push to `(morsel << 40) | (batch << 16)`.
//!
//! In a parallel region (design D3) every thread has a sort of its own,
//! which writes its spilled runs into the level's sort's file (`host`);
//! when the region ends, the level's sort `adopt`s the threads' rows. With
//! `workers`, `finish` and spills sort on several threads (design D4).
//!
//! Memory: from the allocator given to `init` (the session's accounting
//! allocator), held until `deinit`; temporary files are closed (and so
//! gone) by `deinit`.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const eval = @import("eval.zig");
const encoding = @import("encoding.zig");
const spill_mod = @import("spill.zig");
const workers_mod = @import("workers.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Diagnostic = types.Diagnostic;
const TempFile = spill_mod.TempFile;

pub const Error = error{ Sql, OutOfMemory };

/// A stored row: chunk and row within it.
const Ref = struct { chunk: u32, row: u32 };

/// The positions of a chunk's rows (design D1 of parallel-sort-and-window):
/// the first row's, the others following; or one per row.
const Pos = union(enum) { base: u64, rows: []const u64 };

/// Runs threads' sorts wrote into their host's file (tests).
pub var test_host_runs: std.atomic.Value(usize) = .init(0);

/// The smallest budget of a spilling sort.
pub const min_budget: usize = 1 << 20;

/// What a sort needs to spill.
pub const Spilling = struct {
    io: std.Io,
    spill: spill_mod.Spill,
    d: *Diagnostic,
    /// Tests: this budget instead of half of what the gauge says.
    budget: ?usize = null,
    /// Tests: the most runs one merge reads.
    fan_in: ?usize = null,
};

/// A run in a temporary file.
const Run = struct {
    offset: u64,
    bytes: u64,
    chunks: u32,
    /// The bytes of its largest chunk.
    largest: u64,
};

/// The level's sort that a thread's sort writes its runs into, and the
/// lock that guards it (design D3 of parallel-sort-and-window).
pub const Host = struct {
    sort: *Sort,
    io: std.Io,
    mutex: *std.Io.Mutex,
};

pub const Sort = struct {
    gpa: std.mem.Allocator,
    /// Types of all columns, hidden keys included, then the position
    /// (owned).
    column_types: []const SqlType,
    /// The query's keys, then the position's (owned).
    keys: []const bound.SortKey,
    /// The leading columns `finish` emits.
    visible: usize,
    /// For top-N: the number of rows to keep. Null keeps every row.
    keep: ?u64,
    storage: std.heap.ArenaAllocator,
    /// Copies of the pushed batches (allocated in `storage`), without
    /// the position column.
    chunks: std.ArrayList([]Vector) = .empty,
    /// Per chunk: its rows' positions.
    positions: std.ArrayList(Pos) = .empty,
    /// Every stored row (full sort, or top-N after a spill), or the heap
    /// (top-N).
    refs: std.ArrayList(Ref) = .empty,
    /// Rows in `chunks`, live or dead.
    stored: usize = 0,
    /// The position of the next pushed batch's first row.
    position: u64 = 0,
    /// Rows came from a spill or from other sorts: never a heap again.
    collected: bool = false,
    /// Storage taken over from other sorts (`adopt`).
    adopted: std.ArrayList(std.heap.ArenaAllocator) = .empty,
    /// Sorts refs on several threads (design D4); null: on this one.
    workers: ?workers_mod.Workers = null,
    /// A thread's sort: runs go into the host's file.
    host: ?*const Host = null,
    /// Null: the sort never spills.
    spilling: ?Spilling = null,
    /// The bytes the held rows may take before they spill; set at the
    /// first push.
    budget: ?usize = null,
    /// The runs written, in `files[current]`, in order.
    runs: std.ArrayList(Run) = .empty,
    files: [2]?TempFile = .{ null, null },
    current: u1 = 0,
    /// The bytes written to `files[current]`.
    end: u64 = 0,
    /// Merge passes made before the last merge (tests).
    passes: usize = 0,
    /// Runs written while rows came in (tests).
    spills: usize = 0,
    /// What a spill writes with, allocated with the budget (at the first
    /// push), so that a spill after a refusal for the limit needs no new
    /// large allocation: the run writer's buffer and a builder whose arena
    /// already holds a batch of rows.
    spill_buffer: []u8 = &.{},
    spill_out: ?Builder = null,

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, keys: []const bound.SortKey, visible: usize, keep: ?u64) error{OutOfMemory}!Sort {
        const all_types = try gpa.alloc(SqlType, column_types.len + 1);
        errdefer gpa.free(all_types);
        @memcpy(all_types[0..column_types.len], column_types);
        all_types[column_types.len] = .bigint;
        const all_keys = try gpa.alloc(bound.SortKey, keys.len + 1);
        @memcpy(all_keys[0..keys.len], keys);
        all_keys[keys.len] = .{ .column = @intCast(column_types.len), .descending = false, .nulls_first = false };
        return .{ .gpa = gpa, .column_types = all_types, .keys = all_keys, .visible = visible, .keep = keep, .storage = .init(gpa) };
    }

    /// The column types without the position.
    pub fn inputTypes(s: *const Sort) []const SqlType {
        return s.column_types[0 .. s.column_types.len - 1];
    }

    /// The query's keys.
    pub fn inputKeys(s: *const Sort) []const bound.SortKey {
        return s.keys[0 .. s.keys.len - 1];
    }

    pub fn deinit(s: *Sort) void {
        s.gpa.free(s.column_types);
        s.gpa.free(s.keys);
        for (s.adopted.items) |*a| a.deinit();
        s.adopted.deinit(s.gpa);
        s.chunks.deinit(s.gpa);
        s.positions.deinit(s.gpa);
        s.refs.deinit(s.gpa);
        s.storage.deinit();
        s.runs.deinit(s.gpa);
        for (&s.files) |*f| if (f.*) |*tf| tf.close();
        s.gpa.free(s.spill_buffer);
        if (s.spill_out) |*b| b.deinit();
    }

    /// Allocates what `spillRun` writes with (see `spill_buffer`).
    fn reserve(s: *Sort) error{OutOfMemory}!void {
        s.spill_buffer = try s.gpa.alloc(u8, spill_mod.buffer_size);
        s.spill_out = Builder.init(s.gpa, s.column_types);
        const b = &s.spill_out.?;
        const a = b.arena.allocator();
        for (s.column_types) |t| _ = try Vector.init(a, t, vector.batch_size);
        // Room for strings and the encoder's scratch.
        _ = try a.alloc(u8, spill_mod.buffer_size);
        b.reset();
    }

    pub fn sink(s: *Sort) Sink {
        return .{ .ctx = s, .push = push };
    }

    /// Whether the rows are kept in a heap (top-N, nothing spilled yet).
    fn heapMode(s: *const Sort) bool {
        return s.keep != null and !s.collected and s.runs.items.len == 0;
    }

    /// Takes the budget (half of what the gauge says, at least
    /// `min_budget`) and what spills write with, if not done yet; null
    /// when the sort does not spill.
    pub fn takeBudget(s: *Sort) error{OutOfMemory}!?usize {
        const sp = s.spilling orelse return null;
        if (s.budget == null) s.budget = sp.budget orelse @max(sp.spill.gauge.available(sp.spill.gauge.ctx) / 2, min_budget);
        if (s.spill_out == null) try s.reserve();
        return s.budget;
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *Sort = @ptrCast(@alignCast(ctx));
        if (batch.len == 0 or s.keep == 0) return .more;
        _ = try s.takeBudget();
        s.add(batch) catch |err| {
            // Refused for the limit: spill, then copy the batch again, once.
            try s.spillOr(err);
            try s.add(batch);
        };
        s.position += batch.len;
        if (s.heapMode() and s.stored > vector.batch_size and s.stored - s.refs.items.len > s.refs.items.len) {
            s.compact() catch |err| try s.spillOr(err);
        }
        if (s.budget) |budget| if (s.refs.items.len > vector.batch_size and s.held() > budget) try s.spillRun();
        return .more;
    }

    /// Copies `batch` and takes its rows; when it fails, no row of the
    /// batch is taken.
    fn add(s: *Sort, batch: *const Batch) error{OutOfMemory}!void {
        const chunk: u32 = @intCast(s.chunks.items.len);
        const copy = try copyRows(s.storage.allocator(), s.inputTypes(), batch.columns[0..s.inputTypes().len], batch.len, null);
        try s.chunks.ensureUnusedCapacity(s.gpa, 1);
        try s.positions.ensureUnusedCapacity(s.gpa, 1);
        s.chunks.appendAssumeCapacity(copy);
        s.positions.appendAssumeCapacity(.{ .base = s.position });
        s.stored += batch.len;
        if (s.keep) |keep| if (s.heapMode()) {
            try s.refs.ensureUnusedCapacity(s.gpa, @intCast(@min(batch.len, keep -| s.refs.items.len)));
            for (0..batch.len) |i| s.offer(keep, .{ .chunk = chunk, .row = @intCast(i) });
            return;
        };
        try s.refs.ensureUnusedCapacity(s.gpa, batch.len);
        for (0..batch.len) |i| s.refs.appendAssumeCapacity(.{ .chunk = chunk, .row = @intCast(i) });
    }

    /// Spills the held rows when `err` is a refusal for the limit and
    /// there are enough of them; otherwise returns `err`.
    fn spillOr(s: *Sort, err: Error) Error!void {
        if (err != error.OutOfMemory) return err;
        const sp = s.spilling orelse return err;
        if (s.refs.items.len <= vector.batch_size) return err;
        // Checked last: it clears the refusal.
        if (!sp.spill.gauge.refused(sp.spill.gauge.ctx)) return err;
        try s.spillRun();
    }

    /// The bytes the held rows take.
    fn held(s: *const Sort) usize {
        var n = s.storage.queryCapacity() + s.refs.capacity * @sizeOf(Ref) + s.chunks.capacity * (@sizeOf([]Vector) + @sizeOf(Pos));
        for (s.adopted.items) |*a| n += a.queryCapacity();
        return n;
    }

    /// Takes over the rows of `p`, a thread's sort whose runs went into
    /// this one's file (design D3); `p` is left empty.
    pub fn adopt(s: *Sort, p: *Sort) error{OutOfMemory}!void {
        if (p.refs.items.len == 0) return;
        // Room first, so that nothing below fails half way.
        try s.chunks.ensureUnusedCapacity(s.gpa, p.chunks.items.len);
        try s.positions.ensureUnusedCapacity(s.gpa, p.positions.items.len);
        try s.refs.ensureUnusedCapacity(s.gpa, p.refs.items.len);
        try s.adopted.ensureUnusedCapacity(s.gpa, p.adopted.items.len + 1);
        const base: u32 = @intCast(s.chunks.items.len);
        s.chunks.appendSliceAssumeCapacity(p.chunks.items);
        s.positions.appendSliceAssumeCapacity(p.positions.items);
        for (p.refs.items) |r| s.refs.appendAssumeCapacity(.{ .chunk = base + r.chunk, .row = r.row });
        s.adopted.appendAssumeCapacity(p.storage);
        s.adopted.appendSliceAssumeCapacity(p.adopted.items);
        p.storage = .init(p.gpa);
        p.adopted.clearRetainingCapacity();
        p.chunks.clearRetainingCapacity();
        p.positions.clearRetainingCapacity();
        p.refs.clearRetainingCapacity();
        s.stored += p.stored;
        p.stored = 0;
        s.collected = true;
    }

    /// Top-N: keeps `r` if it is among the `keep` smallest rows so far.
    /// The heap has room for one more row while it holds fewer than `keep`.
    fn offer(s: *Sort, keep: u64, r: Ref) void {
        const heap = &s.refs;
        if (heap.items.len < keep) {
            heap.appendAssumeCapacity(r);
            var i = heap.items.len - 1;
            while (i > 0) {
                const parent = (i - 1) / 2;
                if (s.order(heap.items[parent], heap.items[i]) != .lt) break;
                std.mem.swap(Ref, &heap.items[parent], &heap.items[i]);
                i = parent;
            }
            return;
        }
        if (s.order(r, heap.items[0]) != .lt) return;
        heap.items[0] = r;
        const n = heap.items.len;
        var i: usize = 0;
        while (true) {
            var largest = i;
            for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |child| {
                if (child < n and s.order(heap.items[child], heap.items[largest]) == .gt) largest = child;
            }
            if (largest == i) break;
            std.mem.swap(Ref, &heap.items[i], &heap.items[largest]);
            i = largest;
        }
    }

    /// Copies the live rows into fresh storage and frees the old one.
    fn compact(s: *Sort) error{OutOfMemory}!void {
        var fresh = std.heap.ArenaAllocator.init(s.gpa);
        errdefer fresh.deinit();
        const live = s.refs.items;
        const columns = try fresh.allocator().alloc(Vector, s.inputTypes().len);
        for (columns, s.inputTypes(), 0..) |*col, t, c| {
            col.* = try Vector.init(fresh.allocator(), t, @intCast(live.len));
            for (live, 0..) |r, i| try col.set(fresh.allocator(), @intCast(i), s.chunks.items[r.chunk][c].get(r.row));
        }
        const rows = try fresh.allocator().alloc(u64, live.len);
        for (rows, live) |*p, r| p.* = s.positionOf(r);
        s.chunks.clearRetainingCapacity();
        s.positions.clearRetainingCapacity();
        try s.chunks.append(s.gpa, columns);
        try s.positions.append(s.gpa, .{ .rows = rows });
        for (live, 0..) |*r, i| r.* = .{ .chunk = 0, .row = @intCast(i) };
        s.stored = live.len;
        s.storage.deinit();
        s.storage = fresh;
    }

    /// The held rows, sorted, cut to `keep`.
    fn sortedRefs(s: *Sort) []const Ref {
        const ctx: *const Sort = s;
        if (s.workers) |wk| {
            // A refused buffer is no failure: it sorted on this thread.
            if (wk.sort(s.gpa, Ref, s.refs.items, ctx, lessThan)) if (s.spilling) |sp| {
                _ = sp.spill.gauge.refused(sp.spill.gauge.ctx);
            };
        } else std.sort.pdq(Ref, s.refs.items, ctx, lessThan);
        const n = if (s.keep) |k| @min(s.refs.items.len, k) else s.refs.items.len;
        return s.refs.items[0..n];
    }

    /// The temporary file `i`, created on first use; failures go to `d`.
    fn file(s: *Sort, i: u1, d: *Diagnostic) Error!*TempFile {
        if (s.files[i] == null) {
            const sp = &s.spilling.?;
            s.files[i] = try TempFile.open(sp.io, sp.spill, d);
        }
        return &s.files[i].?;
    }

    /// Writes the held rows as a run (into the host's file, under its
    /// lock, for a thread's sort) and frees them.
    fn spillRun(s: *Sort) Error!void {
        const refs = s.sortedRefs();
        if (s.host) |h| {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            try h.sort.writeRun(s, refs);
            _ = test_host_runs.fetchAdd(1, .monotonic);
        } else try s.writeRun(s, refs);
        s.spills += 1;
        s.collected = true;
        // Everything is freed: the refs take a third of a row of one
        // BIGINT, and the merge after the last run needs the memory.
        s.refs.clearAndFree(s.gpa);
        s.chunks.clearAndFree(s.gpa);
        s.positions.clearAndFree(s.gpa);
        s.stored = 0;
        _ = s.storage.reset(.free_all);
        for (s.adopted.items) |*a| a.deinit();
        s.adopted.clearAndFree(s.gpa);
    }

    /// Writes rows `refs` of `from` as a run at the end of this sort's
    /// current file; failures go to `from`'s diagnostic.
    fn writeRun(s: *Sort, from: *Sort, refs: []const Ref) Error!void {
        const d = from.spilling.?.d;
        const f = try s.file(s.current, d);
        var w = RunWriter.over(from, f, s.end, from.spill_buffer);
        const out = &from.spill_out.?;
        defer out.reset();
        for (refs) |r| {
            try out.addPositioned(from.chunks.items[r.chunk], r.row, from.positionOf(r));
            if (out.len == vector.batch_size) try w.chunk(out);
        }
        if (out.len > 0) try w.chunk(out);
        const run = try w.finish();
        try s.runs.append(s.gpa, run);
        s.end = run.offset + run.bytes;
        try f.grow(s.end, d);
    }

    /// Orders the rows and pushes them downstream; stops when it says so.
    pub fn finish(s: *Sort, downstream: Sink) Error!void {
        if (s.runs.items.len > 0) return s.mergeRuns(downstream);
        const sorted = s.sortedRefs();
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        var start: usize = 0;
        while (start < sorted.len) {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const refs = sorted[start..@min(sorted.len, start + vector.batch_size)];
            const n: u32 = @intCast(refs.len);
            const columns = try a.alloc(Vector, s.visible);
            for (columns, s.column_types[0..s.visible], 0..) |*col, t, c| {
                col.* = try Vector.init(a, t, n);
                for (refs, 0..) |r, i| try col.set(a, @intCast(i), s.chunks.items[r.chunk][c].get(r.row));
            }
            const batch: Batch = .{ .len = n, .columns = columns };
            if (try downstream.send(&batch) == .stop) return;
            start += refs.len;
        }
    }

    /// The most runs one merge reads: as many cursors as the budget holds,
    /// at least 2.
    fn fanIn(s: *const Sort) usize {
        const sp = s.spilling.?;
        if (sp.fan_in) |f| return @max(f, 2);
        var largest: u64 = 0;
        for (s.runs.items) |r| largest = @max(largest, r.largest);
        const per_cursor = 2 * largest + spill_mod.buffer_size;
        return @max(2, (s.budget orelse min_budget) / @max(per_cursor, 1));
    }

    /// `finish` after spills (design D6 of sort-spills).
    fn mergeRuns(s: *Sort, downstream: Sink) Error!void {
        if (s.refs.items.len > 0) try s.spillRun();
        const fan_in = s.fanIn();
        while (s.runs.items.len > fan_in) try s.mergePass(fan_in);
        var cursors: Cursors = try .init(s, s.runs.items);
        defer cursors.deinit();
        var out: Builder = .init(s.gpa, s.column_types[0..s.visible]);
        defer out.deinit();
        var left = s.keep orelse std.math.maxInt(u64);
        while (left > 0) : (left -= 1) {
            const c = cursors.min() orelse break;
            try out.add(c.columns(), c.row());
            try cursors.advance();
            if (out.len == vector.batch_size) {
                if (try downstream.send(&out.batch()) == .stop) return;
                out.reset();
            }
        }
        if (out.len > 0) _ = try downstream.send(&out.batch());
    }

    /// Merges the runs in groups of `fan_in` into runs in the other file,
    /// then empties the file they were in.
    fn mergePass(s: *Sort, fan_in: usize) Error!void {
        const to: u1 = 1 - s.current;
        const f = try s.file(to, s.spilling.?.d);
        var merged: std.ArrayList(Run) = .empty;
        defer merged.deinit(s.gpa);
        var end: u64 = 0;
        var i: usize = 0;
        while (i < s.runs.items.len) : (i += fan_in) {
            const group = s.runs.items[i..@min(s.runs.items.len, i + fan_in)];
            var cursors: Cursors = try .init(s, group);
            defer cursors.deinit();
            var w = try RunWriter.init(s, f, end);
            defer w.deinit();
            var out: Builder = .init(s.gpa, s.column_types);
            defer out.deinit();
            var left = s.keep orelse std.math.maxInt(u64);
            while (left > 0) : (left -= 1) {
                const c = cursors.min() orelse break;
                try out.add(c.columns(), c.row());
                try cursors.advance();
                if (out.len == vector.batch_size) try w.chunk(&out);
            }
            if (out.len > 0) try w.chunk(&out);
            const run = try w.finish();
            try merged.append(s.gpa, run);
            end = run.offset + run.bytes;
            try f.grow(end, s.spilling.?.d);
        }
        const sp = &s.spilling.?;
        try s.files[s.current].?.truncate(sp.spill.dir, sp.d);
        s.runs.clearRetainingCapacity();
        try s.runs.appendSlice(s.gpa, merged.items);
        s.current = to;
        s.end = end;
        s.passes += 1;
    }

    fn lessThan(s: *const Sort, x: Ref, y: Ref) bool {
        return s.order(x, y) == .lt;
    }

    fn order(s: *const Sort, x: Ref, y: Ref) std.math.Order {
        const ord = orderRows(s.inputKeys(), s.chunks.items[x.chunk], x.row, s.chunks.items[y.chunk], y.row);
        if (ord != .eq) return ord;
        return std.math.order(s.positionOf(x), s.positionOf(y));
    }

    /// The position of a held row.
    fn positionOf(s: *const Sort, r: Ref) u64 {
        return switch (s.positions.items[r.chunk]) {
            .base => |b| b + r.row,
            .rows => |rows| rows[r.row],
        };
    }
};

/// The order of row `i` of `a` and row `j` of `b` by `keys`.
pub fn orderRows(keys: []const bound.SortKey, a_columns: []const Vector, i: u32, b_columns: []const Vector, j: u32) std.math.Order {
    for (keys) |k| {
        const a = &a_columns[k.column];
        const b = &b_columns[k.column];
        const av = a.isValid(i);
        const bv = b.isValid(j);
        if (!av or !bv) {
            if (av == bv) continue;
            // One NULL: it goes first only with NULLS FIRST.
            return if (!av == k.nulls_first) .lt else .gt;
        }
        var ord = orderAt(a, i, b, j);
        if (k.descending) ord = ord.invert();
        if (ord != .eq) return ord;
    }
    return .eq;
}

/// Rows collected into vectors of up to `batch_size` rows.
const Builder = struct {
    arena: std.heap.ArenaAllocator,
    column_types: []const SqlType,
    columns: []Vector = &.{},
    len: u32 = 0,

    fn init(gpa: std.mem.Allocator, column_types: []const SqlType) Builder {
        return .{ .arena = .init(gpa), .column_types = column_types };
    }

    fn deinit(b: *Builder) void {
        b.arena.deinit();
    }

    /// Appends row `row` of `from` (its first columns).
    fn add(b: *Builder, from: []const Vector, row: u32) error{OutOfMemory}!void {
        const a = b.arena.allocator();
        if (b.len == 0) {
            b.columns = try a.alloc(Vector, b.column_types.len);
            for (b.columns, b.column_types) |*col, t| col.* = try Vector.init(a, t, vector.batch_size);
        }
        for (b.columns, from[0..b.columns.len]) |*col, *src| try col.set(a, b.len, src.get(row));
        b.len += 1;
    }

    /// Appends row `row` of `from`, held columns without the position,
    /// then `position` as the last column.
    fn addPositioned(b: *Builder, from: []const Vector, row: u32, position: u64) error{OutOfMemory}!void {
        const a = b.arena.allocator();
        if (b.len == 0) {
            b.columns = try a.alloc(Vector, b.column_types.len);
            for (b.columns, b.column_types) |*col, t| col.* = try Vector.init(a, t, vector.batch_size);
        }
        const n = b.columns.len - 1;
        for (b.columns[0..n], from[0..n]) |*col, *src| try col.set(a, b.len, src.get(row));
        b.columns[n].data.i64[b.len] = @intCast(position);
        b.columns[n].setValid(b.len, true);
        b.len += 1;
    }

    fn batch(b: *const Builder) Batch {
        return .{ .len = b.len, .columns = b.columns };
    }

    fn reset(b: *Builder) void {
        _ = b.arena.reset(.retain_capacity);
        b.columns = &.{};
        b.len = 0;
    }
};

/// Writes one run at the end of a temporary file.
const RunWriter = struct {
    s: *Sort,
    buffer: []u8,
    fw: std.Io.File.Writer,
    run: Run,

    /// Whether `deinit` frees `buffer`.
    owned: bool = true,

    fn init(s: *Sort, f: *const TempFile, at: u64) Error!RunWriter {
        const buffer = try s.gpa.alloc(u8, spill_mod.buffer_size);
        var w = over(s, f, at, buffer);
        w.owned = true;
        return w;
    }

    /// A writer over `buffer`, which stays the caller's unless `init`
    /// allocated it.
    fn over(s: *Sort, f: *const TempFile, at: u64, buffer: []u8) RunWriter {
        return .{ .s = s, .buffer = buffer, .owned = false, .fw = f.writer(buffer, at), .run = .{ .offset = at, .bytes = 0, .chunks = 0, .largest = 0 } };
    }

    fn deinit(w: *RunWriter) void {
        if (w.owned) w.s.gpa.free(w.buffer);
    }

    /// Writes the builder's rows as a chunk and empties it.
    fn chunk(w: *RunWriter, out: *Builder) Error!void {
        var e: encoding.Encoder = .{ .w = &w.fw.interface, .checksum = false };
        e.chunk(out.arena.allocator(), out.columns, 0, out.len) catch |err| return w.fail(err);
        w.run.bytes += e.len;
        w.run.chunks += 1;
        w.run.largest = @max(w.run.largest, e.len);
        out.reset();
    }

    fn finish(w: *RunWriter) Error!Run {
        w.fw.interface.flush() catch |err| return w.fail(err);
        return w.run;
    }

    fn fail(w: *RunWriter, err: anyerror) Error {
        const sp = &w.s.spilling.?;
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => spill_mod.fail(sp.d, sp.spill.dir, w.fw.err orelse error.InputOutput),
            else => sp.d.fail(.internal, "cannot write a sorted run: {s}", .{@errorName(err)}),
        };
    }
};

/// One run being read: its current chunk and row.
const Cursor = struct {
    arena: std.heap.ArenaAllocator,
    reader: std.Io.File.Reader,
    decoder: encoding.Decoder,
    /// Chunks not read yet.
    chunks: u32,
    current: Batch = .{ .len = 0, .columns = &.{} },
    at: u32 = 0,

    fn columns(c: *const Cursor) []const Vector {
        return c.current.columns;
    }

    fn row(c: *const Cursor) u32 {
        return c.at;
    }
};

/// The cursors of a merge and a min-heap of those with rows left.
const Cursors = struct {
    s: *Sort,
    list: []Cursor,
    heap: []u32,
    len: usize = 0,
    buffers: std.heap.ArenaAllocator,

    /// Cursors over `runs` (in the current file).
    fn init(s: *Sort, runs: []const Run) Error!Cursors {
        const n = runs.len;
        var c: Cursors = .{ .s = s, .list = try s.gpa.alloc(Cursor, n), .heap = &.{}, .buffers = .init(s.gpa) };
        var made: usize = 0;
        errdefer {
            for (c.list[0..made]) |*x| x.arena.deinit();
            s.gpa.free(c.list);
            c.buffers.deinit();
        }
        c.heap = try c.buffers.allocator().alloc(u32, n);
        const f = &s.files[s.current].?;
        for (c.list, runs, 0..) |*x, run, i| {
            const buffer = try c.buffers.allocator().alloc(u8, spill_mod.buffer_size);
            x.* = .{ .arena = .init(s.gpa), .reader = f.reader(buffer, run.offset), .decoder = undefined, .chunks = run.chunks };
            x.decoder = .{ .r = &x.reader.interface, .remaining = run.bytes };
            made += 1;
            if (try c.load(x)) c.insert(@intCast(i));
        }
        return c;
    }

    fn deinit(c: *Cursors) void {
        for (c.list) |*x| x.arena.deinit();
        c.s.gpa.free(c.list);
        c.buffers.deinit();
    }

    /// Moves `x` to its next row; false at its end.
    fn load(c: *Cursors, x: *Cursor) Error!bool {
        if (x.current.len > 0 and x.at + 1 < x.current.len) {
            x.at += 1;
            return true;
        }
        if (x.chunks == 0) return false;
        x.chunks -= 1;
        _ = x.arena.reset(.retain_capacity);
        const sp = &c.s.spilling.?;
        x.current = x.decoder.chunk(x.arena.allocator(), c.s.column_types, vector.batch_size) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => spill_mod.fail(sp.d, sp.spill.dir, x.reader.err orelse error.InputOutput),
            error.Damaged => sp.d.fail(.internal, "a sorted run read back is damaged", .{}),
        };
        x.at = 0;
        // Runs hold no empty chunks.
        if (x.current.len == 0) return sp.d.fail(.internal, "a sorted run read back is damaged", .{});
        return true;
    }

    fn less(c: *const Cursors, i: u32, j: u32) bool {
        const x = &c.list[i];
        const y = &c.list[j];
        return orderRows(c.s.keys, x.columns(), x.row(), y.columns(), y.row()) == .lt;
    }

    fn insert(c: *Cursors, i: u32) void {
        c.heap[c.len] = i;
        var k = c.len;
        c.len += 1;
        while (k > 0) {
            const parent = (k - 1) / 2;
            if (!c.less(c.heap[k], c.heap[parent])) break;
            std.mem.swap(u32, &c.heap[k], &c.heap[parent]);
            k = parent;
        }
    }

    fn siftDown(c: *Cursors) void {
        var k: usize = 0;
        while (true) {
            var smallest = k;
            for ([_]usize{ 2 * k + 1, 2 * k + 2 }) |child| {
                if (child < c.len and c.less(c.heap[child], c.heap[smallest])) smallest = child;
            }
            if (smallest == k) break;
            std.mem.swap(u32, &c.heap[k], &c.heap[smallest]);
            k = smallest;
        }
    }

    /// The cursor with the smallest row, if any is left.
    fn min(c: *const Cursors) ?*const Cursor {
        return if (c.len == 0) null else &c.list[c.heap[0]];
    }

    /// Moves the smallest cursor on.
    fn advance(c: *Cursors) Error!void {
        const top = c.heap[0];
        if (!try c.load(&c.list[top])) {
            c.len -= 1;
            c.heap[0] = c.heap[c.len];
        }
        if (c.len > 0) c.siftDown();
    }
};

/// The order of two non-NULL values of the same type, as `<` orders them.
pub fn orderAt(a: *const Vector, i: u32, b: *const Vector, j: u32) std.math.Order {
    const x = if (a.constant) 0 else i;
    const y = if (b.constant) 0 else j;
    return switch (a.data) {
        .none => .eq,
        .boolean => |d| std.math.order(d[x], b.data.boolean[y]),
        .i8 => |d| std.math.order(d[x], b.data.i8[y]),
        .i16 => |d| std.math.order(d[x], b.data.i16[y]),
        .i32 => |d| std.math.order(d[x], b.data.i32[y]),
        .i64 => |d| std.math.order(d[x], b.data.i64[y]),
        .i128 => |d| std.math.order(d[x], b.data.i128[y]),
        .f32 => |d| eval.orderDouble(d[x], b.data.f32[y]),
        .f64 => |d| eval.orderDouble(d[x], b.data.f64[y]),
        .string => |d| d[x].order(&b.data.string[y]),
        .interval => |d| types.interval.compare(d[x], b.data.interval[y]),
        .list, .@"struct" => types.value.order(a.type, a.get(i), b.get(j)),
    };
}

/// Flat copies of the first `len` rows of `columns` (or the rows `sel`
/// lists), long strings copied into `a`.
pub fn copyRows(a: std.mem.Allocator, column_types: []const SqlType, columns: []const Vector, len: u32, sel: ?[]const u16) error{OutOfMemory}![]Vector {
    const out = try a.alloc(Vector, columns.len);
    for (out, columns, column_types) |*dst, *src, t| {
        dst.* = try Vector.init(a, t, len);
        for (0..len) |ii| {
            const i: u32 = @intCast(ii);
            const from: u32 = if (sel) |s| s[i] else i;
            try dst.set(a, i, src.get(from));
        }
    }
    return out;
}

// Tests

const testing = std.testing;
const Value = types.Value;

/// Collects pushed rows as values (copied).
const Collect = struct {
    a: std.mem.Allocator,
    rows: std.ArrayList([]Value) = .empty,
    batches: usize = 0,
    stop_after: ?usize = null,

    fn sink(c: *Collect) Sink {
        return .{ .ctx = c, .push = pushRows };
    }

    fn pushRows(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        if (batch.len > vector.batch_size) return error.Sql;
        c.batches += 1;
        for (0..batch.len) |ii| {
            const row = try c.a.alloc(Value, batch.columns.len);
            for (row, batch.columns) |*v, *col| {
                v.* = col.get(@intCast(ii));
                if (v.* == .varchar) v.* = .{ .varchar = try c.a.dupe(u8, v.varchar) };
            }
            try c.rows.append(c.a, row);
        }
        if (c.stop_after) |n| if (c.batches >= n) return .stop;
        return .more;
    }
};

const test_types = [_]SqlType{ .bigint, .integer, .double, .varchar, .boolean, types.sql_type.decimal(30, 2), types.sql_type.decimal(10, 2), .tinyint, .smallint, .real };

/// A row of every test type from a seed; about one value in eight NULL,
/// few distinct values so that keys tie.
fn testRow(r: std.Random, out: []Value) void {
    const strings = [_][]const u8{ "a", "B", "ä", "a string longer than twelve", "a string longer than twelve!", "", "10", "9" };
    const doubles = [_]f64{ -1.5, -0.0, 0.0, 2.25, std.math.nan(f64), 1e300, -std.math.inf(f64) };
    for (out, 0..) |*v, c| {
        if (r.uintLessThan(u8, 8) == 0) {
            v.* = .null;
            continue;
        }
        v.* = switch (c) {
            0 => .{ .int = r.intRangeAtMost(i64, -50, 50) * 1_000_000_007 },
            1 => .{ .int = r.intRangeAtMost(i32, -20, 20) },
            2 => .{ .double = doubles[r.uintLessThan(usize, doubles.len)] },
            3 => .{ .varchar = strings[r.uintLessThan(usize, strings.len)] },
            4 => .{ .boolean = r.boolean() },
            5 => .{ .decimal = @as(i128, r.intRangeAtMost(i64, -100, 100)) * 10_000_000_000_000_000_000 },
            6 => .{ .decimal = r.intRangeAtMost(i64, -300, 300) },
            7 => .{ .int = r.intRangeAtMost(i8, -128, 127) },
            8 => .{ .int = r.intRangeAtMost(i16, -32768, 32767) },
            // REAL values (exact in f64), NaN and signed zeros included.
            else => .{ .double = @as(f32, @floatCast(doubles[r.uintLessThan(usize, doubles.len - 2)])) },
        };
    }
}

/// The reference order of two non-NULL values of one type.
fn refOrder(x: Value, y: Value) std.math.Order {
    return switch (x) {
        .int => |i| std.math.order(i, y.int),
        .decimal => |i| std.math.order(i, y.decimal),
        .double => |d| eval.orderDouble(d, y.double),
        .varchar => |s| std.mem.order(u8, s, y.varchar),
        .boolean => |b| std.math.order(@intFromBool(b), @intFromBool(y.boolean)),
        .interval => |i| types.interval.compare(i, y.interval),
        .null, .list, .@"struct" => .eq,
    };
}

fn refCompare(keys: []const bound.SortKey, x: []const Value, y: []const Value) std.math.Order {
    for (keys) |k| {
        const a = x[k.column];
        const b = y[k.column];
        if (a == .null or b == .null) {
            if (a == .null and b == .null) continue;
            return if ((a == .null) == k.nulls_first) .lt else .gt;
        }
        var ord = refOrder(a, b);
        if (k.descending) ord = ord.invert();
        if (ord != .eq) return ord;
    }
    return .eq;
}

/// Pushes `rows` random rows in batches of varying size into `s`.
fn feed(a: std.mem.Allocator, s: *Sort, seed: u64, rows: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var left = rows;
    while (left > 0) {
        const n: u32 = @intCast(@min(left, r.intRangeAtMost(usize, 1, vector.batch_size)));
        const columns = try a.alloc(Vector, test_types.len);
        for (columns, test_types) |*col, t| col.* = try Vector.init(a, t, n);
        const row = try a.alloc(Value, test_types.len);
        for (0..n) |i| {
            testRow(r, row);
            for (columns, row) |*col, v| try col.set(a, @intCast(i), v);
        }
        const batch: Batch = .{ .len = n, .columns = columns };
        try testing.expectEqual(Flow.more, try s.sink().send(&batch));
        left -= n;
    }
}

test "full sort over several batches: every type, both directions, NULL placement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 3 * vector.batch_size + 17;
    for (0..test_types.len) |c| {
        for ([_]bool{ false, true }) |descending| {
            for ([_]bool{ false, true }) |nulls_first| {
                // The key column, then the first column as a tie breaker.
                const keys = [_]bound.SortKey{
                    .{ .column = @intCast(c), .descending = descending, .nulls_first = nulls_first },
                    .{ .column = 0, .descending = !descending, .nulls_first = !nulls_first },
                };
                var s = try Sort.init(testing.allocator, &test_types, &keys, test_types.len, null);
                defer s.deinit();
                try feed(a, &s, c, rows);
                var out: Collect = .{ .a = a };
                try s.finish(out.sink());
                try testing.expectEqual(rows, out.rows.items.len);
                try testing.expectEqual((rows + vector.batch_size - 1) / vector.batch_size, out.batches);
                for (out.rows.items[1..], 0..) |row, i| {
                    try testing.expect(refCompare(&keys, out.rows.items[i], row) != .gt);
                }
            }
        }
    }
}

test "hidden columns are dropped and stop is honored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{.{ .column = 6, .descending = false, .nulls_first = false }};
    var s = try Sort.init(testing.allocator, &test_types, &keys, 2, null);
    defer s.deinit();
    try feed(a, &s, 99, 2 * vector.batch_size + 1);
    var out: Collect = .{ .a = a, .stop_after = 1 };
    try s.finish(out.sink());
    try testing.expectEqual(1, out.batches);
    try testing.expectEqual(2, out.rows.items[0].len);
}

test "the output width: hidden keys dropped, or kept in sorted order for DISTINCT ON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{.{ .column = 6, .descending = true, .nulls_first = false }};
    for ([_]usize{ 2, test_types.len }) |width| {
        var s = try Sort.init(testing.allocator, &test_types, &keys, width, null);
        defer s.deinit();
        try feed(a, &s, 99, vector.batch_size + 5);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try testing.expectEqual(vector.batch_size + 5, out.rows.items.len);
        for (out.rows.items) |row| try testing.expectEqual(width, row.len);
        if (width == test_types.len) {
            for (out.rows.items[1..], 0..) |row, i| try testing.expect(refCompare(&keys, out.rows.items[i], row) != .gt);
        }
    }
}

test "top-N equals the first rows of the full sort, with ties and NULLs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 4 * vector.batch_size + 3;
    // Few distinct values in columns 1 and 4: many ties.
    const keys = [_]bound.SortKey{
        .{ .column = 4, .descending = true, .nulls_first = true },
        .{ .column = 1, .descending = false, .nulls_first = false },
    };
    for ([_]u64{ 0, 1, 7, 100, vector.batch_size + 5, rows + 10 }) |keep| {
        var full = try Sort.init(testing.allocator, &test_types, &keys, test_types.len, null);
        defer full.deinit();
        try feed(a, &full, 5, rows);
        var all: Collect = .{ .a = a };
        try full.finish(all.sink());

        var top = try Sort.init(testing.allocator, &test_types, &keys, test_types.len, keep);
        defer top.deinit();
        try feed(a, &top, 5, rows);
        // Compaction keeps storage near the budget.
        try testing.expect(top.stored <= @max(2 * keep, vector.batch_size + keep) + vector.batch_size);
        var some: Collect = .{ .a = a };
        try top.finish(some.sink());

        const expect = @min(keep, rows);
        try testing.expectEqual(expect, some.rows.items.len);
        // Ties may come in any order: compare the keys.
        for (some.rows.items, all.rows.items[0..expect]) |x, y| {
            try testing.expectEqual(std.math.Order.eq, refCompare(&keys, x, y));
        }
    }
}

// Tests of spilling (design D10 of sort-spills)

/// An allocator with a limit that also serves as the gauge.
const Limited = struct {
    used: usize = 0,
    limit: usize = std.math.maxInt(usize),
    refusal: bool = false,
    /// Set: a refusal lowers the limit to this much above what is used,
    /// as a refused allocation may leave next to no room under a real
    /// limit (how much depends on the platform's allocator), until frees
    /// bring the use below half of it (a spill freed the held rows).
    slack: ?usize = null,
    /// The limit before a refusal lowered it.
    lowered_from: ?usize = null,

    fn allocator(l: *Limited) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn reserve(l: *Limited, n: usize) bool {
        if (n > l.limit -| l.used) {
            l.refusal = true;
            if (l.slack) |slack| {
                if (l.lowered_from == null) l.lowered_from = l.limit;
                l.limit = l.used + slack;
            }
            return false;
        }
        l.used += n;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (!l.reserve(len)) return null;
        return testing.allocator.rawAlloc(len, alignment, ret_addr) orelse {
            l.used -= len;
            return null;
        };
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (!l.reserve(grow)) return false;
        if (!testing.allocator.rawResize(memory, alignment, new_len, ret_addr)) {
            l.used -= grow;
            return false;
        }
        l.used -= memory.len -| new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (!l.reserve(grow)) return null;
        const p = testing.allocator.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            l.used -= grow;
            return null;
        };
        l.used -= memory.len -| new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        testing.allocator.rawFree(memory, alignment, ret_addr);
        l.used -= memory.len;
        if (l.lowered_from) |limit| if (l.used < l.limit / 2) {
            l.limit = limit;
            l.lowered_from = null;
        };
    }

    fn available(ctx: *anyopaque) usize {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        return l.limit -| l.used;
    }

    fn refused(ctx: *anyopaque) bool {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        defer l.refusal = false;
        return l.refusal;
    }
};

/// A temporary directory, a diagnostic and a limited allocator.
const SpillTest = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    dir: []const u8,
    d: Diagnostic,
    limited: Limited = .{},

    /// Call `setUp` on the result at its final address.
    fn init() SpillTest {
        return .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .dir = undefined, .d = undefined };
    }

    fn setUp(t: *SpillTest) !void {
        t.dir = try spill_mod.testPath(t.arena.allocator(), &t.tmp, "spill");
        t.d = .{ .arena = t.arena.allocator() };
    }

    fn deinit(t: *SpillTest) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }

    fn spilling(t: *SpillTest, budget: ?usize, fan_in: ?usize) Spilling {
        return .{
            .io = testing.io,
            .spill = .{ .dir = t.dir, .gauge = .{ .ctx = &t.limited, .available = Limited.available, .refused = Limited.refused } },
            .d = &t.d,
            .budget = budget,
            .fan_in = fan_in,
        };
    }

    /// A sort over the test types that spills whenever it holds more than
    /// a batch (or as `budget` says).
    fn sort(t: *SpillTest, keys: []const bound.SortKey, visible: usize, keep: ?u64, budget: ?usize, fan_in: ?usize) !Sort {
        var s = try Sort.init(t.limited.allocator(), &test_types, keys, visible, keep);
        s.spilling = t.spilling(budget, fan_in);
        return s;
    }
};

/// The rows of an in-memory full sort of `rows` rows of `seed`.
fn inMemory(a: std.mem.Allocator, keys: []const bound.SortKey, seed: u64, rows: usize, keep: ?u64) !Collect {
    var s = try Sort.init(testing.allocator, &test_types, keys, test_types.len, keep);
    defer s.deinit();
    try feed(a, &s, seed, rows);
    var out: Collect = .{ .a = a };
    try s.finish(out.sink());
    return out;
}

/// Same rows count, every row's keys equal to the other's.
fn expectSameKeys(keys: []const bound.SortKey, want: []const []Value, got: []const []Value) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, y| try testing.expectEqual(std.math.Order.eq, refCompare(keys, x, y));
}

test "a spilled sort equals the in-memory sort: every type, both directions, NULL placement" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 5 * vector.batch_size + 17;
    for (0..test_types.len) |c| {
        for ([_]bool{ false, true }) |descending| {
            for ([_]bool{ false, true }) |nulls_first| {
                const keys = [_]bound.SortKey{
                    .{ .column = @intCast(c), .descending = descending, .nulls_first = nulls_first },
                    .{ .column = 0, .descending = !descending, .nulls_first = !nulls_first },
                };
                const want = try inMemory(a, &keys, c, rows, null);
                var s = try t.sort(&keys, test_types.len, null, 1, null);
                defer s.deinit();
                try feed(a, &s, c, rows);
                try testing.expect(s.spills >= 2);
                // The files have no names.
                try testing.expectEqual(0, try spill_mod.testEntries(t.dir));
                var out: Collect = .{ .a = a };
                try s.finish(out.sink());
                try testing.expectEqual((rows + vector.batch_size - 1) / vector.batch_size, out.batches);
                try expectSameKeys(&keys, want.rows.items, out.rows.items);
            }
        }
    }
    try testing.expectEqual(0, t.limited.used);
    try testing.expectEqual(0, try spill_mod.testEntries(t.dir));
}

test "a spilled top-N equals the first rows of the full sort" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 6 * vector.batch_size + 3;
    const keys = [_]bound.SortKey{
        .{ .column = 4, .descending = true, .nulls_first = true },
        .{ .column = 1, .descending = false, .nulls_first = false },
    };
    const all = try inMemory(a, &keys, 5, rows, null);
    for ([_]u64{ 0, 1, 7, 100, vector.batch_size + 5, 3 * vector.batch_size, rows + 10 }) |keep| {
        var s = try t.sort(&keys, test_types.len, keep, 1, null);
        defer s.deinit();
        try feed(a, &s, 5, rows);
        // A heap of no more than a batch never spills.
        if (keep > vector.batch_size) try testing.expect(s.spills > 0) else try testing.expectEqual(0, s.spills);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        const expect = @min(keep, rows);
        try expectSameKeys(&keys, all.rows.items[0..expect], out.rows.items);
    }
}

test "a spilled sort: hidden columns dropped, stop honored during the merge" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{ .{ .column = 1, .descending = false, .nulls_first = false }, .{ .column = 6, .descending = true, .nulls_first = false } };
    const rows = 4 * vector.batch_size + 1;
    {
        var s = try t.sort(&keys, 2, null, 1, null);
        defer s.deinit();
        try feed(a, &s, 99, rows);
        try testing.expect(s.spills > 0);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try testing.expectEqual(rows, out.rows.items.len);
        for (out.rows.items) |row| try testing.expectEqual(2, row.len);
        const first = [_]bound.SortKey{keys[0]};
        for (out.rows.items[1..], 0..) |row, i| try testing.expect(refCompare(&first, out.rows.items[i], row) != .gt);
    }
    {
        var s = try t.sort(&keys, 2, null, 1, null);
        defer s.deinit();
        try feed(a, &s, 99, rows);
        var out: Collect = .{ .a = a, .stop_after = 1 };
        try s.finish(out.sink());
        try testing.expectEqual(1, out.batches);
    }
    try testing.expectEqual(0, t.limited.used);
}

test "a merge in several passes over two files" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{ .{ .column = 3, .descending = false, .nulls_first = true }, .{ .column = 0, .descending = true, .nulls_first = false } };
    const rows = 12 * vector.batch_size + 99;
    const want = try inMemory(a, &keys, 7, rows, null);
    for ([_]?u64{ null, 5 * vector.batch_size }) |keep| {
        var s = try t.sort(&keys, test_types.len, keep, 1, 2);
        defer s.deinit();
        try feed(a, &s, 7, rows);
        try testing.expect(s.spills >= 5);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try testing.expect(s.passes >= 2);
        try testing.expect(s.files[0] != null and s.files[1] != null);
        try expectSameKeys(&keys, want.rows.items[0..@min(keep orelse rows, rows)], out.rows.items);
        try testing.expectEqual(0, try spill_mod.testEntries(t.dir));
    }
}

test "a refusal for the limit spills and copies the batch again" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const keys = [_]bound.SortKey{.{ .column = 0, .descending = false, .nulls_first = false }};
    const rows = 20 * vector.batch_size;
    const want = try inMemory(a, &keys, 3, rows, null);
    {
        // No budget: only refusals spill, with next to no room left after
        // the refusal: the spill needs no new large allocation.
        t.limited.limit = 2 << 20;
        t.limited.slack = 4 << 10;
        defer t.limited.slack = null;
        var s = try t.sort(&keys, test_types.len, null, std.math.maxInt(usize), 2);
        defer s.deinit();
        try feed(a, &s, 3, rows);
        try testing.expect(s.spills > 0);
        // A successful retry clears the refusal.
        try testing.expect(!t.limited.refusal);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try expectSameKeys(&keys, want.rows.items, out.rows.items);
    }
    {
        // A refusal with no more than a batch held fails, and keeps the
        // refusal for the session to report.
        t.limited.limit = 64 << 10;
        var s = try t.sort(&keys, test_types.len, null, std.math.maxInt(usize), null);
        defer s.deinit();
        try testing.expectError(error.OutOfMemory, feed(a, &s, 3, rows));
        try testing.expectEqual(0, s.spills);
        try testing.expect(t.limited.refusal);
    }
    {
        // Without spilling, a refusal fails as before.
        t.limited.limit = 2 << 20;
        t.limited.refusal = false;
        var s = try Sort.init(t.limited.allocator(), &test_types, &keys, test_types.len, null);
        defer s.deinit();
        try testing.expectError(error.OutOfMemory, feed(a, &s, 3, rows));
    }
}

test "an unusable temporary directory fails with io" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "x" });
    t.dir = try spill_mod.testPath(t.arena.allocator(), &t.tmp, "file/sub");
    const keys = [_]bound.SortKey{.{ .column = 0, .descending = false, .nulls_first = false }};
    var s = try t.sort(&keys, test_types.len, null, 1, null);
    defer s.deinit();
    try testing.expectError(error.Sql, feed(a, &s, 3, 3 * vector.batch_size));
    try testing.expectEqual(types.Category.io, t.d.category);
    try testing.expect(std.mem.indexOf(u8, t.d.message, "temp_directory") != null);
}

/// A list value over `elements`.
fn testList(elements: *const []const Value) Value {
    return .{ .list = .{ .ctx = @ptrCast(elements), .get = struct {
        fn get(ctx: *const anyopaque, i: u32) Value {
            const e: *const []const Value = @ptrCast(@alignCast(ctx));
            return e.*[i];
        }
    }.get, .offset = 0, .len = @intCast(elements.len) } };
}

/// A struct value of `fields`.
fn testStruct(fields: *const []const Value) Value {
    return .{ .@"struct" = .{ .ctx = @ptrCast(fields), .get = struct {
        fn get(ctx: *const anyopaque, f: u32, _: u32) Value {
            const e: *const []const Value = @ptrCast(@alignCast(ctx));
            return e.*[f];
        }
    }.get, .row = 0 } };
}

/// Each pushed row's columns `keys` as text.
const Texts = struct {
    a: std.mem.Allocator,
    column_types: []const SqlType,
    rows: std.ArrayList([]const u8) = .empty,

    fn sink(c: *Texts) Sink {
        return .{ .ctx = c, .push = pushRows };
    }

    fn pushRows(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const c: *Texts = @ptrCast(@alignCast(ctx));
        for (0..batch.len) |r| {
            var line: std.ArrayList(u8) = .empty;
            for (batch.columns[0..2], c.column_types[0..2]) |*col, t| {
                const v = col.get(@intCast(r));
                try line.appendSlice(c.a, if (v == .null) "NULL" else types.value.toText(c.a, v, t, .utc) catch return error.OutOfMemory);
                try line.append(c.a, '|');
            }
            try c.rows.append(c.a, line.items);
        }
        return .more;
    }
};

test "lists and structs sort the same spilled and in memory" {
    var t: SpillTest = .init();
    defer t.deinit();
    try t.setUp();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lists: types.ListTypes = .init(testing.allocator, testing.io);
    defer lists.deinit();
    const int_list = try lists.of(.integer);
    const pair = try lists.structOf(&.{ .{ .name = "x", .type = .integer }, .{ .name = "s", .type = .varchar } });
    const column_types = [_]SqlType{ int_list, pair, .bigint };
    const keys = [_]bound.SortKey{
        .{ .column = 0, .descending = false, .nulls_first = false },
        .{ .column = 1, .descending = true, .nulls_first = true },
    };
    const words = [_][]const u8{ "a", "b", "a string longer than twelve" };
    const rows = 5 * vector.batch_size + 7;
    var outs: [2]Texts = .{ .{ .a = a, .column_types = &column_types }, .{ .a = a, .column_types = &column_types } };
    for (&outs, 0..) |*out, pass| {
        var s = try Sort.init(t.limited.allocator(), &column_types, &keys, column_types.len, null);
        defer s.deinit();
        if (pass == 1) s.spilling = t.spilling(1, null);
        var prng = std.Random.DefaultPrng.init(11);
        const r = prng.random();
        var left: usize = rows;
        while (left > 0) {
            const n: u32 = @intCast(@min(left, r.intRangeAtMost(usize, 1, vector.batch_size)));
            const columns = try a.alloc(Vector, column_types.len);
            for (columns, column_types) |*col, ct| col.* = try Vector.init(a, ct, n);
            for (0..n) |i| {
                const row: u32 = @intCast(i);
                if (r.uintLessThan(u8, 8) == 0) try columns[0].set(a, row, .null) else {
                    const elems = try a.alloc(Value, r.uintLessThan(usize, 3));
                    for (elems) |*e| e.* = if (r.uintLessThan(u8, 6) == 0) .null else .{ .int = r.intRangeAtMost(i32, 0, 3) };
                    const held_elems = try a.create([]const Value);
                    held_elems.* = elems;
                    try columns[0].set(a, row, testList(held_elems));
                }
                if (r.uintLessThan(u8, 8) == 0) try columns[1].set(a, row, .null) else {
                    const fields = try a.alloc(Value, 2);
                    fields[0] = if (r.boolean()) .null else .{ .int = r.intRangeAtMost(i32, 0, 2) };
                    fields[1] = .{ .varchar = words[r.uintLessThan(usize, words.len)] };
                    const held_fields = try a.create([]const Value);
                    held_fields.* = fields;
                    try columns[1].set(a, row, testStruct(held_fields));
                }
                try columns[2].set(a, row, .{ .int = @intCast(left + i) });
            }
            const batch: Batch = .{ .len = n, .columns = columns };
            _ = try s.sink().send(&batch);
            left -= n;
        }
        if (pass == 1) try testing.expect(s.spills > 0);
        try s.finish(out.sink());
    }
    try testing.expectEqual(rows, outs[0].rows.items.len);
    for (outs[0].rows.items, outs[1].rows.items) |x, y| try testing.expectEqualStrings(x, y);
    try testing.expectEqual(0, t.limited.used);
}

// Ties in input order (design D1 of parallel-sort-and-window)

const tie_types = [_]SqlType{ .bigint, .bigint };
const tie_keys = [_]bound.SortKey{.{ .column = 0, .descending = false, .nulls_first = false }};

/// Pushes rows `from..to` as (`seq % 5`, `seq`), in batches of `step`,
/// setting each batch's position to `position(seq)` when given.
fn feedTies(a: std.mem.Allocator, s: *Sort, from: usize, to: usize, step: usize, position: ?*const fn (usize) u64) !void {
    var at = from;
    while (at < to) {
        const n: u32 = @intCast(@min(step, to - at));
        const columns = try a.alloc(Vector, 2);
        for (columns) |*col| col.* = try Vector.init(a, .bigint, n);
        for (0..n) |i| {
            try columns[0].set(a, @intCast(i), .{ .int = @intCast((at + i) % 5) });
            try columns[1].set(a, @intCast(i), .{ .int = @intCast(at + i) });
        }
        if (position) |p| s.position = p(at);
        const batch: Batch = .{ .len = n, .columns = columns };
        _ = try s.sink().send(&batch);
        at += n;
    }
}

/// Expects `c`'s rows sorted by key and then by `seq`, `count` of them,
/// and returns them.
fn expectTiesInOrder(c: *const Collect, count: usize) !void {
    try testing.expectEqual(count, c.rows.items.len);
    for (c.rows.items[0..count -| 1], c.rows.items[@min(1, count)..]) |x, y| {
        const kx = x[0].int;
        const ky = y[0].int;
        try testing.expect(kx < ky or (kx == ky and x[1].int < y[1].int));
    }
}

test "ties come in input order: full sort, top-N, spilled runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 5 * vector.batch_size + 77;
    {
        var s = try Sort.init(testing.allocator, &tie_types, &tie_keys, 2, null);
        defer s.deinit();
        try feedTies(a, &s, 0, rows, 1000, null);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try expectTiesInOrder(&out, rows);
    }
    {
        // Top-N with compactions: the heap's positions survive them.
        var s = try Sort.init(testing.allocator, &tie_types, &tie_keys, 2, 700);
        defer s.deinit();
        try feedTies(a, &s, 0, rows, 300, null);
        var out: Collect = .{ .a = a };
        try s.finish(out.sink());
        try expectTiesInOrder(&out, 700);
        // The first 700 rows of key 0, in order.
        for (out.rows.items, 0..) |r, i| try testing.expectEqual(@as(i64, @intCast(5 * i)), r[1].int);
    }
    {
        var t = SpillTest.init();
        defer t.deinit();
        try t.setUp();
        for ([_]?u64{ null, 3000 }) |keep| {
            var s = try Sort.init(t.limited.allocator(), &tie_types, &tie_keys, 2, keep);
            defer s.deinit();
            s.spilling = t.spilling(1, 2);
            try feedTies(a, &s, 0, rows, 2048, null);
            try testing.expect(s.spills > 1);
            var out: Collect = .{ .a = a };
            try s.finish(out.sink());
            try expectTiesInOrder(&out, keep orelse rows);
        }
    }
}

fn evenOdd(seq: usize) u64 {
    // Batches of 100 rows: batch b at position b << 16.
    return @as(u64, seq / 100) << 16;
}

test "adopt: the rows of several sorts, ties by position" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = 30 * 100;
    for ([_]?u64{ null, 250 }) |keep| {
        var level = try Sort.init(testing.allocator, &tie_types, &tie_keys, 2, keep);
        defer level.deinit();
        // Two "threads" taking every other batch.
        var parts: [2]Sort = undefined;
        for (&parts) |*p| p.* = try Sort.init(testing.allocator, &tie_types, &tie_keys, 2, keep);
        defer for (&parts) |*p| p.deinit();
        var b: usize = 0;
        while (b * 100 < rows) : (b += 1) try feedTies(a, &parts[b % 2], b * 100, b * 100 + 100, 100, evenOdd);
        for (&parts) |*p| try level.adopt(p);
        var out: Collect = .{ .a = a };
        try level.finish(out.sink());
        try expectTiesInOrder(&out, keep orelse rows);
    }
}

test "a thread's sort writes its runs into its host's file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = SpillTest.init();
    defer t.deinit();
    try t.setUp();
    const rows = 100 * 100;
    var level = try Sort.init(t.limited.allocator(), &tie_types, &tie_keys, 2, null);
    defer level.deinit();
    level.spilling = t.spilling(null, null);
    _ = try level.takeBudget();
    var mutex: std.Io.Mutex = .init;
    const host: Host = .{ .sort = &level, .io = testing.io, .mutex = &mutex };
    var parts: [2]Sort = undefined;
    for (&parts) |*p| {
        p.* = try Sort.init(t.limited.allocator(), &tie_types, &tie_keys, 2, null);
        p.spilling = t.spilling(null, null);
        p.budget = 1;
        p.host = &host;
    }
    defer for (&parts) |*p| p.deinit();
    var b: usize = 0;
    while (b * 100 < rows) : (b += 1) try feedTies(a, &parts[b % 2], b * 100, b * 100 + 100, 100, evenOdd);
    try testing.expect(level.runs.items.len > 2);
    try testing.expect(parts[0].runs.items.len == 0);
    for (&parts) |*p| try level.adopt(p);
    var out: Collect = .{ .a = a };
    try level.finish(out.sink());
    try expectTiesInOrder(&out, rows);
}
