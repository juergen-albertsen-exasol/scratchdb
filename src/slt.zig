//! SQL logic test runner: `.slt` file parser, regex matcher and the runner
//! behind `zig build slt`. Compiled into its own executable, not into the
//! scratchdb binary.
//! Imports: the `scratchdb` library module.
//!
//! Usage: `scratchdb-slt [--extension-dir <dir>] [--dialect sqlite]
//! [--threads <n>] [--morsel-rows <n>] <path> [path filter]` runs every `.slt` file under the directory whose path
//! contains the filter (or the one file `<path>`), prints failures and a
//! summary, and exits with 1 if any record failed. `__EXTENSION_DIR__` in a
//! record's SQL stands for `<dir>`, the directory of the built test
//! extensions. `--dialect sqlite` runs SQLite's sqllogictest corpus (its
//! `.test` files) as SQLite's runner does (design D11 of in-memory-tables).
//! `load <dir>` and `restart` records open a file's database with a data
//! directory and open it again (design D12 of data-directory).
//! `--threads` sets the default of the setting `threads` of every
//! database, `--morsel-rows` the rows of held table segments a morsel of a
//! parallel scan takes (design D3 of parallel-scans), so that small test
//! tables take the parallel paths.
const std = @import("std");
const scratchdb = @import("scratchdb");

pub const regex = @import("slt/regex.zig");
pub const parser = @import("slt/parser.zig");
pub const runner = @import("slt/runner.zig");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buffer: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &out_file.interface;
    defer out.flush() catch {};

    const usage = "usage: scratchdb-slt [--extension-dir <dir>] [--dialect sqlite] [--threads <n>] [--morsel-rows <n>] <path> [path filter]\n";
    var extension_dir: ?[]const u8 = null;
    var dialect: parser.Dialect = .scratchdb;
    var threads: ?u32 = null;
    var morsel_rows: ?u32 = null;
    while (args.len >= 3) {
        if (std.mem.eql(u8, args[1], "--extension-dir")) {
            extension_dir = args[2];
        } else if (std.mem.eql(u8, args[1], "--dialect")) {
            dialect = std.meta.stringToEnum(parser.Dialect, args[2]) orelse {
                try out.writeAll(usage);
                return 2;
            };
        } else if (std.mem.eql(u8, args[1], "--threads") or std.mem.eql(u8, args[1], "--morsel-rows")) {
            const n = std.fmt.parseInt(u32, args[2], 10) catch 0;
            if (n == 0) {
                try out.writeAll(usage);
                return 2;
            }
            if (args[1][2] == 't') threads = n else morsel_rows = n;
        } else break;
        args = args[2..];
    }
    if (args.len < 2 or args.len > 3) {
        try out.writeAll(usage);
        return 2;
    }
    const filter = if (args.len == 3) args[2] else "";

    var engine_state: SessionEngine = .{ .gpa = gpa, .io = io, .threads = threads, .morsel_rows = morsel_rows };
    if (threads) |n| try out.print("threads: {d}{s}", .{ n, if (morsel_rows == null) "\n" else "" });
    if (morsel_rows) |n| try out.print("{s}morsel rows: {d}\n", .{ if (threads == null) "" else ", ", n });
    defer engine_state.deinit();
    var r: runner.Runner = .{ .gpa = gpa, .io = io, .engine = engine_state.engine(), .out = out, .extension_dir = extension_dir, .dialect = dialect };
    // Runs with other options at the same time get other temporary
    // directories.
    const tmp_root = try std.fmt.allocPrint(init.arena.allocator(), ".zig-cache/slt-tmp-{d}-{d}", .{ threads orelse 0, morsel_rows orelse 0 });
    try runDirectory(&r, args[1], filter, tmp_root);
    try runner.writeSummary(r.stats, out);
    return if (r.stats.failed == 0 and r.stats.files > 0) 0 else 1;
}

/// Runs every `.slt` file under `path` whose path contains `filter`, in path
/// order, each with its own temporary directory for `$__TEST_DIR__`.
fn runDirectory(r: *runner.Runner, path: []const u8, filter: []const u8, tmp_root: []const u8) !void {
    const io = r.io;
    var arena_state = std.heap.ArenaAllocator.init(r.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const extension = if (r.dialect == .sqlite) ".test" else ".slt";
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        // One file.
        error.NotDir => {
            const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
            return r.runSource(path, source, tmp_root);
        },
        else => |e| return e,
    };
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, extension)) continue;
        if (std.mem.indexOf(u8, entry.path, filter) == null) continue;
        try files.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, files.items, {}, lessThan);

    for (files.items, 0..) |file, i| {
        const source = try dir.readFileAlloc(io, file, arena, .unlimited);
        const test_dir = try std.fmt.allocPrint(arena, "{s}/{d}", .{ tmp_root, i });
        std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};
        try std.Io.Dir.cwd().createDirPath(io, test_dir);
        defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};
        const name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, file });
        try r.runSource(name, source, test_dir);
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The engine: a fresh `Database` per file (in UTC, with the system's
/// zoneinfo; in memory, or with the data directory of `load`), and its
/// sessions: the default one and those named by
/// `session <name>` lines (design D9 of transactions), each created on
/// first use and kept for the rest of the file, so `SET` and open
/// transactions hold until the file ends.
const SessionEngine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    db: ?*scratchdb.Database = null,
    sessions: std.ArrayList(Named) = .empty,
    /// The default of `threads` and the rows of a table morsel, if given.
    threads: ?u32 = null,
    morsel_rows: ?u32 = null,

    const Named = struct { name: []const u8, session: scratchdb.Session };

    /// Labels of features the engine supports (see `runner.known_labels`).
    const supported = [_][]const u8{ "parquet", "parquet_files", "order_by", "limit", "aggregates", "joins", "cte", "window", "tables", "schemas", "views", "transactions", "copy", "types", "introspection", "settings", "memory_limit", "server" };

    fn engine(e: *SessionEngine) runner.Engine {
        return .{ .ctx = e, .vtable = &.{ .reset = reset, .execute = execute, .supports = supports } };
    }

    fn deinit(e: *SessionEngine) void {
        for (e.sessions.items) |*n| {
            n.session.deinit();
            e.gpa.free(n.name);
        }
        e.sessions.clearAndFree(e.gpa);
        if (e.db) |db| {
            db.deinit();
            e.gpa.destroy(db);
            e.db = null;
        }
    }

    /// Ends every session, closes the database, and opens a new one (with
    /// the data directory `data_dir`, if given). A directory that cannot
    /// be opened leaves no database and returns the rendered failure.
    fn reset(ctx: *anyopaque, arena: std.mem.Allocator, data_dir: ?[]const u8) anyerror!?[]const u8 {
        const e: *SessionEngine = @ptrCast(@alignCast(ctx));
        e.deinit();
        const db = try e.gpa.create(scratchdb.Database);
        db.* = .init(e.gpa, e.io, .{});
        if (e.threads) |n| db.defaults.threads = n;
        if (e.morsel_rows) |n| db.morsel_rows = n;
        if (data_dir) |path| {
            var d: scratchdb.types.Diagnostic = .{ .arena = arena };
            db.openDirectory(path, &d) catch |err| {
                db.deinit();
                e.gpa.destroy(db);
                return switch (err) {
                    error.Sql => try std.fmt.allocPrint(arena, "Error [{s}]: {s}", .{ @tagName(d.category), d.message }),
                    error.OutOfMemory => error.OutOfMemory,
                };
            };
        }
        e.db = db;
        return null;
    }

    /// The session `name`, created on first use.
    fn session(e: *SessionEngine, name: []const u8) !*scratchdb.Session {
        for (e.sessions.items) |*n| {
            if (std.mem.eql(u8, n.name, name)) return &n.session;
        }
        const db = e.db orelse return error.NoDatabase;
        const owned = try e.gpa.dupe(u8, name);
        errdefer e.gpa.free(owned);
        try e.sessions.append(e.gpa, .{ .name = owned, .session = db.session() });
        return &e.sessions.items[e.sessions.items.len - 1].session;
    }

    fn execute(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, sql: []const u8) anyerror!runner.Outcome {
        const e: *SessionEngine = @ptrCast(@alignCast(ctx));
        const s = try e.session(name);
        const statements = try scratchdb.session.splitScript(arena, sql);
        if (statements.len == 0) return .{ .failure = "Error [syntax]: empty statement" };
        var last: runner.Outcome = undefined;
        for (statements) |statement| {
            var outcome = try s.execute(statement.text(sql));
            defer outcome.deinit();
            switch (outcome) {
                .failure => |*f| {
                    var text: std.Io.Writer.Allocating = .init(arena);
                    try text.writer.print("{f}", .{f});
                    std.mem.replaceScalar(u8, text.written(), '\n', ' ');
                    return .{ .failure = text.written() };
                },
                .result => |*r| last = try copyResult(arena, r),
            }
        }
        return last;
    }

    fn supports(_: *anyopaque, label: []const u8) bool {
        for (supported) |s| {
            if (std.mem.eql(u8, s, label)) return true;
        }
        return false;
    }

    fn copyResult(arena: std.mem.Allocator, r: *const scratchdb.Result) !runner.Outcome {
        const columns = try arena.alloc(runner.ColumnClass, r.columns.len);
        for (columns, r.columns) |*class, c| class.* = switch (c.type) {
            .tinyint, .smallint, .integer, .bigint => .integer,
            .decimal, .real, .double => .real,
            .varchar, .bytea => .text,
            .boolean, .null, .added, .date, .time, .timestamp, .timestamptz, .interval, .uuid, .list, .@"struct", .map, .array => .other,
        };
        const rows = try arena.alloc([]const runner.Cell, r.row_count);
        var it = r.rows();
        var i: usize = 0;
        while (it.next()) : (i += 1) {
            const row = try arena.alloc(runner.Cell, r.columns.len);
            for (row, r.columns, 0..) |*cell, c, ci| {
                const v = it.value(ci);
                cell.* = if (v == .null) null else try scratchdb.types.value.toText(arena, v, c.type, r.time_zone);
                // Strings point into the result; copy them before it is freed.
                if (cell.*) |text| cell.* = try arena.dupe(u8, text);
            }
            rows[i] = row;
        }
        return .{ .rows = .{ .columns = columns, .rows = rows } };
    }
};

test {
    _ = regex;
    _ = parser;
    _ = runner;
}
