//! The Flight SQL metadata calls (flight-sql spec, "Catalog metadata",
//! "Type information" and "Keys"; design D1 to D7 of flight-sql-metadata):
//! catalogs, schemas, tables and primary keys are queries over
//! `information_schema` run in the token's session, so they show what SQL
//! shows; the table types and the type info are constant tables. Rows are
//! copied out of the results and built into Arrow arrays of the schemas the
//! protocol fixes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const session = @import("../session.zig");
const wire = @import("../wire.zig");
const flight = wire.flight;
const arrow = wire.arrow;
const results = @import("results.zig");

/// A metadata command, decoded.
pub const Request = union(enum) {
    catalogs,
    db_schemas: flight.CommandGetDbSchemas,
    tables: flight.CommandGetTables,
    table_types,
    type_info: ?i32,
    primary_keys: flight.TableRef,
    /// `GetExportedKeys`, `GetImportedKeys`, `GetCrossReference`: no
    /// rows, since there are no foreign keys.
    foreign_keys,

    /// The request of `command` (packed as `value`); null when `command`
    /// is no metadata command, `error.Malformed` when `value` does not
    /// decode.
    pub fn decode(a: Allocator, command: flight.Command, value: []const u8) error{ Malformed, OutOfMemory }!?Request {
        return switch (command) {
            .CommandGetCatalogs => .catalogs,
            .CommandGetDbSchemas => .{ .db_schemas = flight.CommandGetDbSchemas.decode(value) catch return error.Malformed },
            .CommandGetTables => .{ .tables = flight.CommandGetTables.decode(a, value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Malformed,
            } },
            .CommandGetTableTypes => .table_types,
            .CommandGetXdbcTypeInfo => .{ .type_info = (flight.CommandGetXdbcTypeInfo.decode(value) catch return error.Malformed).data_type },
            .CommandGetPrimaryKeys => .{ .primary_keys = flight.TableRef.decode(value) catch return error.Malformed },
            .CommandGetExportedKeys, .CommandGetImportedKeys => blk: {
                _ = flight.TableRef.decode(value) catch return error.Malformed;
                break :blk .foreign_keys;
            },
            .CommandGetCrossReference => blk: {
                _ = flight.CommandGetCrossReference.decode(value) catch return error.Malformed;
                break :blk .foreign_keys;
            },
            else => null,
        };
    }

    /// The result schema the protocol fixes for the request.
    pub fn fields(r: Request) []const arrow.Field {
        return switch (r) {
            .catalogs => &catalogs_fields,
            .db_schemas => &db_schemas_fields,
            .tables => |t| if (t.include_schema) &tables_schema_fields else tables_schema_fields[0..4],
            .table_types => &table_types_fields,
            .type_info => &type_info_fields,
            .primary_keys => &primary_keys_fields,
            .foreign_keys => &foreign_keys_fields,
        };
    }
};

const utf8: arrow.Type = .utf8;
const int32: arrow.Type = .{ .int = .{ .bits = 32, .signed = true } };
const uint8: arrow.Type = .{ .int = .{ .bits = 8, .signed = false } };

fn optional(name: []const u8, t: arrow.Type) arrow.Field {
    return .{ .name = name, .type = t };
}

fn required(name: []const u8, t: arrow.Type) arrow.Field {
    return .{ .name = name, .nullable = false, .type = t };
}

const catalogs_fields = [_]arrow.Field{required("catalog_name", utf8)};
const db_schemas_fields = [_]arrow.Field{ optional("catalog_name", utf8), required("db_schema_name", utf8) };
const tables_schema_fields = [_]arrow.Field{
    optional("catalog_name", utf8),
    optional("db_schema_name", utf8),
    required("table_name", utf8),
    required("table_type", utf8),
    required("table_schema", .binary),
};
const table_types_fields = [_]arrow.Field{required("table_type", utf8)};
const primary_keys_fields = [_]arrow.Field{
    optional("catalog_name", utf8),
    optional("db_schema_name", utf8),
    required("table_name", utf8),
    required("column_name", utf8),
    optional("key_name", utf8),
    required("key_sequence", int32),
};
const foreign_keys_fields = [_]arrow.Field{
    optional("pk_catalog_name", utf8),
    optional("pk_db_schema_name", utf8),
    required("pk_table_name", utf8),
    required("pk_column_name", utf8),
    optional("fk_catalog_name", utf8),
    optional("fk_db_schema_name", utf8),
    required("fk_table_name", utf8),
    required("fk_column_name", utf8),
    required("key_sequence", int32),
    optional("fk_key_name", utf8),
    optional("pk_key_name", utf8),
    required("update_rule", uint8),
    required("delete_rule", uint8),
};
const create_params_item = [_]arrow.Field{required("item", utf8)};
const type_info_fields = [_]arrow.Field{
    required("type_name", utf8),
    required("data_type", int32),
    optional("column_size", int32),
    optional("literal_prefix", utf8),
    optional("literal_suffix", utf8),
    .{ .name = "create_params", .type = .list, .children = &create_params_item },
    required("nullable", int32),
    required("case_sensitive", .bool),
    required("searchable", int32),
    optional("unsigned_attribute", .bool),
    required("fixed_prec_scale", .bool),
    optional("auto_increment", .bool),
    optional("local_type_name", utf8),
    optional("minimum_scale", int32),
    optional("maximum_scale", int32),
    required("sql_data_type", int32),
    optional("datetime_subcode", int32),
    optional("num_prec_radix", int32),
    optional("interval_precision", int32),
};

/// A cell of an answer.
pub const Cell = union(enum) {
    null,
    text: []const u8,
    int: i64,
    boolean: bool,
    texts: []const []const u8,
};

/// An answer's rows, cells in `a`.
pub const Rows = struct {
    fields: []const arrow.Field,
    rows: []const []const Cell,
};

/// A failed query: the category's text as the CLI shows it.
pub const Failure = struct {
    category: types.Category,
    message: []const u8,
};

pub const Answer = union(enum) {
    rows: Rows,
    failure: Failure,
};

/// The rows of `r`, read now in `s`.
pub fn answer(a: Allocator, s: *session.Session, r: Request) Allocator.Error!Answer {
    const out_fields = r.fields();
    switch (r) {
        .catalogs => return query(a, s, out_fields, "SELECT catalog_name FROM information_schema.catalogs ORDER BY 1"),
        .db_schemas => |c| {
            var w: Where = .{ .a = a };
            try w.equal("catalog_name", c.catalog);
            try w.like("schema_name", c.db_schema_filter_pattern);
            return query(a, s, out_fields, try std.fmt.allocPrint(a, "SELECT catalog_name, schema_name FROM information_schema.schemata{s} ORDER BY 1, 2", .{w.text.items}));
        },
        .tables => |c| return tables(a, s, c),
        .table_types => return .{ .rows = .{ .fields = out_fields, .rows = try constantRows(a, &.{ &.{.{ .text = "SYSTEM TABLE" }}, &.{.{ .text = "TABLE" }}, &.{.{ .text = "VIEW" }} }) } },
        .type_info => |code| return .{ .rows = .{ .fields = out_fields, .rows = try typeInfo(a, code) } },
        .primary_keys => |c| {
            var w: Where = .{ .a = a };
            try w.raw("c.constraint_type = 'PRIMARY KEY'");
            try w.equal("k.table_name", c.table);
            try w.equal("k.table_schema", c.db_schema);
            try w.equal("k.table_catalog", c.catalog);
            const text = try std.fmt.allocPrint(a,
                \\SELECT k.table_catalog, k.table_schema, k.table_name, k.column_name, k.constraint_name, k.ordinal_position
                \\FROM information_schema.key_column_usage AS k JOIN information_schema.table_constraints AS c
                \\ON c.constraint_catalog = k.constraint_catalog AND c.constraint_schema = k.constraint_schema
                \\AND c.table_name = k.table_name AND c.constraint_name = k.constraint_name{s}
                \\ORDER BY 1, 2, 3, 6
            , .{w.text.items});
            return query(a, s, out_fields, text);
        },
        .foreign_keys => return .{ .rows = .{ .fields = out_fields, .rows = &.{} } },
    }
}

/// `GetTables`: the rows of `information_schema.tables`, their types
/// renamed, filtered by type, and with `include_schema` each object's
/// schema (design D3).
fn tables(a: Allocator, s: *session.Session, c: flight.CommandGetTables) Allocator.Error!Answer {
    var w: Where = .{ .a = a };
    try w.equal("table_catalog", c.catalog);
    try w.like("table_schema", c.db_schema_filter_pattern);
    try w.like("table_name", c.table_name_filter_pattern);
    const text = try std.fmt.allocPrint(a,
        \\SELECT table_catalog, table_schema, table_name,
        \\CASE WHEN table_schema = 'information_schema' THEN 'SYSTEM TABLE' WHEN table_type = 'BASE TABLE' THEN 'TABLE' ELSE table_type END
        \\FROM information_schema.tables{s} ORDER BY 1, 2, 3
    , .{w.text.items});
    const fields = (Request{ .tables = c }).fields();
    var listed = switch (try query(a, s, fields, text)) {
        .failure => |f| return .{ .failure = f },
        .rows => |r| r,
    };
    var kept: std.ArrayList([]const Cell) = .empty;
    for (listed.rows) |row| {
        if (c.table_types.len > 0) {
            for (c.table_types) |t| {
                if (std.mem.eql(u8, t, row[3].text)) break;
            } else continue;
        }
        try kept.append(a, row);
    }
    listed.rows = kept.items;
    if (!c.include_schema) return .{ .rows = listed };

    // Which columns are NOT NULL, per object, in column order.
    const nullable_text = try std.fmt.allocPrint(a, "SELECT table_catalog, table_schema, table_name, is_nullable FROM information_schema.columns{s} ORDER BY table_catalog, table_schema, table_name, ordinal_position", .{w.text.items});
    const column_fields = [_]arrow.Field{ optional("c", utf8), optional("s", utf8), optional("t", utf8), optional("n", utf8) };
    const nullability = switch (try query(a, s, &column_fields, nullable_text)) {
        .failure => |f| return .{ .failure = f },
        .rows => |r| r.rows,
    };
    var not_null: std.StringHashMapUnmanaged(std.ArrayList(bool)) = .empty;
    for (nullability) |row| {
        const key = try objectKey(a, row[0].text, row[1].text, row[2].text);
        const gop = try not_null.getOrPut(a, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, std.mem.eql(u8, row[3].text, "NO"));
    }
    const with_schema = try a.alloc([]const Cell, listed.rows.len);
    for (with_schema, listed.rows) |*o, row| {
        const cells = try a.alloc(Cell, 5);
        @memcpy(cells[0..4], row[0..4]);
        const flags = if (not_null.get(try objectKey(a, row[0].text, row[1].text, row[2].text))) |l| l.items else &.{};
        cells[4] = .{ .text = try tableSchema(a, s, row[0].text, row[1].text, row[2].text, flags) };
        o.* = cells;
    }
    listed.rows = with_schema;
    return .{ .rows = listed };
}

fn objectKey(a: Allocator, catalog: []const u8, schema: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}\x00{s}\x00{s}", .{ catalog, schema, name });
}

/// The encapsulated IPC schema of `SELECT * FROM` the object, bound but
/// not run; no fields when it does not bind (a view whose query no longer
/// does). `not_null` flags its columns in order.
fn tableSchema(a: Allocator, s: *session.Session, catalog: []const u8, schema: []const u8, name: []const u8, not_null: []const bool) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "SELECT * FROM ");
    for ([_][]const u8{ catalog, schema, name }, 0..) |part, i| {
        if (i > 0) try text.append(a, '.');
        try quoteName(a, &text, part);
    }
    var fields: []arrow.Field = &.{};
    // Bound for its schema only, never run: what the listing shows is
    // what the user sees (design D18 of privileges-and-roles).
    s.unchecked = true;
    var opened = s.open(text.items) catch |err| {
        s.unchecked = false;
        return err;
    };
    s.unchecked = false;
    switch (opened) {
        .failure => |*f| f.deinit(),
        .result => |*r| r.deinit(),
        .query => |q| {
            defer q.deinit();
            var zone_buf: [64]u8 = undefined;
            fields = try results.fields(a, q.columns, try a.dupe(u8, q.time_zone.name(&zone_buf)));
            for (fields) |*f| f.name = try a.dupe(u8, f.name);
        },
    }
    for (fields, 0..) |*f, i| {
        if (i < not_null.len and not_null[i]) f.nullable = false;
    }
    var out: std.ArrayList(u8) = .empty;
    try arrow.encapsulate(a, &out, try arrow.schemaMessage(a, fields), &.{});
    return out.items;
}

/// Runs `text` in `s` and copies its rows' cells into `a`.
fn query(a: Allocator, s: *session.Session, out_fields: []const arrow.Field, text: []const u8) Allocator.Error!Answer {
    var outcome = try s.execute(text);
    defer outcome.deinit();
    const r = switch (outcome) {
        .failure => |*f| return .{ .failure = .{ .category = f.category, .message = try std.fmt.allocPrint(a, "{f}", .{f}) } },
        .result => |*r| r,
    };
    var rows: std.ArrayList([]const Cell) = .empty;
    var it: session.Result.Rows = .{ .result = r };
    while (it.next()) {
        const cells = try a.alloc(Cell, r.columns.len);
        for (cells, 0..) |*cell, i| cell.* = switch (it.value(i)) {
            .null => .null,
            .varchar => |v| .{ .text = try a.dupe(u8, v) },
            .int => |v| .{ .int = v },
            .boolean => |v| .{ .boolean = v },
            else => .null,
        };
        try rows.append(a, cells);
    }
    return .{ .rows = .{ .fields = out_fields, .rows = rows.items } };
}

/// The conditions of a query's `WHERE`, values as string literals.
const Where = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,

    fn raw(w: *Where, condition: []const u8) Allocator.Error!void {
        try w.text.appendSlice(w.a, if (w.text.items.len == 0) " WHERE " else " AND ");
        try w.text.appendSlice(w.a, condition);
    }

    /// `column = 'value'`, when a value is given.
    fn equal(w: *Where, column: []const u8, value: ?[]const u8) Allocator.Error!void {
        try w.compare(column, " = ", value);
    }

    /// `column LIKE 'pattern'` (escape `\`, case significant), when a
    /// pattern is given.
    fn like(w: *Where, column: []const u8, pattern: ?[]const u8) Allocator.Error!void {
        try w.compare(column, " LIKE ", pattern);
    }

    fn compare(w: *Where, column: []const u8, op: []const u8, value: ?[]const u8) Allocator.Error!void {
        const v = value orelse return;
        try w.raw(column);
        try w.text.appendSlice(w.a, op);
        try quoteLiteral(w.a, &w.text, v);
    }
};

fn quoteLiteral(a: Allocator, out: *std.ArrayList(u8), value: []const u8) Allocator.Error!void {
    try out.append(a, '\'');
    for (value) |ch| {
        if (ch == '\'') try out.append(a, '\'');
        try out.append(a, ch);
    }
    try out.append(a, '\'');
}

fn quoteName(a: Allocator, out: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    try out.append(a, '"');
    for (name) |ch| {
        if (ch == '"') try out.append(a, '"');
        try out.append(a, ch);
    }
    try out.append(a, '"');
}

fn constantRows(a: Allocator, rows: []const []const Cell) Allocator.Error![]const []const Cell {
    return a.dupe([]const Cell, rows);
}

/// One row of `GetXdbcTypeInfo` (design D7).
const TypeInfo = struct {
    name: []const u8,
    code: i32,
    size: ?i32 = null,
    prefix: ?[]const u8 = null,
    suffix: ?[]const u8 = null,
    params: ?[]const []const u8 = null,
    case_sensitive: bool = false,
    /// `unsigned_attribute`: false for numbers, NULL otherwise.
    number: bool = false,
    min_scale: ?i32 = null,
    max_scale: ?i32 = null,
    sql_type: ?i32 = null,
    subcode: ?i32 = null,
    radix: ?i32 = null,
};

const datetime_code = 9;

/// Ordered by `data_type`, then `type_name`.
const type_infos = [_]TypeInfo{
    .{ .name = "BOOLEAN", .code = -7, .size = 1 },
    .{ .name = "TINYINT", .code = -6, .size = 3, .number = true, .radix = 10 },
    .{ .name = "BIGINT", .code = -5, .size = 19, .number = true, .radix = 10 },
    .{ .name = "BYTEA", .code = -3, .prefix = "X'", .suffix = "'" },
    .{ .name = "UUID", .code = -2, .size = 16, .prefix = "'", .suffix = "'" },
    .{ .name = "DECIMAL", .code = 3, .size = 38, .params = &.{ "precision", "scale" }, .number = true, .min_scale = 0, .max_scale = 38, .radix = 10 },
    .{ .name = "INTEGER", .code = 4, .size = 10, .number = true, .radix = 10 },
    .{ .name = "SMALLINT", .code = 5, .size = 5, .number = true, .radix = 10 },
    .{ .name = "REAL", .code = 7, .size = 24, .number = true, .radix = 2 },
    .{ .name = "DOUBLE", .code = 8, .size = 53, .number = true, .radix = 2 },
    .{ .name = "INTERVAL", .code = 10, .prefix = "'", .suffix = "'" },
    .{ .name = "VARCHAR", .code = 12, .prefix = "'", .suffix = "'", .case_sensitive = true },
    .{ .name = "DATE", .code = 91, .size = 10, .prefix = "'", .suffix = "'", .sql_type = datetime_code, .subcode = 1 },
    .{ .name = "TIME", .code = 92, .size = 15, .prefix = "'", .suffix = "'", .sql_type = datetime_code, .subcode = 2 },
    .{ .name = "TIMESTAMP", .code = 93, .size = 26, .prefix = "'", .suffix = "'", .sql_type = datetime_code, .subcode = 3 },
    .{ .name = "TIMESTAMP WITH TIME ZONE", .code = 93, .size = 32, .prefix = "'", .suffix = "'", .sql_type = datetime_code, .subcode = 3 },
};

fn optInt(v: ?i32) Cell {
    return if (v) |x| .{ .int = x } else .null;
}

fn optText(v: ?[]const u8) Cell {
    return if (v) |x| .{ .text = x } else .null;
}

fn typeInfo(a: Allocator, code: ?i32) Allocator.Error![]const []const Cell {
    var rows: std.ArrayList([]const Cell) = .empty;
    for (type_infos) |t| {
        if (code) |c| if (c != t.code) continue;
        const searchable: i64 = if (t.case_sensitive) 3 else 2;
        try rows.append(a, try a.dupe(Cell, &.{
            .{ .text = t.name },
            .{ .int = t.code },
            optInt(t.size),
            optText(t.prefix),
            optText(t.suffix),
            if (t.params) |p| .{ .texts = p } else .null,
            .{ .int = 1 },
            .{ .boolean = t.case_sensitive },
            .{ .int = searchable },
            if (t.number) .{ .boolean = false } else .null,
            .{ .boolean = false },
            .{ .boolean = false },
            .{ .text = t.name },
            optInt(t.min_scale),
            optInt(t.max_scale),
            .{ .int = t.sql_type orelse t.code },
            optInt(t.subcode),
            optInt(t.radix),
            .null,
        }));
    }
    return rows.items;
}

/// Arrays of rows `rows` of `fields`, in `a`.
pub fn build(a: Allocator, fields: []const arrow.Field, rows: []const []const Cell) Allocator.Error![]arrow.Array {
    const columns = try a.alloc(arrow.Array, fields.len);
    const cells = try a.alloc(Cell, rows.len);
    for (columns, fields, 0..) |*col, f, i| {
        for (cells, rows) |*c, row| c.* = row[i];
        col.* = try array(a, f, cells);
    }
    return columns;
}

fn array(a: Allocator, f: arrow.Field, cells: []const Cell) Allocator.Error!arrow.Array {
    const n = cells.len;
    const validity = try a.alloc(u8, (n + 7) / 8);
    @memset(validity, 0);
    var nulls: usize = 0;
    for (cells, 0..) |c, i| {
        if (c == .null) nulls += 1 else validity[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    }
    switch (f.type) {
        .utf8, .binary => {
            const offsets = try a.alloc(u8, (n + 1) * 4);
            var data: std.ArrayList(u8) = .empty;
            std.mem.writeInt(i32, offsets[0..4], 0, .little);
            for (cells, 0..) |c, i| {
                if (c == .text) try data.appendSlice(a, c.text);
                std.mem.writeInt(i32, offsets[(i + 1) * 4 ..][0..4], @intCast(data.items.len), .little);
            }
            return .{ .length = n, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, offsets, data.items }) };
        },
        .int => |t| {
            const width: usize = t.bits / 8;
            const data = try a.alloc(u8, n * width);
            @memset(data, 0);
            for (cells, 0..) |c, i| {
                if (c != .int) continue;
                switch (t.bits) {
                    8 => data[i] = @truncate(@as(u64, @bitCast(c.int))),
                    else => std.mem.writeInt(i32, data[i * 4 ..][0..4], @intCast(c.int), .little),
                }
            }
            return .{ .length = n, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, data }) };
        },
        .bool => {
            const bits = try a.alloc(u8, (n + 7) / 8);
            @memset(bits, 0);
            for (cells, 0..) |c, i| {
                if (c == .boolean and c.boolean) bits[i / 8] |= @as(u8, 1) << @intCast(i % 8);
            }
            return .{ .length = n, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, bits }) };
        },
        .list => {
            // A list of non-null strings (`create_params`).
            const offsets = try a.alloc(u8, (n + 1) * 4);
            var items: std.ArrayList(Cell) = .empty;
            std.mem.writeInt(i32, offsets[0..4], 0, .little);
            for (cells, 0..) |c, i| {
                if (c == .texts) for (c.texts) |t| try items.append(a, .{ .text = t });
                std.mem.writeInt(i32, offsets[(i + 1) * 4 ..][0..4], @intCast(items.items.len), .little);
            }
            const child = try array(a, f.children[0], items.items);
            return .{ .length = n, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, offsets }), .children = try a.dupe(arrow.Array, &.{child}) };
        },
        else => unreachable, // no other type is in a metadata schema
    }
}

const testing = std.testing;

test "type info rows are ordered by code, then name" {
    for (type_infos[1..], type_infos[0 .. type_infos.len - 1]) |t, prev| {
        try testing.expect(prev.code < t.code or (prev.code == t.code and std.mem.order(u8, prev.name, t.name) == .lt));
    }
}

test "arrays of every metadata column type, through an IPC round trip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = try typeInfo(a, null);
    try testing.expectEqual(@as(usize, 16), rows.len);
    const columns = try build(a, &type_info_fields, rows);
    var out: std.ArrayList(u8) = .empty;
    try arrow.writeStream(a, &out, &type_info_fields, &.{columns}, &.{rows.len});
    const s = try arrow.readStream(a, out.items);
    const b = s.batches[0];
    try testing.expectEqual(@as(usize, 16), b.length);
    // DECIMAL (row 5): create_params "precision", "scale".
    const params = b.columns[5];
    const start = std.mem.readInt(i32, params.buffers[1][5 * 4 ..][0..4], .little);
    const end = std.mem.readInt(i32, params.buffers[1][6 * 4 ..][0..4], .little);
    try testing.expectEqual(@as(i32, 2), end - start);
    try testing.expect(!arrow.isValid(params, 0));
    try testing.expectEqual(@as(i32, 38), std.mem.readInt(i32, b.columns[2].buffers[1][5 * 4 ..][0..4], .little));
    const empty = try build(a, &foreign_keys_fields, &.{});
    try testing.expectEqual(@as(usize, 13), empty.len);
    try testing.expectEqual(@as(usize, 0), empty[11].length);
}

test "quoting" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w: Where = .{ .a = a };
    try w.equal("x", "it's");
    try w.like("y", null);
    try w.like("z", "a\\_%");
    try testing.expectEqualStrings(" WHERE x = 'it''s' AND z LIKE 'a\\_%'", w.text.items);
    var n: std.ArrayList(u8) = .empty;
    try quoteName(a, &n, "a\"b");
    try testing.expectEqualStrings("\"a\"\"b\"", n.items);
}
