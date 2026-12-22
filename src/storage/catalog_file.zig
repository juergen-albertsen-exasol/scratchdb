//! The catalog file `scratchdb.catalog` (design D3 of checkpoints): the
//! last checkpoint's schemas, views and tables, as JSON. A table entry
//! holds the table's definition (columns with their SQL types, `NOT
//! NULL`, defaults, keys), its Iceberg directory relative to the data
//! directory, the metadata version the checkpoint wrote and its row
//! count. `commit` is the number of the last commit the checkpoint holds.
//!
//! Also here: SQL type names as the file writes them (`SqlType.format`)
//! and their parser, and the escaping of names into file names (design
//! D1 of checkpoints).
const std = @import("std");
const types = @import("../types.zig");
const SqlType = types.SqlType;

pub const file_name = "scratchdb.catalog";
/// The file's own format version.
pub const format_version: i64 = 1;

pub const Catalog = struct {
    commit: u64,
    next_id: u64,
    schemas: []const Schema,
    /// Saved settings, name and value text (design D4 of settings); a
    /// file without the key `settings` has none.
    settings: []const Setting = &.{},
    /// Users, name and password hash (a PHC string; design D4 of
    /// users-and-sign-in); a file without the key `users` has none.
    users: []const User = &.{},
    /// Access entries, key and value (design D14 of privileges-and-roles);
    /// a file without the key `access` has none.
    access: []const Setting = &.{},
};

pub const Setting = struct { name: []const u8, value: []const u8 };
pub const User = struct { name: []const u8, hash: []const u8 };

pub const Schema = struct {
    id: u64,
    name: []const u8,
    entries: []const Entry,
};

pub const Entry = union(enum) {
    table: Table,
    view: View,
};

pub const Table = struct {
    id: u64,
    name: []const u8,
    /// Relative to the data directory.
    location: []const u8,
    version: u32,
    rows: u64,
    columns: []const Column,
    keys: []const Key,
    /// The field id the next added column gets (design D8 of
    /// alter-table); 0 when the file has none (one above the largest).
    next_field_id: u32 = 0,
};

pub const Column = struct {
    name: []const u8,
    type: SqlType,
    not_null: bool,
    default: ?[]const u8,
    /// 0 when the file has none: the column's position + 1.
    field_id: u32 = 0,
};

pub const Key = struct {
    primary: bool,
    columns: []const u16,
};

pub const View = struct {
    name: []const u8,
    query: []const u8,
    columns: []const []const u8,
};

/// The file's text, allocated in `a`.
pub fn write(a: std.mem.Allocator, c: Catalog) error{OutOfMemory}![]const u8 {
    var schemas: std.json.Array = .init(a);
    for (c.schemas) |s| {
        var entries: std.json.Array = .init(a);
        for (s.entries) |e| {
            var o: std.json.ObjectMap = .empty;
            switch (e) {
                .table => |t| {
                    try o.put(a, "kind", .{ .string = "table" });
                    try o.put(a, "id", try int(t.id));
                    try o.put(a, "name", .{ .string = t.name });
                    try o.put(a, "location", .{ .string = t.location });
                    try o.put(a, "version", .{ .integer = t.version });
                    try o.put(a, "rows", try int(t.rows));
                    if (t.next_field_id != 0) try o.put(a, "next_field_id", .{ .integer = t.next_field_id });
                    var columns: std.json.Array = .init(a);
                    for (t.columns) |col| {
                        var co: std.json.ObjectMap = .empty;
                        try co.put(a, "name", .{ .string = col.name });
                        try co.put(a, "type", .{ .string = try typeName(a, col.type) });
                        try co.put(a, "not_null", .{ .bool = col.not_null });
                        try co.put(a, "default", if (col.default) |text| .{ .string = text } else .null);
                        if (col.field_id != 0) try co.put(a, "field_id", .{ .integer = col.field_id });
                        try columns.append(.{ .object = co });
                    }
                    try o.put(a, "columns", .{ .array = columns });
                    var keys: std.json.Array = .init(a);
                    for (t.keys) |k| {
                        var ko: std.json.ObjectMap = .empty;
                        try ko.put(a, "primary", .{ .bool = k.primary });
                        var cols: std.json.Array = .init(a);
                        for (k.columns) |col| try cols.append(.{ .integer = col });
                        try ko.put(a, "columns", .{ .array = cols });
                        try keys.append(.{ .object = ko });
                    }
                    try o.put(a, "keys", .{ .array = keys });
                },
                .view => |v| {
                    try o.put(a, "kind", .{ .string = "view" });
                    try o.put(a, "name", .{ .string = v.name });
                    try o.put(a, "query", .{ .string = v.query });
                    var cols: std.json.Array = .init(a);
                    for (v.columns) |name| try cols.append(.{ .string = name });
                    try o.put(a, "columns", .{ .array = cols });
                },
            }
            try entries.append(.{ .object = o });
        }
        var so: std.json.ObjectMap = .empty;
        try so.put(a, "id", try int(s.id));
        try so.put(a, "name", .{ .string = s.name });
        try so.put(a, "entries", .{ .array = entries });
        try schemas.append(.{ .object = so });
    }
    var root: std.json.ObjectMap = .empty;
    try root.put(a, "format", .{ .integer = format_version });
    try root.put(a, "commit", try int(c.commit));
    try root.put(a, "next_id", try int(c.next_id));
    try root.put(a, "schemas", .{ .array = schemas });
    if (c.settings.len > 0) {
        var so: std.json.ObjectMap = .empty;
        for (c.settings) |st| try so.put(a, st.name, .{ .string = st.value });
        try root.put(a, "settings", .{ .object = so });
    }
    if (c.users.len > 0) {
        var uo: std.json.ObjectMap = .empty;
        for (c.users) |u| try uo.put(a, u.name, .{ .string = u.hash });
        try root.put(a, "users", .{ .object = uo });
    }
    if (c.access.len > 0) {
        var ao: std.json.ObjectMap = .empty;
        for (c.access) |e| try ao.put(a, e.name, .{ .string = e.value });
        try root.put(a, "access", .{ .object = ao });
    }
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = root }, .{ .whitespace = .indent_2 });
}

fn int(v: u64) error{OutOfMemory}!std.json.Value {
    // Identities and counts stay far below 2^63.
    return .{ .integer = @intCast(@min(v, std.math.maxInt(i64))) };
}

pub const ParseError = error{ Damaged, OutOfMemory };

/// Parses the file's text; everything is allocated in `a`. List types are
/// interned in `lists`.
pub fn parse(a: std.mem.Allocator, text: []const u8, lists: *types.ListTypes) ParseError!Catalog {
    const root = try object(std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Damaged,
    });
    if (try integer(root, "format") != format_version) return error.Damaged;
    const schemas_json = try array(root, "schemas");
    const schemas = try a.alloc(Schema, schemas_json.len);
    for (schemas, schemas_json) |*s, sj| {
        const so = try object(sj);
        const entries_json = try array(so, "entries");
        const entries = try a.alloc(Entry, entries_json.len);
        for (entries, entries_json) |*e, ej| {
            const eo = try object(ej);
            const kind = try string(eo, "kind");
            if (std.mem.eql(u8, kind, "view")) {
                const cols_json = try array(eo, "columns");
                const cols = try a.alloc([]const u8, cols_json.len);
                for (cols, cols_json) |*c, cj| c.* = switch (cj) {
                    .string => |x| x,
                    else => return error.Damaged,
                };
                e.* = .{ .view = .{ .name = try string(eo, "name"), .query = try string(eo, "query"), .columns = cols } };
                continue;
            }
            if (!std.mem.eql(u8, kind, "table")) return error.Damaged;
            const cols_json = try array(eo, "columns");
            const columns = try a.alloc(Column, cols_json.len);
            for (columns, cols_json) |*c, cj| {
                const co = try object(cj);
                c.* = .{
                    .name = try string(co, "name"),
                    .type = try parseType(lists, try string(co, "type")) orelse return error.Damaged,
                    .not_null = try boolean(co, "not_null"),
                    .default = switch (co.get("default") orelse return error.Damaged) {
                        .null => null,
                        .string => |x| x,
                        else => return error.Damaged,
                    },
                    .field_id = try optionalId(co, "field_id"),
                };
            }
            const keys_json = try array(eo, "keys");
            const keys = try a.alloc(Key, keys_json.len);
            for (keys, keys_json) |*k, kj| {
                const ko = try object(kj);
                const kc = try array(ko, "columns");
                const cols = try a.alloc(u16, kc.len);
                if (cols.len == 0) return error.Damaged;
                for (cols, kc) |*c, v| {
                    c.* = switch (v) {
                        .integer => |x| std.math.cast(u16, x) orelse return error.Damaged,
                        else => return error.Damaged,
                    };
                    if (c.* >= columns.len) return error.Damaged;
                }
                k.* = .{ .primary = try boolean(ko, "primary"), .columns = cols };
            }
            e.* = .{ .table = .{
                .id = try unsigned(eo, "id"),
                .name = try string(eo, "name"),
                .location = try safeLocation(try string(eo, "location")),
                .version = std.math.cast(u32, try integer(eo, "version")) orelse return error.Damaged,
                .rows = try unsigned(eo, "rows"),
                .columns = columns,
                .keys = keys,
                .next_field_id = try optionalId(eo, "next_field_id"),
            } };
        }
        s.* = .{ .id = try unsigned(so, "id"), .name = try string(so, "name"), .entries = entries };
    }
    var settings: std.ArrayList(Setting) = .empty;
    if (root.get("settings")) |sv| {
        const so = try object(sv);
        var it = so.iterator();
        while (it.next()) |e| try settings.append(a, .{ .name = e.key_ptr.*, .value = switch (e.value_ptr.*) {
            .string => |x| x,
            else => return error.Damaged,
        } });
    }
    var users: std.ArrayList(User) = .empty;
    if (root.get("users")) |uv| {
        const uo = try object(uv);
        var it = uo.iterator();
        while (it.next()) |e| try users.append(a, .{ .name = e.key_ptr.*, .hash = switch (e.value_ptr.*) {
            .string => |x| x,
            else => return error.Damaged,
        } });
    }
    var access: std.ArrayList(Setting) = .empty;
    if (root.get("access")) |av| {
        const ao = try object(av);
        var it = ao.iterator();
        while (it.next()) |e| try access.append(a, .{ .name = e.key_ptr.*, .value = switch (e.value_ptr.*) {
            .string => |x| x,
            else => return error.Damaged,
        } });
    }
    return .{ .commit = try unsigned(root, "commit"), .next_id = try unsigned(root, "next_id"), .schemas = schemas, .settings = settings.items, .users = users.items, .access = access.items };
}

/// A table's location must stay inside the data directory: relative,
/// under `tables/`, no `.` or `..` component, so a damaged file cannot
/// make a checkpoint's rollback delete anything outside it.
fn safeLocation(location: []const u8) ParseError![]const u8 {
    if (!std.mem.startsWith(u8, location, "tables/")) return error.Damaged;
    var parts = std.mem.splitScalar(u8, location, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.Damaged;
        if (std.mem.indexOfAny(u8, part, "\\\x00") != null) return error.Damaged;
    }
    return location;
}

fn object(v: std.json.Value) ParseError!std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => error.Damaged,
    };
}

fn array(o: std.json.ObjectMap, key: []const u8) ParseError![]const std.json.Value {
    return switch (o.get(key) orelse return error.Damaged) {
        .array => |x| x.items,
        else => error.Damaged,
    };
}

fn string(o: std.json.ObjectMap, key: []const u8) ParseError![]const u8 {
    return switch (o.get(key) orelse return error.Damaged) {
        .string => |x| x,
        else => error.Damaged,
    };
}

fn integer(o: std.json.ObjectMap, key: []const u8) ParseError!i64 {
    return switch (o.get(key) orelse return error.Damaged) {
        .integer => |x| x,
        else => error.Damaged,
    };
}

/// A field id, or 0 when the key is absent (files written before
/// alter-table).
fn optionalId(o: std.json.ObjectMap, key: []const u8) ParseError!u32 {
    if (o.get(key) == null) return 0;
    const v = std.math.cast(u32, try integer(o, key)) orelse return error.Damaged;
    if (v == 0) return error.Damaged;
    return v;
}

fn unsigned(o: std.json.ObjectMap, key: []const u8) ParseError!u64 {
    return std.math.cast(u64, try integer(o, key)) orelse error.Damaged;
}

fn boolean(o: std.json.ObjectMap, key: []const u8) ParseError!bool {
    return switch (o.get(key) orelse return error.Damaged) {
        .bool => |x| x,
        else => error.Damaged,
    };
}

/// A type's name as `SqlType.format` writes it.
pub fn typeName(a: std.mem.Allocator, t: SqlType) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{f}", .{t});
}

const simple_types = [_]SqlType{ .boolean, .tinyint, .smallint, .integer, .bigint, .real, .double, .varchar, .bytea, .date, .time, .timestamp, .timestamptz, .interval, .uuid };

/// The type a name of `typeName` stands for; null for anything else
/// (types added at runtime, `NULL`).
pub fn parseType(lists: *types.ListTypes, name: []const u8) error{OutOfMemory}!?SqlType {
    return parseTypeAt(lists, name, 0);
}

fn parseTypeAt(lists: *types.ListTypes, name: []const u8, depth: usize) error{OutOfMemory}!?SqlType {
    if (std.mem.endsWith(u8, name, "[]")) {
        if (depth >= 32) return null;
        const element = try parseTypeAt(lists, name[0 .. name.len - 2], depth + 1) orelse return null;
        return try lists.of(element);
    }
    // `T[n]` (design D8 of fixed-size-arrays).
    if (std.mem.endsWith(u8, name, "]")) {
        if (depth >= 32) return null;
        const open = std.mem.lastIndexOfScalar(u8, name, '[') orelse return null;
        const size = std.fmt.parseInt(u32, name[open + 1 .. name.len - 1], 10) catch return null;
        if (size < 1 or size > types.sql_type.max_array_size) return null;
        const element = try parseTypeAt(lists, name[0..open], depth + 1) orelse return null;
        return try lists.arrayOf(element, size);
    }
    if (std.mem.startsWith(u8, name, "DECIMAL(") and std.mem.endsWith(u8, name, ")")) {
        var parts = std.mem.splitScalar(u8, name["DECIMAL(".len .. name.len - 1], ',');
        const p = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
        const s = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
        if (parts.next() != null or p < 1 or p > types.sql_type.max_decimal_precision or s > p) return null;
        return .{ .decimal = .{ .precision = p, .scale = s } };
    }
    if (std.mem.startsWith(u8, name, "STRUCT(") and std.mem.endsWith(u8, name, ")")) {
        if (depth >= 32) return null;
        return parseStruct(lists, name["STRUCT(".len .. name.len - 1], depth + 1);
    }
    if (std.mem.startsWith(u8, name, "MAP(") and std.mem.endsWith(u8, name, ")")) {
        if (depth >= 32) return null;
        return parseMap(lists, name["MAP(".len .. name.len - 1], depth + 1);
    }
    for (simple_types) |t| {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{f}", .{t}) catch continue;
        if (std.mem.eql(u8, text, name)) return t;
    }
    return null;
}

/// The key and value types of a map type name as `SqlType.format`
/// writes them: `K, V`, split at the first `, ` outside parentheses and
/// quotes (design D1 of maps).
fn parseMap(lists: *types.ListTypes, body: []const u8, depth: usize) error{OutOfMemory}!?SqlType {
    var parens: usize = 0;
    var quoted = false;
    for (body, 0..) |c, i| {
        if (c == '"') quoted = !quoted;
        if (quoted) continue;
        if (c == '(') parens += 1;
        if (c == ')') {
            if (parens == 0) return null;
            parens -= 1;
        }
        if (c == ',' and parens == 0) {
            if (i + 1 >= body.len or body[i + 1] != ' ') return null;
            const key = try parseTypeAt(lists, body[0..i], depth) orelse return null;
            const value = try parseTypeAt(lists, body[i + 2 ..], depth) orelse return null;
            return try lists.mapOf(key, value);
        }
    }
    return null;
}

/// The fields of a struct type name as `SqlType.format` writes them:
/// `name TYPE` separated by `, `, a name in double quotes (with `"`
/// doubled) unless it is plain (design D4 of structs).
fn parseStruct(lists: *types.ListTypes, body: []const u8, depth: usize) error{OutOfMemory}!?SqlType {
    const gpa = lists.gpa;
    var fields: std.ArrayList(types.sql_type.StructType.Field) = .empty;
    defer fields.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var i: usize = 0;
    while (true) {
        // The name.
        var field_name: std.ArrayList(u8) = .empty;
        errdefer field_name.deinit(gpa);
        if (i < body.len and body[i] == '"') {
            i += 1;
            while (true) {
                if (i >= body.len) {
                    field_name.deinit(gpa);
                    return null;
                }
                if (body[i] == '"') {
                    if (i + 1 < body.len and body[i + 1] == '"') {
                        try field_name.append(gpa, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try field_name.append(gpa, body[i]);
                i += 1;
            }
        } else {
            const start = i;
            while (i < body.len and body[i] != ' ') i += 1;
            try field_name.appendSlice(gpa, body[start..i]);
        }
        const owned = try field_name.toOwnedSlice(gpa);
        names.append(gpa, owned) catch |err| {
            gpa.free(owned);
            return err;
        };
        if (owned.len == 0 or i >= body.len or body[i] != ' ') return null;
        i += 1;
        // The type, up to a `, ` outside parentheses and quotes.
        const start = i;
        var parens: usize = 0;
        var quoted = false;
        while (i < body.len) : (i += 1) {
            const c = body[i];
            if (c == '"') quoted = !quoted;
            if (quoted) continue;
            if (c == '(') parens += 1;
            if (c == ')') {
                if (parens == 0) return null;
                parens -= 1;
            }
            if (c == ',' and parens == 0) break;
        }
        const t = try parseTypeAt(lists, body[start..i], depth) orelse return null;
        try fields.append(gpa, .{ .name = owned, .type = t });
        if (i >= body.len) break;
        if (i + 1 >= body.len or body[i + 1] != ' ') return null;
        i += 2;
    }
    for (fields.items, 0..) |f, k| {
        for (fields.items[0..k]) |prev| if (std.ascii.eqlIgnoreCase(prev.name, f.name)) return null;
    }
    return try lists.structOf(fields.items);
}

/// Longest name part of a table directory, in bytes.
const max_name_bytes = 64;

/// `name` as a file name: bytes other than ASCII letters, digits, `_` and
/// `-` as `%XX`, cut to 64 bytes (never inside an escape).
pub fn escapeName(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        const safe = std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
        const need: usize = if (safe) 1 else 3;
        if (out.items.len + need > max_name_bytes) break;
        if (safe) {
            try out.append(a, ch);
        } else {
            try out.print(a, "%{X:0>2}", .{ch});
        }
    }
    return out.items;
}

/// A table's directory relative to the data directory:
/// `tables/<schema>/<table>-<id>`.
pub fn tableLocation(a: std.mem.Allocator, schema: []const u8, table: []const u8, id: u64) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "tables/{s}/{s}-{d}", .{ try escapeName(a, schema), try escapeName(a, table), id });
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

test "type names round-trip" {
    var lists = types.ListTypes.init(testing.allocator, testing.io);
    defer lists.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var all: std.ArrayList(SqlType) = .empty;
    try all.appendSlice(a, &simple_types);
    try all.append(a, .{ .decimal = .{ .precision = 38, .scale = 3 } });
    try all.append(a, try lists.of(.integer));
    try all.append(a, try lists.of(try lists.of(.{ .decimal = .{ .precision = 5, .scale = 0 } })));
    const inner = try lists.structOf(&.{ .{ .name = "c", .type = .varchar }, .{ .name = "d, \"e\")", .type = try lists.of(.integer) } });
    try all.append(a, try lists.structOf(&.{ .{ .name = "a", .type = .integer }, .{ .name = "inner", .type = inner } }));
    try all.append(a, try lists.of(inner));
    try all.append(a, try lists.mapOf(.varchar, try lists.mapOf(.integer, inner)));
    try all.append(a, try lists.of(try lists.mapOf(.{ .decimal = .{ .precision = 5, .scale = 2 } }, .boolean)));
    try all.append(a, try lists.arrayOf(.real, 768));
    try all.append(a, try lists.of(try lists.arrayOf(try lists.of(.integer), 3)));
    try all.append(a, try lists.arrayOf(inner, 2));
    for (all.items) |t| {
        const name = try typeName(a, t);
        const back = (try parseType(&lists, name)) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(name, try typeName(a, back));
    }
    try testing.expectEqualStrings("TIMESTAMP WITH TIME ZONE", try typeName(a, .timestamptz));
    try testing.expectEqual(null, try parseType(&lists, "NULL"));
    try testing.expectEqual(null, try parseType(&lists, "DECIMAL(39,0)"));
    try testing.expectEqual(null, try parseType(&lists, "WIDGET"));
    for ([_][]const u8{ "STRUCT()", "STRUCT(a)", "STRUCT(a INTEGER, a BIGINT)", "STRUCT(a WIDGET)", "STRUCT(\"a INTEGER)", "STRUCT(a INTEGER,b INTEGER)", "MAP(INTEGER)", "MAP(INTEGER,BIGINT)", "MAP(INTEGER, WIDGET)", "INTEGER[0]", "INTEGER[100001]", "INTEGER[x]", "INTEGER[-1]", "[3]" }) |bad| {
        try testing.expectEqual(null, try parseType(&lists, bad));
    }
}

test "names as file names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("orders_2024-x", try escapeName(a, "orders_2024-x"));
    try testing.expectEqualStrings("a%2Fb", try escapeName(a, "a/b"));
    try testing.expectEqualStrings("x%3Ay", try escapeName(a, "x:y"));
    try testing.expectEqualStrings("h%C3%A9", try escapeName(a, "hé"));
    try testing.expectEqualStrings("%2E%2E", try escapeName(a, ".."));
    try testing.expectEqualStrings("tables/a%2Fb/x%3Ay-7", try tableLocation(a, "a/b", "x:y", 7));
    // 30 bytes that need escaping: 21 escapes fit in 64 bytes.
    const escaped = try escapeName(a, &@as([30]u8, @splat('%')));
    try testing.expectEqual(63, escaped.len);
}

test "the catalog file round-trips; damage is refused" {
    var lists = types.ListTypes.init(testing.allocator, testing.io);
    defer lists.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c: Catalog = .{ .commit = 42, .next_id = 17, .schemas = &.{.{ .id = 0, .name = "public", .entries = &.{
        .{ .table = .{ .id = 7, .name = "items", .location = "tables/public/items-7", .version = 3, .rows = 2, .columns = &.{
            .{ .name = "id", .type = .integer, .not_null = true, .default = null },
            .{ .name = "price", .type = .{ .decimal = .{ .precision = 10, .scale = 2 } }, .not_null = false, .default = "0" },
        }, .keys = &.{.{ .primary = true, .columns = &.{0} }} } },
        .{ .view = .{ .name = "v", .query = "SELECT 1", .columns = &.{"one"} } },
    } }}, .settings = &.{ .{ .name = "TimeZone", .value = "Asia/Tokyo" }, .{ .name = "checkpoint_threshold", .value = "1024" } }, .users = &.{.{ .name = "Alice", .hash = "$argon2id$v=19$m=64,t=1,p=1$c2FsdA$aGFzaA" }}, .access = &.{ .{ .name = "admin/5:alice", .value = "" }, .{ .name = "grant/catalog/6:public", .value = "s" } } };
    const text = try write(a, c);
    try testing.expectEqual(2, (try parse(a, text, &lists)).access.len);
    const back = try parse(a, text, &lists);
    try testing.expectEqualStrings(text, try write(a, back));
    try testing.expectEqual(42, back.commit);
    try testing.expectEqual(2, back.settings.len);
    try testing.expectEqualStrings("Asia/Tokyo", back.settings[0].value);
    try testing.expectEqual(1, back.users.len);
    try testing.expectEqualStrings("Alice", back.users[0].name);
    try testing.expectEqualStrings("$argon2id$v=19$m=64,t=1,p=1$c2FsdA$aGFzaA", back.users[0].hash);
    // Without settings, the key is left out, and a file without it has none.
    var plain = c;
    plain.settings = &.{};
    plain.users = &.{};
    const plain_text = try write(a, plain);
    try testing.expect(std.mem.indexOf(u8, plain_text, "settings") == null);
    try testing.expect(std.mem.indexOf(u8, plain_text, "users") == null);
    try testing.expectEqual(0, (try parse(a, plain_text, &lists)).settings.len);
    try testing.expectError(error.Damaged, parse(a, try std.mem.replaceOwned(u8, a, text, "\"1024\"", "1024"), &lists));
    for ([_][]const u8{ "{", "[]", "{\"format\":2}", "{\"format\":1,\"commit\":-1,\"next_id\":1,\"schemas\":[]}" }) |bad| {
        try testing.expectError(error.Damaged, parse(a, bad, &lists));
    }
    for ([_][]const u8{ "tables/../../x", "/etc", "tables//x", "tables/./x", "other/x" }) |location| {
        const moved = try std.mem.replaceOwned(u8, a, text, "tables/public/items-7", location);
        try testing.expectError(error.Damaged, parse(a, moved, &lists));
    }
}

const FuzzContext = struct { text: []const u8 };

fn fuzzParse(ctx: *const FuzzContext, smith: *testing.Smith) anyerror!void {
    var mutations: [40]u8 = undefined;
    const m = mutations[0..smith.slice(&mutations)];
    var lists = types.ListTypes.init(testing.allocator, testing.io);
    defer lists.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bytes = try a.dupe(u8, ctx.text);
    var len = bytes.len;
    var i: usize = 0;
    while (i + 3 <= m.len) : (i += 3) {
        const pos = std.mem.readInt(u16, m[i..][0..2], .little);
        if (pos == 0xffff) {
            len = @min(len, m[i + 2] * bytes.len / 256);
        } else {
            bytes[pos % bytes.len] = m[i + 2];
        }
    }
    _ = parse(a, bytes[0..len], &lists) catch |err| switch (err) {
        error.Damaged => return,
        error.OutOfMemory => return err,
    };
}

test "fuzz: mutated catalog files parse or are refused as damaged" {
    var lists = types.ListTypes.init(testing.allocator, testing.io);
    defer lists.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const list = try lists.of(.integer);
    const c: Catalog = .{ .commit = 3, .next_id = 9, .schemas = &.{.{ .id = 0, .name = "public", .entries = &.{
        .{ .table = .{ .id = 7, .name = "t", .location = "tables/public/t-7", .version = 1, .rows = 2, .columns = &.{
            .{ .name = "a", .type = .integer, .not_null = true, .default = "1" },
            .{ .name = "l", .type = list, .not_null = false, .default = null },
        }, .keys = &.{.{ .primary = true, .columns = &.{0} }} } },
        .{ .view = .{ .name = "v", .query = "SELECT a FROM t", .columns = &.{} } },
    } }} };
    const ctx: FuzzContext = .{ .text = try write(a, c) };
    try testing.fuzz(&ctx, fuzzParse, .{ .corpus = &.{ "\x00", "\x10\x00\x22", "\xff\xff\x80" } });
}
