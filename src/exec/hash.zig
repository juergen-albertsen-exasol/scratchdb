//! Hashing and "not distinct" equality of vector values (design D5 of
//! zig-filters-sorting-limits), shared by `DISTINCT`, long `IN` lists, hash
//! aggregation and, later, joins. Two values are not distinct when both
//! are NULL, or both are equal as `=` compares them: NaN equals NaN, -0.0
//! equals 0.0. Values compared or hashed together have the same type.
//!
//! `GroupTable` is the hash table of distinct rows that `DISTINCT` and hash
//! aggregation share (design D4 of zig-aggregation), and the build table of hash joins.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const sort = @import("sort.zig");
const Vector = vector.Vector;
const SqlType = types.SqlType;

const null_hash: u64 = 0x9e37_79b9_7f4a_7c15;

fn slot(v: *const Vector, row: u32) u32 {
    return if (v.constant) 0 else row;
}

fn mix(seed: u64, bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, bytes);
}

/// The hash of the value at `row`, combined with `seed`.
pub fn hashValue(v: *const Vector, row: u32, seed: u64) u64 {
    if (!v.isValid(row)) return mix(seed, std.mem.asBytes(&null_hash));
    const s = slot(v, row);
    return switch (v.data) {
        .none => mix(seed, std.mem.asBytes(&null_hash)),
        .boolean => |d| mix(seed, d[s .. s + 1]),
        inline .i8, .i16, .i32, .i64, .i128 => |d| mix(seed, std.mem.asBytes(&d[s])),
        .f32 => |d| blk: {
            const x = canonical(d[s]);
            break :blk mix(seed, std.mem.asBytes(&x));
        },
        .f64 => |d| blk: {
            const x = canonical(d[s]);
            break :blk mix(seed, std.mem.asBytes(&x));
        },
        .string => |d| mix(seed, d[s].slice()),
        // By length, so that `1 month` and `30 days` hash alike.
        .interval => |d| blk: {
            const x = types.interval.normalized(d[s]);
            break :blk mix(seed, std.mem.asBytes(&x));
        },
        .list, .@"struct" => hashOf(v.type, v.get(row), seed),
    };
}

/// The hash of a non-NULL value of type `t`, as `hashValue` hashes it in a
/// vector: lists element by element (design D7 of list-values), NULL
/// elements as NULLs, so lists that compare equal hash alike.
fn hashOf(t: SqlType, v: types.Value, seed: u64) u64 {
    return switch (v) {
        .null => mix(seed, std.mem.asBytes(&null_hash)),
        .boolean => |b| mix(seed, &.{@intFromBool(b)}),
        .int => |i| mix(seed, std.mem.asBytes(&i)),
        .decimal => |i| mix(seed, std.mem.asBytes(&i)),
        .double => |d| blk: {
            const x = canonical(d);
            break :blk mix(seed, std.mem.asBytes(&x));
        },
        .varchar => |s| mix(seed, s),
        .interval => |i| blk: {
            const x = types.interval.normalized(i);
            break :blk mix(seed, std.mem.asBytes(&x));
        },
        .list => |l| blk: {
            var h = mix(seed, std.mem.asBytes(&l.len));
            for (0..l.len) |k| h = hashOf(t.elementType(), l.element(@intCast(k)), h);
            break :blk h;
        },
        .@"struct" => |st| blk: {
            var h = seed;
            for (t.@"struct".fields, 0..) |f, k| h = hashOf(f.type, st.field(@intCast(k)), h);
            break :blk h;
        },
    };
}

/// One NaN, and 0.0 for both zeros, so that values equal as `=` compares
/// them hash alike. A `REAL` is widened first (exactly).
fn canonical(x: anytype) f64 {
    if (std.math.isNan(x)) return std.math.nan(f64);
    if (x == 0) return 0;
    return x;
}

/// The hash of a row over several columns.
pub fn hashRow(columns: []const Vector, row: u32) u64 {
    var h: u64 = 0;
    for (columns) |*c| h = hashValue(c, row, h);
    return h;
}

/// Whether the value at row `i` of `x` and row `j` of `y` are not distinct.
pub fn equalAt(x: *const Vector, i: u32, y: *const Vector, j: u32) bool {
    const xv = x.isValid(i);
    const yv = y.isValid(j);
    if (!xv or !yv) return xv == yv;
    const a = slot(x, i);
    const b = slot(y, j);
    return switch (x.data) {
        .none => true,
        .boolean => |d| d[a] == y.data.boolean[b],
        .i8 => |d| d[a] == y.data.i8[b],
        .i16 => |d| d[a] == y.data.i16[b],
        .i32 => |d| d[a] == y.data.i32[b],
        .i64 => |d| d[a] == y.data.i64[b],
        .i128 => |d| d[a] == y.data.i128[b],
        .f32 => |d| blk: {
            const p = d[a];
            const q = y.data.f32[b];
            break :blk (std.math.isNan(p) and std.math.isNan(q)) or p == q;
        },
        .f64 => |d| blk: {
            const p = d[a];
            const q = y.data.f64[b];
            break :blk (std.math.isNan(p) and std.math.isNan(q)) or p == q;
        },
        .string => |d| std.mem.eql(u8, d[a].slice(), y.data.string[b].slice()),
        .interval => |d| types.interval.compare(d[a], y.data.interval[b]) == .eq,
        .list, .@"struct" => types.value.order(x.type, x.get(i), y.get(j)) == .eq,
    };
}

/// Whether row `i` of `xs` and row `j` of `ys` are not distinct in every
/// column.
pub fn equalRows(xs: []const Vector, i: u32, ys: []const Vector, j: u32) bool {
    for (xs, ys) |*x, *y| {
        if (!equalAt(x, i, y, j)) return false;
    }
    return true;
}

/// The size of an open-addressing table for `n` entries at most half full:
/// a power of two.
pub fn tableSize(n: usize) usize {
    return std.math.ceilPowerOfTwoAssert(usize, @max(16, n * 2));
}

/// A set of distinct rows, each with an id (0, 1, ... in insertion order):
/// open addressing with linear probing over ids and stored hashes, grown at
/// 50% load. A row found new in a batch refers to that batch until
/// `commit` copies the batch's new rows into the table's storage (strings
/// included, so they outlive the batch). Memory O(rows), from the
/// allocator given to `init`.
pub const GroupTable = struct {
    gpa: std.mem.Allocator,
    column_types: []const SqlType,
    storage: std.heap.ArenaAllocator,
    chunks: std.ArrayList([]Vector) = .empty,
    /// Per row id: where the row is stored.
    refs: std.ArrayList(Ref) = .empty,
    hashes: std.ArrayList(u64) = .empty,
    /// Id + 1; 0 is empty.
    table: []u32 = &.{},
    /// The first id not yet committed.
    committed: u32 = 0,

    /// A stored row; `chunk == pending` means row `row` of the batch being
    /// inserted.
    const Ref = struct { chunk: u32, row: u32 };
    const pending = std.math.maxInt(u32);

    pub const Found = struct { id: u32, new: bool };

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType) GroupTable {
        return .{ .gpa = gpa, .column_types = column_types, .storage = .init(gpa) };
    }

    pub fn deinit(t: *GroupTable) void {
        t.chunks.deinit(t.gpa);
        t.refs.deinit(t.gpa);
        t.hashes.deinit(t.gpa);
        t.gpa.free(t.table);
        t.storage.deinit();
    }

    /// The bytes the table holds (design D4 of memory-limit).
    pub fn bytesAllocated(t: *const GroupTable) usize {
        return t.storage.queryCapacity() +
            t.chunks.capacity * @sizeOf([]Vector) +
            t.refs.capacity * @sizeOf(Ref) +
            t.hashes.capacity * @sizeOf(u64) +
            t.table.len * @sizeOf(u32);
    }

    /// Number of rows (ids).
    pub fn count(t: *const GroupTable) u32 {
        return @intCast(t.refs.items.len);
    }

    /// The id of row `i` of `columns`: an existing row's, or a new one.
    pub fn findOrInsert(t: *GroupTable, columns: []const Vector, i: u32) error{OutOfMemory}!Found {
        try t.reserve(t.refs.items.len + 1);
        const h = hashRow(columns, i);
        const mask = t.table.len - 1;
        var pos = h & mask;
        while (t.table[pos] != 0) : (pos = (pos + 1) & mask) {
            const k = t.table[pos] - 1;
            if (t.hashes.items[k] != h) continue;
            const r = t.refs.items[k];
            const stored = if (r.chunk == pending) columns else t.chunks.items[r.chunk];
            if (equalRows(stored, r.row, columns, i)) return .{ .id = k, .new = false };
        }
        try t.refs.ensureUnusedCapacity(t.gpa, 1);
        try t.hashes.ensureUnusedCapacity(t.gpa, 1);
        t.refs.appendAssumeCapacity(.{ .chunk = pending, .row = i });
        t.hashes.appendAssumeCapacity(h);
        t.table[pos] = @intCast(t.refs.items.len);
        return .{ .id = @intCast(t.refs.items.len - 1), .new = true };
    }

    /// The id of the committed row equal to row `i` of `columns`, if any
    /// (a lookup without insert, for join probes).
    pub fn find(t: *const GroupTable, columns: []const Vector, i: u32) ?u32 {
        if (t.table.len == 0) return null;
        const h = hashRow(columns, i);
        const mask = t.table.len - 1;
        var pos = h & mask;
        while (t.table[pos] != 0) : (pos = (pos + 1) & mask) {
            const k = t.table[pos] - 1;
            if (t.hashes.items[k] != h) continue;
            const r = t.refs.items[k];
            if (r.chunk == pending) continue;
            if (equalRows(t.chunks.items[r.chunk], r.row, columns, i)) return k;
        }
        return null;
    }

    /// `find` with the row's hash given (design D3 of parallel-joins).
    pub fn findHashed(t: *const GroupTable, columns: []const Vector, i: u32, h: u64) ?u32 {
        if (t.table.len == 0) return null;
        const mask = t.table.len - 1;
        var pos = h & mask;
        while (t.table[pos] != 0) : (pos = (pos + 1) & mask) {
            const k = t.table[pos] - 1;
            if (t.hashes.items[k] != h) continue;
            const r = t.refs.items[k];
            if (r.chunk == pending) continue;
            if (equalRows(t.chunks.items[r.chunk], r.row, columns, i)) return k;
        }
        return null;
    }

    /// Makes `columns` a chunk of the table without copying it: they must
    /// outlive the table (design D3 of parallel-joins). Rows of it are
    /// added by `insertHashed`. Every row added before must be committed.
    pub fn adopt(t: *GroupTable, columns: []Vector) error{OutOfMemory}!u32 {
        std.debug.assert(t.committed == t.refs.items.len);
        try t.chunks.append(t.gpa, columns);
        return @intCast(t.chunks.items.len - 1);
    }

    /// The id of row `i` of the adopted chunk `chunk` (hash `h`): an
    /// existing row's, or a new one, committed at once.
    pub fn insertHashed(t: *GroupTable, chunk: u32, i: u32, h: u64) error{OutOfMemory}!Found {
        try t.reserve(t.refs.items.len + 1);
        const columns = t.chunks.items[chunk];
        const mask = t.table.len - 1;
        var pos = h & mask;
        while (t.table[pos] != 0) : (pos = (pos + 1) & mask) {
            const k = t.table[pos] - 1;
            if (t.hashes.items[k] != h) continue;
            const r = t.refs.items[k];
            if (equalRows(t.chunks.items[r.chunk], r.row, columns, i)) return .{ .id = k, .new = false };
        }
        try t.refs.ensureUnusedCapacity(t.gpa, 1);
        try t.hashes.ensureUnusedCapacity(t.gpa, 1);
        t.refs.appendAssumeCapacity(.{ .chunk = chunk, .row = i });
        t.hashes.appendAssumeCapacity(h);
        t.table[pos] = @intCast(t.refs.items.len);
        t.committed = @intCast(t.refs.items.len);
        return .{ .id = @intCast(t.refs.items.len - 1), .new = true };
    }

    /// Copies the rows added since the last commit: rows `sel` of
    /// `columns`, in the order they were added.
    pub fn commit(t: *GroupTable, columns: []const Vector, sel: []const u16) error{OutOfMemory}!void {
        const first = t.committed;
        std.debug.assert(sel.len == t.refs.items.len - first);
        if (sel.len == 0) return;
        const chunk: u32 = @intCast(t.chunks.items.len);
        try t.chunks.ensureUnusedCapacity(t.gpa, 1);
        t.chunks.appendAssumeCapacity(try sort.copyRows(t.storage.allocator(), t.column_types, columns, @intCast(sel.len), sel));
        for (t.refs.items[first..], 0..) |*r, j| r.* = .{ .chunk = chunk, .row = @intCast(j) };
        t.committed = @intCast(t.refs.items.len);
    }

    /// The stored row of a committed id.
    pub fn row(t: *const GroupTable, id: u32) struct { columns: []const Vector, row: u32 } {
        const r = t.refs.items[id];
        return .{ .columns = t.chunks.items[r.chunk], .row = r.row };
    }

    /// The id of the first row of `t` that `other` holds, if any (design
    /// D4 of transactions: a transaction's keys checked at commit). Every
    /// row of `t` must be committed.
    pub fn firstIn(t: *const GroupTable, other: *const GroupTable) ?u32 {
        for (0..t.count()) |k| {
            const id: u32 = @intCast(k);
            const r = t.row(id);
            if (other.find(r.columns, r.row) != null) return id;
        }
        return null;
    }

    /// Adds every row of `from`, which must all be committed and absent
    /// from `t`; on failure `t` may hold some of them uncommitted, which
    /// `truncate` takes back out.
    pub fn addAll(t: *GroupTable, from: *const GroupTable) error{OutOfMemory}!void {
        var sel: std.ArrayList(u16) = .empty;
        defer sel.deinit(t.gpa);
        var id: u32 = 0;
        const n = from.count();
        while (id < n) {
            // The ids of one chunk come one after another.
            const chunk = from.refs.items[id].chunk;
            const columns = from.chunks.items[chunk];
            sel.clearRetainingCapacity();
            while (id < n and from.refs.items[id].chunk == chunk) : (id += 1) {
                const r = from.refs.items[id].row;
                const found = try t.findOrInsert(columns, r);
                std.debug.assert(found.new);
                try sel.append(t.gpa, @intCast(r));
            }
            try t.commit(columns, sel.items);
        }
    }

    /// Removes the rows with ids `n` and above, newest first (design D8 of
    /// in-memory-tables: an insert that fails takes its keys back out of
    /// a key index). Each is unlinked from its probe sequence by backward
    /// shifting, O(1) expected per row. Chunks holding only removed rows
    /// are dropped from the list; their bytes stay in the storage arena
    /// until `deinit`.
    pub fn truncate(t: *GroupTable, n: u32) void {
        const mask = t.table.len -% 1;
        var id = t.refs.items.len;
        while (id > n) {
            id -= 1;
            var pos = t.hashes.items[id] & mask;
            while (t.table[pos] != id + 1) pos = (pos + 1) & mask;
            // Backward shift: move later entries of the probe run into the
            // hole unless their home slot lies cyclically in (hole, entry].
            var hole = pos;
            var j = pos;
            while (true) {
                j = (j + 1) & mask;
                if (t.table[j] == 0) break;
                const home = t.hashes.items[t.table[j] - 1] & mask;
                const stays = if (hole <= j) (home > hole and home <= j) else (home > hole or home <= j);
                if (stays) continue;
                t.table[hole] = t.table[j];
                hole = j;
            }
            t.table[hole] = 0;
        }
        t.refs.shrinkRetainingCapacity(n);
        t.hashes.shrinkRetainingCapacity(n);
        t.committed = @min(t.committed, n);
        // Committed ids come first, their chunks in id order.
        const keep: usize = if (t.committed == 0) 0 else t.refs.items[t.committed - 1].chunk + 1;
        t.chunks.shrinkRetainingCapacity(keep);
    }

    /// Grows the table so that `n` entries keep it at most half full.
    fn reserve(t: *GroupTable, n: usize) error{OutOfMemory}!void {
        if (n * 2 <= t.table.len) return;
        const size = tableSize(n);
        const table = try t.gpa.alloc(u32, size);
        @memset(table, 0);
        for (t.hashes.items, 0..) |h, k| {
            var pos = h & (size - 1);
            while (table[pos] != 0) pos = (pos + 1) & (size - 1);
            table[pos] = @intCast(k + 1);
        }
        t.gpa.free(t.table);
        t.table = table;
    }
};

const testing = std.testing;

test "NULLs, NaN and signed zeros are not distinct; hashes agree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const values = [_]?f64{ null, null, std.math.nan(f64), -std.math.nan(f64), 0.0, -0.0, 1.5, 2.5 };
    var v = try Vector.init(a, .double, values.len);
    for (values, 0..) |x, i| try v.set(a, @intCast(i), if (x) |d| .{ .double = d } else .null);
    // Pairs (0,1), (2,3), (4,5) are not distinct; 6 and 7 differ.
    var i: u32 = 0;
    while (i < 6) : (i += 2) {
        try testing.expect(equalAt(&v, i, &v, i + 1));
        try testing.expectEqual(hashValue(&v, i, 7), hashValue(&v, i + 1, 7));
    }
    try testing.expect(!equalAt(&v, 6, &v, 7));
    try testing.expect(!equalAt(&v, 0, &v, 4)); // NULL vs 0.0
    try testing.expect(!equalAt(&v, 2, &v, 6)); // NaN vs 1.5
}

test "intervals: equal lengths are not distinct and hash alike" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const day = types.interval.day_us;
    const values = [_]types.Interval{ .{ .months = 1 }, .{ .days = 30 }, .{ .micros = 30 * day }, .{ .days = 1 }, .{ .micros = day } };
    var v = try Vector.init(a, .interval, values.len);
    for (values, 0..) |x, i| try v.set(a, @intCast(i), .{ .interval = x });
    try testing.expect(equalAt(&v, 0, &v, 1) and equalAt(&v, 1, &v, 2));
    try testing.expectEqual(hashValue(&v, 0, 3), hashValue(&v, 2, 3));
    try testing.expect(equalAt(&v, 3, &v, 4));
    try testing.expectEqual(hashValue(&v, 3, 3), hashValue(&v, 4, 3));
    try testing.expect(!equalAt(&v, 0, &v, 3));
    try testing.expectEqual(std.math.Order.eq, sort.orderAt(&v, 0, &v, 1));
    try testing.expectEqual(std.math.Order.gt, sort.orderAt(&v, 0, &v, 3));
}

test "REAL: NULLs, NaN and signed zeros are not distinct; small integers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const values = [_]?f32{ null, null, std.math.nan(f32), -std.math.nan(f32), 0.0, -0.0, 1.5, 2.5 };
    var v = try Vector.init(a, .real, values.len);
    for (values, 0..) |x, i| try v.set(a, @intCast(i), if (x) |d| .{ .double = d } else .null);
    try testing.expect(v.data == .f32);
    var i: u32 = 0;
    while (i < 6) : (i += 2) {
        try testing.expect(equalAt(&v, i, &v, i + 1));
        try testing.expectEqual(hashValue(&v, i, 7), hashValue(&v, i + 1, 7));
    }
    try testing.expect(!equalAt(&v, 6, &v, 7));
    try testing.expect(!equalAt(&v, 2, &v, 6));
    // A REAL hashes as the DOUBLE of the same value.
    var d = try Vector.init(a, .double, 1);
    try d.set(a, 0, .{ .double = 1.5 });
    try testing.expectEqual(hashValue(&v, 6, 7), hashValue(&d, 0, 7));
    var t = try Vector.init(a, .tinyint, 3);
    var s = try Vector.init(a, .smallint, 3);
    for ([_]i64{ -128, 127, -128 }, 0..) |x, j| try t.set(a, @intCast(j), .{ .int = x });
    for ([_]i64{ -32768, 32767, -32768 }, 0..) |x, j| try s.set(a, @intCast(j), .{ .int = x });
    try testing.expect(equalAt(&t, 0, &t, 2) and !equalAt(&t, 0, &t, 1));
    try testing.expect(equalAt(&s, 0, &s, 2) and !equalAt(&s, 0, &s, 1));
    try testing.expectEqual(hashValue(&t, 0, 3), hashValue(&t, 2, 3));
    try testing.expectEqual(hashValue(&s, 0, 3), hashValue(&s, 2, 3));
}

test "strings, integers, decimals, booleans; rows over columns" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = try Vector.init(a, .varchar, 3);
    try s.set(a, 0, .{ .varchar = "a string longer than twelve" });
    try s.set(a, 1, .{ .varchar = "a string longer than twelve" });
    try s.set(a, 2, .{ .varchar = "short" });
    var n = try Vector.init(a, .bigint, 3);
    try n.set(a, 0, .{ .int = 1 });
    try n.set(a, 1, .{ .int = 2 });
    try n.set(a, 2, .{ .int = 1 });
    try testing.expect(equalAt(&s, 0, &s, 1));
    try testing.expect(!equalAt(&s, 0, &s, 2));
    try testing.expectEqual(hashValue(&s, 0, 0), hashValue(&s, 1, 0));
    const columns = [_]Vector{ s, n };
    try testing.expect(!equalRows(&columns, 0, &columns, 1));
    try testing.expect(hashRow(&columns, 0) != hashRow(&columns, 1));
    var d = try Vector.init(a, @import("../types.zig").sql_type.decimal(30, 2), 2);
    try d.set(a, 0, .{ .decimal = 150 });
    try d.set(a, 1, .{ .decimal = 150 });
    try testing.expect(equalAt(&d, 0, &d, 1));
    var b = try Vector.init(a, .boolean, 2);
    try b.set(a, 0, .{ .boolean = true });
    try b.set(a, 1, .{ .boolean = false });
    try testing.expect(!equalAt(&b, 0, &b, 1));
    // A constant vector compares at any row.
    const c = try Vector.initConstant(a, .bigint, .{ .int = 1 }, 3);
    try testing.expect(equalAt(&c, 2, &n, 0));
    try testing.expectEqual(hashValue(&c, 2, 0), hashValue(&n, 2, 0));
}

test "group table: ids in insertion order, rows survive their batch" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const column_types = [_]SqlType{.varchar};
    var t = GroupTable.init(testing.allocator, &column_types);
    defer t.deinit();
    const long = "a string longer than twelve";
    // Two batches; the second repeats one row of the first and adds one.
    for ([_][]const ?[]const u8{ &.{ long, null, long, "x" }, &.{ "x", "y", null } }, 0..) |values, b| {
        var buf: [64]u8 = undefined;
        var v = try Vector.init(a, .varchar, @intCast(values.len));
        for (values, 0..) |x, i| {
            // Long strings in a buffer that is overwritten after the batch.
            if (x) |s| {
                @memcpy(buf[0..s.len], s);
                try v.set(a, @intCast(i), .{ .varchar = buf[0..s.len] });
            }
        }
        const columns = [_]Vector{v};
        var sel: [8]u16 = undefined;
        var n: usize = 0;
        for (0..values.len) |i| {
            const f = try t.findOrInsert(&columns, @intCast(i));
            if (f.new) {
                sel[n] = @intCast(i);
                n += 1;
            }
            const expected: u32 = switch (b) {
                0 => ([_]u32{ 0, 1, 0, 2 })[i],
                else => ([_]u32{ 2, 3, 1 })[i],
            };
            try testing.expectEqual(expected, f.id);
        }
        try t.commit(&columns, sel[0..n]);
        @memset(&buf, 'Z');
    }
    try testing.expectEqual(4, t.count());
    const r0 = t.row(0);
    try testing.expectEqualStrings(long, r0.columns[0].get(r0.row).varchar);
    const r1 = t.row(1);
    try testing.expectEqual(types.Value.null, r1.columns[0].get(r1.row));
    const r3 = t.row(3);
    try testing.expectEqualStrings("y", r3.columns[0].get(r3.row).varchar);
    // Lookups without insert.
    var probe = try Vector.init(a, .varchar, 3);
    try probe.set(a, 0, .{ .varchar = "y" });
    try probe.set(a, 2, .{ .varchar = "absent" });
    const pc = [_]Vector{probe};
    try testing.expectEqual(3, t.find(&pc, 0).?);
    try testing.expectEqual(1, t.find(&pc, 1).?);
    try testing.expectEqual(null, t.find(&pc, 2));
    try testing.expectEqual(4, t.count());
}

test "GroupTable.truncate removes the newest rows and keeps the others findable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const column_types = [_]SqlType{.bigint};
    var t = GroupTable.init(testing.allocator, &column_types);
    defer t.deinit();
    // Three committed batches of 50 (rehashes on the way), then 20 pending.
    var batch = try Vector.init(a, .bigint, 50);
    var sel: [50]u16 = undefined;
    for (0..3) |b| {
        for (0..50) |i| {
            try batch.set(a, @intCast(i), .{ .int = @intCast(b * 50 + i) });
            sel[i] = @intCast(i);
        }
        for (0..50) |i| try testing.expect((try t.findOrInsert(&.{batch}, @intCast(i))).new);
        try t.commit(&.{batch}, &sel);
    }
    for (0..20) |i| {
        try batch.set(a, @intCast(i), .{ .int = @intCast(1000 + i) });
        try testing.expect((try t.findOrInsert(&.{batch}, @intCast(i))).new);
    }
    try testing.expectEqual(170, t.count());
    t.truncate(70);
    try testing.expectEqual(70, t.count());
    try testing.expectEqual(2, t.chunks.items.len);
    var probe = try Vector.init(a, .bigint, 1);
    for (0..150) |v| {
        try probe.set(a, 0, .{ .int = @intCast(v) });
        const found = t.find(&.{probe}, 0);
        if (v < 70) try testing.expectEqual(@as(?u32, @intCast(v)), found) else try testing.expectEqual(@as(?u32, null), found);
    }
    // Removed keys insert again as new rows; kept ones are found.
    try probe.set(a, 0, .{ .int = 120 });
    try testing.expectEqual(GroupTable.Found{ .id = 70, .new = true }, try t.findOrInsert(&.{probe}, 0));
    try t.commit(&.{probe}, &.{0});
    try probe.set(a, 0, .{ .int = 3 });
    try testing.expectEqual(GroupTable.Found{ .id = 3, .new = false }, try t.findOrInsert(&.{probe}, 0));
    t.truncate(0);
    try testing.expectEqual(0, t.count());
    try testing.expectEqual(@as(?u32, null), t.find(&.{probe}, 0));
}

test "GroupTable.firstIn and addAll: a transaction's keys checked and merged" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const column_types = [_]SqlType{.varchar};
    var committed = GroupTable.init(testing.allocator, &column_types);
    defer committed.deinit();
    var private = GroupTable.init(testing.allocator, &column_types);
    defer private.deinit();
    // Committed: k0 .. k9; private: two batches, k10 .. k14 and k15 .. k19.
    var batch = try Vector.init(a, .varchar, 10);
    var sel: [10]u16 = undefined;
    for (0..10) |i| {
        try batch.set(a, @intCast(i), .{ .varchar = try std.fmt.allocPrint(a, "a key longer than twelve: {d}", .{i}) });
        sel[i] = @intCast(i);
        _ = try committed.findOrInsert(&.{batch}, @intCast(i));
    }
    try committed.commit(&.{batch}, &sel);
    for (0..2) |b| {
        for (0..5) |i| {
            try batch.set(a, @intCast(i), .{ .varchar = try std.fmt.allocPrint(a, "a key longer than twelve: {d}", .{10 + b * 5 + i}) });
            _ = try private.findOrInsert(&.{batch}, @intCast(i));
        }
        try private.commit(&.{batch}, sel[0..5]);
    }
    try testing.expectEqual(@as(?u32, null), private.firstIn(&committed));
    try committed.addAll(&private);
    try testing.expectEqual(20, committed.count());
    try testing.expectEqual(@as(?u32, 0), private.firstIn(&committed));
    var probe = try Vector.init(a, .varchar, 1);
    try probe.set(a, 0, .{ .varchar = "a key longer than twelve: 17" });
    try testing.expectEqual(@as(?u32, 17), committed.find(&.{probe}, 0));
}

test "adopted chunks: insertHashed and findHashed agree with findOrInsert and find" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key_types = [_]SqlType{ .bigint, .varchar };
    const n = 300;
    var chunks: [2][]Vector = undefined;
    for (&chunks, 0..) |*chunk, c| {
        chunk.* = try a.alloc(Vector, 2);
        chunk.*[0] = try Vector.init(a, .bigint, n);
        chunk.*[1] = try Vector.init(a, .varchar, n);
        for (0..n) |i| {
            const k: i64 = @intCast((i + c * 100) % 250);
            try chunk.*[0].set(a, @intCast(i), .{ .int = k });
            try chunk.*[1].set(a, @intCast(i), if (@mod(k, 7) == 0) .null else .{ .varchar = if (@mod(k, 2) == 0) "an even key, longer than twelve" else "odd" });
        }
    }
    var adopted = GroupTable.init(testing.allocator, &key_types);
    defer adopted.deinit();
    var copied = GroupTable.init(testing.allocator, &key_types);
    defer copied.deinit();
    var sel: [n]u16 = undefined;
    for (chunks) |chunk| {
        const c = try adopted.adopt(chunk);
        var fresh: usize = 0;
        for (0..n) |i| {
            const row: u32 = @intCast(i);
            const h = hashRow(chunk, row);
            const x = try adopted.insertHashed(c, row, h);
            const y = try copied.findOrInsert(chunk, row);
            try testing.expectEqual(y.id, x.id);
            try testing.expectEqual(y.new, x.new);
            if (y.new) {
                sel[fresh] = @intCast(i);
                fresh += 1;
            }
        }
        try copied.commit(chunk, sel[0..fresh]);
    }
    try testing.expectEqual(@as(u32, 250), adopted.count());
    for (chunks) |chunk| for (0..n) |i| {
        const row: u32 = @intCast(i);
        try testing.expectEqual(copied.find(chunk, row), adopted.findHashed(chunk, row, hashRow(chunk, row)));
    };
    var probe = try Vector.init(a, .bigint, 1);
    try probe.set(a, 0, .{ .int = 999 });
    var name = try Vector.init(a, .varchar, 1);
    try name.set(a, 0, .{ .varchar = "odd" });
    const missing = [_]Vector{ probe, name };
    try testing.expectEqual(@as(?u32, null), adopted.findHashed(&missing, 0, hashRow(&missing, 0)));
}
