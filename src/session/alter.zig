//! `ALTER TABLE` (change alter-table): the table's new definition, built
//! by applying the statement's actions in order to a working copy of the
//! old one (design D5), the text of the query that rebuilds its rows
//! (D3) or checks them (D4), and the `SHOW CREATE` text of tables and
//! views (D10). The session runs what this builds.
const std = @import("std");
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const plan = @import("../plan.zig");
const exec = @import("../exec.zig");
const SqlType = types.SqlType;
const Diagnostic = types.Diagnostic;
const ast = sql.ast;
const Table = exec.table.Table;
const nameText = plan.binder.nameText;

/// Where a column of the new definition takes its values from.
pub const Source = union(enum) {
    /// The old table's column of this index, as it is.
    old: u16,
    /// An expression over the old table's row, cast to the column's type
    /// (`SET DATA TYPE`, with or without `USING`).
    converted: []const u8,
    /// A new column: its default, or NULL.
    added,
};

pub const Column = struct {
    name: []const u8,
    type: SqlType,
    not_null: bool,
    default: ?[]const u8,
    field_id: u32,
    source: Source,
};

pub const Key = struct { primary: bool, columns: []u16 };

/// The definition the actions change, column by column.
pub const Working = struct {
    a: std.mem.Allocator,
    old: *const Table,
    name: []const u8,
    columns: std.ArrayList(Column) = .empty,
    keys: std.ArrayList(Key) = .empty,
    next_field_id: u32,
    /// The columns `SET NOT NULL` (or a new primary key) made `NOT NULL`,
    /// by index into `columns`: checked against the rows (design D4).
    tightened: std.ArrayList(u16) = .empty,
    /// Keys added, checked against the rows.
    added_keys: std.ArrayList(usize) = .empty,

    pub fn init(a: std.mem.Allocator, old: *const Table) error{OutOfMemory}!Working {
        var w: Working = .{ .a = a, .old = old, .name = old.name, .next_field_id = old.next_field_id };
        for (old.columns, old.defaults, 0..) |c, dflt, i| {
            try w.columns.append(a, .{ .name = c.name, .type = c.type, .not_null = c.not_null, .default = dflt, .field_id = c.field_id, .source = .{ .old = @intCast(i) } });
        }
        for (old.keys) |k| try w.keys.append(a, .{ .primary = k.primary, .columns = try a.dupe(u16, k.columns) });
        return w;
    }

    fn find(w: *const Working, name: []const u8) ?usize {
        var exact: ?usize = null;
        var folded: ?usize = null;
        for (w.columns.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name)) exact = i;
            if (std.ascii.eqlIgnoreCase(c.name, name)) folded = i;
        }
        return exact orelse folded;
    }

    fn mustFind(w: *const Working, name: ast.Name, d: *Diagnostic) error{ Sql, OutOfMemory }!usize {
        return w.find(name.value) orelse d.fail(.binding, "column \"{s}\" does not exist in table \"{s}\"", .{ name.value, w.name });
    }

    /// The key's name as `information_schema.table_constraints` gives it.
    pub fn keyName(w: *const Working, a: std.mem.Allocator, k: Key) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, w.name);
        for (k.columns) |c| {
            try out.append(a, '_');
            try out.appendSlice(a, w.columns.items[c].name);
        }
        try out.appendSlice(a, if (k.primary) "_pkey" else "_key");
        return out.items;
    }

    fn primary(w: *const Working) ?usize {
        for (w.keys.items, 0..) |k, i| if (k.primary) return i;
        return null;
    }

    /// Adds a key over the named columns.
    fn addKey(w: *Working, is_primary: bool, names: []const ast.Name, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        if (is_primary and w.primary() != null) return d.fail(.binding, "table \"{s}\" already has a primary key", .{w.name});
        const keyword = if (is_primary) "PRIMARY KEY" else "UNIQUE";
        const cols = try w.a.alloc(u16, names.len);
        for (names, cols, 0..) |n, *c, j| {
            c.* = @intCast(w.find(n.value) orelse return d.fail(.binding, "column \"{s}\" of {s} does not exist in table \"{s}\"", .{ n.value, keyword, w.name }));
            if (std.mem.indexOfScalar(u16, cols[0..j], c.*) != null) return d.fail(.binding, "column \"{s}\" appears twice in {s}", .{ n.value, keyword });
        }
        try w.keys.append(w.a, .{ .primary = is_primary, .columns = cols });
        try w.added_keys.append(w.a, w.keys.items.len - 1);
        if (is_primary) for (cols) |c| try w.tighten(c);
    }

    fn tighten(w: *Working, c: usize) error{OutOfMemory}!void {
        if (w.columns.items[c].not_null) return;
        w.columns.items[c].not_null = true;
        try w.tightened.append(w.a, @intCast(c));
    }

    /// The new field id of a column whose values change type.
    fn newId(w: *Working) u32 {
        defer w.next_field_id += 1;
        return w.next_field_id;
    }

    /// Applies one action. `env` and `text` bind defaults and type names.
    pub fn apply(w: *Working, action: ast.AlterAction, env: plan.binder.Env, text: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        const a = w.a;
        switch (action) {
            .add_column => |ac| {
                const cd = ac.column;
                if (w.find(cd.name.value)) |_| {
                    if (ac.if_not_exists) return;
                    return d.fail(.binding, "column \"{s}\" already exists in table \"{s}\"", .{ cd.name.value, w.name });
                }
                const t = try plan.binder.bindTypeName(a, env, text, cd.type_name, d);
                const col: Column = .{
                    .name = cd.name.value,
                    .type = t,
                    .not_null = cd.not_null or cd.primary_key,
                    .default = if (cd.default) |e| (if (e.kind == .null) null else e.span.text(text)) else null,
                    .field_id = w.newId(),
                    .source = .added,
                };
                if (cd.default) |e| try plan.binder.checkDefault(a, env, text, e, .{ .name = col.name, .type = col.type, .not_null = col.not_null }, d);
                try w.columns.append(a, col);
                if (cd.primary_key) try w.addKey(true, &.{cd.name}, d);
                if (cd.unique) try w.addKey(false, &.{cd.name}, d);
            },
            .drop_column => |dc| {
                const i = w.find(dc.name.value) orelse {
                    if (dc.if_exists) return;
                    return d.fail(.binding, "column \"{s}\" does not exist in table \"{s}\"", .{ dc.name.value, w.name });
                };
                if (w.columns.items.len == 1) return d.failHint(.binding, "cannot drop column \"{s}\": it is the only column of table \"{s}\"", .{ w.columns.items[i].name, w.name }, "a table needs a column; drop the table instead", .{});
                for (w.keys.items) |k| if (std.mem.indexOfScalar(u16, k.columns, @intCast(i)) != null) {
                    const kn = try w.keyName(a, k);
                    return d.failHint(.binding, "cannot drop column \"{s}\": it is part of the key \"{s}\"", .{ w.columns.items[i].name, kn }, "drop the key first: ALTER TABLE {s} DROP CONSTRAINT {s}", .{ try nameText(a, w.name), try nameText(a, kn) });
                };
                _ = w.columns.orderedRemove(i);
                for (w.keys.items) |k| for (k.columns) |*c| {
                    if (c.* > i) c.* -= 1;
                };
                var j: usize = 0;
                while (j < w.tightened.items.len) {
                    const c = w.tightened.items[j];
                    if (c == i) {
                        _ = w.tightened.orderedRemove(j);
                        continue;
                    }
                    if (c > i) w.tightened.items[j] = c - 1;
                    j += 1;
                }
            },
            .rename_column => |rc| {
                const i = try w.mustFind(rc.name, d);
                if (w.find(rc.to.value)) |other| if (other != i) {
                    return d.fail(.binding, "column \"{s}\" already exists in table \"{s}\"", .{ rc.to.value, w.name });
                };
                w.columns.items[i].name = rc.to.value;
            },
            // The schema's names are checked by the session.
            .rename_table => |n| w.name = n.value,
            .set_type => |st| {
                const i = try w.mustFind(st.name, d);
                const c = &w.columns.items[i];
                const t = try plan.binder.bindTypeName(a, env, text, st.type_name, d);
                if (t.eql(c.type) and st.using == null) return;
                const from = c.type;
                c.type = t;
                switch (c.source) {
                    // A column added by this statement starts with its
                    // default (or NULL) in the new type.
                    .added => {},
                    .old => |o| {
                        c.source = .{ .converted = if (st.using) |e| e.span.text(text) else try nameText(a, w.old.columns[o].name) };
                        c.field_id = w.newId();
                    },
                    .converted => |prev| {
                        c.source = .{ .converted = if (st.using) |e| e.span.text(text) else try std.fmt.allocPrint(a, "CAST(({s}) AS {f})", .{ prev, from }) };
                    },
                }
                // The default must still fit (assignment rules).
                if (c.default) |dflt| try checkDefaultText(a, env, dflt, c.*, d);
            },
            .set_default => |sd| {
                const i = try w.mustFind(sd.name, d);
                const c = &w.columns.items[i];
                try plan.binder.checkDefault(a, env, text, sd.default, .{ .name = c.name, .type = c.type, .not_null = c.not_null }, d);
                c.default = if (sd.default.kind == .null) null else sd.default.span.text(text);
            },
            .drop_default => |n| w.columns.items[try w.mustFind(n, d)].default = null,
            .set_not_null => |n| try w.tighten(try w.mustFind(n, d)),
            .drop_not_null => |n| {
                const i = try w.mustFind(n, d);
                if (w.primary()) |p| if (std.mem.indexOfScalar(u16, w.keys.items[p].columns, @intCast(i)) != null) {
                    return d.fail(.binding, "column \"{s}\" is part of the primary key of table \"{s}\" and stays NOT NULL", .{ w.columns.items[i].name, w.name });
                };
                w.columns.items[i].not_null = false;
                if (std.mem.indexOfScalar(u16, w.tightened.items, @intCast(i))) |j| _ = w.tightened.orderedRemove(j);
            },
            .add_key => |k| try w.addKey(k.primary, k.columns, d),
            .drop_constraint => |dc| {
                for (w.keys.items, 0..) |k, i| {
                    if (!std.ascii.eqlIgnoreCase(try w.keyName(a, k), dc.name.value)) continue;
                    _ = w.keys.orderedRemove(i);
                    var j: usize = 0;
                    while (j < w.added_keys.items.len) {
                        const x = w.added_keys.items[j];
                        if (x == i) {
                            _ = w.added_keys.orderedRemove(j);
                            continue;
                        }
                        if (x > i) w.added_keys.items[j] = x - 1;
                        j += 1;
                    }
                    return;
                }
                if (dc.if_exists) return;
                return d.fail(.binding, "constraint \"{s}\" of table \"{s}\" does not exist", .{ dc.name.value, w.name });
            },
        }
    }

    /// Whether the new columns are the old ones, in order (design D3):
    /// the rows stay as they are.
    pub fn keepsLayout(w: *const Working) bool {
        if (w.columns.items.len != w.old.columns.len) return false;
        for (w.columns.items, w.old.columns) |c, o| if (c.field_id != o.field_id) return false;
        return true;
    }

    /// The new table's definition (copied by `Table.create`).
    pub fn definition(w: *const Working, id: u64) error{OutOfMemory}!exec.table.Definition {
        const columns = try w.a.alloc(exec.table.Column, w.columns.items.len);
        const defaults = try w.a.alloc(?[]const u8, w.columns.items.len);
        for (columns, defaults, w.columns.items) |*o, *dflt, c| {
            o.* = .{ .name = c.name, .type = c.type, .not_null = c.not_null, .field_id = c.field_id };
            dflt.* = c.default;
        }
        const keys = try w.a.alloc(exec.table.Definition.KeyDefinition, w.keys.items.len);
        for (keys, w.keys.items) |*o, k| o.* = .{ .primary = k.primary, .columns = k.columns };
        return .{ .id = id, .name = w.name, .columns = columns, .defaults = defaults, .keys = keys, .next_field_id = w.next_field_id };
    }

    /// `SELECT <new columns> FROM <old table>` (design D3): an unchanged
    /// column as itself, a converted one cast to its type, a new one its
    /// default cast to its type.
    pub fn rebuildQuery(w: *const Working, from: []const u8) error{OutOfMemory}![]const u8 {
        const a = w.a;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "SELECT ");
        for (w.columns.items, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            switch (c.source) {
                .old => |o| try out.appendSlice(a, try nameText(a, w.old.columns[o].name)),
                .converted => |e| try out.print(a, "CAST(({s}) AS {f})", .{ e, c.type }),
                .added => try out.print(a, "CAST(({s}) AS {f})", .{ c.default orelse "NULL", c.type }),
            }
        }
        try out.print(a, " FROM {s}", .{from});
        return out.items;
    }

    /// The names of the columns whose values are converted.
    pub fn convertedNames(w: *const Working, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (w.columns.items) |c| if (c.source == .converted) {
            if (out.items.len > 0) try out.appendSlice(a, ", ");
            try out.print(a, "\"{s}\"", .{c.name});
        };
        return out.items;
    }
};

/// A default's stored text, checked against a column's (new) type.
fn checkDefaultText(a: std.mem.Allocator, env: plan.binder.Env, dflt: []const u8, c: Column, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    const source = try std.fmt.allocPrint(a, "SELECT {s}", .{dflt});
    var failure: sql.parser.Failure = .{};
    const statement = sql.parser.parse(a, source, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return d.fail(.internal, "the default of column \"{s}\" does not parse: {s}", .{ c.name, failure.message }),
    };
    const body = statement.query.body;
    if (body != .select or body.select.items.len != 1 or body.select.items[0] != .expr) return d.fail(.internal, "the default of column \"{s}\" is not one expression", .{c.name});
    try plan.binder.checkDefault(a, env, source, body.select.items[0].expr.expr, .{ .name = c.name, .type = c.type, .not_null = c.not_null }, d);
}

/// `name`, qualified by its schema unless that is `public`, quoted where
/// needed.
fn qualified(a: std.mem.Allocator, schema: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    if (std.ascii.eqlIgnoreCase(schema, exec.catalog.default_schema)) return nameText(a, name);
    return std.fmt.allocPrint(a, "{s}.{s}", .{ try nameText(a, schema), try nameText(a, name) });
}

/// `SHOW CREATE TABLE` of a table (design D10).
pub fn createTableText(a: std.mem.Allocator, schema: []const u8, info: plan.binder.TableInfo) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "CREATE TABLE {s} (", .{try qualified(a, schema, info.name)});
    for (info.columns, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "{s} {f}", .{ try nameText(a, c.name), c.type });
        if (c.not_null) try out.appendSlice(a, " NOT NULL");
        if (i < info.defaults.len) if (info.defaults[i]) |dflt| try out.print(a, " DEFAULT {s}", .{dflt});
    }
    // The primary key first, as `information_schema` lists keys.
    for ([_]bool{ true, false }) |want| {
        for (info.keys) |k| {
            if (k.primary != want) continue;
            try out.appendSlice(a, if (k.primary) ", PRIMARY KEY (" else ", UNIQUE (");
            for (k.columns, 0..) |c, j| {
                if (j > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, try nameText(a, info.columns[c].name));
            }
            try out.append(a, ')');
        }
    }
    try out.append(a, ')');
    return out.items;
}

/// `SHOW CREATE VIEW` of a view (design D10).
pub fn createViewText(a: std.mem.Allocator, schema: []const u8, info: plan.binder.ViewInfo) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "CREATE VIEW {s} ", .{try qualified(a, schema, info.name)});
    if (info.columns.len > 0) {
        try out.append(a, '(');
        for (info.columns, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, try nameText(a, c));
        }
        try out.appendSlice(a, ") ");
    }
    try out.print(a, "AS {s}", .{info.text});
    return out.items;
}
