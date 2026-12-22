//! Table rows stored in data files (design D1, D3, D4 of
//! tables-from-files): with a data directory, the rows a checkpoint wrote
//! are not held in memory; their segments point into the table's Parquet
//! data files instead. A `File` describes one such file (its footer, the
//! file column and read type of each table column); `push` reads runs of
//! stored rows for a query, one row group at a time, skipping row groups
//! the filter rules out; a `Cursor` loads a stored segment's rows for code
//! that copies or indexes them. Queries read column chunks through the
//! table byte cache (`cache.zig`, change table-byte-cache); cursors do
//! not (its design D3).
//!
//! Values are read as the type of the column's Iceberg type and converted
//! to the declared type: `TINYINT`/`SMALLINT` from `int`, `INTERVAL` from
//! its text, nested types from a one-row chunk of the log's encoding in
//! `binary` (design D5 of checkpoints).
const std = @import("std");
const types = @import("../types.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const scan = @import("scan.zig");
const prune = @import("prune.zig");
const encoding = @import("encoding.zig");
const eval = @import("eval.zig");
const table = @import("table.zig");
const cache_mod = @import("cache.zig");
const Cache = cache_mod.Cache;
const Vector = vector.Vector;
const Batch = vector.Batch;
const Sink = vector.Sink;
const Flow = vector.Flow;
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// Row groups opened by reads, for tests of pruning.
pub var test_groups_read: usize = 0;

/// Identities of data files, process-wide, so that a cache entry never
/// outlives its file's (design D4 of table-byte-cache).
var next_file_id: std.atomic.Value(u64) = .init(1);

/// Where a stored segment's rows are: its file, its first row there and
/// the rows of the file it covers from there; rows of that span a mask
/// marks are deleted (design D2 of deletion-vectors), and the segment's
/// length counts the others.
pub const Place = struct {
    file: *File,
    row: u64,
    span: u32,
    /// A bit per row of the span, set for a deleted row; in the segment's
    /// arena. Null: none deleted.
    deleted: ?[]const u64 = null,

    pub fn isDeleted(p: Place, i: u64) bool {
        const bits = p.deleted orelse return false;
        return bits[@intCast(i / 64)] >> @intCast(i % 64) & 1 == 1;
    }

    /// The number of deleted rows.
    pub fn deletedRows(p: Place) u32 {
        const bits = p.deleted orelse return 0;
        var n: u32 = 0;
        for (bits) |w| n += @popCount(w);
        return n;
    }
};

/// One data file of a table, reference counted by the segments stored in
/// it and by the data directory's list of the table's files.
pub const File = struct {
    /// Owns everything below but `io`.
    arena: std.heap.ArenaAllocator,
    refs: u32 = 1,
    /// Its key in the byte cache.
    id: u64,
    /// The cache that holds chunks of it, which drops them when the
    /// file is freed.
    cache: ?*Cache = null,
    io: std.Io,
    /// Absolute.
    path: []const u8,
    /// The table's name in messages (`schema.table`).
    name: []const u8,
    footer: *const parquet.File,
    /// Per table column: the file column holding it.
    fills: []const bound.Fill,
    /// Per table column: the type its values are read as, and the declared one.
    read_types: []const SqlType,
    declared: []const SqlType,
    /// The first row of each row group, and the file's rows at the end.
    starts: []const u64,
    rows: u64,
    /// Set for a load file (design D3 of streaming-loads).
    load: ?Load = null,

    /// What a load file keeps besides its footer: written by a large
    /// insert into the data directory's `loads/`.
    pub const Load = struct {
        /// Per column, as the writer summed it up (bounds in the file's
        /// arena): its Iceberg statistics when a checkpoint links it.
        summaries: []const parquet.writer.Summary,
        /// Whether the file is deleted when its last reference goes; the
        /// data directory clears it for files its log still names.
        delete: bool = true,
    };

    /// Makes `f` a load file with `summaries` (copied).
    pub fn setLoad(f: *File, summaries: []const parquet.writer.Summary) error{OutOfMemory}!void {
        const a = f.arena.allocator();
        const copy = try a.dupe(parquet.writer.Summary, summaries);
        for (copy) |*s| {
            s.bytes_min = try a.dupe(u8, s.bytes_min);
            s.bytes_max = try a.dupe(u8, s.bytes_max);
        }
        f.load = .{ .summaries = copy };
    }

    /// Reads the footer of the data file at `path` (absolute) and maps
    /// the table's columns to it by their field ids (design D2 of
    /// alter-table).
    pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, name: []const u8, declared: []const SqlType, read_types: []const SqlType, field_ids: []const u32, d: *Diagnostic) Error!*File {
        const f = try gpa.create(File);
        errdefer gpa.destroy(f);
        f.* = .{ .arena = .init(gpa), .id = next_file_id.fetchAdd(1, .monotonic), .io = io, .path = undefined, .name = undefined, .footer = undefined, .fills = undefined, .read_types = undefined, .declared = undefined, .starts = undefined, .rows = 0 };
        errdefer f.arena.deinit();
        const a = f.arena.allocator();
        f.path = try a.dupe(u8, path);
        f.name = try a.dupe(u8, name);
        f.declared = try a.dupe(SqlType, declared);
        f.read_types = try a.dupe(SqlType, read_types);
        f.footer = try readFooter(a, io, f.path, d);
        const fills = try a.alloc(bound.Fill, declared.len);
        for (fills, field_ids) |*fill, id| {
            const want: i32 = @intCast(id);
            const at = for (f.footer.columns, 0..) |c, k| {
                if (c.field_id == want and c.kind == .supported and c.kind.supported.list == null and c.kind.supported.fields == null) break k;
            } else return damaged(d, name, try std.fmt.allocPrint(d.arena, "its data file \"{s}\" has no column with field id {d}", .{ path, want }));
            fill.* = .{ .file = @intCast(at) };
        }
        f.fills = fills;
        const starts = try a.alloc(u64, f.footer.row_groups.len + 1);
        var rows: u64 = 0;
        for (f.footer.row_groups, 0..) |rg, g| {
            starts[g] = rows;
            rows += @intCast(rg.num_rows);
        }
        starts[starts.len - 1] = rows;
        f.starts = starts;
        f.rows = rows;
        return f;
    }

    /// A load file of `rows` rows without a file behind it, for tests of
    /// versions and log changes (never read; never deleted).
    pub fn forTests(gpa: std.mem.Allocator, rows: u64) error{OutOfMemory}!*File {
        const f = try gpa.create(File);
        f.* = .{ .arena = .init(gpa), .id = next_file_id.fetchAdd(1, .monotonic), .io = undefined, .path = "", .name = "test", .footer = undefined, .fills = &.{}, .read_types = &.{}, .declared = &.{}, .starts = &.{}, .rows = rows, .load = .{ .summaries = &.{}, .delete = false } };
        return f;
    }

    pub fn retain(f: *File) void {
        f.refs += 1;
    }

    pub fn release(f: *File, gpa: std.mem.Allocator) void {
        f.refs -= 1;
        if (f.refs > 0) return;
        if (@atomicLoad(?*Cache, &f.cache, .acquire)) |c| c.dropFile(f.id);
        // Nothing needs a load file any more (design D3 of
        // streaming-loads); a file that cannot be deleted is removed at
        // the next opening.
        if (f.load) |l| if (l.delete) std.Io.Dir.cwd().deleteFile(f.io, f.path) catch {};
        f.arena.deinit();
        gpa.destroy(f);
    }

    /// The memory the file's description holds (design D6).
    pub fn bytesHeld(f: *const File) usize {
        return f.arena.queryCapacity() + @sizeOf(File);
    }

    /// The row group holding row `row` (< `rows`).
    pub fn groupOf(f: *const File, row: u64) usize {
        // starts[lo] <= row < starts[hi] throughout; `hi` ends at `lo + 1`.
        var lo: usize = 0;
        var hi: usize = f.starts.len - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (f.starts[mid] <= row) lo = mid else hi = mid;
        }
        return lo;
    }

    fn parquetFile(f: *const File) bound.ParquetFile {
        return .{ .path = f.path, .file = f.footer, .columns = f.fills };
    }
};

fn readFooter(a: std.mem.Allocator, io: std.Io, path: []const u8, d: *Diagnostic) Error!*const parquet.File {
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

pub fn damaged(d: *Diagnostic, name: []const u8, why: []const u8) Error {
    return d.failHint(.io, "table \"{s}\" in the data directory is damaged: {s}", .{ name, why }, "restore the data directory from a backup", .{});
}

/// The column readers of one row group, positioned at row `at` of it.
const Group = struct {
    file: *File,
    g: usize,
    /// Rows of the group read so far.
    at: u64 = 0,
    readers: []?parquet.ColumnReader,
    /// Per column: a chunk the group owns (allocated with `chunk_gpa`),
    /// or the cache entry whose bytes it reads (pinned).
    chunks: []?[]u8,
    entries: []?*cache_mod.Entry,
    chunk_gpa: std.mem.Allocator,
    cache: ?*Cache,

    /// Reads the chunks of the columns `wanted` says (all when empty),
    /// through `cache` if given.
    fn open(gpa: std.mem.Allocator, file: *File, g: usize, wanted: []const bool, cache: ?*Cache, d: *Diagnostic) Error!Group {
        test_groups_read += 1;
        const n = file.declared.len;
        // Chunks offered to the cache come from its allocator, since it
        // frees them (`gpa` may be a per-run arena).
        const chunk_gpa = if (cache) |c| c.gpa orelse gpa else gpa;
        var grp: Group = .{ .file = file, .g = g, .readers = &.{}, .chunks = &.{}, .entries = &.{}, .chunk_gpa = chunk_gpa, .cache = cache };
        errdefer grp.deinit(gpa);
        grp.readers = try gpa.alloc(?parquet.ColumnReader, n);
        @memset(grp.readers, null);
        grp.chunks = try gpa.alloc(?[]u8, n);
        @memset(grp.chunks, null);
        grp.entries = try gpa.alloc(?*cache_mod.Entry, n);
        @memset(grp.entries, null);
        var handle: ?fs.File = null;
        defer if (handle) |*h| h.close();
        for (grp.readers, grp.chunks, grp.entries, file.fills, file.read_types, 0..) |*r, *chunk, *entry, fill, t, c| {
            if (wanted.len > 0 and !wanted[c]) continue;
            const column = fill.file;
            const key: cache_mod.Key = .{ .file = file.id, .group = @intCast(g), .column = @intCast(column) };
            var cached: ?[]const u8 = null;
            if (cache) |ca| if (ca.get(key)) |e| {
                entry.* = e;
                cached = e.bytes;
            };
            const bytes = cached orelse try grp.readChunk(&handle, column, key, chunk, entry, d);
            r.* = try parquet.ColumnReader.init(file.footer, column, g, bytes, t, gpa, d);
        }
        return grp;
    }

    /// Reads a column chunk from the file (opened on the first call),
    /// and offers it to the cache.
    fn readChunk(grp: *Group, handle: *?fs.File, column: usize, key: cache_mod.Key, chunk: *?[]u8, entry: *?*cache_mod.Entry, d: *Diagnostic) Error![]const u8 {
        const file = grp.file;
        if (handle.* == null) {
            handle.* = try fs.File.open(file.io, file.path, d);
            if (handle.*.?.size != file.footer.size) return d.fail(.io, "could not read \"{s}\": the file changed while the query ran", .{file.path});
        }
        const range = file.footer.chunkRange(grp.g, column);
        const buf = try grp.chunk_gpa.alloc(u8, range.len);
        chunk.* = buf;
        try handle.*.?.readAtOrFail(buf, range.offset, d);
        const ca = grp.cache orelse return buf;
        if (ca.put(key, buf, file.path)) |e| {
            chunk.* = null;
            entry.* = e;
            // Readers of several threads (parallel scans, queries of
            // several sessions) set it alike (design D2 of
            // concurrent-queries).
            @atomicStore(?*Cache, &file.cache, ca, .release);
        }
        return buf;
    }

    fn deinit(grp: *Group, gpa: std.mem.Allocator) void {
        for (grp.readers) |*r| if (r.*) |*cr| cr.deinit();
        for (grp.chunks) |c| if (c) |buf| grp.chunk_gpa.free(buf);
        for (grp.entries) |e| if (e) |entry| grp.cache.?.unpin(entry);
        gpa.free(grp.readers);
        gpa.free(grp.chunks);
        gpa.free(grp.entries);
    }

    fn left(grp: *const Group) u64 {
        return grp.file.starts[grp.g + 1] - grp.file.starts[grp.g] - grp.at;
    }

    /// The next `n` rows (at most what the group has left), in the
    /// declared types; valid until `release`.
    fn read(grp: *Group, a: std.mem.Allocator, n: u32, d: *Diagnostic) Error![]Vector {
        const f = grp.file;
        const raw = try a.alloc(Vector, f.declared.len);
        for (raw, grp.readers, f.read_types, f.declared) |*col, *r, t, want| {
            if (r.*) |*cr| {
                col.* = try Vector.init(a, t, n);
                try cr.read(n, scan.output(col), 0);
            } else col.* = try Vector.initConstant(a, want, .null, n);
        }
        grp.at += n;
        return convert(a, f, raw, n, d);
    }

    /// Drops `n` rows.
    fn skip(grp: *Group, scratch: *std.heap.ArenaAllocator, n: u64) Error!void {
        var k = n;
        while (k > 0) {
            _ = scratch.reset(.retain_capacity);
            const step: u32 = @intCast(@min(k, vector.batch_size));
            const a = scratch.allocator();
            for (grp.readers, grp.file.read_types) |*r, t| {
                if (r.*) |*cr| {
                    var col = try Vector.init(a, t, step);
                    try cr.read(step, scan.output(&col), 0);
                }
            }
            grp.release();
            grp.at += step;
            k -= step;
        }
    }

    /// Frees the pages the last read's strings pointed into.
    fn release(grp: *Group) void {
        for (grp.readers) |*r| if (r.*) |*cr| cr.releaseRetired();
    }
};

/// `columns`, read as `f.read_types`, in the declared types.
fn convert(a: std.mem.Allocator, f: *const File, columns: []Vector, n: u32, d: *Diagnostic) Error![]Vector {
    for (columns, f.declared, f.read_types) |*col, want, have| {
        if (std.meta.eql(want, have) or col.constant) continue;
        var out = try Vector.init(a, want, n);
        for (0..n) |ri| {
            const r: u32 = @intCast(ri);
            const v = col.get(r);
            if (v == .null) continue;
            try out.set(a, r, convertValue(a, v, want) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Bad => damaged(d, f.name, "a value cannot be read back as its column's type"),
            });
        }
        col.* = out;
    }
    return columns;
}

/// A value read as its Iceberg type's SQL type, as the declared type `want`.
pub fn convertValue(a: std.mem.Allocator, v: Value, want: SqlType) error{ Bad, OutOfMemory }!Value {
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

/// How a query reads a version (design D3).
pub const Reading = struct {
    /// Per table column: whether the query uses it; empty: all.
    read: []const bool = &.{},
    /// Rows that cannot pass it may be skipped (not with `positions`).
    filter: ?*const bound.Expr = null,
    /// Each row followed by its position in the version, a `BIGINT`.
    positions: bool = false,
    tz: types.timezone.Context = .{},
    /// The table byte cache, if chunks are to be cached.
    cache: ?*Cache = null,
    /// Per table column (empty: none): the range its values must fall
    /// into; a row group whose statistics lie outside a range is skipped
    /// (key checks, design D2 of keys-from-files). Not with `positions`.
    ranges: []const ?Range = &.{},
};

/// The smallest and largest of a column's values, in its declared type.
pub const Range = struct { min: Value, max: Value };

/// Pushes the rows of `v` in order: held segments as their batches,
/// runs of stored segments read from their file.
pub fn push(gpa: std.mem.Allocator, v: *const table.Version, how: Reading, d: *Diagnostic, sink: Sink) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var at: u64 = 0;
    var i: usize = 0;
    while (i < v.segments.len) {
        const seg = v.segments[i];
        const place = seg.stored orelse {
            i += 1;
            defer at += seg.len;
            if (!how.positions) {
                const batch = seg.batch();
                if (try sink.send(&batch) == .stop) return;
                continue;
            }
            _ = arena_state.reset(.retain_capacity);
            const batch = try withPositions(arena_state.allocator(), seg.columns, seg.len, at);
            if (try sink.send(&batch) == .stop) return;
            continue;
        };
        // The run of stored segments whose rows follow each other in the file.
        var span: u64 = place.span;
        var visible: u64 = seg.len;
        var masked = place.deleted != null;
        var j = i + 1;
        while (j < v.segments.len) : (j += 1) {
            const next = v.segments[j].stored orelse break;
            if (next.file != place.file or next.row != place.row + span) break;
            span += next.span;
            visible += v.segments[j].len;
            masked = masked or next.deleted != null;
        }
        // The run's deleted rows as one bitset (design D2 of
        // deletion-vectors).
        var deleted: ?[]u64 = null;
        defer if (deleted) |bits| gpa.free(bits);
        if (masked) {
            const bits = try gpa.alloc(u64, @intCast((span + 63) / 64));
            @memset(bits, 0);
            deleted = bits;
            var off: u64 = 0;
            for (v.segments[i..j]) |s| {
                const p = s.stored.?;
                if (p.deleted != null) for (0..p.span) |k| {
                    if (p.isDeleted(k)) bits[@intCast((off + k) / 64)] |= @as(u64, 1) << @intCast((off + k) % 64);
                };
                off += p.span;
            }
        }
        if (try pushRun(gpa, place.file, place.row, span, deleted, 0, how, if (how.positions) at else null, d, sink) == .stop) return;
        at += visible;
        i = j;
    }
}

/// A part of a version that one thread of a parallel scan reads (design D3
/// of parallel-scans): held segments, or rows of one row group of a
/// stored run.
pub const Morsel = union(enum) {
    /// Segments `first .. end` of the version, all held.
    held: struct { first: u32, end: u32 },
    /// Rows `first .. first + count` of `file`; `deleted` is the run's
    /// bitset of deleted rows, `bit` the bit of row `first` in it.
    stored: struct { file: *File, first: u64, count: u64, deleted: ?[]const u64, bit: u64 },
};

/// The morsels of a version, in row order, and the bitsets they share.
pub const Morsels = struct {
    list: []Morsel,
    bits: [][]u64,

    pub fn deinit(m: *Morsels, gpa: std.mem.Allocator) void {
        gpa.free(m.list);
        for (m.bits) |b| gpa.free(b);
        gpa.free(m.bits);
    }
};

/// Cuts `v` into morsels: runs of held segments of up to `morsel_rows`
/// rows, and each row group of a run of stored segments on its own.
pub fn morsels(gpa: std.mem.Allocator, v: *const table.Version, morsel_rows: u64) Error!Morsels {
    var list: std.ArrayList(Morsel) = .empty;
    errdefer list.deinit(gpa);
    var bits: std.ArrayList([]u64) = .empty;
    errdefer {
        for (bits.items) |b| gpa.free(b);
        bits.deinit(gpa);
    }
    var i: usize = 0;
    while (i < v.segments.len) {
        const seg = v.segments[i];
        const place = seg.stored orelse {
            var j = i;
            var rows: u64 = 0;
            while (j < v.segments.len and v.segments[j].stored == null and (j == i or rows + v.segments[j].len <= morsel_rows)) : (j += 1) rows += v.segments[j].len;
            try list.append(gpa, .{ .held = .{ .first = @intCast(i), .end = @intCast(j) } });
            i = j;
            continue;
        };
        // The run of stored segments whose rows follow each other in the file.
        var span: u64 = place.span;
        var masked = place.deleted != null;
        var j = i + 1;
        while (j < v.segments.len) : (j += 1) {
            const next = v.segments[j].stored orelse break;
            if (next.file != place.file or next.row != place.row + span) break;
            span += next.span;
            masked = masked or next.deleted != null;
        }
        var deleted: ?[]u64 = null;
        if (masked) {
            const b = try gpa.alloc(u64, @intCast((span + 63) / 64));
            errdefer gpa.free(b);
            @memset(b, 0);
            var off: u64 = 0;
            for (v.segments[i..j]) |sg| {
                const p = sg.stored.?;
                if (p.deleted != null) for (0..p.span) |k| {
                    if (p.isDeleted(k)) b[@intCast((off + k) / 64)] |= @as(u64, 1) << @intCast((off + k) % 64);
                };
                off += p.span;
            }
            try bits.append(gpa, b);
            deleted = b;
        }
        const f = place.file;
        if (place.row + span > f.rows) {
            // `pushRun` reports the damage.
            try list.append(gpa, .{ .stored = .{ .file = f, .first = place.row, .count = span, .deleted = deleted, .bit = 0 } });
        } else {
            var row = place.row;
            const end = place.row + span;
            var g = f.groupOf(row);
            while (row < end) : (g += 1) {
                const stop_at = @min(end, f.starts[g + 1]);
                if (stop_at <= row) continue;
                try list.append(gpa, .{ .stored = .{ .file = f, .first = row, .count = stop_at - row, .deleted = deleted, .bit = row - place.row } });
                row = stop_at;
            }
        }
        i = j;
    }
    const owned_bits = try bits.toOwnedSlice(gpa);
    errdefer {
        for (owned_bits) |b| gpa.free(b);
        gpa.free(owned_bits);
    }
    return .{ .list = try list.toOwnedSlice(gpa), .bits = owned_bits };
}

/// Pushes the rows of one morsel of `v` (no positions, design D3 of
/// parallel-scans).
pub fn pushMorsel(gpa: std.mem.Allocator, v: *const table.Version, m: Morsel, how: Reading, d: *Diagnostic, sink: Sink) Error!Flow {
    switch (m) {
        .held => |h| {
            for (v.segments[h.first..h.end]) |seg| {
                const batch = seg.batch();
                if (try sink.send(&batch) == .stop) return .stop;
            }
            return .more;
        },
        .stored => |r| return pushRun(gpa, r.file, r.first, r.count, r.deleted, r.bit, how, null, d, sink),
    }
}

fn withPositions(a: std.mem.Allocator, columns: []const Vector, len: u32, first: u64) Error!Batch {
    const out = try a.alloc(Vector, columns.len + 1);
    @memcpy(out[0..columns.len], columns);
    var positions = try Vector.init(a, .bigint, len);
    @memset(positions.validity, ~@as(u64, 0));
    for (positions.data.i64[0..len], 0..) |*p, k| p.* = @intCast(first + k);
    out[columns.len] = positions;
    return .{ .len = len, .columns = out };
}

/// Pushes rows `first .. first + count` of `f` but those `deleted` marks
/// (a bit per row of the run); `position` is the first row's position in
/// the version, when positions are wanted.
fn pushRun(gpa: std.mem.Allocator, f: *File, first: u64, count: u64, deleted: ?[]const u64, bit_base: u64, how: Reading, position: ?u64, d: *Diagnostic, sink: Sink) Error!Flow {
    if (count == 0) return .more;
    if (first + count > f.rows) return damaged(d, f.name, "its data file holds fewer rows than the table");
    var batch_state = std.heap.ArenaAllocator.init(gpa);
    defer batch_state.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const stats = try gpa.alloc(?prune.ColumnStats, f.declared.len);
    defer gpa.free(stats);
    const end = first + count;
    var row = first;
    // Rows pushed so far: the next one's position.
    var pushed: u64 = 0;
    var sel: [vector.batch_size]u16 = undefined;
    var g = f.groupOf(first);
    while (row < end) : (g += 1) {
        const g_start = f.starts[g];
        const g_end = f.starts[g + 1];
        if (g_end <= row) continue;
        const stop_at = @min(end, g_end);
        if (position == null and (how.filter != null or how.ranges.len > 0)) {
            _ = scratch.reset(.retain_capacity);
            if (try canSkip(scratch.allocator(), f, g, how, stats)) {
                row = stop_at;
                continue;
            }
        }
        var grp = try Group.open(gpa, f, g, how.read, how.cache, d);
        defer grp.deinit(gpa);
        if (row > g_start) try grp.skip(&scratch, row - g_start);
        while (row < stop_at) {
            _ = batch_state.reset(.retain_capacity);
            const a = batch_state.allocator();
            const n: u32 = @intCast(@min(stop_at - row, vector.batch_size));
            const columns = try grp.read(a, n, d);
            var live = n;
            if (deleted) |bits| {
                live = 0;
                for (0..n) |k| {
                    const at = bit_base + row - first + k;
                    if (bits[@intCast(at / 64)] >> @intCast(at % 64) & 1 == 0) {
                        sel[live] = @intCast(k);
                        live += 1;
                    }
                }
                if (live < n) {
                    const rows: vector.Rows = .{ .count = live, .sel = sel[0..live] };
                    for (columns) |*col| col.* = try eval.gather(a, col, rows);
                }
            }
            if (live > 0) {
                const batch: Batch = if (position) |p| try withPositions(a, columns, live, p + pushed) else .{ .len = live, .columns = columns };
                if (try sink.send(&batch) == .stop) return .stop;
            }
            pushed += live;
            grp.release();
            row += n;
        }
    }
    return .more;
}

/// Whether row group `g`'s statistics show that no row passes `how`'s
/// filter, or that a column's values lie outside its range. Only columns
/// read as their declared type, or as a wider integer, have usable
/// bounds.
fn canSkip(a: std.mem.Allocator, f: *const File, g: usize, how: Reading, stats: []?prune.ColumnStats) Error!bool {
    const read = if (how.read.len > 0) how.read[0..f.declared.len] else blk: {
        const all = try a.alloc(bool, f.declared.len);
        @memset(all, true);
        break :blk all;
    };
    try scan.rowGroupStats(a, f.parquetFile(), g, .{ .files = &.{}, .read = read, .filename = null }, f.read_types, stats);
    for (stats, f.declared, f.read_types) |*st, want, have| {
        if (std.meta.eql(want, have)) continue;
        if ((want == .tinyint or want == .smallint) and have == .integer) continue;
        st.* = null;
    }
    if (how.ranges.len > 0) for (how.ranges, stats, f.declared) |range, st, t| {
        const r = range orelse continue;
        if (outside(t, r, st)) return true;
    };
    const filter = how.filter orelse return false;
    const rows = f.starts[g + 1] - f.starts[g];
    return prune.canSkip(a, filter, .{ .columns = stats, .rows = rows, .tz = how.tz });
}

/// Whether statistics `st` of a column of type `t` show that none of its
/// values lies in `r`.
fn outside(t: SqlType, r: Range, st: ?prune.ColumnStats) bool {
    const s = st orelse return false;
    if (s.max) |max| if (max != .null and types.value.order(t, max, r.min) == .lt) return true;
    if (s.min) |min| if (min != .null and types.value.order(t, min, r.max) == .gt) return true;
    return false;
}

/// Loads the rows of stored segments (design D4): `columns` returns a
/// held segment's vectors, or a stored one's rows read into the cursor's
/// arena, valid until the next call. Reads continue where the last one
/// ended, so a version walked in order is read once.
pub const Cursor = struct {
    gpa: std.mem.Allocator,
    d: *Diagnostic,
    /// Per table column: whether to read it (empty: all); the others are
    /// constant NULL.
    wanted: []const bool = &.{},
    group: ?Group = null,
    /// The loaded rows, and the segment they are of.
    out: std.heap.ArenaAllocator,
    loaded: ?struct { seg: *const table.Segment, columns: []const Vector } = null,
    scratch: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, d: *Diagnostic) Cursor {
        return .{ .gpa = gpa, .d = d, .out = .init(gpa), .scratch = .init(gpa) };
    }

    pub fn deinit(c: *Cursor) void {
        if (c.group) |*grp| grp.deinit(c.gpa);
        c.out.deinit();
        c.scratch.deinit();
    }

    pub fn columns(c: *Cursor, seg: *const table.Segment) Error![]const Vector {
        const place = seg.stored orelse return seg.columns;
        // Copies of a segment's rows between changed ones ask again.
        if (c.loaded) |l| if (l.seg == seg) return l.columns;
        const f = place.file;
        c.loaded = null;
        _ = c.out.reset(.retain_capacity);
        const a = c.out.allocator();
        const cols = try a.alloc(Vector, f.declared.len);
        for (cols, f.declared, 0..) |*col, t, i| {
            col.* = if (c.wanted.len > 0 and !c.wanted[i]) try Vector.initConstant(a, t, .null, seg.len) else try Vector.init(a, t, seg.len);
        }
        if (place.row + place.span > f.rows) return damaged(c.d, f.name, "its data file holds fewer rows than the table");
        var row = place.row;
        // Rows of the span read, and rows copied (the live ones).
        var read: u32 = 0;
        var at: u32 = 0;
        while (read < place.span) {
            const grp = try c.position(f, row);
            const n: u32 = @intCast(@min(place.span - read, grp.left()));
            _ = c.scratch.reset(.retain_capacity);
            const got = try grp.read(c.scratch.allocator(), n, c.d);
            for (0..n) |k| {
                if (place.isDeleted(read + k)) continue;
                for (cols, got) |*dst, *src| {
                    if (dst.constant) continue;
                    try dst.set(a, at, src.get(@intCast(k)));
                }
                at += 1;
            }
            grp.release();
            read += n;
            row += n;
        }
        if (at != seg.len) return damaged(c.d, f.name, "a segment's rows do not match its mask");
        c.loaded = .{ .seg = seg, .columns = cols };
        return cols;
    }

    /// The group reader positioned at `row` of `f`.
    fn position(c: *Cursor, f: *File, row: u64) Error!*Group {
        if (c.group) |*grp| {
            if (grp.file == f and f.starts[grp.g] + grp.at <= row and row < f.starts[grp.g + 1]) {
                const ahead = row - f.starts[grp.g] - grp.at;
                if (ahead > 0) try grp.skip(&c.scratch, ahead);
                return grp;
            }
            grp.deinit(c.gpa);
            c.group = null;
        }
        const g = f.groupOf(row);
        c.group = try Group.open(c.gpa, f, g, c.wanted, null, c.d);
        const grp = &c.group.?;
        if (row > f.starts[g]) try grp.skip(&c.scratch, row - f.starts[g]);
        return grp;
    }
};

const testing = std.testing;

test "outside: a row group is skipped only when its bounds miss the range (design D2 of keys-from-files)" {
    const r: Range = .{ .min = .{ .int = 10 }, .max = .{ .int = 20 } };
    try testing.expect(outside(.bigint, r, .{ .min = .{ .int = 0 }, .max = .{ .int = 9 } }));
    try testing.expect(outside(.bigint, r, .{ .min = .{ .int = 21 }, .max = .{ .int = 30 } }));
    try testing.expect(!outside(.bigint, r, .{ .min = .{ .int = 0 }, .max = .{ .int = 10 } }));
    try testing.expect(!outside(.bigint, r, .{ .min = .{ .int = 20 }, .max = .{ .int = 30 } }));
    try testing.expect(!outside(.bigint, r, .{ .min = .{ .int = 12 }, .max = .{ .int = 15 } }));
    // Unknown or all-NULL bounds never skip.
    try testing.expect(!outside(.bigint, r, null));
    try testing.expect(!outside(.bigint, r, .{ .null_count = 5 }));
    try testing.expect(outside(.bigint, r, .{ .max = .{ .int = 3 } }));
    // Strings compare byte by byte.
    const s: Range = .{ .min = .{ .varchar = "b" }, .max = .{ .varchar = "c" } };
    try testing.expect(outside(.varchar, s, .{ .min = .{ .varchar = "ca" }, .max = .{ .varchar = "z" } }));
    try testing.expect(!outside(.varchar, s, .{ .min = .{ .varchar = "a" }, .max = .{ .varchar = "bz" } }));
}
