//! The insert sink (design D7 of in-memory-tables): an `INSERT` or
//! `CREATE TABLE ... AS` runs its query into it. Each pushed batch is
//! checked (`NOT NULL`, then every key, design D8) and copied into private
//! segments, the first one starting with a copy of the partly filled last
//! segment of the version it builds on. `finish` returns the new version,
//! which the session puts into its transaction's snapshot; `undoKeys`
//! takes the keys added since `begin` back out, so a failed statement
//! leaves the keys as they were.
//!
//! Keys (design D4 of transactions): a table that a transaction created is
//! private to it, and its keys go straight into the table's indexes. For a
//! committed table, a key must be absent from the committed index (the
//! newest committed keys) and is added to the transaction's private index
//! of that key, which the commit checks and merges.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const pipeline = @import("pipeline.zig");
const table_mod = @import("table.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const hash = @import("hash.zig");
const Table = table_mod.Table;
const Version = table_mod.Version;
const Diagnostic = types.Diagnostic;

pub const Error = pipeline.Error;

/// A transaction's indexes of a committed table's keys (design D6 of
/// delete-and-update): the keys it added, checked after the committed
/// index, or the keys of all its rows, which stand alone.
pub const Private = struct {
    /// One per key.
    targets: []const *hash.GroupTable,
    /// Whether keys are first looked up in the committed index.
    check_committed: bool,
};

pub const Insert = struct {
    gpa: std.mem.Allocator,
    table: *Table,
    /// The version the rows are added to.
    onto: *const Version,
    /// Per key: where new keys go (the table's own index, or the
    /// transaction's private one).
    targets: []*hash.GroupTable,
    /// Whether keys are first checked against the table's (committed)
    /// indexes: false when the targets are those indexes.
    check_committed: bool,
    /// Per key: its target's row count before the insert.
    marks: []u32,
    built: table_mod.Built = .{},
    column_types: []types.SqlType,
    /// Key columns of the batch being checked (reused).
    key_columns: std.ArrayList(Vector) = .empty,
    new_rows: std.ArrayList(u16) = .empty,
    d: *Diagnostic = undefined,
    /// Values in messages are shown in this zone.
    zone: types.Zone = .utc,

    /// An insert into `t` after the rows of `onto`. `private` holds the
    /// transaction's indexes of `t`'s keys for a committed table, null for
    /// a table that is private to the transaction.
    pub fn begin(gpa: std.mem.Allocator, t: *Table, onto: *const Version, private: ?Private) error{OutOfMemory}!Insert {
        const targets = try gpa.alloc(*hash.GroupTable, t.keys.len);
        errdefer gpa.free(targets);
        for (targets, t.keys, 0..) |*target, *k, i| target.* = if (private) |p| p.targets[i] else &k.index;
        const marks = try gpa.alloc(u32, t.keys.len);
        errdefer gpa.free(marks);
        for (marks, targets) |*m, target| m.* = target.count();
        return .{
            .gpa = gpa,
            .table = t,
            .onto = onto,
            .targets = targets,
            .check_committed = if (private) |p| p.check_committed else false,
            .marks = marks,
            .column_types = try t.columnTypes(gpa),
        };
    }

    /// Frees the insert and any rows not taken by `finish`.
    pub fn deinit(ins: *Insert) void {
        ins.built.deinit(ins.gpa);
        ins.gpa.free(ins.targets);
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

    /// Adds `batch` (the table's columns in order) as a query would push
    /// it: replay of the write-ahead log (design D8 of data-directory).
    pub fn add(ins: *Insert, batch: *const Batch, d: *Diagnostic) Error!void {
        ins.d = d;
        _ = try push(ins, batch);
    }

    /// Rows inserted so far.
    pub fn rows(ins: *const Insert) u64 {
        return ins.built.rows;
    }

    /// The version of `onto`'s rows and the inserted ones.
    pub fn finish(ins: *Insert) error{OutOfMemory}!*Version {
        return table_mod.extend(ins.gpa, ins.onto, &ins.built);
    }

    /// Takes the keys added since `begin` back out of their indexes.
    pub fn undoKeys(ins: *Insert) void {
        for (ins.targets, ins.marks) |target, m| target.truncate(m);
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
        for (t.keys, ins.targets) |*k, target| {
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
                if (ins.check_committed and k.index.find(columns, r) != null) return duplicate(ins.d, t, k, columns, r, ins.zone);
                const found = try target.findOrInsert(columns, r);
                if (!found.new) return duplicate(ins.d, t, k, columns, r, ins.zone);
                try ins.new_rows.append(ins.gpa, @intCast(r));
            }
            try target.commit(columns, ins.new_rows.items);
        }
    }

    fn copy(ins: *Insert, batch: *const Batch) Error!void {
        var from: u32 = 0;
        while (from < batch.len) {
            const s = try ins.built.room(ins.gpa, ins.onto, ins.column_types);
            const take = @min(vector.batch_size - s.len, batch.len - from);
            try s.append(batch.columns, from, take);
            from += take;
        }
        ins.built.rows += batch.len;
    }
};

/// The `constraint` failure for row `r` of a key's `columns` (design D8 of
/// in-memory-tables), also at commit (design D4 of transactions).
pub fn duplicate(d: *Diagnostic, t: *const Table, k: *const table_mod.Key, columns: []const Vector, r: u32, zone: types.Zone) Error {
    const a = d.arena;
    var names: std.ArrayList(u8) = .empty;
    var values: std.ArrayList(u8) = .empty;
    for (k.columns, columns, 0..) |c, *v, i| {
        const sep = if (i == 0) "" else ", ";
        try names.print(a, "{s}{s}", .{ sep, t.columns[c].name });
        try values.print(a, "{s}{s}", .{ sep, try types.value.toText(a, v.get(r), v.type, zone) });
    }
    return d.fail(.constraint, "duplicate key ({s}) = ({s}) violates the {s} constraint of table \"{s}\"", .{
        names.items,
        values.items,
        if (k.primary) "PRIMARY KEY" else "UNIQUE",
        t.name,
    });
}
