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
    /// Paths, specs and the output.
    arena: std.heap.ArenaAllocator,
    table: *const Table,
    /// `schema.table`, for messages.
    name: []const u8,
    /// The data directory's `loads/`.
    dir: []const u8,
    writing: exec.writes.Writing,
    /// Set at the first rows.
    path: []const u8 = "",
    ctx: tables.FileCtx = undefined,
    ahead: ?tables.FileAhead = null,
    /// Whether the output is in place (and closed).
    placed: bool = false,

    /// A writer of a load file of `t` in the data directory `root`
    /// (absolute). `name` names the table in messages. Row groups are
    /// encoded on up to `writing.threads` threads (design D4 of
    /// parallel-writes).
    pub fn create(gpa: std.mem.Allocator, io: std.Io, root: []const u8, t: *const Table, name: []const u8, writing: exec.writes.Writing) error{OutOfMemory}!*Writer {
        const self = try gpa.create(Writer);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .table = t, .name = undefined, .dir = undefined, .writing = writing };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.name = try a.dupe(u8, name);
        self.dir = try std.fs.path.join(a, &.{ root, dir_name });
        return self;
    }

    /// Frees the writer; a file not finished is deleted.
    pub fn destroy(self: *Writer) void {
        if (self.ahead) |*ah| {
            ah.deinit();
            self.ctx.w.?.deinit();
            if (!self.placed) self.ctx.out.abort();
        }
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    pub fn loader(self: *Writer) exec.insert.Loader {
        return .{ .ctx = self, .write = write, .finish = finish };
    }

    /// Creates `loads/` if needed and the file.
    fn begin(self: *Writer, d: *Diagnostic) Error!*tables.FileAhead {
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
        errdefer out.abort();
        self.ctx = .{ .table = self.table, .specs = try tables.columnSpecs(a, self.table), .out = out };
        self.ctx.w = parquet.Writer.init(self.gpa, out.writer(), self.ctx.specs, "scratchdb", tables.table_file_options) catch |err| return tables.writeFailed(out, err, d);
        self.ahead = .init(self.gpa, self.io, &self.ctx, self.writing);
        return &self.ahead.?;
    }

    fn write(ctx: *anyopaque, columns: []const Vector, from: u32, n: u32, d: *Diagnostic) exec.insert.Error!void {
        const self: *Writer = @ptrCast(@alignCast(ctx));
        const ahead = if (self.ahead) |*ah| ah else try self.begin(d);
        // The insert's batch is gone after the call: copied.
        try ahead.add(columns, from, n, false, d);
    }

    fn finish(ctx: *anyopaque, d: *Diagnostic) exec.insert.Error!*exec.stored.File {
        const self: *Writer = @ptrCast(@alignCast(ctx));
        const ahead = if (self.ahead) |*ah| ah else return d.fail(.internal, "a load file of \"{s}\" was never started", .{self.name});
        try ahead.finish(d);
        const w = &self.ctx.w.?;
        const out = self.ctx.out;
        w.finish() catch |err| return tables.writeFailed(out, err, d);
        try out.commit(d);
        // In place: from here on the file is deleted on failure.
        self.placed = true;
        out.abort();
        errdefer std.Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        try syncDir(self.io, self.dir, d);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const summaries = try a.alloc(parquet.writer.Summary, self.table.columns.len);
        for (summaries, 0..) |*s, i| s.* = w.summary(i);
        const f = try exec.stored.File.open(self.gpa, self.io, self.path, self.name, try self.table.columnTypes(a), try tables.readTypes(a, self.table), try self.table.fieldIds(a), d);
        errdefer f.release(self.gpa);
        try f.setLoad(summaries);
        return f;
    }
};

/// Makes the names in the directory `path` durable.
pub fn syncDir(io: std.Io, path: []const u8, d: *Diagnostic) Error!void {
    const dir = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return d.fail(.io, "cannot sync \"{s}\": {s}", .{ path, @errorName(err) });
    defer dir.close(io);
    dir.sync(io) catch |err| return d.fail(.io, "cannot sync \"{s}\": {s}", .{ path, @errorName(err) });
}
