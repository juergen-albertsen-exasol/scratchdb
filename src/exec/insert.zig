//! The insert sink (design D7 of in-memory-tables): an `INSERT` or
//! `CREATE TABLE ... AS` runs its query into it. Each pushed batch is
//! checked (`NOT NULL`, then every key, design D8) and copied into private
//! segments, the first one starting with a copy of the partly filled last
//! segment of the version it builds on. `finish` returns the new version,
//! which the session puts into its transaction's snapshot; `undoKeys`
//! takes the keys added since `begin` back out, so a failed statement
//! leaves the keys as they were.
//!
//! `ON CONFLICT DO NOTHING` (design D4 of upserts): with `skipConflicts`,
//! rows whose key of a skipping key is taken (committed, in the target
//! index, or by an earlier row of the statement) are dropped before the
//! checks.
//!
//! Loads (design D1 of streaming-loads): given a `Loader`, an insert whose
//! new rows reach one row group of a table file hands them, and every
//! later batch, to the loader instead of holding them; `finish` makes
//! stored segments over the file the loader wrote.
//!
//! Keys (design D4 of transactions): a table that a transaction created is
//! private to it, and its keys go straight into the table's indexes. For a
//! committed table, a key must be absent from the committed index (the
//! newest committed keys) and is added to the transaction's private index
//! of that key, which the commit checks and merges.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const pipeline = @import("pipeline.zig");
const table_mod = @import("table.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const hash = @import("hash.zig");
const eval = @import("eval.zig");
const stored = @import("stored.zig");
const keycheck = @import("keycheck.zig");
const cache_mod = @import("cache.zig");
const parquet = @import("../parquet.zig");
const Table = table_mod.Table;
const Version = table_mod.Version;
const Diagnostic = types.Diagnostic;

pub const Error = pipeline.Error;

/// A transaction's indexes of a committed table's keys (design D6 of
/// delete-and-update): the keys it added, checked after the committed
/// index, or the keys of all its rows, which stand alone.
pub const Private = struct {
    /// One per key.
    targets: []const *hash.GroupTable,
    /// Whether keys are first looked up in the committed index.
    check_committed: bool,
};

/// Where a large insert writes its rows (design D2 of streaming-loads):
/// a load file of the data directory, written by the storage layer.
pub const Loader = struct {
    ctx: *anyopaque,
    /// Writes rows `from .. from + n` of `columns` (the table's columns in
    /// order, checked).
    write: *const fn (ctx: *anyopaque, columns: []const Vector, from: u32, n: u32, d: *Diagnostic) Error!void,
    /// Ends the file, makes it durable and opens it as a load file (one
    /// reference, the caller's).
    finish: *const fn (ctx: *anyopaque, d: *Diagnostic) Error!*stored.File,
};

/// New rows from which an insert with a loader writes a load file: one row
/// group of a table file.
pub const load_rows: u64 = parquet.writer.row_group_rows;

pub const Insert = struct {
    gpa: std.mem.Allocator,
    table: *Table,
    /// The version the rows are added to.
    onto: *const Version,
    /// Per key: where new keys go (the table's own index, or the
    /// transaction's private one).
    targets: []*hash.GroupTable,
    /// Whether keys are first checked against the table's (committed)
    /// indexes: false when the targets are those indexes.
    check_committed: bool,
    /// Per key: its target's row count before the insert.
    marks: []u32,
    built: table_mod.Built = .{},
    column_types: []types.SqlType,
    /// Key columns of the batch being checked (reused).
    key_columns: std.ArrayList(Vector) = .empty,
    new_rows: std.ArrayList(u16) = .empty,
    d: *Diagnostic = undefined,
    /// Values in messages are shown in this zone.
    zone: types.Zone = .utc,
    /// Per key: whether a row conflicting on it is skipped (empty: none).
    skip: []const bool = &.{},
    /// Per key: the keys of the batch's rows kept so far (for skipping
    /// keys; emptied per batch).
    seen: []hash.GroupTable = &.{},
    /// Rows skipped so far.
    skipped: u64 = 0,
    /// Where rows go from `load_rows` on (null: they are held).
    loader: ?Loader = null,
    /// Rows written to the loader so far; from the switch on, `built`
    /// holds none.
    loaded: u64 = 0,
    loading: bool = false,
    /// The table byte cache that checks of stored rows read through.
    cache: ?*cache_mod.Cache = null,

    /// An insert into `t` after the rows of `onto`. `private` holds the
    /// transaction's indexes of `t`'s keys for a committed table, null for
    /// a table that is private to the transaction.
    pub fn begin(gpa: std.mem.Allocator, t: *Table, onto: *const Version, private: ?Private) error{OutOfMemory}!Insert {
        const targets = try gpa.alloc(*hash.GroupTable, t.keys.len);
        errdefer gpa.free(targets);
        for (targets, t.keys, 0..) |*target, *k, i| target.* = if (private) |p| p.targets[i] else &k.index;
        const marks = try gpa.alloc(u32, t.keys.len);
        errdefer gpa.free(marks);
        for (marks, targets) |*m, target| m.* = target.count();
        return .{
            .gpa = gpa,
            .table = t,
            .onto = onto,
            .targets = targets,
            .check_committed = if (private) |p| p.check_committed else false,
            .marks = marks,
            .column_types = try t.columnTypes(gpa),
        };
    }

    /// Frees the insert and any rows not taken by `finish`.
    pub fn deinit(ins: *Insert) void {
        for (ins.seen) |*t| t.deinit();
        ins.gpa.free(ins.seen);
        ins.built.deinit(ins.gpa);
        ins.gpa.free(ins.targets);
        ins.gpa.free(ins.marks);
        ins.gpa.free(ins.column_types);
        ins.key_columns.deinit(ins.gpa);
        ins.new_rows.deinit(ins.gpa);
    }

    /// Runs `plan` (projections: the table's columns in order, of their
    /// types) into the insert.
    pub fn run(ins: *Insert, env: pipeline.Env, plan: *const bound.Plan, d: *Diagnostic) Error!void {
        ins.d = d;
        ins.zone = env.time_zone;
        ins.cache = env.cache;
        try pipeline.run(ins.gpa, env, plan, d, .{ .ctx = ins, .push = push });
    }

    /// Adds `batch` (the table's columns in order) as a query would push
    /// it: replay of the write-ahead log (design D8 of data-directory).
    pub fn add(ins: *Insert, batch: *const Batch, d: *Diagnostic) Error!void {
        ins.d = d;
        _ = try push(ins, batch);
    }

    /// Skips rows that conflict on a key `skip` marks, instead of failing
    /// (`ON CONFLICT DO NOTHING`, design D4 of upserts).
    pub fn skipConflicts(ins: *Insert, skip: []const bool) error{OutOfMemory}!void {
        const seen = try ins.gpa.alloc(hash.GroupTable, ins.table.keys.len);
        for (seen, ins.table.keys) |*t, *k| t.* = .init(ins.gpa, k.index.column_types);
        ins.seen = seen;
        ins.skip = skip;
    }

    /// Rows inserted so far.
    pub fn rows(ins: *const Insert) u64 {
        return ins.built.rows + ins.loaded;
    }

    /// The version of `onto`'s rows and the inserted ones: held, or
    /// stored in the load file.
    pub fn finish(ins: *Insert) Error!*Version {
        if (!ins.loading) return table_mod.extend(ins.gpa, ins.onto, &ins.built);
        const l = ins.loader.?;
        const f = try l.finish(l.ctx, ins.d);
        defer f.release(ins.gpa);
        if (f.rows != ins.loaded) return ins.d.fail(.internal, "a load file of \"{s}\" holds {d} rows instead of {d}", .{ ins.table.name, f.rows, ins.loaded });
        var row: u64 = 0;
        while (row < f.rows) {
            const len: u32 = @intCast(@min(f.rows - row, vector.batch_size));
            try ins.built.segments.ensureUnusedCapacity(ins.gpa, 1);
            ins.built.segments.appendAssumeCapacity(try table_mod.Segment.createStored(ins.gpa, f, row, len));
            row += len;
        }
        ins.built.rows = ins.loaded;
        return table_mod.extend(ins.gpa, ins.onto, &ins.built);
    }

    /// Checks the keys added since `begin` against the stored rows of the
    /// version the rows are added to, whose keys no index holds (design D3
    /// of keys-from-files). Keys added before `begin` belong to rows of
    /// that version.
    pub fn checkStored(ins: *Insert, d: *Diagnostic) Error!void {
        const probes = try ins.gpa.alloc(?keycheck.Probe, ins.table.keys.len);
        defer ins.gpa.free(probes);
        for (probes, ins.targets, ins.marks) |*p, target, m| p.* = .{ .index = target, .from = m };
        try keycheck.checkStored(ins.gpa, ins.table, ins.onto.segments, probes, ins.cache, ins.zone, d);
    }

    /// Takes the keys added since `begin` back out of their indexes.
    pub fn undoKeys(ins: *Insert) void {
        for (ins.targets, ins.marks) |target, m| target.truncate(m);
    }

    fn push(ctx: *anyopaque, pushed: *const Batch) Error!pipeline.Flow {
        const ins: *Insert = @ptrCast(@alignCast(ctx));
        if (pushed.len == 0) return .more;
        var arena_state = std.heap.ArenaAllocator.init(ins.gpa);
        defer arena_state.deinit();
        var kept: Batch = undefined;
        const batch = if (ins.skip.len == 0) pushed else blk: {
            const a = arena_state.allocator();
            const sel = try ins.keptRows(a, pushed);
            ins.skipped += pushed.len - sel.len;
            if (sel.len == 0) return .more;
            if (sel.len == pushed.len) break :blk pushed;
            const columns = try a.alloc(Vector, pushed.columns.len);
            for (columns, pushed.columns) |*o, *c| o.* = try eval.gather(a, c, .{ .count = @intCast(sel.len), .sel = sel });
            kept = .{ .len = @intCast(sel.len), .columns = columns };
            break :blk &kept;
        };
        try ins.checkNotNull(batch);
        try ins.checkKeys(batch);
        try ins.copy(batch);
        return .more;
    }

    /// The rows of `batch` that conflict on no skipping key: with a row of
    /// the table, of an earlier batch or an earlier row of this one.
    fn keptRows(ins: *Insert, a: std.mem.Allocator, batch: *const Batch) Error![]const u16 {
        const t = ins.table;
        // Per key: its columns of the batch.
        const key_columns = try a.alloc([]Vector, t.keys.len);
        for (key_columns, t.keys) |*o, *k| {
            o.* = try a.alloc(Vector, k.columns.len);
            for (o.*, k.columns) |*v, c| v.* = batch.columns[c];
        }
        const counts = try a.alloc(u32, t.keys.len);
        const in_stored = try ins.storedKeys(a, batch, key_columns);
        var sel: std.ArrayList(u16) = .empty;
        defer for (ins.seen) |*s| s.truncate(0);
        rows: for (0..batch.len) |rr| {
            const r: u32 = @intCast(rr);
            for (ins.seen, counts) |*s, *c| c.* = s.count();
            for (t.keys, ins.targets, ins.seen, key_columns, ins.skip, in_stored) |*k, target, *seen, columns, skip, stored_rows| {
                if (!skip) continue;
                const has_null = for (columns) |*v| {
                    if (!v.isValid(r)) break true;
                } else false;
                if (has_null) continue;
                const taken = (if (stored_rows) |sr| sr[r] else false) or
                    (ins.check_committed and k.index.find(columns, r) != null) or
                    target.find(columns, r) != null or
                    !(try seen.findOrInsert(columns, r)).new;
                if (taken) {
                    for (ins.seen, counts) |*s, c| s.truncate(c);
                    continue :rows;
                }
            }
            try sel.append(a, @intCast(r));
        }
        return sel.items;
    }

    /// Per key (null where the key does not skip, or nothing is stored):
    /// per row of `batch`, whether a stored row of the version has its key
    /// (design D3 of keys-from-files).
    fn storedKeys(ins: *Insert, a: std.mem.Allocator, batch: *const Batch, key_columns: []const []Vector) Error![]const ?[]const bool {
        const t = ins.table;
        const out = try a.alloc(?[]const bool, t.keys.len);
        @memset(out, null);
        const any_stored = for (ins.onto.segments) |seg| {
            if (seg.stored != null) break true;
        } else false;
        if (!any_stored) return out;
        const probes = try a.alloc(?keycheck.Probe, t.keys.len);
        for (t.keys, ins.skip, key_columns, 0..) |*k, skip, columns, ki| {
            if (!skip) continue;
            var batch_keys: hash.GroupTable = .init(ins.gpa, k.index.column_types);
            defer batch_keys.deinit();
            var fresh: std.ArrayList(u16) = .empty;
            rows: for (0..batch.len) |rr| {
                const r: u32 = @intCast(rr);
                for (columns) |*v| if (!v.isValid(r)) continue :rows;
                if ((try batch_keys.findOrInsert(columns, r)).new) try fresh.append(a, @intCast(r));
            }
            try batch_keys.commit(columns, fresh.items);
            const found = try a.alloc(bool, batch_keys.count());
            @memset(found, false);
            @memset(probes, null);
            probes[ki] = .{ .index = &batch_keys };
            var mark: Mark = .{ .found = found };
            try keycheck.scan(ins.gpa, t, ins.onto.segments, probes, ins.cache, ins.d, .{ .ctx = &mark, .hit = Mark.hit });
            const per_row = try a.alloc(bool, batch.len);
            for (per_row, 0..) |*o, rr| {
                const r: u32 = @intCast(rr);
                o.* = if (batch_keys.find(columns, r)) |id| found[id] else false;
            }
            out[ki] = per_row;
        }
        return out;
    }

    const Mark = struct {
        found: []bool,

        fn hit(ctx: *anyopaque, _: usize, id: u32, _: []const Vector, _: u32) Error!bool {
            const m: *Mark = @ptrCast(@alignCast(ctx));
            m.found[id] = true;
            return true;
        }
    };

    fn checkNotNull(ins: *Insert, batch: *const Batch) Error!void {
        const t = ins.table;
        for (t.columns, batch.columns) |c, *v| {
            if (!c.not_null) continue;
            for (0..batch.len) |r| {
                if (!v.isValid(@intCast(r))) {
                    return ins.d.fail(.constraint, "NULL value in column \"{s}\" of table \"{s}\" violates NOT NULL", .{ c.name, t.name });
                }
            }
        }
    }

    fn checkKeys(ins: *Insert, batch: *const Batch) Error!void {
        const t = ins.table;
        for (t.keys, ins.targets) |*k, target| {
            ins.key_columns.clearRetainingCapacity();
            for (k.columns) |c| try ins.key_columns.append(ins.gpa, batch.columns[c]);
            const columns = ins.key_columns.items;
            ins.new_rows.clearRetainingCapacity();
            rows: for (0..batch.len) |rr| {
                const r: u32 = @intCast(rr);
                // A UNIQUE key with a NULL never conflicts (primary key
                // columns are NOT NULL).
                for (columns) |*v| {
                    if (!v.isValid(r)) continue :rows;
                }
                if (ins.check_committed and k.index.find(columns, r) != null) return duplicate(ins.d, t, k, columns, r, ins.zone);
                const found = try target.findOrInsert(columns, r);
                if (!found.new) return duplicate(ins.d, t, k, columns, r, ins.zone);
                try ins.new_rows.append(ins.gpa, @intCast(r));
            }
            try target.commit(columns, ins.new_rows.items);
        }
    }

    fn copy(ins: *Insert, batch: *const Batch) Error!void {
        if (ins.loader) |l| {
            if (!ins.loading and ins.built.rows + batch.len >= load_rows) try ins.startLoad(l);
            if (ins.loading) {
                try l.write(l.ctx, batch.columns, 0, batch.len, ins.d);
                ins.loaded += batch.len;
                return;
            }
        }
        var from: u32 = 0;
        while (from < batch.len) {
            const s = try ins.built.room(ins.gpa, ins.onto, ins.column_types);
            const take = @min(vector.batch_size - s.len, batch.len - from);
            try s.append(batch.columns, from, take);
            from += take;
        }
        ins.built.rows += batch.len;
    }

    /// Hands the rows held so far to the loader (without the rows of
    /// `onto`'s last segment that the first new segment copied) and
    /// frees them.
    fn startLoad(ins: *Insert, l: Loader) Error!void {
        var skip: u32 = if (ins.built.replaces_last) ins.onto.segments[ins.onto.segments.len - 1].len else 0;
        for (ins.built.segments.items) |seg| {
            const n = seg.len - skip;
            if (n > 0) try l.write(l.ctx, seg.columns, skip, n, ins.d);
            skip = 0;
        }
        ins.loaded = ins.built.rows;
        ins.built.deinit(ins.gpa);
        ins.loading = true;
    }
};

/// The `constraint` failure for row `r` of a key's `columns` (design D8 of
/// in-memory-tables), also at commit (design D4 of transactions).
pub fn duplicate(d: *Diagnostic, t: *const Table, k: *const table_mod.Key, columns: []const Vector, r: u32, zone: types.Zone) Error {
    const values = try d.arena.alloc(types.Value, columns.len);
    for (values, columns) |*v, *col| v.* = col.get(r);
    return duplicateValues(d, t, k, values, zone);
}

/// `duplicate` of the key values `key_values`.
pub fn duplicateValues(d: *Diagnostic, t: *const Table, k: *const table_mod.Key, key_values: []const types.Value, zone: types.Zone) Error {
    const a = d.arena;
    var names: std.ArrayList(u8) = .empty;
    var values: std.ArrayList(u8) = .empty;
    for (k.columns, key_values, 0..) |c, v, i| {
        const sep = if (i == 0) "" else ", ";
        try names.print(a, "{s}{s}", .{ sep, t.columns[c].name });
        try values.print(a, "{s}{s}", .{ sep, try types.value.toText(a, v, t.columns[c].type, zone) });
    }
    return d.fail(.constraint, "duplicate key ({s}) = ({s}) violates the {s} constraint of table \"{s}\"", .{
        names.items,
        values.items,
        if (k.primary) "PRIMARY KEY" else "UNIQUE",
        t.name,
    });
}

const testing = std.testing;

/// A table `t (id INTEGER PRIMARY KEY, code INTEGER UNIQUE)`, committed.
fn keyedTable(gpa: std.mem.Allocator) !*Table {
    const t = try Table.create(gpa, .{
        .name = "t",
        .columns = &.{ .{ .name = "id", .type = .integer, .not_null = true }, .{ .name = "code", .type = .integer, .not_null = false } },
        .defaults = &.{ null, null },
        .keys = &.{ .{ .primary = true, .columns = &.{0} }, .{ .primary = false, .columns = &.{1} } },
    });
    return t;
}

/// A batch of `(id, code)` rows; a code of -1 is NULL.
fn pairs(a: std.mem.Allocator, rows: []const [2]i32) !Batch {
    const n: u32 = @intCast(rows.len);
    var ids = try Vector.init(a, .integer, n);
    var codes = try Vector.init(a, .integer, n);
    for (rows, 0..) |r, i| {
        try ids.set(a, @intCast(i), .{ .int = r[0] });
        try codes.set(a, @intCast(i), if (r[1] < 0) .null else .{ .int = r[1] });
    }
    const columns = try a.alloc(Vector, 2);
    columns[0] = ids;
    columns[1] = codes;
    return .{ .len = n, .columns = columns };
}

fn idsOf(v: *const Version, out: *std.ArrayList(i64), a: std.mem.Allocator) !void {
    for (v.segments) |seg| for (0..seg.len) |r| try out.append(a, seg.columns[0].get(@intCast(r)).int);
}

test "skip mode: first of repeated keys kept, committed keys skipped, other keys still fail" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const t = try keyedTable(gpa);
    defer t.release(gpa);
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    // Committed: (1, 10).
    var first = try Insert.begin(gpa, t, empty, null);
    defer first.deinit();
    try first.add(&(try pairs(a, &.{.{ 1, 10 }})), &d);
    const v1 = try first.finish();
    defer v1.release(gpa);

    // Skipping on both keys: (1, 99) and (2, 10) conflict with the
    // committed row; (3, 30) is kept, then (3, 31) repeats its id and
    // (4, 30) its code; (5, NULL) and (6, NULL) never conflict on code. A
    // row dropped on its second key leaves no first key behind: (7, 10)
    // is dropped, so (7, 70) in the next batch is kept.
    var ins = try Insert.begin(gpa, t, v1, null);
    defer ins.deinit();
    try ins.skipConflicts(&.{ true, true });
    try ins.add(&(try pairs(a, &.{ .{ 1, 99 }, .{ 2, 10 }, .{ 3, 30 }, .{ 3, 31 }, .{ 4, 30 }, .{ 5, -1 }, .{ 6, -1 }, .{ 7, 10 } })), &d);
    try ins.add(&(try pairs(a, &.{ .{ 7, 70 }, .{ 3, 33 } })), &d);
    try testing.expectEqual(4, ins.rows());
    try testing.expectEqual(6, ins.skipped);
    const v2 = try ins.finish();
    defer v2.release(gpa);
    var got: std.ArrayList(i64) = .empty;
    try idsOf(v2, &got, a);
    try testing.expectEqualSlices(i64, &.{ 1, 3, 5, 6, 7 }, got.items);
    // The skipped rows' keys are in no index: 2 and 4 are free.
    try testing.expect(t.keys[0].index.find((try pairs(a, &.{.{ 2, 0 }})).columns[0..1], 0) == null);
    try testing.expectEqual(5, t.keys[0].index.count());

    // Skipping on the id only: a code conflict still fails.
    var only = try Insert.begin(gpa, t, v2, null);
    defer only.deinit();
    try only.skipConflicts(&.{ true, false });
    try testing.expectError(error.Sql, only.add(&(try pairs(a, &.{ .{ 1, 0 }, .{ 8, 30 } })), &d));
    try testing.expectEqual(types.Category.constraint, d.category);
    only.undoKeys();
}
