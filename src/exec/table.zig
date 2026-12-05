//! Tables held in memory (design D2 of in-memory-tables): the catalog, and
//! per table its columns, defaults, key indexes and current version. A
//! version is an immutable list of segments; a segment holds up to
//! `batch_size` rows in the executor's vector layout, its strings and
//! lists in its own arena, so a scan pushes it as a batch without copying.
//! Versions and segments are reference counted: a statement holds the
//! versions it bound until it ends, so it reads every table as of its
//! start, and a dropped or replaced table's data lives until the last
//! statement using it is done.
//!
//! Statements of one database run one at a time (step 8.1), so counts are
//! plain integers and the catalog has no lock; step 8.3 changes that.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const SqlType = types.SqlType;

/// Up to `batch_size` rows, immutable once published.
pub const Segment = struct {
    /// Owns the vectors, their strings and list elements.
    arena: std.heap.ArenaAllocator,
    len: u32,
    columns: []Vector,
    refs: u32 = 1,

    /// An empty segment with room for `batch_size` rows.
    pub fn create(gpa: std.mem.Allocator, column_types: []const SqlType) error{OutOfMemory}!*Segment {
        const s = try gpa.create(Segment);
        s.* = .{ .arena = .init(gpa), .len = 0, .columns = &.{} };
        errdefer s.destroy(gpa);
        const a = s.arena.allocator();
        const columns = try a.alloc(Vector, column_types.len);
        for (columns, column_types) |*c, t| {
            c.* = try Vector.init(a, t, vector.batch_size);
            c.len = 0;
        }
        s.columns = columns;
        return s;
    }

    fn destroy(s: *Segment, gpa: std.mem.Allocator) void {
        s.arena.deinit();
        gpa.destroy(s);
    }

    pub fn retain(s: *Segment) void {
        s.refs += 1;
    }

    pub fn release(s: *Segment, gpa: std.mem.Allocator) void {
        s.refs -= 1;
        if (s.refs == 0) s.destroy(gpa);
    }

    /// Appends rows `from .. from + n` of `columns` (copied into the
    /// segment's arena); the segment must have room.
    pub fn append(s: *Segment, columns: []const Vector, from: u32, n: u32) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        for (s.columns, columns) |*dst, *src| {
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                try dst.set(a, s.len + i, src.get(from + i));
            }
        }
        s.len += n;
        for (s.columns) |*c| c.len = s.len;
    }

    /// Room for more rows.
    pub fn full(s: *const Segment) bool {
        return s.len == vector.batch_size;
    }

    /// The segment's rows as a batch over its own vectors, which whoever
    /// receives it must not change (design D3).
    pub fn batch(s: *const Segment) Batch {
        return .{ .len = s.len, .columns = s.columns };
    }
};

/// A table's rows at one point: immutable once published.
pub const Version = struct {
    segments: []*Segment,
    rows: u64,
    refs: u32 = 1,

    /// A version of `segments` (each already retained for it).
    pub fn create(gpa: std.mem.Allocator, segments: []const *Segment) error{OutOfMemory}!*Version {
        const v = try gpa.create(Version);
        errdefer gpa.destroy(v);
        var rows: u64 = 0;
        for (segments) |s| rows += s.len;
        v.* = .{ .segments = try gpa.dupe(*Segment, segments), .rows = rows };
        return v;
    }

    pub fn retain(v: *Version) void {
        v.refs += 1;
    }

    pub fn release(v: *Version, gpa: std.mem.Allocator) void {
        v.refs -= 1;
        if (v.refs > 0) return;
        for (v.segments) |s| s.release(gpa);
        gpa.free(v.segments);
        gpa.destroy(v);
    }
};

pub const Column = struct {
    /// As created.
    name: []const u8,
    type: SqlType,
    not_null: bool,
};

/// A `PRIMARY KEY` or `UNIQUE` key and its index (design D8): the key of
/// every stored row without a NULL key column.
pub const Key = struct {
    primary: bool,
    /// Column indexes, in the key's order.
    columns: []const u16,
    index: hash.GroupTable,
};

/// What `CREATE TABLE` defines (the binder's checked result).
pub const Definition = struct {
    name: []const u8,
    columns: []const Column,
    /// Per column: the default's SQL text (design D5), or none.
    defaults: []const ?[]const u8,
    keys: []const KeyDefinition,

    pub const KeyDefinition = struct { primary: bool, columns: []const u16 };
};

pub const Table = struct {
    /// Owns the names, columns, defaults and key definitions.
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    columns: []Column,
    defaults: []?[]const u8,
    keys: []Key,
    current: *Version,

    /// An empty table as `def` says (copied).
    pub fn create(gpa: std.mem.Allocator, def: Definition) error{OutOfMemory}!*Table {
        const t = try gpa.create(Table);
        errdefer gpa.destroy(t);
        t.* = .{ .arena = .init(gpa), .name = undefined, .columns = undefined, .defaults = undefined, .keys = &.{}, .current = undefined };
        errdefer t.arena.deinit();
        const a = t.arena.allocator();
        t.name = try a.dupe(u8, def.name);
        t.columns = try a.alloc(Column, def.columns.len);
        for (t.columns, def.columns) |*dst, src| dst.* = .{ .name = try a.dupe(u8, src.name), .type = src.type, .not_null = src.not_null };
        t.defaults = try a.alloc(?[]const u8, def.defaults.len);
        for (t.defaults, def.defaults) |*dst, src| dst.* = if (src) |text| try a.dupe(u8, text) else null;
        const keys = try a.alloc(Key, def.keys.len);
        for (keys, def.keys) |*k, kd| {
            const key_types = try a.alloc(SqlType, kd.columns.len);
            for (key_types, kd.columns) |*kt, c| kt.* = t.columns[c].type;
            k.* = .{ .primary = kd.primary, .columns = try a.dupe(u16, kd.columns), .index = .init(gpa, key_types) };
        }
        t.keys = keys;
        t.current = try Version.create(gpa, &.{});
        return t;
    }

    pub fn destroy(t: *Table, gpa: std.mem.Allocator) void {
        t.current.release(gpa);
        for (t.keys) |*k| k.index.deinit();
        t.arena.deinit();
        gpa.destroy(t);
    }

    pub fn columnTypes(t: *const Table, a: std.mem.Allocator) error{OutOfMemory}![]SqlType {
        const out = try a.alloc(SqlType, t.columns.len);
        for (out, t.columns) |*o, c| o.* = c.type;
        return out;
    }

    /// Makes the rows of `built` visible (design D2): a new version of the
    /// old one's segments and the new ones, the old version released.
    /// Consumes `built`'s segments.
    pub fn publish(t: *Table, gpa: std.mem.Allocator, built: *Built) error{OutOfMemory}!void {
        if (built.segments.items.len == 0) return built.deinit(gpa);
        const old = t.current.segments;
        const kept = if (built.replaces_last) old[0 .. old.len - 1] else old;
        const all = try gpa.alloc(*Segment, kept.len + built.segments.items.len);
        defer gpa.free(all);
        @memcpy(all[0..kept.len], kept);
        @memcpy(all[kept.len..], built.segments.items);
        const v = try Version.create(gpa, all);
        for (kept) |s| s.retain();
        built.segments.clearRetainingCapacity();
        built.deinit(gpa);
        t.current.release(gpa);
        t.current = v;
    }
};

/// The private result of an insert (design D7): new segments, the first
/// one possibly starting with a copy of the table's partly filled last
/// segment, which the new version then lists instead.
pub const Built = struct {
    segments: std.ArrayList(*Segment) = .empty,
    /// Rows the statement inserted (without the copied ones).
    rows: u64 = 0,
    replaces_last: bool = false,

    pub fn deinit(b: *Built, gpa: std.mem.Allocator) void {
        for (b.segments.items) |s| s.release(gpa);
        b.segments.deinit(gpa);
        b.* = .{};
    }
};

/// The tables of a database, in one namespace (schemas: step 8.2). Names
/// match case-insensitively (ASCII, as column names do) and keep their
/// spelling.
pub const Catalog = struct {
    tables: std.ArrayList(*Table) = .empty,

    pub fn deinit(c: *Catalog, gpa: std.mem.Allocator) void {
        for (c.tables.items) |t| t.destroy(gpa);
        c.tables.deinit(gpa);
        c.* = .{};
    }

    fn position(c: *const Catalog, name: []const u8) ?usize {
        for (c.tables.items, 0..) |t, i| {
            if (std.ascii.eqlIgnoreCase(t.name, name)) return i;
        }
        return null;
    }

    pub fn find(c: *const Catalog, name: []const u8) ?*Table {
        return if (c.position(name)) |i| c.tables.items[i] else null;
    }

    /// Adds `t`, replacing (and destroying) a table of the same name.
    pub fn put(c: *Catalog, gpa: std.mem.Allocator, t: *Table) error{OutOfMemory}!void {
        if (c.position(t.name)) |i| {
            c.tables.items[i].destroy(gpa);
            c.tables.items[i] = t;
            return;
        }
        try c.tables.append(gpa, t);
    }

    /// Removes and destroys the table `name`; false if there is none.
    pub fn drop(c: *Catalog, gpa: std.mem.Allocator, name: []const u8) bool {
        const i = c.position(name) orelse return false;
        c.tables.orderedRemove(i).destroy(gpa);
        return true;
    }
};

const testing = std.testing;

test "a version held by a statement outlives DROP TABLE; everything is freed afterwards" {
    const gpa = testing.allocator;
    var catalog: Catalog = .{};
    defer catalog.deinit(gpa);
    const t = try Table.create(gpa, .{
        .name = "Items",
        .columns = &.{ .{ .name = "id", .type = .integer, .not_null = true }, .{ .name = "s", .type = .varchar, .not_null = false } },
        .defaults = &.{ null, "'x'" },
        .keys = &.{.{ .primary = true, .columns = &.{0} }},
    });
    try catalog.put(gpa, t);
    try testing.expect(catalog.find("ITEMS") == t);

    // Insert three rows, with a long string.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ids = try Vector.init(a, .integer, 3);
    var ss = try Vector.init(a, .varchar, 3);
    for (0..3) |i| {
        try ids.set(a, @intCast(i), .{ .int = @intCast(i) });
        try ss.set(a, @intCast(i), .{ .varchar = "a string longer than twelve bytes" });
    }
    var built: Built = .{};
    const seg = try Segment.create(gpa, &.{ .integer, .varchar });
    try built.segments.append(gpa, seg);
    try seg.append(&.{ ids, ss }, 0, 3);
    built.rows = 3;
    try t.publish(gpa, &built);
    try testing.expectEqual(3, t.current.rows);

    // A statement binds the table: it holds the version.
    const held = t.current;
    held.retain();
    // A second insert copies the partly filled segment (copy-on-write).
    var built2: Built = .{ .replaces_last = true };
    const seg2 = try Segment.create(gpa, &.{ .integer, .varchar });
    try built2.segments.append(gpa, seg2);
    try seg2.append(held.segments[0].columns, 0, held.segments[0].len);
    try seg2.append(&.{ ids, ss }, 0, 1);
    try t.publish(gpa, &built2);
    try testing.expectEqual(4, t.current.rows);
    try testing.expectEqual(1, t.current.segments.len);
    // The held version still reads its three rows.
    try testing.expectEqual(3, held.rows);
    try testing.expect(catalog.drop(gpa, "items"));
    try testing.expect(catalog.find("items") == null);
    const b = held.segments[0].batch();
    try testing.expectEqual(3, b.len);
    try testing.expectEqualStrings("a string longer than twelve bytes", b.columns[1].get(2).varchar);
    held.release(gpa);
    try testing.expect(!catalog.drop(gpa, "items"));
}
