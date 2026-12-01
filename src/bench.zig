//! Kernel benchmark behind `zig build bench` (zig-walking-skeleton design
//! D12): evaluates expressions over about 10 million values in batches, to
//! compare build modes. Not part of the scratchdb binary or the tests.
const std = @import("std");
const scratchdb = @import("scratchdb");
const sql = scratchdb.sql;
const plan = scratchdb.plan;
const exec = scratchdb.exec;
const types = scratchdb.types;
const Vector = exec.vector.Vector;

const batches = 5000; // × 2048 rows ≈ 10 million values

const cases = [_]struct { name: []const u8, sql: []const u8, input: types.SqlType }{
    .{ .name = "bigint x * 2 + 1", .sql = "SELECT x * 2 + 1 FROM (VALUES (1)) AS t(x)", .input = .bigint },
    .{ .name = "bigint x % 3 = 0 (filter)", .sql = "SELECT x % 3 = 0 FROM (VALUES (1)) AS t(x)", .input = .bigint },
    .{ .name = "decimal x * 1.25", .sql = "SELECT x * 1.25 FROM (VALUES (CAST(1 AS DECIMAL(12,2)))) AS t(x)", .input = types.sql_type.decimal(12, 2) },
    .{ .name = "double x / 3 + 0.5", .sql = "SELECT x / 3 + 0.5 FROM (VALUES (CAST(1 AS DOUBLE))) AS t(x)", .input = .double },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var out_buffer: [1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &out_file.interface;
    defer out.flush() catch {};

    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var d: types.Diagnostic = .{ .arena = a };
        var failure: sql.parser.Failure = .{};
        const statement = try sql.parser.parse(a, case.sql, &failure);
        const p = try plan.binder.bind(a, .{ .io = io }, case.sql, statement, &d);
        const expr = p.query.projections[0];

        // One input batch of distinct values, reused for every iteration.
        const n = exec.vector.batch_size;
        var column = try Vector.init(a, case.input, n);
        for (0..n) |i| {
            const v: types.Value = switch (case.input) {
                .bigint => .{ .int = @intCast(i * 7 + 1) },
                .double => .{ .double = @floatFromInt(i * 7 + 1) },
                else => .{ .decimal = @intCast(i * 7 + 1) },
            };
            try column.set(a, @intCast(i), v);
        }
        var columns = [_]Vector{column};
        const batch: exec.vector.Batch = .{ .len = n, .columns = &columns };

        var work = std.heap.ArenaAllocator.init(gpa);
        defer work.deinit();
        var checksum: usize = 0;
        const start = std.Io.Timestamp.now(io, .awake);
        for (0..batches) |_| {
            _ = work.reset(.retain_capacity);
            const ctx: exec.eval.Context = .{ .arena = work.allocator(), .d = &d, .text = case.sql };
            const result = try exec.eval.eval(&ctx, expr, &batch, .{ .count = n });
            checksum +%= @intFromBool(result.isValid(n - 1));
        }
        const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake));
        const ns: u64 = @intCast(elapsed.nanoseconds);
        const rows: u64 = @as(u64, batches) * n;
        try out.print("{s:<28} {d:>6} ms  {d:>5.2} ns/value  (check {d})\n", .{
            case.name,
            ns / std.time.ns_per_ms,
            @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(rows)),
            checksum,
        });
    }
}
