//! Tokens, sessions and held results (flight-sql spec, "Handshake and
//! bearer tokens", "Token is a session"; design D5 of flight-sql-server).
//! A successful `Handshake` makes an `Entry`: a new token, a session of the
//! server's database, and the results its statements left for `DoGet`.
//! Calls carry the token; `CloseSession` ends it. An entry also keeps the
//! prepared statements its token created and their bound values (design
//! D1 of flight-sql-prepared-statements). Sign-in checks the database's
//! users through `session.users.Credentials` (design D6 of
//! users-and-sign-in). The registry also enforces the server's limits
//! (change flight-sql-limits): tickets and idle sessions expire
//! (`Registry.expire`), sign-ins are delayed per client address after
//! failures, at most `max_checks` passwords are checked at once, and
//! `max_sessions` caps the entries.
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

/// The awake clock in nanoseconds, as entries keep it.
pub fn nowNs(io: Io) i64 {
    return @intCast(Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
}

/// A held result and when it was held (design D4 of flight-sql-limits).
const HeldEntry = struct {
    held: Held,
    since: i64,
};

/// What `CancelFlightInfo` did with a ticket (design D2 of
/// flight-sql-limits).
pub const CancelOutcome = enum { dropped, stopping, unknown };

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
    results: std.AutoHashMapUnmanaged(u64, HeldEntry) = .empty,
    next_ticket: u64 = 1,
    /// Queries `DoGet` streams, by ticket number, under `results_lock`:
    /// what `CancelFlightInfo` stops (design D2 of flight-sql-limits).
    streaming: std.AutoHashMapUnmanaged(u64, *session.Query) = .empty,
    /// When a call last began or ended (`nowNs`); for idle expiry (design
    /// D4 of flight-sql-limits).
    last_active: std.atomic.Value(i64) = .init(0),
    /// Set by `Registry.expire` for an idle entry it closes; under the
    /// registry's lock.
    closing: bool = false,
    /// Prepared statements by handle number; used under `call_lock`, as
    /// every call that touches them runs statements of the session.
    handles: std.AutoHashMapUnmanaged(u64, *PreparedHandle) = .empty,
    next_handle: u64 = 1,

    /// Keeps `result` for `DoGet` and returns its ticket.
    pub fn hold(e: *Entry, gpa: Allocator, io: Io, result: Held) Allocator.Error!Ticket {
        e.results_lock.lockUncancelable(io);
        defer e.results_lock.unlock(io);
        const n = e.next_ticket;
        // Room for its stream too, so that `take` cannot fail.
        try e.streaming.ensureUnusedCapacity(gpa, @intCast(e.results.count() + 1));
        try e.results.put(gpa, n, .{ .held = result, .since = nowNs(io) });
        e.next_ticket += 1;
        return numbered('t', n);
    }

    /// Takes the result of `ticket` (single use); null when this entry
    /// holds none of that ticket. A query is listed as streaming until
    /// `endStream`.
    pub fn take(e: *Entry, io: Io, ticket: []const u8) ?Held {
        const n = numberOf('t', ticket) orelse return null;
        e.results_lock.lockUncancelable(io);
        defer e.results_lock.unlock(io);
        const kv = e.results.fetchRemove(n) orelse return null;
        if (kv.value.held == .query) e.streaming.putAssumeCapacity(n, kv.value.held.query);
        return kv.value.held;
    }

    /// The query of `ticket` no longer streams; before it is released.
    pub fn endStream(e: *Entry, io: Io, ticket: []const u8) void {
        const n = numberOf('t', ticket) orelse return;
        e.results_lock.lockUncancelable(io);
        defer e.results_lock.unlock(io);
        _ = e.streaming.remove(n);
    }

    /// `CancelFlightInfo` of `ticket`: a held result is dropped, a stream
    /// stopped (design D2 of flight-sql-limits).
    pub fn cancelTicket(e: *Entry, io: Io, ticket: []const u8) CancelOutcome {
        const n = numberOf('t', ticket) orelse return .unknown;
        var dropped: HeldEntry = blk: {
            e.results_lock.lockUncancelable(io);
            defer e.results_lock.unlock(io);
            if (e.streaming.get(n)) |q| {
                q.cancelByClient();
                return .stopping;
            }
            const kv = e.results.fetchRemove(n) orelse return .unknown;
            break :blk kv.value;
        };
        // Released outside the lock: a query takes the database's.
        dropped.held.deinit();
        return .dropped;
    }

    /// Drops the held results older than `max_age_ns` (design D4 of
    /// flight-sql-limits).
    fn expireTickets(e: *Entry, gpa: Allocator, io: Io, now: i64, max_age_ns: i64) void {
        var old: std.ArrayList(Held) = .empty;
        defer old.deinit(gpa);
        {
            e.results_lock.lockUncancelable(io);
            defer e.results_lock.unlock(io);
            var it = e.results.iterator();
            while (it.next()) |kv| {
                if (now - kv.value_ptr.since < max_age_ns) continue;
                old.append(gpa, kv.value_ptr.held) catch break;
                e.results.removeByPtr(kv.key_ptr);
                // Removing invalidates the iterator: start again.
                it = e.results.iterator();
            }
        }
        for (old.items) |*h| h.deinit();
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
        while (it.next()) |r| r.held.deinit();
        e.results.deinit(gpa);
        e.streaming.deinit(gpa);
        var handles = e.handles.valueIterator();
        while (handles.next()) |h| h.*.destroy(gpa);
        e.handles.deinit(gpa);
        // Rolls back an open transaction.
        e.session.deinit();
        gpa.destroy(e);
    }
};

/// The most password checks at once (design D7 of flight-sql-limits).
pub const max_checks = 4;

/// Failed sign-ins of one client address (design D6 of
/// flight-sql-limits).
const Attempts = struct {
    failures: u32 = 0,
    last_failure: i64 = 0,
};

/// Failures answered at once; the ones after them wait.
pub const free_failures = 3;
/// How long a failure counts.
pub const failure_window_ns: i64 = 10 * std.time.ns_per_min;
/// The longest wait, in units of `delay_unit_ns`.
pub const max_delay_units = 30;

/// The wait before a sign-in from an address with `failures` recent
/// failures, in units (1 s in the server): none for the first
/// `free_failures`, then 1, doubling with each failure, at most 30.
pub fn delayFor(failures: u32) u64 {
    if (failures < free_failures) return 0;
    const doublings = failures - free_failures;
    if (doublings >= 5) return max_delay_units;
    return @min(@as(u64, 1) << @intCast(doublings), max_delay_units);
}

/// The host of a client address `host:port` or `[host]:port`; the whole
/// text when it has no port.
pub fn hostOf(address: []const u8) []const u8 {
    if (address.len > 0 and address[0] == '[') {
        const end = std.mem.indexOfScalar(u8, address, ']') orelse return address;
        return address[1..end];
    }
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse return address;
    // More than one colon and no brackets: an IPv6 address without port.
    if (std.mem.indexOfScalar(u8, address, ':') != colon) return address;
    return address[0..colon];
}

pub const Registry = struct {
    gpa: Allocator,
    io: Io,
    db: *session.Database,
    credentials: session.users.Credentials,
    lock: Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(Token, *Entry) = .empty,
    /// Recent failed sign-ins by client host (owned keys), under `lock`
    /// (design D6 of flight-sql-limits).
    attempts: std.StringHashMapUnmanaged(Attempts) = .empty,
    /// The unit of sign-in delays; tests shorten it.
    delay_unit_ns: u64 = std.time.ns_per_s,
    /// Password checks running (design D7 of flight-sql-limits).
    checks: Io.Semaphore = .{ .permits = max_checks },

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
        var keys = r.attempts.keyIterator();
        while (keys.next()) |k| r.gpa.free(k.*);
        r.attempts.deinit(r.gpa);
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
        // No work for a sign-in beyond `max_sessions` (design D7 of
        // flight-sql-limits).
        if (try r.full(a)) |f| return .{ .failure = f };
        // An address that failed recently waits first (design D6).
        const host = hostOf(client orelse "");
        const units = r.delayBefore(host);
        if (units > 0) r.io.sleep(.{ .nanoseconds = @as(i96, units) * r.delay_unit_ns }, .awake) catch {};
        // A wrong password and an unknown user get the same answer, after
        // the same work (design D6 of users-and-sign-in); at most
        // `max_checks` at once (design D7 of flight-sql-limits).
        const checked = blk: {
            r.checks.waitUncancelable(r.io);
            defer r.checks.post(r.io);
            break :blk r.credentials.check(r.gpa, name, password) catch
                return .{ .failure = .{ .status = .resource_exhausted, .message = "not enough memory to check the password" } };
        };
        const signed_in = switch (checked) {
            .user => |u| u,
            .refused => {
                r.failed(host);
                return .{ .failure = .{ .status = .unauthenticated, .message = try std.fmt.allocPrint(a, "password authentication failed for user \"{s}\"", .{name}) } };
            },
        };
        defer r.gpa.free(signed_in);
        r.succeeded(host);

        var raw: [token_bytes]u8 = undefined;
        r.io.randomSecure(&raw) catch return .{ .failure = .{ .status = .internal, .message = "no secure random source for a token" } };
        const token = std.fmt.bytesToHex(raw, .lower);
        const e = try r.gpa.create(Entry);
        e.* = .{ .token = token, .session = r.db.sessionFor(signed_in, client, .flight) catch |err| {
            r.gpa.destroy(e);
            return err;
        } };
        e.last_active.store(nowNs(r.io), .monotonic);
        r.lock.lockUncancelable(r.io);
        // Another sign-in may have taken the last place meanwhile.
        const max = r.db.limits.max_sessions.load(.monotonic);
        const added = if (r.entries.count() >= max) error.Full else r.entries.put(r.gpa, token, e);
        r.lock.unlock(r.io);
        added catch |err| {
            e.destroy(r.gpa);
            return switch (err) {
                error.Full => .{ .failure = try fullFailure(a, max) },
                error.OutOfMemory => error.OutOfMemory,
            };
        };
        return .{ .token = token };
    }

    /// The failure of a sign-in when `max_sessions` sessions are open.
    fn full(r: *Registry, a: Allocator) Allocator.Error!?grpc.Failure {
        const max = r.db.limits.max_sessions.load(.monotonic);
        r.lock.lockUncancelable(r.io);
        const n = r.entries.count();
        r.lock.unlock(r.io);
        if (n < max) return null;
        return try fullFailure(a, max);
    }

    fn fullFailure(a: Allocator, max: u32) Allocator.Error!grpc.Failure {
        return .{ .status = .resource_exhausted, .message = try std.fmt.allocPrint(a, "too many sessions: the server holds max_sessions ({d}) already; close a session or raise max_sessions", .{max}) };
    }

    /// The wait, in `delay_unit_ns`, before a sign-in from `host` (design
    /// D6 of flight-sql-limits); forgets a record whose last failure is
    /// `failure_window_ns` old.
    fn delayBefore(r: *Registry, host: []const u8) u64 {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        const kv = r.attempts.getEntry(host) orelse return 0;
        if (nowNs(r.io) - kv.value_ptr.last_failure >= failure_window_ns) {
            const key = kv.key_ptr.*;
            r.attempts.removeByPtr(kv.key_ptr);
            r.gpa.free(key);
            return 0;
        }
        return delayFor(kv.value_ptr.failures);
    }

    /// Counts a failed sign-in of `host`; untracked when out of memory.
    fn failed(r: *Registry, host: []const u8) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        const now = nowNs(r.io);
        if (r.attempts.getPtr(host)) |at| {
            if (now - at.last_failure >= failure_window_ns) at.failures = 0;
            at.failures +|= 1;
            at.last_failure = now;
            return;
        }
        const key = r.gpa.dupe(u8, host) catch return;
        r.attempts.put(r.gpa, key, .{ .failures = 1, .last_failure = now }) catch r.gpa.free(key);
    }

    /// A sign-in of `host` succeeded: its failures are forgotten.
    fn succeeded(r: *Registry, host: []const u8) void {
        r.lock.lockUncancelable(r.io);
        defer r.lock.unlock(r.io);
        const kv = r.attempts.fetchRemove(host) orelse return;
        r.gpa.free(kv.key);
    }

    /// Ends what clients left (design D4 of flight-sql-limits): held
    /// results older than `ticket_timeout`, sessions without a call for
    /// `idle_session_timeout`, and sign-in failures older than their
    /// window. Runs on the server's expiry task.
    pub fn expire(r: *Registry) void {
        const limits = &r.db.limits;
        const ticket_ns: i64 = @intCast(limits.ticket_ms.load(.monotonic) * std.time.ns_per_ms);
        const idle_ns: i64 = @intCast(limits.idle_ms.load(.monotonic) * std.time.ns_per_ms);
        const now = nowNs(r.io);
        var held: std.ArrayList(*Entry) = .empty;
        defer held.deinit(r.gpa);
        {
            r.lock.lockUncancelable(r.io);
            defer r.lock.unlock(r.io);
            // Sign-in failures past their window.
            var at = r.attempts.iterator();
            while (at.next()) |kv| {
                if (now - kv.value_ptr.last_failure < failure_window_ns) continue;
                const key = kv.key_ptr.*;
                r.attempts.removeByPtr(kv.key_ptr);
                r.gpa.free(key);
                at = r.attempts.iterator();
            }
            held.ensureTotalCapacity(r.gpa, r.entries.count()) catch return;
            var it = r.entries.valueIterator();
            while (it.next()) |e| {
                const entry = e.*;
                // Idle: no call holds it, and none began or ended lately;
                // the registry's reference becomes ours.
                if (idle_ns > 0 and entry.refs == 1 and now - entry.last_active.load(.monotonic) >= idle_ns) {
                    entry.refs += 1;
                    entry.closing = true;
                } else entry.refs += 1;
                held.appendAssumeCapacity(entry);
            }
            for (held.items) |entry| if (entry.closing) {
                _ = r.entries.remove(entry.token);
                entry.refs -= 1;
            };
        }
        for (held.items) |e| {
            if (ticket_ns > 0) e.expireTickets(r.gpa, r.io, now, ticket_ns);
            r.release(e);
        }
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
        e.last_active.store(nowNs(r.io), .monotonic);
        return e;
    }

    pub fn release(r: *Registry, e: *Entry) void {
        r.lock.lockUncancelable(r.io);
        e.last_active.store(nowNs(r.io), .monotonic);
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

test "sign-in delays: 1 unit after three failures, doubling, at most 30" {
    const expected = [_]u64{ 0, 0, 0, 1, 2, 4, 8, 16, 30, 30, 30 };
    for (expected, 0..) |units, failures| try testing.expectEqual(units, delayFor(@intCast(failures)));
    try testing.expectEqual(@as(u64, 30), delayFor(std.math.maxInt(u32)));
}

test "the host of a client address" {
    try testing.expectEqualStrings("127.0.0.1", hostOf("127.0.0.1:52144"));
    try testing.expectEqualStrings("::1", hostOf("[::1]:52144"));
    try testing.expectEqualStrings("fe80::1", hostOf("fe80::1"));
    try testing.expectEqualStrings("10.0.0.1", hostOf("10.0.0.1"));
    try testing.expectEqualStrings("", hostOf(""));
}

test "sign-in failures are forgotten after their window; at most four checks at once" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var r: Registry = try .init(testing.allocator, testing.io, &db);
    defer r.deinit();
    for (0..3) |_| r.failed("10.0.0.1");
    try testing.expectEqual(@as(u64, 1), r.delayBefore("10.0.0.1"));
    try testing.expectEqual(@as(u64, 0), r.delayBefore("10.0.0.2"));
    // Ten minutes later: forgotten, by the next sign-in or by `expire`.
    r.attempts.getPtr("10.0.0.1").?.last_failure -= failure_window_ns;
    try testing.expectEqual(@as(u64, 0), r.delayBefore("10.0.0.1"));
    try testing.expectEqual(@as(usize, 0), r.attempts.count());
    r.failed("10.0.0.3");
    r.attempts.getPtr("10.0.0.3").?.last_failure -= failure_window_ns;
    r.expire();
    try testing.expectEqual(@as(usize, 0), r.attempts.count());
    // A success forgets them at once.
    for (0..5) |_| r.failed("10.0.0.4");
    r.succeeded("10.0.0.4");
    try testing.expectEqual(@as(u64, 0), r.delayBefore("10.0.0.4"));
    // The gate: four permits, the fifth waits.
    for (0..max_checks) |_| try r.checks.waitTimeout(testing.io, .{ .duration = .{ .raw = .{ .nanoseconds = 0 }, .clock = .awake } });
    try testing.expectError(error.Timeout, r.checks.waitTimeout(testing.io, .{ .duration = .{ .raw = .{ .nanoseconds = std.time.ns_per_ms }, .clock = .awake } }));
    for (0..max_checks) |_| r.checks.post(testing.io);
}
