//! Cancelling a statement (query-execution spec, "Cancelling statements";
//! design D1 to D3 of statement-cancellation): one token per statement,
//! shared by every pipeline of it (subqueries, CTEs, parallel workers, a
//! streamed query's task), which any thread may set and execution checks
//! between batches. A deadline (`statement_timeout`) turns into the
//! reason `timeout` at the first check after it. The token also counts
//! the statement's rows and memory for `information_schema.queries`
//! (design D2 of sessions-and-kill).
const std = @import("std");
const types = @import("../types.zig");
const Diagnostic = types.Diagnostic;

/// Why a statement stops; the first reason requested wins.
pub const Reason = enum(u8) {
    none,
    /// `statement_timeout` passed.
    timeout,
    /// `KILL QUERY` or `KILL SESSION` (step 19.2).
    killed,
    /// The client gave the statement up (`CancelFlightInfo`).
    client,
    /// The deadline of the Flight SQL call that runs it passed
    /// (`grpc-timeout`, design D1 of flight-sql-limits).
    deadline,
};

pub const Cancel = struct {
    io: std.Io,
    reason: std.atomic.Value(u8) = .init(@backingInt(Reason.none)),
    /// When the statement times out, on the awake clock; null: never.
    deadline: ?std.Io.Clock.Timestamp = null,
    /// The timeout as set, for the message.
    timeout_ms: u64 = 0,
    /// The deadline of the call that runs the statement (design D1 of
    /// flight-sql-limits); set before it runs.
    call_deadline: ?std.Io.Clock.Timestamp = null,
    /// Rows the statement's sink got so far (`pipeline.run`'s `Checked`).
    rows: std.atomic.Value(u64) = .init(0),
    /// Bytes allocated minus bytes freed by threads while `current` named
    /// this token (the accounting allocator counts them).
    memory: std.atomic.Value(i64) = .init(0),

    /// A token whose deadline is `timeout_ms` after `start` (0: none).
    pub fn init(io: std.Io, start: std.Io.Clock.Timestamp, timeout_ms: u64) Cancel {
        var c: Cancel = .{ .io = io, .timeout_ms = timeout_ms };
        if (timeout_ms > 0) {
            const ns: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;
            c.deadline = start.addDuration(.{ .raw = .{ .nanoseconds = ns }, .clock = start.clock });
        }
        return c;
    }

    /// Sets the deadline to `timeout_ms` after `start` (0: none), keeping
    /// a reason requested already; before the statement runs.
    pub fn setTimeout(c: *Cancel, start: std.Io.Clock.Timestamp, timeout_ms: u64) void {
        const t: Cancel = .init(c.io, start, timeout_ms);
        c.deadline = t.deadline;
        c.timeout_ms = t.timeout_ms;
    }

    /// The statement's start, as `init` takes it.
    pub fn now(io: std.Io) std.Io.Clock.Timestamp {
        return .now(io, .awake);
    }

    /// Asks the statement to stop for `r`, unless it was asked already.
    pub fn request(c: *Cancel, r: Reason) void {
        std.debug.assert(r != .none);
        _ = c.reason.cmpxchgStrong(@backingInt(Reason.none), @backingInt(r), .acq_rel, .acquire);
    }

    /// Why the statement should stop: the reason requested, else
    /// `timeout` once the deadline has passed, else `none`.
    pub fn requested(c: *Cancel) Reason {
        const r: Reason = @fromBackingInt(@intCast(c.reason.load(.acquire)));
        if (r != .none) return r;
        if (c.deadline == null and c.call_deadline == null) return .none;
        const now_ = Cancel.now(c.io);
        // The earlier of the two passed first.
        const timeout_passed = if (c.deadline) |dl| !now_.compare(.lt, dl) else false;
        const call_passed = if (c.call_deadline) |dl| !now_.compare(.lt, dl) else false;
        if (timeout_passed and call_passed) {
            c.request(if (c.deadline.?.compare(.lte, c.call_deadline.?)) .timeout else .deadline);
        } else if (timeout_passed) {
            c.request(.timeout);
        } else if (call_passed) {
            c.request(.deadline);
        } else return .none;
        return @fromBackingInt(@intCast(c.reason.load(.acquire)));
    }

    /// When a wait for the statement should end at the latest: the
    /// earlier of its two deadlines; null: none.
    pub fn wakeAt(c: *const Cancel) ?std.Io.Clock.Timestamp {
        const a = c.deadline orelse return c.call_deadline;
        const b = c.call_deadline orelse return a;
        return if (a.compare(.lte, b)) a else b;
    }

    /// Fails with `cancelled` when the statement should stop (design D3).
    pub fn check(c: *Cancel, d: *Diagnostic) error{ Sql, OutOfMemory }!void {
        switch (c.requested()) {
            .none => {},
            .timeout => {
                var buf: [32]u8 = undefined;
                const shown = formatMillis(&buf, c.timeout_ms);
                return d.failHint(.cancelled, "statement timeout: the statement ran longer than {s}", .{shown}, "SET statement_timeout = '<longer>' allows more time; 0 turns the timeout off", .{});
            },
            .killed => return d.fail(.cancelled, "the statement was cancelled by KILL", .{}),
            .client => return d.fail(.cancelled, "the statement was cancelled by its client", .{}),
            .deadline => return d.fail(.cancelled, "the call's deadline passed (grpc-timeout)", .{}),
        }
    }
};

/// The token of the statement the calling thread runs: set by the
/// session for its thread and by every task a statement starts, read by
/// the accounting allocator (design D2 of sessions-and-kill).
pub threadlocal var current: ?*Cancel = null;

/// Makes `token` the calling thread's statement and returns the one
/// before it, which the caller puts back (`current = prev`).
pub fn adopt(token: ?*Cancel) ?*Cancel {
    const prev = current;
    current = token;
    return prev;
}

/// Counts `bytes` (negative: freed) for the calling thread's statement.
pub fn countMemory(bytes: i64) void {
    if (current) |c| _ = c.memory.fetchAdd(bytes, .monotonic);
}

/// The memory a token counted, never below 0.
pub fn memoryOf(c: *const Cancel) u64 {
    return @intCast(@max(0, c.memory.load(.monotonic)));
}

/// A number of milliseconds as `SHOW statement_timeout` shows it: `0`, or
/// the number in the largest of `d`, `h`, `min`, `s`, `ms` that divides it
/// (design D4 of statement-cancellation).
pub fn formatMillis(buf: []u8, ms: u64) []const u8 {
    if (ms == 0) return "0";
    const units = [_]struct { u64, []const u8 }{
        .{ std.time.ms_per_day, "d" },
        .{ std.time.ms_per_hour, "h" },
        .{ std.time.ms_per_min, "min" },
        .{ std.time.ms_per_s, "s" },
    };
    for (units) |u| {
        if (ms % u[0] == 0) return std.fmt.bufPrint(buf, "{d}{s}", .{ ms / u[0], u[1] }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{d}ms", .{ms}) catch buf[0..0];
}

const testing = std.testing;

test "the first reason wins" {
    var c: Cancel = .{ .io = testing.io };
    try testing.expectEqual(Reason.none, c.requested());
    c.request(.killed);
    c.request(.client);
    try testing.expectEqual(Reason.killed, c.requested());
}

test "a passed deadline becomes timeout; none never times out" {
    const io = testing.io;
    var none: Cancel = .init(io, Cancel.now(io), 0);
    try testing.expect(none.deadline == null);
    try testing.expectEqual(Reason.none, none.requested());

    var later: Cancel = .init(io, Cancel.now(io), 60_000);
    try testing.expectEqual(Reason.none, later.requested());

    // Started a second ago, with a timeout of a millisecond.
    const start = Cancel.now(io).subDuration(.{ .raw = .{ .nanoseconds = std.time.ns_per_s }, .clock = .awake });
    var past: Cancel = .init(io, start, 1);
    try testing.expectEqual(Reason.timeout, past.requested());
    // A later request does not change it.
    past.request(.killed);
    try testing.expectEqual(Reason.timeout, past.requested());
}

test "check fails with cancelled and names the timeout" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{ .arena = arena.allocator() };
    const io = testing.io;
    var ok: Cancel = .init(io, Cancel.now(io), 0);
    try ok.check(&d);

    const start = Cancel.now(io).subDuration(.{ .raw = .{ .nanoseconds = std.time.ns_per_s }, .clock = .awake });
    var past: Cancel = .init(io, start, 50);
    try testing.expectError(error.Sql, past.check(&d));
    try testing.expectEqual(types.Category.cancelled, d.category);
    try testing.expectEqualStrings("statement timeout: the statement ran longer than 50ms", d.message);
    try testing.expect(std.mem.indexOf(u8, d.hint.?, "statement_timeout") != null);

    var killed: Cancel = .{ .io = io };
    killed.request(.killed);
    try testing.expectError(error.Sql, killed.check(&d));
    try testing.expectEqual(types.Category.cancelled, d.category);
}

test "the call's deadline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{ .arena = arena.allocator() };
    const io = testing.io;
    const second: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = std.time.ns_per_s }, .clock = .awake };
    const now_ = Cancel.now(io);
    // Passed: reason `deadline`, its own message.
    var passed: Cancel = .init(io, now_, 0);
    passed.call_deadline = now_.subDuration(second);
    try testing.expectError(error.Sql, passed.check(&d));
    try testing.expectEqual(types.Category.cancelled, d.category);
    try testing.expectEqualStrings("the call's deadline passed (grpc-timeout)", d.message);
    // Both passed: the earlier one is the reason.
    var both: Cancel = .init(io, now_.subDuration(second), 1);
    both.call_deadline = now_.subDuration(.{ .raw = .{ .nanoseconds = std.time.ns_per_ms }, .clock = .awake });
    try testing.expectEqual(Reason.timeout, both.requested());
    var both2: Cancel = .init(io, now_.subDuration(.{ .raw = .{ .nanoseconds = std.time.ns_per_ms }, .clock = .awake }), 0);
    both2.deadline = now_.subDuration(.{ .raw = .{ .nanoseconds = std.time.ns_per_ms / 2 }, .clock = .awake });
    both2.call_deadline = now_.subDuration(second);
    try testing.expectEqual(Reason.deadline, both2.requested());
    // Not passed yet; `wakeAt` is the earlier of the two.
    var later: Cancel = .init(io, now_, 60_000);
    try testing.expect(later.wakeAt().?.compare(.eq, later.deadline.?));
    later.call_deadline = now_.addDuration(second);
    try testing.expectEqual(Reason.none, later.requested());
    try testing.expect(later.wakeAt().?.compare(.eq, later.call_deadline.?));
    var none: Cancel = .{ .io = io };
    try testing.expect(none.wakeAt() == null);
}

test "milliseconds as SHOW shows them" {
    var buf: [32]u8 = undefined;
    const cases = [_]struct { u64, []const u8 }{
        .{ 0, "0" },           .{ 1, "1ms" },                   .{ 250, "250ms" },
        .{ 1500, "1500ms" },   .{ 30_000, "30s" },              .{ 90_000, "90s" },
        .{ 60_000, "1min" },   .{ 300_000, "5min" },            .{ 7_200_000, "2h" },
        .{ 86_400_000, "1d" }, .{ 2147483647, "2147483647ms" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], formatMillis(&buf, c[0]));
}
