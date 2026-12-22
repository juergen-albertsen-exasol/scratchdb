//! Tables as Iceberg tables (design D4, D5, D7, D8, D9 of checkpoints):
//! writing the rows a table gained since the last checkpoint as one
//! Parquet data file and an `append` snapshot, the rows it lost as
//! deletion vectors (design D7 of deletion-vectors), opening a table's data
//! files as stored segments (design D2 of tables-from-files: rows are read
//! from them, not loaded), storing the segments a checkpoint wrote, and
//! settling table versions newer than the catalog file's (removing those
//! of unfinished checkpoints, refusing those of other tools).
//!
//! Each column is stored as the nearest Iceberg type (`icebergType`);
//! `INTERVAL` values as their text, list and struct values as a one-row chunk of the
//! log's row encoding in a `binary` column. Loading reads each column as
//! the SQL type of its Iceberg type (`readType`) and converts back to the
//! declared type.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const iceberg = @import("../iceberg.zig");
const encoding = @import("../exec.zig").encoding;
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;
const Vector = exec.vector.Vector;
const Batch = exec.vector.Batch;
const Table = exec.table.Table;
const Version = exec.table.Version;
const IceType = iceberg.schema.Type;

pub const Error = error{ Sql, OutOfMemory };

/// The summary field that marks a snapshot as written by a checkpoint:
/// the number of the last commit it holds.
pub const commit_field = "scratchdb.commit";
pub const types_property = "scratchdb.sql-types";
pub const id_property = "scratchdb.table-id";

/// How table files are written (design D1, D2 of table-file-layout).
pub const table_file_options: parquet.writer.Options = .{ .codec = .lz4_raw, .dictionary = true };

/// A data file with fewer rows is small (eight row groups), and a run of
/// this many small files at a table's end is merged into one (design D5
/// of table-file-layout).
pub const small_file_rows: u64 = 8 * parquet.writer.row_group_rows;
pub const merged_files = 8;

/// The Iceberg type a column of SQL type `t` is stored as (design D5).
pub fn icebergType(t: SqlType) IceType {
    return switch (t) {
        .boolean => .boolean,
        .tinyint, .smallint, .integer => .int,
        .bigint => .long,
        .real => .float,
        .double => .double,
        .decimal => |dec| .{ .decimal = .{ .precision = dec.precision, .scale = dec.scale } },
        .date => .date,
        .time => .time,
        .timestamp => .timestamp,
        .timestamptz => .timestamptz,
        .uuid => .uuid,
        .bytea, .list, .@"struct", .map, .array => .binary,
        // Tables have no NULL columns and no added types (`roadmap/extensions.md`).
        .varchar, .interval, .null, .added => .string,
    };
}

/// The SQL type a column of Iceberg type `t` is read as.
pub fn readType(t: IceType) SqlType {
    return switch (t) {
        .boolean => .boolean,
        .int => .integer,
        .long => .bigint,
        .float => .real,
        .double => .double,
        .decimal => |dec| .{ .decimal = .{ .precision = dec.precision, .scale = dec.scale } },
        .date => .date,
        .time => .time,
        .timestamp => .timestamp,
        .timestamptz => .timestamptz,
        .string => .varchar,
        .uuid => .uuid,
        .binary => .bytea,
    };
}

/// What the last checkpoint wrote of a table.
pub const Stored = struct {
    /// Relative to the data directory; owned by the directory.
    location: []const u8,
    /// The Iceberg metadata version.
    version: u32,
    rows: u64,
    /// The segments of the version written, in memory only (design D10 of
    /// delete-and-update); owned by the directory.
    layout: []const Piece = &.{},
    /// The version's data files in row order, one reference each (design
    /// D5 of tables-from-files); owned by the directory.
    files: []const *exec.stored.File = &.{},
    /// `shapeOf` the table written (design D8 of alter-table).
    shape: u64 = 0,
};

/// Releases `files` and frees the list.
pub fn releaseFiles(gpa: std.mem.Allocator, files: []const *exec.stored.File) void {
    for (files) |f| f.release(gpa);
    gpa.free(files);
}

/// Stores every segment of `v` from row `from` on whose rows lie within
/// one of `files` (new files holding `v`'s rows from `from` on, in row
/// order; design D2 of tables-from-files, D7 of deletion-vectors): a held
/// segment drops its vectors, a stored one points to the file that now
/// holds its rows, unmasked. A segment across two files stays as it is.
pub fn storeSegments(gpa: std.mem.Allocator, v: *const Version, from: u64, files: []const *exec.stored.File) void {
    var k: usize = 0;
    var file_start: u64 = from;
    var at: u64 = 0;
    for (v.segments) |seg| {
        defer at += seg.len;
        if (seg.len == 0 or at < from) continue;
        while (k < files.len and file_start + files[k].rows <= at) {
            file_start += files[k].rows;
            k += 1;
        }
        if (k == files.len) return;
        if (at + seg.len > file_start + files[k].rows) continue;
        seg.store(gpa, files[k], at - file_start);
    }
}

/// A segment as `Stored.layout` remembers it.
pub const Piece = struct { lineage: u64, len: u32 };

/// The layout of `v`'s segments (owned by the caller).
pub fn layoutOf(gpa: std.mem.Allocator, v: *const Version) error{OutOfMemory}![]Piece {
    const out = try gpa.alloc(Piece, v.segments.len);
    for (out, v.segments) |*o, seg| o.* = .{ .lineage = seg.lineage, .len = seg.len };
    return out;
}

/// How many first rows of the version that `layout` describes are the
/// first rows of `v` (design D4, D10 of delete-and-update): as
/// `exec.table.unchangedPrefix`, by lineage alone, since a segment of one
/// lineage and length holds the same rows.
pub fn unchangedRows(layout: []const Piece, v: *const Version) u64 {
    var rows: u64 = 0;
    for (layout, 0..) |piece, i| {
        if (i >= v.segments.len) break;
        const seg = v.segments[i];
        if (seg.lineage == piece.lineage and seg.len == piece.len) {
            rows += piece.len;
            continue;
        }
        rows += exec.table.sharedRows(piece.lineage, piece.len, seg);
        break;
    }
    return rows;
}

/// What `write` wrote: the new metadata version, which of the stored data
/// files (indexes, in row order) it kept, the first row of the version
/// that the new data files hold, and their paths in row order (allocated
/// with the `gpa` given; free with `free`).
pub const Written = struct {
    version: u32,
    kept: []const usize = &.{},
    from: u64 = 0,
    paths: []const []const u8 = &.{},

    pub fn free(w: Written, gpa: std.mem.Allocator) void {
        for (w.paths) |p| gpa.free(p);
        gpa.free(w.paths);
        gpa.free(w.kept);
    }
};

/// How a version relates to its table's stored data files (design D7 of
/// deletion-vectors): per file (in row order) the rows the version no
/// longer shows, and the first row after the files' rows.
const Walk = struct {
    deleted: []const []u64,
    dead: []const u64,
    appended_from: u64,
};

/// Walks `v`'s segments while they are stored in `files`, in file order
/// and rising rows; null when a later segment refers to them again.
fn walk(a: std.mem.Allocator, v: *const Version, files: []const *exec.stored.File) error{OutOfMemory}!?Walk {
    const covered = try a.alloc([]u64, files.len);
    for (covered, files) |*c, f| c.* = try iceberg.dv.empty(a, f.rows);
    var index: std.AutoHashMapUnmanaged(*const exec.stored.File, usize) = .empty;
    for (files, 0..) |f, i| try index.put(a, f, i);
    var at: u64 = 0;
    var appended_from: ?u64 = null;
    var last: ?struct { file: usize, end: u64 } = null;
    for (v.segments) |seg| {
        const known: ?usize = if (seg.stored) |p| index.get(p.file) else null;
        if (appended_from == null) {
            if (known) |i| {
                const p = seg.stored.?;
                if (last) |l| if (l.file > i or (l.file == i and p.row < l.end)) return null;
                if (p.row + p.span > files[i].rows) return null;
                for (0..p.span) |k| if (!p.isDeleted(k)) iceberg.dv.set(covered[i], p.row + k);
                last = .{ .file = i, .end = p.row + p.span };
                at += seg.len;
                continue;
            }
            appended_from = at;
        }
        if (known != null) return null;
        at += seg.len;
    }
    const dead = try a.alloc(u64, files.len);
    for (covered, files, dead) |c, f, *n| {
        // The rows not covered are deleted.
        for (c) |*w| w.* = ~w.*;
        if (f.rows % 64 != 0) c[c.len - 1] &= (@as(u64, 1) << @intCast(f.rows % 64)) - 1;
        n.* = iceberg.dv.cardinality(c);
    }
    return .{ .deleted = covered, .dead = dead, .appended_from = appended_from orelse at };
}

/// Writes `t`'s rows of `version` into its Iceberg table at `location`
/// (created when `prev` is null) with a snapshot marked with `commit`;
/// returns what it wrote. When the version shows the stored files' rows
/// in order (some deleted) followed by other rows (design D7 of
/// deletion-vectors): files that lost rows get deletion vectors (or go,
/// when no row is left) and the other rows are appended, load files as
/// they are (design D5 of streaming-loads) and the rows between them as
/// new files; unless from the first file that lost rows on, the files
/// hold at least as many deleted rows as live ones: then those files are
/// replaced by one file of the version's rows from there on. Otherwise
/// `unchanged` (how many of the stored rows the version still has first)
/// decides as in design D10 of delete-and-update. `name` names the table
/// in messages.
pub fn write(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, prev: ?Stored, unchanged: u64, t: *const Table, version: *const Version, commit: u64, name: []const u8, writing: exec.writes.Writing, d: *Diagnostic) Error!Written {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try std.fs.path.join(a, &.{ root, location });
    var ice = if (prev) |p| try iceberg.Table.openVersion(gpa, io, dir, p.version, d) else blk: {
        // A directory of this id was left by a checkpoint that never
        // finished: nothing refers to it.
        std.Io.Dir.cwd().deleteTree(io, dir) catch |err| return fail(d, dir, err);
        const properties = [_]iceberg.table.Property{
            .{ .key = types_property, .value = try sqlTypes(a, t) },
            .{ .key = id_property, .value = try std.fmt.allocPrint(a, "{d}", .{t.id}) },
        };
        break :blk try iceberg.Table.createWith(gpa, io, dir, try schemaOf(a, t), &properties, d);
    };
    defer ice.deinit();
    // A table altered since (design D8 of alter-table): its new schema
    // and SQL types go with the commit.
    var new_schema: ?[]const iceberg.schema.Column = null;
    var new_properties: []const iceberg.table.Property = &.{};
    if (prev != null) {
        const columns = try schemaOf(a, t);
        if (!(iceberg.schema.Schema{ .id = ice.schema.id, .columns = columns }).sameColumns(ice.schema)) new_schema = columns;
        const want = try sqlTypes(a, t);
        const have: ?[]const u8 = switch (ice.meta.get("properties") orelse std.json.Value.null) {
            .object => |o| switch (o.get(types_property) orelse std.json.Value.null) {
                .string => |s| s,
                else => null,
            },
            else => null,
        };
        if (have == null or !std.mem.eql(u8, have.?, want)) {
            const list = try a.alloc(iceberg.table.Property, 1);
            list[0] = .{ .key = types_property, .value = want };
            new_properties = list;
        }
    }
    const stored_files: []const *exec.stored.File = if (prev) |p| p.files else &.{};
    // The stored files as Iceberg lists them, in row order.
    const files = try inRowOrder(a, ice.files);
    if (files.len != stored_files.len) return damaged(d, name, "its Iceberg table does not list the data files it had");
    for (files, stored_files) |f, sf| {
        if (!std.mem.eql(u8, f.path, sf.path)) return damaged(d, name, "its Iceberg table does not list the data files it had");
    }
    // Rows of the version from which on the new files hold the rows.
    var from: u64 = if (prev) |p| p.rows else 0;
    var kept: std.ArrayList(usize) = .empty;
    var remove: std.ArrayList([]const u8) = .empty;
    var deletes: std.ArrayList(iceberg.table.NewDv) = .empty;
    // Whether the rows from `from` on go into one new file (a rewrite or
    // a compaction) rather than pieces.
    var one_file = false;
    const walked = if (prev != null) try walk(a, version, stored_files) else null;
    if (walked) |w| {
        from = w.appended_from;
        var first_changed: ?usize = null;
        for (files, w.dead, 0..) |f, dead, i| {
            const had: u64 = if (f.dv) |v| @intCast(v.cardinality) else 0;
            if (dead != had) {
                first_changed = i;
                break;
            }
        }
        if (first_changed) |fc| {
            var dead_rows: u64 = 0;
            var live_rows: u64 = 0;
            for (stored_files[fc..], w.dead[fc..]) |sf, dead| {
                dead_rows += dead;
                live_rows += sf.rows - dead;
            }
            for (0..fc) |i| try kept.append(a, i);
            if (dead_rows >= live_rows) {
                // Mostly dead: the files from the first changed one on are
                // replaced by the version's rows from there on.
                from = 0;
                for (stored_files[0..fc], w.dead[0..fc]) |sf, dead| from += sf.rows - dead;
                for (files[fc..]) |f| try remove.append(a, f.location);
                one_file = true;
            } else {
                var vectors: std.ArrayList(iceberg.dv.Vector) = .empty;
                for (files[fc..], stored_files[fc..], w.dead[fc..], w.deleted[fc..], fc..) |f, sf, dead, bits, i| {
                    const had: u64 = if (f.dv) |v| @intCast(v.cardinality) else 0;
                    if (dead == sf.rows) {
                        try remove.append(a, f.location);
                        continue;
                    }
                    try kept.append(a, i);
                    if (dead != had) try vectors.append(a, .{ .referenced = f.location, .bits = bits });
                }
                if (vectors.items.len > 0) try deletes.appendSlice(a, try writeVectors(io, a, &ice, vectors.items, d));
            }
        } else {
            for (0..files.len) |i| try kept.append(a, i);
            if (version.rows > from) {
                // Rows appended: with the new file, would the small files
                // at the end be `merged_files`? Then they and the new rows
                // become one.
                var tail: usize = 0;
                var tail_rows: u64 = 0;
                while (tail < files.len) : (tail += 1) {
                    const f = files[files.len - 1 - tail];
                    if (@as(u64, @intCast(f.record_count)) >= small_file_rows) break;
                    tail_rows += @intCast(f.liveRows());
                }
                if (tail + 1 >= merged_files) {
                    for (files[files.len - tail ..]) |f| try remove.append(a, f.location);
                    kept.shrinkRetainingCapacity(files.len - tail);
                    from -= tail_rows;
                    one_file = true;
                }
            }
        }
    } else if (prev != null) {
        // A version the walk cannot follow: keep the files that end within
        // the unchanged rows, in the order of their rows; replace the
        // others (design D10 of delete-and-update).
        var start: u64 = 0;
        for (files, 0..) |f, i| {
            const end = start + @as(u64, @intCast(f.liveRows()));
            if (end <= unchanged and remove.items.len == 0) {
                start = end;
                try kept.append(a, i);
                continue;
            }
            try remove.append(a, f.location);
        }
        from = start;
        one_file = remove.items.len > 0;
    }
    var add: std.ArrayList(iceberg.table.NewFile) = .empty;
    // Until committed, the new files are no snapshot's.
    var committed = false;
    defer if (!committed) {
        for (add.items) |f| std.Io.Dir.cwd().deleteFile(io, f.path) catch {};
        if (deletes.items.len > 0) std.Io.Dir.cwd().deleteFile(io, deletes.items[0].path) catch {};
    };
    if (version.rows > from) {
        if (one_file) {
            try add.ensureUnusedCapacity(a, 1);
            add.appendAssumeCapacity(try writeDataFile(gpa, io, a, &ice, t, version, from, version.rows, writing, d));
        } else for (try piecesOf(a, version, from)) |piece| {
            try add.ensureUnusedCapacity(a, 1);
            switch (piece) {
                .link => |f| add.appendAssumeCapacity(try linkDataFile(gpa, io, a, &ice, t, version, f, writing, d)),
                .write => |r| add.appendAssumeCapacity(try writeDataFile(gpa, io, a, &ice, t, version, r.from, r.to, writing, d)),
            }
        }
    }
    const owned_kept = try gpa.dupe(usize, kept.items);
    errdefer gpa.free(owned_kept);
    const files_changed = add.items.len > 0 or remove.items.len > 0 or deletes.items.len > 0;
    if (!files_changed and new_schema == null and new_properties.len == 0) {
        committed = true;
        return .{ .version = ice.version, .kept = owned_kept, .from = version.rows };
    }
    const summary = [_]iceberg.table.Property{.{ .key = commit_field, .value = try std.fmt.allocPrint(a, "{d}", .{commit}) }};
    const operation: iceberg.table.Operation = if (remove.items.len == 0 and deletes.items.len == 0) .append else if (add.items.len > 0) .overwrite else .delete;
    ice.commit(.{ .operation = operation, .add = add.items, .remove = remove.items, .deletes = deletes.items, .schema = new_schema, .properties = new_properties, .snapshot = files_changed, .summary = &summary, .retry = false, .keep_snapshots = kept_versions }, d) catch |err| {
        if (err == error.Sql and d.category == .conflict) return changedByOthers(d, name, ice.version + 1);
        return err;
    };
    committed = true;
    const paths = try gpa.alloc([]const u8, add.items.len);
    var done: usize = 0;
    errdefer {
        for (paths[0..done]) |p| gpa.free(p);
        gpa.free(paths);
    }
    for (paths, add.items) |*p, f| {
        p.* = try gpa.dupe(u8, f.path);
        done += 1;
    }
    return .{ .version = ice.version, .kept = owned_kept, .from = from, .paths = paths };
}

/// The Iceberg schema of `t`'s columns, by field id (design D8 of
/// alter-table).
pub fn schemaOf(a: std.mem.Allocator, t: *const Table) error{OutOfMemory}![]iceberg.schema.Column {
    const columns = try a.alloc(iceberg.schema.Column, t.columns.len);
    for (columns, t.columns) |*c, col| c.* = .{ .id = @intCast(col.field_id), .name = col.name, .required = col.not_null, .type = icebergType(col.type) };
    return columns;
}

/// The value of the property `scratchdb.sql-types`: the columns' SQL
/// types as a JSON array of strings.
pub fn sqlTypes(a: std.mem.Allocator, t: *const Table) error{OutOfMemory}![]const u8 {
    var list: std.json.Array = .init(a);
    for (t.columns) |col| try list.append(.{ .string = try std.fmt.allocPrint(a, "{f}", .{col.type}) });
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .array = list }, .{});
}

/// A hash of what a checkpoint writes of `t`'s definition into its
/// Iceberg table (schema and SQL types): a checkpoint writes a table
/// whose shape changed even when its rows did not (design D8 of
/// alter-table).
pub fn shapeOf(t: *const Table) u64 {
    var h = std.hash.Wyhash.init(0);
    for (t.columns) |col| {
        h.update(std.mem.asBytes(&col.field_id));
        h.update(col.name);
        h.update(&.{ 0, @intFromBool(col.not_null) });
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print("{f}", .{col.type}) catch {};
        h.update(w.buffered());
        h.update(&.{0});
    }
    return h.final();
}

/// Writes `vectors` into one new Puffin file of the table (design D6 of
/// deletion-vectors) and returns them as a commit adds them.
fn writeVectors(io: std.Io, a: std.mem.Allocator, ice: *iceberg.Table, vectors: []const iceberg.dv.Vector, d: *Diagnostic) Error![]const iceberg.table.NewDv {
    const pf = try iceberg.dv.puffin(a, vectors);
    const path = try ice.newDeletePath(a);
    const out = try a.create(fs.Output);
    try out.create(io, path, false, d);
    defer out.abort();
    out.writer().writeAll(pf.bytes) catch return out.writeFailed(d);
    try out.commit(d);
    const list = try a.alloc(iceberg.table.NewDv, vectors.len);
    for (list, vectors, pf.placed) |*l, v, p| l.* = .{ .referenced = v.referenced, .path = path, .file_size = @intCast(pf.bytes.len), .offset = p.offset, .size = p.size, .cardinality = p.cardinality };
    return list;
}

/// A part of the rows a checkpoint appends (design D5 of
/// streaming-loads): a load file whose rows are added as a whole, or rows
/// `from .. to` of the version to write into a new file.
const AppendPiece = union(enum) {
    link: *exec.stored.File,
    write: struct { from: u64, to: u64 },
};

/// The pieces of `v`'s rows from row `from` on, in row order.
fn piecesOf(a: std.mem.Allocator, v: *const Version, from: u64) error{OutOfMemory}![]const AppendPiece {
    var out: std.ArrayList(AppendPiece) = .empty;
    // The first row of a written piece not yet emitted.
    var pending: ?u64 = null;
    var at: u64 = 0;
    var i: usize = 0;
    while (i < v.segments.len) {
        const seg = v.segments[i];
        const start = at;
        if (start + seg.len <= from or seg.len == 0) {
            at += seg.len;
            i += 1;
            continue;
        }
        if (start >= from) if (seg.stored) |place| if (place.file.load != null and place.row == 0 and place.deleted == null) {
            // The run of the file's segments, in order from its first row.
            var rows: u64 = seg.len;
            var j = i + 1;
            while (j < v.segments.len) : (j += 1) {
                const next = v.segments[j].stored orelse break;
                if (next.file != place.file or next.row != rows or next.deleted != null) break;
                rows += v.segments[j].len;
            }
            if (rows == place.file.rows) {
                if (pending) |p| try out.append(a, .{ .write = .{ .from = p, .to = start } });
                pending = null;
                try out.append(a, .{ .link = place.file });
                at = start + rows;
                i = j;
                continue;
            }
        };
        if (pending == null) pending = @max(start, from);
        at += seg.len;
        i += 1;
    }
    if (pending) |p| if (v.rows > p) try out.append(a, .{ .write = .{ .from = p, .to = v.rows } });
    return out.items;
}

/// A load file added to the Iceberg table as it is: hard-linked to a new
/// data path, its statistics from its summaries. Where the file system
/// refuses the link, its rows are written as a new file.
fn linkDataFile(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, ice: *iceberg.Table, t: *const Table, version: *const Version, f: *const exec.stored.File, writing: exec.writes.Writing, d: *Diagnostic) Error!iceberg.table.NewFile {
    const path = try ice.newDataPath(a);
    const cwd = std.Io.Dir.cwd();
    cwd.hardLink(f.path, cwd, path, io, .{}) catch {
        const first = firstRowOf(version, f) orelse return d.fail(.internal, "a load file of \"{s}\" is not in its table", .{t.name});
        return writeDataFile(gpa, io, a, ice, t, version, first, first + f.rows, writing, d);
    };
    const l = f.load.?;
    const stats = try a.alloc(iceberg.manifest.ColumnStats, t.columns.len);
    for (stats, t.columns, l.summaries) |*s, col, sum| {
        s.* = .{ .id = @intCast(col.field_id), .size = sum.size, .values = sum.values, .nulls = sum.nulls, .bounds = try iceberg.schema.bounds(a, icebergType(col.type), sum) };
    }
    return .{ .path = path, .record_count = @intCast(f.rows), .size = @intCast(f.footer.size), .columns = stats };
}

/// The row of `v` where the rows of `f` start.
fn firstRowOf(v: *const Version, f: *const exec.stored.File) ?u64 {
    var at: u64 = 0;
    for (v.segments) |seg| {
        if (seg.stored) |p| if (p.file == f and p.row == 0) return at;
        at += seg.len;
    }
    return null;
}

/// `files` sorted by sequence number, which is the order of their rows.
fn inRowOrder(a: std.mem.Allocator, files: []const iceberg.table.DataFile) error{OutOfMemory}![]iceberg.table.DataFile {
    const sorted = try a.dupe(iceberg.table.DataFile, files);
    std.sort.insertion(iceberg.table.DataFile, sorted, {}, struct {
        fn lt(_: void, x: iceberg.table.DataFile, y: iceberg.table.DataFile) bool {
            return x.sequence_number < y.sequence_number;
        }
    }.lt);
    return sorted;
}

fn changedByOthers(d: *Diagnostic, name: []const u8, version: u32) Error {
    return d.failHint(.io, "table \"{s}\" was changed by another tool: its Iceberg version {d} was not written by scratchdb", .{ name, version }, "other tools may read scratchdb's tables but not write them; remove that version's metadata file and later ones", .{});
}

/// One Parquet file of `t`'s rows `from .. to` of `version`, its row
/// groups encoded on up to `writing.threads` threads (design D4 of
/// parallel-writes).
fn writeDataFile(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, ice: *iceberg.Table, t: *const Table, version: *const Version, from: u64, to: u64, writing: exec.writes.Writing, d: *Diagnostic) Error!iceberg.table.NewFile {
    const path = try ice.newDataPath(a);
    const out = try a.create(fs.Output);
    try out.create(io, path, false, d);
    defer out.abort();
    var ctx: FileCtx = .{ .table = t, .specs = try columnSpecs(a, t), .out = out };
    ctx.w = parquet.Writer.init(gpa, out.writer(), ctx.specs, "scratchdb", table_file_options) catch |err| return writeFailed(out, err, d);
    defer ctx.w.?.deinit();
    var ahead: FileAhead = .init(gpa, io, &ctx, writing);
    defer ahead.deinit();
    // Rows of stored segments (a rewrite writes from the first changed
    // data file on) are read from their files.
    var cursor = exec.stored.Cursor.init(gpa, d);
    defer cursor.deinit();
    var at: u64 = 0;
    for (version.segments) |seg| {
        defer at += seg.len;
        const lo = @max(at, from);
        const hi = @min(at + seg.len, to);
        if (lo >= hi) continue;
        // A held segment's vectors stay as they are; the cursor's are
        // replaced by the next segment's.
        try ahead.add(try cursor.columns(seg), @intCast(lo - at), @intCast(hi - lo), seg.stored == null, d);
    }
    try ahead.finish(d);
    const w = &ctx.w.?;
    w.finish() catch |err| return writeFailed(out, err, d);
    try out.commit(d);
    const stats = try a.alloc(iceberg.manifest.ColumnStats, t.columns.len);
    for (stats, t.columns, 0..) |*s, col, i| {
        const sum = w.summary(i);
        s.* = .{ .id = @intCast(col.field_id), .size = sum.size, .values = sum.values, .nulls = sum.nulls, .bounds = try iceberg.schema.bounds(a, icebergType(col.type), sum) };
    }
    return .{ .path = path, .record_count = @intCast(to - from), .size = @intCast(w.pos), .columns = stats };
}

/// A table file being written: data files of checkpoints and load files.
pub const FileCtx = struct {
    table: *const Table,
    specs: []const parquet.writer.ColumnSpec,
    out: *fs.Output,
    w: ?parquet.Writer = null,
};

pub const FileAhead = exec.writes.Ahead(FileCtx, FileBlock);

/// A row group of a table file (design D4 of parallel-writes).
pub const FileBlock = struct {
    pub const block_rows = parquet.writer.row_group_rows;
    enc: parquet.writer.Encoder,
    group: parquet.writer.Group,
    /// Values of one batch (strings of `INTERVAL`, encoded nested values).
    scratch: std.heap.ArenaAllocator,

    pub fn init(ctx: *FileCtx, gpa: std.mem.Allocator) Error!FileBlock {
        var enc = try parquet.writer.Encoder.init(gpa, ctx.specs, table_file_options);
        errdefer enc.deinit();
        return .{ .enc = enc, .group = try .init(gpa, ctx.specs.len), .scratch = .init(gpa) };
    }

    pub fn deinit(b: *FileBlock, gpa: std.mem.Allocator) void {
        b.enc.deinit();
        b.group.deinit(gpa);
        b.scratch.deinit();
    }

    pub fn encode(b: *FileBlock, ctx: *const FileCtx, columns: []const Vector, from: u32, n: u32, d: *Diagnostic) Error!void {
        const t = ctx.table;
        _ = b.scratch.reset(.retain_capacity);
        const sa = b.scratch.allocator();
        for (columns, t.columns, 0..) |*vec, col, ci| {
            // A constant nested value is encoded from a vector of one row.
            var one: Vector = undefined;
            const flat = vec.constant and isNested(col.type);
            if (flat) {
                one = try Vector.init(sa, col.type, 1);
                try one.set(sa, 0, vec.get(0));
            }
            for (from..from + n) |r| {
                const src, const at: u32 = if (flat) .{ &one, 0 } else .{ vec, @intCast(r) };
                appendValue(&b.enc, sa, ci, col.type, src, at, d) catch |err| return switch (err) {
                    error.Sql, error.OutOfMemory => |e| e,
                    error.WriteFailed, error.AddedType, error.ConstantVector => d.fail(.internal, "a column of \"{s}\" cannot be written", .{t.name}),
                };
            }
        }
        b.enc.endRows(n);
    }

    pub fn seal(b: *FileBlock, ctx: *const FileCtx, d: *Diagnostic) Error!void {
        _ = b.scratch.reset(.retain_capacity);
        b.enc.take(&b.group) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => d.fail(.internal, "a row group of \"{s}\" could not be encoded", .{ctx.table.name}),
        };
    }

    pub fn emit(b: *FileBlock, ctx: *FileCtx, d: *Diagnostic) Error!void {
        ctx.w.?.addGroup(&b.group) catch |err| return writeFailed(ctx.out, err, d);
    }
};

fn isNested(t: SqlType) bool {
    return switch (t) {
        .list, .@"struct", .map, .array => true,
        else => false,
    };
}

/// The Parquet columns of `t`'s data files: Iceberg types, field ids
/// `1 ..`.
pub fn columnSpecs(a: std.mem.Allocator, t: *const Table) error{OutOfMemory}![]parquet.writer.ColumnSpec {
    const specs = try a.alloc(parquet.writer.ColumnSpec, t.columns.len);
    for (specs, t.columns) |*s, col| s.* = .{ .name = col.name, .type = icebergType(col.type).writeType(), .field_id = @intCast(col.field_id) };
    return specs;
}

/// The types `t`'s columns are read as from its data files.
pub fn readTypes(a: std.mem.Allocator, t: *const Table) error{OutOfMemory}![]SqlType {
    const out = try a.alloc(SqlType, t.columns.len);
    for (out, t.columns) |*o, col| o.* = readType(icebergType(col.type));
    return out;
}

pub fn appendValue(w: *parquet.writer.Encoder, scratch: std.mem.Allocator, ci: usize, t: SqlType, vec: *const Vector, row: u32, d: *Diagnostic) (parquet.writer.Error || encoding.Encoder.Error || error{Sql})!void {
    const v = vec.get(row);
    if (v == .null) return w.appendNull(ci);
    switch (t) {
        .interval => try w.appendBytes(ci, try types.value.toText(scratch, v, .interval, .utc)),
        .list, .@"struct", .map, .array => {
            var aw: std.Io.Writer.Allocating = .init(scratch);
            var e: encoding.Encoder = .{ .w = &aw.writer };
            try e.chunk(scratch, vec[0..1], row, 1);
            try w.appendBytes(ci, aw.written());
        },
        else => try exec.copy.appendParquet(w, ci, t, v, d),
    }
}

pub fn writeFailed(out: *fs.Output, err: parquet.writer.Error, d: *Diagnostic) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => out.writeFailed(d),
    };
}

/// A table's rows as of its stored version: stored segments over its
/// data files (owned: one reference each), in row order.
pub const Opened = struct { version: *Version, files: []const *exec.stored.File };

/// Opens version `stored.version` of the Iceberg table at
/// `stored.location` for `t` (empty, with its key indexes; design D2 of
/// tables-from-files): reads each data file's footer, makes stored
/// segments of `batch_size` rows over it; no key column is read (design
/// D1 of keys-from-files). `name` names the table in messages.
pub fn open(gpa: std.mem.Allocator, io: std.Io, root: []const u8, stored: Stored, t: *Table, name: []const u8, d: *Diagnostic) Error!Opened {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try std.fs.path.join(a, &.{ root, stored.location });
    var ice = try iceberg.Table.openVersion(gpa, io, dir, stored.version, d);
    defer ice.deinit();
    if (ice.schema.columns.len != t.columns.len) return damaged(d, name, "its Iceberg schema does not match its columns");
    var rows: u64 = 0;
    for (ice.files) |f| rows += @intCast(f.liveRows());
    if (rows != stored.rows) return damaged(d, name, "its Iceberg table does not hold the rows the catalog file names");
    const read_types = try a.alloc(SqlType, t.columns.len);
    for (read_types, t.columns) |*rt, col| {
        // By field id (design D2 of alter-table).
        const ic = for (ice.schema.columns) |c| {
            if (c.id == col.field_id) break c;
        } else return damaged(d, name, "its Iceberg schema does not match its columns");
        if (!ic.type.eql(icebergType(col.type))) return damaged(d, name, "its Iceberg schema does not match its columns");
        rt.* = readType(ic.type);
    }
    const declared = try t.columnTypes(a);
    // In the order the files were added, which is the order of the rows.
    const sorted = try inRowOrder(a, ice.files);
    var files: std.ArrayList(*exec.stored.File) = .empty;
    defer {
        for (files.items) |f| f.release(gpa);
        files.deinit(gpa);
    }
    var segments: std.ArrayList(*exec.table.Segment) = .empty;
    defer {
        for (segments.items) |seg| seg.release(gpa);
        segments.deinit(gpa);
    }
    for (sorted) |df| {
        try files.ensureUnusedCapacity(gpa, 1);
        const f = try exec.stored.File.open(gpa, io, df.path, name, declared, read_types, try t.fieldIds(a), d);
        files.appendAssumeCapacity(f);
        if (f.rows != @as(u64, @intCast(df.record_count))) return damaged(d, name, try std.fmt.allocPrint(d.arena, "its data file \"{s}\" does not hold the rows its manifest names", .{df.path}));
        // The file's deleted rows (design D7 of deletion-vectors).
        const deleted: ?[]const u64 = if (df.dv) |v| try readVector(a, io, v, f.rows, name, d) else null;
        var row: u64 = 0;
        while (row < f.rows) {
            const len: u32 = @intCast(@min(f.rows - row, exec.vector.batch_size));
            defer row += len;
            try segments.ensureUnusedCapacity(gpa, 1);
            if (deleted) |bits| {
                const mask = try sliceBits(a, bits, row, len);
                const dead = iceberg.dv.cardinality(mask);
                if (dead == len) continue;
                if (dead > 0) {
                    segments.appendAssumeCapacity(try exec.table.Segment.createMasked(gpa, f, row, len, mask));
                    continue;
                }
            }
            segments.appendAssumeCapacity(try exec.table.Segment.createStored(gpa, f, row, len));
        }
    }
    const v = try Version.create(gpa, segments.items);
    segments.clearRetainingCapacity();
    errdefer v.release(gpa);
    // Every row is stored, so the key indexes stay empty: keys of stored
    // rows are checked from the files (design D1 of keys-from-files).
    const owned = try files.toOwnedSlice(gpa);
    return .{ .version = v, .files = owned };
}

fn damaged(d: *Diagnostic, name: []const u8, why: []const u8) Error {
    return exec.stored.damaged(d, name, why);
}

/// The deleted rows of a data file of `rows` rows: its deletion vector's
/// blob, read from its Puffin file.
fn readVector(a: std.mem.Allocator, io: std.Io, v: iceberg.table.Dv, rows: u64, name: []const u8, d: *Diagnostic) Error![]const u64 {
    var f = try fs.File.open(io, v.path, d);
    defer f.close();
    if (v.offset < 0 or v.size < 0 or @as(u64, @intCast(v.offset)) + @as(u64, @intCast(v.size)) > f.size) return damaged(d, name, try std.fmt.allocPrint(d.arena, "its deletion vector in \"{s}\" lies beyond the file", .{v.path}));
    const bytes = try a.alloc(u8, @intCast(v.size));
    try f.readAtOrFail(bytes, @intCast(v.offset), d);
    const bits = iceberg.dv.readBlob(a, bytes, rows) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Corrupt => damaged(d, name, try std.fmt.allocPrint(d.arena, "its deletion vector in \"{s}\" is damaged", .{v.path})),
    };
    if (iceberg.dv.cardinality(bits) != @as(u64, @intCast(v.cardinality))) return damaged(d, name, try std.fmt.allocPrint(d.arena, "its deletion vector in \"{s}\" does not hold the rows its manifest names", .{v.path}));
    return bits;
}

/// Bits `from .. from + n` of `bits` as a bitset of their own.
fn sliceBits(a: std.mem.Allocator, bits: []const u64, from: u64, n: u32) error{OutOfMemory}![]u64 {
    const out = try iceberg.dv.empty(a, n);
    for (0..n) |k| if (iceberg.dv.isSet(bits, from + k)) iceberg.dv.set(out, k);
    return out;
}

/// Settles the versions of the Iceberg table at `location` above
/// `version` (design D8 of checkpoints): versions written by checkpoints
/// that never finished (their snapshot is marked with a commit after
/// `after`) are removed; any other one fails, naming the table.
pub fn settle(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, version: u32, after: u64, name: []const u8, d: *Diagnostic) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try std.fs.path.join(a, &.{ root, location });
    const newest = try iceberg.table.newestVersion(io, a, dir, d);
    if (newest <= version) return;
    var v = version + 1;
    while (v <= newest) : (v += 1) {
        const mark = try iceberg.table.summaryField(io, a, dir, v, commit_field, d);
        const commit = if (mark) |text| std.fmt.parseInt(u64, text, 10) catch 0 else 0;
        if (commit <= after) return changedByOthers(d, name, v);
    }
    v = newest;
    while (v > version) : (v -= 1) {
        const path = try iceberg.table.versionPath(a, dir, v);
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| return fail(d, path, err);
    }
    try iceberg.table.writeHint(io, a, dir, version, d);
}

/// How many versions of a table a checkpoint keeps (design D1 of
/// table-file-cleanup): the new one and its parent.
pub const kept_versions = 2;

/// Deletes the files of the Iceberg table at `location` that its version
/// `version` and the one before do not reference (design D3 of
/// table-file-cleanup): older metadata files, manifest lists, manifests
/// and data files of failed or interrupted commits. Never fails: when a
/// kept version cannot be read, nothing is deleted; a file that cannot be
/// deleted stays. The data files named in `in_use` (open transactions
/// still read them, design D5 of tables-from-files) stay too.
pub fn sweep(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, version: u32, in_use: []const []const u8) void {
    sweepFiles(gpa, io, root, location, version, in_use) catch {};
}

fn sweepFiles(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, version: u32, in_use: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(a, &.{ root, location });
    var keep: std.StringHashMapUnmanaged(void) = .empty;
    try keep.put(a, "version-hint.text", {});
    for (in_use) |name| try keep.put(a, name, {});
    var v = version;
    while (v > 0 and version - v < kept_versions) : (v -= 1) {
        var ice = iceberg.Table.openVersion(gpa, io, dir, v, &d) catch |err| {
            // A missing older version is fine; anything else keeps all.
            if (v < version) {
                cwd.access(io, try iceberg.table.versionPath(a, dir, v), .{}) catch continue;
            }
            return err;
        };
        defer ice.deinit();
        try keep.put(a, try a.dupe(u8, std.fs.path.basename(ice.metadata_path)), {});
        if (ice.manifestList()) |list| try keep.put(a, try a.dupe(u8, std.fs.path.basename(list)), {});
        for (ice.manifests) |m| try keep.put(a, try a.dupe(u8, std.fs.path.basename(m.path)), {});
        for (ice.files) |f| {
            try keep.put(a, try a.dupe(u8, std.fs.path.basename(f.path)), {});
            if (f.dv) |vec| try keep.put(a, try a.dupe(u8, std.fs.path.basename(vec.path)), {});
        }
    }
    for ([_][]const u8{ "metadata", "data" }) |sub| {
        const path = try std.fs.path.join(a, &.{ dir, sub });
        var sd = cwd.openDir(io, path, .{ .iterate = true }) catch continue;
        defer sd.close(io);
        var doomed: std.ArrayList([]const u8) = .empty;
        var it = sd.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory or keep.contains(entry.name)) continue;
            try doomed.append(a, try a.dupe(u8, entry.name));
        }
        for (doomed.items) |name| sd.deleteFile(io, name) catch {};
    }
}

fn fail(d: *Diagnostic, path: []const u8, err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => d.fail(.io, "cannot write \"{s}\": {s}", .{ path, @errorName(err) }),
    };
}
