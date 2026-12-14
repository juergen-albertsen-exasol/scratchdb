//! `COPY ... TO` (design D4, D5, D8 of copy-to): runs the query into a
//! sink that writes each batch as CSV or JSON lines, or appends it to the
//! Parquet writer, into an `fs.Output`. The caller creates the output
//! before and commits it after.
const std = @import("std");
const types = @import("../types.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const plan = @import("../plan.zig");
const vector = @import("vector.zig");
const pipeline = @import("pipeline.zig");
const writes = @import("writes.zig");
const build_options = @import("build_options");

const Diagnostic = types.Diagnostic;
const SqlType = types.SqlType;
const Value = types.Value;
const Batch = vector.Batch;
const Vector = vector.Vector;
const CopyPlan = plan.binder.CopyPlan;

pub const Error = error{ Sql, OutOfMemory };

/// Runs `cp`'s query into `out`; returns the number of rows written. The
/// output is neither committed nor aborted here. Rows are encoded in
/// blocks on up to `env.threads` threads and written in order (design D3
/// of parallel-writes).
pub fn run(gpa: std.mem.Allocator, env: pipeline.Env, cp: *const CopyPlan, out: *fs.Output, d: *Diagnostic) Error!u64 {
    const columns = cp.plan.query.columns;
    const col_types = try gpa.alloc(SqlType, columns.len);
    defer gpa.free(col_types);
    for (col_types, columns) |*t, c| t.* = c.type;
    var ctx: Ctx = .{ .cp = cp, .out = out, .zone = env.time_zone, .types = col_types };
    const writing: writes.Writing = .{ .threads = env.threads, .gauge = env.gauge };
    switch (cp.format) {
        .parquet => {
            const specs = try gpa.alloc(parquet.writer.ColumnSpec, columns.len);
            defer gpa.free(specs);
            for (specs, columns) |*s, c| s.* = .{ .name = c.name, .type = writeType(c.type) };
            ctx.specs = specs;
            ctx.parquet = parquet.Writer.init(gpa, out.writer(), specs, "scratchdb version " ++ build_options.version, .{}) catch |err| return ctx.fail(err, d);
            defer ctx.parquet.?.deinit();
            var sink: Sink(ParquetBlock) = .{ .ahead = .init(gpa, env.io, &ctx, writing) };
            defer sink.ahead.deinit();
            try sink.run(gpa, env, cp, d);
            ctx.parquet.?.finish() catch |err| return ctx.fail(err, d);
            return sink.rows;
        },
        .csv => if (cp.header) {
            const w = out.writer();
            for (columns, 0..) |c, i| {
                if (i > 0) w.writeByte(cp.delimiter) catch return out.writeFailed(d);
                types.text_formats.writeCsvField(w, c.name, cp.delimiter) catch return out.writeFailed(d);
            }
            w.writeByte('\n') catch return out.writeFailed(d);
        },
        .json => {},
    }
    var sink: Sink(TextBlock) = .{ .ahead = .init(gpa, env.io, &ctx, writing) };
    defer sink.ahead.deinit();
    try sink.run(gpa, env, cp, d);
    return sink.rows;
}

/// The Parquet column type of a SQL type (design D5 of copy-to). Lists
/// were refused by the binder.
pub fn writeType(t: SqlType) parquet.writer.WriteType {
    return switch (t.base()) {
        .boolean => .boolean,
        .tinyint => .int8,
        .smallint => .int16,
        .integer => .int32,
        .bigint => .int64,
        .real => .float,
        .double => .double,
        .decimal => |dec| .{ .decimal = .{ .precision = dec.precision, .scale = dec.scale } },
        .null, .varchar, .list, .@"struct", .map, .array, .added => .string,
        .bytea => .binary,
        .date => .date,
        .time => .time_us,
        .timestamp => .timestamp_us,
        .timestamptz => .timestamptz_us,
        .uuid => .uuid,
        .interval => .interval,
    };
}

/// What every block of one `COPY` reads, and the output.
const Ctx = struct {
    cp: *const CopyPlan,
    out: *fs.Output,
    zone: types.Zone,
    types: []const SqlType,
    specs: []const parquet.writer.ColumnSpec = &.{},
    parquet: ?parquet.Writer = null,

    fn fail(ctx: *const Ctx, err: parquet.writer.Error, d: *Diagnostic) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => ctx.out.writeFailed(d),
        };
    }
};

/// The query's sink: hands every batch to the blocks.
fn Sink(comptime Block: type) type {
    return struct {
        const Self = @This();
        ahead: writes.Ahead(Ctx, Block),
        d: *Diagnostic = undefined,
        rows: u64 = 0,

        fn run(s: *Self, gpa: std.mem.Allocator, env: pipeline.Env, cp: *const CopyPlan, d: *Diagnostic) Error!void {
            s.d = d;
            try pipeline.run(gpa, env, &cp.plan, d, .{ .ctx = s, .push = push });
            try s.ahead.finish(d);
        }

        fn push(ctx: *anyopaque, batch: *const Batch) Error!pipeline.Flow {
            const s: *Self = @ptrCast(@alignCast(ctx));
            try s.ahead.add(batch.columns, 0, batch.len, false, s.d);
            s.rows += batch.len;
            return .more;
        }
    };
}

/// A Parquet row group (design D2 of parallel-writes).
const ParquetBlock = struct {
    pub const block_rows = parquet.writer.row_group_rows;
    enc: parquet.writer.Encoder,
    group: parquet.writer.Group,

    pub fn init(ctx: *Ctx, gpa: std.mem.Allocator) Error!ParquetBlock {
        var enc = try parquet.writer.Encoder.init(gpa, ctx.specs, .{});
        errdefer enc.deinit();
        return .{ .enc = enc, .group = try .init(gpa, ctx.specs.len) };
    }

    pub fn deinit(b: *ParquetBlock, gpa: std.mem.Allocator) void {
        b.enc.deinit();
        b.group.deinit(gpa);
    }

    pub fn encode(b: *ParquetBlock, ctx: *const Ctx, columns: []const Vector, from: u32, n: u32, d: *Diagnostic) Error!void {
        for (columns, ctx.types, 0..) |*col, t, ci| {
            for (from..from + n) |r| appendParquet(&b.enc, ci, t, col.get(@intCast(r)), d) catch |err| return switch (err) {
                error.Sql, error.OutOfMemory => |e| e,
                // The encoder writes into memory only.
                error.WriteFailed => d.fail(.internal, "a row group could not be encoded", .{}),
            };
        }
        b.enc.endRows(n);
    }

    pub fn seal(b: *ParquetBlock, _: *const Ctx, d: *Diagnostic) Error!void {
        b.enc.take(&b.group) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => d.fail(.internal, "a row group could not be encoded", .{}),
        };
    }

    pub fn emit(b: *ParquetBlock, ctx: *Ctx, d: *Diagnostic) Error!void {
        ctx.parquet.?.addGroup(&b.group) catch |err| return ctx.fail(err, d);
    }
};

/// CSV or JSON lines of up to `block_rows` rows.
const TextBlock = struct {
    pub const block_rows: u32 = 16 * vector.batch_size;
    text: std.Io.Writer.Allocating,
    /// Values' text of the rows being encoded, reset every 256 rows.
    scratch: std.heap.ArenaAllocator,

    pub fn init(_: *Ctx, gpa: std.mem.Allocator) Error!TextBlock {
        return .{ .text = .init(gpa), .scratch = .init(gpa) };
    }

    pub fn deinit(b: *TextBlock, _: std.mem.Allocator) void {
        b.text.deinit();
        b.scratch.deinit();
    }

    pub fn encode(b: *TextBlock, ctx: *const Ctx, columns: []const Vector, from: u32, n: u32, _: *Diagnostic) Error!void {
        const w = &b.text.writer;
        for (from..from + n) |r| {
            const a = b.scratch.allocator();
            (if (ctx.cp.format == .csv) csvRow(ctx, a, w, columns, @intCast(r)) else jsonRow(ctx, a, w, columns, @intCast(r))) catch return error.OutOfMemory;
            if (r % 256 == 255) _ = b.scratch.reset(.retain_capacity);
        }
    }

    pub fn seal(b: *TextBlock, _: *const Ctx, _: *Diagnostic) Error!void {
        _ = b.scratch.reset(.retain_capacity);
    }

    pub fn emit(b: *TextBlock, ctx: *Ctx, d: *Diagnostic) Error!void {
        ctx.out.writer().writeAll(b.text.written()) catch return ctx.out.writeFailed(d);
        b.text.clearRetainingCapacity();
    }
};

fn csvRow(ctx: *const Ctx, a: std.mem.Allocator, w: *std.Io.Writer, columns: []const Vector, r: u32) (std.Io.Writer.Error || error{OutOfMemory})!void {
    for (columns, ctx.types, 0..) |*col, t, i| {
        if (i > 0) try w.writeByte(ctx.cp.delimiter);
        const v = col.get(r);
        // NULL is an empty field; an empty string is written as "".
        if (v != .null) try types.text_formats.writeCsvField(w, try types.value.toText(a, v, t, ctx.zone), ctx.cp.delimiter);
    }
    try w.writeByte('\n');
}

fn jsonRow(ctx: *const Ctx, a: std.mem.Allocator, w: *std.Io.Writer, columns: []const Vector, r: u32) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try w.writeByte('{');
    var first = true;
    for (columns, ctx.types, ctx.cp.plan.query.columns) |*col, t, c| {
        const v = col.get(r);
        // A NULL leaves its key out.
        if (v == .null) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try types.text_formats.writeJsonString(w, c.name);
        try w.writeByte(':');
        try jsonValue(a, w, v, t, ctx.zone);
    }
    try w.writeAll("}\n");
}

/// A value as JSON (design D8 of copy-to): numbers and booleans bare,
/// non-finite doubles and every other value as strings, lists as arrays.
fn jsonValue(a: std.mem.Allocator, w: *std.Io.Writer, v: Value, t: SqlType, zone: types.Zone) (std.Io.Writer.Error || error{OutOfMemory})!void {
    switch (v) {
        .null => try w.writeAll("null"),
        // A map as an object named by its keys' text (design D7 of maps).
        .list => |l| if (t.base() == .map) {
            const m = t.base().map;
            try w.writeByte('{');
            for (0..l.len) |i| {
                if (i > 0) try w.writeByte(',');
                const entry = l.element(@intCast(i)).@"struct";
                try types.text_formats.writeJsonString(w, try types.value.toText(a, entry.field(0), m.key, zone));
                try w.writeByte(':');
                try jsonValue(a, w, entry.field(1), m.value, zone);
            }
            try w.writeByte('}');
        } else {
            try w.writeByte('[');
            for (0..l.len) |i| {
                if (i > 0) try w.writeByte(',');
                try jsonValue(a, w, l.element(@intCast(i)), t.base().elementType(), zone);
            }
            try w.writeByte(']');
        },
        // An object of the fields (design D7 of structs).
        .@"struct" => |st| {
            try w.writeByte('{');
            for (t.base().@"struct".fields, 0..) |f, i| {
                if (i > 0) try w.writeByte(',');
                try types.text_formats.writeJsonString(w, f.name);
                try w.writeByte(':');
                try jsonValue(a, w, st.field(@intCast(i)), f.type, zone);
            }
            try w.writeByte('}');
        },
        .double => |f| if (std.math.isNan(f))
            try w.writeAll("\"NaN\"")
        else if (std.math.isInf(f))
            try w.writeAll(if (f > 0) "\"Infinity\"" else "\"-Infinity\"")
        else
            try w.writeAll(try types.value.toText(a, v, t, zone)),
        else => {
            const text = try types.value.toText(a, v, t, zone);
            switch (t.base().family()) {
                .numeric, .boolean => try w.writeAll(text),
                else => try types.text_formats.writeJsonString(w, text),
            }
        },
    }
}

/// Appends one value of column `ci` (of SQL type `t`) to a Parquet row
/// group's encoder.
pub fn appendParquet(p: *parquet.writer.Encoder, ci: usize, t: SqlType, v: Value, d: *Diagnostic) (parquet.writer.Error || error{Sql})!void {
    if (v == .null) return p.appendNull(ci);
    switch (t.base()) {
        .boolean => try p.appendBool(ci, v.boolean),
        .tinyint, .smallint, .integer, .date => try p.appendI32(ci, @intCast(v.int)),
        .bigint, .time, .timestamp, .timestamptz => try p.appendI64(ci, v.int),
        .real => try p.appendF32(ci, @floatCast(v.double)),
        .double => try p.appendF64(ci, v.double),
        .decimal => |dec| {
            const raw: i128 = switch (v) {
                .decimal => |x| x,
                .int => |x| x,
                else => 0,
            };
            if (dec.precision <= 9) {
                try p.appendI32(ci, @intCast(raw));
            } else if (dec.precision <= 18) {
                try p.appendI64(ci, @intCast(raw));
            } else try p.appendI128(ci, raw);
        },
        .null, .varchar, .bytea, .list, .@"struct", .map, .array, .added => try p.appendBytes(ci, v.varchar),
        .uuid => try p.appendFixed(ci, &types.uuid.toBytes(v.decimal)),
        .interval => {
            const iv = v.interval;
            const fits = iv.months >= 0 and iv.days >= 0 and iv.micros >= 0 and
                @rem(iv.micros, 1000) == 0 and @divTrunc(iv.micros, 1000) <= std.math.maxInt(u32);
            if (!fits) {
                var buf: [64]u8 = undefined;
                var bw: std.Io.Writer = .fixed(&buf);
                types.value.writeText(&bw, v, t, .utc) catch {};
                return d.failHint(.execution, "INTERVAL '{s}' cannot be written to Parquet: its months, days and milliseconds must be whole and not negative", .{bw.buffered()}, "write it to CSV or JSON, or CAST it to VARCHAR", .{});
            }
            var bytes: [12]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], @intCast(iv.months), .little);
            std.mem.writeInt(u32, bytes[4..8], @intCast(iv.days), .little);
            std.mem.writeInt(u32, bytes[8..12], @intCast(@divTrunc(iv.micros, 1000)), .little);
            try p.appendFixed(ci, &bytes);
        },
    }
}
