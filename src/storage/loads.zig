//! Load files (design D2 of streaming-loads): an `INSERT` or `CREATE
//! TABLE ... AS` whose new rows reach one row group writes them into a
//! Parquet file `loads/<16 hex digits>.parquet` of the data directory,
//! encoded as table files are (field ids, Iceberg types, `LZ4_RAW` and
//! dictionaries), so a checkpoint can add it to the table's Iceberg table
//! as it is. `Writer` implements the insert sink's `exec.insert.Loader`:
//! the file is created at the first rows, written through `fs.Output` (a
//! temporary file moved into place and synced by `finish`), and opened as
//! a load file (`exec.stored.File` with the writer's column summaries).
//! A writer destroyed before `finish` deletes what it wrote.
const std = @import("std");
const types = @import("../types.zig");
const exec = @import("../exec.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const tables = @import("tables.zig");
const Vector = exec.vector.Vector;
const Table = exec.table.Table;
const Diagnostic = types.Diagnostic;

pub const Error = error{ Sql, OutOfMemory };

/// The data directory's subdirectory of load files.
pub const dir_name = "loads";

pub const Writer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Paths, specs and types.
    arena: std.heap.ArenaAllocator,
    /// Values of one batch (strings of `INTERVAL`, encoded nested values).
    scratch: std.heap.ArenaAllocator,
    table: *const Table,
    /// `schema.table`, for messages.
    name: []const u8,
    /// The data directory's `loads/`.
    dir: []const u8,
    /// Set at the first rows.
    path: []const u8 = "",
    out: ?*fs.Output = null,
    w: ?parquet.Writer = null,

    /// A writer of a load file of `t` in the data directory `root`
    /// (absolute). `name` names the table in messages.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, root: []const u8, t: *const Table, name: []const u8) error{OutOfMemory}!*Writer {
        const self = try gpa.create(Writer);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .scratch = .init(gpa), .table = t, .name = undefined, .dir = undefined };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.name = try a.dupe(u8, name);
        self.dir = try std.fs.path.join(a, &.{ root, dir_name });
        return self;
    }

    /// Frees the writer; a file not finished is deleted.
    pub fn destroy(self: *Writer) void {
        if (self.w) |*w| w.deinit();
        if (self.out) |o| o.abort();
        self.scratch.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    pub fn loader(self: *Writer) exec.insert.Loader {
        return .{ .ctx = self, .write = write, .finish = finish };
    }

    /// Creates `loads/` if needed and the file.
    fn begin(self: *Writer, d: *Diagnostic) Error!*parquet.Writer {
        const a = self.arena.allocator();
        std.Io.Dir.cwd().createDir(self.io, self.dir, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return d.fail(.io, "cannot write \"{s}\": {s}", .{ self.dir, @errorName(err) }),
        };
        var random: [8]u8 = undefined;
        self.io.random(&random);
        self.path = try std.fmt.allocPrint(a, "{s}/{x:0>16}.parquet", .{ self.dir, std.mem.readInt(u64, &random, .little) });
        const out = try a.create(fs.Output);
        try out.create(self.io, self.path, false, d);
        self.out = out;
        self.w = parquet.Writer.init(self.gpa, out.writer(), try tables.columnSpecs(a, self.table), "scratchdb", tables.table_file_options) catch |err| return tables.writeFailed(out, err, d);
        return &self.w.?;
    }

    fn write(ctx: *anyopaque, columns: []const Vector, from: u32, n: u32, d: *Diagnostic) exec.insert.Error!void {
        const self: *Writer = @ptrCast(@alignCast(ctx));
        const w = if (self.w) |*w| w else try self.begin(d);
        const t = self.table;
        var row = from;
        const end = from + n;
        while (row < end) {
            _ = self.scratch.reset(.retain_capacity);
            const sa = self.scratch.allocator();
            const take = @min(end - row, w.rowsLeft());
            for (columns, t.columns, 0..) |*vec, col, ci| {
                // A constant nested value is encoded from a vector of one row.
                var one: Vector = undefined;
                const flat = vec.constant and isNested(col.type);
                if (flat) {
                    one = try Vector.init(sa, col.type, 1);
                    try one.set(sa, 0, vec.get(0));
                }
                for (row..row + take) |r| {
                    const src, const at: u32 = if (flat) .{ &one, 0 } else .{ vec, @intCast(r) };
                    tables.appendValue(w, sa, ci, col.type, src, at, d) catch |err| return switch (err) {
                        error.Sql, error.OutOfMemory => |e| e,
                        error.WriteFailed => tables.writeFailed(self.out.?, error.WriteFailed, d),
                        error.AddedType, error.ConstantVector => d.fail(.internal, "a column of \"{s}\" cannot be written", .{t.name}),
                    };
                }
            }
            w.endRows(take) catch |err| return tables.writeFailed(self.out.?, err, d);
            row += take;
        }
    }

    fn finish(ctx: *anyopaque, d: *Diagnostic) exec.insert.Error!*exec.stored.File {
        const self: *Writer = @ptrCast(@alignCast(ctx));
        const w = &(self.w orelse return d.fail(.internal, "a load file of \"{s}\" was never started", .{self.name}));
        const out = self.out.?;
        w.finish() catch |err| return tables.writeFailed(out, err, d);
        try out.commit(d);
        // In place: from here on the file is deleted on failure.
        self.out = null;
        out.abort();
        errdefer std.Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        try syncDir(self.io, self.dir, d);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const summaries = try a.alloc(parquet.writer.Summary, self.table.columns.len);
        for (summaries, 0..) |*s, i| s.* = w.summary(i);
        const f = try exec.stored.File.open(self.gpa, self.io, self.path, self.name, try self.table.columnTypes(a), try tables.readTypes(a, self.table), d);
        errdefer f.release(self.gpa);
        try f.setLoad(summaries);
        return f;
    }
};

fn isNested(t: types.SqlType) bool {
    return switch (t) {
        .list, .@"struct", .map, .array => true,
        else => false,
    };
}

/// Makes the names in the directory `path` durable.
pub fn syncDir(io: std.Io, path: []const u8, d: *Diagnostic) Error!void {
    const dir = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return d.fail(.io, "cannot sync \"{s}\": {s}", .{ path, @errorName(err) });
    defer dir.close(io);
    dir.sync(io) catch |err| return d.fail(.io, "cannot sync \"{s}\": {s}", .{ path, @errorName(err) });
}
