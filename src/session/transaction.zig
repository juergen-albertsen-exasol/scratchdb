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
/// inserted into it (design D4 of transactions), or, once a statement of
/// it deleted or updated rows of the table, the keys of all the rows its
/// version holds (`full`, design D6 of delete-and-update).
const PrivateKeys = struct {
    /// Retained.
    table: *Table,
    indexes: []GroupTable,
    /// `indexes`' addresses, as `Insert.begin` takes them.
    targets: []*GroupTable,
    full: bool = false,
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
    /// Each committed index the commit replaced by a transaction's full
    /// index (design D6 of delete-and-update): swapped, so the private
    /// slot holds the old one.
    swaps: []Swap,

    pub const Mark = struct { index: *GroupTable, count: u32 };
    pub const Swap = struct { committed: *GroupTable, private: *GroupTable };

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
        c.gpa.free(c.swaps);
        return c.next;
    }

    /// Takes the keys back out of the committed indexes, swaps replaced
    /// indexes back, and releases `next`: the database is as before the
    /// commit.
    pub fn undo(c: *Commit) void {
        for (c.marks) |m| m.index.truncate(m.count);
        for (c.swaps) |sw| std.mem.swap(GroupTable, sw.committed, sw.private);
        c.gpa.free(c.marks);
        c.gpa.free(c.swaps);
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
    /// The tables a statement of it loaded rows into (retained), whose
    /// indexes drop the loaded keys after the commit (design D5 of
    /// keys-from-files).
    loaded: std.ArrayList(*Table) = .empty,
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
        for (tx.loaded.items) |t| t.release(gpa);
        tx.loaded.deinit(gpa);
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

    /// Remembers that a statement loaded rows into `t` (design D5 of
    /// keys-from-files).
    pub fn noteLoaded(tx: *Transaction, t: *Table) error{OutOfMemory}!void {
        if (t.keys.len == 0) return;
        if (std.mem.indexOfScalar(*Table, tx.loaded.items, t) != null) return;
        try tx.loaded.append(tx.gpa, t);
        t.retain();
    }

    /// After the commit published `next`: the tables loaded into get
    /// indexes over their held rows only, without the loaded keys (design
    /// D1, D5 of keys-from-files). Cannot fail.
    pub fn afterCommit(tx: *Transaction, next: *const Snapshot) void {
        for (tx.loaded.items) |t| {
            const v = versionOf(next, t) orelse continue;
            exec.table.indexHeld(tx.gpa, t, v);
        }
    }

    /// The private indexes for inserts into the committed table `t`, made
    /// on first use; null for a table this transaction created, whose
    /// keys go into its own indexes.
    pub fn privateKeys(tx: *Transaction, t: *Table) error{OutOfMemory}!?exec.insert.Private {
        const k = try tx.keysOf(t) orelse return null;
        return .{ .targets = k.targets, .check_committed = !k.full };
    }

    /// Makes `indexes` (one per key, built over the rows of the
    /// transaction's version of `t`) `t`'s keys in this transaction
    /// (design D6 of delete-and-update): the private indexes of a
    /// committed table, from then on `full`, or the own indexes of a table
    /// this transaction created. On success the indexes are taken over
    /// (`indexes` then holds the old ones, freed); on failure nothing
    /// changed.
    pub fn setKeys(tx: *Transaction, t: *Table, indexes: []GroupTable) error{OutOfMemory}!void {
        if (try tx.keysOf(t)) |k| {
            k.full = true;
            for (k.indexes, indexes) |*m, *index| {
                std.mem.swap(GroupTable, m, index);
                index.deinit();
            }
        } else for (t.keys, indexes) |*k, *index| {
            std.mem.swap(GroupTable, &k.index, index);
            index.deinit();
        }
    }

    /// The private keys of the committed table `t`, made on first use;
    /// null for a table this transaction created.
    pub fn keysOf(tx: *Transaction, t: *Table) error{OutOfMemory}!?*PrivateKeys {
        if (!t.committed) return null;
        for (tx.keys.items) |*k| {
            if (k.table == t) return k;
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
        return &tx.keys.items[tx.keys.items.len - 1];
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
        } else switch (try catalog.merge(gpa, p.base, p.work, db_current, d)) {
            .merged => |m| next = m,
            .conflict => |c| {
                const name = if (c.schema) |s| (if (std.ascii.eqlIgnoreCase(s, catalog.default_schema)) c.name else try std.fmt.allocPrint(d.arena, "{s}.{s}", .{ s, c.name })) else c.name;
                return d.failHint(.conflict, "{s} \"{s}\" was changed by a concurrent transaction", .{ c.kind, name }, "retry the transaction", .{});
            },
        }
        errdefer next.release(gpa);
        const merged = try tx.mergeKeys(p, db_current, zone, d);
        return .{ .gpa = gpa, .next = next, .marks = merged.marks, .swaps = merged.swaps };
    }

    const Merged = struct { marks: []Commit.Mark, swaps: []Commit.Swap };

    /// Checks every private key against the committed index of its key,
    /// which may have grown since the insert, then adds them all (design
    /// D4). A table whose private indexes are `full` (design D6 of
    /// delete-and-update) instead gets the keys of the rows others
    /// appended meanwhile added to them, then they replace the committed
    /// indexes. Keys of tables the transaction dropped again are ignored.
    /// Returns what undoes the additions and replacements.
    fn mergeKeys(tx: *Transaction, p: *const Part, db_current: *const Snapshot, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!Merged {
        const gpa = tx.gpa;
        const live = tx.keys.items;
        for (live) |*k| {
            if (!lists(p, k.table)) continue;
            const base_v = versionOf(p.base, k.table);
            const cur_v = versionOf(db_current, k.table) orelse continue;
            if (k.full) {
                const b = base_v orelse continue;
                if (cur_v != b) {
                    try addRows(gpa, k, cur_v, b.rows, zone, d);
                    try ownLoads(gpa, k, b, cur_v, versionOf(p.work, k.table) orelse continue, zone, d);
                }
                continue;
            }
            for (k.indexes, k.table.keys) |*private, *key| {
                if (private.firstIn(&key.index)) |id| {
                    const r = private.row(id);
                    return exec.insert.duplicate(d, k.table, key, r.columns, r.row, zone);
                }
            }
            // Rows others committed since that are stored now: a load,
            // or rows a checkpoint stored (design D5 of keys-from-files).
            if (base_v != cur_v) {
                const theirs = try newStored(gpa, base_v, cur_v);
                defer gpa.free(theirs);
                const probes = try gpa.alloc(?exec.keycheck.Probe, k.indexes.len);
                defer gpa.free(probes);
                for (probes, k.indexes) |*pr, *index| pr.* = .{ .index = index };
                try exec.keycheck.checkStored(gpa, k.table, theirs, probes, null, zone, d);
            }
        }
        // Remember each committed index's size to undo the merge.
        var marks: std.ArrayList(Commit.Mark) = .empty;
        errdefer marks.deinit(gpa);
        var swaps: std.ArrayList(Commit.Swap) = .empty;
        errdefer swaps.deinit(gpa);
        for (live) |*k| {
            if (!lists(p, k.table)) continue;
            for (k.table.keys, k.indexes) |*key, *private| {
                if (k.full) {
                    try swaps.append(gpa, .{ .committed = &key.index, .private = private });
                } else try marks.append(gpa, .{ .index = &key.index, .count = key.index.count() });
            }
        }
        errdefer for (marks.items) |m| m.index.truncate(m.count);
        for (live) |*k| {
            if (!lists(p, k.table) or k.full) continue;
            for (k.indexes, k.table.keys) |*private, *key| try key.index.addAll(private);
        }
        const owned_marks = try marks.toOwnedSlice(gpa);
        errdefer gpa.free(owned_marks);
        const owned_swaps = try swaps.toOwnedSlice(gpa);
        for (owned_swaps) |sw| std.mem.swap(GroupTable, sw.committed, sw.private);
        return .{ .marks = owned_marks, .swaps = owned_swaps };
    }

    /// The stored segments of `v` that `base` does not list (by
    /// pointer: a segment a checkpoint stored in place keeps it); owned by
    /// the caller.
    fn newStored(gpa: std.mem.Allocator, base: ?*const exec.table.Version, v: *const exec.table.Version) error{OutOfMemory}![]*exec.table.Segment {
        var old: std.AutoHashMapUnmanaged(*exec.table.Segment, void) = .empty;
        defer old.deinit(gpa);
        if (base) |b| for (b.segments) |seg| try old.put(gpa, seg, {});
        var out: std.ArrayList(*exec.table.Segment) = .empty;
        errdefer out.deinit(gpa);
        for (v.segments) |seg| {
            if (seg.stored == null or old.contains(seg)) continue;
            try out.append(gpa, seg);
        }
        return out.toOwnedSlice(gpa);
    }

    /// For a `full` transaction: the keys of the rows others appended to
    /// `cur` since `base` against the stored rows the transaction added
    /// to its version `work` (its loads), whose keys its indexes over held
    /// rows lack (design D5 of keys-from-files).
    fn ownLoads(gpa: std.mem.Allocator, k: *PrivateKeys, base: *const exec.table.Version, cur: *const exec.table.Version, work: *const exec.table.Version, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        const mine = try newStored(gpa, base, work);
        defer gpa.free(mine);
        if (mine.len == 0) return;
        const t = k.table;
        const theirs = try gpa.alloc(GroupTable, t.keys.len);
        defer gpa.free(theirs);
        var built: usize = 0;
        defer for (theirs[0..built]) |*index| index.deinit();
        for (theirs, t.keys) |*index, *key| {
            index.* = .init(gpa, key.index.column_types);
            built += 1;
        }
        var columns: std.ArrayList(exec.vector.Vector) = .empty;
        defer columns.deinit(gpa);
        var new_rows: std.ArrayList(u16) = .empty;
        defer new_rows.deinit(gpa);
        var cursor = exec.stored.Cursor.init(gpa, d);
        defer cursor.deinit();
        for (t.keys, theirs) |*key, *index| {
            var start: u64 = 0;
            for (cur.segments) |seg| {
                defer start += seg.len;
                if (start + seg.len <= base.rows) continue;
                const seg_columns = try cursor.columns(seg);
                columns.clearRetainingCapacity();
                for (key.columns) |c| try columns.append(gpa, seg_columns[c]);
                new_rows.clearRetainingCapacity();
                const first: u32 = @intCast(@max(base.rows, start) - start);
                rows: for (first..seg.len) |rr| {
                    const r: u32 = @intCast(rr);
                    for (columns.items) |*col| {
                        if (!col.isValid(r)) continue :rows;
                    }
                    if ((try index.findOrInsert(columns.items, r)).new) try new_rows.append(gpa, @intCast(r));
                }
                try index.commit(columns.items, new_rows.items);
            }
        }
        const probes = try gpa.alloc(?exec.keycheck.Probe, t.keys.len);
        defer gpa.free(probes);
        for (probes, theirs) |*pr, *index| pr.* = .{ .index = index };
        try exec.keycheck.checkStored(gpa, t, mine, probes, null, zone, d);
    }

    /// Adds the keys of `v`'s rows from row `from` on to `k`'s indexes; a
    /// key already there is a duplicate. Keys of stored rows are only
    /// looked up: the indexes cover held rows (design D1 of
    /// keys-from-files).
    fn addRows(gpa: std.mem.Allocator, k: *PrivateKeys, v: *const exec.table.Version, from: u64, zone: types.Zone, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
        var columns: std.ArrayList(exec.vector.Vector) = .empty;
        defer columns.deinit(gpa);
        var new_rows: std.ArrayList(u16) = .empty;
        defer new_rows.deinit(gpa);
        // Rows others appended may have been checkpointed since.
        var cursor = exec.stored.Cursor.init(gpa, d);
        defer cursor.deinit();
        for (k.table.keys, k.indexes) |*key, *index| {
            var start: u64 = 0;
            for (v.segments) |seg| {
                defer start += seg.len;
                if (start + seg.len <= from) continue;
                const seg_columns = try cursor.columns(seg);
                columns.clearRetainingCapacity();
                for (key.columns) |c| try columns.append(gpa, seg_columns[c]);
                new_rows.clearRetainingCapacity();
                const first: u32 = @intCast(@max(from, start) - start);
                rows: for (first..seg.len) |rr| {
                    const r: u32 = @intCast(rr);
                    for (columns.items) |*col| {
                        if (!col.isValid(r)) continue :rows;
                    }
                    if (seg.stored != null) {
                        if (index.find(columns.items, r) != null) return exec.insert.duplicate(d, k.table, key, columns.items, r, zone);
                        continue;
                    }
                    const found = try index.findOrInsert(columns.items, r);
                    if (!found.new) {
                        index.truncate(index.committed);
                        return exec.insert.duplicate(d, k.table, key, columns.items, r, zone);
                    }
                    try new_rows.append(gpa, @intCast(r));
                }
                try index.commit(columns.items, new_rows.items);
            }
        }
    }

    /// The version of the table `t` that `snap` lists.
    fn versionOf(snap: *const Snapshot, t: *const Table) ?*exec.table.Version {
        for (snap.schemas) |s| {
            for (s.entries) |e| if (e == .table and e.table.table == t) return e.table.version;
        }
        return null;
    }

    /// Whether `p`'s `work` still lists `t`.
    fn lists(p: *const Part, t: *const Table) bool {
        for (p.work.schemas) |s| {
            for (s.entries) |e| if (e == .table and e.table.table == t) return true;
        }
        return false;
    }
};
