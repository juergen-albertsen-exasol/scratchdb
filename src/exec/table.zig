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
//!
//! With a data directory, a segment whose rows a checkpoint wrote is
//! stored (design D1 of tables-from-files): it keeps its length and
//! lineage but no vectors, and its rows are read from its data file
//! (`stored.zig`). Code that needs a segment's vectors gets them through
//! a `stored.Cursor`.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const hash = @import("hash.zig");
const stored_mod = @import("stored.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const SqlType = types.SqlType;

/// The source of lineages (design D4 of delete-and-update): unique in the
/// process, so databases in one process never share one.
var next_lineage: std.atomic.Value(u64) = .init(1);

/// Up to `batch_size` rows, immutable once published.
pub const Segment = struct {
    /// Owns the vectors, their strings and list elements.
    arena: std.heap.ArenaAllocator,
    len: u32,
    columns: []Vector,
    refs: u32 = 1,
    /// Shared by a segment and the copies `Built.room` starts with its
    /// rows (design D4 of delete-and-update): in committed history, two
    /// segments of one lineage hold the same first rows, as many as the
    /// shorter one has.
    lineage: u64,
    /// Set when the segment starts with the first rows of a segment of
    /// another lineage (a `Rewrite` copying an old segment up to its
    /// first changed row): those rows are the lineage's.
    prefix: ?Prefix = null,
    /// Set when the rows are in a data file and not held (`columns` is
    /// empty then).
    stored: ?stored_mod.Place = null,

    pub const Prefix = struct { lineage: u64, rows: u32 };

    /// An empty segment with room for `batch_size` rows, of a new lineage.
    pub fn create(gpa: std.mem.Allocator, column_types: []const SqlType) error{OutOfMemory}!*Segment {
        const s = try gpa.create(Segment);
        s.* = .{ .arena = .init(gpa), .len = 0, .columns = &.{}, .lineage = next_lineage.fetchAdd(1, .monotonic) };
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

    /// A stored segment of `len` rows at row `row` of `file`, of a new
    /// lineage.
    pub fn createStored(gpa: std.mem.Allocator, file: *stored_mod.File, row: u64, len: u32) error{OutOfMemory}!*Segment {
        const s = try gpa.create(Segment);
        s.* = .{ .arena = .init(gpa), .len = len, .columns = &.{}, .lineage = next_lineage.fetchAdd(1, .monotonic), .stored = .{ .file = file, .row = row, .span = len } };
        file.retain();
        return s;
    }

    /// A stored segment over `span` rows at row `row` of `file`, of which
    /// those `deleted` marks (a bit per row, copied) are deleted, of a new
    /// lineage (design D2 of deletion-vectors).
    pub fn createMasked(gpa: std.mem.Allocator, file: *stored_mod.File, row: u64, span: u32, deleted: []const u64) error{OutOfMemory}!*Segment {
        const s = try gpa.create(Segment);
        s.* = .{ .arena = .init(gpa), .len = 0, .columns = &.{}, .lineage = next_lineage.fetchAdd(1, .monotonic) };
        errdefer {
            s.arena.deinit();
            gpa.destroy(s);
        }
        const bits = try s.arena.allocator().dupe(u64, deleted);
        var dead: u32 = 0;
        for (bits) |w| dead += @popCount(w);
        s.len = span - dead;
        s.stored = .{ .file = file, .row = row, .span = span, .deleted = bits };
        file.retain();
        return s;
    }

    fn destroy(s: *Segment, gpa: std.mem.Allocator) void {
        if (s.stored) |p| p.file.release(gpa);
        s.arena.deinit();
        gpa.destroy(s);
    }

    /// Makes the segment stored at row `row` of `file`, which holds its
    /// rows (design D2 of tables-from-files): a held segment frees its
    /// vectors, a stored one moves to the new place, without a mask (its
    /// rows there are its live rows).
    pub fn store(s: *Segment, gpa: std.mem.Allocator, file: *stored_mod.File, row: u64) void {
        file.retain();
        if (s.stored) |p| p.file.release(gpa);
        s.arena.deinit();
        s.arena = .init(gpa);
        s.columns = &.{};
        s.stored = .{ .file = file, .row = row, .span = s.len };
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

    /// The rows of a held segment as a batch over its own vectors, which
    /// whoever receives it must not change (design D3).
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
    /// The column's Iceberg field id, kept under any name for as long as
    /// the column exists (design D2 of alter-table); 0 in a `Definition`
    /// means its position + 1.
    field_id: u32 = 0,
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
    /// The field id the next added column gets; 0 means one above the
    /// largest column's (design D2 of alter-table).
    next_field_id: u32 = 0,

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
    /// The field id the next added column gets (Iceberg's
    /// `last-column-id` + 1; design D2 of alter-table).
    next_field_id: u32 = 1,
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
        var largest: u32 = 0;
        for (t.columns, def.columns, 0..) |*dst, src, i| {
            const id: u32 = if (src.field_id != 0) src.field_id else @intCast(i + 1);
            largest = @max(largest, id);
            dst.* = .{ .name = try a.dupe(u8, src.name), .type = src.type, .not_null = src.not_null, .field_id = id };
        }
        t.next_field_id = @max(def.next_field_id, largest + 1);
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

    /// The bytes the rows of `v` and the table's key indexes hold
    /// (design D4 of memory-limit): what counts as table data.
    /// Stored rows count only with their file's description, once per run
    /// of segments in one file (design D6 of tables-from-files).
    pub fn bytesHeld(t: *const Table, v: *const Version) usize {
        var n: usize = v.segments.len * @sizeOf(*Segment);
        var last: ?*const stored_mod.File = null;
        for (v.segments) |seg| {
            n += seg.arena.queryCapacity() + @sizeOf(Segment);
            if (seg.stored) |p| {
                if (p.file != last) n += p.file.bytesHeld();
                last = p.file;
            }
        }
        for (t.keys) |*k| n += k.index.bytesAllocated();
        return n;
    }

    pub fn columnTypes(t: *const Table, a: std.mem.Allocator) error{OutOfMemory}![]SqlType {
        const out = try a.alloc(SqlType, t.columns.len);
        for (out, t.columns) |*o, c| o.* = c.type;
        return out;
    }

    /// The columns' Iceberg field ids (design D2 of alter-table).
    pub fn fieldIds(t: *const Table, a: std.mem.Allocator) error{OutOfMemory}![]u32 {
        const out = try a.alloc(u32, t.columns.len);
        for (out, t.columns) |*o, c| o.* = c.field_id;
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
/// A whole stored segment of `from` (rows a load wrote, design D6 of
/// streaming-loads) is shared, not copied; rows of a stored segment
/// `offset` cuts are read through a cursor.
pub fn rebase(gpa: std.mem.Allocator, onto: *const Version, from: *const Version, offset: u64, column_types: []const SqlType, d: *types.Diagnostic) error{ OutOfMemory, Sql }!*Version {
    var built: Built = .{};
    defer built.deinit(gpa);
    var cursor = stored_mod.Cursor.init(gpa, d);
    defer cursor.deinit();
    var skip = offset;
    for (from.segments) |src| {
        if (skip >= src.len) {
            skip -= src.len;
            continue;
        }
        var at: u32 = @intCast(skip);
        skip = 0;
        if (src.stored != null and at == 0) {
            try built.segments.ensureUnusedCapacity(gpa, 1);
            src.retain();
            built.segments.appendAssumeCapacity(src);
            built.rows += src.len;
            continue;
        }
        const columns = try cursor.columns(src);
        while (at < src.len) {
            const target = try built.room(gpa, onto, column_types);
            const take = @min(vector.batch_size - target.len, src.len - at);
            try target.append(columns, at, take);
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
    /// filled last segment (copy-on-write, design D2 of in-memory-tables)
    /// when that is held; after a stored one it starts empty (design D2 of
    /// tables-from-files).
    pub fn room(b: *Built, gpa: std.mem.Allocator, onto: *const Version, column_types: []const SqlType) error{OutOfMemory}!*Segment {
        if (b.segments.items.len > 0) {
            const last = b.segments.items[b.segments.items.len - 1];
            // A stored segment (shared by `rebase`) takes no rows.
            if (!last.full() and last.stored == null) return last;
        }
        const seg = try Segment.create(gpa, column_types);
        b.segments.append(gpa, seg) catch |err| {
            seg.release(gpa);
            return err;
        };
        const old = onto.segments;
        if (b.segments.items.len == 1 and old.len > 0 and !old[old.len - 1].full() and old[old.len - 1].stored == null) {
            const last = old[old.len - 1];
            try seg.append(last.columns, 0, last.len);
            seg.lineage = last.lineage;
            seg.prefix = last.prefix;
            b.replaces_last = true;
        }
        return seg;
    }
};

/// How many first rows of `new` are those of a committed segment of
/// `lineage` and `len` rows: as many as both have when `new` is of that
/// lineage, the rows of its prefix when that is of it, else none.
pub fn sharedRows(lineage: u64, len: u32, new: *const Segment) u32 {
    if (new.lineage == lineage) return @min(len, new.len);
    if (new.prefix) |p| if (p.lineage == lineage) return @min(len, p.rows);
    return 0;
}

/// How many first rows of `old` are the first rows of `new` (design D4
/// of delete-and-update), decided from segment identity and lineage: the
/// same segment at the same place keeps its rows; at the first other
/// segment, the rows it shares with the old one (`sharedRows`) end the
/// walk.
pub fn unchangedPrefix(old: *const Version, new: *const Version) u64 {
    var rows: u64 = 0;
    for (old.segments, 0..) |o, i| {
        if (i >= new.segments.len) break;
        const n = new.segments[i];
        if (n == o) {
            rows += o.len;
            continue;
        }
        rows += sharedRows(o.lineage, o.len, n);
        break;
    }
    return rows;
}

/// Whether `new` holds every row of `old` first: rows were only appended.
pub fn appended(old: *const Version, new: *const Version) bool {
    return unchangedPrefix(old, new) == old.rows;
}

/// Builds a version from whole segments, shared, and rows, copied into
/// segments of its own that it fills before starting another (design D3,
/// D8 of delete-and-update). Rows keep the order they are given in.
pub const Rewrite = struct {
    gpa: std.mem.Allocator,
    column_types: []const SqlType,
    segments: std.ArrayList(*Segment) = .empty,
    /// The last segment, if it is one of ours with room.
    open: ?*Segment = null,
    /// The segment whose first rows `open` holds so far (its `prefix`).
    prefix_of: ?*const Segment = null,
    /// Reads the rows of stored segments that are copied.
    cursor: stored_mod.Cursor,
    /// A stored segment some of whose rows `keepRows` kept so far, and
    /// the mask of the rows not kept (design D3 of deletion-vectors).
    pending: ?struct { seg: *Segment, deleted: []u64 } = null,

    pub fn init(gpa: std.mem.Allocator, column_types: []const SqlType, d: *types.Diagnostic) Rewrite {
        return .{ .gpa = gpa, .column_types = column_types, .cursor = .init(gpa, d) };
    }

    pub fn deinit(r: *Rewrite) void {
        if (r.pending) |p| r.gpa.free(p.deleted);
        for (r.segments.items) |seg| seg.release(r.gpa);
        r.segments.deinit(r.gpa);
        r.cursor.deinit();
    }

    /// Adds `seg` as it is (retained).
    pub fn share(r: *Rewrite, seg: *Segment) error{OutOfMemory}!void {
        try r.flush();
        try r.segments.append(r.gpa, seg);
        seg.retain();
        r.open = null;
    }

    /// Copies rows `from .. from + n` of `columns`.
    pub fn copy(r: *Rewrite, columns: []const Vector, from: u32, n: u32) error{ OutOfMemory, Sql }!void {
        try r.flush();
        return r.copyFrom(null, columns, from, n);
    }

    /// Keeps rows `from .. from + n` of `seg` (its visible rows): a held
    /// segment's are copied; a stored segment's are added to the pending
    /// mask of that segment (design D3 of deletion-vectors), so the rows
    /// stay in their file. Consecutive calls for one stored segment build
    /// one segment.
    pub fn keepRows(r: *Rewrite, seg: *Segment, from: u32, n: u32) error{ OutOfMemory, Sql }!void {
        if (n == 0) return;
        const place = seg.stored orelse return r.copyRows(seg, from, n);
        if (r.pending) |p| if (p.seg != seg) try r.flush();
        if (r.pending == null) {
            // Start with every row of the span deleted.
            const words = (place.span + 63) / 64;
            const bits = try r.gpa.alloc(u64, words);
            @memset(bits, ~@as(u64, 0));
            if (place.span % 64 != 0) bits[words - 1] = (@as(u64, 1) << @intCast(place.span % 64)) - 1;
            r.pending = .{ .seg = seg, .deleted = bits };
        }
        const bits = r.pending.?.deleted;
        // Visible row `from` is the span row after `from` live ones.
        var visible: u32 = 0;
        var k: u32 = 0;
        while (k < place.span and visible < from + n) : (k += 1) {
            if (place.isDeleted(k)) continue;
            if (visible >= from) bits[k / 64] &= ~(@as(u64, 1) << @intCast(k % 64));
            visible += 1;
        }
    }

    /// Emits the pending stored segment: shared when every row it had is
    /// kept, else a masked copy (no segment when none is kept).
    fn flush(r: *Rewrite) error{OutOfMemory}!void {
        const p = r.pending orelse return;
        r.pending = null;
        defer r.gpa.free(p.deleted);
        const place = p.seg.stored.?;
        var dead: u32 = 0;
        for (p.deleted) |w| dead += @popCount(w);
        if (dead == place.span) return;
        r.open = null;
        if (dead == place.deletedRows()) {
            try r.segments.append(r.gpa, p.seg);
            p.seg.retain();
            return;
        }
        const masked = try Segment.createMasked(r.gpa, place.file, place.row, place.span, p.deleted);
        r.segments.append(r.gpa, masked) catch |err| {
            masked.release(r.gpa);
            return err;
        };
    }

    /// Copies rows `from .. from + n` of `seg`. A fresh segment that
    /// starts with `seg`'s first rows records them as its `prefix`.
    pub fn copyRows(r: *Rewrite, seg: *const Segment, from: u32, n: u32) error{ OutOfMemory, Sql }!void {
        try r.flush();
        return r.copyFrom(seg, try r.cursor.columns(seg), from, n);
    }

    fn copyFrom(r: *Rewrite, source: ?*const Segment, columns: []const Vector, from: u32, n: u32) error{ OutOfMemory, Sql }!void {
        var at = from;
        const end = from + n;
        while (at < end) {
            const seg = r.open orelse blk: {
                const fresh = try Segment.create(r.gpa, r.column_types);
                r.segments.append(r.gpa, fresh) catch |err| {
                    fresh.release(r.gpa);
                    return err;
                };
                r.open = fresh;
                break :blk fresh;
            };
            const take = @min(vector.batch_size - seg.len, end - at);
            const starts = source != null and seg.len == 0 and at == 0;
            const extends = source != null and r.prefix_of == source and seg.prefix != null and seg.prefix.?.rows == seg.len and at == seg.len;
            try seg.append(columns, at, take);
            if (starts) {
                seg.prefix = .{ .lineage = source.?.lineage, .rows = take };
                r.prefix_of = source;
            } else if (extends) {
                seg.prefix.?.rows += take;
            } else r.prefix_of = null;
            at += take;
            if (seg.full()) r.open = null;
        }
    }

    /// Rows `first .. first + n` of `v`: whole segments shared, parts of
    /// held segments copied, parts of stored ones masked (`keepRows`).
    pub fn keep(r: *Rewrite, v: *const Version, first: u64, n: u64) error{ OutOfMemory, Sql }!void {
        var start: u64 = 0;
        const end = first + n;
        for (v.segments) |seg| {
            const seg_end = start + seg.len;
            defer start = seg_end;
            if (seg_end <= first) continue;
            if (start >= end) break;
            const from = @max(first, start) - start;
            const to = @min(end, seg_end) - start;
            if (from == 0 and to == seg.len) {
                try r.share(seg);
            } else {
                try r.keepRows(seg, @intCast(from), @intCast(to - from));
            }
        }
    }

    /// The version built; the builder is empty afterwards.
    pub fn finish(r: *Rewrite) error{OutOfMemory}!*Version {
        try r.flush();
        const v = try Version.create(r.gpa, r.segments.items);
        r.segments.clearRetainingCapacity();
        r.open = null;
        r.prefix_of = null;
        return v;
    }
};

/// The first row of `v` whose key repeats an earlier row's: a key's index
/// and the row's key values (in the diagnostic's arena).
pub const Duplicate = struct { key: usize, values: []const types.Value };

/// Builds one index per key of `t` over the held rows of `v` (design D5
/// of delete-and-update, D1 of keys-from-files: the keys of stored rows
/// are checked from their files, `keycheck.zig`). On a duplicate, returns
/// it (and frees what it built); otherwise fills `out` (one `GroupTable`
/// per key, owned by the caller).
pub fn buildKeys(gpa: std.mem.Allocator, t: *const Table, v: *const Version, out: []hash.GroupTable, d: *types.Diagnostic) error{ OutOfMemory, Sql }!?Duplicate {
    var built: usize = 0;
    errdefer for (out[0..built]) |*index| index.deinit();
    for (t.keys, out) |*k, *index| {
        index.* = .init(gpa, k.index.column_types);
        built += 1;
    }
    var key_columns: std.ArrayList(Vector) = .empty;
    defer key_columns.deinit(gpa);
    var new_rows: std.ArrayList(u16) = .empty;
    defer new_rows.deinit(gpa);
    for (v.segments) |seg| {
        if (seg.stored != null) continue;
        const columns = seg.columns;
        for (t.keys, out, 0..) |*k, *index, ki| {
            key_columns.clearRetainingCapacity();
            for (k.columns) |c| try key_columns.append(gpa, columns[c]);
            new_rows.clearRetainingCapacity();
            rows: for (0..seg.len) |rr| {
                const row: u32 = @intCast(rr);
                for (key_columns.items) |*col| {
                    if (!col.isValid(row)) continue :rows;
                }
                const found = try index.findOrInsert(key_columns.items, row);
                if (!found.new) {
                    const values = try d.arena.alloc(types.Value, k.columns.len);
                    for (values, key_columns.items) |*val, *col| val.* = try vector.ownValue(d.arena, col.type, col.get(row));
                    for (out[0..built]) |*o| o.deinit();
                    built = 0;
                    return .{ .key = ki, .values = values };
                }
                try new_rows.append(gpa, @intCast(row));
            }
            try index.commit(key_columns.items, new_rows.items);
        }
    }
    return null;
}

/// Rebuilds `t`'s committed key indexes over the held rows of `v`, its
/// committed version (design D1 of keys-from-files): after a checkpoint
/// stored rows, or a commit loaded some. Best effort: on failure the old
/// indexes stay, which still cover every held row.
pub fn indexHeld(gpa: std.mem.Allocator, t: *Table, v: *const Version) void {
    if (t.keys.len == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var d: types.Diagnostic = .{ .arena = arena_state.allocator() };
    const indexes = gpa.alloc(hash.GroupTable, t.keys.len) catch return;
    defer gpa.free(indexes);
    const dup = buildKeys(gpa, t, v, indexes, &d) catch return;
    if (dup != null) return;
    for (t.keys, indexes) |*k, *index| {
        std.mem.swap(hash.GroupTable, &k.index, index);
        index.deinit();
    }
}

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
    var test_d: types.Diagnostic = .{ .arena = gpa };
    const onto = try intVersion(gpa, 0, 2000);
    defer onto.release(gpa);
    // The transaction's version: 10 rows it saw, then 100 of its own.
    const mine = try intVersion(gpa, 10_000, 110);
    defer mine.release(gpa);
    const v = try rebase(gpa, onto, mine, 10, &.{.integer}, &test_d);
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
    var test_d: types.Diagnostic = .{ .arena = gpa };
    const onto = try intVersion(gpa, 0, vector.batch_size);
    defer onto.release(gpa);
    const mine = try intVersion(gpa, 100, 5);
    defer mine.release(gpa);
    const same = try rebase(gpa, onto, mine, 5, &.{.integer}, &test_d);
    defer same.release(gpa);
    try testing.expectEqual(1, same.segments.len);
    try testing.expect(same.segments[0] == onto.segments[0]);
    const v = try rebase(gpa, onto, mine, 2, &.{.integer}, &test_d);
    defer v.release(gpa);
    // The full segment is shared, the new rows start a segment of their own.
    try testing.expectEqual(2, v.segments.len);
    try testing.expect(v.segments[0] == onto.segments[0]);
    try testing.expectEqual(3, v.segments[1].len);
    try testing.expectEqual(102, v.segments[1].columns[0].get(0).int);
    try testing.expectEqual(vector.batch_size + 3, v.rows);
}

test "unchangedPrefix and appended: shared segments, a refilled last segment, a compacted one, empty versions" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    const bs = vector.batch_size;
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    const old = try intVersion(gpa, 0, bs + 10);
    defer old.release(gpa);
    try testing.expectEqual(0, unchangedPrefix(empty, empty));
    try testing.expect(appended(empty, empty));
    try testing.expect(appended(empty, old));
    try testing.expect(!appended(old, empty));
    try testing.expectEqual(old.rows, unchangedPrefix(old, old));

    // An append: the full segment shared, the last one refilled (same lineage).
    const more = try intVersion(gpa, 100_000, 5);
    defer more.release(gpa);
    const grown = try rebase(gpa, old, more, 0, &.{.integer}, &test_d);
    defer grown.release(gpa);
    try testing.expect(grown.segments[0] == old.segments[0]);
    try testing.expect(grown.segments[1] != old.segments[1]);
    try testing.expectEqual(old.segments[1].lineage, grown.segments[1].lineage);
    try testing.expectEqual(old.rows, unchangedPrefix(old, grown));
    try testing.expect(appended(old, grown));
    try testing.expect(!appended(grown, old));

    // A rewrite that keeps the first segment and compacts the second one.
    var r = Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r.deinit();
    try r.keep(old, 0, bs + 3);
    try r.keep(old, bs + 4, 6);
    const rewritten = try r.finish();
    defer rewritten.release(gpa);
    // The compacted segment starts with the first 3 rows of the old one.
    try testing.expectEqual(bs + 3, unchangedPrefix(old, rewritten));
    try testing.expectEqual(3, rewritten.segments[1].prefix.?.rows);
    try testing.expect(!appended(old, rewritten));

    // A rewrite of the first segment changes everything from row 0 on.
    var r2 = Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r2.deinit();
    try r2.keep(old, 1, old.rows - 1);
    const shifted = try r2.finish();
    defer shifted.release(gpa);
    try testing.expectEqual(0, unchangedPrefix(old, shifted));
}

/// `onto` with the `n` rows of a new load file appended as stored
/// segments, as `Insert.finish` builds them.
pub fn loadedForTests(gpa: std.mem.Allocator, onto: *const Version, n: u64) !*Version {
    const f = try stored_mod.File.forTests(gpa, n);
    defer f.release(gpa);
    var built: Built = .{};
    errdefer built.deinit(gpa);
    var row: u64 = 0;
    while (row < n) {
        const len: u32 = @intCast(@min(n - row, vector.batch_size));
        try built.segments.append(gpa, try Segment.createStored(gpa, f, row, len));
        row += len;
    }
    built.rows = n;
    return extend(gpa, onto, &built);
}

test "rebase shares stored segments; no segment refills a stored one (streaming-loads)" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    const bs = vector.batch_size;
    // Others committed 5 rows meanwhile.
    const onto = try intVersion(gpa, 0, 5);
    defer onto.release(gpa);
    // The transaction's version: 3 rows it saw, then a load of 2 segments.
    const saw = try intVersion(gpa, 0, 3);
    defer saw.release(gpa);
    const mine = try loadedForTests(gpa, saw, bs + 7);
    defer mine.release(gpa);
    try testing.expectEqual(3, mine.segments.len);
    const v = try rebase(gpa, onto, mine, 3, &.{.integer}, &test_d);
    defer v.release(gpa);
    // The held segment of `onto`, then the stored segments themselves.
    try testing.expectEqual(3, v.segments.len);
    try testing.expect(v.segments[0] == onto.segments[0]);
    try testing.expect(v.segments[1] == mine.segments[1]);
    try testing.expect(v.segments[2] == mine.segments[2]);
    try testing.expectEqual(5 + bs + 7, v.rows);
    // An insert after it starts a held segment of its own.
    var built: Built = .{};
    defer built.deinit(gpa);
    const seg = try built.room(gpa, v, &.{.integer});
    try testing.expect(seg.stored == null);
    try testing.expectEqual(0, seg.len);
}

test "Rewrite.keepRows masks stored segments, shares whole ones, drops empty ones (deletion-vectors)" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    const bs = vector.batch_size;
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    // Three stored segments: bs, bs and 10 rows of one file.
    const old = try loadedForTests(gpa, empty, 2 * bs + 10);
    defer old.release(gpa);
    var r = Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r.deinit();
    // Rows 0..4 and 6.. of the first segment (row 5 deleted), none of the
    // second, all of the third (in two calls).
    try r.keep(old, 0, 5);
    try r.keep(old, 6, bs - 6);
    try r.keep(old, 2 * bs, 4);
    try r.keep(old, 2 * bs + 4, 6);
    const v = try r.finish();
    defer v.release(gpa);
    try testing.expectEqual(2, v.segments.len);
    const masked = v.segments[0].stored.?;
    try testing.expect(masked.file == old.segments[0].stored.?.file);
    try testing.expectEqual(bs, masked.span);
    try testing.expectEqual(bs - 1, v.segments[0].len);
    try testing.expect(masked.isDeleted(5) and !masked.isDeleted(4) and !masked.isDeleted(6));
    try testing.expect(v.segments[0].lineage != old.segments[0].lineage);
    try testing.expect(v.segments[1] == old.segments[2]);
    try testing.expectEqual(bs - 1 + 10, v.rows);

    // Masking a masked segment: visible rows count around deleted ones.
    var r2 = Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r2.deinit();
    // Visible rows 0..5 are span rows 0..4 and 6; drop visible row 5.
    try r2.keep(v, 0, 5);
    try r2.keep(v, 6, v.rows - 6);
    const v2 = try r2.finish();
    defer v2.release(gpa);
    const twice = v2.segments[0].stored.?;
    try testing.expect(twice.isDeleted(5) and twice.isDeleted(6) and !twice.isDeleted(7));
    try testing.expectEqual(bs - 2, v2.segments[0].len);
    try testing.expectEqual(2, twice.deletedRows());
}

test "Rewrite: whole segments shared, partial ranges packed in order" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    const bs = vector.batch_size;
    const old = try intVersion(gpa, 0, 2 * bs + 4);
    defer old.release(gpa);
    var r = Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r.deinit();
    // Rows 1..2, the whole second segment, then rows of the third.
    try r.keep(old, 1, 2);
    try r.keep(old, bs, bs);
    try r.keep(old, 2 * bs + 1, 3);
    const extra = try intVersion(gpa, -1, 1);
    defer extra.release(gpa);
    try r.copy(extra.segments[0].columns, 0, 1);
    const v = try r.finish();
    defer v.release(gpa);
    try testing.expectEqual(3, v.segments.len);
    try testing.expectEqual(2, v.segments[0].len);
    try testing.expect(v.segments[1] == old.segments[1]);
    try testing.expectEqual(4, v.segments[2].len);
    var want: std.ArrayList(i64) = .empty;
    defer want.deinit(gpa);
    try want.appendSlice(gpa, &.{ 1, 2 });
    for (0..bs) |i| try want.append(gpa, @intCast(bs + i));
    for (1..4) |i| try want.append(gpa, @intCast(2 * bs + i));
    try want.append(gpa, -1);
    try expectRows(v, want.items);
    // Copies fill a segment before starting another.
    var r3 = Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r3.deinit();
    try r3.keep(old, 1, bs - 1);
    try r3.keep(old, bs + 1, 2);
    const packed_v = try r3.finish();
    defer packed_v.release(gpa);
    try testing.expectEqual(2, packed_v.segments.len);
    try testing.expectEqual(bs, packed_v.segments[0].len);
    try testing.expectEqual(1, packed_v.segments[1].len);
}
