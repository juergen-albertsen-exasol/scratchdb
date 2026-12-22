//! A data directory (design D2, D3 of data-directory):
//!
//! ```
//! <data-dir>/
//!   scratchdb.format   "scratchdb data directory\nformat 2\n"
//!   scratchdb.lock     the holder's process id, locked while open
//!   scratchdb.wal      the write-ahead log: commits after the last checkpoint
//!   scratchdb.catalog  the last checkpoint (design D3 of checkpoints)
//!   tables/<schema>/<table>-<id>/   Iceberg tables
//!   loads/<hex>.parquet  load files of large inserts (design D3 of streaming-loads)
//! ```
//!
//! `Directory.open` creates a missing directory (with its parents), sets up
//! an empty one, refuses one that is not empty and has no marker (before
//! writing anything), takes the lock (`flock`, held by the open file and
//! released by `close` or by the process ending in any way), checks the
//! format version (upgrading format 1, design D2 of checkpoints), restores
//! the last checkpoint and replays the log after it. `checkpoint` writes
//! the committed catalog into the tables and the catalog file and
//! truncates the log. The marker is written last during
//! setup, so a directory with a marker is set up completely; a setup cut
//! off before it leaves only `scratchdb.lock` and `scratchdb.wal`, which
//! the next open sets up again.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const log_mod = @import("log.zig");
const replay_mod = @import("replay.zig");
const changes = @import("changes.zig");
const checkpoint_mod = @import("checkpoint.zig");
const loads_mod = @import("loads.zig");
const Saved = @import("saved.zig").Saved;
const Diagnostic = types.Diagnostic;
const Snapshot = exec.catalog.Snapshot;

pub const format_file = "scratchdb.format";
pub const lock_file = "scratchdb.lock";
/// The directory format this binary writes and reads.
pub const format_version: u32 = 2;
const marker_prefix = "scratchdb data directory\nformat ";
/// The data directory's config file (`session/config.zig` reads it).
const config_file = "scratchdb.toml";

/// An access entry to set (a value) or drop (null) (design D14 of
/// privileges-and-roles).
pub const AccessPair = struct { key: []const u8, value: ?[]const u8 };

pub const Directory = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The path as given, for messages.
    where: []const u8,
    /// The absolute path (the setting `data_dir`).
    path: []const u8,
    dir: std.Io.Dir,
    /// Open and locked while the directory is open.
    lock: std.Io.File,
    log: log_mod.Log,
    /// What the last checkpoint wrote, per table id.
    stored: checkpoint_mod.Stored = .empty,
    /// Data files no stored version lists that open transactions may still
    /// read (design D5 of tables-from-files).
    retired: checkpoint_mod.Retired = .empty,
    /// The last commit the last checkpoint holds (0: none yet).
    checkpointed: u64 = 0,
    /// For tests only: stop the next checkpoint as a crash would.
    stop: checkpoint_mod.Stop = .none,
    /// The saved database-wide settings (design D4 of settings).
    saved: Saved = .{},
    /// The users: names and password hashes (PHC strings), design D4 of
    /// users-and-sign-in.
    users: Saved = .{},
    /// The access entries of the catalog: roles, memberships, admins,
    /// owners and grants (design D14 of privileges-and-roles).
    access: Saved = .{},
    /// The load files the log references, one reference each (design D3
    /// of streaming-loads): kept until a checkpoint has taken their rows.
    loads: std.ArrayList(*exec.stored.File) = .empty,

    pub const Opened = struct {
        directory: *Directory,
        /// The replayed catalog, owned by the caller.
        snapshot: *Snapshot,
        next_id: u64,
    };

    /// Opens (or sets up) the data directory `path` and replays its log.
    /// Memory comes from `gpa`; list types are interned in `lists`.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, lists: *types.ListTypes, d: *Diagnostic) error{ Sql, OutOfMemory }!Opened {
        const cwd = std.Io.Dir.cwd();
        // 1. The directory, created with its parents.
        cwd.createDirPath(io, path) catch |err| return failOpen(d, path, err);
        var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| return failOpen(d, path, err);
        errdefer dir.close(io);

        // 2. Not ours: refused before anything is written.
        if (!try exists(dir, io, format_file, path, d)) try checkEmpty(dir, io, path, d);

        // 3. The lock.
        const lock = dir.createFile(io, lock_file, .{ .read = true, .truncate = false }) catch |err| return failOpen(d, path, err);
        errdefer lock.close(io);
        const locked = lock.tryLock(io, .exclusive) catch |err| return failOpen(d, path, err);
        if (!locked) return inUse(io, lock, path, d);
        writePid(io, lock) catch |err| return failOpen(d, path, err);

        // 4. Under the lock: set up, if nobody has meanwhile.
        if (!try exists(dir, io, format_file, path, d)) setUp(dir, io) catch |err| return failOpen(d, path, err);

        // 5. The format.
        if (try checkFormat(dir, io, path, d) == 1) upgrade(dir, io) catch |err| return failOpen(d, path, err);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs_len = dir.realPath(io, &path_buf) catch |err| return failOpen(d, path, err);
        const root = path_buf[0..abs_len];

        // The last checkpoint, then the log after it.
        var stored: checkpoint_mod.Stored = .empty;
        errdefer checkpoint_mod.freeStored(gpa, &stored);
        var saved: Saved = .{};
        errdefer saved.deinit(gpa);
        var users: Saved = .{};
        errdefer users.deinit(gpa);
        var access: Saved = .{};
        errdefer access.deinit(gpa);
        const restored = try checkpoint_mod.restore(gpa, io, dir, root, path, lists, &stored, &saved, &users, &access, d);
        const wal = dir.openFile(io, log_mod.file_name, .{ .mode = .read_write }) catch |err| {
            restored.snapshot.release(gpa);
            return failOpen(d, path, err);
        };
        errdefer wal.close(io);
        const size = wal.length(io) catch |err| {
            restored.snapshot.release(gpa);
            return failOpen(d, path, err);
        };
        var replayed = try replay_mod.replay(gpa, io, wal, size, lists, path, .{ .snapshot = restored.snapshot, .max_id = restored.max_id, .after = restored.commit, .saved = &saved, .users = &users, .access = &access, .root = root }, d);
        errdefer replayed.snapshot.release(gpa);
        errdefer releaseLoads(gpa, &replayed.loads);
        // Load files no record references were left by a crash.
        removeUnreferenced(gpa, io, root, replayed.loads.items);
        if (replayed.torn) {
            // The commit was never acknowledged: cut it off.
            wal.setLength(io, replayed.end) catch |err| return failOpen(d, path, err);
            wal.sync(io) catch |err| return failOpen(d, path, err);
        }

        const self = try gpa.create(Directory);
        errdefer gpa.destroy(self);
        const where = try gpa.dupe(u8, path);
        errdefer gpa.free(where);
        const abs = try gpa.dupe(u8, root);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .where = where,
            .path = abs,
            .dir = dir,
            .lock = lock,
            .log = .{ .io = io, .file = wal, .where = where, .end = replayed.end, .next_commit = replayed.next_commit },
            .stored = stored,
            .checkpointed = restored.commit,
            .saved = saved,
            .users = users,
            .access = access,
            .loads = replayed.loads,
        };
        for (self.loads.items) |f| f.load.?.delete = true;
        return .{ .directory = self, .snapshot = replayed.snapshot, .next_id = @max(replayed.next_id, restored.next_id) };
    }

    /// Whether the log holds commits the last checkpoint does not.
    pub fn pending(self: *const Directory) bool {
        return self.log.end > log_mod.header_len;
    }

    /// Writes a checkpoint of `snapshot`, the committed catalog (design
    /// D6 of checkpoints), and truncates the log. Nothing when the log
    /// holds no commit. `next_id` is the database's next identity.
    /// Retired data files nothing reads any more are cleaned up first,
    /// also when there is nothing to write.
    /// Data files are written as `writing` says (design D4 of
    /// parallel-writes).
    pub fn checkpoint(self: *Directory, snapshot: *const Snapshot, next_id: u64, writing: exec.writes.Writing, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        checkpoint_mod.settleRetired(self.gpa, self.io, self.path, &self.stored, &self.retired);
        if (!self.pending()) return;
        if (self.log.broken) return d.failHint(.io, "cannot write a checkpoint in \"{s}\": an earlier write of {s} failed and could not be undone", .{ self.where, log_mod.file_name }, "open the database again", .{});
        const last = self.log.next_commit - 1;
        const stop = self.stop;
        self.stop = .none;
        try checkpoint_mod.write(self.gpa, self.io, self.dir, self.path, snapshot, &self.stored, &self.retired, &self.saved, &self.users, &self.access, last, self.checkpointed, next_id, stop, writing, d);
        self.checkpointed = last;
        // The tables hold the loaded rows now: a load file goes when no
        // open transaction reads it (design D3 of streaming-loads).
        for (self.loads.items) |f| f.release(self.gpa);
        self.loads.clearRetainingCapacity();
        if (stop == .after_catalog) return d.fail(.io, "checkpoint stopped before truncating the log (test)", .{});
        try self.log.truncate(d);
    }

    /// Closes the log and releases the lock.
    pub fn close(self: *Directory) void {
        const gpa = self.gpa;
        const io = self.io;
        self.log.file.close(io);
        // The log still names them.
        for (self.loads.items) |f| f.load.?.delete = false;
        releaseLoads(gpa, &self.loads);
        checkpoint_mod.freeStored(gpa, &self.stored);
        checkpoint_mod.freeRetired(gpa, &self.retired);
        self.saved.deinit(gpa);
        self.users.deinit(gpa);
        self.access.deinit(gpa);
        self.lock.close(io);
        self.dir.close(io);
        gpa.free(self.path);
        gpa.free(self.where);
        gpa.destroy(self);
    }

    /// Saves a database-wide setting (`value`), or drops it (null): one
    /// log record, durable when this returns (design D4 of settings). On
    /// failure nothing is saved.
    pub fn saveSetting(self: *Directory, gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        // Everything allocated first: once the record is durable, the
        // change must not fail.
        const prepared = try self.saved.prepare(gpa, name, value);
        self.log.append(gpa, &.{.{ .setting = .{ .name = name, .value = value } }}, d) catch |err| {
            prepared.discard(gpa);
            return err;
        };
        self.saved.apply(gpa, prepared);
    }

    /// Saves a user's password hash, or drops the user (null): one log
    /// record, durable when this returns (design D4 of
    /// users-and-sign-in). On failure nothing changes.
    pub fn saveUser(self: *Directory, gpa: std.mem.Allocator, name: []const u8, hash: ?[]const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        const prepared = try self.users.prepare(gpa, name, hash);
        self.log.append(gpa, &.{.{ .user = .{ .name = name, .hash = hash } }}, d) catch |err| {
            prepared.discard(gpa);
            return err;
        };
        self.users.apply(gpa, prepared);
    }

    /// Sets or drops access entries (design D14 of privileges-and-roles):
    /// one log record, durable when this returns. On failure nothing
    /// changes.
    pub fn saveAccess(self: *Directory, gpa: std.mem.Allocator, pairs: []const AccessPair, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        if (pairs.len == 0) return;
        const list = try gpa.alloc(changes.Change, pairs.len);
        defer gpa.free(list);
        for (list, pairs) |*o, p| o.* = .{ .access = .{ .key = p.key, .value = p.value } };
        const prepared = try self.prepareAccess(gpa, pairs);
        defer gpa.free(prepared);
        self.log.append(gpa, list, d) catch |err| {
            for (prepared) |p| p.discard(gpa);
            return err;
        };
        for (prepared) |p| self.access.apply(gpa, p);
    }

    fn prepareAccess(self: *Directory, gpa: std.mem.Allocator, pairs: []const AccessPair) error{OutOfMemory}![]Saved.Prepared {
        try self.access.map.ensureUnusedCapacity(gpa, pairs.len);
        const prepared = try gpa.alloc(Saved.Prepared, pairs.len);
        var n: usize = 0;
        errdefer {
            for (prepared[0..n]) |p| p.discard(gpa);
            gpa.free(prepared);
        }
        for (pairs) |p| {
            prepared[n] = try self.access.prepare(gpa, p.key, p.value);
            n += 1;
        }
        return prepared;
    }

    /// Writes the changes from `old` to `next` to the log as one commit
    /// (design D7), with `access` entries set in the same record (owners
    /// of new objects, entries of dropped ones; design D15 of
    /// privileges-and-roles); nothing when nothing changed.
    pub fn commit(self: *Directory, gpa: std.mem.Allocator, old: *const Snapshot, next: *const Snapshot, access: []const AccessPair, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        const computed = try changes.compute(gpa, old, next);
        defer changes.free(gpa, computed);
        const list = if (access.len == 0) computed else blk: {
            const all = try gpa.alloc(changes.Change, computed.len + access.len);
            @memcpy(all[0..computed.len], computed);
            for (all[computed.len..], access) |*o, p| o.* = .{ .access = .{ .key = p.key, .value = p.value } };
            break :blk all;
        };
        defer if (access.len > 0) gpa.free(list);
        if (list.len == 0) return;
        const prepared = try self.prepareAccess(gpa, access);
        defer gpa.free(prepared);
        var applied = false;
        defer if (!applied) for (prepared) |p| p.discard(gpa);
        // A durable record never names a file a crash could lose (design
        // D4 of streaming-loads): the files are synced, their names too.
        const files = try changes.loadFiles(gpa, list);
        defer gpa.free(files);
        if (files.len > 0) {
            const loads_path = try std.fs.path.join(gpa, &.{ self.path, loads_mod.dir_name });
            defer gpa.free(loads_path);
            try loads_mod.syncDir(self.io, loads_path, d);
        }
        try self.loads.ensureUnusedCapacity(gpa, files.len);
        try self.log.append(gpa, list, d);
        applied = true;
        for (prepared) |p| self.access.apply(gpa, p);
        for (files) |f| {
            if (std.mem.indexOfScalar(*exec.stored.File, self.loads.items, f) != null) continue;
            f.retain();
            self.loads.appendAssumeCapacity(f);
        }
    }
};

fn releaseLoads(gpa: std.mem.Allocator, list: *std.ArrayList(*exec.stored.File)) void {
    for (list.items) |f| f.release(gpa);
    list.deinit(gpa);
}

/// Deletes every entry of `loads/` that is none of `referenced` (design
/// D3 of streaming-loads). Errors are ignored: the next opening tries
/// again.
fn removeUnreferenced(gpa: std.mem.Allocator, io: std.Io, root: []const u8, referenced: []const *exec.stored.File) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const path = std.fs.path.join(a, &.{ root, loads_mod.dir_name }) catch return;
    var ld = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer ld.close(io);
    var doomed: std.ArrayList([]const u8) = .empty;
    var it = ld.iterate();
    while (it.next(io) catch return) |entry| {
        const kept = for (referenced) |f| {
            if (std.mem.eql(u8, std.fs.path.basename(f.path), entry.name)) break true;
        } else false;
        if (!kept) doomed.append(a, a.dupe(u8, entry.name) catch return) catch return;
    }
    for (doomed.items) |name| ld.deleteTree(io, name) catch {};
}

fn exists(dir: std.Io.Dir, io: std.Io, name: []const u8, path: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!bool {
    dir.access(io, name, .{}) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => failOpen(d, path, err),
    };
    return true;
}

/// Without a marker, the directory may hold only what a setup cut off
/// before the marker leaves.
fn checkEmpty(dir: std.Io.Dir, io: std.Io, path: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    var it = dir.iterate();
    while (it.next(io) catch |err| return failOpen(d, path, err)) |entry| {
        if (std.mem.eql(u8, entry.name, lock_file) or std.mem.eql(u8, entry.name, log_mod.file_name)) continue;
        // The config file a user writes before the first start (design D3
        // of config-file).
        if (std.mem.eql(u8, entry.name, config_file)) continue;
        return d.failHint(.io, "\"{s}\" is not a scratchdb data directory: it is not empty and has no {s}", .{ path, format_file }, "use an empty or new directory", .{});
    }
}

/// The holder's process id, read back from the lock file.
/// The holder is often a running `scratchdb serve`, which the CLI reaches
/// as a client (persistence spec, "One process per data directory").
const in_use_hint = "only one process (and one database) may open a data directory; if it is a running scratchdb serve, connect to it with scratchdb --connect grpc://127.0.0.1:<port>";

fn inUse(io: std.Io, lock: std.Io.File, path: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory } {
    var buf: [32]u8 = undefined;
    const n = lock.readPositionalAll(io, &buf, 0) catch 0;
    const text = std.mem.trim(u8, buf[0..n], " \n");
    // Empty when the holder has only just locked it.
    if (std.fmt.parseInt(u64, text, 10)) |pid| {
        return d.failHint(.io, "data directory \"{s}\" is in use by process {d}", .{ path, pid }, in_use_hint, .{});
    } else |_| {}
    return d.failHint(.io, "data directory \"{s}\" is in use by another process", .{path}, in_use_hint, .{});
}

fn writePid(io: std.Io, lock: std.Io.File) !void {
    try lock.setLength(io, 0);
    var buf: [24]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}\n", .{processId()});
    try lock.writePositionalAll(io, text, 0);
}

fn processId() i64 {
    // Every release target links libc.
    if (builtin.link_libc and builtin.os.tag != .windows) return std.c.getpid();
    return 0;
}

/// Writes an empty log and then the marker, and syncs the directory.
fn setUp(dir: std.Io.Dir, io: std.Io) !void {
    {
        const wal = try dir.createFile(io, log_mod.file_name, .{ .truncate = true });
        defer wal.close(io);
        const header = log_mod.fileHeader();
        try wal.writePositionalAll(io, &header, 0);
        try wal.sync(io);
    }
    {
        var atomic = try dir.createFileAtomic(io, format_file, .{});
        defer atomic.deinit(io);
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, marker_prefix ++ "{d}\n", .{format_version});
        try atomic.file.writePositionalAll(io, text, 0);
        try atomic.file.sync(io);
        try atomic.link(io);
    }
    // New names are durable once their directory is synced.
    const self = try dir.openFile(io, ".", .{});
    defer self.close(io);
    try self.sync(io);
}

/// Rewrites the marker of a format-1 directory as format 2 (design D2 of
/// checkpoints): format 1 is format 2 without a checkpoint.
fn upgrade(dir: std.Io.Dir, io: std.Io) !void {
    {
        var atomic = try dir.createFileAtomic(io, format_file, .{ .replace = true });
        defer atomic.deinit(io);
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, marker_prefix ++ "{d}\n", .{format_version});
        try atomic.file.writePositionalAll(io, text, 0);
        try atomic.file.sync(io);
        try atomic.replace(io);
    }
    const self = try dir.openFile(io, ".", .{});
    defer self.close(io);
    try self.sync(io);
}

/// The directory's format version, which this binary reads.
fn checkFormat(dir: std.Io.Dir, io: std.Io, path: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!u32 {
    var buf: [256]u8 = undefined;
    const file = dir.openFile(io, format_file, .{}) catch |err| return failOpen(d, path, err);
    defer file.close(io);
    const n = file.readPositionalAll(io, &buf, 0) catch |err| return failOpen(d, path, err);
    const text = buf[0..n];
    const version: ?u32 = if (std.mem.startsWith(u8, text, marker_prefix))
        std.fmt.parseInt(u32, std.mem.trimEnd(u8, text[marker_prefix.len..], "\n"), 10) catch null
    else
        null;
    const v = version orelse return d.fail(.io, "{s} in \"{s}\" is damaged", .{ format_file, path });
    if (v > format_version) return d.failHint(.io, "data directory \"{s}\" has format {d}, newer than this scratchdb's format {d}", .{ path, v, format_version }, "use a newer scratchdb", .{});
    if (v < 1) return d.fail(.io, "data directory \"{s}\" has format {d}, older than this scratchdb's format {d}", .{ path, v, format_version });
    return v;
}

fn failOpen(d: *Diagnostic, path: []const u8, err: anyerror) error{ Sql, OutOfMemory } {
    const reason = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotDir, error.PathAlreadyExists => "it is not a directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.ReadOnlyFileSystem => "read-only file system",
        error.NoSpaceLeft => "no space left on the device",
        error.FileLocksUnsupported => "the file system does not support locks",
        else => @errorName(err),
    };
    return d.fail(.io, "cannot open data directory \"{s}\": {s}", .{ path, reason });
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

/// A temporary directory and a database-like holder of one opened
/// directory.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    lists: types.ListTypes,
    d: Diagnostic,

    fn init(f: *Fixture) void {
        f.tmp = testing.tmpDir(.{ .iterate = true });
        f.arena_state = .init(testing.allocator);
        f.lists = .init(testing.allocator, testing.io);
        f.d = .{ .arena = f.arena_state.allocator() };
    }

    fn deinit(f: *Fixture) void {
        f.lists.deinit();
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    fn path(f: *Fixture, name: []const u8) []const u8 {
        return std.fmt.allocPrint(f.arena_state.allocator(), ".zig-cache/tmp/{s}/{s}", .{ f.tmp.sub_path, name }) catch @panic("OOM"); // test helper
    }

    fn open(f: *Fixture, name: []const u8) !Directory.Opened {
        return Directory.open(testing.allocator, testing.io, f.path(name), &f.lists, &f.d);
    }

    fn expectFailure(f: *Fixture, name: []const u8, fragments: []const []const u8) !void {
        if (f.open(name)) |opened| {
            opened.snapshot.release(testing.allocator);
            opened.directory.close();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Sql, err);
        try testing.expectEqual(types.Category.io, f.d.category);
        for (fragments) |fragment| {
            if (std.mem.indexOf(u8, f.d.message, fragment) == null) {
                std.debug.print("{s}: no \"{s}\"\n", .{ f.d.message, fragment });
                return error.TestUnexpectedResult;
            }
        }
    }

    /// The names in `name`, sorted and joined by spaces.
    fn listing(f: *Fixture, name: []const u8) ![]const u8 {
        const a = f.arena_state.allocator();
        var dir = try f.tmp.dir.openDir(testing.io, name, .{ .iterate = true });
        defer dir.close(testing.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(testing.io)) |e| try names.append(a, try a.dupe(u8, e.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        return std.mem.join(a, " ", names.items);
    }
};

fn closeOpened(opened: Directory.Opened) void {
    opened.snapshot.release(testing.allocator);
    opened.directory.close();
}

test "A new directory, set up; an interrupted setup; open again after closing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const opened = try f.open("a/b/db");
    try testing.expect(std.fs.path.isAbsolute(opened.directory.path));
    try testing.expect(std.mem.endsWith(u8, opened.directory.path, "/a/b/db"));
    closeOpened(opened);
    try testing.expectEqualStrings("scratchdb.format scratchdb.lock scratchdb.wal", try f.listing("a/b/db"));
    closeOpened(try f.open("a/b/db"));

    // A setup cut off before the marker.
    try f.tmp.dir.createDirPath(testing.io, "half");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "half/scratchdb.lock", .data = "" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "half/scratchdb.wal", .data = "SDB" });
    closeOpened(try f.open("half"));
    try testing.expectEqualStrings("scratchdb.format scratchdb.lock scratchdb.wal", try f.listing("half"));
}

test "A directory with only its config file is new" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "c");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "c/" ++ config_file, .data = "TimeZone = \"UTC\"\n" });
    closeOpened(try f.open("c"));
    try testing.expectEqualStrings("scratchdb.format scratchdb.lock scratchdb.toml scratchdb.wal", try f.listing("c"));
}

test "A directory that is not scratchdb's, a newer format, a file instead of a directory" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "f");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "f/notes.txt", .data = "mine" });
    try f.expectFailure("f", &.{ f.path("f"), "not a scratchdb data directory" });
    try testing.expectEqualStrings("notes.txt", try f.listing("f"));

    closeOpened(try f.open("new"));
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "new/scratchdb.format", .data = "scratchdb data directory\nformat 999\n" });
    try f.expectFailure("new", &.{ f.path("new"), "newer" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "new/scratchdb.format", .data = "what" });
    try f.expectFailure("new", &.{ "scratchdb.format", "damaged" });

    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "plain", .data = "x" });
    try f.expectFailure("plain", &.{f.path("plain")});
    try f.expectFailure("plain/below", &.{f.path("plain/below")});
}

test "A second open fails, naming the process" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const first = try f.open("d");
    defer closeOpened(first);
    const before = try f.tmp.dir.readFileAlloc(testing.io, "d/scratchdb.lock", f.arena_state.allocator(), .unlimited);
    var pid_buf: [24]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buf, "process {d}", .{processId()});
    try f.expectFailure("d", &.{ f.path("d"), "in use", pid });
    try testing.expect(std.mem.indexOf(u8, f.d.hint.?, "scratchdb --connect") != null);
    try testing.expectEqualStrings(before, try f.tmp.dir.readFileAlloc(testing.io, "d/scratchdb.lock", f.arena_state.allocator(), .unlimited));
}
