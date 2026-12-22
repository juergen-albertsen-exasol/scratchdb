//! Binds a parsed statement into a typed plan (design D7): resolves names
//! case-insensitively with exact-spelling preference, types every expression,
//! adapts quoted literals to their context, inserts implicit conversions and
//! names the output columns. Errors fill the diagnostic and return
//! `error.Sql` (categories `binding` and `type`).
const std = @import("std");
const types = @import("../types.zig");
const ast = @import("../sql/ast.zig");
const bound = @import("bound.zig");
const partition = @import("partition.zig");
const functions = @import("functions.zig");
const joins = @import("joins.zig");
const decorrelate = @import("decorrelate.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const parser_mod = @import("../sql/parser.zig");
const complete_mod = @import("../sql/complete.zig");
const SqlType = types.SqlType;
/// Argument kinds of the functions the binder checks by signature.
const ArgKind = enum { text, int, any };
const Value = types.Value;
const Diagnostic = types.Diagnostic;
const decimal = types.decimal;

pub const Error = error{ Sql, OutOfMemory };

/// What binding needs from outside: file access for Parquet paths, the
/// functions of loaded extensions, the type registry (type names), and the
/// statement's time zone, zones and start (design D5 of time-zones).
pub const Env = struct {
    io: std.Io,
    functions: ?*const functions.Registry = null,
    /// Without one, only the built-in type names exist.
    types: ?*const types.TypeRegistry = null,
    /// List types of Parquet columns are interned here; without it they
    /// live in the statement's arena (tests).
    lists: ?*types.ListTypes = null,
    /// The session's zone: local times are read and shown in it.
    time_zone: types.Zone = .utc,
    /// Zone names; without them only `UTC`, `Z` and offsets exist.
    zones: ?*types.Zones = null,
    /// The statement's start, microseconds since 1970-01-01 UTC.
    now: i64 = 0,
    /// The user the session signed in as (`current_user`, design D7 of
    /// users-and-sign-in); null: no one.
    user: ?[]const u8 = null,
    /// `current_setting`; without it every name is unknown.
    settings: ?Settings = null,
    /// The database's catalog; without it every table name is unknown.
    tables: ?Tables = null,
    /// The package version, which `version()` returns after `scratchdb `
    /// (design D7 of introspection).
    version: []const u8 = "",
    /// The database's memory, which `scratchdb_memory()` returns (design
    /// D9 of memory-limit); without it the function is unknown.
    memory: ?Memory = null,
    /// The parameters of a prepared statement (design D5, D6 of
    /// statement-parameters); without them a parameter is an error.
    parameters: ?*Parameters = null,
    /// Records the references of a view to a table that `ALTER TABLE`
    /// renames (design D6 of alter-table).
    watch: ?*Watch = null,
    /// The privilege checks (design D16 of privileges-and-roles); without
    /// them everything is allowed.
    access: ?Access = null,

    /// Who a check is for: the session's user, or inside a view the
    /// view's owner (design D10 of privileges-and-roles; null: nobody,
    /// who may do everything).
    pub const Acting = union(enum) { session, owner: ?[]const u8 };

    pub const Access = struct {
        ctx: *anyopaque,
        /// Whether `who` holds every privilege of `need` (`Need` bits) on
        /// the table or view.
        allowed: *const fn (ctx: *anyopaque, who: Acting, catalog: []const u8, schema: []const u8, name: []const u8, need: Need) error{OutOfMemory}!bool,
        /// Whether `who` may read or write the file `path` (design D12 of
        /// file-access).
        files: *const fn (ctx: *anyopaque, who: Acting, path: []const u8, mode: FileMode) error{OutOfMemory}!FileVerdict,
    };

    pub const FileMode = enum { read, write };
    pub const FileVerdict = enum { allowed, outside, protected };

    /// Privileges on a table or view, as `session.access.Privileges` has
    /// them.
    pub const Need = packed struct(u8) {
        select: bool = false,
        insert: bool = false,
        update: bool = false,
        delete: bool = false,
        _: u4 = 0,
    };

    /// The parameters `$1`, `$2`, ... of a statement being prepared or
    /// executed.
    pub const Parameters = struct {
        /// One per parameter. While preparing, null for a type no context
        /// has fixed yet; the binder fixes them. Executing, all set.
        types: []?SqlType,
        /// The values of `EXECUTE`, one per parameter, as expressions in
        /// the binder's text; null while preparing.
        values: ?[]const *const ast.Expr = null,
        /// Values given as typed constants instead (Flight SQL binding,
        /// design D2 of flight-sql-prepared-statements), one per
        /// parameter; their spans point into the binder's text.
        constants: ?[]const Constant = null,
    };

    /// A parameter value given as a constant: `untyped` for text read
    /// like a quoted literal.
    pub const Constant = struct {
        type: SqlType,
        value: Value,
        untyped: bool = false,
        span: ast.Span,
    };

    pub const Memory = struct {
        ctx: *anyopaque,
        read: *const fn (ctx: *anyopaque) MemoryUsage,
        /// `scratchdb_cache()` and `scratchdb_cache_stats()` (design D5
        /// of table-byte-cache); without them the functions are unknown.
        cache: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator) error{OutOfMemory}![]const CacheRow = null,
        cache_stats: ?*const fn (ctx: *anyopaque) CacheStats = null,
    };

    /// Bytes; `limit` is `maxInt(i64)` without a limit.
    pub const MemoryUsage = struct { limit: u64, used: u64, used_by_tables: u64, used_by_cache: u64 = 0 };

    /// One cached column chunk; names null when no current table's rows
    /// are in its file.
    pub const CacheRow = struct {
        catalog: ?[]const u8 = null,
        schema: ?[]const u8 = null,
        table: ?[]const u8 = null,
        column: ?[]const u8 = null,
        file: []const u8,
        row_group: u64,
        bytes: u64,
        hits: u64,
        protected: bool,
    };

    pub const CacheStats = struct { entries: u64, bytes: u64, hits: u64, misses: u64, evictions: u64 };

    /// Looks a table or view up by its (qualified) name, case-insensitively
    /// (design D3 of schemas-and-views). A table found is held for the
    /// statement: its `version` stays readable until the statement ends.
    pub const Tables = struct {
        ctx: *anyopaque,
        find: *const fn (ctx: *anyopaque, name: ObjectName) error{OutOfMemory}!Lookup,
    };

    pub const Settings = struct {
        ctx: *anyopaque,
        /// The value of the setting `name`, in its type.
        value: *const fn (ctx: *anyopaque, a: std.mem.Allocator, name: []const u8, d: *Diagnostic) Error!SettingValue,
    };

    /// A setting's value in its type (design D3 of typed-current-setting);
    /// null is SQL NULL of the type.
    pub const SettingValue = union(enum) {
        varchar: ?[]const u8,
        bigint: ?i64,
        /// A `VARCHAR[]`, never NULL.
        list: []const []const u8,
        /// A `BOOLEAN` (design D8 of listen-beyond-localhost).
        boolean: ?bool,
    };

    /// The zone context of conversions.
    pub fn tz(env: Env) types.timezone.Context {
        return .{ .zone = env.time_zone, .zones = env.zones };
    }
};

const no_added_types: types.TypeRegistry = .{};

/// A column of a table, as created.
pub const StoredColumn = struct {
    name: []const u8,
    type: SqlType,
    not_null: bool,
};

/// What a view's text says about a table that `ALTER TABLE` renames or
/// whose columns it renames (design D6 of alter-table): binding the view
/// with it set records an edit of the view's text per reference.
pub const Watch = struct {
    /// The view whose text is watched.
    view: ViewKey,
    /// The table.
    table: ViewKey,
    /// The table's columns as named before.
    old_names: []const []const u8,
    /// Per table column: its new name, or null when it keeps its name.
    renames: []const ?[]const u8,
    /// The table's new name, or null.
    new_name: ?[]const u8,
    /// Where the view's text lies in the binder's text, once bound.
    start: ?usize = null,
    end: usize = 0,
    /// Replacements of byte ranges of the view's text (from its start).
    edits: std.ArrayList(Edit) = .empty,

    pub const Edit = struct { start: usize, end: usize, text: []const u8 };

    fn within(w: *const Watch, span: ast.Span) bool {
        const s = w.start orelse return false;
        return span.start >= s and span.end <= w.end;
    }

    fn add(w: *Watch, a: std.mem.Allocator, span: ast.Span, text: []const u8) error{OutOfMemory}!void {
        const s = w.start.?;
        for (w.edits.items) |e| if (e.start == span.start - s) return;
        try w.edits.append(a, .{ .start = span.start - s, .end = span.end - s, .text = text });
    }

    /// The view's text with every edit applied.
    pub fn apply(w: *const Watch, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        const edits = try a.dupe(Edit, w.edits.items);
        std.mem.sort(Edit, edits, {}, struct {
            fn less(_: void, x: Edit, y: Edit) bool {
                return x.start < y.start;
            }
        }.less);
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        for (edits) |e| {
            if (e.start < at) continue;
            try out.appendSlice(a, text[at..e.start]);
            try out.appendSlice(a, e.text);
            at = e.end;
        }
        try out.appendSlice(a, text[at..]);
        return out.items;
    }
};

/// A name as SQL text: quoted when it needs quotes.
pub fn nameText(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    if (!complete_mod.needsQuotes(name)) return name;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (name) |c| {
        if (c == '"') try out.append(a, '"');
        try out.append(a, c);
    }
    try out.append(a, '"');
    return out.items;
}

/// A table's or view's name as written, qualified or not (design D3 of
/// schemas-and-views).
pub const ObjectName = struct {
    catalog: ?[]const u8 = null,
    schema: ?[]const u8 = null,
    name: []const u8,
    /// The catalog of unqualified and two-part names: null for the main
    /// catalog, else the catalog of the view whose query is being bound
    /// (design D4 of attach).
    default_catalog: ?[]const u8 = null,

    fn of(qn: ast.QualifiedName, default_catalog: ?[]const u8) ObjectName {
        return .{
            .catalog = if (qn.catalog) |c| c.value else null,
            .schema = if (qn.schema) |sc| sc.value else null,
            .name = qn.name.value,
            .default_catalog = default_catalog,
        };
    }
};

/// The main catalog's name.
pub const main_catalog = "scratchdb";

/// Whether an expression reads no column and no table: literals,
/// parameters and operators over them.
fn constantAst(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .integer, .decimal, .float, .string, .bytes, .boolean, .null, .parameter => true,
        .unary => |u| constantAst(u.operand),
        .binary => |bin| constantAst(bin.left) and constantAst(bin.right),
        .cast => |c| constantAst(c.operand),
        .interval => |i| constantAst(i.operand),
        else => false,
    };
}

/// What a name stands for in the catalog.
pub const Lookup = union(enum) {
    table: TableInfo,
    view: ViewInfo,
    /// The schema has no object of that name.
    missing,
    no_schema,
    no_catalog,
    /// A two-part name whose first part is a schema of the default
    /// catalog and an attached catalog (design D4 of attach).
    ambiguous,
};

/// A view as the binder sees it: its text is bound at every use (design D4
/// of schemas-and-views). Valid for the statement.
pub const ViewInfo = struct {
    /// The catalog's, schema's and view's names as created.
    catalog: []const u8 = main_catalog,
    schema: []const u8,
    name: []const u8,
    text: []const u8,
    /// `CREATE VIEW name (columns)`: names for the leading columns.
    columns: []const []const u8,
    /// The view's owner, whose privileges its query reads with (design
    /// D10 of privileges-and-roles); null: nobody, who may do everything.
    owner: ?[]const u8 = null,
};

/// A table as the binder sees it.
pub const TableInfo = struct {
    /// The catalog's and schema's names as created.
    catalog: []const u8 = main_catalog,
    schema: []const u8 = "public",
    name: []const u8,
    columns: []const StoredColumn,
    /// Per column: the default's SQL text, or none.
    defaults: []const ?[]const u8,
    /// The rows as of the statement's start: an `exec.table.Version`.
    version: *anyopaque,
    /// `PRIMARY KEY` and `UNIQUE` keys, in the table's order.
    keys: []const TableDef.Key = &.{},
    /// A table of `information_schema`, built for the statement: never
    /// written (design D4 of introspection).
    system: bool = false,
};

/// `CREATE TABLE`, checked (design D4 of in-memory-tables).
pub const TableDef = struct {
    name: []const u8,
    columns: []const StoredColumn,
    defaults: []const ?[]const u8,
    keys: []const Key,
    /// For `AS query`: the plan whose rows fill the table, its
    /// projections the columns in order.
    plan: ?bound.Plan = null,

    pub const Key = struct { primary: bool, columns: []const u16 };
};

/// `INSERT`, bound: the target and the plan whose projections are exactly
/// the table's columns in order, of their types.
pub const InsertPlan = struct {
    table: TableInfo,
    plan: bound.Plan,
    /// `ON CONFLICT DO NOTHING` (design D4 of upserts): per key of the
    /// table, whether a row conflicting on it is skipped. Empty: none is.
    skip: []const bool = &.{},
    /// `ON CONFLICT DO UPDATE` (design D5 of upserts): then `plan` is not
    /// run.
    upsert: ?Upsert = null,

    /// The plan of `excluded LEFT JOIN target ON key`, its projections the
    /// target row's position (NULL for a new row), then every column's
    /// value: the new row's for a new row, else the updated one. Rows
    /// that `WHERE` leaves unchanged are filtered out.
    pub const Upsert = struct {
        plan: bound.Plan,
        /// The arbiter key: an index into the table's keys.
        key: usize,
    };
};

/// Binds `CREATE TABLE`: types, column names, keys, defaults (design D4,
/// D5 of in-memory-tables), or the query of `AS query`.
pub fn bindCreateTable(arena: std.mem.Allocator, env: Env, text: []const u8, ct: ast.CreateTable, d: *Diagnostic) Error!TableDef {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return b.createTable(ct);
}

/// `CREATE VIEW`, checked: the view's column names (design D5 of
/// schemas-and-views).
pub const ViewDef = struct {
    columns: []const []const u8,
};

/// Binds the query of `CREATE VIEW` once, on its own, for its errors and
/// column names (design D5 of schemas-and-views). `schema` is the name of
/// the view's schema as created, `catalog` its catalog's (whose names the
/// query reads, design D4 of attach).
pub fn bindCreateView(arena: std.mem.Allocator, env: Env, text: []const u8, cv: ast.CreateView, catalog: []const u8, schema: []const u8, d: *Diagnostic) Error!ViewDef {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    if (!std.ascii.eqlIgnoreCase(catalog, main_catalog)) b.default_catalog = catalog;
    return b.createView(cv, catalog, schema);
}

/// Checks a column's `DEFAULT` as `CREATE TABLE` does (design D5 of
/// alter-table): bound once, converted to the column's type.
pub fn checkDefault(arena: std.mem.Allocator, env: Env, text: []const u8, e: *const ast.Expr, column: StoredColumn, d: *Diagnostic) Error!void {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    _ = try b.defaultExpr(e, column);
}

/// Binds `INSERT` (design D4 of in-memory-tables).
pub fn bindInsert(arena: std.mem.Allocator, env: Env, text: []const u8, ins: ast.Insert, d: *Diagnostic) Error!InsertPlan {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return b.insert(ins);
}

/// `DELETE` or `UPDATE`, bound (design D2 of delete-and-update): the
/// target and the plan whose projections are the row's position in the
/// target's version and, for `UPDATE`, the new value of every column.
pub const DmlPlan = struct {
    table: TableInfo,
    plan: bound.Plan,
    /// `UPDATE`: per table column, whether `SET` assigns it. Empty for
    /// `DELETE`.
    assigned: []const bool,
};

/// Binds `DELETE` (design D2 of delete-and-update).
pub fn bindDelete(arena: std.mem.Allocator, env: Env, text: []const u8, del: ast.Delete, d: *Diagnostic) Error!DmlPlan {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return b.dml(del.table, del.alias, del.using, del.where, null, del.span);
}

/// Binds `UPDATE` (design D2 of delete-and-update).
pub fn bindUpdate(arena: std.mem.Allocator, env: Env, text: []const u8, up: ast.Update, d: *Diagnostic) Error!DmlPlan {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return b.dml(up.table, up.alias, up.from, up.where, up.set, up.span);
}

/// `MERGE`, bound (design D2 of merge): the target and the plan whose
/// projections are the target row's position (NULL for a row to insert),
/// the action (`merge_update`, `merge_delete`, `merge_insert`), then every
/// column's value. Rows without an action are filtered out.
pub const MergePlan = struct {
    table: TableInfo,
    plan: bound.Plan,
};

pub const merge_update: i64 = 1;
pub const merge_delete: i64 = 2;
pub const merge_insert: i64 = 3;

/// Binds `MERGE` (design D2 of merge).
pub fn bindMerge(arena: std.mem.Allocator, env: Env, text: []const u8, m: ast.Merge, d: *Diagnostic) Error!MergePlan {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return b.merge(m);
}

/// Whether a value of type `from` may be stored in a column of type `to`
/// (design D6 of in-memory-tables: assignment conversions).
fn assignable(from: SqlType, to: SqlType) bool {
    if (from == .null or from.eql(to)) return true;
    // A list to a list whose elements it assigns to (design D4 of
    // list-values), and to `VARCHAR`.
    if (from == .list and to == .list) return assignable(from.list.*, to.list.*);
    // Lists and arrays likewise, a list's length checked per value
    // (design D3 of fixed-size-arrays).
    if (from.isListLike() and to.isListLike()) {
        if (from == .array and to == .array and from.array.size != to.array.size) return false;
        return assignable(from.elementType(), to.elementType());
    }
    // Maps likewise, keys and values (design D5 of maps).
    if (from == .map and to == .map) return assignable(from.map.key, to.map.key) and assignable(from.map.value, to.map.value);
    // Structs likewise, field by field by name (design D5 of structs).
    if (from == .@"struct" and to == .@"struct") {
        if (!types.value.castable(from, to)) return false;
        for (to.@"struct".fields) |f| {
            const i = from.@"struct".find(f.name) orelse return false;
            if (!assignable(from.@"struct".fields[i].type, f.type)) return false;
        }
        return true;
    }
    if (from == .added or to == .added or from.isNested() or to.isNested()) return to == .varchar and from != .added;
    if (from.family() == .numeric and to.family() == .numeric) return true;
    if (to == .varchar) return true;
    return switch (from) {
        .date => to == .timestamp or to == .timestamptz,
        .timestamp => to == .timestamptz or to == .date or to == .time,
        .timestamptz => to == .timestamp or to == .date or to == .time,
        else => false,
    };
}

/// `COPY ... TO`, bound (design D2 of copy-to): the query and where and how
/// its rows are written.
pub const CopyPlan = struct {
    plan: bound.Plan,
    path: []const u8,
    format: CopyFormat,
    overwrite: bool,
    header: bool,
    delimiter: u8,
};

pub const CopyFormat = enum { parquet, csv, json };

/// Binds `COPY ... TO`: options, target path and format, then the query
/// (design D2 of copy-to). Nothing touches the file system.
pub fn bindCopy(arena: std.mem.Allocator, env: Env, text: []const u8, c: ast.Copy, d: *Diagnostic) Error!CopyPlan {
    const Option = enum { format, overwrite, header, delimiter };
    var seen: [4]?ast.CopyOption = @splat(null);
    for (c.options) |o| {
        const which = std.meta.stringToEnum(Option, try std.ascii.allocLowerString(arena, o.name.value)) orelse
            return d.fail(.binding, "unknown COPY option \"{s}\"; the options are FORMAT, OVERWRITE, HEADER, DELIMITER", .{o.name.value});
        const slot = &seen[@backingInt(which)];
        if (slot.* != null) return d.fail(.binding, "COPY option {s} is given more than once", .{optionName(which)});
        slot.* = o;
    }
    const overwrite = try boolOption(seen[@backingInt(Option.overwrite)], "OVERWRITE", d);
    const header = try boolOption(seen[@backingInt(Option.header)], "HEADER", d);
    var delimiter: u8 = ',';
    if (seen[@backingInt(Option.delimiter)]) |o| {
        const v = o.value orelse return d.fail(.binding, "COPY option DELIMITER needs a value, e.g. DELIMITER ';'", .{});
        if (v.kind != .string or v.text.len != 1 or !std.ascii.isAscii(v.text[0])) {
            return d.fail(.binding, "COPY option DELIMITER takes one ASCII character in single quotes, not {s}", .{quotedValue(arena, v) catch v.text});
        }
        delimiter = v.text[0];
    }
    if (c.path.len == 0) return d.fail(.binding, "COPY needs a target file", .{});
    if (c.path[c.path.len - 1] == '/') {
        return d.fail(.binding, "COPY writes one file; \"{s}\" names a directory", .{c.path});
    }
    const by_extension = formatOfPath(c.path);
    const format: CopyFormat = if (seen[@backingInt(Option.format)]) |o| blk: {
        const v = o.value orelse return d.fail(.binding, "COPY option FORMAT needs a value: parquet, csv or json", .{});
        const named = std.meta.stringToEnum(CopyFormat, try std.ascii.allocLowerString(arena, v.text)) orelse
            return d.failHint(.binding, "unknown COPY format \"{s}\"", .{v.text}, "FORMAT takes parquet, csv or json", .{});
        if (by_extension) |e| if (e.format != named) {
            return d.fail(.binding, "FORMAT {s} contradicts the extension \"{s}\" of \"{s}\"", .{ formatName(named), e.extension, c.path });
        };
        break :blk named;
    } else if (by_extension) |e| e.format else {
        return d.failHint(.binding, "cannot tell the format of \"{s}\" from its extension: add (FORMAT parquet), (FORMAT csv) or (FORMAT json)", .{c.path}, "the extensions .parquet, .csv, .json, .jsonl and .ndjson choose a format", .{});
    };
    if (format != .csv) {
        if (seen[@backingInt(Option.header)] != null) return d.fail(.binding, "COPY option HEADER applies to CSV only, not to {s}", .{formatName(format)});
        if (seen[@backingInt(Option.delimiter)] != null) return d.fail(.binding, "COPY option DELIMITER applies to CSV only, not to {s}", .{formatName(format)});
    }
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    try b.checkFile(c.path, c.path, .write);
    const top = try b.query(c.query.*);
    if (format == .parquet) for (top.columns) |col| {
        if (col.type.isListLike()) return d.failHint(.type, "list column \"{s}\" cannot be written to Parquet yet", .{col.name}, "write it to JSON, or CAST it to VARCHAR", .{});
        if (col.type == .@"struct") return d.failHint(.type, "struct column \"{s}\" cannot be written to Parquet yet", .{col.name}, "write it to JSON, or CAST it to VARCHAR", .{});
        if (col.type == .map) return d.failHint(.type, "map column \"{s}\" cannot be written to Parquet yet", .{col.name}, "write it to JSON, or CAST it to VARCHAR", .{});
    };
    return .{
        .plan = .{ .query = top, .subqueries = b.subqueries.items, .ctes = b.cte_slots, .domains = b.domains, .kept_builds = b.kept_builds, .text = b.text },
        .path = c.path,
        .format = format,
        .overwrite = overwrite orelse false,
        .header = header orelse true,
        .delimiter = delimiter,
    };
}

fn optionName(o: anytype) []const u8 {
    return switch (o) {
        .format => "FORMAT",
        .overwrite => "OVERWRITE",
        .header => "HEADER",
        .delimiter => "DELIMITER",
    };
}

fn formatName(f: CopyFormat) []const u8 {
    return switch (f) {
        .parquet => "Parquet",
        .csv => "CSV",
        .json => "JSON",
    };
}

fn quotedValue(a: std.mem.Allocator, v: ast.OptionValue) error{OutOfMemory}![]const u8 {
    return if (v.kind == .string) std.fmt.allocPrint(a, "'{s}'", .{v.text}) else v.text;
}

/// A boolean option: null when not given, true without a value.
fn boolOption(o: ?ast.CopyOption, name: []const u8, d: *Diagnostic) Error!?bool {
    const opt = o orelse return null;
    const v = opt.value orelse return true;
    if (v.kind != .number) {
        if (std.ascii.eqlIgnoreCase(v.text, "true")) return true;
        if (std.ascii.eqlIgnoreCase(v.text, "false")) return false;
    }
    return d.fail(.binding, "COPY option {s} takes true or false, not \"{s}\"", .{ name, v.text });
}

/// The format a target's extension names, matched ASCII
/// case-insensitively.
fn formatOfPath(path: []const u8) ?struct { format: CopyFormat, extension: []const u8 } {
    const base = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0..];
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    const ext = base[dot..];
    const table = [_]struct { []const u8, CopyFormat }{
        .{ ".parquet", .parquet }, .{ ".csv", .csv }, .{ ".json", .json }, .{ ".jsonl", .json }, .{ ".ndjson", .json },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry[0])) return .{ .format = entry[1], .extension = ext };
    }
    return null;
}

/// A type name of `PREPARE`'s list (design D5 of statement-parameters).
pub fn bindTypeName(arena: std.mem.Allocator, env: Env, text: []const u8, tn: ast.TypeName, d: *Diagnostic) Error!SqlType {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return b.typeOf(tn);
}

/// Binds a query. Other statements are run by the session without binding.
pub fn bind(arena: std.mem.Allocator, env: Env, text: []const u8, statement: ast.Statement, d: *Diagnostic) Error!bound.Plan {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return switch (statement) {
        .query => |q| blk: {
            const top = try b.query(q);
            // `b.text` has grown by the views' texts (design D4 of
            // schemas-and-views).
            break :blk .{ .query = top, .subqueries = b.subqueries.items, .ctes = b.cte_slots, .domains = b.domains, .kept_builds = b.kept_builds, .text = b.text };
        },
        .load, .checkpoint, .attach, .detach, .set, .show, .show_list, .describe, .reset, .create_table, .insert, .delete, .update, .merge, .drop_table, .create_schema, .drop_schema, .create_view, .drop_view, .transaction, .copy, .prepare, .execute, .deallocate, .create_user, .alter_user, .drop_user, .create_role, .drop_role, .grant, .show_grants, .kill, .alter_table, .show_create, .explain => d.fail(.internal, "not a query", .{}),
    };
}

const ScopeColumn = struct {
    name: []const u8,
    qualifier: ?[]const u8,
    /// For a table or view referenced without an alias: its schema's name,
    /// which a column reference may name too (`public.t.a`, design D3 of
    /// schemas-and-views), and its catalog's (design D4 of attach).
    schema: ?[]const u8 = null,
    catalog: ?[]const u8 = null,
    type: SqlType,
    /// The column of the source's row it stands for (the scope's order is
    /// the order of `*`, which differs from the row's for joins).
    index: u32 = 0,
    /// A `USING` column of one side of a join: found only when qualified,
    /// left out of `*`, kept in `t.*` (design D3 of zig-joins).
    merged_away: bool = false,
    /// For a Parquet column of a type scratchdb cannot read: the Parquet
    /// type. Using the column is an error.
    unsupported: ?[]const u8 = null,
    /// Not part of `*` (the `filename` column of Parquet files).
    virtual: bool = false,
    /// The column of the table `Env.watch` names that it stands for
    /// (design D6 of alter-table).
    watched: ?u16 = null,
};

/// A column of a star before `EXCLUDE`/`REPLACE`: of this query's scope,
/// or (`outer`) of a query around it.
const StarColumn = struct {
    column: ScopeColumn,
    outer: bool = false,
};

const Scope = struct {
    columns: []const ScopeColumn,
    has_from: bool,
    /// Select-list aliases usable in `ORDER BY` expressions, for names no
    /// column of `columns` has (design D2).
    aliases: []const Alias = &.{},
    /// In a JOIN condition after a comma: the columns of the items before
    /// the comma, found only when `columns` has no match (design D6 of
    /// zig-joins).
    fallback: []const ScopeColumn = &.{},
};

/// The source column `index` stands for: the name of its scope column.
fn nameOf(columns: []const ScopeColumn, index: u32) []const u8 {
    for (columns) |c| {
        if (c.index == index) return c.name;
    }
    return "";
}

const Alias = struct {
    name: []const u8,
    expr: *const bound.Expr,
    /// The select-list item the alias names (design D1 of
    /// grouping-keys-per-item).
    index: u32,
};

/// Where aggregate calls may appear while an expression is bound (design
/// D2 of zig-aggregation).
const AggScope = union(enum) {
    /// Not here: the clause, for the message.
    forbidden: []const u8,
    /// Inside another aggregate's argument.
    nested,
    /// In a select list, `HAVING` or `ORDER BY`: calls are collected.
    collect: *std.ArrayList(bound.AggregateCall),
};

/// Where window function calls may appear while an expression is bound
/// (design D3 of zig-window-functions).
const WinScope = union(enum) {
    /// Not here: the clause, for the message.
    forbidden: []const u8,
    /// Inside an aggregate's argument.
    in_aggregate,
    /// Inside a window call's arguments, `PARTITION BY` or `ORDER BY`.
    nested,
    /// In the select list or `ORDER BY` of a `SELECT`: calls are collected.
    collect: *std.ArrayList(PendingWindow),
};

/// One key of a window's `ORDER BY`, over the level row.
const WindowOrderKey = struct {
    expr: *const bound.Expr,
    descending: bool,
    nulls_first: bool,
};

/// A window call as bound, before the level is assembled (design D4):
/// arguments and keys are expressions over the level row.
const PendingWindow = struct {
    function: bound.WindowFunction,
    args: []*const bound.Expr,
    partition: []*const bound.Expr,
    order: []WindowOrderKey,
    frame: bound.Frame,
    ignore_nulls: bool,
    type: SqlType,
    span: ast.Span,

    fn same(x: *const PendingWindow, y: *const PendingWindow) bool {
        if (x.ignore_nulls != y.ignore_nulls or !sameFrame(x.frame, y.frame)) return false;
        if (std.meta.activeTag(x.function) != std.meta.activeTag(y.function)) return false;
        if (x.function == .aggregate) {
            const fa = x.function.aggregate;
            const fb = y.function.aggregate;
            if (!fa.function.eql(fb.function) or fa.distinct != fb.distinct or (fa.filter == null) != (fb.filter == null)) return false;
        }
        if (!x.type.eql(y.type) or !bound.sameExprs(x.args, y.args) or !bound.sameExprs(x.partition, y.partition)) return false;
        if (x.order.len != y.order.len) return false;
        for (x.order, y.order) |a, b| {
            if (a.descending != b.descending or a.nulls_first != b.nulls_first or !bound.sameExpr(a.expr, b.expr)) return false;
        }
        return true;
    }
};

/// Whether two frames are the same (offsets compared as expressions).
fn sameFrame(x: bound.Frame, y: bound.Frame) bool {
    if (x.units != y.units or x.exclude != y.exclude or !x.range_type.eql(y.range_type)) return false;
    return sameBound(x.start, y.start) and sameBound(x.end, y.end);
}

fn sameBound(x: bound.FrameBound, y: bound.FrameBound) bool {
    if (x.kind != y.kind) return false;
    if (x.offset == null or y.offset == null) return x.offset == null and y.offset == null;
    return bound.sameExpr(x.offset.?, y.offset.?);
}

/// A window of a `WINDOW` clause, merged with the window it builds on.
const NamedWindow = struct {
    name: []const u8,
    over: *const ast.Over,
};

const AstCall = @FieldType(ast.Expr.Kind, "call");

/// The `ORDER BY` of a query: its keys, or `ORDER BY ALL`.
const OrderClause = struct {
    by: []const ast.OrderItem = &.{},
    all: ?ast.OrderAll = null,

    fn of(q: ast.Query) OrderClause {
        return .{ .by = q.order_by, .all = q.order_all };
    }

    fn empty(o: OrderClause) bool {
        return o.by.len == 0 and o.all == null;
    }
};

/// At most this many grouping sets after expansion (PostgreSQL's limit;
/// decided 2026-12-04).
const max_grouping_sets = 4096;

/// The keys and grouping sets of a `GROUP BY` (design D2 of
/// grouping-extensions).
const Grouping = struct {
    keys: []const *const bound.Expr = &.{},
    sets: []const []const u32 = &.{},
    /// Per visible projection, the index of the key that is that
    /// select-list item, or null; empty without grouping sets (design D1
    /// of grouping-keys-per-item).
    item_keys: []const ?u32 = &.{},
};

/// A bound `GROUP BY` key and the select-list item it belongs to, if any
/// (design D1 of grouping-keys-per-item).
const GroupKey = struct {
    expr: *const bound.Expr,
    item: ?u32,
};

/// Whether `e` contains a window function call.
/// Whether `e` contains a select-list `unnest` call (design D3 of
/// unnest-and-series).
fn hasUnnest(e: *const bound.Expr) bool {
    var found = false;
    visitUnnest(&found, e);
    return found;
}

fn visitUnnest(found: *bool, e: *const bound.Expr) void {
    if (e.kind == .call and e.kind.call.function == .unnest) {
        found.* = true;
        return;
    }
    joins.eachChild(e, found, visitUnnest);
}

/// Collects the arguments of the select-list `unnest` calls by their
/// index, and the level columns used outside them.
const UnnestParts = struct {
    lists: []?*const bound.Expr,
    columns: *std.AutoArrayHashMapUnmanaged(u32, SqlType),
    arena: std.mem.Allocator,
    failed: bool = false,

    fn visit(u: *UnnestParts, e: *const bound.Expr) void {
        switch (e.kind) {
            .call => |c| if (c.function == .unnest) {
                u.lists[c.option] = c.args[0];
                return;
            },
            .column => |i| {
                u.columns.put(u.arena, i, e.type) catch {
                    u.failed = true;
                };
                return;
            },
            else => {},
        }
        joins.eachChild(e, u, visit);
    }
};

/// The table function a name stands for.
fn tableFunction(name: []const u8) ?bound.Generate.Kind {
    for ([_]bound.Generate.Kind{ .unnest, .generate_series, .range }) |k| {
        if (std.ascii.eqlIgnoreCase(name, k.name())) return k;
    }
    return null;
}

fn hasWindow(e: *const bound.Expr) bool {
    var found = false;
    visitWindow(&found, e);
    return found;
}

fn visitWindow(found: *bool, e: *const bound.Expr) void {
    if (e.kind == .window) {
        found.* = true;
        return;
    }
    joins.eachChild(e, found, visitWindow);
}

/// Whether `e` references a column of its level's source (an outer
/// reference is a parameter and does not count).
fn hasColumnRef(e: *const bound.Expr) bool {
    var found = false;
    visitColumn(&found, e);
    return found;
}

fn visitColumn(found: *bool, e: *const bound.Expr) void {
    if (e.kind == .column) {
        found.* = true;
        return;
    }
    joins.eachChild(e, found, visitColumn);
}

/// Whether `e` contains an aggregate call.
fn hasAggregate(e: *const bound.Expr) bool {
    return switch (e.kind) {
        // A window call's own aggregates are checked where its parts are.
        .constant, .column, .param, .window => false,
        .aggregate => true,
        .neg, .not, .cast => |o| hasAggregate(o),
        .arith => |x| hasAggregate(x.left) or hasAggregate(x.right),
        .temporal => |x| hasAggregate(x.left) or hasAggregate(x.right),
        .compare => |x| hasAggregate(x.left) or hasAggregate(x.right),
        .logic => |x| hasAggregate(x.left) or hasAggregate(x.right),
        .concat => |x| hasAggregate(x.left) or hasAggregate(x.right),
        .is_null => |x| hasAggregate(x.operand),
        .case => |x| blk: {
            for (x.whens) |w| {
                if (hasAggregate(w.condition) or hasAggregate(w.result)) break :blk true;
            }
            break :blk if (x.else_result) |r| hasAggregate(r) else false;
        },
        .call => |x| anyAggregate(x.args),
        .external_call => |x| anyAggregate(x.args),
        .in_list => |x| hasAggregate(x.operand) or anyAggregate(x.items),
        // The subquery's own aggregates belong to it; an outer aggregate
        // it uses arrives as a parameter.
        .subquery => |x| (if (x.operand) |o| hasAggregate(o) else false) or anyAggregate(x.params),
    };
}

fn anyAggregate(exprs: []const *const bound.Expr) bool {
    for (exprs) |e| {
        if (hasAggregate(e)) return true;
    }
    return false;
}

/// The first column reference in `e`, if any.
fn firstColumn(e: *const ast.Expr) ?*const ast.Expr {
    return switch (e.kind) {
        .integer, .decimal, .float, .string, .bytes, .boolean, .null, .parameter => null,
        .column => e,
        .unary => |u| firstColumn(u.operand),
        .binary => |x| firstColumn(x.left) orelse firstColumn(x.right),
        .is_null => |x| firstColumn(x.operand),
        .cast => |x| firstColumn(x.operand),
        .at_time_zone => |x| firstColumn(x.operand) orelse if (x.zone) |z| firstColumn(z) else null,
        .interval => |x| firstColumn(x.operand),
        .field => |x| firstColumn(x.operand),
        .case => |x| blk: {
            if (x.operand) |o| if (firstColumn(o)) |c| break :blk c;
            for (x.whens) |w| {
                if (firstColumn(w.condition) orelse firstColumn(w.result)) |c| break :blk c;
            }
            break :blk if (x.else_result) |r| firstColumn(r) else null;
        },
        .call => |x| firstOf(x.args),
        .between => |x| firstColumn(x.operand) orelse firstColumn(x.low) orelse firstColumn(x.high),
        .like => |x| firstColumn(x.operand) orelse firstColumn(x.pattern) orelse if (x.escape) |e2| firstColumn(e2) else null,
        .in_list => |x| firstColumn(x.operand) orelse firstOf(x.items),
        // A subquery's columns are its own.
        .subquery, .exists => null,
        .in_subquery => |x| firstColumn(x.operand),
        .quantified => |x| firstColumn(x.operand),
    };
}

/// Appends the column references in `e` to `out`; false if `e` contains a
/// subquery (an aggregate over it belongs to its own level, design D4 of
/// zig-correlated-subqueries).
fn collectColumns(a: std.mem.Allocator, e: *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) error{OutOfMemory}!bool {
    switch (e.kind) {
        .integer, .decimal, .float, .string, .bytes, .boolean, .null, .parameter => return true,
        .column => {
            try out.append(a, e);
            return true;
        },
        .unary => |u| return collectColumns(a, u.operand, out),
        .binary => |x| return try collectColumns(a, x.left, out) and try collectColumns(a, x.right, out),
        .is_null => |x| return collectColumns(a, x.operand, out),
        .cast => |x| return collectColumns(a, x.operand, out),
        .at_time_zone => |x| return try collectColumns(a, x.operand, out) and (if (x.zone) |z| try collectColumns(a, z, out) else true),
        .interval => |x| return collectColumns(a, x.operand, out),
        .field => |x| return collectColumns(a, x.operand, out),
        .case => |x| {
            if (x.operand) |o| if (!try collectColumns(a, o, out)) return false;
            for (x.whens) |w| {
                if (!try collectColumns(a, w.condition, out) or !try collectColumns(a, w.result, out)) return false;
            }
            return if (x.else_result) |r| collectColumns(a, r, out) else true;
        },
        .call => |x| return collectAll(a, x.args, out),
        .between => |x| return try collectColumns(a, x.operand, out) and try collectColumns(a, x.low, out) and try collectColumns(a, x.high, out),
        .like => |x| return try collectColumns(a, x.operand, out) and try collectColumns(a, x.pattern, out) and (if (x.escape) |e2| try collectColumns(a, e2, out) else true),
        .in_list => |x| return try collectColumns(a, x.operand, out) and try collectAll(a, x.items, out),
        .subquery, .exists, .in_subquery, .quantified => return false,
    }
}

fn collectAll(a: std.mem.Allocator, exprs: []const *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) error{OutOfMemory}!bool {
    for (exprs) |e| {
        if (!try collectColumns(a, e, out)) return false;
    }
    return true;
}

fn firstOf(exprs: []const *const ast.Expr) ?*const ast.Expr {
    for (exprs) |e| {
        if (firstColumn(e)) |c| return c;
    }
    return null;
}

/// A column of a table read from Parquet files.
const TableColumn = struct {
    name: []const u8,
    /// `.null` for an unsupported type.
    type: SqlType,
    /// The Parquet type of a column scratchdb cannot read.
    unsupported: ?[]const u8,
    /// The file the column first occurs in, and the one that gave it its
    /// current type (messages).
    first_file: usize,
    type_file: usize,
};

/// The combined schema of a set of files (design D5 of
/// zig-parquet-file-sets): columns matched by name, types widened only
/// losslessly. File columns named like a partition key (case-insensitively)
/// are left out (design D3 of zig-hive-partitions).
const Schema = struct {
    b: *Binder,
    /// Partition keys, which hide file columns of the same name.
    hidden: []const []const u8 = &.{},
    columns: std.ArrayList(TableColumn) = .empty,
    /// Per file: per file column, its table column, or null if hidden.
    maps: std.ArrayList([]const ?u32) = .empty,

    fn add(s: *Schema, files: []const bound.ParquetFile, fi: usize) Error!void {
        const b = s.b;
        const file = files[fi].file;
        const before = s.columns.items.len;
        const map = try b.arena.alloc(?u32, file.columns.len);
        const taken = try b.arena.alloc(bool, before);
        @memset(taken, false);
        columns: for (file.columns, map) |c, *m| {
            for (s.hidden) |key| {
                if (std.ascii.eqlIgnoreCase(key, c.name)) {
                    m.* = null;
                    continue :columns;
                }
            }
            const t = try s.match(files, fi, c.name, before);
            if (t) |ti| {
                if (taken[ti]) {
                    return b.d.fail(.binding, "column \"{s}\" of \"{s}\" matches column \"{s}\" (from \"{s}\") that another of its columns matches already", .{ c.name, files[fi].path, s.columns.items[ti].name, files[s.columns.items[ti].first_file].path });
                }
                taken[ti] = true;
                try s.combine(files, fi, ti, c);
                m.* = @intCast(ti);
            } else {
                m.* = @intCast(s.columns.items.len);
                try s.columns.append(b.arena, .{
                    .name = c.name,
                    .type = switch (c.kind) {
                        .supported => |x| x.type,
                        .unsupported => .null,
                    },
                    .unsupported = switch (c.kind) {
                        .supported => null,
                        .unsupported => |u| u,
                    },
                    .first_file = fi,
                    .type_file = fi,
                });
            }
        }
        try s.maps.append(b.arena, map);
    }

    /// The table column (among the first `before`, those of earlier
    /// files) a file column matches: the same name, else the one that
    /// equals it case-insensitively.
    fn match(s: *Schema, files: []const bound.ParquetFile, fi: usize, name: []const u8, before: usize) Error!?usize {
        const columns = s.columns.items[0..before];
        for (columns, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name)) return i;
        }
        var found: ?usize = null;
        for (columns, 0..) |c, i| {
            if (!std.ascii.eqlIgnoreCase(c.name, name)) continue;
            if (found) |first| {
                const b = s.b;
                const x = columns[first];
                return b.d.failHint(.binding, "columns \"{s}\" (from \"{s}\") and \"{s}\" (from \"{s}\") both match column \"{s}\" of \"{s}\"", .{
                    x.name, files[x.first_file].path, c.name, files[c.first_file].path, name, files[fi].path,
                }, "read the files separately, or rename the columns so their names differ in more than letter case", .{});
            }
            found = i;
        }
        return found;
    }

    fn combine(s: *Schema, files: []const bound.ParquetFile, fi: usize, ti: usize, c: parquet.Column) Error!void {
        const b = s.b;
        const t = &s.columns.items[ti];
        const old_desc = try describe(b.arena, t.type, t.unsupported);
        switch (c.kind) {
            .unsupported => |u| {
                if (t.unsupported) |tu| if (std.mem.eql(u8, tu, u)) return;
                return s.clash(files, fi, t, old_desc, u);
            },
            .supported => |x| {
                if (t.unsupported != null) return s.clash(files, fi, t, old_desc, try describe(b.arena, x.type, null));
                switch (try s.widen(t.type, x.type)) {
                    .type => |w| {
                        if (!w.eql(t.type)) {
                            t.type = w;
                            t.type_file = fi;
                        }
                        return;
                    },
                    .too_wide => |digits| return b.d.fail(.binding, "column \"{s}\" cannot hold both {f} of \"{s}\" and {f} of \"{s}\": that needs {d} digits, more than 38", .{
                        t.name, t.type, files[t.type_file].path, x.type, files[fi].path, digits,
                    }),
                    .none => {},
                }
                return s.clash(files, fi, t, old_desc, try describe(b.arena, x.type, null));
            },
        }
    }

    const Widened = union(enum) { type: SqlType, none, too_wide: u16 };

    /// The type that holds the values of both `p` and `q` losslessly
    /// (design D8 of numeric-types): integers to the wider, integers and
    /// decimals to a decimal of up to 38 digits, REAL to DOUBLE, a date to
    /// its midnight; two list types to the list of their elements' type
    /// (design D5 of binary-lists-lz4).
    fn widen(s: *Schema, p: SqlType, q: SqlType) Error!Widened {
        if (p.eql(q)) return .{ .type = p };
        if (p.isInteger() and q.isInteger()) return .{ .type = types.sql_type.commonType(p, q).? };
        if (p.isFloat() and q.isFloat()) return .{ .type = .double };
        // Local times and instants do not combine (design D1 of
        // time-zones): the conversion would depend on the session.
        const zoned = (p == .timestamptz) != (q == .timestamptz);
        if (p.family() == .datetime and q.family() == .datetime and !zoned) return .{ .type = .timestamp };
        const exact_p = p.isInteger() or p == .decimal;
        const exact_q = q.isInteger() or q == .decimal;
        if (exact_p and exact_q) {
            const x = p.asDecimal().?;
            const y = q.asDecimal().?;
            const scale = @max(x.scale, y.scale);
            const digits = @as(u16, @max(x.integerDigits(), y.integerDigits())) + scale;
            if (digits > types.sql_type.max_decimal_precision) return .{ .too_wide = digits };
            return .{ .type = types.sql_type.decimal(@intCast(digits), scale) };
        }
        if (p == .list and q == .list) return switch (try s.widen(p.list.*, q.list.*)) {
            .type => |e| .{ .type = try types.registry.listOf(s.b.env.lists, s.b.arena, e) },
            else => |other| other,
        };
        return .none;
    }

    fn clash(s: *Schema, files: []const bound.ParquetFile, fi: usize, t: *const TableColumn, old: []const u8, new: []const u8) Error {
        return s.b.d.failHint(.binding, "column \"{s}\" has type {s} in \"{s}\" but {s} in \"{s}\"", .{
            t.name, old, files[t.type_file].path, new, files[fi].path,
        }, "read the files separately, or convert them to one type", .{});
    }

    fn describe(a: std.mem.Allocator, t: SqlType, unsupported: ?[]const u8) error{OutOfMemory}![]const u8 {
        if (unsupported) |u| return u;
        return std.fmt.allocPrint(a, "{f}", .{t});
    }
};

/// A common table expression in scope.
const CteEntry = struct {
    name: []const u8,
    /// Its columns, renamed by the CTE's column list.
    columns: []const bound.Column,
    cte: *bound.Cte,
    /// References bound so far.
    uses: u32 = 0,
    /// `MATERIALIZED` or `NOT MATERIALIZED`, if written.
    hint: ?bool,
    /// The number of frames where it was defined; a body with parameters
    /// uses those of the innermost of them (decision 10 of
    /// zig-correlated-subqueries).
    depth: usize,
    /// What a reference does while the CTE's own body is bound (design D3
    /// of recursive-ctes); `ready` once it is bound.
    state: CteState = .ready,
    /// References bound as the working table (`working` state).
    working_refs: u32 = 0,
};

/// The states of a CTE of a `WITH RECURSIVE` list while its body is bound
/// (design D3 of recursive-ctes).
const CteState = union(enum) {
    /// A reference is a `.cte` source.
    ready,
    /// The body is no `UNION [ALL]`: a reference is an error.
    wrong_form,
    /// The body is `UNION [ALL]` under this clause: a reference is an
    /// error naming it.
    clause: []const u8,
    /// The starting part (and the body's own `WITH`) is being bound.
    starting,
    /// The recursive part is being bound: a reference reads the working
    /// table.
    working,
};

/// A recursive CTE whose recursive part is being bound.
const OpenRecursion = struct { slot: u32, name: []const u8 };

/// Two subqueries with the same key have the same result: the same text,
/// kind and column type, the same CTEs in scope and the same parameters
/// (outer values over the level that evaluates them).
const SubqueryKey = struct {
    text: []const u8,
    ctes: []const *bound.Cte,
    params: []const *const bound.Expr,
};

/// What a reference to an item before a comma does (design D6 of
/// zig-joins): rebind the item with the earlier items (`lateral_ok`), or
/// fail naming the join's keyword.
const JoinCondition = struct { lateral_ok: bool, keyword: []const u8 };

/// A query around the one being bound (design D3 of
/// zig-correlated-subqueries), innermost last on `Binder.frames`.
const Frame = struct {
    kind: enum {
        /// A subquery in an expression: references become its parameters.
        subquery,
        /// A LATERAL derived table: references become its parameters.
        lateral,
        /// A derived table without LATERAL: a reference to the items
        /// before it is an error; outer queries further out stay visible.
        derived,
    },
    /// What the query may reference: for a subquery, the level that
    /// evaluates it; for a derived table, the items before it.
    scope: Scope,
    /// Where aggregates of that level may appear (outer aggregates, D4).
    agg: AggScope,
    /// The outer values used, over `scope`'s row.
    params: std.ArrayList(*const bound.Expr) = .empty,
    /// For a match in `scope.fallback` (items before a comma).
    join_condition: ?JoinCondition = null,
    /// A LATERAL derived table on the right of a RIGHT or FULL join: the
    /// join's keyword; any reference is an error (decision 9).
    forbidden: ?[]const u8 = null,

    fn boundary(f: *const Frame) bool {
        return f.kind != .derived;
    }
};

/// How a derived table in `FROM` is bound: what a LATERAL one may
/// reference (design D7 of zig-correlated-subqueries).
const FromContext = struct {
    scope: Scope = .{ .columns = &.{}, .has_from = true },
    join_condition: ?JoinCondition = null,
    forbidden: ?[]const u8 = null,
};

/// A subquery as bound, before decorrelation.
const BoundSubquery = struct {
    query: *const bound.Query,
    /// Outer values, over the row of the level around it.
    params: []const *const bound.Expr,
};

/// Whether a recursive part's value of type `from` converts to its
/// column's type `to` (design D4 of recursive-ctes): within a family and
/// without loss of digits.
fn recursiveConversion(from: SqlType, to: SqlType) bool {
    if (from.eql(to) or from == .null) return true;
    if (from.isInteger()) return to.isInteger() or to == .decimal;
    if (from == .decimal) return to == .decimal and from.decimal.scale <= to.decimal.scale;
    if (from == .real) return to == .double;
    return false;
}

/// The name of an open recursion whose working table `q` reads, at any
/// depth of its sources and CTE bodies (design D3 of recursive-ctes).
fn readsWorking(q: *const bound.Query, open: []const OpenRecursion) ?[]const u8 {
    if (open.len == 0) return null;
    return switch (q.source) {
        .working => |slot| for (open) |o| {
            if (o.slot == slot) break o.name;
        } else null,
        .query => |d| readsWorking(d, open),
        .cte => |c| readsWorking(c.query, open),
        .join => |j| readsWorking(j.left, open) orelse readsWorking(j.right, open),
        .set_operation => |so| readsWorking(so.left, open) orelse readsWorking(so.right, open),
        .recursive => |r| readsWorking(r.anchor, open) orelse readsWorking(r.step, open),
        .one_row, .values, .parquet, .table, .domain, .generate => null,
    };
}

/// A view by catalog, schema and name (as created), compared
/// case-insensitively.
pub const ViewKey = struct {
    catalog: []const u8 = main_catalog,
    schema: []const u8,
    name: []const u8,

    pub fn matches(k: ViewKey, catalog: []const u8, schema: []const u8, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(k.catalog, catalog) and std.ascii.eqlIgnoreCase(k.schema, schema) and std.ascii.eqlIgnoreCase(k.name, name);
    }
};

/// A view's name in messages: `"v"`, or `"s.v"` outside `public`.
fn viewDisplay(a: std.mem.Allocator, schema: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    if (std.ascii.eqlIgnoreCase(schema, "public")) return name;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ schema, name });
}

/// A qualified name as written, parts joined by dots (values, no quotes).
fn qualifiedText(a: std.mem.Allocator, qn: ast.QualifiedName) error{OutOfMemory}![]const u8 {
    if (qn.schema == null) return qn.name.value;
    if (qn.catalog) |c| return std.fmt.allocPrint(a, "{s}.{s}.{s}", .{ c.value, qn.schema.?.value, qn.name.value });
    return std.fmt.allocPrint(a, "{s}.{s}", .{ qn.schema.?.value, qn.name.value });
}

/// A column reference's qualifiers as written, joined by dots, without the
/// column's name (`s.t`).
fn qualifierText(a: std.mem.Allocator, ref: ast.ColumnRef) error{OutOfMemory}![]const u8 {
    const q = ref.qualifier orelse return "";
    return qualifiedText(a, .{ .catalog = ref.catalog, .schema = ref.schema, .name = q, .span = q.span });
}

const Binder = struct {
    arena: std.mem.Allocator,
    env: Env,
    text: []const u8,
    d: *Diagnostic,
    /// The columns of the last table bound by `parquetFiles`.
    table_columns: std.ArrayList(TableColumn) = .empty,
    /// The bound values of `EXECUTE`'s parameters, each made at its first
    /// use (design D6 of statement-parameters).
    parameter_values: []?*const bound.Expr = &.{},
    agg: AggScope = .{ .forbidden = "this clause" },
    win: WinScope = .{ .forbidden = "this clause" },
    /// Where a select-list `unnest` may appear (design D3 of
    /// unnest-and-series): counted while a select list is bound.
    srf: union(enum) { forbidden, nested, collect: *u32 } = .forbidden,
    /// While a select list or `ORDER BY` is bound: its aliases so far,
    /// which a bare name in `OVER` may use (design D3 of
    /// zig-window-functions).
    win_aliases: ?*const std.ArrayList(Alias) = null,
    /// The named windows of the `SELECT` being bound (design D3 of
    /// window-frames); every `SELECT` sets its own, so subqueries do not
    /// see those around them.
    windows: []const NamedWindow = &.{},
    /// While a `GROUP BY` expression is bound: the select-list aliases,
    /// which it cannot use (a name that is one gets a hint).
    group_aliases: []const Alias = &.{},
    /// Every table alias of the `FROM` being bound, also those not visible
    /// yet (messages).
    from_aliases: []const []const u8 = &.{},
    /// While a comma item of a `FROM` is bound: the columns of the items
    /// before it (design D6 of zig-joins).
    outer: ?[]const ScopeColumn = null,
    /// While a JOIN condition is bound: whether it may reference the items
    /// before a comma, and the join's keyword (messages).
    join_condition: ?JoinCondition = null,
    /// Set when a JOIN condition referenced an item before a comma: that
    /// item's alias; the item is then bound again (design D6).
    lateral: ?[]const u8 = null,
    /// Every subquery of the statement (the plan's list).
    subqueries: std.ArrayList(bound.Subquery) = .empty,
    /// Per subquery: what identifies it for reuse (design D3 of
    /// zig-ctes-subqueries).
    subquery_keys: std.ArrayList(SubqueryKey) = .empty,
    /// The CTEs visible where binding is, innermost last (design D3 of
    /// zig-ctes-subqueries).
    ctes: std.ArrayList(CteEntry) = .empty,
    /// Number of CTEs bound so far: the next CTE's slot.
    cte_slots: u32 = 0,
    /// While a CTE is bound: the CTEs after it in its `WITH`, not visible
    /// yet (messages).
    later_ctes: []const ast.Cte = &.{},
    /// The queries around the one being bound, innermost last: a name
    /// found only there is an outer reference (design D3 of
    /// zig-correlated-subqueries).
    frames: std.ArrayList(Frame) = .empty,
    /// While `LIMIT` or `OFFSET` is bound: the number of frames outside
    /// it, which it may not reference (decision 3), and the clause.
    limit_floor: ?struct { frames: usize, clause: []const u8 } = null,
    /// Domain slots and kept build sides handed out so far.
    domains: u32 = 0,
    kept_builds: u32 = 0,
    /// The recursive CTEs whose recursive part is being bound, innermost
    /// last; a subquery bound meanwhile must not read their working tables
    /// (design D3 of recursive-ctes).
    open_recursions: std.ArrayList(OpenRecursion) = .empty,
    /// Set while a set operation's operand is bound: its select list keeps
    /// untyped literals untyped, for the set operation to resolve with the
    /// other side (design D4 of set-operations). `select` clears it at
    /// once, so its subqueries and derived tables do not see it.
    keep_untyped: bool = false,
    /// Set while the target of `DELETE`/`UPDATE` is bound: the next table
    /// looked up pushes its rows' positions (design D2 of
    /// delete-and-update).
    positions_target: bool = false,
    /// `ON CONFLICT DO UPDATE` (design D5 of upserts): the insert's rows,
    /// which the next unqualified table name `excluded` in `FROM` stands
    /// for (once).
    excluded: ?*bound.Query = null,
    /// Set while a `DEFAULT` expression is bound: subqueries are refused
    /// with this clause's name (design D5 of in-memory-tables).
    no_subqueries: ?[]const u8 = null,
    /// The views being bound, outermost first (and the view `CREATE VIEW`
    /// creates): a reference to one of them is a cycle (design D4 of
    /// schemas-and-views).
    expanding: std.ArrayList(ViewKey) = .empty,
    /// The start of the name of a select item that is a bare column
    /// reference, while it is bound (design D6 of alter-table).
    watch_item: ?usize = null,
    /// The catalog of unqualified names; null for the main one (design
    /// D4 of attach).
    default_catalog: ?[]const u8 = null,
    /// Whose privileges count: the session's, or inside a view its
    /// owner's (design D16 of privileges-and-roles).
    acting: Env.Acting = .session,

    /// Fails with `permission` unless the acting user holds `need` on the
    /// table or view `qn` (written so) names (design D16).
    fn checkAccess(b: *Binder, qn: ast.QualifiedName, kind: []const u8, catalog: []const u8, schema: []const u8, name: []const u8, need: Env.Need) Error!void {
        const access = b.env.access orelse return;
        if (try access.allowed(access.ctx, b.acting, catalog, schema, name, need)) return;
        var names: std.ArrayList(u8) = .empty;
        inline for (.{ "select", "insert", "update", "delete" }) |f| {
            if (@field(need, f)) {
                if (names.items.len > 0) try names.appendSlice(b.arena, ", ");
                try names.appendSlice(b.arena, comptime upper(f));
            }
        }
        return b.d.failHint(.permission, "permission denied for {s} \"{s}\"", .{ kind, try qualifiedText(b.arena, qn) }, "this needs {s} on it; its owner or an admin can GRANT it", .{names.items});
    }

    fn upper(comptime s: []const u8) []const u8 {
        comptime {
            var out: [s.len]u8 = undefined;
            for (&out, s) |*o, c| o.* = std.ascii.toUpper(c);
            const final = out;
            return &final;
        }
    }

    /// Fails with `permission` unless the acting user may read or write
    /// `path` (design D12 of file-access); `shown` names it in messages
    /// (a glob pattern whose directory is checked).
    fn checkFile(b: *Binder, path: []const u8, shown: []const u8, mode: Env.FileMode) Error!void {
        const access = b.env.access orelse return;
        switch (try access.files(access.ctx, b.acting, path, mode)) {
            .allowed => {},
            .outside => {
                const verb, const setting = switch (mode) {
                    .read => .{ "read", "file_read_directories" },
                    .write => .{ "write", "file_write_directories" },
                };
                return b.d.failHint(.permission, "permission denied: \"{s}\" is outside the directories users may {s}", .{ shown, verb }, "an admin can open its directory: SET GLOBAL {s} = ['<directory>', ...]", .{setting});
            },
            .protected => return b.d.failHint(.permission, "permission denied: \"{s}\" belongs to the database", .{shown}, "the files of data directories and of the temporary directory are for admins only", .{}),
        }
    }

    fn newExpr(b: *Binder, e: bound.Expr) Error!*const bound.Expr {
        const p = try b.arena.create(bound.Expr);
        p.* = e;
        return p;
    }

    fn spanText(b: *const Binder, span: ast.Span) []const u8 {
        return span.text(b.text);
    }

    // Tables (design D4-D6 of in-memory-tables) -------------------------

    /// The table or view a name stands for (design D3 of
    /// schemas-and-views).
    fn lookup(b: *Binder, qn: ast.QualifiedName) Error!Lookup {
        const tables = b.env.tables orelse return if (qn.catalog != null or qn.schema != null) .no_schema else .missing;
        return tables.find(tables.ctx, ObjectName.of(qn, b.default_catalog));
    }

    /// The error for a name that is no table or view: an unknown catalog,
    /// schema or name.
    fn lookupError(b: *Binder, qn: ast.QualifiedName, result: Lookup) Error {
        return switch (result) {
            .no_catalog => b.d.failHint(.binding, "catalog \"{s}\" does not exist", .{if (qn.catalog) |c| c.value else b.default_catalog orelse main_catalog}, "ATTACH adds catalogs", .{}),
            .ambiguous => b.ambiguous(qn),
            .no_schema => b.d.fail(.binding, "schema \"{s}\" does not exist", .{if (qn.schema) |sc| sc.value else "public"}),
            else => b.d.fail(.binding, "table \"{s}\" does not exist", .{try qualifiedText(b.arena, qn)}),
        };
    }

    /// The error for `x.name` where `x` is a schema and a catalog
    /// (design D4 of attach).
    fn ambiguous(b: *Binder, qn: ast.QualifiedName) Error {
        const x = if (qn.schema) |sc| sc.value else qn.name.value;
        return b.d.failHint(.binding, "\"{s}\" is ambiguous: a schema and a catalog", .{x}, "write {s}.{s}.{s} for the schema or {s}.public.{s} for the catalog", .{ b.default_catalog orelse main_catalog, x, qn.name.value, x, qn.name.value });
    }

    fn typeOf(b: *Binder, tn: ast.TypeName) Error!SqlType {
        const registry = b.env.types orelse &no_added_types;
        var t = if (tn.fields.len > 0)
            try b.structType(tn)
        else if (tn.map_types) |kv|
            try types.registry.mapOf(b.env.lists, b.arena, try b.typeOf(kv[0]), try b.typeOf(kv[1]))
        else if (std.mem.eql(u8, tn.name, "VECTOR")) blk: {
            // `VECTOR(n)` is `REAL[n]` (design D2 of fixed-size-arrays).
            if (tn.params.len != 1) return b.d.fail(.type, "VECTOR takes one parameter, its size: {s}", .{b.spanText(tn.span)});
            break :blk try b.arrayOf(.real, tn.params[0], tn.span);
        } else try registry.lookup(tn.name, tn.params, b.spanText(tn.span), b.d);
        // `T[]`, `T[][]`, `T[n]`, ... (design D3 of list-values, D2 of
        // fixed-size-arrays).
        for (tn.suffixes) |size| t = if (size) |n| try b.arrayOf(t, n, tn.span) else try b.listOf(t);
        return t;
    }

    /// The array type `element[size]`: a size from 1 to 100,000 (design
    /// D1 of fixed-size-arrays).
    fn arrayOf(b: *Binder, element: SqlType, size: u32, span: ast.Span) Error!SqlType {
        if (size < 1 or size > types.sql_type.max_array_size) {
            return b.d.fail(.type, "an array's size must be from 1 to {d}, not {d}: {s}", .{ types.sql_type.max_array_size, size, b.spanText(span) });
        }
        return types.registry.arrayOf(b.env.lists, b.arena, element, size);
    }

    /// `STRUCT(name type, ...)` (design D4 of structs): field names
    /// unique, compared case-insensitively.
    fn structType(b: *Binder, tn: ast.TypeName) Error!SqlType {
        const fields = try b.arena.alloc(types.sql_type.StructType.Field, tn.fields.len);
        for (fields, tn.fields, 0..) |*f, tf, i| {
            for (tn.fields[0..i]) |prev| {
                if (std.ascii.eqlIgnoreCase(prev.name.value, tf.name.value)) return b.d.fail(.binding, "struct field \"{s}\" is given twice: {s}", .{ tf.name.value, b.spanText(tn.span) });
            }
            f.* = .{ .name = tf.name.value, .type = try b.typeOf(tf.type) };
        }
        return types.registry.structOf(b.env.lists, b.arena, fields);
    }

    /// `e` converted to a column's type by an assignment conversion (design
    /// D6): as `CAST` does, but only the conversions `assignable` allows;
    /// a quoted literal adapts to any type.
    fn assignConversion(b: *Binder, e: *const bound.Expr, target: SqlType, column: []const u8) Error!*const bound.Expr {
        if (e.untyped and types.value.castable(.varchar, target)) return b.coerce(e, target);
        if (!assignable(e.type, target) or !types.value.castable(e.type, target)) {
            return b.d.failHint(.type, "cannot assign {f} to column \"{s}\" of type {f}", .{ e.type, column, target }, "convert the value explicitly: CAST({s} AS {f})", .{ b.spanText(e.span), target });
        }
        if (e.type == .null) return b.coerce(e, target);
        return b.explicitCast(e, target, e.span);
    }

    /// A `DEFAULT` expression (design D5): no columns, subqueries,
    /// aggregates or window calls; converted to the column's type.
    fn defaultExpr(b: *Binder, e: *const ast.Expr, column: StoredColumn) Error!*const bound.Expr {
        const saved_agg = b.agg;
        const saved_win = b.win;
        const saved_sub = b.no_subqueries;
        defer {
            b.agg = saved_agg;
            b.win = saved_win;
            b.no_subqueries = saved_sub;
        }
        b.agg = .{ .forbidden = "DEFAULT" };
        b.win = .{ .forbidden = "DEFAULT" };
        b.no_subqueries = "DEFAULT";
        const empty: Scope = .{ .columns = &.{}, .has_from = false };
        const v = b.expr(e, empty) catch |err| {
            if (err == error.Sql and b.d.category == .binding and std.mem.startsWith(u8, b.d.message, "column \"")) {
                b.d.hint = "a DEFAULT cannot reference columns";
            }
            return err;
        };
        return b.assignConversion(v, column.type, column.name);
    }

    fn createTable(b: *Binder, ct: ast.CreateTable) Error!TableDef {
        if (ct.query) |q| return b.createTableAs(ct.name.name.value, q);
        const n = ct.columns.len;
        const columns = try b.arena.alloc(StoredColumn, n);
        const defaults = try b.arena.alloc(?[]const u8, n);
        var keys: std.ArrayList(TableDef.Key) = .empty;
        var primary: ?ast.Span = null;
        for (ct.columns, columns, 0..) |c, *out, i| {
            for (ct.columns[0..i]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name.value, c.name.value)) {
                    return b.d.fail(.binding, "column \"{s}\" is named more than once in table \"{s}\"", .{ c.name.value, ct.name.name.value });
                }
            }
            out.* = .{ .name = c.name.value, .type = try b.typeOf(c.type_name), .not_null = c.not_null or c.primary_key };
            if (c.primary_key) {
                if (primary != null) return b.d.fail(.binding, "table \"{s}\" has more than one PRIMARY KEY", .{ct.name.name.value});
                primary = c.span;
                try keys.append(b.arena, .{ .primary = true, .columns = try b.arena.dupe(u16, &.{@intCast(i)}) });
            }
            if (c.unique) try keys.append(b.arena, .{ .primary = false, .columns = try b.arena.dupe(u16, &.{@intCast(i)}) });
        }
        for (ct.keys) |k| {
            if (k.primary and primary != null) return b.d.fail(.binding, "table \"{s}\" has more than one PRIMARY KEY", .{ct.name.name.value});
            if (k.primary) primary = k.span;
            const indexes = try b.arena.alloc(u16, k.columns.len);
            const keyword = if (k.primary) "PRIMARY KEY" else "UNIQUE";
            for (k.columns, indexes, 0..) |name, *ix, j| {
                ix.* = for (ct.columns, 0..) |c, ci| {
                    if (std.ascii.eqlIgnoreCase(c.name.value, name.value)) break @intCast(ci);
                } else return b.d.fail(.binding, "column \"{s}\" of {s} does not exist in table \"{s}\"", .{ name.value, keyword, ct.name.name.value });
                if (std.mem.indexOfScalar(u16, indexes[0..j], ix.*) != null) {
                    return b.d.fail(.binding, "column \"{s}\" appears twice in {s}", .{ name.value, keyword });
                }
                if (k.primary) columns[ix.*].not_null = true;
            }
            try keys.append(b.arena, .{ .primary = k.primary, .columns = indexes });
        }
        for (ct.columns, columns, defaults) |c, col, *dflt| {
            dflt.* = null;
            const e = c.default orelse continue;
            _ = try b.defaultExpr(e, col);
            // DEFAULT NULL is no default.
            if (e.kind == .null) continue;
            dflt.* = b.spanText(e.span);
        }
        return .{ .name = ct.name.name.value, .columns = columns, .defaults = defaults, .keys = keys.items };
    }

    /// `CREATE TABLE name AS query`: the query's columns (`NULL` ones as
    /// `VARCHAR`), and a plan over it.
    fn createTableAs(b: *Binder, name: []const u8, q: *const ast.Query) Error!TableDef {
        const inner = try b.arena.create(bound.Query);
        inner.* = try b.query(q.*);
        const n = inner.columns.len;
        const columns = try b.arena.alloc(StoredColumn, n);
        const source_types = try b.arena.alloc(SqlType, n);
        const projections = try b.arena.alloc(*const bound.Expr, n);
        const out_columns = try b.arena.alloc(bound.Column, n);
        for (inner.columns, 0..) |c, i| {
            for (inner.columns[0..i]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name, c.name)) {
                    return b.d.failHint(.binding, "column \"{s}\" is named more than once in table \"{s}\"", .{ c.name, name }, "give the query's columns distinct names with AS", .{});
                }
            }
            const t: SqlType = if (c.type == .null) .varchar else c.type;
            columns[i] = .{ .name = c.name, .type = t, .not_null = false };
            source_types[i] = c.type;
            const ref = try b.newExpr(.{ .type = c.type, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
            projections[i] = try b.coerce(ref, t);
            out_columns[i] = .{ .name = c.name, .type = t };
        }
        const defaults = try b.arena.alloc(?[]const u8, n);
        @memset(defaults, null);
        return .{ .name = name, .columns = columns, .defaults = defaults, .keys = &.{}, .plan = try b.plan(.{
            .source = .{ .query = inner },
            .source_types = source_types,
            .filter = null,
            .projections = projections,
            .columns = out_columns,
        }) };
    }

    /// The failure of a write into `information_schema` (design D4 of
    /// introspection).
    fn readOnly(b: *Binder) Error {
        return b.d.fail(.binding, "information_schema is read-only", .{});
    }

    fn plan(b: *Binder, q: bound.Query) Error!bound.Plan {
        return .{ .query = q, .subqueries = b.subqueries.items, .ctes = b.cte_slots, .domains = b.domains, .kept_builds = b.kept_builds, .text = b.text };
    }

    fn insert(b: *Binder, ins: ast.Insert) Error!InsertPlan {
        const info = switch (try b.lookup(ins.table)) {
            .table => |t| t,
            .view => return b.d.failHint(.binding, "\"{s}\" is a view", .{try qualifiedText(b.arena, ins.table)}, "INSERT writes into tables only", .{}),
            else => |r| return b.lookupError(ins.table, r),
        };
        if (info.system) return b.readOnly();
        // An upsert that updates reads and changes the table too (design
        // D1 of privileges-and-roles).
        const updates = (ins.or_action == .replace) or (if (ins.on_conflict) |oc| oc.action == .update else false);
        try b.checkAccess(ins.table, "table", info.catalog, info.schema, info.name, .{ .insert = true, .update = updates, .select = updates });
        const width = info.columns.len;
        const position = try b.columnPositions(info, ins.columns);
        const given = if (ins.columns.len == 0) width else ins.columns.len;
        // The defaults, bound again from their text with this statement.
        const defaults = try b.insertDefaults(info);
        const source_types = try b.arena.alloc(SqlType, width);
        for (source_types, info.columns) |*t, c| t.* = c.type;
        const out_columns = try b.arena.alloc(bound.Column, width);
        for (out_columns, info.columns) |*o, c| o.* = .{ .name = c.name, .type = c.type };
        var q: bound.Query = .{ .source = undefined, .source_types = source_types, .filter = null, .projections = undefined, .columns = out_columns };
        switch (ins.source) {
            .default_values => {
                const row = try b.arena.alloc(*const bound.Expr, width);
                for (row, defaults) |*o, dflt| o.* = dflt;
                const rows = try b.arena.alloc([]const *const bound.Expr, 1);
                rows[0] = row;
                q.source = .{ .values = rows };
                q.projections = try b.identity(source_types);
            },
            .values => |v| {
                if (v.rows[0].len != given) return b.countError(info, ins.columns.len, v.rows[0].len);
                const saved = b.agg;
                const saved_win = b.win;
                defer {
                    b.agg = saved;
                    b.win = saved_win;
                }
                b.agg = .{ .forbidden = "VALUES" };
                b.win = .{ .forbidden = "VALUES" };
                const empty: Scope = .{ .columns = &.{}, .has_from = false };
                const rows = try b.arena.alloc([]const *const bound.Expr, v.rows.len);
                for (v.rows, rows) |items, *out| {
                    const row = try b.arena.alloc(*const bound.Expr, width);
                    for (row, info.columns, position, defaults) |*o, c, p, dflt| {
                        const item = if (p) |k| items[k] else null;
                        o.* = if (item) |e| try b.assignConversion(try b.expr(e, empty), c.type, c.name) else dflt;
                    }
                    out.* = row;
                }
                q.source = .{ .values = rows };
                q.projections = try b.identity(source_types);
            },
            .query => |aq| {
                const inner = try b.arena.create(bound.Query);
                inner.* = try b.query(aq.*);
                if (inner.columns.len != given) return b.countError(info, ins.columns.len, inner.columns.len);
                const inner_types = try b.arena.alloc(SqlType, inner.columns.len);
                for (inner_types, inner.columns) |*t, c| t.* = c.type;
                const projections = try b.arena.alloc(*const bound.Expr, width);
                for (projections, info.columns, position, defaults) |*o, c, p, dflt| {
                    if (p) |k| {
                        const ref = try b.newExpr(.{ .type = inner_types[k], .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(k) } });
                        o.* = try b.assignConversion(ref, c.type, c.name);
                    } else o.* = dflt;
                }
                q.source = .{ .query = inner };
                q.source_types = inner_types;
                q.projections = projections;
            },
        }
        const conflict = try b.conflictClause(ins, info);
        switch (conflict.action) {
            .none => return .{ .table = info, .plan = try b.plan(q) },
            .nothing => {
                const skip = try b.arena.alloc(bool, info.keys.len);
                for (skip, 0..) |*flag, k| flag.* = if (conflict.key) |only| k == only else true;
                return .{ .table = info, .plan = try b.plan(q), .skip = skip };
            },
            .update => |u| {
                const excluded = try b.arena.create(bound.Query);
                excluded.* = q;
                const key = conflict.key orelse return b.d.fail(.internal, "ON CONFLICT DO UPDATE without a key", .{});
                const upsert = try b.upsertPlan(ins, info, excluded, info.keys[key].columns, u.set, u.where);
                return .{ .table = info, .plan = upsert, .upsert = .{ .plan = upsert, .key = key } };
            },
        }
    }

    /// Per table column: its position among the values of an insert with
    /// the column list `names` (empty: every column in order), if given.
    fn columnPositions(b: *Binder, info: TableInfo, names: []const ast.Name) Error![]?usize {
        const position = try b.arena.alloc(?usize, info.columns.len);
        if (names.len == 0) {
            for (position, 0..) |*p, i| p.* = i;
            return position;
        }
        @memset(position, null);
        for (names, 0..) |name, k| {
            const i = for (info.columns, 0..) |c, ci| {
                if (std.ascii.eqlIgnoreCase(c.name, name.value)) break ci;
            } else return b.d.fail(.binding, "column \"{s}\" of table \"{s}\" does not exist", .{ name.value, info.name });
            if (position[i] != null) return b.d.fail(.binding, "column \"{s}\" is named more than once in the column list", .{name.value});
            position[i] = k;
        }
        return position;
    }

    const Conflict = struct {
        action: union(enum) {
            none,
            nothing,
            update: struct { set: []const ast.Update.Assignment, where: ?*const ast.Expr },
        },
        /// The arbiter key; null: every key (`DO NOTHING` without a target).
        key: ?usize,
    };

    /// `ON CONFLICT`, `INSERT OR IGNORE` and `INSERT OR REPLACE` resolved
    /// against the table's keys (design D2, D7 of upserts).
    fn conflictClause(b: *Binder, ins: ast.Insert, info: TableInfo) Error!Conflict {
        if (ins.or_action) |action| switch (action) {
            .ignore => return .{ .action = .nothing, .key = null },
            .replace => {
                if (info.keys.len != 1) return b.d.failHint(.binding, "INSERT OR REPLACE needs a table with one PRIMARY KEY or UNIQUE key; table \"{s}\" has {d}", .{ info.name, info.keys.len }, "name the key with INSERT ... ON CONFLICT (columns) DO UPDATE SET ...", .{});
                const key = info.keys[0];
                var set: std.ArrayList(ast.Update.Assignment) = .empty;
                for (info.columns, 0..) |c, i| {
                    if (std.mem.indexOfScalar(u16, key.columns, @intCast(i)) != null) continue;
                    const name: ast.Name = .{ .value = c.name, .quoted = true, .span = ins.span };
                    const value = try b.arena.create(ast.Expr);
                    value.* = .{ .span = ins.span, .kind = .{ .column = .{ .qualifier = .{ .value = "excluded", .quoted = true, .span = ins.span }, .name = name } } };
                    try set.append(b.arena, .{ .column = name, .value = value });
                }
                // Key columns only: nothing to change (design D7).
                if (set.items.len == 0) return .{ .action = .nothing, .key = 0 };
                return .{ .action = .{ .update = .{ .set = set.items, .where = null } }, .key = 0 };
            },
        };
        const oc = ins.on_conflict orelse return .{ .action = .none, .key = null };
        var key: ?usize = null;
        if (oc.target.len > 0) {
            const wanted = try b.arena.alloc(u16, oc.target.len);
            var names: std.ArrayList(u8) = .empty;
            for (oc.target, wanted, 0..) |n, *w, k| {
                w.* = for (info.columns, 0..) |c, ci| {
                    if (std.ascii.eqlIgnoreCase(c.name, n.value)) break @intCast(ci);
                } else return b.d.fail(.binding, "column \"{s}\" of table \"{s}\" does not exist", .{ n.value, info.name });
                try names.print(b.arena, "{s}{s}", .{ if (k == 0) "" else ", ", n.value });
            }
            key = for (info.keys, 0..) |k, ki| {
                if (k.columns.len != wanted.len) continue;
                const all = for (wanted) |w| {
                    if (std.mem.indexOfScalar(u16, k.columns, w) == null) break false;
                } else true;
                if (all) break ki;
            } else return b.d.fail(.binding, "ON CONFLICT ({s}) matches no PRIMARY KEY or UNIQUE key of table \"{s}\"", .{ names.items, info.name });
        }
        switch (oc.action) {
            .nothing => return .{ .action = .nothing, .key = key },
            .update => |u| {
                if (key == null) {
                    if (info.keys.len == 0) return b.d.fail(.binding, "ON CONFLICT DO UPDATE needs a PRIMARY KEY or UNIQUE key; table \"{s}\" has none", .{info.name});
                    if (info.keys.len > 1) return b.d.failHint(.binding, "ON CONFLICT DO UPDATE needs a conflict target: table \"{s}\" has {d} keys", .{ info.name, info.keys.len }, "name the key's columns: ON CONFLICT (columns) DO UPDATE ...", .{});
                    key = 0;
                }
                return .{ .action = .{ .update = .{ .set = u.set, .where = u.where } }, .key = key };
            },
        }
    }

    /// Per table column: its assignment in `set`, if any (the checks of
    /// `UPDATE`'s `SET`).
    fn assignmentsOf(b: *Binder, info: TableInfo, set: []const ast.Update.Assignment) Error![]?ast.Update.Assignment {
        const assignment = try b.arena.alloc(?ast.Update.Assignment, info.columns.len);
        @memset(assignment, null);
        for (set) |a| {
            const i = for (info.columns, 0..) |c, ci| {
                if (std.ascii.eqlIgnoreCase(c.name, a.column.value)) break ci;
            } else return b.d.fail(.binding, "column \"{s}\" of table \"{s}\" does not exist", .{ a.column.value, info.name });
            if (assignment[i] != null) return b.d.fail(.binding, "column \"{s}\" is assigned more than once", .{a.column.value});
            assignment[i] = a;
        }
        return assignment;
    }

    /// `ON CONFLICT DO UPDATE` (design D5 of upserts): `excluded LEFT JOIN
    /// target ON excluded.k = target.k ...`, the target with positions.
    fn upsertPlan(b: *Binder, ins: ast.Insert, info: TableInfo, excluded: *bound.Query, key: []const u16, set: []const ast.Update.Assignment, where: ?*const ast.Expr) Error!bound.Plan {
        const width = info.columns.len;
        const assignment = try b.assignmentsOf(info, set);
        const span = if (ins.on_conflict) |oc| oc.span else ins.span;
        const excluded_name: ast.Name = .{ .value = "excluded", .quoted = true, .span = span };
        const target_name = ins.alias orelse ins.table.name;
        var condition: ?*ast.Expr = null;
        for (key) |k| {
            const column: ast.Name = .{ .value = info.columns[k].name, .quoted = true, .span = span };
            const left = try b.arena.create(ast.Expr);
            left.* = .{ .span = span, .kind = .{ .column = .{ .qualifier = excluded_name, .name = column } } };
            const right = try b.arena.create(ast.Expr);
            right.* = .{ .span = span, .kind = .{ .column = .{ .qualifier = target_name, .name = column } } };
            const eq = try b.arena.create(ast.Expr);
            eq.* = .{ .span = span, .kind = .{ .binary = .{ .op = .eq, .left = left, .right = right } } };
            if (condition) |c| {
                const both = try b.arena.create(ast.Expr);
                both.* = .{ .span = span, .kind = .{ .binary = .{ .op = .@"and", .left = c, .right = eq } } };
                condition = both;
            } else condition = eq;
        }
        const tree = try b.arena.create(ast.Join);
        tree.* = .{
            .kind = .left,
            .left = .{ .table = .{ .kind = .{ .table = .{ .name = excluded_name, .span = span } }, .alias = null, .columns = &.{}, .span = span } },
            .right = .{ .table = .{ .kind = .{ .table = ins.table }, .alias = ins.alias, .columns = &.{}, .span = ins.table.span } },
            .condition = .{ .on = condition orelse return b.d.fail(.internal, "a key without columns", .{}) },
            .span = span,
        };
        b.excluded = excluded;
        b.positions_target = true;
        const derived = try b.fromList(&.{.{ .join = tree }});
        if (b.positions_target or b.excluded != null) return b.d.fail(.internal, "the target of ON CONFLICT was not bound", .{});
        // `excluded`'s columns (the join's left side, first in its row)
        // only qualified, so a bare name means the target's column.
        const columns = try b.arena.dupe(ScopeColumn, derived.columns);
        for (columns) |*c| {
            if (c.index < width) c.merged_away = true;
        }
        const scope: Scope = .{ .columns = columns, .has_from = true };
        const position: u32 = for (columns) |c| {
            if (c.virtual and c.name.len == 0) break c.index;
        } else return b.d.fail(.internal, "the target of ON CONFLICT has no positions", .{});
        if (position != 2 * width) return b.d.fail(.internal, "the columns of the target of ON CONFLICT are misplaced", .{});
        const zero: ast.Span = .{ .start = 0, .end = 0 };
        const pos = try b.newExpr(.{ .type = .bigint, .span = zero, .kind = .{ .column = position } });
        const is_new = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .is_null = .{ .operand = pos, .negated = false } } });

        const source = derived.source;
        var filter: ?*const bound.Expr = null;
        if (where) |w| {
            b.agg = .{ .forbidden = "WHERE" };
            b.win = .{ .forbidden = "WHERE" };
            const c = try b.booleanOperand(try b.expr(w, scope));
            if (c.type != .boolean) return b.d.fail(.type, "WHERE condition must be BOOLEAN, not {f}", .{c.type});
            filter = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .logic = .{ .is_and = false, .left = is_new, .right = c } } });
        }
        if (source == .join) {
            var list: std.ArrayList(*const bound.Expr) = .empty;
            if (filter) |f| try joins.conjuncts(b.arena, f, &list);
            filter = null;
            for (list.items) |c| {
                if (try joins.pushWhere(b.arena, source.join, c)) |stays| filter = try joins.andOf(b.arena, filter, stays);
            }
            try joins.finish(b.arena, source.join);
        }

        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var out: std.ArrayList(bound.Column) = .empty;
        try projections.append(b.arena, pos);
        try out.append(b.arena, .{ .name = "position", .type = .bigint });
        b.agg = .{ .forbidden = "UPDATE" };
        b.win = .{ .forbidden = "UPDATE" };
        var defaults: ?[]*const bound.Expr = null;
        for (info.columns, assignment, 0..) |c, a, i| {
            const changed = if (a) |as| if (as.value) |e|
                try b.assignConversion(try b.expr(e, scope), c.type, c.name)
            else blk: {
                if (defaults == null) defaults = try b.insertDefaults(info);
                break :blk defaults.?[i];
            } else try b.newExpr(.{ .type = c.type, .span = zero, .kind = .{ .column = @intCast(width + i) } });
            const new = try b.newExpr(.{ .type = c.type, .span = zero, .kind = .{ .column = @intCast(i) } });
            const whens = try b.arena.alloc(bound.When, 1);
            whens[0] = .{ .condition = is_new, .result = new };
            try projections.append(b.arena, try b.newExpr(.{ .type = c.type, .span = zero, .kind = .{ .case = .{ .whens = whens, .else_result = changed } } }));
            try out.append(b.arena, .{ .name = c.name, .type = c.type });
        }
        var upsert_source = source;
        try b.markRead(&upsert_source, derived.types.len, filter, projections.items);
        return b.plan(.{
            .source = upsert_source,
            .source_types = derived.types,
            .filter = filter,
            .projections = projections.items,
            .columns = out.items,
        });
    }

    /// `MERGE` (design D2 of merge): `target <kind> JOIN source ON
    /// condition`, the target with positions; per row the first fitting
    /// clause's action and values as `CASE` expressions.
    fn merge(b: *Binder, m: ast.Merge) Error!MergePlan {
        const info = switch (try b.lookup(m.table)) {
            .table => |t| t,
            .view => return b.d.failHint(.binding, "\"{s}\" is a view", .{try qualifiedText(b.arena, m.table)}, "MERGE changes tables only", .{}),
            else => |r| return b.lookupError(m.table, r),
        };
        if (info.system) return b.readOnly();
        var need: Env.Need = .{ .select = true };
        for (m.clauses) |c| switch (c.action) {
            .update => need.update = true,
            .delete => need.delete = true,
            .insert => need.insert = true,
            .nothing => {},
        };
        try b.checkAccess(m.table, "table", info.catalog, info.schema, info.name, need);
        const width = info.columns.len;
        var not_matched = false;
        var by_source = false;
        for (m.clauses) |c| switch (c.kind) {
            .matched => {},
            .not_matched => not_matched = true,
            .not_matched_by_source => by_source = true,
        };
        const kind: ast.JoinKind = if (not_matched and by_source) .full else if (not_matched) .right else if (by_source) .left else .inner;

        // With `BY SOURCE` clauses, a marker tells target rows without a
        // source row: `(SELECT *, TRUE AS "" FROM source) AS <its name>`.
        var source_item: ast.FromItem = .{ .table = m.source };
        if (by_source) {
            const span = m.source.span;
            const true_expr = try b.arena.create(ast.Expr);
            true_expr.* = .{ .span = span, .kind = .{ .boolean = true } };
            const items = try b.arena.alloc(ast.SelectItem, 2);
            items[0] = .{ .star = .{ .span = span } };
            items[1] = .{ .expr = .{ .expr = true_expr, .alias = .{ .value = "", .quoted = true, .span = span } } };
            const from = try b.arena.alloc(ast.FromItem, 1);
            from[0] = .{ .table = m.source };
            const inner = try b.arena.create(ast.Query);
            inner.* = .{ .body = .{ .select = .{ .items = items, .from = from, .where = null, .span = span } } };
            const alias: ?ast.Name = m.source.alias orelse switch (m.source.kind) {
                .table => |qn| qn.name,
                else => null,
            };
            source_item = .{ .table = .{ .kind = .{ .subquery = inner }, .alias = alias, .columns = &.{}, .span = span } };
        }
        const tree = try b.arena.create(ast.Join);
        tree.* = .{
            .kind = kind,
            .left = .{ .table = .{ .kind = .{ .table = m.table }, .alias = m.alias, .columns = &.{}, .span = m.table.span } },
            .right = source_item,
            .condition = .{ .on = m.condition },
            .span = m.span,
        };
        b.positions_target = true;
        const derived = try b.fromList(&.{.{ .join = tree }});
        if (b.positions_target) return b.d.fail(.internal, "the target of MERGE was not bound as a table", .{});
        const columns = try b.arena.dupe(ScopeColumn, derived.columns);
        const position: u32 = for (columns) |c| {
            if (c.virtual and c.name.len == 0) break c.index;
        } else return b.d.fail(.internal, "the target of MERGE has no positions", .{});
        if (position != width) return b.d.fail(.internal, "the columns of the target of MERGE are not first", .{});
        const zero: ast.Span = .{ .start = 0, .end = 0 };
        var marker: ?*const bound.Expr = null;
        if (by_source) {
            // The source's last column, hidden from names and `*`.
            const index: u32 = @intCast(derived.types.len - 1);
            for (columns) |*c| {
                if (c.index == index) c.virtual = true;
            }
            marker = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .column = index } });
        }
        const scope: Scope = .{ .columns = columns, .has_from = true };
        const source = derived.source;
        if (source == .join) try joins.finish(b.arena, source.join);

        const pos = try b.newExpr(.{ .type = .bigint, .span = zero, .kind = .{ .column = position } });
        const has_target = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .is_null = .{ .operand = pos, .negated = true } } });
        const no_target = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .is_null = .{ .operand = pos, .negated = false } } });
        var matched = has_target;
        var no_source = no_target;
        if (marker) |mk| {
            const has_source = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .is_null = .{ .operand = mk, .negated = true } } });
            matched = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .logic = .{ .is_and = true, .left = has_target, .right = has_source } } });
            no_source = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .is_null = .{ .operand = mk, .negated = false } } });
        }

        b.agg = .{ .forbidden = "MERGE" };
        b.win = .{ .forbidden = "MERGE" };
        var defaults: ?[]*const bound.Expr = null;
        // Per clause: its guard (kind and condition) and per column its value.
        const guards = try b.arena.alloc(*const bound.Expr, m.clauses.len);
        const clause_values = try b.arena.alloc([]*const bound.Expr, m.clauses.len);
        const action_whens = try b.arena.alloc(bound.When, m.clauses.len);
        for (m.clauses, guards, clause_values, action_whens) |c, *guard, *row, *aw| {
            guard.* = switch (c.kind) {
                .matched => matched,
                .not_matched => no_target,
                .not_matched_by_source => no_source,
            };
            if (c.condition) |e| {
                const condition = try b.booleanOperand(try b.expr(e, scope));
                if (condition.type != .boolean) return b.d.fail(.type, "WHEN condition must be BOOLEAN, not {f}", .{condition.type});
                guard.* = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .logic = .{ .is_and = true, .left = guard.*, .right = condition } } });
            }
            row.* = try b.arena.alloc(*const bound.Expr, width);
            for (row.*, info.columns, 0..) |*v, col, i| v.* = try b.newExpr(.{ .type = col.type, .span = zero, .kind = .{ .column = @intCast(i) } });
            const code: i64 = switch (c.action) {
                .nothing => 0,
                .delete => merge_delete,
                .update => |set| blk: {
                    const assignment = try b.assignmentsOf(info, set);
                    for (row.*, info.columns, assignment, 0..) |*v, col, a, i| {
                        const as = a orelse continue;
                        v.* = if (as.value) |e| try b.assignConversion(try b.expr(e, scope), col.type, col.name) else dflt: {
                            if (defaults == null) defaults = try b.insertDefaults(info);
                            break :dflt defaults.?[i];
                        };
                    }
                    break :blk merge_update;
                },
                .insert => |ins| blk: {
                    if (defaults == null) defaults = try b.insertDefaults(info);
                    const items = ins.values orelse {
                        for (row.*, defaults.?) |*v, dflt| v.* = dflt;
                        break :blk merge_insert;
                    };
                    const position_of = try b.columnPositions(info, ins.columns);
                    const given = if (ins.columns.len == 0) width else ins.columns.len;
                    if (items.len != given) return b.countError(info, ins.columns.len, items.len);
                    for (row.*, info.columns, position_of, defaults.?) |*v, col, p, dflt| {
                        const item = if (p) |k| items[k] else null;
                        v.* = if (item) |e| try b.assignConversion(try b.expr(e, scope), col.type, col.name) else dflt;
                    }
                    break :blk merge_insert;
                },
            };
            aw.* = .{ .condition = guard.*, .result = try b.constant(.bigint, .{ .int = code }, zero) };
        }
        const action = try b.newExpr(.{ .type = .bigint, .span = zero, .kind = .{ .case = .{ .whens = action_whens, .else_result = try b.constant(.bigint, .{ .int = 0 }, zero) } } });
        const filter = try b.newExpr(.{ .type = .boolean, .span = zero, .kind = .{ .compare = .{ .op = .neq, .left = action, .right = try b.constant(.bigint, .{ .int = 0 }, zero) } } });

        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var out: std.ArrayList(bound.Column) = .empty;
        try projections.append(b.arena, pos);
        try out.append(b.arena, .{ .name = "position", .type = .bigint });
        try projections.append(b.arena, action);
        try out.append(b.arena, .{ .name = "action", .type = .bigint });
        for (info.columns, 0..) |col, i| {
            const whens = try b.arena.alloc(bound.When, m.clauses.len);
            for (whens, guards, clause_values) |*w, g, row| w.* = .{ .condition = g, .result = row[i] };
            const current = try b.newExpr(.{ .type = col.type, .span = zero, .kind = .{ .column = @intCast(i) } });
            try projections.append(b.arena, try b.newExpr(.{ .type = col.type, .span = zero, .kind = .{ .case = .{ .whens = whens, .else_result = current } } }));
            try out.append(b.arena, .{ .name = col.name, .type = col.type });
        }
        var merge_source = source;
        try b.markRead(&merge_source, derived.types.len, filter, projections.items);
        return .{ .table = info, .plan = try b.plan(.{
            .source = merge_source,
            .source_types = derived.types,
            .filter = filter,
            .projections = projections.items,
            .columns = out.items,
        }) };
    }

    /// `DELETE` (`set` null) or `UPDATE` (design D2 of delete-and-update):
    /// a query over the target, which pushes its rows' positions, and the
    /// further items, filtered by `WHERE`.
    fn dml(b: *Binder, target: ast.QualifiedName, alias: ?ast.Name, items: []const ast.FromItem, where: ?*const ast.Expr, set: ?[]const ast.Update.Assignment, span: ast.Span) Error!DmlPlan {
        const statement = if (set == null) "DELETE" else "UPDATE";
        const info = switch (try b.lookup(target)) {
            .table => |t| t,
            .view => return b.d.failHint(.binding, "\"{s}\" is a view", .{try qualifiedText(b.arena, target)}, "{s} changes tables only", .{statement}),
            else => |r| return b.lookupError(target, r),
        };
        if (info.system) return b.readOnly();
        // Reading the rows needs SELECT: a filter, further items, or a
        // value that is no constant (design D1 of privileges-and-roles).
        var reads = where != null or items.len > 0;
        if (set) |assignments| for (assignments) |as| {
            if (as.value) |v| if (!constantAst(v)) {
                reads = true;
            };
        };
        try b.checkAccess(target, "table", info.catalog, info.schema, info.name, .{ .select = reads, .update = set != null, .delete = set == null });
        const width = info.columns.len;
        // Per table column: its assignment, if any.
        const assignment = try b.assignmentsOf(info, set orelse &.{});

        const all = try b.arena.alloc(ast.FromItem, items.len + 1);
        all[0] = .{ .table = .{ .kind = .{ .table = target }, .alias = alias, .columns = &.{}, .span = span } };
        @memcpy(all[1..], items);
        b.positions_target = true;
        const derived = try b.fromList(all);
        if (b.positions_target) return b.d.fail(.internal, "the target of {s} was not bound as a table", .{statement});
        const scope: Scope = .{ .columns = derived.columns, .has_from = true };
        const position: u32 = for (derived.columns) |c| {
            if (c.virtual and c.name.len == 0) break c.index;
        } else return b.d.fail(.internal, "the target of {s} has no positions", .{statement});
        // The target is the leftmost item: its columns come first.
        if (position != width) return b.d.fail(.internal, "the columns of the target of {s} are not first", .{statement});

        const source = derived.source;
        var filter: ?*const bound.Expr = null;
        if (where) |w| {
            b.agg = .{ .forbidden = "WHERE" };
            b.win = .{ .forbidden = "WHERE" };
            const condition = try b.booleanOperand(try b.expr(w, scope));
            if (condition.type != .boolean) {
                return b.d.fail(.type, "WHERE condition must be BOOLEAN, not {f}", .{condition.type});
            }
            filter = condition;
        }
        if (source == .join) {
            var list: std.ArrayList(*const bound.Expr) = .empty;
            if (filter) |f| try joins.conjuncts(b.arena, f, &list);
            filter = null;
            for (list.items) |c| {
                if (try joins.pushWhere(b.arena, source.join, c)) |stays| filter = try joins.andOf(b.arena, filter, stays);
            }
            try joins.finish(b.arena, source.join);
        }

        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var columns: std.ArrayList(bound.Column) = .empty;
        try projections.append(b.arena, try b.newExpr(.{ .type = .bigint, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = position } }));
        try columns.append(b.arena, .{ .name = "position", .type = .bigint });
        const assigned = try b.arena.alloc(bool, if (set == null) 0 else width);
        if (set != null) {
            b.agg = .{ .forbidden = "UPDATE" };
            b.win = .{ .forbidden = "UPDATE" };
            var defaults: ?[]*const bound.Expr = null;
            for (info.columns, assignment, assigned, 0..) |c, a, *flag, i| {
                flag.* = a != null;
                const value = if (a) |as| if (as.value) |e|
                    try b.assignConversion(try b.expr(e, scope), c.type, c.name)
                else blk: {
                    if (defaults == null) defaults = try b.insertDefaults(info);
                    break :blk defaults.?[i];
                } else try b.newExpr(.{ .type = c.type, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
                try projections.append(b.arena, value);
                try columns.append(b.arena, .{ .name = c.name, .type = c.type });
            }
        }
        var dml_source = source;
        try b.markRead(&dml_source, derived.types.len, filter, projections.items);
        return .{ .table = info, .assigned = assigned, .plan = try b.plan(.{
            .source = dml_source,
            .source_types = derived.types,
            .filter = filter,
            .projections = projections.items,
            .columns = columns.items,
        }) };
    }

    /// Sets the `read` flags of the Parquet sources of a statement's plan
    /// whose filter and projections are over `source`'s row of `width`
    /// columns, as `select` does: only the columns used are read.
    fn markRead(b: *Binder, source: *bound.Source, width: usize, filter: ?*const bound.Expr, projections: []const *const bound.Expr) Error!void {
        if (source.* != .parquet and source.* != .table and source.* != .join) return;
        const read = try b.arena.alloc(bool, width);
        @memset(read, false);
        if (filter) |f| joins.markColumns(f, read);
        for (projections) |p| joins.markColumns(p, read);
        try joins.markRead(b.arena, source, read);
    }

    fn identity(b: *Binder, column_types: []const SqlType) Error![]const *const bound.Expr {
        const out = try b.arena.alloc(*const bound.Expr, column_types.len);
        for (out, column_types, 0..) |*o, t, i| o.* = try b.newExpr(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
        return out;
    }

    fn countError(b: *Binder, info: TableInfo, listed: usize, supplied: usize) Error {
        if (listed == 0) {
            return b.d.fail(.binding, "table \"{s}\" has {d} column{s} but {d} value{s} supplied", .{ info.name, info.columns.len, if (info.columns.len == 1) "" else "s", supplied, if (supplied == 1) " was" else "s were" });
        }
        return b.d.fail(.binding, "INSERT INTO \"{s}\": the column list names {d} column{s} but {d} value{s} supplied", .{ info.name, listed, if (listed == 1) "" else "s", supplied, if (supplied == 1) " was" else "s were" });
    }

    /// Per column: its default (or a typed NULL), bound from the default's
    /// text (design D5). The texts are parsed after the statement's own
    /// text, so spans point into the plan's text: `b.text` grows by them.
    fn insertDefaults(b: *Binder, info: TableInfo) Error![]*const bound.Expr {
        const out = try b.arena.alloc(*const bound.Expr, info.columns.len);
        for (out, info.columns, info.defaults) |*o, c, dflt| {
            const t = dflt orelse {
                o.* = try b.constant(c.type, .null, .{ .start = 0, .end = 0 });
                continue;
            };
            // `<spaces as long as the text so far> SELECT <default>`: the
            // expression's spans are positions in `text ++ " SELECT " ++ t`.
            const prefix = " SELECT ";
            const combined = try std.mem.concat(b.arena, u8, &.{ b.text, prefix, t });
            const source = try b.arena.dupe(u8, combined);
            @memset(source[0..b.text.len], ' ');
            var failure: parser_mod.Failure = .{};
            const statement = parser_mod.parse(b.arena, source, &failure) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SyntaxError => return b.d.fail(.internal, "the default of column \"{s}\" does not parse: {s}", .{ c.name, failure.message }),
            };
            const parsed = defaultOf(statement) orelse
                return b.d.fail(.internal, "the default of column \"{s}\" is not one expression", .{c.name});
            b.text = combined;
            o.* = try b.defaultExpr(parsed, c);
        }
        return out;
    }

    /// The expression of `SELECT <default>`, as `insertDefaults` parses it.
    fn defaultOf(statement: ast.Statement) ?*const ast.Expr {
        if (statement != .query) return null;
        const body = statement.query.body;
        if (body != .select or body.select.items.len != 1) return null;
        const item = body.select.items[0];
        return if (item == .expr) item.expr.expr else null;
    }

    // Queries -----------------------------------------------------------

    fn query(b: *Binder, q: ast.Query) Error!bound.Query {
        const base = b.ctes.items.len;
        defer b.ctes.shrinkRetainingCapacity(base);
        try b.withClause(q.with, q.recursive);
        var result = switch (q.body) {
            .select => |s| try b.select(s, OrderClause.of(q)),
            .values => |v| try b.valuesQuery(v, OrderClause.of(q)),
            .set_operation => |so| try b.setOperation(so, OrderClause.of(q)),
            .query => |inner| try b.parenthesized(inner, q),
        };
        if (q.limit) |e| result.limit = try b.limitValue(e, "LIMIT");
        if (q.offset) |e| result.offset = try b.limitValue(e, "OFFSET");
        b.decideMaterialize(base);
        return result;
    }

    /// Whether the CTEs in scope from `base` on are materialized: without a
    /// hint, a CTE used more than once runs once (design D3 of
    /// zig-ctes-subqueries).
    fn decideMaterialize(b: *Binder, base: usize) void {
        for (b.ctes.items[base..]) |entry| {
            // A body with parameters is always inlined (decision 10).
            entry.cte.materialize = !decorrelate.correlated(entry.cte.query) and (entry.hint orelse (entry.uses > 1));
        }
    }

    /// A query in parentheses under the clauses of the query around it: a
    /// level over it when those include `ORDER BY`, `LIMIT` or `OFFSET`
    /// (design D3 of set-operations).
    fn parenthesized(b: *Binder, inner_ast: *const ast.Query, outer: ast.Query) Error!bound.Query {
        const inner = try b.arena.create(bound.Query);
        inner.* = try b.query(inner_ast.*);
        if (OrderClause.of(outer).empty() and outer.limit == null and outer.offset == null) return inner.*;
        return b.resultLevel(.{ .query = inner }, inner.columns, false, OrderClause.of(outer), null);
    }

    /// An operand of a set operation, bound as a query of its own; a plain
    /// `SELECT` keeps untyped literals in its select list (design D4).
    fn setOperand(b: *Binder, q: *const ast.Query) Error!*bound.Query {
        const saved = b.keep_untyped;
        defer b.keep_untyped = saved;
        b.keep_untyped = q.body == .select and OrderClause.of(q.*).empty() and q.limit == null and q.offset == null;
        const out = try b.arena.create(bound.Query);
        out.* = try b.query(q.*);
        return out;
    }

    /// `left op [ALL] [BY NAME] right` (design D3, D4, D5 of
    /// set-operations): both operands bound, matched by position (or by
    /// name), each column's type the common type of both sides, converted
    /// in the operands' projections; a level over the operation with the
    /// left operand's names.
    fn setOperation(b: *Binder, so: *const ast.SetOperation, order_by: OrderClause) Error!bound.Query {
        const left = try b.setOperand(so.left);
        const right = try b.setOperand(so.right);
        return b.combineSetOperation(so, left, right, order_by);
    }

    /// The set operation `so` over its operands, bound already: a
    /// candidate for a recursive CTE without a self-reference ends here too
    /// (design D3 of recursive-ctes).
    fn combineSetOperation(b: *Binder, so: *const ast.SetOperation, left: *bound.Query, right: *bound.Query, order_by: OrderClause) Error!bound.Query {
        const keyword = so.op.keyword();
        if (so.by_name) try b.matchByName(left, right, keyword);
        if (left.columns.len != right.columns.len) {
            return b.d.fail(.binding, "each side of {s} must have the same number of columns: {d} and {d}", .{ keyword, left.columns.len, right.columns.len });
        }
        const n = left.columns.len;
        const left_projections = try b.arena.dupe(*const bound.Expr, left.projections);
        const right_projections = try b.arena.dupe(*const bound.Expr, right.projections);
        const left_columns = try b.arena.dupe(bound.Column, left.columns);
        const right_columns = try b.arena.dupe(bound.Column, right.columns);
        for (0..n) |i| {
            var pair = [2]*const bound.Expr{ left_projections[i], right_projections[i] };
            const what = try std.fmt.allocPrint(b.arena, "{s} column \"{s}\"", .{ keyword, left_columns[i].name });
            const t = try b.unify(&pair, what);
            left_projections[i] = try b.coerce(pair[0], t);
            right_projections[i] = try b.coerce(pair[1], t);
            left_columns[i].type = t;
            right_columns[i].type = t;
            // Only UNION ALL leaves rows uncompared.
        }
        left.projections = left_projections;
        right.projections = right_projections;
        left.columns = left_columns;
        right.columns = right_columns;
        const op = try b.arena.create(bound.SetOperation);
        op.* = .{ .op = so.op, .all = so.all, .left = left, .right = right };
        return b.resultLevel(.{ .set_operation = op }, left_columns, !so.all, order_by, keyword);
    }

    /// `UNION BY NAME` (design D5): rewrites both operands to the result
    /// columns, the left operand's then the right operand's other ones
    /// (names compared case-insensitively), a missing column NULL.
    fn matchByName(b: *Binder, left: *bound.Query, right: *bound.Query, keyword: []const u8) Error!void {
        for ([_]*bound.Query{ left, right }) |q| {
            for (q.columns, 0..) |c, i| {
                for (q.columns[0..i]) |earlier| {
                    if (std.ascii.eqlIgnoreCase(earlier.name, c.name)) {
                        return b.d.fail(.binding, "column name \"{s}\" occurs more than once in {s} BY NAME", .{ c.name, keyword });
                    }
                }
            }
        }
        var names: std.ArrayList([]const u8) = .empty;
        for (left.columns) |c| try names.append(b.arena, c.name);
        for (right.columns) |c| {
            if (findName(left.columns, c.name) == null) try names.append(b.arena, c.name);
        }
        try b.selectByName(left, names.items);
        try b.selectByName(right, names.items);
    }

    fn findName(columns: []const bound.Column, name: []const u8) ?usize {
        for (columns, 0..) |c, i| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
        }
        return null;
    }

    /// Makes `q`'s output the columns `names`: its own column of that name,
    /// or NULL. Without `ORDER BY` its projections are rearranged in place;
    /// with one (whose keys index them) it gets a level of its own around.
    fn selectByName(b: *Binder, q: *bound.Query, names: []const []const u8) Error!void {
        if (q.order.len > 0 or q.hidden > 0) {
            const inner = try b.arena.create(bound.Query);
            inner.* = q.*;
            const source_types = try b.arena.alloc(SqlType, inner.columns.len);
            const projections = try b.arena.alloc(*const bound.Expr, inner.columns.len);
            for (inner.columns, source_types, projections, 0..) |c, *t, *e, i| {
                t.* = c.type;
                e.* = try b.newExpr(.{ .type = c.type, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
            }
            q.* = .{ .source = .{ .query = inner }, .source_types = source_types, .filter = null, .projections = projections, .columns = inner.columns };
        }
        const projections = try b.arena.alloc(*const bound.Expr, names.len);
        const columns = try b.arena.alloc(bound.Column, names.len);
        for (names, projections, columns) |name, *e, *c| {
            if (findName(q.columns, name)) |i| {
                e.* = q.projections[i];
                c.* = q.columns[i];
            } else {
                e.* = try b.constant(.null, .null, .{ .start = 0, .end = 0 });
                c.* = .{ .name = name, .type = .null };
            }
        }
        q.projections = projections;
        q.columns = columns;
    }

    /// The level over a set operation or a parenthesized query: identity
    /// projections over its columns, `distinct`, and `ORDER BY` over the
    /// output columns only (positions, names, expressions over them;
    /// design D6 of set-operations). `keyword` names the set operation in
    /// messages.
    fn resultLevel(b: *Binder, source: bound.Source, columns: []const bound.Column, distinct: bool, order_by: OrderClause, keyword: ?[]const u8) Error!bound.Query {
        const n = columns.len;
        const source_types = try b.arena.alloc(SqlType, n);
        const scope_columns = try b.arena.alloc(ScopeColumn, n);
        var projections: std.ArrayList(*const bound.Expr) = .empty;
        for (columns, source_types, scope_columns, 0..) |c, *t, *sc, i| {
            t.* = c.type;
            sc.* = .{ .name = c.name, .qualifier = null, .type = c.type, .index = @intCast(i) };
            try projections.append(b.arena, try b.newExpr(.{ .type = c.type, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } }));
        }
        const what = if (keyword) |k| try std.fmt.allocPrint(b.arena, "a {s}", .{k}) else "a query in parentheses";
        // Every name must be an output column; outer references and
        // columns of an operand's FROM are refused with their own message.
        for (order_by.by) |item| {
            var refs: std.ArrayList(*const ast.Expr) = .empty;
            _ = try collectColumns(b.arena, item.expr, &refs);
            for (refs.items) |r| {
                const c = r.kind.column;
                if (c.qualifier == null and findName(columns, c.name.value) != null) continue;
                if (c.qualifier == null and try b.clockWord(c.name.value, r.span) != null) continue;
                var list: std.ArrayList(u8) = .empty;
                for (columns, 0..) |col, i| {
                    if (i > 0) try list.appendSlice(b.arena, ", ");
                    try list.appendSlice(b.arena, col.name);
                }
                return b.d.failHint(.binding, "ORDER BY of {s} can only use its output columns: {s}", .{ what, list.items }, "use a column position, or wrap the query in a derived table: SELECT ... FROM (...) AS t ORDER BY ...", .{});
            }
        }
        const saved_agg = b.agg;
        const saved_win = b.win;
        defer {
            b.agg = saved_agg;
            b.win = saved_win;
        }
        const clause = try std.fmt.allocPrint(b.arena, "ORDER BY of {s}", .{what});
        b.agg = .{ .forbidden = clause };
        b.win = .{ .forbidden = clause };
        const order = try b.orderBy(order_by, .{ .columns = scope_columns, .has_from = true }, &projections, columns, false, &.{});
        return .{
            .source = source,
            .source_types = source_types,
            .filter = null,
            .projections = projections.items,
            .columns = columns,
            .distinct = distinct,
            .order = order,
            .hidden = @intCast(projections.items.len - n),
        };
    }

    /// Binds the CTEs of a `WITH` in order, each seeing only those before
    /// it, and leaves them in scope (design D3 of zig-ctes-subqueries).
    /// Every CTE is bound, also one that is never used. Under `RECURSIVE`,
    /// a CTE also sees itself (design D3 of recursive-ctes).
    fn withClause(b: *Binder, with: []const ast.Cte, recursive: bool) Error!void {
        const saved_later = b.later_ctes;
        defer b.later_ctes = saved_later;
        for (with, 0..) |c, i| {
            for (with[0..i]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name.value, c.name.value)) {
                    return b.d.fail(.binding, "common table expression \"{s}\" is defined more than once in WITH", .{earlier.name.value});
                }
            }
            b.later_ctes = with[i + 1 ..];
            if (recursive) {
                try b.recursiveCte(c);
                continue;
            }
            const inner = try b.arena.create(bound.Query);
            inner.* = try b.query(c.query.*);
            const columns = try b.cteColumns(c, inner.columns);
            const cte = try b.arena.create(bound.Cte);
            cte.* = .{ .query = inner, .slot = b.cte_slots, .materialize = false, .name = c.name.value };
            b.cte_slots += 1;
            try b.ctes.append(b.arena, .{ .name = c.name.value, .columns = columns, .cte = cte, .hint = c.materialized, .depth = b.frames.items.len });
        }
    }

    /// A CTE's columns: its query's, renamed by its column list.
    fn cteColumns(b: *Binder, c: ast.Cte, query_columns: []const bound.Column) Error![]bound.Column {
        if (c.columns.len > query_columns.len) {
            return b.d.fail(.binding, "common table expression \"{s}\" has {d} column{s} but {d} names were given", .{
                c.name.value,
                query_columns.len,
                if (query_columns.len == 1) "" else "s",
                c.columns.len,
            });
        }
        const columns = try b.arena.dupe(bound.Column, query_columns);
        for (c.columns, columns[0..c.columns.len]) |n, *col| col.name = n.value;
        return columns;
    }

    /// A CTE of a `WITH RECURSIVE` list (design D3 of recursive-ctes). Its
    /// entry is in scope while its body is bound, in a state that says
    /// what a reference does. A body of the form `starting part UNION
    /// [ALL] recursive part` is a candidate: the starting part is bound,
    /// gives the CTE its columns, and the recursive part is bound with
    /// references reading the working table. Without such a reference it
    /// is an ordinary `UNION`.
    fn recursiveCte(b: *Binder, c: ast.Cte) Error!void {
        const cte = try b.arena.create(bound.Cte);
        cte.* = .{ .query = undefined, .slot = b.cte_slots, .materialize = false, .name = c.name.value };
        b.cte_slots += 1;
        const index = b.ctes.items.len;
        const q = c.query;
        const form: ?*const ast.SetOperation = switch (q.body) {
            .set_operation => |so| if (so.op == .@"union" and !so.by_name) so else null,
            else => null,
        };
        const clause: ?[]const u8 = if (q.order_by.len > 0 or q.order_all != null)
            "ORDER BY"
        else if (q.limit != null or q.limit_all)
            (if (q.fetch) "FETCH" else "LIMIT")
        else if (q.offset != null) "OFFSET" else null;
        var entry: CteEntry = .{ .name = c.name.value, .columns = &.{}, .cte = cte, .hint = c.materialized, .depth = b.frames.items.len };
        if (form == null or clause != null) {
            entry.state = if (form == null) .wrong_form else .{ .clause = clause.? };
            try b.ctes.append(b.arena, entry);
            const inner = try b.arena.create(bound.Query);
            inner.* = try b.query(q.*);
            cte.query = inner;
            b.ctes.items[index].columns = try b.cteColumns(c, inner.columns);
            b.ctes.items[index].state = .ready;
            return;
        }
        const so = form.?;
        entry.state = .starting;
        try b.ctes.append(b.arena, entry);
        // The body's own WITH belongs to the starting part; its CTEs are
        // in scope in both parts.
        const base = b.ctes.items.len;
        defer b.ctes.shrinkRetainingCapacity(base);
        try b.withClause(q.with, q.recursive);
        defer b.decideMaterialize(base);

        // The CTE's columns: the starting part's, a decimal widened to 38
        // digits (design D4).
        const left = try b.setOperand(so.left);
        const n = left.columns.len;
        const columns = try b.cteColumns(c, left.columns);
        const anchor = try b.arena.create(bound.Query);
        anchor.* = left.*;
        const anchor_projections = try b.arena.dupe(*const bound.Expr, left.projections);
        for (columns, anchor_projections[0..n]) |*col, *e| {
            var t: SqlType = if (e.*.untyped) .varchar else e.*.type;
            if (t == .decimal) t = .{ .decimal = .{ .precision = 38, .scale = t.decimal.scale } };
            e.* = try b.coerce(e.*, t);
            col.type = t;
        }
        anchor.projections = anchor_projections;
        anchor.columns = columns;
        b.ctes.items[index].columns = columns;
        b.ctes.items[index].state = .working;

        const cte_first = b.cte_slots;
        const kept_first = b.kept_builds;
        try b.open_recursions.append(b.arena, .{ .slot = cte.slot, .name = c.name.value });
        const right = blk: {
            defer _ = b.open_recursions.pop();
            break :blk try b.setOperand(so.right);
        };
        if (b.ctes.items[index].working_refs == 0) {
            // An ordinary UNION, typed as without RECURSIVE.
            const inner = try b.arena.create(bound.Query);
            inner.* = try b.combineSetOperation(so, left, right, .{});
            cte.query = inner;
            b.ctes.items[index].columns = try b.cteColumns(c, inner.columns);
            b.ctes.items[index].state = .ready;
            return;
        }
        if (decorrelate.correlated(anchor) or decorrelate.correlated(right)) {
            return b.d.fail(.binding, "recursive query \"{s}\" cannot use columns of an outer query yet", .{c.name.value});
        }
        if (right.columns.len != n) {
            return b.d.fail(.binding, "each side of UNION must have the same number of columns: {d} and {d}", .{ n, right.columns.len });
        }
        const step = try b.arena.create(bound.Query);
        step.* = right.*;
        const step_projections = try b.arena.dupe(*const bound.Expr, right.projections);
        const step_columns = try b.arena.dupe(bound.Column, right.columns);
        for (columns, step_projections[0..n], step_columns) |col, *e, *sc| {
            e.* = try b.recursiveValue(c.name.value, col, e.*);
            sc.type = col.type;
        }
        step.projections = step_projections;
        step.columns = step_columns;
        const r = try b.arena.create(bound.Recursive);
        r.* = .{
            .name = c.name.value,
            .anchor = anchor,
            .step = step,
            .all = so.all,
            .slot = cte.slot,
            .cte_slots = .{ cte_first, b.cte_slots },
            .kept_builds = .{ kept_first, b.kept_builds },
        };
        const level = try b.arena.create(bound.Query);
        level.* = try b.resultLevel(.{ .recursive = r }, columns, false, .{}, null);
        cte.query = level;
        b.ctes.items[index].state = .ready;
    }

    /// A value of a recursive part converted to its column's type (design
    /// D4 of recursive-ctes), or the `type` error naming both types.
    fn recursiveValue(b: *Binder, name: []const u8, column: bound.Column, e: *const bound.Expr) Error!*const bound.Expr {
        const to = column.type;
        if (e.untyped and to != .null) return b.coerce(try b.adaptTo(e, to), to);
        if (!e.untyped and recursiveConversion(e.type, to)) return b.coerce(e, to);
        const message = "recursive query \"{s}\" column \"{s}\" has type {f} in its starting part but {f} in its recursive part";
        const args = .{ name, column.name, to, e.type };
        if (types.sql_type.commonType(to, e.type)) |common| {
            if (common != .null) return b.d.failHint(.type, message, args, "cast the starting part's column to a type that holds both, e.g. CAST(... AS {f})", .{common});
        }
        return b.d.failHint(.type, message, args, "cast the starting part's column with CAST to the type of the recursive part's", .{});
    }

    /// A CTE as seen from where it is referenced: a body with parameters,
    /// referenced from a subquery or LATERAL input inside the one that
    /// defines it, gets them passed in through every frame on the way.
    fn cteReference(b: *Binder, entry: *const CteEntry) Error!*const bound.Cte {
        if (entry.depth == 0 or !decorrelate.correlated(entry.cte.query)) return entry.cte;
        var k = entry.depth;
        const owner = while (k > 0) {
            k -= 1;
            if (b.frames.items[k].boundary()) break k;
        } else return entry.cte;
        const inner = for (b.frames.items[entry.depth..]) |*f| {
            if (f.boundary()) break true;
        } else false;
        if (!inner) return entry.cte;
        const count = b.frames.items[owner].params.items.len;
        const used = try b.arena.alloc(bool, count);
        @memset(used, false);
        decorrelate.usedParams(entry.cte.query, used);
        const map = try b.arena.alloc(u32, count);
        for (used, map, 0..) |u, *m, j| {
            m.* = 0;
            if (!u) continue;
            const e = b.frames.items[owner].params.items[j];
            const param = try b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .param = @intCast(j) } });
            // Through the frames inside the owner, as `chain` does.
            var idx: u32 = @intCast(j);
            var t = param;
            for (b.frames.items[owner + 1 ..], owner + 1..) |*f, i| {
                if (!f.boundary()) continue;
                idx = try b.addParam(i, t);
                t = try b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .param = idx } });
            }
            m.* = idx;
        }
        const copy = try b.arena.create(bound.Cte);
        copy.* = .{ .query = try decorrelate.remap(b.arena, entry.cte.query, map), .slot = entry.cte.slot, .materialize = false, .name = entry.cte.name };
        return copy;
    }

    /// The innermost CTE in scope named `name` (case-insensitively).
    fn findCte(b: *Binder, name: []const u8) ?*CteEntry {
        var i = b.ctes.items.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(b.ctes.items[i].name, name)) return &b.ctes.items[i];
        }
        return null;
    }

    /// A `LIMIT` or `OFFSET` value: a constant expression without columns,
    /// converted as by `CAST(... AS BIGINT)` (design D2). The executor
    /// evaluates it once and checks its sign.
    fn limitValue(b: *Binder, e: *const ast.Expr, clause: []const u8) Error!*const bound.Expr {
        const v = try b.constantExpr(e, clause, clause);
        switch (v.type) {
            .null, .integer, .bigint, .decimal, .double, .varchar => {},
            else => return b.d.fail(.type, "{s} must be a number, not {f}", .{ clause, v.type }),
        }
        return b.explicitCast(v, .bigint, e.span);
    }

    /// A constant expression without columns, for `LIMIT`, `OFFSET` and
    /// frame offsets: aggregates and window functions are refused with
    /// the clause's name, outer references too; `subject` names it in the
    /// message for a column reference.
    fn constantExpr(b: *Binder, e: *const ast.Expr, clause: []const u8, subject: []const u8) Error!*const bound.Expr {
        if (firstColumn(e)) |c| {
            return b.d.fail(.binding, "{s} must be a constant, but {s} is a column reference", .{ subject, b.spanText(c.span) });
        }
        const empty: Scope = .{ .columns = &.{}, .has_from = false };
        const saved = b.agg;
        const saved_win = b.win;
        const saved_floor = b.limit_floor;
        defer {
            b.agg = saved;
            b.win = saved_win;
            b.limit_floor = saved_floor;
        }
        b.agg = .{ .forbidden = clause };
        b.win = .{ .forbidden = clause };
        // Outer references are refused, also from subqueries in it (decision 3).
        if (saved_floor == null) b.limit_floor = .{ .frames = b.frames.items.len, .clause = clause };
        return b.expr(e, empty);
    }

    const BoundValues = struct {
        rows: []const []const *const bound.Expr,
        types: []const SqlType,
    };

    fn values(b: *Binder, v: ast.Values) Error!BoundValues {
        const empty: Scope = .{ .columns = &.{}, .has_from = false };
        const saved = b.agg;
        const saved_win = b.win;
        defer {
            b.agg = saved;
            b.win = saved_win;
        }
        b.agg = .{ .forbidden = "VALUES" };
        b.win = .{ .forbidden = "VALUES" };
        const width = v.rows[0].len;
        const rows = try b.arena.alloc([]*const bound.Expr, v.rows.len);
        for (v.rows, rows) |row, *out| {
            out.* = try b.arena.alloc(*const bound.Expr, width);
            for (row, out.*) |e, *o| o.* = try b.expr(e, empty);
        }
        const column_types = try b.arena.alloc(SqlType, width);
        const column = try b.arena.alloc(*const bound.Expr, rows.len);
        for (0..width) |c| {
            for (rows, column) |row, *e| e.* = row[c];
            column_types[c] = try b.unify(column, "VALUES column");
            for (rows) |row| row[c] = try b.coerce(row[c], column_types[c]);
        }
        return .{ .rows = @ptrCast(rows), .types = column_types };
    }

    fn valuesQuery(b: *Binder, v: ast.Values, order_by: OrderClause) Error!bound.Query {
        const bv = try b.values(v);
        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var columns: std.ArrayList(bound.Column) = .empty;
        const scope_columns = try b.arena.alloc(ScopeColumn, bv.types.len);
        for (bv.types, scope_columns, 0..) |t, *sc, i| {
            try projections.append(b.arena, try b.newExpr(.{ .type = t, .span = v.span, .kind = .{ .column = @intCast(i) } }));
            const name = try std.fmt.allocPrint(b.arena, "column{d}", .{i + 1});
            try columns.append(b.arena, .{ .name = name, .type = t });
            sc.* = .{ .name = name, .qualifier = null, .type = t, .index = @intCast(i) };
        }
        const visible = columns.items.len;
        const saved = b.agg;
        const saved_win = b.win;
        defer {
            b.agg = saved;
            b.win = saved_win;
        }
        b.agg = .{ .forbidden = "VALUES" };
        b.win = .{ .forbidden = "VALUES" };
        const order = try b.orderBy(order_by, .{ .columns = scope_columns, .has_from = true }, &projections, columns.items, false, &.{});
        return .{
            .source = .{ .values = bv.rows },
            .source_types = bv.types,
            .filter = null,
            .projections = projections.items,
            .columns = columns.items,
            .order = order,
            .hidden = @intCast(projections.items.len - visible),
        };
    }

    /// Resolves the `ORDER BY` keys of a query level (design D2): an
    /// integer literal is a position, a bare name an output column,
    /// anything else an expression over the input columns with the
    /// select list's aliases as a fallback. Keys that are not output
    /// columns are appended to `projections` as hidden columns. `ORDER BY
    /// ALL` sorts by every output column from left to right (design D6 of
    /// grouping-extensions).
    /// `item_keys` (from `groupBy`) marks the select-list items that are
    /// keys of their own under grouping sets: an expression key equal to
    /// one is not matched to it (it may be NULL where the expression is
    /// not, design D2 of grouping-keys-per-item), except under `DISTINCT`.
    fn orderBy(b: *Binder, order: OrderClause, scope: Scope, projections: *std.ArrayList(*const bound.Expr), columns: []const bound.Column, distinct: bool, item_keys: []const ?u32) Error![]const bound.SortKey {
        const visible = columns.len;
        if (order.all) |all| {
            const keys = try b.arena.alloc(bound.SortKey, visible);
            for (keys, 0..) |*key, i| {
                key.* = .{ .column = @intCast(i), .descending = all.descending, .nulls_first = all.nulls_first orelse false };
            }
            return keys;
        }
        const items = order.by;
        if (items.len == 0) return &.{};
        const keys = try b.arena.alloc(bound.SortKey, items.len);
        for (items, keys) |item, *key| {
            key.* = .{ .column = try b.keyColumn("ORDER BY", item.expr, scope, projections, columns, distinct, item_keys), .descending = item.descending, .nulls_first = item.nulls_first orelse false };
        }
        return keys;
    }

    /// The projection an `ORDER BY` or `DISTINCT ON` key (`clause`)
    /// stands for: a bare integer is a select-list position, a bare name an
    /// output column, anything else an expression over the input columns
    /// (aliases as a fallback), matched against the projections or
    /// appended as a hidden one (design D3 of row-selection-conveniences).
    fn keyColumn(b: *Binder, clause: []const u8, e: *const ast.Expr, scope: Scope, projections: *std.ArrayList(*const bound.Expr), columns: []const bound.Column, distinct: bool, item_keys: []const ?u32) Error!u32 {
        const visible = columns.len;
        switch (e.kind) {
            .integer => |digits| {
                const position = std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64);
                if (position < 1 or position > visible) {
                    return b.d.fail(.binding, "{s} position {s} is not in the select list, which has {d} column{s}", .{ clause, digits, visible, if (visible == 1) "" else "s" });
                }
                return @intCast(position - 1);
            },
            .decimal, .float, .string, .boolean, .null => return b.d.failHint(.binding, "non-integer constant {s} in {s}", .{ b.spanText(e.span), clause }, "write a column position, such as {s} 1, or an expression", .{clause}),
            .column => |c| if (c.qualifier == null) {
                if (try b.outputColumn(clause, c.name, projections.items[0..visible], columns)) |i| return i;
            },
            else => {},
        }
        var bound_key = try b.expr(e, scope);
        if (bound_key.untyped) bound_key = try b.coerce(bound_key, .varchar);
        for (projections.items, 0..) |p, i| {
            if (!distinct and i < item_keys.len and item_keys[i] != null) continue;
            if (bound.sameExpr(p, bound_key)) return @intCast(i);
        }
        if (distinct) {
            return b.d.failHint(.binding, "for SELECT DISTINCT, ORDER BY expressions must appear in the select list: {s}", .{b.spanText(e.span)}, "add {s} to the select list", .{b.spanText(e.span)});
        }
        try projections.append(b.arena, bound_key);
        return @intCast(projections.items.len - 1);
    }

    /// The output column a bare name in `ORDER BY` names, as in "Name
    /// matching": the same spelling first, else case-insensitively. Several
    /// matches are fine when they are the same expression.
    fn outputColumn(b: *Binder, clause: []const u8, name: ast.Name, projections: []const *const bound.Expr, columns: []const bound.Column) Error!?u32 {
        var exact: ?u32 = null;
        var any: ?u32 = null;
        var exact_ambiguous = false;
        var any_ambiguous = false;
        for (columns, 0..) |c, ii| {
            const i: u32 = @intCast(ii);
            if (!std.ascii.eqlIgnoreCase(c.name, name.value)) continue;
            if (std.mem.eql(u8, c.name, name.value)) {
                if (exact) |first| {
                    if (!bound.sameExpr(projections[first], projections[i])) exact_ambiguous = true;
                } else exact = i;
            }
            if (any) |first| {
                if (!bound.sameExpr(projections[first], projections[i])) any_ambiguous = true;
            } else any = i;
        }
        if (exact) |i| {
            if (exact_ambiguous) return b.d.fail(.binding, "{s} \"{s}\" is ambiguous: several output columns have that name", .{ clause, name.value });
            return i;
        }
        if (any_ambiguous) return b.d.failHint(.binding, "{s} \"{s}\" is ambiguous: several output columns match it", .{ clause, name.value }, "write the name with its exact spelling in double quotes", .{});
        return any;
    }

    fn select(b: *Binder, s: ast.Select, order_by: OrderClause) Error!bound.Query {
        const saved_agg = b.agg;
        const saved_win = b.win;
        const saved_win_aliases = b.win_aliases;
        const saved_windows = b.windows;
        const saved_srf = b.srf;
        defer {
            b.agg = saved_agg;
            b.win = saved_win;
            b.win_aliases = saved_win_aliases;
            b.windows = saved_windows;
            b.srf = saved_srf;
        }
        b.srf = .forbidden;
        var unnests: u32 = 0;
        // Only this select list keeps untyped literals (design D4 of
        // set-operations), and only without grouping.
        const keep_untyped = b.keep_untyped and s.group_by == .none and s.having == null;
        b.keep_untyped = false;
        b.windows = try b.namedWindows(s.windows);
        var source: bound.Source = .one_row;
        var scope: Scope = .{ .columns = &.{}, .has_from = false };
        var source_types: []const SqlType = &.{};
        if (s.from.len > 0) {
            const derived = try b.fromList(s.from);
            source = derived.source;
            scope = .{ .columns = derived.columns, .has_from = true };
            source_types = derived.types;
        }

        var filter: ?*const bound.Expr = null;
        if (s.where) |w| {
            b.agg = .{ .forbidden = "WHERE" };
            b.win = .{ .forbidden = "WHERE" };
            const condition = try b.booleanOperand(try b.expr(w, scope));
            if (condition.type != .boolean) {
                return b.d.fail(.type, "WHERE condition must be BOOLEAN, not {f}", .{condition.type});
            }
            filter = condition;
        }
        if (source == .join) {
            // Distribute WHERE over the join tree, then split the joins'
            // conditions (design D4 of zig-joins).
            var list: std.ArrayList(*const bound.Expr) = .empty;
            if (filter) |f| try joins.conjuncts(b.arena, f, &list);
            filter = null;
            for (list.items) |c| {
                if (try joins.pushWhere(b.arena, source.join, c)) |stays| filter = try joins.andOf(b.arena, filter, stays);
            }
            try joins.finish(b.arena, source.join);
        }

        var aggregates: std.ArrayList(bound.AggregateCall) = .empty;
        var windows: std.ArrayList(PendingWindow) = .empty;
        b.agg = .{ .collect = &aggregates };
        b.win = .{ .collect = &windows };
        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var columns: std.ArrayList(bound.Column) = .empty;
        var aliases: std.ArrayList(Alias) = .empty;
        b.win_aliases = &aliases;
        b.srf = .{ .collect = &unnests };
        for (s.items) |item| switch (item) {
            .star => |star| {
                if (!scope.has_from) return b.d.fail(.binding, "SELECT * needs a FROM clause", .{});
                var list: std.ArrayList(StarColumn) = .empty;
                for (scope.columns) |c| {
                    if (!c.virtual and !c.merged_away) try list.append(b.arena, .{ .column = c });
                }
                try b.expandStar(list.items, null, star.modifiers, star.span, scope, keep_untyped, &projections, &columns);
            },
            .qualified_star => |qs| {
                const star: ast.ColumnRef = .{ .catalog = qs.catalog, .schema = qs.schema, .qualifier = qs.qualifier, .name = qs.qualifier };
                var list: std.ArrayList(StarColumn) = .empty;
                for (scope.columns) |c| {
                    if (!c.virtual and qualifierMatches(star, c)) try list.append(b.arena, .{ .column = c });
                }
                if (list.items.len == 0) try b.outerStarColumns(star, &list);
                if (list.items.len == 0) return b.d.fail(.binding, "table \"{s}\" is not in FROM", .{try qualifierText(b.arena, star)});
                try b.expandStar(list.items, star, qs.modifiers, qs.span, scope, keep_untyped, &projections, &columns);
            },
            .expr => |e| {
                b.watch_item = if (e.alias == null and e.expr.kind == .column) e.expr.kind.column.name.span.start else null;
                var bound_expr = blk: {
                    defer b.watch_item = null;
                    break :blk try b.expr(e.expr, scope);
                };
                if (bound_expr.untyped and !keep_untyped) bound_expr = try b.coerce(bound_expr, .varchar);
                const name = if (e.alias) |alias|
                    alias.value
                else if (e.expr.kind == .column and bound_expr.kind == .column)
                    nameOf(scope.columns, bound_expr.kind.column)
                else if (e.expr.kind == .column and bound_expr.kind == .param)
                    b.outerName(e.expr.kind.column)
                else
                    try b.expressionName(e.expr.span, columns.items);
                try projections.append(b.arena, bound_expr);
                try columns.append(b.arena, .{ .name = name, .type = bound_expr.type });
                if (e.alias) |alias| try aliases.append(b.arena, .{ .name = alias.value, .expr = bound_expr, .index = @intCast(projections.items.len - 1) });
            },
        };
        b.srf = .forbidden;
        const visible = columns.items.len;
        if (visible == 0) return b.d.fail(.binding, "SELECT list is empty after EXCLUDE", .{});
        var alias_scope = scope;
        alias_scope.aliases = aliases.items;

        const group_keys = try b.groupBy(s.group_by, scope, projections.items[0..visible], aliases.items);

        var having: ?*const bound.Expr = null;
        if (s.having) |h| {
            b.agg = .{ .collect = &aggregates };
            b.win = .{ .forbidden = "HAVING" };
            const condition = try b.booleanOperand(try b.expr(h, alias_scope));
            if (condition.type != .boolean) {
                return b.d.fail(.type, "HAVING condition must be BOOLEAN, not {f}", .{condition.type});
            }
            // Through an alias.
            if (hasWindow(condition)) return b.d.fail(.binding, "window functions are not allowed in HAVING: {s}", .{b.spanText(h.span)});
            having = condition;
        }

        var qualify: ?*const bound.Expr = null;
        if (s.qualify) |q| {
            b.agg = .{ .collect = &aggregates };
            b.win = .{ .collect = &windows };
            const condition = try b.booleanOperand(try b.expr(q, alias_scope));
            if (condition.type != .boolean) {
                return b.d.fail(.type, "QUALIFY condition must be BOOLEAN, not {f}", .{condition.type});
            }
            qualify = condition;
        }

        b.agg = .{ .collect = &aggregates };
        b.win = .{ .collect = &windows };
        const order = try b.orderBy(order_by, alias_scope, &projections, columns.items, s.distinct, group_keys.item_keys);
        if (s.qualify) |q| if (windows.items.len == 0) {
            return b.d.failHint(.binding, "QUALIFY needs a window function in the select list, QUALIFY or ORDER BY: {s}", .{b.spanText(q.span)}, "use WHERE or HAVING to filter without one", .{});
        };
        // Bound like ORDER BY keys, after them, so they share hidden
        // projections (design D3 of row-selection-conveniences).
        const distinct_on = try b.arena.alloc(u32, s.distinct_on.len);
        for (distinct_on, s.distinct_on) |*k, e| {
            k.* = try b.keyColumn("DISTINCT ON", e, alias_scope, &projections, columns.items, false, group_keys.item_keys);
        }

        // Every WINDOW definition is bound, also an unused one, for its
        // errors (design D3 of window-frames); its parts are dropped.
        var definition_parts: std.ArrayList(*const bound.Expr) = .empty;
        b.win = .nested;
        for (b.windows) |nw| {
            for (nw.over.partition) |e| try definition_parts.append(b.arena, try b.windowKey(e, scope));
            const def_keys = try b.arena.alloc(WindowOrderKey, nw.over.order.len);
            for (nw.over.order, def_keys) |item, *k| {
                k.* = .{ .expr = try b.windowKey(item.expr, scope), .descending = item.descending, .nulls_first = false };
                try definition_parts.append(b.arena, k.expr);
            }
            _ = try b.windowFrame(nw.over, def_keys);
        }

        var aggregation: ?*const bound.Aggregation = null;
        // `GROUP BY ALL` without keys is no `GROUP BY` (design D6 of
        // grouping-extensions).
        const group_by = switch (s.group_by) {
            .none => false,
            .all => group_keys.keys.len > 0,
            .elements => true,
        };
        try b.checkGrouping(aggregates.items, group_keys.keys, s.group_by != .none);
        if (group_by or s.having != null or aggregates.items.len > 0) {
            // Rewrite onto the grouped row (design D2 step 5).
            const g = try b.arena.create(bound.Aggregation);
            g.* = .{ .keys = group_keys.keys, .aggregates = aggregates.items, .sets = group_keys.sets };
            // A select-list item that is a key is that key's column; any
            // other expression may equal several keys (design D2 of
            // grouping-keys-per-item).
            for (projections.items, 0..) |*p, i| {
                const item_key = if (i < group_keys.item_keys.len) group_keys.item_keys[i] else null;
                p.* = if (item_key) |k|
                    try b.newExpr(.{ .type = g.keys[k].type, .span = p.*.span, .kind = .{ .column = k } })
                else
                    try b.grouped(p.*, g, scope);
            }
            if (having) |h| having = try b.grouped(h, g, scope);
            if (qualify) |q| qualify = try b.grouped(q, g, scope);
            // The window calls' parts too (design D4 of zig-window-functions).
            for (windows.items) |*w| {
                for (w.args) |*e| e.* = try b.grouped(e.*, g, scope);
                for (w.partition) |*e| e.* = try b.grouped(e.*, g, scope);
                for (w.order) |*k| k.expr = try b.grouped(k.expr, g, scope);
            }
            for (definition_parts.items) |e| _ = try b.grouped(e, g, scope);
            aggregation = g;
        }
        var window: ?*const bound.Window = null;
        if (windows.items.len > 0) {
            const level_types = if (aggregation) |g| try bound.groupedTypes(b.arena, g) else source_types;
            var extra = [_]*const bound.Expr{undefined};
            const extras: []*const bound.Expr = if (qualify) |q| blk: {
                extra[0] = q;
                break :blk extra[0..1];
            } else extra[0..0];
            window = try b.assembleWindow(windows.items, projections.items, extras, level_types);
            if (qualify != null) qualify = extra[0];
        }
        var unnest: ?*const bound.Unnest = null;
        if (unnests > 0) {
            // Through an alias, a list could reach other clauses.
            if (having) |h| if (hasUnnest(h)) return b.unnestHere("HAVING");
            if (qualify) |q| if (hasUnnest(q)) return b.unnestHere("QUALIFY");
            if (aggregation) |g| for (g.keys) |k| if (hasUnnest(k)) return b.unnestHere("GROUP BY");
            if (window) |w| for (w.inputs) |e| if (hasUnnest(e)) return b.unnestHere("a window function");
            unnest = try b.assembleUnnest(projections.items, unnests);
        }
        if (source == .parquet or source == .table or source == .join) {
            // Only the columns the query uses are read.
            const read = try b.arena.alloc(bool, source_types.len);
            @memset(read, false);
            if (filter) |f| joins.markColumns(f, read);
            if (aggregation) |g| {
                for (g.keys) |k| joins.markColumns(k, read);
                for (g.aggregates) |agg| {
                    for (agg.args) |arg| joins.markColumns(arg, read);
                    if (agg.filter) |f| joins.markColumns(f, read);
                }
            } else if (window) |w| {
                for (w.inputs) |e| joins.markColumns(e, read);
            } else if (unnest) |u| {
                for (u.inputs) |e| joins.markColumns(e, read);
            } else {
                for (projections.items) |p| joins.markColumns(p, read);
            }
            try joins.markRead(b.arena, &source, read);
        }
        return .{
            .source = source,
            .source_types = source_types,
            .filter = filter,
            .aggregation = aggregation,
            .having = having,
            .qualify = qualify,
            .window = window,
            .unnest = unnest,
            .projections = projections.items,
            .columns = columns.items,
            .distinct = s.distinct,
            .distinct_on = distinct_on,
            .order = order,
            .hidden = @intCast(projections.items.len - visible),
        };
    }

    /// The keys and grouping sets of `GROUP BY` (design D2 of
    /// grouping-extensions). Every key is bound once by the rules of
    /// `groupKey` and deduplicated; the elements expand into sets of key
    /// indexes, combined by cross product. Only keys and lists leave
    /// `sets` empty: one set of all keys. `GROUP BY ALL` takes its keys
    /// from the select list (design D6).
    fn groupBy(b: *Binder, group_by: ast.GroupBy, scope: Scope, projections: []const *const bound.Expr, aliases: []const Alias) Error!Grouping {
        const saved = b.agg;
        const saved_win = b.win;
        defer {
            b.agg = saved;
            b.win = saved_win;
        }
        b.agg = .{ .forbidden = "GROUP BY" };
        b.win = .{ .forbidden = "GROUP BY" };
        switch (group_by) {
            .none => return .{},
            .all => {
                var keys: std.ArrayList(*const bound.Expr) = .empty;
                for (projections) |p| {
                    if (!hasColumnRef(p) or hasAggregate(p) or hasWindow(p) or hasUnnest(p)) continue;
                    for (keys.items) |k| {
                        if (bound.sameExpr(k, p)) break;
                    } else {
                        try keys.append(b.arena, p);
                    }
                }
                return .{ .keys = keys.items };
            },
            .elements => |elements| {
                var count: u64 = 1;
                for (elements) |el| count = @min(count * setCount(el), max_grouping_sets + 1);
                if (count > max_grouping_sets) {
                    return b.d.fail(.binding, "GROUP BY has more than {d} grouping sets", .{max_grouping_sets});
                }
                var ctx: GroupContext = .{ .scope = scope, .projections = projections, .aliases = aliases };
                var plain = true;
                var acc: []const []const u32 = &.{&.{}};
                for (elements) |el| {
                    if (el != .expr and el != .list) plain = false;
                    const sets = try b.elementSets(&ctx, el);
                    const next = try b.arena.alloc([]const u32, acc.len * sets.len);
                    var n: usize = 0;
                    for (acc) |x| {
                        for (sets) |y| {
                            next[n] = try b.unionSet(x, y);
                            n += 1;
                        }
                    }
                    acc = next;
                }
                const keys = try b.arena.alloc(*const bound.Expr, ctx.keys.items.len);
                for (keys, ctx.keys.items) |*o, k| o.* = k.expr;
                // One set of all keys is a plain GROUP BY, where keys per
                // select-list item change nothing: equal keys are one
                // (design D3 of grouping-keys-per-item).
                if (plain or (acc.len == 1 and acc[0].len == keys.len)) {
                    var merged: std.ArrayList(*const bound.Expr) = .empty;
                    for (keys) |k| {
                        for (merged.items) |m| {
                            if (bound.sameExpr(m, k)) break;
                        } else try merged.append(b.arena, k);
                    }
                    return .{ .keys = merged.items };
                }
                const item_keys = try b.arena.alloc(?u32, projections.len);
                @memset(item_keys, null);
                for (ctx.keys.items, 0..) |k, i| {
                    if (k.item) |item| item_keys[item] = @intCast(i);
                }
                return .{ .keys = keys, .sets = acc, .item_keys = item_keys };
            },
        }
    }

    const GroupContext = struct {
        scope: Scope,
        projections: []const *const bound.Expr,
        aliases: []const Alias,
        keys: std.ArrayList(GroupKey) = .empty,
    };

    /// The number of grouping sets an element expands to, at most one
    /// more than the limit.
    fn setCount(el: ast.GroupingElement) u64 {
        const cap = max_grouping_sets + 1;
        return switch (el) {
            .expr, .list => 1,
            .rollup => |items| @min(items.len + 1, cap),
            .cube => |items| if (items.len >= 13) cap else @as(u64, 1) << @intCast(items.len),
            .sets => |items| blk: {
                var n: u64 = 0;
                for (items) |item| n = @min(n + setCount(item), cap);
                break :blk n;
            },
        };
    }

    /// The grouping sets of one element, in PostgreSQL's order: `ROLLUP`
    /// from all items down to none, `CUBE` with its first item in the
    /// first half of the sets (recursively), `GROUPING SETS` its items'
    /// sets in turn.
    fn elementSets(b: *Binder, ctx: *GroupContext, el: ast.GroupingElement) Error![]const []const u32 {
        switch (el) {
            .expr, .list => {
                const out = try b.arena.alloc([]const u32, 1);
                out[0] = try b.itemKeys(ctx, el);
                return out;
            },
            .rollup, .cube => |items| {
                const item_keys = try b.arena.alloc([]const u32, items.len);
                for (items, item_keys) |item, *o| o.* = try b.itemKeys(ctx, item);
                const n = items.len;
                if (el == .rollup) {
                    const out = try b.arena.alloc([]const u32, n + 1);
                    for (out, 0..) |*o, i| {
                        var set: []const u32 = &.{};
                        for (item_keys[0 .. n - i]) |k| set = try b.unionSet(set, k);
                        o.* = set;
                    }
                    return out;
                }
                const total = @as(usize, 1) << @intCast(n);
                const out = try b.arena.alloc([]const u32, total);
                for (out, 0..) |*o, j| {
                    const m = total - 1 - j;
                    var set: []const u32 = &.{};
                    for (item_keys, 0..) |k, i| {
                        if (m & (@as(usize, 1) << @intCast(n - 1 - i)) != 0) set = try b.unionSet(set, k);
                    }
                    o.* = set;
                }
                return out;
            },
            .sets => |items| {
                var out: std.ArrayList([]const u32) = .empty;
                for (items) |item| try out.appendSlice(b.arena, try b.elementSets(ctx, item));
                return out.items;
            },
        }
    }

    /// The key indexes of a key or a list, sorted, each once. Keys of the
    /// same select-list item are one, as are equal keys of no item (design
    /// D1 of grouping-keys-per-item).
    fn itemKeys(b: *Binder, ctx: *GroupContext, el: ast.GroupingElement) Error![]const u32 {
        const exprs: []const *const ast.Expr = switch (el) {
            .expr => |e| &.{e},
            .list => |l| l,
            // The parser gives ROLLUP and CUBE only keys and lists.
            else => return b.d.fail(.internal, "unexpected grouping element", .{}),
        };
        var set: []const u32 = &.{};
        for (exprs) |e| {
            const k = try b.groupKey(e, ctx.scope, ctx.projections, ctx.aliases);
            const index: u32 = for (ctx.keys.items, 0..) |existing, i| {
                const same = if (existing.item != null or k.item != null)
                    existing.item == k.item
                else
                    bound.sameExpr(existing.expr, k.expr);
                if (same) break @intCast(i);
            } else blk: {
                try ctx.keys.append(b.arena, k);
                break :blk @intCast(ctx.keys.items.len - 1);
            };
            set = try b.unionSet(set, &.{index});
        }
        return set;
    }

    /// The sorted union of two sorted sets of key indexes.
    fn unionSet(b: *Binder, x: []const u32, y: []const u32) Error![]const u32 {
        const out = try b.arena.alloc(u32, x.len + y.len);
        var i: usize = 0;
        var j: usize = 0;
        var n: usize = 0;
        while (i < x.len or j < y.len) {
            const v = if (j >= y.len or (i < x.len and x[i] <= y[j])) x[i] else y[j];
            if (i < x.len and x[i] == v) i += 1;
            if (j < y.len and y[j] == v) j += 1;
            out[n] = v;
            n += 1;
        }
        return out[0..n];
    }

    /// One `GROUP BY` key (design D2 step 2 of zig-aggregation): a position
    /// names a select-list expression, a bare name an input column or else
    /// an alias, anything else is an expression over the input columns.
    /// The key belongs to the item a position or alias names, else to the
    /// first select-list item equal to it, if any (design D1 of
    /// grouping-keys-per-item).
    fn groupKey(b: *Binder, e: *const ast.Expr, scope: Scope, projections: []const *const bound.Expr, aliases: []const Alias) Error!GroupKey {
        switch (e.kind) {
            .integer => |digits| {
                const position = std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64);
                if (position < 1 or position > projections.len) {
                    return b.d.fail(.binding, "GROUP BY position {s} is not in the select list, which has {d} column{s}", .{ digits, projections.len, if (projections.len == 1) "" else "s" });
                }
                const p = projections[@intCast(position - 1)];
                if (hasWindow(p)) {
                    return b.d.fail(.binding, "window functions are not allowed in GROUP BY: position {s} refers to {s}", .{ digits, b.spanText(p.span) });
                }
                if (hasAggregate(p)) {
                    return b.d.fail(.binding, "GROUP BY position {s} refers to {s}, which contains an aggregate function", .{ digits, b.spanText(p.span) });
                }
                return .{ .expr = p, .item = @intCast(position - 1) };
            },
            .column => |c| if (c.qualifier == null and !hasColumn(scope, c.name.value)) {
                if (try b.findAlias(c.name, aliases)) |alias| {
                    const a = alias.expr;
                    if (hasWindow(a)) {
                        return b.d.fail(.binding, "window functions are not allowed in GROUP BY: {s} refers to {s}", .{ c.name.value, b.spanText(a.span) });
                    }
                    if (hasAggregate(a)) {
                        return b.d.fail(.binding, "GROUP BY {s} refers to {s}, which contains an aggregate function", .{ c.name.value, b.spanText(a.span) });
                    }
                    return .{ .expr = a, .item = alias.index };
                }
            },
            else => {},
        }
        b.group_aliases = aliases;
        defer b.group_aliases = &.{};
        var k = try b.expr(e, scope);
        if (k.untyped) k = try b.coerce(k, .varchar);
        for (projections, 0..) |p, i| {
            if (bound.sameExpr(p, k)) return .{ .expr = k, .item = @intCast(i) };
        }
        return .{ .expr = k, .item = null };
    }

    /// Checks the `grouping()` calls of a level (design D3 of
    /// grouping-extensions): the level has `GROUP BY`, and every argument
    /// is one of its keys.
    fn checkGrouping(b: *Binder, aggregates: []const bound.AggregateCall, keys: []const *const bound.Expr, has_group_by: bool) Error!void {
        for (aggregates) |agg| {
            if (agg.function != .grouping) continue;
            if (!has_group_by) return b.d.fail(.binding, "grouping() needs GROUP BY: {s}", .{b.spanText(agg.span)});
            for (agg.args) |arg| {
                for (keys) |k| {
                    if (bound.sameExpr(k, arg)) break;
                } else return b.d.fail(.binding, "arguments of grouping() must be GROUP BY keys: {s}", .{b.spanText(arg.span)});
            }
        }
    }

    /// `e` (over the input columns, with aggregate placeholders) over the
    /// grouped row: parts equal to a key become key columns (equal to
    /// several keys, `coalesce` of their columns in key order: the value
    /// while any of them is in the row's set, design D2 of
    /// grouping-keys-per-item), aggregates their result columns; any other
    /// input column is an error.
    fn grouped(b: *Binder, e: *const bound.Expr, g: *const bound.Aggregation, scope: Scope) Error!*const bound.Expr {
        var equal: std.ArrayList(*const bound.Expr) = .empty;
        for (g.keys, 0..) |key, i| {
            if (bound.sameExpr(e, key)) try equal.append(b.arena, try b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .column = @intCast(i) } }));
        }
        switch (equal.items.len) {
            0 => {},
            1 => return equal.items[0],
            else => return b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .call = .{ .function = .coalesce, .args = equal.items } } }),
        }
        var out = e.*;
        switch (e.kind) {
            // A parameter is constant within the level; a window call's
            // parts are rewritten where the level is assembled.
            .constant, .param, .window => return e,
            .aggregate => |j| return b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .column = @intCast(g.keys.len + j) } }),
            .column => |i| {
                const name = nameOf(scope.columns, i);
                return b.d.failHint(.binding, "column \"{s}\" must appear in GROUP BY or be used in an aggregate function", .{name}, "add {s} to GROUP BY, or use it inside an aggregate function such as max({s})", .{ name, name });
            },
            .neg => |o| out.kind = .{ .neg = try b.grouped(o, g, scope) },
            .not => |o| out.kind = .{ .not = try b.grouped(o, g, scope) },
            .cast => |o| out.kind = .{ .cast = try b.grouped(o, g, scope) },
            .arith => |x| out.kind = .{ .arith = .{ .op = x.op, .left = try b.grouped(x.left, g, scope), .right = try b.grouped(x.right, g, scope) } },
            .temporal => |x| out.kind = .{ .temporal = .{ .op = x.op, .left = try b.grouped(x.left, g, scope), .right = try b.grouped(x.right, g, scope) } },
            .compare => |x| out.kind = .{ .compare = .{ .op = x.op, .left = try b.grouped(x.left, g, scope), .right = try b.grouped(x.right, g, scope) } },
            .logic => |x| out.kind = .{ .logic = .{ .is_and = x.is_and, .left = try b.grouped(x.left, g, scope), .right = try b.grouped(x.right, g, scope) } },
            .concat => |x| out.kind = .{ .concat = .{ .left = try b.grouped(x.left, g, scope), .right = try b.grouped(x.right, g, scope) } },
            .is_null => |x| out.kind = .{ .is_null = .{ .operand = try b.grouped(x.operand, g, scope), .negated = x.negated } },
            .case => |x| {
                const whens = try b.arena.alloc(bound.When, x.whens.len);
                for (whens, x.whens) |*w, old| w.* = .{ .condition = try b.grouped(old.condition, g, scope), .result = try b.grouped(old.result, g, scope) };
                out.kind = .{ .case = .{ .whens = whens, .else_result = if (x.else_result) |r| try b.grouped(r, g, scope) else null } };
            },
            .call => |x| out.kind = .{ .call = .{ .function = x.function, .args = try b.groupedAll(x.args, g, scope), .option = x.option } },
            .external_call => |x| out.kind = .{ .external_call = .{ .function = x.function, .args = try b.groupedAll(x.args, g, scope) } },
            .in_list => |x| out.kind = .{ .in_list = .{ .operand = try b.grouped(x.operand, g, scope), .items = try b.groupedAll(x.items, g, scope), .negated = x.negated } },
            .subquery => |x| {
                const params = try b.arena.alloc(*const bound.Expr, x.params.len);
                for (params, x.params) |*o, param| o.* = try b.groupedParam(param, g, scope);
                out.kind = .{ .subquery = .{
                    .index = x.index,
                    .operand = if (x.operand) |o| try b.grouped(o, g, scope) else null,
                    .params = params,
                } };
            },
        }
        return b.newExpr(out);
    }

    /// A subquery's parameter over the grouped row: a key, an aggregate's
    /// result or a parameter of the level; any other column is an error
    /// (decision 7).
    fn groupedParam(b: *Binder, e: *const bound.Expr, g: *const bound.Aggregation, scope: Scope) Error!*const bound.Expr {
        if (e.kind == .column) {
            for (g.keys) |key| {
                if (bound.sameExpr(e, key)) return b.grouped(e, g, scope);
            }
            const name = nameOf(scope.columns, e.kind.column);
            return b.d.failHint(.binding, "subquery uses ungrouped column \"{s}\" from the query around it", .{name}, "add {s} to GROUP BY, or use it inside an aggregate function such as max({s})", .{ name, name });
        }
        return b.grouped(e, g, scope);
    }

    fn groupedAll(b: *Binder, exprs: []const *const bound.Expr, g: *const bound.Aggregation, scope: Scope) Error![]const *const bound.Expr {
        const out = try b.arena.alloc(*const bound.Expr, exprs.len);
        for (exprs, out) |e, *o| o.* = try b.grouped(e, g, scope);
        return out;
    }

    fn addColumnRef(b: *Binder, projections: *std.ArrayList(*const bound.Expr), columns: *std.ArrayList(bound.Column), c: ScopeColumn, span: ast.Span) Error!void {
        try b.checkSupported(c);
        try projections.append(b.arena, try b.newExpr(.{ .type = c.type, .span = span, .kind = .{ .column = c.index } }));
        try columns.append(b.arena, .{ .name = c.name, .type = c.type });
    }

    /// The expression's text as written, whitespace runs collapsed to one
    /// space; `_1`, `_2`, ... when it repeats an earlier output name.
    fn expressionName(b: *Binder, span: ast.Span, earlier: []const bound.Column) Error![]const u8 {
        var name: std.ArrayList(u8) = .empty;
        var in_space = false;
        for (b.spanText(span)) |c| {
            if (std.ascii.isWhitespace(c)) {
                in_space = true;
                continue;
            }
            if (in_space and name.items.len > 0) try name.append(b.arena, ' ');
            in_space = false;
            try name.append(b.arena, c);
        }
        var candidate: []const u8 = name.items;
        var suffix: usize = 0;
        while (taken(earlier, candidate)) {
            suffix += 1;
            candidate = try std.fmt.allocPrint(b.arena, "{s}_{d}", .{ name.items, suffix });
        }
        return candidate;
    }

    fn taken(columns: []const bound.Column, name: []const u8) bool {
        for (columns) |c| {
            if (std.mem.eql(u8, c.name, name)) return true;
        }
        return false;
    }

    const Derived = struct {
        source: bound.Source,
        /// In the order of `*` (design D3 of zig-joins).
        columns: []const ScopeColumn,
        /// The types of the source's row.
        types: []const SqlType,
        /// A decorrelated LATERAL derived table (design D7): its domain
        /// slot and parameters, over the row of what it is joined to. Its
        /// first `params.len` columns are the domain columns, which the
        /// scope does not list.
        lateral: ?struct { domain: u32, params: []const *const bound.Expr } = null,
    };

    fn tableRef(b: *Binder, ref: ast.TableRef, from: FromContext) Error!Derived {
        // A derived table sees the items before it only with LATERAL. With
        // no items before it, LATERAL changes nothing: its references are
        // to queries further out, which a derived frame passes through.
        const before = from.scope.columns.len > 0 or from.scope.fallback.len > 0;
        const frame: Frame = .{
            .kind = if (ref.lateral and before) .lateral else .derived,
            .scope = from.scope,
            .agg = .{ .forbidden = "FROM" },
            .join_condition = from.join_condition,
            .forbidden = if (ref.lateral) from.forbidden else null,
        };
        var lateral: @FieldType(Derived, "lateral") = null;
        var hidden: usize = 0;
        var source: bound.Source = undefined;
        var names: std.ArrayList([]const u8) = .empty;
        var column_types: std.ArrayList(SqlType) = .empty;
        var unsupported: std.ArrayList(struct { index: usize, type: []const u8 }) = .empty;
        var default_alias: ?[]const u8 = null;
        // The columns of the watched table (design D6 of alter-table).
        var watched: usize = 0;
        // The schema of a table or view (design D3 of schemas-and-views).
        var schema_name: ?[]const u8 = null;
        var catalog_name: ?[]const u8 = null;
        var virtual: ?usize = null;
        table_ref: switch (ref.kind) {
            .values => |v| {
                const depth = b.frames.items.len;
                try b.frames.append(b.arena, frame);
                defer b.frames.shrinkRetainingCapacity(depth);
                const bv = try b.values(v);
                source = .{ .values = bv.rows };
                for (bv.types, 0..) |t, i| {
                    try names.append(b.arena, try std.fmt.allocPrint(b.arena, "column{d}", .{i + 1}));
                    try column_types.append(b.arena, t);
                }
            },
            .subquery => |q| {
                const sub = try b.framed(frame, q);
                var inner = sub.query;
                if (sub.params.len > 0) {
                    const d = try b.decorrelated(inner, sub.params);
                    inner = d.query;
                    lateral = .{ .domain = d.domain, .params = sub.params };
                    hidden = sub.params.len;
                    for (d.types) |t| try column_types.append(b.arena, t);
                }
                source = .{ .query = inner };
                for (inner.columns[hidden..]) |c| {
                    try names.append(b.arena, c.name);
                    try column_types.append(b.arena, c.type);
                }
            },
            .table => |qn| {
                const n = qn.name;
                if (b.excluded) |ex| if (qn.schema == null and std.ascii.eqlIgnoreCase(n.value, "excluded")) {
                    b.excluded = null;
                    source = .{ .query = ex };
                    for (ex.columns) |c| {
                        try names.append(b.arena, c.name);
                        try column_types.append(b.arena, c.type);
                    }
                    default_alias = n.value;
                    break :table_ref;
                };
                // Only an unqualified name can be a CTE (design D3 of
                // schemas-and-views).
                const cte = if (qn.schema == null) b.findCte(n.value) else null;
                const entry = cte orelse {
                    // A table or view, if no CTE has the name (design D4 of
                    // in-memory-tables, D3 of schemas-and-views).
                    {
                        // A view of this name being bound (the name read as
                        // a schema and as a catalog, before any lookup).
                        const default = b.default_catalog orelse main_catalog;
                        const catalog_ref = if (qn.catalog) |c| c.value else default;
                        const schema_ref = if (qn.schema) |sc| sc.value else "public";
                        for (b.expanding.items) |k| {
                            const as_catalog = qn.catalog == null and qn.schema != null and k.matches(schema_ref, "public", n.value);
                            if (k.matches(catalog_ref, schema_ref, n.value) or as_catalog) return b.d.fail(.binding, "view \"{s}\" refers to itself", .{try viewDisplay(b.arena, k.schema, k.name)});
                        }
                    }
                    const found = try b.lookup(qn);
                    switch (found) {
                        .table => |info| {
                            // A DML target is checked by its statement.
                            if (!b.positions_target and !info.system) try b.checkAccess(qn, "table", info.catalog, info.schema, info.name, .{ .select = true });
                            const not_null = try b.arena.alloc(bool, info.columns.len);
                            for (not_null, info.columns) |*o, c| o.* = c.not_null;
                            const key_marks = try b.arena.alloc(bound.KeyMark, info.columns.len);
                            @memset(key_marks, .none);
                            for (info.keys) |k| for (k.columns) |c| {
                                if (k.primary) key_marks[c] = .primary else if (key_marks[c] == .none) key_marks[c] = .unique;
                            };
                            const column_names = try b.arena.alloc([]const u8, info.columns.len);
                            for (column_names, info.columns) |*o, c| o.* = c.name;
                            // Shown by EXPLAIN (design D2 of explain).
                            const display = if (std.ascii.eqlIgnoreCase(info.catalog, main_catalog))
                                try std.fmt.allocPrint(b.arena, "{s}.{s}", .{ info.schema, info.name })
                            else
                                try std.fmt.allocPrint(b.arena, "{s}.{s}.{s}", .{ info.catalog, info.schema, info.name });
                            source = .{ .table = .{ .version = info.version, .positions = b.positions_target, .not_null = not_null, .defaults = info.defaults, .keys = key_marks, .name = display, .names = column_names } };
                            for (info.columns) |c| {
                                try names.append(b.arena, c.name);
                                try column_types.append(b.arena, c.type);
                            }
                            if (b.positions_target) {
                                // Nameless, so only the binder refers to it.
                                b.positions_target = false;
                                virtual = names.items.len;
                                try names.append(b.arena, "");
                                try column_types.append(b.arena, .bigint);
                            }
                            default_alias = n.value;
                            schema_name = info.schema;
                            catalog_name = info.catalog;
                            if (b.env.watch) |w| if (w.within(n.span) and w.table.matches(info.catalog, info.schema, info.name)) {
                                watched = info.columns.len;
                                if (w.new_name) |new| {
                                    const as_old = if (ref.alias == null) try std.fmt.allocPrint(b.arena, " AS {s}", .{b.spanText(n.span)}) else "";
                                    try w.add(b.arena, n.span, try std.mem.concat(b.arena, u8, &.{ try nameText(b.arena, new), as_old }));
                                }
                            };
                            break :table_ref;
                        },
                        .view => |info| {
                            try b.checkAccess(qn, "view", info.catalog, info.schema, info.name, .{ .select = true });
                            const inner = try b.viewQuery(info);
                            source = .{ .query = inner };
                            for (inner.columns) |c| {
                                try names.append(b.arena, c.name);
                                try column_types.append(b.arena, c.type);
                            }
                            default_alias = n.value;
                            schema_name = info.schema;
                            catalog_name = info.catalog;
                            break :table_ref;
                        },
                        .missing => if (qn.schema == null) for (b.later_ctes) |later| {
                            if (std.ascii.eqlIgnoreCase(later.name.value, n.value)) {
                                return b.d.failHint(.binding, "table \"{s}\" does not exist", .{n.value}, "\"{s}\" is a common table expression defined later in WITH; one can use only those before it", .{later.name.value});
                            }
                        },
                        else => {},
                    }
                    return b.lookupError(qn, found);
                };
                switch (entry.state) {
                    .ready => {
                        entry.uses += 1;
                        source = .{ .cte = try b.cteReference(entry) };
                    },
                    .working => {
                        entry.working_refs += 1;
                        source = .{ .working = entry.cte.slot };
                    },
                    .wrong_form => return b.d.failHint(.binding, "recursive query \"{s}\" must have the form: starting part UNION [ALL] recursive part", .{entry.name}, "only the recursive part, after the last UNION [ALL], may refer to \"{s}\"", .{entry.name}),
                    .clause => |clause| return b.d.failHint(.binding, "{s} is not allowed on recursive query \"{s}\"", .{ clause, entry.name }, "put the recursive part in parentheses to apply {s} to each run: ... UNION ALL (SELECT ... {s} ...)", .{ clause, clause }),
                    .starting => return b.d.failHint(.binding, "recursive query \"{s}\" refers to itself in its starting part", .{entry.name}, "the recursive part is what follows the last UNION [ALL]; for several recursive branches write: starting part UNION ALL (branch UNION ALL branch)", .{}),
                }
                for (entry.columns) |c| {
                    try names.append(b.arena, c.name);
                    try column_types.append(b.arena, c.type);
                }
                default_alias = n.value;
            },
            .function => |f| {
                if (tableFunction(f.name.value)) |kind| {
                    // Implicitly LATERAL when items come before it.
                    var fr = frame;
                    if (before) {
                        fr.kind = .lateral;
                        fr.forbidden = from.forbidden;
                    }
                    const sub = try b.generateLevel(kind, f, fr);
                    var inner = sub.query;
                    if (sub.params.len > 0) {
                        const d = try b.decorrelated(inner, sub.params);
                        inner = d.query;
                        lateral = .{ .domain = d.domain, .params = sub.params };
                        hidden = sub.params.len;
                        for (d.types) |t| try column_types.append(b.arena, t);
                    }
                    source = .{ .query = inner };
                    for (inner.columns[hidden..]) |c| {
                        try names.append(b.arena, c.name);
                        try column_types.append(b.arena, c.type);
                    }
                    // A single column takes the alias as its name (PostgreSQL,
                    // DuckDB).
                    if (ref.alias) |a| if (ref.columns.len == 0 and names.items.len - @intFromBool(f.ordinality) == 1) {
                        names.items[0] = a.value;
                    };
                    default_alias = kind.name();
                    break :table_ref;
                }
                if (f.ordinality) return b.d.fail(.binding, "WITH ORDINALITY is only allowed with unnest, generate_series and range", .{});
                if (b.env.memory) |m| if (std.ascii.eqlIgnoreCase(f.name.value, "scratchdb_memory")) {
                    if (f.args.len != 0) return b.d.fail(.binding, "scratchdb_memory takes no arguments, not {d}", .{f.args.len});
                    const u = m.read(m.ctx);
                    const limit: i64 = @intCast(@min(u.limit, std.math.maxInt(i64)));
                    const used: i64 = @intCast(@min(u.used, std.math.maxInt(i64)));
                    const usage = [_]struct { []const u8, i64 }{
                        .{ "memory_limit", limit },
                        .{ "used", used },
                        .{ "used_by_tables", bigint(u.used_by_tables) },
                        .{ "used_by_cache", bigint(u.used_by_cache) },
                        .{ "available", @max(0, limit - used) },
                    };
                    const row = try b.arena.alloc(*const bound.Expr, usage.len);
                    for (usage, row) |v, *cell| {
                        cell.* = try b.constant(.bigint, .{ .int = v[1] }, f.name.span);
                        try names.append(b.arena, v[0]);
                        try column_types.append(b.arena, .bigint);
                    }
                    const rows = try b.arena.alloc([]const *const bound.Expr, 1);
                    rows[0] = row;
                    source = .{ .values = rows };
                    default_alias = "scratchdb_memory";
                    break :table_ref;
                };
                if (b.env.memory) |m| if (m.cache_stats) |read_stats| if (std.ascii.eqlIgnoreCase(f.name.value, "scratchdb_cache_stats")) {
                    if (f.args.len != 0) return b.d.fail(.binding, "scratchdb_cache_stats takes no arguments, not {d}", .{f.args.len});
                    const st = read_stats(m.ctx);
                    const stats = [_]struct { []const u8, u64 }{
                        .{ "entries", st.entries },
                        .{ "bytes", st.bytes },
                        .{ "hits", st.hits },
                        .{ "misses", st.misses },
                        .{ "evictions", st.evictions },
                    };
                    const row = try b.arena.alloc(*const bound.Expr, stats.len);
                    for (stats, row) |v, *cell| {
                        cell.* = try b.constant(.bigint, .{ .int = bigint(v[1]) }, f.name.span);
                        try names.append(b.arena, v[0]);
                        try column_types.append(b.arena, .bigint);
                    }
                    const rows = try b.arena.alloc([]const *const bound.Expr, 1);
                    rows[0] = row;
                    source = .{ .values = rows };
                    default_alias = "scratchdb_cache_stats";
                    break :table_ref;
                };
                if (b.env.memory) |m| if (m.cache) |read_rows| if (std.ascii.eqlIgnoreCase(f.name.value, "scratchdb_cache")) {
                    if (f.args.len != 0) return b.d.fail(.binding, "scratchdb_cache takes no arguments, not {d}", .{f.args.len});
                    const entries = try read_rows(m.ctx, b.arena);
                    const columns = [_]struct { []const u8, types.SqlType }{
                        .{ "catalog_name", .varchar }, .{ "schema_name", .varchar }, .{ "table_name", .varchar },
                        .{ "column_name", .varchar },  .{ "file", .varchar },        .{ "row_group", .bigint },
                        .{ "bytes", .bigint },         .{ "hits", .bigint },         .{ "segment", .varchar },
                    };
                    for (columns) |c| {
                        try names.append(b.arena, c[0]);
                        try column_types.append(b.arena, c[1]);
                    }
                    const rows = try b.arena.alloc([]const *const bound.Expr, entries.len);
                    for (entries, rows) |e, *row| {
                        const cells = try b.arena.alloc(*const bound.Expr, columns.len);
                        const texts = [_]?[]const u8{ e.catalog, e.schema, e.table, e.column, e.file };
                        for (texts, cells[0..5]) |t, *cell| {
                            cell.* = if (t) |v| try b.constant(.varchar, .{ .varchar = v }, f.name.span) else try b.constant(.varchar, .null, f.name.span);
                        }
                        cells[5] = try b.constant(.bigint, .{ .int = bigint(e.row_group) }, f.name.span);
                        cells[6] = try b.constant(.bigint, .{ .int = bigint(e.bytes) }, f.name.span);
                        cells[7] = try b.constant(.bigint, .{ .int = bigint(e.hits) }, f.name.span);
                        cells[8] = try b.constant(.varchar, .{ .varchar = if (e.protected) "protected" else "probationary" }, f.name.span);
                        row.* = cells;
                    }
                    // No rows: the source is still typed by its columns.
                    source = .{ .values = rows };
                    default_alias = "scratchdb_cache";
                    break :table_ref;
                };
                if (!std.ascii.eqlIgnoreCase(f.name.value, "read_parquet")) {
                    return b.d.fail(.binding, "table function \"{s}\" does not exist", .{f.name.value});
                }
                if (f.args.len != 1) {
                    return b.d.fail(.binding, "read_parquet takes one argument, a file path, a glob pattern or a list of them, not {d}", .{f.args.len});
                }
                // One path, or a list literal of paths (design D9 of
                // list-values).
                const arg = f.args[0];
                const items: []const *const ast.Expr = switch (arg.kind) {
                    .call => |c| if (std.ascii.eqlIgnoreCase(c.name.value, "list_value") or std.ascii.eqlIgnoreCase(c.name.value, "make_array")) c.args else &.{arg},
                    else => &.{arg},
                };
                if (items.len == 0) return b.d.fail(.binding, "read_parquet needs at least one path: {s}", .{b.spanText(arg.span)});
                const patterns = try b.arena.alloc([]const u8, items.len);
                for (items, patterns) |item, *pattern| pattern.* = switch (item.kind) {
                    .string => |v| v,
                    else => return b.d.fail(.binding, "read_parquet needs a string literal path, not {s}", .{b.spanText(item.span)}),
                };
                default_alias = defaultAlias(ref);
                source = .{ .parquet = try b.parquetFiles(patterns) };
            },
            .path => |p| {
                if (!std.ascii.endsWithIgnoreCase(p, ".parquet")) {
                    return b.d.failHint(.binding, "cannot read \"{s}\": only .parquet files can be queried by path", .{p}, "read_parquet('{s}') reads a Parquet file of any name", .{p});
                }
                default_alias = defaultAlias(ref);
                source = .{ .parquet = try b.parquetFiles(&.{p}) };
            },
        }
        if (source == .parquet) {
            const column_names = try b.arena.alloc([]const u8, b.table_columns.items.len);
            for (column_names, b.table_columns.items) |*o, c| o.* = c.name;
            source.parquet.names = column_names;
            for (b.table_columns.items, 0..) |c, i| {
                try names.append(b.arena, c.name);
                try column_types.append(b.arena, c.type);
                if (c.unsupported) |u| try unsupported.append(b.arena, .{ .index = i, .type = u });
            }
            if (source.parquet.filename) |i| {
                try names.append(b.arena, "filename");
                try column_types.append(b.arena, .varchar);
                virtual = i;
            }
        }
        const alias: ?[]const u8 = if (ref.alias) |a| a.value else default_alias;
        // The virtual column is not renamed by a column list.
        const nameable = names.items.len - @intFromBool(virtual != null);
        if (ref.columns.len > nameable) {
            return b.d.fail(.binding, "table \"{s}\" has {d} column{s} but {d} names were given", .{
                alias orelse "",
                nameable,
                if (nameable == 1) "" else "s",
                ref.columns.len,
            });
        }
        for (ref.columns, 0..) |c, i| names.items[i] = c.value;
        const columns = try b.arena.alloc(ScopeColumn, names.items.len);
        const schema: ?[]const u8 = if (ref.alias == null) schema_name else null;
        const catalog: ?[]const u8 = if (ref.alias == null) catalog_name else null;
        for (columns, names.items, column_types.items[hidden..], 0..) |*c, n, t, i| c.* = .{ .name = n, .qualifier = alias, .schema = schema, .catalog = catalog, .type = t, .index = @intCast(hidden + i) };
        // A column renamed by `FROM t AS x(...)` is no longer the table's
        // name for it (design D6 of alter-table).
        for (columns[0..@min(watched, columns.len)], 0..) |*c, i| {
            if (i >= ref.columns.len) c.watched = @intCast(i);
        }
        for (unsupported.items) |u| columns[u.index].unsupported = u.type;
        if (virtual) |i| columns[i].virtual = true;
        return .{ .source = source, .columns = columns, .types = column_types.items, .lateral = lateral };
    }

    /// The alias a table reference has without `AS`: a Parquet path's file
    /// name without extension (or the pattern), `read_parquet`.
    fn defaultAlias(ref: ast.TableRef) ?[]const u8 {
        return switch (ref.kind) {
            .function => |f| if (std.ascii.eqlIgnoreCase(f.name.value, "read_parquet")) "read_parquet" else null,
            .path => |p| if (fs.glob.isPattern(p)) p else std.fs.path.stem(p),
            .table => |n| n.name.value,
            else => null,
        };
    }

    // Views (design D4, D5 of schemas-and-views) ------------------------

    /// A view's query, bound from its text at this use: parsed after the
    /// text bound so far (so its spans point into the plan's text, which
    /// grows by it), bound on its own, its column list applied. Errors of
    /// binding it name the view.
    fn viewQuery(b: *Binder, info: ViewInfo) Error!*const bound.Query {
        const display = try viewDisplay(b.arena, info.schema, info.name);
        // `<spaces as long as the text so far><view text>`: the query's
        // spans are positions in `text ++ view text`.
        const combined = try std.mem.concat(b.arena, u8, &.{ b.text, info.text });
        const source = try b.arena.dupe(u8, combined);
        @memset(source[0..b.text.len], ' ');
        var failure: parser_mod.Failure = .{};
        const q = try b.arena.create(ast.Query);
        q.* = parser_mod.parseQuery(b.arena, source, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return b.d.fail(.internal, "the query of view \"{s}\" does not parse: {s}", .{ display, failure.message }),
        };
        if (b.env.watch) |w| if (w.start == null and w.view.matches(info.catalog, info.schema, info.name)) {
            w.start = b.text.len;
            w.end = combined.len;
        };
        b.text = combined;
        try b.expanding.append(b.arena, .{ .catalog = info.catalog, .schema = info.schema, .name = info.name });
        defer _ = b.expanding.pop();
        // The view's names resolve in its own catalog (design D4 of
        // attach).
        const saved_catalog = b.default_catalog;
        defer b.default_catalog = saved_catalog;
        b.default_catalog = if (std.ascii.eqlIgnoreCase(info.catalog, main_catalog)) null else info.catalog;
        // With its owner's privileges (design D10 of privileges-and-roles).
        const saved_acting = b.acting;
        defer b.acting = saved_acting;
        b.acting = .{ .owner = info.owner };
        const inner = b.isolatedQuery(q) catch |err| {
            if (err == error.Sql and (b.d.category == .binding or b.d.category == .type or b.d.category == .permission)) try b.d.prefix("view \"{s}\": ", .{display});
            return err;
        };
        return b.renameColumns(inner, info.columns, display);
    }

    /// Binds `q` as a query of its own that sees nothing of the statement
    /// around it: no CTEs, no outer columns, no aliases or clause state
    /// (design D4 of schemas-and-views).
    fn isolatedQuery(b: *Binder, q: *const ast.Query) Error!*const bound.Query {
        const saved = .{ b.agg, b.win, b.win_aliases, b.windows, b.group_aliases, b.from_aliases, b.outer, b.join_condition, b.lateral, b.ctes, b.later_ctes, b.frames, b.limit_floor, b.keep_untyped, b.no_subqueries };
        defer {
            b.agg = saved[0];
            b.win = saved[1];
            b.win_aliases = saved[2];
            b.windows = saved[3];
            b.group_aliases = saved[4];
            b.from_aliases = saved[5];
            b.outer = saved[6];
            b.join_condition = saved[7];
            b.lateral = saved[8];
            b.ctes = saved[9];
            b.later_ctes = saved[10];
            b.frames = saved[11];
            b.limit_floor = saved[12];
            b.keep_untyped = saved[13];
            b.no_subqueries = saved[14];
        }
        b.agg = .{ .forbidden = "this clause" };
        b.win = .{ .forbidden = "this clause" };
        b.win_aliases = null;
        b.windows = &.{};
        b.group_aliases = &.{};
        b.from_aliases = &.{};
        b.outer = null;
        b.join_condition = null;
        b.lateral = null;
        b.ctes = .empty;
        b.later_ctes = &.{};
        b.frames = .empty;
        b.limit_floor = null;
        b.keep_untyped = false;
        b.no_subqueries = null;
        const inner = try b.arena.create(bound.Query);
        inner.* = try b.query(q.*);
        return inner;
    }

    /// `q` with its leading columns renamed by a view's column list.
    fn renameColumns(b: *Binder, q: *const bound.Query, names: []const []const u8, display: []const u8) Error!*const bound.Query {
        if (names.len == 0) return q;
        const n = q.columns.len;
        if (names.len > n) {
            return b.d.fail(.binding, "view \"{s}\" has {d} column{s} but {d} names were given", .{ display, n, if (n == 1) "" else "s", names.len });
        }
        const columns = try b.arena.dupe(bound.Column, q.columns);
        for (columns[0..names.len], names) |*c, name| c.name = name;
        const copy = try b.arena.create(bound.Query);
        copy.* = q.*;
        copy.columns = columns;
        return copy;
    }

    /// `CREATE VIEW` (design D5): the query bound on its own, with the
    /// view's own name on `expanding`, its column list applied and its
    /// column names checked.
    fn createView(b: *Binder, cv: ast.CreateView, catalog: []const u8, schema: []const u8) Error!ViewDef {
        const name = cv.name.name.value;
        const display = try viewDisplay(b.arena, schema, name);
        try b.expanding.append(b.arena, .{ .catalog = catalog, .schema = schema, .name = name });
        const names = try b.arena.alloc([]const u8, cv.columns.len);
        for (names, cv.columns) |*o, c| o.* = c.value;
        const q = try b.renameColumns(try b.isolatedQuery(cv.query), names, display);
        for (q.columns, 0..) |c, i| {
            for (q.columns[0..i]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name, c.name)) {
                    return b.d.failHint(.binding, "column \"{s}\" is named more than once in view \"{s}\"", .{ c.name, display }, "give the columns distinct names with AS, or name them in a column list: CREATE VIEW {s} (a, b, ...) AS ...", .{display});
                }
            }
        }
        return .{ .columns = names };
    }

    /// The files a path or glob pattern names, their footers and the table
    /// they form (design D2, D5, D6 of zig-parquet-file-sets); the table's
    /// columns are left in `table_columns`.
    fn parquetFiles(b: *Binder, patterns: []const []const u8) Error!bound.Parquet {
        var all: std.ArrayList([]const u8) = .empty;
        for (patterns) |path| {
            if (fs.glob.isPattern(path)) {
                // The pattern's directory before anything is listed, then
                // every file it matched (design D14 of file-access).
                if (b.env.access != null) try b.checkFile((try fs.glob.parse(b.arena, path)).dir, path, .read);
                const matched = try fs.glob.expand(b.arena, b.env.io, path, b.d);
                for (matched) |f| try b.checkFile(f, f, .read);
                try all.appendSlice(b.arena, matched);
            } else {
                try b.checkFile(path, path, .read);
                try all.append(b.arena, path);
            }
        }
        const paths = all.items;
        const files = try b.arena.alloc(bound.ParquetFile, paths.len);
        const keys = try b.partitionKeys(paths);
        var schema: Schema = .{ .b = b, .hidden = keys.names };
        for (paths, files, 0..) |p, *f, i| {
            const file = try b.readFooter(p);
            f.* = .{ .path = p, .file = file, .columns = &.{} };
            try schema.add(files, i);
        }
        // Partition columns follow the file columns.
        const file_width = schema.columns.items.len;
        const key_types = try b.arena.alloc(SqlType, keys.names.len);
        const column_values = try b.arena.alloc(?[]const u8, paths.len);
        for (keys.names, key_types, 0..) |name, *t, k| {
            for (column_values, keys.values) |*v, file_values| v.* = file_values[k];
            t.* = partition.inferType(column_values);
            try schema.columns.append(b.arena, .{ .name = name, .type = t.*, .unsupported = null, .first_file = keys.first_file[k], .type_file = keys.first_file[k] });
        }
        const width = schema.columns.items.len;
        var filename: ?u32 = @intCast(width);
        for (schema.columns.items) |c| {
            if (std.ascii.eqlIgnoreCase(c.name, "filename")) filename = null;
        }
        // Each file's map from source columns (partition columns and
        // `filename` included, never in a file) to its columns or
        // constants.
        for (files, schema.maps.items, keys.values) |*f, map, file_values| {
            const columns = try b.arena.alloc(bound.Fill, width + @intFromBool(filename != null));
            @memset(columns, .{ .constant = .null });
            for (map, 0..) |t, c| if (t) |ti| {
                columns[ti] = .{ .file = @intCast(c) };
            };
            for (file_values, key_types, columns[file_width..width]) |v, t, *fill| {
                fill.* = .{ .constant = try b.partitionValue(f.path, v, t) };
            }
            if (filename) |i| columns[i] = .{ .constant = .{ .varchar = try types.text.sanitizeUtf8(b.arena, f.path) } };
            f.columns = columns;
        }
        b.table_columns = schema.columns;
        return .{ .files = files, .read = &.{}, .filename = filename };
    }

    const PartitionKeys = struct {
        /// Spelled as first seen.
        names: []const []const u8,
        /// Per key: the file it first occurs in.
        first_file: []const usize,
        /// Per file, per key: its value; null when the file's path lacks the
        /// key or holds the NULL marker.
        values: []const []const ?[]const u8,
    };

    /// The partition keys of a set of paths (design D3 of
    /// zig-hive-partitions): files in read order, keys in directory order,
    /// matched case-insensitively.
    fn partitionKeys(b: *Binder, paths: []const []const u8) Error!PartitionKeys {
        const per_file = try b.arena.alloc([]const partition.Pair, paths.len);
        var names: std.ArrayList([]const u8) = .empty;
        var first_file: std.ArrayList(usize) = .empty;
        for (paths, per_file, 0..) |p, *pairs, fi| {
            pairs.* = try partition.parse(b.arena, p);
            for (pairs.*) |pair| {
                if (keyIndex(names.items, pair.key) == null) {
                    try names.append(b.arena, pair.key);
                    try first_file.append(b.arena, fi);
                }
            }
        }
        const file_values = try b.arena.alloc([]const ?[]const u8, paths.len);
        for (file_values, per_file) |*v, pairs| {
            const row = try b.arena.alloc(?[]const u8, names.items.len);
            @memset(row, null);
            for (pairs) |pair| {
                // Every key of the file was added above.
                if (keyIndex(names.items, pair.key)) |k| row[k] = pair.value;
            }
            v.* = row;
        }
        return .{ .names = names.items, .first_file = first_file.items, .values = file_values };
    }

    fn keyIndex(names: []const []const u8, key: []const u8) ?usize {
        for (names, 0..) |n, i| {
            if (std.ascii.eqlIgnoreCase(n, key)) return i;
        }
        return null;
    }

    /// A partition value as a value of its column's type.
    fn partitionValue(b: *Binder, path: []const u8, text: ?[]const u8, t: SqlType) Error!Value {
        const v = text orelse return .null;
        return partition.parseValue(v, t) orelse
            b.d.fail(.internal, "partition value \"{s}\" of \"{s}\" is not a {f}", .{ v, path, t });
    }

    /// Opens a file and decodes its footer (design D3 of
    /// zig-parquet-file-sets): one read of the file's last bytes, a second
    /// one if the footer is longer.
    fn readFooter(b: *Binder, path: []const u8) Error!*const parquet.File {
        var f = try fs.File.open(b.env.io, path, b.d);
        defer f.close();
        var tail = try b.arena.alloc(u8, @intCast(@min(f.size, parquet.file.tail_size)));
        try f.readAtOrFail(tail, f.size - tail.len, b.d);
        const need = try parquet.File.footerSize(path, tail, f.size, b.d);
        if (need > tail.len) {
            tail = try b.arena.alloc(u8, @intCast(need));
            try f.readAtOrFail(tail, f.size - tail.len, b.d);
        }
        const file = try b.arena.create(parquet.File);
        file.* = try parquet.File.open(b.arena, path, tail, f.size, b.env.lists, b.d);
        return file;
    }

    fn checkSupported(b: *Binder, c: ScopeColumn) Error!void {
        if (c.unsupported) |t| {
            return b.d.fail(.binding, "column \"{s}\" has Parquet type {s}, which is not supported yet", .{ c.name, t });
        }
    }

    // Names -------------------------------------------------------------

    /// A column reference: a column of `scope`, else an outer reference
    /// (a parameter), else an error.
    fn columnRef(b: *Binder, ref: ast.ColumnRef, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const qualifier = ref.qualifier;
        const name = ref.name;
        if (try b.findColumn(ref, scope.columns)) |c| {
            try b.checkSupported(c);
            return b.newExpr(.{ .type = c.type, .span = span, .kind = .{ .column = c.index } });
        }
        if (scope.fallback.len > 0) {
            if (try b.findColumn(ref, scope.fallback)) |c| return b.commaReference(c, name);
        }
        if (try b.outerReference(ref, span)) |e| return e;
        if (ref.schema != null) {
            // A schema-qualified reference matches only a table referenced
            // without an alias (design D3 of schemas-and-views).
            return b.d.failHint(.binding, "column \"{s}.{s}\" does not exist", .{ try qualifierText(b.arena, ref), name.value }, "a column qualified by a schema needs its table in FROM without an alias; with an alias, qualify the column by the alias", .{});
        }
        if (qualifier) |q| if (!qualifierKnown(q.value, scope.columns)) {
            for (b.from_aliases) |alias| {
                if (std.ascii.eqlIgnoreCase(alias, q.value)) {
                    return b.d.failHint(.binding, "table \"{s}\" cannot be referenced in this JOIN condition", .{q.value}, "a JOIN condition can use only the tables of its own two sides", .{});
                }
            }
            return b.d.fail(.binding, "table \"{s}\" is not in FROM", .{q.value});
        };
        if (qualifier == null) if (try b.clockWord(name.value, span)) |e| return e;
        return b.d.fail(.binding, "column \"{s}\" does not exist", .{name.value});
    }

    /// `current_date`, `current_timestamp`, `localtimestamp` as a name that
    /// is no column (query-execution spec, "Clock functions"): the
    /// statement's start, folded (design D5 of time-zones);
    /// `current_user` and `session_user` the session's user (design D7 of
    /// users-and-sign-in).
    fn clockWord(b: *Binder, name: []const u8, span: ast.Span) Error!?*const bound.Expr {
        const now = b.env.now;
        if (std.ascii.eqlIgnoreCase(name, "current_timestamp")) return try b.constant(.timestamptz, .{ .int = now }, span);
        const local = b.env.time_zone.toLocal(now);
        if (std.ascii.eqlIgnoreCase(name, "localtimestamp")) return try b.constant(.timestamp, .{ .int = local }, span);
        if (std.ascii.eqlIgnoreCase(name, "current_date")) return try b.constant(.date, .{ .int = types.datetime.timestampDate(local) }, span);
        if (std.ascii.eqlIgnoreCase(name, "current_user") or std.ascii.eqlIgnoreCase(name, "session_user")) {
            return try b.constant(.varchar, if (b.env.user) |u| .{ .varchar = u } else .null, span);
        }
        return null;
    }

    /// A name not found in its own query's scope, looked up in the queries
    /// around it from the inside out (design D3 of
    /// zig-correlated-subqueries): a parameter of the innermost subquery
    /// or LATERAL input, passed in through every level; null if no query
    /// has it.
    fn outerReference(b: *Binder, ref: ast.ColumnRef, span: ast.Span) Error!?*const bound.Expr {
        const name = ref.name;
        var k = b.frames.items.len;
        while (k > 0) {
            k -= 1;
            const f = &b.frames.items[k];
            const in_columns = try b.findColumn(ref, f.scope.columns);
            const in_fallback = if (in_columns == null) try b.findColumn(ref, f.scope.fallback) else null;
            const c = in_columns orelse in_fallback orelse continue;
            const table = c.qualifier orelse name.value;
            if (f.kind == .derived) {
                return b.d.failHint(.binding, "table \"{s}\" cannot be referenced from a derived table without LATERAL", .{table}, "write LATERAL before the subquery: ... LATERAL (SELECT ...)", .{});
            }
            if (f.forbidden) |keyword| {
                return b.d.failHint(.binding, "a LATERAL derived table on the right of a {s} cannot reference table \"{s}\"", .{ keyword, table }, "write the join as a JOIN or LEFT JOIN", .{});
            }
            if (in_fallback != null) {
                const jc = f.join_condition orelse return b.d.fail(.internal, "reference to \"{s}\" before a comma outside a FROM", .{table});
                if (jc.lateral_ok) {
                    b.lateral = table;
                    return b.d.fail(.internal, "reference to \"{s}\" before a comma", .{table});
                }
                return b.commaError(table, jc.keyword);
            }
            if (b.limit_floor) |floor| if (k < floor.frames) {
                return b.d.failHint(.binding, "{s} cannot reference columns of the query around the subquery: {s}", .{ floor.clause, b.spanText(span) }, "{s} must be a constant", .{floor.clause});
            };
            try b.checkSupported(c);
            // A parameter is a key of the subquery's domain.
            return try b.chain(k, try b.newExpr(.{ .type = c.type, .span = span, .kind = .{ .column = c.index } }));
        }
        return null;
    }

    /// The name of the column an outer reference stands for (an output
    /// column's name, as for a column of the level's own `FROM`).
    fn outerName(b: *Binder, ref: ast.ColumnRef) []const u8 {
        var k = b.frames.items.len;
        while (k > 0) {
            k -= 1;
            const scope = b.frames.items[k].scope;
            for ([_][]const ScopeColumn{ scope.columns, scope.fallback }) |columns| {
                if (b.findColumn(ref, columns) catch null) |c| return c.name;
            }
        }
        return ref.name.value;
    }

    /// `t.*` for a table of a query around this one: each of its columns
    /// as an outer reference. False if no frame has the table.
    /// The columns of `qualifier.*` when the qualifier is a table of a
    /// query around this one (an outer star); none otherwise.
    fn outerStarColumns(b: *Binder, star: ast.ColumnRef, out: *std.ArrayList(StarColumn)) Error!void {
        var k = b.frames.items.len;
        while (k > 0) {
            k -= 1;
            const scope = b.frames.items[k].scope;
            // Items before a comma are a fallback: a reference there
            // rebinds the item or fails, as for a single column.
            const list = if (starKnown(star, scope.columns))
                scope.columns
            else if (starKnown(star, scope.fallback))
                scope.fallback
            else
                continue;
            for (list) |c| {
                if (c.virtual or !qualifierMatches(star, c)) continue;
                try out.append(b.arena, .{ .column = c, .outer = true });
            }
            return;
        }
    }

    /// Whether a column belongs to the table a reference's qualifiers
    /// name: its alias, and for a table without an alias its schema
    /// (design D3 of schemas-and-views). False without a qualifier.
    fn qualifierMatches(ref: ast.ColumnRef, c: ScopeColumn) bool {
        const q = ref.qualifier orelse return false;
        const cq = c.qualifier orelse return false;
        if (!std.ascii.eqlIgnoreCase(cq, q.value)) return false;
        if (ref.schema) |sc| {
            const cs = c.schema orelse return false;
            if (!std.ascii.eqlIgnoreCase(cs, sc.value)) return false;
        }
        if (ref.catalog) |cat| if (!std.ascii.eqlIgnoreCase(cat.value, c.catalog orelse return false)) return false;
        return true;
    }

    /// Whether some column of `columns` belongs to the star's table.
    fn starKnown(star: ast.ColumnRef, columns: []const ScopeColumn) bool {
        for (columns) |c| {
            if (qualifierMatches(star, c)) return true;
        }
        return false;
    }

    /// Emits the projections of a star (design D2 of
    /// row-selection-conveniences): its columns in order, without those
    /// `EXCLUDE` names, and with the bound expression of `REPLACE` in place
    /// of those it names. An unqualified name matches every column of the
    /// star with that name (the exact spelling first, else
    /// case-insensitively), a qualified one only that table's.
    fn expandStar(b: *Binder, list: []const StarColumn, star: ?ast.ColumnRef, m: ast.StarModifiers, span: ast.Span, scope: Scope, keep_untyped: bool, projections: *std.ArrayList(*const bound.Expr), columns: *std.ArrayList(bound.Column)) Error!void {
        // Per star column: excluded, or the index of its replacement.
        const excluded = try b.arena.alloc(bool, list.len);
        @memset(excluded, false);
        const replaced = try b.arena.alloc(?u32, list.len);
        @memset(replaced, null);
        const star_text = if (star) |st| try std.fmt.allocPrint(b.arena, "{s}.*", .{try qualifierText(b.arena, st)}) else "*";
        for (m.exclude) |n| {
            for (try b.starMatches(list, n, "EXCLUDE", star_text)) |i| {
                if (excluded[i]) return b.d.fail(.binding, "column \"{s}\" is named twice in EXCLUDE", .{list[i].column.name});
                excluded[i] = true;
            }
        }
        for (m.replace, 0..) |r, ri| {
            for (try b.starMatches(list, r.name, "REPLACE", star_text)) |i| {
                if (excluded[i]) return b.d.fail(.binding, "column \"{s}\" is in both EXCLUDE and REPLACE", .{list[i].column.name});
                if (replaced[i] != null) return b.d.fail(.binding, "column \"{s}\" is named twice in REPLACE", .{list[i].column.name});
                replaced[i] = @intCast(ri);
            }
        }
        for (list, excluded, replaced) |sc, ex, rep| {
            if (ex) continue;
            const c = sc.column;
            if (rep) |ri| {
                var e = try b.expr(m.replace[ri].expr, scope);
                if (e.untyped and !keep_untyped) e = try b.coerce(e, .varchar);
                try projections.append(b.arena, e);
                try columns.append(b.arena, .{ .name = c.name, .type = e.type });
            } else if (sc.outer) {
                var ref = star orelse return b.d.fail(.internal, "outer star without a qualifier", .{});
                ref.name = .{ .value = c.name, .quoted = true, .span = span };
                const e = try b.outerReference(ref, span) orelse
                    return b.d.fail(.binding, "table \"{s}\" is not in FROM", .{try qualifierText(b.arena, ref)});
                try projections.append(b.arena, e);
                try columns.append(b.arena, .{ .name = c.name, .type = c.type });
            } else try b.addColumnRef(projections, columns, c, span);
        }
    }

    /// The positions in a star's columns that an `EXCLUDE` or `REPLACE`
    /// name (`clause`) matches; at least one, else a `binding` error.
    fn starMatches(b: *Binder, list: []const StarColumn, n: ast.ColumnName, clause: []const u8, star_text: []const u8) Error![]const u32 {
        var exact: std.ArrayList(u32) = .empty;
        var any: std.ArrayList(u32) = .empty;
        for (list, 0..) |sc, i| {
            const c = sc.column;
            if (n.qualifier) |q| {
                const cq = c.qualifier orelse continue;
                if (!std.ascii.eqlIgnoreCase(cq, q.value)) continue;
            }
            if (!std.ascii.eqlIgnoreCase(c.name, n.name.value)) continue;
            try any.append(b.arena, @intCast(i));
            if (std.mem.eql(u8, c.name, n.name.value)) try exact.append(b.arena, @intCast(i));
        }
        if (exact.items.len > 0) return exact.items;
        if (any.items.len > 0) return any.items;
        return b.d.fail(.binding, "column \"{s}\" in {s} is not a column of {s}", .{ b.spanText(n.span), clause, star_text });
    }

    /// Passes `e` (over frame `k`'s row) into the innermost query as a
    /// parameter: a parameter of frame `k`, then a parameter of each
    /// subquery or LATERAL frame inside it that passes the previous one
    /// on. Returns the `.param` node for the innermost query.
    fn chain(b: *Binder, k: usize, e: *const bound.Expr) Error!*const bound.Expr {
        var j = try b.addParam(k, e);
        for (b.frames.items[k + 1 ..], k + 1..) |*f, i| {
            if (!f.boundary()) continue;
            j = try b.addParam(i, try b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .param = j } }));
        }
        return b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .param = j } });
    }

    /// The index of `e` among frame `k`'s parameters, added if new.
    fn addParam(b: *Binder, k: usize, e: *const bound.Expr) Error!u32 {
        const params = &b.frames.items[k].params;
        for (params.items, 0..) |p, i| {
            if (bound.sameExpr(p, e)) return @intCast(i);
        }
        try params.append(b.arena, e);
        return @intCast(params.items.len - 1);
    }

    fn qualifierKnown(q: []const u8, columns: []const ScopeColumn) bool {
        for (columns) |c| {
            if (c.qualifier) |cq| if (std.ascii.eqlIgnoreCase(cq, q)) return true;
        }
        return false;
    }

    /// The column a name means among `columns` ("Name matching": the same
    /// spelling first, else case-insensitively); null if none. An
    /// unqualified name skips the `USING` columns merged away.
    fn findColumn(b: *Binder, ref: ast.ColumnRef, columns: []const ScopeColumn) Error!?ScopeColumn {
        const found = try b.findColumnIn(ref, columns) orelse return null;
        if (b.env.watch) |w| if (found.watched) |i| if (w.renames[i]) |new| if (w.within(ref.name.span)) {
            // A bare select item keeps its output name (design D6 of
            // alter-table).
            const item = b.watch_item != null and b.watch_item.? == ref.name.span.start;
            const text = if (item) try std.fmt.allocPrint(b.arena, "{s} AS {s}", .{ try nameText(b.arena, new), try nameText(b.arena, w.old_names[i]) }) else try nameText(b.arena, new);
            try w.add(b.arena, ref.name.span, text);
        };
        return found;
    }

    fn findColumnIn(b: *Binder, ref: ast.ColumnRef, columns: []const ScopeColumn) Error!?ScopeColumn {
        const name = ref.name;
        var candidates: std.ArrayList(u32) = .empty;
        for (columns, 0..) |c, i| {
            if (ref.qualifier != null) {
                if (!qualifierMatches(ref, c)) continue;
            } else if (c.merged_away) continue;
            if (std.ascii.eqlIgnoreCase(c.name, name.value)) try candidates.append(b.arena, @intCast(i));
        }
        var exact: ?u32 = null;
        var exact_count: usize = 0;
        for (candidates.items) |i| {
            if (std.mem.eql(u8, columns[i].name, name.value)) {
                exact = i;
                exact_count += 1;
            }
        }
        if (exact_count == 1) return columns[exact.?];
        if (exact_count > 1) return b.d.fail(.binding, "column reference \"{s}\" is ambiguous", .{name.value});
        if (candidates.items.len == 1) return columns[candidates.items[0]];
        if (candidates.items.len > 1) {
            var list: std.ArrayList(u8) = .empty;
            for (candidates.items, 0..) |i, n| {
                try list.print(b.arena, "{s}\"{s}\"", .{ if (n == 0) "" else ", ", columns[i].name });
            }
            return b.d.failHint(.binding, "column reference \"{s}\" matches {s}", .{ name.value, list.items }, "write the name with its exact spelling in double quotes", .{});
        }
        return null;
    }

    /// A JOIN condition referenced a column of an item before a comma
    /// (design D6 of zig-joins): if the join allows it, the item is bound
    /// again with the earlier items on its leftmost side; otherwise it
    /// would need `LATERAL`, an error.
    fn commaReference(b: *Binder, c: ScopeColumn, name: ast.Name) Error {
        const table = c.qualifier orelse name.value;
        const jc = b.join_condition orelse return b.d.fail(.internal, "reference to \"{s}\" outside a JOIN condition", .{table});
        if (jc.lateral_ok) {
            b.lateral = table;
            return b.d.fail(.internal, "JOIN condition references \"{s}\" before a comma", .{table});
        }
        return b.commaError(table, jc.keyword);
    }

    fn commaError(b: *Binder, table: []const u8, keyword: []const u8) Error {
        return b.d.failHint(.binding, "table \"{s}\" comes before a comma and cannot be referenced in the condition of this {s}", .{ table, keyword }, "write the join without the comma (FROM {s} CROSS JOIN ...), or move the condition to WHERE", .{table});
    }

    // FROM lists and joins ------------------------------------------------

    /// Binds the items of a `FROM` list, combined left to right as cross
    /// joins (design D3 of zig-joins).
    fn fromList(b: *Binder, items: []const ast.FromItem) Error!Derived {
        var exposed: std.ArrayList(ExposedName) = .empty;
        for (items) |it| try collectAliases(b.arena, it, &exposed);
        var aliases: std.ArrayList([]const u8) = .empty;
        for (exposed.items, 0..) |x, i| {
            for (exposed.items[0..i]) |y| {
                // Tables of different schemas may share a name (design D3
                // of schemas-and-views): `FROM t, s.t`.
                const same_schema = if (x.schema != null and y.schema != null) std.ascii.eqlIgnoreCase(x.schema.?, y.schema.?) else true;
                if (std.ascii.eqlIgnoreCase(x.name, y.name) and same_schema) {
                    return b.d.failHint(.binding, "table name \"{s}\" is used more than once in FROM", .{y.name}, "give each table reference its own alias with AS", .{});
                }
            }
            try aliases.append(b.arena, x.name);
        }
        const saved_aliases = b.from_aliases;
        const saved_outer = b.outer;
        defer {
            b.from_aliases = saved_aliases;
            b.outer = saved_outer;
        }
        b.from_aliases = aliases.items;
        b.outer = null;
        var acc = try b.fromItem(items[0], null, true);
        for (items[1..]) |it| {
            b.outer = acc.columns;
            b.lateral = null;
            const alone: ?Derived = b.fromItem(it, null, true) catch |err| blk: {
                const table = b.lateral orelse return err;
                b.lateral = null;
                // The earlier items join the item's leftmost table, which
                // is equivalent only if no right or full join is on the
                // way up from it (design D6).
                var spine = it;
                while (spine == .join) : (spine = spine.join.left) {
                    const kind = spine.join.kind;
                    if (kind == .right or kind == .full) return b.commaError(table, kind.keyword());
                }
                break :blk null;
            };
            b.outer = null;
            acc = if (alone) |x| try b.joinInputs(.cross, acc, x) else try b.fromItem(it, acc, true);
        }
        return acc;
    }

    /// The name a `FROM` item exposes; for a table or view without an
    /// alias, also its schema as written (`public` when unqualified).
    const ExposedName = struct { name: []const u8, schema: ?[]const u8 = null };

    fn collectAliases(a: std.mem.Allocator, item: ast.FromItem, out: *std.ArrayList(ExposedName)) error{OutOfMemory}!void {
        switch (item) {
            .table => |t| if (t.alias) |al| {
                try out.append(a, .{ .name = al.value });
            } else if (t.kind == .table) {
                const qn = t.kind.table;
                try out.append(a, .{ .name = qn.name.value, .schema = if (qn.schema) |sc| sc.value else "public" });
            } else if (defaultAlias(t)) |alias| try out.append(a, .{ .name = alias }),
            .join => |j| {
                try collectAliases(a, j.left, out);
                try collectAliases(a, j.right, out);
            },
        }
    }

    /// One item: a table reference or a join tree. `prefix` (the earlier
    /// comma items, design D6) is cross-joined to its leftmost table;
    /// `spine` says whether this is on the leftmost path of the item.
    fn fromItem(b: *Binder, item: ast.FromItem, prefix: ?Derived, spine: bool) Error!Derived {
        switch (item) {
            .table => |t| {
                // A LATERAL derived table first in an item sees the items
                // before it: through the prefix, or, before the item is
                // rebound with them, as a fallback (design D7).
                const from: FromContext = if (prefix) |p|
                    .{ .scope = .{ .columns = p.columns, .has_from = true } }
                else
                    .{
                        .scope = .{ .columns = &.{}, .has_from = true, .fallback = if (spine) b.outer orelse &.{} else &.{} },
                        .join_condition = .{ .lateral_ok = spine, .keyword = "FROM list" },
                    };
                const d = try b.tableRef(t, from);
                if (prefix) |p| return b.joinInputs(.cross, p, d);
                return d;
            },
            .join => |j| {
                const l = try b.fromItem(j.left, prefix, spine);
                const r = switch (j.right) {
                    // On the right of a join: the join's left side, and
                    // the items before a comma as for its condition.
                    .table => |t| blk: {
                        const outer_join = j.kind == .right or j.kind == .full;
                        break :blk try b.tableRef(t, .{
                            .scope = .{ .columns = l.columns, .has_from = true, .fallback = b.outer orelse &.{} },
                            .join_condition = .{ .lateral_ok = spine and !outer_join, .keyword = j.kind.keyword() },
                            .forbidden = if (outer_join) j.kind.keyword() else null,
                        });
                    },
                    .join => try b.fromItem(j.right, null, false),
                };
                return b.join(j, l, r, spine);
            },
        }
    }

    /// A join without a condition of two bound inputs.
    fn joinInputs(b: *Binder, kind: ast.JoinKind, l: Derived, r: Derived) Error!Derived {
        const j: ast.Join = .{ .kind = kind, .left = undefined, .right = undefined, .condition = .none, .span = .{ .start = 0, .end = 0 } };
        return b.join(&j, l, r, false);
    }

    /// A query level that passes an input's rows on unchanged (design D2).
    fn inputQuery(b: *Binder, d: Derived) Error!*bound.Query {
        const projections = try b.arena.alloc(*const bound.Expr, d.types.len);
        const columns = try b.arena.alloc(bound.Column, d.types.len);
        for (projections, columns, d.types, 0..) |*p, *c, t, i| {
            p.* = try b.newExpr(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
            c.* = .{ .name = nameOf(d.columns, @intCast(i)), .type = t };
        }
        const q = try b.arena.create(bound.Query);
        q.* = .{ .source = d.source, .source_types = d.types, .filter = null, .projections = projections, .columns = columns };
        return q;
    }

    /// Binds a join's condition over its two bound inputs (design D3).
    fn join(b: *Binder, j: *const ast.Join, l: Derived, r: Derived, spine: bool) Error!Derived {
        const lw: u32 = @intCast(l.types.len);
        const rw: u32 = @intCast(r.types.len);
        const node = try b.arena.create(bound.Join);
        node.* = .{ .kind = j.kind, .left = try b.inputQuery(l), .right = try b.inputQuery(r) };
        if (r.lateral) |lat| {
            // The parameters (over the left row) are the first keys, the
            // right input's domain columns their partners (design D7).
            const p = lat.params.len;
            const right_keys = try b.arena.alloc(*const bound.Expr, p);
            for (right_keys, lat.params, 0..) |*k, param, i| k.* = try b.newExpr(.{ .type = param.type, .span = param.span, .kind = .{ .column = @intCast(i) } });
            node.left_keys = lat.params;
            node.right_keys = right_keys;
            node.null_safe = @intCast(p);
            node.lateral = lat.domain;
            if (node.kind == .cross) node.kind = .inner;
        }
        // The pair row's scope: both sides, the right one shifted.
        const left_cols = try b.arena.dupe(ScopeColumn, l.columns);
        const right_cols = try b.arena.dupe(ScopeColumn, r.columns);
        for (right_cols) |*c| c.index += lw;
        const pair_cols = try std.mem.concat(b.arena, ScopeColumn, &.{ left_cols, right_cols });

        var merged: std.ArrayList(*const bound.Expr) = .empty;
        var merged_cols: std.ArrayList(ScopeColumn) = .empty;
        switch (j.condition) {
            .none => {},
            .on => |e| {
                const saved_agg = b.agg;
                const saved_win = b.win;
                const saved_jc = b.join_condition;
                defer {
                    b.agg = saved_agg;
                    b.win = saved_win;
                    b.join_condition = saved_jc;
                }
                b.agg = .{ .forbidden = "JOIN conditions" };
                b.win = .{ .forbidden = "JOIN conditions" };
                b.join_condition = .{ .lateral_ok = spine and (j.kind == .inner or j.kind == .left), .keyword = j.kind.keyword() };
                const scope: Scope = .{ .columns = pair_cols, .has_from = true, .fallback = b.outer orelse &.{} };
                const condition = try b.booleanOperand(try b.expr(e, scope));
                if (condition.type != .boolean) {
                    return b.d.fail(.type, "JOIN ... ON condition must be BOOLEAN, not {f}", .{condition.type});
                }
                var list: std.ArrayList(*const bound.Expr) = .empty;
                try joins.conjuncts(b.arena, condition, &list);
                for (list.items) |c| try joins.addOn(b.arena, node, c);
            },
            .using, .natural => {
                const names = if (j.condition == .using) j.condition.using else try b.naturalNames(j, l.columns, r.columns);
                for (names, 0..) |n, i| {
                    for (names[0..i]) |m| {
                        if (std.ascii.eqlIgnoreCase(m.value, n.value)) {
                            return b.d.fail(.binding, "column \"{s}\" appears more than once in USING", .{n.value});
                        }
                    }
                    const li = try b.usingColumn(n, l.columns, "left");
                    const ri = try b.usingColumn(n, r.columns, "right");
                    try b.checkSupported(left_cols[li]);
                    try b.checkSupported(right_cols[ri]);
                    left_cols[li].merged_away = true;
                    right_cols[ri].merged_away = true;
                    const le = try b.newExpr(.{ .type = left_cols[li].type, .span = n.span, .kind = .{ .column = left_cols[li].index } });
                    const re = try b.newExpr(.{ .type = right_cols[ri].type, .span = n.span, .kind = .{ .column = right_cols[ri].index } });
                    // The type rules and casts of `=` (design D3 step 2).
                    const cmp = try b.compare(.eq, le, re, n.span);
                    try joins.addOn(b.arena, node, cmp);
                    const x = cmp.kind.compare.left;
                    const y = cmp.kind.compare.right;
                    const m = switch (j.kind) {
                        .inner, .left, .cross => x,
                        .right => y,
                        .full => try b.newExpr(.{ .type = x.type, .span = n.span, .kind = .{ .call = .{ .function = .coalesce, .args = try b.arena.dupe(*const bound.Expr, &.{ x, y }) } } }),
                    };
                    try merged_cols.append(b.arena, .{ .name = n.value, .qualifier = null, .type = m.type, .index = lw + rw + @as(u32, @intCast(i)) });
                    try merged.append(b.arena, m);
                }
            },
        }
        node.merged = merged.items;
        const row_types = try b.arena.alloc(SqlType, lw + rw + merged.items.len);
        @memcpy(row_types[0..lw], l.types);
        @memcpy(row_types[lw..][0..rw], r.types);
        for (row_types[lw + rw ..], merged.items) |*t, m| t.* = m.type;
        return .{
            .source = .{ .join = node },
            .columns = try std.mem.concat(b.arena, ScopeColumn, &.{ merged_cols.items, left_cols, right_cols }),
            .types = row_types,
        };
    }

    /// A `USING` name's column on one side: its index in `columns`.
    fn usingColumn(b: *Binder, name: ast.Name, columns: []const ScopeColumn, side: []const u8) Error!usize {
        var exact: ?usize = null;
        var exact_count: usize = 0;
        var any: ?usize = null;
        var any_count: usize = 0;
        for (columns, 0..) |c, i| {
            if (c.merged_away or !std.ascii.eqlIgnoreCase(c.name, name.value)) continue;
            any = i;
            any_count += 1;
            if (std.mem.eql(u8, c.name, name.value)) {
                exact = i;
                exact_count += 1;
            }
        }
        if (exact_count == 1) return exact.?;
        if (exact_count == 0 and any_count == 1) return any.?;
        if (any_count == 0) {
            return b.d.fail(.binding, "column \"{s}\" named in USING does not exist on the {s} side of the join", .{ name.value, side });
        }
        return b.d.failHint(.binding, "column \"{s}\" named in USING is ambiguous on the {s} side of the join", .{ name.value, side }, "write the condition with ON and qualified names", .{});
    }

    /// The column names both sides of a `NATURAL` join have, in the order
    /// of the left side.
    fn naturalNames(b: *Binder, j: *const ast.Join, left: []const ScopeColumn, right: []const ScopeColumn) Error![]const ast.Name {
        var names: std.ArrayList(ast.Name) = .empty;
        outer: for (left) |c| {
            if (c.merged_away or c.virtual) continue;
            for (names.items) |n| {
                if (std.ascii.eqlIgnoreCase(n.value, c.name)) continue :outer;
            }
            for (right) |rc| {
                if (rc.merged_away or rc.virtual) continue;
                if (std.ascii.eqlIgnoreCase(rc.name, c.name)) {
                    try names.append(b.arena, .{ .value = c.name, .quoted = false, .span = j.span });
                    continue :outer;
                }
            }
        }
        if (names.items.len == 0) {
            return b.d.failHint(.binding, "NATURAL JOIN found no column name that both sides have", .{}, "to combine every row with every row, write CROSS JOIN", .{});
        }
        return names.items;
    }

    // Expressions -------------------------------------------------------

    fn expr(b: *Binder, e: *const ast.Expr, scope: Scope) Error!*const bound.Expr {
        const span = e.span;
        switch (e.kind) {
            .integer => |digits| return b.integerLiteral(digits, span),
            .decimal => |digits| return b.decimalLiteral(digits, span),
            .float => |digits| {
                const v = types.cast.parseDouble(digits) catch
                    return b.d.fail(.type, "literal {s} is out of range for DOUBLE", .{digits});
                return b.constant(.double, .{ .double = v }, span);
            },
            .string => |s| return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .constant = .{ .varchar = s } }, .untyped = true }),
            .bytes => |s| return b.constant(.bytea, .{ .varchar = s }, span),
            .boolean => |v| return b.constant(.boolean, .{ .boolean = v }, span),
            .null => return b.constant(.null, .null, span),
            .parameter => |n| return b.parameter(n, span),
            .column => |c| {
                if (c.qualifier == null and !hasColumn(scope, c.name.value)) {
                    if (try b.resolveAlias(c.name, scope.aliases)) |alias| return alias;
                    if (try b.resolveAlias(c.name, b.group_aliases) != null) {
                        return b.d.failHint(.binding, "column \"{s}\" does not exist", .{c.name.value}, "\"{s}\" is a select-list alias; aliases can be used only as a whole GROUP BY key, not inside an expression", .{c.name.value});
                    }
                }
                return b.columnOrField(c, scope, span);
            },
            .field => |f| return b.fieldOf(try b.expr(f.operand, scope), f.name.value, span),
            .unary => |u| {
                const operand = try b.expr(u.operand, scope);
                switch (u.op) {
                    .not => {
                        const o = try b.booleanOperand(operand);
                        if (o.type != .boolean) return b.d.fail(.type, "NOT needs a BOOLEAN operand, not {f}", .{o.type});
                        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = o } });
                    },
                    .neg, .plus => {
                        var o = operand;
                        if (o.type == .null) o = try b.coerce(o, .bigint);
                        if (o.type == .interval) {
                            if (u.op == .plus) return o;
                            return b.newExpr(.{ .type = .interval, .span = span, .kind = .{ .neg = o } });
                        }
                        if (o.type.family() != .numeric or o.type == .added) {
                            return b.d.fail(.type, "operator {s} cannot be applied to {f}", .{ if (u.op == .neg) "-" else "+", o.type });
                        }
                        // As in binary arithmetic: integers in 64 bits, REAL as DOUBLE.
                        if (o.type.isInteger()) o = try b.coerce(o, .bigint);
                        if (o.type == .real) o = try b.coerce(o, .double);
                        if (u.op == .plus) return o;
                        return b.newExpr(.{ .type = o.type, .span = span, .kind = .{ .neg = o } });
                    },
                }
            },
            .binary => |bin| {
                const left = try b.expr(bin.left, scope);
                const right = try b.expr(bin.right, scope);
                return switch (bin.op) {
                    .add => b.arith(.add, left, right, span),
                    .sub => b.arith(.sub, left, right, span),
                    .mul => b.arith(.mul, left, right, span),
                    .div => b.arith(.div, left, right, span),
                    .int_div => b.arith(.int_div, left, right, span),
                    .mod => b.arith(.mod, left, right, span),
                    .eq => b.compare(.eq, left, right, span),
                    .neq => b.compare(.neq, left, right, span),
                    .lt => b.compare(.lt, left, right, span),
                    .le => b.compare(.le, left, right, span),
                    .gt => b.compare(.gt, left, right, span),
                    .ge => b.compare(.ge, left, right, span),
                    .@"and", .@"or" => b.logic(bin.op == .@"and", left, right, span),
                    .concat => b.concat(left, right, span),
                };
            },
            .is_null => |n| {
                const operand = try b.expr(n.operand, scope);
                if (n.@"test" == .null) return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .is_null = .{ .operand = operand, .negated = n.negated } } });
                return b.booleanTest(operand, n.@"test", n.negated, span);
            },
            .case => |c| return b.caseExpr(c.operand, c.whens, c.else_result, scope, span),
            .cast => |c| {
                const target = try b.typeOf(c.type_name);
                return b.explicitCast(try b.expr(c.operand, scope), target, span);
            },
            .call => |c| return b.call(c, scope, span),
            .at_time_zone => |a| {
                const x = try b.expr(a.operand, scope);
                const zone = if (a.zone) |z| try b.expr(z, scope) else null;
                return b.atTimeZone(x, zone, "AT TIME ZONE", span);
            },
            .interval => |i| return b.intervalLiteral(i.operand, i.unit, i.quoted, scope, span),
            .between => |x| {
                // x >= low AND x <= high (design D2).
                const operand = try b.expr(x.operand, scope);
                const low = try b.compare(.ge, operand, try b.expr(x.low, scope), span);
                const high = try b.compare(.le, operand, try b.expr(x.high, scope), span);
                const both = try b.logic(true, low, high, span);
                if (!x.negated) return both;
                return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = both } });
            },
            .in_list => |x| return b.inList(x.operand, x.items, x.negated, scope, span),
            .like => |x| return b.likeExpr(x.operand, x.pattern, x.escape, x.negated, x.kind, scope, span),
            .subquery => |q| {
                const inner = try b.subqueryQuery(q, scope);
                try b.oneColumn(inner.query, "a scalar subquery");
                return b.addSubquery(.scalar, inner, null, inner.query.columns[0].type, span, span);
            },
            .exists => |q| return b.addSubquery(.exists, try b.subqueryQuery(q, scope), null, .boolean, span, span),
            .in_subquery => |x| return b.comparedSubquery(x.operand, .eq, false, x.negated, x.query, scope, span),
            .quantified => |x| {
                const op: bound.CompareOp = switch (x.op) {
                    .eq => .eq,
                    .neq => .neq,
                    .lt => .lt,
                    .le => .le,
                    .gt => .gt,
                    .ge => .ge,
                    else => return b.d.fail(.internal, "{s} {s} is not a comparison", .{ x.op.symbol(), if (x.all) "ALL" else "ANY" }),
                };
                return b.comparedSubquery(x.operand, op, x.all, false, x.query, scope, span);
            },
        }
    }

    // Subqueries --------------------------------------------------------

    /// Binds a subquery as a query of its own (design D3 of
    /// zig-ctes-subqueries): it sees the CTEs in scope, and the scope
    /// around it through a frame, whose parameters it returns (design D3
    /// of zig-correlated-subqueries).
    fn subqueryQuery(b: *Binder, q: *const ast.Query, scope: Scope) Error!BoundSubquery {
        if (b.no_subqueries) |clause| return b.d.fail(.binding, "subqueries are not allowed in {s}", .{clause});
        const saved_agg = b.agg;
        const saved_win = b.win;
        const saved_win_aliases = b.win_aliases;
        const saved_group_aliases = b.group_aliases;
        const saved_from_aliases = b.from_aliases;
        const saved_outer = b.outer;
        const saved_join_condition = b.join_condition;
        defer {
            b.agg = saved_agg;
            b.win = saved_win;
            b.win_aliases = saved_win_aliases;
            b.group_aliases = saved_group_aliases;
            b.from_aliases = saved_from_aliases;
            b.outer = saved_outer;
            b.join_condition = saved_join_condition;
        }
        b.agg = .{ .forbidden = "this clause" };
        b.win = .{ .forbidden = "this clause" };
        b.win_aliases = null;
        b.group_aliases = &.{};
        b.from_aliases = &.{};
        b.outer = null;
        b.join_condition = null;
        const sub = try b.framed(.{ .kind = .subquery, .scope = scope, .agg = saved_agg, .join_condition = saved_join_condition }, q);
        if (readsWorking(sub.query, b.open_recursions.items)) |name| {
            return b.d.fail(.binding, "recursive reference to \"{s}\" must not appear in a subquery", .{name});
        }
        return sub;
    }

    /// Binds `q` with `frame` as the innermost frame.
    fn framed(b: *Binder, frame: Frame, q: *const ast.Query) Error!BoundSubquery {
        const depth = b.frames.items.len;
        try b.frames.append(b.arena, frame);
        defer b.frames.shrinkRetainingCapacity(depth);
        const inner = try b.arena.create(bound.Query);
        inner.* = try b.query(q.*);
        return .{ .query = inner, .params = b.frames.items[depth].params.items };
    }

    /// The decorrelated form of a subquery or LATERAL input with
    /// parameters (design D5), reading a new domain slot.
    fn decorrelated(b: *Binder, q: *const bound.Query, params: []const *const bound.Expr) Error!struct { query: *const bound.Query, types: []const SqlType, domain: u32 } {
        const param_types = try b.arena.alloc(SqlType, params.len);
        for (param_types, params) |*t, e| t.* = e.type;
        const slot = b.domains;
        b.domains += 1;
        var ctx: decorrelate.Context = .{ .arena = b.arena, .kept_builds = &b.kept_builds, .domain = slot, .params = param_types };
        return .{ .query = try ctx.query(q), .types = param_types, .domain = slot };
    }

    fn oneColumn(b: *Binder, q: *const bound.Query, what: []const u8) Error!void {
        if (q.columns.len == 1) return;
        return b.d.fail(.binding, "{s} must return one column, not {d}", .{ what, q.columns.len });
    }

    /// Adds a subquery to the plan's list, or reuses an earlier one with
    /// the same key, and returns its node. `text_span` is the part of the
    /// source that identifies it (without an operand).
    fn addSubquery(b: *Binder, kind: @FieldType(bound.Subquery, "kind"), sub: BoundSubquery, operand: ?*const bound.Expr, t: SqlType, span: ast.Span, text_span: ast.Span) Error!*const bound.Expr {
        const q = sub.query;
        const visible = try b.arena.alloc(*bound.Cte, b.ctes.items.len);
        for (visible, b.ctes.items) |*v, entry| v.* = entry.cte;
        const key: SubqueryKey = .{ .text = std.mem.trim(u8, b.spanText(text_span), " \t\r\n"), .ctes = visible, .params = sub.params };
        const index: u32 = for (b.subqueries.items, b.subquery_keys.items, 0..) |existing, k, i| {
            const width = existing.query.columns.len - existing.params.len;
            if (std.meta.eql(existing.kind, kind) and width == q.columns.len and
                (q.columns.len == 0 or existing.column().type.eql(q.columns[0].type)) and
                std.mem.eql(u8, k.text, key.text) and std.mem.eql(*bound.Cte, k.ctes, key.ctes) and
                bound.sameExprs(k.params, key.params)) break @intCast(i);
        } else blk: {
            var entry: bound.Subquery = .{ .kind = kind, .query = q, .span = span };
            if (sub.params.len > 0) {
                const d = try b.decorrelated(q, sub.params);
                entry.query = d.query;
                entry.params = d.types;
                entry.domain = d.domain;
            }
            try b.subqueries.append(b.arena, entry);
            try b.subquery_keys.append(b.arena, key);
            break :blk @intCast(b.subqueries.items.len - 1);
        };
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .subquery = .{ .index = index, .operand = operand, .params = sub.params } } });
    }

    /// `x [NOT] IN (query)` and `x op ANY|ALL (query)`: the operand and
    /// the subquery's column are compared as `op` would compare them; a
    /// level that casts the column to the comparison type wraps the
    /// subquery where needed (design D2 of zig-ctes-subqueries).
    fn comparedSubquery(b: *Binder, operand_ast: *const ast.Expr, op: bound.CompareOp, all: bool, negated: bool, q: *const ast.Query, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const operand = try b.expr(operand_ast, scope);
        const bound_sub = try b.subqueryQuery(q, scope);
        const inner = bound_sub.query;
        const what = if (all) "the subquery of ALL" else if (op == .eq) "the subquery of IN" else "the subquery of ANY";
        try b.oneColumn(inner, what);
        const column = inner.columns[0];
        const adapted = try b.adaptTo(operand, column.type);
        if (types.sql_type.commonType(adapted.type, column.type) == null) {
            return b.d.failHint(.type, "cannot compare {f} and {f}", .{ adapted.type, column.type }, "convert the subquery's column with CAST, e.g. SELECT CAST(... AS {f})", .{adapted.type});
        }
        const placeholder = try b.newExpr(.{ .type = column.type, .span = span, .kind = .{ .column = 0 } });
        const cmp = try b.compare(op, adapted, placeholder, span);
        const left = cmp.kind.compare.left;
        const right = cmp.kind.compare.right;
        var sub = inner;
        if (right != placeholder) {
            const projections = try b.arena.dupe(*const bound.Expr, &.{right});
            const columns = try b.arena.dupe(bound.Column, &.{.{ .name = column.name, .type = right.type }});
            const source_types = try b.arena.dupe(SqlType, &.{column.type});
            const wrapper = try b.arena.create(bound.Query);
            wrapper.* = .{ .source = .{ .query = inner }, .source_types = source_types, .filter = null, .projections = projections, .columns = columns };
            sub = wrapper;
        }
        // `= ANY` is `IN` and `<> ALL` is `NOT IN` (design D2).
        const kind: @FieldType(bound.Subquery, "kind") = if (op == .eq and !all)
            .{ .in = .{ .negated = negated } }
        else if (op == .neq and all)
            .{ .in = .{ .negated = true } }
        else
            .{ .quantified = .{ .op = op, .all = all } };
        const text_span: ast.Span = .{ .start = operand_ast.span.end, .end = span.end };
        return b.addSubquery(kind, .{ .query = sub, .params = bound_sub.params }, left, .boolean, span, text_span);
    }

    /// The select-list alias a name means (as in "Name matching": the same
    /// spelling first, else case-insensitively; several are fine when they
    /// stand for the same expression).
    fn resolveAlias(b: *Binder, name: ast.Name, aliases: []const Alias) Error!?*const bound.Expr {
        return if (try b.findAlias(name, aliases)) |a| a.expr else null;
    }

    /// The alias `resolveAlias` finds; of several with the same
    /// expression, the first.
    fn findAlias(b: *Binder, name: ast.Name, aliases: []const Alias) Error!?Alias {
        for ([_]bool{ true, false }) |exact| {
            var found: ?Alias = null;
            for (aliases) |alias| {
                const match = if (exact) std.mem.eql(u8, alias.name, name.value) else std.ascii.eqlIgnoreCase(alias.name, name.value);
                if (!match) continue;
                if (found) |f| {
                    if (!bound.sameExpr(f.expr, alias.expr)) return b.d.fail(.binding, "\"{s}\" is ambiguous: several select-list aliases have that name", .{name.value});
                } else found = alias;
            }
            if (found) |f| return f;
        }
        return null;
    }

    fn hasColumn(scope: Scope, name: []const u8) bool {
        for (scope.columns) |c| {
            if (!c.merged_away and std.ascii.eqlIgnoreCase(c.name, name)) return true;
        }
        return false;
    }

    /// `x IN (items)`: each item is compared as `x = item` would be; with
    /// one comparison type for all, an `in_list`, otherwise an `OR` chain
    /// of `=` (design D2).
    fn inList(b: *Binder, operand_ast: *const ast.Expr, items_ast: []const *const ast.Expr, negated: bool, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const operand = try b.expr(operand_ast, scope);
        const comparisons = try b.arena.alloc(*const bound.Expr, items_ast.len);
        var one_type = true;
        for (items_ast, comparisons) |item, *c| {
            c.* = try b.compare(.eq, operand, try b.expr(item, scope), item.span);
            if (!c.*.kind.compare.left.type.eql(comparisons[0].kind.compare.left.type)) one_type = false;
        }
        var result: *const bound.Expr = undefined;
        if (one_type) {
            const items = try b.arena.alloc(*const bound.Expr, comparisons.len);
            for (comparisons, items) |c, *item| item.* = c.kind.compare.right;
            return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .in_list = .{
                .operand = comparisons[0].kind.compare.left,
                .items = items,
                .negated = negated,
            } } });
        }
        result = comparisons[0];
        for (comparisons[1..]) |c| result = try b.logic(false, result, c, span);
        if (!negated) return result;
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = result } });
    }

    fn constant(b: *Binder, t: SqlType, v: Value, span: ast.Span) Error!*const bound.Expr {
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .constant = v } });
    }

    fn integerLiteral(b: *Binder, digits: []const u8, span: ast.Span) Error!*const bound.Expr {
        if (types.cast.parseInt(i64, digits)) |v| {
            return b.constant(.bigint, .{ .int = v }, span);
        } else |_| {}
        return b.decimalLiteral(digits, span);
    }

    fn decimalLiteral(b: *Binder, digits: []const u8, span: ast.Span) Error!*const bound.Expr {
        const parsed = types.cast.parseDecimal(digits) catch
            return b.d.fail(.type, "literal {s} has more than 38 digits", .{digits});
        return b.constant(.{ .decimal = parsed.type }, .{ .decimal = parsed.value }, span);
    }

    /// Fixes the type of an untyped literal next to a value of type `other`:
    /// it is read as a literal of `other`'s kind (a decimal keeps the digits
    /// it has). Other expressions are returned unchanged.
    fn adaptTo(b: *Binder, e: *const bound.Expr, other: SqlType) Error!*const bound.Expr {
        if (!e.untyped) return e;
        // A parameter next to a decimal takes all digits before the point
        // (design D5 of statement-parameters).
        if (e.parameter != 0) return b.fixParameter(e.parameter, switch (other) {
            .null => .varchar,
            .decimal => |dt| types.sql_type.decimal(38, dt.scale),
            else => other,
        }, e.span);
        const s = e.kind.constant.varchar;
        return switch (other) {
            .null, .varchar => b.coerce(e, .varchar),
            .decimal => blk: {
                const parsed = types.cast.parseDecimal(s) catch |err| break :blk b.literalError(s, other, err);
                break :blk b.constant(.{ .decimal = parsed.type }, .{ .decimal = parsed.value }, e.span);
            },
            else => b.coerce(e, other),
        };
    }

    /// A parameter `$n` (design D5, D6 of statement-parameters): executing,
    /// its value converted to its type, bound once; preparing, a NULL of
    /// its type once fixed, else an untyped placeholder that `coerce` and
    /// `adaptTo` fix.
    fn parameter(b: *Binder, n: u16, span: ast.Span) Error!*const bound.Expr {
        const ps = b.env.parameters orelse
            return b.d.failHint(.binding, "parameter ${d} is allowed only in a prepared statement", .{n}, "PREPARE name AS <statement>, then EXECUTE name(<values>)", .{});
        if (n == 0 or n > ps.types.len) return b.d.fail(.internal, "parameter ${d} of {d}", .{ n, ps.types.len });
        const i = n - 1;
        if (ps.values != null or ps.constants != null) {
            if (b.parameter_values.len == 0) {
                b.parameter_values = try b.arena.alloc(?*const bound.Expr, ps.types.len);
                @memset(b.parameter_values, null);
            }
            if (b.parameter_values[i]) |e| return e;
            const t = ps.types[i] orelse return b.d.fail(.internal, "parameter ${d} has no type", .{n});
            const raw = if (ps.constants) |cs|
                try b.newExpr(.{ .type = cs[i].type, .span = cs[i].span, .kind = .{ .constant = cs[i].value }, .untyped = cs[i].untyped })
            else
                try b.constantExpr(ps.values.?[i], "EXECUTE", "a parameter's value");
            const e = try b.parameterConversion(raw, t, n);
            b.parameter_values[i] = e;
            return e;
        }
        if (ps.types[i]) |t| return b.constant(t, .null, span);
        return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .constant = .{ .varchar = "" } }, .untyped = true, .parameter = n });
    }

    /// Fixes the type of parameter `n` to `t` unless it has one, and
    /// returns its placeholder as a `t`.
    fn fixParameter(b: *Binder, n: u16, t: SqlType, span: ast.Span) Error!*const bound.Expr {
        const ps = b.env.parameters orelse return b.d.fail(.internal, "parameter ${d} without parameters", .{n});
        const slot = &ps.types[n - 1];
        if (slot.* == null) slot.* = t;
        const placeholder = try b.constant(slot.*.?, .null, span);
        if (slot.*.?.eql(t)) return placeholder;
        return b.explicitCast(placeholder, t, span);
    }

    /// A value of `EXECUTE` as a parameter of type `t`: a quoted literal
    /// read as one of `t`, anything else converted as an assignment.
    fn parameterConversion(b: *Binder, e: *const bound.Expr, t: SqlType, n: u16) Error!*const bound.Expr {
        if ((e.untyped and types.value.castable(.varchar, t)) or e.type == .null) return b.coerce(e, t);
        if (e.type.eql(t)) return e;
        if (!assignable(e.type, t) or !types.value.castable(e.type, t)) {
            return b.d.failHint(.type, "parameter ${d} of type {f} cannot take a value of type {f}: {s}", .{ n, t, if (e.untyped) SqlType.varchar else e.type, b.spanText(e.span) }, "convert the value explicitly: CAST({s} AS {f})", .{ b.spanText(e.span), t });
        }
        return b.explicitCast(e, t, e.span);
    }

    fn literalError(b: *Binder, s: []const u8, t: SqlType, err: anyerror) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.OutOfRange => b.d.fail(.type, "'{s}' is out of range for {f}", .{ s, t }),
            error.TimeZone => b.d.failHint(.type, "'{s}' has a time zone, which {f} does not take", .{ s, t }, "for text with a time zone, use TIMESTAMPTZ (TIMESTAMP WITH TIME ZONE)", .{}),
            else => b.d.fail(.type, "'{s}' is not a valid {f}", .{ s, t }),
        };
    }

    /// Converts `e` to `target`: adapts untyped literals and NULL, inserts a
    /// cast node for numeric widening. Callers ensure the families fit.
    fn coerce(b: *Binder, e: *const bound.Expr, target: SqlType) Error!*const bound.Expr {
        if (e.parameter != 0) return b.fixParameter(e.parameter, target, e.span);
        if (e.type.eql(target) and !e.untyped) return e;
        if (target.isListLike() and e.kind == .constant and e.kind.constant == .varchar) {
            // List text, checked now and converted per batch (design D4
            // of list-values).
            const s = e.kind.constant.varchar;
            types.value.checkListText(b.arena, s, target, b.env.tz()) catch |err| return b.literalError(s, target, err);
            const text_value = try b.constant(.varchar, .{ .varchar = s }, e.span);
            return b.newExpr(.{ .type = target, .span = e.span, .kind = .{ .cast = text_value } });
        }
        if (target == .map and e.kind == .constant and e.kind.constant == .varchar) {
            // Map text likewise (design D5 of maps).
            const s = e.kind.constant.varchar;
            _ = types.value.mapTexts(b.arena, s, target.map, b.env.tz()) catch |err| return b.literalError(s, target, err);
            const text_value = try b.constant(.varchar, .{ .varchar = s }, e.span);
            return b.newExpr(.{ .type = target, .span = e.span, .kind = .{ .cast = text_value } });
        }
        if (target == .@"struct" and e.kind == .constant and e.kind.constant == .varchar) {
            // Struct text likewise (design D5 of structs).
            const s = e.kind.constant.varchar;
            _ = types.value.structFields(b.arena, s, target.@"struct", b.env.tz()) catch |err| return b.literalError(s, target, err);
            const text_value = try b.constant(.varchar, .{ .varchar = s }, e.span);
            return b.newExpr(.{ .type = target, .span = e.span, .kind = .{ .cast = text_value } });
        }
        if (e.untyped or e.kind == .constant) {
            const v = types.value.convert(b.arena, e.kind.constant, e.type, target, b.env.tz()) catch |err| {
                const shown = if (e.kind.constant == .varchar) e.kind.constant.varchar else b.spanText(e.span);
                return b.literalError(shown, target, err);
            };
            return b.constant(target, v, e.span);
        }
        return b.newExpr(.{ .type = target, .span = e.span, .kind = .{ .cast = e } });
    }

    /// The common type of several values; untyped literals adapt to the
    /// typed ones, and a group of only literals is `VARCHAR`.
    fn unify(b: *Binder, exprs: []*const bound.Expr, what: []const u8) Error!SqlType {
        var common: SqlType = .null;
        var any_untyped = false;
        for (exprs) |e| {
            if (e.untyped) {
                any_untyped = true;
                continue;
            }
            common = (try b.commonType(common, e.type)) orelse
                return b.d.failHint(.type, "{s} has values of types {f} and {f}", .{ what, common, e.type }, "convert them to one type with CAST", .{});
        }
        if (any_untyped) {
            if (common == .null) common = .varchar;
            for (exprs) |*e| {
                if (!e.*.untyped) continue;
                e.* = try b.adaptTo(e.*, common);
                common = (try b.commonType(common, e.*.type)).?;
            }
        }
        return common;
    }

    fn booleanOperand(b: *Binder, e: *const bound.Expr) Error!*const bound.Expr {
        if (e.untyped or e.type == .null) return b.coerce(e, .boolean);
        return e;
    }

    /// `x IS [NOT] TRUE/FALSE/UNKNOWN` as expressions the engine has
    /// (design D2 of boolean-tests): `IS TRUE` is `coalesce(x, false)`,
    /// `IS FALSE` `coalesce(NOT x, false)`, `IS NOT FALSE` `coalesce(x,
    /// true)`, `IS NOT TRUE` `NOT coalesce(x, false)`, `IS [NOT] UNKNOWN`
    /// `x IS [NOT] NULL`. The operand must be `BOOLEAN` (D3).
    fn booleanTest(b: *Binder, operand_in: *const bound.Expr, t: ast.Expr.IsTest, negated: bool, span: ast.Span) Error!*const bound.Expr {
        const x = try b.booleanOperand(operand_in);
        if (x.type != .boolean) {
            return b.d.fail(.type, "IS {s}{s} needs a BOOLEAN operand, not {f}", .{ if (negated) "NOT " else "", t.word(), x.type });
        }
        switch (t) {
            .null, .unknown => return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .is_null = .{ .operand = x, .negated = negated } } }),
            .true, .false => {
                // IS TRUE / IS NOT FALSE keep x; IS FALSE / IS NOT TRUE look at NOT x.
                const flip = (t == .false) != negated;
                const value = if (flip) try b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = x } }) else x;
                // NULL counts as false, except for IS NOT FALSE (true) and
                // IS NOT TRUE (NOT coalesce(x, false), written here as
                // coalesce(NOT x, true)).
                const fallback = try b.constant(.boolean, .{ .boolean = negated }, span);
                return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .call = .{ .function = .coalesce, .args = try b.arena.dupe(*const bound.Expr, &.{ value, fallback }) } } });
            },
        }
    }

    fn arith(b: *Binder, op: bound.ArithOp, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        // A quoted literal next to a date, time or interval operand of `+`
        // or `-` is an interval; next to an interval operand of `*` or `/`
        // a number (design D6 of dates-and-times).
        const left_ctx = arithContext(op, right_in);
        const right_ctx = arithContext(op, left_in);
        var left = try b.adaptTo(left_in, left_ctx orelse if (right_in.untyped) .varchar else right_in.type);
        var right = try b.adaptTo(right_in, right_ctx orelse left.type);
        if (isTemporal(left.type) or isTemporal(right.type)) return b.temporalArith(op, left, right, span);
        if (left.type == .null and right.type == .null) {
            left = try b.coerce(left, .bigint);
            right = try b.coerce(right, .bigint);
        } else if (left.type == .null) {
            left = try b.coerce(left, right.type);
        } else if (right.type == .null) {
            right = try b.coerce(right, left.type);
        }
        if (left.type.family() != .numeric or right.type.family() != .numeric or left.type == .added or right.type == .added) {
            return b.d.fail(.type, "operator {s} cannot be applied to {f} and {f}", .{ op.symbol(), left.type, right.type });
        }
        // Integers compute in 64 bits; a REAL widens to DOUBLE (design D2
        // and D7 of numeric-types).
        var result: SqlType = undefined;
        if (op == .int_div) {
            if (!left.type.isInteger() or !right.type.isInteger()) {
                return b.d.fail(.type, "operator // needs integer operands, not {f} and {f}", .{ left.type, right.type });
            }
            result = .bigint;
        } else if (left.type.isFloat() or right.type.isFloat()) {
            result = .double;
        } else if (op == .div or left.type == .decimal or right.type == .decimal) {
            const ld = left.type.asDecimal().?;
            const rd = right.type.asDecimal().?;
            const rt = switch (op) {
                .add, .sub => decimal.addType(ld, rd),
                .mul => decimal.mulType(ld, rd) catch
                    return b.d.fail(.type, "the result of {s} would have more than 38 decimal places", .{b.spanText(span)}),
                .div => decimal.divType(ld, rd),
                .mod => decimal.modType(ld, rd),
                .int_div => unreachable,
            };
            left = try b.coerce(left, .{ .decimal = ld });
            right = try b.coerce(right, .{ .decimal = rd });
            return b.newExpr(.{ .type = .{ .decimal = rt }, .span = span, .kind = .{ .arith = .{ .op = op, .left = left, .right = right } } });
        } else {
            result = .bigint;
        }
        left = try b.coerce(left, result);
        right = try b.coerce(right, result);
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .arith = .{ .op = op, .left = left, .right = right } } });
    }

    fn isTemporal(t: SqlType) bool {
        return switch (t.family()) {
            .datetime, .time, .interval => true,
            else => false,
        };
    }

    /// The type a quoted literal or untyped `NULL` takes as an operand of
    /// `op` next to `other`, when `other` is a date, time or interval.
    fn arithContext(op: bound.ArithOp, other: *const bound.Expr) ?SqlType {
        if (other.untyped) return null;
        return switch (op) {
            .add, .sub => switch (other.type) {
                .timestamp, .timestamptz, .time, .interval => .interval,
                // `DATE + NULL` stays a date; a quoted literal is an interval.
                .date => .interval,
                else => null,
            },
            .mul, .div => if (other.type == .interval) .double else null,
            else => null,
        };
    }

    /// `+`, `-`, `*`, `/` with a date, time or interval operand (sql-types
    /// spec, "Date and time arithmetic"; design D6 of dates-and-times):
    /// operands in a normal order (`integer + DATE` as `DATE + integer`),
    /// a `DATE` widened to `TIMESTAMP` where the result is one.
    fn temporalArith(b: *Binder, op: bound.ArithOp, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        var left = left_in;
        var right = right_in;
        // An untyped NULL takes the type that makes the operator exist.
        if (left.type == .null) left = try b.coerce(left, nullOperand(op, right.type));
        if (right.type == .null) right = try b.coerce(right, nullOperand(op, left.type));
        const lt = left.type;
        const rt = right.type;
        const T = bound.TemporalOp;
        // Commutative forms in their normal order.
        if ((op == .add and (lt.isInteger() or lt == .interval or lt == .time) and (rt == .date or rt == .timestamp or rt == .timestamptz or rt == .time)) or
            (op == .mul and lt.family() == .numeric and rt == .interval))
        {
            if (!(lt == .interval and rt == .interval) and !(lt == .time and rt == .time)) {
                std.mem.swap(*const bound.Expr, &left, &right);
            }
        }
        const l = left.type;
        const r = right.type;
        var result: SqlType = undefined;
        var top: T = undefined;
        switch (op) {
            .add, .sub => {
                const add = op == .add;
                if (l == .date and r.isInteger()) {
                    top = if (add) .date_add_days else .date_sub_days;
                    result = .date;
                    right = try b.coerce(right, .bigint);
                } else if (l == .date and r == .date and !add) {
                    top = .date_diff;
                    result = .bigint;
                } else if (l == .timestamptz and r == .interval) {
                    // On the local calendar of the session's zone (design D9
                    // of time-zones).
                    top = if (add) .tstz_add else .tstz_sub;
                    result = .timestamptz;
                } else if ((l == .date or l == .timestamp) and r == .interval) {
                    top = if (add) .ts_add else .ts_sub;
                    result = .timestamp;
                    left = try b.coerce(left, .timestamp);
                } else if (l == .date and r == .time and add) {
                    top = .date_add_time;
                    result = .timestamp;
                } else if (l.family() == .datetime and r.family() == .datetime and !add) {
                    // Elapsed time; a local operand next to an instant is
                    // read in the session's zone (their common type).
                    top = .ts_diff;
                    result = .interval;
                    const common: SqlType = if (l == .timestamptz or r == .timestamptz) .timestamptz else .timestamp;
                    left = try b.coerce(left, common);
                    right = try b.coerce(right, common);
                } else if (l == .time and r == .interval) {
                    top = if (add) .time_add else .time_sub;
                    result = .time;
                } else if (l == .time and r == .time and !add) {
                    top = .time_diff;
                    result = .interval;
                } else if (l == .interval and r == .interval) {
                    top = if (add) .interval_add else .interval_sub;
                    result = .interval;
                } else return b.refuseArith(op, lt, rt);
            },
            .mul, .div => {
                if (l != .interval or r.family() != .numeric or r == .added) return b.refuseArith(op, lt, rt);
                top = if (op == .mul) .interval_mul else .interval_div;
                result = .interval;
                right = try b.coerce(right, if (r.isInteger()) .bigint else .double);
            },
            else => return b.refuseArith(op, lt, rt),
        }
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .temporal = .{ .op = top, .left = left, .right = right } } });
    }

    fn refuseArith(b: *Binder, op: bound.ArithOp, l: SqlType, r: SqlType) Error {
        return b.d.fail(.type, "operator {s} cannot be applied to {f} and {f}", .{ op.symbol(), l, r });
    }

    fn nullOperand(op: bound.ArithOp, other: SqlType) SqlType {
        return switch (op) {
            .add, .sub => switch (other) {
                .date => .bigint,
                else => .interval,
            },
            else => if (other == .interval) .bigint else .interval,
        };
    }

    /// The forms of "Interval literals" (design D6 of dates-and-times):
    /// unit text and `'<number>' unit` become constants; `<expr> unit` is
    /// `expr × INTERVAL '1 unit'`, folded when `expr` is a constant.
    fn intervalLiteral(b: *Binder, operand_ast: *const ast.Expr, unit_name: ?ast.Name, quoted: bool, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const unit: ?types.interval.Unit = if (unit_name) |u|
            types.interval.keywordUnit(u.value) orelse return b.d.fail(.syntax, "unknown interval unit {s}", .{u.value})
        else
            null;
        if (quoted) {
            const text = operand_ast.kind.string;
            const v = if (unit) |u| types.interval.fromText(text, u) else types.interval.parse(text);
            const i = v catch |err| return b.literalError(b.spanText(span), .interval, err);
            return b.constant(.interval, .{ .interval = i }, span);
        }
        const u = unit orelse return b.d.fail(.syntax, "INTERVAL {s} needs a unit", .{b.spanText(operand_ast.span)});
        var operand = try b.expr(operand_ast, scope);
        if (operand.untyped) operand = try b.adaptTo(operand, types.sql_type.decimal(38, 0));
        if (operand.type == .null) return b.constant(.interval, .null, span);
        if (operand.type.family() != .numeric or operand.type == .added) {
            return b.d.fail(.type, "INTERVAL needs a numeric value before its unit, not {f}: {s}", .{ operand.type, b.spanText(span) });
        }
        if (operand.kind == .constant) {
            if (operand.kind.constant == .null) return b.constant(.interval, .null, span);
            // Exact: the number's text read as `INTERVAL '<n>' unit`.
            const text = try types.value.toText(b.arena, operand.kind.constant, operand.type, b.env.time_zone);
            const i = types.interval.fromText(text, u) catch |err| return b.literalError(b.spanText(span), .interval, err);
            return b.constant(.interval, .{ .interval = i }, span);
        }
        const one = try b.constant(.interval, .{ .interval = types.interval.ofUnit(u) }, span);
        const factor = try b.coerce(operand, if (operand.type.isInteger()) .bigint else .double);
        return b.newExpr(.{ .type = .interval, .span = span, .kind = .{ .temporal = .{ .op = .interval_mul, .left = one, .right = factor } } });
    }

    /// `concat` and `concat_ws` with a list argument fail with `type`.
    fn refuseList(b: *Binder, t: SqlType, what: []const u8, span: ast.Span) Error!void {
        if (t == .@"struct") return b.d.failHint(.type, "{s} {f} values is not supported: {s}", .{ what, t, b.spanText(span) }, "cast the struct to VARCHAR", .{});
        if (t == .map) return b.d.failHint(.type, "{s} {f} values is not supported: {s}", .{ what, t, b.spanText(span) }, "cast the map to VARCHAR", .{});
        if (!t.isListLike()) return;
        return b.d.failHint(.type, "{s} {f} values is not supported: {s}", .{ what, t, b.spanText(span) }, "use list_concat to join lists, or cast the list to VARCHAR", .{});
    }

    /// `struct_pack(a := x, ...)`, `{'a': x, ...}` and `ROW(x, ...)`
    /// (fields `f1`, `f2`, ...): a struct of the values (design D4 of
    /// structs). A quoted literal is `VARCHAR`.
    fn structPack(b: *Binder, c: AstCall, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const is_row = std.ascii.eqlIgnoreCase(c.name.value, "row");
        if (c.star or c.distinct or c.all or c.filter != null or c.order_by.len > 0 or c.nulls != .default) return b.d.fail(.binding, "{s} takes values only: {s}", .{ c.name.value, b.spanText(span) });
        if (c.args.len == 0) return b.d.fail(.binding, "a struct needs at least one field: {s}", .{b.spanText(span)});
        if (is_row and c.arg_names.len > 0) return b.d.fail(.binding, "ROW takes no named arguments: {s}", .{b.spanText(span)});
        if (!is_row and c.arg_names.len != c.args.len) return b.d.failHint(.binding, "struct_pack needs a name for every value: {s}", .{b.spanText(span)}, "write struct_pack(name := value, ...)", .{});
        const args = try b.arena.alloc(*const bound.Expr, c.args.len);
        const fields = try b.arena.alloc(types.sql_type.StructType.Field, c.args.len);
        for (args, fields, c.args, 0..) |*a, *f, arg, i| {
            var e = try b.expr(arg, scope);
            if (e.untyped) e = try b.coerce(e, .varchar);
            a.* = e;
            const field_name = if (is_row) try std.fmt.allocPrint(b.arena, "f{d}", .{i + 1}) else c.arg_names[i].value;
            for (fields[0..i]) |prev| {
                if (std.ascii.eqlIgnoreCase(prev.name, field_name)) return b.d.fail(.binding, "struct field \"{s}\" is given twice: {s}", .{ field_name, b.spanText(span) });
            }
            f.* = .{ .name = field_name, .type = e.type };
        }
        const t = try types.registry.structOf(b.env.lists, b.arena, fields);
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = .struct_pack, .args = args } } });
    }

    /// The field of the struct `operand` named by `key`, a string
    /// constant (`s['a']`, `struct_extract(s, 'a')`).
    fn fieldByText(b: *Binder, operand: *const bound.Expr, key: *const bound.Expr, name: []const u8, span: ast.Span) Error!*const bound.Expr {
        if (key.kind != .constant or key.kind.constant != .varchar) {
            return b.d.failHint(.binding, "function {s} needs a field name as a string literal: {s}", .{ name, b.spanText(key.span) }, "write s['field'] or s.field", .{});
        }
        return b.fieldOf(operand, key.kind.constant.varchar, span);
    }

    /// `operand.name`: the struct's field, as a call of `struct_extract`
    /// (design D4 of structs).
    fn fieldOf(b: *Binder, operand: *const bound.Expr, name: []const u8, span: ast.Span) Error!*const bound.Expr {
        if (operand.type != .@"struct") {
            return b.d.fail(.type, "{f} has no fields: {s}", .{ operand.type, b.spanText(span) });
        }
        const st = operand.type.@"struct";
        const index = st.find(name) orelse {
            var names: std.ArrayList(u8) = .empty;
            for (st.fields, 0..) |f, i| {
                if (i > 0) try names.appendSlice(b.arena, ", ");
                try names.appendSlice(b.arena, f.name);
            }
            return b.d.failHint(.binding, "struct {f} has no field \"{s}\"", .{ operand.type, name }, "its fields are {s}", .{names.items});
        };
        const args = try b.arena.alloc(*const bound.Expr, 2);
        args[0] = operand;
        args[1] = try b.constant(.bigint, .{ .int = index }, span);
        return b.newExpr(.{ .type = st.fields[index].type, .span = span, .kind = .{ .call = .{ .function = .struct_extract, .args = args } } });
    }

    /// A column reference, or a shorter column reference followed by
    /// struct fields (design D4 of structs): `a.b.c` is a column if one
    /// is so named, else the longest prefix that names a column and the
    /// rest as fields. When nothing resolves, the error of the whole
    /// reference stands.
    fn columnOrField(b: *Binder, c: ast.ColumnRef, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        return b.columnRef(c, scope, span) catch |err| {
            if (err != error.Sql or c.qualifier == null) return err;
            const saved = b.d.*;
            var parts: [4]ast.Name = undefined;
            var n: usize = 0;
            for ([_]?ast.Name{ c.catalog, c.schema, c.qualifier }) |part| if (part) |x| {
                parts[n] = x;
                n += 1;
            };
            parts[n] = c.name;
            n += 1;
            var k = n - 1;
            while (k >= 1) : (k -= 1) {
                const prefix: ast.ColumnRef = switch (k) {
                    1 => .{ .qualifier = null, .name = parts[0] },
                    2 => .{ .qualifier = parts[0], .name = parts[1] },
                    else => .{ .schema = parts[0], .qualifier = parts[1], .name = parts[2] },
                };
                const prefix_span = parts[0].span.join(parts[k - 1].span);
                if (b.columnRef(prefix, scope, prefix_span)) |e| {
                    if (e.type == .@"struct" or e.type == .map) {
                        var cur = e;
                        for (parts[k..n]) |part| cur = try b.fieldOf(cur, part.value, parts[0].span.join(part.span));
                        return cur;
                    }
                } else |e2| if (e2 != error.Sql) return e2;
            }
            b.d.* = saved;
            return error.Sql;
        };
    }

    fn compare(b: *Binder, op: bound.CompareOp, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        var left = try b.adaptTo(left_in, if (right_in.untyped) .varchar else right_in.type);
        var right = try b.adaptTo(right_in, left.type);
        const common = (try b.commonType(left.type, right.type)) orelse
            return b.d.failHint(.type, "cannot compare {f} and {f}", .{ left.type, right.type }, "convert one side with CAST, e.g. CAST({s} AS {f})", .{ b.spanText(right.span), left.type });
        const t: SqlType = if (common == .null) .boolean else common;
        left = try b.coerce(left, t);
        right = try b.coerce(right, t);
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .compare = .{ .op = op, .left = left, .right = right } } });
    }

    fn logic(b: *Binder, is_and: bool, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        const left = try b.booleanOperand(left_in);
        const right = try b.booleanOperand(right_in);
        if (left.type != .boolean or right.type != .boolean) {
            return b.d.fail(.type, "{s} needs BOOLEAN operands, not {f} and {f}", .{ if (is_and) "AND" else "OR", left.type, right.type });
        }
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .logic = .{ .is_and = is_and, .left = left, .right = right } } });
    }

    fn concat(b: *Binder, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        if (left_in.type == .@"struct" or right_in.type == .@"struct" or left_in.type == .map or right_in.type == .map) {
            const st = if (left_in.type == .@"struct" or left_in.type == .map) left_in else right_in;
            return b.d.failHint(.type, "operator || cannot concatenate {f} values: {s}", .{ st.type, b.spanText(span) }, "cast the value to VARCHAR", .{});
        }
        // Two lists (a NULL next to one counts as one): `list_concat`,
        // NULL when either is (design D2 of list-functions).
        if (left_in.type.isListLike() or right_in.type.isListLike()) {
            const nullish = struct {
                fn f(e: *const bound.Expr) bool {
                    return e.type.isListLike() or (e.type == .null and e.kind == .constant);
                }
            }.f;
            if (!nullish(left_in) or !nullish(right_in)) {
                const list = if (left_in.type.isListLike()) left_in else right_in;
                const other = if (left_in.type.isListLike()) right_in else left_in;
                return b.d.failHint(.type, "operator || cannot concatenate {f} and {s}: {s}", .{ list.type, if (other.untyped) "a string literal" else try std.fmt.allocPrint(b.arena, "{f}", .{other.type}), b.spanText(span) }, "use list_append(list, value) or list_prepend(value, list) to add an element", .{});
            }
            const args = try b.arena.alloc(*const bound.Expr, 2);
            args[0] = try b.listArgument(left_in, "||");
            args[1] = try b.listArgument(right_in, "||");
            const t = try b.unify(args, "||");
            for (args) |*a| a.* = try b.coerce(a.*, t);
            return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = .list_concat, .args = args, .option = 1 } } });
        }
        // Two `BYTEA` operands (a literal or NULL next to one counts as
        // one) concatenate their bytes.
        if ((left_in.type == .bytea and bytesOperand(right_in)) or (right_in.type == .bytea and bytesOperand(left_in))) {
            const left = try b.coerce(left_in, .bytea);
            const right = try b.coerce(right_in, .bytea);
            return b.newExpr(.{ .type = .bytea, .span = span, .kind = .{ .concat = .{ .left = left, .right = right } } });
        }
        if (left_in.type != .varchar and right_in.type != .varchar) {
            return b.d.fail(.type, "operator || needs a VARCHAR operand, not {f} and {f}", .{ left_in.type, right_in.type });
        }
        const left = try b.toVarchar(left_in);
        const right = try b.toVarchar(right_in);
        return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .concat = .{ .left = left, .right = right } } });
    }

    fn bytesOperand(e: *const bound.Expr) bool {
        return e.type == .bytea or e.untyped or e.type == .null;
    }

    /// Any value as `VARCHAR` (its value text), for `||`.
    fn toVarchar(b: *Binder, e: *const bound.Expr) Error!*const bound.Expr {
        if (e.untyped or e.type == .null or e.kind == .constant) return b.coerce(e, .varchar);
        if (e.type == .varchar) return e;
        return b.newExpr(.{ .type = .varchar, .span = e.span, .kind = .{ .cast = e } });
    }

    fn caseExpr(b: *Binder, operand: ?*const ast.Expr, whens: []const ast.When, else_ast: ?*const ast.Expr, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const bound_operand = if (operand) |o| try b.expr(o, scope) else null;
        const results = try b.arena.alloc(*const bound.Expr, whens.len + @intFromBool(else_ast != null));
        const conditions = try b.arena.alloc(*const bound.Expr, whens.len);
        for (whens, 0..) |w, i| {
            const c = try b.expr(w.condition, scope);
            if (bound_operand) |o| {
                conditions[i] = try b.compare(.eq, o, c, w.condition.span);
            } else {
                conditions[i] = try b.booleanOperand(c);
                if (conditions[i].type != .boolean) {
                    return b.d.fail(.type, "CASE WHEN condition must be BOOLEAN, not {f}", .{conditions[i].type});
                }
            }
            results[i] = try b.expr(w.result, scope);
        }
        if (else_ast) |e| results[whens.len] = try b.expr(e, scope);
        const t = try b.unify(results, "CASE");
        const out = try b.arena.alloc(bound.When, whens.len);
        for (out, conditions, 0..) |*w, c, i| w.* = .{ .condition = c, .result = try b.coerce(results[i], t) };
        const else_result = if (else_ast != null) try b.coerce(results[whens.len], t) else null;
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .case = .{ .whens = out, .else_result = else_result } } });
    }

    fn explicitCast(b: *Binder, operand: *const bound.Expr, target: SqlType, span: ast.Span) Error!*const bound.Expr {
        if (!types.value.castable(operand.type, target)) {
            return b.d.fail(.type, "cannot cast {f} to {f}: {s}", .{ operand.type, target, b.spanText(span) });
        }
        if (operand.untyped or operand.type == .null) {
            const e = try b.coerce(operand, target);
            return b.newExpr(.{ .type = target, .span = span, .kind = e.kind });
        }
        if (operand.type.eql(target)) return operand;
        return b.newExpr(.{ .type = target, .span = span, .kind = .{ .cast = operand } });
    }

    fn call(b: *Binder, c: AstCall, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const name = c.name;
        const args_ast = c.args;
        const star = c.star;
        const fname = name.value;
        for (functions.later_names) |a| {
            if (std.ascii.eqlIgnoreCase(fname, a)) return b.d.fail(.binding, "aggregate function {s} is not supported yet", .{fname});
        }
        if (c.over) |over| return b.windowCall(c, over, scope, span);
        if (std.ascii.eqlIgnoreCase(fname, "struct_pack") or std.ascii.eqlIgnoreCase(fname, "row")) return b.structPack(c, scope, span);
        if (c.arg_names.len > 0) return b.d.fail(.binding, "function {s} takes no named arguments: {s}", .{ fname, b.spanText(span) });
        if (std.ascii.eqlIgnoreCase(fname, "struct_extract")) {
            if (c.args.len != 2 or star) return b.d.fail(.binding, "function struct_extract takes 2 arguments", .{});
            const operand = try b.expr(c.args[0], scope);
            if (operand.type != .@"struct") return b.d.fail(.type, "function struct_extract needs a struct, not {f}: {s}", .{ operand.type, b.spanText(c.args[0].span) });
            return b.fieldByText(operand, try b.expr(c.args[1], scope), "struct_extract", span);
        }
        if (std.ascii.eqlIgnoreCase(fname, "unnest")) return b.unnestCall(c, scope, span);
        if (tableFunction(fname)) |kind| {
            return b.d.failHint(.binding, "{s} is a table function: {s}", .{ kind.name(), b.spanText(span) }, "use it in FROM, e.g. SELECT * FROM {s}(1, 3)", .{kind.name()});
        }
        if (windowFunction(fname)) |f| {
            return b.d.failHint(.binding, "window function {s} needs an OVER clause", .{@tagName(f)}, "write {s}(...) OVER (...)", .{fname});
        }
        if (c.nulls != .default) return b.nullsError(c);
        if (builtinAggregate(fname)) |f| return b.aggregateCall(f, c, scope, span);
        if (c.within_group.len > 0) return b.d.fail(.binding, "WITHIN GROUP is only allowed with percentile_cont and percentile_disc: {s}", .{fname});
        if (c.filter != null or c.order_by.len > 0) {
            if (b.env.functions) |registry| {
                if (registry.lookup(fname)) |f| if (f.kind == .aggregate) return b.aggregateCall(.{ .external = f }, c, scope, span);
            }
            return b.d.fail(.binding, "{s} is only allowed with aggregate functions: {s}", .{ if (c.filter != null) "FILTER" else "ORDER BY inside a call", fname });
        }
        // `f` null: folded at bind time.
        // `args`: the kinds of the arguments (the last repeats) of
        // functions checked generically, returning `result`.
        const Known = struct { name: []const u8, f: ?bound.Function, min: usize, max: usize, args: []const ArgKind = &.{}, result: SqlType = .varchar };
        const sig_t: []const ArgKind = &.{.text};
        const sig_tt: []const ArgKind = &.{ .text, .text };
        const sig_ttt: []const ArgKind = &.{ .text, .text, .text };
        const sig_ti: []const ArgKind = &.{ .text, .int };
        const sig_tii: []const ArgKind = &.{ .text, .int, .int };
        const sig_tit: []const ArgKind = &.{ .text, .int, .text };
        const many = std.math.maxInt(usize);
        const known = [_]Known{
            .{ .name = "upper", .f = .upper, .min = 1, .max = 1 },
            .{ .name = "lower", .f = .lower, .min = 1, .max = 1 },
            .{ .name = "length", .f = .length, .min = 1, .max = 1 },
            .{ .name = "coalesce", .f = .coalesce, .min = 1, .max = std.math.maxInt(usize) },
            .{ .name = "nullif", .f = .nullif, .min = 2, .max = 2 },
            .{ .name = "typeof", .f = null, .min = 1, .max = 1 },
            .{ .name = "date_part", .f = .date_part, .min = 2, .max = 2 },
            .{ .name = "date_trunc", .f = .date_trunc, .min = 2, .max = 2 },
            .{ .name = "make_date", .f = .make_date, .min = 3, .max = 3 },
            .{ .name = "make_time", .f = .make_time, .min = 3, .max = 3 },
            .{ .name = "make_timestamp", .f = .make_timestamp, .min = 6, .max = 6 },
            .{ .name = "timezone", .f = .at_time_zone, .min = 2, .max = 2 },
            .{ .name = "make_timestamptz", .f = .make_timestamptz, .min = 6, .max = 7 },
            .{ .name = "now", .f = null, .min = 0, .max = 0 },
            .{ .name = "current_setting", .f = null, .min = 1, .max = 1 },
            .{ .name = "octet_length", .f = .octet_length, .min = 1, .max = 1 },
            .{ .name = "char_length", .f = .length, .min = 1, .max = 1, .args = sig_t, .result = .bigint },
            .{ .name = "character_length", .f = .length, .min = 1, .max = 1, .args = sig_t, .result = .bigint },
            .{ .name = "substring", .f = .substring, .min = 2, .max = 3, .args = sig_tii },
            .{ .name = "substr", .f = .substring, .min = 2, .max = 3, .args = sig_tii },
            .{ .name = "left", .f = .left, .min = 2, .max = 2, .args = sig_ti },
            .{ .name = "right", .f = .right, .min = 2, .max = 2, .args = sig_ti },
            .{ .name = "overlay", .f = .overlay, .min = 3, .max = 4, .args = &.{ .text, .text, .int, .int } },
            .{ .name = "split_part", .f = .split_part, .min = 3, .max = 3, .args = &.{ .text, .text, .int } },
            .{ .name = "strpos", .f = .strpos, .min = 2, .max = 2, .args = sig_tt, .result = .bigint },
            .{ .name = "position", .f = .strpos, .min = 2, .max = 2, .args = sig_tt, .result = .bigint },
            .{ .name = "starts_with", .f = .starts_with, .min = 2, .max = 2, .args = sig_tt, .result = .boolean },
            .{ .name = "ends_with", .f = .ends_with, .min = 2, .max = 2, .args = sig_tt, .result = .boolean },
            .{ .name = "contains", .f = .contains, .min = 2, .max = 2, .args = sig_tt, .result = .boolean },
            .{ .name = "btrim", .f = .btrim, .min = 1, .max = 2, .args = sig_tt },
            .{ .name = "trim", .f = .btrim, .min = 1, .max = 2, .args = sig_tt },
            .{ .name = "ltrim", .f = .ltrim, .min = 1, .max = 2, .args = sig_tt },
            .{ .name = "rtrim", .f = .rtrim, .min = 1, .max = 2, .args = sig_tt },
            .{ .name = "lpad", .f = .lpad, .min = 2, .max = 3, .args = sig_tit },
            .{ .name = "rpad", .f = .rpad, .min = 2, .max = 3, .args = sig_tit },
            .{ .name = "repeat", .f = .repeat, .min = 2, .max = 2, .args = sig_ti },
            .{ .name = "concat", .f = .concat, .min = 1, .max = many, .args = &.{.any} },
            .{ .name = "concat_ws", .f = .concat_ws, .min = 2, .max = many, .args = &.{ .text, .any } },
            .{ .name = "replace", .f = .replace, .min = 3, .max = 3, .args = sig_ttt },
            .{ .name = "translate", .f = .translate, .min = 3, .max = 3, .args = sig_ttt },
            .{ .name = "reverse", .f = .reverse, .min = 1, .max = 1, .args = sig_t },
            .{ .name = "initcap", .f = .initcap, .min = 1, .max = 1, .args = sig_t },
            .{ .name = "ascii", .f = .ascii, .min = 1, .max = 1, .args = sig_t, .result = .bigint },
            .{ .name = "chr", .f = .chr, .min = 1, .max = 1, .args = &.{.int} },
            .{ .name = "abs", .f = .abs, .min = 1, .max = 1 },
            .{ .name = "sign", .f = .sign, .min = 1, .max = 1 },
            .{ .name = "round", .f = .round, .min = 1, .max = 2 },
            .{ .name = "trunc", .f = .trunc, .min = 1, .max = 2 },
            .{ .name = "ceil", .f = .ceil, .min = 1, .max = 1 },
            .{ .name = "ceiling", .f = .ceil, .min = 1, .max = 1 },
            .{ .name = "floor", .f = .floor, .min = 1, .max = 1 },
            .{ .name = "sqrt", .f = .sqrt, .min = 1, .max = 1 },
            .{ .name = "cbrt", .f = .cbrt, .min = 1, .max = 1 },
            .{ .name = "power", .f = .power, .min = 2, .max = 2 },
            .{ .name = "pow", .f = .power, .min = 2, .max = 2 },
            .{ .name = "exp", .f = .exp, .min = 1, .max = 1 },
            .{ .name = "ln", .f = .ln, .min = 1, .max = 1 },
            // One argument: base 10.
            .{ .name = "log", .f = .log, .min = 1, .max = 2 },
            .{ .name = "log10", .f = .log10, .min = 1, .max = 1 },
            .{ .name = "log2", .f = .log2, .min = 1, .max = 1 },
            .{ .name = "pi", .f = null, .min = 0, .max = 0 },
            .{ .name = "degrees", .f = .degrees, .min = 1, .max = 1 },
            .{ .name = "radians", .f = .radians, .min = 1, .max = 1 },
            .{ .name = "sin", .f = .sin, .min = 1, .max = 1 },
            .{ .name = "cos", .f = .cos, .min = 1, .max = 1 },
            .{ .name = "tan", .f = .tan, .min = 1, .max = 1 },
            .{ .name = "cot", .f = .cot, .min = 1, .max = 1 },
            .{ .name = "asin", .f = .asin, .min = 1, .max = 1 },
            .{ .name = "acos", .f = .acos, .min = 1, .max = 1 },
            .{ .name = "atan", .f = .atan, .min = 1, .max = 1 },
            .{ .name = "atan2", .f = .atan2, .min = 2, .max = 2 },
            // `a % b`.
            .{ .name = "mod", .f = null, .min = 2, .max = 2 },
            .{ .name = "greatest", .f = .greatest, .min = 1, .max = many },
            .{ .name = "least", .f = .least, .min = 1, .max = many },
            .{ .name = "date_diff", .f = .date_diff, .min = 3, .max = 3 },
            .{ .name = "datediff", .f = .date_diff, .min = 3, .max = 3 },
            .{ .name = "age", .f = .age, .min = 1, .max = 2 },
            // `x + i`.
            .{ .name = "date_add", .f = null, .min = 2, .max = 2 },
            .{ .name = "last_day", .f = .last_day, .min = 1, .max = 1 },
            .{ .name = "dayname", .f = .dayname, .min = 1, .max = 1 },
            .{ .name = "monthname", .f = .monthname, .min = 1, .max = 1 },
            // `date_part('epoch', x)`.
            .{ .name = "epoch", .f = null, .min = 1, .max = 1 },
            .{ .name = "to_timestamp", .f = .to_timestamp, .min = 1, .max = 1 },
            .{ .name = "make_interval", .f = .make_interval, .min = 0, .max = 7 },
            .{ .name = "regexp_like", .f = .regexp_like, .min = 2, .max = 3, .args = sig_ttt, .result = .boolean },
            .{ .name = "regexp_replace", .f = .regexp_replace, .min = 3, .max = 4, .args = &.{ .text, .text, .text, .text } },
            .{ .name = "regexp_count", .f = .regexp_count, .min = 2, .max = 4, .args = &.{ .text, .text, .int, .text }, .result = .bigint },
            .{ .name = "regexp_substr", .f = .regexp_substr, .min = 2, .max = 6, .args = &.{ .text, .text, .int, .int, .text, .int } },
            .{ .name = "regexp_extract", .f = .regexp_extract, .min = 2, .max = 4, .args = &.{ .text, .text, .int, .text } },
            .{ .name = "list_value", .f = .list_value, .min = 0, .max = many },
            .{ .name = "make_array", .f = .list_value, .min = 0, .max = many },
            .{ .name = "list_extract", .f = .list_extract, .min = 2, .max = 2 },
            .{ .name = "list_slice", .f = .list_slice, .min = 3, .max = 3 },
            .{ .name = "len", .f = .list_length, .min = 1, .max = 1 },
            .{ .name = "cardinality", .f = .list_length, .min = 1, .max = 1 },
            .{ .name = "array_length", .f = .list_length, .min = 1, .max = 2 },
            .{ .name = "list_concat", .f = .list_concat, .min = 1, .max = many },
            .{ .name = "list_cat", .f = .list_concat, .min = 1, .max = many },
            .{ .name = "array_cat", .f = .list_concat, .min = 1, .max = many },
            .{ .name = "array_concat", .f = .list_concat, .min = 1, .max = many },
            .{ .name = "list_append", .f = .list_append, .min = 2, .max = 2 },
            .{ .name = "array_append", .f = .list_append, .min = 2, .max = 2 },
            .{ .name = "array_push_back", .f = .list_append, .min = 2, .max = 2 },
            .{ .name = "list_prepend", .f = .list_prepend, .min = 2, .max = 2 },
            .{ .name = "array_prepend", .f = .list_prepend, .min = 2, .max = 2 },
            .{ .name = "array_push_front", .f = .list_prepend, .min = 2, .max = 2 },
            .{ .name = "list_contains", .f = .list_contains, .min = 2, .max = 2 },
            .{ .name = "array_contains", .f = .list_contains, .min = 2, .max = 2 },
            .{ .name = "list_has", .f = .list_contains, .min = 2, .max = 2 },
            .{ .name = "list_position", .f = .list_position, .min = 2, .max = 2 },
            .{ .name = "array_position", .f = .list_position, .min = 2, .max = 2 },
            .{ .name = "list_indexof", .f = .list_position, .min = 2, .max = 2 },
            .{ .name = "list_has_any", .f = .list_has_any, .min = 2, .max = 2 },
            .{ .name = "array_has_any", .f = .list_has_any, .min = 2, .max = 2 },
            .{ .name = "list_has_all", .f = .list_has_all, .min = 2, .max = 2 },
            .{ .name = "array_has_all", .f = .list_has_all, .min = 2, .max = 2 },
            .{ .name = "list_distinct", .f = .list_distinct, .min = 1, .max = 1 },
            .{ .name = "array_distinct", .f = .list_distinct, .min = 1, .max = 1 },
            .{ .name = "list_unique", .f = .list_unique, .min = 1, .max = 1 },
            .{ .name = "array_unique", .f = .list_unique, .min = 1, .max = 1 },
            .{ .name = "list_sort", .f = .list_sort, .min = 1, .max = 3 },
            .{ .name = "array_sort", .f = .list_sort, .min = 1, .max = 3 },
            .{ .name = "list_reverse_sort", .f = .list_sort, .min = 1, .max = 2 },
            .{ .name = "array_reverse_sort", .f = .list_sort, .min = 1, .max = 2 },
            .{ .name = "list_reverse", .f = .list_reverse, .min = 1, .max = 1 },
            .{ .name = "array_reverse", .f = .list_reverse, .min = 1, .max = 1 },
            .{ .name = "flatten", .f = .flatten, .min = 1, .max = 1 },
            .{ .name = "array_to_string", .f = .array_to_string, .min = 2, .max = 3 },
            .{ .name = "list_to_string", .f = .array_to_string, .min = 2, .max = 3 },
            .{ .name = "string_to_array", .f = .string_to_array, .min = 2, .max = 2 },
            .{ .name = "string_split", .f = .string_to_array, .min = 2, .max = 2 },
            .{ .name = "str_split", .f = .string_to_array, .min = 2, .max = 2 },
            .{ .name = "list_sum", .f = .list_aggregate, .min = 1, .max = 1 },
            .{ .name = "list_min", .f = .list_aggregate, .min = 1, .max = 1 },
            .{ .name = "list_max", .f = .list_aggregate, .min = 1, .max = 1 },
            .{ .name = "list_avg", .f = .list_aggregate, .min = 1, .max = 1 },
            .{ .name = "list_count", .f = .list_aggregate, .min = 1, .max = 1 },
            // Bound before this table is read (`structPack`, field access).
            .{ .name = "struct_pack", .f = .struct_pack, .min = 1, .max = 255 },
            .{ .name = "row", .f = .struct_pack, .min = 1, .max = 255 },
            .{ .name = "struct_extract", .f = .struct_extract, .min = 2, .max = 2 },
            .{ .name = "map", .f = .map_value, .min = 0, .max = 2 },
            .{ .name = "map_from_entries", .f = .map_from_entries, .min = 1, .max = 1 },
            .{ .name = "map_extract_value", .f = .map_extract_value, .min = 2, .max = 2 },
            .{ .name = "map_contains", .f = .map_contains, .min = 2, .max = 2 },
            .{ .name = "map_keys", .f = .map_keys, .min = 1, .max = 1 },
            .{ .name = "map_values", .f = .map_values, .min = 1, .max = 1 },
            .{ .name = "map_entries", .f = .map_entries, .min = 1, .max = 1 },
            .{ .name = "array_value", .f = .list_value, .min = 1, .max = many },
            .{ .name = "array_distance", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "array_inner_product", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "array_dot_product", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "array_negative_inner_product", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "array_negative_dot_product", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "array_cosine_similarity", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "array_cosine_distance", .f = .vector_distance, .min = 2, .max = 2 },
            .{ .name = "version", .f = null, .min = 0, .max = 0 },
        };
        comptime {
            // One list of built-in names: extensions may not take them.
            std.debug.assert(known.len == functions.scalar_names.len);
            for (known, functions.scalar_names) |k, n| std.debug.assert(std.mem.eql(u8, k.name, n));
        }
        const k = for (known) |k| {
            if (std.ascii.eqlIgnoreCase(fname, k.name)) break k;
        } else {
            if (b.env.functions) |registry| {
                if (registry.lookup(fname)) |f| {
                    if (f.kind == .aggregate) return b.aggregateCall(.{ .external = f }, c, scope, span);
                    try b.noQuantifier(c, f.name);
                    return b.externalCall(f, args_ast, star, scope, span);
                }
            }
            return b.d.fail(.binding, "function \"{s}\" does not exist", .{fname});
        };
        try b.noQuantifier(c, k.name);
        if (star or args_ast.len < k.min or args_ast.len > k.max) {
            if (k.min == k.max) return b.d.fail(.binding, "function {s} takes {d} argument{s}", .{ k.name, k.min, if (k.min == 1) "" else "s" });
            if (k.max == k.min + 1) return b.d.fail(.binding, "function {s} takes {d} or {d} arguments", .{ k.name, k.min, k.max });
            if (k.max != std.math.maxInt(usize)) return b.d.fail(.binding, "function {s} takes {d} to {d} arguments", .{ k.name, k.min, k.max });
            return b.d.fail(.binding, "function {s} takes at least {d} argument", .{ k.name, k.min });
        }
        const args = try b.arena.alloc(*const bound.Expr, args_ast.len);
        for (args_ast, args) |a, *o| o.* = try b.expr(a, scope);
        if (k.args.len > 0) return b.checkedCall(k.f.?, k.name, k.args, args, k.result, span);

        const f = k.f orelse {
            // The statement's start (design D5 of time-zones).
            if (std.mem.eql(u8, k.name, "now")) return b.constant(.timestamptz, .{ .int = b.env.now }, span);
            if (std.mem.eql(u8, k.name, "current_setting")) return b.currentSetting(args[0], span);
            if (std.mem.eql(u8, k.name, "pi")) return b.constant(.double, .{ .double = std.math.pi }, span);
            if (std.mem.eql(u8, k.name, "version")) return b.constant(.varchar, .{ .varchar = try std.fmt.allocPrint(b.arena, "scratchdb {s}", .{b.env.version}) }, span);
            if (std.mem.eql(u8, k.name, "mod")) return b.arith(.mod, args[0], args[1], span);
            if (std.mem.eql(u8, k.name, "date_add")) return b.arith(.add, args[0], args[1], span);
            if (std.mem.eql(u8, k.name, "epoch")) {
                const two = try b.arena.alloc(*const bound.Expr, 2);
                two[0] = try b.constant(.varchar, .{ .varchar = "epoch" }, span);
                two[1] = args[0];
                return b.dateFieldCall(.date_part, "epoch", two, span);
            }
            // typeof: the argument's type name, known at bind time.
            const t: SqlType = if (args[0].untyped) .varchar else args[0].type;
            const name_constant = try b.constant(.varchar, .{ .varchar = try std.fmt.allocPrint(b.arena, "{f}", .{t}) }, span);
            if (!hasUnnest(args[0])) return name_constant;
            // A select-list unnest still repeats the row: keep it in the
            // tree, never evaluated past the constant.
            const two = try b.arena.alloc(*const bound.Expr, 2);
            two[0] = name_constant;
            two[1] = try b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .cast = args[0] } });
            return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .call = .{ .function = .coalesce, .args = two } } });
        };
        switch (f) {
            .list_value, .list_extract, .list_slice, .list_length, .list_concat, .list_append, .list_prepend, .list_contains, .list_position, .list_has_any, .list_has_all, .list_distinct, .list_unique, .list_sort, .list_reverse, .flatten, .array_to_string, .string_to_array, .list_aggregate => return b.listCall(f, k.name, args, span),
            .map_value, .map_from_entries, .map_extract_value, .map_contains, .map_keys, .map_values, .map_entries => return b.mapCall(f, k.name, args, span),
            .vector_distance => return b.vectorDistance(k.name, args, span),
            .upper, .lower, .length, .octet_length => {
                // `length` and `octet_length` also count the bytes of a `BYTEA`.
                const bytes = (f == .length or f == .octet_length) and args[0].type == .bytea;
                if (args[0].type != .varchar and args[0].type != .null and !bytes) {
                    return b.d.fail(.type, "function {s} needs a VARCHAR argument, not {f}", .{ k.name, args[0].type });
                }
                if (!bytes) args[0] = try b.coerce(args[0], .varchar);
                const result: SqlType = if (f == .length or f == .octet_length) .bigint else .varchar;
                return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .coalesce, .nullif => {
                const t = try b.unify(args, k.name);
                for (args) |*a| a.* = try b.coerce(a.*, t);
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .date_part, .date_trunc => return b.dateFieldCall(f, k.name, args, span),
            .greatest, .least => {
                const t = try b.unify(args, k.name);
                for (args) |*a| a.* = try b.coerce(a.*, t);
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .abs, .sign, .round, .trunc, .ceil, .floor => return b.roundingCall(f, k.name, args, span),
            .date_diff, .age, .last_day, .dayname, .monthname, .to_timestamp, .make_interval => return b.dateLibraryCall(f, k.name, args, span),
            .sqrt, .cbrt, .power, .exp, .ln, .log, .log10, .log2, .degrees, .radians, .sin, .cos, .tan, .cot, .asin, .acos, .atan, .atan2 => {
                for (args) |*a| a.* = try b.coerce(try b.numericArgument(a.*, k.name, .double), .double);
                // `log(x)` is base 10.
                const g: bound.Function = if (f == .log and args.len == 1) .log10 else f;
                return b.newExpr(.{ .type = .double, .span = span, .kind = .{ .call = .{ .function = g, .args = args } } });
            },
            else => return b.d.fail(.internal, "function {s} has no binding", .{k.name}),
            .at_time_zone => return b.atTimeZone(args[1], args[0], "timezone", span),
            .make_date, .make_time, .make_timestamp, .make_timestamptz => {
                // Integers as BIGINT; the second keeps its decimal digits or
                // is a DOUBLE.
                const has_second = f != .make_date;
                const numbers = if (f == .make_timestamptz) args[0..6] else args;
                for (numbers, 0..) |*a, i| {
                    const second = has_second and i == numbers.len - 1;
                    if (a.*.untyped) a.* = try b.adaptTo(a.*, if (second) types.sql_type.decimal(38, 0) else .bigint);
                    if (a.*.type == .null) a.* = try b.coerce(a.*, .bigint);
                    const t = a.*.type;
                    const ok = if (second) t.family() == .numeric and t != .added else t.isInteger();
                    if (!ok) return b.d.fail(.type, "function {s} needs {s} arguments, not {f}", .{ k.name, if (second) "numeric" else "integer", t });
                    const target: SqlType = if (t.isInteger()) .bigint else if (t == .decimal) t else .double;
                    a.* = try b.coerce(a.*, target);
                }
                if (f == .make_timestamptz) return b.makeTimestampTz(args, span);
                const result: SqlType = switch (f) {
                    .make_date => .date,
                    .make_time => .time,
                    else => .timestamp,
                };
                return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
        }
    }

    /// The list type `element[]`, interned (design D5 of binary-lists-lz4).
    fn listOf(b: *Binder, element: SqlType) Error!SqlType {
        return types.registry.listOf(b.env.lists, b.arena, element);
    }

    /// The common type of two types, list types with a new element type
    /// interned (design D2 of list-values).
    fn commonType(b: *Binder, x: SqlType, y: SqlType) Error!?SqlType {
        return types.registry.commonType(b.env.lists, b.arena, x, y);
    }

    /// A list argument of `name`: NULL as `NULL[]`, anything else that is
    /// no list a `type` error.
    fn listArgument(b: *Binder, a: *const bound.Expr, name: []const u8) Error!*const bound.Expr {
        if (a.type == .null and !a.untyped) return b.coerce(a, try b.listOf(.null));
        // An array as the list it holds (design D5 of fixed-size-arrays).
        if (a.type == .array) return b.newExpr(.{ .type = try b.listOf(a.type.array.element), .span = a.span, .kind = .{ .cast = a } });
        if (a.type != .list or a.untyped) {
            return b.d.fail(.type, "function {s} needs a list argument, not {f}: {s}", .{ name, if (a.untyped) SqlType.varchar else a.type, b.spanText(a.span) });
        }
        return a;
    }

    /// An integer argument of `name` as `BIGINT`.
    fn bigintArgument(b: *Binder, a_in: *const bound.Expr, name: []const u8, what: []const u8) Error!*const bound.Expr {
        var a = a_in;
        if (a.untyped) a = try b.adaptTo(a, .bigint);
        if (a.type == .null) return b.coerce(a, .bigint);
        if (!a.type.isInteger()) return b.d.fail(.type, "function {s} needs an integer {s}, not {f}: {s}", .{ name, what, a.type, b.spanText(a.span) });
        return b.coerce(a, .bigint);
    }

    /// List literals, element access, slices and lengths (design D1, D5
    /// and D6 of list-values).
    /// `unnest(l)` in a select list (design D3 of unnest-and-series): a
    /// placeholder of the element type, numbered in the level's order,
    /// replaced by `assembleUnnest`.
    fn unnestCall(b: *Binder, c: AstCall, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const counter = switch (b.srf) {
            .collect => |n| n,
            .nested => return b.d.fail(.binding, "unnest cannot be nested in unnest: {s}", .{b.spanText(span)}),
            .forbidden => return b.unnestAt(span),
        };
        if (b.agg == .nested or b.win == .nested or b.win == .in_aggregate) {
            return b.d.fail(.binding, "unnest is not allowed in the arguments of an aggregate or window function: {s}", .{b.spanText(span)});
        }
        try b.noQuantifier(c, "unnest");
        if (c.nulls != .default) return b.nullsError(c);
        if (c.star or c.args.len != 1) return b.d.fail(.binding, "function unnest takes 1 argument in a select list; in FROM it takes several: {s}", .{b.spanText(span)});
        if (c.filter != null or c.order_by.len > 0 or c.within_group.len > 0) {
            return b.d.fail(.binding, "unnest is not an aggregate function: {s}", .{b.spanText(span)});
        }
        if (counter.* > std.math.maxInt(u8)) return b.d.fail(.binding, "a select list has more than {d} unnest calls", .{std.math.maxInt(u8) + 1});
        b.srf = .nested;
        defer b.srf = .{ .collect = counter };
        const args = try b.arena.alloc(*const bound.Expr, 1);
        args[0] = try b.listArgument(try b.expr(c.args[0], scope), "unnest");
        const index: u8 = @intCast(counter.*);
        counter.* += 1;
        return b.newExpr(.{ .type = args[0].type.list.*, .span = span, .kind = .{ .call = .{ .function = .unnest, .args = args, .option = index } } });
    }

    fn unnestAt(b: *Binder, span: ast.Span) Error {
        return b.d.failHint(.binding, "unnest is only allowed in a select list and in FROM: {s}", .{b.spanText(span)}, "unnest in FROM, e.g. FROM unnest(l) AS u(x), joins each element to its row", .{});
    }

    fn unnestHere(b: *Binder, clause: []const u8) Error {
        return b.d.fail(.binding, "unnest is not allowed in {s}", .{clause});
    }

    /// The expansion of a level with `count` select-list `unnest` calls:
    /// their lists, then the level columns the projections use, which the
    /// projections are rewritten onto (design D3 of unnest-and-series).
    fn assembleUnnest(b: *Binder, projections: []*const bound.Expr, count: u32) Error!*const bound.Unnest {
        const lists = try b.arena.alloc(?*const bound.Expr, count);
        @memset(lists, null);
        var used: std.AutoArrayHashMapUnmanaged(u32, SqlType) = .empty;
        var parts: UnnestParts = .{ .lists = lists, .columns = &used, .arena = b.arena };
        for (projections) |p| parts.visit(p);
        if (parts.failed) return error.OutOfMemory;
        const inputs = try b.arena.alloc(*const bound.Expr, count + used.count());
        for (inputs[0..count], lists) |*in, l| in.* = l orelse return b.d.fail(.internal, "an unnest call of the select list was lost", .{});
        var width: u32 = 0;
        for (used.keys()) |c| width = @max(width, c + 1);
        const map = try b.arena.alloc(u32, width);
        @memset(map, 0);
        for (used.keys(), used.values(), 0..) |c, t, i| {
            inputs[count + i] = try b.newExpr(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = c } });
            map[c] = count + @as(u32, @intCast(i));
        }
        const m: decorrelate.Map = .{ .columns = map, .domain = 0, .keep_params = true, .unnest = true };
        for (projections) |*p| p.* = try decorrelate.mapExpr(b.arena, p.*, &m);
        const out = try b.arena.create(bound.Unnest);
        out.* = .{ .inputs = inputs, .lists = count };
        return out;
    }

    /// A table function in `FROM` (design D1 of unnest-and-series): a level
    /// over a `.generate` source. Its arguments may reference the items
    /// before it (implicitly LATERAL, as in PostgreSQL and DuckDB) and
    /// queries further out.
    fn generateLevel(b: *Binder, kind: bound.Generate.Kind, f: @FieldType(@FieldType(ast.TableRef, "kind"), "function"), frame: Frame) Error!BoundSubquery {
        const depth = b.frames.items.len;
        try b.frames.append(b.arena, frame);
        defer b.frames.shrinkRetainingCapacity(depth);
        const saved = .{ b.agg, b.win, b.srf };
        defer {
            b.agg = saved[0];
            b.win = saved[1];
            b.srf = saved[2];
        }
        b.agg = .{ .forbidden = "FROM" };
        b.win = .{ .forbidden = "FROM" };
        b.srf = .forbidden;
        const empty: Scope = .{ .columns = &.{}, .has_from = false };
        const name = kind.name();
        const args = try b.arena.alloc(*const bound.Expr, f.args.len);
        for (f.args, args) |a, *o| o.* = try b.expr(a, empty);
        var column_types: std.ArrayList(SqlType) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var series_args = args;
        switch (kind) {
            .unnest => {
                if (args.len == 0) return b.d.fail(.binding, "function unnest takes at least 1 argument", .{});
                for (args) |*a| {
                    a.* = try b.listArgument(a.*, name);
                    try column_types.append(b.arena, a.*.type.list.*);
                    try names.append(b.arena, name);
                }
            },
            .generate_series, .range => {
                if (args.len == 0 or args.len > 3) return b.d.fail(.binding, "function {s} takes 1 to 3 arguments: {s}(stop), {s}(start, stop) or {s}(start, stop, step)", .{ name, name, name, name });
                const t = try b.seriesType(name, args);
                // (stop) is (0, stop); integers step by 1 by default.
                series_args = try b.arena.alloc(*const bound.Expr, 3);
                const zero = try b.constant(.bigint, .{ .int = 0 }, f.name.span);
                const one = try b.constant(.bigint, .{ .int = 1 }, f.name.span);
                switch (args.len) {
                    1 => series_args[0..3].* = .{ zero, args[0], one },
                    2 => series_args[0..3].* = .{ args[0], args[1], one },
                    else => series_args[0..3].* = .{ args[0], args[1], args[2] },
                }
                if (t == .bigint) {
                    for (series_args) |*a| a.* = try b.seriesInteger(a.*, name);
                } else {
                    for (series_args[0..2]) |*a| a.* = try b.coerce(a.*, t);
                    series_args[2] = try b.coerce(series_args[2], .interval);
                }
                try column_types.append(b.arena, t);
                try names.append(b.arena, name);
            },
        }
        if (f.ordinality) {
            try column_types.append(b.arena, .bigint);
            try names.append(b.arena, "ordinality");
        }
        const g = try b.arena.create(bound.Generate);
        g.* = .{ .kind = kind, .args = series_args, .ordinality = f.ordinality };
        const projections = try b.arena.alloc(*const bound.Expr, column_types.items.len);
        const columns = try b.arena.alloc(bound.Column, column_types.items.len);
        for (projections, columns, column_types.items, names.items, 0..) |*p, *c, t, n, i| {
            p.* = try b.newExpr(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
            c.* = .{ .name = n, .type = t };
        }
        const q = try b.arena.create(bound.Query);
        q.* = .{ .source = .{ .generate = g }, .source_types = column_types.items, .filter = null, .projections = projections, .columns = columns };
        return .{ .query = q, .params = b.frames.items[depth].params.items };
    }

    /// The type of a series: `BIGINT` for integers, else `TIMESTAMP` or
    /// `TIMESTAMP WITH TIME ZONE` (a `DATE` as `TIMESTAMP`), which need
    /// an `INTERVAL` step.
    fn seriesType(b: *Binder, name: []const u8, args: []const *const bound.Expr) Error!SqlType {
        const bounds = args[0..@min(args.len, 2)];
        var temporal: ?SqlType = null;
        for (bounds) |a| {
            if (a.untyped or a.type == .null) continue;
            const t: SqlType = switch (a.type.base()) {
                .tinyint, .smallint, .integer, .bigint => .bigint,
                .date, .timestamp => .timestamp,
                .timestamptz => .timestamptz,
                else => return b.d.fail(.type, "function {s} needs integers or timestamps, not {f}: {s}", .{ name, a.type, b.spanText(a.span) }),
            };
            if (temporal) |prev| {
                if (!prev.eql(t)) return b.d.fail(.type, "function {s} needs start and stop of one kind, not {f} and {f}", .{ name, prev, t });
            } else temporal = t;
        }
        const t = temporal orelse .bigint;
        if (t != .bigint) {
            if (args.len != 3) return b.d.fail(.binding, "function {s} over timestamps needs a step, e.g. INTERVAL 1 DAY", .{name});
            const step = args[2];
            if (!step.untyped and step.type != .null and step.type != .interval) return b.d.fail(.type, "function {s} over timestamps needs an INTERVAL step, not {f}", .{ name, step.type });
        } else if (args.len == 3 and !args[2].untyped and args[2].type == .interval) {
            return b.d.fail(.type, "function {s} over integers needs an integer step, not INTERVAL", .{name});
        }
        return t;
    }

    fn seriesInteger(b: *Binder, a_in: *const bound.Expr, name: []const u8) Error!*const bound.Expr {
        var a = a_in;
        if (a.untyped) a = try b.adaptTo(a, .bigint);
        if (a.type == .null) return b.coerce(a, .bigint);
        if (!a.type.isInteger()) return b.d.fail(.type, "function {s} needs integers or timestamps, not {f}: {s}", .{ name, a.type, b.spanText(a.span) });
        return b.coerce(a, .bigint);
    }

    /// A map argument of `name`: NULL as `MAP(NULL, NULL)`, anything
    /// else that is no map a `type` error.
    fn mapArgument(b: *Binder, a: *const bound.Expr, name: []const u8) Error!*const bound.Expr {
        if (a.type == .null and !a.untyped) return b.coerce(a, try types.registry.mapOf(b.env.lists, b.arena, .null, .null));
        if (a.type != .map or a.untyped) {
            return b.d.fail(.type, "function {s} needs a map argument, not {f}: {s}", .{ name, if (a.untyped) SqlType.varchar else a.type, b.spanText(a.span) });
        }
        return a;
    }

    /// `m[k]`, `map_extract_value` and `map_contains` (design D5 of
    /// maps): the key and the map's keys combine to one type, the map
    /// converted when its keys need it.
    fn mapLookup(b: *Binder, f: bound.Function, name: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        args[0] = try b.mapArgument(args[0], name);
        const m = args[0].type.map;
        var x = args[1];
        if (x.untyped and m.key != .null) x = try b.adaptTo(x, m.key);
        if (x.untyped) x = try b.coerce(x, .varchar);
        const common = (try b.commonType(m.key, x.type)) orelse
            return b.d.failHint(.type, "function {s} cannot look up a {f} key in a {f}", .{ name, x.type, args[0].type }, "convert the key with CAST", .{});
        if (!common.eql(m.key)) args[0] = try b.coerce(args[0], try types.registry.mapOf(b.env.lists, b.arena, common, m.value));
        args[1] = try b.coerce(x, common);
        const t: SqlType = if (f == .map_contains) .boolean else m.value;
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
    }

    /// The distance functions (design D6 of fixed-size-arrays): two
    /// arrays of one size with numeric elements, a list taking the other
    /// argument's array type; both become `REAL[n]` when both are, else
    /// `DOUBLE[n]`.
    fn vectorDistance(b: *Binder, name: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        const metric: bound.VectorMetric = if (std.mem.eql(u8, name, "array_distance"))
            .distance
        else if (std.mem.endsWith(u8, name, "negative_inner_product") or std.mem.endsWith(u8, name, "negative_dot_product"))
            .negative_inner_product
        else if (std.mem.endsWith(u8, name, "inner_product") or std.mem.endsWith(u8, name, "dot_product"))
            .inner_product
        else if (std.mem.endsWith(u8, name, "similarity"))
            .cosine_similarity
        else
            .cosine_distance;
        const array_index: ?usize = if (args[0].type == .array) 0 else if (args[1].type == .array) 1 else null;
        const ai = array_index orelse {
            const shown = if (args[0].type.isListLike()) args[0] else args[1];
            return b.d.failHint(.type, "function {s} needs arrays of numbers, not {f} and {f}: {s}", .{ name, if (args[0].untyped) SqlType.varchar else args[0].type, if (args[1].untyped) SqlType.varchar else args[1].type, b.spanText(span) }, "cast one argument to an array type, e.g. CAST({s} AS REAL[n])", .{b.spanText(shown.span)});
        };
        const at = args[ai].type.array;
        const other = args[1 - ai];
        // A list (or list text, or NULL) takes the array's type.
        if (other.type != .array) {
            if (!(other.type.isListLike() or other.type == .null or other.untyped)) {
                return b.d.fail(.type, "function {s} needs two arrays, not {f} and {f}", .{ name, args[ai].type, other.type });
            }
            if (other.untyped or other.type == .null) {
                args[1 - ai] = try b.coerce(other, args[ai].type);
            } else {
                if (!types.value.castable(other.type, args[ai].type)) return b.d.fail(.type, "function {s} cannot convert {f} to {f}", .{ name, other.type, args[ai].type });
                args[1 - ai] = try b.newExpr(.{ .type = args[ai].type, .span = other.span, .kind = .{ .cast = other } });
            }
        } else if (other.type.array.size != at.size) {
            return b.d.fail(.type, "function {s} needs arrays of one size, not {f} and {f}", .{ name, args[ai].type, other.type });
        }
        for (args) |a| {
            const e = a.type.array.element;
            if (e.family() != .numeric or e == .added) return b.d.fail(.type, "function {s} needs arrays of numbers, not {f}", .{ name, a.type });
        }
        const element: SqlType = if (args[0].type.array.element == .real and args[1].type.array.element == .real) .real else .double;
        const target = try b.arrayOf(element, at.size, span);
        for (args) |*a| {
            if (!a.*.type.eql(target)) a.* = try b.newExpr(.{ .type = target, .span = a.*.span, .kind = .{ .cast = a.* } });
        }
        return b.newExpr(.{ .type = element, .span = span, .kind = .{ .call = .{ .function = .vector_distance, .args = args, .option = @backingInt(metric) } } });
    }

    /// The map functions (design D3 and D5 of maps).
    fn mapCall(b: *Binder, f: bound.Function, name: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        switch (f) {
            .map_value => {
                if (args.len == 1) return b.d.fail(.binding, "function map takes 0 or 2 arguments", .{});
                if (args.len == 0) {
                    const t = try types.registry.mapOf(b.env.lists, b.arena, .null, .null);
                    return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
                }
                for (args) |*a| a.* = try b.listArgument(a.*, name);
                const t = try types.registry.mapOf(b.env.lists, b.arena, args[0].type.list.*, args[1].type.list.*);
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .map_from_entries => {
                const a = try b.listArgument(args[0], name);
                const element = a.type.list.*;
                if (element == .null) {
                    const t = try types.registry.mapOf(b.env.lists, b.arena, .null, .null);
                    return b.constant(t, .null, span);
                }
                if (element != .@"struct" or element.@"struct".fields.len != 2) {
                    return b.d.fail(.type, "function {s} needs a list of structs with two fields, not {f}: {s}", .{ name, a.type, b.spanText(a.span) });
                }
                const fields = element.@"struct".fields;
                const t = try types.registry.mapOf(b.env.lists, b.arena, fields[0].type, fields[1].type);
                args[0] = a;
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .map_extract_value, .map_contains => return b.mapLookup(f, name, args, span),
            .map_keys, .map_values, .map_entries => {
                args[0] = try b.mapArgument(args[0], name);
                const m = args[0].type.map;
                const t = try b.listOf(switch (f) {
                    .map_keys => m.key,
                    .map_values => m.value,
                    else => m.entry,
                });
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            else => return b.d.fail(.internal, "function {s} is no map function", .{name}),
        }
    }

    fn listCall(b: *Binder, f: bound.Function, name: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        switch (f) {
            .list_value => {
                const element: SqlType = if (args.len == 0) .null else try b.unify(args, "list");
                for (args) |*a| a.* = try b.coerce(a.*, element);
                // `array_value(...)`: an array of the arguments (design D5
                // of fixed-size-arrays).
                const t = if (std.mem.eql(u8, name, "array_value")) try b.arrayOf(element, @intCast(@min(args.len, std.math.maxInt(u32))), span) else try b.listOf(element);
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_extract => {
                // `s['name']`: a struct's field (design D4 of structs).
                if (args[0].type == .@"struct") return b.fieldByText(args[0], args[1], name, span);
                if (args[0].type == .map) return b.mapLookup(.map_extract_value, name, args, span);
                args[0] = try b.listArgument(args[0], name);
                args[1] = try b.bigintArgument(args[1], name, "position");
                return b.newExpr(.{ .type = args[0].type.list.*, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_slice => {
                args[0] = try b.listArgument(args[0], name);
                args[1] = try b.bigintArgument(args[1], name, "bound");
                args[2] = try b.bigintArgument(args[2], name, "bound");
                return b.newExpr(.{ .type = args[0].type, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_length => {
                // `cardinality(m)`: a map's entries (design D5 of maps).
                if (args[0].type == .map and std.mem.eql(u8, name, "cardinality")) return b.newExpr(.{ .type = .bigint, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
                args[0] = try b.listArgument(args[0], name);
                if (args.len > 1) args[1] = try b.bigintArgument(args[1], name, "dimension");
                return b.newExpr(.{ .type = .bigint, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_concat => {
                for (args) |*a| a.* = try b.listArgument(a.*, name);
                const t = try b.unify(args, name);
                for (args) |*a| a.* = try b.coerce(a.*, t);
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_append, .list_prepend, .list_contains, .list_position => {
                // The list and the value combine to one element type.
                const li: usize = if (f == .list_prepend) 1 else 0;
                const xi = 1 - li;
                args[li] = try b.listArgument(args[li], name);
                const elem = args[li].type.list.*;
                var x = args[xi];
                if (x.untyped and elem != .null) x = try b.adaptTo(x, elem);
                if (x.untyped) x = try b.coerce(x, .varchar);
                const common = (try b.commonType(elem, x.type)) orelse
                    return b.d.failHint(.type, "function {s} cannot combine a {f} list with a {f} value", .{ name, args[li].type, x.type }, "convert one of them with CAST", .{});
                args[li] = try b.coerce(args[li], try b.listOf(common));
                args[xi] = try b.coerce(x, common);
                const t: SqlType = switch (f) {
                    .list_contains => .boolean,
                    .list_position => .bigint,
                    else => args[li].type,
                };
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_has_any, .list_has_all => {
                for (args) |*a| a.* = try b.listArgument(a.*, name);
                const t = try b.unify(args, name);
                for (args) |*a| a.* = try b.coerce(a.*, t);
                return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_distinct, .list_reverse, .list_unique => {
                args[0] = try b.listArgument(args[0], name);
                const t: SqlType = if (f == .list_unique) .bigint else args[0].type;
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_sort => {
                args[0] = try b.listArgument(args[0], name);
                // Constant words; NULLs as ORDER BY puts them by default.
                const reverse = std.ascii.endsWithIgnoreCase(name, "reverse_sort");
                var descending = reverse;
                var nulls: ?bool = null;
                for (args[1..], 1..) |a, i| {
                    const word = try b.sortWord(a, name);
                    if (i == 1 and !reverse) {
                        if (std.ascii.eqlIgnoreCase(word, "asc")) descending = false else if (std.ascii.eqlIgnoreCase(word, "desc")) descending = true else return b.d.fail(.binding, "function {s} takes 'ASC' or 'DESC' as its second argument, not '{s}'", .{ name, word });
                    } else {
                        if (std.ascii.eqlIgnoreCase(word, "nulls first")) nulls = true else if (std.ascii.eqlIgnoreCase(word, "nulls last")) nulls = false else return b.d.fail(.binding, "function {s} takes 'NULLS FIRST' or 'NULLS LAST', not '{s}'", .{ name, word });
                    }
                }
                const nulls_first = nulls orelse descending;
                const option: u8 = @as(u8, @intFromBool(descending)) | (@as(u8, @intFromBool(nulls_first)) << 1);
                return b.newExpr(.{ .type = args[0].type, .span = span, .kind = .{ .call = .{ .function = f, .args = args[0..1], .option = option } } });
            },
            .flatten => {
                args[0] = try b.listArgument(args[0], name);
                const elem = args[0].type.list.*;
                if (elem == .null) return b.newExpr(.{ .type = args[0].type, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
                if (elem != .list) return b.d.fail(.type, "function {s} needs a list of lists, not {f}", .{ name, args[0].type });
                return b.newExpr(.{ .type = elem, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .array_to_string => {
                args[0] = try b.listArgument(args[0], name);
                for (args[1..]) |*a| a.* = try b.varcharArgument(a.*, name);
                return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .string_to_array => {
                for (args) |*a| a.* = try b.varcharArgument(a.*, name);
                return b.newExpr(.{ .type = try b.listOf(.varchar), .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .list_aggregate => return b.listAggregate(name, args, span),
            else => return b.d.fail(.internal, "function {s} is no list function", .{name}),
        }
    }

    fn varcharArgument(b: *Binder, a: *const bound.Expr, name: []const u8) Error!*const bound.Expr {
        if (a.type != .varchar and a.type != .null) return b.d.fail(.type, "function {s} needs a VARCHAR argument, not {f}: {s}", .{ name, a.type, b.spanText(a.span) });
        return b.coerce(a, .varchar);
    }

    /// A constant word of `list_sort` (`'DESC'`, `'NULLS FIRST'`).
    fn sortWord(b: *Binder, a: *const bound.Expr, name: []const u8) Error![]const u8 {
        if (a.kind == .constant and a.kind.constant == .varchar) return std.mem.trim(u8, a.kind.constant.varchar, " ");
        return b.d.fail(.binding, "function {s} takes its order as a string literal: {s}", .{ name, b.spanText(a.span) });
    }

    /// `list_sum`, `list_min`, `list_max`, `list_avg`, `list_count`: the
    /// aggregate over the list's elements, typed as the aggregate is
    /// (design D4 of list-functions).
    fn listAggregate(b: *Binder, name: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        args[0] = try b.listArgument(args[0], name);
        var elem = args[0].type.list.*;
        const which = name["list_".len..];
        const agg: std.meta.Tag(bound.AggregateFunction) = if (std.mem.eql(u8, which, "sum")) .sum else if (std.mem.eql(u8, which, "avg")) .avg else if (std.mem.eql(u8, which, "min")) .min else if (std.mem.eql(u8, which, "max")) .max else .count;
        var result: SqlType = undefined;
        switch (agg) {
            .count => result = .bigint,
            .min, .max => result = elem,
            .sum, .avg => {
                if (elem == .null) elem = .bigint;
                if (elem == .interval) {
                    result = .interval;
                } else {
                    if (elem.family() != .numeric or elem == .added) return b.d.fail(.type, "function {s} needs a list of numbers, not {f}", .{ name, args[0].type });
                    if (elem == .tinyint or elem == .smallint) elem = .integer;
                    if (elem == .real) elem = .double;
                    if (elem == .integer and agg == .avg) elem = .bigint;
                    result = if (agg == .avg) .double else switch (elem) {
                        .integer => .bigint,
                        .bigint => types.sql_type.decimal(types.sql_type.max_decimal_precision, 0),
                        .decimal => |d| types.sql_type.decimal(types.sql_type.max_decimal_precision, d.scale),
                        else => .double,
                    };
                }
                args[0] = try b.coerce(args[0], try b.listOf(elem));
            },
            else => unreachable,
        }
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = .list_aggregate, .args = args, .option = @backingInt(agg) } } });
    }

    /// A `DATE`, `TIMESTAMP` or `TIMESTAMP WITH TIME ZONE` argument as a
    /// timestamp (a `DATE` as its midnight; quoted literals and NULL as
    /// `TIMESTAMP`).
    fn timestampArgument(b: *Binder, a_in: *const bound.Expr, name: []const u8) Error!*const bound.Expr {
        var a = a_in;
        if (a.untyped or a.type == .null or a.type == .date) a = try b.coerce(a, .timestamp);
        if (a.type != .timestamp and a.type != .timestamptz) {
            return b.d.fail(.type, "function {s} needs a DATE, TIMESTAMP or TIMESTAMP WITH TIME ZONE argument, not {f}", .{ name, a.type });
        }
        return a;
    }

    /// The date functions of date-time-library (query-execution spec,
    /// "Date differences and ages", "Days and month names", "Epoch
    /// conversions and interval construction").
    fn dateLibraryCall(b: *Binder, f: bound.Function, name: []const u8, args_in: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        var args = args_in;
        var option: u8 = 0;
        const result: SqlType = switch (f) {
            .date_diff, .age => blk: {
                if (f == .date_diff) {
                    const word_expr = args[0];
                    const word = if (word_expr.kind == .constant and word_expr.kind.constant == .varchar)
                        word_expr.kind.constant.varchar
                    else
                        return b.d.fail(.binding, "function {s} needs a constant unit as its first argument, not {s}", .{ name, b.spanText(word_expr.span) });
                    const field = types.datetime.fieldFromName(std.mem.trim(u8, word, " ")) orelse
                        return b.d.fail(.binding, "unit \"{s}\" does not exist", .{word});
                    if (!field.isUnit()) return b.d.fail(.binding, "unit \"{s}\" does not exist for {s}", .{ word, name });
                    option = @backingInt(field);
                    args = args[1..];
                } else if (args.len == 1) {
                    // From the current date's midnight (design D2).
                    const two = try b.arena.alloc(*const bound.Expr, 2);
                    two[0] = (try b.clockWord("current_date", span)).?;
                    two[1] = args[0];
                    args = two;
                }
                for (args) |*a| a.* = try b.timestampArgument(a.*, name);
                // One type: a TIMESTAMP next to a TIMESTAMP WITH TIME ZONE
                // becomes one in the statement's zone.
                const t = try b.unify(args, name);
                for (args) |*a| a.* = try b.coerce(a.*, t);
                break :blk if (f == .date_diff) .bigint else .interval;
            },
            .last_day, .dayname, .monthname => blk: {
                var a = args[0];
                if (a.untyped or a.type == .null) a = try b.coerce(a, .date);
                if (a.type == .timestamp or a.type == .timestamptz) a = try b.coerce(a, .date);
                if (a.type != .date) return b.d.fail(.type, "function {s} needs a DATE, TIMESTAMP or TIMESTAMP WITH TIME ZONE argument, not {f}", .{ name, a.type });
                args[0] = a;
                break :blk if (f == .last_day) .date else .varchar;
            },
            .to_timestamp => blk: {
                args[0] = try b.coerce(try b.numericArgument(args[0], name, .bigint), types.sql_type.decimal(38, 6));
                break :blk .timestamptz;
            },
            .make_interval => blk: {
                for (args, 0..) |*a, i| {
                    if (i < 6) {
                        if (a.*.untyped) a.* = try b.adaptTo(a.*, .bigint);
                        if (a.*.type != .null and !a.*.type.isInteger()) {
                            return b.d.fail(.type, "function make_interval needs integer arguments before the seconds, not {f}", .{a.*.type});
                        }
                        a.* = try b.coerce(a.*, .bigint);
                    } else a.* = try b.coerce(try b.numericArgument(a.*, name, .bigint), types.sql_type.decimal(38, 6));
                }
                break :blk .interval;
            },
            else => unreachable, // only the date library comes here
        };
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = args, .option = option } } });
    }

    /// A numeric argument of a math function: a quoted literal is read as
    /// a decimal (keeping its digits) or, for `DOUBLE` functions, a
    /// `DOUBLE`; NULL takes `null_type`. Integers become `BIGINT` and `REAL`
    /// `DOUBLE` (design D6 of math-functions).
    fn numericArgument(b: *Binder, a_in: *const bound.Expr, name: []const u8, null_type: SqlType) Error!*const bound.Expr {
        var a = a_in;
        if (a.untyped) a = try b.adaptTo(a, if (null_type == .double) .double else types.sql_type.decimal(38, 0));
        if (a.type == .null) a = try b.coerce(a, null_type);
        const t = a.type;
        if (t.family() != .numeric or t == .added) {
            return b.d.fail(.type, "function {s} needs a numeric argument, not {f}", .{ name, t });
        }
        if (t.isInteger()) return b.coerce(a, .bigint);
        if (t.isFloat()) return b.coerce(a, .double);
        return a;
    }

    /// The value of an integer constant, also a negated one (`-2`).
    fn constantInt(e: *const bound.Expr) ?i64 {
        switch (e.kind) {
            .constant => |v| return if (v == .int) v.int else null,
            .neg => |o| {
                const v = constantInt(o) orelse return null;
                return std.math.negate(v) catch null;
            },
            else => return null,
        }
    }

    /// `abs`, `sign`, `round`, `trunc`, `ceil` and `floor` (query-execution
    /// spec, "Rounding functions" and "Absolute value, sign and
    /// remainder"; design D2 of math-functions): the result type follows
    /// the argument's, a decimal's scale the decimal places.
    fn roundingCall(b: *Binder, f: bound.Function, name: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        args[0] = try b.numericArgument(args[0], name, .bigint);
        var places: ?i64 = 0;
        if (args.len > 1) {
            var n = args[1];
            if (n.untyped) n = try b.adaptTo(n, .bigint);
            if (n.type != .null and !n.type.isInteger()) {
                return b.d.fail(.type, "function {s} needs an integer number of decimal places, not {f}", .{ name, n.type });
            }
            args[1] = try b.coerce(n, .bigint);
            places = constantInt(args[1]);
        }
        const t = args[0].type;
        const result: SqlType = switch (f) {
            .sign => if (t == .double) .double else .bigint,
            .abs => t,
            else => if (t != .decimal) t else blk: {
                const p = t.decimal.precision;
                const s = t.decimal.scale;
                const n = places orelse break :blk types.sql_type.decimal(@min(p + 1, 38), s);
                if (n >= s) break :blk t;
                if (n >= 0) break :blk types.sql_type.decimal(@intCast(@min(p - s + n + 1, 38)), @intCast(n));
                break :blk types.sql_type.decimal(@min(p - s + 1, 38), 0);
            },
        };
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
    }

    /// A call checked by its signature (design D2 of
    /// like-and-string-functions): `text` arguments are `VARCHAR` (or NULL
    /// or a quoted literal), `int` ones any integer type (or a literal),
    /// cast to `BIGINT`, `any` ones anything but a list.
    fn checkedCall(b: *Binder, f: bound.Function, name: []const u8, kinds: []const ArgKind, args: []*const bound.Expr, result: SqlType, span: ast.Span) Error!*const bound.Expr {
        for (args, 0..) |*a, i| {
            switch (kinds[@min(i, kinds.len - 1)]) {
                .text => a.* = try b.textArgument(a.*, name),
                .int => {
                    if (a.*.untyped) a.* = try b.adaptTo(a.*, .bigint);
                    if (a.*.type != .null and !a.*.type.isInteger()) {
                        return b.d.fail(.type, "function {s} needs an integer argument, not {f}", .{ name, a.*.type });
                    }
                    a.* = try b.coerce(a.*, .bigint);
                },
                .any => {
                    try b.refuseList(a.*.type, "concatenating", span);
                    if (a.*.untyped) a.* = try b.coerce(a.*, .varchar);
                },
            }
        }
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
    }

    /// A `VARCHAR` argument of `what`: a quoted literal or NULL adapts.
    fn textArgument(b: *Binder, e: *const bound.Expr, what: []const u8) Error!*const bound.Expr {
        if (e.type != .varchar and e.type != .null) {
            return b.d.fail(.type, "{s} needs a VARCHAR argument, not {f}", .{ what, e.type });
        }
        return b.coerce(e, .varchar);
    }

    /// `s [NOT] LIKE|ILIKE p [ESCAPE e]`: a call of `like` or `ilike` with
    /// three `VARCHAR` arguments, under `NOT` when negated; a NULL constant
    /// argument makes it NULL.
    /// `LIKE`, `ILIKE`, `SIMILAR TO` (with the escape `'\'` when none is
    /// written) and the regular expression operators, which become
    /// `regexp_like(s, p, flags)` (design D5 of regular-expressions).
    fn likeExpr(b: *Binder, operand: *const ast.Expr, pattern: *const ast.Expr, escape: ?*const ast.Expr, negated: bool, kind: ast.LikeKind, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const what = kind.word();
        const args = try b.arena.alloc(*const bound.Expr, 3);
        args[0] = try b.textArgument(try b.expr(operand, scope), what);
        args[1] = try b.textArgument(try b.expr(pattern, scope), what);
        args[2] = switch (kind) {
            .regex => try b.constant(.varchar, .{ .varchar = "" }, span),
            .iregex => try b.constant(.varchar, .{ .varchar = "i" }, span),
            else => if (escape) |e| try b.textArgument(try b.expr(e, scope), what) else try b.constant(.varchar, .{ .varchar = "\\" }, span),
        };
        for (args) |a| {
            if (a.kind == .constant and a.kind.constant == .null) return b.constant(.boolean, .null, span);
        }
        const function: bound.Function = switch (kind) {
            .like => .like,
            .ilike => .ilike,
            .similar => .similar_to,
            .regex, .iregex => .regexp_like,
        };
        const call_expr = try b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .call = .{ .function = function, .args = args } } });
        if (!negated) return call_expr;
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = call_expr } });
    }

    /// A zone named by a constant: an `execution` failure if unknown (the
    /// category it has when computed per row).
    fn constantZone(b: *Binder, text: []const u8) Error!types.Zone {
        if (b.env.zones) |zones| return zones.lookup(text) catch |err| zones.fail(b.d, .execution, err, text);
        return types.timezone.fixedZone(text) orelse b.d.fail(.execution, "time zone \"{s}\" is not known", .{text});
    }

    /// The zone argument of `AT TIME ZONE`, `timezone` and
    /// `make_timestamptz`: `VARCHAR` (a quoted literal adapts); a constant
    /// is resolved now. Null result: the zone is the constant NULL.
    fn zoneArgument(b: *Binder, zone_in: *const bound.Expr, what: []const u8) Error!struct { expr: *const bound.Expr, zone: ?types.Zone, is_null: bool } {
        var z = zone_in;
        if (z.untyped or z.type == .null) z = try b.coerce(z, .varchar);
        if (z.type != .varchar) return b.d.fail(.type, "{s} needs a VARCHAR time zone, not {f}", .{ what, z.type });
        if (z.kind == .constant) {
            if (z.kind.constant == .null) return .{ .expr = z, .zone = null, .is_null = true };
            return .{ .expr = z, .zone = try b.constantZone(z.kind.constant.varchar), .is_null = false };
        }
        return .{ .expr = z, .zone = null, .is_null = false };
    }

    /// `x AT TIME ZONE zone`, `x AT LOCAL` (zone null) and `timezone(zone,
    /// x)` (query-execution spec, "AT TIME ZONE"): a `TIMESTAMP` (or `DATE`,
    /// as its midnight) becomes the instant of that local time in the zone,
    /// a `TIMESTAMP WITH TIME ZONE` its local time there. A quoted literal
    /// is a `TIMESTAMP WITH TIME ZONE`.
    fn atTimeZone(b: *Binder, x_in: *const bound.Expr, zone_in: ?*const bound.Expr, what: []const u8, span: ast.Span) Error!*const bound.Expr {
        var x = x_in;
        if (x.untyped or x.type == .null) x = try b.coerce(x, .timestamptz);
        if (x.type == .date) x = try b.coerce(x, .timestamp);
        if (x.type != .timestamp and x.type != .timestamptz) {
            return b.d.fail(.type, "{s} needs a TIMESTAMP, TIMESTAMP WITH TIME ZONE or DATE value, not {f}", .{ what, x.type });
        }
        const result: SqlType = if (x.type == .timestamp) .timestamptz else .timestamp;
        const args = try b.arena.alloc(*const bound.Expr, 2);
        args[0] = x;
        var zone: ?types.Zone = b.env.time_zone;
        if (zone_in) |z_in| {
            const z = try b.zoneArgument(z_in, what);
            if (z.is_null) return b.constant(result, .null, span);
            args[1] = z.expr;
            zone = z.zone;
        } else {
            args[1] = try b.constant(.varchar, .null, span);
        }
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = .at_time_zone, .args = args, .zone = zone } } });
    }

    /// `make_timestamptz(year, month, day, hour, minute, second [, zone])`
    /// with its numbers already converted: the local time in the zone, or
    /// in the statement's zone without one.
    fn makeTimestampTz(b: *Binder, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        var zone: ?types.Zone = b.env.time_zone;
        if (args.len == 7) {
            const z = try b.zoneArgument(args[6], "make_timestamptz");
            if (z.is_null) return b.constant(.timestamptz, .null, span);
            args[6] = z.expr;
            zone = z.zone;
        }
        return b.newExpr(.{ .type = .timestamptz, .span = span, .kind = .{ .call = .{ .function = .make_timestamptz, .args = args, .zone = zone } } });
    }

    /// `current_setting(name)`: the setting's value now, as a constant of
    /// the setting's type (design D3 of typed-current-setting): `VARCHAR`,
    /// `BIGINT`, `BOOLEAN`, or a `VARCHAR[]` built from its paths.
    fn currentSetting(b: *Binder, name_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        const name = if (name_in.kind == .constant and name_in.kind.constant == .varchar)
            name_in.kind.constant.varchar
        else
            return b.d.fail(.binding, "function current_setting needs a constant setting name, not {s}", .{b.spanText(name_in.span)});
        const access = b.env.settings orelse return b.d.fail(.binding, "setting \"{s}\" does not exist", .{name});
        return switch (try access.value(access.ctx, b.arena, name, b.d)) {
            .varchar => |v| b.constant(.varchar, if (v) |text| .{ .varchar = text } else .null, span),
            .bigint => |v| b.constant(.bigint, if (v) |n| .{ .int = n } else .null, span),
            .boolean => |v| b.constant(.boolean, if (v) |x| .{ .boolean = x } else .null, span),
            .list => |paths| {
                // `list_value()` without arguments is `NULL[]`: the empty
                // list is a cast of its text.
                if (paths.len == 0) return b.explicitCast(try b.constant(.varchar, .{ .varchar = "[]" }, span), try b.listOf(.varchar), span);
                const args = try b.arena.alloc(*const bound.Expr, paths.len);
                for (args, paths) |*arg, path| arg.* = try b.constant(.varchar, .{ .varchar = path }, span);
                return b.listCall(.list_value, "list_value", args, span);
            },
        };
    }

    /// `date_part(field, x)` (and `EXTRACT(field FROM x)`) and
    /// `date_trunc(unit, x)`: the field or unit is a constant, resolved
    /// here into the call's `option` (design D6 of dates-and-times).
    fn dateFieldCall(b: *Binder, f: bound.Function, fname: []const u8, args: []*const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        const word_expr = args[0];
        const word = if (word_expr.kind == .constant and word_expr.kind.constant == .varchar)
            word_expr.kind.constant.varchar
        else
            return b.d.fail(.binding, "function {s} needs a constant {s} as its first argument, not {s}", .{ fname, if (f == .date_part) "field" else "unit", b.spanText(word_expr.span) });
        const field = types.datetime.fieldFromName(std.mem.trim(u8, word, " ")) orelse
            return b.d.fail(.binding, "{s} \"{s}\" does not exist", .{ if (f == .date_part) "field" else "unit", word });
        var x = args[1];
        if (x.untyped or x.type == .null) x = try b.coerce(x, .timestamp);
        if (x.type == .date) x = try b.coerce(x, .timestamp);
        const t = x.type;
        if (f == .date_trunc) {
            if (t != .timestamp and t != .timestamptz) return b.d.fail(.type, "function date_trunc needs a DATE, TIMESTAMP or TIMESTAMP WITH TIME ZONE argument, not {f}", .{t});
            if (!field.isUnit()) return b.d.fail(.binding, "unit \"{s}\" does not exist for date_trunc", .{word});
        } else switch (t) {
            .timestamp => if (field.ofZone()) return b.d.fail(.binding, "field \"{s}\" does not exist for TIMESTAMP: only TIMESTAMP WITH TIME ZONE has it", .{word}),
            .timestamptz => {},
            .time => if (!field.ofTime()) return b.d.fail(.binding, "field \"{s}\" does not exist for TIME", .{word}),
            .interval => if (!field.ofInterval()) return b.d.fail(.binding, "field \"{s}\" does not exist for INTERVAL", .{word}),
            else => return b.d.fail(.type, "function {s} needs a DATE, TIME, TIMESTAMP, TIMESTAMP WITH TIME ZONE or INTERVAL argument, not {f}", .{ fname, t }),
        }
        const result: SqlType = if (f == .date_trunc) t else switch (field.result()) {
            .bigint => .bigint,
            .second => types.sql_type.decimal(8, 6),
            .millisecond => types.sql_type.decimal(8, 3),
            .epoch => types.sql_type.decimal(24, 6),
        };
        const one = try b.arena.alloc(*const bound.Expr, 1);
        one[0] = x;
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = one, .option = @backingInt(field) } } });
    }

    /// `DISTINCT` or `ALL` in a scalar call is an error (decision 9 of
    /// zig-aggregation).
    fn noQuantifier(b: *Binder, c: AstCall, fname: []const u8) Error!void {
        if (!c.distinct and !c.all) return;
        const word = if (c.distinct) "DISTINCT" else "ALL";
        return b.d.fail(.binding, "{s} is not an aggregate function: {s} cannot be used in its call", .{ fname, word });
    }

    fn builtinAggregate(name: []const u8) ?bound.AggregateFunction {
        // In the order of `functions.aggregate_names`.
        const all = [_]bound.AggregateFunction{ .count, .sum, .avg, .min, .max, .grouping, .stddev_samp, .stddev_samp, .stddev_pop, .var_samp, .var_samp, .var_pop, .bool_and, .bool_or, .string_agg, .percentile_cont, .percentile_disc, .median, .array_agg, .array_agg };
        comptime std.debug.assert(all.len == functions.aggregate_names.len);
        for (all, functions.aggregate_names) |f, n| {
            if (std.ascii.eqlIgnoreCase(name, n)) return f;
        }
        return null;
    }

    /// An aggregate call (design D2 step 1): checked, typed, and collected
    /// into the level's list (identical calls once); returns its placeholder.
    fn aggregateCall(b: *Binder, f_in: bound.AggregateFunction, c: AstCall, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        if (try b.aggregateLevel(c, scope)) |k| return b.outerAggregate(k, f_in, c, span);
        const list = switch (b.agg) {
            .collect => |l| l,
            .nested => return b.d.fail(.binding, "aggregate function calls cannot be nested: {s}", .{b.spanText(span)}),
            .forbidden => |clause| {
                if (std.mem.eql(u8, clause, "WHERE")) {
                    return b.d.failHint(.binding, "aggregate functions are not allowed in WHERE: {s}", .{b.spanText(span)}, "to filter groups, use HAVING", .{});
                }
                return b.d.fail(.binding, "aggregate functions are not allowed in {s}: {s}", .{ clause, b.spanText(span) });
            },
        };
        const saved = b.agg;
        const saved_win = b.win;
        b.agg = .nested;
        b.win = .in_aggregate;
        const sig = b.aggregateSignature(f_in, c, scope, span);
        b.agg = saved;
        b.win = saved_win;
        const agg_call = try sig;
        const index: u32 = for (list.items, 0..) |existing, i| {
            if (existing.same(agg_call)) break @intCast(i);
        } else blk: {
            try list.append(b.arena, agg_call);
            break :blk @intCast(list.items.len - 1);
        };
        return b.newExpr(.{ .type = agg_call.type, .span = span, .kind = .{ .aggregate = index } });
    }

    /// The checks and typing of an aggregate call, for aggregates and
    /// aggregate window functions (design D3 of zig-window-functions):
    /// binds the arguments with the current `agg` and `win` states.
    fn aggregateSignature(b: *Binder, f_in: bound.AggregateFunction, c: AstCall, scope: Scope, span: ast.Span) Error!bound.AggregateCall {
        var f = f_in;
        const fname = f.name();
        if (f == .grouping) return b.groupingSignature(c, scope, span);
        // Ordered-set aggregates (design D4, D5 of ordered-aggregates).
        if (f == .percentile_cont or f == .percentile_disc) return b.percentileSignature(f, c, scope, span);
        if (c.within_group.len > 0) return b.d.fail(.binding, "WITHIN GROUP is only allowed with percentile_cont and percentile_disc: {s}", .{b.spanText(span)});
        if (c.order_by.len > 0 and f == .external) return b.d.fail(.binding, "ORDER BY inside a call is not allowed with extension aggregates: {s}", .{b.spanText(span)});
        const arity: usize = switch (f) {
            .external => |e| e.args.len,
            .string_agg => 2,
            else => 1,
        };
        if (c.star) {
            if (f != .count) return b.d.fail(.binding, "{s}(*) is not valid: only count takes *", .{fname});
            f = .count_star;
        } else if (f == .count and c.args.len == 0) {
            return b.d.failHint(.binding, "count() needs an argument", .{}, "to count rows, write count(*)", .{});
        } else if (c.args.len != arity) {
            return b.d.fail(.binding, "function {s} takes {d} argument{s}", .{ fname, arity, if (arity == 1) "" else "s" });
        }

        const args = try b.arena.alloc(*const bound.Expr, c.args.len);
        for (c.args, args) |a, *o| o.* = try b.expr(a, scope);
        const filter = try b.filterCondition(c, scope);

        var result: SqlType = undefined;
        switch (f) {
            .count_star, .count => {
                for (args) |*a| if (a.*.untyped) {
                    a.* = try b.coerce(a.*, .varchar);
                };
                result = .bigint;
            },
            .sum, .avg => {
                var a = args[0];
                if (a.type == .interval) {
                    // Each part summed (design D8 of dates-and-times).
                    result = .interval;
                    return .{ .function = f, .args = args, .distinct = c.distinct, .filter = filter, .type = result, .span = span };
                }
                if (a.type == .null and !a.untyped) a = try b.coerce(a, .bigint);
                if (a.untyped or a.type.family() != .numeric or a.type == .added) {
                    return b.d.fail(.type, "function {s} needs a numeric argument, not {f}", .{ fname, if (a.untyped) SqlType.varchar else a.type });
                }
                // The small integers sum in INTEGER's 64-bit state, REAL in
                // DOUBLE's (design D7 of numeric-types).
                if (a.type == .tinyint or a.type == .smallint) a = try b.coerce(a, .integer);
                if (a.type == .real) a = try b.coerce(a, .double);
                if (a.type == .integer and f == .avg) a = try b.coerce(a, .bigint);
                args[0] = a;
                result = if (f == .avg) .double else switch (a.type) {
                    .integer => .bigint,
                    .bigint => types.sql_type.decimal(types.sql_type.max_decimal_precision, 0),
                    .decimal => |d| types.sql_type.decimal(types.sql_type.max_decimal_precision, d.scale),
                    else => .double,
                };
            },
            .min, .max => {
                if (args[0].untyped) args[0] = try b.coerce(args[0], .varchar);
                result = args[0].type;
                if (result.isNested()) {
                    // Every list kept and sorted, the first taken (design
                    // D8 of list-values): the maximum sorts descending.
                    const order = try b.arena.dupe(bound.AggregateOrder, &.{.{ .arg = 0, .descending = f == .max, .nulls_first = false }});
                    return .{ .function = f, .args = args, .distinct = c.distinct, .filter = filter, .type = result, .span = span, .order_by = order };
                }
            },
            .array_agg => {
                // Every value, NULLs included (design D8 of list-values).
                if (args[0].untyped) args[0] = try b.coerce(args[0], .varchar);
                return b.withOrder(.{ .function = f, .args = args, .distinct = c.distinct, .filter = filter, .type = try b.listOf(args[0].type), .span = span, .required = 0 }, c, scope);
            },
            .stddev_samp, .stddev_pop, .var_samp, .var_pop => {
                // Computed in DOUBLE (design D1 of statistical-aggregates).
                var a = args[0];
                if (a.type == .null) a = try b.coerce(a, .double);
                if (a.untyped or a.type.family() != .numeric or a.type == .added) {
                    return b.d.fail(.type, "function {s} needs a numeric argument, not {f}", .{ c.name.value, if (a.untyped) SqlType.varchar else a.type });
                }
                args[0] = try b.coerce(a, .double);
                result = .double;
            },
            .median => {
                args[0] = try b.coerce(try b.numericAggregateArgument(args[0], fname), .double);
                const half = try b.constant(.double, .{ .double = 0.5 }, span);
                return b.withOrder(.{ .function = f, .args = try b.arena.dupe(*const bound.Expr, &.{ args[0], half }), .distinct = c.distinct, .filter = filter, .type = .double, .span = span, .order_by = try b.arena.dupe(bound.AggregateOrder, &.{.{ .arg = 0, .descending = false, .nulls_first = false }}), .required = 2 }, c, scope);
            },
            .string_agg => {
                // The value as its text, a constant separator (design D2 of
                // ordered-aggregates).
                if (args[0].untyped) args[0] = try b.coerce(args[0], .varchar);
                if (args[0].type != .varchar) args[0] = try b.coerce(args[0], .varchar);
                var sep = args[1];
                if (sep.untyped or sep.type == .null) sep = try b.coerce(sep, .varchar);
                if (sep.kind != .constant) return b.d.fail(.binding, "string_agg needs a constant separator, not {s}", .{b.spanText(sep.span)});
                if (sep.type != .varchar) return b.d.fail(.type, "string_agg needs a VARCHAR separator, not {f}", .{sep.type});
                if (sep.kind.constant == .null) sep = try b.constant(.varchar, .{ .varchar = "" }, sep.span);
                args[1] = sep;
                return b.withOrder(.{ .function = f, .args = args, .distinct = c.distinct, .filter = filter, .type = .varchar, .span = span, .required = 1 }, c, scope);
            },
            .percentile_cont, .percentile_disc => unreachable, // bound by percentileSignature
            .bool_and, .bool_or => {
                const a = try b.booleanOperand(args[0]);
                if (a.type != .boolean) return b.d.fail(.type, "function {s} needs a BOOLEAN argument, not {f}", .{ fname, a.type });
                args[0] = a;
                result = .boolean;
            },
            .external => |e| {
                for (args, e.args) |*a, t| {
                    if (!a.*.untyped and !a.*.type.eql(t) and a.*.type != .null) {
                        return b.d.fail(.type, "function {s} needs a {f} argument, not {f}", .{ e.name, t, a.*.type });
                    }
                    a.* = try b.coerce(a.*, t);
                }
                result = e.result;
            },
            .grouping => unreachable, // bound by groupingSignature
        }
        return b.withOrder(.{ .function = f, .args = args, .distinct = c.distinct, .filter = filter, .type = result, .span = span }, c, scope);
    }

    /// Binds the keys of `ORDER BY` inside the call (design D1 of
    /// ordered-aggregates): a key equal to an argument names it, any other
    /// is appended to the arguments (refused with `DISTINCT`). Only
    /// `string_agg` keeps them; the other aggregates do not depend on the
    /// order, so their keys are bound for their errors and dropped.
    fn withOrder(b: *Binder, agg_in: bound.AggregateCall, c: AstCall, scope: Scope) Error!bound.AggregateCall {
        var agg = agg_in;
        if (c.order_by.len == 0) return agg;
        var args: std.ArrayList(*const bound.Expr) = .empty;
        try args.appendSlice(b.arena, agg.args);
        var order: std.ArrayList(bound.AggregateOrder) = .empty;
        for (c.order_by) |item| {
            var key = try b.expr(item.expr, scope);
            if (key.untyped) key = try b.coerce(key, .varchar);
            const arg: u32 = for (args.items, 0..) |a, i| {
                if (bound.sameExpr(a, key)) break @intCast(i);
            } else blk: {
                if (agg.distinct) {
                    return b.d.failHint(.binding, "in an aggregate with DISTINCT, the ORDER BY key {s} must be one of its arguments", .{b.spanText(item.span)}, "order by the aggregated value", .{});
                }
                try args.append(b.arena, key);
                break :blk @intCast(args.items.len - 1);
            };
            try order.append(b.arena, .{ .arg = arg, .descending = item.descending, .nulls_first = item.nulls_first orelse false });
        }
        if (agg.function != .string_agg and agg.function != .array_agg) return agg;
        agg.args = args.items;
        agg.order_by = order.items;
        return agg;
    }

    /// A numeric argument of an aggregate computed in `DOUBLE`.
    fn numericAggregateArgument(b: *Binder, a_in: *const bound.Expr, name: []const u8) Error!*const bound.Expr {
        var a = a_in;
        if (a.type == .null) a = try b.coerce(a, .double);
        if (a.untyped or a.type.family() != .numeric or a.type == .added) {
            return b.d.fail(.type, "function {s} needs a numeric argument, not {f}", .{ name, if (a.untyped) SqlType.varchar else a.type });
        }
        return a;
    }

    /// `percentile_cont(f)` and `percentile_disc(f)` `WITHIN GROUP (ORDER BY
    /// x)` (design D3, D4 of ordered-aggregates): `args` are `x` and the
    /// fraction, a constant `DOUBLE`.
    fn percentileSignature(b: *Binder, f: bound.AggregateFunction, c: AstCall, scope: Scope, span: ast.Span) Error!bound.AggregateCall {
        const fname = f.name();
        if (c.within_group.len == 0) return b.d.failHint(.binding, "{s} needs WITHIN GROUP (ORDER BY ...)", .{fname}, "write {s}(0.5) WITHIN GROUP (ORDER BY x)", .{fname});
        if (c.within_group.len != 1) return b.d.fail(.binding, "WITHIN GROUP of {s} takes exactly one ORDER BY key", .{fname});
        if (c.order_by.len > 0) return b.d.fail(.binding, "{s} takes its order in WITHIN GROUP, not inside the call", .{fname});
        if (c.star or c.args.len != 1) return b.d.fail(.binding, "function {s} takes 1 argument", .{fname});
        if (c.distinct or c.all) return b.d.fail(.binding, "{s} cannot take DISTINCT or ALL: {s}", .{ fname, b.spanText(span) });
        var fraction = try b.constantExpr(c.args[0], "the fraction of a percentile", "the fraction");
        if (fraction.untyped or fraction.type == .null) fraction = try b.coerce(fraction, .double);
        if (fraction.type.family() != .numeric or fraction.type == .added) {
            return b.d.fail(.type, "the fraction of {s} must be numeric, not {f}", .{ fname, fraction.type });
        }
        fraction = try b.coerce(fraction, .double);
        if (fraction.kind == .constant and fraction.kind.constant != .null) {
            const v = fraction.kind.constant.double;
            if (!(v >= 0 and v <= 1)) return b.d.fail(.execution, "percentile value {d} is not between 0 and 1", .{v});
        }
        const key = c.within_group[0];
        var x = try b.expr(key.expr, scope);
        const filter = try b.filterCondition(c, scope);
        if (f == .percentile_cont) {
            x = try b.coerce(try b.numericAggregateArgument(x, fname), .double);
        } else if (x.untyped) x = try b.coerce(x, .varchar);
        const order = try b.arena.dupe(bound.AggregateOrder, &.{.{ .arg = 0, .descending = key.descending, .nulls_first = key.nulls_first orelse false }});
        return .{ .function = f, .args = try b.arena.dupe(*const bound.Expr, &.{ x, fraction }), .distinct = false, .filter = filter, .type = if (f == .percentile_cont) .double else x.type, .span = span, .order_by = order, .required = 2 };
    }

    /// The condition of `FILTER (WHERE ...)` (design D5 of
    /// grouping-extensions): over the same row as the arguments, with
    /// aggregates and window functions refused, `BOOLEAN`.
    fn filterCondition(b: *Binder, c: AstCall, scope: Scope) Error!?*const bound.Expr {
        const e = c.filter orelse return null;
        const saved = b.agg;
        const saved_win = b.win;
        defer {
            b.agg = saved;
            b.win = saved_win;
        }
        b.agg = .{ .forbidden = "FILTER" };
        b.win = .{ .forbidden = "FILTER" };
        const condition = try b.booleanOperand(try b.expr(e, scope));
        if (condition.type != .boolean) {
            return b.d.fail(.type, "FILTER condition must be BOOLEAN, not {f}", .{condition.type});
        }
        return condition;
    }

    /// `grouping(key, ...)` (design D3 of grouping-extensions): 1 to 31
    /// arguments, checked against the keys where the level is grouped;
    /// `INTEGER`.
    fn groupingSignature(b: *Binder, c: AstCall, scope: Scope, span: ast.Span) Error!bound.AggregateCall {
        if (c.distinct or c.all) return b.d.fail(.binding, "grouping() cannot take DISTINCT or ALL: {s}", .{b.spanText(span)});
        if (c.filter != null) return b.d.fail(.binding, "grouping() cannot take FILTER: {s}", .{b.spanText(span)});
        if (c.star or c.args.len == 0) return b.d.fail(.binding, "grouping() needs at least one GROUP BY key as its argument: {s}", .{b.spanText(span)});
        if (c.args.len > 31) return b.d.fail(.binding, "grouping() takes at most 31 arguments, not {d}", .{c.args.len});
        const args = try b.arena.alloc(*const bound.Expr, c.args.len);
        for (c.args, args) |a, *o| {
            var arg = try b.expr(a, scope);
            if (arg.untyped) arg = try b.coerce(arg, .varchar);
            o.* = arg;
        }
        return .{ .function = .grouping, .args = args, .distinct = false, .type = .integer, .span = span };
    }

    fn windowFunction(name: []const u8) ?std.meta.Tag(bound.WindowFunction) {
        const all = [_]std.meta.Tag(bound.WindowFunction){ .row_number, .rank, .dense_rank, .lag, .lead, .first_value, .last_value, .nth_value, .ntile, .percent_rank, .cume_dist };
        comptime {
            std.debug.assert(all.len == functions.window_names.len);
            for (all, functions.window_names) |f, n| std.debug.assert(std.mem.eql(u8, @tagName(f), n));
        }
        for (all) |f| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(f))) return f;
        }
        return null;
    }

    /// A window function call `f(args) OVER (...)` (design D3 of
    /// zig-window-functions): checked, typed, and collected into the
    /// level's list (identical calls once); returns its placeholder.
    fn windowCall(b: *Binder, c: AstCall, over_in: *const ast.Over, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const list = switch (b.win) {
            .collect => |l| l,
            .forbidden => |clause| return b.d.fail(.binding, "window functions are not allowed in {s}: {s}", .{ clause, b.spanText(span) }),
            .in_aggregate => return b.d.fail(.binding, "aggregate function calls cannot contain window functions: {s}", .{b.spanText(span)}),
            .nested => return b.d.fail(.binding, "window function calls cannot be nested: {s}", .{b.spanText(span)}),
        };
        const over = try b.resolveOver(over_in, b.windows);
        if (c.order_by.len > 0) return b.d.fail(.binding, "ORDER BY inside a call is not allowed with OVER: {s}", .{b.spanText(span)});
        if (builtinAggregate(c.name.value)) |f| switch (f) {
            .percentile_cont, .percentile_disc, .median => return b.d.fail(.binding, "{s} is not supported as a window function: {s}", .{ c.name.value, b.spanText(span) }),
            else => {},
        };
        if (c.within_group.len > 0) return b.d.fail(.binding, "WITHIN GROUP is not allowed with OVER: {s}", .{b.spanText(span)});
        if (c.nulls != .default) {
            const f = windowFunction(c.name.value) orelse return b.nullsError(c);
            switch (f) {
                .lag, .lead, .first_value, .last_value, .nth_value => {},
                else => return b.nullsError(c),
            }
        }
        const saved_win = b.win;
        defer b.win = saved_win;
        b.win = .nested;
        // The arguments see the level's aggregates (`sum(sum(x)) OVER ()`),
        // but never the select list's aliases.
        var plain = scope;
        plain.aliases = &.{};
        const fname = c.name.value;
        var w: PendingWindow = undefined;
        w.span = span;
        w.ignore_nulls = c.nulls == .ignore;
        if (windowFunction(fname)) |f| {
            try b.noQuantifier(c, @tagName(f));
            if (c.filter != null) return b.d.fail(.binding, "FILTER is only allowed with aggregate functions: {s}", .{@tagName(f)});
            switch (f) {
                .row_number, .rank, .dense_rank => {
                    if (c.star or c.args.len != 0) return b.d.fail(.binding, "function {s} takes no arguments", .{@tagName(f)});
                    w.function = switch (f) {
                        .row_number => .row_number,
                        .rank => .rank,
                        else => .dense_rank,
                    };
                    w.args = &.{};
                    w.type = .bigint;
                },
                .lag, .lead => {
                    if (c.star or c.args.len < 1 or c.args.len > 3) return b.d.fail(.binding, "function {s} takes 1 to 3 arguments", .{@tagName(f)});
                    const args = try b.arena.alloc(*const bound.Expr, @max(2, c.args.len));
                    args[0] = try b.windowPart(c.args[0], plain);
                    if (c.args.len > 1) {
                        var offset = try b.windowPart(c.args[1], plain);
                        if (offset.untyped or offset.type == .null) offset = try b.coerce(offset, .bigint);
                        if (offset.type != .integer and offset.type != .bigint) {
                            return b.d.fail(.type, "{s} needs an integer offset, not {f}", .{ @tagName(f), offset.type });
                        }
                        args[1] = offset;
                    } else args[1] = try b.constant(.bigint, .{ .int = 1 }, span);
                    if (c.args.len > 2) {
                        args[2] = try b.windowPart(c.args[2], plain);
                        // As coalesce(x, default) (decided 2026-12-03).
                        var pair = [_]*const bound.Expr{ args[0], args[2] };
                        const t = try b.unify(&pair, @tagName(f));
                        args[0] = try b.coerce(pair[0], t);
                        args[2] = try b.coerce(pair[1], t);
                    } else if (args[0].untyped) args[0] = try b.coerce(args[0], .varchar);
                    w.function = if (f == .lag) .lag else .lead;
                    w.args = args;
                    w.type = args[0].type;
                },
                .first_value, .last_value, .nth_value => {
                    const count: usize = if (f == .nth_value) 2 else 1;
                    if (c.star or c.args.len != count) return b.d.fail(.binding, "function {s} takes {d} argument{s}", .{ @tagName(f), count, if (count == 1) "" else "s" });
                    const args = try b.arena.alloc(*const bound.Expr, count);
                    args[0] = try b.windowPart(c.args[0], plain);
                    if (args[0].untyped) args[0] = try b.coerce(args[0], .varchar);
                    if (f == .nth_value) args[1] = try b.integerArgument(c.args[1], plain, "nth_value", "position");
                    w.function = switch (f) {
                        .first_value => .first_value,
                        .last_value => .last_value,
                        else => .nth_value,
                    };
                    w.args = args;
                    w.type = args[0].type;
                },
                .ntile => {
                    if (c.star or c.args.len != 1) return b.d.fail(.binding, "function ntile takes 1 argument", .{});
                    const args = try b.arena.alloc(*const bound.Expr, 1);
                    args[0] = try b.integerArgument(c.args[0], plain, "ntile", "number of buckets");
                    w.function = .ntile;
                    w.args = args;
                    w.type = .bigint;
                },
                .percent_rank, .cume_dist => {
                    if (c.star or c.args.len != 0) return b.d.fail(.binding, "function {s} takes no arguments", .{@tagName(f)});
                    w.function = if (f == .percent_rank) .percent_rank else .cume_dist;
                    w.args = &.{};
                    w.type = .double;
                },
                .aggregate => return b.d.fail(.internal, "{s} is not a window function name", .{fname}),
            }
        } else {
            const af: bound.AggregateFunction = if (builtinAggregate(fname)) |af|
                af
            else if (isScalar(fname))
                return b.d.fail(.binding, "{s} is not a window function or an aggregate function, so OVER cannot follow it", .{fname})
            else if (b.env.functions) |registry| blk: {
                if (registry.lookup(fname)) |ef| {
                    if (ef.kind == .aggregate) break :blk .{ .external = ef };
                    return b.d.fail(.binding, "{s} is not a window function or an aggregate function, so OVER cannot follow it", .{ef.name});
                }
                return b.d.fail(.binding, "function \"{s}\" does not exist", .{fname});
            } else return b.d.fail(.binding, "function \"{s}\" does not exist", .{fname});
            if (af == .grouping) return b.d.fail(.binding, "grouping() cannot be a window function: {s}", .{b.spanText(span)});
            const agg_call = try b.aggregateSignature(af, c, plain, span);
            for (agg_call.args) |a| try b.notNested(a);
            if (agg_call.filter) |f| try b.notNested(f);
            w.function = .{ .aggregate = agg_call };
            // The filter is the last argument (design D5 of
            // grouping-extensions).
            if (agg_call.filter) |f| {
                const args = try b.arena.alloc(*const bound.Expr, agg_call.args.len + 1);
                @memcpy(args[0..agg_call.args.len], agg_call.args);
                args[agg_call.args.len] = f;
                w.args = args;
            } else w.args = @constCast(agg_call.args);
            w.type = agg_call.type;
        }
        w.partition = try b.arena.alloc(*const bound.Expr, over.partition.len);
        for (over.partition, w.partition) |e, *o| o.* = try b.windowKey(e, scope);
        w.order = try b.arena.alloc(WindowOrderKey, over.order.len);
        for (over.order, w.order) |item, *o| o.* = .{
            .expr = try b.windowKey(item.expr, scope),
            .descending = item.descending,
            .nulls_first = item.nulls_first orelse false,
        };
        w.frame = try b.windowFrame(over, w.order);
        // Functions that ignore frames all get the default, so a frame
        // never makes two of their calls differ.
        if (!w.function.usesFrame()) w.frame = .default;
        const index: u32 = for (list.items, 0..) |*existing, i| {
            if (existing.same(&w)) break @intCast(i);
        } else blk: {
            try list.append(b.arena, w);
            break :blk @intCast(list.items.len - 1);
        };
        return b.newExpr(.{ .type = w.type, .span = span, .kind = .{ .window = index } });
    }

    /// The `IGNORE NULLS`/`RESPECT NULLS` error of a function that takes
    /// neither.
    fn nullsError(b: *Binder, c: AstCall) Error {
        return b.d.fail(.binding, "{s} cannot take IGNORE NULLS or RESPECT NULLS; only lag, lead, first_value, last_value and nth_value can", .{c.name.value});
    }

    /// An integer argument of a window function (`n` of `nth_value` and
    /// `ntile`), evaluated per row: a literal or NULL becomes `BIGINT`.
    fn integerArgument(b: *Binder, e: *const ast.Expr, scope: Scope, fname: []const u8, what: []const u8) Error!*const bound.Expr {
        var v = try b.windowPart(e, scope);
        if (v.untyped or v.type == .null) v = try b.coerce(v, .bigint);
        if (v.type != .integer and v.type != .bigint) {
            return b.d.fail(.type, "{s} needs an integer {s}, not {f}", .{ fname, what, v.type });
        }
        return v;
    }

    /// The `WINDOW` definitions of a `SELECT`, each merged with the one it
    /// builds on (design D3 of window-frames): names are case-insensitive,
    /// a definition sees only those before it.
    fn namedWindows(b: *Binder, defs: []const ast.WindowDef) Error![]const NamedWindow {
        if (defs.len == 0) return &.{};
        const out = try b.arena.alloc(NamedWindow, defs.len);
        for (defs, out, 0..) |def, *o, i| {
            for (out[0..i]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name, def.name.value)) {
                    return b.d.fail(.binding, "window \"{s}\" is already defined", .{def.name.value});
                }
            }
            o.* = .{ .name = def.name.value, .over = try b.resolveOver(def.over, out[0..i]) };
        }
        return out;
    }

    /// `over` with its named window resolved, by PostgreSQL's rules: a
    /// window built on another takes its `PARTITION BY`, `ORDER BY` and
    /// frame, may add an `ORDER BY` only if it has none and a frame, and
    /// may not copy one with a frame; `OVER name` is that window as it is.
    fn resolveOver(b: *Binder, over: *const ast.Over, named: []const NamedWindow) Error!*const ast.Over {
        const base_name = over.base orelse return over;
        const base = for (named) |nw| {
            if (std.ascii.eqlIgnoreCase(nw.name, base_name.value)) break nw.over;
        } else return b.d.fail(.binding, "window \"{s}\" does not exist", .{base_name.value});
        if (over.named_only) return base;
        if (over.partition.len > 0) return b.d.fail(.binding, "cannot override the PARTITION BY of window \"{s}\"", .{base_name.value});
        if (over.order.len > 0 and base.order.len > 0) return b.d.fail(.binding, "cannot override the ORDER BY of window \"{s}\"", .{base_name.value});
        if (base.frame != null) {
            return b.d.failHint(.binding, "cannot copy window \"{s}\" because it has a frame clause", .{base_name.value}, "write OVER {s} to use it as it is", .{base_name.value});
        }
        const merged = try b.arena.create(ast.Over);
        merged.* = .{
            .partition = base.partition,
            .order = if (over.order.len > 0) over.order else base.order,
            .frame = over.frame,
            .span = over.span,
        };
        return merged;
    }

    /// The bound frame of a window (design D3 of window-frames); `order`
    /// holds its bound `ORDER BY` keys.
    fn windowFrame(b: *Binder, over: *const ast.Over, order: []const WindowOrderKey) Error!bound.Frame {
        const f = over.frame orelse return .default;
        var out: bound.Frame = .{ .units = f.units, .start = .{ .kind = f.start.kind }, .end = .{ .kind = f.end.kind }, .exclude = f.exclude };
        const has_offset = f.start.offset != null or f.end.offset != null;
        switch (f.units) {
            .rows, .groups => {
                if (f.units == .groups and order.len == 0) {
                    return b.d.failHint(.binding, "GROUPS frames need an ORDER BY in the window", .{}, "add ORDER BY to the window, e.g. OVER (ORDER BY x GROUPS 1 PRECEDING)", .{});
                }
                if (f.start.offset) |e| out.start.offset = try b.frameOffset(e, .bigint);
                if (f.end.offset) |e| out.end.offset = try b.frameOffset(e, .bigint);
            },
            .range => if (has_offset) {
                if (order.len != 1) {
                    return b.d.fail(.binding, "RANGE with an offset PRECEDING or FOLLOWING needs exactly one ORDER BY key in the window, not {d}", .{order.len});
                }
                const key_type = order[0].expr.type;
                if (isTemporal(key_type)) {
                    // INTERVAL offsets (design D9 of dates-and-times).
                    out.range_type = key_type;
                    const starts = [_]?*const ast.Expr{ f.start.offset, f.end.offset };
                    const outs = [_]*bound.FrameBound{ &out.start, &out.end };
                    for (starts, outs) |e_opt, o| {
                        const e = e_opt orelse continue;
                        var v = try b.constantExpr(e, "window frames", "a frame offset");
                        if (v.untyped) {
                            v = b.adaptTo(v, .interval) catch |err| switch (err) {
                                error.Sql => return b.d.fail(.type, "RANGE offset {s} is not a valid INTERVAL", .{b.spanText(e.span)}),
                                else => |x| return x,
                            };
                        }
                        if (v.type == .null) v = try b.coerce(v, .interval);
                        if (v.type != .interval) {
                            return b.d.fail(.type, "RANGE over a {f} ORDER BY key needs an INTERVAL offset, not {f}", .{ key_type, v.type });
                        }
                        o.offset = v;
                    }
                    return out;
                }
                if (key_type.family() != .numeric) {
                    return b.d.fail(.type, "RANGE with an offset needs a numeric ORDER BY key, not {f}", .{key_type});
                }
                var offsets: [2]?*const bound.Expr = .{ null, null };
                var range_type: SqlType = key_type;
                for ([_]?*const ast.Expr{ f.start.offset, f.end.offset }, &offsets) |e_opt, *o| {
                    const e = e_opt orelse continue;
                    var v = try b.constantExpr(e, "window frames", "a frame offset");
                    if (v.untyped) {
                        v = b.adaptTo(v, key_type) catch |err| switch (err) {
                            error.Sql => return b.d.fail(.type, "RANGE offset {s} is not a valid {f}", .{ b.spanText(e.span), key_type }),
                            else => |x| return x,
                        };
                    }
                    if (v.type == .null) v = try b.coerce(v, key_type);
                    if (v.type.family() != .numeric) {
                        return b.d.fail(.type, "a RANGE offset must be a number, not {f}", .{v.type});
                    }
                    range_type = rangeType(range_type, v.type);
                    o.* = v;
                }
                out.range_type = range_type;
                if (offsets[0]) |v| out.start.offset = try b.explicitCast(v, range_type, f.start.offset.?.span);
                if (offsets[1]) |v| out.end.offset = try b.explicitCast(v, range_type, f.end.offset.?.span);
            },
        }
        return out;
    }

    /// A `ROWS` or `GROUPS` offset: converted as `LIMIT` values are.
    fn frameOffset(b: *Binder, e: *const ast.Expr, target: SqlType) Error!*const bound.Expr {
        const v = try b.constantExpr(e, "window frames", "a frame offset");
        switch (v.type) {
            .null, .integer, .bigint, .decimal, .double, .varchar => {},
            else => return b.d.fail(.type, "a frame offset must be a number, not {f}", .{v.type}),
        }
        return b.explicitCast(v, target, e.span);
    }

    /// The type a `RANGE` key and its offsets are compared in: `DOUBLE`
    /// if either is, else `DECIMAL(38,s)` with the larger scale.
    fn rangeType(x: SqlType, y: SqlType) SqlType {
        if (x.isFloat() or y.isFloat()) return .double;
        const sx: u8 = if (x == .decimal) x.decimal.scale else 0;
        const sy: u8 = if (y == .decimal) y.decimal.scale else 0;
        return types.sql_type.decimal(types.sql_type.max_decimal_precision, @max(sx, sy));
    }

    fn isScalar(name: []const u8) bool {
        for (functions.scalar_names) |n| {
            if (std.ascii.eqlIgnoreCase(n, name)) return true;
        }
        return false;
    }

    /// A window call's argument: an expression over the level row.
    fn windowPart(b: *Binder, e: *const ast.Expr, scope: Scope) Error!*const bound.Expr {
        const out = try b.expr(e, scope);
        try b.notNested(out);
        return out;
    }

    fn notNested(b: *Binder, e: *const bound.Expr) Error!void {
        if (hasWindow(e)) return b.d.fail(.binding, "window function calls cannot be nested: {s}", .{b.spanText(e.span)});
    }

    /// A `PARTITION BY` or window `ORDER BY` key (design D3): a bare name
    /// is an input column, else a select-list alias bound so far; anything
    /// else an expression over the input columns. An integer is a constant.
    fn windowKey(b: *Binder, e: *const ast.Expr, scope: Scope) Error!*const bound.Expr {
        var plain = scope;
        plain.aliases = &.{};
        if (e.kind == .column) {
            const c = e.kind.column;
            if (c.qualifier == null and !hasColumn(scope, c.name.value)) {
                if (b.win_aliases) |aliases| {
                    if (try b.resolveAlias(c.name, aliases.items)) |a| {
                        try b.notNested(a);
                        return a;
                    }
                }
            }
        }
        var k = try b.windowPart(e, plain);
        if (k.untyped) k = try b.coerce(k, .varchar);
        return k;
    }

    /// The window of a level (design D4): the calls' arguments and keys
    /// and the level columns the projections use become `inputs`; the
    /// projections are rewritten over the window's row.
    /// `extra` (the `QUALIFY` condition) is rewritten like the projections.
    fn assembleWindow(b: *Binder, pending: []const PendingWindow, projections: []*const bound.Expr, extra: []*const bound.Expr, level_types: []const SqlType) Error!*const bound.Window {
        var inputs: std.ArrayList(*const bound.Expr) = .empty;
        const calls = try b.arena.alloc(bound.WindowCall, pending.len);
        for (pending, calls) |w, *wc| {
            const args = try b.arena.alloc(*const bound.Expr, w.args.len);
            for (args, w.args) |*o, e| o.* = try b.newExpr(.{ .type = e.type, .span = e.span, .kind = .{ .column = try b.windowInput(&inputs, e) } });
            const keys = try b.arena.alloc(u32, w.partition.len);
            for (keys, w.partition) |*o, e| o.* = try b.windowInput(&inputs, e);
            const order = try b.arena.alloc(bound.SortKey, w.order.len);
            for (order, w.order) |*o, k| o.* = .{ .column = try b.windowInput(&inputs, k.expr), .descending = k.descending, .nulls_first = k.nulls_first };
            var function = w.function;
            if (function == .aggregate) {
                const n = function.aggregate.args.len;
                function.aggregate.args = args[0..n];
                if (function.aggregate.filter != null) function.aggregate.filter = args[n];
            }
            wc.* = .{ .function = function, .args = args, .partition = keys, .order = order, .frame = w.frame, .ignore_nulls = w.ignore_nulls, .type = w.type, .span = w.span };
        }
        const used = try b.arena.alloc(bool, level_types.len);
        @memset(used, false);
        for (projections) |p| joins.markColumns(p, used);
        for (extra) |p| joins.markColumns(p, used);
        const map = try b.arena.alloc(u32, level_types.len);
        for (map, used, level_types, 0..) |*o, u, t, i| {
            if (!u) continue;
            const column = try b.newExpr(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = @intCast(i) } });
            o.* = try b.windowInput(&inputs, column);
        }
        const m: decorrelate.Map = .{ .columns = map, .domain = 0, .keep_params = true, .window_base = @intCast(inputs.items.len) };
        for (projections) |*p| p.* = try decorrelate.mapExpr(b.arena, p.*, &m);
        for (extra) |*p| p.* = try decorrelate.mapExpr(b.arena, p.*, &m);
        const w = try b.arena.create(bound.Window);
        w.* = .{ .inputs = inputs.items, .calls = calls };
        return w;
    }

    /// The index of an input equal to `e`, added if there is none.
    fn windowInput(b: *Binder, inputs: *std.ArrayList(*const bound.Expr), e: *const bound.Expr) Error!u32 {
        for (inputs.items, 0..) |in, i| {
            if (bound.sameExpr(in, e)) return @intCast(i);
        }
        try inputs.append(b.arena, e);
        return @intCast(inputs.items.len - 1);
    }

    /// The frame an aggregate call belongs to (design D4 of
    /// zig-correlated-subqueries): the innermost query its arguments
    /// reference, if they reference only queries around this one; null
    /// for this level (an own column, no column, or a subquery inside).
    fn aggregateLevel(b: *Binder, c: AstCall, scope: Scope) Error!?usize {
        if ((c.star and c.filter == null) or b.frames.items.len == 0) return null;
        var columns: std.ArrayList(*const ast.Expr) = .empty;
        for (c.args) |a| {
            if (!try collectColumns(b.arena, a, &columns)) return null;
        }
        // The filter counts like the arguments (design D5 of
        // grouping-extensions).
        if (c.filter) |f| if (!try collectColumns(b.arena, f, &columns)) return null;
        if (columns.items.len == 0) return null;
        var level: usize = 0;
        for (columns.items) |e| {
            const ref = e.kind.column;
            if (ref.qualifier == null) {
                if (b.resolveAlias(ref.name, scope.aliases) catch return null) |_| return null;
            }
            if (b.findColumn(ref, scope.columns) catch return null) |_| return null;
            if (b.findColumn(ref, scope.fallback) catch return null) |_| return null;
            const k = b.frameOf(ref) orelse return null;
            level = @max(level, k);
        }
        return level;
    }

    /// The frame whose own columns have a name, if that frame takes
    /// parameters; null otherwise (then binding reports any error).
    fn frameOf(b: *Binder, ref: ast.ColumnRef) ?usize {
        var k = b.frames.items.len;
        while (k > 0) {
            k -= 1;
            const f = &b.frames.items[k];
            const in_columns = (b.findColumn(ref, f.scope.columns) catch return null) != null;
            const in_fallback = (b.findColumn(ref, f.scope.fallback) catch return null) != null;
            if (!in_columns and !in_fallback) continue;
            if (!in_columns or !f.boundary() or f.forbidden != null) return null;
            return k;
        }
        return null;
    }

    /// Binds an aggregate call in frame `k`'s level, as one of its
    /// aggregates, and passes its result in as a parameter (design D4).
    fn outerAggregate(b: *Binder, k: usize, f: bound.AggregateFunction, c: AstCall, span: ast.Span) Error!*const bound.Expr {
        const frames = b.frames.items[k..];
        const saved_frames = try b.arena.dupe(Frame, frames);
        const frame = saved_frames[0];
        const saved_agg = b.agg;
        const saved_group_aliases = b.group_aliases;
        const saved_floor = b.limit_floor;
        b.frames.shrinkRetainingCapacity(k);
        b.agg = frame.agg;
        b.group_aliases = &.{};
        b.limit_floor = null;
        const placeholder = b.aggregateCall(f, c, frame.scope, span);
        // The frames inside `k` were not touched; their capacity is kept.
        b.frames.shrinkRetainingCapacity(k);
        b.frames.appendSliceAssumeCapacity(saved_frames);
        b.agg = saved_agg;
        b.group_aliases = saved_group_aliases;
        b.limit_floor = saved_floor;
        return b.chain(k, try placeholder);
    }

    /// A call of an extension's function: arguments are checked like those
    /// of `upper` (in this version every argument is `VARCHAR`).
    fn externalCall(b: *Binder, f: *const functions.ExternalFunction, args_ast: []const *const ast.Expr, star: bool, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        if (star or args_ast.len != f.args.len) {
            return b.d.fail(.binding, "function {s} takes {d} argument{s}", .{ f.name, f.args.len, if (f.args.len == 1) "" else "s" });
        }
        const args = try b.arena.alloc(*const bound.Expr, args_ast.len);
        for (args_ast, args, f.args) |a, *o, t| {
            const arg = try b.expr(a, scope);
            if (!arg.untyped and !arg.type.eql(t) and arg.type != .null) {
                return b.d.fail(.type, "function {s} needs a {f} argument, not {f}", .{ f.name, t, arg.type });
            }
            o.* = try b.coerce(arg, t);
        }
        return b.newExpr(.{ .type = f.result, .span = span, .kind = .{ .external_call = .{ .function = f, .args = args } } });
    }
};

// Tests ------------------------------------------------------------------

const testing = std.testing;
const parser = @import("../sql/parser.zig");

const Bound = struct {
    arena: std.heap.ArenaAllocator,
    plan: ?bound.Plan,
    d: Diagnostic,

    fn deinit(self: *Bound) void {
        self.arena.deinit();
    }

    fn columnNames(self: *const Bound) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.plan.?.query.columns, 0..) |c, i| {
            if (i > 0) try out.appendSlice(self.arena.child_allocator, " | ");
            try out.appendSlice(self.arena.child_allocator, c.name);
        }
        return out.toOwnedSlice(self.arena.child_allocator);
    }
};

fn bindSql(sql: []const u8) !*Bound {
    const result = try testing.allocator.create(Bound);
    result.* = .{ .arena = .init(testing.allocator), .plan = null, .d = undefined };
    const arena = result.arena.allocator();
    result.d = .{ .arena = arena };
    var failure: parser.Failure = .{};
    const statement = parser.parse(arena, sql, &failure) catch |err| {
        std.debug.print("parse failed: {s}\n", .{failure.message});
        return err;
    };
    result.plan = bind(arena, .{ .io = testing.io }, sql, statement, &result.d) catch |err| switch (err) {
        error.Sql => null,
        else => |e| return e,
    };
    return result;
}

fn freeBound(r: *Bound) void {
    r.deinit();
    testing.allocator.destroy(r);
}

test "dates, times and intervals: literals fold, operators become temporal nodes" {
    const r = try bindSql("SELECT DATE '2024-01-01', INTERVAL 3 DAY, INTERVAL '1.5' HOUR, d + 1, 2 + d, d - DATE '2024-01-01', d + INTERVAL '1 day', ts - d, '1 day' + ts, x * INTERVAL '1 hour', INTERVAL (x) DAY, -INTERVAL '1 day', EXTRACT(year FROM d), date_trunc('month', d) FROM (VALUES (DATE '2024-01-01', TIMESTAMP '2024-01-01 10:00', 2)) AS t(d, ts, x)");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    try testing.expectEqual(bound.Expr.Kind.constant, std.meta.activeTag(p[0].kind));
    try testing.expectEqual(SqlType.date, p[0].type);
    try testing.expectEqual(types.Interval{ .days = 3 }, p[1].kind.constant.interval);
    try testing.expectEqual(types.Interval{ .micros = 90 * types.interval.minute_us }, p[2].kind.constant.interval);
    const ops = [_]struct { usize, bound.TemporalOp, SqlType }{
        .{ 3, .date_add_days, .date },    .{ 4, .date_add_days, .date },     .{ 5, .date_diff, .bigint },
        .{ 6, .ts_add, .timestamp },      .{ 7, .ts_diff, .interval },       .{ 8, .ts_add, .timestamp },
        .{ 9, .interval_mul, .interval }, .{ 10, .interval_mul, .interval },
    };
    for (ops) |o| {
        try testing.expectEqual(o[1], p[o[0]].kind.temporal.op);
        try testing.expect(p[o[0]].type.eql(o[2]));
    }
    // `2 + d` is `d + 2`; `x * INTERVAL` is `INTERVAL * x`; the date of
    // `ts - d` and `d + INTERVAL` is cast to TIMESTAMP.
    try testing.expectEqual(SqlType.date, p[4].kind.temporal.left.type);
    try testing.expectEqual(SqlType.interval, p[9].kind.temporal.left.type);
    try testing.expect(p[6].kind.temporal.left.kind == .cast);
    try testing.expect(p[7].kind.temporal.right.kind == .cast);
    try testing.expect(p[11].kind == .neg);
    try testing.expectEqual(bound.Function.date_part, p[12].kind.call.function);
    try testing.expectEqual(@backingInt(types.datetime.Field.year), p[12].kind.call.option);
    try testing.expectEqual(1, p[12].kind.call.args.len);
    try testing.expectEqual(@backingInt(types.datetime.Field.month), p[13].kind.call.option);
}

test "dates, times and intervals: refused forms" {
    try expectError("SELECT DATE '2024-01-01' + DATE '2024-01-02'", .type, &.{ "+", "DATE" });
    try expectError("SELECT INTERVAL (true) DAY", .type, &.{ "BOOLEAN", "INTERVAL" });
    try expectError("SELECT DATE '2023-02-29'", .type, &.{"2023-02-29"});
    try expectError("SELECT TIMESTAMP '2024-01-01 10:00Z'", .type, &.{"time zone"});
    try expectError("SELECT date_part('fortnight', DATE '2024-01-01')", .binding, &.{"fortnight"});
    try expectError("SELECT sum(d) FROM (VALUES (DATE '2024-01-01')) AS t(d)", .type, &.{ "sum", "DATE" });
    try expectError("SELECT count(*) OVER (ORDER BY d RANGE 1 PRECEDING) FROM (VALUES (DATE '2024-01-01')) AS t(d)", .type, &.{ "RANGE", "INTERVAL" });
}

test "LIKE: text operands, NULL folding, NOT" {
    try expectError("SELECT 123 LIKE '1%'", .type, &.{ "LIKE", "BIGINT" });
    try expectError("SELECT X'61' LIKE 'a'", .type, &.{ "LIKE", "BYTEA" });
    try expectError("SELECT 'a' ILIKE 1", .type, &.{"ILIKE"});
    try expectError("SELECT 'a' LIKE 'a' ESCAPE true", .type, &.{ "LIKE", "BOOLEAN" });
    try expectColumns("SELECT 'a' LIKE 'a' AS l, NULL LIKE 'a' AS n", "l | n", "BOOLEAN | BOOLEAN");
    {
        const r = try bindSql("SELECT 'a' LIKE NULL, 'a' NOT ILIKE 'b', s LIKE 'x' FROM (VALUES ('a')) AS t(s)");
        defer freeBound(r);
        const p = r.plan.?.query.projections;
        try testing.expectEqual(Value.null, p[0].kind.constant);
        try testing.expectEqual(bound.Function.ilike, p[1].kind.not.kind.call.function);
        const c = p[2].kind.call;
        try testing.expectEqual(bound.Function.like, c.function);
        try testing.expectEqualStrings("\\", c.args[2].kind.constant.varchar);
    }
}

test "string functions: signatures, aliases and errors" {
    try expectColumns(
        "SELECT substr('ab', 1), strpos('a', 'a'), starts_with('a', ''), char_length('a'), octet_length(X'01'), concat(1, true), chr(65), lpad('a', '3')",
        "substr('ab', 1) | strpos('a', 'a') | starts_with('a', '') | char_length('a') | octet_length(X'01') | concat(1, true) | chr(65) | lpad('a', '3')",
        "VARCHAR | BIGINT | BOOLEAN | BIGINT | BIGINT | VARCHAR | VARCHAR | VARCHAR",
    );
    try expectError("SELECT substring('hello', 1.5)", .type, &.{ "substring", "integer" });
    try expectError("SELECT left(5, 1)", .type, &.{ "left", "VARCHAR" });
    try expectError("SELECT char_length(X'01')", .type, &.{ "char_length", "BYTEA" });
    try expectError("SELECT repeat('a', 'x')", .type, &.{"x"});
    try expectError("SELECT concat()", .binding, &.{"concat"});
    try expectError("SELECT concat_ws(',')", .binding, &.{"concat_ws"});
    try expectError("SELECT substring('a')", .binding, &.{"substring"});
    try expectError("SELECT split_part('a', 'b', 1, 2)", .binding, &.{"split_part"});
    {
        // Small integers are cast to BIGINT.
        const r = try bindSql("SELECT substr('hello', CAST(2 AS SMALLINT))");
        defer freeBound(r);
        const c = r.plan.?.query.projections[0].kind.call;
        try testing.expectEqual(bound.Function.substring, c.function);
        try testing.expect(c.args[1].type.eql(.bigint));
    }
}

fn expectColumns(sql: []const u8, expected_names: []const u8, expected_types: []const u8) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    if (r.plan == null) {
        std.debug.print("bind failed: {s}\n", .{r.d.message});
        return error.TestUnexpectedResult;
    }
    const names = try r.columnNames();
    defer testing.allocator.free(names);
    try testing.expectEqualStrings(expected_names, names);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (r.plan.?.query.columns, 0..) |c, i| try w.print("{s}{f}", .{ if (i == 0) "" else " | ", c.type });
    try testing.expectEqualStrings(expected_types, w.buffered());
}

fn expectError(sql: []const u8, category: types.Category, fragments: []const []const u8) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    if (r.plan != null) {
        std.debug.print("expected an error for {s}\n", .{sql});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(category, r.d.category);
    for (fragments) |f| {
        const in_message = std.mem.indexOf(u8, r.d.message, f) != null;
        const in_hint = if (r.d.hint) |h| std.mem.indexOf(u8, h, f) != null else false;
        if (!in_message and !in_hint) {
            std.debug.print("'{s}' not in: {s} / {?s}\n", .{ f, r.d.message, r.d.hint });
            return error.TestUnexpectedResult;
        }
    }
}

test "output column names" {
    try expectColumns("SELECT 1 + 2, upper('a'), x * 2 FROM (VALUES (1)) AS t(x)", "1 + 2 | upper('a') | x * 2", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT UPPER(  'a'  ),  1\n+   2", "UPPER( 'a' ) | 1 + 2", "VARCHAR | BIGINT");
    try expectColumns("SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)", "x | y | z", "BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT 1 + 1, 1 + 1, 1 + 1", "1 + 1 | 1 + 1_1 | 1 + 1_2", "BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT \"x + 1\" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s", "x + 1", "BIGINT");
    try expectColumns("SELECT customerid, CUSTOMERID AS c FROM (SELECT 1 AS CustomerID) AS t", "CustomerID | c", "BIGINT | BIGINT");
    try expectColumns("VALUES (1, 'a'), (2, 'b')", "column1 | column2", "BIGINT | VARCHAR");
    try expectColumns("SELECT * FROM (VALUES (1, 'a')) AS t(x, y)", "x | y", "BIGINT | VARCHAR");
    try expectColumns("SELECT t.*, 0 AS z FROM (VALUES (1, 'a')) AS t(x, y)", "x | y | z", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT column2 FROM (VALUES (1, 'a')) t", "column2", "VARCHAR");
    try expectColumns("SELECT 1 AS x WHERE false", "x", "BIGINT");
    try expectColumns("SELECT 'a' AS s, NULL AS n", "s | n", "VARCHAR | NULL");
}

test "result types" {
    try expectColumns("SELECT 7 / 2 AS a, 7.0 / 2 AS b, 1.5 * 2.25 AS c, 1.50 + 1 AS d", "a | b | c | d", "DECIMAL(25,6) | DECIMAL(8,7) | DECIMAL(5,3) | DECIMAL(22,2)");
    try expectColumns("SELECT 7 // 2 AS a, 7.5 % 2 AS b, CAST(1 AS DOUBLE) / 4 AS c, CAST(1 AS INTEGER) * 2 AS d", "a | b | c | d", "BIGINT | DECIMAL(20,1) | DOUBLE | BIGINT");
    try expectColumns("SELECT 1 = '1' AS a, 1 + '5' AS b, 1.5 + '2.25' AS c, true = 'yes' AS d", "a | b | c | d", "BOOLEAN | BIGINT | DECIMAL(4,2) | BOOLEAN");
    try expectColumns("SELECT x + 1 AS y FROM (VALUES (1), ('2')) AS t(x)", "y", "BIGINT");
    try expectColumns("SELECT CASE WHEN true THEN 1 ELSE 2.5 END AS v", "v", "DECIMAL(20,1)");
    try expectColumns("SELECT coalesce(NULL, NULL, 3) AS a, coalesce(NULL, 'x') AS b, nullif(1, 2) AS c", "a | b | c", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT 'a' || 1 AS a, length('x') AS b, -CAST(1 AS INTEGER) AS c, 1 + NULL AS d", "a | b | c | d", "VARCHAR | BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT typeof(1) AS a, CAST('2.50' AS DECIMAL(4,2)) AS b, CAST(1 AS DECIMAL) AS c", "a | b | c", "VARCHAR | DECIMAL(4,2) | DECIMAL(18,3)");
    try expectColumns("SELECT 9223372036854775808 AS a, 1e20 AS b", "a | b", "DECIMAL(19,0) | DOUBLE");
}

test "name resolution errors" {
    try expectError("SELECT foo", .binding, &.{"\"foo\""});
    try expectError("SELECT * FROM missing_table", .binding, &.{"missing_table"});
    try expectError("SELECT *", .binding, &.{"*"});
    try expectError("SELECT * FROM (VALUES (1)) AS t(x, y)", .binding, &.{"\"t\""});
    try expectError("SELECT aA FROM (SELECT 1 AS \"Aa\", 2 AS \"AA\") AS t", .binding, &.{ "\"Aa\"", "\"AA\"" });
    try expectError("SELECT x FROM (SELECT 1 AS x, 2 AS x) AS t", .binding, &.{"ambiguous"});
    try expectError("SELECT s.x FROM (VALUES (1)) AS t(x)", .binding, &.{"\"s\""});
    try expectError("SELECT nosuchfn(1)", .binding, &.{"nosuchfn"});
    try expectError("SELECT upper('a', 'b')", .binding, &.{"upper"});
    try expectError("SELECT typeof(1, 2)", .binding, &.{"typeof"});
    try expectError("SELECT CAST(1 AS WHATEVER)", .binding, &.{"WHATEVER"});
}

test "exact spelling wins" {
    const r = try bindSql("SELECT a, \"A\" FROM (SELECT 1 AS a, 2 AS \"A\") AS t");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    try testing.expectEqual(0, p[0].kind.column);
    try testing.expectEqual(1, p[1].kind.column);
}

test "type errors" {
    try expectError("SELECT x + 1 FROM (VALUES ('a')) AS t(x)", .type, &.{ "+", "VARCHAR", "BIGINT" });
    try expectError("SELECT x = s FROM (VALUES (1, '1')) AS t(x, s)", .type, &.{ "BIGINT", "VARCHAR", "CAST" });
    try expectError("SELECT 1 = 'abc'", .type, &.{"abc"});
    try expectError("SELECT CAST('abc' AS INTEGER)", .type, &.{"abc"});
    try expectError("SELECT CAST('3000000000' AS INTEGER)", .type, &.{"3000000000"});
    try expectError("SELECT 1.5 // 0", .type, &.{"//"});
    try expectError("SELECT 1 WHERE 1", .type, &.{"WHERE"});
    try expectError("SELECT CASE WHEN true THEN 1 ELSE x END FROM (VALUES ('a')) AS t(x)", .type, &.{});
    try expectError("SELECT upper(1)", .type, &.{"upper"});
    try expectError("SELECT 123456789012345678901234567890123456789", .type, &.{"123456789012345678901234567890123456789"});
    try expectError("SELECT 1 || 2", .type, &.{"||"});
    try expectError("SELECT CAST(1 AS DECIMAL(39,0))", .type, &.{});
    try expectError("VALUES (1), (true)", .type, &.{ "BIGINT", "BOOLEAN" });
}

test "BETWEEN binds as >= AND <=; IN as one list or an OR chain" {
    const r = try bindSql("SELECT x BETWEEN 1 AND '3', x NOT BETWEEN 1 AND 2, x IN ('1', 2), 1 IN (1.0, 2), x IN (1.5, 2.25) FROM (VALUES (1)) AS t(x)");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    // BETWEEN: AND of >= and <=, the literal adapted to BIGINT.
    const between = p[0].kind.logic;
    try testing.expect(between.is_and);
    try testing.expectEqual(bound.CompareOp.ge, between.left.kind.compare.op);
    try testing.expectEqual(bound.CompareOp.le, between.right.kind.compare.op);
    try testing.expectEqual(Value{ .int = 3 }, between.right.kind.compare.right.kind.constant);
    try testing.expect(p[1].kind == .not);
    // IN with one comparison type: an in_list of BIGINT items.
    const list = p[2].kind.in_list;
    try testing.expect(!list.negated);
    try testing.expectEqual(2, list.items.len);
    try testing.expectEqual(SqlType.bigint, list.items[0].type);
    try testing.expectEqual(Value{ .int = 1 }, list.items[0].kind.constant);
    // Different comparison types (DECIMAL(20,1) and BIGINT): an OR chain.
    try testing.expect(p[3].kind == .logic and !p[3].kind.logic.is_and);
    // Decimals of different scales: also an OR chain, each compared as = would.
    try testing.expect(p[4].kind == .logic);
    try expectError("SELECT x IN (1, 'abc') FROM (VALUES (1)) AS t(x)", .type, &.{"abc"});
    try expectError("SELECT x BETWEEN 'a' AND 2 FROM (VALUES (1)) AS t(x)", .type, &.{"'a'"});
    try expectError("SELECT x IN (s) FROM (VALUES (1, 'a')) AS t(x, s)", .type, &.{ "BIGINT", "VARCHAR" });
}

fn expectOrder(sql: []const u8, expected: []const bound.SortKey, hidden: u32) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    const q = (r.plan orelse {
        std.debug.print("bind failed: {s}\n", .{r.d.message});
        return error.TestUnexpectedResult;
    }).query;
    try testing.expectEqualSlices(bound.SortKey, expected, q.order);
    try testing.expectEqual(hidden, q.hidden);
    try testing.expectEqual(q.columns.len + hidden, q.projections.len);
}

test "ORDER BY keys: positions, output names, expressions, hidden keys" {
    const asc: bound.SortKey = .{ .column = 0, .descending = false, .nulls_first = false };
    // Positions and output names, directions and NULL placement.
    try expectOrder("SELECT x AS k, y FROM (VALUES (1, 2)) AS t(x, y) ORDER BY 2 DESC, k NULLS FIRST", &.{
        .{ .column = 1, .descending = true, .nulls_first = false },
        .{ .column = 0, .descending = false, .nulls_first = true },
    }, 0);
    // A bare name is the output column, even when an input column has it.
    try expectOrder("SELECT -x AS x FROM (VALUES (1)) AS t(x) ORDER BY x", &.{asc}, 0);
    // Inside an expression the input column wins: a hidden key.
    try expectOrder("SELECT -x AS x FROM (VALUES (1)) AS t(x) ORDER BY x + 0", &.{.{ .column = 1, .descending = false, .nulls_first = false }}, 1);
    // An alias no input column has stands for its expression.
    try expectOrder("SELECT x * 10 AS r FROM (VALUES (1)) AS t(x) ORDER BY r % 3", &.{.{ .column = 1, .descending = false, .nulls_first = false }}, 1);
    // A key equal to a select-list expression reuses its column.
    try expectOrder("SELECT x + 1 AS a FROM (VALUES (1)) AS t(x) ORDER BY x + 1", &.{asc}, 0);
    // Input columns outside the select list; the same key twice is one column.
    try expectOrder("SELECT x FROM (VALUES (1, 'b')) AS t(x, y) ORDER BY y, y DESC", &.{
        .{ .column = 1, .descending = false, .nulls_first = false },
        .{ .column = 1, .descending = true, .nulls_first = false },
    }, 1);
    // Repeated output names of one expression; case-insensitive names.
    try expectOrder("SELECT x, x FROM (VALUES (1)) AS t(x) ORDER BY X", &.{asc}, 0);
    // VALUES: positions and column names.
    try expectOrder("VALUES (1, 2) ORDER BY column2, 1", &.{ .{ .column = 1, .descending = false, .nulls_first = false }, asc }, 0);
    // A constant expression that is not a literal sorts by a constant.
    try expectOrder("SELECT 1 AS a ORDER BY 1 + 0", &.{.{ .column = 1, .descending = false, .nulls_first = false }}, 1);

    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 3", .binding, &.{ "3", "1 column" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 0", .binding, &.{"0"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 99999999999999999999", .binding, &.{"99999999999999999999"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 'a'", .binding, &.{"ORDER BY"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY NULL", .binding, &.{"ORDER BY"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 1.5", .binding, &.{"ORDER BY"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY nope", .binding, &.{"nope"});
    try expectError("SELECT x AS a, y AS a FROM (VALUES (1, 2)) AS t(x, y) ORDER BY a", .binding, &.{"ambiguous"});
    try expectError("SELECT x AS a, y AS a FROM (VALUES (1, 2)) AS t(x, y) ORDER BY a + 0", .binding, &.{ "\"a\"", "ambiguous" });
    // Aliases follow name matching: the exact spelling wins.
    const r = try bindSql("SELECT x AS a, y AS A FROM (VALUES (1, 2)) AS t(x, y) ORDER BY \"A\" + 0, a + 0");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    try testing.expectEqual(1, p[2].kind.arith.left.kind.column);
    try testing.expectEqual(0, p[3].kind.arith.left.kind.column);
}

test "DISTINCT: ORDER BY keys must be in the select list" {
    try expectOrder("SELECT DISTINCT x + 1 AS a FROM (VALUES (1)) AS t(x) ORDER BY x + 1 DESC", &.{.{ .column = 0, .descending = true, .nulls_first = false }}, 0);
    try expectOrder("SELECT DISTINCT x, y FROM (VALUES (1, 2)) AS t(x, y) ORDER BY 2, x", &.{
        .{ .column = 1, .descending = false, .nulls_first = false },
        .{ .column = 0, .descending = false, .nulls_first = false },
    }, 0);
    try expectError("SELECT DISTINCT x FROM (VALUES (1, 3)) AS t(x, y) ORDER BY y", .binding, &.{"DISTINCT"});
    try expectError("SELECT DISTINCT x FROM (VALUES (1)) AS t(x) ORDER BY x + 1", .binding, &.{ "DISTINCT", "x + 1" });
    const r = try bindSql("SELECT DISTINCT x FROM (VALUES (1)) AS t(x)");
    defer freeBound(r);
    try testing.expect(r.plan.?.query.distinct);
}

test "LIMIT and OFFSET: constant BIGINT expressions" {
    const r = try bindSql("SELECT x FROM (VALUES (1)) AS t(x) LIMIT 2.5 OFFSET '1'");
    defer freeBound(r);
    const q = r.plan.?.query;
    try testing.expectEqual(SqlType.bigint, q.limit.?.type);
    try testing.expect(q.limit.?.kind == .cast);
    try testing.expectEqual(Value{ .int = 1 }, q.offset.?.kind.constant);
    const n = try bindSql("SELECT 1 LIMIT NULL");
    defer freeBound(n);
    try testing.expectEqual(Value.null, n.plan.?.query.limit.?.kind.constant);
    const all = try bindSql("SELECT 1 LIMIT ALL");
    defer freeBound(all);
    try testing.expect(all.plan.?.query.limit == null);
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) LIMIT x", .binding, &.{ "LIMIT", "x" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) OFFSET 1 + x", .binding, &.{ "OFFSET", "x" });
    try expectError("SELECT 1 LIMIT 'abc'", .type, &.{"abc"});
    try expectError("SELECT 1 LIMIT true", .type, &.{ "LIMIT", "BOOLEAN" });
}

/// Combines the schemas of files given as column lists.
fn failingFn(_: ?*anyopaque, _: *functions.abi.Context, _: [*]const functions.abi.ArrowArray, _: u32, _: i64, _: *functions.abi.ArrowArray) callconv(.c) functions.abi.Status {
    return .failed;
}

test "calls of extension functions" {
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "hello",
        .args = &.{.varchar},
        .result = .varchar,
        .kind = .{ .scalar = failingFn },
        .data = null,
        .path = "hello.sdbx",
    }));
    const Case = struct { sql: []const u8, names: []const u8 = "", category: ?types.Category = null, fragments: []const []const u8 = &.{} };
    const cases = [_]Case{
        .{ .sql = "SELECT HELLO('x')", .names = "HELLO('x') VARCHAR" },
        .{ .sql = "SELECT hello(NULL) AS g, hello(x) FROM (VALUES ('a')) AS t(x)", .names = "g VARCHAR | hello(x) VARCHAR" },
        .{ .sql = "SELECT x FROM (VALUES ('a')) AS t(x) WHERE hello(x) = 'b'", .names = "x VARCHAR" },
        .{ .sql = "SELECT hello(1)", .category = .type, .fragments = &.{ "hello", "BIGINT" } },
        .{ .sql = "SELECT hello('a', 'b')", .category = .binding, .fragments = &.{ "hello", "1 argument" } },
        .{ .sql = "SELECT hello(*)", .category = .binding, .fragments = &.{"hello"} },
        .{ .sql = "SELECT goodbye('a')", .category = .binding, .fragments = &.{"goodbye"} },
    };
    for (cases) |c| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var d: Diagnostic = .{ .arena = arena };
        var failure: parser.Failure = .{};
        const statement = try parser.parse(arena, c.sql, &failure);
        const plan = bind(arena, .{ .io = testing.io, .functions = &registry }, c.sql, statement, &d) catch |err| {
            if (err != error.Sql) return err;
            try testing.expectEqual(c.category.?, d.category);
            for (c.fragments) |f| try testing.expect(std.mem.indexOf(u8, d.message, f) != null);
            continue;
        };
        try testing.expect(c.category == null);
        var out: std.ArrayList(u8) = .empty;
        for (plan.query.columns, 0..) |col, i| try out.print(arena, "{s}{s} {f}", .{ if (i == 0) "" else " | ", col.name, col.type });
        try testing.expectEqualStrings(c.names, out.items);
    }
    // Without the registry the function does not exist.
    try expectError("SELECT hello('x')", .binding, &.{"\"hello\" does not exist"});
}

fn combineSchemas(a: std.mem.Allocator, d: *Diagnostic, file_columns: []const []const parquet.Column) Error![]const TableColumn {
    return (try combineWithKeys(a, d, file_columns, &.{})).columns.items;
}

fn combineWithKeys(a: std.mem.Allocator, d: *Diagnostic, file_columns: []const []const parquet.Column, keys: []const []const u8) Error!Schema {
    const b = try a.create(Binder);
    b.* = .{ .arena = a, .env = .{ .io = testing.io }, .text = "", .d = d };
    const files = try a.alloc(bound.ParquetFile, file_columns.len);
    var schema: Schema = .{ .b = b, .hidden = keys };
    for (file_columns, files, 0..) |cols, *f, i| {
        const pf = try a.create(parquet.File);
        pf.* = .{ .path = try std.fmt.allocPrint(a, "f{d}.parquet", .{i}), .size = 0, .columns = cols, .row_groups = &.{} };
        f.* = .{ .path = pf.path, .file = pf, .columns = &.{} };
        try schema.add(files, i);
    }
    return schema;
}

test "combining schemas: file columns named like a partition key are hidden" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    // Types that would clash, and an unsupported one, never combine.
    const s = try combineWithKeys(a, &d, &.{
        &.{ pcol("id", .integer), pcol("YEAR", .integer) },
        &.{ pcol("year", .varchar), pcol("id", .integer), punsupported("Region", "INT16") },
    }, &.{ "year", "region" });
    try testing.expectEqual(1, s.columns.items.len);
    try testing.expectEqualStrings("id", s.columns.items[0].name);
    try testing.expectEqualSlices(?u32, &.{ 0, null }, s.maps.items[0]);
    try testing.expectEqualSlices(?u32, &.{ null, 0, null }, s.maps.items[1]);
}

test "partition keys: union in order of first occurrence" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    var b: Binder = .{ .arena = a, .env = .{ .io = testing.io }, .text = "", .d = &d };
    const keys = try b.partitionKeys(&.{ "m/other/c.parquet", "m/Region=us/year=2026/d.parquet", "m/year=2024/region=eu/a.parquet", "m/year=__HIVE_DEFAULT_PARTITION__/b.parquet" });
    try testing.expectEqual(2, keys.names.len);
    try testing.expectEqualStrings("Region", keys.names[0]);
    try testing.expectEqualStrings("year", keys.names[1]);
    try testing.expectEqualSlices(usize, &.{ 1, 1 }, keys.first_file);
    try testing.expectEqual(null, keys.values[0][0]);
    try testing.expectEqualStrings("us", keys.values[1][0].?);
    try testing.expectEqualStrings("2024", keys.values[2][1].?);
    try testing.expectEqualStrings("eu", keys.values[2][0].?);
    try testing.expectEqual(null, keys.values[3][0]);
    try testing.expectEqual(null, keys.values[3][1]);
    // Values convert to their column's type; a value that does not is an
    // internal error, not a panic.
    try testing.expectEqual(Value{ .int = -3 }, try b.partitionValue("p", "-3", .bigint));
    try testing.expectEqual(Value.null, try b.partitionValue("p", null, .bigint));
    try testing.expectError(error.Sql, b.partitionValue("p", "01", .bigint));
    try testing.expectEqual(types.Category.internal, d.category);
}

fn pcol(name: []const u8, t: SqlType) parquet.Column {
    return .{ .name = name, .kind = .{ .supported = .{ .type = t, .physical = .int32, .type_length = 0, .optional = true, .leaf = 0 } } };
}

fn punsupported(name: []const u8, t: []const u8) parquet.Column {
    return .{ .name = name, .kind = .{ .unsupported = t } };
}

test "combining schemas: names, order and widening" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const dec = types.sql_type.decimal;
    const t = try combineSchemas(a, &d, &.{
        &.{ pcol("id", .integer), pcol("Region", .varchar), pcol("amount", dec(9, 2)) },
        &.{ pcol("currency", .varchar), pcol("region", .varchar), pcol("id", .bigint), pcol("amount", dec(18, 4)) },
        &.{ pcol("amount", dec(5, 5)), pcol("ts", .integer) },
    });
    try testing.expectEqual(5, t.len);
    // First spelling and position win; new columns are appended.
    try testing.expectEqualStrings("Region", t[1].name);
    try testing.expectEqualStrings("currency", t[3].name);
    try testing.expectEqualStrings("ts", t[4].name);
    try testing.expect(t[0].type == .bigint);
    // DECIMAL(9,2), DECIMAL(18,4), DECIMAL(5,5): 14 integer digits, scale 5.
    try testing.expect(t[2].type.eql(dec(19, 5)));
    // The same unsupported type stays a column that fails when used.
    const u = try combineSchemas(a, &d, &.{ &.{punsupported("ts", "TIMESTAMP(MICROS)")}, &.{punsupported("ts", "TIMESTAMP(MICROS)")} });
    try testing.expectEqualStrings("TIMESTAMP(MICROS)", u[0].unsupported.?);
    // Within one file, names differing in case stay separate.
    const sep = try combineSchemas(a, &d, &.{ &.{ pcol("a", .integer), pcol("A", .integer) }, &.{ pcol("A", .integer), pcol("a", .integer) } });
    try testing.expectEqual(2, sep.len);
    // The small types and REAL widen losslessly (design D8 of numeric-types).
    const w = try combineSchemas(a, &d, &.{
        &.{ pcol("a", .tinyint), pcol("f", .real), pcol("u", dec(20, 0)), pcol("i", .smallint), pcol("r", .real) },
        &.{ pcol("a", .smallint), pcol("f", .double), pcol("u", .bigint), pcol("i", dec(4, 1)), pcol("r", .real) },
        &.{pcol("a", .integer)},
    });
    try testing.expect(w[0].type == .integer);
    try testing.expect(w[1].type == .double);
    try testing.expect(w[2].type.eql(dec(20, 0)));
    // SMALLINT as DECIMAL(5,0) beside DECIMAL(4,1): 5 integer digits, scale 1.
    try testing.expect(w[3].type.eql(dec(6, 1)));
    try testing.expect(w[4].type == .real);
}

fn expectCombineError(file_columns: []const []const parquet.Column, fragments: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    try testing.expectError(error.Sql, combineSchemas(a, &d, file_columns));
    try testing.expectEqual(types.Category.binding, d.category);
    for (fragments) |f| {
        if (std.mem.indexOf(u8, d.message, f) == null) {
            std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ d.message, f });
            return error.TestUnexpectedResult;
        }
    }
}

test "combining schemas: incompatible types, ambiguity, too many digits" {
    const dec = types.sql_type.decimal;
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", .varchar)} }, &.{ "\"a\"", "INTEGER", "VARCHAR", "f0.parquet", "f1.parquet" });
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", .double)} }, &.{"DOUBLE"});
    try expectCombineError(&.{ &.{pcol("a", .real)}, &.{pcol("a", .tinyint)} }, &.{ "REAL", "TINYINT" });
    try expectCombineError(&.{ &.{pcol("a", dec(10, 2))}, &.{pcol("a", .real)} }, &.{ "DECIMAL(10,2)", "REAL" });
    try expectCombineError(&.{ &.{pcol("a", .bigint)}, &.{punsupported("a", "FLOAT16")} }, &.{ "BIGINT", "FLOAT16" });
    try expectCombineError(&.{ &.{punsupported("a", "DATE")}, &.{punsupported("a", "FLOAT16")} }, &.{ "DATE", "FLOAT16" });
    // BIGINT as DECIMAL(19,0) beside DECIMAL(38,2) needs 21 + 19 digits.
    try expectCombineError(&.{ &.{pcol("a", .bigint)}, &.{pcol("a", dec(38, 20))} }, &.{ "\"a\"", "more than 38" });
    // The type's file is the one that last widened it.
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", .bigint)}, &.{pcol("a", .varchar)} }, &.{ "BIGINT in \"f1.parquet\"", "f2.parquet" });
    try expectCombineError(&.{ &.{ pcol("Amount", .integer), pcol("AMOUNT", .integer) }, &.{pcol("amount", .integer)} }, &.{ "\"Amount\"", "\"AMOUNT\"", "\"amount\"", "f0.parquet", "f1.parquet" });
    try expectCombineError(&.{ &.{pcol("x", dec(38, 0))}, &.{pcol("x", dec(38, 10))} }, &.{ "\"x\"", "f0.parquet", "f1.parquet", "48 digits" });
    // Two columns of one file matching one table column.
    try expectCombineError(&.{ &.{pcol("region", .varchar)}, &.{ pcol("region", .varchar), pcol("REGION", .varchar) } }, &.{ "\"REGION\"", "f1.parquet" });
}

test "aggregates: result types" {
    try expectColumns(
        "SELECT count(*), count(s), sum(i), sum(b), sum(d), sum(f), avg(i), avg(b), avg(d), avg(f) FROM (VALUES (CAST(1 AS INTEGER), CAST(1 AS BIGINT), CAST(1.5 AS DECIMAL(5,1)), CAST(1 AS DOUBLE), 'a', true)) AS t(i, b, d, f, s, l)",
        "count(*) | count(s) | sum(i) | sum(b) | sum(d) | sum(f) | avg(i) | avg(b) | avg(d) | avg(f)",
        "BIGINT | BIGINT | BIGINT | DECIMAL(38,0) | DECIMAL(38,1) | DOUBLE | DOUBLE | DOUBLE | DOUBLE | DOUBLE",
    );
    try expectColumns(
        "SELECT min(i), max(d), min(f), max(s), min(l), max('x'), min(NULL), sum(NULL), count(DISTINCT s), sum(ALL i) FROM (VALUES (CAST(1 AS INTEGER), CAST(1 AS BIGINT), CAST(1.5 AS DECIMAL(5,1)), CAST(1 AS DOUBLE), 'a', true)) AS t(i, b, d, f, s, l)",
        "min(i) | max(d) | min(f) | max(s) | min(l) | max('x') | min(NULL) | sum(NULL) | count(DISTINCT s) | sum(ALL i)",
        "INTEGER | DECIMAL(5,1) | DOUBLE | VARCHAR | BOOLEAN | VARCHAR | NULL | DECIMAL(38,0) | BIGINT | BIGINT",
    );
    // Names match case-insensitively.
    try expectColumns("SELECT COUNT(*) AS n, Max(x) FROM (VALUES (1)) AS t(x)", "n | Max(x)", "BIGINT | BIGINT");
}

test "result types of the small types and REAL" {
    // Design D7 of numeric-types.
    try expectColumns(
        "SELECT t + t, s * s, -t, +s, t / t, t // s, r + r, -r, r * 1.5, t + 1.5, s % 2, t = s, r = 1.5 FROM (VALUES (CAST(1 AS TINYINT), CAST(1 AS SMALLINT), CAST(1 AS REAL))) AS v(t, s, r)",
        "t + t | s * s | -t | +s | t / t | t // s | r + r | -r | r * 1.5 | t + 1.5 | s % 2 | t = s | r = 1.5",
        "BIGINT | BIGINT | BIGINT | BIGINT | DECIMAL(9,6) | BIGINT | DOUBLE | DOUBLE | DOUBLE | DECIMAL(5,1) | BIGINT | BOOLEAN | BOOLEAN",
    );
    try expectColumns(
        "SELECT sum(t), sum(s), sum(r), avg(t), avg(r), min(t), max(s), min(r) FROM (VALUES (CAST(1 AS TINYINT), CAST(1 AS SMALLINT), CAST(1 AS REAL))) AS v(t, s, r)",
        "sum(t) | sum(s) | sum(r) | avg(t) | avg(r) | min(t) | max(s) | min(r)",
        "BIGINT | BIGINT | DOUBLE | DOUBLE | DOUBLE | TINYINT | SMALLINT | REAL",
    );
    try expectColumns(
        "SELECT coalesce(t, s), coalesce(r, r), coalesce(r, t) FROM (VALUES (CAST(1 AS TINYINT), CAST(1 AS SMALLINT), CAST(1 AS REAL))) AS v(t, s, r)",
        "coalesce(t, s) | coalesce(r, r) | coalesce(r, t)",
        "SMALLINT | REAL | DOUBLE",
    );
    try expectColumns("SELECT x FROM (VALUES (CAST(1 AS TINYINT)), ('2'), (NULL)) AS v(x)", "x", "TINYINT");
    try expectError("SELECT CAST(1 AS TINYINT) = '300'", .type, &.{"300"});
    try expectError("SELECT CAST(1 AS REAL) // 2", .type, &.{"//"});
}

test "aggregates: argument and placement errors" {
    try expectError("SELECT sum(s) FROM (VALUES ('1')) AS t(s)", .type, &.{ "sum", "VARCHAR" });
    try expectError("SELECT avg(b) FROM (VALUES (true)) AS t(b)", .type, &.{ "avg", "BOOLEAN" });
    try expectError("SELECT sum('1')", .type, &.{ "sum", "VARCHAR" });
    try expectError("SELECT count(x, x) FROM (VALUES (1)) AS t(x)", .binding, &.{ "count", "1 argument" });
    try expectError("SELECT max() FROM (VALUES (1)) AS t(x)", .binding, &.{"max"});
    try expectError("SELECT sum(*) FROM (VALUES (1)) AS t(x)", .binding, &.{ "sum(*)", "count" });
    try expectError("SELECT count() FROM (VALUES (1)) AS t(x)", .binding, &.{ "count()", "count(*)" });
    try expectError("SELECT upper(DISTINCT 'a')", .binding, &.{ "upper", "DISTINCT" });
    try expectError("SELECT coalesce(ALL 1)", .binding, &.{ "coalesce", "ALL" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) WHERE count(*) > 0", .binding, &.{ "WHERE", "HAVING" });
    try expectError("SELECT sum(count(*)) FROM (VALUES (1)) AS t(x)", .binding, &.{"nested"});
    try expectError("SELECT sum(x + max(x)) FROM (VALUES (1)) AS t(x)", .binding, &.{"nested"});
    try expectError("VALUES (count(*))", .binding, &.{ "aggregate", "VALUES" });
    try expectError("SELECT 1 LIMIT count(*)", .binding, &.{ "aggregate", "LIMIT" });
    try expectError("SELECT 1 OFFSET max(1)", .binding, &.{ "aggregate", "OFFSET" });
    try expectError("VALUES (1) ORDER BY count(*)", .binding, &.{"aggregate"});
    // In a derived table's WHERE, even inside a grouped query.
    try expectError("SELECT count(*) FROM (SELECT x FROM (VALUES (1)) AS t(x) WHERE max(x) > 0) AS s", .binding, &.{"WHERE"});
}

test "window functions: placement errors" {
    const t = "FROM (VALUES (1)) AS t(x)";
    try expectError("SELECT x " ++ t ++ " WHERE row_number() OVER () = 1", .binding, &.{ "window functions are not allowed in WHERE", "row_number() OVER ()" });
    try expectError("SELECT x " ++ t ++ " GROUP BY row_number() OVER ()", .binding, &.{"not allowed in GROUP BY"});
    try expectError("SELECT row_number() OVER () AS r " ++ t ++ " GROUP BY r", .binding, &.{"not allowed in GROUP BY"});
    try expectError("SELECT row_number() OVER () " ++ t ++ " GROUP BY 1", .binding, &.{"not allowed in GROUP BY"});
    try expectError("SELECT count(*) " ++ t ++ " HAVING sum(x) OVER () > 0", .binding, &.{"not allowed in HAVING"});
    try expectError("SELECT count(*) OVER () AS c " ++ t ++ " HAVING c > 0", .binding, &.{"not allowed in HAVING"});
    try expectError("SELECT 1 FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON rank() OVER () = 1", .binding, &.{"not allowed in JOIN conditions"});
    try expectError("VALUES (row_number() OVER ())", .binding, &.{"not allowed in VALUES"});
    try expectError("VALUES (1) ORDER BY row_number() OVER ()", .binding, &.{"not allowed in VALUES"});
    try expectError("SELECT 1 LIMIT row_number() OVER ()", .binding, &.{"not allowed in LIMIT"});
    try expectError("SELECT 1 OFFSET row_number() OVER ()", .binding, &.{"not allowed in OFFSET"});
    try expectError("SELECT * FROM (VALUES (1)) AS a(x) WHERE x IN (SELECT y FROM (VALUES (1)) AS b(y) WHERE rank() OVER () = 1)", .binding, &.{"not allowed in WHERE"});
    // Inside aggregates and windows.
    try expectError("SELECT sum(row_number() OVER ()) " ++ t, .binding, &.{"aggregate function calls cannot contain window functions"});
    try expectError("SELECT max(x + lag(x) OVER ()) " ++ t, .binding, &.{"cannot contain window functions"});
    try expectError("SELECT sum(row_number() OVER ()) OVER () " ++ t, .binding, &.{"nested"});
    try expectError("SELECT sum(x) OVER (PARTITION BY rank() OVER ()) " ++ t, .binding, &.{"nested"});
    try expectError("SELECT sum(x) OVER (ORDER BY row_number() OVER ()) " ++ t, .binding, &.{"nested"});
    try expectError("SELECT row_number() OVER () AS r, sum(x) OVER (ORDER BY r) " ++ t, .binding, &.{"nested"});
    try expectError("SELECT row_number() OVER () AS r, sum(x) OVER (PARTITION BY r) " ++ t, .binding, &.{"nested"});
    // A window in a subquery inside a window's argument is the subquery's own.
    const r = try bindSql("SELECT sum((SELECT row_number() OVER ())) OVER () " ++ t);
    defer freeBound(r);
    try testing.expect(r.plan != null);
}

test "window functions: names, arguments, types" {
    const t = "FROM (VALUES (1, 'a')) AS t(x, s)";
    try expectColumns("SELECT row_number() OVER (), RANK() OVER (ORDER BY x), dense_rank() OVER (PARTITION BY s) " ++ t, "row_number() OVER () | RANK() OVER (ORDER BY x) | dense_rank() OVER (PARTITION BY s)", "BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT lag(x) OVER (), lead(s, 2, 'z') OVER (), lag(x, 1, 1.5) OVER (), lag(NULL) OVER (), lag('q') OVER () " ++ t, "lag(x) OVER () | lead(s, 2, 'z') OVER () | lag(x, 1, 1.5) OVER () | lag(NULL) OVER () | lag('q') OVER ()", "BIGINT | VARCHAR | DECIMAL(20,1) | NULL | VARCHAR");
    try expectColumns("SELECT sum(x) OVER (), avg(x) OVER (), count(*) OVER (), min(s) OVER (), max(DISTINCT x) OVER () " ++ t, "sum(x) OVER () | avg(x) OVER () | count(*) OVER () | min(s) OVER () | max(DISTINCT x) OVER ()", "DECIMAL(38,0) | DOUBLE | BIGINT | VARCHAR | BIGINT");
    try expectError("SELECT row_number(x) OVER () " ++ t, .binding, &.{ "row_number", "no arguments" });
    try expectError("SELECT rank(*) OVER ()", .binding, &.{"rank"});
    try expectError("SELECT dense_rank(ALL x) OVER () " ++ t, .binding, &.{ "dense_rank", "ALL" });
    try expectError("SELECT lag() OVER ()", .binding, &.{ "lag", "1 to 3" });
    try expectError("SELECT lead(x, 1, 2, 3) OVER () " ++ t, .binding, &.{"lead"});
    try expectError("SELECT lag(DISTINCT x) OVER () " ++ t, .binding, &.{ "lag", "DISTINCT" });
    try expectError("SELECT lag(x, 1.5) OVER () " ++ t, .type, &.{ "lag", "integer offset", "DECIMAL" });
    try expectError("SELECT lag(x, s) OVER () " ++ t, .type, &.{ "lag", "integer offset", "VARCHAR" });
    try expectError("SELECT lag(x, 'a') OVER () " ++ t, .type, &.{});
    try expectError("SELECT lead(x, 1, s) OVER () " ++ t, .type, &.{ "lead", "BIGINT", "VARCHAR" });
    try expectError("SELECT row_number() " ++ t, .binding, &.{ "row_number", "OVER" });
    try expectError("SELECT LAG(x) " ++ t, .binding, &.{ "lag", "OVER" });
    try expectError("SELECT upper(s) OVER () " ++ t, .binding, &.{ "upper", "OVER" });
    try expectError("SELECT nope(s) OVER () " ++ t, .binding, &.{ "nope", "does not exist" });
    try expectColumns("SELECT first_value(x) OVER (), last_value(s) OVER (), nth_value(s, 2) OVER (), nth_value(x, x) OVER (), ntile(2) OVER (), percent_rank() OVER (), cume_dist() OVER () " ++ t, "first_value(x) OVER () | last_value(s) OVER () | nth_value(s, 2) OVER () | nth_value(x, x) OVER () | ntile(2) OVER () | percent_rank() OVER () | cume_dist() OVER ()", "BIGINT | VARCHAR | VARCHAR | BIGINT | BIGINT | DOUBLE | DOUBLE");
    try expectColumns("SELECT first_value('q') OVER (), nth_value(x, NULL) OVER (), ntile(NULL) OVER () " ++ t, "first_value('q') OVER () | nth_value(x, NULL) OVER () | ntile(NULL) OVER ()", "VARCHAR | BIGINT | BIGINT");
    try expectError("SELECT first_value() OVER ()", .binding, &.{ "first_value", "1 argument" });
    try expectError("SELECT nth_value(x) OVER () " ++ t, .binding, &.{ "nth_value", "2 arguments" });
    try expectError("SELECT last_value(*) OVER ()", .binding, &.{"last_value"});
    try expectError("SELECT nth_value(x, 1.5) OVER () " ++ t, .type, &.{ "nth_value", "integer position", "DECIMAL" });
    try expectError("SELECT ntile(s) OVER () " ++ t, .type, &.{ "ntile", "integer number of buckets", "VARCHAR" });
    try expectError("SELECT ntile() OVER ()", .binding, &.{ "ntile", "1 argument" });
    try expectError("SELECT percent_rank(x) OVER () " ++ t, .binding, &.{ "percent_rank", "no arguments" });
    try expectError("SELECT cume_dist(DISTINCT x) OVER () " ++ t, .binding, &.{ "cume_dist", "DISTINCT" });
    try expectError("SELECT cume_dist() " ++ t, .binding, &.{ "cume_dist", "OVER" });
    try expectError("SELECT first_value(x IGNORE NULLS) " ++ t, .binding, &.{ "first_value", "OVER" });
    try expectError("SELECT sum(s) OVER () " ++ t, .type, &.{ "sum", "VARCHAR" });
    try expectError("SELECT count() OVER () " ++ t, .binding, &.{"count(*)"});
}

test "IGNORE NULLS: the five functions only, also without OVER" {
    const t = "FROM (VALUES (1, 'a')) AS t(x, s)";
    {
        const r = try bindSql("SELECT lag(x) IGNORE NULLS OVER (), lag(x RESPECT NULLS) OVER (), lag(x) OVER (), nth_value(s, 1 IGNORE NULLS) OVER () " ++ t);
        defer freeBound(r);
        const w = r.plan.?.query.window.?;
        // RESPECT NULLS is the default: one call for both.
        try testing.expectEqual(3, w.calls.len);
        try testing.expect(w.calls[0].ignore_nulls);
        try testing.expect(!w.calls[1].ignore_nulls);
        try testing.expect(w.calls[2].ignore_nulls);
    }
    try expectError("SELECT sum(x) IGNORE NULLS OVER () " ++ t, .binding, &.{ "sum", "NULLS" });
    try expectError("SELECT rank() RESPECT NULLS OVER () " ++ t, .binding, &.{ "rank", "NULLS" });
    try expectError("SELECT ntile(2 IGNORE NULLS) OVER () " ++ t, .binding, &.{ "ntile", "NULLS" });
    try expectError("SELECT upper(s) IGNORE NULLS " ++ t, .binding, &.{ "upper", "NULLS" });
    try expectError("SELECT count(*) IGNORE NULLS " ++ t, .binding, &.{ "count", "NULLS" });
    try expectError("SELECT lead(x) IGNORE NULLS " ++ t, .binding, &.{ "lead", "OVER" });
}

test "named windows: resolution, merging, errors, unused definitions" {
    const t = "FROM (VALUES (1, 'a')) AS t(x, s)";
    {
        const r = try bindSql("SELECT sum(x) OVER w, sum(x) OVER (W ORDER BY x), sum(x) OVER v, count(*) OVER (v ROWS 1 PRECEDING) " ++ t ++ " WINDOW w AS (PARTITION BY s), v AS (w ORDER BY x DESC)");
        defer freeBound(r);
        const q = r.plan.?.query;
        const w = q.window.?;
        try testing.expectEqual(4, w.calls.len);
        // Every call is partitioned by s.
        for (w.calls) |c| try testing.expectEqual(1, c.partition.len);
        try testing.expectEqual(0, w.calls[0].order.len);
        try testing.expect(!w.calls[1].order[0].descending);
        try testing.expect(w.calls[2].order[0].descending);
        try testing.expectEqual(.rows, w.calls[3].frame.units);
        try testing.expectEqual(.range, w.calls[2].frame.units);
        // Column names are the calls' text.
        try testing.expectEqualStrings("sum(x) OVER (W ORDER BY x)", q.columns[1].name);
    }
    try expectError("SELECT sum(x) OVER nope " ++ t, .binding, &.{ "nope", "does not exist" });
    try expectError("SELECT 1 " ++ t ++ " WINDOW a AS (b), b AS ()", .binding, &.{ "b", "does not exist" });
    try expectError("SELECT 1 " ++ t ++ " WINDOW w AS (), W AS ()", .binding, &.{"already defined"});
    try expectError("SELECT (SELECT sum(y) OVER w FROM (VALUES (1)) AS i(y)) " ++ t ++ " WINDOW w AS ()", .binding, &.{ "w", "does not exist" });
    try expectError("SELECT * FROM (SELECT sum(x) OVER w FROM (VALUES (1)) AS i(x)) AS d WINDOW w AS ()", .binding, &.{ "w", "does not exist" });
    try expectError("SELECT sum(x) OVER (w ORDER BY x) " ++ t ++ " WINDOW w AS (ORDER BY s)", .binding, &.{ "ORDER BY", "w" });
    try expectError("SELECT sum(x) OVER (w PARTITION BY x) " ++ t ++ " WINDOW w AS ()", .binding, &.{ "PARTITION BY", "w" });
    try expectError("SELECT sum(x) OVER (w) " ++ t ++ " WINDOW w AS (ORDER BY x ROWS 1 PRECEDING)", .binding, &.{ "frame", "w" });
    try expectError("SELECT 1 " ++ t ++ " WINDOW w AS (ORDER BY nope)", .binding, &.{"nope"});
    try expectError("SELECT x " ++ t ++ " GROUP BY x WINDOW w AS (PARTITION BY s)", .binding, &.{ "s", "GROUP BY" });
    try expectError("SELECT 1 " ++ t ++ " WINDOW w AS (ORDER BY x ROWS x PRECEDING)", .binding, &.{"constant"});
    try expectError("SELECT 1 " ++ t ++ " WINDOW w AS (ORDER BY row_number() OVER ())", .binding, &.{"nested"});
    // A definition used as it is keeps its frame; an unused one binds.
    try expectColumns("SELECT sum(x) OVER w AS a " ++ t ++ " WINDOW w AS (ORDER BY x ROWS 1 PRECEDING), u AS (PARTITION BY s)", "a", "DECIMAL(38,0)");
    try expectColumns("SELECT x " ++ t ++ " GROUP BY x WINDOW w AS (ORDER BY x)", "x", "BIGINT");
}

test "window frames: bound frames, offsets, RANGE and GROUPS checks" {
    const t = "FROM (VALUES (1, 'a', 1.5, CAST(2 AS DOUBLE))) AS t(x, s, d, f)";
    {
        const r = try bindSql("SELECT sum(x) OVER (ORDER BY x ROWS BETWEEN 2 PRECEDING AND 1.5 FOLLOWING EXCLUDE TIES), sum(x) OVER (ORDER BY x RANGE BETWEEN 0.25 PRECEDING AND '3' FOLLOWING), sum(x) OVER (ORDER BY f RANGE 1 PRECEDING), sum(x) OVER (ORDER BY d GROUPS CURRENT ROW), rank() OVER (ORDER BY x ROWS 1 PRECEDING), sum(x) OVER (ORDER BY x) " ++ t);
        defer freeBound(r);
        const w = r.plan.?.query.window.?;
        const rows = w.calls[0].frame;
        try testing.expectEqual(.rows, rows.units);
        try testing.expectEqual(.ties, rows.exclude);
        try testing.expectEqual(.preceding, rows.start.kind);
        try testing.expect(rows.start.offset.?.type.eql(.bigint));
        try testing.expect(rows.end.offset.?.type.eql(.bigint));
        // RANGE: offsets in the type the key is compared in.
        const range = w.calls[1].frame;
        try testing.expect(range.range_type.eql(types.sql_type.decimal(38, 2)));
        try testing.expect(range.start.offset.?.type.eql(range.range_type));
        try testing.expect(range.end.offset.?.type.eql(range.range_type));
        try testing.expect(w.calls[2].frame.range_type.eql(.double));
        try testing.expectEqual(.groups, w.calls[3].frame.units);
        try testing.expectEqual(.current_row, w.calls[3].frame.end.kind);
        // Ranking functions ignore frames: the default.
        try testing.expectEqual(.range, w.calls[4].frame.units);
        try testing.expectEqual(.unbounded_preceding, w.calls[4].frame.start.kind);
        try testing.expectEqual(.range, w.calls[5].frame.units);
        try testing.expect(w.calls[5].frame.start.offset == null);
    }
    {
        // Calls that differ only in their frame are two calls; the
        // specification (one sort) is shared at execution.
        const r = try bindSql("SELECT sum(x) OVER (ORDER BY x ROWS 1 PRECEDING), sum(x) OVER (ORDER BY x ROWS 2 PRECEDING), sum(x) OVER (ORDER BY x ROWS 1 PRECEDING), row_number() OVER (ORDER BY x ROWS 1 PRECEDING), row_number() OVER (ORDER BY x) " ++ t);
        defer freeBound(r);
        try testing.expectEqual(3, r.plan.?.query.window.?.calls.len);
    }
    try expectError("SELECT sum(x) OVER (ORDER BY x ROWS x PRECEDING) " ++ t, .binding, &.{ "frame offset", "constant", "x" });
    try expectError("SELECT sum(x) OVER (ORDER BY x ROWS count(*) PRECEDING) " ++ t, .binding, &.{"window frames"});
    try expectError("SELECT sum(x) OVER (ORDER BY x ROWS row_number() OVER () PRECEDING) " ++ t, .binding, &.{"window frames"});
    try expectError("SELECT sum(x) OVER (ORDER BY x ROWS 'a' PRECEDING) " ++ t, .type, &.{});
    try expectError("SELECT sum(x) OVER (ORDER BY x ROWS true PRECEDING) " ++ t, .type, &.{ "frame offset", "BOOLEAN" });
    try expectError("SELECT (SELECT sum(y) OVER (ORDER BY y ROWS x PRECEDING) FROM (VALUES (1)) AS i(y)) " ++ t, .binding, &.{});
    try expectError("SELECT sum(x) OVER (ORDER BY x, s RANGE 1 PRECEDING) " ++ t, .binding, &.{ "RANGE", "ORDER BY" });
    try expectError("SELECT sum(x) OVER (RANGE BETWEEN CURRENT ROW AND 1 FOLLOWING) " ++ t, .binding, &.{ "RANGE", "ORDER BY" });
    try expectError("SELECT sum(x) OVER (ORDER BY s RANGE 1 PRECEDING) " ++ t, .type, &.{ "RANGE", "VARCHAR" });
    try expectError("SELECT sum(x) OVER (ORDER BY x RANGE 'a' PRECEDING) " ++ t, .type, &.{"RANGE"});
    try expectError("SELECT sum(x) OVER (ORDER BY x RANGE s PRECEDING) " ++ t, .binding, &.{"constant"});
    try expectError("SELECT sum(x) OVER (ORDER BY x RANGE true PRECEDING) " ++ t, .type, &.{ "RANGE", "BOOLEAN" });
    try expectError("SELECT sum(x) OVER (GROUPS CURRENT ROW) " ++ t, .binding, &.{ "GROUPS", "ORDER BY" });
    // Without offsets, RANGE and ROWS need no window order.
    try expectColumns("SELECT sum(x) OVER (RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS a, sum(x) OVER (ROWS UNBOUNDED PRECEDING) AS b " ++ t, "a | b", "DECIMAL(38,0) | DECIMAL(38,0)");
}

test "window functions: identical calls once, shared inputs, aliases, constants" {
    {
        const r = try bindSql("SELECT x, sum(x) OVER (PARTITION BY s ORDER BY x), SUM(x) OVER (PARTITION BY s ORDER BY x) + 1, rank() OVER (PARTITION BY s ORDER BY x DESC) FROM (VALUES (1, 'a')) AS t(x, s) ORDER BY sum(x) OVER (PARTITION BY s ORDER BY x)");
        defer freeBound(r);
        const q = r.plan.?.query;
        const w = q.window.?;
        try testing.expectEqual(2, w.calls.len);
        // Inputs x and s once each.
        try testing.expectEqual(2, w.inputs.len);
        try testing.expectEqual(0, w.calls[0].args[0].kind.column);
        try testing.expectEqualSlices(u32, &.{1}, w.calls[0].partition);
        try testing.expectEqual(0, w.calls[1].order[0].column);
        try testing.expect(w.calls[1].order[0].descending);
        // Projections over inputs ++ results.
        try testing.expectEqual(0, q.projections[0].kind.column);
        try testing.expectEqual(2, q.projections[1].kind.column);
        try testing.expectEqual(2, q.projections[2].kind.arith.left.kind.column);
        try testing.expectEqual(3, q.projections[3].kind.column);
        // ORDER BY reuses the select-list column.
        try testing.expectEqual(0, q.hidden);
        try testing.expectEqual(1, q.order[0].column);
    }
    {
        // A bare name: the input column first, else an alias bound so far;
        // an integer is a constant.
        const r = try bindSql("SELECT x % 2 AS p, -x AS x, sum(x) OVER (PARTITION BY p ORDER BY x), count(*) OVER (ORDER BY 1) FROM (VALUES (1)) AS t(x)");
        defer freeBound(r);
        const w = r.plan.?.query.window.?;
        try testing.expect(w.inputs[w.calls[0].partition[0]].kind == .arith);
        try testing.expectEqual(0, w.inputs[w.calls[0].order[0].column].kind.column);
        try testing.expect(w.inputs[w.calls[1].order[0].column].kind == .constant);
    }
    // An alias defined later is not visible yet (as in DuckDB).
    try expectError("SELECT sum(x) OVER (PARTITION BY p), x % 2 AS p FROM (VALUES (1)) AS t(x)", .binding, &.{"p"});
}

test "window functions: grouped levels, ungrouped columns, Parquet columns read" {
    {
        const r = try bindSql("SELECT g, sum(sum(x)) OVER (), rank() OVER (ORDER BY count(*) DESC) FROM (VALUES ('a', 1)) AS t(g, x) GROUP BY g");
        defer freeBound(r);
        const q = r.plan.?.query;
        const g = grouping(r);
        // The aggregates inside the windows belong to the level.
        try testing.expectEqual(2, g.aggregates.len);
        const w = q.window.?;
        // Inputs over the grouped row: sum(x), count(*), then the key g.
        try testing.expectEqual(1, w.inputs[w.calls[0].args[0].kind.column].kind.column);
        try testing.expectEqual(2, w.inputs[w.calls[1].order[0].column].kind.column);
        try testing.expectEqual(0, w.inputs[q.projections[0].kind.column].kind.column);
    }
    {
        // An aggregate with OVER does not group.
        const r = try bindSql("SELECT x, count(*) OVER () FROM (VALUES (1)) AS t(x)");
        defer freeBound(r);
        try testing.expect(r.plan.?.query.aggregation == null);
    }
    try expectError("SELECT x, sum(y) OVER (PARTITION BY x) FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x", .binding, &.{ "\"y\"", "GROUP BY" });
    try expectError("SELECT x, rank() OVER (ORDER BY y) FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x", .binding, &.{ "\"y\"", "GROUP BY" });
    try expectError("SELECT sum(x) OVER (), count(*) FROM (VALUES (1)) AS t(x)", .binding, &.{ "\"x\"", "GROUP BY" });
    {
        // Only the columns the window and projections use are read.
        const r = try bindSql("SELECT name, rank() OVER (ORDER BY age) FROM 'testdata/people.parquet'");
        defer freeBound(r);
        try testing.expectEqualSlices(bool, &.{ false, true, true, false }, r.plan.?.query.source.parquet.read);
    }
}

fn grouping(r: *const Bound) *const bound.Aggregation {
    return r.plan.?.query.aggregation.?;
}

test "aggregates: identical calls are computed once; placeholders become grouped columns" {
    const r = try bindSql("SELECT count(*), COUNT(*) + 1, sum(x), sum(DISTINCT x), sum(x) * 2, count(x) FROM (VALUES (1)) AS t(x) ORDER BY sum(x)");
    defer freeBound(r);
    const q = r.plan.?.query;
    const g = grouping(r);
    try testing.expectEqual(0, g.keys.len);
    try testing.expectEqual(4, g.aggregates.len);
    try testing.expect(g.aggregates[0].function == .count_star);
    try testing.expectEqual(0, g.aggregates[0].args.len);
    try testing.expect(g.aggregates[1].function == .sum and !g.aggregates[1].distinct);
    try testing.expect(g.aggregates[2].function == .sum and g.aggregates[2].distinct);
    try testing.expect(g.aggregates[3].function == .count);
    try testing.expectEqual(0, q.projections[0].kind.column);
    try testing.expectEqual(0, q.projections[1].kind.arith.left.kind.column);
    try testing.expectEqual(1, q.projections[2].kind.column);
    try testing.expectEqual(1, q.projections[4].kind.arith.left.kind.column);
    // ORDER BY sum(x) reuses the select-list column.
    try testing.expectEqual(0, q.hidden);
    try testing.expectEqual(2, q.order[0].column);
    try testing.expect(q.having == null);
}

fn expectSets(sql: []const u8, keys: usize, expected: []const []const u32) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    const g = grouping(r);
    try testing.expectEqual(keys, g.keys.len);
    try testing.expectEqual(expected.len, g.sets.len);
    for (expected, g.sets) |e, set| try testing.expectEqualSlices(u32, e, set);
}

test "grouping sets: expansion order, cross product, dedup of keys" {
    const t = " FROM (VALUES (1, 2, 3)) AS t(a, b, c) ";
    // A plain GROUP BY (keys and lists) has no sets; keys are deduplicated.
    try expectSets("SELECT 1" ++ t ++ "GROUP BY a, (b, a), (), c", 3, &.{});
    // ROLLUP from all items down to none; a list item is kept together.
    try expectSets("SELECT 1" ++ t ++ "GROUP BY ROLLUP (a, (b, c))", 3, &.{ &.{ 0, 1, 2 }, &.{0}, &.{} });
    // CUBE in PostgreSQL's order: the first item in the first half.
    try expectSets("SELECT 1" ++ t ++ "GROUP BY CUBE (a, b)", 2, &.{ &.{ 0, 1 }, &.{0}, &.{1}, &.{} });
    // Elements combine by cross product; a key in both merges.
    try expectSets("SELECT 1" ++ t ++ "GROUP BY a, ROLLUP (b, a)", 2, &.{ &.{ 0, 1 }, &.{ 0, 1 }, &.{0} });
    // GROUPING SETS concatenates, keeps duplicates, nests.
    try expectSets("SELECT 1" ++ t ++ "GROUP BY GROUPING SETS ((a), (a), (), GROUPING SETS (b, CUBE (c)))", 3, &.{ &.{0}, &.{0}, &.{}, &.{1}, &.{2}, &.{} });
    // Keys bound by position and alias are the same key as the expression.
    try expectSets("SELECT a + 1 AS p" ++ t ++ "GROUP BY ROLLUP (1, p, a + 1)", 1, &.{ &.{0}, &.{0}, &.{0}, &.{} });
    // One set of all keys is a plain GROUP BY.
    try expectSets("SELECT 1" ++ t ++ "GROUP BY GROUPING SETS ((a, b))", 2, &.{});
}

/// Binds `sql` and checks the number of keys, the sets, and, per visible
/// projection, the key column it became (`null`: something else).
fn expectItemKeys(sql: []const u8, keys: usize, sets: []const []const u32, columns: []const ?u32) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    const g = grouping(r);
    try testing.expectEqual(keys, g.keys.len);
    try testing.expectEqual(sets.len, g.sets.len);
    for (sets, g.sets) |e, set| try testing.expectEqualSlices(u32, e, set);
    for (columns, r.plan.?.query.projections[0..columns.len]) |c, p| {
        if (c) |k| {
            try testing.expectEqual(k, p.kind.column);
        } else try testing.expect(p.kind != .column);
    }
}

test "grouping sets: keys per select-list item; equal keys under coalesce" {
    const t = " FROM (VALUES (1)) AS t(g) ";
    // Aliases and positions of equal expressions are keys of their own.
    try expectItemKeys("SELECT g AS a1, g AS a2" ++ t ++ "GROUP BY a1, ROLLUP (a2)", 2, &.{ &.{ 0, 1 }, &.{0} }, &.{ 0, 1 });
    try expectItemKeys("SELECT g AS a1, g AS a2" ++ t ++ "GROUP BY 1, ROLLUP (2)", 2, &.{ &.{ 0, 1 }, &.{0} }, &.{ 0, 1 });
    // An expression key is the first equal item's key.
    try expectItemKeys("SELECT g AS a1, g AS a2" ++ t ++ "GROUP BY g, ROLLUP (a2)", 2, &.{ &.{ 0, 1 }, &.{0} }, &.{ 0, 1 });
    // ... so a1 and g are one key, and a2 is no key: g's only key column.
    try expectItemKeys("SELECT g AS a1, g AS a2" ++ t ++ "GROUP BY a1, ROLLUP (g)", 1, &.{ &.{0}, &.{0} }, &.{ 0, 0 });
    // A plain GROUP BY merges equal keys.
    try expectItemKeys("SELECT g AS a1, g AS a2" ++ t ++ "GROUP BY a1, a2", 1, &.{}, &.{ 0, 0 });
    // Not a key itself, g * 10 sees coalesce(a2, a1) in key order.
    const r = try bindSql("SELECT g AS a1, g AS a2, g * 10 AS h" ++ t ++ "GROUP BY ROLLUP (a2, a1)");
    defer freeBound(r);
    const g = grouping(r);
    try testing.expectEqual(2, g.keys.len);
    const h = r.plan.?.query.projections[2].kind.arith;
    const call = h.left.kind.call;
    try testing.expectEqual(bound.Function.coalesce, call.function);
    try testing.expectEqual(2, call.args.len);
    try testing.expectEqual(0, call.args[0].kind.column);
    try testing.expectEqual(1, call.args[1].kind.column);
    // a1 is key 1 (bound second), a2 key 0.
    try testing.expectEqual(1, r.plan.?.query.projections[0].kind.column);
    try testing.expectEqual(0, r.plan.?.query.projections[1].kind.column);
}

test "grouping sets: at most 4096, checked before expanding" {
    const t = " FROM (VALUES (1)) AS t(n) ";
    const r = try bindSql("SELECT 1" ++ t ++ "GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n)");
    defer freeBound(r);
    try testing.expectEqual(4096, grouping(r).sets.len);
    try expectError("SELECT 1" ++ t ++ "GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n, n)", .binding, &.{"4096"});
    try expectError("SELECT 1" ++ t ++ "GROUP BY ROLLUP (n, n), CUBE (n, n, n, n, n, n, n, n, n, n, n)", .binding, &.{"4096"});
    // 64 nested CUBEs of 64 items would overflow any count.
    try expectError("SELECT 1" ++ t ++ "GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n, n), CUBE (n, n)", .binding, &.{"4096"});
    try expectError("SELECT 1" ++ t ++ "GROUP BY ROLLUP (n, max(n))", .binding, &.{"GROUP BY"});
}

test "grouping(): a stateless aggregate over keys; FILTER is part of a call" {
    {
        const r = try bindSql("SELECT grouping(a, b), grouping(a, b), count(*) FILTER (WHERE a > 1), count(*) FILTER (WHERE a > 2), count(*) FROM (VALUES (1, 2)) AS t(a, b) GROUP BY ROLLUP (a, b)");
        defer freeBound(r);
        const g = grouping(r);
        try testing.expectEqual(4, g.aggregates.len);
        try testing.expect(g.aggregates[0].function == .grouping);
        try testing.expectEqual(SqlType.integer, g.aggregates[0].type);
        try testing.expect(g.aggregates[1].filter != null and g.aggregates[2].filter != null);
        try testing.expect(g.aggregates[3].filter == null);
        try testing.expectEqual(SqlType.boolean, g.aggregates[1].filter.?.type);
    }
    // FILTER columns are outer when the arguments' are: an outer aggregate.
    {
        const r = try bindSql("SELECT (SELECT count(*) FILTER (WHERE o.x > 1)) FROM (VALUES (1)) AS o(x)");
        defer freeBound(r);
        try testing.expectEqual(1, grouping(r).aggregates.len);
    }
    // A window aggregate's filter is its last argument.
    {
        const r = try bindSql("SELECT sum(x) FILTER (WHERE x > 1) OVER () FROM (VALUES (1)) AS t(x)");
        defer freeBound(r);
        const call = r.plan.?.query.window.?.calls[0];
        try testing.expectEqual(2, call.args.len);
        try testing.expectEqual(1, call.function.aggregate.args.len);
        try testing.expect(bound.sameExpr(call.function.aggregate.filter.?, call.args[1]));
    }
    try expectError("SELECT grouping(b) FROM (VALUES (1, 2)) AS t(a, b) GROUP BY a", .binding, &.{ "grouping", "GROUP BY", "b" });
    try expectError("SELECT grouping(a) FROM (VALUES (1)) AS t(a)", .binding, &.{ "grouping", "GROUP BY" });
    try expectError("SELECT sum(a) FILTER (WHERE a) FROM (VALUES (1)) AS t(a)", .type, &.{ "FILTER", "BOOLEAN" });
    try expectError("SELECT upper(a) FILTER (WHERE true) FROM (VALUES ('x')) AS t(a)", .binding, &.{ "FILTER", "upper" });
}

test "GROUP BY ALL and ORDER BY ALL" {
    {
        const r = try bindSql("SELECT a, 1, a, b + 1, sum(b), a + sum(b) FROM (VALUES (1, 2)) AS t(a, b) GROUP BY ALL ORDER BY ALL DESC");
        defer freeBound(r);
        const g = grouping(r);
        // a (once) and b + 1; constants and aggregates are no keys.
        try testing.expectEqual(2, g.keys.len);
        const q = r.plan.?.query;
        try testing.expectEqual(6, q.order.len);
        for (q.order, 0..) |k, i| {
            try testing.expectEqual(@as(u32, @intCast(i)), k.column);
            try testing.expect(k.descending and !k.nulls_first);
        }
        try testing.expectEqual(0, q.hidden);
    }
    {
        // No keys and no aggregate: not grouped.
        const r = try bindSql("SELECT 1 FROM (VALUES (1)) AS t(a) GROUP BY ALL");
        defer freeBound(r);
        try testing.expect(r.plan.?.query.aggregation == null);
    }
    try expectError("SELECT a, sum(b) + b FROM (VALUES (1, 2)) AS t(a, b) GROUP BY ALL", .binding, &.{ "b", "GROUP BY" });
}

test "GROUP BY keys: positions, names, aliases, expressions" {
    {
        // A position is its select-list expression; the projection becomes the key.
        const r = try bindSql("SELECT x % 2 AS p, count(*) FROM (VALUES (1)) AS t(x) GROUP BY 1");
        defer freeBound(r);
        const g = grouping(r);
        try testing.expectEqual(1, g.keys.len);
        try testing.expect(g.keys[0].kind == .arith);
        const p = r.plan.?.query.projections;
        try testing.expectEqual(0, p[0].kind.column);
        try testing.expectEqual(1, p[1].kind.column);
    }
    {
        // A bare alias; an input column of that name wins over it.
        const r = try bindSql("SELECT x % 2 AS p, -x AS x FROM (VALUES (1)) AS t(x) GROUP BY p, x");
        defer freeBound(r);
        const g = grouping(r);
        try testing.expect(g.keys[0].kind == .arith);
        try testing.expectEqual(0, g.keys[1].kind.column);
        const p = r.plan.?.query.projections;
        try testing.expectEqual(0, p[0].kind.column);
        try testing.expectEqual(1, p[1].kind.neg.kind.column);
    }
    {
        // Expressions match keys top-down: x % 2 * 10 uses key x % 2.
        const r = try bindSql("SELECT x + 1, x % 2 * 10 FROM (VALUES (1)) AS t(x) GROUP BY x, x % 2");
        defer freeBound(r);
        const p = r.plan.?.query.projections;
        try testing.expectEqual(0, p[0].kind.arith.left.kind.column);
        try testing.expectEqual(1, p[1].kind.arith.left.kind.column);
    }
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) GROUP BY 3", .binding, &.{ "3", "1 column" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) GROUP BY 0", .binding, &.{"0"});
    try expectError("SELECT count(*) FROM (VALUES (1)) AS t(x) GROUP BY 1", .binding, &.{ "GROUP BY", "count(*)", "aggregate" });
    try expectError("SELECT count(*) AS n FROM (VALUES (1)) AS t(x) GROUP BY n", .binding, &.{ "GROUP BY", "aggregate" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) GROUP BY count(*)", .binding, &.{"GROUP BY"});
    try expectError("SELECT x % 2 AS p FROM (VALUES (1)) AS t(x) GROUP BY p + 0", .binding, &.{ "\"p\"", "whole GROUP BY key" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) GROUP BY nope", .binding, &.{"nope"});
}

test "HAVING: aliases, input columns first, BOOLEAN" {
    {
        const r = try bindSql("SELECT x, count(*) AS n FROM (VALUES (1)) AS t(x) GROUP BY x HAVING n > 1 AND max(x) > 0");
        defer freeBound(r);
        const g = grouping(r);
        try testing.expectEqual(2, g.aggregates.len);
        const h = r.plan.?.query.having.?.kind.logic;
        try testing.expectEqual(1, h.left.kind.compare.left.kind.column);
        try testing.expectEqual(2, h.right.kind.compare.left.kind.column);
    }
    {
        // HAVING alone groups into one group.
        const r = try bindSql("SELECT 1 AS one FROM (VALUES (1)) AS t(x) HAVING true");
        defer freeBound(r);
        try testing.expectEqual(0, grouping(r).keys.len);
        try testing.expectEqual(0, grouping(r).aggregates.len);
    }
    {
        // An input column wins over an alias of the same name.
        const r = try bindSql("SELECT count(*) AS x FROM (VALUES (5)) AS t(x) GROUP BY x HAVING x > 5");
        defer freeBound(r);
        try testing.expectEqual(0, r.plan.?.query.having.?.kind.compare.left.kind.column);
    }
    try expectError("SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING count(*)", .type, &.{ "HAVING", "BIGINT" });
    try expectError("SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING x > 0", .binding, &.{ "\"x\"", "GROUP BY" });
}

test "grouped queries: ungrouped columns, ORDER BY, DISTINCT, Parquet columns read" {
    try expectError("SELECT x, y FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x", .binding, &.{ "\"y\"", "GROUP BY" });
    try expectError("SELECT count(*), x FROM (VALUES (1)) AS t(x)", .binding, &.{ "\"x\"", "GROUP BY" });
    try expectError("SELECT * FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x", .binding, &.{ "\"y\"", "GROUP BY" });
    try expectError("SELECT x FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x ORDER BY y", .binding, &.{ "\"y\"", "GROUP BY" });
    try expectError("SELECT 1 + x FROM (VALUES (1)) AS t(x) GROUP BY x + 1", .binding, &.{ "\"x\"", "GROUP BY" });
    // ORDER BY an aggregate outside the select list: a hidden column over the grouped row.
    try expectOrder("SELECT x FROM (VALUES (1)) AS t(x) GROUP BY x ORDER BY count(*) DESC", &.{.{ .column = 1, .descending = true, .nulls_first = false }}, 1);
    try expectError("SELECT DISTINCT x FROM (VALUES (1)) AS t(x) GROUP BY x ORDER BY count(*)", .binding, &.{"DISTINCT"});
    try expectOrder("SELECT DISTINCT count(*) AS n FROM (VALUES (1)) AS t(x) GROUP BY x ORDER BY n", &.{.{ .column = 0, .descending = false, .nulls_first = false }}, 0);
    // Not grouped: unchanged.
    {
        const r = try bindSql("SELECT x FROM (VALUES (1)) AS t(x)");
        defer freeBound(r);
        try testing.expect(r.plan.?.query.aggregation == null);
    }
    // Parquet: only the filter, keys and aggregate arguments are read.
    {
        const r = try bindSql("SELECT age % 2 AS k, count(*), max(name) FROM 'testdata/people.parquet' WHERE id > 0 GROUP BY k");
        defer freeBound(r);
        const q = r.plan.?.query;
        const read = q.source.parquet.read;
        var used: usize = 0;
        for (read) |x| used += @intFromBool(x);
        try testing.expectEqual(3, used);
    }
    {
        const r = try bindSql("SELECT count(*) FROM 'testdata/people.parquet'");
        defer freeBound(r);
        for (r.plan.?.query.source.parquet.read) |x| try testing.expect(!x);
    }
}

const L = "(VALUES (1, 'a'), (2, 'b'), (NULL, 'n')) AS l(k, x)";
const R = "(VALUES (2, 'c'), (3, 'd'), (NULL, 'm')) AS r(k, y)";

test "joins: output columns, * and t.* order, merged USING columns" {
    try expectColumns("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " ON l.k = r.k", "k | x | k | y", "BIGINT | VARCHAR | BIGINT | VARCHAR");
    try expectColumns("SELECT r.*, l.x FROM " ++ L ++ " JOIN " ++ R ++ " ON l.k = r.k", "k | y | x", "BIGINT | VARCHAR | VARCHAR");
    try expectColumns("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " USING (k)", "k | x | y", "BIGINT | VARCHAR | VARCHAR");
    try expectColumns("SELECT l.* FROM " ++ L ++ " JOIN " ++ R ++ " USING (k)", "k | x", "BIGINT | VARCHAR");
    try expectColumns("SELECT * FROM " ++ L ++ " NATURAL FULL JOIN " ++ R, "k | x | y", "BIGINT | VARCHAR | VARCHAR");
    try expectColumns("SELECT * FROM (VALUES (1, 1, 'p')) AS l(a, b, x) JOIN (VALUES (2, 1, 'r')) AS r(b, a, y) USING (b, a)", "b | a | x | y", "BIGINT | BIGINT | VARCHAR | VARCHAR");
    // The merged column has the type both sides are compared in.
    try expectColumns("SELECT k, l.k, r.k FROM (VALUES (1)) AS l(k) FULL JOIN (VALUES (2.5)) AS r(k) USING (k)", "k | k | k", "DECIMAL(20,1) | BIGINT | DECIMAL(2,1)");
    // Nested USING: the second join merges the first one's merged column.
    try expectColumns("SELECT * FROM (VALUES (1, 'a')) AS a(k, x) JOIN (VALUES (1, 'b')) AS b(k, y) USING (k) JOIN (VALUES (1, 'c')) AS c(k, z) USING (k)", "k | x | y | z", "BIGINT | VARCHAR | VARCHAR | VARCHAR");
    // Comma items, parenthesized joins, Parquet inputs (without the virtual filename).
    try expectColumns("SELECT * FROM (VALUES (1)) AS a(x), ((VALUES (2)) AS b(y) CROSS JOIN (VALUES (3)) AS c(z))", "x | y | z", "BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT * FROM 'testdata/people.parquet' AS p JOIN (VALUES (1)) AS v(id) USING (id)", "id | name | age", "BIGINT | VARCHAR | INTEGER");
    try expectColumns("SELECT x, r.y, l.k AS lk FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k", "x | y | lk", "VARCHAR | VARCHAR | BIGINT");
}

test "joins: binding errors" {
    // Names.
    try expectError("SELECT k FROM (VALUES (1)) AS l(k) JOIN (VALUES (1)) AS r(k) ON l.k = r.k", .binding, &.{"ambiguous"});
    try expectError("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (2)) AS A(y)", .binding, &.{ "\"a\"", "more than once", "AS" });
    try expectError("SELECT 1 FROM 'testdata/people.parquet' JOIN 'testdata/people.parquet' ON true", .binding, &.{ "\"people\"", "more than once" });
    try expectError("SELECT 1 FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON a.x = c.z JOIN (VALUES (1)) AS c(z) ON true", .binding, &.{ "\"c\"", "JOIN condition" });
    try expectError("SELECT 1 FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON a.x = q.z", .binding, &.{ "\"q\"", "not in FROM" });
    try expectError("SELECT l.k FROM " ++ L ++ " JOIN " ++ R ++ " USING (k) WHERE r.nope = 1", .binding, &.{"nope"});
    // ON.
    try expectError("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " ON l.k", .type, &.{ "ON", "BIGINT" });
    try expectError("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " ON count(*) > 0", .binding, &.{ "JOIN", "count(*)" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES ('1')) AS b(k) ON a.k = b.k", .type, &.{ "BIGINT", "VARCHAR" });
    // USING and NATURAL.
    try expectError("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " USING (x)", .binding, &.{ "\"x\"", "USING", "right" });
    try expectError("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " USING (y)", .binding, &.{ "\"y\"", "USING", "left" });
    try expectError("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " USING (k, K)", .binding, &.{ "\"K\"", "more than once" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES (1)) AS b(k) ON true JOIN (VALUES (1)) AS c(k) USING (k)", .binding, &.{ "\"k\"", "ambiguous" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES ('1')) AS b(k) USING (k)", .type, &.{ "BIGINT", "VARCHAR" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(k) NATURAL JOIN (VALUES (2)) AS b(j)", .binding, &.{ "NATURAL", "CROSS JOIN" });
    // A merged-away column is found only qualified.
    try expectError("SELECT * FROM " ++ L ++ " JOIN " ++ R ++ " USING (k) JOIN (VALUES (1)) AS s(z) USING (x)", .binding, &.{ "\"x\"", "right" });
}

test "joins: comma items referenced from a later ON (design D6)" {
    // Inner and left joins on the item's leftmost path: rebound with the
    // earlier items on the left; the condition becomes the join's key.
    {
        const r = try bindSql("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) LEFT JOIN (VALUES (1)) AS c(z) ON a.x = c.z");
        defer freeBound(r);
        const top = r.plan.?.query.source.join;
        try testing.expectEqual(ast.JoinKind.left, top.kind);
        try testing.expectEqual(2, top.left.columns.len);
        try testing.expectEqual(ast.JoinKind.cross, top.left.source.join.kind);
        try testing.expectEqual(1, top.left_keys.len);
        try testing.expectEqual(0, top.left_keys[0].kind.column);
        try testing.expectEqual(0, top.right_keys[0].kind.column);
    }
    // Without a reference: a cross join of the items, the right join inside.
    {
        const r = try bindSql("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (10)) AS b(y) RIGHT JOIN (VALUES (10)) AS c(z) ON b.y = c.z");
        defer freeBound(r);
        const top = r.plan.?.query.source.join;
        try testing.expectEqual(ast.JoinKind.cross, top.kind);
        try testing.expectEqual(ast.JoinKind.right, top.right.source.join.kind);
    }
    // A right or full join on the way, or a join in parentheses: an error.
    try expectError("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) RIGHT JOIN (VALUES (1)) AS c(z) ON a.x = c.z", .binding, &.{ "\"a\"", "RIGHT JOIN", "CROSS JOIN" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) JOIN (VALUES (1)) AS c(z) ON a.x = c.z FULL JOIN (VALUES (1)) AS d(w) ON true", .binding, &.{ "\"a\"", "FULL JOIN" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) JOIN ((VALUES (1)) AS c(z) JOIN (VALUES (1)) AS d(w) ON a.x = d.w) ON true", .binding, &.{"\"a\""});
    // A name both the item and an earlier item have means the item's own.
    {
        const r = try bindSql("SELECT * FROM (VALUES (1)) AS a(z), (VALUES (1)) AS b(y) JOIN (VALUES (1)) AS c(z) ON y = z");
        defer freeBound(r);
        try testing.expectEqual(ast.JoinKind.cross, r.plan.?.query.source.join.kind);
    }
    // Derived tables do not see the earlier items.
    try expectError("SELECT * FROM (VALUES (1)) AS a(x), (SELECT 1 FROM (VALUES (1)) AS b(y) JOIN (VALUES (1)) AS c(z) ON a.x = c.z) AS s", .binding, &.{"\"a\""});
}

test "joins: conditions become keys and residuals; WHERE is pushed down" {
    const r = try bindSql("SELECT 1 FROM " ++ L ++ " JOIN " ++ R ++ " ON l.k = r.k AND r.y > l.x AND l.x <> 'z' WHERE r.y <> 'q' AND l.k + r.k > 0 AND 1 = 1");
    defer freeBound(r);
    const q = r.plan.?.query;
    const j = q.source.join;
    try testing.expectEqual(1, j.left_keys.len);
    try testing.expectEqual(0, j.left_keys[0].kind.column);
    try testing.expectEqual(0, j.right_keys[0].kind.column);
    // The residual: r.y > l.x AND l.k + r.k > 0 (over the pair row).
    try testing.expect(j.residual.?.kind == .logic);
    // One-sided conjuncts filter the inputs, with the inputs' own indexes.
    try testing.expectEqual(1, j.left.filter.?.kind.compare.left.kind.column);
    try testing.expectEqual(1, j.right.filter.?.kind.compare.left.kind.column);
    // The constant conjunct stays in the level's filter.
    try testing.expect(q.filter.?.kind == .compare);

    // Outer joins: nothing is pushed into the NULL-supplying side.
    const o = try bindSql("SELECT 1 FROM " ++ L ++ " LEFT JOIN " ++ R ++ " ON l.k = r.k AND l.x = 'a' AND r.y = 'c' WHERE r.k IS NULL AND l.k > 0");
    defer freeBound(o);
    const oj = o.plan.?.query.source.join;
    try testing.expect(oj.right.filter != null); // r.y = 'c' from ON
    try testing.expect(oj.left.filter != null); // l.k > 0 from WHERE
    try testing.expect(oj.residual != null); // l.x = 'a' stays in the condition
    try testing.expect(o.plan.?.query.filter != null); // r.k IS NULL stays above

    // USING on a full join: the merged column is coalesce(l.k, r.k), so a
    // WHERE on it stays above.
    const f = try bindSql("SELECT 1 FROM " ++ L ++ " FULL JOIN " ++ R ++ " USING (k) WHERE k > 1");
    defer freeBound(f);
    const fj = f.plan.?.query.source.join;
    try testing.expectEqual(1, fj.merged.len);
    try testing.expectEqual(bound.Function.coalesce, fj.merged[0].kind.call.function);
    try testing.expect(fj.left.filter == null and fj.right.filter == null);
    try testing.expect(f.plan.?.query.filter != null);
    // On an inner join it is the left column: pushed into the left input.
    const i = try bindSql("SELECT 1 FROM " ++ L ++ " JOIN " ++ R ++ " USING (k) WHERE k > 1");
    defer freeBound(i);
    try testing.expect(i.plan.?.query.source.join.left.filter != null);
    try testing.expect(i.plan.?.query.filter == null);
}

test "joins: a condition common to every branch of an OR is a key (or-join-keys)" {
    // Scenario: A condition common to every branch is a join key.
    const r = try bindSql("SELECT a.k, a.x, b.y FROM (VALUES (1, 'p'), (2, 'q'), (3, 'r'), (NULL, 's')) AS a(k, x), (VALUES (1, 10), (2, 20), (3, 30), (NULL, 40)) AS b(k, y) WHERE (a.k = b.k AND a.x = 'p') OR (a.k = b.k AND b.y >= 30) ORDER BY a.k");
    defer freeBound(r);
    const j = r.plan.?.query.source.join;
    try testing.expectEqual(1, j.left_keys.len);
    try testing.expectEqual(0, j.left_keys[0].kind.column);
    try testing.expectEqual(0, j.right_keys[0].kind.column);
    // The residual is the rest of the OR: a.x = 'p' OR b.y >= 30.
    const res = j.residual.?.kind.logic;
    try testing.expect(!res.is_and);
    try testing.expectEqual(1, res.left.kind.compare.left.kind.column);
    try testing.expectEqual(3, res.right.kind.compare.left.kind.column);
    try testing.expect(r.plan.?.query.filter == null);

    // Scenario: A branch made only of common conditions drops the OR.
    const d = try bindSql("SELECT a.k, b.y FROM (VALUES (1), (2), (3), (NULL)) AS a(k), (VALUES (1, 10), (2, 20), (3, 30), (NULL, 40)) AS b(k, y) WHERE a.k = b.k OR (a.k = b.k AND b.y > 100) ORDER BY a.k");
    defer freeBound(d);
    const dj = d.plan.?.query.source.join;
    try testing.expectEqual(1, dj.left_keys.len);
    try testing.expect(dj.residual == null);
    try testing.expect(dj.left.filter == null and dj.right.filter == null);

    // Scenario: OR conditions in a join of three inputs.
    const t = try bindSql("SELECT a.k, c.z FROM (VALUES (1), (2)) AS a(k), (VALUES (1), (2)) AS b(k), (VALUES (1, 'x'), (2, 'y')) AS c(k, z) WHERE (a.k = b.k AND b.k = c.k AND c.z = 'x') OR (a.k = b.k AND b.k = c.k AND a.k = 2) ORDER BY a.k");
    defer freeBound(t);
    const top = t.plan.?.query.source.join;
    const inner = top.left.source.join;
    try testing.expectEqual(1, inner.left_keys.len);
    try testing.expect(inner.residual == null);
    try testing.expectEqual(1, top.left_keys.len);
    try testing.expectEqual(1, top.left_keys[0].kind.column); // b.k
    try testing.expectEqual(0, top.right_keys[0].kind.column); // c.k
    try testing.expect(!top.residual.?.kind.logic.is_and);
}

test "joins: only used columns of joined Parquet inputs are read" {
    const r = try bindSql("SELECT p.name FROM 'testdata/people.parquet' AS p JOIN 'testdata/people.parquet' AS q ON p.id = q.id WHERE q.age > 1");
    defer freeBound(r);
    const j = r.plan.?.query.source.join;
    // people.parquet: id, name, age, then the virtual filename.
    try testing.expectEqualSlices(bool, &.{ true, true, false, false }, j.left.source.parquet.read);
    try testing.expectEqualSlices(bool, &.{ true, false, true, false }, j.right.source.parquet.read);
    // A merged column read through its expression; nested joins.
    const u = try bindSql("SELECT count(id) FROM 'testdata/people.parquet' AS p JOIN (VALUES (1)) AS v(id) USING (id) CROSS JOIN 'testdata/many_rows.parquet' AS m");
    defer freeBound(u);
    const top = u.plan.?.query.source.join;
    try testing.expectEqualSlices(bool, &.{ true, false, false, false }, top.left.source.join.left.source.parquet.read);
    for (top.right.source.parquet.read) |x| try testing.expect(!x);
}

test "CTEs: scopes, column lists, uses and materialization" {
    {
        // Used once: inlined; twice: materialized; hints win; unused: bound, never materialized.
        const r = try bindSql("WITH a AS (SELECT 1 AS x), b(y) AS (SELECT x FROM a), c AS MATERIALIZED (SELECT 2 AS z), d AS NOT MATERIALIZED (SELECT 3 AS w), e AS (SELECT 4 AS v) SELECT * FROM b AS b1, b AS b2, c, d, d AS d2");
        defer freeBound(r);
        const plan = r.plan.?;
        try testing.expectEqual(5, plan.ctes);
        // FROM b AS b1, b AS b2, c, d, d AS d2: cross joins, left-deep.
        var refs: [5]*const bound.Cte = undefined;
        var j = plan.query.source.join;
        var i: usize = 4;
        while (true) : (i -= 1) {
            refs[i] = j.right.source.cte;
            if (j.left.source != .join) {
                refs[0] = j.left.source.cte;
                break;
            }
            j = j.left.source.join;
        }
        try testing.expect(refs[0] == refs[1]);
        try testing.expect(refs[0].materialize); // b: used twice
        try testing.expectEqual(1, refs[0].slot);
        try testing.expect(refs[0].query.source.cte.slot == 0);
        try testing.expect(!refs[0].query.source.cte.materialize); // a: used once (in b)
        try testing.expect(refs[2].materialize); // c: MATERIALIZED, used once
        try testing.expect(refs[3] == refs[4] and !refs[3].materialize); // d: NOT MATERIALIZED, used twice
        // The column list renames: b's column is y.
        try testing.expectEqualStrings("y", plan.query.columns[0].name);
    }
    // An inner WITH hides an outer CTE; names match case-insensitively.
    try expectColumns("WITH t AS (SELECT 1 AS x) SELECT * FROM (WITH T AS (SELECT 'a' AS y) SELECT * FROM t) AS s", "y", "VARCHAR");
    try expectColumns("WITH t AS (SELECT 1 AS x) SELECT * FROM (WITH u AS (SELECT 'a' AS y) SELECT * FROM T) AS s", "x", "BIGINT");
    // The scope ends with the query: a CTE of a derived table is not visible outside.
    try expectError("SELECT * FROM (WITH t AS (SELECT 1 AS x) SELECT * FROM t) AS s, t", .binding, &.{"\"t\" does not exist"});
    // A column list of the reference renames again; t.* and the default alias.
    try expectColumns("WITH t(a) AS (SELECT 1 AS x, 2 AS y) SELECT t.*, s.* FROM t, t AS s(p)", "a | y | p | y", "BIGINT | BIGINT | BIGINT | BIGINT");
    // Errors.
    try expectError("WITH t AS (SELECT 1 AS x), T AS (SELECT 2 AS x) SELECT * FROM t", .binding, &.{ "\"t\"", "more than once" });
    try expectError("WITH a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a", .binding, &.{ "\"b\" does not exist", "later in WITH" });
    try expectError("WITH a(x, y) AS (SELECT 1) SELECT * FROM a", .binding, &.{ "\"a\"", "1 column", "2 names" });
    try expectError("WITH t AS (SELECT 1 AS x) SELECT * FROM t AS a(p, q)", .binding, &.{"\"a\""});
    try expectError("WITH c AS (SELECT nope) SELECT 1", .binding, &.{"nope"});
    try expectError("WITH t AS (SELECT 1 AS x) SELECT * FROM t, t", .binding, &.{ "\"t\"", "more than once" });
    try expectError("WITH t AS (SELECT * FROM t) SELECT 1", .binding, &.{"\"t\" does not exist"});
}

test "subqueries: kinds, types, the cast wrapper and reuse" {
    const r = try bindSql("SELECT (SELECT 1.5), EXISTS (SELECT 1, 2), x IN (SELECT 2.5), x NOT IN (SELECT 1), x = ANY (SELECT 1), x <> ALL (SELECT 1), x < ALL (SELECT 1), x <> ANY (SELECT 1), (SELECT 1.5) + 1 FROM (VALUES (1)) AS t(x)");
    defer freeBound(r);
    const plan = r.plan.?;
    const p = plan.query.projections;
    try testing.expectEqualStrings("DECIMAL(2,1)", try std.fmt.allocPrint(r.arena.allocator(), "{f}", .{p[0].type}));
    const subs = plan.subqueries;
    try testing.expect(subs[p[0].kind.subquery.index].kind == .scalar);
    try testing.expect(p[0].kind.subquery.operand == null);
    try testing.expect(subs[p[1].kind.subquery.index].kind == .exists);
    // IN over DECIMAL(2,1) with a BIGINT operand: both compared as DECIMAL(20,1).
    const in = p[2].kind.subquery;
    const in_query = subs[in.index].query;
    try testing.expect(in.operand.?.type == .decimal);
    try testing.expect(in_query.columns[0].type.eql(in.operand.?.type));
    try testing.expect(in_query.source == .query); // the cast wrapper
    try testing.expect(in_query.projections[0].kind == .cast);
    // Same types: no wrapper.
    try testing.expect(subs[p[3].kind.subquery.index].query.source == .one_row);
    try testing.expectEqual(true, subs[p[3].kind.subquery.index].kind.in.negated);
    // = ANY is IN, <> ALL is NOT IN; the others stay quantified.
    try testing.expectEqual(false, subs[p[4].kind.subquery.index].kind.in.negated);
    try testing.expectEqual(true, subs[p[5].kind.subquery.index].kind.in.negated);
    const lt_all = subs[p[6].kind.subquery.index].kind.quantified;
    try testing.expect(lt_all.all and lt_all.op == .lt);
    const neq_any = subs[p[7].kind.subquery.index].kind.quantified;
    try testing.expect(!neq_any.all and neq_any.op == .neq);
    // The same scalar subquery twice is one entry.
    try testing.expectEqual(p[0].kind.subquery.index, p[8].kind.arith.left.kind.subquery.index);
    // x NOT IN (SELECT 1), x = ANY (SELECT 1) and x <> ALL (SELECT 1):
    // different kinds, so different entries; 8 in all.
    try testing.expectEqual(8, subs.len);

    // GROUP BY matches a key with a subquery in it.
    try expectColumns("SELECT x % (SELECT 2) AS k, count(*) FROM (VALUES (1)) AS t(x) GROUP BY x % (SELECT 2)", "k | count(*)", "BIGINT | BIGINT");
    // Nested subqueries are in the one list; subqueries in LIMIT, VALUES, ON.
    {
        const n = try bindSql("SELECT (SELECT (SELECT 1) + 1) LIMIT (SELECT 1) OFFSET (SELECT 2)");
        defer freeBound(n);
        try testing.expectEqual(3, n.plan.?.subqueries.len);
        try testing.expect(n.plan.?.query.limit.?.kind == .subquery);
    }
    try expectColumns("VALUES ((SELECT 'a'))", "column1", "VARCHAR");
    try expectColumns("SELECT a.x FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON a.x IN (SELECT 1)", "x", "BIGINT");
    // A subquery's aggregate is its own: the outer level is not grouped.
    {
        const g = try bindSql("SELECT x, (SELECT count(*)) FROM (VALUES (1)) AS t(x)");
        defer freeBound(g);
        try testing.expect(g.plan.?.query.aggregation == null);
    }
    // ... and an aggregate in an operand belongs to the outer level.
    try expectColumns("SELECT count(*) IN (SELECT 1) FROM (VALUES (1)) AS t(x)", "count(*) IN (SELECT 1)", "BOOLEAN");
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) WHERE (SELECT count(*)) = count(*)", .binding, &.{"WHERE"});

    // Errors.
    try expectError("SELECT (SELECT 1, 2)", .binding, &.{"one column"});
    try expectError("SELECT 1 IN (SELECT 1, 2)", .binding, &.{"one column"});
    try expectError("SELECT 1 < ALL (VALUES (1, 2))", .binding, &.{"one column"});
    try expectError("SELECT 1 IN (SELECT 'a' || 'b')", .type, &.{ "BIGINT", "VARCHAR", "CAST" });
    try expectError("SELECT true > ANY (SELECT 1)", .type, &.{ "BOOLEAN", "BIGINT" });
    try expectError("SELECT 1 IN (SELECT 'abc')", .type, &.{ "BIGINT", "VARCHAR" });
    try expectError("SELECT (SELECT 1) WHERE (SELECT 'a')", .type, &.{"WHERE"});
}

/// The subquery node of the first projection (through casts).
fn firstSubquery(plan: bound.Plan) @FieldType(bound.Expr.Kind, "subquery") {
    var e = plan.query.projections[0];
    while (e.kind == .cast) e = e.kind.cast;
    return e.kind.subquery;
}

test "correlated subqueries: parameters, levels, dedup, inner names win" {
    {
        // One level: the node's parameter is the outer column; the
        // subquery is decorrelated (domain first, no .param left).
        const r = try bindSql("SELECT (SELECT i.y FROM (VALUES (1)) AS i(y) WHERE i.y = o.x AND i.y < o.x + o.x) FROM (VALUES (1, 'a')) AS o(x, s)");
        defer freeBound(r);
        const plan = r.plan.?;
        const node = firstSubquery(plan);
        try testing.expectEqual(1, node.params.len);
        try testing.expectEqual(0, node.params[0].kind.column);
        const sub = plan.subqueries[node.index];
        try testing.expectEqual(1, sub.params.len);
        try testing.expectEqual(2, sub.query.columns.len);
        try testing.expectEqual(1, plan.domains);
        try testing.expect(!decorrelate.correlated(sub.query));
    }
    {
        // Two levels: the inner subquery's parameter is passed through
        // the middle one as its parameter.
        const r = try bindSql("SELECT (SELECT (SELECT o.x)) FROM (VALUES (1)) AS o(x)");
        defer freeBound(r);
        const plan = r.plan.?;
        const outer = firstSubquery(plan);
        try testing.expectEqual(1, outer.params.len);
        try testing.expectEqual(2, plan.subqueries.len);
        try testing.expectEqual(2, plan.domains);
        for (plan.subqueries) |sub| try testing.expectEqual(1, sub.params.len);
    }
    // An outer reference in a select list is named after its column; t.*
    // of an outer table stands for its columns.
    try expectColumns("SELECT l.x FROM (VALUES (1)) AS o(x), LATERAL (SELECT o.x) AS l", "x", "BIGINT");
    try expectColumns("SELECT l.* FROM (VALUES (1, 'a')) AS o(x, y), LATERAL (SELECT o.*) AS l", "x | y", "BIGINT | VARCHAR");
    // The subquery's own column wins; a name found nowhere is unknown.
    try expectColumns("SELECT (SELECT x FROM (VALUES ('a')) AS i(x)) AS v FROM (VALUES (1)) AS o(x)", "v", "VARCHAR");
    try expectError("SELECT (SELECT nope) FROM (VALUES (1)) AS o(x)", .binding, &.{"\"nope\" does not exist"});
    try expectError("SELECT (SELECT q.x) FROM (VALUES (1)) AS o(x)", .binding, &.{"\"q\" is not in FROM"});
    // Ambiguous outside: an error.
    try expectError("SELECT (SELECT k) FROM (VALUES (1)) AS a(k), (VALUES (2)) AS b(k)", .binding, &.{"ambiguous"});
    {
        // The same outer column twice is one parameter; different outer
        // columns make different subqueries.
        const r = try bindSql("SELECT (SELECT o.x + o.x), (SELECT o.x + o.x), (SELECT o.y + o.y) FROM (VALUES (1, 2)) AS o(x, y)");
        defer freeBound(r);
        const plan = r.plan.?;
        const p = plan.query.projections;
        try testing.expectEqual(1, p[0].kind.subquery.params.len);
        try testing.expectEqual(p[0].kind.subquery.index, p[1].kind.subquery.index);
        try testing.expect(p[0].kind.subquery.index != p[2].kind.subquery.index);
    }
}

test "correlated subqueries: grouped outer levels and LIMIT" {
    // A GROUP BY key may be referenced, another column not.
    try expectColumns("SELECT g, (SELECT g * 10) AS t FROM (VALUES (1, 2)) AS o(g, x) GROUP BY g", "g | t", "BIGINT | BIGINT");
    try expectError("SELECT g, (SELECT x) FROM (VALUES (1, 1)) AS o(g, x) GROUP BY g", .binding, &.{ "ungrouped", "\"x\"" });
    try expectError("SELECT count(*), (SELECT x) FROM (VALUES (1)) AS o(x)", .binding, &.{"ungrouped"});
    // No outer references in LIMIT or OFFSET, also through a subquery.
    try expectError("SELECT (SELECT 1 LIMIT o.x) FROM (VALUES (1)) AS o(x)", .binding, &.{"LIMIT"});
    try expectError("SELECT (SELECT 1 OFFSET (SELECT o.x)) FROM (VALUES (1)) AS o(x)", .binding, &.{ "OFFSET", "o.x" });
    // A subquery in LIMIT may use its own columns.
    try expectColumns("SELECT 1 AS a LIMIT (SELECT max(y) FROM (VALUES (1)) AS u(y))", "a", "BIGINT");
}

test "outer aggregates: the innermost query referenced" {
    {
        // sum(o.x) belongs to the outer level, which becomes grouped.
        const r = try bindSql("SELECT (SELECT sum(o.x)) FROM (VALUES (10)) AS o(x)");
        defer freeBound(r);
        const plan = r.plan.?;
        try testing.expectEqual(1, plan.query.aggregation.?.aggregates.len);
        const node = firstSubquery(plan);
        // Its parameter is the aggregate's column of the grouped row.
        try testing.expectEqual(0, node.params[0].kind.column);
    }
    {
        // Mixed arguments and count(*) belong to the subquery.
        const r = try bindSql("SELECT (SELECT sum(o.x + y) + count(*) FROM (VALUES (1)) AS i(y)) FROM (VALUES (10)) AS o(x)");
        defer freeBound(r);
        try testing.expect(r.plan.?.query.aggregation == null);
    }
    try expectError("SELECT x FROM (VALUES (1)) AS o(x) WHERE (SELECT sum(o.x)) > 0", .binding, &.{ "aggregate", "WHERE" });
    try expectError("SELECT 1 FROM (VALUES (1)) AS o(x) GROUP BY (SELECT max(o.x))", .binding, &.{ "aggregate", "GROUP BY" });
}

test "LATERAL: parameters, joins, errors" {
    {
        // A LATERAL derived table with references: a lateral join whose
        // first left keys are the parameters; the scope hides the domain.
        const r = try bindSql("SELECT * FROM (VALUES (1)) AS o(x), LATERAL (SELECT o.x * 10 AS z) AS l");
        defer freeBound(r);
        const plan = r.plan.?;
        try testing.expectEqual(2, plan.query.columns.len);
        const j = plan.query.source.join;
        try testing.expect(j.lateral != null);
        try testing.expectEqual(1, j.null_safe);
        try testing.expectEqual(0, j.left_keys[0].kind.column);
        try testing.expectEqual(0, j.right_keys[0].kind.column);
    }
    {
        // Without references, a plain derived table.
        const r = try bindSql("SELECT * FROM (VALUES (1)) AS o(x), LATERAL (SELECT 1 AS z) AS l");
        defer freeBound(r);
        try testing.expect(r.plan.?.query.source.join.lateral == null);
    }
    // Without LATERAL, a reference to an earlier item is an error.
    try expectError("SELECT * FROM (VALUES (1)) AS o(x), (SELECT x) AS d", .binding, &.{ "\"o\"", "LATERAL" });
    try expectError("SELECT * FROM (VALUES (1)) AS o(x) JOIN (SELECT o.x AS y) AS d ON true", .binding, &.{ "\"o\"", "LATERAL" });
    try expectError("SELECT * FROM (VALUES (1)) AS o(x), (VALUES (o.x)) AS d(y)", .binding, &.{ "\"o\"", "LATERAL" });
    // On the right of a right or full join: no references at all.
    try expectError("SELECT * FROM (VALUES (1)) AS o(x) RIGHT JOIN LATERAL (SELECT o.x AS z) AS l ON true", .binding, &.{ "LATERAL", "RIGHT JOIN" });
    try expectError("SELECT * FROM (VALUES (1)) AS a(x), (VALUES (2)) AS b(y) FULL JOIN LATERAL (SELECT a.x AS z) AS l ON true", .binding, &.{ "LATERAL", "FULL JOIN" });
    // Aggregates of the items before it: not in FROM.
    try expectError("SELECT * FROM (VALUES (1)) AS o(x), LATERAL (SELECT sum(o.x) AS s) AS l", .binding, &.{ "aggregate", "FROM" });
}

test "lists: values, keys and operands (design D7 of list-values)" {
    // sql-types spec, "List values" and "List comparison and ordering".
    const t = "FROM 'testdata/lists.parquet'";
    try expectColumns("SELECT i, nn, s, CAST(i AS VARCHAR) AS c, coalesce(i, r) AS k " ++ t, "i | nn | s | c | k", "INTEGER[] | BIGINT[][] | VARCHAR[] | VARCHAR | INTEGER[]");
    try expectColumns("SELECT count(i), count(*) " ++ t, "count(i) | count(*)", "BIGINT | BIGINT");
    try expectColumns("SELECT i = r AS a, i IN (r) AS b, nullif(i, r) AS c, min(nn) AS d " ++ t ++ " GROUP BY i, r", "a | b | c | d", "BOOLEAN | BOOLEAN | INTEGER[] | BIGINT[][]");
    try expectColumns("SELECT [1, 2] AS a, [] AS b, [[1], []] AS c, ['a', NULL] AS d, i[1] AS e, i[2:] AS f, len(i) AS g " ++ t, "a | b | c | d | e | f | g", "BIGINT[] | NULL[] | BIGINT[][] | VARCHAR[] | INTEGER | INTEGER[] | BIGINT");
    try expectColumns("SELECT coalesce(i, []) AS a, [1, 2.5] AS b " ++ t, "a | b", "INTEGER[] | DECIMAL(20,1)[]");
    try expectColumns("SELECT array_agg(n) AS c, max(i) AS d " ++ t, "c | d", "BIGINT[] | INTEGER[]");
    try expectColumns("SELECT CAST('[1, 2]' AS INTEGER[]) AS a, i::BIGINT[] AS b " ++ t, "a | b", "INTEGER[] | BIGINT[]");
    try expectError("SELECT i || 'x' " ++ t, .type, &.{"INTEGER[]"});
    try expectError("SELECT CAST(i AS INTEGER) " ++ t, .type, &.{ "INTEGER[]", "INTEGER" });
    try expectError("SELECT coalesce(i, nn) " ++ t, .type, &.{ "INTEGER[]", "BIGINT[][]" });
    try expectError("SELECT [1, DATE '2024-01-01']", .type, &.{ "BIGINT", "DATE" });
    try expectError("SELECT CAST('[1, 2' AS INTEGER[])", .type, &.{"INTEGER[]"});
    try expectError("SELECT n[1] " ++ t, .type, &.{"list"});
}

test "table functions and select-list unnest: plan shapes (design D1, D3 of unnest-and-series)" {
    {
        // Uncorrelated: a level over a generate source.
        const r = try bindSql("SELECT * FROM generate_series(1, 3) WITH ORDINALITY");
        defer freeBound(r);
        const inner = r.plan.?.query.source.query;
        const g = inner.source.generate;
        try testing.expectEqual(bound.Generate.Kind.generate_series, g.kind);
        try testing.expect(g.ordinality and g.domain == null);
        try testing.expectEqual(@as(usize, 3), g.args.len);
    }
    {
        // Correlated: a lateral join whose right side runs over a domain.
        const r = try bindSql("SELECT * FROM (VALUES ([1])) AS t(l), unnest(l) AS u(e)");
        defer freeBound(r);
        const j = r.plan.?.query.source.join;
        try testing.expect(j.lateral != null);
    }
    {
        // Select-list unnest: the lists first in the inputs, the
        // projections over the expanded row.
        const r = try bindSql("SELECT x, unnest(l) + 1 AS e FROM (VALUES (1, [2])) AS t(x, l)");
        defer freeBound(r);
        const q = r.plan.?.query;
        const u = q.unnest.?;
        try testing.expectEqual(@as(u32, 1), u.lists);
        try testing.expectEqual(@as(usize, 2), u.inputs.len);
        try testing.expect(q.projections[0].kind == .column and q.projections[0].kind.column == 1);
        try testing.expect(q.projections[1].kind == .arith and q.projections[1].kind.arith.left.kind.column == 0);
    }
    try expectColumns("SELECT unnest([1, 2]) AS a, unnest(['x']) AS b", "a | b", "BIGINT | VARCHAR");
    try expectColumns("SELECT * FROM unnest([1], ['a']) WITH ORDINALITY", "unnest | unnest | ordinality", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT * FROM range(DATE '2024-01-01', DATE '2024-02-01', INTERVAL 1 DAY) AS r", "r", "TIMESTAMP");
    try expectError("SELECT * FROM generate_series(1, sum(1))", .binding, &.{"FROM"});
    try expectError("SELECT unnest([1]) FROM (VALUES (1)) AS t(x) WHERE unnest([x]) > 0", .binding, &.{"unnest"});
}

test "list functions: types and options (design D1, D2, D4 of list-functions)" {
    {
        const r = try bindSql("SELECT [1] || [2.5]");
        defer freeBound(r);
        const p = r.plan.?.query.projections[0];
        try testing.expect(p.kind == .call and p.kind.call.function == .list_concat);
        // The strict form of ||.
        try testing.expectEqual(@as(u8, 1), p.kind.call.option);
    }
    {
        const r = try bindSql("SELECT list_sort([1], 'DESC'), list_sort([1], 'asc', 'nulls first'), list_reverse_sort([1], 'NULLS LAST'), list_sort([1])");
        defer freeBound(r);
        const ps = r.plan.?.query.projections;
        // Bit 0 descending, bit 1 NULLs first; ORDER BY's default without a word.
        try testing.expectEqual(@as(u8, 3), ps[0].kind.call.option);
        try testing.expectEqual(@as(u8, 2), ps[1].kind.call.option);
        try testing.expectEqual(@as(u8, 1), ps[2].kind.call.option);
        try testing.expectEqual(@as(u8, 0), ps[3].kind.call.option);
    }
    try expectColumns("SELECT [1] || [2.5] AS a, list_append([1], 2.5) AS b, list_contains([1], 2) AS c, list_position([1], 1) AS d, list_unique([1]) AS e, string_to_array('a', ',') AS f, array_to_string([1], ',') AS g", "a | b | c | d | e | f | g", "DECIMAL(20,1)[] | DECIMAL(20,1)[] | BOOLEAN | BIGINT | BIGINT | VARCHAR[] | VARCHAR");
    try expectColumns("SELECT list_sum([1::TINYINT]) AS a, list_sum([1.5]) AS b, list_avg([1]) AS c, list_min(['a']) AS d, list_count([[1]]) AS e, flatten([[1]]) AS f", "a | b | c | d | e | f", "BIGINT | DECIMAL(38,1) | DOUBLE | VARCHAR | BIGINT | BIGINT[]");
    try expectError("SELECT [1] || 2", .type, &.{ "||", "BIGINT[]" });
    try expectError("SELECT concat([1], [2])", .type, &.{"BIGINT[]"});
    try expectError("SELECT list_sort([1], 'up')", .binding, &.{"up"});
    try expectError("SELECT list_sort([1], 'ASC', 'NULLS LAST', 'x')", .binding, &.{"1 to 3"});
    try expectError("SELECT list_sum(['a'])", .type, &.{"VARCHAR[]"});
}

test "BYTEA: literals, concatenation, length and refused mixes" {
    try expectColumns("SELECT X'01' AS a, X'01' || '\\x02' AS b, 'id: ' || X'AB' AS c, length(X'01') AS d, CAST('x' AS BLOB) AS e", "a | b | c | d | e", "BYTEA | BYTEA | BYTEA | BIGINT | BYTEA");
    try expectColumns("SELECT s || X'AB' AS c FROM (VALUES ('a')) AS t(s)", "c", "VARCHAR");
    try expectError("SELECT b = s FROM (VALUES (X'61', 'a')) AS t(b, s)", .type, &.{ "BYTEA", "VARCHAR", "CAST" });
    try expectError("SELECT X'01' || 1", .type, &.{"||"});
    try expectError("SELECT upper(X'01')", .type, &.{ "upper", "BYTEA" });
    try expectError("SELECT CAST(X'01' AS INTEGER)", .type, &.{ "BYTEA", "INTEGER" });
    try expectError("SELECT X'01' = '\\xzz'", .type, &.{"\\xzz"});
}

/// Fails if a projection of `q`, of a query below it, or of a subquery
/// is still an untyped literal.
fn expectTyped(plan: bound.Plan, q: *const bound.Query) !void {
    for (q.projections) |p| try testing.expect(!p.untyped);
    switch (q.source) {
        .query => |inner| try expectTyped(plan, inner),
        .cte => |c| try expectTyped(plan, c.query),
        .join => |j| {
            try expectTyped(plan, j.left);
            try expectTyped(plan, j.right);
        },
        .set_operation => |so| {
            try expectTyped(plan, so.left);
            try expectTyped(plan, so.right);
            // Both operands have the operation's column types.
            for (so.left.columns, so.right.columns, q.source_types) |l, r, t| {
                try testing.expect(l.type.eql(t) and r.type.eql(t));
            }
            for (so.left.projections[0..so.left.columns.len], so.right.projections[0..so.right.columns.len], q.source_types) |l, r, t| {
                try testing.expect(l.type.eql(t) and r.type.eql(t));
            }
        },
        .recursive => |r| {
            try expectTyped(plan, r.anchor);
            try expectTyped(plan, r.step);
        },
        .one_row, .values, .parquet, .table, .domain, .working, .generate => {},
    }
}

test "set operations: no untyped literal leaves the binder (design D4 of set-operations)" {
    const cases = [_][]const u8{
        "SELECT 1 AS a UNION ALL SELECT '2' UNION ALL SELECT NULL",
        "SELECT 'x' AS a UNION SELECT 'y'",
        "SELECT 'x' AS a, 1 AS b UNION SELECT 'y', '2' INTERSECT SELECT 'z', 3",
        "SELECT '2024-01-01' AS d UNION ALL SELECT DATE '2024-01-02'",
        "SELECT 1 AS a UNION ALL (SELECT '2' UNION ALL SELECT 3)",
        "SELECT '1' AS a, count(*) AS n UNION SELECT '2', 3",
        "SELECT '1' AS a GROUP BY 1 UNION SELECT '2'",
        "SELECT (SELECT 'x' UNION SELECT 'y' LIMIT 1) AS s",
        "SELECT * FROM (SELECT 'x' AS a UNION ALL BY NAME SELECT 1 AS b) AS t",
        "(SELECT 'a' AS a ORDER BY 1 LIMIT 1) UNION ALL SELECT 'b'",
        "SELECT a FROM (SELECT 'x' AS a) AS t UNION SELECT 'y'",
    };
    for (cases) |sql| {
        const r = try bindSql(sql);
        defer freeBound(r);
        const plan = r.plan orelse {
            std.debug.print("{s}: {s}\n", .{ sql, r.d.message });
            return error.TestUnexpectedResult;
        };
        try expectTyped(plan, &plan.query);
        for (plan.subqueries) |sub| try expectTyped(plan, sub.query);
    }
    // A literal adapts to the other side's type; two literals are VARCHAR.
    try expectColumns("SELECT 1 AS a UNION ALL SELECT '2'", "a", "BIGINT");
    try expectColumns("SELECT 'x' AS a UNION SELECT 'y'", "a", "VARCHAR");
    try expectColumns("SELECT 'x' AS a, 1 AS b UNION SELECT 'y', '2' INTERSECT SELECT 'z', 3", "a | b", "VARCHAR | BIGINT");
    // A GROUP BY operand fixes its literals at once, as a VALUES list does.
    try expectError("SELECT '1' AS a GROUP BY 1 UNION SELECT 2", .type, &.{ "UNION column \"a\"", "VARCHAR", "BIGINT" });
    // An inner set operation resolves its literals first (PostgreSQL 18 too).
    try expectError("SELECT 1 AS a UNION ALL (SELECT '2' UNION ALL SELECT '3')", .type, &.{ "UNION column \"a\"", "BIGINT", "VARCHAR" });
    try expectError("VALUES ('1') UNION SELECT 2", .type, &.{ "UNION column \"column1\"", "VARCHAR", "BIGINT" });
    try expectError("SELECT 1 AS a INTERSECT SELECT 'x'", .type, &.{"'x' is not a valid BIGINT"});
}

test "star modifiers: column names, types, replacements bound as items" {
    {
        const r = try bindSql("SELECT * EXCLUDE (x) REPLACE (upper(y) AS y, 'q' AS g) FROM (VALUES (1, 3, 'a')) AS t(g, x, y)");
        defer freeBound(r);
        const q = r.plan.?.query;
        try testing.expectEqual(2, q.columns.len);
        try testing.expectEqualStrings("g", q.columns[0].name);
        try testing.expectEqual(SqlType.varchar, q.columns[0].type);
        try testing.expect(q.projections[0].kind == .constant);
        try testing.expectEqualStrings("y", q.columns[1].name);
        try testing.expect(q.projections[1].kind == .call);
    }
    {
        // An unqualified name matches both g columns; a qualified one only t's.
        const r = try bindSql("SELECT * REPLACE (t.g * 10 AS g) FROM (VALUES (1, 3)) AS t(g, x) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g");
        defer freeBound(r);
        const q = r.plan.?.query;
        try testing.expectEqual(4, q.columns.len);
        try testing.expectEqualStrings("g", q.columns[0].name);
        try testing.expectEqualStrings("g", q.columns[2].name);
        try testing.expect(q.projections[0].kind == .arith);
        try testing.expect(bound.sameExpr(q.projections[0], q.projections[2]));
        const e = try bindSql("SELECT * EXCLUDE (u.g) FROM (VALUES (1, 3)) AS t(g, x) JOIN (VALUES (1, 9)) AS u(g, z) ON t.g = u.g");
        defer freeBound(e);
        try testing.expectEqual(3, e.plan.?.query.columns.len);
        try testing.expectEqualStrings("x", e.plan.?.query.columns[1].name);
    }
    {
        // Exact spelling first: "A" excludes only A.
        const r = try bindSql("SELECT * EXCLUDE (\"A\") FROM (SELECT 1 AS a, 2 AS \"A\") AS t");
        defer freeBound(r);
        try testing.expectEqual(1, r.plan.?.query.columns.len);
        try testing.expectEqualStrings("a", r.plan.?.query.columns[0].name);
    }
    {
        // A replacement is no alias: ORDER BY x is the output column x.
        const r = try bindSql("SELECT * REPLACE (-x AS x) FROM (VALUES (1)) AS v(x) ORDER BY x");
        defer freeBound(r);
        try testing.expectEqual(0, r.plan.?.query.hidden);
        try testing.expectEqual(0, r.plan.?.query.order[0].column);
    }
    try expectError("SELECT * EXCLUDE (nope) FROM (VALUES (1)) AS t(x)", .binding, &.{ "\"nope\"", "EXCLUDE", "of *" });
    try expectError("SELECT t.* REPLACE (1 AS nope) FROM (VALUES (1)) AS t(x)", .binding, &.{ "\"nope\"", "REPLACE", "of t.*" });
    try expectError("SELECT * EXCLUDE (x, X) FROM (VALUES (1, 2)) AS t(x, y)", .binding, &.{ "\"x\"", "twice", "EXCLUDE" });
    try expectError("SELECT * EXCLUDE (x) REPLACE (1 AS x) FROM (VALUES (1, 2)) AS t(x, y)", .binding, &.{ "\"x\"", "EXCLUDE and REPLACE" });
    try expectError("SELECT * EXCLUDE x FROM (VALUES (1)) AS t(x)", .binding, &.{"EXCLUDE"});
    try expectError("SELECT * EXCLUDE x", .binding, &.{"FROM"});
}

test "DISTINCT ON keys: positions, names, expressions, hidden keys shared with ORDER BY" {
    const values = "(VALUES (1, 2, 3)) AS t(g, x, y)";
    {
        const r = try bindSql("SELECT DISTINCT ON (2, a) g AS a, x FROM " ++ values);
        defer freeBound(r);
        const q = r.plan.?.query;
        try testing.expect(!q.distinct);
        try testing.expectEqualSlices(u32, &.{ 1, 0 }, q.distinct_on);
        try testing.expectEqual(0, q.hidden);
    }
    {
        // y and g % 2 are hidden; g % 2 is ORDER BY's hidden key too.
        const r = try bindSql("SELECT DISTINCT ON (g % 2, y) x FROM " ++ values ++ " ORDER BY g % 2, x");
        defer freeBound(r);
        const q = r.plan.?.query;
        try testing.expectEqual(2, q.hidden);
        try testing.expectEqual(1, q.order[0].column);
        try testing.expectEqualSlices(u32, &.{ 1, 2 }, q.distinct_on);
        try testing.expectEqual(3, q.projections.len);
    }
    {
        // A key equal to an output column is that column.
        const r = try bindSql("SELECT DISTINCT ON (g + 1) g + 1 AS h FROM " ++ values);
        defer freeBound(r);
        try testing.expectEqualSlices(u32, &.{0}, r.plan.?.query.distinct_on);
        try testing.expectEqual(0, r.plan.?.query.hidden);
    }
    try expectError("SELECT DISTINCT ON (3) g, x FROM " ++ values, .binding, &.{ "DISTINCT ON position 3", "2 columns" });
    try expectError("SELECT DISTINCT ON ('a') g FROM " ++ values, .binding, &.{ "non-integer constant", "DISTINCT ON" });
    try expectError("SELECT DISTINCT ON (nope) g FROM " ++ values, .binding, &.{"nope"});
}

test "QUALIFY: over the window's row, grouped, and its errors" {
    const values = "(VALUES (1, 2)) AS t(g, x)";
    {
        const r = try bindSql("SELECT g FROM " ++ values ++ " QUALIFY row_number() OVER (ORDER BY x) = 1");
        defer freeBound(r);
        const q = r.plan.?.query;
        const w = q.window.?;
        // Inputs: x (the window's key), g (the projection); the call's
        // result follows them.
        try testing.expectEqual(2, w.inputs.len);
        const left = q.qualify.?.kind.compare.left;
        try testing.expectEqual(w.inputs.len, left.kind.column);
    }
    {
        // Through an alias, in a grouped level: over the window's row.
        const r = try bindSql("SELECT g, sum(x) AS s FROM " ++ values ++ " GROUP BY g QUALIFY rank() OVER (ORDER BY s DESC) = 1 AND max(x) > 0");
        defer freeBound(r);
        const q = r.plan.?.query;
        try testing.expectEqual(2, grouping(r).aggregates.len);
        try testing.expect(q.qualify != null);
        try testing.expect(q.window != null);
    }
    try expectError("SELECT g FROM " ++ values ++ " QUALIFY x > 1", .binding, &.{ "QUALIFY", "window function" });
    try expectError("SELECT g FROM " ++ values ++ " QUALIFY row_number() OVER ()", .type, &.{ "QUALIFY", "BOOLEAN", "BIGINT" });
    try expectError("SELECT g FROM " ++ values ++ " GROUP BY g QUALIFY x > row_number() OVER ()", .binding, &.{ "\"x\"", "GROUP BY" });
    try expectError("SELECT g FROM " ++ values ++ " QUALIFY sum(row_number() OVER ()) OVER () > 0", .binding, &.{"nested"});
}

/// The recursive source of the CTE the bound query reads first.
fn recursiveOf(q: *const bound.Query) !*const bound.Recursive {
    const cte = switch (q.source) {
        .cte => |c| c,
        else => return error.TestUnexpectedResult,
    };
    return switch (cte.query.source) {
        .recursive => |r| r,
        else => error.TestUnexpectedResult,
    };
}

test "recursive CTEs: a level over the recursive source, the working table in the recursive part, slot ranges (design D2, D3 of recursive-ctes)" {
    {
        const r = try bindSql("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT n FROM t");
        defer freeBound(r);
        const plan = r.plan.?;
        const rec = try recursiveOf(&plan.query);
        try testing.expectEqualStrings("t", rec.name);
        try testing.expect(rec.all);
        try testing.expectEqual(0, rec.slot);
        try testing.expect(rec.step.source == .working and rec.step.source.working == rec.slot);
        try testing.expectEqual([2]u32{ 1, 1 }, rec.cte_slots);
        try testing.expectEqual([2]u32{ 0, 0 }, rec.kept_builds);
        // The CTE's level has no distinct of its own.
        try testing.expect(!plan.query.source.cte.query.distinct);
        try testing.expectEqual(SqlType.bigint, plan.query.columns[0].type);
    }
    {
        // A materialized CTE and a LATERAL build side inside the
        // recursive part are in its ranges; a CTE before it is not.
        const r = try bindSql("WITH RECURSIVE c AS MATERIALIZED (SELECT 1 AS k), t(n) AS (SELECT 1 UNION (WITH u AS MATERIALIZED (SELECT n FROM t) SELECT a.n + 1 FROM u AS a, u AS b, LATERAL (SELECT a.n + k AS m FROM c) AS l WHERE a.n < 3)) SELECT n FROM t");
        defer freeBound(r);
        const plan = r.plan.?;
        const rec = try recursiveOf(&plan.query);
        try testing.expect(!rec.all);
        try testing.expectEqual(1, rec.slot);
        try testing.expectEqual([2]u32{ 2, 3 }, rec.cte_slots);
        try testing.expectEqual([2]u32{ 0, 1 }, rec.kept_builds);
    }
}

test "recursive CTEs: a UNION without a self-reference types as without RECURSIVE (design D3 of recursive-ctes)" {
    const cases = [_][2][]const u8{
        .{ "WITH RECURSIVE t(n) AS (SELECT 1 UNION SELECT 2.5) SELECT n FROM t", "WITH t(n) AS (SELECT 1 UNION SELECT 2.5) SELECT n FROM t" },
        .{ "WITH RECURSIVE t AS (SELECT 'a' AS s UNION ALL SELECT NULL) SELECT s FROM t", "WITH t AS (SELECT 'a' AS s UNION ALL SELECT NULL) SELECT s FROM t" },
        .{ "WITH RECURSIVE t AS (SELECT 1.5 AS x) SELECT x FROM t", "WITH t AS (SELECT 1.5 AS x) SELECT x FROM t" },
    };
    for (cases) |c| {
        const with = try bindSql(c[0]);
        defer freeBound(with);
        const without = try bindSql(c[1]);
        defer freeBound(without);
        try testing.expect(with.plan.?.query.source.cte.query.source != .recursive);
        try testing.expect(with.plan.?.query.columns[0].type.eql(without.plan.?.query.columns[0].type));
    }
}

test "recursive CTEs: errors of the form, the starting part, clauses, outer references (design D3, D7 of recursive-ctes)" {
    try expectError("WITH RECURSIVE t(n) AS (SELECT n FROM t) SELECT * FROM t", .binding, &.{ "\"t\"", "UNION [ALL]" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 EXCEPT SELECT n FROM t) SELECT * FROM t", .binding, &.{ "\"t\"", "UNION [ALL]" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 AS n UNION BY NAME SELECT n FROM t) SELECT * FROM t", .binding, &.{ "\"t\"", "UNION [ALL]" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT n FROM t UNION SELECT 1) SELECT * FROM t", .binding, &.{ "\"t\"", "starting part" });
    try expectError("WITH RECURSIVE t(n) AS (WITH u AS (SELECT n FROM t) SELECT 1 UNION SELECT n FROM u) SELECT * FROM t", .binding, &.{ "\"t\"", "starting part" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n FROM t ORDER BY n) SELECT * FROM t", .binding, &.{ "ORDER BY is not allowed", "\"t\"", "parentheses" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n FROM t LIMIT 1) SELECT * FROM t", .binding, &.{ "LIMIT is not allowed", "\"t\"" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n FROM t OFFSET 1) SELECT * FROM t", .binding, &.{ "OFFSET is not allowed", "\"t\"" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n FROM t FETCH FIRST 1 ROW ONLY) SELECT * FROM t", .binding, &.{ "FETCH is not allowed", "\"t\"" });
    try expectError("SELECT (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < k) SELECT count(*) FROM t) FROM (VALUES (2)) AS v(k)", .binding, &.{ "\"t\"", "outer query" });
    try expectError("WITH RECURSIVE t(n, m) AS (SELECT 1, 2 UNION ALL SELECT n FROM t) SELECT * FROM t", .binding, &.{ "same number of columns", "2 and 1" });
    try expectError("WITH RECURSIVE t(a, b) AS (SELECT 1 UNION ALL SELECT a FROM t) SELECT * FROM t", .binding, &.{ "\"t\"", "2 names" });
    // A forward reference stays one under RECURSIVE.
    try expectError("WITH RECURSIVE a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a", .binding, &.{ "\"b\"", "defined later" });
}

test "recursive CTEs: the starting part's types decide; lossless conversions only (design D4 of recursive-ctes)" {
    const ok = [_]struct { sql: []const u8, t: SqlType }{
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT 1.0 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT n FROM t", .t = .{ .decimal = .{ .precision = 38, .scale = 1 } } },
        .{ .sql = "WITH RECURSIVE t(n) AS (SELECT CAST(1 AS SMALLINT) UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT n FROM t", .t = .smallint },
        .{ .sql = "WITH RECURSIVE t(s) AS (SELECT 'a' UNION ALL SELECT s || 'b' FROM t WHERE s < 'abb') SELECT s FROM t", .t = .varchar },
        .{ .sql = "WITH RECURSIVE t(x) AS (SELECT CAST(1 AS DOUBLE) UNION ALL SELECT CAST(x AS REAL) FROM t WHERE x < 1) SELECT x FROM t", .t = .double },
        .{ .sql = "WITH RECURSIVE t(d) AS (SELECT DATE '2024-01-01' UNION ALL SELECT '2024-01-02' FROM t WHERE d < DATE '2024-01-02') SELECT d FROM t", .t = .date },
    };
    for (ok) |c| {
        const r = try bindSql(c.sql);
        defer freeBound(r);
        if (r.plan == null) {
            std.debug.print("{s}: {s}\n", .{ c.sql, r.d.message });
            return error.TestUnexpectedResult;
        }
        try testing.expect(r.plan.?.query.columns[0].type.eql(c.t));
        try expectTyped(r.plan.?, &r.plan.?.query);
    }
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 0.5 FROM t) SELECT * FROM t", .type, &.{ "\"t\"", "\"n\"", "BIGINT", "DECIMAL(", "CAST(... AS DECIMAL(" });
    try expectError("WITH RECURSIVE t(d) AS (SELECT DATE '2024-01-01' UNION ALL SELECT d + INTERVAL '1 day' FROM t) SELECT * FROM t", .type, &.{ "\"d\"", "DATE", "TIMESTAMP", "CAST(... AS TIMESTAMP)" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT NULL UNION ALL SELECT 1 FROM t) SELECT * FROM t", .type, &.{ "\"n\"", "CAST" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT NULL UNION ALL SELECT 'x' FROM t) SELECT * FROM t", .type, &.{ "\"n\"", "CAST" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT 'x' FROM t) SELECT * FROM t", .type, &.{"'x'"});
}

test "recursiveConversion over the type families (design D4 of recursive-ctes)" {
    const d = struct {
        fn of(p: u8, s: u8) SqlType {
            return .{ .decimal = .{ .precision = p, .scale = s } };
        }
    }.of;
    const yes = [_][2]SqlType{
        .{ .bigint, .bigint },     .{ .null, .date },       .{ .null, .varchar },
        .{ .bigint, .tinyint },    .{ .tinyint, .bigint },  .{ .integer, d(38, 2) },
        .{ d(10, 1), d(38, 1) },   .{ d(10, 0), d(38, 2) }, .{ .real, .double },
        .{ .varchar, .varchar },   .{ .bytea, .bytea },     .{ .date, .date },
        .{ .interval, .interval },
    };
    for (yes) |p| try testing.expect(recursiveConversion(p[0], p[1]));
    const no = [_][2]SqlType{
        .{ d(10, 2), d(38, 1) },       .{ d(10, 0), .bigint }, .{ .double, .bigint },
        .{ .double, .real },           .{ .double, d(38, 2) }, .{ .bigint, .double },
        .{ .timestamp, .date },        .{ .date, .timestamp }, .{ .varchar, .bytea },
        .{ .bigint, .varchar },        .{ .boolean, .bigint }, .{ .date, .null },
        .{ .timestamptz, .timestamp },
    };
    for (no) |p| try testing.expect(!recursiveConversion(p[0], p[1]));
}

test "recursive references in subqueries are refused, also through an inner CTE; a recursive CTE in a subquery binds (design D3 of recursive-ctes)" {
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT 2 WHERE EXISTS (SELECT 1 FROM t)) SELECT * FROM t", .binding, &.{ "\"t\"", "subquery" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n IN (SELECT n FROM t)) SELECT * FROM t", .binding, &.{ "\"t\"", "subquery" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH u AS (SELECT n FROM t) SELECT n + 1 FROM u WHERE n < (SELECT max(n) FROM u))) SELECT * FROM t", .binding, &.{ "\"t\"", "subquery" });
    try expectError("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM (SELECT * FROM t) AS d WHERE n < (SELECT max(m) FROM (SELECT n AS m FROM t) AS e)) SELECT * FROM t", .binding, &.{ "\"t\"", "subquery" });
    const fine = [_][]const u8{
        "SELECT (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT sum(n) FROM t)",
        "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < (WITH RECURSIVE w(k) AS (SELECT 1 UNION ALL SELECT k + 1 FROM w WHERE k < 3) SELECT max(k) FROM w)) SELECT n FROM t",
        "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE EXISTS (SELECT 1 FROM (VALUES (1), (2)) AS v(y) WHERE y = t.n)) SELECT n FROM t",
    };
    for (fine) |sql| {
        const r = try bindSql(sql);
        defer freeBound(r);
        if (r.plan == null) {
            std.debug.print("{s}: {s}\n", .{ sql, r.d.message });
            return error.TestUnexpectedResult;
        }
    }
}

test "math functions: result types of rounding, mod as %, log(x) as log10 (design D2, D6 of math-functions)" {
    const cases = [_]struct { sql: []const u8, type: SqlType }{
        .{ .sql = "SELECT round(1.234, 2)", .type = types.sql_type.decimal(4, 2) },
        .{ .sql = "SELECT round(1234.5, -2)", .type = types.sql_type.decimal(5, 0) },
        .{ .sql = "SELECT trunc(1.234, 7)", .type = types.sql_type.decimal(4, 3) },
        .{ .sql = "SELECT round(1.2345, n) FROM (VALUES (1)) AS t(n)", .type = types.sql_type.decimal(6, 4) },
        .{ .sql = "SELECT round(CAST(1 AS DECIMAL(38,2)), 1)", .type = types.sql_type.decimal(38, 1) },
        .{ .sql = "SELECT ceil(12.34)", .type = types.sql_type.decimal(3, 0) },
        .{ .sql = "SELECT floor(CAST(1 AS SMALLINT))", .type = .bigint },
        .{ .sql = "SELECT abs(CAST(1 AS REAL))", .type = .double },
        .{ .sql = "SELECT sign(-2.5)", .type = .bigint },
        .{ .sql = "SELECT sqrt(2)", .type = .double },
        .{ .sql = "SELECT mod(7.5, 2)", .type = types.sql_type.decimal(20, 1) },
    };
    for (cases) |c| {
        const r = try bindSql(c.sql);
        defer freeBound(r);
        try testing.expect(r.plan.?.query.columns[0].type.eql(c.type));
    }
    const m = try bindSql("SELECT mod(x, 3), log(x) FROM (VALUES (7)) AS t(x)");
    defer freeBound(m);
    const p = m.plan.?.query.projections;
    try testing.expect(p[0].kind == .arith and p[0].kind.arith.op == .mod);
    try testing.expect(p[1].kind.call.function == .log10);
    try expectError("SELECT round(1, 0.5)", .type, &.{ "round", "decimal places" });
    try expectError("SELECT sqrt(DATE '2024-01-01')", .type, &.{ "sqrt", "numeric" });
    try expectError("SELECT greatest(1, 'a' || 'b')", .type, &.{"greatest"});
}

test "ordered aggregates: keys name arguments or are appended; others drop them (design D1 of ordered-aggregates)" {
    const r = try bindSql("SELECT string_agg(x, ',' ORDER BY x DESC), string_agg(x, ',' ORDER BY y NULLS FIRST), sum(y ORDER BY x), percentile_disc(0.25) WITHIN GROUP (ORDER BY x DESC), median(y), string_agg(x, ',' ORDER BY x) FROM (VALUES ('a', 1)) AS t(x, y)");
    defer freeBound(r);
    const aggs = r.plan.?.query.aggregation.?.aggregates;
    try testing.expectEqual(6, aggs.len);
    // A key equal to the value names it.
    try testing.expectEqual(2, aggs[0].args.len);
    try testing.expectEqual(0, aggs[0].order_by[0].arg);
    try testing.expect(aggs[0].order_by[0].descending);
    try testing.expectEqual(1, aggs[0].required.?);
    // Another key is appended.
    try testing.expectEqual(3, aggs[1].args.len);
    try testing.expectEqual(2, aggs[1].order_by[0].arg);
    try testing.expect(aggs[1].order_by[0].nulls_first);
    // sum keeps no keys.
    try testing.expectEqual(1, aggs[2].args.len);
    try testing.expectEqual(0, aggs[2].order_by.len);
    // The percentile: the value, then the fraction.
    try testing.expectEqual(2, aggs[3].args.len);
    try testing.expect(aggs[3].order_by[0].descending);
    try testing.expect(aggs[3].type == .varchar);
    try testing.expect(aggs[4].args[1].kind.constant.double == 0.5);
    try testing.expect(aggs[4].type == .double);
    // The same call in another direction is another call.
    try testing.expect(!aggs[0].same(aggs[5]));
    try expectError("SELECT string_agg(DISTINCT x, ',' ORDER BY y) FROM (VALUES ('a', 1)) AS t(x, y)", .binding, &.{ "DISTINCT", "ORDER BY" });
    try expectError("SELECT percentile_cont(0.5) FROM (VALUES (1)) AS t(x)", .binding, &.{"WITHIN GROUP"});
    try expectError("SELECT percentile_cont(2) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)", .execution, &.{"between 0 and 1"});
    try expectError("SELECT string_agg(x, x) FROM (VALUES ('a')) AS t(x)", .binding, &.{"separator"});
}

/// A count as a `BIGINT` value.
fn bigint(n: u64) i64 {
    return @intCast(@min(n, std.math.maxInt(i64)));
}
