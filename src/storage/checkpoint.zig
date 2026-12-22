//! Checkpoints (design D6, D7, D8 of checkpoints): writing the committed
//! catalog into Iceberg tables and the catalog file, and restoring it
//! from them when a data directory opens.
//!
//! A checkpoint writes every table that gained, lost or changed rows (or
//! is new) since the last one, then the catalog file; the caller truncates the log. When it
//! fails, the versions it wrote are removed again (`tables.settle` with
//! the catalog's commit) and tables it created lose their directories.
//! Once the catalog file is written, the segments it wrote are stored in
//! their data files (design D2 of tables-from-files); data files no table
//! version lists any more stay on the `Retired` list while open
//! transactions still read them, and cleanup spares them (D5).
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const catalog_file = @import("catalog_file.zig");
const tables = @import("tables.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Saved = @import("saved.zig").Saved;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// Per table id: what the last checkpoint wrote. Locations are owned.
pub const Stored = std.AutoHashMapUnmanaged(u64, tables.Stored);

pub fn freeStored(gpa: std.mem.Allocator, stored: *Stored) void {
    var it = stored.valueIterator();
    while (it.next()) |s| {
        gpa.free(s.location);
        gpa.free(s.layout);
        tables.releaseFiles(gpa, s.files);
    }
    stored.deinit(gpa);
}

/// Data files that no stored table version lists any more, with the
/// location of their table (owned), each holding one reference (design D5
/// of tables-from-files).
pub const Retired = std.ArrayList(RetiredFile);
pub const RetiredFile = struct { file: *exec.stored.File, location: []const u8 };

pub fn freeRetired(gpa: std.mem.Allocator, retired: *Retired) void {
    for (retired.items) |r| {
        r.file.release(gpa);
        gpa.free(r.location);
    }
    retired.deinit(gpa);
}

/// The names of the data files under `location` that open transactions
/// still read.
fn inUse(a: std.mem.Allocator, retired: *const Retired, location: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (retired.items) |r| {
        if (std.mem.eql(u8, r.location, location)) try names.append(a, std.fs.path.basename(r.file.path));
    }
    return names.items;
}

/// Releases the retired files nothing reads any more, then cleans up what
/// they leave: the table's files when it is still stored (`stored`), its
/// directory when it was dropped and none of its files is in use.
pub fn settleRetired(gpa: std.mem.Allocator, io: std.Io, root: []const u8, stored: *const Stored, retired: *Retired) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var freed: std.StringArrayHashMapUnmanaged(void) = .empty;
    var i: usize = 0;
    while (i < retired.items.len) {
        const r = retired.items[i];
        if (r.file.refs > 1) {
            i += 1;
            continue;
        }
        freed.put(a, a.dupe(u8, r.location) catch return, {}) catch return;
        r.file.release(gpa);
        gpa.free(r.location);
        _ = retired.swapRemove(i);
    }
    for (freed.keys()) |location| {
        const names = inUse(a, retired, location) catch return;
        var it = stored.valueIterator();
        const live = while (it.next()) |st| {
            if (std.mem.eql(u8, st.location, location)) break st;
        } else null;
        if (live) |st| {
            tables.sweep(gpa, io, root, location, st.version, names);
        } else if (names.len == 0) removeTable(a, io, root, location);
    }
}

/// Where a test stops a checkpoint: as a crash would (`after_tables`,
/// `after_catalog`), or as a failure would (`fail_after_tables`, which
/// rolls back).
pub const Stop = enum { none, after_tables, after_catalog, fail_after_tables };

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
pub fn restore(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, root: []const u8, where: []const u8, lists: *types.ListTypes, stored: *Stored, saved: *Saved, users: *Saved, access: *Saved, d: *Diagnostic) Error!Restored {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = dir.readFileAlloc(io, catalog_file.file_name, a, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => {
            // Without a catalog file no table directory is listed: any
            // there are left by a first checkpoint that never finished.
            removeUnlisted(a, io, root, &.empty);
            return .{ .snapshot = try Snapshot.initial(gpa), .max_id = catalog.public_id, .next_id = catalog.public_id + 1, .commit = 0 };
        },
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
                    col.* = .{ .name = cc.name, .type = cc.type, .not_null = cc.not_null, .field_id = cc.field_id };
                    def.* = cc.default;
                }
                const keys = try a.alloc(exec.table.Definition.KeyDefinition, ct.keys.len);
                for (keys, ct.keys) |*k, ck| k.* = .{ .primary = ck.primary, .columns = ck.columns };
                const t = try exec.table.Table.create(gpa, .{ .id = ct.id, .name = ct.name, .columns = columns, .defaults = defaults, .keys = keys, .next_field_id = ct.next_field_id });
                defer t.release(gpa);
                t.committed = true;
                const s: tables.Stored = .{ .location = ct.location, .version = ct.version, .rows = ct.rows };
                try tables.settle(gpa, io, root, ct.location, ct.version, c.commit, name, d);
                tables.sweep(gpa, io, root, ct.location, ct.version, &.{});
                const opened = try tables.open(gpa, io, root, s, t, name, d);
                const v = opened.version;
                t.retain();
                entries.append(a, .{ .table = .{ .table = t, .version = v } }) catch |err| {
                    t.release(gpa);
                    v.release(gpa);
                    tables.releaseFiles(gpa, opened.files);
                    return err;
                };
                const location = gpa.dupe(u8, ct.location) catch |err| {
                    tables.releaseFiles(gpa, opened.files);
                    return err;
                };
                const layout = tables.layoutOf(gpa, v) catch |err| {
                    gpa.free(location);
                    tables.releaseFiles(gpa, opened.files);
                    return err;
                };
                stored.put(gpa, ct.id, .{ .location = location, .version = ct.version, .rows = ct.rows, .layout = layout, .files = opened.files, .shape = tables.shapeOf(t) }) catch |err| {
                    gpa.free(location);
                    gpa.free(layout);
                    tables.releaseFiles(gpa, opened.files);
                    return err;
                };
            },
        };
        out.* = try catalog.Schema.create(gpa, cs.id, cs.name, entries.items);
        built += 1;
    }
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (c.schemas) |cs| for (cs.entries) |ce| switch (ce) {
        .table => |ct| try listed.put(a, ct.location, {}),
        .view => {},
    };
    removeUnlisted(a, io, root, &listed);
    for (c.settings) |st| try saved.put(gpa, st.name, st.value);
    for (c.users) |u| try users.put(gpa, u.name, u.hash);
    for (c.access) |e| try access.put(gpa, e.name, e.value);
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

/// A table a checkpoint wrote to, for the rollback and the sweep.
const Touched = struct {
    location: []const u8,
    name: []const u8,
    /// Null for a table the checkpoint created.
    prev: ?u32,
    /// The version written.
    version: u32 = 0,
};

/// Writes `snapshot` as the checkpoint of commit `commit` (D6): the
/// tables, then the catalog file. `after` is the commit of the last
/// checkpoint; `stored` is replaced by what this one wrote, only on
/// success. On failure, what it wrote is removed (D7).
pub fn write(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, root: []const u8, snapshot: *const Snapshot, stored: *Stored, retired: *Retired, saved: *const Saved, users: *const Saved, access: *const Saved, commit: u64, after: u64, next_id: u64, stop: Stop, writing: exec.writes.Writing, d: *Diagnostic) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var next: Stored = .empty;
    var ok = false;
    defer if (!ok) freeStored(gpa, &next);
    var touched: std.ArrayList(Touched) = .empty;
    // The versions whose segments are stored once the catalog file is
    // written, with their tables' new files.
    var written: std.ArrayList(struct { version: *const exec.table.Version, table: *exec.table.Table, id: u64, from: u64, new_files: usize }) = .empty;
    errdefer if (stop == .none or stop == .fail_after_tables) rollBack(gpa, io, root, touched.items, after);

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
                // Rows of the last checkpoint the table still has first
                // (design D10 of delete-and-update).
                const unchanged = if (prev) |p| tables.unchangedRows(p.layout, te.version) else 0;
                var files: []*exec.stored.File = &.{};
                const shape = tables.shapeOf(t);
                if (prev == null or prev.?.rows != te.version.rows or unchanged != prev.?.rows or prev.?.shape != shape) {
                    if (prev) |p| try tables.settle(gpa, io, root, location, p.version, after, name, d);
                    try touched.append(a, .{ .location = location, .name = name, .prev = if (prev) |p| p.version else null });
                    const w = try tables.write(gpa, io, root, location, prev, unchanged, t, te.version, commit, name, writing, d);
                    defer w.free(gpa);
                    now.version = w.version;
                    touched.items[touched.items.len - 1].version = now.version;
                    files = try newFiles(gpa, io, if (prev) |p| p.files else &.{}, w.kept, w.paths, name, t, d);
                    try written.append(a, .{ .version = te.version, .table = t, .id = t.id, .from = w.from, .new_files = w.paths.len });
                } else if (prev) |p| {
                    files = try gpa.dupe(*exec.stored.File, p.files);
                    for (files) |f| f.retain();
                }
                const owned = gpa.dupe(u8, location) catch |err| {
                    tables.releaseFiles(gpa, files);
                    return err;
                };
                const layout = tables.layoutOf(gpa, te.version) catch |err| {
                    gpa.free(owned);
                    tables.releaseFiles(gpa, files);
                    return err;
                };
                next.put(gpa, t.id, .{ .location = owned, .version = now.version, .rows = now.rows, .layout = layout, .files = files, .shape = shape }) catch |err| {
                    gpa.free(owned);
                    gpa.free(layout);
                    tables.releaseFiles(gpa, files);
                    return err;
                };
                const columns = try a.alloc(catalog_file.Column, t.columns.len);
                for (columns, t.columns, t.defaults) |*cc, col, def| cc.* = .{ .name = col.name, .type = col.type, .not_null = col.not_null, .default = def, .field_id = col.field_id };
                const keys = try a.alloc(catalog_file.Key, t.keys.len);
                for (keys, t.keys) |*k, key| k.* = .{ .primary = key.primary, .columns = key.columns };
                ce.* = .{ .table = .{ .id = t.id, .name = t.name, .location = location, .version = now.version, .rows = now.rows, .columns = columns, .keys = keys, .next_field_id = t.next_field_id } };
            },
        };
        cs.* = .{ .id = s.id, .name = s.name, .entries = entries };
    }
    if (stop == .after_tables or stop == .fail_after_tables) return d.fail(.io, "checkpoint stopped after the tables (test)", .{});

    const settings = try a.alloc(catalog_file.Setting, saved.map.count());
    for (settings, saved.map.keys(), saved.map.values()) |*o, k, v| o.* = .{ .name = k, .value = v };
    const user_list = try a.alloc(catalog_file.User, users.map.count());
    for (user_list, users.map.keys(), users.map.values()) |*o, k, v| o.* = .{ .name = k, .hash = v };
    const access_list = try a.alloc(catalog_file.Setting, access.map.count());
    for (access_list, access.map.keys(), access.map.values()) |*o, k, v| o.* = .{ .name = k, .value = v };
    const text = try catalog_file.write(a, .{ .commit = commit, .next_id = next_id, .schemas = schemas, .settings = settings, .users = user_list, .access = access_list });
    writeCatalog(io, dir, text) catch |err| return d.fail(.io, "cannot write {s} in \"{s}\": {s}", .{ catalog_file.file_name, root, @errorName(err) });

    ok = true;
    // The rows written are read from their files from now on (design D2
    // of tables-from-files).
    for (written.items) |w| {
        const files = next.get(w.id).?.files;
        tables.storeSegments(gpa, w.version, w.from, files[files.len - w.new_files ..]);
        // Their keys are no longer held (design D1 of keys-from-files).
        exec.table.indexHeld(gpa, w.table, w.version);
    }
    // Files the new versions no longer list are retired; nothing that can
    // fail comes after the catalog file, so a file that cannot be put on
    // the list is just released (only cleanup then misses it).
    var it = stored.iterator();
    while (it.next()) |e| {
        const listed: []const *exec.stored.File = if (next.get(e.key_ptr.*)) |n| n.files else &.{};
        for (e.value_ptr.files) |f| {
            if (std.mem.indexOfScalar(*exec.stored.File, listed, f) != null) continue;
            f.retain();
            const location = gpa.dupe(u8, e.value_ptr.location) catch {
                f.release(gpa);
                continue;
            };
            retired.append(gpa, .{ .file = f, .location = location }) catch {
                f.release(gpa);
                gpa.free(location);
            };
        }
    }
    const old_stored = stored.*;
    stored.* = next;
    // The catalog file is written: what it no longer needs can go
    // (design D4, D5 of table-file-cleanup), but files in use stay.
    for (touched.items) |t| tables.sweep(gpa, io, root, t.location, t.version, inUse(a, retired, t.location) catch &.{});
    var old_it = old_stored.iterator();
    while (old_it.next()) |e| {
        if (next.contains(e.key_ptr.*)) continue;
        const names = inUse(a, retired, e.value_ptr.location) catch continue;
        if (names.len == 0) removeTable(a, io, root, e.value_ptr.location);
    }
    var old = old_stored;
    freeStored(gpa, &old);
    settleRetired(gpa, io, root, stored, retired);
}

/// The data files of a table after a checkpoint wrote it: those of its
/// old ones that `kept` names (retained, in order), then the new ones at
/// `paths`.
fn newFiles(gpa: std.mem.Allocator, io: std.Io, old: []const *exec.stored.File, kept_at: []const usize, paths: []const []const u8, name: []const u8, t: *const exec.table.Table, d: *Diagnostic) Error![]*exec.stored.File {
    const files = try gpa.alloc(*exec.stored.File, kept_at.len + paths.len);
    const kept = files[0..kept_at.len];
    for (kept, kept_at) |*k, i| k.* = old[i];
    var opened: usize = 0;
    errdefer {
        for (files[kept.len..][0..opened]) |f| f.release(gpa);
        gpa.free(files);
    }
    if (paths.len > 0) {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const declared = try t.columnTypes(a);
        const read_types = try tables.readTypes(a, t);
        const field_ids = try t.fieldIds(a);
        for (paths) |p| {
            files[kept.len + opened] = try exec.stored.File.open(gpa, io, p, name, declared, read_types, field_ids, d);
            opened += 1;
        }
    }
    for (kept) |f| f.retain();
    return files;
}

/// Deletes a table's directory, and its schema's directory if that is
/// left empty. Errors are ignored: the next opening tries again.
fn removeTable(a: std.mem.Allocator, io: std.Io, root: []const u8, location: []const u8) void {
    const path = std.fs.path.join(a, &.{ root, location }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, path) catch return;
    const schema_dir = std.fs.path.dirname(path) orelse return;
    cwd.deleteDir(io, schema_dir) catch {};
}

/// Deletes every entry under `tables/` that is no table the catalog file
/// lists (`listed`, locations relative to the data directory), and
/// schema directories left empty (design D5 of table-file-cleanup).
fn removeUnlisted(a: std.mem.Allocator, io: std.Io, root: []const u8, listed: *const std.StringHashMapUnmanaged(void)) void {
    const cwd = std.Io.Dir.cwd();
    const tables_path = std.fs.path.join(a, &.{ root, "tables" }) catch return;
    var td = cwd.openDir(io, tables_path, .{ .iterate = true }) catch return;
    defer td.close(io);
    var schemas: std.ArrayList([]const u8) = .empty;
    var it = td.iterate();
    while (it.next(io) catch return) |entry| {
        const name = a.dupe(u8, entry.name) catch return;
        if (entry.kind == .directory) {
            schemas.append(a, name) catch return;
        } else {
            td.deleteFile(io, name) catch {};
        }
    }
    for (schemas.items) |schema| {
        var sd = td.openDir(io, schema, .{ .iterate = true }) catch continue;
        defer sd.close(io);
        var doomed: std.ArrayList([]const u8) = .empty;
        var sit = sd.iterate();
        while (sit.next(io) catch break) |entry| {
            const location = std.fmt.allocPrint(a, "tables/{s}/{s}", .{ schema, entry.name }) catch return;
            if (!listed.contains(location)) doomed.append(a, a.dupe(u8, entry.name) catch return) catch return;
        }
        for (doomed.items) |name| sd.deleteTree(io, name) catch {};
        td.deleteDir(io, schema) catch {};
    }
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
            tables.settle(gpa, io, root, t.location, version, after, t.name, &d) catch continue;
            tables.sweep(gpa, io, root, t.location, version, &.{});
        } else {
            const path = std.fs.path.join(arena_state.allocator(), &.{ root, t.location }) catch continue;
            std.Io.Dir.cwd().deleteTree(io, path) catch {};
        }
    }
}
