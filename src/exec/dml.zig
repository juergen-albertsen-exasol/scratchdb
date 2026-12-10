//! The sink of `DELETE` and `UPDATE` (design D3 of delete-and-update).
//! Their plans push, per row to change, its position in the table's
//! version and, for `UPDATE`, its new values. The sink collects them
//! (checking `NOT NULL` on new values), then `finish` sorts the positions
//! and builds the next version: segments without changed rows are shared,
//! the rows of the others, old or new, are copied into fresh segments in
//! their order. Keys are checked by the caller, which knows the
//! transaction's indexes (design D5, D6).
//!
//! `ON CONFLICT DO UPDATE` (design D5 of upserts) pushes the same rows,
//! with a NULL position for a row to insert; the sink keeps those apart
//! (`new_rows`) for the session to append.
//!
//! `MERGE` (design D4 of merge) pushes an action after the position: an
//! update or a delete has a position, an insert none; a deleted row's
//! values are its old ones and are not used.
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
const hash = @import("hash.zig");
const merge_delete = @import("../plan.zig").binder.merge_delete;

pub const Error = pipeline.Error;

pub const Kind = enum { delete, update, upsert, merge };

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
    /// `merge`: per positioned row, in push order, whether it is deleted.
    drops: std.ArrayList(bool) = .empty,
    /// `upsert` and `merge`: the rows to insert, in push order.
    new_rows: std.ArrayList(*Segment) = .empty,
    new_count: u64 = 0,
    /// `upsert`: the arbiter key, an index into the table's keys.
    key: usize = 0,
    d: *Diagnostic = undefined,

    pub fn begin(gpa: std.mem.Allocator, t: *Table, onto: *const Version, kind: Kind) error{OutOfMemory}!Dml {
        return .{ .gpa = gpa, .table = t, .onto = onto, .kind = kind, .column_types = try t.columnTypes(gpa) };
    }

    pub fn deinit(m: *Dml) void {
        m.positions.deinit(m.gpa);
        m.drops.deinit(m.gpa);
        for (m.rows.items) |seg| seg.release(m.gpa);
        m.rows.deinit(m.gpa);
        for (m.new_rows.items) |seg| seg.release(m.gpa);
        m.new_rows.deinit(m.gpa);
        m.gpa.free(m.column_types);
    }

    /// Runs `plan` (projections: the position, for `MERGE` the action,
    /// then for all but `DELETE` the table's columns in order) into the
    /// sink.
    pub fn run(m: *Dml, env: pipeline.Env, plan: *const bound.Plan, d: *Diagnostic) Error!void {
        m.d = d;
        try pipeline.run(m.gpa, env, plan, d, .{ .ctx = m, .push = push });
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!pipeline.Flow {
        const m: *Dml = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        const pos = &batch.columns[0];
        if (m.kind == .delete) {
            try m.positions.ensureUnusedCapacity(m.gpa, batch.len);
            for (0..batch.len) |r| m.positions.appendAssumeCapacity(@intCast(pos.get(@intCast(r)).int));
            return .more;
        }
        const values = batch.columns[if (m.kind == .merge) 2 else 1..];
        for (m.table.columns, values) |c, *v| {
            if (!c.not_null) continue;
            for (0..batch.len) |r| {
                if (!v.isValid(@intCast(r))) {
                    return m.d.fail(.constraint, "NULL value in column \"{s}\" of table \"{s}\" violates NOT NULL", .{ c.name, m.table.name });
                }
            }
        }
        // Runs of updated rows (with a position) and new rows (without).
        var from: u32 = 0;
        while (from < batch.len) {
            const new = !pos.isValid(from);
            var end = from + 1;
            while (end < batch.len and !pos.isValid(end) == new) end += 1;
            if (new) {
                try append(m.gpa, &m.new_rows, m.column_types, values, from, end - from);
                m.new_count += end - from;
            } else {
                try m.positions.ensureUnusedCapacity(m.gpa, end - from);
                for (from..end) |r| m.positions.appendAssumeCapacity(@intCast(pos.get(@intCast(r)).int));
                if (m.kind == .merge) {
                    const action = &batch.columns[1];
                    try m.drops.ensureUnusedCapacity(m.gpa, end - from);
                    for (from..end) |r| m.drops.appendAssumeCapacity(action.get(@intCast(r)).int == merge_delete);
                }
                try append(m.gpa, &m.rows, m.column_types, values, from, end - from);
            }
            from = end;
        }
        return .more;
    }

    /// Copies rows `from .. from + n` of `values` after the rows of `list`.
    fn append(gpa: std.mem.Allocator, list: *std.ArrayList(*Segment), column_types: []const types.SqlType, values: []const Vector, from: u32, n: u32) Error!void {
        var at = from;
        const end = from + n;
        while (at < end) {
            if (list.items.len == 0 or list.items[list.items.len - 1].full()) {
                const seg = try Segment.create(gpa, column_types);
                list.append(gpa, seg) catch |err| {
                    seg.release(gpa);
                    return err;
                };
            }
            const seg = list.items[list.items.len - 1];
            const take = @min(vector.batch_size - seg.len, end - at);
            try seg.append(values, at, take);
            at += take;
        }
    }

    /// `upsert`: fails when two new rows share the arbiter key (design D3
    /// of upserts).
    fn checkNewKeys(m: *Dml) Error!void {
        if (m.new_count < 2) return;
        const k = &m.table.keys[m.key];
        var index: hash.GroupTable = .init(m.gpa, k.index.column_types);
        defer index.deinit();
        var columns: std.ArrayList(Vector) = .empty;
        defer columns.deinit(m.gpa);
        var fresh: std.ArrayList(u16) = .empty;
        defer fresh.deinit(m.gpa);
        for (m.new_rows.items) |seg| {
            columns.clearRetainingCapacity();
            for (k.columns) |c| try columns.append(m.gpa, seg.columns[c]);
            fresh.clearRetainingCapacity();
            rows: for (0..seg.len) |rr| {
                const r: u32 = @intCast(rr);
                for (columns.items) |*v| if (!v.isValid(r)) continue :rows;
                if (!(try index.findOrInsert(columns.items, r)).new) return m.secondTime();
                try fresh.append(m.gpa, @intCast(r));
            }
            try index.commit(columns.items, fresh.items);
        }
    }

    fn secondTime(m: *Dml) Error {
        if (m.kind == .merge) return m.d.failHint(.execution, "MERGE cannot change a row of \"{s}\" a second time", .{m.table.name}, "make the source rows unique per row of \"{s}\" that ON matches", .{m.table.name});
        return m.d.failHint(.execution, "ON CONFLICT DO UPDATE cannot change a row of \"{s}\" a second time", .{m.table.name}, "make the inserted rows unique per key of the conflict target", .{});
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
        if (m.kind == .upsert) try m.checkNewKeys();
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
                if (m.kind == .upsert or m.kind == .merge) return m.secondTime();
                if (m.kind == .update) return m.d.failHint(.execution, "UPDATE matched a row of \"{s}\" with more than one row of FROM", .{m.table.name}, "make the FROM rows unique per row of \"{s}\", e.g. with an aggregate or DISTINCT ON", .{m.table.name});
                continue;
            }
            distinct += 1;
        }
        var rewrite = table_mod.Rewrite.init(m.gpa, m.column_types, m.d);
        defer rewrite.deinit();
        // The new versions of changed stored rows, which go after every
        // other row (design D3 of deletion-vectors).
        var tail: std.ArrayList(u32) = .empty;
        defer tail.deinit(m.gpa);
        var j: usize = 0;
        var start: u64 = 0;
        for (m.onto.segments) |seg| {
            const end = start + seg.len;
            defer start = end;
            if (j == n or m.positions.items[order[j]] >= end) {
                try rewrite.share(seg);
                continue;
            }
            // Rows `at ..` of the segment not kept yet.
            var at: u32 = 0;
            while (j < n and m.positions.items[order[j]] < end) {
                const k = order[j];
                const row: u32 = @intCast(m.positions.items[k] - start);
                if (row > at) try rewrite.keepRows(seg, at, row - at);
                if (m.kind != .delete and !(m.kind == .merge and m.drops.items[k])) {
                    if (seg.stored != null) {
                        try tail.append(m.gpa, k);
                    } else {
                        const holder = m.rows.items[k / vector.batch_size];
                        try rewrite.copy(holder.columns, k % vector.batch_size, 1);
                    }
                }
                at = row + 1;
                // Repeats of a position (DELETE through USING).
                while (j < n and m.positions.items[order[j]] == m.positions.items[k]) j += 1;
            }
            if (at < seg.len) try rewrite.keepRows(seg, at, seg.len - at);
        }
        for (tail.items) |k| {
            const holder = m.rows.items[k / vector.batch_size];
            try rewrite.copy(holder.columns, k % vector.batch_size, 1);
        }
        return .{ .version = try rewrite.finish(), .rows = distinct };
    }
};
