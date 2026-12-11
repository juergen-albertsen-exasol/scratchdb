//! Keys of stored rows (change keys-from-files): a table's key indexes
//! hold only the keys of rows held in memory (its design D1), so keys a
//! statement or a commit adds are checked against the stored rows by
//! reading their key columns. `scan` reads the key columns of the stored
//! segments of a list, one key at a time, skipping row groups whose
//! statistics lie outside the range of the keys looked for (design D2),
//! and reports each stored row whose key a probe index holds.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const table_mod = @import("table.zig");
const stored = @import("stored.zig");
const insert = @import("insert.zig");
const cache_mod = @import("cache.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const GroupTable = hash.GroupTable;
const Table = table_mod.Table;
const Segment = table_mod.Segment;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// What to look up for one key: the keys `index` holds from entry `from`
/// on.
pub const Probe = struct {
    index: *const GroupTable,
    from: u32 = 0,

    fn empty(p: Probe) bool {
        return p.index.count() <= p.from;
    }
};

/// Called for a stored row whose key of key `key` is entry `id` of its
/// probe; `columns` are that key's columns of the row's batch. Returns
/// whether to go on.
pub const Hit = struct {
    ctx: *anyopaque,
    hit: *const fn (ctx: *anyopaque, key: usize, id: u32, columns: []const Vector, row: u32) Error!bool,
};

/// Looks the keys of the live rows of the stored ones among `segments` up
/// in `probes` (one per key of `t`, null: not looked up) and calls `hit`
/// for each one found at or after its probe's `from`.
pub fn scan(gpa: std.mem.Allocator, t: *const Table, segments: []const *Segment, probes: []const ?Probe, cache: ?*cache_mod.Cache, d: *Diagnostic, hit: Hit) Error!void {
    var list: std.ArrayList(*Segment) = .empty;
    defer list.deinit(gpa);
    for (segments) |seg| if (seg.stored != null and seg.len > 0) try list.append(gpa, seg);
    if (list.items.len == 0) return;
    for (list.items) |seg| seg.retain();
    const v = table_mod.Version.create(gpa, list.items) catch |err| {
        for (list.items) |seg| seg.release(gpa);
        return err;
    };
    defer v.release(gpa);
    const read = try gpa.alloc(bool, t.columns.len);
    defer gpa.free(read);
    const ranges = try gpa.alloc(?stored.Range, t.columns.len);
    defer gpa.free(ranges);
    for (t.keys, probes, 0..) |*k, probe, ki| {
        const p = probe orelse continue;
        if (p.empty()) continue;
        @memset(read, false);
        @memset(ranges, null);
        for (k.columns) |c| read[c] = true;
        rangesOf(k, p, ranges);
        const cols = try gpa.alloc(Vector, k.columns.len);
        defer gpa.free(cols);
        var s: KeySink = .{ .key = ki, .columns = k.columns, .cols = cols, .probe = p, .hit = hit };
        try stored.push(gpa, v, .{ .read = read, .ranges = ranges, .cache = cache }, d, .{ .ctx = &s, .push = KeySink.push });
        if (s.stopped) return;
    }
}

/// Fails with the `constraint` failure of a duplicate key (values shown in
/// `zone`) when a stored row among `segments` has a key that `probes`
/// hold.
pub fn checkStored(gpa: std.mem.Allocator, t: *const Table, segments: []const *Segment, probes: []const ?Probe, cache: ?*cache_mod.Cache, zone: types.Zone, d: *Diagnostic) Error!void {
    var c: Fail = .{ .t = t, .zone = zone, .d = d };
    try scan(gpa, t, segments, probes, cache, d, .{ .ctx = &c, .hit = Fail.hit });
}

const Fail = struct {
    t: *const Table,
    zone: types.Zone,
    d: *Diagnostic,

    fn hit(ctx: *anyopaque, key: usize, _: u32, columns: []const Vector, row: u32) Error!bool {
        const c: *Fail = @ptrCast(@alignCast(ctx));
        return insert.duplicate(c.d, c.t, &c.t.keys[key], columns, row, c.zone);
    }
};

/// Per column of key `k`, the smallest and largest value `p` holds from
/// its `from` on; none for floating-point columns, whose NaN lies outside
/// Parquet's bounds.
fn rangesOf(k: *const table_mod.Key, p: Probe, ranges: []?stored.Range) void {
    const n = p.index.count();
    for (k.columns, 0..) |c, j| {
        const t = p.index.column_types[j];
        if (t == .real or t == .double) continue;
        var range: ?stored.Range = null;
        var id = p.from;
        while (id < n) : (id += 1) {
            const r = p.index.row(id);
            const value = r.columns[j].get(r.row);
            if (value == .null) continue;
            if (range) |*have| {
                if (types.value.order(t, value, have.min) == .lt) have.min = value;
                if (types.value.order(t, value, have.max) == .gt) have.max = value;
            } else range = .{ .min = value, .max = value };
        }
        ranges[c] = range;
    }
}

const KeySink = struct {
    key: usize,
    columns: []const u16,
    probe: Probe,
    hit: Hit,
    stopped: bool = false,
    /// The key's columns of the batch being looked at.
    cols: []Vector,

    fn push(ctx: *anyopaque, batch: *const Batch) Error!vector.Flow {
        const s: *KeySink = @ptrCast(@alignCast(ctx));
        const cols = s.cols;
        for (cols, s.columns) |*o, c| o.* = batch.columns[c];
        rows: for (0..batch.len) |rr| {
            const r: u32 = @intCast(rr);
            for (cols) |*col| if (!col.isValid(r)) continue :rows;
            const id = s.probe.index.find(cols, r) orelse continue;
            if (id < s.probe.from) continue;
            if (!try s.hit.hit(s.hit.ctx, s.key, id, cols, r)) {
                s.stopped = true;
                return .stop;
            }
        }
        return .more;
    }
};

const testing = std.testing;

test "rangesOf: the range of a probe's new keys, none for floating point (design D2 of keys-from-files)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const column_types = [_]types.SqlType{ .bigint, .double };
    var index: GroupTable = .init(testing.allocator, &column_types);
    defer index.deinit();
    var ints = try Vector.init(a, .bigint, 4);
    var doubles = try Vector.init(a, .double, 4);
    for ([_]i64{ 7, 3, 9, 5 }, [_]f64{ 1.5, -2, 8, 0 }, 0..) |i, x, r| {
        try ints.set(a, @intCast(r), .{ .int = i });
        try doubles.set(a, @intCast(r), .{ .double = x });
    }
    const columns = [_]Vector{ ints, doubles };
    for (0..4) |r| _ = try index.findOrInsert(&columns, @intCast(r));
    try index.commit(&columns, &.{ 0, 1, 2, 3 });
    const key: table_mod.Key = .{ .primary = true, .columns = &.{ 2, 0 }, .index = index };
    var ranges: [3]?stored.Range = .{ null, null, null };
    // Entries from 1 on: 3, 9, 5.
    rangesOf(&key, .{ .index = &index, .from = 1 }, &ranges);
    try testing.expectEqual(@as(?stored.Range, null), ranges[0]);
    try testing.expectEqual(@as(?stored.Range, null), ranges[1]);
    try testing.expectEqual(@as(i64, 3), ranges[2].?.min.int);
    try testing.expectEqual(@as(i64, 9), ranges[2].?.max.int);
}
