//! Work spread over the threads of a statement (design D2 of
//! parallel-sort-and-window): `forEach` runs numbered tasks on up to
//! `threads` threads, and `sort` sorts a slice on several threads.
//!
//! The parallel sort cuts the slice into one piece per thread, sorts the
//! pieces with `std.sort.pdq` on as many threads, then merges neighbouring
//! sorted runs pairwise, round after round, into a buffer of the slice's
//! size and back. Each round splits its merges into pieces of about equal
//! output by a binary search on the merge path, so even the last round,
//! one merge of two halves, keeps every thread busy. Merges take the left
//! run's item first when two are equal, but the result equals `pdq`'s only
//! when the order is total: callers break ties themselves (design D1).
//!
//! Memory: the buffer comes from the allocator given to `sort`; when it
//! cannot be had, the slice is sorted on the calling thread instead.
const std = @import("std");
const cancel = @import("cancel.zig");

/// Below this many items a sort runs on one thread.
pub const min_parallel: usize = 16_384;

pub const Workers = struct {
    io: std.Io,
    threads: u32,

    /// Runs `func(ctx, i)` for `i` in `0..n` on up to `threads` threads
    /// (the calling one among them). After a failure no new task starts.
    pub fn forEach(wk: Workers, n: usize, ctx: anytype, comptime func: fn (@TypeOf(ctx), usize) error{OutOfMemory}!void) error{OutOfMemory}!void {
        const Ctx = @TypeOf(ctx);
        const State = struct {
            ctx: Ctx,
            n: usize,
            next: std.atomic.Value(usize) = .init(0),
            failed: std.atomic.Value(bool) = .init(false),
            /// The statement of the thread that started the tasks.
            token: ?*cancel.Cancel,

            fn loop(s: *@This()) void {
                const prev = cancel.adopt(s.token);
                defer cancel.current = prev;
                while (!s.failed.load(.monotonic)) {
                    const i = s.next.fetchAdd(1, .monotonic);
                    if (i >= s.n) return;
                    func(s.ctx, i) catch {
                        s.failed.store(true, .monotonic);
                        return;
                    };
                }
            }
        };
        var state: State = .{ .ctx = ctx, .n = n, .token = cancel.current };
        var group: std.Io.Group = .init;
        const threads = @min(wk.threads, n);
        for (1..threads) |_| {
            group.concurrent(wk.io, State.loop, .{&state}) catch break;
        }
        State.loop(&state);
        group.await(wk.io) catch {};
        if (state.failed.load(.monotonic)) return error.OutOfMemory;
    }

    /// Sorts `items` by `lessThan` (see the file's comment). Returns true
    /// when the buffer was refused and the sort ran on this thread.
    pub fn sort(wk: Workers, gpa: std.mem.Allocator, comptime T: type, items: []T, ctx: anytype, comptime lessThan: fn (@TypeOf(ctx), T, T) bool) bool {
        const n = items.len;
        if (wk.threads <= 1 or n < min_parallel) {
            std.sort.pdq(T, items, ctx, lessThan);
            return false;
        }
        const buffer = gpa.alloc(T, n) catch {
            std.sort.pdq(T, items, ctx, lessThan);
            return true;
        };
        defer gpa.free(buffer);
        const Ctx = @TypeOf(ctx);
        const Sorter = struct {
            ctx: Ctx,
            /// Run starts, then `n`.
            bounds: []usize,
            src: []T,
            dst: []T,
            /// The merges of the current round, each cut into `pieces`.
            pieces: usize = 1,

            fn sortRun(s: *@This(), i: usize) error{OutOfMemory}!void {
                std.sort.pdq(T, s.src[s.bounds[i]..s.bounds[i + 1]], s.ctx, lessThan);
            }

            /// Piece `p` of merge `m` (runs `2m` and `2m + 1`); an odd last
            /// run is copied.
            fn mergePiece(s: *@This(), task: usize) error{OutOfMemory}!void {
                const m = task / s.pieces;
                const p = task % s.pieces;
                const lo = s.bounds[2 * m];
                const mid = s.bounds[@min(2 * m + 1, s.bounds.len - 1)];
                const hi = s.bounds[@min(2 * m + 2, s.bounds.len - 1)];
                const a = s.src[lo..mid];
                const b = s.src[mid..hi];
                const out = s.dst[lo..hi];
                const k0 = out.len * p / s.pieces;
                const k1 = out.len * (p + 1) / s.pieces;
                if (k0 == k1) return;
                var i = coRank(s.ctx, a, b, k0);
                var j = k0 - i;
                const i_end = coRank(s.ctx, a, b, k1);
                const j_end = k1 - i_end;
                var k = k0;
                while (i < i_end and j < j_end) : (k += 1) {
                    if (lessThan(s.ctx, b[j], a[i])) {
                        out[k] = b[j];
                        j += 1;
                    } else {
                        out[k] = a[i];
                        i += 1;
                    }
                }
                while (i < i_end) : (i += 1) {
                    out[k] = a[i];
                    k += 1;
                }
                while (j < j_end) : (j += 1) {
                    out[k] = b[j];
                    k += 1;
                }
            }

            /// How many of the first `k` items of the merge of `a` and `b`
            /// (left first on ties) come from `a`: the smallest `i` at
            /// which `b[k - i - 1]` precedes `a[i]`.
            fn coRank(c: Ctx, a: []const T, b: []const T, k: usize) usize {
                var lo = k -| b.len;
                var hi = @min(k, a.len);
                while (lo < hi) {
                    const i = lo + (hi - lo) / 2;
                    const j = k - i;
                    if (j > 0 and !lessThan(c, b[j - 1], a[i])) lo = i + 1 else hi = i;
                }
                return lo;
            }
        };
        const runs: usize = @min(wk.threads, n / (min_parallel / 4));
        var bounds_buf: [1025]usize = undefined;
        const r = @min(@max(runs, 2), bounds_buf.len - 1);
        for (0..r + 1) |i| bounds_buf[i] = n * i / r;
        var s: Sorter = .{ .ctx = ctx, .bounds = bounds_buf[0 .. r + 1], .src = items, .dst = buffer };
        // The tasks never fail.
        wk.forEach(r, &s, Sorter.sortRun) catch {};
        while (s.bounds.len > 2) {
            const run_count = s.bounds.len - 1;
            const merges = (run_count + 1) / 2;
            s.pieces = @max(1, (wk.threads + merges - 1) / merges);
            wk.forEach(merges * s.pieces, &s, Sorter.mergePiece) catch {};
            // The merged runs' bounds: every second one.
            var len: usize = 0;
            var i: usize = 0;
            while (i < s.bounds.len) : (i += 2) {
                s.bounds[len] = s.bounds[i];
                len += 1;
            }
            if (s.bounds[len - 1] != n) {
                s.bounds[len] = n;
                len += 1;
            }
            s.bounds = s.bounds[0..len];
            std.mem.swap([]T, &s.src, &s.dst);
        }
        if (s.src.ptr != items.ptr) @memcpy(items, s.src);
        return false;
    }
};

// Tests

const testing = std.testing;

/// A key and its original index: ties broken by index, a total order.
const Item = struct { key: u32, index: u32 };

fn itemLess(_: void, x: Item, y: Item) bool {
    if (x.key != y.key) return x.key < y.key;
    return x.index < y.index;
}

/// Sorts `keys` at several thread counts and compares with `pdq`.
fn expectSorted(keys: []const u32) !void {
    const expected = try testing.allocator.alloc(Item, keys.len);
    defer testing.allocator.free(expected);
    for (expected, keys, 0..) |*e, k, i| e.* = .{ .key = k, .index = @intCast(i) };
    std.sort.pdq(Item, expected, {}, itemLess);
    for ([_]u32{ 1, 2, 3, 4, 7, 12 }) |threads| {
        const items = try testing.allocator.alloc(Item, keys.len);
        defer testing.allocator.free(items);
        for (items, keys, 0..) |*e, k, i| e.* = .{ .key = k, .index = @intCast(i) };
        const wk: Workers = .{ .io = testing.io, .threads = threads };
        try testing.expect(!wk.sort(testing.allocator, Item, items, {}, itemLess));
        try testing.expectEqualSlices(Item, expected, items);
    }
}

test "the parallel sort equals pdq under a total order" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    for ([_]usize{ 0, 1, 100, min_parallel - 1, min_parallel, min_parallel + 1, 50_000, 131_071 }) |n| {
        const keys = try testing.allocator.alloc(u32, n);
        defer testing.allocator.free(keys);
        // Random keys with many ties.
        for (keys) |*k| k.* = r.uintLessThan(u32, 100);
        try expectSorted(keys);
        // All equal.
        @memset(keys, 7);
        try expectSorted(keys);
        // Sorted and reversed.
        for (keys, 0..) |*k, i| k.* = @intCast(i);
        try expectSorted(keys);
        for (keys, 0..) |*k, i| k.* = @intCast(n - i);
        try expectSorted(keys);
    }
}

test "without a buffer the sort runs on one thread" {
    var keys: [min_parallel + 5]Item = undefined;
    for (&keys, 0..) |*k, i| k.* = .{ .key = @intCast((i * 7919) % 1000), .index = @intCast(i) };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const wk: Workers = .{ .io = testing.io, .threads = 4 };
    try testing.expect(wk.sort(failing.allocator(), Item, &keys, {}, itemLess));
    for (keys[0 .. keys.len - 1], keys[1..]) |x, y| try testing.expect(itemLess({}, x, y));
}

test "forEach runs every task once" {
    var counts: [1000]std.atomic.Value(u32) = undefined;
    for (&counts) |*c| c.* = .init(0);
    const Ctx = struct {
        counts: *[1000]std.atomic.Value(u32),
        fn task(c: @This(), i: usize) error{OutOfMemory}!void {
            _ = c.counts[i].fetchAdd(1, .monotonic);
        }
    };
    const wk: Workers = .{ .io = testing.io, .threads = 8 };
    try wk.forEach(counts.len, Ctx{ .counts = &counts }, Ctx.task);
    for (&counts) |*c| try testing.expectEqual(@as(u32, 1), c.load(.monotonic));
}
