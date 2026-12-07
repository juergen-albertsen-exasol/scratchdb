//! A transaction (design D2 of transactions): per catalog it uses (design
//! D6 of attach) the snapshot it began on (`base`) and its own snapshot
//! with its changes (`work`), the private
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
const Catalog = @import("catalogs.zig").Catalog;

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

/// What a transaction holds of one catalog (design D6 of attach).
pub const Part = struct {
    /// Retained.
    catalog: *Catalog,
    /// The catalog's committed snapshot at the part's first use.
    base: *Snapshot,
    /// `base` and this transaction's changes.
    work: *Snapshot,

    pub fn changed(p: *const Part) bool {
        return p.work != p.base;
    }
};

/// What a statement goes back to when it fails: every part's working
/// snapshot when it started (retained).
pub const StatementMark = struct {
    works: []*Snapshot,
};

pub const Transaction = struct {
    gpa: std.mem.Allocator,
    /// The main catalog's part first, then the attached catalogs' in the
    /// order of first use (design D6 of attach). Each allocated, so a
    /// part's address stays valid while later ones are added.
    parts: std.ArrayList(*Part) = .empty,
    keys: std.ArrayList(PrivateKeys) = .empty,
    /// The clock when the transaction began, in microseconds (design D7).
    now: i64,

    /// A transaction on the main catalog `main`, begun at `now`.
    pub fn begin(gpa: std.mem.Allocator, main_catalog: *Catalog, now: i64) error{OutOfMemory}!*Transaction {
        const tx = try gpa.create(Transaction);
        tx.* = .{ .gpa = gpa, .now = now };
        errdefer tx.rollback();
        _ = try tx.part(main_catalog);
        return tx;
    }

    /// The part of `c`, made on its first use from its committed snapshot.
    pub fn part(tx: *Transaction, c: *Catalog) error{OutOfMemory}!*Part {
        for (tx.parts.items) |p| if (p.catalog == c) return p;
        const current = try c.snapshot(tx.gpa);
        try tx.parts.ensureUnusedCapacity(tx.gpa, 1);
        const p = try tx.gpa.create(Part);
        p.* = .{ .catalog = c, .base = current, .work = current };
        tx.parts.appendAssumeCapacity(p);
        current.retain();
        current.retain();
        c.retain();
        return p;
    }

    /// The part of the catalog named `name` that this transaction uses
    /// already, also when it was detached since.
    pub fn partNamed(tx: *Transaction, name: []const u8) ?*Part {
        for (tx.parts.items) |p| if (std.ascii.eqlIgnoreCase(p.catalog.name, name)) return p;
        return null;
    }

    /// The main catalog's part.
    pub fn main(tx: *Transaction) *Part {
        return tx.parts.items[0];
    }

    /// Fails unless `p` may be written: a transaction writes to one
    /// catalog only (design D6 of attach).
    pub fn writable(tx: *Transaction, p: *const Part, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        for (tx.parts.items) |other| {
            if (other.catalog == p.catalog or !other.changed()) continue;
            return d.failHint(.execution, "a transaction can write to one catalog only: it has written to \"{s}\" already", .{other.catalog.name}, "COMMIT first, then write to \"{s}\" in a new transaction", .{p.catalog.name});
        }
    }

    /// The part with changes, if any (at most one).
    pub fn changedPart(tx: *Transaction) ?*Part {
        for (tx.parts.items) |p| if (p.changed()) return p;
        return null;
    }

    /// Discards every change and frees the transaction.
    pub fn rollback(tx: *Transaction) void {
        const gpa = tx.gpa;
        for (tx.keys.items) |*k| freeKeys(gpa, k);
        tx.keys.deinit(gpa);
        for (tx.parts.items) |p| {
            p.work.release(gpa);
            p.base.release(gpa);
            p.catalog.release(gpa);
            gpa.destroy(p);
        }
        tx.parts.deinit(gpa);
        gpa.destroy(tx);
    }

    fn freeKeys(gpa: std.mem.Allocator, k: *PrivateKeys) void {
        for (k.indexes) |*index| index.deinit();
        gpa.free(k.indexes);
        gpa.free(k.targets);
        k.table.release(gpa);
    }

    /// Makes `next` (owned by the caller until now) `p`'s working snapshot.
    pub fn setWork(tx: *Transaction, p: *Part, next: *Snapshot) void {
        p.work.release(tx.gpa);
        p.work = next;
    }

    /// What a failed statement goes back to (`restore`, or `forget` when
    /// it succeeded).
    pub fn mark(tx: *Transaction) error{OutOfMemory}!StatementMark {
        const works = try tx.gpa.alloc(*Snapshot, tx.parts.items.len);
        for (works, tx.parts.items) |*w, p| {
            p.work.retain();
            w.* = p.work;
        }
        return .{ .works = works };
    }

    /// Undoes the statement that started at `m` (design D2: "Failed
    /// statement"): parts it began to use go back to their base; consumes
    /// `m`.
    pub fn restore(tx: *Transaction, m: StatementMark) void {
        for (tx.parts.items, 0..) |p, i| {
            if (i < m.works.len) {
                tx.setWork(p, m.works[i]);
            } else {
                p.base.retain();
                tx.setWork(p, p.base);
            }
        }
        tx.gpa.free(m.works);
    }

    /// Releases a mark when its statement succeeded.
    pub fn forget(tx: *Transaction, m: StatementMark) void {
        for (m.works) |w| w.release(tx.gpa);
        tx.gpa.free(m.works);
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
    pub fn commit(tx: *Transaction, p: *Part, db_current: *Snapshot, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!?Commit {
        const gpa = tx.gpa;
        if (!p.changed()) return null;
        // Fast path: nothing was committed meanwhile.
        var next: *Snapshot = undefined;
        if (p.base == db_current) {
            next = p.work;
            next.retain();
        } else switch (try catalog.merge(gpa, p.base, p.work, db_current)) {
            .merged => |m| next = m,
            .conflict => |c| {
                const name = if (c.schema) |s| (if (std.ascii.eqlIgnoreCase(s, catalog.default_schema)) c.name else try std.fmt.allocPrint(d.arena, "{s}.{s}", .{ s, c.name })) else c.name;
                return d.failHint(.conflict, "{s} \"{s}\" was changed by a concurrent transaction", .{ c.kind, name }, "retry the transaction", .{});
            },
        }
        errdefer next.release(gpa);
        const marks = try tx.mergeKeys(p, zone, d);
        return .{ .gpa = gpa, .next = next, .marks = marks };
    }

    /// Checks every private key against the committed index of its key,
    /// which may have grown since the insert, then adds them all (design
    /// D4). Keys of tables the transaction dropped again are ignored.
    /// Returns what undoes the additions.
    fn mergeKeys(tx: *Transaction, p: *const Part, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }![]Commit.Mark {
        const live = tx.keys.items;
        for (live) |*k| {
            if (!lists(p, k.table)) continue;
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
            if (!lists(p, k.table)) continue;
            for (k.table.keys) |*key| try marks.append(tx.gpa, .{ .index = &key.index, .count = key.index.count() });
        }
        errdefer for (marks.items) |m| m.index.truncate(m.count);
        for (live) |*k| {
            if (!lists(p, k.table)) continue;
            for (k.indexes, k.table.keys) |*private, *key| try key.index.addAll(private);
        }
        return marks.toOwnedSlice(tx.gpa);
    }

    /// Whether `p`'s `work` still lists `t`.
    fn lists(p: *const Part, t: *const Table) bool {
        for (p.work.schemas) |s| {
            for (s.entries) |e| if (e == .table and e.table.table == t) return true;
        }
        return false;
    }
};
