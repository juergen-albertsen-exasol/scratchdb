//! Replay of the write-ahead log at startup (design D8 of data-directory):
//! every complete record, in order, is applied to a snapshot that starts
//! as the empty catalog. Schemas and views go through the snapshot
//! builders the DDL uses; tables are created with their logged identity
//! and marked committed; rows go through the insert sink, which refills a
//! partly filled last segment and adds the keys to the table's indexes.
//! A rewrite (design D8 of delete-and-update) builds the table's next
//! version from runs of its rows and new rows, then rebuilds its keys.
//! Rows of load files (design D4 of streaming-loads) become stored
//! segments over the files, each opened once; the table's keys are
//! rebuilt over them.
//!
//! Whatever does not fit is damage: an unknown tag, a length beyond the
//! payload, an identity or name that names nothing (or is taken), a
//! duplicate key, a commit number out of order. A torn tail ends the
//! replay; the caller cuts the file back to `Replayed.end`.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const encoding = @import("../exec.zig").encoding;
const changes = @import("changes.zig");
const log_mod = @import("log.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Table = exec.table.Table;
const Diagnostic = types.Diagnostic;
const Decoder = encoding.Decoder;
const Saved = @import("saved.zig").Saved;
const tables = @import("tables.zig");
const loads_mod = @import("loads.zig");
const batch_size = exec.vector.batch_size;

pub const Replayed = struct {
    /// Owned by the caller.
    snapshot: *Snapshot,
    /// One more than the largest schema or table identity.
    next_id: u64,
    next_commit: u64,
    /// The end of the last complete record.
    end: u64,
    /// Whether a torn record follows `end`.
    torn: bool,
    /// The load files the replayed records reference, one reference each
    /// (owned by the caller).
    loads: std.ArrayList(*exec.stored.File) = .empty,
};

/// Where replay starts: the catalog of the last checkpoint (design D10 of
/// checkpoints), or the empty catalog.
pub const Start = struct {
    /// Owned by replay from the call on (released on failure).
    snapshot: *Snapshot,
    /// The largest schema or table identity in `snapshot`.
    max_id: u64 = catalog.public_id,
    /// The last commit `snapshot` holds; the log's records up to it are
    /// skipped.
    after: u64 = 0,
    /// The saved settings, which `setting` changes update (design D4 of
    /// settings).
    saved: ?*Saved = null,
    /// The users, which `user` changes update (design D4 of
    /// users-and-sign-in).
    users: ?*Saved = null,
    /// The access entries, which `access` changes update (design D14 of
    /// privileges-and-roles).
    access: ?*Saved = null,
    /// The data directory (absolute), whose `loads/` holds load files.
    root: []const u8 = "",
};

/// Replays the log `file` of `size` bytes onto `start`. `where` names the
/// data directory in messages. Fails with `io` when the log is damaged.
pub fn replay(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, size: u64, lists: *types.ListTypes, where: []const u8, start_at: Start, d: *Diagnostic) error{ Sql, OutOfMemory }!Replayed {
    var st: State = .{ .gpa = gpa, .lists = lists, .snap = start_at.snapshot, .max_id = start_at.max_id, .scratch = .init(gpa), .saved = start_at.saved, .users = start_at.users, .access = start_at.access, .root = start_at.root, .io = io, .d = d };
    defer st.scratch.deinit();
    errdefer st.snap.release(gpa);
    errdefer {
        for (st.loads.items) |f| f.release(gpa);
        st.loads.deinit(gpa);
    }
    const buffer = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(buffer);
    var records: log_mod.Records = .{ .io = io, .file = file, .size = size, .buffer = buffer };
    if (records.checkHeader() catch |err| return failRead(d, where, err)) |problem| {
        return damaged(d, where, 0, problem);
    }
    const after = start_at.after;
    // The number the next record must have; unknown at the first record
    // after a checkpoint (the log may still hold the commits it took).
    var expected: ?u64 = if (after == 0) 1 else null;
    var next_commit: u64 = after + 1;
    while (true) {
        const start = records.pos;
        switch (records.next() catch |err| return failRead(d, where, err)) {
            .end => break,
            .torn => return .{ .snapshot = st.snap, .next_id = st.max_id + 1, .next_commit = next_commit, .end = start, .torn = true, .loads = st.loads },
            .damaged => |why| return damaged(d, where, start, why),
            .record => |rec| {
                var reader = file.reader(io, buffer);
                reader.seekTo(rec.at) catch |err| return failRead(d, where, err);
                var dec: Decoder = .{ .r = &reader.interface, .remaining = rec.len };
                const n = dec.int(u64) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.ReadFailed => failRead(d, where, reader.err orelse error.InputOutput),
                    error.Damaged => damaged(d, where, start, "cannot be decoded"),
                };
                if (expected) |e| {
                    if (n != e) return damaged(d, where, start, "is out of order");
                } else if (n == 0 or n > after + 1) return damaged(d, where, start, "is out of order");
                expected = n + 1;
                // Held by the checkpoint already.
                if (n <= after) continue;
                st.record(&dec) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    // Reading a checkpointed table's rows failed (`d` says why).
                    error.Sql => error.Sql,
                    error.ReadFailed => failRead(d, where, reader.err orelse error.InputOutput),
                    error.Damaged => damaged(d, where, start, st.why),
                };
                next_commit = n + 1;
            },
        }
    }
    return .{ .snapshot = st.snap, .next_id = st.max_id + 1, .next_commit = next_commit, .end = records.pos, .torn = false, .loads = st.loads };
}

fn damaged(d: *Diagnostic, where: []const u8, at: u64, why: []const u8) error{ Sql, OutOfMemory } {
    return d.failHint(.io, "{s} in \"{s}\" is damaged: the record at byte {d} {s}", .{ log_mod.file_name, where, at, why }, "restore the data directory from a backup", .{});
}

fn failRead(d: *Diagnostic, where: []const u8, err: anyerror) error{ Sql, OutOfMemory } {
    return d.fail(.io, "cannot read {s} in \"{s}\": {s}", .{ log_mod.file_name, where, @errorName(err) });
}

const State = struct {
    gpa: std.mem.Allocator,
    lists: *types.ListTypes,
    snap: *Snapshot,
    max_id: u64 = catalog.public_id,
    /// Decoded rows of one chunk.
    scratch: std.heap.ArenaAllocator,
    /// What made the last record damaged.
    why: []const u8 = "cannot be decoded",
    saved: ?*Saved = null,
    users: ?*Saved = null,
    access: ?*Saved = null,
    /// For failures to read the rows of stored segments.
    d: *Diagnostic,
    root: []const u8 = "",
    io: std.Io,
    /// The load files opened so far.
    loads: std.ArrayList(*exec.stored.File) = .empty,
    /// The tables the current record dropped, for its `alter_table`
    /// changes (design D7 of alter-table); one reference each.
    dropped: std.ArrayList(catalog.TableEntry) = .empty,

    const Error = Decoder.Error || error{Sql};

    fn bad(st: *State, why: []const u8) Error {
        st.why = why;
        return error.Damaged;
    }

    /// The rest of a record after its commit number.
    fn record(st: *State, dec: *Decoder) Error!void {
        st.why = "cannot be decoded";
        // A change takes at least its tag and an identity.
        const n = try dec.count(u32, 9);
        defer st.releaseDropped();
        for (0..n) |_| try st.change(dec);
        if (dec.remaining != 0) return st.bad("has bytes after its last change");
    }

    fn releaseDropped(st: *State) void {
        for (st.dropped.items) |e| {
            e.version.release(st.gpa);
            e.table.release(st.gpa);
        }
        st.dropped.deinit(st.gpa);
        st.dropped = .empty;
    }

    /// `snap` replaced by `next` (owned).
    fn set(st: *State, next: *Snapshot) void {
        st.snap.release(st.gpa);
        st.snap = next;
    }

    fn seen(st: *State, id: u64) void {
        st.max_id = @max(st.max_id, id);
    }

    fn schema(st: *State, id: u64) Error!*catalog.Schema {
        return st.snap.schemaById(id) orelse st.bad("names a schema that does not exist");
    }

    fn change(st: *State, dec: *Decoder) Error!void {
        const gpa = st.gpa;
        const a = st.scratch.allocator();
        defer _ = st.scratch.reset(.retain_capacity);
        const tag = std.enums.fromInt(changes.Tag, try dec.int(u8)) orelse return st.bad("holds an unknown change");
        switch (tag) {
            .create_schema => {
                const id = try dec.int(u64);
                const name = try dec.string(a);
                if (st.snap.schemaById(id) != null or st.snap.schema(name) != null) return st.bad("creates a schema that exists");
                const s = try catalog.Schema.create(gpa, id, name, &.{});
                defer s.release(gpa);
                st.set(try st.snap.with(gpa, id, s));
                st.seen(id);
            },
            .drop_schema => {
                const id = try dec.int(u64);
                if (id == catalog.public_id) return st.bad("drops the schema public");
                _ = try st.schema(id);
                st.set(try st.snap.with(gpa, id, null));
            },
            .create_table => try st.createTable(dec, a),
            .alter_table => try st.alterTable(dec, a),
            .create_view => {
                const s = try st.schema(try dec.int(u64));
                const name = try dec.string(a);
                const text = try dec.string(a);
                const names = try a.alloc([]const u8, try dec.count(u32, 4));
                for (names) |*c| c.* = try dec.string(a);
                if (s.find(name) != null) return st.bad("creates a view whose name is taken");
                const v = try catalog.View.create(gpa, name, text, names);
                defer v.release(gpa);
                st.set(try st.snap.withEntry(gpa, s.id, v.name, .{ .view = v }));
            },
            .drop_entry => {
                const s = try st.schema(try dec.int(u64));
                const name = try dec.string(a);
                const e = s.find(name) orelse return st.bad("drops a table or view that does not exist");
                if (e == .table) {
                    try st.dropped.ensureUnusedCapacity(gpa, 1);
                    e.table.table.retain();
                    e.table.version.retain();
                    st.dropped.appendAssumeCapacity(e.table);
                }
                st.set(try st.snap.withEntry(gpa, s.id, e.name(), null));
            },
            .insert => try st.insert(dec, a),
            .load => try st.load(dec, a),
            .rewrite => try st.rewrite(dec, a),
            .setting => {
                const name = try dec.string(a);
                const value = if (try dec.boolean()) try dec.string(a) else null;
                if (st.saved) |saved| try saved.put(gpa, name, value);
            },
            .user => {
                const name = try dec.string(a);
                const hash = if (try dec.boolean()) try dec.string(a) else null;
                if (st.users) |users| try users.put(gpa, name, hash);
            },
            .access => {
                const key = try dec.string(a);
                const value = if (try dec.boolean()) try dec.string(a) else null;
                if (st.access) |access| try access.put(gpa, key, value);
            },
        }
    }

    fn createTable(st: *State, dec: *Decoder, a: std.mem.Allocator) Error!void {
        const gpa = st.gpa;
        const s = try st.schema(try dec.int(u64));
        const id = try dec.int(u64);
        const name = try dec.string(a);
        // A column takes at least a name length, a type, two flags.
        const columns = try a.alloc(exec.table.Column, try dec.count(u32, 7));
        const defaults = try a.alloc(?[]const u8, columns.len);
        for (columns, defaults) |*c, *default| {
            c.name = try dec.string(a);
            c.type = try dec.sqlType(st.lists);
            c.not_null = try dec.boolean();
            c.field_id = 0;
            default.* = if (try dec.boolean()) try dec.string(a) else null;
        }
        const keys = try a.alloc(exec.table.Definition.KeyDefinition, try dec.count(u32, 5));
        for (keys) |*k| {
            k.primary = try dec.boolean();
            const cols = try a.alloc(u16, try dec.count(u32, 2));
            if (cols.len == 0) return st.bad("holds a key without columns");
            for (cols) |*c| {
                c.* = try dec.int(u16);
                if (c.* >= columns.len) return st.bad("holds a key column that does not exist");
            }
            k.columns = cols;
        }
        if (s.find(name) != null) return st.bad("creates a table whose name is taken");
        if (st.findTable(id) != null) return st.bad("creates a table whose identity is taken");
        const t = try Table.create(gpa, .{ .id = id, .name = name, .columns = columns, .defaults = defaults, .keys = keys });
        defer t.release(gpa);
        t.committed = true;
        const empty = try exec.table.Version.create(gpa, &.{});
        defer empty.release(gpa);
        st.set(try st.snap.withEntry(gpa, s.id, t.name, .{ .table = .{ .table = t, .version = empty } }));
        st.seen(id);
    }

    /// A table's new definition (design D7 of alter-table): the table of
    /// its identity, dropped earlier in the record or still in the
    /// snapshot, replaced under the new name, with its rows or empty.
    fn alterTable(st: *State, dec: *Decoder, a: std.mem.Allocator) Error!void {
        const gpa = st.gpa;
        const s = try st.schema(try dec.int(u64));
        const id = try dec.int(u64);
        const name = try dec.string(a);
        // A column takes at least a name length, a type, two flags and a
        // field id.
        const columns = try a.alloc(exec.table.Column, try dec.count(u32, 11));
        const defaults = try a.alloc(?[]const u8, columns.len);
        for (columns, defaults) |*c, *default| {
            c.name = try dec.string(a);
            c.type = try dec.sqlType(st.lists);
            c.not_null = try dec.boolean();
            default.* = if (try dec.boolean()) try dec.string(a) else null;
            c.field_id = try dec.int(u32);
            if (c.field_id == 0) return st.bad("holds a column without a field id");
        }
        const next_field_id = try dec.int(u32);
        for (columns) |c| if (c.field_id >= next_field_id) return st.bad("holds a field id beyond its table's next");
        const keys = try a.alloc(exec.table.Definition.KeyDefinition, try dec.count(u32, 5));
        for (keys) |*k| {
            k.primary = try dec.boolean();
            const cols = try a.alloc(u16, try dec.count(u32, 2));
            if (cols.len == 0) return st.bad("holds a key without columns");
            for (cols) |*c| {
                c.* = try dec.int(u16);
                if (c.* >= columns.len) return st.bad("holds a key column that does not exist");
            }
            k.columns = cols;
        }
        const keep_rows = try dec.boolean();
        // The old table: dropped in this record, or still listed.
        var old: ?catalog.TableEntry = null;
        for (st.dropped.items, 0..) |e, i| if (e.table.id == id) {
            old = e;
            _ = st.dropped.swapRemove(i);
            break;
        };
        if (old == null) {
            const found = st.findTable(id) orelse return st.bad("alters a table that does not exist");
            if (found.schema != s.id) return st.bad("alters a table of another schema");
            found.entry.table.retain();
            found.entry.version.retain();
            old = found.entry;
            st.set(try st.snap.withEntry(gpa, s.id, found.entry.table.name, null));
        }
        const before = old.?;
        defer {
            before.version.release(gpa);
            before.table.release(gpa);
        }
        if (keep_rows) {
            if (before.table.columns.len != columns.len) return st.bad("keeps the rows of a table of other columns");
            for (before.table.columns, columns) |o, c| if (o.field_id != c.field_id) return st.bad("keeps the rows of a table of other columns");
        }
        if (s.find(name) != null) return st.bad("alters a table into a name that is taken");
        const t = try Table.create(gpa, .{ .id = id, .name = name, .columns = columns, .defaults = defaults, .keys = keys, .next_field_id = next_field_id });
        defer t.release(gpa);
        t.committed = true;
        const v = if (keep_rows) before.version else try exec.table.Version.create(gpa, &.{});
        defer if (!keep_rows) v.release(gpa);
        // Keys of held rows; stored rows are probed (design D1 of
        // keys-from-files).
        if (t.keys.len > 0 and v.rows > 0) {
            const indexes = try a.alloc(exec.hash.GroupTable, t.keys.len);
            if (try exec.table.buildKeys(gpa, t, v, indexes, st.d) != null) return st.bad("breaks a constraint of its table");
            for (t.keys, indexes) |*k, *index| {
                std.mem.swap(exec.hash.GroupTable, &k.index, index);
                index.deinit();
            }
        }
        st.set(try st.snap.withEntry(gpa, s.id, t.name, .{ .table = .{ .table = t, .version = v } }));
        st.seen(id);
    }

    const Found = struct { schema: u64, entry: catalog.TableEntry };

    fn findTable(st: *State, id: u64) ?Found {
        for (st.snap.schemas) |s| {
            for (s.entries) |e| if (e == .table and e.table.table.id == id) return .{ .schema = s.id, .entry = e.table };
        }
        return null;
    }

    fn rewrite(st: *State, dec: *Decoder, a: std.mem.Allocator) Error!void {
        const gpa = st.gpa;
        const found = st.findTable(try dec.int(u64)) orelse return st.bad("rewrites a table that does not exist");
        const t = found.entry.table;
        const old = found.entry.version;
        const column_types = try t.columnTypes(a);
        var rw = exec.table.Rewrite.init(gpa, column_types, st.d);
        defer rw.deinit();
        var chunk_arena = std.heap.ArenaAllocator.init(gpa);
        defer chunk_arena.deinit();
        // A run takes at least its kind and a count.
        const n = try dec.count(u32, 9);
        for (0..n) |_| switch (try dec.int(u8)) {
            0 => {
                const first = try dec.int(u64);
                const count = try dec.int(u64);
                if (count == 0 or first > old.rows or count > old.rows - first) return st.bad("keeps rows its table does not have");
                try rw.keep(old, first, count);
            },
            1 => {
                var rows = try dec.int(u64);
                if (rows == 0) return st.bad("adds no rows");
                while (rows > 0) {
                    defer _ = chunk_arena.reset(.retain_capacity);
                    const batch = try dec.chunk(chunk_arena.allocator(), column_types, @intCast(@min(rows, batch_size)));
                    if (batch.len == 0) return st.bad("holds an empty chunk");
                    for (t.columns, batch.columns) |c, *v| {
                        if (!c.not_null) continue;
                        for (0..batch.len) |r| if (!v.isValid(@intCast(r))) return st.bad("breaks a constraint of its table");
                    }
                    try rw.copy(batch.columns, 0, batch.len);
                    rows -= batch.len;
                }
            },
            2 => {
                const f = try st.loadFile(dec, a, found.schema, t);
                const first = try dec.int(u64);
                const count = try dec.int(u64);
                if (count == 0 or first > f.rows or count > f.rows - first) return st.bad("loads rows its file does not have");
                var row = first;
                while (row < first + count) {
                    const len: u32 = @intCast(@min(first + count - row, batch_size));
                    const seg = try exec.table.Segment.createStored(gpa, f, row, len);
                    defer seg.release(gpa);
                    try rw.share(seg);
                    row += len;
                }
            },
            3 => {
                // A bit per row of an old segment: the rows kept (design
                // D4 of deletion-vectors).
                const first = try dec.int(u64);
                const count = try dec.int(u32);
                const bits = try dec.string(a);
                if (count == 0 or first > old.rows or count > old.rows - first or bits.len != (@as(usize, count) + 7) / 8) return st.bad("keeps rows its table does not have");
                var k: u32 = 0;
                while (k < count) {
                    if (bits[k / 8] >> @intCast(k % 8) & 1 == 0) {
                        k += 1;
                        continue;
                    }
                    var end = k + 1;
                    while (end < count and bits[end / 8] >> @intCast(end % 8) & 1 == 1) end += 1;
                    try rw.keep(old, first + k, end - k);
                    k = end;
                }
            },
            else => return st.bad("holds an unknown run"),
        };
        const v = try rw.finish();
        defer v.release(gpa);
        if (t.keys.len > 0) {
            const indexes = try a.alloc(exec.hash.GroupTable, t.keys.len);
            if (try exec.table.buildKeys(gpa, t, v, indexes, st.d) != null) return st.bad("breaks a constraint of its table");
            for (t.keys, indexes) |*k, *index| {
                std.mem.swap(exec.hash.GroupTable, &k.index, index);
                index.deinit();
            }
        }
        st.set(try st.snap.withEntry(gpa, found.schema, t.name, .{ .table = .{ .table = t, .version = v } }));
    }

    /// The load file a record references (design D4 of streaming-loads),
    /// opened at its first reference, for table `t` of schema `schema`.
    fn loadFile(st: *State, dec: *Decoder, a: std.mem.Allocator, schema_id: u64, t: *const Table) Error!*exec.stored.File {
        const ref = try changes.readFileRef(dec, a);
        if (ref.name.len == 0 or std.mem.indexOfAny(u8, ref.name, "/\\") != null or std.mem.eql(u8, ref.name, "..") or std.mem.eql(u8, ref.name, ".")) return st.bad("names a load file outside loads/");
        if (ref.summaries.len != t.columns.len) return st.bad("references a load file of other columns");
        for (st.loads.items) |f| {
            if (std.mem.eql(u8, std.fs.path.basename(f.path), ref.name)) return f;
        }
        const s = try st.schema(schema_id);
        const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ s.name, t.name });
        const path = try std.fs.path.join(a, &.{ st.root, loads_mod.dir_name, ref.name });
        try st.loads.ensureUnusedCapacity(st.gpa, 1);
        const f = try exec.stored.File.open(st.gpa, st.io, path, name, try t.columnTypes(a), try tables.readTypes(a, t), try t.fieldIds(a), st.d);
        // Replay never deletes a file the log names; the directory lets
        // them go once it holds them.
        f.setLoad(ref.summaries) catch |err| {
            f.release(st.gpa);
            return err;
        };
        f.load.?.delete = false;
        st.loads.appendAssumeCapacity(f);
        return f;
    }

    /// Rows of a load file appended to a table.
    fn load(st: *State, dec: *Decoder, a: std.mem.Allocator) Error!void {
        const gpa = st.gpa;
        const found = st.findTable(try dec.int(u64)) orelse return st.bad("loads into a table that does not exist");
        const t = found.entry.table;
        const f = try st.loadFile(dec, a, found.schema, t);
        const first = try dec.int(u64);
        const count = try dec.int(u64);
        if (count == 0 or first > f.rows or count > f.rows - first) return st.bad("loads rows its file does not have");
        var built: exec.table.Built = .{};
        defer built.deinit(gpa);
        var row = first;
        while (row < first + count) {
            const len: u32 = @intCast(@min(first + count - row, batch_size));
            try built.segments.ensureUnusedCapacity(gpa, 1);
            built.segments.appendAssumeCapacity(try exec.table.Segment.createStored(gpa, f, row, len));
            row += len;
        }
        built.rows = count;
        const v = try exec.table.extend(gpa, found.entry.version, &built);
        defer v.release(gpa);
        // Stored rows add no keys to the indexes (design D1 of
        // keys-from-files).
        st.set(try st.snap.withEntry(gpa, found.schema, t.name, .{ .table = .{ .table = t, .version = v } }));
    }

    fn insert(st: *State, dec: *Decoder, a: std.mem.Allocator) Error!void {
        const gpa = st.gpa;
        const found = st.findTable(try dec.int(u64)) orelse return st.bad("inserts into a table that does not exist");
        const t = found.entry.table;
        var rows = try dec.int(u64);
        if (rows == 0) return st.bad("inserts no rows");
        const column_types = try t.columnTypes(a);
        var ins = try exec.insert.Insert.begin(gpa, t, found.entry.version, null);
        defer ins.deinit();
        errdefer ins.undoKeys();
        var chunk_arena = std.heap.ArenaAllocator.init(gpa);
        defer chunk_arena.deinit();
        var d: Diagnostic = .{ .arena = a };
        while (rows > 0) {
            defer _ = chunk_arena.reset(.retain_capacity);
            const batch = try dec.chunk(chunk_arena.allocator(), column_types, @intCast(@min(rows, batch_size)));
            if (batch.len == 0) return st.bad("holds an empty chunk");
            ins.add(&batch, &d) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                // A duplicate key or a NULL in a NOT NULL column.
                error.Sql => st.bad("breaks a constraint of its table"),
            };
            rows -= batch.len;
        }
        const v = try ins.finish();
        defer v.release(gpa);
        st.set(try st.snap.withEntry(gpa, found.schema, t.name, .{ .table = .{ .table = t, .version = v } }));
    }
};
