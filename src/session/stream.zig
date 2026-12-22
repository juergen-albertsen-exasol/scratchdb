//! The buffer between a streamed query and its consumer (flight-sql spec,
//! "Streamed results"; design D3, D4 of streamed-results). The query's
//! pipeline (the producer, on a task of its own) puts each batch, copied
//! into a `Chunk` with an arena of its own, and waits while `limit` bytes
//! or more are queued; the consumer takes chunks in order and then the
//! end or the failure. While a checkpoint waits for running queries
//! (`draining` above 0), the producer does not wait for room, so its query
//! ends whatever its consumer does.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const exec = @import("../exec.zig");
const Failure = @import("session.zig").Failure;

const Batch = exec.vector.Batch;

/// About one maximal `FlightData` message.
pub const default_limit: usize = 4 << 20;

/// One batch of a query's rows, with the memory it lives in.
pub const Chunk = struct {
    arena: std.heap.ArenaAllocator,
    batch: Batch = .{ .len = 0, .columns = &.{} },

    pub fn create(gpa: Allocator) Allocator.Error!*Chunk {
        const c = try gpa.create(Chunk);
        c.* = .{ .arena = .init(gpa) };
        return c;
    }

    pub fn destroy(c: *Chunk, gpa: Allocator) void {
        c.arena.deinit();
        gpa.destroy(c);
    }

    fn bytes(c: *const Chunk) usize {
        return c.arena.queryCapacity();
    }
};

/// What the consumer gets next.
pub const Next = union(enum) {
    /// Owned by the caller: `destroy` it.
    chunk: *Chunk,
    /// Every row was taken.
    end,
    /// The query failed after the chunks before; owned by the caller.
    failure: Failure,
};

/// A function a test runs at a point of a stream.
pub const Hook = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,
};

pub const Buffer = struct {
    gpa: Allocator,
    io: Io,
    /// Above 0 while a checkpoint waits for running queries.
    draining: *const std.atomic.Value(u32),
    limit: usize = default_limit,
    /// Runs once, when the producer first waits for room (tests).
    full_hook: ?Hook = null,
    /// The query's cancellation token: the producer stops waiting for
    /// room when it says so, at the deadline at the latest (design D5 of
    /// statement-cancellation).
    token: ?*exec.cancel.Cancel = null,

    mutex: Io.Mutex = .init,
    /// Broadcast when a chunk is put or taken, at the end, at
    /// cancellation, and when draining starts.
    cond: Io.Condition = .init,
    chunks: std.ArrayList(*Chunk) = .empty,
    /// The first chunk not yet taken.
    head: usize = 0,
    /// Bytes of the chunks not yet taken.
    queued: usize = 0,
    ended: bool = false,
    failure: ?Failure = null,
    cancelled: bool = false,
    waited: bool = false,
    /// Set while the producer waits for room: `information_schema.queries`
    /// shows `waiting for client` (design D3 of sessions-and-kill).
    waiting: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: Allocator, io: Io, draining: *const std.atomic.Value(u32)) Buffer {
        return .{ .gpa = gpa, .io = io, .draining = draining };
    }

    /// Frees what was not taken. No producer may run any more.
    pub fn deinit(b: *Buffer) void {
        b.dropChunks();
        b.chunks.deinit(b.gpa);
        if (b.failure) |*f| f.deinit();
        b.* = undefined;
    }

    fn dropChunks(b: *Buffer) void {
        for (b.chunks.items[b.head..]) |c| c.destroy(b.gpa);
        b.chunks.clearRetainingCapacity();
        b.head = 0;
        b.queued = 0;
    }

    /// Producer: queues `chunk` (taking it over), then waits while the
    /// buffer is full, unless draining. False when the consumer cancelled
    /// or the token says to stop: the producer should stop.
    pub fn put(b: *Buffer, chunk: *Chunk) Allocator.Error!bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        if (b.cancelled) {
            chunk.destroy(b.gpa);
            return false;
        }
        b.chunks.append(b.gpa, chunk) catch |err| {
            chunk.destroy(b.gpa);
            return err;
        };
        b.queued += chunk.bytes();
        b.cond.broadcast(b.io);
        while (!b.cancelled and !b.stopRequested() and b.queued >= b.limit and b.head < b.chunks.items.len and b.draining.load(.acquire) == 0) {
            if (!b.waited) {
                b.waited = true;
                if (b.full_hook) |h| h.run(h.ctx);
            }
            const deadline = if (b.token) |t| t.deadline else null;
            b.waiting.store(true, .monotonic);
            defer b.waiting.store(false, .monotonic);
            if (deadline) |dl| {
                // A timeout or a wake-up: the loop looks again.
                b.cond.waitTimeout(b.io, &b.mutex, .{ .deadline = dl }) catch {};
            } else b.cond.waitUncancelable(b.io, &b.mutex);
        }
        return !b.cancelled and !b.stopRequested();
    }

    fn stopRequested(b: *Buffer) bool {
        const t = b.token orelse return false;
        return t.requested() != .none;
    }

    /// Whether the consumer cancelled (the producer may stop early).
    pub fn isCancelled(b: *Buffer) bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        return b.cancelled;
    }

    /// Producer: the query ended, with `failure` (taken over) or without.
    pub fn finish(b: *Buffer, failure: ?Failure) void {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.ended = true;
        if (b.cancelled) {
            if (failure) |f| {
                var owned = f;
                owned.deinit();
            }
        } else b.failure = failure;
        b.cond.broadcast(b.io);
    }

    /// Consumer: the next chunk, else the end or the failure once every
    /// chunk is taken. Waits for the producer.
    pub fn next(b: *Buffer) Next {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        while (b.head == b.chunks.items.len and !b.ended) b.cond.waitUncancelable(b.io, &b.mutex);
        if (b.head < b.chunks.items.len) {
            const c = b.chunks.items[b.head];
            b.head += 1;
            b.queued -= c.bytes();
            // The consumer holds it from now on, and frees it on a thread
            // that does not count for the query (design D2 of
            // sessions-and-kill).
            if (b.token) |t| _ = t.memory.fetchSub(@intCast(c.bytes()), .monotonic);
            if (b.head == b.chunks.items.len) {
                b.chunks.clearRetainingCapacity();
                b.head = 0;
            }
            b.cond.broadcast(b.io);
            return .{ .chunk = c };
        }
        if (b.failure) |f| {
            b.failure = null;
            return .{ .failure = f };
        }
        return .end;
    }

    /// Consumer: gives the rest up; the producer stops at its next put.
    pub fn cancel(b: *Buffer) void {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.cancelled = true;
        b.dropChunks();
        b.cond.broadcast(b.io);
    }

    /// Wakes a producer waiting for room (draining has started, or `KILL`
    /// requested its stop).
    pub fn wake(b: *Buffer) void {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.cond.broadcast(b.io);
    }
};

const testing = std.testing;

fn testChunk(len: u32, bytes: usize) !*Chunk {
    const c = try Chunk.create(testing.allocator);
    _ = try c.arena.allocator().alloc(u8, bytes);
    c.batch.len = len;
    return c;
}

const Producer = struct {
    b: *Buffer,
    count: u32,
    bytes: usize,
    put: std.atomic.Value(u32) = .init(0),
    stopped: bool = false,
    fail: bool = false,

    fn run(p: *Producer) void {
        for (0..p.count) |i| {
            const c = testChunk(@intCast(i + 1), p.bytes) catch return;
            const go_on = p.b.put(c) catch false;
            _ = p.put.fetchAdd(1, .release);
            if (!go_on) {
                p.stopped = true;
                p.b.finish(null);
                return;
            }
        }
        if (p.fail) {
            var f: Failure = .{ .arena = .init(testing.allocator), .category = .execution, .message = "boom", .hint = null };
            _ = &f;
            p.b.finish(f);
        } else p.b.finish(null);
    }
};

const Full = struct {
    hit: std.atomic.Value(bool) = .init(false),
    fn run(ctx: *anyopaque) void {
        const f: *Full = @ptrCast(@alignCast(ctx));
        f.hit.store(true, .release);
    }
    fn await(f: *Full) !void {
        var n: usize = 0;
        while (!f.hit.load(.acquire)) : (n += 1) {
            if (n > 10_000) return error.TestTimedOut;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
};

test "chunks, then the failure, in order" {
    var draining: std.atomic.Value(u32) = .init(0);
    var b: Buffer = .init(testing.allocator, testing.io, &draining);
    defer b.deinit();
    var p: Producer = .{ .b = &b, .count = 3, .bytes = 16, .fail = true };
    p.run();
    for (1..4) |i| {
        const c = b.next().chunk;
        try testing.expectEqual(@as(u32, @intCast(i)), c.batch.len);
        c.destroy(testing.allocator);
    }
    var f = b.next().failure;
    defer f.deinit();
    try testing.expectEqualStrings("boom", f.message);
    try testing.expect(b.next() == .end);
}

test "the producer waits for room, and goes on when a chunk is taken" {
    var draining: std.atomic.Value(u32) = .init(0);
    var b: Buffer = .init(testing.allocator, testing.io, &draining);
    defer b.deinit();
    b.limit = 1000;
    var full: Full = .{};
    b.full_hook = .{ .ctx = &full, .run = Full.run };
    // Each chunk alone fills the buffer: the producer waits after each.
    var p: Producer = .{ .b = &b, .count = 4, .bytes = 2000 };
    var f = try testing.io.concurrent(Producer.run, .{&p});
    try full.await();
    try testing.expectEqual(@as(u32, 0), p.put.load(.acquire));
    var taken: u32 = 0;
    while (true) switch (b.next()) {
        .chunk => |c| {
            taken += 1;
            c.destroy(testing.allocator);
        },
        .end => break,
        .failure => |x| {
            var failed = x;
            failed.deinit();
            return error.TestUnexpectedResult;
        },
    };
    f.await(testing.io);
    try testing.expectEqual(@as(u32, 4), taken);
}

test "draining: the producer does not wait for room" {
    var draining: std.atomic.Value(u32) = .init(0);
    var b: Buffer = .init(testing.allocator, testing.io, &draining);
    defer b.deinit();
    b.limit = 1000;
    var full: Full = .{};
    b.full_hook = .{ .ctx = &full, .run = Full.run };
    var p: Producer = .{ .b = &b, .count = 5, .bytes = 2000 };
    var f = try testing.io.concurrent(Producer.run, .{&p});
    try full.await();
    _ = draining.fetchAdd(1, .release);
    b.wake();
    f.await(testing.io);
    try testing.expectEqual(@as(u32, 5), p.put.load(.acquire));
    var taken: u32 = 0;
    while (true) switch (b.next()) {
        .chunk => |c| {
            taken += 1;
            c.destroy(testing.allocator);
        },
        .end => break,
        .failure => |x| {
            var failed = x;
            failed.deinit();
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqual(@as(u32, 5), taken);
}

test "cancellation wakes the producer and stops it" {
    var draining: std.atomic.Value(u32) = .init(0);
    var b: Buffer = .init(testing.allocator, testing.io, &draining);
    defer b.deinit();
    b.limit = 1000;
    var full: Full = .{};
    b.full_hook = .{ .ctx = &full, .run = Full.run };
    var p: Producer = .{ .b = &b, .count = 100, .bytes = 2000 };
    var f = try testing.io.concurrent(Producer.run, .{&p});
    try full.await();
    b.cancel();
    f.await(testing.io);
    try testing.expect(p.stopped);
    try testing.expect(p.put.load(.acquire) < 100);
    try testing.expect(b.next() == .end);
}
