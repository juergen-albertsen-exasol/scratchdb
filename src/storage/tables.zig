//! Tables as Iceberg tables (design D4, D5, D7, D8, D9 of checkpoints):
//! writing the rows a table gained since the last checkpoint as one
//! Parquet data file and an `append` snapshot, opening a table's data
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
        // Tables have no NULL columns and no added types (step 23).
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
};

/// Releases `files` and frees the list.
pub fn releaseFiles(gpa: std.mem.Allocator, files: []const *exec.stored.File) void {
    for (files) |f| f.release(gpa);
    gpa.free(files);
}

/// Stores every segment of `v` whose rows lie within one of `files` (in
/// row order; design D2 of tables-from-files): a held segment drops its
/// vectors, a stored one points to the file that now holds its rows. A
/// segment across two files stays as it is.
pub fn storeSegments(gpa: std.mem.Allocator, v: *const Version, files: []const *exec.stored.File) void {
    var k: usize = 0;
    var file_start: u64 = 0;
    var at: u64 = 0;
    for (v.segments) |seg| {
        defer at += seg.len;
        if (seg.len == 0) continue;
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

/// What `write` wrote: the new metadata version, how many of the stored
/// data files (in row order) it kept, and the new data files' paths in
/// row order (allocated with the `gpa` given; free with `free`).
pub const Written = struct {
    version: u32,
    kept: usize,
    paths: []const []const u8 = &.{},

    pub fn free(w: Written, gpa: std.mem.Allocator) void {
        for (w.paths) |p| gpa.free(p);
        gpa.free(w.paths);
    }
};

/// Writes `t`'s rows of `version` into its Iceberg table at `location`
/// (created when `prev` is null) with a snapshot marked with `commit`;
/// returns the new metadata version and the data files. `unchanged` is how many of the
/// stored rows `version` still has first: all of them, and the rows after
/// `prev.rows` are appended, load files as they are (design D5 of
/// streaming-loads) and the rows between them as new files; fewer, and
/// the data files from the first one holding a changed row on are
/// replaced by one file of the rows from its start on (design D10 of
/// delete-and-update). `name` names the table in messages.
pub fn write(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, prev: ?Stored, unchanged: u64, t: *const Table, version: *const Version, commit: u64, name: []const u8, d: *Diagnostic) Error!Written {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try std.fs.path.join(a, &.{ root, location });
    var ice = if (prev) |p| try iceberg.Table.openVersion(gpa, io, dir, p.version, d) else blk: {
        // A directory of this id was left by a checkpoint that never
        // finished: nothing refers to it.
        std.Io.Dir.cwd().deleteTree(io, dir) catch |err| return fail(d, dir, err);
        const columns = try a.alloc(iceberg.schema.Column, t.columns.len);
        var sql_types: std.json.Array = .init(a);
        for (columns, t.columns, 0..) |*c, col, i| {
            c.* = .{ .id = @intCast(i + 1), .name = col.name, .required = col.not_null, .type = icebergType(col.type) };
            try sql_types.append(.{ .string = try std.fmt.allocPrint(a, "{f}", .{col.type}) });
        }
        const properties = [_]iceberg.table.Property{
            .{ .key = types_property, .value = try std.json.Stringify.valueAlloc(a, std.json.Value{ .array = sql_types }, .{}) },
            .{ .key = id_property, .value = try std.fmt.allocPrint(a, "{d}", .{t.id}) },
        };
        break :blk try iceberg.Table.createWith(gpa, io, dir, columns, &properties, d);
    };
    defer ice.deinit();
    var from: u64 = if (prev) |p| p.rows else 0;
    var kept: usize = if (prev) |p| p.files.len else 0;
    var remove: std.ArrayList([]const u8) = .empty;
    if (prev != null and unchanged < from) {
        // Keep the files that end within the unchanged rows, in the order
        // of their rows; replace the others.
        const files = try inRowOrder(a, ice.files);
        var start: u64 = 0;
        kept = 0;
        for (files) |f| {
            const end = start + @as(u64, @intCast(f.record_count));
            if (end <= unchanged and remove.items.len == 0) {
                start = end;
                kept += 1;
                continue;
            }
            try remove.append(a, f.location);
        }
        from = start;
    } else if (version.rows <= from) {
        return .{ .version = ice.version, .kept = kept };
    } else if (prev != null) {
        // Rows appended: with the new file, would the small files at the
        // end be `merged_files`? Then they and the new rows become one.
        const files = try inRowOrder(a, ice.files);
        var tail: usize = 0;
        var tail_rows: u64 = 0;
        while (tail < files.len) : (tail += 1) {
            const rows: u64 = @intCast(files[files.len - 1 - tail].record_count);
            if (rows >= small_file_rows) break;
            tail_rows += rows;
        }
        if (tail + 1 >= merged_files) {
            for (files[files.len - tail ..]) |f| try remove.append(a, f.location);
            kept = files.len - tail;
            from -= tail_rows;
        }
    }
    var add: std.ArrayList(iceberg.table.NewFile) = .empty;
    // Until committed, the new files are no snapshot's.
    var committed = false;
    defer if (!committed) for (add.items) |f| std.Io.Dir.cwd().deleteFile(io, f.path) catch {};
    if (version.rows > from) {
        if (remove.items.len > 0) {
            try add.ensureUnusedCapacity(a, 1);
            add.appendAssumeCapacity(try writeDataFile(gpa, io, a, &ice, t, version, from, version.rows, d));
        } else for (try piecesOf(a, version, from)) |piece| {
            try add.ensureUnusedCapacity(a, 1);
            switch (piece) {
                .link => |f| add.appendAssumeCapacity(try linkDataFile(gpa, io, a, &ice, t, version, f, d)),
                .write => |r| add.appendAssumeCapacity(try writeDataFile(gpa, io, a, &ice, t, version, r.from, r.to, d)),
            }
        }
    }
    const summary = [_]iceberg.table.Property{.{ .key = commit_field, .value = try std.fmt.allocPrint(a, "{d}", .{commit}) }};
    const operation: iceberg.table.Operation = if (remove.items.len == 0) .append else if (add.items.len > 0) .overwrite else .delete;
    ice.commit(.{ .operation = operation, .add = add.items, .remove = remove.items, .summary = &summary, .retry = false, .keep_snapshots = kept_versions }, d) catch |err| {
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
    return .{ .version = ice.version, .kept = kept, .paths = paths };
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
        if (start >= from) if (seg.stored) |place| if (place.file.load != null and place.row == 0) {
            // The run of the file's segments, in order from its first row.
            var rows: u64 = seg.len;
            var j = i + 1;
            while (j < v.segments.len) : (j += 1) {
                const next = v.segments[j].stored orelse break;
                if (next.file != place.file or next.row != rows) break;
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
fn linkDataFile(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, ice: *iceberg.Table, t: *const Table, version: *const Version, f: *const exec.stored.File, d: *Diagnostic) Error!iceberg.table.NewFile {
    const path = try ice.newDataPath(a);
    const cwd = std.Io.Dir.cwd();
    cwd.hardLink(f.path, cwd, path, io, .{}) catch {
        const first = firstRowOf(version, f) orelse return d.fail(.internal, "a load file of \"{s}\" is not in its table", .{t.name});
        return writeDataFile(gpa, io, a, ice, t, version, first, first + f.rows, d);
    };
    const l = f.load.?;
    const stats = try a.alloc(iceberg.manifest.ColumnStats, t.columns.len);
    for (stats, t.columns, l.summaries, 0..) |*s, col, sum, i| {
        s.* = .{ .id = @intCast(i + 1), .size = sum.size, .values = sum.values, .nulls = sum.nulls, .bounds = try iceberg.schema.bounds(a, icebergType(col.type), sum) };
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

/// One Parquet file of `t`'s rows `from .. to` of `version`.
fn writeDataFile(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, ice: *iceberg.Table, t: *const Table, version: *const Version, from: u64, to: u64, d: *Diagnostic) Error!iceberg.table.NewFile {
    const path = try ice.newDataPath(a);
    const out = try a.create(fs.Output);
    try out.create(io, path, false, d);
    defer out.abort();
    var w = parquet.Writer.init(gpa, out.writer(), try columnSpecs(a, t), "scratchdb", table_file_options) catch |err| return writeFailed(out, err, d);
    defer w.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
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
        var row: u32 = @intCast(lo - at);
        const end: u32 = @intCast(hi - at);
        const seg_columns = try cursor.columns(seg);
        while (row < end) {
            _ = scratch.reset(.retain_capacity);
            const n = @min(end - row, w.rowsLeft());
            for (seg_columns, t.columns, 0..) |*vec, col, ci| {
                for (row..row + n) |r| {
                    appendValue(&w, scratch.allocator(), ci, col.type, vec, @intCast(r), d) catch |err| return switch (err) {
                        error.Sql, error.OutOfMemory => |e| e,
                        error.WriteFailed => writeFailed(out, error.WriteFailed, d),
                        error.AddedType, error.ConstantVector => d.fail(.internal, "a column of \"{s}\" cannot be written", .{t.name}),
                    };
                }
            }
            w.endRows(n) catch |err| return writeFailed(out, err, d);
            row += n;
        }
    }
    w.finish() catch |err| return writeFailed(out, err, d);
    try out.commit(d);
    const stats = try a.alloc(iceberg.manifest.ColumnStats, t.columns.len);
    for (stats, t.columns, 0..) |*s, col, i| {
        const sum = w.summary(i);
        s.* = .{ .id = @intCast(i + 1), .size = sum.size, .values = sum.values, .nulls = sum.nulls, .bounds = try iceberg.schema.bounds(a, icebergType(col.type), sum) };
    }
    return .{ .path = path, .record_count = @intCast(to - from), .size = @intCast(w.pos), .columns = stats };
}

/// The Parquet columns of `t`'s data files: Iceberg types, field ids
/// `1 ..`.
pub fn columnSpecs(a: std.mem.Allocator, t: *const Table) error{OutOfMemory}![]parquet.writer.ColumnSpec {
    const specs = try a.alloc(parquet.writer.ColumnSpec, t.columns.len);
    for (specs, t.columns, 0..) |*s, col, i| s.* = .{ .name = col.name, .type = icebergType(col.type).writeType(), .field_id = @intCast(i + 1) };
    return specs;
}

/// The types `t`'s columns are read as from its data files.
pub fn readTypes(a: std.mem.Allocator, t: *const Table) error{OutOfMemory}![]SqlType {
    const out = try a.alloc(SqlType, t.columns.len);
    for (out, t.columns) |*o, col| o.* = readType(icebergType(col.type));
    return out;
}

pub fn appendValue(w: *parquet.Writer, scratch: std.mem.Allocator, ci: usize, t: SqlType, vec: *const Vector, row: u32, d: *Diagnostic) (parquet.writer.Error || encoding.Encoder.Error || error{Sql})!void {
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
/// segments of `batch_size` rows over it, and builds the key indexes from
/// the key columns. `name` names the table in messages.
pub fn open(gpa: std.mem.Allocator, io: std.Io, root: []const u8, stored: Stored, t: *Table, name: []const u8, d: *Diagnostic) Error!Opened {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = try std.fs.path.join(a, &.{ root, stored.location });
    var ice = try iceberg.Table.openVersion(gpa, io, dir, stored.version, d);
    defer ice.deinit();
    if (ice.schema.columns.len != t.columns.len) return damaged(d, name, "its Iceberg schema does not match its columns");
    var rows: u64 = 0;
    for (ice.files) |f| rows += @intCast(f.record_count);
    if (rows != stored.rows) return damaged(d, name, "its Iceberg table does not hold the rows the catalog file names");
    const read_types = try a.alloc(SqlType, t.columns.len);
    for (read_types, ice.schema.columns, t.columns) |*rt, ic, col| {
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
        const f = try exec.stored.File.open(gpa, io, df.path, name, declared, read_types, d);
        files.appendAssumeCapacity(f);
        if (f.rows != @as(u64, @intCast(df.record_count))) return damaged(d, name, try std.fmt.allocPrint(d.arena, "its data file \"{s}\" does not hold the rows its manifest names", .{df.path}));
        var row: u64 = 0;
        while (row < f.rows) {
            const len: u32 = @intCast(@min(f.rows - row, exec.vector.batch_size));
            try segments.ensureUnusedCapacity(gpa, 1);
            segments.appendAssumeCapacity(try exec.table.Segment.createStored(gpa, f, row, len));
            row += len;
        }
    }
    const v = try Version.create(gpa, segments.items);
    segments.clearRetainingCapacity();
    errdefer v.release(gpa);
    if (t.keys.len > 0) {
        const indexes = try a.alloc(exec.hash.GroupTable, t.keys.len);
        if (try exec.table.buildKeys(gpa, t, v, indexes, d) != null) return damaged(d, name, "its rows break a constraint of the table");
        for (t.keys, indexes) |*k, *index| {
            std.mem.swap(exec.hash.GroupTable, &k.index, index);
            index.deinit();
        }
    }
    const owned = try files.toOwnedSlice(gpa);
    return .{ .version = v, .files = owned };
}

fn damaged(d: *Diagnostic, name: []const u8, why: []const u8) Error {
    return exec.stored.damaged(d, name, why);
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
        for (ice.files) |f| try keep.put(a, try a.dupe(u8, std.fs.path.basename(f.path)), {});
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
