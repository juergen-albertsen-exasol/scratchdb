//! Tables held in memory (design D2 of in-memory-tables): per table its
//! columns, defaults and key indexes. Its rows are a version, which the
//! catalog's snapshots list next to the table (design D1 of transactions),
//! so that each snapshot sees the rows of its own point in time. A
//! version is an immutable list of segments; a segment holds up to
//! `batch_size` rows in the executor's vector layout, its strings and
//! lists in its own arena, so a scan pushes it as a batch without copying.
//! Tables, versions and segments are reference counted: snapshots and
//! statements hold what they read, and a dropped or replaced table's data
//! lives until the last of them is done.
//!
//! Statements of one database run one at a time, under the database's
//! lock (design D6 of transactions), so counts are plain integers. The
//! catalog that holds tables is `catalog.zig`.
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
    /// The table's identity (design D5 of data-directory).
    id: u64 = 0,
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
    /// The table's identity, unique in its database for as long as the
    /// database exists (design D5 of data-directory): the write-ahead log
    /// addresses rows to it.
    id: u64,
    name: []const u8,
    columns: []Column,
    defaults: []?[]const u8,
    /// Each key's index holds the keys of the newest committed version
    /// (design D4 of transactions); while the table is private to the
    /// transaction that created it, the keys of that transaction's rows.
    keys: []Key,
    /// False until the transaction that created the table commits: until
    /// then inserts go straight into the key indexes.
    committed: bool = false,
    refs: u32 = 1,

    /// An empty table as `def` says (copied).
    pub fn create(gpa: std.mem.Allocator, def: Definition) error{OutOfMemory}!*Table {
        const t = try gpa.create(Table);
        errdefer gpa.destroy(t);
        t.* = .{ .arena = .init(gpa), .id = def.id, .name = undefined, .columns = undefined, .defaults = undefined, .keys = &.{} };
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
        return t;
    }

    fn destroy(t: *Table, gpa: std.mem.Allocator) void {
        for (t.keys) |*k| k.index.deinit();
        t.arena.deinit();
        gpa.destroy(t);
    }

    pub fn retain(t: *Table) void {
        t.refs += 1;
    }

    pub fn release(t: *Table, gpa: std.mem.Allocator) void {
        t.refs -= 1;
        if (t.refs == 0) t.destroy(gpa);
    }

    pub fn columnTypes(t: *const Table, a: std.mem.Allocator) error{OutOfMemory}![]SqlType {
        const out = try a.alloc(SqlType, t.columns.len);
        for (out, t.columns) |*o, c| o.* = c.type;
        return out;
    }
};

/// The version after `old` with the rows of `built` (design D2 of
/// in-memory-tables): `old`'s segments and the new ones. Consumes
/// `built`'s segments; `old` stays as it is.
pub fn extend(gpa: std.mem.Allocator, old: *const Version, built: *Built) error{OutOfMemory}!*Version {
    const kept = if (built.replaces_last) old.segments[0 .. old.segments.len - 1] else old.segments;
    const all = try gpa.alloc(*Segment, kept.len + built.segments.items.len);
    defer gpa.free(all);
    @memcpy(all[0..kept.len], kept);
    @memcpy(all[kept.len..], built.segments.items);
    const v = try Version.create(gpa, all);
    for (kept) |seg| seg.retain();
    built.segments.clearRetainingCapacity();
    built.deinit(gpa);
    return v;
}

/// The version of `onto`'s rows followed by the rows of `from` from row
/// `offset` on (design D5 of transactions: a commit's rows rebased onto
/// rows committed meanwhile). A partly filled last segment of `onto` is
/// copied and filled up, so the table does not fragment.
pub fn rebase(gpa: std.mem.Allocator, onto: *const Version, from: *const Version, offset: u64, column_types: []const SqlType) error{OutOfMemory}!*Version {
    var built: Built = .{};
    defer built.deinit(gpa);
    var skip = offset;
    for (from.segments) |src| {
        if (skip >= src.len) {
            skip -= src.len;
            continue;
        }
        var at: u32 = @intCast(skip);
        skip = 0;
        while (at < src.len) {
            const target = try built.room(gpa, onto, column_types);
            const take = @min(vector.batch_size - target.len, src.len - at);
            try target.append(src.columns, at, take);
            at += take;
            built.rows += take;
        }
    }
    return extend(gpa, onto, &built);
}

/// The private result of an insert (design D7): new segments, the first
/// one possibly starting with a copy of the table's partly filled last
/// segment, which the new version then lists instead.
pub const Built = struct {
    segments: std.ArrayList(*Segment) = .empty,
    /// Rows the statement inserted (without the copied ones).
    rows: u64 = 0,
    replaces_last: bool = false,

    pub fn deinit(b: *Built, gpa: std.mem.Allocator) void {
        for (b.segments.items) |seg| seg.release(gpa);
        b.segments.deinit(gpa);
        b.* = .{};
    }

    /// The segment new rows go into: the last one, or a new one when it is
    /// full. The first new segment starts with a copy of `onto`'s partly
    /// filled last segment (copy-on-write, design D2 of in-memory-tables).
    pub fn room(b: *Built, gpa: std.mem.Allocator, onto: *const Version, column_types: []const SqlType) error{OutOfMemory}!*Segment {
        if (b.segments.items.len > 0 and !b.segments.items[b.segments.items.len - 1].full()) {
            return b.segments.items[b.segments.items.len - 1];
        }
        const seg = try Segment.create(gpa, column_types);
        b.segments.append(gpa, seg) catch |err| {
            seg.release(gpa);
            return err;
        };
        const old = onto.segments;
        if (b.segments.items.len == 1 and old.len > 0 and !old[old.len - 1].full()) {
            const last = old[old.len - 1];
            try seg.append(last.columns, 0, last.len);
            b.replaces_last = true;
        }
        return seg;
    }
};

const testing = std.testing;

/// A version of `n` rows of one `INTEGER` column, `first ..`.
fn intVersion(gpa: std.mem.Allocator, first: i64, n: u32) !*Version {
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var built: Built = .{};
    defer built.deinit(gpa);
    var col = try Vector.init(a, .integer, vector.batch_size);
    var done: u32 = 0;
    while (done < n) {
        const take = @min(vector.batch_size, n - done);
        for (0..take) |i| try col.set(a, @intCast(i), .{ .int = first + done + @as(i64, @intCast(i)) });
        var at: u32 = 0;
        while (at < take) {
            const seg = try built.room(gpa, empty, &.{.integer});
            const k = @min(vector.batch_size - seg.len, take - at);
            try seg.append(&.{col}, at, k);
            at += k;
        }
        done += take;
    }
    built.rows = n;
    return extend(gpa, empty, &built);
}

fn expectRows(v: *const Version, want: []const i64) !void {
    var k: usize = 0;
    for (v.segments) |seg| {
        for (0..seg.len) |i| {
            try testing.expectEqual(want[k], seg.columns[0].get(@intCast(i)).int);
            k += 1;
        }
    }
    try testing.expectEqual(want.len, k);
    try testing.expectEqual(want.len, v.rows);
}

test "rebase refills a partly filled last segment across a segment boundary" {
    const gpa = testing.allocator;
    const onto = try intVersion(gpa, 0, 2000);
    defer onto.release(gpa);
    // The transaction's version: 10 rows it saw, then 100 of its own.
    const mine = try intVersion(gpa, 10_000, 110);
    defer mine.release(gpa);
    const v = try rebase(gpa, onto, mine, 10, &.{.integer});
    defer v.release(gpa);
    try testing.expectEqual(2, v.segments.len);
    try testing.expectEqual(vector.batch_size, v.segments[0].len);
    var want: [2100]i64 = undefined;
    for (want[0..2000], 0..) |*w, i| w.* = @intCast(i);
    for (want[2000..], 0..) |*w, i| w.* = 10_010 + @as(i64, @intCast(i));
    try expectRows(v, &want);
    // `onto` is unchanged.
    try testing.expectEqual(2000, onto.rows);
    try testing.expectEqual(1, onto.segments.len);
}

test "rebase of no rows, and onto an exactly full last segment" {
    const gpa = testing.allocator;
    const onto = try intVersion(gpa, 0, vector.batch_size);
    defer onto.release(gpa);
    const mine = try intVersion(gpa, 100, 5);
    defer mine.release(gpa);
    const same = try rebase(gpa, onto, mine, 5, &.{.integer});
    defer same.release(gpa);
    try testing.expectEqual(1, same.segments.len);
    try testing.expect(same.segments[0] == onto.segments[0]);
    const v = try rebase(gpa, onto, mine, 2, &.{.integer});
    defer v.release(gpa);
    // The full segment is shared, the new rows start a segment of their own.
    try testing.expectEqual(2, v.segments.len);
    try testing.expect(v.segments[0] == onto.segments[0]);
    try testing.expectEqual(3, v.segments[1].len);
    try testing.expectEqual(102, v.segments[1].columns[0].get(0).int);
    try testing.expectEqual(vector.batch_size + 3, v.rows);
}
