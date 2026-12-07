//! Checkpoints (design D6, D7, D8 of checkpoints): writing the committed
//! catalog into Iceberg tables and the catalog file, and restoring it
//! from them when a data directory opens.
//!
//! A checkpoint writes every table that gained rows (or is new) since the
//! last one, then the catalog file; the caller truncates the log. When it
//! fails, the versions it wrote are removed again (`tables.settle` with
//! the catalog's commit) and tables it created lose their directories.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const catalog_file = @import("catalog_file.zig");
const tables = @import("tables.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// Per table id: what the last checkpoint wrote. Locations are owned.
pub const Stored = std.AutoHashMapUnmanaged(u64, tables.Stored);

pub fn freeStored(gpa: std.mem.Allocator, stored: *Stored) void {
    var it = stored.valueIterator();
    while (it.next()) |s| gpa.free(s.location);
    stored.deinit(gpa);
}

/// Where a test stops a checkpoint, as a crash would.
pub const Stop = enum { none, after_tables, after_catalog };

pub const Restored = struct {
    /// Owned by the caller.
    snapshot: *Snapshot,
    max_id: u64,
    next_id: u64,
    /// The last commit the checkpoint holds; 0 without one.
    commit: u64,
};

/// The catalog of the last checkpoint in the data directory `root`
/// (absolute; `dir` open on it), with every table loaded; the empty
/// catalog without a catalog file. Fills `stored`.
pub fn restore(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, root: []const u8, where: []const u8, lists: *types.ListTypes, stored: *Stored, d: *Diagnostic) Error!Restored {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = dir.readFileAlloc(io, catalog_file.file_name, a, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => return .{ .snapshot = try Snapshot.initial(gpa), .max_id = catalog.public_id, .next_id = catalog.public_id + 1, .commit = 0 },
        error.OutOfMemory => return error.OutOfMemory,
        else => return d.fail(.io, "cannot read {s} in \"{s}\": {s}", .{ catalog_file.file_name, where, @errorName(err) }),
    };
    const c = catalog_file.parse(a, text, lists) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Damaged => damagedCatalog(d, where),
    };
    if (c.schemas.len == 0 or c.schemas[0].id != catalog.public_id) return damagedCatalog(d, where);

    const schemas = try a.alloc(*catalog.Schema, c.schemas.len);
    var built: usize = 0;
    defer for (schemas[0..built]) |s| s.release(gpa);
    var max_id: u64 = catalog.public_id;
    for (c.schemas, schemas) |cs, *out| {
        max_id = @max(max_id, cs.id);
        var entries: std.ArrayList(catalog.Entry) = .empty;
        defer {
            for (entries.items) |e| e.release(gpa);
            entries.deinit(a);
        }
        for (cs.entries) |ce| switch (ce) {
            .view => |v| {
                const view = try catalog.View.create(gpa, v.name, v.query, v.columns);
                entries.append(a, .{ .view = view }) catch |err| {
                    view.release(gpa);
                    return err;
                };
            },
            .table => |ct| {
                max_id = @max(max_id, ct.id);
                const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ cs.name, ct.name });
                const columns = try a.alloc(exec.table.Column, ct.columns.len);
                const defaults = try a.alloc(?[]const u8, ct.columns.len);
                for (columns, defaults, ct.columns) |*col, *def, cc| {
                    col.* = .{ .name = cc.name, .type = cc.type, .not_null = cc.not_null };
                    def.* = cc.default;
                }
                const keys = try a.alloc(exec.table.Definition.KeyDefinition, ct.keys.len);
                for (keys, ct.keys) |*k, ck| k.* = .{ .primary = ck.primary, .columns = ck.columns };
                const t = try exec.table.Table.create(gpa, .{ .id = ct.id, .name = ct.name, .columns = columns, .defaults = defaults, .keys = keys });
                defer t.release(gpa);
                t.committed = true;
                const s: tables.Stored = .{ .location = ct.location, .version = ct.version, .rows = ct.rows };
                try tables.settle(gpa, io, root, ct.location, ct.version, c.commit, name, d);
                const v = try tables.load(gpa, io, root, s, t, name, d);
                t.retain();
                entries.append(a, .{ .table = .{ .table = t, .version = v } }) catch |err| {
                    t.release(gpa);
                    v.release(gpa);
                    return err;
                };
                const location = try gpa.dupe(u8, ct.location);
                stored.put(gpa, ct.id, .{ .location = location, .version = ct.version, .rows = ct.rows }) catch |err| {
                    gpa.free(location);
                    return err;
                };
            },
        };
        out.* = try catalog.Schema.create(gpa, cs.id, cs.name, entries.items);
        built += 1;
    }
    return .{
        .snapshot = try Snapshot.create(gpa, schemas),
        .max_id = max_id,
        .next_id = @max(c.next_id, max_id + 1),
        .commit = c.commit,
    };
}

fn damagedCatalog(d: *Diagnostic, where: []const u8) Error {
    return d.failHint(.io, "{s} in \"{s}\" is damaged", .{ catalog_file.file_name, where }, "restore the data directory from a backup", .{});
}

/// A table a checkpoint wrote to, for the rollback.
const Touched = struct {
    location: []const u8,
    name: []const u8,
    /// Null for a table the checkpoint created.
    prev: ?u32,
};

/// Writes `snapshot` as the checkpoint of commit `commit` (D6): the
/// tables, then the catalog file. `after` is the commit of the last
/// checkpoint; `stored` is replaced by what this one wrote, only on
/// success. On failure, what it wrote is removed (D7).
pub fn write(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, root: []const u8, snapshot: *const Snapshot, stored: *Stored, commit: u64, after: u64, next_id: u64, stop: Stop, d: *Diagnostic) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var next: Stored = .empty;
    var ok = false;
    defer if (!ok) freeStored(gpa, &next);
    var touched: std.ArrayList(Touched) = .empty;
    errdefer if (stop == .none) rollBack(gpa, io, root, touched.items, after);

    const schemas = try a.alloc(catalog_file.Schema, snapshot.schemas.len);
    for (snapshot.schemas, schemas) |s, *cs| {
        const entries = try a.alloc(catalog_file.Entry, s.entries.len);
        for (s.entries, entries) |e, *ce| switch (e) {
            .view => |v| ce.* = .{ .view = .{ .name = v.name, .query = v.text, .columns = v.columns } },
            .table => |te| {
                const t = te.table;
                const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ s.name, t.name });
                const prev = stored.get(t.id);
                const location = if (prev) |p| p.location else try catalog_file.tableLocation(a, s.name, t.name, t.id);
                var now: tables.Stored = .{ .location = location, .version = if (prev) |p| p.version else 0, .rows = te.version.rows };
                if (prev == null or prev.?.rows != te.version.rows) {
                    if (prev) |p| try tables.settle(gpa, io, root, location, p.version, after, name, d);
                    try touched.append(a, .{ .location = location, .name = name, .prev = if (prev) |p| p.version else null });
                    now.version = try tables.write(gpa, io, root, location, prev, t, te.version, commit, name, d);
                }
                const owned = try gpa.dupe(u8, location);
                next.put(gpa, t.id, .{ .location = owned, .version = now.version, .rows = now.rows }) catch |err| {
                    gpa.free(owned);
                    return err;
                };
                const columns = try a.alloc(catalog_file.Column, t.columns.len);
                for (columns, t.columns, t.defaults) |*cc, col, def| cc.* = .{ .name = col.name, .type = col.type, .not_null = col.not_null, .default = def };
                const keys = try a.alloc(catalog_file.Key, t.keys.len);
                for (keys, t.keys) |*k, key| k.* = .{ .primary = key.primary, .columns = key.columns };
                ce.* = .{ .table = .{ .id = t.id, .name = t.name, .location = location, .version = now.version, .rows = now.rows, .columns = columns, .keys = keys } };
            },
        };
        cs.* = .{ .id = s.id, .name = s.name, .entries = entries };
    }
    if (stop == .after_tables) return d.fail(.io, "checkpoint stopped after the tables (test)", .{});

    const text = try catalog_file.write(a, .{ .commit = commit, .next_id = next_id, .schemas = schemas });
    writeCatalog(io, dir, text) catch |err| return d.fail(.io, "cannot write {s} in \"{s}\": {s}", .{ catalog_file.file_name, root, @errorName(err) });

    ok = true;
    freeStored(gpa, stored);
    stored.* = next;
}

fn writeCatalog(io: std.Io, dir: std.Io.Dir, text: []const u8) !void {
    {
        var atomic = try dir.createFileAtomic(io, catalog_file.file_name, .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writePositionalAll(io, text, 0);
        try atomic.file.sync(io);
        try atomic.replace(io);
    }
    const self = try dir.openFile(io, ".", .{});
    defer self.close(io);
    try self.sync(io);
}

/// Removes what a failed checkpoint wrote (D7); errors are ignored, as
/// the next open settles the tables again.
fn rollBack(gpa: std.mem.Allocator, io: std.Io, root: []const u8, touched: []const Touched, after: u64) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    for (touched) |t| {
        if (t.prev) |version| {
            tables.settle(gpa, io, root, t.location, version, after, t.name, &d) catch {};
        } else {
            const path = std.fs.path.join(arena_state.allocator(), &.{ root, t.location }) catch continue;
            std.Io.Dir.cwd().deleteTree(io, path) catch {};
        }
    }
}
