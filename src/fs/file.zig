//! Files read by byte ranges (design D1, D3 of zig-parquet-file-sets): open a
//! file, know its size, read a range into a caller's buffer. Every failure
//! fills the diagnostic with category `io` and the path as written.
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

pub const File = struct {
    handle: std.Io.File,
    io: std.Io,
    /// The path as written, for messages.
    path: []const u8,
    size: u64,

    /// Opens a regular file (or a link to one) for reading.
    pub fn open(io: std.Io, path: []const u8, d: *Diagnostic) Error!File {
        const handle = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return failOpen(d, path, err);
        errdefer handle.close(io);
        const stat = handle.stat(io) catch |err| return failOpen(d, path, err);
        if (stat.kind == .directory) return d.fail(.io, "could not read \"{s}\": it is a directory", .{path});
        return .{ .handle = handle, .io = io, .path = path, .size = stat.size };
    }

    pub fn close(f: *File) void {
        f.handle.close(f.io);
    }

    /// Fills `buf` with the bytes at `offset`; a range beyond the end of
    /// the file is an error.
    pub fn readAt(f: *const File, buf: []u8, offset: u64) ReadError!void {
        if (offset > f.size or buf.len > f.size - offset) return error.ShortRead;
        const n = f.handle.readPositionalAll(f.io, buf, offset) catch |err| return switch (err) {
            error.IsDir => error.IsDir,
            else => error.Unreadable,
        };
        if (n != buf.len) return error.ShortRead;
    }

    /// `readAt` with the failure described in `d`.
    pub fn readAtOrFail(f: *const File, buf: []u8, offset: u64, d: *Diagnostic) Error!void {
        f.readAt(buf, offset) catch |err| return switch (err) {
            error.ShortRead => d.fail(.io, "could not read \"{s}\": the file is shorter than its metadata says (it may have changed)", .{f.path}),
            error.IsDir => d.fail(.io, "could not read \"{s}\": it is a directory", .{f.path}),
            error.Unreadable => d.fail(.io, "could not read \"{s}\": read error", .{f.path}),
        };
    }
};

pub const ReadError = error{ ShortRead, IsDir, Unreadable };

fn failOpen(d: *Diagnostic, path: []const u8, err: anyerror) Error {
    return switch (err) {
        error.FileNotFound, error.NotDir => d.fail(.io, "could not read \"{s}\": file not found", .{path}),
        error.AccessDenied, error.PermissionDenied => d.fail(.io, "could not read \"{s}\": permission denied", .{path}),
        error.IsDir => d.fail(.io, "could not read \"{s}\": it is a directory", .{path}),
        error.OutOfMemory => error.OutOfMemory,
        else => d.fail(.io, "could not read \"{s}\": {s}", .{ path, @errorName(err) }),
    };
}

// Tests

const testing = std.testing;

test "open, size and positional reads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.bin", .data = "0123456789" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/f.bin", .{tmp.sub_path});
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    var f = try File.open(testing.io, path, &d);
    defer f.close();
    try testing.expectEqual(10, f.size);
    var buf: [4]u8 = undefined;
    try f.readAtOrFail(&buf, 3, &d);
    try testing.expectEqualStrings("3456", &buf);
    try f.readAtOrFail(buf[0..0], 10, &d);
    // Beyond the end: an io error naming the file.
    try testing.expectError(error.Sql, f.readAtOrFail(&buf, 7, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, "f.bin") != null);
    try testing.expectError(error.ShortRead, f.readAt(&buf, std.math.maxInt(u64)));
}

test "open failures carry the path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "sub", .default_dir);
    const dir_path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/sub", .{tmp.sub_path});
    defer testing.allocator.free(dir_path);
    const missing = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/missing.parquet", .{tmp.sub_path});
    defer testing.allocator.free(missing);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, File.open(testing.io, missing, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, "missing.parquet") != null);
    try testing.expect(std.mem.indexOf(u8, d.message, "not found") != null);
    try testing.expectError(error.Sql, File.open(testing.io, dir_path, &d));
    try testing.expect(std.mem.indexOf(u8, d.message, "directory") != null);
    // A path through a file is "not found" too.
    var file_path_buf: [256]u8 = undefined;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain", .data = "x" });
    const through = try std.fmt.bufPrint(&file_path_buf, ".zig-cache/tmp/{s}/plain/x.parquet", .{tmp.sub_path});
    try testing.expectError(error.Sql, File.open(testing.io, through, &d));
    try testing.expect(std.mem.indexOf(u8, d.message, "x.parquet") != null);
}

test "a file without read permission" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "locked.parquet", .data = "x" });
    const locked = try tmp.dir.openFile(testing.io, "locked.parquet", .{});
    try locked.setPermissions(testing.io, @fromBackingInt(0));
    locked.close(testing.io);
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/locked.parquet", .{tmp.sub_path});
    defer testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    var f = File.open(testing.io, path, &d) catch {
        try testing.expectEqual(types.Category.io, d.category);
        try testing.expect(std.mem.indexOf(u8, d.message, "locked.parquet") != null);
        try testing.expect(std.mem.indexOf(u8, d.message, "permission denied") != null);
        return;
    };
    // Running as root: permissions do not apply.
    f.close();
    return error.SkipZigTest;
}
