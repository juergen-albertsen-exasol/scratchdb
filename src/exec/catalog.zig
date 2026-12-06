//! The catalog of a database (design D1 of schemas-and-views): one catalog,
//! `scratchdb`, of schemas, starting with the default schema `public`; each
//! schema holds tables and views in one namespace. Names match
//! case-insensitively (ASCII, as column names do) and keep their spelling.
//! Lookups are linear scans: catalogs hold tens or hundreds of objects.
//!
//! A view is its query's SQL text and its column list; the binder binds the
//! text again at every use. Dropping a table destroys only the `Table`:
//! statements holding its version keep reading it (design D2 of
//! in-memory-tables). Statements of one database run one at a time, so the
//! catalog has no lock (step 8.3 changes that).
const std = @import("std");
const table = @import("table.zig");
const Table = table.Table;

/// A view: a name for a query's text.
pub const View = struct {
    /// Owns the name, the text and the column names.
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    /// The query after `AS`, as written (a leading `WITH` included).
    text: []const u8,
    /// The names of `CREATE VIEW name (columns)`, possibly none: they
    /// rename the query's leading columns.
    columns: []const []const u8,

    pub fn create(gpa: std.mem.Allocator, name: []const u8, text: []const u8, columns: []const []const u8) error{OutOfMemory}!*View {
        const v = try gpa.create(View);
        errdefer gpa.destroy(v);
        v.* = .{ .arena = .init(gpa), .name = undefined, .text = undefined, .columns = undefined };
        errdefer v.arena.deinit();
        const a = v.arena.allocator();
        v.name = try a.dupe(u8, name);
        v.text = try a.dupe(u8, text);
        const names = try a.alloc([]const u8, columns.len);
        for (names, columns) |*o, c| o.* = try a.dupe(u8, c);
        v.columns = names;
        return v;
    }

    pub fn destroy(v: *View, gpa: std.mem.Allocator) void {
        v.arena.deinit();
        gpa.destroy(v);
    }
};

/// What a name in a schema stands for.
pub const Object = union(enum) {
    table: *Table,
    view: *View,
};

pub const Schema = struct {
    name: []const u8,
    tables: std.ArrayList(*Table) = .empty,
    views: std.ArrayList(*View) = .empty,

    /// Destroys the schema's tables and views (not its name).
    fn clear(s: *Schema, gpa: std.mem.Allocator) void {
        for (s.tables.items) |t| t.destroy(gpa);
        s.tables.deinit(gpa);
        for (s.views.items) |v| v.destroy(gpa);
        s.views.deinit(gpa);
        s.tables = .empty;
        s.views = .empty;
    }

    fn tablePosition(s: *const Schema, name: []const u8) ?usize {
        for (s.tables.items, 0..) |t, i| {
            if (std.ascii.eqlIgnoreCase(t.name, name)) return i;
        }
        return null;
    }

    fn viewPosition(s: *const Schema, name: []const u8) ?usize {
        for (s.views.items, 0..) |v, i| {
            if (std.ascii.eqlIgnoreCase(v.name, name)) return i;
        }
        return null;
    }

    /// The table or view `name`.
    pub fn find(s: *const Schema, name: []const u8) ?Object {
        if (s.tablePosition(name)) |i| return .{ .table = s.tables.items[i] };
        if (s.viewPosition(name)) |i| return .{ .view = s.views.items[i] };
        return null;
    }

    pub fn findTable(s: *const Schema, name: []const u8) ?*Table {
        return if (s.tablePosition(name)) |i| s.tables.items[i] else null;
    }

    pub fn empty(s: *const Schema) bool {
        return s.tables.items.len == 0 and s.views.items.len == 0;
    }

    /// Adds `t`, replacing (and destroying) a table of the same name. The
    /// caller has checked that no view has the name.
    pub fn putTable(s: *Schema, gpa: std.mem.Allocator, t: *Table) error{OutOfMemory}!void {
        if (s.tablePosition(t.name)) |i| {
            s.tables.items[i].destroy(gpa);
            s.tables.items[i] = t;
            return;
        }
        try s.tables.append(gpa, t);
    }

    /// Adds `v`, replacing (and destroying) a view of the same name. The
    /// caller has checked that no table has the name.
    pub fn putView(s: *Schema, gpa: std.mem.Allocator, v: *View) error{OutOfMemory}!void {
        if (s.viewPosition(v.name)) |i| {
            s.views.items[i].destroy(gpa);
            s.views.items[i] = v;
            return;
        }
        try s.views.append(gpa, v);
    }

    /// Removes and destroys the table `name`; false if there is none.
    pub fn dropTable(s: *Schema, gpa: std.mem.Allocator, name: []const u8) bool {
        const i = s.tablePosition(name) orelse return false;
        s.tables.orderedRemove(i).destroy(gpa);
        return true;
    }

    /// Removes and destroys the view `name`; false if there is none.
    pub fn dropView(s: *Schema, gpa: std.mem.Allocator, name: []const u8) bool {
        const i = s.viewPosition(name) orelse return false;
        s.views.orderedRemove(i).destroy(gpa);
        return true;
    }
};

/// The schema a qualified name points to, or what is wrong with it.
pub const Resolved = union(enum) {
    schema: *Schema,
    no_catalog,
    no_schema,
};

pub const Catalog = struct {
    /// The only catalog's name.
    pub const name = "scratchdb";
    pub const default_schema = "public";

    /// The default schema; it cannot be dropped (decided 2026-12-06).
    public: Schema = .{ .name = default_schema },
    /// The other schemas, each with its name allocated.
    others: std.ArrayList(*Schema) = .empty,

    pub fn deinit(c: *Catalog, gpa: std.mem.Allocator) void {
        c.public.clear(gpa);
        for (c.others.items) |s| destroySchema(gpa, s);
        c.others.deinit(gpa);
        c.* = .{};
    }

    fn destroySchema(gpa: std.mem.Allocator, s: *Schema) void {
        s.clear(gpa);
        gpa.free(s.name);
        gpa.destroy(s);
    }

    fn position(c: *const Catalog, schema_name: []const u8) ?usize {
        for (c.others.items, 0..) |s, i| {
            if (std.ascii.eqlIgnoreCase(s.name, schema_name)) return i;
        }
        return null;
    }

    /// The schema `schema_name` (`public` included).
    pub fn schema(c: *Catalog, schema_name: []const u8) ?*Schema {
        if (std.ascii.eqlIgnoreCase(schema_name, default_schema)) return &c.public;
        return if (c.position(schema_name)) |i| c.others.items[i] else null;
    }

    /// The schema of a name qualified by `catalog_name` and `schema_name`
    /// (`public` without one).
    pub fn resolve(c: *Catalog, catalog_name: ?[]const u8, schema_name: ?[]const u8) Resolved {
        if (catalog_name) |n| if (!std.ascii.eqlIgnoreCase(n, name)) return .no_catalog;
        return .{ .schema = c.schema(schema_name orelse default_schema) orelse return .no_schema };
    }

    /// Adds an empty schema; the caller has checked that the name is free.
    pub fn createSchema(c: *Catalog, gpa: std.mem.Allocator, schema_name: []const u8) error{OutOfMemory}!*Schema {
        const s = try gpa.create(Schema);
        errdefer gpa.destroy(s);
        s.* = .{ .name = try gpa.dupe(u8, schema_name) };
        errdefer gpa.free(s.name);
        try c.others.append(gpa, s);
        return s;
    }

    /// Removes the schema `schema_name` with its tables and views; false if
    /// there is none. `public` is never dropped.
    pub fn dropSchema(c: *Catalog, gpa: std.mem.Allocator, schema_name: []const u8) bool {
        const i = c.position(schema_name) orelse return false;
        destroySchema(gpa, c.others.orderedRemove(i));
        return true;
    }
};

const testing = std.testing;
const vector = @import("vector.zig");
const Vector = vector.Vector;

fn testTable(gpa: std.mem.Allocator, name: []const u8) !*Table {
    return Table.create(gpa, .{
        .name = name,
        .columns = &.{ .{ .name = "id", .type = .integer, .not_null = true }, .{ .name = "s", .type = .varchar, .not_null = false } },
        .defaults = &.{ null, "'x'" },
        .keys = &.{.{ .primary = true, .columns = &.{0} }},
    });
}

/// Three rows, with a long string, published into `t`.
fn fillThree(gpa: std.mem.Allocator, t: *Table) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ids = try Vector.init(a, .integer, 3);
    var ss = try Vector.init(a, .varchar, 3);
    for (0..3) |i| {
        try ids.set(a, @intCast(i), .{ .int = @intCast(i) });
        try ss.set(a, @intCast(i), .{ .varchar = "a string longer than twelve bytes" });
    }
    var built: table.Built = .{};
    const seg = try table.Segment.create(gpa, &.{ .integer, .varchar });
    try built.segments.append(gpa, seg);
    try seg.append(&.{ ids, ss }, 0, 3);
    built.rows = 3;
    try t.publish(gpa, &built);
}

test "a version held by a statement outlives DROP TABLE; everything is freed afterwards" {
    const gpa = testing.allocator;
    var catalog: Catalog = .{};
    defer catalog.deinit(gpa);
    const public = &catalog.public;
    const t = try testTable(gpa, "Items");
    try public.putTable(gpa, t);
    try testing.expect(public.findTable("ITEMS") == t);
    try fillThree(gpa, t);
    try testing.expectEqual(3, t.current.rows);

    // A statement binds the table: it holds the version.
    const held = t.current;
    held.retain();
    // A second insert copies the partly filled segment (copy-on-write).
    var built2: table.Built = .{ .replaces_last = true };
    const seg2 = try table.Segment.create(gpa, &.{ .integer, .varchar });
    try built2.segments.append(gpa, seg2);
    try seg2.append(held.segments[0].columns, 0, held.segments[0].len);
    try seg2.append(held.segments[0].columns, 0, 1);
    try t.publish(gpa, &built2);
    try testing.expectEqual(4, t.current.rows);
    try testing.expectEqual(1, t.current.segments.len);
    // The held version still reads its three rows.
    try testing.expectEqual(3, held.rows);
    try testing.expect(public.dropTable(gpa, "items"));
    try testing.expect(public.findTable("items") == null);
    const b = held.segments[0].batch();
    try testing.expectEqual(3, b.len);
    try testing.expectEqualStrings("a string longer than twelve bytes", b.columns[1].get(2).varchar);
    held.release(gpa);
    try testing.expect(!public.dropTable(gpa, "items"));
}

test "schemas, tables and views: lookups by kind and case, resolution" {
    const gpa = testing.allocator;
    var catalog: Catalog = .{};
    defer catalog.deinit(gpa);
    const sales = try catalog.createSchema(gpa, "Sales");
    try testing.expect(catalog.schema("SALES") == sales);
    try testing.expect(catalog.schema("Public") == &catalog.public);
    try testing.expect(catalog.schema("nowhere") == null);
    try testing.expectEqualStrings("Sales", sales.name);

    try sales.putTable(gpa, try testTable(gpa, "Orders"));
    try sales.putView(gpa, try View.create(gpa, "Big", "SELECT id FROM orders WHERE id > 10", &.{"x"}));
    try testing.expect(sales.find("orders").? == .table);
    const v = sales.find("BIG").?.view;
    try testing.expectEqualStrings("Big", v.name);
    try testing.expectEqualStrings("SELECT id FROM orders WHERE id > 10", v.text);
    try testing.expectEqualStrings("x", v.columns[0]);
    try testing.expect(sales.findTable("big") == null);
    try testing.expect(catalog.public.find("orders") == null);
    try testing.expect(!sales.empty());

    // Replacing a view destroys the old one.
    try sales.putView(gpa, try View.create(gpa, "big", "SELECT 1", &.{}));
    try testing.expectEqual(1, sales.views.items.len);
    try testing.expectEqualStrings("SELECT 1", sales.find("Big").?.view.text);

    try testing.expect(catalog.resolve(null, null).schema == &catalog.public);
    try testing.expect(catalog.resolve("SCRATCHDB", "sales").schema == sales);
    try testing.expect(catalog.resolve("other", "sales") == .no_catalog);
    try testing.expect(catalog.resolve(null, "nowhere") == .no_schema);

    try testing.expect(sales.dropView(gpa, "BIG"));
    try testing.expect(!sales.dropView(gpa, "big"));
    try testing.expect(sales.dropTable(gpa, "orders"));
    try testing.expect(sales.empty());
    try testing.expect(catalog.dropSchema(gpa, "sales"));
    try testing.expect(!catalog.dropSchema(gpa, "sales"));
    try testing.expect(!catalog.dropSchema(gpa, "public"));
}

test "dropping a schema frees its tables and views; a held version outlives it" {
    const gpa = testing.allocator;
    var catalog: Catalog = .{};
    defer catalog.deinit(gpa);
    const s = try catalog.createSchema(gpa, "s");
    const t = try testTable(gpa, "t");
    try s.putTable(gpa, t);
    try fillThree(gpa, t);
    try s.putTable(gpa, try testTable(gpa, "u"));
    try s.putView(gpa, try View.create(gpa, "v", "SELECT * FROM s.t", &.{ "a", "b" }));
    const held = t.current;
    held.retain();
    // CASCADE: everything goes (std.testing.allocator fails a leak).
    try testing.expect(catalog.dropSchema(gpa, "S"));
    try testing.expect(catalog.schema("s") == null);
    try testing.expectEqual(3, held.rows);
    try testing.expectEqualStrings("a string longer than twelve bytes", held.segments[0].batch().columns[1].get(0).varchar);
    held.release(gpa);
    // Schemas left at the end are freed by deinit.
    const left = try catalog.createSchema(gpa, "left");
    try left.putView(gpa, try View.create(gpa, "v", "SELECT 1", &.{}));
    try left.putTable(gpa, try testTable(gpa, "t"));
    try catalog.public.putTable(gpa, try testTable(gpa, "p"));
}
