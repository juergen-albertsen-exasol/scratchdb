//! An Iceberg table in a directory (step 10.1, table format spike): its
//! metadata files `metadata/v<N>.metadata.json` (format version 3 since
//! change deletion-vectors, which also reads 1 and 2), a
//! `version-hint.text` naming the newest, manifests and manifest lists in
//! `metadata/`, data files in `data/`. Opening reads the newest metadata
//! file, the current snapshot's manifest list and its manifests. A commit
//! writes new manifests, a manifest list and the next metadata file; the
//! metadata file is created only if no other writer created it first (a
//! hard link that fails on an existing name), which is the atomic swap.
//! A commit that lost that race opens the newest version, checks that its
//! change still applies there (files it removes still live, nothing else
//! changed under a replace) and tries again; otherwise it fails with
//! category `conflict`. Unpartitioned tables only. Deletion vectors
//! (design D6 of deletion-vectors) are read and written; other delete
//! files are refused.
const std = @import("std");
const types = @import("../types.zig");
const avro = @import("avro.zig");
const manifest = @import("manifest.zig");
const schema_mod = @import("schema.zig");
const dv = @import("dv.zig");

const Diagnostic = types.Diagnostic;
pub const Schema = schema_mod.Schema;
pub const Column = schema_mod.Column;

pub const Error = error{ Sql, OutOfMemory };

/// A live data file of the current snapshot.
pub const DataFile = struct {
    /// The path as the manifest has it, and as the file system sees it.
    location: []const u8,
    path: []const u8,
    record_count: i64,
    size: i64,
    /// The data sequence number of the snapshot that added the file.
    sequence_number: i64 = 0,
    /// The file's deletion vector, if it has one.
    dv: ?Dv = null,

    /// The rows no deletion vector deletes.
    pub fn liveRows(f: DataFile) i64 {
        return f.record_count - if (f.dv) |v| v.cardinality else 0;
    }
};

/// A deletion vector: a blob of a Puffin file.
pub const Dv = struct {
    /// The Puffin file's path as the manifest has it, and as the file
    /// system sees it.
    location: []const u8,
    path: []const u8,
    offset: i64,
    size: i64,
    cardinality: i64,
};

/// A deletion vector a commit adds, in a Puffin file written by the
/// caller: for the data file `referenced` (as `DataFile.location`).
pub const NewDv = struct {
    referenced: []const u8,
    path: []const u8,
    /// The Puffin file's size.
    file_size: i64,
    offset: i64,
    size: i64,
    cardinality: i64,
};

/// A data file a commit adds, written by the caller.
pub const NewFile = struct {
    path: []const u8,
    record_count: i64,
    size: i64,
    columns: []const manifest.ColumnStats,
};

pub const Operation = enum { append, overwrite, delete };

pub const Change = struct {
    operation: Operation,
    add: []const NewFile = &.{},
    /// Paths (as `DataFile.location`) of files the change removes; their
    /// deletion vectors go with them.
    remove: []const []const u8 = &.{},
    /// New deletion vectors, each replacing its data file's current one.
    deletes: []const NewDv = &.{},
    /// A replace: the files in `remove` must be all the table has.
    remove_all: bool = false,
    /// A new schema: its columns with their ids (from `assignIds`, or
    /// given, as `ALTER TABLE` keeps them; design D8 of alter-table).
    schema: ?[]const Column = null,
    /// Table properties set (added or replaced) by the change.
    properties: []const Property = &.{},
    /// False for a change of the schema or properties alone: a new
    /// metadata version without a new snapshot (`add`, `remove` and
    /// `deletes` must be empty).
    snapshot: bool = true,
    /// More fields of the snapshot's summary.
    summary: []const Property = &.{},
    /// When another writer created the next version first: try again on
    /// the newest version (true), or fail with category `conflict`
    /// without retrying (false).
    retry: bool = true,
    /// Keep only this many snapshots (the newest, the new one included)
    /// in the new metadata, and `keep_snapshots - 1` metadata-log
    /// entries; null keeps all.
    keep_snapshots: ?usize = null,
};

/// A table property or a snapshot summary field.
pub const Property = struct { key: []const u8, value: []const u8 };

/// The most attempts a commit makes when others commit meanwhile.
const max_attempts = 16;
const max_metadata_bytes = 256 << 20;

pub const Table = struct {
    arena_state: std.heap.ArenaAllocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The table's directory (absolute); null when opened by a metadata
    /// file, which is read-only.
    dir: ?[]const u8,
    /// N of `v<N>.metadata.json`; 0 when opened by a metadata file.
    version: u32,
    metadata_path: []const u8,
    meta: std.json.ObjectMap,
    schema: Schema,
    files: []const DataFile,
    /// The current snapshot's manifests and their entries.
    manifests: []const manifest.ManifestFile,
    entries: []const []const manifest.Entry,
    schemas: manifest.Schemas,
    /// The metadata's `location`, when the table was opened from a
    /// directory somewhere else (moved or copied): locations under it are
    /// read under `dir` instead.
    moved_from: ?[]const u8 = null,

    /// The local path of a location of the table's metadata.
    fn resolve(t: *Table, location: []const u8) error{OutOfMemory}![]const u8 {
        const path = localPath(location);
        const old = t.moved_from orelse return path;
        if (path.len > old.len and std.mem.startsWith(u8, path, old) and path[old.len] == '/') {
            return std.fmt.allocPrint(t.arena(), "{s}{s}", .{ t.dir.?, path[old.len..] });
        }
        return path;
    }

    pub fn deinit(t: *Table) void {
        t.arena_state.deinit();
    }

    fn arena(t: *Table) std.mem.Allocator {
        return t.arena_state.allocator();
    }

    /// Creates an empty table in `dir` (created if missing, absolute or
    /// relative to the working directory) with `columns`, ids 1, 2, ...
    pub fn create(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, columns: []const Column, d: *Diagnostic) Error!Table {
        return createWith(gpa, io, dir, columns, &.{}, d);
    }

    /// `create` with table properties.
    pub fn createWith(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, columns: []const Column, properties: []const Property, d: *Diagnostic) Error!Table {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const cwd = std.Io.Dir.cwd();
        for ([_][]const u8{ "metadata", "data" }) |sub| {
            const p = try std.fs.path.join(a, &.{ dir, sub });
            cwd.createDirPath(io, p) catch |err| return ioFail(d, p, err);
        }
        const abs = cwd.realPathFileAlloc(io, dir, a) catch |err| return ioFail(d, dir, err);
        var last_id: i32 = 0;
        for (columns) |c| last_id = @max(last_id, c.id);
        var m: std.json.ObjectMap = .empty;
        try m.put(a, "format-version", .{ .integer = 3 });
        try m.put(a, "table-uuid", .{ .string = try uuid(a, io) });
        try m.put(a, "location", .{ .string = abs });
        try m.put(a, "last-sequence-number", .{ .integer = 0 });
        try m.put(a, "next-row-id", .{ .integer = 0 });
        try m.put(a, "last-updated-ms", .{ .integer = nowMs(io) });
        try m.put(a, "last-column-id", .{ .integer = last_id });
        try m.put(a, "current-schema-id", .{ .integer = 0 });
        var schemas: std.json.Array = .init(a);
        try schemas.append(try (Schema{ .id = 0, .columns = columns }).toJson(a));
        try m.put(a, "schemas", .{ .array = schemas });
        try m.put(a, "default-spec-id", .{ .integer = 0 });
        try m.put(a, "partition-specs", try unpartitioned(a, "spec-id"));
        try m.put(a, "last-partition-id", .{ .integer = 999 });
        try m.put(a, "default-sort-order-id", .{ .integer = 0 });
        try m.put(a, "sort-orders", try unpartitioned(a, "order-id"));
        var props: std.json.ObjectMap = .empty;
        for (properties) |p| try props.put(a, p.key, .{ .string = p.value });
        try m.put(a, "properties", .{ .object = props });
        try m.put(a, "current-snapshot-id", .{ .integer = -1 });
        try m.put(a, "refs", .{ .object = .empty });
        try m.put(a, "snapshots", .{ .array = .init(a) });
        try m.put(a, "snapshot-log", .{ .array = .init(a) });
        try m.put(a, "metadata-log", .{ .array = .init(a) });
        const path = try versionPath(a, abs, 1);
        if (!try writeNew(io, path, try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = m }, .{ .whitespace = .indent_2 }), d)) {
            return d.fail(.io, "table \"{s}\" already exists", .{dir});
        }
        try writeHint(io, a, abs, 1, d);
        return openVersion(gpa, io, abs, 1, d);
    }

    /// Opens the newest version of the table in directory `path`, or the
    /// version a metadata file `*.metadata.json` describes (read-only).
    pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, d: *Diagnostic) Error!Table {
        if (std.mem.endsWith(u8, path, ".metadata.json")) return load(gpa, io, null, 0, path, d);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const abs = std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |err| return ioFail(d, path, err);
        const version = try newestVersion(io, a, abs, d);
        return openVersion(gpa, io, abs, version, d);
    }

    /// Opens version `version` of the table in directory `dir`.
    pub fn openVersion(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, version: u32, d: *Diagnostic) Error!Table {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const path = try versionPath(arena_state.allocator(), dir, version);
        return load(gpa, io, dir, version, path, d);
    }

    fn load(gpa: std.mem.Allocator, io: std.Io, dir: ?[]const u8, version: u32, path: []const u8, d: *Diagnostic) Error!Table {
        var t: Table = .{
            .arena_state = .init(gpa),
            .gpa = gpa,
            .io = io,
            .dir = null,
            .version = version,
            .metadata_path = undefined,
            .meta = undefined,
            .schema = undefined,
            .files = &.{},
            .manifests = &.{},
            .entries = &.{},
            .schemas = undefined,
        };
        errdefer t.deinit();
        const a = t.arena();
        t.dir = if (dir) |x| try a.dupe(u8, x) else null;
        t.metadata_path = try a.dupe(u8, path);
        t.schemas = try manifest.Schemas.init(a);
        const text = try readAll(io, a, path, d);
        t.meta = switch (parseJson(a, text) catch return invalid(d, path, "not JSON")) {
            .object => |o| o,
            else => return invalid(d, path, "not a JSON object"),
        };
        const format_version = schema_mod.integerField(t.meta, "format-version") orelse return invalid(d, path, "no format-version");
        if (format_version < 1 or format_version > 3) return d.fail(.io, "\"{s}\": Iceberg format version {d} is not supported", .{ path, format_version });
        if (t.dir) |own| if (schema_mod.stringField(t.meta, "location")) |location| {
            const old = std.mem.trimEnd(u8, localPath(location), "/");
            if (!std.mem.eql(u8, old, own)) t.moved_from = old;
        };
        // The current schema.
        const current_schema = schema_mod.integerField(t.meta, "current-schema-id") orelse 0;
        const schemas = arrayField(t.meta, "schemas") orelse return invalid(d, path, "no schemas");
        var found = false;
        for (schemas) |s| {
            const id = switch (s) {
                .object => |o| schema_mod.integerField(o, "schema-id") orelse 0,
                else => return invalid(d, path, "a schema is not an object"),
            };
            if (id != current_schema) continue;
            var unsupported: []const u8 = "";
            t.schema = Schema.fromJson(a, s, &unsupported) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Invalid => invalid(d, path, "invalid schema"),
                error.Unsupported => d.fail(.io, "\"{s}\": the type of column \"{s}\" is not supported", .{ path, unsupported }),
            };
            found = true;
        }
        if (!found) return invalid(d, path, "the current schema is missing");
        if (arrayField(t.meta, "partition-specs")) |specs| for (specs) |spec| {
            const fields = switch (spec) {
                .object => |o| arrayField(o, "fields") orelse &.{},
                else => &.{},
            };
            if (fields.len > 0) return d.fail(.io, "\"{s}\": partitioned tables are not supported", .{path});
        };
        // The current snapshot's files.
        const snapshot = t.currentSnapshot() orelse return t;
        const list_location = schema_mod.stringField(snapshot, "manifest-list") orelse return invalid(d, path, "a snapshot without a manifest list");
        const list_path = try t.resolve(list_location);
        t.manifests = manifest.readList(a, try readAll(io, a, list_path, d)) catch |err| return corruptAvro(d, list_path, err);
        const entries = try a.alloc([]const manifest.Entry, t.manifests.len);
        var files: std.ArrayList(DataFile) = .empty;
        var dvs: std.ArrayList(struct { referenced: []const u8, dv: Dv }) = .empty;
        for (t.manifests, entries) |m, *es| {
            const mpath = try t.resolve(m.path);
            es.* = manifest.readManifest(a, try readAll(io, a, mpath, d), m) catch |err| return corruptAvro(d, mpath, err);
            for (es.*) |e| {
                if (e.status == .deleted) continue;
                if (m.content != 0 or e.content != 0) {
                    // Only deletion vectors (design D6 of deletion-vectors).
                    const ref = e.referenced orelse "";
                    if (e.content != 1 or !std.ascii.eqlIgnoreCase(e.file_format, "PUFFIN") or ref.len == 0 or e.content_offset == null or e.content_size == null) {
                        return d.fail(.io, "\"{s}\": tables with delete files other than deletion vectors are not supported", .{path});
                    }
                    try dvs.append(a, .{ .referenced = ref, .dv = .{ .location = e.path, .path = try t.resolve(e.path), .offset = e.content_offset.?, .size = e.content_size.?, .cardinality = e.record_count } });
                    continue;
                }
                try files.append(a, .{ .location = e.path, .path = try t.resolve(e.path), .record_count = e.record_count, .size = e.file_size, .sequence_number = e.sequence_number });
            }
        }
        for (dvs.items) |v| {
            // A vector of a file no longer live deletes nothing.
            for (files.items) |*f| {
                if (!std.mem.eql(u8, f.location, v.referenced)) continue;
                if (f.dv != null) return invalid(d, path, "a data file has two deletion vectors");
                if (v.dv.cardinality < 0 or v.dv.cardinality > f.record_count) return invalid(d, path, "a deletion vector deletes more rows than its data file has");
                f.dv = v.dv;
            }
        }
        t.entries = entries;
        t.files = files.items;
        return t;
    }

    /// The manifest list of the current snapshot, as its location.
    pub fn manifestList(t: *const Table) ?[]const u8 {
        const cs = t.currentSnapshot() orelse return null;
        return switch (cs.get("manifest-list") orelse return null) {
            .string => |x| x,
            else => null,
        };
    }

    fn currentSnapshot(t: *const Table) ?std.json.ObjectMap {
        const id = schema_mod.integerField(t.meta, "current-snapshot-id") orelse return null;
        if (id == -1) return null;
        for (arrayField(t.meta, "snapshots") orelse return null) |s| switch (s) {
            .object => |o| if (schema_mod.integerField(o, "snapshot-id") == id) return o,
            else => {},
        };
        return null;
    }

    /// Ids for the columns of a replace: a column keeps its id if the
    /// current schema has one of the same name and type; others get new
    /// ids after `last-column-id`.
    pub fn assignIds(t: *const Table, a: std.mem.Allocator, columns: []const Column) error{OutOfMemory}![]Column {
        var next: i32 = @intCast(schema_mod.integerField(t.meta, "last-column-id") orelse 0);
        const out = try a.dupe(Column, columns);
        for (out) |*c| {
            if (t.schema.find(c.name)) |old| {
                if (old.type.eql(c.type)) {
                    c.id = old.id;
                    continue;
                }
            }
            next += 1;
            c.id = next;
        }
        return out;
    }

    /// A path for a new data file in the table's `data/` directory.
    pub fn newDataPath(t: *Table, a: std.mem.Allocator) Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/data/{s}.parquet", .{ t.dir.?, try uuid(a, t.io) });
    }

    /// A path for a new Puffin file of deletion vectors in `data/`.
    pub fn newDeletePath(t: *Table, a: std.mem.Allocator) Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/data/{s}-deletes.puffin", .{ t.dir.?, try uuid(a, t.io) });
    }

    /// Commits `change` as a new snapshot; afterwards `t` is the version
    /// committed. When others committed meanwhile, the change is applied
    /// to the newest version if it still applies there (see the file
    /// comment), else it fails with category `conflict`.
    pub fn commit(t: *Table, in: Change, d: *Diagnostic) Error!void {
        if (t.dir == null) return d.fail(.io, "\"{s}\": a table opened by its metadata file is read-only", .{t.metadata_path});
        const fv = schema_mod.integerField(t.meta, "format-version") orelse 0;
        if (fv != 2 and fv != 3) return d.fail(.io, "\"{s}\": only tables of format version 2 or 3 can be written", .{t.metadata_path});
        const base_schema = t.schema.id;
        // The paths to remove may point into `t`, which a retry replaces.
        var own = std.heap.ArenaAllocator.init(t.gpa);
        defer own.deinit();
        var change = in;
        const remove = try own.allocator().alloc([]const u8, in.remove.len);
        for (remove, in.remove) |*r, p| r.* = try own.allocator().dupe(u8, p);
        change.remove = remove;
        const deletes = try own.allocator().dupe(NewDv, in.deletes);
        for (deletes) |*v| v.referenced = try own.allocator().dupe(u8, v.referenced);
        change.deletes = deletes;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            // Deletion vectors must name a live data file, on the first
            // attempt too.
            try t.validate(change, base_schema, d);
            var scratch = std.heap.ArenaAllocator.init(t.gpa);
            defer scratch.deinit();
            // `t` is replaced below, its memory with it.
            const dir = try scratch.allocator().dupe(u8, t.dir.?);
            var written: std.ArrayList([]const u8) = .empty;
            const next = t.version + 1;
            const text = try t.build(scratch.allocator(), change, &written, d);
            const path = try versionPath(scratch.allocator(), dir, next);
            if (try writeNew(t.io, path, text, d)) {
                try writeHint(t.io, scratch.allocator(), dir, next, d);
                const committed = try openVersion(t.gpa, t.io, dir, next, d);
                t.deinit();
                t.* = committed;
                return;
            }
            // Another writer created that version first: clean up and
            // try again on the newest version.
            for (written.items) |p| std.Io.Dir.cwd().deleteFile(t.io, p) catch {};
            if (!change.retry) return d.fail(.conflict, "version {d} of \"{s}\" was created by another writer", .{ next, dir });
            if (attempt + 1 == max_attempts) return d.fail(.conflict, "could not commit to \"{s}\": {d} other commits came first", .{ dir, max_attempts });
            const newest = try open(t.gpa, t.io, dir, d);
            t.deinit();
            t.* = newest;
        }
    }

    /// Whether `change`, made on an older version, still applies to `t`.
    fn validate(t: *const Table, change: Change, base_schema: i32, d: *Diagnostic) Error!void {
        for (change.remove) |r| {
            for (t.files) |f| {
                if (std.mem.eql(u8, f.location, r)) break;
            } else return d.fail(.conflict, "a concurrent commit removed \"{s}\", which this commit removes too", .{r});
        }
        for (change.deletes) |v| {
            for (t.files) |f| {
                if (std.mem.eql(u8, f.location, v.referenced)) break;
            } else return d.fail(.conflict, "a concurrent commit removed \"{s}\", which this commit deletes rows of", .{v.referenced});
        }
        if (change.remove_all and t.files.len != change.remove.len) {
            return d.fail(.conflict, "a concurrent commit changed the table that this commit replaces", .{});
        }
        if (t.schema.id != base_schema) {
            return d.fail(.conflict, "a concurrent commit changed the table's schema", .{});
        }
    }

    /// Writes the manifests and the manifest list of `change` on top of
    /// `t` (their paths into `written`) and returns the next metadata
    /// file's text, of format version 3 (design D5 of deletion-vectors).
    fn build(t: *Table, a: std.mem.Allocator, change: Change, written: *std.ArrayList([]const u8), d: *Diagnostic) Error![]const u8 {
        const io = t.io;
        const dir = t.dir.?;
        const s = t.schemas;
        const last_seq = schema_mod.integerField(t.meta, "last-sequence-number") orelse 0;
        const seq = last_seq + 1;
        const snapshot_id = randomId(io);
        const now = nowMs(io);
        const parent: ?i64 = if (t.currentSnapshot()) |cs| schema_mod.integerField(cs, "snapshot-id") else null;

        // The schema after the change.
        var meta = try t.meta.clone(a);
        try meta.put(a, "format-version", .{ .integer = 3 });
        var schema = t.schema;
        if (change.schema) |columns| {
            const candidate: Schema = .{ .id = t.schema.id, .columns = columns };
            if (!candidate.sameColumns(t.schema)) {
                var max_id: i64 = 0;
                for (arrayField(t.meta, "schemas") orelse &.{}) |sj| switch (sj) {
                    .object => |o| max_id = @max(max_id, schema_mod.integerField(o, "schema-id") orelse 0),
                    else => {},
                };
                schema = .{ .id = @intCast(max_id + 1), .columns = columns };
                try meta.put(a, "schemas", .{ .array = try appended(a, t.meta, "schemas", try schema.toJson(a)) });
                try meta.put(a, "current-schema-id", .{ .integer = schema.id });
                var last_column = schema_mod.integerField(t.meta, "last-column-id") orelse 0;
                for (columns) |c| last_column = @max(last_column, c.id);
                try meta.put(a, "last-column-id", .{ .integer = last_column });
            }
        }
        if (change.properties.len > 0) {
            var props: std.json.ObjectMap = switch (t.meta.get("properties") orelse std.json.Value{ .object = .empty }) {
                .object => |o| try o.clone(a),
                else => .empty,
            };
            for (change.properties) |p| try props.put(a, p.key, .{ .string = p.value });
            try meta.put(a, "properties", .{ .object = props });
        }
        if (!change.snapshot) {
            // Metadata alone: the current snapshot stays.
            const now_ms = nowMs(io);
            var entry: std.json.ObjectMap = .empty;
            try entry.put(a, "timestamp-ms", .{ .integer = schema_mod.integerField(t.meta, "last-updated-ms") orelse now_ms });
            try entry.put(a, "metadata-file", .{ .string = t.metadata_path });
            try meta.put(a, "metadata-log", .{ .array = try appended(a, t.meta, "metadata-log", .{ .object = entry }) });
            if (change.keep_snapshots) |keep| try expire(a, &meta, @max(keep, 1));
            try meta.put(a, "last-updated-ms", .{ .integer = now_ms });
            return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = meta }, .{ .whitespace = .indent_2 });
        }
        const schema_text = try std.json.Stringify.valueAlloc(a, try schema.toJson(a), .{});
        const schema_id = try std.fmt.allocPrint(a, "{d}", .{schema.id});
        const data_meta = [_]avro.MapEntry{
            .{ .key = "schema", .value = .{ .string = schema_text } },
            .{ .key = "schema-id", .value = .{ .string = schema_id } },
            .{ .key = "partition-spec", .value = .{ .string = "[]" } },
            .{ .key = "partition-spec-id", .value = .{ .string = "0" } },
            .{ .key = "format-version", .value = .{ .string = "3" } },
            .{ .key = "content", .value = .{ .string = "data" } },
        };
        var delete_meta = data_meta;
        delete_meta[5] = .{ .key = "content", .value = .{ .string = "deletes" } };

        var list: std.ArrayList(avro.Value) = .empty;
        var added_files: i64 = 0;
        var added_rows: i64 = 0;
        var deleted_files: i64 = 0;
        var deleted_rows: i64 = 0;
        var added_dvs: i64 = 0;
        var added_positions: i64 = 0;
        var removed_dvs: i64 = 0;
        var removed_positions: i64 = 0;
        // The new data files.
        if (change.add.len > 0) {
            var records: std.ArrayList(avro.Value) = .empty;
            var rows: i64 = 0;
            for (change.add) |f| {
                const df = try manifest.dataFileRecord(a, s, f.path, f.record_count, f.size, f.columns);
                try records.append(a, manifest.entryRecord(a, s, .added, null, null, null, df) catch |err| return corruptAvro(d, f.path, err));
                rows += f.record_count;
            }
            const path = try t.writeManifest(a, records.items, &data_meta, written, d);
            try list.append(a, try manifest.listRecord(a, s, .{
                .path = path.path,
                .length = path.length,
                .sequence_number = seq,
                .min_sequence_number = seq,
                .added_snapshot_id = snapshot_id,
                .added_files = @intCast(change.add.len),
                .existing_files = 0,
                .deleted_files = 0,
                .added_rows = rows,
                .existing_rows = 0,
                .deleted_rows = 0,
            }));
            added_files = @intCast(change.add.len);
            added_rows = rows;
        }
        // The new deletion vectors.
        if (change.deletes.len > 0) {
            var records: std.ArrayList(avro.Value) = .empty;
            for (change.deletes) |v| {
                const df = try manifest.deletionVectorRecord(a, s, v.path, v.file_size, v.referenced, v.offset, v.size, v.cardinality);
                try records.append(a, manifest.entryRecord(a, s, .added, null, null, null, df) catch |err| return corruptAvro(d, v.path, err));
                added_positions += v.cardinality;
            }
            added_dvs = @intCast(change.deletes.len);
            const path = try t.writeManifest(a, records.items, &delete_meta, written, d);
            try list.append(a, try manifest.listRecord(a, s, .{
                .path = path.path,
                .length = path.length,
                .content = 1,
                .sequence_number = seq,
                .min_sequence_number = seq,
                .added_snapshot_id = snapshot_id,
                .added_files = @intCast(change.deletes.len),
                .existing_files = 0,
                .deleted_files = 0,
                .added_rows = added_positions,
                .existing_rows = 0,
                .deleted_rows = 0,
            }));
        }
        // The manifests carried over: rewritten where the change removes
        // an entry of theirs (a data file, or a deletion vector whose data
        // file is removed or gets a new one); left out when every entry is
        // deleted, since deleted entries belong to the snapshot that
        // deleted them (design D6 of table-file-layout).
        for (t.manifests, t.entries) |m, es| {
            var touched = false;
            var live = false;
            for (es) |e| {
                if (e.status == .deleted) continue;
                live = true;
                if (gone(change, e)) touched = true;
            }
            if (!live) continue;
            if (!touched) {
                try list.append(a, manifest.adapt(a, m.record, s.list) catch |err| return corruptAvro(d, m.path, err));
                continue;
            }
            var records: std.ArrayList(avro.Value) = .empty;
            var min_seq: i64 = seq;
            var existing: i32 = 0;
            var existing_rows: i64 = 0;
            var deleted: i32 = 0;
            var rows_deleted: i64 = 0;
            for (es) |e| {
                if (e.status == .deleted) continue;
                if (gone(change, e)) {
                    try records.append(a, manifest.entryRecord(a, s, .deleted, snapshot_id, e.sequence_number, e.file_sequence_number, e.data_file) catch |err| return corruptAvro(d, m.path, err));
                    deleted += 1;
                    rows_deleted += e.record_count;
                } else {
                    try records.append(a, manifest.entryRecord(a, s, .existing, e.snapshot_id, e.sequence_number, e.file_sequence_number, e.data_file) catch |err| return corruptAvro(d, m.path, err));
                    existing += 1;
                    existing_rows += e.record_count;
                    min_seq = @min(min_seq, e.sequence_number);
                }
            }
            const path = try t.writeManifest(a, records.items, if (m.content == 0) &data_meta else &delete_meta, written, d);
            try list.append(a, try manifest.listRecord(a, s, .{
                .path = path.path,
                .length = path.length,
                .content = @intCast(m.content),
                .sequence_number = seq,
                .min_sequence_number = min_seq,
                .added_snapshot_id = snapshot_id,
                .added_files = 0,
                .existing_files = existing,
                .deleted_files = deleted,
                .added_rows = 0,
                .existing_rows = existing_rows,
                .deleted_rows = rows_deleted,
            }));
            if (m.content == 0) {
                deleted_files += deleted;
                deleted_rows += rows_deleted;
            } else {
                removed_dvs += deleted;
                removed_positions += rows_deleted;
            }
        }
        // Row ids (design D5 of deletion-vectors): each data manifest
        // without a first row id gets the next ones.
        const first_row_id = schema_mod.integerField(t.meta, "next-row-id") orelse 0;
        var next_row_id = first_row_id;
        for (list.items) |*item| {
            // Records built or adapted here: their values are ours.
            const values = @constCast(item.record.values);
            if (values[manifest.list_content].integer() != 0 or values[manifest.list_first_row_id] != .null) continue;
            values[manifest.list_first_row_id] = .{ .long = next_row_id };
            next_row_id += (values[manifest.list_added_rows].integer() orelse 0) + (values[manifest.list_existing_rows].integer() orelse 0);
        }
        // The manifest list.
        var list_bytes: std.ArrayList(u8) = .empty;
        const list_meta = [_]avro.MapEntry{
            .{ .key = "snapshot-id", .value = .{ .string = try std.fmt.allocPrint(a, "{d}", .{snapshot_id}) } },
            .{ .key = "parent-snapshot-id", .value = .{ .string = if (parent) |p| try std.fmt.allocPrint(a, "{d}", .{p}) else "null" } },
            .{ .key = "sequence-number", .value = .{ .string = try std.fmt.allocPrint(a, "{d}", .{seq}) } },
            .{ .key = "first-row-id", .value = .{ .string = try std.fmt.allocPrint(a, "{d}", .{first_row_id}) } },
            .{ .key = "format-version", .value = .{ .string = "3" } },
        };
        avro.writeFile(a, &list_bytes, manifest.list_schema_json, s.list, &list_meta, list.items, try syncMarker(io)) catch |err| return mismatch(d, err);
        const list_path = try std.fmt.allocPrint(a, "{s}/metadata/snap-{d}-1-{s}.avro", .{ dir, snapshot_id, try uuid(a, io) });
        if (!try writeNew(io, list_path, list_bytes.items, d)) return d.fail(.io, "\"{s}\" already exists", .{list_path});
        try written.append(a, list_path);

        // The snapshot and the metadata.
        var total_files: i64 = 0;
        var total_rows: i64 = 0;
        var total_dvs: i64 = 0;
        var total_positions: i64 = 0;
        for (t.files) |f| {
            total_files += 1;
            total_rows += f.record_count;
            if (f.dv) |v| {
                total_dvs += 1;
                total_positions += v.cardinality;
            }
        }
        total_files += added_files - deleted_files;
        total_rows += added_rows - deleted_rows;
        total_dvs += added_dvs - removed_dvs;
        total_positions += added_positions - removed_positions;
        var summary: std.json.ObjectMap = .empty;
        try summary.put(a, "operation", .{ .string = @tagName(change.operation) });
        try summary.put(a, "added-data-files", try countString(a, added_files));
        try summary.put(a, "added-records", try countString(a, added_rows));
        try summary.put(a, "deleted-data-files", try countString(a, deleted_files));
        try summary.put(a, "deleted-records", try countString(a, deleted_rows));
        if (added_dvs > 0 or removed_dvs > 0) {
            try summary.put(a, "added-delete-files", try countString(a, added_dvs));
            try summary.put(a, "added-dvs", try countString(a, added_dvs));
            try summary.put(a, "added-position-deletes", try countString(a, added_positions));
            try summary.put(a, "removed-delete-files", try countString(a, removed_dvs));
            try summary.put(a, "removed-dvs", try countString(a, removed_dvs));
            try summary.put(a, "removed-position-deletes", try countString(a, removed_positions));
        }
        try summary.put(a, "total-data-files", try countString(a, total_files));
        try summary.put(a, "total-records", try countString(a, total_rows));
        try summary.put(a, "total-delete-files", try countString(a, total_dvs));
        try summary.put(a, "total-position-deletes", try countString(a, total_positions));
        try summary.put(a, "total-equality-deletes", .{ .string = "0" });
        for (change.summary) |p| try summary.put(a, p.key, .{ .string = p.value });
        var snapshot: std.json.ObjectMap = .empty;
        try snapshot.put(a, "snapshot-id", .{ .integer = snapshot_id });
        if (parent) |p| try snapshot.put(a, "parent-snapshot-id", .{ .integer = p });
        try snapshot.put(a, "sequence-number", .{ .integer = seq });
        try snapshot.put(a, "timestamp-ms", .{ .integer = now });
        try snapshot.put(a, "manifest-list", .{ .string = list_path });
        try snapshot.put(a, "summary", .{ .object = summary });
        try snapshot.put(a, "schema-id", .{ .integer = schema.id });
        try snapshot.put(a, "first-row-id", .{ .integer = first_row_id });
        try snapshot.put(a, "added-rows", .{ .integer = next_row_id - first_row_id });

        try meta.put(a, "snapshots", .{ .array = try appended(a, t.meta, "snapshots", .{ .object = snapshot }) });
        var log_entry: std.json.ObjectMap = .empty;
        try log_entry.put(a, "timestamp-ms", .{ .integer = now });
        try log_entry.put(a, "snapshot-id", .{ .integer = snapshot_id });
        try meta.put(a, "snapshot-log", .{ .array = try appended(a, t.meta, "snapshot-log", .{ .object = log_entry }) });
        var metadata_entry: std.json.ObjectMap = .empty;
        try metadata_entry.put(a, "timestamp-ms", .{ .integer = schema_mod.integerField(t.meta, "last-updated-ms") orelse now });
        try metadata_entry.put(a, "metadata-file", .{ .string = t.metadata_path });
        try meta.put(a, "metadata-log", .{ .array = try appended(a, t.meta, "metadata-log", .{ .object = metadata_entry }) });
        if (change.keep_snapshots) |keep| try expire(a, &meta, @max(keep, 1));
        try meta.put(a, "last-sequence-number", .{ .integer = seq });
        try meta.put(a, "next-row-id", .{ .integer = next_row_id });
        try meta.put(a, "last-updated-ms", .{ .integer = now });
        try meta.put(a, "current-snapshot-id", .{ .integer = snapshot_id });
        var main: std.json.ObjectMap = .empty;
        try main.put(a, "snapshot-id", .{ .integer = snapshot_id });
        try main.put(a, "type", .{ .string = "branch" });
        var refs: std.json.ObjectMap = switch (t.meta.get("refs") orelse std.json.Value{ .object = .empty }) {
            .object => |o| try o.clone(a),
            else => .empty,
        };
        try refs.put(a, "main", .{ .object = main });
        try meta.put(a, "refs", .{ .object = refs });
        return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = meta }, .{ .whitespace = .indent_2 });
    }

    /// Whether a live manifest entry goes with `change`: a data file it
    /// removes, or a deletion vector of such a file or of a file it gives
    /// a new one.
    fn gone(change: Change, e: manifest.Entry) bool {
        if (e.content == 0) return contains(change.remove, e.path);
        const ref = e.referenced orelse return false;
        if (contains(change.remove, ref)) return true;
        for (change.deletes) |v| if (std.mem.eql(u8, v.referenced, ref)) return true;
        return false;
    }

    const Written = struct { path: []const u8, length: i64 };

    fn writeManifest(t: *Table, a: std.mem.Allocator, records: []const avro.Value, meta: []const avro.MapEntry, written: *std.ArrayList([]const u8), d: *Diagnostic) Error!Written {
        var bytes: std.ArrayList(u8) = .empty;
        avro.writeFile(a, &bytes, manifest.entry_schema_json, t.schemas.entry, meta, records, try syncMarker(t.io)) catch |err| return mismatch(d, err);
        const path = try std.fmt.allocPrint(a, "{s}/metadata/{s}-m{d}.avro", .{ t.dir.?, try uuid(a, t.io), written.items.len });
        if (!try writeNew(t.io, path, bytes.items, d)) return d.fail(.io, "\"{s}\" already exists", .{path});
        try written.append(a, path);
        return .{ .path = path, .length = @intCast(bytes.items.len) };
    }
};

/// Turns the newest version of the table in `dir` into one of format
/// version 2, for tests of the upgrade (design D5 of deletion-vectors):
/// no row lineage in the metadata, its snapshots and its manifest list.
pub fn downgradeForTests(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, d: *Diagnostic) Error!void {
    var t = try Table.open(gpa, io, dir, d);
    defer t.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var meta = try t.meta.clone(a);
    try meta.put(a, "format-version", .{ .integer = 2 });
    _ = meta.orderedRemove("next-row-id");
    var snapshots: std.json.Array = .init(a);
    for (arrayField(t.meta, "snapshots") orelse &.{}) |sj| {
        var o = try sj.object.clone(a);
        _ = o.orderedRemove("first-row-id");
        _ = o.orderedRemove("added-rows");
        try snapshots.append(.{ .object = o });
    }
    try meta.put(a, "snapshots", .{ .array = snapshots });
    const text = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = meta }, .{ .whitespace = .indent_2 });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = t.metadata_path, .data = text }) catch |err| return ioFail(d, t.metadata_path, err);
    const list_location = t.manifestList() orelse return;
    const list_path = try t.resolve(list_location);
    var records: std.ArrayList(avro.Value) = .empty;
    for (t.manifests) |m| {
        const r = manifest.adapt(a, m.record, t.schemas.list) catch |err| return corruptAvro(d, list_path, err);
        @constCast(r.record.values)[manifest.list_first_row_id] = .null;
        try records.append(a, r);
    }
    var bytes: std.ArrayList(u8) = .empty;
    avro.writeFile(a, &bytes, manifest.list_schema_json, t.schemas.list, &.{}, records.items, try syncMarker(io)) catch |err| return mismatch(d, err);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = list_path, .data = bytes.items }) catch |err| return ioFail(d, list_path, err);
}

/// Trims the metadata's snapshots to the newest `keep` (they are kept in
/// commit order), the snapshot log to their entries and the metadata log
/// to the newest `keep - 1` entries.
fn expire(a: std.mem.Allocator, meta: *std.json.ObjectMap, keep: usize) error{OutOfMemory}!void {
    const snapshots = arrayField(meta.*, "snapshots") orelse return;
    const kept = snapshots[snapshots.len -| keep..];
    var list: std.json.Array = .init(a);
    try list.appendSlice(kept);
    try meta.put(a, "snapshots", .{ .array = list });
    var log: std.json.Array = .init(a);
    for (arrayField(meta.*, "snapshot-log") orelse &.{}) |e| {
        const id = switch (e) {
            .object => |o| schema_mod.integerField(o, "snapshot-id"),
            else => null,
        } orelse continue;
        for (kept) |k| {
            const kid = switch (k) {
                .object => |o| schema_mod.integerField(o, "snapshot-id"),
                else => null,
            };
            if (kid == id) {
                try log.append(e);
                break;
            }
        }
    }
    try meta.put(a, "snapshot-log", .{ .array = log });
    const metadata_log = arrayField(meta.*, "metadata-log") orelse &.{};
    var mlog: std.json.Array = .init(a);
    try mlog.appendSlice(metadata_log[metadata_log.len -| (keep - 1)..]);
    try meta.put(a, "metadata-log", .{ .array = mlog });
}

/// `[{"<id_key>": 0, "fields": []}]`: the one partition spec (or sort
/// order) of an unpartitioned (unsorted) table.
fn unpartitioned(a: std.mem.Allocator, id_key: []const u8) error{OutOfMemory}!std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, id_key, .{ .integer = 0 });
    try o.put(a, "fields", .{ .array = .init(a) });
    var list: std.json.Array = .init(a);
    try list.append(.{ .object = o });
    return .{ .array = list };
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn countString(a: std.mem.Allocator, n: i64) error{OutOfMemory}!std.json.Value {
    return .{ .string = try std.fmt.allocPrint(a, "{d}", .{n}) };
}

fn appended(a: std.mem.Allocator, o: std.json.ObjectMap, key: []const u8, v: std.json.Value) error{OutOfMemory}!std.json.Array {
    var out: std.json.Array = .init(a);
    if (arrayField(o, key)) |items| try out.appendSlice(items);
    try out.append(v);
    return out;
}

fn arrayField(o: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    return switch (o.get(key) orelse return null) {
        .array => |x| x.items,
        else => null,
    };
}

fn parseJson(a: std.mem.Allocator, text: []const u8) error{ OutOfMemory, Invalid }!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// A local path for a location of table metadata (`file:` URIs or paths).
pub fn localPath(location: []const u8) []const u8 {
    if (std.mem.startsWith(u8, location, "file://")) return location["file://".len..];
    if (std.mem.startsWith(u8, location, "file:")) return location["file:".len..];
    return location;
}

pub fn versionPath(a: std.mem.Allocator, dir: []const u8, version: u32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{s}/metadata/v{d}.metadata.json", .{ dir, version });
}

/// The newest version in `dir`: the hint's, or a later one that a writer
/// created before updating the hint; without a hint, the highest
/// `v<N>.metadata.json`.
pub fn newestVersion(io: std.Io, a: std.mem.Allocator, dir: []const u8, d: *Diagnostic) Error!u32 {
    const cwd = std.Io.Dir.cwd();
    const hint_path = try std.fmt.allocPrint(a, "{s}/metadata/version-hint.text", .{dir});
    var version: u32 = 0;
    if (cwd.readFileAlloc(io, hint_path, a, .limited(64))) |text| {
        version = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \r\n"), 10) catch 0;
        // A hint naming a version that is gone is no hint.
        if (version > 0) cwd.access(io, try versionPath(a, dir, version), .{}) catch {
            version = 0;
        };
    } else |_| {}
    if (version == 0) {
        const meta_dir = try std.fmt.allocPrint(a, "{s}/metadata", .{dir});
        var md = cwd.openDir(io, meta_dir, .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound => d.fail(.io, "\"{s}\" is not an Iceberg table: it has no metadata directory", .{dir}),
            else => ioFail(d, meta_dir, err),
        };
        defer md.close(io);
        var it = md.iterate();
        while (it.next(io) catch |err| return ioFail(d, meta_dir, err)) |entry| {
            const name = entry.name;
            if (!std.mem.startsWith(u8, name, "v") or !std.mem.endsWith(u8, name, ".metadata.json")) continue;
            const n = std.fmt.parseInt(u32, name[1 .. name.len - ".metadata.json".len], 10) catch continue;
            version = @max(version, n);
        }
        if (version == 0) return d.fail(.io, "\"{s}\" is not an Iceberg table: no v<N>.metadata.json files", .{dir});
    }
    while (version < std.math.maxInt(u32)) {
        const next = try versionPath(a, dir, version + 1);
        cwd.access(io, next, .{}) catch break;
        version += 1;
    }
    return version;
}

pub fn writeHint(io: std.Io, a: std.mem.Allocator, dir: []const u8, version: u32, d: *Diagnostic) Error!void {
    const path = try std.fmt.allocPrint(a, "{s}/metadata/version-hint.text", .{dir});
    var file = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch |err| return ioFail(d, path, err);
    defer file.deinit(io);
    file.file.writeStreamingAll(io, try std.fmt.allocPrint(a, "{d}", .{version})) catch |err| return ioFail(d, path, err);
    file.replace(io) catch |err| return ioFail(d, path, err);
}

/// The summary field `key` of the current snapshot of version `version`
/// of the table in `dir`; null when the version has no current snapshot
/// or the summary lacks the field. Fails when the file cannot be read or
/// is no metadata.
pub fn summaryField(io: std.Io, a: std.mem.Allocator, dir: []const u8, version: u32, key: []const u8, d: *Diagnostic) Error!?[]const u8 {
    const path = try versionPath(a, dir, version);
    const text = try readAll(io, a, path, d);
    const meta = switch (parseJson(a, text) catch return invalid(d, path, "not JSON")) {
        .object => |o| o,
        else => return invalid(d, path, "not a JSON object"),
    };
    const id = schema_mod.integerField(meta, "current-snapshot-id") orelse return null;
    for (arrayField(meta, "snapshots") orelse return null) |sv| switch (sv) {
        .object => |o| if (schema_mod.integerField(o, "snapshot-id") == id) {
            const summary = switch (o.get("summary") orelse return null) {
                .object => |x| x,
                else => return null,
            };
            return schema_mod.stringField(summary, key);
        },
        else => {},
    };
    return null;
}

/// Creates `path` with `bytes` atomically, unless it exists: then false.
pub fn writeNew(io: std.Io, path: []const u8, bytes: []const u8, d: *Diagnostic) Error!bool {
    var file = std.Io.Dir.cwd().createFileAtomic(io, path, .{}) catch |err| return ioFail(d, path, err);
    defer file.deinit(io);
    file.file.writeStreamingAll(io, bytes) catch |err| return ioFail(d, path, err);
    file.file.sync(io) catch |err| return ioFail(d, path, err);
    file.link(io) catch |err| return switch (err) {
        error.PathAlreadyExists => false,
        else => ioFail(d, path, err),
    };
    return true;
}

fn readAll(io: std.Io, a: std.mem.Allocator, path: []const u8, d: *Diagnostic) Error![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_metadata_bytes)) catch |err| ioFail(d, path, err);
}

fn ioFail(d: *Diagnostic, path: []const u8, err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => d.fail(.io, "\"{s}\": file not found", .{path}),
        error.StreamTooLong => d.fail(.io, "\"{s}\": the file is too large", .{path}),
        else => d.fail(.io, "\"{s}\": {s}", .{ path, @errorName(err) }),
    };
}

fn invalid(d: *Diagnostic, path: []const u8, what: []const u8) Error {
    return d.fail(.io, "\"{s}\" is not valid Iceberg metadata: {s}", .{ path, what });
}

fn corruptAvro(d: *Diagnostic, path: []const u8, err: error{ Corrupt, OutOfMemory }) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Corrupt => d.fail(.io, "\"{s}\" is not a valid Iceberg manifest or manifest list", .{path}),
    };
}

fn mismatch(d: *Diagnostic, err: error{ OutOfMemory, Mismatch }) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Mismatch => d.fail(.internal, "a manifest record does not match its schema", .{}),
    };
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

/// A random positive snapshot id.
fn randomId(io: std.Io) i64 {
    var buf: [8]u8 = undefined;
    io.random(&buf);
    return @intCast(std.mem.readInt(u64, &buf, .little) >> 1);
}

fn syncMarker(io: std.Io) error{}![16]u8 {
    var buf: [16]u8 = undefined;
    io.random(&buf);
    return buf;
}

/// A random (version 4) UUID as text.
fn uuid(a: std.mem.Allocator, io: std.Io) error{OutOfMemory}![]const u8 {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(b, .lower);
    return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

// Tests

const testing = std.testing;

const TestTable = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    d: Diagnostic,
    dir: []const u8,

    fn init(t: *TestTable) !void {
        t.tmp = testing.tmpDir(.{});
        t.arena_state = .init(testing.allocator);
        t.d = .{ .arena = t.arena_state.allocator() };
        const root = try t.tmp.dir.realPathFileAlloc(testing.io, ".", t.arena_state.allocator());
        t.dir = try std.fmt.allocPrint(t.arena_state.allocator(), "{s}/t", .{root});
    }

    fn deinit(t: *TestTable) void {
        t.arena_state.deinit();
        t.tmp.cleanup();
    }

    /// A stand-in data file (its bytes are never read here).
    fn file(t: *TestTable, rows: i64) !NewFile {
        const a = t.arena_state.allocator();
        const path = try std.fmt.allocPrint(a, "{s}/data/{s}.parquet", .{ t.dir, try uuid(a, testing.io) });
        try testing.expect(try writeNew(testing.io, path, "PAR1", &t.d));
        const columns = try a.dupe(manifest.ColumnStats, &.{.{ .id = 1, .size = 4, .values = rows, .nulls = 0, .bounds = .{ "\x01\x00\x00\x00\x00\x00\x00\x00", "\x09\x00\x00\x00\x00\x00\x00\x00" } }});
        return .{ .path = path, .record_count = rows, .size = 4, .columns = columns };
    }
};

/// A Puffin file in the table's `data/` with a deletion vector of
/// `positions` for the data file `f` (of `rows` rows).
fn testVector(t: *TestTable, f: NewFile, rows: u64, positions: []const u64) !NewDv {
    const a = t.arena_state.allocator();
    const bits = try dv.empty(a, rows);
    for (positions) |p| dv.set(bits, p);
    const pf = try dv.puffin(a, &.{.{ .referenced = f.path, .bits = bits }});
    const path = try std.fmt.allocPrint(a, "{s}/data/{s}.puffin", .{ t.dir, try uuid(a, testing.io) });
    try testing.expect(try writeNew(testing.io, path, pf.bytes, &t.d));
    const p = pf.placed[0];
    return .{ .referenced = f.path, .path = path, .file_size = @intCast(pf.bytes.len), .offset = p.offset, .size = p.size, .cardinality = p.cardinality };
}

fn summaryOf(t: *const Table, key: []const u8) []const u8 {
    const summary = t.currentSnapshot().?.get("summary").?.object;
    return if (summary.get(key)) |v| v.string else "(none)";
}

const test_columns = [_]Column{
    .{ .id = 1, .name = "id", .type = .long },
    .{ .id = 2, .name = "name", .type = .string },
};

fn rowCount(t: *const Table) i64 {
    var n: i64 = 0;
    for (t.files) |f| n += f.record_count;
    return n;
}

test "create, append, delete, replace and reopen" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
    defer t.deinit();
    try testing.expectEqual(1, t.version);
    try testing.expectEqual(0, t.files.len);
    try testing.expectError(error.Sql, Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d));
    try testing.expectStringEndsWith(tt.d.message, "already exists");

    const f1 = try tt.file(3);
    const f2 = try tt.file(5);
    try t.commit(.{ .operation = .append, .add = &.{f1} }, &tt.d);
    try t.commit(.{ .operation = .append, .add = &.{f2} }, &tt.d);
    try testing.expectEqual(3, t.version);
    try testing.expectEqual(8, rowCount(&t));

    // Copy-on-write delete: f1 replaced by a file of 2 rows.
    const f3 = try tt.file(2);
    try t.commit(.{ .operation = .overwrite, .add = &.{f3}, .remove = &.{f1.path} }, &tt.d);
    try testing.expectEqual(7, rowCount(&t));
    try testing.expectEqual(2, t.files.len);

    // A reopened table (a new process) sees the same.
    {
        var r = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
        defer r.deinit();
        try testing.expectEqual(4, r.version);
        try testing.expectEqual(7, rowCount(&r));
        // Versions are kept: version 3 still has f1.
        var old = try Table.openVersion(testing.allocator, testing.io, r.dir.?, 3, &tt.d);
        defer old.deinit();
        try testing.expectEqual(8, rowCount(&old));
    }

    // Replace with a new schema: `name` keeps its id, `price` gets 3.
    const a = tt.arena_state.allocator();
    const replaced = try t.assignIds(a, &.{
        .{ .id = 0, .name = "name", .type = .string },
        .{ .id = 0, .name = "price", .type = .double },
    });
    try testing.expectEqual(2, replaced[0].id);
    try testing.expectEqual(3, replaced[1].id);
    const f4 = try tt.file(1);
    var all: std.ArrayList([]const u8) = .empty;
    for (t.files) |f| try all.append(a, try a.dupe(u8, f.location));
    try t.commit(.{ .operation = .overwrite, .add = &.{f4}, .remove = all.items, .remove_all = true, .schema = replaced }, &tt.d);
    try testing.expectEqual(1, t.schema.id);
    try testing.expectEqualStrings("price", t.schema.columns[1].name);
    try testing.expectEqual(1, rowCount(&t));
    try testing.expectEqual(3, schema_mod.integerField(t.meta, "last-column-id"));
}

test "deletion vectors: added, replaced, removed with their data files; row ids (deletion-vectors)" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    const a = tt.arena_state.allocator();
    var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
    defer t.deinit();
    try testing.expectEqual(3, schema_mod.integerField(t.meta, "format-version"));
    const f1 = try tt.file(10);
    const f2 = try tt.file(5);
    try t.commit(.{ .operation = .append, .add = &.{ f1, f2 } }, &tt.d);
    try testing.expectEqual(15, schema_mod.integerField(t.meta, "next-row-id"));
    try testing.expectEqual(0, schema_mod.integerField(t.currentSnapshot().?, "first-row-id"));
    try testing.expectEqual(15, schema_mod.integerField(t.currentSnapshot().?, "added-rows"));

    const v1 = try testVector(&tt, f1, 10, &.{ 1, 2 });
    try t.commit(.{ .operation = .delete, .deletes = &.{v1} }, &tt.d);
    try testing.expectEqualStrings("1", summaryOf(&t, "total-delete-files"));
    try testing.expectEqualStrings("2", summaryOf(&t, "total-position-deletes"));
    try testing.expectEqualStrings("1", summaryOf(&t, "added-dvs"));
    {
        var r = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
        defer r.deinit();
        var with: usize = 0;
        for (r.files) |f| if (f.dv) |v| {
            with += 1;
            try testing.expectEqualStrings(f1.path, f.location);
            try testing.expectEqual(8, f.liveRows());
            const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, v.path, a, .unlimited);
            const bits = try dv.readBlob(a, bytes[@intCast(v.offset)..][0..@intCast(v.size)], 10);
            try testing.expect(dv.isSet(bits, 1) and dv.isSet(bits, 2) and !dv.isSet(bits, 0));
        };
        try testing.expectEqual(1, with);
    }

    // A new vector for f1 replaces its old one; f2 goes, a file comes.
    const v2 = try testVector(&tt, f1, 10, &.{ 1, 2, 9 });
    const f3 = try tt.file(4);
    try t.commit(.{ .operation = .overwrite, .add = &.{f3}, .remove = &.{f2.path}, .deletes = &.{v2} }, &tt.d);
    try testing.expectEqualStrings("1", summaryOf(&t, "total-delete-files"));
    try testing.expectEqualStrings("3", summaryOf(&t, "total-position-deletes"));
    try testing.expectEqualStrings("1", summaryOf(&t, "removed-dvs"));
    try testing.expectEqualStrings("2", summaryOf(&t, "total-data-files"));
    // The rewritten data manifest (f1 existing, f2 deleted) gets new row
    // ids for f1's 10 rows, the new one 4: 15 + 10 + 4.
    try testing.expectEqual(29, schema_mod.integerField(t.meta, "next-row-id"));
    var dvs: usize = 0;
    for (t.files) |f| if (f.dv) |v| {
        dvs += 1;
        try testing.expectEqual(3, v.cardinality);
    };
    try testing.expectEqual(1, dvs);

    // Removing f1 removes its vector.
    try t.commit(.{ .operation = .delete, .remove = &.{f1.path} }, &tt.d);
    try testing.expectEqualStrings("0", summaryOf(&t, "total-delete-files"));
    try testing.expectEqualStrings("0", summaryOf(&t, "total-position-deletes"));
    try testing.expectEqual(1, t.files.len);
    try testing.expect(t.files[0].dv == null);
    // A vector of a file that is gone conflicts.
    const v3 = try testVector(&tt, f1, 10, &.{0});
    try testing.expectError(error.Sql, t.commit(.{ .operation = .delete, .deletes = &.{v3} }, &tt.d));
}

test "a table of format version 2 is upgraded by its next commit (deletion-vectors D5)" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    const a = tt.arena_state.allocator();
    {
        var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
        defer t.deinit();
        try t.commit(.{ .operation = .append, .add = &.{try tt.file(6)} }, &tt.d);
    }
    _ = a;
    try downgradeForTests(testing.allocator, testing.io, tt.dir, &tt.d);
    var t = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer t.deinit();
    try testing.expectEqual(2, schema_mod.integerField(t.meta, "format-version"));
    try t.commit(.{ .operation = .append, .add = &.{try tt.file(2)} }, &tt.d);
    try testing.expectEqual(3, schema_mod.integerField(t.meta, "format-version"));
    // Both manifests get row ids: the carried one 0..5, the new one 6..7.
    try testing.expectEqual(8, schema_mod.integerField(t.meta, "next-row-id"));
    try testing.expectEqual(0, schema_mod.integerField(t.currentSnapshot().?, "first-row-id"));
}

test "a manifest whose entries are all deleted is not carried on (table-file-layout D6)" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
    defer t.deinit();
    const f1 = try tt.file(3);
    const f2 = try tt.file(5);
    try t.commit(.{ .operation = .append, .add = &.{f1} }, &tt.d);
    try t.commit(.{ .operation = .append, .add = &.{f2} }, &tt.d);
    // f1's manifest is rewritten with its entry deleted.
    const f3 = try tt.file(2);
    try t.commit(.{ .operation = .overwrite, .add = &.{f3}, .remove = &.{f1.path} }, &tt.d);
    try testing.expectEqual(3, t.manifests.len);
    // The next commit leaves it out.
    const f4 = try tt.file(1);
    try t.commit(.{ .operation = .append, .add = &.{f4} }, &tt.d);
    try testing.expectEqual(3, t.manifests.len);
    try testing.expectEqual(8, rowCount(&t));
    for (t.entries) |es| {
        var live = false;
        for (es) |e| live = live or e.status != .deleted;
        try testing.expect(live);
    }
    var r = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer r.deinit();
    try testing.expectEqual(8, rowCount(&r));
    try testing.expectEqual(3, r.files.len);
}

test "a concurrent append is rebased; a concurrent removal of the same file conflicts" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
    defer t.deinit();
    const f1 = try tt.file(3);
    try t.commit(.{ .operation = .append, .add = &.{f1} }, &tt.d);

    // Two writers start from version 2.
    var w1 = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer w1.deinit();
    var w2 = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer w2.deinit();
    const f2 = try tt.file(4);
    const f3 = try tt.file(5);
    try w1.commit(.{ .operation = .append, .add = &.{f2} }, &tt.d);
    try w2.commit(.{ .operation = .append, .add = &.{f3} }, &tt.d);
    try testing.expectEqual(4, w2.version);
    try testing.expectEqual(12, rowCount(&w2));

    // Two writers delete from f1, both starting from version 4.
    var w3 = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer w3.deinit();
    var w4 = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer w4.deinit();
    try w3.commit(.{ .operation = .delete, .remove = &.{f1.path} }, &tt.d);
    // The path from w4's own file list, which the retry frees.
    const own = for (w4.files) |f| {
        if (std.mem.eql(u8, f.location, f1.path)) break f.location;
    } else return error.TestUnexpectedResult;
    try testing.expectError(error.Sql, w4.commit(.{ .operation = .delete, .remove = &.{own} }, &tt.d));
    try testing.expectEqual(types.diagnostic.Category.conflict, tt.d.category);
    try testing.expectStringStartsWith(tt.d.message, "a concurrent commit removed");

    // The loser left no files behind: only the winner's manifests remain.
    var r = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer r.deinit();
    try testing.expectEqual(5, r.version);
    try testing.expectEqual(9, rowCount(&r));

    // A replace conflicts with any concurrent change.
    var w5 = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer w5.deinit();
    try r.commit(.{ .operation = .append, .add = &.{try tt.file(1)} }, &tt.d);
    const a = tt.arena_state.allocator();
    var all: std.ArrayList([]const u8) = .empty;
    for (w5.files) |f| try all.append(a, try a.dupe(u8, f.location));
    try testing.expectError(error.Sql, w5.commit(.{ .operation = .overwrite, .remove = all.items, .remove_all = true }, &tt.d));
    try testing.expectEqual(types.diagnostic.Category.conflict, tt.d.category);
}

test "a hint behind the newest version, and a missing table" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
    defer t.deinit();
    try t.commit(.{ .operation = .append, .add = &.{try tt.file(3)} }, &tt.d);
    // A writer that crashed after creating v2 but before the hint.
    try writeHint(testing.io, tt.arena_state.allocator(), t.dir.?, 1, &tt.d);
    var r = try Table.open(testing.allocator, testing.io, tt.dir, &tt.d);
    defer r.deinit();
    try testing.expectEqual(2, r.version);
    try testing.expectError(error.Sql, Table.open(testing.allocator, testing.io, "/no/such/table", &tt.d));
}

test "a commit that keeps two snapshots" {
    var tt: TestTable = undefined;
    try tt.init();
    defer tt.deinit();
    var t = try Table.create(testing.allocator, testing.io, tt.dir, &test_columns, &tt.d);
    defer t.deinit();
    for (0..3) |i| {
        const f = try tt.file(@intCast(i + 1));
        try t.commit(.{ .operation = .append, .add = &.{f}, .keep_snapshots = 2 }, &tt.d);
    }
    try testing.expectEqual(4, t.version);
    try testing.expectEqual(6, rowCount(&t));
    try testing.expectEqual(3, t.files.len);
    const snapshots = arrayField(t.meta, "snapshots").?;
    try testing.expectEqual(2, snapshots.len);
    try testing.expectEqual(3, schema_mod.integerField(snapshots[1].object, "sequence-number"));
    const log = arrayField(t.meta, "snapshot-log").?;
    try testing.expectEqual(2, log.len);
    try testing.expectEqual(schema_mod.integerField(snapshots[0].object, "snapshot-id"), schema_mod.integerField(log[0].object, "snapshot-id"));
    const metadata_log = arrayField(t.meta, "metadata-log").?;
    try testing.expectEqual(1, metadata_log.len);
    const previous = switch (metadata_log[0].object.get("metadata-file").?) {
        .string => |x| x,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectStringEndsWith(previous, "v3.metadata.json");
}
