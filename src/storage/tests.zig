//! Tests of a data directory across opens (persistence spec, "Recovery
//! after a crash", "Failed log writes"): commits written through
//! `Directory.commit` from snapshots built here, logs cut and damaged
//! between opens, and the fuzz test of replay over mutated logs. The
//! scenarios that need SQL are session tests (`session/session.zig`).
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const directory = @import("directory.zig");
const log_mod = @import("log.zig");
const replay_mod = @import("replay.zig");
const catalog = exec.catalog;
const Snapshot = catalog.Snapshot;
const Table = exec.table.Table;
const Vector = exec.vector.Vector;
const Directory = directory.Directory;
const Diagnostic = types.Diagnostic;

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

/// A temporary directory, the list types and a diagnostic.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    lists: types.ListTypes,
    d: Diagnostic,

    fn init(f: *Fixture) void {
        f.tmp = testing.tmpDir(.{});
        f.arena_state = .init(gpa);
        f.lists = .init(gpa, io);
        f.d = .{ .arena = f.arena_state.allocator() };
    }

    fn deinit(f: *Fixture) void {
        f.lists.deinit();
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    fn arena(f: *Fixture) std.mem.Allocator {
        return f.arena_state.allocator();
    }

    fn path(f: *Fixture) []const u8 {
        return std.fmt.allocPrint(f.arena(), ".zig-cache/tmp/{s}/db", .{f.tmp.sub_path}) catch @panic("OOM"); // test helper
    }

    fn open(f: *Fixture) !Db {
        const opened = try Directory.open(gpa, io, f.path(), &f.lists, &f.d);
        return .{ .dir = opened.directory, .current = opened.snapshot, .next_id = opened.next_id, .d = &f.d };
    }

    fn wal(f: *Fixture) ![]const u8 {
        return f.tmp.dir.readFileAlloc(io, "db/" ++ log_mod.file_name, f.arena(), .unlimited);
    }

    fn writeWal(f: *Fixture, bytes: []const u8) !void {
        try f.tmp.dir.writeFile(io, .{ .sub_path = "db/" ++ log_mod.file_name, .data = bytes });
    }

    fn expectDamaged(f: *Fixture, fragment: []const u8) !void {
        if (f.open()) |db| {
            var copy = db;
            copy.close();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Sql, err);
        try testing.expectEqual(types.Category.io, f.d.category);
        for ([_][]const u8{ log_mod.file_name, "damaged", fragment }) |want| {
            if (std.mem.indexOf(u8, f.d.message, want) == null) {
                std.debug.print("{s}: no \"{s}\"\n", .{ f.d.message, want });
                return error.TestUnexpectedResult;
            }
        }
    }
};

/// An opened directory and its current snapshot, committed to as a
/// database would.
const Db = struct {
    dir: *Directory,
    current: *Snapshot,
    next_id: u64,
    d: *Diagnostic,

    fn close(db: *Db) void {
        db.current.release(gpa);
        db.dir.close();
    }

    /// Logs the change to `next` (owned) and makes it current; on failure
    /// releases it.
    fn commit(db: *Db, next: *Snapshot) !void {
        return db.commitWith(next, &.{});
    }

    /// `commit` with access entries in the same record.
    fn commitWith(db: *Db, next: *Snapshot, access: []const directory.AccessPair) !void {
        db.dir.commit(gpa, db.current, next, access, db.d) catch |err| {
            next.release(gpa);
            return err;
        };
        db.current.release(gpa);
        db.current = next;
    }

    /// `CREATE TABLE <name>` of `columns` in `public`.
    fn create(db: *Db, name: []const u8, columns: []const exec.table.Column) !void {
        const defaults = try gpa.alloc(?[]const u8, columns.len);
        defer gpa.free(defaults);
        @memset(defaults, null);
        const t = try Table.create(gpa, .{ .id = db.next_id, .name = name, .columns = columns, .defaults = defaults, .keys = &.{} });
        defer t.release(gpa);
        db.next_id += 1;
        t.committed = true;
        const empty = try exec.table.Version.create(gpa, &.{});
        defer empty.release(gpa);
        try db.commit(try db.current.withEntry(gpa, catalog.public_id, name, .{ .table = .{ .table = t, .version = empty } }));
    }

    /// `INSERT INTO <name>` of the `n` rows of `columns`.
    fn insert(db: *Db, name: []const u8, columns: []Vector, n: u32) !void {
        const e = db.current.schemaById(catalog.public_id).?.findTable(name).?;
        var ins = try exec.insert.Insert.begin(gpa, e.table, e.version, null);
        defer ins.deinit();
        try ins.add(&.{ .len = n, .columns = columns }, db.d);
        const v = try ins.finish();
        defer v.release(gpa);
        try db.commit(try db.current.withEntry(gpa, catalog.public_id, name, .{ .table = .{ .table = e.table, .version = v } }));
    }

    fn insertInt(db: *Db, name: []const u8, value: i64) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var col = try Vector.init(arena_state.allocator(), .integer, 1);
        try col.set(arena_state.allocator(), 0, .{ .int = value });
        var columns = [_]Vector{col};
        try db.insert(name, &columns, 1);
    }

    fn drop(db: *Db, name: []const u8) !void {
        try db.commit(try db.current.withEntry(gpa, catalog.public_id, name, null));
    }

    /// The rows of table `name`, one line each.
    fn rows(db: *Db, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        const e = db.current.schemaById(catalog.public_id).?.findTable(name) orelse return "(no table)";
        var out: std.ArrayList(u8) = .empty;
        for (e.version.segments) |seg| {
            for (0..seg.len) |r| {
                for (seg.columns, 0..) |*c, i| {
                    const v = c.get(@intCast(r));
                    if (i > 0) try out.appendSlice(a, " | ");
                    try out.appendSlice(a, if (v == .null) "NULL" else try types.value.toText(a, v, c.type, .utc));
                }
                try out.append(a, '\n');
            }
        }
        return out.items;
    }
};

const int_column = [_]exec.table.Column{.{ .name = "a", .type = .integer, .not_null = false }};

test "commits survive closing and opening, rows and identities included" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        try db.insertInt("t", 1);
        try db.insertInt("t", 2);
        try db.create("u", &int_column);
        try db.drop("u");
    }
    var db = try f.open();
    defer db.close();
    try testing.expectEqualStrings("1\n2\n", try db.rows(f.arena(), "t"));
    try testing.expectEqualStrings("(no table)", try db.rows(f.arena(), "u"));
    // Identities continue after the largest one logged.
    try testing.expectEqual(3, db.next_id);
    try testing.expectEqual(1, db.current.schemaById(catalog.public_id).?.findTable("t").?.table.id);
    try testing.expect(db.current.schemaById(catalog.public_id).?.findTable("t").?.table.committed);
    try testing.expectEqual(6, db.dir.log.next_commit);
}

test "A commit cut off at the end" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        try db.insertInt("t", 1);
        try db.insertInt("t", 2);
    }
    const whole = try f.wal();
    try f.writeWal(whole[0 .. whole.len - 5]);
    {
        var db = try f.open();
        defer db.close();
        try testing.expectEqualStrings("1\n", try db.rows(f.arena(), "t"));
        try db.insertInt("t", 3);
    }
    var db = try f.open();
    defer db.close();
    try testing.expectEqualStrings("1\n3\n", try db.rows(f.arena(), "t"));
}

test "A cut inside a record's header" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var lengths: [3]usize = undefined;
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        lengths[0] = (try f.wal()).len;
        try db.insertInt("t", 1);
        lengths[1] = (try f.wal()).len;
        try db.insertInt("t", 2);
        lengths[2] = (try f.wal()).len;
    }
    const whole = try f.wal();
    try f.writeWal(whole[0 .. lengths[1] + 7]);
    var db = try f.open();
    defer db.close();
    try testing.expectEqualStrings("1\n", try db.rows(f.arena(), "t"));
    // The torn tail was cut off.
    try testing.expectEqual(lengths[1], (try f.wal()).len);
}

test "A damaged record, a checksum mismatch at the end, a commit-number gap" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var first_end: usize = undefined;
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        first_end = (try f.wal()).len;
        try db.insertInt("t", 1);
    }
    const good = try f.arena().dupe(u8, try f.wal());

    // A byte inside the first record's payload.
    const damaged = try f.arena().dupe(u8, good);
    damaged[log_mod.header_len + log_mod.record_header_len + 14] ^= 0x01;
    try f.writeWal(damaged);
    try f.expectDamaged("checksum");
    try testing.expectEqualSlices(u8, damaged, try f.wal());

    // The same byte flip in the last record: a torn tail, cut off.
    const torn = try f.arena().dupe(u8, good);
    torn[first_end + log_mod.record_header_len + 14] ^= 0x01;
    try f.writeWal(torn);
    {
        var db = try f.open();
        defer db.close();
        try testing.expectEqualStrings("", try db.rows(f.arena(), "t"));
        try testing.expectEqual(first_end, (try f.wal()).len);
    }

    // Commit numbers 1 and 3.
    try f.writeWal(good[0..first_end]);
    {
        var db = try f.open();
        defer db.close();
        db.dir.log.next_commit = 3;
        try db.insertInt("t", 1);
    }
    try f.expectDamaged("out of order");
}

test "A failed write is not committed; a failed cut-back breaks the log" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        db.dir.log.fail_next = .write;
        try testing.expectError(error.Sql, db.insertInt("t", 1));
        try testing.expectEqual(types.Category.io, f.d.category);
        try testing.expect(std.mem.indexOf(u8, f.d.message, log_mod.file_name) != null);
        try db.insertInt("t", 2);
        db.dir.log.fail_next = .write_and_cut_back;
        try testing.expectError(error.Sql, db.insertInt("t", 3));
        try testing.expectError(error.Sql, db.insertInt("t", 4));
        try testing.expect(std.mem.indexOf(u8, f.d.message, log_mod.file_name) != null);
    }
    var db = try f.open();
    defer db.close();
    try testing.expectEqualStrings("2\n", try db.rows(f.arena(), "t"));
}

/// A part of a rewritten version: rows of the current one, or a new row.
const Part = union(enum) { keep: [2]u64, value: i64 };

/// The current snapshot with table `name` made of `parts`: a `DELETE` or
/// `UPDATE` result.
fn rewritten(db: *Db, name: []const u8, parts: []const Part) !*Snapshot {
    const e = db.current.schemaById(catalog.public_id).?.findTable(name).?;
    var test_d: types.Diagnostic = .{ .arena = gpa };
    var r = exec.table.Rewrite.init(gpa, &.{.integer}, &test_d);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    for (parts) |part| switch (part) {
        .keep => |k| try r.keep(e.version, k[0], k[1]),
        .value => |x| {
            var col = try Vector.init(arena_state.allocator(), .integer, 1);
            try col.set(arena_state.allocator(), 0, .{ .int = x });
            try r.copy(&.{col}, 0, 1);
        },
    };
    const v = try r.finish();
    defer v.release(gpa);
    return db.current.withEntry(gpa, catalog.public_id, name, .{ .table = .{ .table = e.table, .version = v } });
}

test "rewrites (DELETE, UPDATE) replay in order, also after appends" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        for (1..6) |i| try db.insertInt("t", @intCast(i));
        // DELETE of 2; 4 updated to 40; DELETE of 1 and 3; then an INSERT.
        try db.commit(try rewritten(&db, "t", &.{ .{ .keep = .{ 0, 1 } }, .{ .keep = .{ 2, 3 } } }));
        try db.commit(try rewritten(&db, "t", &.{ .{ .keep = .{ 0, 2 } }, .{ .value = 40 }, .{ .keep = .{ 3, 1 } } }));
        try db.commit(try rewritten(&db, "t", &.{.{ .keep = .{ 2, 2 } }}));
        try db.insertInt("t", 6);
        try testing.expectEqualStrings("40\n5\n6\n", try db.rows(f.arena(), "t"));
    }
    var db = try f.open();
    defer db.close();
    try testing.expectEqualStrings("40\n5\n6\n", try db.rows(f.arena(), "t"));
}

test "A rewrite that keeps rows its table does not have is damage" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", &int_column);
        try db.insertInt("t", 1);
        // `batch_size` more rows only in memory, never logged: the
        // last one fills a segment of its own, which a rewrite keeping it
        // shares, so the log says "keep row batch_size" of a table of one
        // row.
        const n: u32 = exec.vector.batch_size;
        const e = db.current.schemaById(catalog.public_id).?.findTable("t").?;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var col = try Vector.init(arena_state.allocator(), .integer, n);
        for (0..n) |i| try col.set(arena_state.allocator(), @intCast(i), .{ .int = @intCast(i + 2) });
        var columns = [_]Vector{col};
        var ins = try exec.insert.Insert.begin(gpa, e.table, e.version, null);
        defer ins.deinit();
        try ins.add(&.{ .len = n, .columns = &columns }, db.d);
        const v = try ins.finish();
        defer v.release(gpa);
        const unlogged = try db.current.withEntry(gpa, catalog.public_id, "t", .{ .table = .{ .table = e.table, .version = v } });
        db.current.release(gpa);
        db.current = unlogged;
        try db.commit(try rewritten(&db, "t", &.{.{ .keep = .{ n, 1 } }}));
        // A later record, so the damaged one is not the torn tail.
        try db.insertInt("t", 4);
    }
    try f.expectDamaged("keeps rows");
}

// Fuzzing -----------------------------------------------------------------

/// Three rows of a column of every type, NULLs, empty strings and lists
/// included.
fn everyType(a: std.mem.Allocator, lists: *types.ListTypes) !struct { columns: []exec.table.Column, vectors: []Vector } {
    const int_list = try lists.of(.integer);
    const column_types = [_]types.SqlType{
        .boolean, .tinyint, .smallint,              .integer,                                         .bigint,                                          .real,        .double,
        .varchar, .bytea,   .date,                  .time,                                            .timestamp,                                       .timestamptz, .interval,
        .uuid,    int_list, try lists.of(int_list), .{ .decimal = .{ .precision = 10, .scale = 2 } }, .{ .decimal = .{ .precision = 38, .scale = 3 } },
    };
    const columns = try a.alloc(exec.table.Column, column_types.len);
    const vectors = try a.alloc(Vector, column_types.len);
    var inner = try Vector.init(a, int_list, 1);
    var elems = try Vector.init(a, .integer, 2);
    try elems.set(a, 0, .{ .int = 7 });
    const two: types.Value = .{ .list = .{ .ctx = @ptrCast(&elems), .get = element, .offset = 0, .len = 2 } };
    try inner.set(a, 0, two);
    var outer = try Vector.init(a, try lists.of(int_list), 1);
    try outer.set(a, 0, .{ .list = .{ .ctx = @ptrCast(&inner), .get = element, .offset = 0, .len = 1 } });
    for (columns, vectors, column_types, 0..) |*c, *v, t, i| {
        c.* = .{ .name = try std.fmt.allocPrint(a, "c{d}", .{i}), .type = t, .not_null = false };
        v.* = try Vector.init(a, t, 3);
        const value: types.Value = switch (t.physical()) {
            .boolean => .{ .boolean = true },
            .f32, .f64 => .{ .double = 1.5 },
            .i128 => .{ .decimal = 123456789 },
            .string => .{ .varchar = "a string longer than twelve" },
            .interval => .{ .interval = .{ .months = 1, .days = 2, .micros = 3 } },
            .list => if (t.list.* == .list) outer.get(0) else two,
            else => if (t == .decimal) .{ .decimal = 1234 } else .{ .int = 42 },
        };
        try v.set(a, 0, value);
        try v.set(a, 2, if (t.physical() == .string) .{ .varchar = "" } else value);
    }
    return .{ .columns = columns, .vectors = vectors };
}

fn element(ctx: *const anyopaque, i: u32) types.Value {
    const v: *const Vector = @ptrCast(@alignCast(ctx));
    return v.get(i);
}

test "every type round-trips through the log" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const a = f.arena();
    const every = try everyType(a, &f.lists);
    var want: []const u8 = undefined;
    {
        var db = try f.open();
        defer db.close();
        try db.create("t", every.columns);
        try db.insert("t", every.vectors, 3);
        try db.insert("t", every.vectors, 3);
        want = try db.rows(a, "t");
    }
    var db = try f.open();
    defer db.close();
    try testing.expectEqualStrings(want, try db.rows(a, "t"));
    const t = db.current.schemaById(catalog.public_id).?.findTable("t").?.table;
    for (t.columns, every.columns) |got, c| try testing.expect(got.type.eql(c.type));
}

const FuzzContext = struct {
    logs: [3][]const u8,
    dir: std.Io.Dir,
    lists: *types.ListTypes,
};

fn fuzzReplay(ctx: *const FuzzContext, smith: *testing.Smith) anyerror!void {
    var mutations: [40]u8 = undefined;
    const m = mutations[0..smith.slice(&mutations)];
    if (m.len < 1) return;
    const source = ctx.logs[m[0] % ctx.logs.len];
    const bytes = try gpa.dupe(u8, source);
    defer gpa.free(bytes);
    var len = bytes.len;
    var i: usize = 1;
    while (i + 3 <= m.len) : (i += 3) {
        const pos = std.mem.readInt(u16, m[i..][0..2], .little);
        if (pos == 0xffff) {
            // Cut the log.
            len = @min(len, m[i + 2] * bytes.len / 256);
        } else if (bytes.len > 0) {
            bytes[pos % bytes.len] = m[i + 2];
        }
    }
    try ctx.dir.writeFile(io, .{ .sub_path = "fuzz.wal", .data = bytes[0..len] });
    const file = try ctx.dir.openFile(io, "fuzz.wal", .{});
    defer file.close(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    const replayed = replay_mod.replay(gpa, io, file, len, ctx.lists, "fuzz", .{ .snapshot = try exec.catalog.Snapshot.initial(gpa) }, &d) catch |err| switch (err) {
        error.Sql => {
            try testing.expectEqual(types.Category.io, d.category);
            return;
        },
        else => |e| return e,
    };
    replayed.snapshot.release(gpa);
}

test "fuzz: replay of mutated logs opens or fails with io, and leaks nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const a = f.arena();
    var logs: [3][]const u8 = undefined;
    {
        var db = try f.open();
        defer db.close();
        logs[1] = try a.dupe(u8, try f.wal());
        const every = try everyType(a, &f.lists);
        try db.create("t", every.columns);
        try db.insert("t", every.vectors, 3);
        try db.drop("t");
    }
    logs[0] = try a.dupe(u8, try f.wal());
    logs[2] = logs[0][0 .. logs[0].len - 3];
    const ctx: FuzzContext = .{ .logs = logs, .dir = f.tmp.dir, .lists = &f.lists };
    try testing.fuzz(&ctx, fuzzReplay, .{ .corpus = &.{
        "\x00",
        "\x01",
        "\x02",
        "\x00\x20\x00\xff",
        "\x00\x40\x00\x07\xff\xff\x80",
        "\x00\x14\x00\x00",
    } });
}

test "saved settings round-trip through the log and the catalog file" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.dir.saveSetting(gpa, "TimeZone", "Asia/Tokyo", &f.d);
        try db.dir.saveSetting(gpa, "checkpoint_threshold", "1024", &f.d);
        try db.dir.saveSetting(gpa, "unknown_later", "x", &f.d);
        try db.dir.saveSetting(gpa, "unknown_later", null, &f.d);
        // A failed write changes nothing.
        db.dir.log.fail_next = .write;
        try testing.expectError(error.Sql, db.dir.saveSetting(gpa, "TimeZone", "UTC", &f.d));
        try testing.expectEqual(types.Category.io, f.d.category);
        try testing.expectEqualStrings("Asia/Tokyo", db.dir.saved.map.get("TimeZone").?);
    }
    {
        // From the log.
        var db = try f.open();
        defer db.close();
        try testing.expectEqual(2, db.dir.saved.map.count());
        try testing.expectEqualStrings("Asia/Tokyo", db.dir.saved.map.get("TimeZone").?);
        try testing.expectEqualStrings("1024", db.dir.saved.map.get("checkpoint_threshold").?);
        try db.dir.checkpoint(db.current, db.next_id, .{}, &f.d);
        try testing.expectEqual(log_mod.header_len, (try f.wal()).len);
        try db.dir.saveSetting(gpa, "checkpoint_threshold", null, &f.d);
    }
    // From the catalog file, then the log's removal.
    var db = try f.open();
    defer db.close();
    try testing.expectEqual(1, db.dir.saved.map.count());
    try testing.expectEqualStrings("Asia/Tokyo", db.dir.saved.map.get("TimeZone").?);
}

test "access entries round-trip through the log and the catalog file (design D14 of privileges-and-roles)" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var db = try f.open();
        defer db.close();
        try db.dir.saveAccess(gpa, &.{ .{ .key = "role/1:r", .value = "R" }, .{ .key = "admin/5:alice", .value = "" }, .{ .key = "gone", .value = "x" } }, &f.d);
        try db.dir.saveAccess(gpa, &.{.{ .key = "gone", .value = null }}, &f.d);
        // A failed write changes nothing.
        db.dir.log.fail_next = .write;
        try testing.expectError(error.Sql, db.dir.saveAccess(gpa, &.{ .{ .key = "role/1:r", .value = null }, .{ .key = "new", .value = "y" } }, &f.d));
        try testing.expectEqual(2, db.dir.access.map.count());
        // A commit carries entries in its own record.
        db.current.retain();
        try db.commitWith(db.current, &.{.{ .key = "owner/schema/1:s", .value = "alice" }});
        try testing.expectEqualStrings("alice", db.dir.access.map.get("owner/schema/1:s").?);
    }
    {
        // From the log.
        var db = try f.open();
        defer db.close();
        try testing.expectEqual(3, db.dir.access.map.count());
        try testing.expectEqualStrings("R", db.dir.access.map.get("role/1:r").?);
        try testing.expectEqualStrings("", db.dir.access.map.get("admin/5:alice").?);
        try testing.expectEqualStrings("alice", db.dir.access.map.get("owner/schema/1:s").?);
        try db.dir.checkpoint(db.current, db.next_id, .{}, &f.d);
        try db.dir.saveAccess(gpa, &.{.{ .key = "role/1:r", .value = null }}, &f.d);
    }
    // From the catalog file, then the log's removal.
    var db = try f.open();
    defer db.close();
    try testing.expectEqual(2, db.dir.access.map.count());
    try testing.expect(db.dir.access.map.get("role/1:r") == null);
}
