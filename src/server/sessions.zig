//! Tokens, sessions and held results (flight-sql spec, "Handshake and
//! bearer tokens", "Token is a session"; design D5 of flight-sql-server).
//! A successful `Handshake` makes an `Entry`: a new token, a session of the
//! server's database, and the results its statements left for `DoGet`.
//! Calls carry the token; `CloseSession` ends it. An entry also keeps the
//! prepared statements its token created and their bound values (design
//! D1 of flight-sql-prepared-statements). Sign-in checks the database's
//! users through `session.users.Credentials` (design D6 of
//! users-and-sign-in).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const session = @import("../session.zig");
const grpc = @import("../wire.zig").grpc;

/// The user `serve` creates on a database without users.
pub const user = session.users.admin;

/// The bytes of a token; sent as 64 hex digits.
pub const token_bytes = 32;
pub const Token = [token_bytes * 2]u8;

/// A held result's ticket: `t` and 16 hex digits.
pub const Ticket = [17]u8;

/// A prepared statement's handle: `h` and 16 hex digits.
pub const Handle = [17]u8;

/// `prefix` and the 16 hex digits of `n`.
fn numbered(prefix: u8, n: u64) [17]u8 {
    var t: [17]u8 = undefined;
    t[0] = prefix;
    const digits = std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u64, n)), .lower);
    @memcpy(t[1..], &digits);
    return t;
}

/// The number of a ticket or handle `numbered` made, null for anything
/// else.
fn numberOf(prefix: u8, bytes: []const u8) ?u64 {
    if (bytes.len != 17 or bytes[0] != prefix) return null;
    return std.fmt.parseInt(u64, bytes[1..], 16) catch null;
}

/// A prepared statement of a token: what `Session.prepare` made, and the
/// values bound to it last.
pub const PreparedHandle = struct {
    prepared: *session.Prepared,
    bound: ?Bound = null,

    pub const Bound = struct {
        arena: std.heap.ArenaAllocator,
        values: []const session.ParameterValue,
    };

    /// Keeps a copy of `values` (strings too), replacing what was bound.
    pub fn bind(h: *PreparedHandle, gpa: Allocator, values: []const session.ParameterValue) Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copy = try a.dupe(session.ParameterValue, values);
        for (copy) |*v| {
            if (v.value == .varchar) v.value = .{ .varchar = try a.dupe(u8, v.value.varchar) };
        }
        if (h.bound) |*old| old.arena.deinit();
        h.bound = .{ .arena = arena, .values = copy };
    }

    fn destroy(h: *PreparedHandle, gpa: Allocator) void {
        if (h.bound) |*b| b.arena.deinit();
        h.prepared.destroy();
        gpa.destroy(h);
    }
};

/// What a ticket stands for: a statement's collected result, or a query
/// bound at `GetFlightInfo` that runs at `DoGet` (design D5 of
/// streamed-results).
pub const Held = union(enum) {
    result: session.Result,
    query: *session.Query,

    pub fn deinit(h: *Held) void {
        switch (h.*) {
            .result => |*r| r.deinit(),
            .query => |q| q.deinit(),
        }
    }
};

/// One token's session.
pub const Entry = struct {
    token: Token,
    session: session.Session,
    /// Taken by a call for its whole run: a session runs one statement at
    /// a time, while a client may send two calls of a token at once.
    call_lock: Io.Mutex = .init,
    /// The registry's reference and one per running call; under the
    /// registry's lock.
    refs: usize = 1,
    /// Held results and queries by ticket number, under `results_lock` (a
    /// `DoGet` may run while another call of the token holds `call_lock`).
    results_lock: Io.Mutex = .init,
    results: std.AutoHashMapUnmanaged(u64, Held) = .empty,
    next_ticket: u64 = 1,
    /// Prepared statements by handle number; used under `call_lock`, as
    /// every call that touches them runs statements of the session.
    handles: std.AutoHashMapUnmanaged(u64, *PreparedHandle) = .empty,
    next_handle: u64 = 1,

    /// Keeps `result` for `DoGet` and returns its ticket.
    pub fn hold(e: *Entry, gpa: Allocator, io: Io, result: Held) Allocator.Error!Ticket {
        e.results_lock.lockUncancelable(io);
        defer e.results_lock.unlock(io);
        const n = e.next_ticket;
        try e.results.put(gpa, n, result);
        e.next_ticket += 1;
        return numbered('t', n);
    }

    /// Takes the result of `ticket` (single use); null when this entry
    /// holds none of that ticket.
    pub fn take(e: *Entry, io: Io, ticket: []const u8) ?Held {
        const n = numberOf('t', ticket) orelse return null;
        e.results_lock.lockUncancelable(io);
        defer e.results_lock.unlock(io);
        const kv = e.results.fetchRemove(n) orelse return null;
        return kv.value;
    }

    /// Keeps `p` (owned from now on) and returns its handle; under
    /// `call_lock`.
    pub fn addHandle(e: *Entry, gpa: Allocator, p: *session.Prepared) Allocator.Error!Handle {
        const h = try gpa.create(PreparedHandle);
        errdefer gpa.destroy(h);
        try e.handles.ensureUnusedCapacity(gpa, 1);
        h.* = .{ .prepared = p };
        const n = e.next_handle;
        e.handles.putAssumeCapacity(n, h);
        e.next_handle += 1;
        return numbered('h', n);
    }

    /// The prepared statement of `handle`; null when this entry has none
    /// of that handle. Under `call_lock`.
    pub fn findHandle(e: *Entry, handle: []const u8) ?*PreparedHandle {
        return e.handles.get(numberOf('h', handle) orelse return null);
    }

    /// Discards the prepared statement of `handle`; false when this entry
    /// has none of that handle. Under `call_lock`.
    pub fn closeHandle(e: *Entry, gpa: Allocator, handle: []const u8) bool {
        const kv = e.handles.fetchRemove(numberOf('h', handle) orelse return false) orelse return false;
        kv.value.destroy(gpa);
        return true;
    }

    fn destroy(e: *Entry, gpa: Allocator) void {
        // Queries first: they release what they hold under the lock.
        var it = e.results.valueIterator();
        while (it.next()) |r| r.deinit();
        e.results.deinit(gpa);
        var handles = e.handles.valueIterator();
        while (handles.next()) |h| h.*.destroy(gpa);
        e.handles.deinit(gpa);
        // Rolls back an open transaction.
        e.session.deinit();
        gpa.destroy(e);
    }
};

pub const Registry = struct {
    gpa: Allocator,
    io: Io,
    db: *session.Database,
    credentials: session.users.Credentials,
    lock: Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(Token, *Entry) = .empty,

    pub fn init(gpa: Allocator, io: Io, db: *session.Database) error{ OutOfMemory, NoSecureRandom }!Registry {
        const credentials = session.users.Credentials.init(db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return error.NoSecureRandom,
        };
        return .{ .gpa = gpa, .io = io, .db = db, .credentials = credentials };
    }

    /// Ends every session; no call may run any more.
    pub fn deinit(r: *Registry) void {
        var it = r.entries.valueIterator();
        while (it.next()) |e| e.*.destroy(r.gpa);
        r.entries.deinit(r.gpa);
        r.credentials.deinit();
    }

    pub const HandshakeResult = union(enum) {
        token: Token,
        failure: grpc.Failure,
    };

    /// Checks Basic credentials against the database's users and makes a
    /// new session signed in as the user; `a` holds the failure's
    /// message.
    pub fn handshake(r: *Registry, a: Allocator, authorization: ?[]const u8, client: ?[]const u8) Allocator.Error!HandshakeResult {
        const header = authorization orelse return unauthenticated("the handshake needs an authorization header with Basic credentials");
        const encoded = std.mem.trim(u8, afterScheme(header, "Basic") orelse return unauthenticated("the handshake needs Basic credentials"), " ");
        var buf: [1024]u8 = undefined;
        const decoded = decodeBase64(encoded, &buf) orelse return unauthenticated("malformed Basic credentials");
        const colon = std.mem.indexOfScalar(u8, decoded, ':') orelse return unauthenticated("malformed Basic credentials: no ':' between user and password");
        const name = decoded[0..colon];
        const password = decoded[colon + 1 ..];
        // A wrong password and an unknown user get the same answer, after
        // the same work (design D6 of users-and-sign-in).
        const signed_in = switch (r.credentials.check(r.gpa, name, password) catch
            return .{ .failure = .{ .status = .resource_exhausted, .message = "not enough memory to check the password" } }) {
            .user => |u| u,
            .refused => return .{ .failure = .{ .status = .unauthenticated, .message = try std.fmt.allocPrint(a, "password authentication failed for user \"{s}\"", .{name}) } },
        };
        defer r.gpa.free(signed_in);

        var raw: [token_bytes]u8 = undefined;
        r.io.randomSecure(&raw) catch return .{ .failure = .{ .status = .internal, .message = "no secure random source for a token" } };
        const token = std.fmt.bytesToHex(raw, .lower);
        const e = try r.gpa.create(Entry);
        e.* = .{ .token = token, .session = r.db.sessionFor(signed_in, client, .flight) catch |err| {
            r.gpa.destroy(e);
            return err;
        } };
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        r.entries.put(r.gpa, token, e) catch |err| {
            e.destroy(r.gpa);
            return err;
        };
        return .{ .token = token };
    }

    /// The entry of a call's bearer token, with a reference the caller
    /// gives back with `release`; null: `UNAUTHENTICATED`.
    pub fn acquire(r: *Registry, authorization: ?[]const u8) ?*Entry {
        const header = authorization orelse return null;
        const token_text = std.mem.trim(u8, afterScheme(header, "Bearer") orelse return null, " ");
        if (token_text.len != @sizeOf(Token)) return null;
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        const e = r.entries.get(token_text[0..@sizeOf(Token)].*) orelse return null;
        e.refs += 1;
        return e;
    }

    pub fn release(r: *Registry, e: *Entry) void {
        r.lock.lockUncancelable(r.io);
        e.refs -= 1;
        const last = e.refs == 0;
        r.lock.unlock(r.io);
        if (last) e.destroy(r.gpa);
    }

    /// Removes the entry's token; the session ends with the last
    /// reference.
    pub fn close(r: *Registry, e: *Entry) void {
        r.lock.lockUncancelable(r.io);
        const removed = r.entries.remove(e.token);
        if (removed) e.refs -= 1;
        r.lock.unlock(r.io);
    }

    /// Sessions open (tests).
    pub fn count(r: *Registry) usize {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        return r.entries.count();
    }
};

fn unauthenticated(message: []const u8) Registry.HandshakeResult {
    return .{ .failure = .{ .status = .unauthenticated, .message = message } };
}

/// The rest of `header` after `scheme` and a space (scheme case-insensitive).
fn afterScheme(header: []const u8, scheme: []const u8) ?[]const u8 {
    if (header.len <= scheme.len or !std.ascii.eqlIgnoreCase(header[0..scheme.len], scheme) or header[scheme.len] != ' ') return null;
    return header[scheme.len + 1 ..];
}

/// Base64 with or without `=` padding (ADBC's Go client sends none).
fn decodeBase64(text: []const u8, buf: []u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "=");
    if (text.len - trimmed.len > 2) return null;
    const d = std.base64.standard_no_pad.Decoder;
    const n = d.calcSizeForSlice(trimmed) catch return null;
    if (n > buf.len) return null;
    d.decode(buf[0..n], trimmed) catch return null;
    return buf[0..n];
}

/// A password of 24 characters from `[A-Za-z0-9]` (server spec, "Server
/// password"), by rejection sampling over secure random bytes.
pub fn generatePassword(io: Io) Io.RandomSecureError![24]u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    var out: [24]u8 = undefined;
    var n: usize = 0;
    var bytes: [64]u8 = undefined;
    while (n < out.len) {
        try io.randomSecure(&bytes);
        for (bytes) |b| {
            // 248 = 4 × 62: values above it would favour the first letters.
            if (b >= 248 or n == out.len) continue;
            out[n] = alphabet[b % alphabet.len];
            n += 1;
        }
    }
    return out;
}

const testing = std.testing;

test "base64 with and without padding" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("scratchdb:compat-pw", decodeBase64("c2NyYXRjaGRiOmNvbXBhdC1wdw", &buf).?);
    try testing.expectEqualStrings("scratchdb:compat-pw", decodeBase64("c2NyYXRjaGRiOmNvbXBhdC1wdw==", &buf).?);
    try testing.expect(decodeBase64("!!!", &buf) == null);
    try testing.expect(decodeBase64("YQ===", &buf) == null);
}

test "generated passwords" {
    const a = try generatePassword(testing.io);
    const b = try generatePassword(testing.io);
    try testing.expect(!std.mem.eql(u8, &a, &b));
    for (a) |c| try testing.expect(std.ascii.isAlphanumeric(c));
}

test "handshakes, tokens, held results and closing" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    db.password_params = session.users.test_params;
    {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var d: @import("../types.zig").Diagnostic = .{ .arena = arena_state.allocator() };
        try db.firstAdmin("pw", &d);
    }
    var r: Registry = try .init(testing.allocator, testing.io, &db);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const basic = "Basic c2NyYXRjaGRiOnB3"; // scratchdb:pw
    const one = (try r.handshake(a, basic, null)).token;
    const two = (try r.handshake(a, "basic c2NyYXRjaGRiOnB3", null)).token;
    try testing.expect(!std.mem.eql(u8, &one, &two));
    try testing.expectEqual(@as(usize, 2), r.count());

    try testing.expectEqualStrings("password authentication failed for user \"scratchdb\"", (try r.handshake(a, "Basic c2NyYXRjaGRiOndyb25n", null)).failure.message); // scratchdb:wrong
    try testing.expectEqualStrings("password authentication failed for user \"postgres\"", (try r.handshake(a, "Basic cG9zdGdyZXM6cHc=", null)).failure.message); // postgres:pw
    try testing.expectEqual(grpc.Status.unauthenticated, (try r.handshake(a, null, null)).failure.status);
    try testing.expectEqual(grpc.Status.unauthenticated, (try r.handshake(a, "Basic !!!", null)).failure.status);
    try testing.expectEqual(grpc.Status.unauthenticated, (try r.handshake(a, "Bearer abc", null)).failure.status);

    var header: [7 + 64]u8 = undefined;
    _ = try std.fmt.bufPrint(&header, "Bearer {s}", .{&one});
    try testing.expect(r.acquire(null) == null);
    try testing.expect(r.acquire("Bearer not-a-token") == null);
    try testing.expect(r.acquire(basic) == null);
    const e = r.acquire(&header).?;
    // A held result: single use, only in its own entry.
    const outcome = try e.session.execute("SELECT 1 AS a");
    const ticket = try e.hold(testing.allocator, testing.io, .{ .result = outcome.result });
    try testing.expectEqualStrings("t0000000000000001", &ticket);
    var other_header: [7 + 64]u8 = undefined;
    _ = try std.fmt.bufPrint(&other_header, "Bearer {s}", .{&two});
    const other = r.acquire(&other_header).?;
    try testing.expect(other.take(testing.io, &ticket) == null);
    r.release(other);
    try testing.expect(e.take(testing.io, "nope") == null);
    var taken = e.take(testing.io, &ticket).?;
    taken.deinit();
    try testing.expect(e.take(testing.io, &ticket) == null);
    // A result never redeemed is freed with the session.
    var kept = try e.session.execute("SELECT 2 AS b");
    _ = try e.hold(testing.allocator, testing.io, .{ .result = kept.result });
    // A query never run is released with the session.
    _ = try e.hold(testing.allocator, testing.io, .{ .query = (try e.session.open("SELECT 3 AS c")).query });
    _ = &kept;
    // Handles: only in their own entry, until closed; one never closed is
    // freed with the session.
    const handle = try e.addHandle(testing.allocator, (try e.session.prepare("SELECT $1 AS a")).prepared);
    try testing.expectEqualStrings("h0000000000000001", &handle);
    try e.findHandle(&handle).?.bind(testing.allocator, &.{.{ .type = .varchar, .value = .{ .varchar = "x" }, .untyped = true }});
    try e.findHandle(&handle).?.bind(testing.allocator, &.{.{ .type = .null, .value = .null }});
    try testing.expect(e.findHandle("t0000000000000001") == null);
    try testing.expect(e.findHandle("h0000000000000002") == null);
    try testing.expect(e.closeHandle(testing.allocator, &handle));
    try testing.expect(!e.closeHandle(testing.allocator, &handle));
    try testing.expect(e.findHandle(&handle) == null);
    _ = try e.addHandle(testing.allocator, (try e.session.prepare("SELECT 1")).prepared);
    // Closing: the token is gone at once; the session ends with the call.
    r.close(e);
    try testing.expect(r.acquire(&header) == null);
    try testing.expectEqual(@as(usize, 1), r.count());
    r.release(e);
}
