//! The history file of the interactive shell (cli-shell spec, "History
//! file"; change saved-history): where it is (`pathOf`: design D2), one
//! entry per line with `\n` and `\\` escaped (`encode`, `decode`), loading
//! with trimming by an atomic rewrite (`File.load`: D3) and appending one
//! line per entry under an advisory lock (`File.append`: D4). A failure
//! turns the file off for the session and leaves one warning, which
//! `flushWarning` prints once the terminal is out of raw mode (D7).
const std = @import("std");
const editor = @import("editor.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const Writer = std.Io.Writer;
const Permissions = std.Io.File.Permissions;

/// Entries loaded, and kept by a trim.
pub const keep = editor.max_history;
/// A file of more lines than this is trimmed to `keep` entries at load.
pub const trim_above = 2 * keep;
/// A larger file is not read.
pub const max_bytes = 64 << 20;

/// The default file under the home directory.
pub const default_dir = ".scratchdb";
pub const default_file = "history";

const file_mode = 0o600;
const dir_mode = 0o700;

/// `mode` where the platform has POSIX modes; the default elsewhere.
fn permissions(comptime mode: comptime_int, default: Permissions) Permissions {
    if (@hasDecl(Permissions, "fromMode")) return Permissions.fromMode(mode);
    return default;
}

/// Where the history file is: `SCRATCHDB_HISTORY` when set and not empty,
/// none when set and empty, else `<home>/.scratchdb/history` (none without
/// a home directory). `default` says whether `<home>/.scratchdb` may be
/// created. The path is owned by the caller.
pub const Where = struct {
    path: []u8,
    default: bool,
};

pub fn pathOf(gpa: std.mem.Allocator, home: ?[]const u8, variable: ?[]const u8) error{OutOfMemory}!?Where {
    if (variable) |v| {
        if (v.len == 0) return null;
        return .{ .path = try gpa.dupe(u8, v), .default = false };
    }
    const h = home orelse return null;
    if (h.len == 0) return null;
    const sep = if (std.mem.endsWith(u8, h, "/")) "" else "/";
    return .{ .path = try std.fmt.allocPrint(gpa, "{s}{s}" ++ default_dir ++ "/" ++ default_file, .{ h, sep }), .default = true };
}

/// Writes `entry` as one line without its line break: a line break as
/// `\n`, a backslash as `\\`.
pub fn encode(w: *Writer, entry: []const u8) Writer.Error!void {
    var start: usize = 0;
    for (entry, 0..) |c, i| {
        const escaped: []const u8 = switch (c) {
            '\n' => "\\n",
            '\\' => "\\\\",
            else => continue,
        };
        try w.writeAll(entry[start..i]);
        try w.writeAll(escaped);
        start = i + 1;
    }
    try w.writeAll(entry[start..]);
}

/// The entry a line stands for: `\n` a line break, `\\` a backslash, a
/// backslash before anything else kept as written.
pub fn decode(gpa: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, line.len);
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len and (line[i + 1] == 'n' or line[i + 1] == '\\')) {
            out.appendAssumeCapacity(if (line[i + 1] == 'n') '\n' else '\\');
            i += 1;
        } else {
            out.appendAssumeCapacity(line[i]);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Frees entries `load` returned.
pub fn freeEntries(gpa: std.mem.Allocator, entries: [][]u8) void {
    for (entries) |e| gpa.free(e);
    gpa.free(entries);
}

pub const File = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Owned; null when there is no history file.
    path: ?[]u8,
    default: bool,
    /// Where warnings go (stderr).
    warn: *Writer,
    /// A warning not printed yet.
    warning: [600]u8 = undefined,
    warning_len: usize = 0,

    /// Takes ownership of `where`'s path.
    pub fn init(gpa: std.mem.Allocator, io: Io, where: ?Where, warn: *Writer) File {
        const w = where orelse return .{ .gpa = gpa, .io = io, .path = null, .default = false, .warn = warn };
        return .{ .gpa = gpa, .io = io, .path = w.path, .default = w.default, .warn = warn };
    }

    pub fn deinit(f: *File) void {
        if (f.path) |p| f.gpa.free(p);
        f.path = null;
    }

    /// Keeps the warning for `flushWarning` and turns the file off.
    fn fail(f: *File, err: anyerror) void {
        const path = f.path orelse return;
        const text = std.fmt.bufPrint(&f.warning, "warning: history file {s}: {s}\n", .{ path, reason(err) }) catch blk: {
            // A path too long for the buffer: cut it, keep the line break.
            f.warning[f.warning.len - 1] = '\n';
            break :blk f.warning[0..];
        };
        f.warning_len = text.len;
        f.gpa.free(path);
        f.path = null;
    }

    /// Prints the warning a failure left, if any.
    pub fn flushWarning(f: *File) void {
        if (f.warning_len == 0) return;
        f.warn.writeAll(f.warning[0..f.warning_len]) catch {};
        f.warn.flush() catch {};
        f.warning_len = 0;
    }

    /// The newest `keep` entries of the file, oldest first, owned by the
    /// caller (`freeEntries`); none when there is no file. A file of more
    /// than `trim_above` lines, or whose last line has no line break, is
    /// replaced by one of these entries.
    pub fn load(f: *File) error{OutOfMemory}![][]u8 {
        const path = f.path orelse return f.gpa.alloc([]u8, 0);
        const file = Dir.cwd().openFile(f.io, path, .{ .lock = .exclusive }) catch |err| switch (err) {
            error.FileNotFound => return f.gpa.alloc([]u8, 0),
            else => {
                f.fail(err);
                return f.gpa.alloc([]u8, 0);
            },
        };
        defer file.close(f.io);
        const bytes = readAll(f.gpa, f.io, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                f.fail(err);
                return f.gpa.alloc([]u8, 0);
            },
        };
        defer f.gpa.free(bytes);

        // A last piece without a line break is a write cut off.
        const torn = bytes.len > 0 and bytes[bytes.len - 1] != '\n';
        const body = if (torn) bytes[0..if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |i| i + 1 else 0] else bytes;
        const lines = std.mem.count(u8, body, "\n");

        // The newest `keep` usable lines, found from the end.
        var newest: std.ArrayList([]const u8) = .empty;
        defer newest.deinit(f.gpa);
        var end = body.len;
        while (end > 0 and newest.items.len < keep) {
            const start = if (std.mem.lastIndexOfScalar(u8, body[0 .. end - 1], '\n')) |i| i + 1 else 0;
            const line = body[start .. end - 1];
            if (line.len > 0 and std.unicode.utf8ValidateSlice(line)) try newest.append(f.gpa, line);
            end = start;
        }
        std.mem.reverse([]const u8, newest.items);

        if (torn or lines > trim_above) f.rewrite(newest.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                f.fail(err);
                return f.gpa.alloc([]u8, 0);
            },
        };

        const entries = try f.gpa.alloc([]u8, newest.items.len);
        var done: usize = 0;
        errdefer {
            for (entries[0..done]) |e| f.gpa.free(e);
            f.gpa.free(entries);
        }
        for (newest.items, entries) |line, *e| {
            e.* = try decode(f.gpa, line);
            done += 1;
        }
        return entries;
    }

    /// Replaces the file atomically by `lines` (encoded already), each with
    /// its line break.
    fn rewrite(f: *File, lines: []const []const u8) !void {
        const path = f.path orelse return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(f.gpa);
        for (lines) |l| {
            try text.appendSlice(f.gpa, l);
            try text.append(f.gpa, '\n');
        }
        var atomic = try Dir.cwd().createFileAtomic(f.io, path, .{
            .replace = true,
            .permissions = permissions(file_mode, .default_file),
        });
        defer atomic.deinit(f.io);
        try atomic.file.writePositionalAll(f.io, text.items, 0);
        try atomic.replace(f.io);
    }

    /// Appends `entry` as one line. Shells running at the same time take
    /// turns through the lock, so every line arrives whole.
    pub fn append(f: *File, entry: []const u8) error{OutOfMemory}!void {
        const path = f.path orelse return;
        var line: Writer.Allocating = .init(f.gpa);
        defer line.deinit();
        encode(&line.writer, entry) catch return error.OutOfMemory;
        line.writer.writeByte('\n') catch return error.OutOfMemory;
        f.write(path, line.written()) catch |err| f.fail(err);
    }

    fn write(f: *File, path: []const u8, bytes: []const u8) !void {
        if (f.default) try f.makeDefaultDir(path);
        const file = try Dir.cwd().createFile(f.io, path, .{
            .truncate = false,
            .lock = .exclusive,
            .permissions = permissions(file_mode, .default_file),
        });
        defer file.close(f.io);
        const size = try file.length(f.io);
        try file.writePositionalAll(f.io, bytes, size);
    }

    /// Creates `<home>/.scratchdb` (`0700`) when it is missing.
    fn makeDefaultDir(f: *File, path: []const u8) !void {
        const dir = std.fs.path.dirname(path) orelse return;
        Dir.cwd().createDir(f.io, dir, permissions(dir_mode, .default_dir)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        // Only the first append needs it.
        f.default = false;
    }
};

/// Reads the whole file, at most `max_bytes`.
fn readAll(gpa: std.mem.Allocator, io: Io, file: std.Io.File) ![]u8 {
    const len = try file.length(io);
    if (len > max_bytes) return error.FileTooBig;
    const bytes = try gpa.alloc(u8, @intCast(len));
    errdefer gpa.free(bytes);
    const n = try file.readPositionalAll(io, bytes, 0);
    if (n < bytes.len) return gpa.realloc(bytes, n);
    return bytes;
}

/// The words of the warning for `err`.
fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "file or directory not found",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.NoSpaceLeft => "no space left on device",
        error.NotDir => "a part of the path is not a directory",
        error.IsDir => "is a directory",
        error.FileTooBig => "larger than 64 MiB",
        error.ReadOnlyFileSystem => "read-only file system",
        error.NameTooLong => "path too long",
        else => @errorName(err),
    };
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

/// A temporary directory and its absolute path.
const Tmp = struct {
    dir: testing.TmpDir,
    root: [:0]u8,

    fn init() !Tmp {
        var dir = testing.tmpDir(.{});
        errdefer dir.cleanup();
        const root = try dir.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        return .{ .dir = dir, .root = root };
    }

    fn deinit(t: *Tmp) void {
        testing.allocator.free(t.root);
        t.dir.cleanup();
    }

    fn path(t: *const Tmp, name: []const u8) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ t.root, name });
    }

    fn write(t: *const Tmp, name: []const u8, bytes: []const u8) !void {
        try t.dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }

    fn read(t: *const Tmp, name: []const u8) ![]u8 {
        return t.dir.dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
    }

    fn mode(t: *const Tmp, name: []const u8) !u32 {
        const st = try t.dir.dir.statFile(testing.io, name, .{});
        return @intCast(st.permissions.toMode() & 0o777);
    }
};

/// A `File` on `name` in `t` whose warnings go to `warn`.
fn fileIn(t: *const Tmp, name: []const u8, warn: *Writer) !File {
    return .init(testing.allocator, testing.io, .{ .path = try t.path(name), .default = false }, warn);
}

test "encode and decode" {
    const cases = [_][2][]const u8{
        .{ "SELECT 1;", "SELECT 1;" },
        .{ "SELECT 1\nAS a;", "SELECT 1\\nAS a;" },
        .{ "SELECT 'a\\b'", "SELECT 'a\\\\b'" },
        .{ "x\\n", "x\\\\n" },
        .{ "\n\n", "\\n\\n" },
        .{ "", "" },
    };
    for (cases) |c| {
        var w: Writer.Allocating = .init(testing.allocator);
        defer w.deinit();
        try encode(&w.writer, c[0]);
        try testing.expectEqualStrings(c[1], w.written());
        const back = try decode(testing.allocator, c[1]);
        defer testing.allocator.free(back);
        try testing.expectEqualStrings(c[0], back);
    }
    // A backslash before anything else is kept, also at the end.
    const kept = try decode(testing.allocator, "a\\tb\\");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("a\\tb\\", kept);
}

test "where the history file is" {
    const gpa = testing.allocator;
    {
        const w = (try pathOf(gpa, "/home/u", null)).?;
        defer gpa.free(w.path);
        try testing.expectEqualStrings("/home/u/.scratchdb/history", w.path);
        try testing.expect(w.default);
    }
    {
        const w = (try pathOf(gpa, "/home/u/", null)).?;
        defer gpa.free(w.path);
        try testing.expectEqualStrings("/home/u/.scratchdb/history", w.path);
    }
    {
        const w = (try pathOf(gpa, "/home/u", "h.txt")).?;
        defer gpa.free(w.path);
        try testing.expectEqualStrings("h.txt", w.path);
        try testing.expect(!w.default);
    }
    try testing.expectEqual(null, try pathOf(gpa, "/home/u", ""));
    try testing.expectEqual(null, try pathOf(gpa, null, null));
    try testing.expectEqual(null, try pathOf(gpa, "", null));
}

test "where the file is created" {
    var t: Tmp = try .init();
    defer t.deinit();
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f: File = .init(testing.allocator, testing.io, try pathOf(testing.allocator, t.root, null), &warn.writer);
    defer f.deinit();
    // Loading a missing file creates nothing.
    const none = try f.load();
    defer freeEntries(testing.allocator, none);
    try testing.expectEqual(0, none.len);
    try testing.expectError(error.FileNotFound, t.dir.dir.statFile(testing.io, ".scratchdb", .{}));
    try f.append("SELECT 1;");
    try testing.expectEqual(0o700, try t.mode(".scratchdb"));
    try testing.expectEqual(0o600, try t.mode(".scratchdb/history"));
    const text = try t.read(".scratchdb/history");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("SELECT 1;\n", text);
    try testing.expectEqualStrings("", warn.written());
}

/// `n` lines `SELECT <i>;` for i = `from` to `from + n - 1`.
fn selects(from: usize, n: usize) ![]u8 {
    var w: Writer.Allocating = .init(testing.allocator);
    errdefer w.deinit();
    for (from..from + n) |i| try w.writer.print("SELECT {d};\n", .{i});
    return w.toOwnedSlice();
}

test "the newest 1,000 entries are loaded" {
    var t: Tmp = try .init();
    defer t.deinit();
    const text = try selects(1, 1500);
    defer testing.allocator.free(text);
    try t.write("h", text);
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f = try fileIn(&t, "h", &warn.writer);
    defer f.deinit();
    const entries = try f.load();
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(keep, entries.len);
    try testing.expectEqualStrings("SELECT 501;", entries[0]);
    try testing.expectEqualStrings("SELECT 1500;", entries[keep - 1]);
    // Not trimmed: 1,500 lines are not more than 2,000.
    const after = try t.read("h");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(text, after);
}

test "a long file is trimmed when loaded" {
    var t: Tmp = try .init();
    defer t.deinit();
    const text = try selects(1, 2500);
    defer testing.allocator.free(text);
    try t.write("h", text);
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f = try fileIn(&t, "h", &warn.writer);
    defer f.deinit();
    const entries = try f.load();
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(keep, entries.len);
    try f.append("SELECT 2500;");
    const expected = try selects(1501, 1000);
    defer testing.allocator.free(expected);
    const after = try t.read("h");
    defer testing.allocator.free(after);
    try testing.expect(std.mem.startsWith(u8, after, expected));
    try testing.expectEqualStrings("SELECT 2500;\n", after[expected.len..]);
    try testing.expectEqual(0o600, try t.mode("h"));
    // Exactly 2,000 lines stay as they are.
    const two = try selects(1, 2000);
    defer testing.allocator.free(two);
    try t.write("h2", two);
    var g = try fileIn(&t, "h2", &warn.writer);
    defer g.deinit();
    freeEntries(testing.allocator, try g.load());
    const kept = try t.read("h2");
    defer testing.allocator.free(kept);
    try testing.expectEqual(two.len, kept.len);
}

test "a cut-off last line is dropped" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("h", "SELECT 1;\nSELECT 2;\nSELEC");
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f = try fileIn(&t, "h", &warn.writer);
    defer f.deinit();
    const entries = try f.load();
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(2, entries.len);
    try f.append("SELECT 3;");
    const after = try t.read("h");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("SELECT 1;\nSELECT 2;\nSELECT 3;\n", after);
    // A file of one cut-off line becomes empty.
    try t.write("h2", "SELEC");
    var g = try fileIn(&t, "h2", &warn.writer);
    defer g.deinit();
    const none = try g.load();
    defer freeEntries(testing.allocator, none);
    try testing.expectEqual(0, none.len);
    const empty = try t.read("h2");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "invalid lines are skipped" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("h", "SELECT 1;\n\n\xff\xfe\nSELECT 2;\n");
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f = try fileIn(&t, "h", &warn.writer);
    defer f.deinit();
    const entries = try f.load();
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(2, entries.len);
    try testing.expectEqualStrings("SELECT 1;", entries[0]);
    try testing.expectEqualStrings("SELECT 2;", entries[1]);
}

test "two shells append to one file" {
    var t: Tmp = try .init();
    defer t.deinit();
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var a = try fileIn(&t, "h", &warn.writer);
    defer a.deinit();
    var b = try fileIn(&t, "h", &warn.writer);
    defer b.deinit();
    freeEntries(testing.allocator, try a.load());
    freeEntries(testing.allocator, try b.load());
    try a.append("SELECT 1;");
    try b.append("SELECT 2;");
    try a.append("SELECT 3;");
    const after = try t.read("h");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("SELECT 1;\nSELECT 2;\nSELECT 3;\n", after);
}

test "a file that cannot be written" {
    var t: Tmp = try .init();
    defer t.deinit();
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f = try fileIn(&t, "missing/h", &warn.writer);
    defer f.deinit();
    const none = try f.load();
    defer freeEntries(testing.allocator, none);
    try f.append("SELECT 1 AS a;");
    try testing.expectEqualStrings("", warn.written());
    f.flushWarning();
    try f.append("SELECT 2 AS b;");
    f.flushWarning();
    const text = warn.written();
    try testing.expectEqual(1, std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.startsWith(u8, text, "warning: history file "));
    try testing.expect(std.mem.indexOf(u8, text, "missing/h") != null);
    try testing.expectEqual(null, f.path);
}

test "no history file" {
    var warn: Writer.Allocating = .init(testing.allocator);
    defer warn.deinit();
    var f: File = .init(testing.allocator, testing.io, null, &warn.writer);
    defer f.deinit();
    const none = try f.load();
    defer freeEntries(testing.allocator, none);
    try testing.expectEqual(0, none.len);
    try f.append("SELECT 1;");
    try testing.expectEqualStrings("", warn.written());
}
