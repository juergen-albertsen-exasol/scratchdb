//! The insert sink (design D7 of in-memory-tables): an `INSERT` or
//! `CREATE TABLE ... AS` runs its query into it. Each pushed batch is
//! checked (`NOT NULL`, then every key against the key's index, design D8)
//! and copied into private segments, the first one starting with a copy
//! of the table's partly filled last segment. `commit` publishes them as
//! the table's new version; `abort` frees them and takes the keys added
//! since `begin` back out of the indexes, so a failed statement leaves the
//! table as it was.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const pipeline = @import("pipeline.zig");
const table_mod = @import("table.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Table = table_mod.Table;
const Segment = table_mod.Segment;
const Diagnostic = types.Diagnostic;

pub const Error = pipeline.Error;

pub const Insert = struct {
    gpa: std.mem.Allocator,
    table: *Table,
    /// Per key: its index's row count before the insert.
    marks: []u32,
    built: table_mod.Built = .{},
    column_types: []types.SqlType,
    /// Key columns of the batch being checked (reused).
    key_columns: std.ArrayList(Vector) = .empty,
    new_rows: std.ArrayList(u16) = .empty,
    d: *Diagnostic = undefined,
    /// Values in messages are shown in this zone.
    zone: types.Zone = .utc,

    pub fn begin(gpa: std.mem.Allocator, t: *Table) error{OutOfMemory}!Insert {
        const marks = try gpa.alloc(u32, t.keys.len);
        errdefer gpa.free(marks);
        for (marks, t.keys) |*m, *k| m.* = k.index.count();
        return .{ .gpa = gpa, .table = t, .marks = marks, .column_types = try t.columnTypes(gpa) };
    }

    fn free(ins: *Insert) void {
        ins.gpa.free(ins.marks);
        ins.gpa.free(ins.column_types);
        ins.key_columns.deinit(ins.gpa);
        ins.new_rows.deinit(ins.gpa);
    }

    /// Runs `plan` (projections: the table's columns in order, of their
    /// types) into the insert.
    pub fn run(ins: *Insert, env: pipeline.Env, plan: *const bound.Plan, d: *Diagnostic) Error!void {
        ins.d = d;
        ins.zone = env.time_zone;
        try pipeline.run(ins.gpa, env, plan, d, .{ .ctx = ins, .push = push });
    }

    /// Rows inserted so far.
    pub fn rows(ins: *const Insert) u64 {
        return ins.built.rows;
    }

    /// Publishes the rows; on failure the insert is aborted.
    pub fn commit(ins: *Insert) error{OutOfMemory}!void {
        ins.table.publish(ins.gpa, &ins.built) catch |err| {
            ins.abort();
            return err;
        };
        ins.free();
    }

    /// Frees the private segments and rolls the key indexes back.
    pub fn abort(ins: *Insert) void {
        ins.built.deinit(ins.gpa);
        for (ins.table.keys, ins.marks) |*k, m| k.index.truncate(m);
        ins.free();
    }

    fn push(ctx: *anyopaque, batch: *const Batch) Error!pipeline.Flow {
        const ins: *Insert = @ptrCast(@alignCast(ctx));
        if (batch.len == 0) return .more;
        try ins.checkNotNull(batch);
        try ins.checkKeys(batch);
        try ins.copy(batch);
        return .more;
    }

    fn checkNotNull(ins: *Insert, batch: *const Batch) Error!void {
        const t = ins.table;
        for (t.columns, batch.columns) |c, *v| {
            if (!c.not_null) continue;
            for (0..batch.len) |r| {
                if (!v.isValid(@intCast(r))) {
                    return ins.d.fail(.constraint, "NULL value in column \"{s}\" of table \"{s}\" violates NOT NULL", .{ c.name, t.name });
                }
            }
        }
    }

    fn checkKeys(ins: *Insert, batch: *const Batch) Error!void {
        const t = ins.table;
        for (t.keys) |*k| {
            ins.key_columns.clearRetainingCapacity();
            for (k.columns) |c| try ins.key_columns.append(ins.gpa, batch.columns[c]);
            const columns = ins.key_columns.items;
            ins.new_rows.clearRetainingCapacity();
            rows: for (0..batch.len) |rr| {
                const r: u32 = @intCast(rr);
                // A UNIQUE key with a NULL never conflicts (primary key
                // columns are NOT NULL).
                for (columns) |*v| {
                    if (!v.isValid(r)) continue :rows;
                }
                const found = try k.index.findOrInsert(columns, r);
                if (!found.new) return ins.duplicate(k, columns, r);
                try ins.new_rows.append(ins.gpa, @intCast(r));
            }
            try k.index.commit(columns, ins.new_rows.items);
        }
    }

    fn duplicate(ins: *Insert, k: *const table_mod.Key, columns: []const Vector, r: u32) Error {
        const a = ins.d.arena;
        var names: std.ArrayList(u8) = .empty;
        var values: std.ArrayList(u8) = .empty;
        for (k.columns, columns, 0..) |c, *v, i| {
            const sep = if (i == 0) "" else ", ";
            try names.print(a, "{s}{s}", .{ sep, ins.table.columns[c].name });
            try values.print(a, "{s}{s}", .{ sep, try types.value.toText(a, v.get(r), v.type, ins.zone) });
        }
        return ins.d.fail(.constraint, "duplicate key ({s}) = ({s}) violates the {s} constraint of table \"{s}\"", .{
            names.items,
            values.items,
            if (k.primary) "PRIMARY KEY" else "UNIQUE",
            ins.table.name,
        });
    }

    fn copy(ins: *Insert, batch: *const Batch) Error!void {
        const gpa = ins.gpa;
        var from: u32 = 0;
        while (from < batch.len) {
            const segments = &ins.built.segments;
            if (segments.items.len == 0 or segments.items[segments.items.len - 1].full()) {
                const s = try Segment.create(gpa, ins.column_types);
                segments.append(gpa, s) catch |err| {
                    s.release(gpa);
                    return err;
                };
                // Copy-on-write of a partly filled last segment (design D2).
                const old = ins.table.current.segments;
                if (segments.items.len == 1 and old.len > 0 and !old[old.len - 1].full()) {
                    const last = old[old.len - 1];
                    try s.append(last.columns, 0, last.len);
                    ins.built.replaces_last = true;
                }
            }
            const s = segments.items[segments.items.len - 1];
            const take = @min(vector.batch_size - s.len, batch.len - from);
            try s.append(batch.columns, from, take);
            from += take;
        }
        ins.built.rows += batch.len;
    }
};
