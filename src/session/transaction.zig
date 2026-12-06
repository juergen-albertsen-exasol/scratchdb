//! A transaction (design D2 of transactions): the snapshot it began on
//! (`base`), its own snapshot with its changes (`work`), the private
//! indexes of the keys it inserted into committed tables, and the clock at
//! its start. Every statement reads and writes `work`; outside an explicit
//! transaction a statement runs in a transaction of its own (autocommit).
//!
//! Since snapshots are immutable, a failed statement is undone by putting
//! back the `work` it started with, and `rollback` by releasing
//! everything. `commit` validates the changes from `base` to `work`
//! against the database's current snapshot, checks the private keys
//! against the committed indexes, and publishes the merged snapshot
//! (design D5). Everything runs under the database's lock.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Table = exec.table.Table;
const GroupTable = exec.hash.GroupTable;

/// One index per key of a committed table: the keys this transaction
/// inserted into it (design D4 of transactions).
const PrivateKeys = struct {
    /// Retained.
    table: *Table,
    indexes: []GroupTable,
    /// `indexes`' addresses, as `Insert.begin` takes them.
    targets: []*GroupTable,
};

pub const Transaction = struct {
    gpa: std.mem.Allocator,
    /// The database's current snapshot when the transaction began.
    base: *Snapshot,
    /// `base` and this transaction's changes.
    work: *Snapshot,
    keys: std.ArrayList(PrivateKeys) = .empty,
    /// The clock when the transaction began, in microseconds (design D7).
    now: i64,

    /// A transaction on `current` (retained), begun at `now`.
    pub fn begin(gpa: std.mem.Allocator, current: *Snapshot, now: i64) error{OutOfMemory}!*Transaction {
        const tx = try gpa.create(Transaction);
        current.retain();
        current.retain();
        tx.* = .{ .gpa = gpa, .base = current, .work = current, .now = now };
        return tx;
    }

    /// Discards every change and frees the transaction.
    pub fn rollback(tx: *Transaction) void {
        const gpa = tx.gpa;
        for (tx.keys.items) |*k| freeKeys(gpa, k);
        tx.keys.deinit(gpa);
        tx.work.release(gpa);
        tx.base.release(gpa);
        gpa.destroy(tx);
    }

    fn freeKeys(gpa: std.mem.Allocator, k: *PrivateKeys) void {
        for (k.indexes) |*index| index.deinit();
        gpa.free(k.indexes);
        gpa.free(k.targets);
        k.table.release(gpa);
    }

    /// Makes `next` (owned by the caller until now) the working snapshot.
    pub fn setWork(tx: *Transaction, next: *Snapshot) void {
        tx.work.release(tx.gpa);
        tx.work = next;
    }

    /// What a failed statement goes back to: the working snapshot when it
    /// started (retained).
    pub fn mark(tx: *Transaction) *Snapshot {
        tx.work.retain();
        return tx.work;
    }

    /// Undoes the statement that started at `m` (design D2: "Failed
    /// statement"); consumes `m`.
    pub fn restore(tx: *Transaction, m: *Snapshot) void {
        tx.setWork(m);
    }

    /// The private indexes for inserts into the committed table `t`, made
    /// on first use; null for a table this transaction created, whose
    /// keys go into its own indexes.
    pub fn privateKeys(tx: *Transaction, t: *Table) error{OutOfMemory}!?[]const *GroupTable {
        if (!t.committed) return null;
        for (tx.keys.items) |k| {
            if (k.table == t) return k.targets;
        }
        const gpa = tx.gpa;
        const indexes = try gpa.alloc(GroupTable, t.keys.len);
        errdefer gpa.free(indexes);
        const targets = try gpa.alloc(*GroupTable, t.keys.len);
        errdefer gpa.free(targets);
        for (indexes, targets, t.keys) |*index, *target, *k| {
            index.* = .init(gpa, k.index.column_types);
            target.* = index;
        }
        try tx.keys.append(gpa, .{ .table = t, .indexes = indexes, .targets = targets });
        t.retain();
        return targets;
    }

    /// Commits into `db_current` (the database's current snapshot) and
    /// returns the snapshot to publish, retained, or null when nothing
    /// changed. A conflict or a duplicate key fails with `d` (key values
    /// shown in `zone`). Either way
    /// the transaction is over afterwards and the caller frees it with
    /// `rollback`, which then discards nothing that matters.
    pub fn commit(tx: *Transaction, db_current: *Snapshot, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!?*Snapshot {
        const gpa = tx.gpa;
        if (tx.work == tx.base) return null;
        // Fast path: nothing was committed meanwhile.
        var next: *Snapshot = undefined;
        if (tx.base == db_current) {
            next = tx.work;
            next.retain();
        } else switch (try catalog.merge(gpa, tx.base, tx.work, db_current)) {
            .merged => |m| next = m,
            .conflict => |c| {
                const name = if (c.schema) |s| (if (std.ascii.eqlIgnoreCase(s, catalog.default_schema)) c.name else try std.fmt.allocPrint(d.arena, "{s}.{s}", .{ s, c.name })) else c.name;
                return d.failHint(.conflict, "{s} \"{s}\" was changed by a concurrent transaction", .{ c.kind, name }, "retry the transaction", .{});
            },
        }
        errdefer next.release(gpa);
        try tx.mergeKeys(zone, d);
        // Tables this transaction created are now committed: from here on
        // inserts check their keys against the committed indexes.
        for (next.schemas) |s| {
            for (s.entries) |e| if (e == .table) {
                e.table.table.committed = true;
            };
        }
        return next;
    }

    /// Checks every private key against the committed index of its key,
    /// which may have grown since the insert, then adds them all (design
    /// D4). Keys of tables the transaction dropped again are ignored.
    fn mergeKeys(tx: *Transaction, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const live = tx.keys.items;
        for (live) |*k| {
            if (!tx.lists(k.table)) continue;
            for (k.indexes, k.table.keys) |*private, *key| {
                if (private.firstIn(&key.index)) |id| {
                    const r = private.row(id);
                    return exec.insert.duplicate(d, k.table, key, r.columns, r.row, zone);
                }
            }
        }
        // Remember each committed index's size to undo a partial merge.
        var marks: std.ArrayList(u32) = .empty;
        defer marks.deinit(tx.gpa);
        for (live) |*k| {
            for (k.table.keys) |*key| try marks.append(tx.gpa, key.index.count());
        }
        errdefer {
            var i: usize = 0;
            for (live) |*k| {
                for (k.table.keys) |*key| {
                    key.index.truncate(marks.items[i]);
                    i += 1;
                }
            }
        }
        for (live) |*k| {
            if (!tx.lists(k.table)) continue;
            for (k.indexes, k.table.keys) |*private, *key| try key.index.addAll(private);
        }
    }

    /// Whether `work` still lists `t`.
    fn lists(tx: *const Transaction, t: *const Table) bool {
        for (tx.work.schemas) |s| {
            for (s.entries) |e| if (e == .table and e.table.table == t) return true;
        }
        return false;
    }
};
