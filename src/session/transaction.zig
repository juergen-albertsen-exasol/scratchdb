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

/// A prepared commit (design D7 of data-directory): the snapshot to
/// publish, with the transaction's keys already in the committed indexes.
/// Exactly one of `finish` and `undo` ends it.
pub const Commit = struct {
    gpa: std.mem.Allocator,
    /// Retained.
    next: *Snapshot,
    /// Each committed index the commit added keys to, with its size before.
    marks: []Mark,

    pub const Mark = struct { index: *GroupTable, count: u32 };

    /// Marks the tables of `next` committed (from here on inserts check
    /// their keys against the committed indexes) and returns `next` for
    /// the caller to publish. Cannot fail.
    pub fn finish(c: *Commit) *Snapshot {
        for (c.next.schemas) |s| {
            for (s.entries) |e| if (e == .table) {
                e.table.table.committed = true;
            };
        }
        c.gpa.free(c.marks);
        return c.next;
    }

    /// Takes the keys back out of the committed indexes and releases
    /// `next`: the database is as before the commit.
    pub fn undo(c: *Commit) void {
        for (c.marks) |m| m.index.truncate(m.count);
        c.gpa.free(c.marks);
        c.next.release(c.gpa);
    }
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

    /// Prepares the commit into `db_current` (the database's current
    /// snapshot): merges, checks the private keys against the committed
    /// indexes and adds them (design D5 of transactions). Returns null when
    /// nothing changed; otherwise a `Commit` the caller must `finish` or
    /// `undo` (design D7 of data-directory: the log write comes between).
    /// A conflict or a duplicate key fails with `d` (key values shown in
    /// `zone`). Either way the transaction is over afterwards and the
    /// caller frees it with `rollback`, which then discards nothing that
    /// matters.
    pub fn commit(tx: *Transaction, db_current: *Snapshot, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!?Commit {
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
        const marks = try tx.mergeKeys(zone, d);
        return .{ .gpa = gpa, .next = next, .marks = marks };
    }

    /// Checks every private key against the committed index of its key,
    /// which may have grown since the insert, then adds them all (design
    /// D4). Keys of tables the transaction dropped again are ignored.
    /// Returns what undoes the additions.
    fn mergeKeys(tx: *Transaction, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }![]Commit.Mark {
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
        // Remember each committed index's size to undo the merge.
        var marks: std.ArrayList(Commit.Mark) = .empty;
        errdefer marks.deinit(tx.gpa);
        for (live) |*k| {
            if (!tx.lists(k.table)) continue;
            for (k.table.keys) |*key| try marks.append(tx.gpa, .{ .index = &key.index, .count = key.index.count() });
        }
        errdefer for (marks.items) |m| m.index.truncate(m.count);
        for (live) |*k| {
            if (!tx.lists(k.table)) continue;
            for (k.indexes, k.table.keys) |*private, *key| try key.index.addAll(private);
        }
        return marks.toOwnedSlice(tx.gpa);
    }

    /// Whether `work` still lists `t`.
    fn lists(tx: *const Transaction, t: *const Table) bool {
        for (tx.work.schemas) |s| {
            for (s.entries) |e| if (e == .table and e.table.table == t) return true;
        }
        return false;
    }
};
