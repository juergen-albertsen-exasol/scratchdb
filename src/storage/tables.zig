//! Tables as Iceberg tables (design D4, D5, D7, D8, D9 of checkpoints):
//! writing the rows a table gained since the last checkpoint as one
//! Parquet data file and an `append` snapshot, loading a table's rows
//! back by Parquet field id, and settling table versions newer than the
//! catalog file's (removing those of unfinished checkpoints, refusing
//! those of other tools).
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
const bound = @import("../plan/bound.zig");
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
};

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

/// Writes `t`'s rows of `version` into its Iceberg table at `location`
/// (created when `prev` is null) with a snapshot marked with `commit`;
/// returns the new metadata version. `unchanged` is how many of the
/// stored rows `version` still has first: all of them, and the rows after
/// `prev.rows` are appended; fewer, and the data files from the first one
/// holding a changed row on are replaced by one file of the rows from its
/// start on (design D10 of delete-and-update). `name` names the table in
/// messages.
pub fn write(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, prev: ?Stored, unchanged: u64, t: *const Table, version: *const Version, commit: u64, name: []const u8, d: *Diagnostic) Error!u32 {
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
    var remove: std.ArrayList([]const u8) = .empty;
    if (prev != null and unchanged < from) {
        // Keep the files that end within the unchanged rows, in the order
        // of their rows; replace the others.
        const files = try a.dupe(iceberg.table.DataFile, ice.files);
        std.sort.insertion(iceberg.table.DataFile, files, {}, struct {
            fn lt(_: void, x: iceberg.table.DataFile, y: iceberg.table.DataFile) bool {
                return x.sequence_number < y.sequence_number;
            }
        }.lt);
        var start: u64 = 0;
        for (files) |f| {
            const end = start + @as(u64, @intCast(f.record_count));
            if (end <= unchanged and remove.items.len == 0) {
                start = end;
                continue;
            }
            try remove.append(a, f.location);
        }
        from = start;
    } else if (version.rows <= from) return ice.version;
    const file: ?iceberg.table.NewFile = if (version.rows > from) try writeDataFile(gpa, io, a, &ice, t, version, from, d) else null;
    const summary = [_]iceberg.table.Property{.{ .key = commit_field, .value = try std.fmt.allocPrint(a, "{d}", .{commit}) }};
    const operation: iceberg.table.Operation = if (remove.items.len == 0) .append else if (file != null) .overwrite else .delete;
    const add: []const iceberg.table.NewFile = if (file) |*f| f[0..1] else &.{};
    ice.commit(.{ .operation = operation, .add = add, .remove = remove.items, .summary = &summary, .retry = false, .keep_snapshots = kept_versions }, d) catch |err| {
        // The data file is no snapshot's.
        if (file) |f| std.Io.Dir.cwd().deleteFile(io, f.path) catch {};
        if (err == error.Sql and d.category == .conflict) return changedByOthers(d, name, ice.version + 1);
        return err;
    };
    return ice.version;
}

fn changedByOthers(d: *Diagnostic, name: []const u8, version: u32) Error {
    return d.failHint(.io, "table \"{s}\" was changed by another tool: its Iceberg version {d} was not written by scratchdb", .{ name, version }, "other tools may read scratchdb's tables but not write them; remove that version's metadata file and later ones", .{});
}

/// One Parquet file of `t`'s rows of `version` from row `from` on.
fn writeDataFile(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, ice: *iceberg.Table, t: *const Table, version: *const Version, from: u64, d: *Diagnostic) Error!iceberg.table.NewFile {
    const path = try ice.newDataPath(a);
    const out = try a.create(fs.Output);
    try out.create(io, path, false, d);
    defer out.abort();
    const specs = try a.alloc(parquet.writer.ColumnSpec, t.columns.len);
    for (specs, t.columns, 0..) |*s, col, i| s.* = .{ .name = col.name, .type = icebergType(col.type).writeType(), .field_id = @intCast(i + 1) };
    var w = parquet.Writer.init(gpa, out.writer(), specs, "scratchdb") catch |err| return writeFailed(out, err, d);
    defer w.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var skip = from;
    for (version.segments) |seg| {
        if (skip >= seg.len) {
            skip -= seg.len;
            continue;
        }
        var row: u32 = @intCast(skip);
        skip = 0;
        while (row < seg.len) {
            _ = scratch.reset(.retain_capacity);
            const n = @min(seg.len - row, w.rowsLeft());
            for (seg.columns, t.columns, 0..) |*vec, col, ci| {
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
    return .{ .path = path, .record_count = @intCast(version.rows - from), .size = @intCast(w.pos), .columns = stats };
}

fn appendValue(w: *parquet.Writer, scratch: std.mem.Allocator, ci: usize, t: SqlType, vec: *const Vector, row: u32, d: *Diagnostic) (parquet.writer.Error || encoding.Encoder.Error || error{Sql})!void {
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

fn writeFailed(out: *fs.Output, err: parquet.writer.Error, d: *Diagnostic) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => out.writeFailed(d),
    };
}

/// Loads the rows of version `stored.version` of the Iceberg table at
/// `stored.location` into `t` (empty, with its key indexes) and returns
/// them as a version. `name` names the table in messages.
pub fn load(gpa: std.mem.Allocator, io: std.Io, root: []const u8, stored: Stored, t: *Table, name: []const u8, d: *Diagnostic) Error!*Version {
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
    const empty = try Version.create(gpa, &.{});
    defer empty.release(gpa);
    var ins = try exec.insert.Insert.begin(gpa, t, empty, null);
    defer ins.deinit();
    errdefer ins.undoKeys();
    // In the order the files were added, which is the order of the rows.
    const files = try a.dupe(iceberg.table.DataFile, ice.files);
    std.sort.insertion(iceberg.table.DataFile, files, {}, struct {
        fn lt(_: void, x: iceberg.table.DataFile, y: iceberg.table.DataFile) bool {
            return x.sequence_number < y.sequence_number;
        }
    }.lt);
    var sink: LoadSink = .{ .gpa = gpa, .ins = &ins, .declared = ins.column_types, .read = read_types, .d = d, .name = name };
    for (files) |f| {
        const file = try openFooter(a, io, f.path, d);
        const fills = try a.alloc(bound.Fill, t.columns.len);
        for (fills, 0..) |*fill, i| {
            const want: i32 = @intCast(i + 1);
            const at = for (file.columns, 0..) |c, k| {
                if (c.field_id == want and c.kind == .supported) break k;
            } else return damaged(d, name, try std.fmt.allocPrint(a, "its data file \"{s}\" has no column with field id {d}", .{ f.path, want }));
            fill.* = .{ .file = @intCast(at) };
        }
        const read = try a.alloc(bool, t.columns.len);
        @memset(read, true);
        const one = [_]bound.ParquetFile{.{ .path = f.path, .file = file, .columns = fills }};
        try exec.scan.push(gpa, .{ .io = io }, .{ .files = &one, .read = read, .filename = null }, read_types, null, .{}, null, d, .{ .ctx = &sink, .push = LoadSink.push });
    }
    return ins.finish();
}

fn damaged(d: *Diagnostic, name: []const u8, why: []const u8) Error {
    return d.failHint(.io, "table \"{s}\" in the data directory is damaged: {s}", .{ name, why }, "restore the data directory from a backup", .{});
}

/// A Parquet file's footer, read as the binder reads it.
fn openFooter(a: std.mem.Allocator, io: std.Io, path: []const u8, d: *Diagnostic) Error!*const parquet.File {
    var f = try fs.File.open(io, path, d);
    defer f.close();
    var tail = try a.alloc(u8, @intCast(@min(f.size, parquet.file.tail_size)));
    try f.readAtOrFail(tail, f.size - tail.len, d);
    const need = try parquet.File.footerSize(path, tail, f.size, d);
    if (need > tail.len) {
        tail = try a.alloc(u8, @intCast(need));
        try f.readAtOrFail(tail, f.size - tail.len, d);
    }
    const file = try a.create(parquet.File);
    file.* = try parquet.File.open(a, path, tail, f.size, null, d);
    return file;
}

/// Converts scanned batches to the declared types and inserts them.
const LoadSink = struct {
    gpa: std.mem.Allocator,
    ins: *exec.insert.Insert,
    declared: []const SqlType,
    read: []const SqlType,
    d: *Diagnostic,
    name: []const u8,

    fn push(ctx: *anyopaque, batch: *const Batch) Error!exec.vector.Flow {
        const s: *LoadSink = @ptrCast(@alignCast(ctx));
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const columns = try a.alloc(Vector, batch.columns.len);
        for (columns, batch.columns, s.declared, s.read) |*out, *in, want, have| {
            if (std.meta.eql(want, have)) {
                out.* = in.*;
                continue;
            }
            out.* = try Vector.init(a, want, batch.len);
            for (0..batch.len) |ri| {
                const r: u32 = @intCast(ri);
                const v = in.get(r);
                if (v == .null) {
                    try out.set(a, r, .null);
                    continue;
                }
                try out.set(a, r, s.convert(a, v, want) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Bad => damaged(s.d, s.name, "a value cannot be read back as its column's type"),
                });
            }
        }
        const converted: Batch = .{ .len = batch.len, .columns = columns };
        s.ins.add(&converted, s.d) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // A duplicate key or a NULL in a NOT NULL column.
            error.Sql => damaged(s.d, s.name, "its rows break a constraint of the table"),
        };
        return .more;
    }

    fn convert(s: *LoadSink, a: std.mem.Allocator, v: Value, want: SqlType) error{ Bad, OutOfMemory }!Value {
        _ = s;
        switch (want) {
            .tinyint => return .{ .int = std.math.cast(i8, v.int) orelse return error.Bad },
            .smallint => return .{ .int = std.math.cast(i16, v.int) orelse return error.Bad },
            .interval => return types.value.convert(a, v, .varchar, .interval, .{}) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Bad,
            },
            .list, .@"struct", .map, .array => {
                const bytes = v.varchar;
                var r: std.Io.Reader = .fixed(bytes);
                var dec: encoding.Decoder = .{ .r = &r, .remaining = bytes.len };
                const b = dec.chunk(a, &.{want}, 1) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Bad,
                };
                if (b.len != 1 or dec.remaining != 0) return error.Bad;
                return b.columns[0].get(0);
            },
            else => return error.Bad,
        }
    }
};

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
/// deleted stays.
pub fn sweep(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, version: u32) void {
    sweepFiles(gpa, io, root, location, version) catch {};
}

fn sweepFiles(gpa: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8, version: u32) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(a, &.{ root, location });
    var keep: std.StringHashMapUnmanaged(void) = .empty;
    try keep.put(a, "version-hint.text", {});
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
