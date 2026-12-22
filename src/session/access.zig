//! Privileges, owners, roles and admins (change privileges-and-roles).
//!
//! Everything is kept in access stores: one `storage.saved.Saved` map of
//! text keys to text values per catalog (design D14), in the catalog's
//! data directory or, for the main catalog in memory, in
//! `Catalog.memory_access`. The main catalog's store also holds the roles,
//! memberships and admin attributes; every store holds the owners and
//! grants of its own objects. Keys are a kind and lower-cased,
//! length-prefixed parts:
//!
//!   format                                   "1"
//!   role/<n>:<role>                          the role's spelling
//!   admin/<n>:<user>                         ""
//!   member/<n>:<role>/<n>:<member>           ""
//!   owner/schema/<n>:<schema>                the owner's spelling
//!   owner/object/<n>:<schema>/<n>:<name>     the owner's spelling
//!   grant/catalog/<n>:<grantee>              privilege letters
//!   grant/schema/<n>:<schema>/<n>:<grantee>  privilege letters
//!   grant/object/<n>:<schema>/<n>:<name>/<n>:<grantee>
//!
//! The grantee `public` is everyone.
const std = @import("std");
const types = @import("../types.zig");
const storage = @import("../storage.zig");
const exec = @import("../exec.zig");
const session_mod = @import("session.zig");
const users_mod = @import("users.zig");
const Catalog = @import("catalogs.zig").Catalog;
const Saved = storage.saved.Saved;
const AccessPair = storage.directory.AccessPair;
const Snapshot = exec.catalog.Snapshot;
const Database = session_mod.Database;
const Diagnostic = types.Diagnostic;
const sql = @import("../sql.zig");

/// The grantee that stands for everyone.
pub const public = "public";

/// The privileges of a grant (design D1).
pub const Privileges = packed struct(u8) {
    select: bool = false,
    insert: bool = false,
    update: bool = false,
    delete: bool = false,
    create: bool = false,
    _: u3 = 0,

    pub const none: Privileges = .{};
    /// `ALL` on a table.
    pub const table: Privileges = .{ .select = true, .insert = true, .update = true, .delete = true };
    /// `ALL` on a view.
    pub const view: Privileges = .{ .select = true };
    /// `ALL` on a schema or catalog.
    pub const all: Privileges = .{ .select = true, .insert = true, .update = true, .delete = true, .create = true };

    const letters = "siudc";
    const names = [_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE" };

    fn bits(p: Privileges) u5 {
        return @truncate(@as(u8, @bitCast(p)));
    }

    fn ofBits(b: u5) Privileges {
        return @bitCast(@as(u8, b));
    }

    pub fn isEmpty(p: Privileges) bool {
        return p.bits() == 0;
    }

    pub fn join(a: Privileges, b: Privileges) Privileges {
        return ofBits(a.bits() | b.bits());
    }

    pub fn without(a: Privileges, b: Privileges) Privileges {
        return ofBits(a.bits() & ~b.bits());
    }

    pub fn covers(have: Privileges, need: Privileges) bool {
        return need.bits() & ~have.bits() == 0;
    }

    /// The letters a store keeps, in order (`siudc`).
    pub fn text(p: Privileges, buf: *[5]u8) []const u8 {
        var n: usize = 0;
        for (0..5) |i| {
            if (p.bits() & (@as(u5, 1) << @intCast(i)) != 0) {
                buf[n] = letters[i];
                n += 1;
            }
        }
        return buf[0..n];
    }

    pub fn parse(t: []const u8) Privileges {
        var b: u5 = 0;
        for (t) |c| if (std.mem.indexOfScalar(u8, letters, c)) |i| {
            b |= @as(u5, 1) << @intCast(i);
        };
        return ofBits(b);
    }

    /// Each privilege's SQL name, in order.
    pub fn list(p: Privileges, out: *[5][]const u8) []const []const u8 {
        var n: usize = 0;
        for (0..5) |i| {
            if (p.bits() & (@as(u5, 1) << @intCast(i)) != 0) {
                out[n] = names[i];
                n += 1;
            }
        }
        return out[0..n];
    }

    /// The first privilege of `p`, by name (for messages).
    pub fn first(p: Privileges) []const u8 {
        var out: [5][]const u8 = undefined;
        const l = p.list(&out);
        return if (l.len > 0) l[0] else "";
    }
};

// Keys ---------------------------------------------------------------

/// A key of `head` (`role`, `owner/object`, ...) and `parts`, lower-cased
/// and length-prefixed, allocated with `a`.
pub fn key(a: std.mem.Allocator, head: []const u8, parts: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, head);
    for (parts) |part| {
        try out.print(a, "/{d}:", .{part.len});
        const start = out.items.len;
        try out.appendSlice(a, part);
        for (out.items[start..]) |*c| c.* = std.ascii.toLower(c.*);
    }
    return out.items;
}

/// A key taken apart: its words (`grant`, `object`) and its parts.
pub const Decoded = struct {
    words: [2][]const u8 = .{ "", "" },
    parts: [3][]const u8 = .{ "", "", "" },
    count: usize = 0,

    pub fn is(dk: Decoded, w0: []const u8, w1: []const u8) bool {
        return std.mem.eql(u8, dk.words[0], w0) and std.mem.eql(u8, dk.words[1], w1);
    }
};

/// Takes a key apart; null for one it does not know.
pub fn decode(k: []const u8) ?Decoded {
    var dk: Decoded = .{};
    var words: usize = 0;
    var i: usize = 0;
    while (i < k.len) {
        if (std.ascii.isDigit(k[i])) {
            const colon = std.mem.indexOfScalarPos(u8, k, i, ':') orelse return null;
            const len = std.fmt.parseInt(usize, k[i..colon], 10) catch return null;
            if (colon + 1 + len > k.len or dk.count == dk.parts.len) return null;
            dk.parts[dk.count] = k[colon + 1 .. colon + 1 + len];
            dk.count += 1;
            i = colon + 1 + len;
        } else {
            const end = std.mem.indexOfScalarPos(u8, k, i, '/') orelse k.len;
            if (words == dk.words.len) return null;
            dk.words[words] = k[i..end];
            words += 1;
            i = end;
        }
        if (i < k.len) {
            if (k[i] != '/') return null;
            i += 1;
        }
    }
    return dk;
}

// Stores --------------------------------------------------------------

/// The access store of a catalog.
pub fn store(cat: *Catalog) *Saved {
    return if (cat.directory) |dir| &dir.access else &cat.memory_access;
}

/// The main catalog's store: roles, memberships, admins.
pub fn mainStore(db: *Database) *Saved {
    return store(&db.main);
}

/// Sets or drops `pairs` in the store of `cat`, durably with a data
/// directory; on failure nothing changes.
pub fn save(db: *Database, cat: *Catalog, pairs: []const AccessPair, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (pairs.len == 0) return;
    const gpa = db.allocator();
    if (cat.directory) |dir| return dir.saveAccess(gpa, pairs, d);
    try apply(gpa, &cat.memory_access, pairs);
}

/// Applies `pairs` to a store in memory, all or nothing.
pub fn apply(gpa: std.mem.Allocator, s: *Saved, pairs: []const AccessPair) error{OutOfMemory}!void {
    try s.map.ensureUnusedCapacity(gpa, pairs.len);
    const prepared = try gpa.alloc(Saved.Prepared, pairs.len);
    defer gpa.free(prepared);
    var n: usize = 0;
    errdefer for (prepared[0..n]) |p| p.discard(gpa);
    for (pairs) |p| {
        prepared[n] = try s.prepare(gpa, p.key, p.value);
        n += 1;
    }
    for (prepared) |p| s.apply(gpa, p);
}

/// The catalogs of the database: the main one, then the attached ones.
pub fn catalogs(db: *Database, a: std.mem.Allocator) error{OutOfMemory}![]*Catalog {
    const list = try a.alloc(*Catalog, 1 + db.attached.items.len);
    list[0] = &db.main;
    for (list[1..], db.attached.items) |*o, c| o.* = c;
    return list;
}

// Users and roles ------------------------------------------------------

/// The stored spelling of the role `name`, if any.
pub fn findRole(db: *Database, a: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
    return mainStore(db).map.get(try key(a, "role", &.{name}));
}

pub fn isAdmin(db: *Database, a: std.mem.Allocator, user: []const u8) error{OutOfMemory}!bool {
    return mainStore(db).map.contains(try key(a, "admin", &.{user}));
}

/// Whether `name` is reserved for both users and roles.
pub fn reserved(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, public);
}

/// The failure for a name a user or role cannot take, if any: `public`,
/// an existing role (for a user) or user (for a role).
pub fn checkNewName(db: *Database, a: std.mem.Allocator, name: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (reserved(name)) return d.fail(.binding, "\"{s}\" is reserved", .{name});
    if (try findRole(db, a, name)) |r| return d.fail(.binding, "role \"{s}\" already exists", .{r});
    if (users_mod.find(db.users(), name)) |u| return d.fail(.binding, "user \"{s}\" already exists", .{u});
}

/// What a user (or nobody) may do in a statement: whether everything,
/// else the names whose grants count (the user, `public`, the roles it is
/// a member of, directly or through roles), lower-cased.
pub const Rights = struct {
    admin: bool,
    /// The stored spelling; null for an admin's rights without a user.
    user: ?[]const u8 = null,
    names: []const []const u8 = &.{},

    pub const everything: Rights = .{ .admin = true };

    pub fn has(r: Rights, name: []const u8) bool {
        for (r.names) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    /// Whether `owner` (a stored spelling) is the rights' user.
    pub fn isUser(r: Rights, owner: []const u8) bool {
        const u = r.user orelse return false;
        return std.ascii.eqlIgnoreCase(u, owner);
    }
};

/// The rights of `user` (null: nobody, who may do everything); in `a`.
pub fn rightsOf(db: *Database, a: std.mem.Allocator, user: ?[]const u8) error{OutOfMemory}!Rights {
    const u = user orelse return .everything;
    if (try isAdmin(db, a, u)) return .{ .admin = true, .user = u };
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(a, try std.ascii.allocLowerString(a, u));
    try names.append(a, public);
    // The closure over memberships.
    const s = mainStore(db);
    var grew = true;
    while (grew) {
        grew = false;
        for (s.map.keys()) |k| {
            const dk = decode(k) orelse continue;
            if (!dk.is("member", "") or dk.count != 2) continue;
            const role = dk.parts[0];
            const member = dk.parts[1];
            const r: Rights = .{ .admin = false, .names = names.items };
            if (r.has(member) and !r.has(role)) {
                try names.append(a, role);
                grew = true;
            }
        }
    }
    return .{ .admin = false, .user = u, .names = names.items };
}

/// The roles `role` is a member of, directly or not, and itself
/// (lower-cased): for the cycle check.
pub fn rolesOf(db: *Database, a: std.mem.Allocator, role: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(a, try std.ascii.allocLowerString(a, role));
    const s = mainStore(db);
    var grew = true;
    while (grew) {
        grew = false;
        for (s.map.keys()) |k| {
            const dk = decode(k) orelse continue;
            if (!dk.is("member", "") or dk.count != 2) continue;
            const r: Rights = .{ .admin = false, .names = names.items };
            if (r.has(dk.parts[1]) and !r.has(dk.parts[0])) {
                try names.append(a, dk.parts[0]);
                grew = true;
            }
        }
    }
    return names.items;
}

// Checks --------------------------------------------------------------

/// The owner (stored spelling) of a schema (`name` null) or of an object
/// in it, if any.
pub fn ownerOf(a: std.mem.Allocator, cat: *Catalog, schema: []const u8, name: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const s = store(cat);
    const k = if (name) |n| try key(a, "owner/object", &.{ schema, n }) else try key(a, "owner/schema", &.{schema});
    return s.map.get(k);
}

/// Whether `r` owns the object (or the schema, `name` null), or its
/// schema.
pub fn owns(a: std.mem.Allocator, r: Rights, cat: *Catalog, schema: []const u8, name: ?[]const u8) error{OutOfMemory}!bool {
    if (r.user == null) return false;
    if (try ownerOf(a, cat, schema, null)) |o| if (r.isUser(o)) return true;
    if (name != null) if (try ownerOf(a, cat, schema, name)) |o| if (r.isUser(o)) return true;
    return false;
}

/// The privileges granted to `r`'s names on the catalog, on the schema
/// (when given) and on the object (when given): a grant covers what is
/// inside (design D2).
pub fn granted(a: std.mem.Allocator, r: Rights, cat: *Catalog, schema: ?[]const u8, name: ?[]const u8) error{OutOfMemory}!Privileges {
    const s = store(cat);
    var p: Privileges = .none;
    for (r.names) |to| {
        if (s.map.get(try key(a, "grant/catalog", &.{to}))) |v| p = p.join(.parse(v));
        if (schema) |sc| {
            if (s.map.get(try key(a, "grant/schema", &.{ sc, to }))) |v| p = p.join(.parse(v));
            if (name) |n| if (s.map.get(try key(a, "grant/object", &.{ sc, n, to }))) |v| {
                p = p.join(.parse(v));
            };
        }
    }
    return p;
}

/// Whether `r` may use `need` on the catalog, schema or object.
pub fn allowed(a: std.mem.Allocator, r: Rights, cat: *Catalog, schema: ?[]const u8, name: ?[]const u8, need: Privileges) error{OutOfMemory}!bool {
    if (r.admin) return true;
    if (schema) |sc| if (try owns(a, r, cat, sc, name)) return true;
    return (try granted(a, r, cat, schema, name)).covers(need);
}

/// Whether `r` may see the object (or schema): any privilege, or owner.
pub fn visible(a: std.mem.Allocator, r: Rights, cat: *Catalog, schema: []const u8, name: ?[]const u8) error{OutOfMemory}!bool {
    if (r.admin) return true;
    if (try owns(a, r, cat, schema, name)) return true;
    return !(try granted(a, r, cat, schema, name)).isEmpty();
}

/// Whether the object (`name` null: the schema) is missing from `base`,
/// the snapshot a transaction started from: then the transaction created
/// it, and it is the session's (design D15).
pub fn createdSince(base: *const Snapshot, schema: []const u8, name: ?[]const u8) bool {
    const s = base.schema(schema) orelse return true;
    const n = name orelse return false;
    return s.find(n) == null;
}

// Commits ---------------------------------------------------------------

/// The entries a commit from `current` to `next` of `cat` sets (design
/// D15): the owner `user` of every schema, table and view that is new by
/// name, and the removal of the entries of every object gone. In `a`.
/// The name under which `before` (a committed schema) holds the table of
/// identity `id`, when `next` (the schema after the commit) no longer
/// has that name.
fn renamedFrom(before: *const exec.catalog.Schema, next: *const exec.catalog.Schema, id: u64) ?[]const u8 {
    for (before.entries) |e| {
        if (e != .table or e.table.table.id != id) continue;
        if (next.find(e.name()) != null) return null;
        return e.name();
    }
    return null;
}

pub fn commitPairs(a: std.mem.Allocator, cat: *Catalog, current: *const Snapshot, next: *const Snapshot, user: ?[]const u8) error{OutOfMemory}![]const AccessPair {
    var pairs: std.ArrayList(AccessPair) = .empty;
    if (current == next) return &.{};
    for (next.schemas) |s| {
        const before = current.schema(s.name);
        if (before == null) if (user) |u| try pairs.append(a, .{ .key = try key(a, "owner/schema", &.{s.name}), .value = u });
        if (before) |b| if (b == s) continue;
        for (s.entries) |e| {
            if (before) |b| if (b.find(e.name()) != null) continue;
            // A table renamed by `ALTER TABLE` keeps its owner and grants
            // (design D9 of alter-table).
            if (e == .table) if (before) |b| if (renamedFrom(b, s, e.table.table.id)) |old| {
                const old_key = try key(a, "x", &.{ s.name, old });
                const old_part = decode(old_key).?.parts[1];
                for (store(cat).map.keys(), store(cat).map.values()) |k, v| {
                    const dk = decode(k) orelse continue;
                    if (!(dk.is("owner", "object") or dk.is("grant", "object"))) continue;
                    if (!std.mem.eql(u8, dk.parts[0], decode(old_key).?.parts[0]) or !std.mem.eql(u8, dk.parts[1], old_part)) continue;
                    const nk = if (dk.is("owner", "object"))
                        try key(a, "owner/object", &.{ s.name, e.name() })
                    else
                        try key(a, "grant/object", &.{ s.name, e.name(), dk.parts[2] });
                    try pairs.append(a, .{ .key = nk, .value = v });
                }
                continue;
            };
            if (user) |u| try pairs.append(a, .{ .key = try key(a, "owner/object", &.{ s.name, e.name() }), .value = u });
        }
    }
    for (store(cat).map.keys()) |k| {
        const dk = decode(k) orelse continue;
        const gone = if (dk.is("owner", "schema") or dk.is("grant", "schema"))
            next.schema(dk.parts[0]) == null
        else if (dk.is("owner", "object") or dk.is("grant", "object")) blk: {
            const s = next.schema(dk.parts[0]) orelse break :blk true;
            break :blk s.find(dk.parts[1]) == null;
        } else false;
        if (gone) try pairs.append(a, .{ .key = k, .value = null });
    }
    return pairs.items;
}

// Tests ---------------------------------------------------------------

const testing = std.testing;

test "keys are lower-cased, length-prefixed, and decode back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const k = try key(a, "grant/object", &.{ "Sales", "a/b:3", "Alice" });
    try testing.expectEqualStrings("grant/object/5:sales/5:a/b:3/5:alice", k);
    const dk = decode(k).?;
    try testing.expect(dk.is("grant", "object"));
    try testing.expectEqual(3, dk.count);
    try testing.expectEqualStrings("a/b:3", dk.parts[1]);
    try testing.expectEqualStrings("alice", dk.parts[2]);
    const m = decode(try key(a, "member", &.{ "r", "u" })).?;
    try testing.expect(m.is("member", ""));
    try testing.expect(decode("format").?.is("format", ""));
    try testing.expect(decode("role/9:x") == null);
}

test "privilege letters" {
    var buf: [5]u8 = undefined;
    const p: Privileges = .{ .select = true, .delete = true };
    try testing.expectEqualStrings("sd", p.text(&buf));
    try testing.expectEqual(p, Privileges.parse("ds"));
    try testing.expect(Privileges.all.covers(p));
    try testing.expect(!p.covers(.{ .insert = true }));
    try testing.expectEqualStrings("SELECT", p.first());
    try testing.expectEqual(Privileges{ .delete = true }, p.without(.{ .select = true }));
}

// Statements ----------------------------------------------------------

/// Fails with `permission` unless `r` is an admin's.
pub fn requireAdmin(r: Rights, what: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (r.admin) return;
    return d.fail(.permission, "permission denied: {s} needs an admin", .{what});
}

fn checkRoleName(name: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (name.len == 0) return d.fail(.binding, "a role name cannot be empty", .{});
    if (name.len > users_mod.max_name) return d.fail(.binding, "a role name has at most {d} bytes", .{users_mod.max_name});
}

/// `CREATE ROLE` (design D8); under the database lock.
pub fn createRole(db: *Database, a: std.mem.Allocator, r: Rights, cr: sql.ast.CreateRole, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    try requireAdmin(r, "CREATE ROLE", d);
    try checkRoleName(cr.name.value, d);
    if (try findRole(db, a, cr.name.value) != null and cr.if_not_exists) return;
    try checkNewName(db, a, cr.name.value, d);
    try db.markAccess(d);
    try save(db, &db.main, &.{.{ .key = try key(a, "role", &.{cr.name.value}), .value = cr.name.value }}, d);
}

/// `DROP ROLE`: the role, its memberships both ways and the grants to it
/// in every catalog (design D8).
pub fn dropRole(db: *Database, a: std.mem.Allocator, r: Rights, dr: sql.ast.DropRole, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    try requireAdmin(r, "DROP ROLE", d);
    if (try findRole(db, a, dr.name.value) == null) {
        if (dr.if_exists) return;
        return d.fail(.binding, "role \"{s}\" does not exist", .{dr.name.value});
    }
    try forget(db, a, dr.name.value, true, d);
}

/// Drops every entry naming the user or role `name`: memberships, grants
/// to it in every catalog, its admin attribute, and with `role` the role.
pub fn forget(db: *Database, a: std.mem.Allocator, name: []const u8, role: bool, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    const lower = try std.ascii.allocLowerString(a, name);
    for (try catalogs(db, a)) |cat| {
        var pairs: std.ArrayList(AccessPair) = .empty;
        for (store(cat).map.keys()) |k| {
            const dk = decode(k) orelse continue;
            const names_it = if (dk.is("member", ""))
                std.mem.eql(u8, dk.parts[0], lower) or std.mem.eql(u8, dk.parts[1], lower)
            else if (dk.is("grant", "catalog") or dk.is("grant", "schema") or dk.is("grant", "object"))
                std.mem.eql(u8, dk.parts[dk.count - 1], lower)
            else if (dk.is("admin", "") or (role and dk.is("role", "")))
                std.mem.eql(u8, dk.parts[0], lower)
            else
                false;
            if (names_it) try pairs.append(a, .{ .key = try a.dupe(u8, k), .value = null });
        }
        try save(db, cat, pairs.items, d);
    }
}

/// What a grantee name stands for.
pub const Grantee = enum { public, user, role };

/// The grantee `name`: `PUBLIC`, a user or a role; else `binding`.
pub fn grantee(db: *Database, a: std.mem.Allocator, name: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!Grantee {
    if (reserved(name)) return .public;
    if (users_mod.find(db.users(), name) != null) return .user;
    if (try findRole(db, a, name) != null) return .role;
    return d.fail(.binding, "role \"{s}\" does not exist", .{name});
}

/// `GRANT role TO member` and `REVOKE role FROM member` (design D8).
pub fn grantRoles(db: *Database, a: std.mem.Allocator, r: Rights, g: sql.ast.Grant, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    try requireAdmin(r, if (g.revoke) "REVOKE" else "GRANT", d);
    var pairs: std.ArrayList(AccessPair) = .empty;
    for (g.roles) |role| {
        if (try findRole(db, a, role.value) == null) {
            if (users_mod.find(db.users(), role.value)) |u| return d.failHint(.binding, "\"{s}\" is a user", .{u}, "only roles are granted to users and roles", .{});
            return d.fail(.binding, "role \"{s}\" does not exist", .{role.value});
        }
        for (g.grantees) |m| {
            switch (try grantee(db, a, m.value, d)) {
                .public => return d.failHint(.binding, "a role cannot be granted to PUBLIC", .{}, "grant the role's privileges to PUBLIC instead", .{}),
                .role => if (!g.revoke) for (try rolesOf(db, a, role.value)) |above| {
                    if (std.ascii.eqlIgnoreCase(above, m.value)) return d.fail(.binding, "granting role \"{s}\" to \"{s}\" would make a cycle", .{ role.value, m.value });
                },
                .user => {},
            }
            try pairs.append(a, .{ .key = try key(a, "member", &.{ role.value, m.value }), .value = if (g.revoke) null else "" });
        }
    }
    try save(db, &db.main, pairs.items, d);
}

// Listings ----------------------------------------------------------------

/// The spelling of the user or role `lower`, or `PUBLIC`.
fn spelling(db: *Database, a: std.mem.Allocator, lower: []const u8) error{OutOfMemory}![]const u8 {
    if (reserved(lower)) return "PUBLIC";
    if (users_mod.find(db.users(), lower)) |u| return u;
    if (try findRole(db, a, lower)) |r| return r;
    return lower;
}

/// The roles' spellings, sorted.
pub fn roleNames(db: *Database, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (mainStore(db).map.keys(), mainStore(db).map.values()) |k, v| {
        const dk = decode(k) orelse continue;
        if (dk.is("role", "")) try names.append(a, v);
    }
    std.mem.sort([]const u8, names.items, {}, lessName);
    return names.items;
}

fn lessName(_: void, x: []const u8, y: []const u8) bool {
    return switch (std.ascii.orderIgnoreCase(x, y)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, x, y),
    };
}

pub const Member = struct { role: []const u8, member: []const u8, is_user: bool };

/// Every membership, by role and member.
pub fn members(db: *Database, a: std.mem.Allocator) error{OutOfMemory}![]const Member {
    var list: std.ArrayList(Member) = .empty;
    for (mainStore(db).map.keys()) |k| {
        const dk = decode(k) orelse continue;
        if (!dk.is("member", "") or dk.count != 2) continue;
        const is_user = users_mod.find(db.users(), dk.parts[1]) != null;
        try list.append(a, .{ .role = try spelling(db, a, dk.parts[0]), .member = try spelling(db, a, dk.parts[1]), .is_user = is_user });
    }
    return list.items;
}

pub const Grant = struct {
    grantee: []const u8,
    catalog: []const u8,
    schema: ?[]const u8,
    name: ?[]const u8,
    view: bool,
    privilege: []const u8,
    owner: ?[]const u8,
};

/// The grants of `cat` (named `catalog_name`, its objects as `snapshot`
/// has them) that `r` sees (design D18): all for an admin, else those to
/// its names and those on what it owns.
pub fn grants(db: *Database, a: std.mem.Allocator, r: Rights, cat: *Catalog, catalog_name: []const u8, snapshot: *const Snapshot, out: *std.ArrayList(Grant)) error{OutOfMemory}!void {
    for (store(cat).map.keys(), store(cat).map.values()) |k, v| {
        const dk = decode(k) orelse continue;
        if (!std.mem.eql(u8, dk.words[0], "grant")) continue;
        const to = dk.parts[dk.count - 1];
        var schema: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        var view = false;
        var owner: ?[]const u8 = null;
        if (dk.is("grant", "schema") or dk.is("grant", "object")) {
            const s = snapshot.schema(dk.parts[0]) orelse continue;
            schema = s.name;
            owner = try ownerOf(a, cat, s.name, null);
            if (dk.is("grant", "object")) {
                const e = s.find(dk.parts[1]) orelse continue;
                name = e.name();
                view = e == .view;
                owner = try ownerOf(a, cat, s.name, e.name()) orelse owner;
            }
        }
        if (!r.admin) {
            const own = if (schema) |s| try owns(a, r, cat, s, name) else false;
            if (!own and !r.has(to)) continue;
        }
        var names: [5][]const u8 = undefined;
        for (Privileges.parse(v).list(&names)) |p| {
            try out.append(a, .{ .grantee = try spelling(db, a, to), .catalog = catalog_name, .schema = schema, .name = name, .view = view, .privilege = p, .owner = owner });
        }
    }
}
