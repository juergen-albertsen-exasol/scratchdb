//! Writes encoded on several threads (design D3 of parallel-writes): a
//! writer's rows are cut into blocks of `Block.block_rows` rows (a Parquet
//! row group, or a run of CSV or JSON lines); a full block is encoded by a
//! task of its own while the caller fills the next, and blocks are emitted
//! (appended to the file) in order on the caller's thread. So a file's
//! bytes do not depend on the number of threads, and a failure is the
//! earliest block's.
//!
//! `Ahead(Ctx, Block)` drives it. `Block` holds one block's encoder and
//! output and has `init(ctx, gpa)`, `deinit(gpa)`, `encode(ctx, columns,
//! from, n, d)` (append rows; on a task, so `ctx` is only read), `seal(ctx,
//! d)` (finish the block's encoding; on the task) and `emit(ctx, d)`
//! (write it out and start empty; on the caller's thread). With one
//! thread blocks are encoded in place, without copying rows.
//!
//! Memory: a block's copied rows live in its slot's arena, everything a
//! slot allocates goes through its `spill.Counter`, so the largest block
//! so far (`peak`) tells what one more costs. Under a memory limit a block
//! goes to a task only when one was encoded already and the limit leaves
//! `peak` for every block in flight and two more; otherwise the blocks in
//! flight are emitted and the block is encoded in place, without copies,
//! as with one thread. At most `threads` blocks are encoded at once.
const std = @import("std");
const types = @import("../types.zig");
const vector = @import("vector.zig");
const sort = @import("sort.zig");
const spill = @import("spill.zig");
const cancel = @import("cancel.zig");

const Diagnostic = types.Diagnostic;
const Vector = vector.Vector;
const SqlType = types.SqlType;

pub const Error = error{ Sql, OutOfMemory };

/// How a statement or checkpoint writes: its threads, and the memory
/// limit's gauge (null: no limit).
pub const Writing = struct {
    threads: u32 = 1,
    gauge: ?spill.Gauge = null,
};

/// Rows of the columns `columns`, `from .. from + n`.
const Part = struct { columns: []const Vector, from: u32, n: u32 };

pub fn Ahead(comptime Ctx: type, comptime Block: type) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            counter: spill.Counter,
            block: Block,
            /// Copies of rows, and the diagnostic's text.
            arena: std.heap.ArenaAllocator,
            d: Diagnostic,
            parts: std.ArrayList(Part) = .empty,
            rows: u32 = 0,
            future: ?std.Io.Future(Error!void) = null,
            /// The outcome of a block whose task could not be had.
            result: Error!void = {},
            /// Encoded in place on the caller's thread as rows arrive
            /// (one thread, or a limit that leaves little), into the
            /// caller's diagnostic; else rows are kept for a task.
            in_place: bool = true,

            /// Encodes the block's parts and seals it (on a task).
            /// The statement of the thread that started the task.
            token: ?*cancel.Cancel = null,

            fn run(s: *Slot, ctx: *const Ctx) Error!void {
                const prev = cancel.adopt(s.token);
                defer cancel.current = prev;
                for (s.parts.items) |p| try s.block.encode(ctx, p.columns, p.from, p.n, &s.d);
                try s.block.seal(ctx, &s.d);
            }
        };

        gpa: std.mem.Allocator,
        io: std.Io,
        ctx: *Ctx,
        writing: Writing,
        /// A ring: `count` blocks in flight from `head` on, then the one
        /// being filled (if `filling`). Grown up to `threads + 1` slots.
        slots: std.ArrayList(*Slot) = .empty,
        head: usize = 0,
        count: usize = 0,
        filling: bool = false,
        /// The most a slot held so far.
        peak: usize = 0,
        /// The most blocks in flight at once (tests).
        most: usize = 0,

        pub fn init(gpa: std.mem.Allocator, io: std.Io, ctx: *Ctx, writing: Writing) Self {
            return .{ .gpa = gpa, .io = io, .ctx = ctx, .writing = writing };
        }

        /// Waits for blocks in flight and frees everything; blocks not
        /// emitted are dropped.
        pub fn deinit(self: *Self) void {
            for (self.slots.items) |s| {
                if (s.future) |*f| f.await(self.io) catch {};
                s.block.deinit(s.counter.allocator());
                s.parts.deinit(self.gpa);
                s.arena.deinit();
                self.gpa.destroy(s);
            }
            self.slots.deinit(self.gpa);
        }

        fn parallel(self: *const Self) bool {
            return self.writing.threads > 1;
        }

        /// The slot `i` places after `head`, made when new.
        fn slotAt(self: *Self, i: usize) Error!*Slot {
            const n = self.slots.items.len;
            if (i < n) return self.slots.items[(self.head + i) % n];
            // A new slot goes after the ring's last one in order.
            std.debug.assert(i == n);
            const s = try self.gpa.create(Slot);
            errdefer self.gpa.destroy(s);
            s.* = .{ .counter = .{ .backing = self.gpa }, .block = undefined, .arena = undefined, .d = undefined };
            s.arena = .init(s.counter.allocator());
            s.d = .{ .arena = s.arena.allocator() };
            s.block = Block.init(self.ctx, s.counter.allocator()) catch |err| {
                s.arena.deinit();
                return err;
            };
            errdefer s.block.deinit(s.counter.allocator());
            // The ring is not wrapped while it grows: every slot is in
            // flight from `head` = 0 or it is the first.
            std.debug.assert(self.head == 0 or n == 0);
            try self.slots.append(self.gpa, s);
            return s;
        }

        /// The slot being filled, started when none is: encoded on a task
        /// when the limit leaves room for one more block, else in place
        /// after every block in flight was emitted, as one thread would.
        fn current(self: *Self, d: *Diagnostic) Error!*Slot {
            if (self.filling) return self.slotAt(self.count);
            while (self.count > 0 and self.count >= self.writing.threads) try self.emitOldest(d);
            const in_place = !self.parallel() or !self.roomForOne();
            if (in_place) while (self.count > 0) try self.emitOldest(d);
            // Slots are reused in ring order; growing needs `head` 0.
            if (self.count == self.slots.items.len and self.head != 0) try self.rotate();
            const s = try self.slotAt(self.count);
            _ = s.arena.reset(.retain_capacity);
            s.d = .{ .arena = s.arena.allocator() };
            s.parts.clearRetainingCapacity();
            s.rows = 0;
            s.result = {};
            s.in_place = in_place;
            self.filling = true;
            return s;
        }

        /// Puts the ring's slots in order from index 0.
        fn rotate(self: *Self) Error!void {
            std.mem.rotate(*Slot, self.slots.items, self.head);
            self.head = 0;
        }

        /// Whether the limit leaves room for one more block beside those
        /// in flight (its copied rows and encoder).
        fn roomForOne(self: *const Self) bool {
            const g = self.writing.gauge orelse return true;
            // Until a block has been encoded, its cost is unknown: the
            // first is encoded in place.
            if (self.peak == 0) return false;
            // Blocks in flight may each grow to the largest.
            return g.available(g.ctx) >= (self.count + 2) * self.peak;
        }

        /// Adds rows `from .. from + n` of `columns`. `stable`: the
        /// vectors stay unchanged until the writer is done (a table's held
        /// segments), so they are not copied.
        pub fn add(self: *Self, columns: []const Vector, from: u32, n: u32, stable: bool, d: *Diagnostic) Error!void {
            var at = from;
            const end = from + n;
            while (at < end) {
                const s = try self.current(d);
                const take = @min(end - at, Block.block_rows - s.rows);
                if (s.in_place) {
                    try s.block.encode(self.ctx, columns, at, take, d);
                } else if (stable) {
                    try s.parts.append(self.gpa, .{ .columns = columns, .from = at, .n = take });
                } else {
                    try s.parts.append(self.gpa, .{ .columns = try copy(s.arena.allocator(), columns, at, take), .from = 0, .n = take });
                }
                s.rows += take;
                at += take;
                if (s.rows == Block.block_rows) try self.submit(d);
            }
        }

        /// Ends the block being filled: sealed and emitted now when encoded
        /// in place (nothing is in flight then), else encoded on a task
        /// (in place when none can be had).
        fn submit(self: *Self, d: *Diagnostic) Error!void {
            const s = self.slots.items[(self.head + self.count) % self.slots.items.len];
            self.filling = false;
            self.count += 1;
            self.most = @max(self.most, self.count);
            if (s.in_place) {
                std.debug.assert(self.count == 1);
                try s.block.seal(self.ctx, d);
                self.peak = @max(self.peak, s.counter.bytes);
                return self.emitOldest(d);
            }
            s.token = cancel.current;
            s.future = self.io.concurrent(Slot.run, .{ s, self.ctx }) catch blk: {
                s.result = s.run(self.ctx);
                break :blk null;
            };
        }

        /// Waits for the oldest block in flight and emits it; its failure
        /// is copied into `d`.
        fn emitOldest(self: *Self, d: *Diagnostic) Error!void {
            const n = self.slots.items.len;
            const s = self.slots.items[self.head];
            self.head = (self.head + 1) % n;
            self.count -= 1;
            const result = if (s.future) |*f| f.await(self.io) else s.result;
            s.future = null;
            self.peak = @max(self.peak, s.counter.bytes);
            result catch |err| {
                if (err == error.Sql and !s.in_place) try copyFailure(d, &s.d);
                return err;
            };
            try s.block.emit(self.ctx, d);
            s.parts.clearRetainingCapacity();
        }

        /// Ends the input: the last block, then every block in order.
        pub fn finish(self: *Self, d: *Diagnostic) Error!void {
            if (self.filling) try self.submit(d);
            while (self.count > 0) try self.emitOldest(d);
        }
    };
}

/// Flat copies of rows `from .. from + n` of `columns` (at most a batch).
fn copy(a: std.mem.Allocator, columns: []const Vector, from: u32, n: u32) error{OutOfMemory}![]const Vector {
    std.debug.assert(n <= vector.batch_size);
    const column_types = try a.alloc(SqlType, columns.len);
    for (column_types, columns) |*t, col| t.* = col.type;
    const sel = try a.alloc(u16, n);
    for (sel, 0..) |*s, i| s.* = @intCast(from + i);
    return sort.copyRows(a, column_types, columns, n, sel);
}

/// Copies a failure from a block's diagnostic into `d`.
fn copyFailure(d: *Diagnostic, from: *const Diagnostic) error{OutOfMemory}!void {
    d.category = from.category;
    d.message = try d.arena.dupe(u8, from.message);
    d.hint = if (from.hint) |h| try d.arena.dupe(u8, h) else null;
}

// Tests

const testing = std.testing;

/// Sums the values of a `BIGINT` column per block and emits "<rows>:<sum>;".
const TestBlock = struct {
    pub const block_rows: u32 = 5;
    sum: i64 = 0,
    rows: u32 = 0,
    sealed: bool = false,
    /// So that a block has a cost.
    buffer: []u8 = &.{},

    fn init(_: *TestCtx, gpa: std.mem.Allocator) Error!TestBlock {
        return .{ .buffer = try gpa.alloc(u8, 64) };
    }
    fn deinit(b: *TestBlock, gpa: std.mem.Allocator) void {
        gpa.free(b.buffer);
    }
    fn encode(b: *TestBlock, ctx: *const TestCtx, columns: []const Vector, from: u32, n: u32, d: *Diagnostic) Error!void {
        for (from..from + n) |r| {
            const v = columns[0].get(@intCast(r)).int;
            if (v == ctx.fail_at) return d.fail(.execution, "value {d}", .{v});
            b.sum += v;
        }
        b.rows += n;
    }
    fn seal(b: *TestBlock, _: *const TestCtx, _: *Diagnostic) Error!void {
        b.sealed = true;
    }
    fn emit(b: *TestBlock, ctx: *TestCtx, d: *Diagnostic) Error!void {
        if (!b.sealed) return d.fail(.internal, "emitted before sealed", .{});
        try ctx.out.print(testing.allocator, "{d}:{d};", .{ b.rows, b.sum });
        b.* = .{ .buffer = b.buffer };
    }
};

const TestCtx = struct {
    out: std.ArrayList(u8) = .empty,
    fail_at: i64 = -1,
};

fn runTest(threads: u32, fail_at: i64, stable: bool) !struct { []u8, ?[]const u8 } {
    const out, const failed, _ = try runGauged(threads, fail_at, stable, null);
    return .{ out, failed };
}

fn runGauged(threads: u32, fail_at: i64, stable: bool, gauge: ?spill.Gauge) !struct { []u8, ?[]const u8, usize } {
    const io = testing.io;
    var ctx: TestCtx = .{ .fail_at = fail_at };
    errdefer ctx.out.deinit(testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    var ahead = Ahead(TestCtx, TestBlock).init(testing.allocator, io, &ctx, .{ .threads = threads, .gauge = gauge });
    defer ahead.deinit();
    var failed: ?[]const u8 = null;
    run: {
        var i: i64 = 0;
        // 23 rows in batches of 3: blocks of 5 cut across batches.
        while (i < 23) : (i += 3) {
            const n: u32 = @intCast(@min(3, 23 - i));
            var v = try Vector.init(a, .bigint, n);
            for (0..n) |k| try v.set(a, @intCast(k), .{ .int = i + @as(i64, @intCast(k)) });
            const cols = try a.dupe(Vector, &.{v});
            ahead.add(cols, 0, n, stable, &d) catch {
                failed = d.message;
                break :run;
            };
        }
        ahead.finish(&d) catch {
            failed = d.message;
        };
    }
    // The message lives in the arena freed on return.
    const owned_failed: ?[]const u8 = if (failed) |f| try testing.allocator.dupe(u8, f) else null;
    return .{ try ctx.out.toOwnedSlice(testing.allocator), owned_failed, ahead.most };
}

test "blocks are emitted in order at any number of threads" {
    const expected = "5:10;5:35;5:60;5:85;3:63;";
    for ([_]u32{ 1, 2, 4 }) |threads| for ([_]bool{ false, true }) |stable| {
        const out, const failed = try runTest(threads, -1, stable);
        defer testing.allocator.free(out);
        defer if (failed) |f| testing.allocator.free(f);
        try testing.expectEqualStrings(expected, out);
        try testing.expect(failed == null);
    };
}

test "the earliest failing block's failure is reported" {
    for ([_]u32{ 1, 3 }) |threads| {
        const out, const failed = try runTest(threads, 12, false);
        defer testing.allocator.free(out);
        defer if (failed) |f| testing.allocator.free(f);
        try testing.expectEqualStrings("value 12", failed.?);
        // Blocks before the failing one were emitted.
        try testing.expectEqualStrings("5:10;5:35;", out);
    }
}

test "under a memory limit that leaves little, one block at a time" {
    const Little = struct {
        var bytes: usize = 0;
        fn available(_: *anyopaque) usize {
            return bytes;
        }
        fn refused(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const gauge: spill.Gauge = .{ .ctx = &dummy, .available = Little.available, .refused = Little.refused };
    for ([_]usize{ 0, std.math.maxInt(usize) / 64 }, [_]usize{ 1, 4 }) |bytes, most| {
        Little.bytes = bytes;
        const out, const failed, const in_flight = try runGauged(4, -1, false, gauge);
        defer testing.allocator.free(out);
        defer if (failed) |f| testing.allocator.free(f);
        try testing.expectEqualStrings("5:10;5:35;5:60;5:85;3:63;", out);
        try testing.expect(failed == null);
        try testing.expectEqual(most, in_flight);
    }
    // Without a gauge, `threads` blocks.
    _, _, const in_flight = blk: {
        const r = try runGauged(3, -1, true, null);
        testing.allocator.free(r[0]);
        break :blk r;
    };
    try testing.expectEqual(@as(usize, 3), in_flight);
}
