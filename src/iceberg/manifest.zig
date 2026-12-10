//! Iceberg manifests and manifest lists as Avro files (step 10.1; format
//! version 3 since change deletion-vectors): the schemas we write,
//! reading entries from files any writer made (fields found by field id),
//! and adapting records read from other writers' files to our schemas, so
//! a commit can carry them over. Delete manifests hold deletion vectors.
const std = @import("std");
const avro = @import("avro.zig");

pub const Error = error{ Corrupt, OutOfMemory };

/// `manifest_entry` of format version 3 with the `data_file` fields we
/// write; field ids from the Iceberg specification.
pub const entry_schema_json =
    \\{"type":"record","name":"manifest_entry","fields":[
    \\{"name":"status","type":"int","field-id":0},
    \\{"name":"snapshot_id","type":["null","long"],"default":null,"field-id":1},
    \\{"name":"sequence_number","type":["null","long"],"default":null,"field-id":3},
    \\{"name":"file_sequence_number","type":["null","long"],"default":null,"field-id":4},
    \\{"name":"data_file","type":{"type":"record","name":"r2","fields":[
    \\{"name":"content","type":"int","field-id":134},
    \\{"name":"file_path","type":"string","field-id":100},
    \\{"name":"file_format","type":"string","field-id":101},
    \\{"name":"partition","type":{"type":"record","name":"r102","fields":[]},"field-id":102},
    \\{"name":"record_count","type":"long","field-id":103},
    \\{"name":"file_size_in_bytes","type":"long","field-id":104},
    \\{"name":"column_sizes","type":["null",{"type":"array","items":{"type":"record","name":"k117_v118","fields":[{"name":"key","type":"int","field-id":117},{"name":"value","type":"long","field-id":118}]},"logicalType":"map"}],"default":null,"field-id":108},
    \\{"name":"value_counts","type":["null",{"type":"array","items":{"type":"record","name":"k119_v120","fields":[{"name":"key","type":"int","field-id":119},{"name":"value","type":"long","field-id":120}]},"logicalType":"map"}],"default":null,"field-id":109},
    \\{"name":"null_value_counts","type":["null",{"type":"array","items":{"type":"record","name":"k121_v122","fields":[{"name":"key","type":"int","field-id":121},{"name":"value","type":"long","field-id":122}]},"logicalType":"map"}],"default":null,"field-id":110},
    \\{"name":"lower_bounds","type":["null",{"type":"array","items":{"type":"record","name":"k126_v127","fields":[{"name":"key","type":"int","field-id":126},{"name":"value","type":"bytes","field-id":127}]},"logicalType":"map"}],"default":null,"field-id":125},
    \\{"name":"upper_bounds","type":["null",{"type":"array","items":{"type":"record","name":"k129_v130","fields":[{"name":"key","type":"int","field-id":129},{"name":"value","type":"bytes","field-id":130}]},"logicalType":"map"}],"default":null,"field-id":128},
    \\{"name":"key_metadata","type":["null","bytes"],"default":null,"field-id":131},
    \\{"name":"split_offsets","type":["null",{"type":"array","items":"long","element-id":133}],"default":null,"field-id":132},
    \\{"name":"sort_order_id","type":["null","int"],"default":null,"field-id":140},
    \\{"name":"first_row_id","type":["null","long"],"default":null,"field-id":142},
    \\{"name":"referenced_data_file","type":["null","string"],"default":null,"field-id":143},
    \\{"name":"content_offset","type":["null","long"],"default":null,"field-id":144},
    \\{"name":"content_size_in_bytes","type":["null","long"],"default":null,"field-id":145}
    \\]},"field-id":2}
    \\]}
;

/// `manifest_file` of format version 3.
pub const list_schema_json =
    \\{"type":"record","name":"manifest_file","fields":[
    \\{"name":"manifest_path","type":"string","field-id":500},
    \\{"name":"manifest_length","type":"long","field-id":501},
    \\{"name":"partition_spec_id","type":"int","field-id":502},
    \\{"name":"content","type":"int","field-id":517},
    \\{"name":"sequence_number","type":"long","field-id":515},
    \\{"name":"min_sequence_number","type":"long","field-id":516},
    \\{"name":"added_snapshot_id","type":"long","field-id":503},
    \\{"name":"added_files_count","type":"int","field-id":504},
    \\{"name":"existing_files_count","type":"int","field-id":505},
    \\{"name":"deleted_files_count","type":"int","field-id":506},
    \\{"name":"added_rows_count","type":"long","field-id":512},
    \\{"name":"existing_rows_count","type":"long","field-id":513},
    \\{"name":"deleted_rows_count","type":"long","field-id":514},
    \\{"name":"partitions","type":["null",{"type":"array","items":{"type":"record","name":"r508","fields":[{"name":"contains_null","type":"boolean","field-id":509},{"name":"contains_nan","type":["null","boolean"],"default":null,"field-id":518},{"name":"lower_bound","type":["null","bytes"],"default":null,"field-id":510},{"name":"upper_bound","type":["null","bytes"],"default":null,"field-id":511}]},"element-id":508}],"default":null,"field-id":507},
    \\{"name":"key_metadata","type":["null","bytes"],"default":null,"field-id":519},
    \\{"name":"first_row_id","type":["null","long"],"default":null,"field-id":520}
    \\]}
;

pub const Status = enum(i32) { existing = 0, added = 1, deleted = 2 };

/// The schemas above, parsed once per table.
pub const Schemas = struct {
    entry: avro.Schema,
    list: avro.Schema,

    pub fn init(arena: std.mem.Allocator) error{OutOfMemory}!Schemas {
        return .{
            .entry = avro.parseSchema(arena, entry_schema_json) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Corrupt => unreachable, // a constant
            },
            .list = avro.parseSchema(arena, list_schema_json) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Corrupt => unreachable,
            },
        };
    }

    pub fn dataFile(s: Schemas) *const avro.Record {
        return s.entry.record.fields[4].type.record;
    }
};

/// One entry of a manifest list.
pub const ManifestFile = struct {
    path: []const u8,
    /// 0 data, 1 deletes.
    content: i64,
    sequence_number: i64,
    /// The record as read, for carrying it over.
    record: avro.Value,
};

pub fn readList(arena: std.mem.Allocator, bytes: []const u8) Error![]ManifestFile {
    const f = try avro.readFile(arena, bytes);
    const out = try arena.alloc(ManifestFile, f.records.len);
    for (out, f.records) |*m, r| {
        const rec = switch (r) {
            .record => |x| x,
            else => return error.Corrupt,
        };
        m.* = .{
            .path = (rec.getById(500) orelse return error.Corrupt).text() orelse return error.Corrupt,
            .content = if (rec.getById(517)) |c| c.integer() orelse 0 else 0,
            .sequence_number = if (rec.getById(515)) |s| s.integer() orelse 0 else 0,
            .record = r,
        };
    }
    return out;
}

/// One entry of a manifest, its inherited values resolved.
pub const Entry = struct {
    status: Status,
    snapshot_id: i64,
    /// Data and file sequence numbers.
    sequence_number: i64,
    file_sequence_number: i64,
    path: []const u8,
    record_count: i64,
    file_size: i64,
    /// 0 data, 1 position deletes, 2 equality deletes.
    content: i64,
    /// A deletion vector's data file, blob offset and size.
    referenced: ?[]const u8 = null,
    content_offset: ?i64 = null,
    content_size: ?i64 = null,
    file_format: []const u8 = "",
    /// The `data_file` record as read.
    data_file: avro.Value,
};

/// The entries of a manifest whose list entry is `m`, which added it in
/// snapshot `added_snapshot`.
pub fn readManifest(arena: std.mem.Allocator, bytes: []const u8, m: ManifestFile) Error![]Entry {
    const f = try avro.readFile(arena, bytes);
    const added_snapshot: i64 = if (m.record.record.getById(503)) |v| v.integer() orelse 0 else 0;
    const out = try arena.alloc(Entry, f.records.len);
    for (out, f.records) |*e, r| {
        const rec = switch (r) {
            .record => |x| x,
            else => return error.Corrupt,
        };
        const status = (rec.getById(0) orelse return error.Corrupt).integer() orelse return error.Corrupt;
        if (status < 0 or status > 2) return error.Corrupt;
        const df_value = rec.getById(2) orelse return error.Corrupt;
        const df = switch (df_value) {
            .record => |x| x,
            else => return error.Corrupt,
        };
        // Null snapshot ids and sequence numbers are inherited from the
        // manifest list entry.
        const seq = optionalInt(rec.getById(3)) orelse m.sequence_number;
        e.* = .{
            .status = @fromBackingInt(@intCast(status)),
            .snapshot_id = optionalInt(rec.getById(1)) orelse added_snapshot,
            .sequence_number = seq,
            .file_sequence_number = optionalInt(rec.getById(4)) orelse seq,
            .path = (df.getById(100) orelse return error.Corrupt).text() orelse return error.Corrupt,
            .record_count = (df.getById(103) orelse return error.Corrupt).integer() orelse return error.Corrupt,
            .file_size = (df.getById(104) orelse return error.Corrupt).integer() orelse return error.Corrupt,
            .content = if (df.getById(134)) |c| c.integer() orelse 0 else 0,
            .referenced = if (df.getById(143)) |ref| ref.text() else null,
            .content_offset = optionalInt(df.getById(144)),
            .content_size = optionalInt(df.getById(145)),
            .file_format = if (df.getById(101)) |fmt| fmt.text() orelse "" else "",
            .data_file = df_value,
        };
    }
    return out;
}

fn optionalInt(v: ?avro.Value) ?i64 {
    return (v orelse return null).integer();
}

/// What a data file holds of one column.
pub const ColumnStats = struct {
    id: i32,
    size: i64,
    values: i64,
    nulls: i64,
    bounds: ?[2][]const u8,
};

/// A `data_file` record of a Parquet file we wrote.
pub fn dataFileRecord(a: std.mem.Allocator, s: Schemas, path: []const u8, record_count: i64, size: i64, columns: []const ColumnStats) error{OutOfMemory}!avro.Value {
    const r = s.dataFile();
    const map = struct {
        fn of(al: std.mem.Allocator, field: avro.Field, cols: []const ColumnStats, comptime what: enum { size, values, nulls, lower, upper }) error{OutOfMemory}!avro.Value {
            const kv = field.type.@"union"[1].array.record;
            var items: std.ArrayList(avro.Value) = .empty;
            for (cols) |c| {
                const v: avro.Value = switch (what) {
                    .size => .{ .long = c.size },
                    .values => .{ .long = c.values },
                    .nulls => .{ .long = c.nulls },
                    .lower => .{ .bytes = (c.bounds orelse continue)[0] },
                    .upper => .{ .bytes = (c.bounds orelse continue)[1] },
                };
                try items.append(al, .{ .record = .{ .schema = kv, .values = try al.dupe(avro.Value, &.{ .{ .int = c.id }, v }) } });
            }
            return .{ .array = items.items };
        }
    };
    const values = try a.alloc(avro.Value, r.fields.len);
    values[0] = .{ .int = 0 };
    values[1] = .{ .string = path };
    values[2] = .{ .string = "PARQUET" };
    values[3] = .{ .record = .{ .schema = r.fields[3].type.record, .values = &.{} } };
    values[4] = .{ .long = record_count };
    values[5] = .{ .long = size };
    values[6] = try map.of(a, r.fields[6], columns, .size);
    values[7] = try map.of(a, r.fields[7], columns, .values);
    values[8] = try map.of(a, r.fields[8], columns, .nulls);
    values[9] = try map.of(a, r.fields[9], columns, .lower);
    values[10] = try map.of(a, r.fields[10], columns, .upper);
    @memset(values[11..], .null);
    return .{ .record = .{ .schema = r, .values = values } };
}

/// A `data_file` record of a deletion vector: a blob of the Puffin file
/// at `path` (`size` bytes) at `offset`, `length` bytes, holding
/// `cardinality` positions of the data file `referenced`.
pub fn deletionVectorRecord(a: std.mem.Allocator, s: Schemas, path: []const u8, size: i64, referenced: []const u8, offset: i64, length: i64, cardinality: i64) error{OutOfMemory}!avro.Value {
    const r = s.dataFile();
    const values = try a.alloc(avro.Value, r.fields.len);
    @memset(values, .null);
    values[0] = .{ .int = 1 };
    values[1] = .{ .string = path };
    values[2] = .{ .string = "PUFFIN" };
    values[3] = .{ .record = .{ .schema = r.fields[3].type.record, .values = &.{} } };
    values[4] = .{ .long = cardinality };
    values[5] = .{ .long = size };
    values[15] = .{ .string = referenced };
    values[16] = .{ .long = offset };
    values[17] = .{ .long = length };
    return .{ .record = .{ .schema = r, .values = values } };
}

/// A manifest entry record.
pub fn entryRecord(a: std.mem.Allocator, s: Schemas, status: Status, snapshot_id: ?i64, sequence_number: ?i64, file_sequence_number: ?i64, data_file: avro.Value) Error!avro.Value {
    const opt = struct {
        fn of(v: ?i64) avro.Value {
            return if (v) |x| .{ .long = x } else .null;
        }
    };
    const r = s.entry.record;
    return .{ .record = .{ .schema = r, .values = try a.dupe(avro.Value, &.{
        .{ .int = @backingInt(status) },
        opt.of(snapshot_id),
        opt.of(sequence_number),
        opt.of(file_sequence_number),
        try adapt(a, data_file, r.fields[4].type),
    }) } };
}

/// `v`, read with some writer's schema, as a value of schema `dst`:
/// record fields matched by field id (by name where `dst` has none), fields
/// `v` lacks NULL, unions resolved to the branch that fits. A required
/// field that cannot be filled is corrupt input.
pub fn adapt(a: std.mem.Allocator, v: avro.Value, dst: avro.Schema) Error!avro.Value {
    switch (dst) {
        .@"union" => |branches| {
            if (v == .null) {
                for (branches) |b| if (b == .null) return .null;
                return error.Corrupt;
            }
            for (branches) |b| {
                if (b == .null) continue;
                return adapt(a, v, b);
            }
            return error.Corrupt;
        },
        .record => |r| {
            const src = switch (v) {
                .record => |x| x,
                else => return error.Corrupt,
            };
            const values = try a.alloc(avro.Value, r.fields.len);
            for (values, r.fields) |*out, f| {
                const found = if (f.id) |id| src.getById(id) else src.get(f.name);
                out.* = try adapt(a, found orelse .null, f.type);
            }
            return .{ .record = .{ .schema = r, .values = values } };
        },
        .array => |items| {
            const list = switch (v) {
                .array => |x| x,
                else => return error.Corrupt,
            };
            const out = try a.alloc(avro.Value, list.len);
            for (out, list) |*o, item| o.* = try adapt(a, item, items.*);
            return .{ .array = out };
        },
        .null => return if (v == .null) .null else error.Corrupt,
        .int, .long => return if (v.integer()) |i| switch (dst) {
            .int => .{ .int = std.math.cast(i32, i) orelse return error.Corrupt },
            else => .{ .long = i },
        } else error.Corrupt,
        .string, .bytes => return if (v.text()) |t| switch (dst) {
            .string => .{ .string = t },
            else => .{ .bytes = t },
        } else error.Corrupt,
        .boolean => return if (v == .boolean) v else error.Corrupt,
        else => return error.Corrupt,
    }
}

/// A manifest list entry record.
pub const ListEntry = struct {
    path: []const u8,
    /// 0 data, 1 deletes.
    content: i32 = 0,
    length: i64,
    sequence_number: i64,
    min_sequence_number: i64,
    added_snapshot_id: i64,
    added_files: i32,
    existing_files: i32,
    deleted_files: i32,
    added_rows: i64,
    existing_rows: i64,
    deleted_rows: i64,
};

pub fn listRecord(a: std.mem.Allocator, s: Schemas, e: ListEntry) error{OutOfMemory}!avro.Value {
    return .{ .record = .{ .schema = s.list.record, .values = try a.dupe(avro.Value, &.{
        .{ .string = e.path },
        .{ .long = e.length },
        .{ .int = 0 },
        .{ .int = e.content },
        .{ .long = e.sequence_number },
        .{ .long = e.min_sequence_number },
        .{ .long = e.added_snapshot_id },
        .{ .int = e.added_files },
        .{ .int = e.existing_files },
        .{ .int = e.deleted_files },
        .{ .long = e.added_rows },
        .{ .long = e.existing_rows },
        .{ .long = e.deleted_rows },
        .{ .array = &.{} },
        .null,
        .null,
    }) } };
}

/// Field indexes of a manifest list record of our schema.
pub const list_content = 3;
pub const list_added_rows = 10;
pub const list_existing_rows = 11;
pub const list_first_row_id = 15;

// Tests

const testing = std.testing;

test "a manifest and its list round-trip, inherited values resolved" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Schemas.init(a);
    const df = try dataFileRecord(a, s, "/t/data/a.parquet", 3, 1000, &.{
        .{ .id = 1, .size = 40, .values = 3, .nulls = 1, .bounds = .{ "a", "z" } },
        .{ .id = 2, .size = 50, .values = 3, .nulls = 3, .bounds = null },
    });
    const entries = [_]avro.Value{
        try entryRecord(a, s, .added, null, null, null, df),
        try entryRecord(a, s, .existing, 5, 2, 2, df),
    };
    var bytes: std.ArrayList(u8) = .empty;
    try avro.writeFile(a, &bytes, entry_schema_json, s.entry, &.{}, &entries, @splat(1));
    var list_bytes: std.ArrayList(u8) = .empty;
    const le = try listRecord(a, s, .{ .path = "/t/metadata/m.avro", .length = @intCast(bytes.items.len), .sequence_number = 7, .min_sequence_number = 2, .added_snapshot_id = 99, .added_files = 1, .existing_files = 1, .deleted_files = 0, .added_rows = 3, .existing_rows = 3, .deleted_rows = 0 });
    try avro.writeFile(a, &list_bytes, list_schema_json, s.list, &.{}, &.{le}, @splat(2));

    const list = try readList(a, list_bytes.items);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("/t/metadata/m.avro", list[0].path);
    try testing.expectEqual(7, list[0].sequence_number);
    const read = try readManifest(a, bytes.items, list[0]);
    try testing.expectEqual(Status.added, read[0].status);
    try testing.expectEqual(99, read[0].snapshot_id);
    try testing.expectEqual(7, read[0].sequence_number);
    try testing.expectEqual(7, read[0].file_sequence_number);
    try testing.expectEqual(5, read[1].snapshot_id);
    try testing.expectEqual(2, read[1].sequence_number);
    try testing.expectEqualStrings("/t/data/a.parquet", read[0].path);
    try testing.expectEqual(3, read[0].record_count);
    const lower = read[0].data_file.record.getById(125).?.array;
    try testing.expectEqual(@as(usize, 1), lower.len);
    try testing.expectEqualStrings("a", lower[0].record.getById(127).?.bytes);
    try testing.expectEqual(3, read[0].data_file.record.getById(110).?.array[1].record.getById(122).?.long);
}

test "adapt matches fields by id and fills missing optional ones" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Schemas.init(a);
    // Another writer's data_file: different names and order, an extra
    // field, no statistics.
    const other = try avro.parseSchema(a,
        \\{"type":"record","name":"df","fields":[
        \\{"name":"path","type":"string","field-id":100},
        \\{"name":"extra","type":"int","field-id":999},
        \\{"name":"fmt","type":"string","field-id":101},
        \\{"name":"content","type":"int","field-id":134},
        \\{"name":"partition","type":{"type":"record","name":"p","fields":[]},"field-id":102},
        \\{"name":"records","type":"long","field-id":103},
        \\{"name":"size","type":"long","field-id":104}]}
    );
    const v: avro.Value = .{ .record = .{ .schema = other.record, .values = &.{
        .{ .string = "/x.parquet" },                                                      .{ .int = 1 },   .{ .string = "PARQUET" }, .{ .int = 0 },
        .{ .record = .{ .schema = other.record.fields[4].type.record, .values = &.{} } }, .{ .long = 10 }, .{ .long = 20 },
    } } };
    const e = try entryRecord(a, s, .existing, 1, 1, 1, v);
    var bytes: std.ArrayList(u8) = .empty;
    try avro.writeFile(a, &bytes, entry_schema_json, s.entry, &.{}, &.{e}, @splat(1));
    const back = (try avro.readFile(a, bytes.items)).records[0].record.getById(2).?.record;
    try testing.expectEqualStrings("/x.parquet", back.getById(100).?.string);
    try testing.expectEqual(10, back.getById(103).?.long);
    try testing.expect(back.getById(108).? == .null);
    // A required field missing is corrupt.
    const missing: avro.Value = .{ .record = .{ .schema = other.record, .values = &.{
        .null,                                                                            .{ .int = 1 },   .{ .string = "PARQUET" }, .{ .int = 0 },
        .{ .record = .{ .schema = other.record.fields[4].type.record, .values = &.{} } }, .{ .long = 10 }, .{ .long = 20 },
    } } };
    try testing.expectError(error.Corrupt, entryRecord(a, s, .existing, 1, 1, 1, missing));
}
