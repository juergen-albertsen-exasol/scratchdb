//! SQL logic test runner: `.slt` file parser, regex matcher and the runner
//! behind `zig build slt`. Compiled into its own executable, not into the
//! scratchdb binary.
//! Imports: the `scratchdb` library module.
//!
//! Usage: `scratchdb-slt [--extension-dir <dir>] [--dialect sqlite]
//! [--threads <n>] [--morsel-rows <n>] [--shard <k>/<n>] <path> [path filter]`
//! (after `--quiet`, which writes the report to stderr and only when the run
//! fails)
//! runs every `.slt` file under the directory whose path contains the filter
//! (or the one file `<path>`), prints failures and a summary, and exits with
//! 1 if any record failed or no file matched. `--shard k/n` runs only every
//! n-th of the matching files in path order, starting with the k-th, so that
//! `zig build slt` runs the suite as several processes side by side. `__EXTENSION_DIR__` in a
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
const builtin = @import("builtin");
const scratchdb = @import("scratchdb");

pub const regex = @import("slt/regex.zig");
pub const parser = @import("slt/parser.zig");
pub const runner = @import("slt/runner.zig");

pub fn main(init: std.process.Init) !u8 {
    // Zig's default allocator in debug builds records 7 stack frames per
    // allocation, about 30 µs each on macOS, which made the suite several
    // times slower; leaks, double frees and writes after free are still
    // caught without them (as by std's, leaks do not change the exit
    // code). Other build modes keep std's allocator.
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
    defer if (builtin.mode == .debug) {
        _ = safe.deinit();
    };
    const gpa = if (builtin.mode == .debug) safe.allocator() else init.gpa;
    const io = init.io;
    var args = try init.minimal.args.toSlice(init.arena.allocator());

    // `--quiet` (only as the first option): the report is kept and written
    // to stderr only when the run fails. `zig build slt` captures the output
    // of its processes and shows a process's stderr, also after success.
    const quiet = args.len >= 2 and std.mem.eql(u8, args[1], "--quiet");
    if (quiet) args = args[1..];
    var out_buffer: [4096]u8 = undefined;
    var out_file = (if (quiet) std.Io.File.stderr() else std.Io.File.stdout()).writerStreaming(io, &out_buffer);
    var kept: std.Io.Writer.Allocating = .init(gpa);
    defer kept.deinit();
    var passed = false;
    defer {
        if (quiet and !passed) out_file.interface.writeAll(kept.written()) catch {};
        out_file.interface.flush() catch {};
    }
    const out = if (quiet) &kept.writer else &out_file.interface;

    const usage = "usage: scratchdb-slt [--extension-dir <dir>] [--dialect sqlite] [--threads <n>] [--morsel-rows <n>] [--shard <k>/<n>] <path> [path filter]\n";
    var extension_dir: ?[]const u8 = null;
    var dialect: parser.Dialect = .scratchdb;
    var threads: ?u32 = null;
    var morsel_rows: ?u32 = null;
    var shard: Shard = .{};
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
        } else if (std.mem.eql(u8, args[1], "--shard")) {
            shard = Shard.parse(args[2]) orelse {
                try out.writeAll(usage);
                return 2;
            };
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
    const tmp_root = try std.fmt.allocPrint(init.arena.allocator(), ".zig-cache/slt-tmp-{d}-{d}-{d}", .{ threads orelse 0, morsel_rows orelse 0, shard.k });
    const matched = try runDirectory(&r, args[1], filter, shard, tmp_root);
    try runner.writeSummary(r.stats, out);
    passed = r.stats.failed == 0 and matched > 0;
    return if (passed) 0 else 1;
}

/// The part of the matching files one process runs: those whose index in
/// path order is `k - 1` modulo `n`.
const Shard = struct {
    k: u32 = 1,
    n: u32 = 1,

    fn parse(text: []const u8) ?Shard {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
        const k = std.fmt.parseInt(u32, text[0..slash], 10) catch return null;
        const n = std.fmt.parseInt(u32, text[slash + 1 ..], 10) catch return null;
        if (n == 0 or k == 0 or k > n) return null;
        return .{ .k = k, .n = n };
    }

    fn takes(s: Shard, index: usize) bool {
        return index % s.n == s.k - 1;
    }
};

test "session @user signs the session in as the user (design D19 of privileges-and-roles)" {
    const testing = std.testing;
    var e: SessionEngine = .{ .gpa = testing.allocator, .io = testing.io };
    defer e.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(try SessionEngine.reset(&e, a, null) == null);
    _ = try SessionEngine.execute(&e, a, "", "CREATE USER alice PASSWORD 'pw'");
    const signed = try SessionEngine.execute(&e, a, "@alice", "SELECT current_user");
    try testing.expectEqualStrings("alice", signed.rows.rows[0][0].?);
    // Any other name is a session of no one.
    const plain = try SessionEngine.execute(&e, a, "other", "SELECT current_user");
    try testing.expect(plain.rows.rows[0][0] == null);
}

test "Shard: every file in exactly one shard" {
    try std.testing.expectEqual(@as(?Shard, null), Shard.parse("0/2"));
    try std.testing.expectEqual(@as(?Shard, null), Shard.parse("3/2"));
    try std.testing.expectEqual(@as(?Shard, null), Shard.parse("1/0"));
    try std.testing.expectEqual(@as(?Shard, null), Shard.parse("1"));
    const shards = [_]Shard{ Shard.parse("1/3").?, Shard.parse("2/3").?, Shard.parse("3/3").? };
    for (0..10) |i| {
        var count: usize = 0;
        for (shards) |s| count += @intFromBool(s.takes(i));
        try std.testing.expectEqual(1, count);
    }
    try std.testing.expect((Shard{}).takes(7));
}

/// Runs every `.slt` file under `path` whose path contains `filter` and
/// that `shard` takes, in path order, each with its own temporary directory
/// for `$__TEST_DIR__`. Returns how many files matched, in any shard.
fn runDirectory(r: *runner.Runner, path: []const u8, filter: []const u8, shard: Shard, tmp_root: []const u8) !usize {
    const io = r.io;
    var arena_state = std.heap.ArenaAllocator.init(r.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const extension = if (r.dialect == .sqlite) ".test" else ".slt";
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        // One file.
        error.NotDir => {
            if (shard.takes(0)) {
                const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
                try r.runSource(path, source, tmp_root);
            }
            return 1;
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
        if (!shard.takes(i)) continue;
        const source = try dir.readFileAlloc(io, file, arena, .unlimited);
        const test_dir = try std.fmt.allocPrint(arena, "{s}/{d}", .{ tmp_root, i });
        std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};
        try std.Io.Dir.cwd().createDirPath(io, test_dir);
        defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};
        const name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, file });
        try r.runSource(name, source, test_dir);
    }
    return files.items.len;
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
        // Cheap hashes: files create many users in debug builds.
        db.password_params = scratchdb.session.users.test_params;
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
        // `session @alice` signs in as `alice`, as a client that gave the
        // right password would (design D19 of privileges-and-roles).
        var s = if (name.len > 1 and name[0] == '@') try db.sessionAs(name[1..]) else db.session();
        errdefer s.deinit();
        try e.sessions.append(e.gpa, .{ .name = owned, .session = s });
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
