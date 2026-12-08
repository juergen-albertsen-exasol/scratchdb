//! `scratchdb` command-line handling (cli-shell spec): `--version`,
//! `--help`, `-c <sql>`, SQL from stdin or the interactive shell,
//! `--format table|csv|json`, `--data-dir <dir>` (or
//! `SCRATCHDB_DATA_DIR`; `openDatabase`). Exit codes: 0 success, 1 a statement failed,
//! 2 a usage error.
const std = @import("std");
const session = @import("../session.zig");
const output = @import("output.zig");
const shell = @import("shell.zig");
const types = @import("../types.zig");
const root = @import("../root.zig");

pub const usage =
    \\usage: scratchdb [-c <sql>] [--format table|csv|json] [--data-dir <dir>]
    \\
    \\Runs SQL given with -c, or read from stdin, and prints each result.
    \\Without -c and with stdin a terminal, an interactive shell starts.
    \\
    \\options:
    \\  -c <sql>          SQL to run; several statements are separated by ;
    \\  --format <f>      output format: table (default), csv or json
    \\  --data-dir <dir>  keep the database in <dir> (created if missing);
    \\                    default: $SCRATCHDB_DATA_DIR, else in memory only
    \\  --version         print the version
    \\  --help            print this help
    \\
;

pub const Io = struct {
    /// File access for the database (Parquet files in `FROM`).
    system: std.Io,
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    /// Set by the caller when stdin is a terminal: the lines the
    /// interactive shell reads. Without it, stdin is read as a script.
    lines: ?shell.LineSource = null,
    /// How the database is opened: the binary passes the operating
    /// system's zone and zoneinfo directory (`session.local_zone`).
    database: session.Database.Options = .{},
    /// `SCRATCHDB_DATA_DIR`, set by the binary; empty counts as unset.
    data_dir: ?[]const u8 = null,
};

/// Runs the command line `args` (without the program name) and returns the
/// exit code. Output goes to `io`; the caller flushes.
pub fn run(gpa: std.mem.Allocator, args: []const []const u8, io: Io) !u8 {
    var command: ?[]const u8 = null;
    var format: output.Format = .table;
    var data_dir: ?[]const u8 = if (io.data_dir) |dir| (if (dir.len == 0) null else dir) else null;
    // Where the directory came from, for `information_schema.settings`.
    var from_environment = data_dir != null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--version")) {
            try io.stdout.print("scratchdb {s}\n", .{root.version});
            return 0;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try io.stdout.writeAll(usage);
            return 0;
        } else if (std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i == args.len) return usageError(io, "option -c needs a value", .{});
            command = args[i];
        } else if (std.mem.eql(u8, arg, "--format") or std.mem.startsWith(u8, arg, "--format=")) {
            const value = if (std.mem.startsWith(u8, arg, "--format=")) arg["--format=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --format needs a value", .{});
                break :blk args[i];
            };
            format = std.meta.stringToEnum(output.Format, value) orelse
                return usageError(io, "unknown format '{s}' (use table, csv or json)", .{value});
        } else if (std.mem.eql(u8, arg, "--data-dir") or std.mem.startsWith(u8, arg, "--data-dir=")) {
            from_environment = false;
            data_dir = if (std.mem.startsWith(u8, arg, "--data-dir=")) arg["--data-dir=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --data-dir needs a value", .{});
                break :blk args[i];
            };
            if (data_dir.?.len == 0) return usageError(io, "option --data-dir needs a value", .{});
        } else {
            return usageError(io, "unknown option '{s}'", .{arg});
        }
    }

    var db = session.Database.init(gpa, io.system, io.database);
    defer db.deinit();
    if (from_environment) db.data_dir_source = .environment;
    if (!try openDatabase(gpa, &db, data_dir, io.stderr)) return 1;

    if (command == null) {
        if (io.lines) |lines| return shell.run(gpa, &db, lines, format, io.stdout, io.stderr);
    }

    var script_owned: ?[]u8 = null;
    defer if (script_owned) |s| gpa.free(s);
    const script = command orelse blk: {
        script_owned = io.stdin.allocRemaining(gpa, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try io.stderr.writeAll("scratchdb: cannot read stdin\n");
                return 1;
            },
        };
        break :blk script_owned.?;
    };
    return runScript(gpa, &db, script, format, io);
}

/// Opens `db`'s data directory when `data_dir` names one (cli-shell spec,
/// "Data directory option"). On failure, writes the error to `stderr` as a
/// failed statement's and returns false.
pub fn openDatabase(gpa: std.mem.Allocator, db: *session.Database, data_dir: ?[]const u8, stderr: *std.Io.Writer) !bool {
    const path = data_dir orelse return true;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    db.openDirectory(path, &d) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Sql => {
            const f: session.Failure = .{ .arena = arena, .category = d.category, .message = d.message, .hint = d.hint };
            try stderr.print("{f}\n", .{&f});
            return false;
        },
    };
    return true;
}

fn usageError(io: Io, comptime fmt: []const u8, args: anytype) !u8 {
    try io.stderr.print("scratchdb: " ++ fmt ++ "\n\n", args);
    try io.stderr.writeAll(usage);
    return 2;
}

/// Runs the statements of `script` in order; stops at the first failure.
pub fn runScript(gpa: std.mem.Allocator, db: *session.Database, script: []const u8, format: output.Format, io: Io) !u8 {
    var s = db.session();
    defer s.deinit();
    const statements = try session.splitScript(gpa, script);
    defer gpa.free(statements);
    // A blank line between printed results; LOAD prints nothing.
    var printed = false;
    for (statements) |statement| {
        var outcome = try s.execute(statement.text(script));
        defer outcome.deinit();
        switch (outcome) {
            .failure => |*f| {
                try io.stderr.print("{f}\n", .{f});
                return 1;
            },
            .result => |*r| {
                if (!output.prints(r)) continue;
                if (printed) try io.stdout.writeByte('\n');
                try output.write(gpa, io.stdout, r, format);
                printed = true;
            },
        }
    }
    return 0;
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

const Captured = struct {
    code: u8,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn deinit(c: *Captured) void {
        c.stdout.deinit();
        c.stderr.deinit();
    }
};

fn runCaptured(args: []const []const u8, stdin: []const u8) !Captured {
    return runWithDataDir(args, stdin, null);
}

/// `run` with `SCRATCHDB_DATA_DIR` set to `data_dir`.
fn runWithDataDir(args: []const []const u8, stdin: []const u8, data_dir: ?[]const u8) !Captured {
    var c: Captured = .{ .code = 0, .stdout = .init(testing.allocator), .stderr = .init(testing.allocator) };
    errdefer c.deinit();
    var in: std.Io.Reader = .fixed(stdin);
    c.code = try run(testing.allocator, args, .{ .system = testing.io, .stdin = &in, .stdout = &c.stdout.writer, .stderr = &c.stderr.writer, .data_dir = data_dir });
    return c;
}

fn expectRun(args: []const []const u8, stdin: []const u8, code: u8, stdout: []const u8) !void {
    var c = try runCaptured(args, stdin);
    defer c.deinit();
    if (c.code != code) std.debug.print("stderr: {s}\n", .{c.stderr.written()});
    try testing.expectEqual(code, c.code);
    try testing.expectEqualStrings(stdout, c.stdout.written());
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "version and help" {
    try expectRun(&.{"--version"}, "", 0, "scratchdb " ++ root.version ++ "\n");
    var c = try runCaptured(&.{"--help"}, "");
    defer c.deinit();
    try testing.expectEqual(0, c.code);
    for ([_][]const u8{ "-c", "--format", "table", "csv", "json", "--data-dir", "SCRATCHDB_DATA_DIR", "interactive" }) |word| try testing.expect(contains(c.stdout.written(), word));
}

test "usage errors exit with 2" {
    var c = try runCaptured(&.{"--no-such-flag"}, "");
    defer c.deinit();
    try testing.expectEqual(2, c.code);
    try testing.expect(contains(c.stderr.written(), "--no-such-flag"));
    try testing.expect(contains(c.stderr.written(), "usage:"));

    var f = try runCaptured(&.{ "-c", "SELECT 1", "--format", "xml" }, "");
    defer f.deinit();
    try testing.expectEqual(2, f.code);
    try testing.expect(contains(f.stderr.written(), "xml"));
    try testing.expectEqualStrings("", f.stdout.written());

    var m = try runCaptured(&.{"-c"}, "");
    defer m.deinit();
    try testing.expectEqual(2, m.code);

    var dd = try runCaptured(&.{"--data-dir"}, "");
    defer dd.deinit();
    try testing.expectEqual(2, dd.code);
    try testing.expect(contains(dd.stderr.written(), "--data-dir"));
    try testing.expect(contains(dd.stderr.written(), "usage:"));
}

test "statements from -c and stdin" {
    try expectRun(&.{ "-c", "SELECT 1 AS a", "--format", "csv" }, "", 0, "a\n1\n");
    try expectRun(&.{ "-c", "SELECT 1 AS a; SELECT 2 AS b", "--format", "csv" }, "", 0, "a\n1\n\nb\n2\n");
    try expectRun(&.{ "-c", "SELECT 'x;y' AS s; -- a; comment", "--format", "csv" }, "", 0, "s\nx;y\n");
    try expectRun(&.{ "--format", "csv" }, "SELECT 1 AS a;", 0, "a\n1\n");
    try expectRun(&.{"--format=csv"}, "SELECT 1 AS a;\n", 0, "a\n1\n");
    try expectRun(&.{}, "", 0, "");
}

test "an error stops execution" {
    var c = try runCaptured(&.{ "-c", "SELECT 1 AS a; SELEC 2; SELECT 3 AS c", "--format", "csv" }, "");
    defer c.deinit();
    try testing.expectEqual(1, c.code);
    try testing.expectEqualStrings("a\n1\n", c.stdout.written());
    try testing.expect(contains(c.stderr.written(), "Error [syntax]:"));
}

test "table output" {
    try expectRun(&.{ "-c", "SELECT 10 AS a, 'x' AS name, NULL AS b" }, "", 0,
        \\+----+------+------+
        \\|  a | name | b    |
        \\+----+------+------+
        \\| 10 | x    | NULL |
        \\+----+------+------+
        \\
    );
    try expectRun(&.{ "-c", "SELECT 1 AS x WHERE false" }, "", 0,
        \\+---+
        \\| x |
        \\+---+
        \\+---+
        \\
    );
    // Widths count code points, not bytes.
    try expectRun(&.{ "-c", "SELECT 'héllo' AS s" }, "", 0,
        \\+-------+
        \\| s     |
        \\+-------+
        \\| héllo |
        \\+-------+
        \\
    );
}

test "CSV output" {
    try expectRun(&.{ "-c", "SELECT 'x,y' AS s, CAST(NULL AS INTEGER) AS n, '' AS e, 'say \"hi\"' AS q", "--format", "csv" }, "", 0, "s,n,e,q\n\"x,y\",,\"\",\"say \"\"hi\"\"\"\n");
    try expectRun(&.{ "-c", "SELECT ' padded' AS p, 7 / 2 AS d, true AS b", "--format", "csv" }, "", 0, "p,d,b\n\" padded\",3.500000,true\n");
}

test "Dates in table and JSON output" {
    try expectRun(&.{ "-c", "SELECT DATE '2024-01-05' AS d, 1 AS n" }, "", 0,
        \\+------------+---+
        \\| d          | n |
        \\+------------+---+
        \\| 2024-01-05 | 1 |
        \\+------------+---+
        \\
    );
    try expectRun(&.{ "-c", "SELECT DATE '2024-01-05' AS d, INTERVAL '1 day' AS i, TIMESTAMP '2024-01-05 10:00' AS ts, TIME '10:00:01.5' AS t", "--format", "json" }, "", 0, "[{\"d\":\"2024-01-05\",\"i\":\"1 day\",\"ts\":\"2024-01-05 10:00:00\",\"t\":\"10:00:01.5\"}]\n");
}

test "JSON output" {
    try expectRun(&.{ "-c", "SELECT x AS id, y AS amount, z AS ok FROM (VALUES (1, 1.50, true), (2, NULL, false)) AS t(x, y, z)", "--format", "json" }, "", 0, "[{\"id\":1,\"amount\":1.50,\"ok\":true},{\"id\":2,\"amount\":null,\"ok\":false}]\n");
    try expectRun(&.{ "-c", "SELECT 1 AS x WHERE false", "--format", "json" }, "", 0, "[]\n");
    try expectRun(&.{ "-c", "SELECT 'a\"b' AS \"k\"\"\", CAST(1e16 AS DOUBLE) AS d", "--format", "json" }, "", 0, "[{\"k\\\"\":\"a\\\"b\",\"d\":1e+16}]\n");
}

test "error output with category and hint" {
    var c = try runCaptured(&.{ "-c", "SELECT foo" }, "");
    defer c.deinit();
    try testing.expectEqual(1, c.code);
    try testing.expect(contains(c.stderr.written(), "Error [binding]:"));
    try testing.expect(contains(c.stderr.written(), "foo"));

    var h = try runCaptured(&.{ "-c", "SELECT 1 / 0" }, "");
    defer h.deinit();
    try testing.expectEqual(1, h.code);
    const err = h.stderr.written();
    try testing.expect(contains(err, "Error [execution]:"));
    try testing.expect(contains(err, "division by zero"));
    try testing.expect(contains(err, "\nHint: "));
    try testing.expect(contains(err, "NULLIF"));
}

test "same result through the library and the CLI" {
    var db = session.Database.init(testing.allocator, testing.io, .{});
    defer db.deinit();
    var s = db.session();
    defer s.deinit();
    var outcome = try s.execute("SELECT 1 + 2 AS three");
    defer outcome.deinit();
    const r = &outcome.result;
    try testing.expectEqualStrings("three", r.columns[0].name);
    var it = r.rows();
    try testing.expect(it.next());
    try testing.expectEqual(session.Result.Rows.value(&it, 0), @import("../types.zig").Value{ .int = 3 });
    try expectRun(&.{ "-c", "SELECT 1 + 2 AS three", "--format", "csv" }, "", 0, "three\n3\n");
}

test "timestamps with time zone in every format" {
    // cli-shell spec, "Timestamps with time zone in output": JSON and CSV
    // output (the zone each statement ran in), table output (left-aligned).
    try expectRun(&.{ "--format", "json", "-c", "SET TimeZone = 'Asia/Tokyo'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t, CAST(NULL AS TIMESTAMPTZ) AS n" }, "", 0, "[{\"t\":\"2024-07-01 21:00:00+09\",\"n\":null}]\n");
    try expectRun(&.{ "--format", "csv", "-c", "SET TimeZone = 'Asia/Kolkata'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t" }, "", 0, "t\n2024-07-01 17:30:00+05:30\n");
    try expectRun(&.{ "-c", "SET TimeZone = 'UTC'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t, 1 AS n" }, "", 0,
        \\+------------------------+---+
        \\| t                      | n |
        \\+------------------------+---+
        \\| 2024-07-01 12:00:00+00 | 1 |
        \\+------------------------+---+
        \\
    );
    // A result keeps the zone it was computed in: two statements, two zones.
    try expectRun(&.{ "--format", "csv", "-c", "SET TimeZone = 'Asia/Tokyo'; SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AS t; SET TimeZone = 'UTC'; SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AS t" }, "", 0, "t\n2024-07-01 21:00:00+09\n\nt\n2024-07-01 12:00:00+00\n");
}

test "Binary strings and lists in table output" {
    try expectRun(&.{ "-c", "SELECT X'AB01' AS b, i FROM 'testdata/lists.parquet' WHERE n = 1" }, "", 0,
        \\+--------+-----------+
        \\| b      | i         |
        \\+--------+-----------+
        \\| \xab01 | [1, 2, 3] |
        \\+--------+-----------+
        \\
    );
}

test "Binary strings and lists in CSV output" {
    try expectRun(&.{ "--format", "csv", "-c", "SELECT X'AB01' AS b, i, r FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 3 ORDER BY n" }, "", 0, "b,i,r\n\\xab01,\"[1, 2, 3]\",[1]\n\\xab01,,\"[2, 3]\"\n");
}

test "Binary strings and lists in JSON output" {
    try expectRun(&.{ "--format", "json", "-c", "SELECT i, s, nn, d, bb FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 3 ORDER BY n" }, "", 0, "[{\"i\":[1,2,3],\"s\":[\"a\",\"b c\"],\"nn\":[[1],[2,3]],\"d\":[\"2024-01-15\",\"2024-02-29\"],\"bb\":[\"\\\\xab\",\"\\\\x\"]},{\"i\":null,\"s\":null,\"nn\":null,\"d\":null,\"bb\":null}]\n");
    try expectRun(&.{ "--format", "json", "-c", "SELECT X'0A' AS b, s FROM 'testdata/lists.parquet' WHERE n = 4" }, "", 0, "[{\"b\":\"\\\\x0a\",\"s\":[null,\"it's\",\"\"]}]\n");
}

test "-c with a terminal on stdin runs no shell" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var in: std.Io.Reader = .fixed("");
    var sc: shell.Script = .{ .reads = &.{.{ .line = "SELECT 2 AS b;" }}, .out = &out.writer };
    const io: Io = .{ .system = testing.io, .stdin = &in, .stdout = &out.writer, .stderr = &err.writer, .lines = sc.source() };
    try testing.expectEqual(0, try run(testing.allocator, &.{ "-c", "SELECT 1 AS a", "--format", "csv" }, io));
    try testing.expectEqualStrings("a\n1\n", out.written());
    try testing.expectEqual(0, sc.next);

    // Without -c, the same terminal starts the shell.
    out.clearRetainingCapacity();
    try testing.expectEqual(0, try run(testing.allocator, &.{ "--format", "csv" }, io));
    try testing.expect(std.mem.endsWith(u8, out.written(), "scratchdb> b\n2\n\nscratchdb> "));
}

test "the data directory option wins over the variable (cli-shell spec, Data directory option)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [2][128]u8 = undefined;
    const db = try std.fmt.bufPrint(&buf[0], ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    const other = try std.fmt.bufPrint(&buf[1], ".zig-cache/tmp/{s}/other", .{tmp.sub_path});
    {
        var c = try runWithDataDir(&.{ "-c", "CREATE TABLE t AS SELECT 42 AS a", "--data-dir", db }, "", null);
        defer c.deinit();
        try testing.expectEqual(0, c.code);
    }
    {
        var c = try runWithDataDir(&.{ "--data-dir", db, "--format", "csv" }, "SELECT a FROM t;", other);
        defer c.deinit();
        try testing.expectEqual(0, c.code);
        try testing.expectEqualStrings("a\n42\n", c.stdout.written());
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "other", .{}));
    // The variable alone; an empty one is unset.
    {
        var c = try runWithDataDir(&.{ "-c", "SELECT a FROM t", "--format", "csv" }, "", db);
        defer c.deinit();
        try testing.expectEqualStrings("a\n42\n", c.stdout.written());
    }
    {
        var c = try runWithDataDir(&.{ "-c", "SELECT current_setting('data_dir') IS NULL AS mem", "--format", "csv" }, "", "");
        defer c.deinit();
        try testing.expectEqualStrings("mem\ntrue\n", c.stdout.written());
    }
}
