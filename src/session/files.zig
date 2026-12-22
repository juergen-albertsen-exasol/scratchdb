//! The file-access policy for users who are not admins (privileges spec,
//! "File access directories", "Paths under an allowed directory",
//! "Database files stay protected"; design D12, D13 of file-access): the
//! directories of `file_read_directories` and `file_write_directories`,
//! the directories of the database itself, and the check of one path.
//! Paths are compared by whole components, first as written (made
//! absolute, `.` and `..` resolved), then in their real form, every
//! symbolic link followed.
const std = @import("std");

pub const Mode = enum { read, write };

pub const Verdict = enum { allowed, outside, protected };

/// A directory in both forms: as stored (absolute, normalized) and real;
/// null when it does not exist or cannot be resolved.
pub const Dir = struct {
    lexical: []const u8,
    real: ?[]const u8,
};

pub const Policy = struct {
    io: std.Io,
    /// The process's working directory, which relative paths are taken
    /// against.
    cwd: []const u8,
    read: []const Dir,
    write: []const Dir,
    /// Data directories and the temporary directory.
    protected: []const Dir,

    /// Resolves the directories once, in `a` (the statement's arena).
    pub fn init(a: std.mem.Allocator, io: std.Io, read: []const []const u8, write: []const []const u8, protected: []const []const u8) error{OutOfMemory}!Policy {
        const cwd = std.process.currentPathAlloc(io, a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Without a working directory relative paths resolve against
            // `/`, and only absolute allowed directories match.
            else => "/",
        };
        return .{
            .io = io,
            .cwd = cwd,
            .read = try dirs(a, io, cwd, read),
            .write = try dirs(a, io, cwd, write),
            .protected = try dirs(a, io, cwd, protected),
        };
    }

    fn dirs(a: std.mem.Allocator, io: std.Io, cwd: []const u8, paths: []const []const u8) error{OutOfMemory}![]const Dir {
        const out = try a.alloc(Dir, paths.len);
        for (out, paths) |*o, p| {
            const lexical = try std.fs.path.resolve(a, &.{ cwd, p });
            o.* = .{ .lexical = lexical, .real = try realOf(a, io, lexical) };
        }
        return out;
    }

    /// Whether a statement of a user who is not an admin may read or
    /// write `path` (design D13): refused as written before the file
    /// system is asked about `path`, then in its real form.
    pub fn check(p: *const Policy, a: std.mem.Allocator, path: []const u8, mode: Mode) error{OutOfMemory}!Verdict {
        const allowed = if (mode == .read) p.read else p.write;
        const lexical = try std.fs.path.resolve(a, &.{ p.cwd, path });
        if (inAny(p.protected, lexical)) return .protected;
        if (!inAny(allowed, lexical)) return .outside;
        const real = try realOf(a, p.io, lexical) orelse return .outside;
        if (inAny(p.protected, real)) return .protected;
        for (allowed) |d| {
            if (d.real) |r| if (under(r, real)) return .allowed;
        }
        return .outside;
    }
};

/// Whether `path` is under one of `list`'s directories, in either form.
fn inAny(list: []const Dir, path: []const u8) bool {
    for (list) |d| {
        if (under(d.lexical, path)) return true;
        if (d.real) |r| if (under(r, path)) return true;
    }
    return false;
}

/// Whether the absolute, normalized `path` is `dir` or below it, by whole
/// components (`/data` does not contain `/data2`).
pub fn under(dir: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    if (dir.len > 0 and dir[dir.len - 1] == '/') return true;
    return path[dir.len] == '/';
}

/// The real form of the absolute `path`: every symbolic link followed.
/// A path that does not exist resolves through its longest existing
/// ancestor, the rest appended; a dangling symbolic link on the way is
/// followed to where it points, so writing through it is checked where
/// the file would be created. Null when resolving fails otherwise, or
/// after 40 links (a refusal).
pub fn realOf(a: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    var full = path;
    var head = full;
    var links: u32 = 0;
    while (true) {
        if (cwd.realPathFileAlloc(io, head, a)) |real| {
            if (head.len == full.len) return real;
            return try std.fs.path.join(a, &.{ real, full[head.len + 1 ..] });
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                if (cwd.readLink(io, head, &buf)) |n| {
                    // A dangling link: continue at its target.
                    links += 1;
                    if (links > 40) return null;
                    const parent = std.fs.path.dirname(head) orelse "/";
                    const target = try std.fs.path.resolve(a, &.{ parent, buf[0..n] });
                    full = if (head.len == full.len) target else try std.fs.path.join(a, &.{ target, full[head.len + 1 ..] });
                    head = full;
                    continue;
                } else |_| {}
                const parent = std.fs.path.dirname(head) orelse return null;
                if (parent.len == head.len) return null;
                head = parent;
            },
            else => return null,
        }
    }
}

const testing = std.testing;

test "under compares whole components" {
    try testing.expect(under("/data", "/data"));
    try testing.expect(under("/data", "/data/x/y"));
    try testing.expect(!under("/data", "/data2/x"));
    try testing.expect(!under("/data/x", "/data"));
    try testing.expect(under("/", "/anything"));
}

/// A temporary directory with its real path.
const Tmp = struct {
    tmp: testing.TmpDir,
    root: [:0]const u8,

    fn init() !Tmp {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(t: *Tmp) void {
        testing.allocator.free(t.root);
        t.tmp.cleanup();
    }

    fn path(t: *const Tmp, a: std.mem.Allocator, sub: []const u8) ![]const u8 {
        return std.fs.path.join(a, &.{ t.root, sub });
    }
};

test "real paths of missing files resolve through their directory" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.tmp.dir.createDirPath(testing.io, "real");
    try t.tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });
    const missing = (try realOf(a, testing.io, try t.path(a, "link/new/x.csv"))).?;
    try testing.expectEqualStrings(try t.path(a, "real/new/x.csv"), missing);
}

test "symbolic links are followed" {
    var t = try Tmp.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = t.tmp.dir;
    try dir.createDirPath(testing.io, "open");
    try dir.createDirPath(testing.io, "closed");
    try dir.createDirPath(testing.io, "real");
    try dir.writeFile(testing.io, .{ .sub_path = "closed/secret.parquet", .data = "x" });
    try dir.writeFile(testing.io, .{ .sub_path = "open/own.parquet", .data = "x" });
    try dir.writeFile(testing.io, .{ .sub_path = "real/p.parquet", .data = "x" });
    try dir.symLink(testing.io, "../closed/secret.parquet", "open/l.parquet", .{});
    try dir.symLink(testing.io, "own.parquet", "open/in.parquet", .{});
    try dir.symLink(testing.io, "../closed", "open/sub", .{ .is_directory = true });
    try dir.symLink(testing.io, "real", "link", .{ .is_directory = true });
    try dir.symLink(testing.io, "../../elsewhere.csv", "open/out.csv", .{});

    const p = try Policy.init(a, testing.io, &.{ try t.path(a, "open"), try t.path(a, "link") }, &.{try t.path(a, "open")}, &.{try t.path(a, "open/db")});
    // A link out of an allowed directory, and one inside it.
    try testing.expectEqual(.outside, try p.check(a, try t.path(a, "open/l.parquet"), .read));
    try testing.expectEqual(.allowed, try p.check(a, try t.path(a, "open/in.parquet"), .read));
    // A missing file behind a directory link out.
    try testing.expectEqual(.outside, try p.check(a, try t.path(a, "open/sub/missing.parquet"), .read));
    // An allowed directory that is a link: both spellings of its files.
    try testing.expectEqual(.allowed, try p.check(a, try t.path(a, "link/p.parquet"), .read));
    try testing.expectEqual(.allowed, try p.check(a, try t.path(a, "real/p.parquet"), .read));
    // `..` and whole components.
    try testing.expectEqual(.outside, try p.check(a, try t.path(a, "open/../closed/secret.parquet"), .read));
    try testing.expectEqual(.outside, try p.check(a, try t.path(a, "opener/x"), .read));
    // A COPY target: new, and an existing link out.
    try testing.expectEqual(.allowed, try p.check(a, try t.path(a, "open/new.csv"), .write));
    try testing.expectEqual(.outside, try p.check(a, try t.path(a, "open/out.csv"), .write));
    try testing.expectEqual(.outside, try p.check(a, try t.path(a, "link/new.csv"), .write));
    // A protected directory under an allowed one.
    try testing.expectEqual(.protected, try p.check(a, try t.path(a, "open/db/tables/x.parquet"), .read));
}

test "relative paths and nothing allowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try Policy.init(a, testing.io, &.{"testdata"}, &.{}, &.{});
    try testing.expectEqual(.allowed, try p.check(a, "testdata/people.parquet", .read));
    try testing.expectEqual(.allowed, try p.check(a, "testdata/missing.parquet", .read));
    try testing.expectEqual(.outside, try p.check(a, "testdata/../build.zig", .read));
    try testing.expectEqual(.outside, try p.check(a, "/nonexistent-dir/x.parquet", .read));
    try testing.expectEqual(.outside, try p.check(a, "testdata/x.csv", .write));
}
