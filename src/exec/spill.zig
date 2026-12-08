//! Temporary files of operators that spill (design D3 and D7 of
//! sort-spills): what the session tells `exec` about spilling (`Spill`:
//! the directory and a gauge of the memory the limit leaves) and the files
//! themselves. A `TempFile` is created in the directory (made with missing
//! parents when first needed; existing parts may be symbolic links), and its name is deleted at once: the open
//! handle keeps the file until `close`, so its space is returned when the
//! statement ends, also when it fails, and a crash leaves nothing behind.
//! Reads and writes are positional.
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;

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
