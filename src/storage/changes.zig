//! What a commit changed (design D5 of data-directory): the difference
//! between the database's current snapshot and the one a commit publishes,
//! taken after the merge, so it is exactly what became current. Schemas
//! are compared by identity, entries by name, as `catalog.merge` compares
//! them: a schema created (with all its entries) or dropped; in a schema
//! of both, an entry created, dropped, replaced by another object (a drop
//! and a create), or the same table with a longer version (rows appended).
//!
//! A change points into the snapshots it was computed from, which must
//! outlive it. `write` encodes one change into a log record's payload.
const std = @import("std");
const exec = @import("../exec.zig");
const encoding = @import("encoding.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Schema = catalog.Schema;
const Table = exec.table.Table;
const Version = exec.table.Version;
const batch_size = exec.vector.batch_size;

/// A change's tag byte; never renumber (a stored format).
pub const Tag = enum(u8) {
    create_schema = 1,
    drop_schema = 2,
    create_table = 3,
    create_view = 4,
    drop_entry = 5,
    insert = 6,
};

pub const Change = union(Tag) {
    create_schema: *const Schema,
    drop_schema: u64,
    create_table: struct { schema: u64, table: *const Table },
    create_view: struct { schema: u64, view: *const catalog.View },
    drop_entry: struct { schema: u64, name: []const u8 },
    /// The rows of `version` from row `from` on.
    insert: struct { table: *const Table, version: *const Version, from: u64 },
};

/// The changes from `old` to `next`, in the order replay applies them;
/// empty when nothing changed. Free with `gpa`.
pub fn compute(gpa: std.mem.Allocator, old: *const Snapshot, next: *const Snapshot) error{OutOfMemory}![]Change {
    var list: std.ArrayList(Change) = .empty;
    errdefer list.deinit(gpa);
    if (old == next) return list.toOwnedSlice(gpa);
    for (old.schemas) |o| {
        if (next.schemaById(o.id) == null) try list.append(gpa, .{ .drop_schema = o.id });
    }
    for (next.schemas) |n| {
        const o = old.schemaById(n.id) orelse {
            try list.append(gpa, .{ .create_schema = n });
            for (n.entries) |e| try created(gpa, &list, n.id, e);
            continue;
        };
        if (o == n) continue;
        // Drops first: a name dropped and created again in one commit is
        // free again when the create is replayed.
        for (o.entries) |oe| {
            const ne = n.find(oe.name()) orelse {
                try list.append(gpa, .{ .drop_entry = .{ .schema = n.id, .name = oe.name() } });
                continue;
            };
            if (!sameObject(oe, ne)) try list.append(gpa, .{ .drop_entry = .{ .schema = n.id, .name = oe.name() } });
        }
        for (n.entries) |ne| {
            if (o.find(ne.name())) |b| if (sameObject(b, ne)) {
                // The same table: rows appended (versions only grow before
                // step 10.3).
                if (ne == .table and b.table.version != ne.table.version and ne.table.version.rows > b.table.version.rows) {
                    try list.append(gpa, .{ .insert = .{ .table = ne.table.table, .version = ne.table.version, .from = b.table.version.rows } });
                }
                continue;
            };
            try created(gpa, &list, n.id, ne);
        }
    }
    return list.toOwnedSlice(gpa);
}

/// The same table or view object, whatever its rows.
fn sameObject(a: catalog.Entry, b: catalog.Entry) bool {
    return switch (a) {
        .table => |t| b == .table and b.table.table == t.table,
        .view => |v| b == .view and b.view == v,
    };
}

/// An entry that did not exist before: its definition, then its rows.
fn created(gpa: std.mem.Allocator, list: *std.ArrayList(Change), schema: u64, e: catalog.Entry) error{OutOfMemory}!void {
    switch (e) {
        .table => |t| {
            try list.append(gpa, .{ .create_table = .{ .schema = schema, .table = t.table } });
            if (t.version.rows > 0) try list.append(gpa, .{ .insert = .{ .table = t.table, .version = t.version, .from = 0 } });
        },
        .view => |v| try list.append(gpa, .{ .create_view = .{ .schema = schema, .view = v } }),
    }
}

/// Encodes `c`. `scratch` is for the row lists of list columns.
pub fn write(e: *encoding.Encoder, scratch: std.mem.Allocator, c: Change) encoding.Encoder.Error!void {
    try e.int(u8, @backingInt(std.meta.activeTag(c)));
    switch (c) {
        .create_schema => |s| {
            try e.int(u64, s.id);
            try e.string(s.name);
        },
        .drop_schema => |id| try e.int(u64, id),
        .create_table => |ct| {
            const t = ct.table;
            try e.int(u64, ct.schema);
            try e.int(u64, t.id);
            try e.string(t.name);
            try e.int(u32, @intCast(t.columns.len));
            for (t.columns, t.defaults) |col, default| {
                try e.string(col.name);
                try e.sqlType(col.type);
                try e.int(u8, @intFromBool(col.not_null));
                try e.int(u8, @intFromBool(default != null));
                if (default) |text| try e.string(text);
            }
            try e.int(u32, @intCast(t.keys.len));
            for (t.keys) |k| {
                try e.int(u8, @intFromBool(k.primary));
                try e.int(u32, @intCast(k.columns.len));
                for (k.columns) |col| try e.int(u16, col);
            }
        },
        .create_view => |cv| {
            try e.int(u64, cv.schema);
            try e.string(cv.view.name);
            try e.string(cv.view.text);
            try e.int(u32, @intCast(cv.view.columns.len));
            for (cv.view.columns) |name| try e.string(name);
        },
        .drop_entry => |de| {
            try e.int(u64, de.schema);
            try e.string(de.name);
        },
        .insert => |ins| {
            try e.int(u64, ins.table.id);
            try e.int(u64, ins.version.rows - ins.from);
            // One chunk per segment (or the part of it from `from` on).
            var skip = ins.from;
            for (ins.version.segments) |seg| {
                if (skip >= seg.len) {
                    skip -= seg.len;
                    continue;
                }
                const at: u32 = @intCast(skip);
                skip = 0;
                try e.chunk(scratch, seg.columns, at, seg.len - at);
            }
        },
    }
}

// Tests ------------------------------------------------------------------

const testing = std.testing;
const Vector = exec.vector.Vector;

/// A table of one `INTEGER` column `a`, with `id`.
fn testTable(gpa: std.mem.Allocator, id: u64, name: []const u8) !catalog.TableEntry {
    const t = try Table.create(gpa, .{ .id = id, .name = name, .columns = &.{.{ .name = "a", .type = .integer, .not_null = false }}, .defaults = &.{null}, .keys = &.{} });
    return .{ .table = t, .version = try Version.create(gpa, &.{}) };
}

/// `n` more rows after `old`.
fn addRows(gpa: std.mem.Allocator, old: *const Version, n: u32) !*Version {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var col = try Vector.init(a, .integer, n);
    for (0..n) |i| try col.set(a, @intCast(i), .{ .int = @intCast(i) });
    var built: exec.table.Built = .{};
    errdefer built.deinit(gpa);
    var at: u32 = 0;
    while (at < n) {
        const seg = try built.room(gpa, old, &.{.integer});
        const take = @min(batch_size - seg.len, n - at);
        try seg.append(&.{col}, at, take);
        at += take;
    }
    built.rows = n;
    return exec.table.extend(gpa, old, &built);
}

/// `snap` with `name` in schema `id` set to `entry`; releases `snap`.
fn put(gpa: std.mem.Allocator, snap: *Snapshot, id: u64, name: []const u8, entry: ?catalog.Entry) !*Snapshot {
    defer snap.release(gpa);
    return snap.withEntry(gpa, id, name, entry);
}

fn withTable(gpa: std.mem.Allocator, snap: *Snapshot, schema: u64, id: u64, name: []const u8, rows: u32) !*Snapshot {
    const e = try testTable(gpa, id, name);
    defer e.table.release(gpa);
    defer e.version.release(gpa);
    const v = try addRows(gpa, e.version, rows);
    defer v.release(gpa);
    return put(gpa, snap, schema, name, .{ .table = .{ .table = e.table, .version = v } });
}

/// `snap` with a new empty schema; releases `snap`.
fn withSchema(gpa: std.mem.Allocator, snap: *Snapshot, id: u64, name: []const u8) !*Snapshot {
    defer snap.release(gpa);
    const s = try Schema.create(gpa, id, name, &.{});
    defer s.release(gpa);
    return snap.with(gpa, id, s);
}

/// The changes from `old` to `next` as text, one per line.
fn describe(a: std.mem.Allocator, old: *const Snapshot, next: *const Snapshot) ![]const u8 {
    const list = try compute(testing.allocator, old, next);
    defer testing.allocator.free(list);
    var out: std.ArrayList(u8) = .empty;
    for (list) |c| {
        switch (c) {
            .create_schema => |s| try out.print(a, "create_schema {d} {s}", .{ s.id, s.name }),
            .drop_schema => |id| try out.print(a, "drop_schema {d}", .{id}),
            .create_table => |ct| try out.print(a, "create_table {d} {d} {s}", .{ ct.schema, ct.table.id, ct.table.name }),
            .create_view => |cv| try out.print(a, "create_view {d} {s}", .{ cv.schema, cv.view.name }),
            .drop_entry => |de| try out.print(a, "drop_entry {d} {s}", .{ de.schema, de.name }),
            .insert => |ins| try out.print(a, "insert {d} {d}", .{ ins.table.id, ins.version.rows - ins.from }),
        }
        try out.append(a, '\n');
    }
    return out.items;
}

test "the difference of two snapshots" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var base = try Snapshot.initial(gpa);
    defer base.release(gpa);
    base = try withTable(gpa, base, catalog.public_id, 1, "t", 3);
    base = try withTable(gpa, base, catalog.public_id, 2, "u", 0);
    const v = try catalog.View.create(gpa, "v", "SELECT 1", &.{"one"});
    base = try put(gpa, base, catalog.public_id, "v", .{ .view = v });
    v.release(gpa);
    base = try withSchema(gpa, base, 5, "s");

    // Nothing changed.
    try testing.expectEqualStrings("", try describe(a, base, base));
    var same = try Snapshot.create(gpa, base.schemas);
    defer same.release(gpa);
    try testing.expectEqualStrings("", try describe(a, base, same));

    // A schema created with entries, then dropped.
    base.retain();
    var with_q = try withSchema(gpa, base, 9, "q");
    with_q = try withTable(gpa, with_q, 9, 10, "x", 2500);
    const qv = try catalog.View.create(gpa, "w", "SELECT 2", &.{});
    with_q = try put(gpa, with_q, 9, "w", .{ .view = qv });
    qv.release(gpa);
    defer with_q.release(gpa);
    try testing.expectEqualStrings("create_schema 9 q\ncreate_table 9 10 x\ninsert 10 2500\ncreate_view 9 w\n", try describe(a, base, with_q));
    try testing.expectEqualStrings("drop_schema 9\n", try describe(a, with_q, base));
    const no_s = try base.with(gpa, 5, null);
    defer no_s.release(gpa);
    try testing.expectEqualStrings("drop_schema 5\n", try describe(a, base, no_s));

    // Tables and views created, dropped and replaced; rows appended (only
    // the new rows); a table created and filled in one commit.
    var next = base;
    next.retain();
    defer next.release(gpa);
    const t = next.schemaById(catalog.public_id).?.findTable("t").?;
    const more = try addRows(gpa, t.version, 4);
    next = try put(gpa, next, catalog.public_id, "t", .{ .table = .{ .table = t.table, .version = more } });
    more.release(gpa);
    next = try withTable(gpa, next, catalog.public_id, 3, "u", 1);
    next = try put(gpa, next, catalog.public_id, "v", null);
    next = try withTable(gpa, next, catalog.public_id, 4, "n", 2);
    const w = try catalog.View.create(gpa, "nv", "SELECT 3", &.{});
    next = try put(gpa, next, catalog.public_id, "nv", .{ .view = w });
    w.release(gpa);
    try testing.expectEqualStrings(
        \\drop_entry 0 u
        \\drop_entry 0 v
        \\insert 1 4
        \\create_table 0 3 u
        \\insert 3 1
        \\create_table 0 4 n
        \\insert 4 2
        \\create_view 0 nv
        \\
    , try describe(a, base, next));
    // A table dropped.
    const no_t = try put(gpa, blk: {
        base.retain();
        break :blk base;
    }, catalog.public_id, "t", null);
    defer no_t.release(gpa);
    try testing.expectEqualStrings("drop_entry 0 t\n", try describe(a, base, no_t));
}
