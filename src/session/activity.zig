//! The sessions of a database and their running statements (sql-admin
//! spec, "Sessions and running statements", "Stopping statements and
//! sessions"; design D1 to D5 of sessions-and-kill). `Session` values move,
//! so the database keeps records apart from them: a `SessionRecord` that
//! the session owns, and a `StatementRecord` with the statement's token
//! that the statement (or its bound query) owns.
//! `Activity` lists them under a mutex of its own, never held while the
//! database lock is taken.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const exec = @import("../exec.zig");
const stream = @import("stream.zig");
const Cancel = exec.cancel.Cancel;

pub const Protocol = enum { local, flight };

pub const SessionRecord = struct {
    id: u64 = 0,
    /// Owned copies.
    user: ?[]const u8,
    client: ?[]const u8,
    protocol: Protocol,
    /// Real clock, microseconds since the epoch.
    started: i64,
    /// `KILL SESSION` ended it: every later statement fails.
    killed: std.atomic.Value(bool) = .init(false),
    /// Inside `BEGIN`, as of the end of its last statement.
    in_transaction: std.atomic.Value(bool) = .init(false),
    /// In `Activity.sessions`; under the activity's mutex.
    listed: bool = false,

    pub fn destroy(r: *SessionRecord, gpa: Allocator) void {
        if (r.user) |u| gpa.free(u);
        if (r.client) |c| gpa.free(c);
        gpa.destroy(r);
    }
};

pub const StatementRecord = struct {
    id: u64 = 0,
    session: *SessionRecord,
    /// Owned.
    text: []const u8,
    /// Real clock, microseconds since the epoch.
    started: i64,
    /// The statement's cancellation token (design D1 of
    /// statement-cancellation).
    token: Cancel,
    /// A streamed query's buffer, once it has one.
    buffer: ?*stream.Buffer = null,
    /// A bound query its client has not asked for yet.
    unstarted: std.atomic.Value(bool) = .init(false),

    /// A record owning a copy of `text`; free it with `destroy`.
    pub fn create(gpa: Allocator, session: *SessionRecord, text: []const u8, started: i64, token: Cancel) Allocator.Error!*StatementRecord {
        const r = try gpa.create(StatementRecord);
        errdefer gpa.destroy(r);
        r.* = .{ .session = session, .text = try gpa.dupe(u8, text), .started = started, .token = token };
        return r;
    }

    pub fn destroy(r: *StatementRecord, gpa: Allocator) void {
        gpa.free(r.text);
        gpa.destroy(r);
    }

    fn state(r: *const StatementRecord) []const u8 {
        if (r.unstarted.load(.monotonic)) return "waiting for client";
        if (r.buffer) |b| if (b.waiting.load(.monotonic)) return "waiting for client";
        return "running";
    }
};

/// Who asks: admins (and the local CLI) see everything, other users the
/// rows of their own sessions.
pub const Viewer = struct {
    admin: bool,
    user: ?[]const u8,
    /// The asking session's record.
    own: ?*const SessionRecord = null,

    fn sees(v: Viewer, r: *const SessionRecord) bool {
        if (v.admin) return true;
        const mine = v.user orelse return false;
        const theirs = r.user orelse return false;
        return std.ascii.eqlIgnoreCase(mine, theirs);
    }
};

pub const SessionRow = struct {
    id: u64,
    user: ?[]const u8,
    client: ?[]const u8,
    protocol: Protocol,
    started: i64,
    state: []const u8,
};

pub const QueryRow = struct {
    id: u64,
    session: u64,
    user: ?[]const u8,
    started: i64,
    state: []const u8,
    text: []const u8,
    rows: u64,
    memory: u64,
};

pub const Snapshot = struct {
    sessions: []const SessionRow,
    queries: []const QueryRow,
};

pub const Target = enum { query, session };

pub const KillResult = enum { done, unknown, own_session };

pub const Activity = struct {
    lock: Io.Mutex = .init,
    next_session: u64 = 1,
    next_statement: u64 = 1,
    /// In id order.
    sessions: std.ArrayList(*SessionRecord) = .empty,
    statements: std.ArrayList(*StatementRecord) = .empty,

    /// The lists only: every record belongs to a session or a statement,
    /// all ended by now.
    pub fn deinit(act: *Activity, gpa: Allocator) void {
        act.sessions.deinit(gpa);
        act.statements.deinit(gpa);
    }

    /// A new record, listed with the next id; the caller owns it and ends
    /// it with `closeSession`.
    pub fn openSession(act: *Activity, gpa: Allocator, io: Io, user: ?[]const u8, client: ?[]const u8, protocol: Protocol, started: i64) Allocator.Error!*SessionRecord {
        const r = try gpa.create(SessionRecord);
        r.* = .{ .user = null, .client = null, .protocol = protocol, .started = started };
        errdefer r.destroy(gpa);
        if (user) |u| r.user = try gpa.dupe(u8, u);
        if (client) |c| r.client = try gpa.dupe(u8, c);
        act.lock.lockUncancelable(io);
        defer act.lock.unlock(io);
        try act.sessions.ensureUnusedCapacity(gpa, 1);
        r.id = act.next_session;
        act.next_session += 1;
        r.listed = true;
        act.sessions.appendAssumeCapacity(r);
        return r;
    }

    /// Takes `r` off the list and frees it.
    pub fn closeSession(act: *Activity, gpa: Allocator, io: Io, r: *SessionRecord) void {
        act.lock.lockUncancelable(io);
        unlist(act, r);
        act.lock.unlock(io);
        r.destroy(gpa);
    }

    fn unlist(act: *Activity, r: *SessionRecord) void {
        if (!r.listed) return;
        r.listed = false;
        for (act.sessions.items, 0..) |x, i| if (x == r) {
            _ = act.sessions.orderedRemove(i);
            return;
        };
    }

    /// Lists `r` with the next id.
    pub fn addStatement(act: *Activity, gpa: Allocator, io: Io, r: *StatementRecord) Allocator.Error!void {
        act.lock.lockUncancelable(io);
        defer act.lock.unlock(io);
        try act.statements.ensureUnusedCapacity(gpa, 1);
        r.id = act.next_statement;
        act.next_statement += 1;
        act.statements.appendAssumeCapacity(r);
    }

    pub fn removeStatement(act: *Activity, io: Io, r: *StatementRecord) void {
        act.lock.lockUncancelable(io);
        defer act.lock.unlock(io);
        for (act.statements.items, 0..) |x, i| if (x == r) {
            _ = act.statements.orderedRemove(i);
            return;
        };
    }

    /// The rows `viewer` sees, copied into `a`.
    pub fn snapshot(act: *Activity, a: Allocator, io: Io, viewer: Viewer) Allocator.Error!Snapshot {
        act.lock.lockUncancelable(io);
        defer act.lock.unlock(io);
        var sessions: std.ArrayList(SessionRow) = .empty;
        for (act.sessions.items) |r| {
            if (!viewer.sees(r)) continue;
            const active = for (act.statements.items) |q| {
                if (q.session == r) break true;
            } else false;
            const state = if (active) "active" else if (r.in_transaction.load(.monotonic)) "idle in transaction" else "idle";
            try sessions.append(a, .{
                .id = r.id,
                .user = if (r.user) |u| try a.dupe(u8, u) else null,
                .client = if (r.client) |c| try a.dupe(u8, c) else null,
                .protocol = r.protocol,
                .started = r.started,
                .state = state,
            });
        }
        var queries: std.ArrayList(QueryRow) = .empty;
        for (act.statements.items) |q| {
            if (!viewer.sees(q.session)) continue;
            try queries.append(a, .{
                .id = q.id,
                .session = q.session.id,
                .user = if (q.session.user) |u| try a.dupe(u8, u) else null,
                .started = q.started,
                .state = q.state(),
                .text = try a.dupe(u8, q.text),
                .rows = q.token.rows.load(.monotonic),
                .memory = exec.cancel.memoryOf(&q.token),
            });
        }
        return .{ .sessions = sessions.items, .queries = queries.items };
    }

    /// `KILL QUERY id` or `KILL SESSION id` for `viewer` (design D5): an id
    /// it does not see is unknown.
    pub fn kill(act: *Activity, io: Io, target: Target, id: u64, viewer: Viewer) KillResult {
        act.lock.lockUncancelable(io);
        defer act.lock.unlock(io);
        switch (target) {
            .query => for (act.statements.items) |q| {
                if (q.id != id) continue;
                if (!viewer.sees(q.session)) return .unknown;
                stop(q);
                return .done;
            },
            .session => for (act.sessions.items) |r| {
                if (r.id != id) continue;
                if (!viewer.sees(r)) return .unknown;
                if (viewer.own == r) return .own_session;
                r.killed.store(true, .release);
                unlist(act, r);
                for (act.statements.items) |q| if (q.session == r) stop(q);
                return .done;
            },
        }
        return .unknown;
    }

    fn stop(q: *StatementRecord) void {
        q.token.request(.killed);
        if (q.buffer) |b| b.wake();
    }
};

const testing = std.testing;

test "records, visibility and kills" {
    const gpa = testing.allocator;
    const io = testing.io;
    var act: Activity = .{};
    defer act.deinit(gpa);
    const local = try act.openSession(gpa, io, null, null, .local, 10);
    defer act.closeSession(gpa, io, local);
    const alice = try act.openSession(gpa, io, "Alice", "127.0.0.1:5000", .flight, 20);
    defer act.closeSession(gpa, io, alice);
    const bob = try act.openSession(gpa, io, "bob", "127.0.0.1:5001", .flight, 30);
    defer act.closeSession(gpa, io, bob);
    try testing.expectEqual(@as(u64, 1), local.id);
    try testing.expectEqual(@as(u64, 3), bob.id);

    const q = try StatementRecord.create(gpa, bob, "SELECT 1", 40, .init(io, Cancel.now(io), 0));
    defer q.destroy(gpa);
    try act.addStatement(gpa, io, q);
    defer act.removeStatement(io, q);
    _ = q.token.rows.fetchAdd(5, .monotonic);
    _ = q.token.memory.fetchAdd(-7, .monotonic);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = try act.snapshot(arena.allocator(), io, .{ .admin = true, .user = null });
    try testing.expectEqual(@as(usize, 3), all.sessions.len);
    try testing.expectEqualStrings("active", all.sessions[2].state);
    try testing.expectEqualStrings("idle", all.sessions[1].state);
    try testing.expectEqual(@as(u64, 5), all.queries[0].rows);
    try testing.expectEqual(@as(u64, 0), all.queries[0].memory);
    try testing.expectEqualStrings("running", all.queries[0].state);

    // A user sees their own sessions, names matched case-insensitively.
    const hers = try act.snapshot(arena.allocator(), io, .{ .admin = false, .user = "alice" });
    try testing.expectEqual(@as(usize, 1), hers.sessions.len);
    try testing.expectEqual(@as(usize, 0), hers.queries.len);
    try testing.expectEqual(KillResult.unknown, act.kill(io, .query, q.id, .{ .admin = false, .user = "alice" }));
    try testing.expectEqual(KillResult.unknown, act.kill(io, .session, bob.id, .{ .admin = false, .user = "alice" }));
    try testing.expectEqual(KillResult.unknown, act.kill(io, .query, 99, .{ .admin = true, .user = null }));
    try testing.expectEqual(KillResult.own_session, act.kill(io, .session, local.id, .{ .admin = true, .user = null, .own = local }));

    // KILL SESSION stops its statements and takes it off the list.
    try testing.expectEqual(KillResult.done, act.kill(io, .session, bob.id, .{ .admin = true, .user = null, .own = local }));
    try testing.expect(bob.killed.load(.acquire));
    try testing.expectEqual(exec.cancel.Reason.killed, q.token.requested());
    const after = try act.snapshot(arena.allocator(), io, .{ .admin = true, .user = null });
    try testing.expectEqual(@as(usize, 2), after.sessions.len);
    try testing.expectEqual(@as(usize, 1), after.queries.len);
    try testing.expectEqual(KillResult.unknown, act.kill(io, .session, bob.id, .{ .admin = true, .user = null }));
}
