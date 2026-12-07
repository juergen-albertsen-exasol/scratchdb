//! scratchdb-iceberg: drives the Iceberg code of the table format spike
//! (step 10.1) from the command line, for the interop checks of `zig
//! build conformance -- iceberg`. Not shipped. Rows come from SQL queries
//! run by the engine; each command writes at most one Parquet file (with
//! Iceberg field ids) and commits one snapshot.
//!
//!   create  <dir> <query>             table with the query's columns and rows
//!   append  <dir> <query>             rows of the query (same column names and types)
//!   delete  <dir> <condition>         copy-on-write: files with matching rows rewritten
//!   replace <dir> <query>             new content and schema
//!   sql     <dir | *.metadata.json>   prints a query over the live data files
//!
//! `--base N` before the command makes `append`, `delete` and `replace`
//! start from version N, as a writer that read the table then and commits
//! now. Exit code 1 and `Error [<category>]: ...` on stderr on failure.
const std = @import("std");
const scratchdb = @import("scratchdb");
const iceberg = scratchdb.iceberg;
const types = scratchdb.types;
const copy = scratchdb.exec.copy;

const usage =
    \\usage: scratchdb-iceberg [--base N] create|append|delete|replace <dir> <sql>
    \\       scratchdb-iceberg sql <dir | file.metadata.json>
    \\
;

const Failed = error{ Sql, OutOfMemory };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const argv = try init.minimal.args.toSlice(a);
    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    var err_buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    defer stdout.interface.flush() catch {};
    defer stderr.interface.flush() catch {};

    var args = argv[1..];
    var base: ?u32 = null;
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--base")) {
        base = std.fmt.parseInt(u32, args[1], 10) catch null;
        args = args[2..];
    }
    const command = if (args.len > 0) args[0] else "";
    const want: usize = if (std.mem.eql(u8, command, "sql")) 2 else 3;
    if (args.len != want) {
        try stderr.interface.writeAll(usage);
        return 2;
    }

    var db = scratchdb.Database.init(gpa, io, .{});
    defer db.deinit();
    var session = db.session();
    defer session.deinit();
    var d: types.Diagnostic = .{ .arena = a };
    var tool: Tool = .{ .gpa = gpa, .a = a, .io = io, .session = &session, .d = &d, .out = &stdout.interface };
    tool.run(command, args[1], if (args.len > 2) args[2] else "", base) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Sql => {
            try stderr.interface.print("Error [{s}]: {s}\n", .{ @tagName(d.category), d.message });
            return 1;
        },
    };
    return 0;
}

const Tool = struct {
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    session: *scratchdb.Session,
    d: *types.Diagnostic,
    out: *std.Io.Writer,

    fn run(t: *Tool, command: []const u8, dir: []const u8, sql: []const u8, base: ?u32) Failed!void {
        if (std.mem.eql(u8, command, "sql")) {
            var table = try iceberg.Table.open(t.gpa, t.io, dir, t.d);
            defer table.deinit();
            t.out.print("{s}\n", .{try t.scanSql(&table)}) catch {};
            return;
        }
        if (std.mem.eql(u8, command, "create")) {
            var result = try t.query(sql);
            defer result.deinit();
            const columns = try t.columnsOf(&result);
            for (columns, 0..) |*c, i| c.id = @intCast(i + 1);
            var table = try iceberg.Table.create(t.gpa, t.io, dir, columns, t.d);
            defer table.deinit();
            if (result.row_count > 0) {
                const file = try t.writeFile(&table, &result, table.schema.columns);
                try table.commit(.{ .operation = .append, .add = &.{file} }, t.d);
            }
            return t.report(&table);
        }
        var table = try open(t, dir, base);
        defer table.deinit();
        if (std.mem.eql(u8, command, "append")) {
            var result = try t.query(sql);
            defer result.deinit();
            const columns = try t.columnsOf(&result);
            if (columns.len != table.schema.columns.len) return t.d.fail(.type, "the query has {d} columns, the table {d}", .{ columns.len, table.schema.columns.len });
            for (columns, table.schema.columns) |c, tc| {
                if (!std.ascii.eqlIgnoreCase(c.name, tc.name) or !c.type.eql(tc.type)) {
                    return t.d.fail(.type, "query column \"{s}\" ({f}) does not match table column \"{s}\" ({f})", .{ c.name, c.type, tc.name, tc.type });
                }
            }
            if (result.row_count == 0) return t.report(&table);
            const file = try t.writeFile(&table, &result, table.schema.columns);
            try table.commit(.{ .operation = .append, .add = &.{file} }, t.d);
            return t.report(&table);
        }
        if (std.mem.eql(u8, command, "delete")) {
            var add: std.ArrayList(iceberg.table.NewFile) = .empty;
            var remove: std.ArrayList([]const u8) = .empty;
            const names = try t.columnList(table.schema.columns);
            for (table.files) |f| {
                var hits = try t.query(try std.fmt.allocPrint(t.a, "SELECT count(*) FROM {s} WHERE ({s})", .{ try literal(t.a, f.path), sql }));
                defer hits.deinit();
                var rows = hits.rows();
                _ = rows.next();
                if (rows.value(0).int == 0) continue;
                try remove.append(t.a, f.location);
                var kept = try t.query(try std.fmt.allocPrint(t.a, "SELECT {s} FROM {s} WHERE NOT coalesce(({s}), false)", .{ names, try literal(t.a, f.path), sql }));
                defer kept.deinit();
                if (kept.row_count > 0) try add.append(t.a, try t.writeFile(&table, &kept, table.schema.columns));
            }
            if (remove.items.len == 0) return t.report(&table);
            try table.commit(.{ .operation = if (add.items.len > 0) .overwrite else .delete, .add = add.items, .remove = remove.items }, t.d);
            return t.report(&table);
        }
        if (std.mem.eql(u8, command, "replace")) {
            var result = try t.query(sql);
            defer result.deinit();
            const columns = try table.assignIds(t.a, try t.columnsOf(&result));
            var add: std.ArrayList(iceberg.table.NewFile) = .empty;
            if (result.row_count > 0) try add.append(t.a, try t.writeFile(&table, &result, columns));
            var remove: std.ArrayList([]const u8) = .empty;
            for (table.files) |f| try remove.append(t.a, try t.a.dupe(u8, f.location));
            try table.commit(.{ .operation = .overwrite, .add = add.items, .remove = remove.items, .remove_all = true, .schema = columns }, t.d);
            return t.report(&table);
        }
        return t.d.fail(.syntax, "unknown command \"{s}\"", .{command});
    }

    fn open(t: *Tool, dir: []const u8, base: ?u32) Failed!iceberg.Table {
        const version = base orelse return iceberg.Table.open(t.gpa, t.io, dir, t.d);
        const abs = std.Io.Dir.cwd().realPathFileAlloc(t.io, dir, t.a) catch return t.d.fail(.io, "\"{s}\": not found", .{dir});
        return iceberg.Table.openVersion(t.gpa, t.io, abs, version, t.d);
    }

    fn report(t: *Tool, table: *const iceberg.Table) Failed!void {
        var rows: i64 = 0;
        for (table.files) |f| rows += f.record_count;
        t.out.print("version {d}: {d} files, {d} rows\n", .{ table.version, table.files.len, rows }) catch {};
    }

    fn query(t: *Tool, sql: []const u8) Failed!scratchdb.Result {
        var outcome = try t.session.execute(sql);
        switch (outcome) {
            .result => |r| return r,
            .failure => |*f| {
                defer f.deinit();
                t.d.category = f.category;
                t.d.message = try t.a.dupe(u8, f.message);
                return error.Sql;
            },
        }
    }

    /// The Iceberg columns of a result (ids 0).
    fn columnsOf(t: *Tool, r: *const scratchdb.Result) Failed![]iceberg.schema.Column {
        const out = try t.a.alloc(iceberg.schema.Column, r.columns.len);
        for (out, r.columns) |*c, rc| {
            const ty = iceberg.schema.Type.fromWrite(copy.writeType(rc.type)) orelse
                return t.d.fail(.type, "column \"{s}\": Iceberg has no type for {f}", .{ rc.name, rc.type });
            if (rc.type.base() == .list) return t.d.fail(.type, "column \"{s}\": lists are not supported", .{rc.name});
            c.* = .{ .id = 0, .name = try t.a.dupe(u8, rc.name), .type = ty };
        }
        return out;
    }

    /// Writes the rows of `r` as a Parquet file of the table with the
    /// ids of `columns` (in the result's order).
    fn writeFile(t: *Tool, table: *iceberg.Table, r: *const scratchdb.Result, columns: []const iceberg.schema.Column) Failed!iceberg.table.NewFile {
        const path = try table.newDataPath(t.a);
        var out: scratchdb.fs.Output = undefined;
        try out.create(t.io, path, false, t.d);
        defer out.abort();
        const specs = try t.a.alloc(scratchdb.parquet.writer.ColumnSpec, columns.len);
        for (specs, columns) |*s, c| s.* = .{ .name = c.name, .type = c.type.writeType(), .field_id = c.id };
        var w = scratchdb.parquet.Writer.init(t.gpa, out.writer(), specs, "scratchdb " ++ scratchdb.version) catch |err| return t.writeFailed(&out, err);
        defer w.deinit();
        for (r.batches) |*batch| {
            var start: u32 = 0;
            while (start < batch.len) {
                const n = @min(batch.len - start, w.rowsLeft());
                for (batch.columns, r.columns, 0..) |*col, rc, ci| {
                    for (start..start + n) |row| copy.appendParquet(&w, ci, rc.type, col.get(@intCast(row)), t.d) catch |err| return switch (err) {
                        error.Sql => error.Sql,
                        else => |e| t.writeFailed(&out, e),
                    };
                }
                w.endRows(n) catch |err| return t.writeFailed(&out, err);
                start += n;
            }
        }
        w.finish() catch |err| return t.writeFailed(&out, err);
        try out.commit(t.d);
        const stats = try t.a.alloc(iceberg.manifest.ColumnStats, columns.len);
        for (stats, columns, 0..) |*s, c, i| {
            const sum = w.summary(i);
            s.* = .{ .id = c.id, .size = sum.size, .values = sum.values, .nulls = sum.nulls, .bounds = try iceberg.schema.bounds(t.a, c.type, sum) };
        }
        return .{ .path = path, .record_count = @intCast(r.row_count), .size = @intCast(w.pos), .columns = stats };
    }

    fn writeFailed(t: *Tool, out: *scratchdb.fs.Output, err: scratchdb.parquet.writer.Error) Failed {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => out.writeFailed(t.d),
        };
    }

    fn columnList(t: *Tool, columns: []const iceberg.schema.Column) Failed![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        for (columns, 0..) |c, i| {
            if (i > 0) try text.appendSlice(t.a, ", ");
            try text.appendSlice(t.a, try quoted(t.a, c.name));
        }
        return text.items;
    }

    /// A query over the table's live data files: one `SELECT` per file
    /// under `UNION ALL`, or no rows of the schema's types.
    fn scanSql(t: *Tool, table: *const iceberg.Table) Failed![]const u8 {
        const columns = table.schema.columns;
        var text: std.ArrayList(u8) = .empty;
        if (table.files.len == 0) {
            try text.appendSlice(t.a, "SELECT ");
            for (columns, 0..) |c, i| {
                if (i > 0) try text.appendSlice(t.a, ", ");
                try text.print(t.a, "CAST(NULL AS {s}) AS {s}", .{ try c.type.sqlName(t.a), try quoted(t.a, c.name) });
            }
            try text.appendSlice(t.a, " WHERE false");
            return text.items;
        }
        const names = try t.columnList(columns);
        for (table.files, 0..) |f, i| {
            if (i > 0) try text.appendSlice(t.a, " UNION ALL ");
            try text.print(t.a, "SELECT {s} FROM {s}", .{ names, try literal(t.a, f.path) });
        }
        return text.items;
    }
};

fn quoted(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (name) |ch| {
        if (ch == '"') try out.append(a, '"');
        try out.append(a, ch);
    }
    try out.append(a, '"');
    return out.items;
}

fn literal(a: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.append(a, '\'');
        try out.append(a, ch);
    }
    try out.append(a, '\'');
    return out.items;
}
