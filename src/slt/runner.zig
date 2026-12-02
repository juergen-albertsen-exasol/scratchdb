//! Runs parsed SQL logic test files against an engine (design D11).
//!
//! The engine is behind a small interface, so the runner is tested with a
//! fake and the real session layer plugs in through `main`. Each file starts
//! with a fresh database. Records with an `onlyif <label>` for a label the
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
        /// Starts a fresh database and session.
        reset: *const fn (ctx: *anyopaque) anyerror!void,
        /// Executes one record's SQL; allocations come from `arena`.
        execute: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, sql: []const u8) anyerror!Outcome,
        /// Labels whose features the engine supports.
        supports: *const fn (ctx: *anyopaque, label: []const u8) bool,
    };
};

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
    stats: Stats = .{},

    /// Runs one file's source. `name` is used in reports; `test_dir` is what
    /// `$__TEST_DIR__` stands for when substitution is on.
    pub fn runSource(r: *Runner, name: []const u8, source: []const u8, test_dir: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(r.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        r.stats.files += 1;
        var failure: parser.Failure = .{};
        const records = parser.parse(arena, source, &failure) catch |err| switch (err) {
            error.InvalidFile => {
                r.stats.failed += 1;
                try r.out.print("{s}:{d}: {s}\n", .{ name, failure.line, failure.message });
                return;
            },
            else => |e| return e,
        };
        try r.engine.vtable.reset(r.engine.ctx);

        var substitute = false;
        for (records) |record| {
            if (!try r.conditionsHold(name, record)) continue;
            switch (record.kind) {
                .halt => break,
                .control_substitution => |on| {
                    substitute = on;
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
            const outcome = try r.engine.vtable.execute(r.engine.ctx, arena, sql);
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
                .rows => |result| return checkRows(arena, q.types, q.sort, q.expected, result.columns, result.rows),
            },
            .control_substitution, .halt => return null,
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
    executed: std.ArrayList([]const u8) = .empty,

    fn engine(f: *Fake) Engine {
        return .{ .ctx = f, .vtable = &.{ .reset = reset, .execute = execute, .supports = supports } };
    }
    fn reset(ctx: *anyopaque) anyerror!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.resets += 1;
    }
    fn execute(ctx: *anyopaque, arena: std.mem.Allocator, sql: []const u8) anyerror!Outcome {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        try f.executed.append(testing.allocator, sql);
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
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    try runner.runSource("t.slt", source, "/tmp/slt-x");
    return runner.stats;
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
        try runner.runSource("t.slt", source, "/tmp/slt-x");
        // The fake knows only the substituted SQL.
        try testing.expectEqual(2, runner.stats.passed);
        try testing.expectEqual(0, runner.stats.failed);
    }
    // Without a directory, the record fails and is not executed.
    fake.executed = .empty;
    var runner: Runner = .{ .gpa = testing.allocator, .io = testing.io, .engine = fake.engine(), .out = &report.writer };
    defer fake.executed.deinit(testing.allocator);
    try runner.runSource("t.slt", source, "/tmp/slt-x");
    try testing.expectEqual(1, runner.stats.passed);
    try testing.expectEqual(1, runner.stats.failed);
    try testing.expectEqual(1, fake.executed.items.len);
    try testing.expect(std.mem.indexOf(u8, report.written(), "t.slt:1: the record uses __EXTENSION_DIR__, but the runner was given no --extension-dir") != null);
}
