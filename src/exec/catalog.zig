//! The catalog of a database (design D1 of schemas-and-views): one catalog,
//! `scratchdb`, of schemas, starting with the default schema `public`; each
//! schema holds tables and views in one namespace. Names match
//! case-insensitively (ASCII, as column names do) and keep their spelling.
//! Lookups are linear scans: catalogs hold tens or hundreds of objects.
//!
//! The catalog is a `Snapshot` (design D1 of transactions): an immutable,
//! reference-counted value of every schema, and per schema its entries,
//! each a table with the version of its rows, or a view. A change never
//! modifies a snapshot; it builds a new one that shares every schema it
//! does not change (copy-on-write). The database's current snapshot is
//! the last committed one; a transaction works on a snapshot of its own
//! and, at commit, `merge` validates its changes against the current
//! snapshot and replays them onto it (design D5 of transactions).
//!
//! A view is its query's SQL text and its column list; the binder binds the
//! text again at every use. Statements of one database run one at a time
//! under the database's lock, so reference counts are plain integers.
const std = @import("std");
const table = @import("table.zig");
const Table = table.Table;
const Version = table.Version;
const Diagnostic = @import("../types.zig").Diagnostic;

/// The only catalog's name.
pub const catalog_name = "scratchdb";
/// The default schema; it cannot be dropped (decided 2026-12-06).
pub const default_schema = "public";
/// `public`'s identity.
pub const public_id: u64 = 0;

/// A view: a name for a query's text.
pub const View = struct {
    /// Owns the name, the text and the column names.
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    /// The query after `AS`, as written (a leading `WITH` included).
    text: []const u8,
    /// The names of `CREATE VIEW name (columns)`, possibly none: they
    /// rename the query's leading columns.
    columns: []const []const u8,
    refs: u32 = 1,

    pub fn create(gpa: std.mem.Allocator, name: []const u8, text: []const u8, columns: []const []const u8) error{OutOfMemory}!*View {
        const v = try gpa.create(View);
        errdefer gpa.destroy(v);
        v.* = .{ .arena = .init(gpa), .name = undefined, .text = undefined, .columns = undefined };
        errdefer v.arena.deinit();
        const a = v.arena.allocator();
        v.name = try a.dupe(u8, name);
        v.text = try a.dupe(u8, text);
        const names = try a.alloc([]const u8, columns.len);
        for (names, columns) |*o, c| o.* = try a.dupe(u8, c);
        v.columns = names;
        return v;
    }

    pub fn retain(v: *View) void {
        v.refs += 1;
    }

    pub fn release(v: *View, gpa: std.mem.Allocator) void {
        v.refs -= 1;
        if (v.refs > 0) return;
        v.arena.deinit();
        gpa.destroy(v);
    }
};

/// A table as one snapshot sees it: the table and its rows.
pub const TableEntry = struct {
    table: *Table,
    version: *Version,
};

/// What a name in a schema stands for.
pub const Entry = union(enum) {
    table: TableEntry,
    view: *View,

    pub fn name(e: Entry) []const u8 {
        return switch (e) {
            .table => |t| t.table.name,
            .view => |v| v.name,
        };
    }

    pub fn kind(e: Entry) []const u8 {
        return @tagName(e);
    }

    fn retain(e: Entry) void {
        switch (e) {
            .table => |t| {
                t.table.retain();
                t.version.retain();
            },
            .view => |v| v.retain(),
        }
    }

    pub fn release(e: Entry, gpa: std.mem.Allocator) void {
        switch (e) {
            .table => |t| {
                t.version.release(gpa);
                t.table.release(gpa);
            },
            .view => |v| v.release(gpa),
        }
    }

    /// The same object, and for a table the same rows.
    pub fn same(a: Entry, b: Entry) bool {
        return switch (a) {
            .table => |t| b == .table and b.table.table == t.table and b.table.version == t.version,
            .view => |v| b == .view and b.view == v,
        };
    }

    /// The same object, whatever its rows.
    fn sameObject(a: Entry, b: Entry) bool {
        return switch (a) {
            .table => |t| b == .table and b.table.table == t.table,
            .view => |v| b == .view and b.view == v,
        };
    }
};

/// One schema's tables and views; immutable once built.
pub const Schema = struct {
    refs: u32 = 1,
    /// The schema's identity across snapshots (copies of a changed schema
    /// keep it).
    id: u64,
    /// Owned.
    name: []const u8,
    /// Owned; each entry retained.
    entries: []Entry,

    /// A schema of `entries` (each retained for it).
    pub fn create(gpa: std.mem.Allocator, id: u64, schema_name: []const u8, entries: []const Entry) error{OutOfMemory}!*Schema {
        const s = try gpa.create(Schema);
        errdefer gpa.destroy(s);
        const owned_name = try gpa.dupe(u8, schema_name);
        errdefer gpa.free(owned_name);
        s.* = .{ .id = id, .name = owned_name, .entries = try gpa.dupe(Entry, entries) };
        for (entries) |e| e.retain();
        return s;
    }

    pub fn retain(s: *Schema) void {
        s.refs += 1;
    }

    pub fn release(s: *Schema, gpa: std.mem.Allocator) void {
        s.refs -= 1;
        if (s.refs > 0) return;
        for (s.entries) |e| e.release(gpa);
        gpa.free(s.entries);
        gpa.free(s.name);
        gpa.destroy(s);
    }

    fn position(s: *const Schema, name: []const u8) ?usize {
        for (s.entries, 0..) |e, i| {
            if (std.ascii.eqlIgnoreCase(e.name(), name)) return i;
        }
        return null;
    }

    /// The table or view `name`.
    pub fn find(s: *const Schema, name: []const u8) ?Entry {
        return if (s.position(name)) |i| s.entries[i] else null;
    }

    pub fn findTable(s: *const Schema, name: []const u8) ?TableEntry {
        const e = s.find(name) orelse return null;
        return if (e == .table) e.table else null;
    }

    pub fn empty(s: *const Schema) bool {
        return s.entries.len == 0;
    }

    /// A copy with the entry `name` set to `entry` (added, or replacing
    /// the entry of that name) or, for `null`, removed.
    pub fn with(s: *const Schema, gpa: std.mem.Allocator, name: []const u8, entry: ?Entry) error{OutOfMemory}!*Schema {
        var list: std.ArrayList(Entry) = .empty;
        defer list.deinit(gpa);
        try list.ensureTotalCapacity(gpa, s.entries.len + 1);
        var placed = false;
        for (s.entries) |e| {
            if (!std.ascii.eqlIgnoreCase(e.name(), name)) {
                list.appendAssumeCapacity(e);
            } else if (entry) |n| {
                list.appendAssumeCapacity(n);
                placed = true;
            }
        }
        if (entry) |n| if (!placed) list.appendAssumeCapacity(n);
        return Schema.create(gpa, s.id, s.name, list.items);
    }
};

/// The whole catalog at one point; immutable once built.
pub const Snapshot = struct {
    refs: u32 = 1,
    /// `public` first; each retained.
    schemas: []*Schema,

    /// A snapshot of `schemas` (each retained for it).
    pub fn create(gpa: std.mem.Allocator, schemas: []const *Schema) error{OutOfMemory}!*Snapshot {
        const snap = try gpa.create(Snapshot);
        errdefer gpa.destroy(snap);
        snap.* = .{ .schemas = try gpa.dupe(*Schema, schemas) };
        for (schemas) |s| s.retain();
        return snap;
    }

    /// The first snapshot: `public`, empty.
    pub fn initial(gpa: std.mem.Allocator) error{OutOfMemory}!*Snapshot {
        const public = try Schema.create(gpa, public_id, default_schema, &.{});
        defer public.release(gpa);
        return Snapshot.create(gpa, &.{public});
    }

    pub fn retain(snap: *Snapshot) void {
        snap.refs += 1;
    }

    pub fn release(snap: *Snapshot, gpa: std.mem.Allocator) void {
        snap.refs -= 1;
        if (snap.refs > 0) return;
        for (snap.schemas) |s| s.release(gpa);
        gpa.free(snap.schemas);
        gpa.destroy(snap);
    }

    /// The schema `name` (`public` included).
    pub fn schema(snap: *const Snapshot, name: []const u8) ?*Schema {
        for (snap.schemas) |s| {
            if (std.ascii.eqlIgnoreCase(s.name, name)) return s;
        }
        return null;
    }

    pub fn schemaById(snap: *const Snapshot, id: u64) ?*Schema {
        for (snap.schemas) |s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// A copy with the schema of identity `id` replaced by `new` (added if
    /// there is none) or, for `null`, removed. `new` is retained.
    pub fn with(snap: *const Snapshot, gpa: std.mem.Allocator, id: u64, new: ?*Schema) error{OutOfMemory}!*Snapshot {
        var list: std.ArrayList(*Schema) = .empty;
        defer list.deinit(gpa);
        try list.ensureTotalCapacity(gpa, snap.schemas.len + 1);
        var placed = false;
        for (snap.schemas) |s| {
            if (s.id != id) {
                list.appendAssumeCapacity(s);
            } else if (new) |n| {
                list.appendAssumeCapacity(n);
                placed = true;
            }
        }
        if (new) |n| if (!placed) list.appendAssumeCapacity(n);
        return Snapshot.create(gpa, list.items);
    }

    /// A copy with the entry `name` of the schema `id` set or removed (see
    /// `Schema.with`).
    pub fn withEntry(snap: *const Snapshot, gpa: std.mem.Allocator, id: u64, name: []const u8, entry: ?Entry) error{OutOfMemory}!*Snapshot {
        const old = snap.schemaById(id).?;
        const s = try old.with(gpa, name, entry);
        defer s.release(gpa);
        return snap.with(gpa, id, s);
    }
};

/// Why a commit cannot be combined with the current snapshot: the object
/// a concurrent transaction changed (design D5 of transactions).
pub const Conflict = struct {
    /// `table`, `view` or `schema`.
    kind: []const u8,
    /// The object's schema, null for a schema itself.
    schema: ?[]const u8,
    name: []const u8,
};

pub const MergeResult = union(enum) {
    merged: *Snapshot,
    conflict: Conflict,
};

/// Replays the changes from `base` to `work` onto `current` (design D5 of
/// transactions), or names the first change that a commit made after
/// `base` conflicts with. Changes are found by comparing `base` and `work`:
/// schemas by identity, entries by name. Rows a transaction inserted into
/// a table that others inserted into meanwhile are copied after theirs;
/// rows others inserted into a table the transaction deleted from or
/// updated are copied after its rows (design D7 of delete-and-update).
pub fn merge(gpa: std.mem.Allocator, base: *const Snapshot, work: *const Snapshot, current: *const Snapshot, d: *Diagnostic) error{ OutOfMemory, Sql }!MergeResult {
    if (validate(base, work, current)) |conflict| return .{ .conflict = conflict };
    var result = try Snapshot.create(gpa, current.schemas);
    errdefer result.release(gpa);
    // Schemas the transaction dropped.
    for (base.schemas) |b| {
        if (work.schemaById(b.id) == null) try replace(gpa, &result, b.id, null);
    }
    for (work.schemas) |w| {
        const b = base.schemaById(w.id) orelse {
            // Created by the transaction.
            try replace(gpa, &result, w.id, w);
            continue;
        };
        if (b == w) continue;
        var s = try Schema.create(gpa, w.id, w.name, current.schemaById(w.id).?.entries);
        defer s.release(gpa);
        for (b.entries) |be| {
            if (w.find(be.name()) == null) try replaceEntry(gpa, &s, be.name(), null);
        }
        for (w.entries) |we| {
            const be = b.find(we.name()) orelse {
                try replaceEntry(gpa, &s, we.name(), we);
                continue;
            };
            if (be.same(we)) continue;
            if (be.sameObject(we) and we == .table) {
                const ce = s.find(we.name()).?.table;
                if (ce.version == be.table.version) {
                    try replaceEntry(gpa, &s, we.name(), we);
                } else {
                    const types = try we.table.table.columnTypes(gpa);
                    defer gpa.free(types);
                    // Rows inserted: onto the rows committed meanwhile.
                    // Rows deleted or updated (design D7 of
                    // delete-and-update): followed by the rows others
                    // appended meanwhile.
                    const v = if (table.appended(be.table.version, we.table.version))
                        try table.rebase(gpa, ce.version, we.table.version, be.table.version.rows, types, d)
                    else
                        try table.rebase(gpa, we.table.version, ce.version, be.table.version.rows, types, d);
                    defer v.release(gpa);
                    try replaceEntry(gpa, &s, we.name(), .{ .table = .{ .table = we.table.table, .version = v } });
                }
                continue;
            }
            try replaceEntry(gpa, &s, we.name(), we);
        }
        try replace(gpa, &result, w.id, s);
    }
    return .{ .merged = result };
}

fn replace(gpa: std.mem.Allocator, snap: **Snapshot, id: u64, new: ?*Schema) error{OutOfMemory}!void {
    const next = try snap.*.with(gpa, id, new);
    snap.*.release(gpa);
    snap.* = next;
}

fn replaceEntry(gpa: std.mem.Allocator, s: **Schema, name: []const u8, entry: ?Entry) error{OutOfMemory}!void {
    const next = try s.*.with(gpa, name, entry);
    s.*.release(gpa);
    s.* = next;
}

/// The first conflict between the changes from `base` to `work` and those
/// from `base` to `current` (spec "Conflicts" of transactions).
fn validate(base: *const Snapshot, work: *const Snapshot, current: *const Snapshot) ?Conflict {
    for (base.schemas) |b| {
        if (work.schemaById(b.id) != null) continue;
        // Dropped by the transaction: nobody may have changed it.
        const c = current.schemaById(b.id) orelse return schemaConflict(b);
        if (!sameEntries(b, c)) return schemaConflict(b);
    }
    for (work.schemas) |w| {
        const b = base.schemaById(w.id) orelse {
            // Created: its name must be free, or taken by a schema the
            // transaction drops.
            if (current.schema(w.name)) |c| {
                if (base.schemaById(c.id) == null or work.schemaById(c.id) != null) return schemaConflict(w);
            }
            continue;
        };
        if (b == w) continue;
        const c = current.schemaById(w.id) orelse return schemaConflict(w);
        for (b.entries) |be| {
            if (w.find(be.name()) != null) continue;
            // Dropped: unchanged meanwhile, rows included.
            const ce = c.find(be.name()) orelse return entryConflict(w, be);
            if (!be.same(ce)) return entryConflict(w, be);
        }
        for (w.entries) |we| {
            const ce = c.find(we.name());
            const be = b.find(we.name()) orelse {
                // Created: the name must still be free.
                if (ce != null) return entryConflict(w, we);
                continue;
            };
            if (be.same(we)) continue;
            const cur = ce orelse return entryConflict(w, be);
            if (be.sameObject(we)) {
                // Rows changed: the table must still be there.
                if (!be.sameObject(cur)) return entryConflict(w, be);
                // Rows deleted or updated: others may only have appended
                // rows meanwhile (design D7 of delete-and-update).
                if (we == .table and !table.appended(be.table.version, we.table.version) and
                    !table.appended(be.table.version, cur.table.version)) return entryConflict(w, be);
            } else {
                // Replaced: unchanged meanwhile, rows included.
                if (!be.same(cur)) return entryConflict(w, be);
            }
        }
    }
    return null;
}

fn sameEntries(a: *const Schema, b: *const Schema) bool {
    if (a == b) return true;
    if (a.entries.len != b.entries.len) return false;
    for (a.entries) |e| {
        const other = b.find(e.name()) orelse return false;
        if (!e.same(other)) return false;
    }
    return true;
}

fn schemaConflict(s: *const Schema) Conflict {
    return .{ .kind = "schema", .schema = null, .name = s.name };
}

fn entryConflict(s: *const Schema, e: Entry) Conflict {
    return .{ .kind = e.kind(), .schema = s.name, .name = e.name() };
}

const testing = std.testing;
const vector = @import("vector.zig");
const Vector = vector.Vector;

fn testTable(gpa: std.mem.Allocator, name: []const u8) !TableEntry {
    const t = try Table.create(gpa, .{
        .name = name,
        .columns = &.{ .{ .name = "id", .type = .integer, .not_null = true }, .{ .name = "s", .type = .varchar, .not_null = false } },
        .defaults = &.{ null, "'x'" },
        .keys = &.{.{ .primary = true, .columns = &.{0} }},
    });
    return .{ .table = t, .version = try Version.create(gpa, &.{}) };
}

/// Releases what `testTable` returned (once an entry holds it).
fn drop(gpa: std.mem.Allocator, e: TableEntry) void {
    e.version.release(gpa);
    e.table.release(gpa);
}

/// `n` more rows, with a long string, after `old`.
fn addRows(gpa: std.mem.Allocator, old: *const Version, first: i32, n: u32) !*Version {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ids = try Vector.init(a, .integer, n);
    var ss = try Vector.init(a, .varchar, n);
    for (0..n) |i| {
        try ids.set(a, @intCast(i), .{ .int = first + @as(i32, @intCast(i)) });
        try ss.set(a, @intCast(i), .{ .varchar = "a string longer than twelve bytes" });
    }
    var built: table.Built = .{};
    errdefer built.deinit(gpa);
    const seg = try built.room(gpa, old, &.{ .integer, .varchar });
    try seg.append(&.{ ids, ss }, 0, n);
    built.rows = n;
    return table.extend(gpa, old, &built);
}

/// `snap` with `name` in schema `id` set to `entry`; releases `snap`.
fn put(gpa: std.mem.Allocator, snap: *Snapshot, id: u64, name: []const u8, entry: ?Entry) !*Snapshot {
    defer snap.release(gpa);
    return snap.withEntry(gpa, id, name, entry);
}

fn withRows(gpa: std.mem.Allocator, snap: *Snapshot, id: u64, name: []const u8, first: i32, n: u32) !*Snapshot {
    const e = snap.schemaById(id).?.findTable(name).?;
    const v = try addRows(gpa, e.version, first, n);
    defer v.release(gpa);
    return put(gpa, snap, id, name, .{ .table = .{ .table = e.table, .version = v } });
}

fn withSchema(gpa: std.mem.Allocator, snap: *Snapshot, id: u64, name: []const u8) !*Snapshot {
    defer snap.release(gpa);
    const s = try Schema.create(gpa, id, name, &.{});
    defer s.release(gpa);
    return snap.with(gpa, id, s);
}

test "snapshots share unchanged schemas; a held version outlives DROP TABLE" {
    const gpa = testing.allocator;
    var snap = try Snapshot.initial(gpa);
    defer snap.release(gpa);
    snap = try withSchema(gpa, snap, 1, "Sales");
    const items = try testTable(gpa, "Items");
    snap = try put(gpa, snap, public_id, "Items", .{ .table = items });
    drop(gpa, items);
    try testing.expect(snap.schema("PUBLIC").?.findTable("ITEMS").?.table == items.table);
    snap = try withRows(gpa, snap, public_id, "items", 0, 3);

    // A statement holds the version; another snapshot adds rows.
    const held = snap.schema("public").?.findTable("items").?.version;
    held.retain();
    const before = snap;
    before.retain();
    snap = try withRows(gpa, snap, public_id, "items", 3, 1);
    try testing.expect(snap.schema("sales") == before.schema("sales"));
    try testing.expect(snap.schema("public") != before.schema("public"));
    try testing.expectEqual(4, snap.schema("public").?.findTable("items").?.version.rows);
    try testing.expectEqual(1, snap.schema("public").?.findTable("items").?.version.segments.len);
    before.release(gpa);
    snap = try put(gpa, snap, public_id, "items", null);
    try testing.expect(snap.schema("public").?.find("items") == null);
    try testing.expectEqual(3, held.rows);
    try testing.expectEqualStrings("a string longer than twelve bytes", held.segments[0].batch().columns[1].get(2).varchar);
    held.release(gpa);
}

test "schemas, tables and views: lookups by kind and case" {
    const gpa = testing.allocator;
    var snap = try Snapshot.initial(gpa);
    defer snap.release(gpa);
    snap = try withSchema(gpa, snap, 7, "Sales");
    const orders = try testTable(gpa, "Orders");
    snap = try put(gpa, snap, 7, "Orders", .{ .table = orders });
    drop(gpa, orders);
    const big = try View.create(gpa, "Big", "SELECT id FROM orders WHERE id > 10", &.{"x"});
    snap = try put(gpa, snap, 7, "Big", .{ .view = big });
    big.release(gpa);
    const sales = snap.schema("SALES").?;
    try testing.expectEqualStrings("Sales", sales.name);
    try testing.expect(sales.find("orders").? == .table);
    const v = sales.find("BIG").?.view;
    try testing.expectEqualStrings("SELECT id FROM orders WHERE id > 10", v.text);
    try testing.expectEqualStrings("x", v.columns[0]);
    try testing.expect(sales.findTable("big") == null);
    try testing.expect(snap.schema("public").?.find("orders") == null);
    try testing.expect(snap.schema("nowhere") == null);
    // Replacing a view keeps one entry; dropping the schema frees all.
    const one = try View.create(gpa, "big", "SELECT 1", &.{});
    snap = try put(gpa, snap, 7, "big", .{ .view = one });
    one.release(gpa);
    try testing.expectEqual(2, snap.schema("sales").?.entries.len);
    try testing.expectEqualStrings("SELECT 1", snap.schema("sales").?.find("Big").?.view.text);
    const next = try snap.with(gpa, 7, null);
    snap.release(gpa);
    snap = next;
    try testing.expect(snap.schema("sales") == null);
}

/// The merge of `work` onto `current`, both made from `base`; the
/// conflict's name, or "" for a merge (whose snapshot is returned).
fn mergeName(gpa: std.mem.Allocator, base: *Snapshot, work: *Snapshot, current: *Snapshot, merged: *?*Snapshot) ![]const u8 {
    var d: Diagnostic = .{ .arena = gpa };
    switch (try merge(gpa, base, work, current, &d)) {
        .merged => |m| {
            merged.* = m;
            return "";
        },
        .conflict => |c| return c.name,
    }
}

/// A database of `public` with tables `t` (3 rows) and `u`, a view `v`
/// and a schema `s` (id 1) with a table `x`.
fn testBase(gpa: std.mem.Allocator) !*Snapshot {
    var snap = try Snapshot.initial(gpa);
    errdefer snap.release(gpa);
    for ([_][]const u8{ "t", "u" }) |n| {
        const e = try testTable(gpa, n);
        defer drop(gpa, e);
        snap = try put(gpa, snap, public_id, n, .{ .table = e });
    }
    snap = try withRows(gpa, snap, public_id, "t", 0, 3);
    const v = try View.create(gpa, "v", "SELECT 1", &.{});
    defer v.release(gpa);
    snap = try put(gpa, snap, public_id, "v", .{ .view = v });
    snap = try withSchema(gpa, snap, 1, "s");
    const x = try testTable(gpa, "x");
    defer drop(gpa, x);
    return put(gpa, snap, 1, "x", .{ .table = x });
}

const Step = *const fn (gpa: std.mem.Allocator, snap: *Snapshot) anyerror!*Snapshot;

fn insertT(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return withRows(gpa, snap, public_id, "t", 100, 2);
}
fn insertX(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return withRows(gpa, snap, 1, "x", 100, 2);
}
/// Deletes `t`'s first row (a rewrite: its segment is copied).
fn deleteT(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    const e = snap.schemaById(public_id).?.findTable("t").?;
    var test_d: Diagnostic = .{ .arena = gpa };
    var r = table.Rewrite.init(gpa, &.{ .integer, .varchar }, &test_d);
    defer r.deinit();
    try r.keep(e.version, 1, e.version.rows - 1);
    const v = try r.finish();
    defer v.release(gpa);
    return put(gpa, snap, public_id, "t", .{ .table = .{ .table = e.table, .version = v } });
}
fn dropT(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return put(gpa, snap, public_id, "t", null);
}
fn dropU(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return put(gpa, snap, public_id, "u", null);
}
fn dropV(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return put(gpa, snap, public_id, "v", null);
}
fn replaceT(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    const e = try testTable(gpa, "t");
    defer drop(gpa, e);
    return put(gpa, snap, public_id, "t", .{ .table = e });
}
fn createN(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    const e = try testTable(gpa, "n");
    defer drop(gpa, e);
    return put(gpa, snap, public_id, "n", .{ .table = e });
}
fn createViewN(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    const v = try View.create(gpa, "N", "SELECT 2", &.{});
    defer v.release(gpa);
    return put(gpa, snap, public_id, "N", .{ .view = v });
}
fn createInS(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    const e = try testTable(gpa, "y");
    defer drop(gpa, e);
    return put(gpa, snap, 1, "y", .{ .table = e });
}
fn dropS(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    defer snap.release(gpa);
    return snap.with(gpa, 1, null);
}
fn createQ(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return withSchema(gpa, snap, 2, "q");
}
fn createOtherQ(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return withSchema(gpa, snap, 3, "Q");
}
fn createOtherS(gpa: std.mem.Allocator, snap: *Snapshot) !*Snapshot {
    return withSchema(gpa, snap, 4, "s");
}

test "merge: every conflict rule, and changes that combine" {
    const gpa = testing.allocator;
    const cases = [_]struct { mine: []const Step, theirs: []const Step, conflict: []const u8 }{
        // Inserts never conflict with each other.
        .{ .mine = &.{insertT}, .theirs = &.{insertT}, .conflict = "" },
        // Two transactions create the same name (tables and views share it).
        .{ .mine = &.{createN}, .theirs = &.{createN}, .conflict = "n" },
        .{ .mine = &.{createN}, .theirs = &.{createViewN}, .conflict = "n" },
        // Insert into, replace or drop a table dropped or replaced meanwhile.
        .{ .mine = &.{insertT}, .theirs = &.{dropT}, .conflict = "t" },
        .{ .mine = &.{insertT}, .theirs = &.{replaceT}, .conflict = "t" },
        .{ .mine = &.{replaceT}, .theirs = &.{dropT}, .conflict = "t" },
        .{ .mine = &.{dropT}, .theirs = &.{dropT}, .conflict = "t" },
        // Replace or drop a table others inserted into meanwhile.
        .{ .mine = &.{dropT}, .theirs = &.{insertT}, .conflict = "t" },
        .{ .mine = &.{replaceT}, .theirs = &.{insertT}, .conflict = "t" },
        // Rewrites (DELETE, UPDATE): two of one table conflict; a rewrite
        // and inserts combine; drops conflict as with inserts.
        .{ .mine = &.{deleteT}, .theirs = &.{deleteT}, .conflict = "t" },
        .{ .mine = &.{deleteT}, .theirs = &.{insertT}, .conflict = "" },
        .{ .mine = &.{insertT}, .theirs = &.{deleteT}, .conflict = "" },
        .{ .mine = &.{ insertT, deleteT }, .theirs = &.{insertT}, .conflict = "" },
        .{ .mine = &.{deleteT}, .theirs = &.{dropT}, .conflict = "t" },
        .{ .mine = &.{dropT}, .theirs = &.{deleteT}, .conflict = "t" },
        .{ .mine = &.{deleteT}, .theirs = &.{replaceT}, .conflict = "t" },
        // Views.
        .{ .mine = &.{dropV}, .theirs = &.{dropV}, .conflict = "v" },
        // Changes in a schema dropped meanwhile, and dropping a schema
        // others changed.
        .{ .mine = &.{createInS}, .theirs = &.{dropS}, .conflict = "s" },
        .{ .mine = &.{insertX}, .theirs = &.{dropS}, .conflict = "s" },
        .{ .mine = &.{dropS}, .theirs = &.{createInS}, .conflict = "s" },
        .{ .mine = &.{dropS}, .theirs = &.{insertX}, .conflict = "s" },
        .{ .mine = &.{dropS}, .theirs = &.{dropS}, .conflict = "s" },
        // Two transactions create a schema of the same name.
        .{ .mine = &.{createQ}, .theirs = &.{createOtherQ}, .conflict = "q" },
        // Dropping a schema and creating one of its name.
        .{ .mine = &.{ dropS, createOtherS }, .theirs = &.{insertT}, .conflict = "" },
        // Unrelated changes.
        .{ .mine = &.{ insertT, createN }, .theirs = &.{ dropU, createViewN }, .conflict = "n" },
        .{ .mine = &.{ insertT, createN, createQ }, .theirs = &.{ dropU, dropV, insertX }, .conflict = "" },
    };
    for (cases) |case| {
        const base = try testBase(gpa);
        defer base.release(gpa);
        var work = base;
        work.retain();
        defer work.release(gpa);
        for (case.mine) |step| work = try step(gpa, work);
        var current = base;
        current.retain();
        defer current.release(gpa);
        for (case.theirs) |step| current = try step(gpa, current);
        var merged: ?*Snapshot = null;
        defer if (merged) |m| m.release(gpa);
        const got = try mergeName(gpa, base, work, current, &merged);
        testing.expectEqualStrings(case.conflict, got) catch |err| {
            std.debug.print("case {any} / {any}\n", .{ case.mine.len, case.theirs.len });
            return err;
        };
    }
}

test "merge: rows of both transactions, schemas and objects of both" {
    const gpa = testing.allocator;
    const base = try testBase(gpa);
    defer base.release(gpa);
    var work = base;
    work.retain();
    defer work.release(gpa);
    work = try insertT(gpa, work);
    work = try createN(gpa, work);
    work = try createQ(gpa, work);
    var current = base;
    current.retain();
    defer current.release(gpa);
    current = try withRows(gpa, current, public_id, "t", 50, 4);
    current = try dropU(gpa, current);
    current = try insertX(gpa, current);
    var merged: ?*Snapshot = null;
    defer if (merged) |m| m.release(gpa);
    try testing.expectEqualStrings("", try mergeName(gpa, base, work, current, &merged));
    const m = merged.?;
    const public = m.schema("public").?;
    // t: 3 rows, 4 committed meanwhile, then the transaction's 2, in one
    // refilled segment.
    const t = public.findTable("t").?;
    try testing.expectEqual(9, t.version.rows);
    try testing.expectEqual(1, t.version.segments.len);
    const ids = t.version.segments[0].columns[0];
    for ([_]i32{ 0, 1, 2, 50, 51, 52, 53, 100, 101 }, 0..) |want, i| try testing.expectEqual(want, ids.get(@intCast(i)).int);
    try testing.expect(public.find("u") == null);
    try testing.expect(public.find("n") != null);
    try testing.expect(public.find("v") != null);
    try testing.expectEqual(2, m.schema("s").?.findTable("x").?.version.rows);
    try testing.expect(m.schema("q") != null);
}

test "merge: a table only this transaction inserted into keeps its version" {
    const gpa = testing.allocator;
    const base = try testBase(gpa);
    defer base.release(gpa);
    var work = base;
    work.retain();
    defer work.release(gpa);
    work = try insertT(gpa, work);
    var current = base;
    current.retain();
    defer current.release(gpa);
    current = try insertX(gpa, current);
    var merged: ?*Snapshot = null;
    defer if (merged) |m| m.release(gpa);
    try testing.expectEqualStrings("", try mergeName(gpa, base, work, current, &merged));
    const t = merged.?.schema("public").?.findTable("t").?;
    try testing.expect(t.version == work.schema("public").?.findTable("t").?.version);
    try testing.expect(merged.?.schema("s") == current.schema("s"));
}

test "merge: a rewrite onto rows appended meanwhile, and an append onto a rewrite" {
    const gpa = testing.allocator;
    const base = try testBase(gpa);
    defer base.release(gpa);
    {
        // Mine deletes row 0; others appended 50, 51 meanwhile.
        var work = base;
        work.retain();
        defer work.release(gpa);
        work = try deleteT(gpa, work);
        var current = base;
        current.retain();
        defer current.release(gpa);
        current = try withRows(gpa, current, public_id, "t", 50, 2);
        var merged: ?*Snapshot = null;
        defer if (merged) |m| m.release(gpa);
        try testing.expectEqualStrings("", try mergeName(gpa, base, work, current, &merged));
        const t = merged.?.schema("public").?.findTable("t").?;
        try testing.expectEqual(4, t.version.rows);
        var k: u32 = 0;
        for (t.version.segments) |seg| {
            for (0..seg.len) |i| {
                try testing.expectEqual(([_]i32{ 1, 2, 50, 51 })[k], seg.columns[0].get(@intCast(i)).int);
                k += 1;
            }
        }
    }
    {
        // Mine appends 100, 101; others deleted row 0 meanwhile.
        var work = base;
        work.retain();
        defer work.release(gpa);
        work = try insertT(gpa, work);
        var current = base;
        current.retain();
        defer current.release(gpa);
        current = try deleteT(gpa, current);
        var merged: ?*Snapshot = null;
        defer if (merged) |m| m.release(gpa);
        try testing.expectEqualStrings("", try mergeName(gpa, base, work, current, &merged));
        const t = merged.?.schema("public").?.findTable("t").?;
        try testing.expectEqual(4, t.version.rows);
        var k: u32 = 0;
        for (t.version.segments) |seg| {
            for (0..seg.len) |i| {
                try testing.expectEqual(([_]i32{ 1, 2, 100, 101 })[k], seg.columns[0].get(@intCast(i)).int);
                k += 1;
            }
        }
    }
}
