//! Temporary files of operators that spill (design D3 and D7 of
//! sort-spills): what the session tells `exec` about spilling (`Spill`:
//! the directory and a gauge of the memory the limit leaves) and the files
//! themselves. A `TempFile` is created in the directory (made with missing
//! parents when first needed; existing parts may be symbolic links), and its name is deleted at once: the open
//! handle keeps the file until `close`, so its space is returned when the
//! statement ends, also when it fails, and a crash leaves nothing behind.
//! Reads and writes are positional.
//!
//! Hash partitions (design D2 and D3 of aggregation-spills): operators
//! with a hash table (aggregation, `DISTINCT`, `INTERSECT`/`EXCEPT`) write
//! the rows they cannot keep into `fanout` partitions by four bits of the
//! rows' hash, one `SpillFile` per operator, chunks of every partition
//! appended to it; `Counter` measures what an operator allocates.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const encoding = @import("encoding.zig");
const eval = @import("eval.zig");
const Diagnostic = types.Diagnostic;
const Vector = vector.Vector;
const SqlType = types.SqlType;

/// How much memory the limit leaves (design D7 of sort-spills); a
/// function pointer, since the accounting allocator lives in `session`.
pub const Gauge = struct {
    ctx: *anyopaque,
    /// Bytes the limit leaves now (0 when above it).
    available: *const fn (ctx: *anyopaque) usize,
    /// Whether an allocation was refused for the limit since the last
    /// call; clears it.
    refused: *const fn (ctx: *anyopaque) bool,
};

/// Spilling, when the session allows it: a limit is set and
/// `temp_directory` is not `''`.
pub const Spill = struct {
    /// The temporary directory, absolute.
    dir: []const u8,
    gauge: Gauge,
};

/// The buffer of a reader or writer of a temporary file.
pub const buffer_size = 64 * 1024;

/// The smallest budget of an operator that spills.
pub const min_budget: usize = 1 << 20;

/// What a hash operator needs to spill (design D2 of aggregation-spills).
pub const Spilling = struct {
    io: std.Io,
    spill: Spill,
    d: *Diagnostic,
    /// Tests: this budget instead of half of what the gauge says.
    budget: ?usize = null,

    /// The bytes the operator may hold before it spills: half of what
    /// the limit leaves now, at least `min_budget`.
    pub fn takeBudget(s: *const Spilling) usize {
        return s.budget orelse @max(s.spill.gauge.available(s.spill.gauge.ctx) / 2, min_budget);
    }
};

/// Partitions per level (design D3 of aggregation-spills).
pub const fanout = 16;
/// Levels of partitioning: four bits of a 64-bit hash each.
pub const levels = 16;

/// The partition of a row with hash `h` at level `depth` (< `levels`):
/// the top bits first, so that the bits a hash table probes by (the low
/// ones) still spread the rows of one partition.
pub fn partitionOf(h: u64, depth: u32) usize {
    return @intCast((h >> @intCast(60 - 4 * depth)) & (fanout - 1));
}

/// A chunk of rows in a `SpillFile`.
pub const Chunk = struct { offset: u64, bytes: u64 };

/// The temporary file of an operator's partitions, created on first
/// write; chunks are appended and read back by position.
pub const SpillFile = struct {
    gpa: std.mem.Allocator,
    sp: Spilling,
    file: ?TempFile = null,
    end: u64 = 0,
    write_buffer: []u8 = &.{},
    read_buffer: []u8 = &.{},
    /// Chunks written (tests).
    chunks: usize = 0,

    pub fn init(gpa: std.mem.Allocator, sp: Spilling) SpillFile {
        return .{ .gpa = gpa, .sp = sp };
    }

    pub fn deinit(f: *SpillFile) void {
        if (f.file) |*t| t.close();
        f.gpa.free(f.write_buffer);
        f.gpa.free(f.read_buffer);
    }

    /// Reads chunk `c` of rows of `column_types` into vectors in `a`.
    pub fn read(f: *SpillFile, a: std.mem.Allocator, c: Chunk, column_types: []const SqlType) error{ Sql, OutOfMemory }!vector.Batch {
        if (f.read_buffer.len == 0) f.read_buffer = try f.gpa.alloc(u8, buffer_size);
        // No more than the chunk: chunks of a partition are spread over
        // the file, so reading ahead reads other partitions' rows.
        const size: usize = @intCast(@max(@min(c.bytes, buffer_size), 64));
        var r = f.file.?.reader(f.read_buffer[0..size], c.offset);
        var dec: encoding.Decoder = .{ .r = &r.interface, .remaining = c.bytes };
        return dec.chunk(a, column_types, vector.batch_size) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => fail(f.sp.d, f.sp.spill.dir, r.err orelse error.InputOutput),
            error.Damaged => f.sp.d.fail(.internal, "spilled rows read back are damaged", .{}),
        };
    }
};

/// The rows of one level of partitions: per partition its chunks in the
/// order written.
pub const Partitions = struct {
    depth: u32,
    lists: [fanout]std.ArrayList(Chunk) = @splat(.empty),

    pub fn deinit(p: *Partitions, gpa: std.mem.Allocator) void {
        for (&p.lists) |*l| l.deinit(gpa);
    }

    /// Writes row `rows[i]` of `columns` to the partition of `hashes[i]`,
    /// one chunk per partition that gets rows. `scratch` serves the copies.
    pub fn add(p: *Partitions, f: *SpillFile, scratch: std.mem.Allocator, columns: []const Vector, rows: []const u16, hashes: []const u64) error{ Sql, OutOfMemory }!void {
        if (rows.len == 0) return;
        var counts: [fanout]u32 = @splat(0);
        for (hashes) |h| counts[partitionOf(h, p.depth)] += 1;
        var sels: [fanout][]u16 = undefined;
        for (&sels, counts) |*sel, n| sel.* = try scratch.alloc(u16, n);
        var filled: [fanout]u32 = @splat(0);
        for (rows, hashes) |r, h| {
            const k = partitionOf(h, p.depth);
            sels[k][filled[k]] = r;
            filled[k] += 1;
        }
        if (f.file == null) f.file = try TempFile.create(f.sp.io, f.sp.spill.dir, f.sp.d);
        if (f.write_buffer.len == 0) f.write_buffer = try f.gpa.alloc(u8, buffer_size);
        var w = f.file.?.writer(f.write_buffer, f.end);
        var at = f.end;
        const dense = try scratch.alloc(Vector, columns.len);
        for (sels, 0..) |sel, k| {
            if (sel.len == 0) continue;
            for (dense, columns) |*d, *src| d.* = try flat(scratch, src, sel);
            var e: encoding.Encoder = .{ .w = &w.interface, .checksum = false };
            e.chunk(scratch, dense, 0, @intCast(sel.len)) catch |err| return writeFailed(f, &w, err);
            try p.lists[k].append(f.gpa, .{ .offset = at, .bytes = e.len });
            at += e.len;
            f.chunks += 1;
        }
        w.interface.flush() catch |err| return writeFailed(f, &w, err);
        f.end = at;
    }
};

fn writeFailed(f: *SpillFile, w: *const std.Io.File.Writer, err: anyerror) error{ Sql, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => fail(f.sp.d, f.sp.spill.dir, w.err orelse error.InputOutput),
        else => f.sp.d.fail(.internal, "cannot write spilled rows: {s}", .{@errorName(err)}),
    };
}

/// Rows `sel` of `src` as a flat vector (the encoding takes no constants).
pub fn flat(a: std.mem.Allocator, src: *const Vector, sel: []const u16) error{ Sql, OutOfMemory }!Vector {
    if (!src.constant) return eval.gather(a, src, .{ .count = @intCast(sel.len), .sel = sel });
    var out = try Vector.init(a, src.type, @intCast(sel.len));
    const v = src.get(0);
    for (0..sel.len) |i| try out.set(a, @intCast(i), v);
    return out;
}

/// An allocator that counts the bytes allocated through it and not yet
/// freed (design D2 of aggregation-spills): what an operator holds.
pub const Counter = struct {
    backing: std.mem.Allocator,
    bytes: usize = 0,

    pub fn allocator(c: *Counter) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const p = c.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        c.bytes += len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        if (!c.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        c.bytes = c.bytes - memory.len + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const p = c.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        c.bytes = c.bytes - memory.len + new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.backing.rawFree(memory, alignment, ret_addr);
        c.bytes -= memory.len;
    }
};

pub const TempFile = struct {
    file: std.Io.File,
    io: std.Io,

    /// Creates the directory `dir` if needed and a file in it whose name
    /// is gone when this returns. Failures are `io`, naming `dir`.
    pub fn create(io: std.Io, dir: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!TempFile {
        const cwd = std.Io.Dir.cwd();
        makeDir(io, dir) catch |err| return fail(d, dir, err);
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            var random: [8]u8 = undefined;
            io.random(&random);
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&name_buf, "{s}/scratchdb-{x}.tmp", .{ dir, std.mem.readInt(u64, &random, .little) }) catch return fail(d, dir, error.NameTooLong);
            const file = cwd.createFile(io, path, .{ .read = true, .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => if (attempts < 8) continue else return fail(d, dir, err),
                else => return fail(d, dir, err),
            };
            cwd.deleteFile(io, path) catch |err| {
                file.close(io);
                return fail(d, dir, err);
            };
            return .{ .file = file, .io = io };
        }
    }

    pub fn close(t: *TempFile) void {
        t.file.close(t.io);
        t.* = undefined;
    }

    /// A writer at byte `at`.
    pub fn writer(t: *const TempFile, buffer: []u8, at: u64) std.Io.File.Writer {
        var w = t.file.writer(t.io, buffer);
        w.pos = at;
        return w;
    }

    /// A reader at byte `at`.
    pub fn reader(t: *const TempFile, buffer: []u8, at: u64) std.Io.File.Reader {
        var r = t.file.reader(t.io, buffer);
        r.pos = at;
        return r;
    }

    /// Empties the file for reuse.
    pub fn truncate(t: *TempFile, dir: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        t.file.setLength(t.io, 0) catch |err| return fail(d, dir, err);
    }
};

/// Creates the directory `path` and its missing parents. Unlike
/// `std.Io.Dir.createDirPath`, an existing part may be a symbolic link to
/// a directory (`/tmp` on macOS).
fn makeDir(io: std.Io, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {
            var dir = try cwd.openDir(io, path, .{});
            dir.close(io);
        },
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse return err;
            try makeDir(io, parent);
            cwd.createDir(io, path, .default_dir) catch |e| switch (e) {
                error.PathAlreadyExists => {},
                else => return e,
            };
        },
        else => return err,
    };
}

/// The `io` failure of using the temporary directory `dir`.
pub fn fail(d: *Diagnostic, dir: []const u8, err: anyerror) error{ Sql, OutOfMemory } {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const reason: []const u8 = switch (err) {
        error.NoSpaceLeft => "no space left on the device",
        error.DiskQuota => "disk quota exceeded",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "permission denied",
        error.NotDir => "a part of the path is not a directory",
        error.PathAlreadyExists => "the path exists and is not a directory",
        error.FileNotFound => "a part of the path does not exist",
        error.NameTooLong => "the path is too long",
        error.InputOutput => "input/output error",
        else => @errorName(err),
    };
    return d.failHint(.io, "cannot use temp_directory \"{s}\": {s}", .{ dir, reason }, "SET GLOBAL temp_directory = '<dir>' chooses another one; '' turns spilling off", .{});
}

// Tests

const testing = std.testing;

/// The absolute path of `tmp`'s directory, in `a`.
pub fn testPath(a: std.mem.Allocator, tmp: *const testing.TmpDir, sub: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(testing.io, a);
    return std.fs.path.join(a, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path, sub });
}

/// The number of entries of the directory `path`.
pub fn testEntries(path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |_| n += 1;
    return n;
}

test "a file is created without a name, written and read back at offsets" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testPath(a, &tmp, "spill");
    var d: Diagnostic = .{ .arena = a };
    var f = try TempFile.create(testing.io, dir, &d);
    defer f.close();
    // The directory was made, and the file has no name in it.
    try testing.expectEqual(0, try testEntries(dir));
    var g = try TempFile.create(testing.io, dir, &d);
    g.close();

    var buf: [16]u8 = undefined;
    var w = f.writer(&buf, 0);
    for (0..1000) |i| try w.interface.print("{d:0>4}", .{i});
    try w.interface.flush();
    var w2 = f.writer(&buf, 4000);
    try w2.interface.writeAll("tail");
    try w2.interface.flush();

    var rbuf: [8]u8 = undefined;
    var r = f.reader(&rbuf, 4 * 500);
    var got: [8]u8 = undefined;
    try r.interface.readSliceAll(&got);
    try testing.expectEqualStrings("05000501", &got);
    var r2 = f.reader(&rbuf, 4000);
    try r2.interface.readSliceAll(got[0..4]);
    try testing.expectEqualStrings("tail", got[0..4]);

    try f.truncate(dir, &d);
    try testing.expectEqual(0, try f.file.length(testing.io));
    try testing.expectEqual(0, try testEntries(dir));
}

test "a directory is created with its parents; an unusable one fails with io" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostic = .{ .arena = a };
    const deep = try testPath(a, &tmp, "a/b/c");
    var f = try TempFile.create(testing.io, deep, &d);
    f.close();
    try testing.expectEqual(0, try testEntries(deep));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "x" });
    const under_file = try testPath(a, &tmp, "file/sub");
    try testing.expectError(error.Sql, TempFile.create(testing.io, under_file, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, "temp_directory") != null);
    try testing.expect(std.mem.indexOf(u8, d.message, under_file) != null);
}

test "a counter follows allocations, resizes and frees" {
    var c: Counter = .{ .backing = testing.allocator };
    const a = c.allocator();
    var list: std.ArrayList(u64) = .empty;
    try list.appendNTimes(a, 7, 100);
    try testing.expectEqual(list.capacity * 8, c.bytes);
    list.shrinkAndFree(a, 10);
    try testing.expectEqual(list.capacity * 8, c.bytes);
    list.deinit(a);
    try testing.expectEqual(0, c.bytes);
}

test "partitions: rows go to the partition of their hash and are read back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostic = .{ .arena = a };
    var dummy: u8 = 0;
    const Gauge0 = struct {
        fn available(_: *anyopaque) usize {
            return 0;
        }
        fn refused(_: *anyopaque) bool {
            return false;
        }
    };
    const sp: Spilling = .{ .io = testing.io, .spill = .{ .dir = try testPath(a, &tmp, "spill"), .gauge = .{ .ctx = &dummy, .available = Gauge0.available, .refused = Gauge0.refused } }, .d = &d };
    try testing.expectEqual(min_budget, sp.takeBudget());
    var f = SpillFile.init(testing.allocator, sp);
    defer f.deinit();
    for ([_]u32{ 0, 1, 15 }) |depth| {
        var p: Partitions = .{ .depth = depth };
        defer p.deinit(testing.allocator);
        const n: u32 = 300;
        var x = try Vector.init(a, .bigint, n);
        const c = try Vector.initConstant(a, .varchar, .{ .varchar = "same" }, n);
        const rows = try a.alloc(u16, n);
        const hashes = try a.alloc(u64, n);
        for (0..n) |i| {
            try x.set(a, @intCast(i), if (i % 10 == 0) .null else .{ .int = @intCast(i) });
            rows[i] = @intCast(i);
            hashes[i] = std.hash.Wyhash.hash(depth, std.mem.asBytes(&i));
        }
        try p.add(&f, a, &.{ x, c }, rows[1..], hashes[1..]);
        var seen: u32 = 0;
        for (p.lists, 0..) |list, k| {
            for (list.items) |chunk| {
                const batch = try f.read(a, chunk, &.{ .bigint, .varchar });
                for (0..batch.len) |r| {
                    const v = batch.columns[0].get(@intCast(r));
                    const i: usize = if (v == .null) blk: {
                        // Only multiples of 10 are NULL: find which by hash.
                        var j: usize = 10;
                        while (j < n and partitionOf(hashes[j], depth) != k) j += 10;
                        break :blk j;
                    } else @intCast(v.int);
                    try testing.expectEqual(k, partitionOf(hashes[i], depth));
                    try testing.expectEqualStrings("same", batch.columns[1].get(@intCast(r)).varchar);
                    seen += 1;
                }
            }
        }
        try testing.expectEqual(n - 1, seen);
    }
}
