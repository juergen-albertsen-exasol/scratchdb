//! The window operator (design D5 of zig-window-functions): a pipeline
//! breaker between a level's first stage (filter or `HAVING`, then the
//! projection of `Window.inputs`) and its second (the projections). As a
//! sink it copies every pushed row (strings included) into chunks in its
//! own storage and lists the rows in arrival order.
//!
//! `finish` computes the calls one *specification* at a time: calls with
//! the same `PARTITION BY` and `ORDER BY` share one sort of row positions
//! (by the partition columns, then the order keys) and one pass that finds
//! partition and peer boundaries (`hash.equalAt` on the partition columns,
//! so NULL equals NULL; `sort.orderAt` on the order keys). Each call fills
//! a result column indexed by arrival position: ranks from the
//! boundaries, `lag`/`lead` from the row `offset` positions away within
//! the partition, aggregates through `aggregate.States` with one group per
//! partition (whole partitions: every row, then one `finalize`; the
//! default frame: per peer group, `update` then `finalize`, never
//! resetting the state). Then the rows go downstream in the last
//! specification's order, in batches of `batch_size`: the input columns,
//! then one column per call. `stop` is honored.
//!
//! Memory: chunks, results and aggregate states come from the allocator
//! given to `init` (the session's accounting allocator) and live until
//! `deinit`; per-batch work lives in an arena reset between batches.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const sort = @import("sort.zig");
const hash = @import("hash.zig");
const aggregate = @import("aggregate.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// A stored row: chunk and row within it.
const Ref = struct { chunk: u32, row: u32 };

/// Row positions are `u32`; one is kept free.
const max_rows: usize = std.math.maxInt(u32) - 1;

pub const Window = struct {
    gpa: std.mem.Allocator,
    d: *Diagnostic,
    text: []const u8,
    window: *const bound.Window,
    input_types: []SqlType,
    storage: std.heap.ArenaAllocator,
    batch_arena: std.heap.ArenaAllocator,
    chunks: std.ArrayList([]Vector) = .empty,
    refs: std.ArrayList(Ref) = .empty,

    pub fn init(gpa: std.mem.Allocator, w: *const bound.Window, text: []const u8, d: *Diagnostic) Error!Window {
        const input_types = try gpa.alloc(SqlType, w.inputs.len);
        for (input_types, w.inputs) |*t, e| t.* = e.type;
        return .{ .gpa = gpa, .d = d, .text = text, .window = w, .input_types = input_types, .storage = .init(gpa), .batch_arena = .init(gpa) };
    }

    pub fn deinit(w: *Window) void {
        w.gpa.free(w.input_types);
        w.chunks.deinit(w.gpa);
        w.refs.deinit(w.gpa);
        w.storage.deinit();
        w.batch_arena.deinit();
    }

    pub fn sink(w: *Window) Sink {
        return .{ .ctx = w, .push = push };
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const w: *Window = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        if (w.refs.items.len + batch.len > max_rows) {
            return w.d.fail(.resources, "too many rows for a window function: at most {d}", .{max_rows});
        }
        const chunk: u32 = @intCast(w.chunks.items.len);
        try w.chunks.ensureUnusedCapacity(w.gpa, 1);
        try w.refs.ensureUnusedCapacity(w.gpa, batch.len);
        w.chunks.appendAssumeCapacity(try sort.copyRows(w.storage.allocator(), w.input_types, batch.columns, batch.len, null));
        for (0..batch.len) |i| w.refs.appendAssumeCapacity(.{ .chunk = chunk, .row = @intCast(i) });
        // A window needs all of its input.
        return .more;
    }

    fn column(w: *const Window, r: Ref, c: u32) *const Vector {
        return &w.chunks.items[r.chunk][c];
    }

    /// Computes every call and pushes the rows downstream (design D5).
    pub fn finish(w: *Window, downstream: Sink) Error!void {
        const n: u32 = @intCast(w.refs.items.len);
        if (n == 0) return;
        const calls = w.window.calls;
        const results = try w.storage.allocator().alloc(Vector, calls.len);
        for (results, calls) |*r, c| r.* = try Vector.init(w.storage.allocator(), c.type, n);

        const positions = try w.gpa.alloc(u32, n);
        defer w.gpa.free(positions);
        var parts: std.ArrayList(u32) = .empty;
        defer parts.deinit(w.gpa);
        var peers: std.ArrayList(u32) = .empty;
        defer peers.deinit(w.gpa);
        const done = try w.gpa.alloc(bool, calls.len);
        defer w.gpa.free(done);
        @memset(done, false);

        var spec_calls: std.ArrayList(u32) = .empty;
        defer spec_calls.deinit(w.gpa);
        for (calls, 0..) |*first, i| {
            if (done[i]) continue;
            // The calls of this specification.
            spec_calls.clearRetainingCapacity();
            for (calls[i..], i..) |*other, j| {
                if (!done[j] and sameSpec(first, other)) {
                    done[j] = true;
                    try spec_calls.append(w.gpa, @intCast(j));
                }
            }
            for (positions, 0..) |*p, k| p.* = @intCast(k);
            const ctx: SortContext = .{ .w = w, .partition = first.partition, .order = first.order };
            std.sort.pdq(u32, positions, ctx, SortContext.lessThan);
            try w.boundaries(positions, first, &parts, &peers);
            for (spec_calls.items) |ci| try w.compute(ci, results, positions, parts.items, peers.items);
        }
        try w.emit(downstream, results, positions);
    }

    /// Partition and peer group starts in sorted order, each list ending
    /// with `n`; every partition start is also a peer group start.
    fn boundaries(w: *const Window, positions: []const u32, spec: *const bound.WindowCall, parts: *std.ArrayList(u32), peers: *std.ArrayList(u32)) Error!void {
        parts.clearRetainingCapacity();
        peers.clearRetainingCapacity();
        const refs = w.refs.items;
        for (positions, 0..) |pos, k| {
            if (k == 0) {
                try parts.append(w.gpa, 0);
                try peers.append(w.gpa, 0);
                continue;
            }
            const prev = refs[positions[k - 1]];
            const cur = refs[pos];
            const new_part = for (spec.partition) |c| {
                if (!hash.equalAt(w.column(prev, c), prev.row, w.column(cur, c), cur.row)) break true;
            } else false;
            if (new_part) {
                try parts.append(w.gpa, @intCast(k));
                try peers.append(w.gpa, @intCast(k));
            } else if (w.orderKeys(spec.order, prev, cur) != .eq) {
                try peers.append(w.gpa, @intCast(k));
            }
        }
        try parts.append(w.gpa, @intCast(positions.len));
        try peers.append(w.gpa, @intCast(positions.len));
    }

    fn orderKeys(w: *const Window, keys: []const bound.SortKey, x: Ref, y: Ref) std.math.Order {
        for (keys) |k| {
            const a = w.column(x, k.column);
            const b = w.column(y, k.column);
            const av = a.isValid(x.row);
            const bv = b.isValid(y.row);
            if (!av or !bv) {
                if (av == bv) continue;
                // One NULL: it goes first only with NULLS FIRST.
                return if (!av == k.nulls_first) .lt else .gt;
            }
            var ord = sort.orderAt(a, x.row, b, y.row);
            if (k.descending) ord = ord.invert();
            if (ord != .eq) return ord;
        }
        return .eq;
    }

    const SortContext = struct {
        w: *const Window,
        partition: []const u32,
        order: []const bound.SortKey,

        fn lessThan(ctx: SortContext, x: u32, y: u32) bool {
            const w = ctx.w;
            const rx = w.refs.items[x];
            const ry = w.refs.items[y];
            // Partitions in any fixed order: ascending, NULLs last.
            for (ctx.partition) |c| {
                const ord = w.orderKeys(&.{.{ .column = c, .descending = false, .nulls_first = false }}, rx, ry);
                if (ord != .eq) return ord == .lt;
            }
            return w.orderKeys(ctx.order, rx, ry) == .lt;
        }
    };

    /// Fills `results[ci]` for every row.
    fn compute(w: *Window, ci: u32, results: []Vector, positions: []const u32, parts: []const u32, peers: []const u32) Error!void {
        const call = &w.window.calls[ci];
        const out = &results[ci];
        switch (call.function) {
            .row_number => for (0..parts.len - 1) |pi| {
                const ps = parts[pi];
                for (ps..parts[pi + 1]) |k| setInt(out, positions[k], @intCast(k - ps + 1));
            },
            .rank, .dense_rank => {
                var pi: usize = 0;
                var dense: i64 = 0;
                for (0..peers.len - 1) |gi| {
                    const gs = peers[gi];
                    if (gs == parts[pi]) {
                        dense = 0;
                        pi += 1;
                    }
                    dense += 1;
                    const ps = parts[pi - 1];
                    const v: i64 = if (call.function == .rank) @as(i64, gs) - ps + 1 else dense;
                    for (gs..peers[gi + 1]) |k| setInt(out, positions[k], v);
                }
            },
            .lag, .lead => try w.offsets(call, out, positions, parts),
            .aggregate => try w.aggregates(call, out, positions, parts, peers),
        }
    }

    fn offsets(w: *Window, call: *const bound.WindowCall, out: *Vector, positions: []const u32, parts: []const u32) Error!void {
        const refs = w.refs.items;
        const x_col = call.args[0].kind.column;
        const offset_col = call.args[1].kind.column;
        const default_col: ?u32 = if (call.args.len > 2) call.args[2].kind.column else null;
        for (0..parts.len - 1) |pi| {
            const ps: i64 = parts[pi];
            const pe: i64 = parts[pi + 1];
            for (@intCast(ps)..@intCast(pe)) |k| {
                const pos = positions[k];
                const r = refs[pos];
                const offset_value = w.column(r, offset_col).get(r.row);
                if (offset_value == .null) continue;
                const offset = offset_value.int;
                const here: i64 = @intCast(k);
                const target = (if (call.function == .lag) std.math.sub(i64, here, offset) else std.math.add(i64, here, offset)) catch null;
                if (target) |t| if (t >= ps and t < pe) {
                    const tr = refs[positions[@intCast(t)]];
                    copySlot(out, pos, w.column(tr, x_col), tr.row);
                    continue;
                };
                if (default_col) |dc| copySlot(out, pos, w.column(r, dc), r.row);
            }
        }
    }

    fn aggregates(w: *Window, call: *const bound.WindowCall, out: *Vector, positions: []const u32, parts: []const u32, peers: []const u32) Error!void {
        const partitions: u32 = @intCast(parts.len - 1);
        var states = try aggregate.States.init(w.gpa, (&call.function.aggregate)[0..1], w.text, w.d);
        defer states.deinit();
        _ = w.batch_arena.reset(.retain_capacity);
        try states.grow(w.batch_arena.allocator(), partitions);
        const storage = w.storage.allocator();
        if (call.order.len == 0) {
            // Whole partitions: every row, then one result per partition.
            var pi: u32 = 0;
            var start: usize = 0;
            while (start < positions.len) {
                _ = w.batch_arena.reset(.retain_capacity);
                const ba = w.batch_arena.allocator();
                const end = @min(positions.len, start + vector.batch_size);
                const ids = try ba.alloc(u32, end - start);
                for (ids, start..) |*id, k| {
                    while (k >= parts[pi + 1]) pi += 1;
                    id.* = pi;
                }
                try states.update(ba, 0, try w.gatherArgs(ba, call, positions[start..end]), ids);
                start = end;
            }
            var first: u32 = 0;
            while (first < partitions) {
                _ = w.batch_arena.reset(.retain_capacity);
                const ba = w.batch_arena.allocator();
                const len = @min(vector.batch_size, partitions - first);
                const values = try states.finalize(ba, 0, first, len);
                for (0..len) |i| {
                    const v = values.get(@intCast(i));
                    const p = first + @as(u32, @intCast(i));
                    for (parts[p]..parts[p + 1]) |k| try out.set(storage, positions[k], v);
                }
                first += len;
            }
            return;
        }
        // The default frame: per peer group, add its rows to the
        // partition's state, then read the result for all of them.
        var pi: u32 = 0;
        var used: usize = 0;
        for (0..peers.len - 1) |gi| {
            const gs = peers[gi];
            const ge = peers[gi + 1];
            while (gs >= parts[pi + 1]) pi += 1;
            // Reset now and then: each group allocates a little.
            if (used >= vector.batch_size) {
                _ = w.batch_arena.reset(.retain_capacity);
                used = 0;
            }
            used += ge - gs + 1;
            const ba = w.batch_arena.allocator();
            var start: usize = gs;
            while (start < ge) {
                const end = @min(ge, start + vector.batch_size);
                const ids = try ba.alloc(u32, end - start);
                @memset(ids, pi);
                try states.update(ba, 0, try w.gatherArgs(ba, call, positions[start..end]), ids);
                start = end;
            }
            const values = try states.finalize(ba, 0, pi, 1);
            const v = values.get(0);
            for (gs..ge) |k| try out.set(storage, positions[k], v);
        }
    }

    /// The call's arguments at the rows `positions`, dense.
    fn gatherArgs(w: *const Window, ba: std.mem.Allocator, call: *const bound.WindowCall, positions: []const u32) Error![]Vector {
        const args = try ba.alloc(Vector, call.args.len);
        const m: u32 = @intCast(positions.len);
        for (args, call.args) |*v, e| {
            const c = e.kind.column;
            v.* = try Vector.init(ba, e.type, m);
            for (positions, 0..) |pos, i| {
                const r = w.refs.items[pos];
                copySlot(v, @intCast(i), w.column(r, c), r.row);
            }
        }
        return args;
    }

    /// Pushes the rows in the order of `positions`: the input columns,
    /// then the results.
    fn emit(w: *Window, downstream: Sink, results: []const Vector, positions: []const u32) Error!void {
        const width = w.input_types.len;
        var start: usize = 0;
        while (start < positions.len) {
            _ = w.batch_arena.reset(.retain_capacity);
            const ba = w.batch_arena.allocator();
            const slice = positions[start..@min(positions.len, start + vector.batch_size)];
            const len: u32 = @intCast(slice.len);
            const columns = try ba.alloc(Vector, width + results.len);
            for (columns[0..width], w.input_types, 0..) |*col, t, c| {
                col.* = try Vector.init(ba, t, len);
                for (slice, 0..) |pos, i| {
                    const r = w.refs.items[pos];
                    copySlot(col, @intCast(i), w.column(r, @intCast(c)), r.row);
                }
            }
            for (columns[width..], results) |*col, *res| {
                col.* = try Vector.init(ba, res.type, len);
                for (slice, 0..) |pos, i| copySlot(col, @intCast(i), res, pos);
            }
            const batch: Batch = .{ .len = len, .columns = columns };
            if (try downstream.send(&batch) == .stop) return;
            start += slice.len;
        }
    }
};

/// Whether two calls share a specification: the same partition columns
/// and order keys.
fn sameSpec(x: *const bound.WindowCall, y: *const bound.WindowCall) bool {
    if (!std.mem.eql(u32, x.partition, y.partition) or x.order.len != y.order.len) return false;
    for (x.order, y.order) |a, b| {
        if (a.column != b.column or a.descending != b.descending or a.nulls_first != b.nulls_first) return false;
    }
    return true;
}

fn setInt(out: *Vector, row: u32, v: i64) void {
    out.data.i64[row] = v;
    out.setValid(row, true);
}

/// Copies the value at row `j` of `src` to row `i` of `dst` (same
/// physical type); string views keep pointing into `src`'s storage.
fn copySlot(dst: *Vector, i: u32, src: *const Vector, j: u32) void {
    const valid = src.isValid(j);
    dst.setValid(i, valid);
    if (!valid) return;
    const s = if (src.constant) 0 else j;
    switch (src.data) {
        .none => {},
        .boolean => |d| dst.data.boolean[i] = d[s],
        .i32 => |d| dst.data.i32[i] = d[s],
        .i64 => |d| dst.data.i64[i] = d[s],
        .i128 => |d| dst.data.i128[i] = d[s],
        .f64 => |d| dst.data.f64[i] = d[s],
        .string => |d| dst.data.string[i] = d[s],
    }
}
