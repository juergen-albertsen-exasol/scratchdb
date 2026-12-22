//! The type registry (design D3 of numeric-types): every type name and
//! alias users can write in `CAST` and `::`, and the types added at runtime.
//! A `Database` owns one; the binder resolves type names through it.
//!
//! Added types are append-only: an entry lives until the registry is freed,
//! so `SqlType.added` pointers stay valid while the database is open. Only
//! Zig code adds types in this step (SQL and the extension ABI: `roadmap/extensions.md`).
const std = @import("std");
const sql_type = @import("sql_type.zig");
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const SqlType = sql_type.SqlType;
const AddedType = sql_type.AddedType;

/// What a built-in name accepts in parentheses after it.
const Params = enum {
    none,
    /// `DECIMAL(p[,s])`; without parameters `DECIMAL(18,3)`.
    decimal,
    /// `FLOAT[(p)]`: `REAL` for p 1–24, `DOUBLE` for 25–53 and without p.
    float,
    /// `VARCHAR[(n)]`: a length is accepted and ignored, as DuckDB does.
    varchar,
    /// `BINARY`, `VARBINARY`: a length is refused with `binding`, as the
    /// name with a length is no type scratchdb has (fixed-length binary).
    binary,
    /// `TIME`, `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE`: a precision is
    /// refused, values always have microseconds.
    no_precision,
};

const Builtin = struct { name: []const u8, type: SqlType, params: Params = .none };

/// Names as the parser delivers them: upper case, words joined by a space.
const builtins = [_]Builtin{
    .{ .name = "BOOLEAN", .type = .boolean },
    .{ .name = "BOOL", .type = .boolean },
    .{ .name = "TINYINT", .type = .tinyint },
    .{ .name = "INT1", .type = .tinyint },
    .{ .name = "SMALLINT", .type = .smallint },
    .{ .name = "INT2", .type = .smallint },
    .{ .name = "INTEGER", .type = .integer },
    .{ .name = "INT", .type = .integer },
    .{ .name = "INT4", .type = .integer },
    .{ .name = "BIGINT", .type = .bigint },
    .{ .name = "INT8", .type = .bigint },
    .{ .name = "REAL", .type = .real },
    .{ .name = "FLOAT4", .type = .real },
    .{ .name = "DOUBLE", .type = .double },
    .{ .name = "DOUBLE PRECISION", .type = .double },
    .{ .name = "FLOAT8", .type = .double },
    .{ .name = "FLOAT", .type = .double, .params = .float },
    .{ .name = "DECIMAL", .type = sql_type.decimal(18, 3), .params = .decimal },
    .{ .name = "NUMERIC", .type = sql_type.decimal(18, 3), .params = .decimal },
    .{ .name = "VARCHAR", .type = .varchar, .params = .varchar },
    .{ .name = "TEXT", .type = .varchar, .params = .varchar },
    .{ .name = "STRING", .type = .varchar, .params = .varchar },
    .{ .name = "BYTEA", .type = .bytea },
    .{ .name = "BLOB", .type = .bytea },
    .{ .name = "VARBINARY", .type = .bytea, .params = .binary },
    .{ .name = "BINARY", .type = .bytea, .params = .binary },
    .{ .name = "DATE", .type = .date },
    .{ .name = "TIME", .type = .time, .params = .no_precision },
    .{ .name = "TIME WITHOUT TIME ZONE", .type = .time, .params = .no_precision },
    .{ .name = "TIMESTAMP", .type = .timestamp, .params = .no_precision },
    .{ .name = "TIMESTAMP WITHOUT TIME ZONE", .type = .timestamp, .params = .no_precision },
    .{ .name = "DATETIME", .type = .timestamp, .params = .no_precision },
    .{ .name = "TIMESTAMP WITH TIME ZONE", .type = .timestamptz, .params = .no_precision },
    .{ .name = "TIMESTAMPTZ", .type = .timestamptz, .params = .no_precision },
    .{ .name = "INTERVAL", .type = .interval },
    .{ .name = "UUID", .type = .uuid },
};

/// Names of types scratchdb does not have, refused with a hint to the type
/// to use instead (decided 2026-12-04).
const refused = [_]struct { name: []const u8, use: []const u8 }{
    .{ .name = "TIME WITH TIME ZONE", .use = "TIMESTAMP WITH TIME ZONE" },
    .{ .name = "TIMETZ", .use = "TIMESTAMP WITH TIME ZONE" },
};

/// List types, interned (design D5 of binary-lists-lz4): every element type
/// gets one stable `*const SqlType`, allocated in `gpa` and freed with the
/// interner, so list types outlive the statement that found them (a
/// Parquet footer is decoded in the statement's arena; the `Result` keeps
/// its column types). A `Database` owns one; lookups lock.
pub const ListTypes = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    elements: std.ArrayList(*SqlType) = .empty,
    /// Struct types, interned the same way (design D1 of structs): their
    /// field lists and names belong to the interner.
    structs: std.ArrayList(*sql_type.StructType) = .empty,
    /// Map types, interned the same way (design D1 of maps).
    maps: std.ArrayList(*sql_type.MapType) = .empty,
    arrays: std.ArrayList(*sql_type.ArrayType) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) ListTypes {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(l: *ListTypes) void {
        for (l.elements.items) |e| l.gpa.destroy(e);
        l.elements.deinit(l.gpa);
        for (l.structs.items) |st| freeStruct(l.gpa, st);
        l.structs.deinit(l.gpa);
        for (l.maps.items) |m| l.gpa.destroy(m);
        l.maps.deinit(l.gpa);
        for (l.arrays.items) |x| l.gpa.destroy(x);
        l.arrays.deinit(l.gpa);
        l.* = undefined;
    }

    /// The type `element[]`.
    pub fn of(l: *ListTypes, element: SqlType) error{OutOfMemory}!SqlType {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        for (l.elements.items) |e| if (e.eql(element)) return .{ .list = e };
        const e = try l.gpa.create(SqlType);
        errdefer l.gpa.destroy(e);
        e.* = element;
        try l.elements.append(l.gpa, e);
        return .{ .list = e };
    }

    /// The struct type of `fields` (whose types must outlive the
    /// interner: built-in or interned themselves).
    pub fn structOf(l: *ListTypes, fields: []const sql_type.StructType.Field) error{OutOfMemory}!SqlType {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        const probe: sql_type.StructType = .{ .fields = fields };
        for (l.structs.items) |st| if (st.eql(&probe)) return .{ .@"struct" = st };
        const st = try copyStruct(l.gpa, fields);
        errdefer freeStruct(l.gpa, st);
        try l.structs.append(l.gpa, st);
        return .{ .@"struct" = st };
    }

    /// The type `MAP(key, value)`, with its entry type `STRUCT(key K,
    /// value V)` interned too (design D1 of maps).
    pub fn mapOf(l: *ListTypes, key: SqlType, value: SqlType) error{OutOfMemory}!SqlType {
        const entry = try l.structOf(&entryFields(key, value));
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        for (l.maps.items) |m| if (m.key.eql(key) and m.value.eql(value)) return .{ .map = m };
        const m = try l.gpa.create(sql_type.MapType);
        errdefer l.gpa.destroy(m);
        m.* = .{ .key = key, .value = value, .entry = entry };
        try l.maps.append(l.gpa, m);
        return .{ .map = m };
    }

    /// The type `element[size]` (design D1 of fixed-size-arrays).
    pub fn arrayOf(l: *ListTypes, element: SqlType, size: u32) error{OutOfMemory}!SqlType {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        for (l.arrays.items) |x| if (x.size == size and x.element.eql(element)) return .{ .array = x };
        const x = try l.gpa.create(sql_type.ArrayType);
        errdefer l.gpa.destroy(x);
        x.* = .{ .element = element, .size = size };
        try l.arrays.append(l.gpa, x);
        return .{ .array = x };
    }
};

/// `element[size]` through `lists`, or without an interner in `arena`
/// (tests).
pub fn arrayOf(lists: ?*ListTypes, arena: std.mem.Allocator, element: SqlType, size: u32) error{OutOfMemory}!SqlType {
    if (lists) |l| return l.arrayOf(element, size);
    const x = try arena.create(sql_type.ArrayType);
    x.* = .{ .element = element, .size = size };
    return .{ .array = x };
}

fn entryFields(key: SqlType, value: SqlType) [2]sql_type.StructType.Field {
    return .{ .{ .name = "key", .type = key }, .{ .name = "value", .type = value } };
}

/// `MAP(key, value)` through `lists`, or without an interner in `arena`
/// (tests).
pub fn mapOf(lists: ?*ListTypes, arena: std.mem.Allocator, key: SqlType, value: SqlType) error{OutOfMemory}!SqlType {
    if (lists) |l| return l.mapOf(key, value);
    const m = try arena.create(sql_type.MapType);
    m.* = .{ .key = key, .value = value, .entry = try structOf(null, arena, &entryFields(key, value)) };
    return .{ .map = m };
}

fn copyStruct(a: std.mem.Allocator, fields: []const sql_type.StructType.Field) error{OutOfMemory}!*sql_type.StructType {
    const copy = try a.alloc(sql_type.StructType.Field, fields.len);
    var done: usize = 0;
    errdefer {
        for (copy[0..done]) |f| a.free(f.name);
        a.free(copy);
    }
    for (fields, copy) |f, *c| {
        c.* = .{ .name = try a.dupe(u8, f.name), .type = f.type };
        done += 1;
    }
    const st = try a.create(sql_type.StructType);
    st.* = .{ .fields = copy };
    return st;
}

fn freeStruct(a: std.mem.Allocator, st: *sql_type.StructType) void {
    for (st.fields) |f| a.free(f.name);
    a.free(st.fields);
    a.destroy(st);
}

/// The struct type of `fields` through `lists`, or without an interner in
/// `arena` (tests).
pub fn structOf(lists: ?*ListTypes, arena: std.mem.Allocator, fields: []const sql_type.StructType.Field) error{OutOfMemory}!SqlType {
    if (lists) |l| return l.structOf(fields);
    return .{ .@"struct" = try copyStruct(arena, fields) };
}

/// `element[]` through `lists`, or without an interner with the element
/// in `arena` (tests, where the arena outlives every use of the type).
pub fn listOf(lists: ?*ListTypes, arena: std.mem.Allocator, element: SqlType) error{OutOfMemory}!SqlType {
    if (lists) |l| return l.of(element);
    const e = try arena.create(SqlType);
    e.* = element;
    return .{ .list = e };
}

/// The common type of `a` and `b` (`sql_type.commonType`), a list type
/// whose element type is new interned through `lists` (design D2 of
/// list-values); null when they do not combine.
pub fn commonType(lists: ?*ListTypes, arena: std.mem.Allocator, a: SqlType, b: SqlType) error{OutOfMemory}!?SqlType {
    if (a == .list and b == .list) {
        const e = (try commonType(lists, arena, a.list.*, b.list.*)) orelse return null;
        if (e.eql(a.list.*)) return a;
        if (e.eql(b.list.*)) return b;
        return try listOf(lists, arena, e);
    }
    if (a == .@"struct" and b == .@"struct") {
        if (!a.@"struct".sameNames(b.@"struct")) return null;
        if (sql_type.commonType(a, b)) |c| return c;
        // Field types that need a new type: built field by field.
        const fields = try arena.alloc(sql_type.StructType.Field, a.@"struct".fields.len);
        for (fields, a.@"struct".fields, b.@"struct".fields) |*f, x, y| {
            f.* = .{ .name = x.name, .type = (try commonType(lists, arena, x.type, y.type)) orelse return null };
        }
        return try structOf(lists, arena, fields);
    }
    if (a == .map and b == .map) {
        if (sql_type.commonType(a, b)) |c| return c;
        const k = (try commonType(lists, arena, a.map.key, b.map.key)) orelse return null;
        const v = (try commonType(lists, arena, a.map.value, b.map.value)) orelse return null;
        return try mapOf(lists, arena, k, v);
    }
    if (a.isListLike() and b.isListLike()) {
        // Arrays of one size keep it; otherwise a list (design D4 of
        // fixed-size-arrays).
        if (sql_type.commonType(a, b)) |c| return c;
        const e = (try commonType(lists, arena, a.elementType(), b.elementType())) orelse return null;
        if (a == .array and b == .array and a.array.size == b.array.size) return try arrayOf(lists, arena, e, a.array.size);
        return try listOf(lists, arena, e);
    }
    return sql_type.commonType(a, b);
}

pub const AddError = error{
    /// A built-in or added type has the name.
    NameTaken,
    /// The storage type is itself an added type.
    AddedStorage,
    OutOfMemory,
};

pub const Registry = struct {
    added: std.ArrayList(*AddedType) = .empty,

    pub fn deinit(r: *Registry, gpa: std.mem.Allocator) void {
        for (r.added.items) |a| {
            gpa.free(a.name);
            gpa.destroy(a);
        }
        r.added.deinit(gpa);
        r.* = undefined;
    }

    /// The type a name and its parameters stand for. `text` is the type
    /// name as written, for messages. An unknown name fails with `binding`,
    /// parameters a type does not take with `type`.
    pub fn lookup(r: *const Registry, name: []const u8, params: []const u32, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!SqlType {
        for (&builtins) |*b| {
            if (std.mem.eql(u8, b.name, name)) return builtinType(b, params, text, d);
        }
        for (r.added.items) |a| {
            if (std.ascii.eqlIgnoreCase(a.name, name)) {
                if (params.len > 0) return d.fail(.type, "type {s} takes no parameters", .{a.name});
                return .{ .added = a };
            }
        }
        for (&refused) |x| {
            if (std.mem.eql(u8, x.name, name)) return d.failHint(.binding, "type {s} does not exist: scratchdb has no TIME WITH TIME ZONE", .{text}, "use {s} for instants", .{x.use});
        }
        return d.fail(.binding, "type \"{s}\" does not exist", .{text});
    }

    /// Adds a type named `name` (stored upper-case) over the core type
    /// `storage`.
    pub fn add(r: *Registry, gpa: std.mem.Allocator, name: []const u8, storage: SqlType) AddError!*const AddedType {
        if (storage == .added) return error.AddedStorage;
        if (r.isTaken(name)) return error.NameTaken;
        const upper = try std.ascii.allocUpperString(gpa, name);
        errdefer gpa.free(upper);
        const entry = try gpa.create(AddedType);
        errdefer gpa.destroy(entry);
        entry.* = .{ .name = upper, .storage = storage };
        try r.added.append(gpa, entry);
        return entry;
    }

    fn isTaken(r: *const Registry, name: []const u8) bool {
        for (&builtins) |*b| {
            if (std.ascii.eqlIgnoreCase(b.name, name)) return true;
        }
        for (&refused) |x| {
            if (std.ascii.eqlIgnoreCase(x.name, name)) return true;
        }
        for (r.added.items) |a| {
            if (std.ascii.eqlIgnoreCase(a.name, name)) return true;
        }
        return false;
    }
};

fn builtinType(b: *const Builtin, params: []const u32, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!SqlType {
    switch (b.params) {
        .none => {
            if (params.len > 0) return d.fail(.type, "type {s} takes no parameters", .{b.name});
            return b.type;
        },
        .varchar => return b.type,
        .binary => {
            if (params.len > 0) return d.fail(.binding, "type {s} does not exist: binary strings have no length, use {s} or BYTEA", .{ text, b.name });
            return b.type;
        },
        .no_precision => {
            if (params.len > 0) return d.fail(.type, "type {f} takes no precision: its values always have microseconds", .{b.type});
            return b.type;
        },
        .float => {
            if (params.len == 0) return .double;
            if (params.len > 1 or params[0] < 1 or params[0] > 53) {
                return d.fail(.type, "{s} must have a precision from 1 to 53", .{text});
            }
            return if (params[0] <= 24) .real else .double;
        },
        .decimal => {
            const p: u32 = if (params.len > 0) params[0] else 18;
            const s: u32 = if (params.len > 1) params[1] else if (params.len == 1) 0 else 3;
            if (params.len > 2 or p < 1 or p > sql_type.max_decimal_precision or s > p) {
                return d.fail(.type, "{s} must have a precision from 1 to 38 and a scale from 0 to the precision", .{text});
            }
            return sql_type.decimal(@intCast(p), @intCast(s));
        },
    }
}

const testing = std.testing;

fn expectType(r: *const Registry, want: SqlType, name: []const u8, params: []const u32) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    const got = try r.lookup(name, params, name, &d);
    try testing.expect(got.eql(want));
}

fn expectFailure(r: *const Registry, category: @import("diagnostic.zig").Category, fragment: []const u8, name: []const u8, params: []const u32, text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, r.lookup(name, params, text, &d));
    try testing.expectEqual(category, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, fragment) != null);
}

test "every built-in name and alias" {
    var r: Registry = .{};
    defer r.deinit(testing.allocator);
    const none: []const u32 = &.{};
    const cases = [_]struct { []const u8, SqlType }{
        .{ "BOOLEAN", .boolean },                       .{ "BOOL", .boolean },
        .{ "TINYINT", .tinyint },                       .{ "INT1", .tinyint },
        .{ "SMALLINT", .smallint },                     .{ "INT2", .smallint },
        .{ "INTEGER", .integer },                       .{ "INT", .integer },
        .{ "INT4", .integer },                          .{ "BIGINT", .bigint },
        .{ "INT8", .bigint },                           .{ "REAL", .real },
        .{ "FLOAT4", .real },                           .{ "DOUBLE", .double },
        .{ "DOUBLE PRECISION", .double },               .{ "FLOAT8", .double },
        .{ "FLOAT", .double },                          .{ "VARCHAR", .varchar },
        .{ "TEXT", .varchar },                          .{ "STRING", .varchar },
        .{ "DECIMAL", sql_type.decimal(18, 3) },        .{ "NUMERIC", sql_type.decimal(18, 3) },
        .{ "DATE", .date },                             .{ "TIME", .time },
        .{ "TIME WITHOUT TIME ZONE", .time },           .{ "TIMESTAMP", .timestamp },
        .{ "TIMESTAMP WITHOUT TIME ZONE", .timestamp }, .{ "DATETIME", .timestamp },
        .{ "INTERVAL", .interval },                     .{ "BYTEA", .bytea },
        .{ "BLOB", .bytea },                            .{ "VARBINARY", .bytea },
        .{ "BINARY", .bytea },                          .{ "UUID", .uuid },
    };
    for (cases) |c| try expectType(&r, c[1], c[0], none);
    try expectType(&r, sql_type.decimal(10, 2), "DECIMAL", &.{ 10, 2 });
    try expectType(&r, sql_type.decimal(5, 0), "NUMERIC", &.{5});
    try expectType(&r, .varchar, "VARCHAR", &.{20});
}

test "FLOAT(p) limits" {
    var r: Registry = .{};
    defer r.deinit(testing.allocator);
    try expectType(&r, .real, "FLOAT", &.{1});
    try expectType(&r, .real, "FLOAT", &.{24});
    try expectType(&r, .double, "FLOAT", &.{25});
    try expectType(&r, .double, "FLOAT", &.{53});
    try expectFailure(&r, .type, "FLOAT", "FLOAT", &.{54}, "FLOAT(54)");
    try expectFailure(&r, .type, "FLOAT", "FLOAT", &.{0}, "FLOAT(0)");
    try expectFailure(&r, .type, "FLOAT", "FLOAT", &.{ 10, 2 }, "FLOAT(10,2)");
}

test "unknown names and wrong parameters" {
    var r: Registry = .{};
    defer r.deinit(testing.allocator);
    try expectFailure(&r, .binding, "UBIGINT", "UBIGINT", &.{}, "UBIGINT");
    try expectFailure(&r, .binding, "whatever", "WHATEVER", &.{}, "whatever");
    try expectFailure(&r, .type, "INTEGER", "INTEGER", &.{4}, "INTEGER(4)");
    try expectFailure(&r, .type, "REAL", "REAL", &.{4}, "REAL(4)");
    try expectFailure(&r, .type, "DECIMAL(39,0)", "DECIMAL", &.{ 39, 0 }, "DECIMAL(39,0)");
    try expectFailure(&r, .type, "DECIMAL(5,6)", "DECIMAL", &.{ 5, 6 }, "DECIMAL(5,6)");
    try expectFailure(&r, .binding, "BINARY", "BINARY", &.{4}, "BINARY(4)");
    try expectFailure(&r, .binding, "VARBINARY", "VARBINARY", &.{4}, "varbinary(4)");
    try expectFailure(&r, .type, "BYTEA", "BYTEA", &.{4}, "BYTEA(4)");
}

test "date and time names" {
    var r: Registry = .{};
    defer r.deinit(testing.allocator);
    try expectFailure(&r, .type, "TIME", "TIME", &.{3}, "TIME(3)");
    try expectFailure(&r, .type, "TIMESTAMP", "TIMESTAMP", &.{0}, "TIMESTAMP(0)");
    try expectFailure(&r, .type, "DATE", "DATE", &.{0}, "DATE(0)");
    try expectType(&r, .timestamptz, "TIMESTAMP WITH TIME ZONE", &.{});
    try expectType(&r, .timestamptz, "TIMESTAMPTZ", &.{});
    try expectFailure(&r, .type, "TIMESTAMP WITH TIME ZONE", "TIMESTAMPTZ", &.{3}, "TIMESTAMPTZ(3)");
    try expectFailure(&r, .binding, "TIME ZONE", "TIME WITH TIME ZONE", &.{}, "TIME WITH TIME ZONE");
    try expectFailure(&r, .binding, "TIME ZONE", "TIMETZ", &.{}, "TIMETZ");
    try testing.expectError(error.NameTaken, r.add(testing.allocator, "timestamptz", .bigint));
}

test "list types are interned" {
    var l: ListTypes = .init(testing.allocator, testing.io);
    defer l.deinit();
    const a = try l.of(.integer);
    const b = try l.of(.integer);
    try testing.expect(a.list == b.list);
    const nested = try l.of(a);
    try testing.expect(nested.list.eql(a));
    try testing.expect((try l.of(.bigint)).list != a.list);
    try testing.expectEqual(3, l.elements.items.len);
}

test "added types" {
    var r: Registry = .{};
    defer r.deinit(testing.allocator);
    const label = try r.add(testing.allocator, "label", .varchar);
    try testing.expectEqualStrings("LABEL", label.name);
    try expectType(&r, .{ .added = label }, "LABEL", &.{});
    try expectFailure(&r, .type, "LABEL", "LABEL", &.{3}, "LABEL(3)");
    try testing.expectError(error.NameTaken, r.add(testing.allocator, "Label", .bigint));
    try testing.expectError(error.NameTaken, r.add(testing.allocator, "integer", .bigint));
    try testing.expectError(error.NameTaken, r.add(testing.allocator, "double precision", .bigint));
    try testing.expectError(error.AddedStorage, r.add(testing.allocator, "other", .{ .added = label }));
    const other = try r.add(testing.allocator, "OTHER", .bigint);
    try testing.expect(other != label);
    // Earlier entries stay where they are.
    try testing.expectEqualStrings("LABEL", label.name);
}

test "common types of list types" {
    // sql-types spec, "List literals" (design D2 of list-values).
    var lists: ListTypes = .init(std.testing.allocator, std.testing.io);
    defer lists.deinit();
    const a = std.testing.allocator;
    const ints = try lists.of(.integer);
    const bigs = try lists.of(.bigint);
    const nulls = try lists.of(.null);
    try std.testing.expect((try commonType(&lists, a, ints, bigs)).?.eql(bigs));
    try std.testing.expect((try commonType(&lists, a, nulls, ints)).?.eql(ints));
    try std.testing.expect((try commonType(&lists, a, try lists.of(nulls), try lists.of(bigs))).?.eql(try lists.of(bigs)));
    const d1 = try lists.of(sql_type.decimal(5, 2));
    const d2 = try lists.of(sql_type.decimal(7, 1));
    try std.testing.expect(sql_type.commonType(d1, d2) == null);
    try std.testing.expect((try commonType(&lists, a, d1, d2)).?.eql(try lists.of(sql_type.decimal(8, 2))));
    try std.testing.expect((try commonType(&lists, a, ints, .integer)) == null);
    try std.testing.expect((try commonType(&lists, a, ints, try lists.of(.date))) == null);
    try std.testing.expect((try commonType(&lists, a, .null, ints)).?.eql(ints));
}

test "struct types: interning, names and common types" {
    // sql-types spec, "Struct values" and "Struct comparison and ordering"
    // (design D1 of structs).
    var lists: ListTypes = .init(std.testing.allocator, std.testing.io);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var name_buf = "a".*;
    const s1 = try lists.structOf(&.{ .{ .name = &name_buf, .type = .integer }, .{ .name = "x y", .type = .varchar } });
    // The interned type keeps its own copy of the names.
    name_buf[0] = 'z';
    try std.testing.expectEqualStrings("a", s1.@"struct".fields[0].name);
    const s2 = try lists.structOf(&.{ .{ .name = "A", .type = .integer }, .{ .name = "X Y", .type = .varchar } });
    try std.testing.expect(s1.eql(s2));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("STRUCT(a INTEGER, \"x y\" VARCHAR)", try std.fmt.bufPrint(&buf, "{f}", .{s1}));
    try std.testing.expectEqual(@as(?u32, 1), s1.@"struct".find("X y"));
    try std.testing.expectEqual(@as(?u32, null), s1.@"struct".find("b"));
    const wide = try lists.structOf(&.{ .{ .name = "a", .type = .bigint }, .{ .name = "x y", .type = .varchar } });
    try std.testing.expect((try commonType(&lists, a, s1, wide)).?.eql(wide));
    const dec1 = try lists.structOf(&.{.{ .name = "a", .type = sql_type.decimal(5, 2) }});
    const dec2 = try lists.structOf(&.{.{ .name = "a", .type = sql_type.decimal(7, 1) }});
    const dec = try lists.structOf(&.{.{ .name = "a", .type = sql_type.decimal(8, 2) }});
    try std.testing.expect((try commonType(&lists, a, dec1, dec2)).?.eql(dec));
    const other = try lists.structOf(&.{.{ .name = "b", .type = .integer }});
    try std.testing.expect((try commonType(&lists, a, s1, other)) == null);
    try std.testing.expect((try commonType(&lists, a, .null, s1)).?.eql(s1));
}

test "map types: interning, names and common types" {
    // sql-types spec, "Map values" and "Map comparison and ordering"
    // (design D1 of maps).
    var lists: ListTypes = .init(std.testing.allocator, std.testing.io);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m1 = try lists.mapOf(.varchar, .integer);
    const m2 = try lists.mapOf(.varchar, .integer);
    try std.testing.expect(m1.map == m2.map);
    try std.testing.expect(!m1.eql(try lists.mapOf(.varchar, .bigint)));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("MAP(VARCHAR, INTEGER)", try std.fmt.bufPrint(&buf, "{f}", .{m1}));
    try std.testing.expectEqualStrings("STRUCT(key VARCHAR, value INTEGER)", try std.fmt.bufPrint(&buf, "{f}", .{m1.map.entry}));
    try std.testing.expect(m1.elementType().eql(m1.map.entry));
    try std.testing.expectEqual(sql_type.Physical.list, m1.physical());
    const wide = try lists.mapOf(.varchar, .bigint);
    try std.testing.expect((try commonType(&lists, a, m1, wide)).?.eql(wide));
    const keys = try commonType(&lists, a, try lists.mapOf(.integer, .varchar), try lists.mapOf(sql_type.decimal(5, 1), .varchar));
    try std.testing.expect(keys.?.eql(try lists.mapOf(sql_type.decimal(11, 1), .varchar)));
    try std.testing.expect((try commonType(&lists, a, m1, try lists.mapOf(.integer, .integer))) == null);
    try std.testing.expect((try commonType(&lists, a, m1, try lists.of(m1.map.entry))) == null);
    try std.testing.expect((try commonType(&lists, a, .null, m1)).?.eql(m1));
}

test "array types: interning, names and common types" {
    // sql-types spec, "Array type names and casts" and "Arrays as lists"
    // (design D1, D2 and D4 of fixed-size-arrays).
    var lists: ListTypes = .init(std.testing.allocator, std.testing.io);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r3 = try lists.arrayOf(.real, 3);
    try std.testing.expect(r3.array == (try lists.arrayOf(.real, 3)).array);
    try std.testing.expect(!r3.eql(try lists.arrayOf(.real, 4)));
    try std.testing.expect(!r3.eql(try lists.of(.real)));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("REAL[3]", try std.fmt.bufPrint(&buf, "{f}", .{r3}));
    try std.testing.expectEqualStrings("INTEGER[2][]", try std.fmt.bufPrint(&buf, "{f}", .{try lists.of(try lists.arrayOf(.integer, 2))}));
    try std.testing.expectEqualStrings("INTEGER[][3]", try std.fmt.bufPrint(&buf, "{f}", .{try lists.arrayOf(try lists.of(.integer), 3)}));
    try std.testing.expectEqual(sql_type.Physical.list, r3.physical());
    try std.testing.expect(r3.elementType() == .real);
    // Same size: an array; another size or a list: a list.
    const int2 = try lists.arrayOf(.integer, 2);
    const big2 = try lists.arrayOf(.bigint, 2);
    try std.testing.expect((try commonType(&lists, a, int2, big2)).?.eql(big2));
    try std.testing.expect((try commonType(&lists, a, int2, try lists.arrayOf(.real, 2))).?.eql(try lists.arrayOf(.double, 2)));
    try std.testing.expect((try commonType(&lists, a, int2, try lists.arrayOf(.integer, 3))).?.eql(try lists.of(.integer)));
    try std.testing.expect((try commonType(&lists, a, int2, try lists.of(.bigint))).?.eql(try lists.of(.bigint)));
    try std.testing.expect((try commonType(&lists, a, try lists.of(.null), int2)).?.eql(try lists.of(.integer)));
    try std.testing.expect((try commonType(&lists, a, int2, try lists.of(.varchar))) == null);
    try std.testing.expect((try commonType(&lists, a, .null, int2)).?.eql(int2));
}
