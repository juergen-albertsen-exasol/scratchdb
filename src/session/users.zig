//! Users of a database (change users-and-sign-in): password hashes,
//! the rules for names and passwords, `CREATE USER`, `ALTER USER`, `DROP
//! USER`, the first admin of `serve` and the credential check of sign-in.
//! The users themselves are a `storage.saved.Saved` map of name → PHC
//! string, held by the main data directory or, in memory, by the
//! `Database` (design D4).
const std = @import("std");
const argon2 = std.crypto.pwhash.argon2;
const types = @import("../types.zig");
const sql = @import("../sql.zig");
const Saved = @import("../storage.zig").saved.Saved;
const session_mod = @import("session.zig");
const Database = session_mod.Database;
const Diagnostic = types.Diagnostic;

/// OWASP's first Argon2id line: 19 MiB, 2 passes, 1 lane (design D5).
pub const default_params: argon2.Params = .{ .t = 2, .m = 19 * 1024, .p = 1 };
/// For tests that sign in many times in debug builds.
pub const test_params: argon2.Params = .{ .t = 1, .m = 64, .p = 1 };

pub const max_password = 256;
pub const max_name = 256;

/// The name of the first admin `serve` creates (design D8).
pub const admin = "scratchdb";

/// A PHC string is at most this long: the parameters, a 32-byte salt and
/// a 32-byte hash in base64.
const hash_buf = 128;

/// Hashes `password` with `params` into a PHC string allocated with `gpa`.
pub fn hash(gpa: std.mem.Allocator, io: std.Io, params: argon2.Params, password: []const u8) error{ OutOfMemory, Failed }![]u8 {
    var buf: [hash_buf]u8 = undefined;
    const text = argon2.strHash(password, .{ .allocator = gpa, .params = params, .mode = .argon2id }, &buf, io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
    return gpa.dupe(u8, text);
}

/// Whether `password` matches the PHC string `phc`, checked with the
/// parameters it carries.
pub fn verify(gpa: std.mem.Allocator, io: std.Io, phc: []const u8, password: []const u8) error{OutOfMemory}!bool {
    argon2.strVerify(phc, password, .{ .allocator = gpa }, io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// The stored spelling of the user `name` (ASCII case-insensitive), if
/// any.
pub fn find(users: *const Saved, name: []const u8) ?[]const u8 {
    for (users.map.keys()) |k| {
        if (std.ascii.eqlIgnoreCase(k, name)) return k;
    }
    return null;
}

/// The users' names, sorted (case-insensitively, then by bytes), in `a`.
pub fn sortedNames(a: std.mem.Allocator, users: *const Saved) error{OutOfMemory}![]const []const u8 {
    const names = try a.dupe([]const u8, users.map.keys());
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return switch (std.ascii.orderIgnoreCase(x, y)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, x, y),
            };
        }
    }.less);
    return names;
}

/// A user name `CREATE USER` accepts (design D2); fails with `binding`.
pub fn checkName(name: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (name.len == 0) return d.fail(.binding, "a user name cannot be empty", .{});
    if (name.len > max_name) return d.fail(.binding, "a user name has at most {d} bytes", .{max_name});
    if (std.mem.indexOfScalar(u8, name, ':') != null) return d.failHint(.binding, "a user name cannot contain ':'", .{}, "sign-in sends user:password, so the name ends at the first ':'", .{});
}

/// A password `CREATE USER` and `ALTER USER` accept; the message never
/// holds the password.
pub fn checkPassword(password: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    if (password.len == 0) return d.fail(.binding, "a password cannot be empty", .{});
    if (password.len > max_password) return d.fail(.binding, "a password has at most {d} bytes", .{max_password});
}

/// `CREATE USER`; under the database lock.
pub fn create(db: *Database, cu: sql.ast.CreateUser, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    try checkName(cu.name.value, d);
    if (find(db.users(), cu.name.value)) |existing| {
        if (cu.if_not_exists) return;
        return d.fail(.binding, "user \"{s}\" already exists", .{existing});
    }
    try checkPassword(cu.password, d);
    try save(db, cu.name.value, cu.password, d);
}

/// `ALTER USER ... PASSWORD`; under the database lock.
pub fn alter(db: *Database, au: sql.ast.AlterUser, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    const name = find(db.users(), au.name.value) orelse return d.fail(.binding, "user \"{s}\" does not exist", .{au.name.value});
    try checkPassword(au.password, d);
    try save(db, name, au.password, d);
}

/// `DROP USER`; `current` is the user the statement's session signed in
/// as. Under the database lock.
pub fn drop(db: *Database, du: sql.ast.DropUser, current: ?[]const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    const name = find(db.users(), du.name.value) orelse {
        if (du.if_exists) return;
        return d.fail(.binding, "user \"{s}\" does not exist", .{du.name.value});
    };
    if (current) |c| if (std.ascii.eqlIgnoreCase(c, name)) {
        return d.failHint(.binding, "cannot drop the current user \"{s}\"", .{name}, "sign in as another user to drop it", .{});
    };
    // A copy: the stored name is freed by the change.
    const owned = try d.arena.dupe(u8, name);
    try db.saveUser(owned, null, d);
}

/// Hashes `password` and stores it for `name` (durable with a data
/// directory).
fn save(db: *Database, name: []const u8, password: []const u8, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
    const gpa = db.allocator();
    const phc = hash(gpa, db.io, db.password_params, password) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed => return d.fail(.internal, "cannot hash the password", .{}),
    };
    defer gpa.free(phc);
    // A copy of the name: an existing key is freed by the change.
    const owned = try d.arena.dupe(u8, name);
    try db.saveUser(owned, phc, d);
}

/// What sign-in answers (design D6).
pub const Outcome = union(enum) {
    /// The user signed in, its stored spelling (allocated with the `gpa`
    /// passed to `check`).
    user: []u8,
    /// A wrong password or an unknown user: the same answer.
    refused,
};

/// The one place sign-in asks (design D6); step 29 adds providers here.
pub const Credentials = struct {
    db: *Database,
    /// A hash of nothing anyone knows, checked for unknown users so that
    /// both failures take as long.
    dummy: []u8,

    pub fn init(db: *Database) error{ OutOfMemory, Failed }!Credentials {
        var salt: [16]u8 = undefined;
        db.io.randomSecure(&salt) catch return error.Failed;
        var text: [32]u8 = undefined;
        const unknown = std.fmt.bufPrint(&text, "{x}", .{salt}) catch unreachable;
        return .{ .db = db, .dummy = try hash(db.allocator(), db.io, db.password_params, unknown) };
    }

    pub fn deinit(c: *Credentials) void {
        c.db.allocator().free(c.dummy);
    }

    /// Checks `name` and `password`. The stored hash is copied under the
    /// database lock and checked outside it.
    pub fn check(c: *const Credentials, gpa: std.mem.Allocator, name: []const u8, password: []const u8) error{OutOfMemory}!Outcome {
        const db = c.db;
        const stored = try db.userHash(gpa, name);
        defer if (stored) |s| {
            gpa.free(s.name);
            gpa.free(s.hash);
        };
        const phc = if (stored) |s| s.hash else c.dummy;
        const ok = try verify(db.allocator(), db.io, phc, password);
        if (!ok or stored == null) return .refused;
        return .{ .user = try gpa.dupe(u8, stored.?.name) };
    }
};

const testing = std.testing;

test "hash and verify" {
    const gpa = testing.allocator;
    const phc = try hash(gpa, testing.io, test_params, "correct horse");
    defer gpa.free(phc);
    try testing.expect(std.mem.startsWith(u8, phc, "$argon2id$v=19$m=64,t=1,p=1$"));
    try testing.expect(try verify(gpa, testing.io, phc, "correct horse"));
    try testing.expect(!try verify(gpa, testing.io, phc, "correct horsE"));
    try testing.expect(!try verify(gpa, testing.io, "not a hash", "x"));
    // Two hashes of one password differ by their salts.
    const again = try hash(gpa, testing.io, test_params, "correct horse");
    defer gpa.free(again);
    try testing.expect(!std.mem.eql(u8, phc, again));
}

test "the default parameters" {
    const gpa = testing.allocator;
    const phc = try hash(gpa, testing.io, default_params, "pw");
    defer gpa.free(phc);
    try testing.expect(std.mem.startsWith(u8, phc, "$argon2id$v=19$m=19456,t=2,p=1$"));
    try testing.expect(try verify(gpa, testing.io, phc, "pw"));
}

test "names and passwords" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{ .arena = arena.allocator() };
    try checkName("alice", &d);
    try testing.expectError(error.Sql, checkName("", &d));
    try testing.expectError(error.Sql, checkName("a:b", &d));
    try testing.expectError(error.Sql, checkName(&@as([257]u8, @splat('a')), &d));
    try checkPassword("x", &d);
    try testing.expectError(error.Sql, checkPassword("", &d));
    try testing.expectError(error.Sql, checkPassword(&@as([257]u8, @splat('x')), &d));
    try checkPassword(&@as([256]u8, @splat('x')), &d);
}

test "find and sorted names" {
    const gpa = testing.allocator;
    var s: Saved = .{};
    defer s.deinit(gpa);
    try s.put(gpa, "carol", "h");
    try s.put(gpa, "Alice", "h");
    try s.put(gpa, "bob", "h");
    try testing.expectEqualStrings("Alice", find(&s, "ALICE").?);
    try testing.expect(find(&s, "dave") == null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const names = try sortedNames(arena.allocator(), &s);
    try testing.expectEqualStrings("Alice", names[0]);
    try testing.expectEqualStrings("bob", names[1]);
    try testing.expectEqualStrings("carol", names[2]);
}
