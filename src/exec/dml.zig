//! The sink of `DELETE` and `UPDATE` (design D3 of delete-and-update).
//! Their plans push, per row to change, its position in the table's
//! version and, for `UPDATE`, its new values. The sink collects them
//! (checking `NOT NULL` on new values), then `finish` sorts the positions
//! and builds the next version: segments without changed rows are shared,
//! the rows of the others, old or new, are copied into fresh segments in
//! their order. Keys are checked by the caller, which knows the
//! transaction's indexes (design D5, D6).
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const pipeline = @import("pipeline.zig");
const table_mod = @import("table.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Table = table_mod.Table;
const Version = table_mod.Version;
const Segment = table_mod.Segment;
const Diagnostic = types.Diagnostic;

pub const Error = pipeline.Error;

pub const Kind = enum { delete, update };

pub const Dml = struct {
    gpa: std.mem.Allocator,
    table: *Table,
    /// The version the statement read and changes.
    onto: *const Version,
    kind: Kind,
    /// Per row pushed: its position in `onto`.
    positions: std.ArrayList(u64) = .empty,
    /// `UPDATE`: the new rows in push order, row `k` at segment
    /// `k / batch_size`, place `k % batch_size`.
    rows: std.ArrayList(*Segment) = .empty,
    column_types: []types.SqlType,
    d: *Diagnostic = undefined,

    pub fn begin(gpa: std.mem.Allocator, t: *Table, onto: *const Version, kind: Kind) error{OutOfMemory}!Dml {
        return .{ .gpa = gpa, .table = t, .onto = onto, .kind = kind, .column_types = try t.columnTypes(gpa) };
    }

    pub fn deinit(m: *Dml) void {
        m.positions.deinit(m.gpa);
        for (m.rows.items) |seg| seg.release(m.gpa);
        m.rows.deinit(m.gpa);
        m.gpa.free(m.column_types);
    }

    /// Runs `plan` (projections: the position, then for `UPDATE` the
    /// table's columns in order) into the sink.
    pub fn run(m: *Dml, env: pipeline.Env, plan: *const bound.Plan, d: *Diagnostic) Error!void {
        m.d = d;
        try pipeline.run(m.gpa, env, plan, d, .{ .ctx = m, .push = push });
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!pipeline.Flow {
        const m: *Dml = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        try m.positions.ensureUnusedCapacity(m.gpa, batch.len);
        const pos = &batch.columns[0];
        for (0..batch.len) |r| m.positions.appendAssumeCapacity(@intCast(pos.get(@intCast(r)).int));
        if (m.kind == .update) {
            const values = batch.columns[1..];
            for (m.table.columns, values) |c, *v| {
                if (!c.not_null) continue;
                for (0..batch.len) |r| {
                    if (!v.isValid(@intCast(r))) {
                        return m.d.fail(.constraint, "NULL value in column \"{s}\" of table \"{s}\" violates NOT NULL", .{ c.name, m.table.name });
                    }
                }
            }
            var from: u32 = 0;
            while (from < batch.len) {
                if (m.rows.items.len == 0 or m.rows.items[m.rows.items.len - 1].full()) {
                    const seg = try Segment.create(m.gpa, m.column_types);
                    m.rows.append(m.gpa, seg) catch |err| {
                        seg.release(m.gpa);
                        return err;
                    };
                }
                const seg = m.rows.items[m.rows.items.len - 1];
                const take = @min(vector.batch_size - seg.len, batch.len - from);
                try seg.append(values, from, take);
                from += take;
            }
        }
        return .more;
    }

    pub const Result = struct {
        /// Null when no row changed: the version stays as it was.
        version: ?*Version,
        /// Distinct rows deleted or updated.
        rows: u64,
    };

    /// The next version. A position pushed twice counts once for
    /// `DELETE` and is an `execution` error for `UPDATE` (a row of the
    /// table matched by several rows of `FROM`).
    pub fn finish(m: *Dml) Error!Result {
        const n = m.positions.items.len;
        if (n == 0) return .{ .version = null, .rows = 0 };
        // Row `order[j]` of the pushed ones is the `j`-th by position.
        const order = try m.gpa.alloc(u32, n);
        defer m.gpa.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, m.positions.items, struct {
            fn lt(p: []const u64, x: u32, y: u32) bool {
                return p[x] < p[y] or (p[x] == p[y] and x < y);
            }
        }.lt);
        var distinct: u64 = 0;
        for (order, 0..) |o, j| {
            const p = m.positions.items[o];
            if (p >= m.onto.rows) return m.d.fail(.internal, "a row position beyond the table", .{});
            if (j > 0 and m.positions.items[order[j - 1]] == p) {
                if (m.kind == .update) return m.d.failHint(.execution, "UPDATE matched a row of \"{s}\" with more than one row of FROM", .{m.table.name}, "make the FROM rows unique per row of \"{s}\", e.g. with an aggregate or DISTINCT ON", .{m.table.name});
                continue;
            }
            distinct += 1;
        }
        var rewrite = table_mod.Rewrite.init(m.gpa, m.column_types);
        defer rewrite.deinit();
        var j: usize = 0;
        var start: u64 = 0;
        for (m.onto.segments) |seg| {
            const end = start + seg.len;
            defer start = end;
            if (j == n or m.positions.items[order[j]] >= end) {
                try rewrite.share(seg);
                continue;
            }
            // Rows `at ..` of the segment not copied yet.
            var at: u32 = 0;
            while (j < n and m.positions.items[order[j]] < end) {
                const k = order[j];
                const row: u32 = @intCast(m.positions.items[k] - start);
                if (row > at) try rewrite.copyRows(seg, at, row - at);
                if (m.kind == .update) {
                    const holder = m.rows.items[k / vector.batch_size];
                    try rewrite.copy(holder.columns, k % vector.batch_size, 1);
                }
                at = row + 1;
                // Repeats of a position (DELETE through USING).
                while (j < n and m.positions.items[order[j]] == m.positions.items[k]) j += 1;
            }
            if (at < seg.len) try rewrite.copyRows(seg, at, seg.len - at);
        }
        return .{ .version = try rewrite.finish(), .rows = distinct };
    }
};
