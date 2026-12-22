//! What a commit changed (design D5 of data-directory): the difference
//! between the database's current snapshot and the one a commit publishes,
//! taken after the merge, so it is exactly what became current. Schemas
//! are compared by identity, entries by name, as `catalog.merge` compares
//! them: a schema created (with all its entries) or dropped; in a schema
//! of both, an entry created, dropped, replaced by another object (a drop
//! and a create), or the same table with a new version: rows appended, or
//! rows deleted or updated (a rewrite, design D8 of delete-and-update).
//!
//! A change points into the snapshots it was computed from, which must
//! outlive it. `write` encodes one change into a log record's payload.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const encoding = @import("../exec.zig").encoding;
const parquet = @import("../parquet.zig");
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
    rewrite = 7,
    /// A database-wide setting saved or dropped (design D4 of settings).
    setting = 8,
    /// Rows of a load file (design D4 of streaming-loads).
    load = 9,
    /// A user created, given a new password or dropped (design D4 of
    /// users-and-sign-in).
    user = 10,
    /// An entry of a catalog's access store set or dropped: roles,
    /// memberships, admins, owners and grants (design D14 of
    /// privileges-and-roles).
    access = 11,
    /// A table's new definition under its identity (design D7 of
    /// alter-table): name, columns with field ids, keys, and whether it
    /// keeps its rows.
    alter_table = 12,
};

/// The kind byte of a rewrite's run; never renumber.
const RunKind = enum(u8) { keep = 0, rows = 1, load = 2, mask = 3 };

/// One run of a rewrite (design D8 of delete-and-update): rows of the old
/// version, new rows held in memory (a part of a held segment of the new
/// version), or rows of a load file (design D4 of streaming-loads; for a
/// masked segment, one run per range of its live rows, design D4 of
/// deletion-vectors).
pub const Run = union(enum) {
    keep: struct { first: u64, count: u64 },
    rows: struct { segment: *const exec.table.Segment, from: u32, count: u32 },
    load: struct { file: *const exec.stored.File, first: u64, count: u64 },
    /// The rows of the old segment `old` (at position `first`) that its
    /// masked copy `new` keeps (design D4 of deletion-vectors): a bit
    /// per row of `old` in the log.
    mask: struct { first: u64, old: *const exec.table.Segment, new: *const exec.table.Segment },
};

pub const Change = union(Tag) {
    create_schema: *const Schema,
    drop_schema: u64,
    create_table: struct { schema: u64, table: *const Table },
    create_view: struct { schema: u64, view: *const catalog.View },
    drop_entry: struct { schema: u64, name: []const u8 },
    /// The rows `from .. to` of `version`, held in memory.
    insert: struct { table: *const Table, version: *const Version, from: u64, to: u64 },
    /// The table's new version, built from the old one by `runs` in order.
    rewrite: struct { table: *const Table, runs: []const Run },
    /// `SET GLOBAL` (a value) or `RESET GLOBAL` (null); never computed
    /// from snapshots.
    setting: struct { name: []const u8, value: ?[]const u8 },
    /// Rows `first .. first + count` of a load file.
    load: struct { table: *const Table, file: *const exec.stored.File, first: u64, count: u64 },
    /// A user's password hash (a PHC string), or null when the user is
    /// dropped; never computed from snapshots.
    user: struct { name: []const u8, hash: ?[]const u8 },
    /// An access entry's value, or null when it is dropped; never
    /// computed from snapshots.
    access: struct { key: []const u8, value: ?[]const u8 },
    /// `table` replaces the table of its id (dropped earlier in the
    /// record, or still in the snapshot), under its name in `schema`;
    /// with `keep_rows` the old table's rows stay, else it starts empty.
    alter_table: struct { schema: u64, table: *const Table, keep_rows: bool },
};

/// Frees a list `compute` returned.
pub fn free(gpa: std.mem.Allocator, list: []Change) void {
    for (list) |c| if (c == .rewrite) gpa.free(c.rewrite.runs);
    gpa.free(list);
}

/// The changes from `old` to `next`, in the order replay applies them;
/// empty when nothing changed. Free with `free`.
pub fn compute(gpa: std.mem.Allocator, old: *const Snapshot, next: *const Snapshot) error{OutOfMemory}![]Change {
    var list: std.ArrayList(Change) = .empty;
    errdefer {
        for (list.items) |c| if (c == .rewrite) gpa.free(c.rewrite.runs);
        list.deinit(gpa);
    }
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
            // An altered table: the same identity, a new object (design
            // D7 of alter-table).
            if (ne == .table) if (tableById(o, ne.table.table.id)) |ot| if (ot.table != ne.table.table) {
                try altered(gpa, &list, n.id, ot, ne.table);
                continue;
            };
            if (o.find(ne.name())) |b| if (sameObject(b, ne)) {
                // The same table with new rows: appended, or rewritten.
                if (ne == .table and b.table.version != ne.table.version) {
                    const ov = b.table.version;
                    const nv = ne.table.version;
                    if (!exec.table.appended(ov, nv)) {
                        const runs = try runsOf(gpa, ov, nv);
                        errdefer gpa.free(runs);
                        try list.append(gpa, .{ .rewrite = .{ .table = ne.table.table, .runs = runs } });
                    } else if (nv.rows > ov.rows) {
                        try appendRows(gpa, &list, ne.table.table, nv, ov.rows);
                    }
                }
                continue;
            };
            try created(gpa, &list, n.id, ne);
        }
    }
    return list.toOwnedSlice(gpa);
}

/// The runs that build `new` from `old` (design D8 of delete-and-update),
/// from segment identity: a segment of `old` keeps its rows; a segment of
/// an old one's lineage, or starting with its rows (`Segment.prefix`),
/// keeps the rows they share, then adds the rest; any other segment is
/// new rows. Adjacent kept rows are one run.
pub fn runsOf(gpa: std.mem.Allocator, old: *const Version, new: *const Version) error{OutOfMemory}![]Run {
    const Place = struct { first: u64, len: u32 };
    var by_segment: std.AutoHashMapUnmanaged(*const exec.table.Segment, u64) = .empty;
    defer by_segment.deinit(gpa);
    var by_lineage: std.AutoHashMapUnmanaged(u64, Place) = .empty;
    defer by_lineage.deinit(gpa);
    // Stored segments by their file and first row: a masked segment of the
    // new version keeps rows of the old one there (design D4 of
    // deletion-vectors).
    const FileRow = struct { file: *const exec.stored.File, row: u64 };
    const Old = struct { first: u64, seg: *const exec.table.Segment };
    var by_place: std.AutoHashMapUnmanaged(FileRow, Old) = .empty;
    defer by_place.deinit(gpa);
    var at: u64 = 0;
    for (old.segments) |seg| {
        try by_segment.put(gpa, seg, at);
        try by_lineage.put(gpa, seg.lineage, .{ .first = at, .len = seg.len });
        if (seg.stored) |p| try by_place.put(gpa, .{ .file = p.file, .row = p.row }, .{ .first = at, .seg = seg });
        at += seg.len;
    }
    var runs: std.ArrayList(Run) = .empty;
    errdefer runs.deinit(gpa);
    for (new.segments) |seg| {
        if (seg.len == 0) continue;
        if (by_segment.get(seg)) |first| {
            try keepRows(gpa, &runs, first, seg.len);
            continue;
        }
        if (seg.stored) |p| {
            if (by_place.get(.{ .file = p.file, .row = p.row })) |o| if (o.seg.stored.?.span == p.span) {
                try runs.append(gpa, .{ .mask = .{ .first = o.first, .old = o.seg, .new = seg } });
                continue;
            };
            try loadRuns(gpa, &runs, seg);
            continue;
        }
        // The old segment this one shares first rows with, if any.
        const lineage = if (by_lineage.contains(seg.lineage)) seg.lineage else if (seg.prefix) |p| p.lineage else seg.lineage;
        var shared: u32 = 0;
        if (by_lineage.get(lineage)) |place| {
            shared = exec.table.sharedRows(lineage, place.len, seg);
            try keepRows(gpa, &runs, place.first, shared);
        }
        if (seg.len > shared) try runs.append(gpa, .{ .rows = .{ .segment = seg, .from = shared, .count = seg.len - shared } });
    }
    return runs.toOwnedSlice(gpa);
}

/// The live rows of a stored segment as `load` runs, each joined to the
/// last run when they follow each other in one file.
fn loadRuns(gpa: std.mem.Allocator, runs: *std.ArrayList(Run), seg: *const exec.table.Segment) error{OutOfMemory}!void {
    const p = seg.stored.?;
    var k: u32 = 0;
    while (k < p.span) {
        if (p.isDeleted(k)) {
            k += 1;
            continue;
        }
        var end = k + 1;
        while (end < p.span and !p.isDeleted(end)) end += 1;
        const first = p.row + k;
        const count: u64 = end - k;
        k = end;
        if (runs.items.len > 0) {
            const last = &runs.items[runs.items.len - 1];
            if (last.* == .load and last.load.file == p.file and last.load.first + last.load.count == first) {
                last.load.count += count;
                continue;
            }
        }
        try runs.append(gpa, .{ .load = .{ .file = p.file, .first = first, .count = count } });
    }
}

fn keepRows(gpa: std.mem.Allocator, runs: *std.ArrayList(Run), first: u64, count: u64) error{OutOfMemory}!void {
    if (count == 0) return;
    if (runs.items.len > 0) {
        const last = &runs.items[runs.items.len - 1];
        if (last.* == .keep and last.keep.first + last.keep.count == first) {
            last.keep.count += count;
            return;
        }
    }
    try runs.append(gpa, .{ .keep = .{ .first = first, .count = count } });
}

/// The rows of `v` from row `from` on (design D4 of streaming-loads):
/// `insert` changes for held rows, a `load` change for each run of
/// segments whose rows follow each other in one load file.
fn appendRows(gpa: std.mem.Allocator, list: *std.ArrayList(Change), t: *const Table, v: *const Version, from: u64) error{OutOfMemory}!void {
    var at: u64 = 0;
    // The first held row not yet in a change.
    var held: ?u64 = null;
    var i: usize = 0;
    while (i < v.segments.len) {
        const seg = v.segments[i];
        const start = at;
        if (start + seg.len <= from or seg.len == 0) {
            at += seg.len;
            i += 1;
            continue;
        }
        const file = loadFile(seg);
        if (file == null or start < from) {
            if (held == null) held = @max(start, from);
            at += seg.len;
            i += 1;
            continue;
        }
        if (held) |h| try list.append(gpa, .{ .insert = .{ .table = t, .version = v, .from = h, .to = start } });
        held = null;
        // The live ranges of the file's segments (design D4 of
        // deletion-vectors), joined where they follow each other.
        var ranges: std.ArrayList(Run) = .empty;
        defer ranges.deinit(gpa);
        var j = i;
        while (j < v.segments.len and loadFile(v.segments[j]) != null) : (j += 1) {
            at += v.segments[j].len;
            try loadRuns(gpa, &ranges, v.segments[j]);
        }
        for (ranges.items) |r| try list.append(gpa, .{ .load = .{ .table = t, .file = r.load.file, .first = r.load.first, .count = r.load.count } });
        i = j;
    }
    if (held) |h| if (v.rows > h) try list.append(gpa, .{ .insert = .{ .table = t, .version = v, .from = h, .to = v.rows } });
}

/// The load file a segment is stored in, if any.
fn loadFile(seg: *const exec.table.Segment) ?*exec.stored.File {
    const p = seg.stored orelse return null;
    return if (p.file.load != null) p.file else null;
}

/// The load files `list` references, each once (owned by the caller).
pub fn loadFiles(gpa: std.mem.Allocator, list: []const Change) error{OutOfMemory}![]*exec.stored.File {
    var out: std.ArrayList(*exec.stored.File) = .empty;
    errdefer out.deinit(gpa);
    for (list) |c| switch (c) {
        .load => |l| {
            const f: *exec.stored.File = @constCast(l.file);
            if (std.mem.indexOfScalar(*exec.stored.File, out.items, f) == null) try out.append(gpa, f);
        },
        .rewrite => |rw| for (rw.runs) |r| if (r == .load) {
            const f: *exec.stored.File = @constCast(r.load.file);
            if (std.mem.indexOfScalar(*exec.stored.File, out.items, f) == null) try out.append(gpa, f);
        },
        else => {},
    };
    return out.toOwnedSlice(gpa);
}

fn runKind(r: Run) RunKind {
    return switch (r) {
        .keep => .keep,
        .rows => .rows,
        .load => .load,
        .mask => .mask,
    };
}

/// A load file as the log names it: its name in `loads/` and its column
/// summaries.
fn fileRef(e: *encoding.Encoder, f: *const exec.stored.File) WriteError!void {
    const l = f.load orelse return error.StoredRows;
    try e.string(std.fs.path.basename(f.path));
    try e.int(u32, @intCast(l.summaries.len));
    for (l.summaries) |sm| {
        try e.int(i64, sm.values);
        try e.int(i64, sm.nulls);
        try e.int(i64, sm.size);
        try e.int(u8, @intFromBool(sm.has_bounds));
        try e.int(i128, sm.int_min);
        try e.int(i128, sm.int_max);
        try e.int(u64, @bitCast(sm.float_min));
        try e.int(u64, @bitCast(sm.float_max));
        try e.string(sm.bytes_min);
        try e.string(sm.bytes_max);
    }
}

/// A load file reference read back: its name and summaries (in `a`).
pub const FileRef = struct { name: []const u8, summaries: []parquet.writer.Summary };

pub fn readFileRef(dec: *encoding.Decoder, a: std.mem.Allocator) encoding.Decoder.Error!FileRef {
    const name = try dec.string(a);
    // A summary takes at least 3 × 8 + 1 + 2 × 16 + 2 × 8 + 2 × 4 bytes.
    const summaries = try a.alloc(parquet.writer.Summary, try dec.count(u32, 81));
    for (summaries) |*sm| sm.* = .{
        .values = try dec.int(i64),
        .nulls = try dec.int(i64),
        .size = try dec.int(i64),
        .has_bounds = try dec.boolean(),
        .int_min = try dec.int(i128),
        .int_max = try dec.int(i128),
        .float_min = @bitCast(try dec.int(u64)),
        .float_max = @bitCast(try dec.int(u64)),
        .bytes_min = try dec.string(a),
        .bytes_max = try dec.string(a),
    };
    return .{ .name = name, .summaries = summaries };
}

/// The same table or view object, whatever its rows.
/// The table of identity `id` in `s`, if any.
fn tableById(s: *const Schema, id: u64) ?catalog.TableEntry {
    for (s.entries) |e| if (e == .table and e.table.table.id == id) return e.table;
    return null;
}

/// Whether `new` keeps `old`'s rows as they are: the same columns, in
/// order, by field id (design D3 of alter-table).
fn sameLayout(old: *const Table, new: *const Table) bool {
    if (old.columns.len != new.columns.len) return false;
    for (old.columns, new.columns) |a, b| if (a.field_id != b.field_id) return false;
    return true;
}

/// Whether `t`'s field ids are those `create_table` gives on replay:
/// `1..n`, the next `n + 1`.
fn plainIds(t: *const Table) bool {
    for (t.columns, 1..) |c, i| if (c.field_id != i) return false;
    return t.next_field_id == t.columns.len + 1;
}

/// A table altered since `old`: its new definition, then its rows (the
/// difference to the old rows when it kept them, else all of them).
fn altered(gpa: std.mem.Allocator, list: *std.ArrayList(Change), schema: u64, old: catalog.TableEntry, new: catalog.TableEntry) error{OutOfMemory}!void {
    const keep = sameLayout(old.table, new.table);
    try list.append(gpa, .{ .alter_table = .{ .schema = schema, .table = new.table, .keep_rows = keep } });
    if (!keep) {
        if (new.version.rows > 0) try appendRows(gpa, list, new.table, new.version, 0);
        return;
    }
    const ov = old.version;
    const nv = new.version;
    if (ov == nv) return;
    if (!exec.table.appended(ov, nv)) {
        const runs = try runsOf(gpa, ov, nv);
        errdefer gpa.free(runs);
        try list.append(gpa, .{ .rewrite = .{ .table = new.table, .runs = runs } });
    } else if (nv.rows > ov.rows) {
        try appendRows(gpa, list, new.table, nv, ov.rows);
    }
}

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
            // Created and altered before the commit: its field ids follow
            // (design D7 of alter-table).
            if (!plainIds(t.table)) try list.append(gpa, .{ .alter_table = .{ .schema = schema, .table = t.table, .keep_rows = true } });
            if (t.version.rows > 0) try appendRows(gpa, list, t.table, t.version, 0);
        },
        .view => |v| try list.append(gpa, .{ .create_view = .{ .schema = schema, .view = v } }),
    }
}

pub const WriteError = encoding.Encoder.Error || error{StoredRows};

/// Encodes `c`. `scratch` is for the row lists of list columns. New rows
/// are held in memory: a segment is stored only after a checkpoint of a
/// snapshot that lists it (design D4 of tables-from-files).
pub fn write(e: *encoding.Encoder, scratch: std.mem.Allocator, c: Change) WriteError!void {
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
        .alter_table => |at| {
            const t = at.table;
            try e.int(u64, at.schema);
            try e.int(u64, t.id);
            try e.string(t.name);
            try e.int(u32, @intCast(t.columns.len));
            for (t.columns, t.defaults) |col, default| {
                try e.string(col.name);
                try e.sqlType(col.type);
                try e.int(u8, @intFromBool(col.not_null));
                try e.int(u8, @intFromBool(default != null));
                if (default) |text| try e.string(text);
                try e.int(u32, col.field_id);
            }
            try e.int(u32, t.next_field_id);
            try e.int(u32, @intCast(t.keys.len));
            for (t.keys) |k| {
                try e.int(u8, @intFromBool(k.primary));
                try e.int(u32, @intCast(k.columns.len));
                for (k.columns) |col| try e.int(u16, col);
            }
            try e.int(u8, @intFromBool(at.keep_rows));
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
        .setting => |st| {
            try e.string(st.name);
            try e.int(u8, @intFromBool(st.value != null));
            if (st.value) |v| try e.string(v);
        },
        .user => |u| {
            try e.string(u.name);
            try e.int(u8, @intFromBool(u.hash != null));
            if (u.hash) |h| try e.string(h);
        },
        .access => |ac| {
            try e.string(ac.key);
            try e.int(u8, @intFromBool(ac.value != null));
            if (ac.value) |v| try e.string(v);
        },
        .rewrite => |rw| {
            try e.int(u64, rw.table.id);
            // Adjacent pieces of held new rows are one run of several
            // chunks; rows of a load file are referenced (design D4 of
            // streaming-loads).
            var count: u32 = 0;
            for (rw.runs, 0..) |r, i| {
                const kind = runKind(r);
                if (kind != .rows or i == 0 or runKind(rw.runs[i - 1]) != .rows) count += 1;
            }
            try e.int(u32, count);
            var i: usize = 0;
            while (i < rw.runs.len) {
                switch (runKind(rw.runs[i])) {
                    .keep => {
                        const k = rw.runs[i].keep;
                        try e.int(u8, @backingInt(RunKind.keep));
                        try e.int(u64, k.first);
                        try e.int(u64, k.count);
                        i += 1;
                    },
                    .mask => {
                        const mk = rw.runs[i].mask;
                        const op = mk.old.stored.?;
                        const np = mk.new.stored.?;
                        try e.int(u8, @backingInt(RunKind.mask));
                        try e.int(u64, mk.first);
                        try e.int(u32, mk.old.len);
                        // Bit `i`: whether the old segment's row `i` stays.
                        const bits = try scratch.alloc(u8, (mk.old.len + 7) / 8);
                        @memset(bits, 0);
                        var visible: u32 = 0;
                        for (0..op.span) |k| {
                            if (op.isDeleted(k)) continue;
                            if (!np.isDeleted(k)) bits[visible / 8] |= @as(u8, 1) << @intCast(visible % 8);
                            visible += 1;
                        }
                        try e.string(bits);
                        i += 1;
                    },
                    .load => {
                        const l = rw.runs[i].load;
                        try e.int(u8, @backingInt(RunKind.load));
                        try fileRef(e, l.file);
                        try e.int(u64, l.first);
                        try e.int(u64, l.count);
                        i += 1;
                    },
                    .rows => {
                        var end = i;
                        var rows: u64 = 0;
                        while (end < rw.runs.len and runKind(rw.runs[end]) == .rows) : (end += 1) rows += rw.runs[end].rows.count;
                        try e.int(u8, @backingInt(RunKind.rows));
                        try e.int(u64, rows);
                        for (rw.runs[i..end]) |r| {
                            if (r.rows.segment.stored != null) return error.StoredRows;
                            try e.chunk(scratch, r.rows.segment.columns, r.rows.from, r.rows.count);
                        }
                        i = end;
                    },
                }
            }
        },
        .insert => |ins| {
            try e.int(u64, ins.table.id);
            try e.int(u64, ins.to - ins.from);
            // One chunk per segment (or the part of it within the range).
            var at: u64 = 0;
            for (ins.version.segments) |seg| {
                defer at += seg.len;
                const lo = @max(at, ins.from);
                const hi = @min(at + seg.len, ins.to);
                if (lo >= hi) continue;
                if (seg.stored != null) return error.StoredRows;
                try e.chunk(scratch, seg.columns, @intCast(lo - at), @intCast(hi - lo));
            }
        },
        .load => |l| {
            try e.int(u64, l.table.id);
            try fileRef(e, l.file);
            try e.int(u64, l.first);
            try e.int(u64, l.count);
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
    defer free(testing.allocator, list);
    var out: std.ArrayList(u8) = .empty;
    for (list) |c| {
        switch (c) {
            .create_schema => |s| try out.print(a, "create_schema {d} {s}", .{ s.id, s.name }),
            .drop_schema => |id| try out.print(a, "drop_schema {d}", .{id}),
            .create_table => |ct| try out.print(a, "create_table {d} {d} {s}", .{ ct.schema, ct.table.id, ct.table.name }),
            .create_view => |cv| try out.print(a, "create_view {d} {s}", .{ cv.schema, cv.view.name }),
            .drop_entry => |de| try out.print(a, "drop_entry {d} {s}", .{ de.schema, de.name }),
            .insert => |ins| try out.print(a, "insert {d} {d}", .{ ins.table.id, ins.to - ins.from }),
            .load => |l| try out.print(a, "load {d} {d}+{d}", .{ l.table.id, l.first, l.count }),
            .setting => |st| try out.print(a, "setting {s}", .{st.name}),
            .user => |u| try out.print(a, "user {s}", .{u.name}),
            .access => |ac| try out.print(a, "access {s}", .{ac.key}),
            .alter_table => |at| try out.print(a, "alter_table {d} {d} {s} keep={}", .{ at.schema, at.table.id, at.table.name, at.keep_rows }),
            .rewrite => |rw| {
                try out.print(a, "rewrite {d}", .{rw.table.id});
                for (rw.runs) |r| switch (r) {
                    .keep => |k| try out.print(a, " keep {d}+{d}", .{ k.first, k.count }),
                    .rows => |n| try out.print(a, " rows {d}", .{n.count}),
                    .load => |l| try out.print(a, " load {d}", .{l.count}),
                    .mask => |mk| try out.print(a, " mask {d}+{d}", .{ mk.first, mk.old.len }),
                };
            },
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

/// The runs from `old` to `new` as text.
fn describeRuns(a: std.mem.Allocator, old: *const Version, new: *const Version) ![]const u8 {
    if (exec.table.appended(old, new)) return "appended";
    const runs = try runsOf(testing.allocator, old, new);
    defer testing.allocator.free(runs);
    var out: std.ArrayList(u8) = .empty;
    for (runs) |r| switch (r) {
        .keep => |k| try out.print(a, "keep {d}+{d} ", .{ k.first, k.count }),
        .rows => |n| try out.print(a, "rows {d} ", .{n.count}),
        .load => |l| try out.print(a, "load {d}+{d} ", .{ l.first, l.count }),
        .mask => |mk| try out.print(a, "mask {d}+{d} ", .{ mk.first, mk.old.len }),
    };
    return out.items;
}

test "the runs of a rewrite; appends stay appends" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bs = batch_size;
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    const old = try addRows(gpa, empty, 2 * bs + 10);
    defer old.release(gpa);

    // Appends: a refilled last segment and a new one.
    const grown = try addRows(gpa, old, bs);
    defer grown.release(gpa);
    try testing.expectEqualStrings("appended", try describeRuns(a, old, grown));

    // A delete in the middle: the first segment kept, the second one
    // compacted (its rows before the deleted one kept), the third (partly
    // filled) shared.
    {
        var r = exec.table.Rewrite.init(gpa, &.{.integer}, &test_d);
        defer r.deinit();
        try r.keep(old, 0, bs + 5);
        try r.keep(old, bs + 6, bs + 4);
        const v = try r.finish();
        defer v.release(gpa);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "keep 0+{d} rows {d} keep {d}+10 ", .{ bs + 5, bs - 6, 2 * bs }), try describeRuns(a, old, v));
    }
    // An update in place: one row replaced in the second segment.
    {
        var r = exec.table.Rewrite.init(gpa, &.{.integer}, &test_d);
        defer r.deinit();
        try r.keep(old, 0, bs + 7);
        try r.copy(old.segments[0].columns, 0, 1);
        try r.keep(old, bs + 8, bs + 2);
        const v = try r.finish();
        defer v.release(gpa);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "keep 0+{d} rows {d} keep {d}+10 ", .{ bs + 7, bs - 7, 2 * bs }), try describeRuns(a, old, v));
    }
    // A delete, then an insert refilling the last segment of the rewrite.
    {
        var r = exec.table.Rewrite.init(gpa, &.{.integer}, &test_d);
        defer r.deinit();
        try r.keep(old, 1, old.rows - 1);
        const v = try r.finish();
        defer v.release(gpa);
        const after = try addRows(gpa, v, 3);
        defer after.release(gpa);
        // Rows 1.. of the first segment copied; the other two shared, the
        // last one refilled by the insert (kept rows, then 3 new ones).
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "rows {d} keep {d}+{d} rows 3 ", .{ bs - 1, bs, bs + 10 }), try describeRuns(a, old, after));
        // From the rewrite to the insert after it: an append.
        try testing.expectEqualStrings("appended", try describeRuns(a, v, after));
    }
    // Every row deleted.
    try testing.expectEqualStrings("", try describeRuns(a, old, empty));
}

test "an append split into insert and load changes; a rewrite with load runs (streaming-loads)" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bs = batch_size;

    var base = try Snapshot.initial(gpa);
    defer base.release(gpa);
    base = try withTable(gpa, base, catalog.public_id, 1, "t", 3);
    const t = base.schemaById(catalog.public_id).?.findTable("t").?;
    // Two held rows, a load of bs + 5 rows, one held row.
    const v1 = try addRows(gpa, t.version, 2);
    defer v1.release(gpa);
    const v2 = try exec.table.loadedForTests(gpa, v1, bs + 5);
    defer v2.release(gpa);
    const v3 = try addRows(gpa, v2, 1);
    defer v3.release(gpa);
    base.retain();
    const next = try put(gpa, base, catalog.public_id, "t", .{ .table = .{ .table = t.table, .version = v3 } });
    defer next.release(gpa);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "insert 1 2\nload 1 0+{d}\ninsert 1 1\n", .{bs + 5}), try describe(a, base, next));
    const list = try compute(gpa, base, next);
    defer free(gpa, list);
    const files = try loadFiles(gpa, list);
    defer gpa.free(files);
    try testing.expectEqual(1, files.len);

    // A delete of the first row in the transaction that loaded: from the
    // snapshot before it, the held rows are copied, the load's segments
    // are load runs, the last row is new. (From `next`, the load's
    // segments are kept rows.)
    var r = exec.table.Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r.deinit();
    try r.keep(v3, 1, v3.rows - 1);
    const v4 = try r.finish();
    defer v4.release(gpa);
    next.retain();
    const after = try put(gpa, next, catalog.public_id, "t", .{ .table = .{ .table = t.table, .version = v4 } });
    defer after.release(gpa);
    const text = try describe(a, base, after);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "rewrite 1 rows 4 load {d} rows 1\n", .{bs + 5}), text);
    try testing.expect(std.mem.startsWith(u8, try describe(a, next, after), "rewrite 1 rows 4 keep "));
    const rewrite = try compute(gpa, base, after);
    defer free(gpa, rewrite);
    const in_rewrite = try loadFiles(gpa, rewrite);
    defer gpa.free(in_rewrite);
    try testing.expectEqual(1, in_rewrite.len);
}

test "masked stored segments as keep runs and load runs (deletion-vectors)" {
    const gpa = testing.allocator;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bs = batch_size;
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    // Two held rows, then two stored segments (bs and 5 rows) of a load file.
    const held = try addRows(gpa, empty, 2);
    defer held.release(gpa);
    const old = try exec.table.loadedForTests(gpa, held, bs + 5);
    defer old.release(gpa);
    // Rows 3 and bs + 4 deleted (a row of each stored segment).
    var r = exec.table.Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r.deinit();
    try r.keep(old, 0, 3);
    try r.keep(old, 4, bs);
    try r.keep(old, bs + 5, 2);
    const v = try r.finish();
    defer v.release(gpa);
    try testing.expectEqual(3, v.segments.len);
    try testing.expect(v.segments[1].stored.?.deleted != null);
    // From the old version: kept ranges around the deleted rows.
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "keep 0+2 mask 2+{d} mask {d}+5 ", .{ bs, bs + 2 }), try describeRuns(a, old, v));
    // From before the load (the load and the delete in one commit): the
    // live ranges of the file.
    // (`v` only grew from `held`, so compute the runs directly.)
    const runs = try runsOf(gpa, held, v);
    defer gpa.free(runs);
    var out: std.ArrayList(u8) = .empty;
    for (runs) |run| switch (run) {
        .keep => |k| try out.print(a, "keep {d}+{d} ", .{ k.first, k.count }),
        .rows => |n| try out.print(a, "rows {d} ", .{n.count}),
        .load => |l| try out.print(a, "load {d}+{d} ", .{ l.first, l.count }),
        .mask => |mk| try out.print(a, "mask {d}+{d} ", .{ mk.first, mk.old.len }),
    };
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "keep 0+2 load 0+1 load 2+{d} load {d}+2 ", .{ bs, bs + 3 }), out.items);
}

/// `t` altered: a new table object of the same identity, under `name`,
/// its one column with field id `field_id` (design D1, D2 of alter-table).
fn alteredTable(gpa: std.mem.Allocator, snap: *Snapshot, old_name: []const u8, name: []const u8, field_id: u32, version: *Version) !*Snapshot {
    const t = try Table.create(gpa, .{ .id = 1, .name = name, .columns = &.{.{ .name = "b", .type = .integer, .not_null = false, .field_id = field_id }}, .defaults = &.{null}, .keys = &.{}, .next_field_id = field_id + 1 });
    defer t.release(gpa);
    const without = try put(gpa, snap, catalog.public_id, old_name, null);
    return put(gpa, without, catalog.public_id, name, .{ .table = .{ .table = t, .version = version } });
}

test "an altered table: its definition, then its rows when they were rebuilt (alter-table)" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var base = try Snapshot.initial(gpa);
    defer base.release(gpa);
    base = try withTable(gpa, base, catalog.public_id, 1, "t", 3);
    const old = base.schemaById(catalog.public_id).?.findTable("t").?;

    // Renamed, the rows kept: no rows logged.
    base.retain();
    const renamed = try alteredTable(gpa, base, "t", "items", 1, old.version);
    defer renamed.release(gpa);
    try testing.expectEqualStrings("drop_entry 0 t\nalter_table 0 1 items keep=true\n", try describe(a, base, renamed));

    // Kept rows with more appended: only the new ones.
    const more = try addRows(gpa, old.version, 2);
    defer more.release(gpa);
    base.retain();
    const grown = try alteredTable(gpa, base, "t", "t", 1, more);
    defer grown.release(gpa);
    try testing.expectEqualStrings("drop_entry 0 t\nalter_table 0 1 t keep=true\ninsert 1 2\n", try describe(a, base, grown));

    // Rebuilt (a new field id): every row.
    const rebuilt_rows = try addRows(gpa, old.version, 0);
    defer rebuilt_rows.release(gpa);
    base.retain();
    const rebuilt = try alteredTable(gpa, base, "t", "t", 2, rebuilt_rows);
    defer rebuilt.release(gpa);
    try testing.expectEqualStrings("drop_entry 0 t\nalter_table 0 1 t keep=false\ninsert 1 3\n", try describe(a, base, rebuilt));

    // Created and altered in one commit: field ids follow the creation.
    var empty = try Snapshot.initial(gpa);
    defer empty.release(gpa);
    try testing.expectEqualStrings("create_table 0 1 t\nalter_table 0 1 t keep=true\ninsert 1 3\n", try describe(a, empty, rebuilt));
}
