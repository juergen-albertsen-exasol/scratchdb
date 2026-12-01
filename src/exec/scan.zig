//! The Parquet scan: a pipeline source that pushes a file's rows in batches
//! (design D8 of zig-parquet-one-file). Per row group it opens a column
//! reader for every column the query uses and pushes batches of up to
//! `batch_size` rows; batches never span row groups. Columns the query does
//! not use are constant NULL vectors and are never read.
//!
//! Memory: vectors live in an arena reset for every batch. String views
//! point into page bytes (the file buffer, or a reader's decompressed page);
//! a reader frees the pages it finished only after the batch referencing
//! them has been pushed.
const std = @import("std");
const types = @import("../types.zig");
const parquet = @import("../parquet.zig");
const vector = @import("vector.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

pub const Sink = struct {
    ctx: *anyopaque,
    push: *const fn (ctx: *anyopaque, batch: *const Batch) Error!void,
};

pub fn push(
    gpa: std.mem.Allocator,
    file: *const parquet.File,
    read: []const bool,
    column_types: []const types.SqlType,
    d: *Diagnostic,
    sink: Sink,
) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const readers = try gpa.alloc(?parquet.ColumnReader, file.columns.len);
    defer gpa.free(readers);
    for (file.row_groups, 0..) |rg, g| {
        @memset(readers, null);
        defer for (readers) |*r| if (r.*) |*cr| cr.deinit();
        for (read, readers, 0..) |wanted, *r, c| {
            if (wanted) r.* = try parquet.ColumnReader.init(file, c, g, gpa, d);
        }
        var left: u64 = @intCast(rg.num_rows);
        while (left > 0) {
            _ = arena_state.reset(.retain_capacity);
            const a = arena_state.allocator();
            const n: u32 = @intCast(@min(left, vector.batch_size));
            const columns = try a.alloc(Vector, column_types.len);
            for (columns, column_types, readers) |*col, t, *r| {
                if (r.*) |*cr| {
                    col.* = try Vector.init(a, t, n);
                    try cr.read(n, output(col), 0);
                } else {
                    col.* = try Vector.initConstant(a, t, .null, n);
                }
            }
            const batch: Batch = .{ .len = n, .columns = columns };
            try sink.push(sink.ctx, &batch);
            for (readers) |*r| if (r.*) |*cr| cr.releaseRetired();
            left -= n;
        }
    }
}

fn output(v: *Vector) parquet.Output {
    return .{
        .validity = v.validity,
        .data = switch (v.data) {
            .boolean => |x| .{ .boolean = x },
            .i32 => |x| .{ .i32 = x },
            .i64 => |x| .{ .i64 = x },
            .i128 => |x| .{ .i128 = x },
            .f64 => |x| .{ .f64 = x },
            .string => |x| .{ .string = x },
            // Columns of the NULL type are unsupported and never read.
            .none => .{ .boolean = &.{} },
        },
    };
}

// Tests

const testing = std.testing;

const CountingSink = struct {
    rows: usize = 0,
    batches: usize = 0,
    sum: i64 = 0,
    nulls: usize = 0,

    fn pushBatch(ctx: *anyopaque, batch: *const Batch) Error!void {
        const s: *CountingSink = @ptrCast(@alignCast(ctx));
        if (batch.len > vector.batch_size) return error.Sql;
        s.batches += 1;
        s.rows += batch.len;
        for (0..batch.len) |ii| {
            const i: u32 = @intCast(ii);
            s.sum += batch.columns[0].get(i).int;
            if (batch.columns[1].get(i) == .null) s.nulls += 1;
        }
    }
};

test "scan pushes every row in batches per row group, without leaks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const file = try parquet.File.open(a, "many_rows.parquet", @embedFile("fixtures/many_rows.parquet"), &d);
    var sink: CountingSink = .{};
    const column_types = [_]types.SqlType{ .bigint, .varchar };
    try push(testing.allocator, &file, &.{ true, true }, &column_types, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch });
    try testing.expectEqual(5000, sink.rows);
    try testing.expectEqual(4999 * 5000 / 2, sink.sum);
    try testing.expectEqual(715, sink.nulls); // multiples of 7 in 0..4999
    // 3,000 + 2,000 rows: batches never span the row groups.
    const per_group = (3000 + vector.batch_size - 1) / vector.batch_size + (2000 + vector.batch_size - 1) / vector.batch_size;
    try testing.expectEqual(per_group, sink.batches);
}

test "columns not read are NULL" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const file = try parquet.File.open(a, "many_rows.parquet", @embedFile("fixtures/many_rows.parquet"), &d);
    var sink: CountingSink = .{};
    const column_types = [_]types.SqlType{ .bigint, .varchar };
    try push(testing.allocator, &file, &.{ true, false }, &column_types, &d, .{ .ctx = &sink, .push = CountingSink.pushBatch });
    try testing.expectEqual(5000, sink.nulls);
}
