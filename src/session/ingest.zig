//! Bulk ingest (flight-sql spec, "Bulk ingest"; design D4 of
//! bulk-ingest): what an interface hands `Session.ingest`, the stream
//! table its rows are copied into, and the SQL text it runs over it.
//! The interface has validated every value, so reading one cannot fail.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const session = @import("session.zig");
const SqlType = types.SqlType;
const Value = types.Value;
const Segment = exec.table.Segment;
const Version = exec.table.Version;

/// The values of one column of one batch: `get` returns row `row`'s.
pub const Reader = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, row: u32) Value,
};

pub const Batch = struct {
    len: u32,
    /// One per column of the request.
    columns: []const Reader,
};

pub const Column = struct {
    name: []const u8,
    /// Nested types interned in the database's `ListTypes`.
    type: SqlType,
    not_null: bool = false,
};

pub const IfMissing = enum { create, fail };
pub const IfExists = enum { fail, append, replace };

pub const Request = struct {
    /// Null or empty: the main catalog.
    catalog: ?[]const u8 = null,
    /// Null or empty: `public`.
    schema: ?[]const u8 = null,
    table: []const u8,
    columns: []const Column,
    batches: []const Batch = &.{},
    if_missing: IfMissing,
    if_exists: IfExists,
};

/// The name the generated `INSERT` reads the stream by: unqualified, so
/// no target (always written with catalog and schema) reaches it.
pub const stream_name = "ingest stream";

/// The request's rows copied into segments of a new version (in `gpa`, the
/// database's accounting allocator, so they count against the memory
/// limit).
pub fn buildStream(gpa: std.mem.Allocator, column_types: []const SqlType, batches: []const Batch) error{OutOfMemory}!*Version {
    var segments: std.ArrayList(*Segment) = .empty;
    defer segments.deinit(gpa);
    errdefer for (segments.items) |s| s.release(gpa);
    for (batches) |b| {
        var row: u32 = 0;
        while (row < b.len) : (row += 1) {
            if (segments.items.len == 0 or segments.items[segments.items.len - 1].full()) {
                try segments.ensureUnusedCapacity(gpa, 1);
                segments.appendAssumeCapacity(try Segment.create(gpa, column_types));
            }
            const s = segments.items[segments.items.len - 1];
            const a = s.arena.allocator();
            for (s.columns, b.columns) |*c, r| try c.set(a, s.len, r.get(r.ctx, row));
            s.len += 1;
            for (s.columns) |*c| c.len = s.len;
        }
    }
    const v = try Version.create(gpa, segments.items);
    segments.clearRetainingCapacity();
    return v;
}

/// A `Result` of the rows of `batches` (design D3 of cli-client-mode: a
/// result a client received): names copied, values copied into vectors of
/// at most `batch_size` rows, all in the result's arena (from `gpa`).
/// `columns`' nested types must outlive the result.
pub fn resultOf(gpa: std.mem.Allocator, columns: []const Column, batches: []const Batch, zone: types.Zone) error{OutOfMemory}!session.Result {
    var r: session.Result = .{ .arena = .init(gpa), .columns = &.{}, .batches = &.{}, .row_count = 0, .time_zone = zone };
    errdefer r.deinit();
    const a = r.arena.allocator();
    const cols = try a.alloc(session.Column, columns.len);
    for (cols, columns) |*c, in| c.* = .{ .name = try a.dupe(u8, in.name), .type = in.type };
    r.columns = cols;
    var out: std.ArrayList(session.Batch) = .empty;
    var last: ?*session.Batch = null;
    for (batches) |b| {
        var row: u32 = 0;
        while (row < b.len) : (row += 1) {
            if (last == null or last.?.len == exec.vector.batch_size) {
                const vectors = try a.alloc(exec.vector.Vector, cols.len);
                for (vectors, cols) |*v, c| {
                    v.* = try exec.vector.Vector.init(a, c.type, exec.vector.batch_size);
                    v.len = 0;
                }
                try out.append(a, .{ .len = 0, .columns = vectors });
                last = &out.items[out.items.len - 1];
            }
            const target = last.?;
            for (target.columns, b.columns) |*v, reader| try v.set(a, target.len, reader.get(reader.ctx, row));
            target.len += 1;
            for (target.columns) |*v| v.len = target.len;
        }
        r.row_count += b.len;
    }
    r.batches = out.items;
    return r;
}

/// `"catalog"."schema"."table"`, each part quoted.
pub const Target = struct {
    catalog: []const u8,
    schema: []const u8,
    table: []const u8,

    pub fn format(t: Target, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f}.{f}.{f}", .{ quoted(t.catalog), quoted(t.schema), quoted(t.table) });
    }
};

/// `CREATE TABLE <target> (<columns>)`.
pub fn createText(a: std.mem.Allocator, target: Target, columns: []const Column) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.print("CREATE TABLE {f} (", .{target}) catch return error.OutOfMemory;
    for (columns, 0..) |c, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{f} {f}", .{ quoted(c.name), c.type }) catch return error.OutOfMemory;
        if (c.not_null) w.writeAll(" NOT NULL") catch return error.OutOfMemory;
    }
    w.writeByte(')') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `INSERT INTO <target> (<columns>) SELECT * FROM "ingest stream"`.
pub fn insertText(a: std.mem.Allocator, target: Target, columns: []const Column) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.print("INSERT INTO {f} (", .{target}) catch return error.OutOfMemory;
    for (columns, 0..) |c, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{f}", .{quoted(c.name)}) catch return error.OutOfMemory;
    }
    w.print(") SELECT * FROM {f}", .{quoted(stream_name)}) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A name in double quotes, inner quotes doubled.
pub fn quoted(name: []const u8) Quoted {
    return .{ .name = name };
}

pub const Quoted = struct {
    name: []const u8,

    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('"');
        for (q.name) |c| {
            if (c == '"') try w.writeByte('"');
            try w.writeByte(c);
        }
        try w.writeByte('"');
    }
};

const testing = std.testing;

test "the generated statements quote every name" {
    const a = testing.allocator;
    const target: Target = .{ .catalog = "scratchdb", .schema = "public", .table = "a\"b" };
    const columns = [_]Column{ .{ .name = "id", .type = .integer, .not_null = true }, .{ .name = "x y", .type = .{ .decimal = .{ .precision = 5, .scale = 2 } } } };
    const create = try createText(a, target, &columns);
    defer a.free(create);
    try testing.expectEqualStrings("CREATE TABLE \"scratchdb\".\"public\".\"a\"\"b\" (\"id\" INTEGER NOT NULL, \"x y\" DECIMAL(5,2))", create);
    const insert = try insertText(a, target, &columns);
    defer a.free(insert);
    try testing.expectEqualStrings("INSERT INTO \"scratchdb\".\"public\".\"a\"\"b\" (\"id\", \"x y\") SELECT * FROM \"ingest stream\"", insert);
}

fn constant(ctx: *const anyopaque, row: u32) Value {
    const base: *const i64 = @ptrCast(@alignCast(ctx));
    return .{ .int = base.* + row };
}

test "the stream holds every row of every batch" {
    const gpa = testing.allocator;
    const zero: i64 = 0;
    const thousand: i64 = 1000;
    const batches = [_]Batch{
        .{ .len = 3000, .columns = &.{.{ .ctx = &zero, .get = constant }} },
        .{ .len = 2, .columns = &.{.{ .ctx = &thousand, .get = constant }} },
    };
    const v = try buildStream(gpa, &.{.bigint}, &batches);
    defer v.release(gpa);
    var rows: usize = 0;
    var sum: i64 = 0;
    for (v.segments) |s| {
        rows += s.len;
        const b = s.batch();
        for (0..s.len) |i| sum += b.columns[0].get(@intCast(i)).int;
    }
    try testing.expectEqual(@as(usize, 3002), rows);
    try testing.expectEqual(@as(i64, 2999 * 3000 / 2 + 1000 + 1001), sum);
}

test "a result of every row of every batch (design D3 of cli-client-mode)" {
    const gpa = testing.allocator;
    const zero: i64 = 0;
    const thousand: i64 = 1000;
    const batches = [_]Batch{
        .{ .len = 3000, .columns = &.{.{ .ctx = &zero, .get = constant }} },
        .{ .len = 0, .columns = &.{.{ .ctx = &zero, .get = constant }} },
        .{ .len = 2, .columns = &.{.{ .ctx = &thousand, .get = constant }} },
    };
    var name_buf = "n".*;
    var r = try resultOf(gpa, &.{.{ .name = &name_buf, .type = .bigint }}, &batches, .{ .fixed = 3600 });
    defer r.deinit();
    name_buf[0] = 'x';
    try testing.expectEqualStrings("n", r.columns[0].name);
    try testing.expectEqual(@as(usize, 3002), r.row_count);
    try testing.expect(r.time_zone.eql(.{ .fixed = 3600 }));
    var it = r.rows();
    var rows: usize = 0;
    var sum: i64 = 0;
    while (it.next()) : (rows += 1) sum += it.value(0).int;
    try testing.expectEqual(@as(usize, 3002), rows);
    try testing.expectEqual(@as(i64, 2999 * 3000 / 2 + 1000 + 1001), sum);
    for (r.batches) |b| try testing.expect(b.len <= exec.vector.batch_size);

    var empty = try resultOf(gpa, &.{.{ .name = "e", .type = .varchar }}, &.{}, .utc);
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.row_count);
    try testing.expectEqual(@as(usize, 0), empty.batches.len);
}
