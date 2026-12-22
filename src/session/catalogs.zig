//! Catalogs of a database (design D5 of attach): the main catalog
//! `scratchdb` and the data directories `ATTACH` adds. Each has its own
//! committed snapshot, identities and, optionally, data directory (lock,
//! write-ahead log, checkpoints).
//!
//! Attached catalogs are reference counted: the database holds one
//! reference until `DETACH`, every transaction that used the catalog one
//! more, so a transaction keeps reading a catalog detached under it. The
//! main catalog lives inside the `Database` and is never freed by its
//! count.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const storage = @import("../storage.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Diagnostic = types.Diagnostic;

pub const Catalog = struct {
    refs: u32 = 1,
    /// As given at `ATTACH` (owned for attached catalogs).
    name: []const u8,
    /// Whether `release` frees the catalog when its count reaches 0
    /// (attached catalogs).
    heap: bool = false,
    /// The last committed snapshot; made on first use.
    current: ?*Snapshot = null,
    /// The next identity of a schema or table (design D9 of attach).
    next_id: u64 = catalog.public_id + 1,
    /// The data directory, if the catalog has one.
    directory: ?*storage.Directory = null,
    /// Set by `DETACH`: commits into the catalog fail (design D6).
    detached: bool = false,
    /// The access store without a data directory (design D14 of
    /// privileges-and-roles); with one, `directory.access`.
    memory_access: storage.saved.Saved = .{},

    /// An attached catalog named `name` (copied) over an opened data
    /// directory.
    pub fn attach(gpa: std.mem.Allocator, name: []const u8, opened: storage.Directory.Opened) error{OutOfMemory}!*Catalog {
        const c = try gpa.create(Catalog);
        errdefer gpa.destroy(c);
        c.* = .{
            .name = try gpa.dupe(u8, name),
            .heap = true,
            .current = opened.snapshot,
            .next_id = opened.next_id,
            .directory = opened.directory,
        };
        return c;
    }

    pub fn retain(c: *Catalog) void {
        c.refs += 1;
    }

    /// Drops a reference; an attached catalog is freed with its last one
    /// (its directory closed by then: `detach` or `deinit`).
    pub fn release(c: *Catalog, gpa: std.mem.Allocator) void {
        c.refs -= 1;
        if (c.refs > 0 or !c.heap) return;
        std.debug.assert(c.directory == null);
        if (c.current) |s| s.release(gpa);
        c.memory_access.deinit(gpa);
        gpa.free(c.name);
        gpa.destroy(c);
    }

    /// Frees what the main catalog holds (`Database.deinit`).
    pub fn deinitMain(c: *Catalog, gpa: std.mem.Allocator) void {
        if (c.directory) |dir| dir.close();
        c.directory = null;
        if (c.current) |s| s.release(gpa);
        c.current = null;
        c.memory_access.deinit(gpa);
    }

    /// The current snapshot, made on first use. Under the database's lock.
    pub fn snapshot(c: *Catalog, gpa: std.mem.Allocator) error{OutOfMemory}!*Snapshot {
        if (c.current == null) c.current = try Snapshot.initial(gpa);
        return c.current.?;
    }

    /// Writes a checkpoint (design D6 of checkpoints); nothing without a
    /// data directory.
    pub fn checkpoint(c: *Catalog, gpa: std.mem.Allocator, writing: exec.writes.Writing, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        const dir = c.directory orelse return;
        try dir.checkpoint(try c.snapshot(gpa), c.next_id, writing, d);
    }

    /// A checkpoint whose failure is ignored: after a commit, which is
    /// durable already, at `DETACH` and at close.
    pub fn checkpointQuietly(c: *Catalog, gpa: std.mem.Allocator, writing: exec.writes.Writing) void {
        const dir = c.directory orelse return;
        const current = c.current orelse return;
        if (!dir.pending()) return;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var d: Diagnostic = .{ .arena = arena_state.allocator() };
        dir.checkpoint(current, c.next_id, writing, &d) catch {};
    }

    /// Closes the data directory (releasing its lock) and marks the
    /// catalog detached; the caller drops the database's reference.
    pub fn detach(c: *Catalog, gpa: std.mem.Allocator, writing: exec.writes.Writing, checkpoint_first: bool) void {
        if (checkpoint_first) c.checkpointQuietly(gpa, writing);
        if (c.directory) |dir| dir.close();
        c.directory = null;
        c.detached = true;
    }
};

/// The name `ATTACH 'path'` gives without `AS`: the path's last
/// component, trailing slashes ignored (design D1 of attach).
pub fn defaultName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return std.fs.path.basename(trimmed);
}

test "the name of an attached directory" {
    try std.testing.expectEqualStrings("sales", defaultName("data/sales"));
    try std.testing.expectEqualStrings("sales", defaultName("data/sales//"));
    try std.testing.expectEqualStrings("x", defaultName("x"));
    try std.testing.expectEqualStrings("", defaultName("/"));
}
