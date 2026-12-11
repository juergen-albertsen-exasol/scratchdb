//! The Parquet scan: a pipeline source that pushes the rows of a set of
//! files in batches (design D8 of zig-parquet-one-file; D3 to D8 of
//! zig-parquet-file-sets). Files are read in order, one open at a time. Per
//! file and per row group it first asks `prune` whether the statistics rule
//! out every row; otherwise it reads the byte ranges of the column chunks
//! the query uses, opens a column reader over each, and pushes batches of up
//! to `batch_size` rows; batches never span row groups. When the sink
//! returns `stop`, the scan ends before reading anything more. Columns the query
//! does not use, and columns a file does not have, are constant NULL
//! vectors; `filename` is a constant vector of the file's path.
//!
//! Memory: vectors live in an arena reset for every batch. String views
//! point into chunk buffers or a reader's decompressed pages; a reader frees
//! the pages it finished only after the batch referencing them has been
//! pushed, and chunk buffers are freed after the row group's last batch.
const std = @import("std");
const types = @import("../types.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const prune = @import("prune.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

pub const Sink = vector.Sink;
const Flow = vector.Flow;

/// Where the scan gets chunk bytes: files on disk, or (tests) files held
/// in memory.
pub const Reader = union(enum) {
    io: std.Io,
    memory: []const []const u8,
};

pub fn push(
    gpa: std.mem.Allocator,
    reader: Reader,
    source: bound.Parquet,
    column_types: []const types.SqlType,
    filter: ?*const bound.Expr,
    tz: types.timezone.Context,
    brotli: ?*parquet.brotli.Dictionary,
    d: *Diagnostic,
    sink: Sink,
) Error!void {
    const list = try morsels(gpa, source, column_types, filter, tz);
    defer gpa.free(list);
    var file: ?fs.File = null;
    defer if (file) |*h| h.close();
    var open_index: u32 = 0;
    for (list) |m| {
        if (file != null and open_index != m.file) {
            file.?.close();
            file = null;
        }
        open_index = m.file;
        // A stop ends the scan before the next row group or file.
        if (try pushMorsel(gpa, reader, source, column_types, brotli, d, sink, m, &file) == .stop) return;
    }
}

/// A row group the scan reads: the unit a thread of a parallel scan takes
/// (design D3 of parallel-scans).
pub const Morsel = struct { file: u32, group: u32 };

/// The row groups of `source` that pruning keeps, in file and row-group
/// order (design D5 of zig-parquet-file-sets); owned by the caller.
pub fn morsels(gpa: std.mem.Allocator, source: bound.Parquet, column_types: []const types.SqlType, filter: ?*const bound.Expr, tz: types.timezone.Context) Error![]Morsel {
    var prune_state = std.heap.ArenaAllocator.init(gpa);
    defer prune_state.deinit();
    const stats = try gpa.alloc(?prune.ColumnStats, column_types.len);
    defer gpa.free(stats);
    var out: std.ArrayList(Morsel) = .empty;
    errdefer out.deinit(gpa);
    for (source.files, 0..) |f, fi| {
        if (filter) |flt| {
            _ = prune_state.reset(.retain_capacity);
            var rows: u64 = 0;
            for (f.file.row_groups) |rg| rows += @intCast(rg.num_rows);
            fileStats(f, stats, rows);
            if (prune.canSkip(prune_state.allocator(), flt, .{ .columns = stats, .rows = rows, .tz = tz })) continue;
        }
        for (f.file.row_groups, 0..) |rg, g| {
            const rows: u64 = @intCast(rg.num_rows);
            if (filter) |flt| {
                _ = prune_state.reset(.retain_capacity);
                try rowGroupStats(prune_state.allocator(), f, g, source, column_types, stats);
                if (prune.canSkip(prune_state.allocator(), flt, .{ .columns = stats, .rows = rows, .tz = tz })) continue;
            }
            if (rows == 0) continue;
            try out.append(gpa, .{ .file = @intCast(fi), .group = @intCast(g) });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Pushes the rows of one row group in batches. `file` is the open file
/// of `m.file`, or null: then it is opened, and left open for the caller
/// to close.
pub fn pushMorsel(
    gpa: std.mem.Allocator,
    reader: Reader,
    source: bound.Parquet,
    column_types: []const types.SqlType,
    brotli: ?*parquet.brotli.Dictionary,
    d: *Diagnostic,
    sink: Sink,
    m: Morsel,
    file: *?fs.File,
) Error!Flow {
    const fi: usize = m.file;
    const g: usize = m.group;
    const f = source.files[fi];
    const rows: u64 = @intCast(f.file.row_groups[g].num_rows);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const readers = try gpa.alloc(?parquet.ColumnReader, column_types.len);
    defer gpa.free(readers);
    const chunks = try gpa.alloc(?[]u8, column_types.len);
    defer gpa.free(chunks);
    // Struct columns: a reader and a chunk per leaf (design D6 of structs).
    const structs = try gpa.alloc(?StructLeaves, column_types.len);
    defer gpa.free(structs);
    if (reader == .io and file.* == null) {
        file.* = try fs.File.open(reader.io, f.path, d);
        if (file.*.?.size != f.file.size) return d.fail(.io, "could not read \"{s}\": the file changed while the query ran", .{f.path});
    }
    @memset(readers, null);
    @memset(chunks, null);
    @memset(structs, null);
    defer for (readers, chunks, structs) |*r, c, *st| {
        if (r.*) |*cr| cr.deinit();
        if (c) |buf| gpa.free(buf);
        if (st.*) |*sl| sl.deinit(gpa);
    };
    for (source.read, readers, chunks, structs, f.columns, 0..) |wanted, *r, *chunk, *st, fill, c| {
        if (!wanted) continue;
        const file_column = switch (fill) {
            .file => |i| i,
            .constant => continue,
        };
        const supported = f.file.columns[file_column].kind.supported;
        if (supported.fields != null) {
            st.* = try StructLeaves.open(gpa, f, file.*, reader, fi, g, f.file.columns[file_column].name, supported, brotli, d);
            continue;
        }
        const range = f.file.chunkRange(g, file_column);
        const bytes: []const u8 = switch (reader) {
            .io => blk: {
                const buf = try gpa.alloc(u8, range.len);
                chunk.* = buf;
                try file.*.?.readAtOrFail(buf, range.offset, d);
                break :blk buf;
            },
            .memory => |mem| mem[fi][@intCast(range.offset)..][0..range.len],
        };
        r.* = try parquet.ColumnReader.init(f.file, file_column, g, bytes, column_types[c], gpa, d);
        r.*.?.brotli = brotli;
    }
    var left = rows;
    while (left > 0) {
        _ = arena_state.reset(.retain_capacity);
        const a = arena_state.allocator();
        const n: u32 = @intCast(@min(left, vector.batch_size));
        const columns = try a.alloc(Vector, column_types.len);
        for (columns, column_types, readers, structs, f.columns) |*col, t, *r, *st, fill| {
            if (st.*) |*sl| {
                if (t == .map) {
                    col.* = try mapVector(a, t, sl.readers, n, d, f.path);
                } else {
                    var k: usize = 0;
                    col.* = try Vector.init(a, t, n);
                    _ = try structVector(a, col, sl.shape, sl.readers, &k, n);
                }
            } else if (r.*) |*cr| {
                if (t == .list) {
                    col.* = try listVector(a, t, try cr.readLists(a, n), 0);
                } else {
                    col.* = try Vector.init(a, t, n);
                    try cr.read(n, output(col), 0);
                }
            } else {
                // Constants, and file columns the query does not use.
                const v: types.Value = switch (fill) {
                    .constant => |v| v,
                    .file => .null,
                };
                col.* = try Vector.initConstant(a, t, v, n);
            }
        }
        const batch: Batch = .{ .len = n, .columns = columns };
        if (try sink.send(&batch) == .stop) return .stop;
        for (readers) |*r| if (r.*) |*cr| cr.releaseRetired();
        for (structs) |*st| if (st.*) |*sl| for (sl.readers) |*cr| cr.releaseRetired();
        left -= n;
    }
    return .more;
}

/// What is known of a whole file: its constant columns (`filename`,
/// partition values, columns it lacks).
fn fileStats(f: bound.ParquetFile, stats: []?prune.ColumnStats, rows: u64) void {
    for (stats, f.columns) |*st, fill| {
        st.* = switch (fill) {
            .file => null,
            .constant => |v| if (v == .null)
                .{ .null_count = rows }
            else
                .{ .min = v, .max = v, .null_count = 0 },
        };
    }
}

/// The statistics of row group `g`, converted to the source columns' types.
pub fn rowGroupStats(a: std.mem.Allocator, f: bound.ParquetFile, g: usize, source: bound.Parquet, column_types: []const types.SqlType, stats: []?prune.ColumnStats) Error!void {
    const rg = f.file.row_groups[g];
    fileStats(f, stats, @intCast(rg.num_rows));
    for (stats, f.columns, column_types, source.read) |*st, fill, t, wanted| {
        // Columns of the filter are among those read.
        if (!wanted) continue;
        const file_column = switch (fill) {
            .file => |i| i,
            .constant => continue,
        };
        const s = switch (f.file.columns[file_column].kind) {
            .supported => |x| x,
            .unsupported => continue,
        };
        // Statistics of a list column describe its elements (and count
        // NULL elements as NULLs): never used.
        if (s.list != null or s.fields != null) continue;
        const b = parquet.metadata.bounds(rg.columns[s.leaf].statistics, s);
        st.* = .{
            // File types widen to table types; no zone is involved.
            .min = if (b.min) |v| types.value.convert(a, v, s.type, t, .{}) catch null else null,
            .max = if (b.max) |v| types.value.convert(a, v, s.type, t, .{}) catch null else null,
            .null_count = b.null_count,
        };
    }
}

/// Vectors over the levels and values a list reader produced, without
/// copying: level `k` of `lists` as a vector of type `t`, whose child is
/// level `k + 1` or the leaf values.
fn listVector(a: std.mem.Allocator, t: types.SqlType, lists: parquet.Lists, k: usize) Error!Vector {
    const level = lists.levels[k];
    const element = t.list.*;
    const child_vector: Vector = if (k + 1 < lists.levels.len)
        try listVector(a, element, lists, k + 1)
    else
        .{ .type = element, .len = lists.leaf_len, .constant = false, .validity = lists.leaf.validity, .data = switch (lists.leaf.data) {
            inline else => |x, tag| @unionInit(vector.Data, @tagName(tag), x),
        } };
    const child = try a.create(vector.Child);
    child.* = .{ .vector = child_vector, .used = child_vector.len };
    return .{ .type = t, .len = level.len, .constant = false, .validity = level.validity, .data = .{ .list = .{ .offsets = level.offsets, .sizes = level.sizes, .child = child } } };
}

/// A map column's `n` rows from its key and value readers (design D6 of
/// maps): the key leaf's list level gives the rows, both leaves' values
/// the entry struct's fields, without copying.
fn mapVector(a: std.mem.Allocator, t: types.SqlType, readers: []parquet.ColumnReader, n: u32, d: *Diagnostic, path: []const u8) Error!Vector {
    const m = t.map;
    const keys = try readers[0].readLists(a, n);
    const values = try readers[1].readLists(a, n);
    if (keys.leaf_len != values.leaf_len) return d.fail(.io, "\"{s}\" is corrupt: a map's keys and values differ in number", .{path});
    const fields = try a.alloc(Vector, 2);
    fields[0] = leafVector(m.key, keys);
    fields[1] = leafVector(m.value, values);
    const words = (keys.leaf_len + 63) / 64;
    const validity = try a.alloc(u64, words);
    @memset(validity, std.math.maxInt(u64));
    const child = try a.create(vector.Child);
    child.* = .{ .vector = .{ .type = m.entry, .len = keys.leaf_len, .constant = false, .validity = validity, .data = .{ .@"struct" = fields } }, .used = keys.leaf_len };
    const level = keys.levels[0];
    return .{ .type = t, .len = level.len, .constant = false, .validity = level.validity, .data = .{ .list = .{ .offsets = level.offsets, .sizes = level.sizes, .child = child } } };
}

fn leafVector(t: types.SqlType, lists: parquet.Lists) Vector {
    return .{ .type = t, .len = lists.leaf_len, .constant = false, .validity = lists.leaf.validity, .data = switch (lists.leaf.data) {
        inline else => |x, tag| @unionInit(vector.Data, @tagName(tag), x),
    } };
}

/// The leaves of a struct column in a row group: a reader and its chunk
/// per leaf, in schema order.
const StructLeaves = struct {
    shape: parquet.metadata.Column.Supported,
    readers: []parquet.ColumnReader,
    chunks: []?[]u8,

    fn open(gpa: std.mem.Allocator, f: bound.ParquetFile, file: ?fs.File, reader: Reader, fi: usize, g: usize, name: []const u8, shape: parquet.metadata.Column.Supported, brotli: ?*parquet.brotli.Dictionary, d: *Diagnostic) Error!StructLeaves {
        var leaves: std.ArrayList(parquet.metadata.Column.Supported) = .empty;
        defer leaves.deinit(gpa);
        try collectLeaves(gpa, shape, &leaves);
        var sl: StructLeaves = .{ .shape = shape, .readers = try gpa.alloc(parquet.ColumnReader, leaves.items.len), .chunks = try gpa.alloc(?[]u8, leaves.items.len) };
        @memset(sl.chunks, null);
        var opened: usize = 0;
        errdefer {
            for (sl.readers[0..opened]) |*cr| cr.deinit();
            for (sl.chunks) |c| if (c) |buf| gpa.free(buf);
            gpa.free(sl.readers);
            gpa.free(sl.chunks);
        }
        for (leaves.items, sl.readers, sl.chunks) |leaf, *cr, *chunk| {
            const range = f.file.leafRange(g, leaf.leaf);
            const bytes: []const u8 = switch (reader) {
                .io => blk: {
                    const buf = try gpa.alloc(u8, range.len);
                    chunk.* = buf;
                    try file.?.readAtOrFail(buf, range.offset, d);
                    break :blk buf;
                },
                .memory => |m| m[fi][@intCast(range.offset)..][0..range.len],
            };
            cr.* = try parquet.ColumnReader.initLeaf(f.file, name, leaf, g, bytes, leaf.type, gpa, d);
            cr.brotli = brotli;
            opened += 1;
        }
        return sl;
    }

    fn deinit(sl: *StructLeaves, gpa: std.mem.Allocator) void {
        for (sl.readers) |*cr| cr.deinit();
        for (sl.chunks) |c| if (c) |buf| gpa.free(buf);
        gpa.free(sl.readers);
        gpa.free(sl.chunks);
    }
};

fn collectLeaves(gpa: std.mem.Allocator, s: parquet.metadata.Column.Supported, out: *std.ArrayList(parquet.metadata.Column.Supported)) error{OutOfMemory}!void {
    const fields = s.fields orelse return out.append(gpa, s);
    for (fields) |f| try collectLeaves(gpa, f, out);
}

/// Reads `n` rows of the struct `s` into `v` (a struct vector of `n`
/// rows), its leaves from `readers[k.*..]`; returns the definition levels
/// of its first leaf, from which `v`'s validity comes: a struct is
/// present where that level reaches its own (design D6 of structs).
fn structVector(a: std.mem.Allocator, v: *Vector, s: parquet.metadata.Column.Supported, readers: []parquet.ColumnReader, k: *usize, n: u32) Error![]const u8 {
    var first: ?[]const u8 = null;
    for (v.data.@"struct", s.fields.?) |*field, fs_| {
        const lv = if (fs_.fields != null) try structVector(a, field, fs_, readers, k, n) else blk: {
            const levels = try a.alloc(u8, n);
            try readers[k.*].readLevels(n, output(field), 0, levels);
            k.* += 1;
            break :blk levels;
        };
        if (first == null) first = lv;
    }
    const levels = first.?;
    for (levels, 0..) |l, row| v.setValid(@intCast(row), l >= s.struct_def);
    return levels;
}

pub fn output(v: *Vector) parquet.Output {
    return .{
        .validity = v.validity,
        .data = switch (v.data) {
            .boolean => |x| .{ .boolean = x },
            .i8 => |x| .{ .i8 = x },
            .i16 => |x| .{ .i16 = x },
            .i32 => |x| .{ .i32 = x },
            .i64 => |x| .{ .i64 = x },
            .i128 => |x| .{ .i128 = x },
            .f32 => |x| .{ .f32 = x },
            .f64 => |x| .{ .f64 = x },
            .string => |x| .{ .string = x },
            .interval => |x| .{ .interval = x },
            // Columns of the NULL type are unsupported and never read;
            // lists are read by `readLists`.
            .none, .list, .@"struct" => .{ .boolean = &.{} },
        },
    };
}

// Tests

const testing = std.testing;

const CountingSink = struct {
    rows: usize = 0,
    batches: usize = 0,
    sum: i64 = 0,
    nulls: usize = 0,

    stop_after: ?usize = null,

    fn pushBatch(ctx: *anyopaque, batch: *const Batch) Error!Flow {
        const s: *CountingSink = @ptrCast(@alignCast(ctx));
        if (batch.len > vector.batch_size) return error.Sql;
        s.batches += 1;
        s.rows += batch.len;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            s.sum += batch.columns[0].get(i).int;
            if (batch.columns[1].get(i) == .null) s.nulls += 1;
        }
        if (s.stop_after) |n| if (s.batches >= n) return .stop;
        return .more;
    }
};

/// One embedded file as a scan source over all its columns.
fn memorySource(a: std.mem.Allocator, path: []const u8, bytes: []const u8, read: []const bool, d: *Diagnostic) !bound.Parquet {
    const file = try a.create(parquet.File);
    file.* = try parquet.File.openWhole(a, path, bytes, d);
    const columns = try a.alloc(bound.Fill, file.columns.len);
    for (columns, 0..) |*c, i| c.* = .{ .file = @intCast(i) };
    const files = try a.alloc(bound.ParquetFile, 1);
    files[0] = .{ .path = path, .file = file, .columns = columns };
    return .{ .files = files, .read = read, .filename = null };
}

test "scan pushes every row in batches per row group, without leaks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const bytes = @embedFile("fixtures/many_rows.parquet");
    const source = try memorySource(a, "many_rows.parquet", bytes, &.{ true, true }, &d);
    var sink: CountingSink = .{};
    const column_types = [_]types.SqlType{ .bigint, .varchar };
    try push(testing.allocator, .{ .memory = &.{bytes} }, source, &column_types, null, .{}, null, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch });
    try testing.expectEqual(5000, sink.rows);
    try testing.expectEqual(4999 * 5000 / 2, sink.sum);
    try testing.expectEqual(715, sink.nulls); // multiples of 7 in 0..4999
    // 3,000 + 2,000 rows: batches never span the row groups.
    const per_group = (3000 + vector.batch_size - 1) / vector.batch_size + (2000 + vector.batch_size - 1) / vector.batch_size;
    try testing.expectEqual(per_group, sink.batches);
}

test "columns not read are NULL" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const bytes = @embedFile("fixtures/many_rows.parquet");
    const source = try memorySource(a, "many_rows.parquet", bytes, &.{ true, false }, &d);
    var sink: CountingSink = .{};
    const column_types = [_]types.SqlType{ .bigint, .varchar };
    try push(testing.allocator, .{ .memory = &.{bytes} }, source, &column_types, null, .{}, null, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch });
    try testing.expectEqual(5000, sink.nulls);
}

test "a pruned row group is never read" {
    // pruning.parquet: n 0..1999 in two row groups; the second one's
    // chunks are garbage.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const bytes = @embedFile("fixtures/pruning.parquet");
    const read = [_]bool{ true, true, false, false, false, false, false, false, false, false, false, false, false, false };
    const source = try memorySource(a, "pruning.parquet", bytes, &read, &d);
    const column_types = [_]types.SqlType{ .bigint, .varchar, .double, types.sql_type.decimal(38, 10), .boolean, .integer, .smallint, .bigint, types.sql_type.decimal(20, 0), .real, .date, .timestamp, .time, .bytea };
    const n: bound.Expr = .{ .type = .bigint, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = 0 } };
    const k: bound.Expr = .{ .type = .bigint, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .{ .int = 3 } } };
    const lt: bound.Expr = .{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .compare = .{ .op = .lt, .left = &n, .right = &k } } };
    var sink: CountingSink = .{};
    try push(testing.allocator, .{ .memory = &.{bytes} }, source, &column_types, &lt, .{}, null, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch });
    // The filter itself runs later; the scan pushes the first row group.
    try testing.expectEqual(1000, sink.rows);
    // Without a filter, the garbage is read and fails.
    sink = .{};
    try testing.expectError(error.Sql, push(testing.allocator, .{ .memory = &.{bytes} }, source, &column_types, null, .{}, null, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch }));
    try testing.expectEqual(types.Category.io, d.category);
}

test "a stop from the sink ends the scan before the next row group" {
    // pruning.parquet: the second row group's chunks are garbage, so
    // reading it would fail.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const bytes = @embedFile("fixtures/pruning.parquet");
    const read = [_]bool{ true, true, false, false, false, false, false, false, false, false, false, false, false, false };
    const source = try memorySource(a, "pruning.parquet", bytes, &read, &d);
    const column_types = [_]types.SqlType{ .bigint, .varchar, .double, types.sql_type.decimal(38, 10), .boolean, .integer, .smallint, .bigint, types.sql_type.decimal(20, 0), .real, .date, .timestamp, .time, .bytea };
    var sink: CountingSink = .{ .stop_after = 1 };
    try push(testing.allocator, .{ .memory = &.{bytes} }, source, &column_types, null, .{}, null, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch });
    try testing.expectEqual(1, sink.batches);
    try testing.expectEqual(@min(1000, vector.batch_size), sink.rows);
    // Over two files, a stop in the first one never reads the second.
    const two = try a.alloc(bound.ParquetFile, 2);
    two[0] = source.files[0];
    two[1] = source.files[0];
    var stops: CountingSink = .{ .stop_after = 1 };
    try push(testing.allocator, .{ .memory = &.{ bytes, bytes } }, .{ .files = two, .read = &read, .filename = null }, &column_types, null, .{}, null, &d, .{ .ctx = &stops, .push = CountingSink.pushBatch });
    try testing.expectEqual(1, stops.batches);
}
