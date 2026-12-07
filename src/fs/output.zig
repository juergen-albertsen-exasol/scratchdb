//! A file written atomically (design D3 of copy-to): checked before
//! anything is written (no directory, no existing file unless
//! overwriting, an existing parent directory), written under a temporary
//! name in the target's directory (on Linux without overwriting: an
//! unnamed file), and moved into place by `commit`; `abort` deletes the
//! temporary file. Failures fill the diagnostic with category `io` and
//! the path as written.
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

pub const Output = struct {
    io: std.Io,
    /// The target as written, for messages.
    path: []const u8,
    overwrite: bool,
    atomic: std.Io.File.Atomic,
    file_writer: std.Io.File.Writer,
    buffer: [64 * 1024]u8,

    /// Checks the target and creates the temporary file. `o` must stay at
    /// its address until `commit` or `abort` (its writer points into it);
    /// `path` must outlive it.
    pub fn create(o: *Output, io: std.Io, path: []const u8, overwrite: bool, d: *Diagnostic) Error!void {
        const cwd = std.Io.Dir.cwd();
        if (cwd.statFile(io, path, .{})) |stat| {
            if (stat.kind == .directory) return d.fail(.io, "cannot write \"{s}\": it is a directory", .{path});
            if (!overwrite) return d.failHint(.io, "\"{s}\" already exists", .{path}, "add (OVERWRITE) to replace it", .{});
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.NotDir => return missingDirectory(d, path),
            else => return failWrite(d, path, err),
        }
        o.* = .{
            .io = io,
            .path = path,
            .overwrite = overwrite,
            .atomic = cwd.createFileAtomic(io, path, .{ .replace = overwrite }) catch |err| return switch (err) {
                error.FileNotFound, error.NotDir => missingDirectory(d, path),
                else => failWrite(d, path, err),
            },
            .file_writer = undefined,
            .buffer = undefined,
        };
        o.file_writer = o.atomic.file.writer(io, &o.buffer);
    }

    /// Where the file's bytes go.
    pub fn writer(o: *Output) *std.Io.Writer {
        return &o.file_writer.interface;
    }

    /// The failure behind a `WriteFailed` of `writer()`.
    pub fn writeFailed(o: *Output, d: *Diagnostic) Error {
        return failWrite(d, o.path, o.file_writer.err orelse error.WriteFailed);
    }

    /// Flushes, syncs and moves the file into place. Without overwriting,
    /// a file that appeared at the target meanwhile is not replaced. Call
    /// `abort` afterwards in every case (it does nothing after a commit).
    pub fn commit(o: *Output, d: *Diagnostic) Error!void {
        o.file_writer.flush() catch |err| return failWrite(d, o.path, err);
        o.atomic.file.sync(o.io) catch |err| return failWrite(d, o.path, err);
        if (o.overwrite) {
            o.atomic.replace(o.io) catch |err| return switch (err) {
                error.IsDir => d.fail(.io, "cannot write \"{s}\": it is a directory", .{o.path}),
                else => failWrite(d, o.path, err),
            };
        } else {
            o.atomic.link(o.io) catch |err| return switch (err) {
                error.PathAlreadyExists => d.failHint(.io, "\"{s}\" already exists", .{o.path}, "add (OVERWRITE) to replace it", .{}),
                else => failWrite(d, o.path, err),
            };
        }
    }

    /// Closes and deletes the temporary file, if it still exists.
    pub fn abort(o: *Output) void {
        o.atomic.deinit(o.io);
    }
};

fn missingDirectory(d: *Diagnostic, path: []const u8) Error {
    return d.fail(.io, "cannot write \"{s}\": its directory does not exist", .{path});
}

fn failWrite(d: *Diagnostic, path: []const u8, err: anyerror) Error {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => d.fail(.io, "cannot write \"{s}\": permission denied", .{path}),
        error.NoSpaceLeft => d.fail(.io, "cannot write \"{s}\": no space left on the device", .{path}),
        error.ReadOnlyFileSystem => d.fail(.io, "cannot write \"{s}\": read-only file system", .{path}),
        error.OutOfMemory => error.OutOfMemory,
        else => d.fail(.io, "cannot write \"{s}\": {s}", .{ path, @errorName(err) }),
    };
}

// Tests

const testing = std.testing;

const TestDir = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    d: Diagnostic,

    fn init(t: *TestDir) void {
        t.tmp = testing.tmpDir(.{ .iterate = true });
        t.arena_state = .init(testing.allocator);
        t.d = .{ .arena = t.arena_state.allocator() };
    }

    fn deinit(t: *TestDir) void {
        t.arena_state.deinit();
        t.tmp.cleanup();
    }

    fn path(t: *TestDir, name: []const u8) []const u8 {
        return std.fmt.allocPrint(t.arena_state.allocator(), ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, name }) catch unreachable; // test helper
    }

    /// The names in the directory, sorted and joined by spaces.
    fn listing(t: *TestDir) ![]const u8 {
        const a = t.arena_state.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        var it = t.tmp.dir.iterate();
        while (try it.next(testing.io)) |e| try names.append(a, try a.dupe(u8, e.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        return std.mem.join(a, " ", names.items);
    }

    fn read(t: *TestDir, name: []const u8) ![]const u8 {
        return t.tmp.dir.readFileAlloc(testing.io, name, t.arena_state.allocator(), .unlimited);
    }
};

fn writeOutput(t: *TestDir, name: []const u8, data: []const u8, overwrite: bool) Error!void {
    var o: Output = undefined;
    try o.create(testing.io, t.path(name), overwrite, &t.d);
    defer o.abort();
    o.writer().writeAll(data) catch return o.writeFailed(&t.d);
    try o.commit(&t.d);
}

test "create, write, commit; existing files and overwrite" {
    var t: TestDir = undefined;
    t.init();
    defer t.deinit();
    try writeOutput(&t, "a.txt", "one", false);
    try testing.expectEqualStrings("one", try t.read("a.txt"));
    try testing.expectError(error.Sql, writeOutput(&t, "a.txt", "two", false));
    try testing.expectEqual(types.Category.io, t.d.category);
    try testing.expect(std.mem.indexOf(u8, t.d.message, "already exists") != null);
    try writeOutput(&t, "a.txt", "three", true);
    try testing.expectEqualStrings("three", try t.read("a.txt"));
    try writeOutput(&t, "b.txt", "", true);
    try testing.expectEqualStrings("a.txt b.txt", try t.listing());
}

test "directories, missing parents and aborts leave nothing behind" {
    var t: TestDir = undefined;
    t.init();
    defer t.deinit();
    try t.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try testing.expectError(error.Sql, writeOutput(&t, "sub", "x", true));
    try testing.expect(std.mem.indexOf(u8, t.d.message, "directory") != null);
    try testing.expectError(error.Sql, writeOutput(&t, "nope/deep/x.csv", "x", false));
    try testing.expect(std.mem.indexOf(u8, t.d.message, "does not exist") != null);
    try testing.expectError(error.Sql, writeOutput(&t, "nope/deep/x.csv", "x", true));
    try testing.expect(std.mem.indexOf(u8, t.d.message, "does not exist") != null);
    // Written, never committed.
    for ([_]bool{ false, true }) |overwrite| {
        var o: Output = undefined;
        try o.create(testing.io, t.path("c.txt"), overwrite, &t.d);
        try o.writer().writeAll("partial");
        o.abort();
    }
    try testing.expectEqualStrings("sub", try t.listing());
}
