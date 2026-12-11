//! The table byte cache (change table-byte-cache): column chunks that
//! queries read from tables' data files, kept as the bytes stored in the
//! file and reused by later reads. Its entries count against
//! `memory_limit` through the allocator it is given, and it has no size of
//! its own: the database's accounting allocator asks it to free memory
//! (`reclaim`) before refusing an allocation (design D1).
//!
//! Eviction is segmented LRU (design D2): a new entry enters the
//! probationary segment, a hit there moves it to the protected segment,
//! which holds at most 80% of what the cache could hold; eviction takes
//! the probationary segment's least recently used entries first. Entries
//! a scan reads are pinned and never evicted (design D4).
const std = @import("std");

/// One column chunk: a data file (`stored.File.id`), a row group of it
/// and a column of the file.
pub const Key = struct { file: u64, group: u32, column: u32 };

pub const Segment = enum { probationary, protected };

pub const Entry = struct {
    key: Key,
    bytes: []u8,
    /// The data file's path, for listings; points into the file's
    /// description, which outlives the entry (design D4).
    path: []const u8,
    hits: u64 = 0,
    pins: u32 = 1,
    segment: Segment = .probationary,
    /// Out of the map and lists; freed at its last unpin.
    dropped: bool = false,
    prev: ?*Entry = null,
    next: ?*Entry = null,
};

/// The memory the limit leaves, beside the cache's own (design D2:
/// the protected segment's share is of what the cache could hold).
pub const Room = struct {
    ctx: *anyopaque,
    available: *const fn (ctx: *anyopaque) usize,
};

pub const Stats = struct { entries: u64 = 0, bytes: u64 = 0, hits: u64 = 0, misses: u64 = 0, evictions: u64 = 0 };

/// An entry as `list` returns it.
pub const Listed = struct { key: Key, path: []const u8, bytes: u64, hits: u64, segment: Segment };

/// Most recently used first.
const List = struct {
    head: ?*Entry = null,
    tail: ?*Entry = null,
    bytes: usize = 0,

    fn pushFront(l: *List, e: *Entry) void {
        e.prev = null;
        e.next = l.head;
        if (l.head) |h| h.prev = e else l.tail = e;
        l.head = e;
        l.bytes += e.bytes.len;
    }

    fn remove(l: *List, e: *Entry) void {
        if (e.prev) |p| p.next = e.next else l.head = e.next;
        if (e.next) |n| n.prev = e.prev else l.tail = e.prev;
        e.prev = null;
        e.next = null;
        l.bytes -= e.bytes.len;
    }
};

/// Of what the cache could hold, the protected segment's most (design D2).
pub const protected_percent = 80;

pub const Cache = struct {
    /// Entries and their bytes; null until `install`, and then nothing
    /// is cached.
    gpa: ?std.mem.Allocator = null,
    io: ?std.Io = null,
    room: ?Room = null,
    mutex: std.Io.Mutex = .init,
    /// The thread holding `mutex` (its id + 1), 0 for none: `reclaim`
    /// called from inside an allocation of that thread frees nothing.
    owner: std.atomic.Value(u64) = .init(0),
    map: std.AutoHashMapUnmanaged(Key, *Entry) = .empty,
    lists: [2]List = .{ .{}, .{} },
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,

    /// Makes the cache usable; call it at the cache's final address.
    /// `gpa` counts against the limit and must be thread-safe like the
    /// database's.
    pub fn install(c: *Cache, gpa: std.mem.Allocator, io: std.Io, room: Room) void {
        c.gpa = gpa;
        c.io = io;
        c.room = room;
    }

    /// Frees every entry; pinned ones too (nothing may read them now).
    pub fn deinit(c: *Cache) void {
        const gpa = c.gpa orelse return;
        var it = c.map.valueIterator();
        while (it.next()) |e| free(gpa, e.*);
        c.map.deinit(gpa);
        c.* = .{};
    }

    fn lock(c: *Cache) void {
        c.mutex.lockUncancelable(c.io.?);
        c.owner.store(currentThread(), .monotonic);
    }

    fn unlock(c: *Cache) void {
        c.owner.store(0, .monotonic);
        c.mutex.unlock(c.io.?);
    }

    fn currentThread() u64 {
        return @as(u64, std.Thread.getCurrentId()) +% 1;
    }

    fn list(c: *Cache, s: Segment) *List {
        return &c.lists[@backingInt(s)];
    }

    /// The entry of `key`, pinned, or null (a miss, counted).
    pub fn get(c: *Cache, key: Key) ?*Entry {
        if (c.gpa == null) return null;
        c.lock();
        defer c.unlock();
        const e = c.map.get(key) orelse {
            c.misses += 1;
            return null;
        };
        c.hits += 1;
        e.hits += 1;
        e.pins += 1;
        c.list(e.segment).remove(e);
        e.segment = .protected;
        c.list(.protected).pushFront(e);
        c.demote(e);
        return e;
    }

    /// Takes over `bytes` (allocated with the cache's allocator) as the
    /// pinned entry of `key`; null if it cannot, and `bytes` stay the
    /// caller's.
    pub fn put(c: *Cache, key: Key, bytes: []u8, path: []const u8) ?*Entry {
        const gpa = c.gpa orelse return null;
        c.lock();
        defer c.unlock();
        if (c.map.contains(key)) return null;
        const e = gpa.create(Entry) catch return null;
        c.map.put(gpa, key, e) catch {
            gpa.destroy(e);
            return null;
        };
        e.* = .{ .key = key, .bytes = bytes, .path = path };
        c.list(.probationary).pushFront(e);
        return e;
    }

    /// Ends a read of `e`'s bytes.
    pub fn unpin(c: *Cache, e: *Entry) void {
        c.lock();
        defer c.unlock();
        e.pins -= 1;
        if (e.pins == 0 and e.dropped) free(c.gpa.?, e);
    }

    /// Moves the protected segment's least recently used entries, but
    /// not `keep`, back while it holds more than its share.
    fn demote(c: *Cache, keep: *Entry) void {
        const cached = c.lists[0].bytes + c.lists[1].bytes;
        const room = if (c.room) |r| r.available(r.ctx) else 0;
        const could = cached +| room;
        const most = could / 100 * protected_percent + could % 100 * protected_percent / 100;
        const p = c.list(.protected);
        while (p.bytes > most) {
            const t = p.tail orelse break;
            if (t == keep) break;
            p.remove(t);
            t.segment = .probationary;
            c.list(.probationary).pushFront(t);
        }
    }

    /// Frees unpinned entries, probationary ones first, least recently
    /// used first, until at least `need` bytes are free; returns what it
    /// freed. Called from inside allocations: frees nothing when the
    /// calling thread holds the cache's lock (design D7 of
    /// table-byte-cache), and waits for it when another thread holds it,
    /// which never allocates through a lock of its own while holding it.
    pub fn reclaim(c: *Cache, need: usize) usize {
        const gpa = c.gpa orelse return 0;
        if (c.owner.load(.monotonic) == currentThread()) return 0;
        c.lock();
        defer c.unlock();
        var freed: usize = 0;
        for ([_]Segment{ .probationary, .protected }) |s| {
            const l = c.list(s);
            var at = l.tail;
            while (at) |e| {
                if (freed >= need) return freed;
                at = e.prev;
                if (e.pins > 0) continue;
                l.remove(e);
                _ = c.map.remove(e.key);
                freed += e.bytes.len + @sizeOf(Entry);
                c.evictions += 1;
                free(gpa, e);
            }
        }
        return freed;
    }

    /// Drops the entries of data file `file`, which is being freed;
    /// pinned ones are freed at their last unpin.
    pub fn dropFile(c: *Cache, file: u64) void {
        const gpa = c.gpa orelse return;
        c.lock();
        defer c.unlock();
        // Removal leaves a tombstone, so the iteration may go on.
        var it = c.map.iterator();
        while (it.next()) |kv| {
            if (kv.key_ptr.file != file) continue;
            const e = kv.value_ptr.*;
            c.list(e.segment).remove(e);
            c.map.removeByPtr(kv.key_ptr);
            if (e.pins > 0) e.dropped = true else free(gpa, e);
        }
    }

    /// The bytes of cached chunks no read pins: what `reclaim` could free.
    pub fn evictable(c: *Cache) usize {
        if (c.gpa == null) return 0;
        c.lock();
        defer c.unlock();
        var n: usize = 0;
        for (&c.lists) |*l| {
            var at = l.head;
            while (at) |e| : (at = e.next) {
                if (e.pins == 0) n += e.bytes.len + @sizeOf(Entry);
            }
        }
        return n;
    }

    pub fn stats(c: *Cache) Stats {
        if (c.gpa == null) return .{};
        c.lock();
        defer c.unlock();
        return .{
            .entries = c.map.count(),
            .bytes = c.lists[0].bytes + c.lists[1].bytes,
            .hits = c.hits,
            .misses = c.misses,
            .evictions = c.evictions,
        };
    }

    /// Every entry, paths copied into `a`, ordered by file, row group and
    /// column.
    pub fn listing(c: *Cache, a: std.mem.Allocator) error{OutOfMemory}![]Listed {
        if (c.gpa == null) return &.{};
        c.lock();
        var out: []Listed = undefined;
        {
            defer c.unlock();
            out = try a.alloc(Listed, c.map.count());
            var it = c.map.valueIterator();
            var i: usize = 0;
            while (it.next()) |p| : (i += 1) {
                const e = p.*;
                out[i] = .{ .key = e.key, .path = try a.dupe(u8, e.path), .bytes = e.bytes.len, .hits = e.hits, .segment = e.segment };
            }
        }
        std.sort.pdq(Listed, out, {}, struct {
            fn lt(_: void, x: Listed, y: Listed) bool {
                if (!std.mem.eql(u8, x.path, y.path)) return std.mem.lessThan(u8, x.path, y.path);
                if (x.key.group != y.key.group) return x.key.group < y.key.group;
                return x.key.column < y.key.column;
            }
        }.lt);
        return out;
    }
};

fn free(gpa: std.mem.Allocator, e: *Entry) void {
    gpa.free(e.bytes);
    gpa.destroy(e);
}

// Tests

const testing = std.testing;

const Fixed = struct {
    n: usize,
    fn available(ctx: *anyopaque) usize {
        const f: *Fixed = @ptrCast(@alignCast(ctx));
        return f.n;
    }
};

fn putBytes(c: *Cache, k: Key, n: usize) !*Entry {
    const bytes = try c.gpa.?.alloc(u8, n);
    @memset(bytes, 0xab);
    return c.put(k, bytes, "f.parquet") orelse {
        c.gpa.?.free(bytes);
        return error.NotCached;
    };
}

fn keyOf(file: u64, group: u32) Key {
    return .{ .file = file, .group = group, .column = 0 };
}

test "hits, misses and promotion" {
    var room: Fixed = .{ .n = 1 << 20 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    try testing.expectEqual(null, c.get(keyOf(1, 0)));
    const e = try putBytes(&c, keyOf(1, 0), 100);
    try testing.expectEqual(Segment.probationary, e.segment);
    // A second put of the same key is refused.
    const other = try testing.allocator.alloc(u8, 10);
    defer testing.allocator.free(other);
    try testing.expectEqual(null, c.put(keyOf(1, 0), other, "f.parquet"));
    c.unpin(e);
    const again = c.get(keyOf(1, 0)).?;
    try testing.expectEqual(e, again);
    try testing.expectEqual(Segment.protected, e.segment);
    try testing.expectEqual(1, e.hits);
    c.unpin(e);
    const s = c.stats();
    try testing.expectEqual(Stats{ .entries = 1, .bytes = 100, .hits = 1, .misses = 1, .evictions = 0 }, s);
}

test "probationary entries are evicted first, least recently used first" {
    var room: Fixed = .{ .n = 1 << 20 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    // A hot entry, read twice, then a scan of four.
    c.unpin(try putBytes(&c, keyOf(1, 0), 100));
    c.unpin(c.get(keyOf(1, 0)).?);
    for (0..4) |g| c.unpin(try putBytes(&c, keyOf(2, @intCast(g)), 100));
    // Freeing more than one entry's bytes takes the two oldest scan entries.
    try testing.expect(c.reclaim(150 + @sizeOf(Entry)) >= 150 + @sizeOf(Entry));
    try testing.expectEqual(null, c.map.get(keyOf(2, 0)));
    try testing.expectEqual(null, c.map.get(keyOf(2, 1)));
    try testing.expect(c.map.get(keyOf(2, 2)) != null);
    try testing.expect(c.map.get(keyOf(1, 0)) != null);
    try testing.expectEqual(2, c.stats().evictions);
    // Freeing everything takes the protected entry last.
    _ = c.reclaim(std.math.maxInt(usize));
    try testing.expectEqual(0, c.stats().entries);
    try testing.expectEqual(0, c.stats().bytes);
}

test "pinned entries stay" {
    var room: Fixed = .{ .n = 1 << 20 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    const pinned = try putBytes(&c, keyOf(1, 0), 100);
    c.unpin(try putBytes(&c, keyOf(1, 1), 100));
    try testing.expectEqual(100, c.evictable() - @sizeOf(Entry));
    _ = c.reclaim(std.math.maxInt(usize));
    try testing.expectEqual(1, c.stats().entries);
    try testing.expectEqual(pinned, c.map.get(keyOf(1, 0)).?);
    c.unpin(pinned);
}

test "the protected segment keeps its share" {
    // Room for 300 bytes beside the cache's own.
    var room: Fixed = .{ .n = 0 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    for (0..5) |g| c.unpin(try putBytes(&c, keyOf(1, @intCast(g)), 100));
    // Five entries of 100 bytes: the protected segment holds at most 400.
    for (0..5) |g| c.unpin(c.get(keyOf(1, @intCast(g))).?);
    try testing.expectEqual(400, c.lists[@backingInt(Segment.protected)].bytes);
    // The first one promoted went back.
    try testing.expectEqual(Segment.probationary, c.map.get(keyOf(1, 0)).?.segment);
    try testing.expectEqual(Segment.protected, c.map.get(keyOf(1, 4)).?.segment);
    // A single entry promoted stays even beyond the share.
    var c2: Cache = .{};
    c2.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c2.deinit();
    c2.unpin(try putBytes(&c2, keyOf(1, 0), 100));
    c2.unpin(c2.get(keyOf(1, 0)).?);
    try testing.expectEqual(Segment.protected, c2.map.get(keyOf(1, 0)).?.segment);
}

test "a released file's entries are dropped, pinned ones at unpin" {
    var room: Fixed = .{ .n = 1 << 20 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    const pinned = try putBytes(&c, keyOf(1, 0), 100);
    c.unpin(try putBytes(&c, keyOf(1, 1), 100));
    c.unpin(try putBytes(&c, keyOf(2, 0), 100));
    c.dropFile(1);
    try testing.expectEqual(1, c.stats().entries);
    try testing.expectEqual(100, c.stats().bytes);
    try testing.expect(pinned.dropped);
    // testing.allocator reports a leak if the unpin does not free it.
    c.unpin(pinned);
    try testing.expectEqual(0, c.stats().evictions);
}

test "reclaim frees nothing while the lock is taken" {
    var room: Fixed = .{ .n = 1 << 20 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    c.unpin(try putBytes(&c, keyOf(1, 0), 100));
    c.lock();
    try testing.expectEqual(0, c.reclaim(100));
    c.unlock();
    try testing.expect(c.reclaim(100) >= 100);
}

test "without install nothing is cached" {
    var c: Cache = .{};
    defer c.deinit();
    try testing.expectEqual(null, c.get(keyOf(1, 0)));
    var bytes = [_]u8{0};
    try testing.expectEqual(null, c.put(keyOf(1, 0), &bytes, "f"));
    try testing.expectEqual(Stats{}, c.stats());
}

test "reclaim frees nothing inside its own thread's lock, and waits for another thread's" {
    var room: Fixed = .{ .n = 1 << 20 };
    var c: Cache = .{};
    c.install(testing.allocator, testing.io, .{ .ctx = &room, .available = Fixed.available });
    defer c.deinit();
    for (0..4) |g| c.unpin(try putBytes(&c, keyOf(1, @intCast(g)), 100));
    // An allocation inside the cache's own lock (as `put` makes).
    c.lock();
    try testing.expectEqual(0, c.reclaim(std.math.maxInt(usize)));
    // Another thread at the limit while this one holds the lock: it
    // waits and frees (it gave up and freed nothing before).
    const Other = struct {
        fn run(cache: *Cache, started: *std.atomic.Value(bool), freed: *usize) void {
            started.store(true, .release);
            freed.* = cache.reclaim(std.math.maxInt(usize));
        }
    };
    var started: std.atomic.Value(bool) = .init(false);
    var freed: usize = 0;
    const t = try std.Thread.spawn(.{}, Other.run, .{ &c, &started, &freed });
    while (!started.load(.acquire)) std.Thread.yield() catch {};
    // Give it time to reach the lock.
    testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
    c.unlock();
    t.join();
    try testing.expectEqual(4 * (100 + @sizeOf(Entry)), freed);
    try testing.expectEqual(0, c.stats().entries);
}
