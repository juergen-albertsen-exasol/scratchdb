//! Runs parsed SQL logic test files against an engine (design D11).
//!
//! The engine is behind a small interface, so the runner is tested with a
//! fake and the real session layer plugs in through `main`. Each file starts
//! with a fresh database in memory; `load <path>` opens one with a data
//! directory and `restart` opens the last one again (design D12 of
//! data-directory). Records with an `onlyif <label>` for a label the
//! engine does not support yet are counted as waiting on that label.
const std = @import("std");
const parser = @import("parser.zig");
const Regex = @import("regex.zig").Regex;

/// Every label a record may carry, with the roadmap step that implements it.
/// An unknown label fails the run, so typos do not silently skip records.
pub const known_labels = [_][]const u8{
    "parquet",      "parquet_files", "aggregates",    "order_by",
    "limit",        "cte",           "window",        "joins",
    "types",        "settings",      "introspection", "tables",
    "transactions", "copy",          "memory_limit",  "server",
    // Step 8.2: `CREATE SCHEMA` and qualified names; views.
    "schemas",      "views",
};

/// How a result column is checked against a type letter: `I` integer types,
/// `R` decimal and floating point, `T` text, `?` anything.
pub const ColumnClass = enum { integer, real, text, other };

/// A cell as value text; null is SQL NULL.
pub const Cell = ?[]const u8;

pub const Outcome = union(enum) {
    rows: struct {
        columns: []const ColumnClass,
        rows: []const []const Cell,
    },
    /// The rendered error, `Error [<category>]: <message>`, followed by
    /// ` Hint: <hint>` when there is a hint.
    failure: []const u8,
};

pub const Engine = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Ends the sessions of the last database, closes it, and opens a
        /// new one: in memory for null, else with the data directory
        /// `data_dir`. Returns null, or the rendered failure (allocated in
        /// `arena`) when the directory cannot be opened; the engine then
        /// holds no database until the next call.
        reset: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, data_dir: ?[]const u8) anyerror!?[]const u8,
        /// Executes one record's SQL in the session `session` (empty: the
        /// default one) of the database, created on first use;
        /// allocations come from `arena`.
        execute: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, session: []const u8, sql: []const u8) anyerror!Outcome,
        /// Labels whose features the engine supports.
        supports: *const fn (ctx: *anyopaque, label: []const u8) bool,
    };
};

/// Our engine's name in the conditions of SQLite's corpus.
pub const engine_name = "scratchdb";

/// Stands for the directory of the built test extensions in a record's SQL.
pub const extension_dir_placeholder = "__EXTENSION_DIR__";

pub const Stats = struct {
    files: usize = 0,
    passed: usize = 0,
    failed: usize = 0,
    /// Records waiting per label, indexed like `known_labels`.
    waiting: [known_labels.len]usize = @splat(0),
};

pub const Runner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    engine: Engine,
    /// Failure reports go here.
    out: *std.Io.Writer,
    /// What `__EXTENSION_DIR__` stands for in every record's SQL: the
    /// directory of the built test extensions (`--extension-dir`).
    extension_dir: ?[]const u8 = null,
    /// `sqlite`: run SQLite's corpus as its own runner does (design D11 of
    /// in-memory-tables).
    dialect: parser.Dialect = .scratchdb,
    stats: Stats = .{},

    /// Runs one file's source. `name` is used in reports; `test_dir` is what
    /// `$__TEST_DIR__` stands for when substitution is on.
    pub fn runSource(r: *Runner, name: []const u8, source: []const u8, test_dir: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(r.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        r.stats.files += 1;
        var failure: parser.Failure = .{};
        const records = parser.parseDialect(arena, source, &failure, r.dialect) catch |err| switch (err) {
            error.InvalidFile => {
                r.stats.failed += 1;
                try r.out.print("{s}:{d}: {s}\n", .{ name, failure.line, failure.message });
                return;
            },
            else => |e| return e,
        };
        _ = try r.engine.vtable.reset(r.engine.ctx, arena, null);

        var substitute = false;
        // The data directory of the file's database (`load`), null in memory.
        var data_dir: ?[]const u8 = null;
        for (records) |record| {
            if (!try r.conditionsHold(name, record)) continue;
            switch (record.kind) {
                .halt => break,
                .control_substitution => |on| {
                    substitute = on;
                    continue;
                },
                .load, .restart => {
                    if (record.kind == .load) {
                        data_dir = try std.mem.replaceOwned(u8, arena, record.kind.load, "$__TEST_DIR__", test_dir);
                    }
                    if (try r.engine.vtable.reset(r.engine.ctx, arena, data_dir)) |problem| {
                        r.stats.failed += 1;
                        try r.out.print("{s}:{d}: cannot open the data directory {s}: {s}\n", .{ name, record.line, data_dir.?, problem });
                        // The rest of the file runs in memory.
                        data_dir = null;
                        _ = try r.engine.vtable.reset(r.engine.ctx, arena, null);
                    } else r.stats.passed += 1;
                    continue;
                },
                else => {},
            }
            var sql = if (substitute)
                try std.mem.replaceOwned(u8, arena, record.sql, "$__TEST_DIR__", test_dir)
            else
                record.sql;
            if (std.mem.indexOf(u8, sql, extension_dir_placeholder) != null) {
                const dir = r.extension_dir orelse {
                    r.stats.failed += 1;
                    try r.out.print("{s}:{d}: the record uses {s}, but the runner was given no --extension-dir\n", .{ name, record.line, extension_dir_placeholder });
                    continue;
                };
                sql = try std.mem.replaceOwned(u8, arena, sql, extension_dir_placeholder, dir);
            }
            const outcome = try r.engine.vtable.execute(r.engine.ctx, arena, record.session, sql);
            if (try r.check(arena, record, outcome)) |problem| {
                r.stats.failed += 1;
                try r.out.print("{s}:{d}: {s}\n  SQL: {s}\n", .{ name, record.line, problem, sql });
            } else {
                r.stats.passed += 1;
            }
        }
    }

    /// False if the record must not run now; counts waiting records.
    fn conditionsHold(r: *Runner, name: []const u8, record: parser.Record) !bool {
        if (r.dialect == .sqlite) {
            // Conditions name engines; ours is `scratchdb`.
            for (record.conditions) |condition| {
                if (condition.only_if != std.mem.eql(u8, condition.label, engine_name)) return false;
            }
            return true;
        }
        var runs = true;
        for (record.conditions) |condition| {
            const index = labelIndex(condition.label) orelse {
                r.stats.failed += 1;
                try r.out.print("{s}:{d}: unknown label '{s}'\n", .{ name, record.line, condition.label });
                return false;
            };
            const supported = r.engine.vtable.supports(r.engine.ctx, condition.label);
            if (condition.only_if and !supported) {
                r.stats.waiting[index] += 1;
                runs = false;
            }
            if (!condition.only_if and supported) runs = false;
        }
        return runs;
    }

    /// Returns a description of the mismatch, or null if the record passed.
    fn check(r: *Runner, arena: std.mem.Allocator, record: parser.Record, outcome: Outcome) !?[]const u8 {
        switch (record.kind) {
            .statement_ok => switch (outcome) {
                .rows => return null,
                .failure => |text| return try std.fmt.allocPrint(arena, "expected success, got: {s}", .{text}),
            },
            .expect_error => |pattern| switch (outcome) {
                .rows => return "expected an error, got a result",
                .failure => |text| {
                    if (pattern.len == 0) return null;
                    var re = Regex.compile(r.gpa, pattern) catch |err| switch (err) {
                        error.InvalidPattern => return try std.fmt.allocPrint(arena, "invalid regex: {s}", .{pattern}),
                        else => |e| return e,
                    };
                    defer re.deinit();
                    if (re.search(text)) return null;
                    return try std.fmt.allocPrint(arena, "error does not match {s}\n  got: {s}", .{ pattern, text });
                },
            },
            .query => |q| switch (outcome) {
                .failure => |text| return try std.fmt.allocPrint(arena, "expected rows, got: {s}", .{text}),
                .rows => |result| return switch (r.dialect) {
                    .scratchdb => checkRows(arena, q.types, q.sort, q.expected, result.columns, result.rows),
                    .sqlite => checkSqlite(arena, q.types, q.sort, q.expected, result.columns, result.rows),
                },
            },
            .control_substitution, .halt, .load, .restart => return null,
        }
    }
};

fn labelIndex(label: []const u8) ?usize {
    for (known_labels, 0..) |known, i| {
        if (std.mem.eql(u8, known, label)) return i;
    }
    return null;
}

fn render(cell: Cell) []const u8 {
    const text = cell orelse return "NULL";
    return if (text.len == 0) "(empty)" else text;
}

fn letterMatches(letter: u8, class: ColumnClass) bool {
    return switch (letter) {
        '?' => true,
        'I' => class == .integer,
        'R' => class == .real,
        'T' => class == .text,
        else => false,
    };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn checkRows(
    arena: std.mem.Allocator,
    types: []const u8,
    sort: parser.SortMode,
    expected_lines: []const []const u8,
    columns: []const ColumnClass,
    rows: []const []const Cell,
) !?[]const u8 {
    if (columns.len != types.len) {
        return try std.fmt.allocPrint(arena, "expected {d} columns, got {d}", .{ types.len, columns.len });
    }
    for (types, columns, 0..) |letter, class, i| {
        if (!letterMatches(letter, class)) {
            return try std.fmt.allocPrint(arena, "column {d}: type letter {c} does not match a {s} column", .{ i + 1, letter, @tagName(class) });
        }
    }

    var actual: std.ArrayList([]const u8) = .empty;
    var expected: std.ArrayList([]const u8) = .empty;
    if (sort == .valuesort) {
        for (rows) |row| for (row) |cell| try actual.append(arena, render(cell));
        for (expected_lines) |line| {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            while (it.next()) |value| try expected.append(arena, value);
        }
    } else {
        for (rows) |row| {
            var line: std.ArrayList(u8) = .empty;
            for (row, 0..) |cell, i| {
                if (i > 0) try line.append(arena, ' ');
                try line.appendSlice(arena, render(cell));
            }
            try actual.append(arena, line.items);
        }
        try expected.appendSlice(arena, expected_lines);
    }
    if (sort != .nosort) {
        std.mem.sort([]const u8, actual.items, {}, lessThan);
        std.mem.sort([]const u8, expected.items, {}, lessThan);
    }

    const same = actual.items.len == expected.items.len and for (actual.items, expected.items) |a, e| {
        if (!std.mem.eql(u8, a, e)) break false;
    } else true;
    if (same) return null;
    return try std.fmt.allocPrint(arena, "result differs\n  expected:\n    {s}\n  actual:\n    {s}", .{
        try std.mem.join(arena, "\n    ", expected.items),
        try std.mem.join(arena, "\n    ", actual.items),
    });
}

/// A value as SQLite's reference driver prints it for a type letter
/// (design D11 of in-memory-tables): `I` an integer (numbers truncated
/// toward zero, text by its leading number, booleans 1 and 0), `R` with
/// three decimals, `T` the text; `NULL`, `(empty)`, and `@` for characters
/// outside printable ASCII.
fn sqliteValue(arena: std.mem.Allocator, letter: u8, class: ColumnClass, cell: Cell) ![]const u8 {
    const text = cell orelse return "NULL";
    switch (letter) {
        'I' => {
            if (class == .integer) return text;
            const x = leadingNumber(text);
            if (std.math.isNan(x)) return "0";
            const t = @trunc(std.math.clamp(x, -9.223372036854775e18, 9.223372036854775e18));
            return std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(t))});
        },
        'R' => return std.fmt.allocPrint(arena, "{d:.3}", .{leadingNumber(text)}),
        else => {
            if (text.len == 0) return "(empty)";
            const out = try arena.dupe(u8, text);
            for (out) |*c| {
                if (c.* < 0x20 or c.* > 0x7e) c.* = '@';
            }
            return out;
        },
    }
}

/// The number text starts with, as SQLite converts text to a number: the
/// longest prefix that is one, else 0; `true` and `false` are 1 and 0.
fn leadingNumber(text: []const u8) f64 {
    if (std.mem.eql(u8, text, "true")) return 1;
    if (std.mem.eql(u8, text, "false")) return 0;
    const trimmed = std.mem.trimStart(u8, text, " ");
    var end = trimmed.len;
    while (end > 0) : (end -= 1) {
        return std.fmt.parseFloat(f64, trimmed[0..end]) catch continue;
    }
    return 0;
}

fn rowLess(_: void, a: []const []const u8, b: []const []const u8) bool {
    for (a, b) |x, y| {
        switch (std.mem.order(u8, x, y)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
    return false;
}

/// SQLite's comparison: one value per expected line, in row order after
/// `rowsort` (rows by their values) or `valuesort` (every value); an
/// expected `N values hashing to <md5>` compares the count and the MD5 of
/// the values, each followed by a newline.
fn checkSqlite(
    arena: std.mem.Allocator,
    types: []const u8,
    sort: parser.SortMode,
    expected_lines: []const []const u8,
    columns: []const ColumnClass,
    rows: []const []const Cell,
) !?[]const u8 {
    if (columns.len != types.len) {
        return try std.fmt.allocPrint(arena, "expected {d} columns, got {d}", .{ types.len, columns.len });
    }
    const formatted = try arena.alloc([]const []const u8, rows.len);
    for (rows, formatted) |row, *out| {
        const values = try arena.alloc([]const u8, row.len);
        for (row, values, types, columns) |cell, *v, letter, class| v.* = try sqliteValue(arena, letter, class, cell);
        out.* = values;
    }
    if (sort == .rowsort) std.mem.sort([]const []const u8, formatted, {}, rowLess);
    var values: std.ArrayList([]const u8) = .empty;
    for (formatted) |row| try values.appendSlice(arena, row);
    if (sort == .valuesort) std.mem.sort([]const u8, values.items, {}, lessThan);

    if (expected_lines.len == 1) {
        if (hashLine(expected_lines[0])) |h| {
            var md5 = std.crypto.hash.Md5.init(.{});
            for (values.items) |v| {
                md5.update(v);
                md5.update("\n");
            }
            var digest: [16]u8 = undefined;
            md5.final(&digest);
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (h.count == values.items.len and std.mem.eql(u8, h.md5, &hex)) return null;
            return try std.fmt.allocPrint(arena, "result differs\n  expected: {s}\n  actual: {d} values hashing to {s}", .{ expected_lines[0], values.items.len, &hex });
        }
    }
    const same = values.items.len == expected_lines.len and for (values.items, expected_lines) |a, e| {
        if (!std.mem.eql(u8, a, std.mem.trim(u8, e, " "))) break false;
    } else true;
    if (same) return null;
    return try std.fmt.allocPrint(arena, "result differs\n  expected:\n    {s}\n  actual:\n    {s}", .{
        try std.mem.join(arena, "\n    ", expected_lines),
        try std.mem.join(arena, "\n    ", values.items),
    });
}

/// `N values hashing to <md5>`.
fn hashLine(line: []const u8) ?struct { count: usize, md5: []const u8 } {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const count = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
    if (!std.mem.eql(u8, it.next() orelse "", "values")) return null;
    if (!std.mem.eql(u8, it.next() orelse "", "hashing")) return null;
    if (!std.mem.eql(u8, it.next() orelse "", "to")) return null;
    const md5 = it.next() orelse return null;
    if (md5.len != 32 or it.next() != null) return null;
    return .{ .count = count, .md5 = md5 };
}

/// Writes the summary line and the waiting-per-label report.
pub fn writeSummary(stats: Stats, out: *std.Io.Writer) !void {
    try out.print("slt: {d} files, {d} records passed, {d} failed", .{ stats.files, stats.passed, stats.failed });
    var any = false;
    for (known_labels, stats.waiting) |label, count| {
        if (count == 0) continue;
        try out.print("{s} {s} {d}", .{ if (any) "," else "; waiting:", label, count });
        any = true;
    }
    try out.writeByte('\n');
}

const testing = std.testing;

/// A fake engine: answers SQL text from a fixed table.
const Fake = struct {
    answers: []const struct { sql: []const u8, outcome: Outcome },
    labels: []const []const u8 = &.{},
    resets: usize = 0,
    /// A `reset` with this data directory fails.
    failing_dir: []const u8 = "",
    /// If set, every reset (`reset <dir>`, `reset memory`) and every
    /// executed SQL text, in order, the texts allocated in `log_arena`.
    log: ?*std.ArrayList([]const u8) = null,
    log_arena: std.mem.Allocator = testing.allocator,
    executed: std.ArrayList([]const u8) = .empty,
    /// The session of each executed record, in order.
    sessions: std.ArrayList([]const u8) = .empty,

    fn engine(f: *Fake) Engine {
        return .{ .ctx = f, .vtable = &.{ .reset = reset, .execute = execute, .supports = supports } };
    }
    /// Records each reset as SQL text: `reset <dir>` or `reset memory`.
    fn reset(ctx: *anyopaque, arena: std.mem.Allocator, data_dir: ?[]const u8) anyerror!?[]const u8 {
        _ = arena;
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.resets += 1;
        if (f.log) |log| try log.append(testing.allocator, try std.fmt.allocPrint(f.log_arena, "reset {s}", .{data_dir orelse "memory"}));
        if (data_dir) |d| if (std.mem.eql(u8, d, f.failing_dir)) return "Error [io]: refused";
        return null;
    }
    fn execute(ctx: *anyopaque, arena: std.mem.Allocator, session: []const u8, sql: []const u8) anyerror!Outcome {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        try f.executed.append(testing.allocator, sql);
        try f.sessions.append(testing.allocator, session);
        if (f.log) |log| try log.append(testing.allocator, try f.log_arena.dupe(u8, sql));
        _ = arena;
        for (f.answers) |a| {
            if (std.mem.eql(u8, a.sql, sql)) return a.outcome;
        }
        return .{ .failure = "Error [syntax]: unknown to the fake" };
    }
    fn supports(ctx: *anyopaque, label: []const u8) bool {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        for (f.labels) |l| {
            if (std.mem.eql(u8, l, label)) return true;
        }
        return false;
    }
};

fn runFake(fake: *Fake, source: []const u8, report: *std.Io.Writer.Allocating) !Stats {
    defer fake.executed.deinit(testing.allocator);
    defer fake.sessions.deinit(testing.allocator);
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    try runner.runSource("t.slt", source, "/tmp/slt-x");
    return runner.stats;
}

test "records run in their named sessions, in order" {
    var fake: Fake = .{ .answers = &.{
        .{ .sql = "BEGIN", .outcome = .{ .rows = .{ .columns = &.{}, .rows = &.{} } } },
        .{ .sql = "COMMIT", .outcome = .{ .rows = .{ .columns = &.{}, .rows = &.{} } } },
    } };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    defer fake.executed.deinit(testing.allocator);
    defer fake.sessions.deinit(testing.allocator);
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    try runner.runSource("t.slt",
        \\session a
        \\statement ok
        \\BEGIN
        \\
        \\statement ok
        \\BEGIN
        \\
        \\session b
        \\statement ok
        \\COMMIT
        \\
        \\session a
        \\statement ok
        \\COMMIT
        \\
    , "/tmp/slt-x");
    try testing.expectEqual(4, runner.stats.passed);
    const want = [_][]const u8{ "a", "", "b", "a" };
    try testing.expectEqual(want.len, fake.sessions.items.len);
    for (want, fake.sessions.items) |w, got| try testing.expectEqualStrings(w, got);
}

const one_row: []const []const Cell = &.{&.{ "1", null, "" }};
const one_row_columns: []const ColumnClass = &.{ .integer, .text, .text };

test "rendering, type letters and errors" {
    var fake: Fake = .{ .answers = &.{
        .{ .sql = "SELECT a", .outcome = .{ .rows = .{ .columns = one_row_columns, .rows = one_row } } },
        .{ .sql = "SELEC 1", .outcome = .{ .failure = "Error [syntax]: unexpected SELEC Hint: check spelling" } },
    } };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const stats = try runFake(&fake,
        \\query ITT
        \\SELECT a
        \\----
        \\1 NULL (empty)
        \\
        \\query I??
        \\SELECT a
        \\----
        \\1 NULL (empty)
        \\
        \\statement error Error \[syntax\]: .*Hint: check
        \\SELEC 1
        \\
        \\query error
        \\SELEC 1
        \\
        \\query RTT
        \\SELECT a
        \\----
        \\1 NULL (empty)
        \\
        \\query IT
        \\SELECT a
        \\----
        \\1 NULL
        \\
        \\statement error Error \[binding\]
        \\SELEC 1
        \\
        \\statement ok
        \\SELEC 1
        \\
    , &report);
    try testing.expectEqual(1, fake.resets);
    try testing.expectEqual(4, stats.passed);
    const text = report.written();
    try testing.expectEqual(4, stats.failed);
    try testing.expect(std.mem.indexOf(u8, text, "t.slt:17: column 1: type letter R") != null);
    try testing.expect(std.mem.indexOf(u8, text, "t.slt:22: expected 2 columns, got 3") != null);
    try testing.expect(std.mem.indexOf(u8, text, "t.slt:27: error does not match") != null);
    try testing.expect(std.mem.indexOf(u8, text, "t.slt:30: expected success") != null);
}

test "sort modes" {
    const rows: []const []const Cell = &.{ &.{ "2", "b" }, &.{ "1", "a" } };
    const columns: []const ColumnClass = &.{ .integer, .text };
    var fake: Fake = .{ .answers = &.{
        .{ .sql = "SELECT b", .outcome = .{ .rows = .{ .columns = columns, .rows = rows } } },
    } };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const stats = try runFake(&fake,
        \\query IT rowsort
        \\SELECT b
        \\----
        \\1 a
        \\2 b
        \\
        \\query IT valuesort
        \\SELECT b
        \\----
        \\1 2 a b
        \\
        \\query IT
        \\SELECT b
        \\----
        \\1 a
        \\2 b
        \\
    , &report);
    try testing.expectEqual(2, stats.passed);
    try testing.expectEqual(1, stats.failed);
    try testing.expect(std.mem.indexOf(u8, report.written(), "result differs") != null);
}

test "labels, substitution and halt" {
    const columns: []const ColumnClass = &.{.integer};
    const rows: []const []const Cell = &.{&.{"1"}};
    var fake: Fake = .{
        .labels = &.{"tables"},
        .answers = &.{
            .{ .sql = "COPY x TO '/tmp/slt-x/a'", .outcome = .{ .rows = .{ .columns = columns, .rows = rows } } },
            .{ .sql = "SELECT 1", .outcome = .{ .rows = .{ .columns = columns, .rows = rows } } },
        },
    };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    defer fake.executed.deinit(testing.allocator);
    defer fake.sessions.deinit(testing.allocator);
    try runner.runSource("t.slt",
        \\onlyif tables
        \\statement ok
        \\SELECT 1
        \\
        \\onlyif parquet
        \\onlyif tables
        \\statement ok
        \\SELECT parquet
        \\
        \\onlyif window
        \\statement ok
        \\SELECT window
        \\
        \\skipif tables
        \\statement ok
        \\SELECT skipped
        \\
        \\control substitution on
        \\
        \\statement ok
        \\COPY x TO '$__TEST_DIR__/a'
        \\
        \\onlyif nonsense
        \\statement ok
        \\SELECT 1
        \\
        \\halt
        \\
        \\statement ok
        \\SELECT after_halt
        \\
    , "/tmp/slt-x");
    const stats = runner.stats;
    try testing.expectEqual(2, stats.passed);
    try testing.expectEqual(1, stats.failed);
    try testing.expectEqual(1, stats.waiting[labelIndex("parquet").?]);
    try testing.expectEqual(1, stats.waiting[labelIndex("window").?]);
    try testing.expectEqual(0, stats.waiting[labelIndex("tables").?]);
    try testing.expectEqual(2, fake.executed.items.len);
    try testing.expect(std.mem.indexOf(u8, report.written(), "unknown label 'nonsense'") != null);

    var summary: std.Io.Writer.Allocating = .init(testing.allocator);
    defer summary.deinit();
    try writeSummary(stats, &summary.writer);
    try testing.expectEqualStrings("slt: 1 files, 2 records passed, 1 failed; waiting: parquet 1, window 1\n", summary.written());
}

test "parse errors are failures" {
    var fake: Fake = .{ .answers = &.{} };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const stats = try runFake(&fake, "frobnicate\n", &report);
    try testing.expectEqual(1, stats.failed);
    try testing.expectEqualStrings("t.slt:1: unknown record\n", report.written());
}

test "the extension directory placeholder" {
    const columns: []const ColumnClass = &.{.integer};
    const rows: []const []const Cell = &.{&.{"1"}};
    const source =
        \\statement ok
        \\LOAD '__EXTENSION_DIR__/hello.sdbx'
        \\
        \\statement ok
        \\SELECT 1
        \\
    ;
    var fake: Fake = .{ .answers = &.{
        .{ .sql = "LOAD '/ext/hello.sdbx'", .outcome = .{ .rows = .{ .columns = &.{}, .rows = &.{} } } },
        .{ .sql = "SELECT 1", .outcome = .{ .rows = .{ .columns = columns, .rows = rows } } },
    } };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    {
        var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer, .extension_dir = "/ext" };
        defer fake.executed.deinit(testing.allocator);
        defer fake.sessions.deinit(testing.allocator);
        try runner.runSource("t.slt", source, "/tmp/slt-x");
        // The fake knows only the substituted SQL.
        try testing.expectEqual(2, runner.stats.passed);
        try testing.expectEqual(0, runner.stats.failed);
    }
    // Without a directory, the record fails and is not executed.
    fake.executed = .empty;
    fake.sessions = .empty;
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    defer fake.executed.deinit(testing.allocator);
    defer fake.sessions.deinit(testing.allocator);
    try runner.runSource("t.slt", source, "/tmp/slt-x");
    try testing.expectEqual(1, runner.stats.passed);
    try testing.expectEqual(1, runner.stats.failed);
    try testing.expectEqual(1, fake.executed.items.len);
    try testing.expect(std.mem.indexOf(u8, report.written(), "t.slt:1: the record uses __EXTENSION_DIR__, but the runner was given no --extension-dir") != null);
}

test "load and restart open databases, substituting the test directory" {
    const ok: Outcome = .{ .rows = .{ .columns = &.{}, .rows = &.{} } };
    var log: std.ArrayList([]const u8) = .empty;
    defer log.deinit(testing.allocator);
    var fake: Fake = .{ .answers = &.{
        .{ .sql = "CREATE TABLE t (a INTEGER)", .outcome = ok },
        .{ .sql = "SELECT 1", .outcome = ok },
    }, .failing_dir = "/tmp/slt-x/bad", .log = &log };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    fake.log_arena = arena_state.allocator();
    defer fake.executed.deinit(testing.allocator);
    defer fake.sessions.deinit(testing.allocator);
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    // Substitution is off: `load` substitutes anyway, SQL does not.
    try runner.runSource("t.slt",
        \\restart
        \\
        \\load $__TEST_DIR__/db
        \\
        \\statement ok
        \\CREATE TABLE t (a INTEGER)
        \\
        \\restart
        \\
        \\restart
        \\
        \\load $__TEST_DIR__/bad
        \\
        \\restart
        \\
        \\statement ok
        \\SELECT 1
        \\
    , "/tmp/slt-x");
    const want = [_][]const u8{
        "reset memory",               "reset memory",        "reset /tmp/slt-x/db",
        "CREATE TABLE t (a INTEGER)", "reset /tmp/slt-x/db", "reset /tmp/slt-x/db",
        "reset /tmp/slt-x/bad",       "reset memory",        "reset memory",
        "SELECT 1",
    };
    try testing.expectEqual(want.len, log.items.len);
    for (want, log.items) |w, got| try testing.expectEqualStrings(w, got);
    // The failed load is a failed record; the others pass.
    try testing.expectEqual(1, runner.stats.failed);
    try testing.expectEqual(7, runner.stats.passed);
    try testing.expect(std.mem.indexOf(u8, report.written(), "t.slt:12: cannot open the data directory /tmp/slt-x/bad: Error [io]: refused") != null);
}

fn runSqlite(fake: *Fake, source: []const u8, report: *std.Io.Writer.Allocating) !Stats {
    defer fake.executed.deinit(testing.allocator);
    defer fake.sessions.deinit(testing.allocator);
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer, .dialect = .sqlite };
    try runner.runSource("t.test", source, "/tmp/slt-x");
    return runner.stats;
}

test "sqlite dialect: engine conditions, values per line, letters format, hashes (design D11 of in-memory-tables)" {
    // Rows (1, 3.5), (2, 4.25) of an integer and a decimal column, and a
    // text column with an empty string and a control character.
    const rows: []const []const Cell = &.{ &.{ "1", "3.5" }, &.{ "2", "4.25" } };
    const columns: []const ColumnClass = &.{ .integer, .real };
    const text_rows: []const []const Cell = &.{&.{ "", "a\tb", null, "7.9" }};
    const text_columns: []const ColumnClass = &.{ .text, .text, .text, .real };
    var fake: Fake = .{ .answers = &.{
        .{ .sql = "SELECT a, b FROM t", .outcome = .{ .rows = .{ .columns = columns, .rows = rows } } },
        .{ .sql = "SELECT s", .outcome = .{ .rows = .{ .columns = text_columns, .rows = text_rows } } },
        .{ .sql = "CREATE INDEX i ON t (a)", .outcome = .{ .failure = "Error [syntax]: CREATE INDEX statements are not supported yet" } },
    } };
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const stats = try runSqlite(&fake,
        \\hash-threshold 8
        \\
        \\onlyif mysql
        \\statement ok
        \\never run
        \\
        \\skipif sqlite
        \\query II rowsort label-1
        \\SELECT a, b FROM t
        \\----
        \\1
        \\3
        \\2
        \\4
        \\
        \\skipif scratchdb
        \\statement ok
        \\never run either
        \\
        \\query IR nosort
        \\SELECT a, b FROM t
        \\----
        \\1
        \\3.500
        \\2
        \\4.250
        \\
        \\query II valuesort
        \\SELECT a, b FROM t
        \\----
        \\4 values hashing to 302c28003d487124d97c242de94da856
        \\
        \\query II
        \\SELECT a, b FROM t
        \\----
        \\4 values hashing to 6e17950e04d977be7d60efea4ad221de
        \\
        \\query TTTI
        \\SELECT s
        \\----
        \\(empty)
        \\a@b
        \\NULL
        \\7
        \\
        \\statement ok
        \\CREATE INDEX i ON t (a)
        \\
        \\query II
        \\SELECT a, b FROM t
        \\----
        \\4 values hashing to 302c28003d487124d97c242de94da856
        \\
    , &report);
    try testing.expectEqual(5, stats.passed);
    try testing.expectEqual(2, stats.failed);
    const text = report.written();
    try testing.expect(std.mem.indexOf(u8, text, "t.test:46: expected success") != null);
    try testing.expect(std.mem.indexOf(u8, text, "t.test:49: result differs") != null);
}
