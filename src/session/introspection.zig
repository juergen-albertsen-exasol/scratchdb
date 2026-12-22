//! The tables of `information_schema` (sql-admin spec, "information_schema";
//! design D1 to D3 of introspection): built for a statement from the
//! snapshots it sees, as an `exec.table.Version` of fresh segments that the
//! statement scans like any table's rows.
const std = @import("std");
const types = @import("../types.zig");
const plan = @import("../plan.zig");
const exec = @import("../exec.zig");
const catalog = exec.catalog;
const Segment = exec.table.Segment;
const Version = exec.table.Version;
const SqlType = types.SqlType;
const Value = types.Value;
const functions = plan.functions;
const settings = @import("settings.zig");
const activity = @import("activity.zig");

/// The schema's name, matched ASCII case-insensitively.
pub const schema_name = "information_schema";

pub fn isSchema(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, schema_name);
}

pub const Table = enum {
    catalogs,
    schemata,
    tables,
    columns,
    views,
    routines,
    settings,
    prepared_statements,
    prepared_statement_parameters,
    table_constraints,
    key_column_usage,
    users,
    roles,
    role_members,
    grants,
    table_privileges,
    sessions,
    queries,

    /// The table `name` names, case-insensitively.
    pub fn find(name: []const u8) ?Table {
        inline for (all) |t| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(t))) return t;
        }
        return null;
    }

    /// In the order `information_schema.tables` lists them (by name).
    pub const all = [_]Table{ .catalogs, .columns, .grants, .key_column_usage, .prepared_statement_parameters, .prepared_statements, .queries, .role_members, .roles, .routines, .schemata, .sessions, .settings, .table_constraints, .table_privileges, .tables, .users, .views };

    pub fn columnList(t: Table) []const Column {
        return switch (t) {
            .catalogs => &catalogs_columns,
            .schemata => &schemata_columns,
            .tables => &tables_columns,
            .columns => &columns_columns,
            .views => &views_columns,
            .routines => &routines_columns,
            .settings => &settings_columns,
            .prepared_statements => &prepared_statements_columns,
            .prepared_statement_parameters => &prepared_statement_parameters_columns,
            .table_constraints => &table_constraints_columns,
            .key_column_usage => &key_column_usage_columns,
            .users => &users_columns,
            .roles => &roles_columns,
            .role_members => &role_members_columns,
            .grants => &grants_columns,
            .table_privileges => &table_privileges_columns,
            .sessions => &sessions_columns,
            .queries => &queries_columns,
        };
    }
};

pub const Column = struct { name: []const u8, type: SqlType };

fn vc(name: []const u8) Column {
    return .{ .name = name, .type = .varchar };
}

const catalogs_columns = [_]Column{ vc("catalog_name"), vc("data_dir") };
const schemata_columns = [_]Column{ vc("catalog_name"), vc("schema_name"), vc("schema_owner") };
const tables_columns = [_]Column{ vc("table_catalog"), vc("table_schema"), vc("table_name"), vc("table_type"), vc("table_owner") };
const columns_columns = [_]Column{ vc("table_catalog"), vc("table_schema"), vc("table_name"), vc("column_name"), .{ .name = "ordinal_position", .type = .integer }, vc("column_default"), vc("is_nullable"), vc("data_type") };
const views_columns = [_]Column{ vc("table_catalog"), vc("table_schema"), vc("table_name"), vc("view_definition") };
const routines_columns = [_]Column{ vc("routine_name"), vc("routine_type"), vc("function_type"), vc("extension") };
const prepared_statements_columns = [_]Column{ vc("name"), vc("statement") };
const prepared_statement_parameters_columns = [_]Column{ vc("statement_name"), .{ .name = "ordinal_position", .type = .integer }, vc("parameter_name"), vc("data_type") };
const table_constraints_columns = [_]Column{ vc("constraint_catalog"), vc("constraint_schema"), vc("constraint_name"), vc("table_catalog"), vc("table_schema"), vc("table_name"), vc("constraint_type") };
const key_column_usage_columns = [_]Column{ vc("constraint_catalog"), vc("constraint_schema"), vc("constraint_name"), vc("table_catalog"), vc("table_schema"), vc("table_name"), vc("column_name"), .{ .name = "ordinal_position", .type = .integer } };
const users_columns = [_]Column{ vc("user_name"), vc("is_admin") };
const roles_columns = [_]Column{vc("role_name")};
const role_members_columns = [_]Column{ vc("role_name"), vc("member_name"), vc("member_type") };
const grants_columns = [_]Column{ vc("grantee"), vc("object_type"), vc("object_catalog"), vc("object_schema"), vc("object_name"), vc("privilege_type") };
const table_privileges_columns = [_]Column{ vc("grantor"), vc("grantee"), vc("table_catalog"), vc("table_schema"), vc("table_name"), vc("privilege_type"), vc("is_grantable") };
const sessions_columns = [_]Column{ .{ .name = "session_id", .type = .bigint }, vc("user_name"), vc("client_address"), vc("protocol"), .{ .name = "started_at", .type = .timestamptz }, vc("state") };
const queries_columns = [_]Column{ .{ .name = "query_id", .type = .bigint }, .{ .name = "session_id", .type = .bigint }, vc("user_name"), .{ .name = "started_at", .type = .timestamptz }, vc("state"), vc("statement"), .{ .name = "rows", .type = .bigint }, .{ .name = "memory", .type = .bigint } };
const settings_columns = [_]Column{ vc("name"), vc("value"), vc("scope"), vc("source"), vc("source_file"), vc("description") };

/// A catalog as the statement sees it.
pub const CatalogView = struct {
    name: []const u8,
    data_dir: ?[]const u8,
    snapshot: *const catalog.Snapshot,
};

/// What the tables are built from.
pub const Source = struct {
    /// In `SHOW DATABASES` order: the main catalog first.
    catalogs: []const CatalogView,
    functions: *const functions.Registry,
    /// The settings as the statement's session sees them (design D3 of
    /// settings).
    settings: settings.View,
    /// The prepared statements of the statement's session (design D8 of
    /// statement-parameters).
    prepared: []const PreparedStatement = &.{},
    /// The database's users, sorted by name (design D10 of
    /// users-and-sign-in).
    users: []const User = &.{},
    /// Roles, memberships and grants (design D18 of
    /// privileges-and-roles); grants only those the session may see.
    roles: []const []const u8 = &.{},
    members: []const Member = &.{},
    grants: []const Grant = &.{},
    /// The sessions and running statements the session sees (design D4
    /// of sessions-and-kill).
    activity: activity.Snapshot = .{ .sessions = &.{}, .queries = &.{} },
    /// Owners and what the session sees; without it everything, no
    /// owners.
    access: ?Access = null,
    ctx: *anyopaque,
    /// A view's columns, bound now; null when its query no longer binds
    /// (design D3).
    view_columns: *const fn (ctx: *anyopaque, catalog_name: []const u8, schema: []const u8, view: []const u8) error{OutOfMemory}!?[]const plan.bound.Column,
};

pub const User = struct { name: []const u8, admin: bool };
pub const Member = struct { role: []const u8, member: []const u8, is_user: bool };
/// One privilege granted: on a catalog (`schema` null), a schema (`name`
/// null), a table or a view.
pub const Grant = struct {
    grantee: []const u8,
    catalog: []const u8,
    schema: ?[]const u8,
    name: ?[]const u8,
    view: bool = false,
    privilege: []const u8,
    /// The object's owner (`table_privileges.grantor`).
    owner: ?[]const u8 = null,
};

pub const Access = struct {
    ctx: *anyopaque,
    /// The owner of a schema (`name` null) or of a table or view.
    owner: *const fn (ctx: *anyopaque, catalog_name: []const u8, schema: []const u8, name: ?[]const u8) error{OutOfMemory}!?[]const u8,
    /// Whether the session sees the schema (`name` null) or the table or
    /// view (design D18 of privileges-and-roles).
    visible: *const fn (ctx: *anyopaque, catalog_name: []const u8, schema: *const catalog.Schema, name: ?[]const u8) error{OutOfMemory}!bool,
};

fn ownerOf(src: Source, c: []const u8, s: []const u8, n: ?[]const u8) error{OutOfMemory}!Value {
    const ac = src.access orelse return .null;
    return optionalText(try ac.owner(ac.ctx, c, s, n));
}

fn sees(src: Source, c: []const u8, s: *const catalog.Schema, n: ?[]const u8) error{OutOfMemory}!bool {
    const ac = src.access orelse return true;
    return ac.visible(ac.ctx, c, s, n);
}

/// A prepared statement as `information_schema` lists it.
pub const PreparedStatement = struct {
    name: []const u8,
    statement: []const u8,
    types: []const SqlType,
};

/// Rows appended into segments of `batch_size` rows.
const Rows = struct {
    gpa: std.mem.Allocator,
    column_types: []const SqlType,
    segments: std.ArrayList(*Segment) = .empty,

    fn add(r: *Rows, values: []const Value) error{OutOfMemory}!void {
        if (r.segments.items.len == 0 or r.segments.items[r.segments.items.len - 1].full()) {
            try r.segments.ensureUnusedCapacity(r.gpa, 1);
            r.segments.appendAssumeCapacity(try Segment.create(r.gpa, r.column_types));
        }
        const s = r.segments.items[r.segments.items.len - 1];
        const a = s.arena.allocator();
        for (s.columns, values) |*c, v| try c.set(a, s.len, v);
        s.len += 1;
        for (s.columns) |*c| c.len = s.len;
    }

    /// Hands the segments to a new version.
    fn finish(r: *Rows) error{OutOfMemory}!*Version {
        const v = try Version.create(r.gpa, r.segments.items);
        r.segments.deinit(r.gpa);
        r.segments = .empty;
        return v;
    }

    fn deinit(r: *Rows) void {
        for (r.segments.items) |s| s.release(r.gpa);
        r.segments.deinit(r.gpa);
    }
};

fn text(s: []const u8) Value {
    return .{ .varchar = s };
}

/// A count as a `BIGINT` value (ids, rows, bytes).
fn count(n: u64) Value {
    return .{ .int = std.math.cast(i64, n) orelse std.math.maxInt(i64) };
}

fn optionalText(s: ?[]const u8) Value {
    return if (s) |t| .{ .varchar = t } else .null;
}

/// The rows of `t`; `empty` builds none (a `columns` table asked for while
/// one is being built, design D3). `a` holds temporary text.
pub fn build(gpa: std.mem.Allocator, a: std.mem.Allocator, src: Source, t: Table, empty: bool) error{OutOfMemory}!*Version {
    const cols = t.columnList();
    const column_types = try a.alloc(SqlType, cols.len);
    for (column_types, cols) |*o, c| o.* = c.type;
    var rows: Rows = .{ .gpa = gpa, .column_types = column_types };
    defer rows.deinit();
    if (!empty) switch (t) {
        .catalogs => for (src.catalogs) |c| try rows.add(&.{ text(c.name), optionalText(c.data_dir) }),
        .schemata => for (src.catalogs) |c| {
            for (c.snapshot.schemas) |s| {
                if (try sees(src, c.name, s, null)) try rows.add(&.{ text(c.name), text(s.name), try ownerOf(src, c.name, s.name, null) });
            }
            try rows.add(&.{ text(c.name), text(schema_name), .null });
        },
        .tables => for (src.catalogs) |c| {
            for (c.snapshot.schemas) |s| {
                for (try sortedEntries(a, s)) |e| {
                    if (!try sees(src, c.name, s, e.name())) continue;
                    try rows.add(&.{ text(c.name), text(s.name), text(e.name()), text(if (e == .table) "BASE TABLE" else "VIEW"), try ownerOf(src, c.name, s.name, e.name()) });
                }
            }
            for (Table.all) |it| try rows.add(&.{ text(c.name), text(schema_name), text(@tagName(it)), text("VIEW"), .null });
        },
        .views => for (src.catalogs) |c| {
            for (c.snapshot.schemas) |s| {
                for (try sortedEntries(a, s)) |e| {
                    if (e == .view and try sees(src, c.name, s, e.name())) try rows.add(&.{ text(c.name), text(s.name), text(e.name()), text(e.view.text) });
                }
            }
        },
        .columns => for (src.catalogs) |c| {
            for (c.snapshot.schemas) |s| {
                for (try sortedEntries(a, s)) |e| if (try sees(src, c.name, s, e.name())) switch (e) {
                    .table => |te| for (te.table.columns, te.table.defaults, 0..) |col, default, i| {
                        try rows.add(&.{ text(c.name), text(s.name), text(e.name()), text(col.name), .{ .int = @intCast(i + 1) }, optionalText(default), text(if (col.not_null) "NO" else "YES"), text(try typeName(a, col.type)) });
                    },
                    .view => |v| {
                        const view_cols = try src.view_columns(src.ctx, c.name, s.name, v.name) orelse continue;
                        for (view_cols, 0..) |col, i| {
                            try rows.add(&.{ text(c.name), text(s.name), text(v.name), text(col.name), .{ .int = @intCast(i + 1) }, .null, text("YES"), text(try typeName(a, col.type)) });
                        }
                    },
                };
            }
            for (Table.all) |it| {
                for (it.columnList(), 0..) |col, i| {
                    try rows.add(&.{ text(c.name), text(schema_name), text(@tagName(it)), text(col.name), .{ .int = @intCast(i + 1) }, .null, text("YES"), text(try typeName(a, col.type)) });
                }
            }
        },
        .table_constraints, .key_column_usage => for (src.catalogs) |c| {
            for (c.snapshot.schemas) |s| {
                for (try sortedEntries(a, s)) |e| {
                    if (e != .table or !try sees(src, c.name, s, e.name())) continue;
                    const tbl = e.table.table;
                    // The primary key first, then the others in order.
                    for ([_]bool{ true, false }) |primary| for (tbl.keys) |key| {
                        if (key.primary != primary) continue;
                        const name = try keyName(a, tbl, key);
                        if (t == .table_constraints) {
                            try rows.add(&.{ text(c.name), text(s.name), text(name), text(c.name), text(s.name), text(tbl.name), text(if (key.primary) "PRIMARY KEY" else "UNIQUE") });
                        } else for (key.columns, 1..) |col, i| {
                            try rows.add(&.{ text(c.name), text(s.name), text(name), text(c.name), text(s.name), text(tbl.name), text(tbl.columns[col].name), .{ .int = @intCast(i) } });
                        }
                    };
                }
            }
        },
        .routines => for (try routineList(a, src.functions)) |r| {
            try rows.add(&.{ text(r.name), text("FUNCTION"), text(r.kind), optionalText(r.extension) });
        },
        .settings => for (settings.Setting.all) |it| {
            const source = src.settings.source(it);
            try rows.add(&.{ text(it.name()), optionalText(try src.settings.value(a, it)), text(@tagName(it.scope())), text(source.text()), optionalText(src.settings.sourceFile(it)), text(it.description()) });
        },
        .users => for (src.users) |u| try rows.add(&.{ text(u.name), text(if (u.admin) "YES" else "NO") }),
        .roles => for (src.roles) |r| try rows.add(&.{text(r)}),
        .role_members => for (src.members) |m| try rows.add(&.{ text(m.role), text(m.member), text(if (m.is_user) "USER" else "ROLE") }),
        .grants => for (src.grants) |g| {
            const kind = if (g.schema == null) "CATALOG" else if (g.name == null) "SCHEMA" else if (g.view) "VIEW" else "TABLE";
            try rows.add(&.{ text(g.grantee), text(kind), text(g.catalog), optionalText(g.schema), optionalText(g.name), text(g.privilege) });
        },
        .table_privileges => for (src.grants) |g| {
            if (g.name == null) continue;
            try rows.add(&.{ optionalText(g.owner), text(g.grantee), text(g.catalog), optionalText(g.schema), optionalText(g.name), text(g.privilege), text("NO") });
        },
        .sessions => for (src.activity.sessions) |r| {
            try rows.add(&.{ count(r.id), optionalText(r.user), optionalText(r.client), text(@tagName(r.protocol)), .{ .int = r.started }, text(r.state) });
        },
        .queries => for (src.activity.queries) |q| {
            try rows.add(&.{ count(q.id), count(q.session), optionalText(q.user), .{ .int = q.started }, text(q.state), text(q.text), count(q.rows), count(q.memory) });
        },
        .prepared_statements => for (src.prepared) |p| {
            try rows.add(&.{ text(p.name), text(p.statement) });
        },
        .prepared_statement_parameters => for (src.prepared) |p| {
            for (p.types, 1..) |pt, i| {
                try rows.add(&.{ text(p.name), .{ .int = @intCast(i) }, text(try std.fmt.allocPrint(a, "${d}", .{i})), text(try typeName(a, pt)) });
            }
        },
    };
    return rows.finish();
}

/// A key's generated name (design D6 of flight-sql-metadata): the table,
/// the key's columns in key order, then `pkey` or `key`, joined by `_`.
pub fn keyName(a: std.mem.Allocator, tbl: *const exec.table.Table, key: exec.table.Key) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, tbl.name);
    for (key.columns) |col| {
        try out.append(a, '_');
        try out.appendSlice(a, tbl.columns[col].name);
    }
    try out.appendSlice(a, if (key.primary) "_pkey" else "_key");
    return out.items;
}

/// A type's SQL name (`DECIMAL(10,2)`).
pub fn typeName(a: std.mem.Allocator, t: SqlType) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{f}", .{t});
}

fn sortedEntries(a: std.mem.Allocator, s: *const catalog.Schema) error{OutOfMemory}![]catalog.Entry {
    const entries = try a.dupe(catalog.Entry, s.entries);
    std.mem.sort(catalog.Entry, entries, {}, struct {
        fn less(_: void, x: catalog.Entry, y: catalog.Entry) bool {
            return std.mem.order(u8, x.name(), y.name()) == .lt;
        }
    }.less);
    return entries;
}

const Routine = struct { name: []const u8, kind: []const u8, extension: ?[]const u8 };

/// Every function name with its kind, by name then kind.
fn routineList(a: std.mem.Allocator, registry: *const functions.Registry) error{OutOfMemory}![]Routine {
    var list: std.ArrayList(Routine) = .empty;
    const groups = .{
        .{ "scalar", &functions.scalar_names },
        .{ "aggregate", &functions.aggregate_names },
        .{ "table", &functions.table_names },
        .{ "window", &functions.window_names },
    };
    inline for (groups) |g| {
        for (g[1]) |n| try list.append(a, .{ .name = n, .kind = g[0], .extension = null });
    }
    for (registry.functions.items) |f| {
        try list.append(a, .{ .name = f.name, .kind = if (f.kind == .aggregate) "aggregate" else "scalar", .extension = f.path });
    }
    std.mem.sort(Routine, list.items, {}, struct {
        fn less(_: void, x: Routine, y: Routine) bool {
            return switch (std.mem.order(u8, x.name, y.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.order(u8, x.kind, y.kind) == .lt,
            };
        }
    }.less);
    return list.items;
}

const testing = std.testing;

test "table names" {
    try testing.expectEqual(Table.columns, Table.find("COLUMNS").?);
    try testing.expect(Table.find("nope") == null);
    try testing.expect(isSchema("Information_Schema"));
}

test "routines list built-in functions by name, once per kind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const registry: functions.Registry = .{};
    const list = try routineList(arena.allocator(), &registry);
    var unnest_kinds: usize = 0;
    for (list, 0..) |r, i| {
        if (i > 0) try testing.expect(std.mem.order(u8, list[i - 1].name, r.name) != .gt);
        if (std.mem.eql(u8, r.name, "unnest")) unnest_kinds += 1;
    }
    try testing.expectEqual(1, unnest_kinds);
}
