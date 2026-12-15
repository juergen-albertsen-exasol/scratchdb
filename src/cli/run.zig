//! `scratchdb` command-line handling (cli-shell spec): `--version`,
//! `--help`, `-c <sql>`, SQL from stdin or the interactive shell,
//! `--format table|csv|json`, `--data-dir <dir>` (or
//! `SCRATCHDB_DATA_DIR`), `--config <file>` (or `SCRATCHDB_CONFIG`, else
//! `<data-dir>/scratchdb.toml`; `openDatabase`), and the subcommand
//! `serve` (`serve.zig`). Exit codes: 0 success, 1 a statement failed or
//! the database could not be opened, 2 a usage error.
const std = @import("std");
const session = @import("../session.zig");
const output = @import("output.zig");
const shell = @import("shell.zig");
const serve = @import("serve.zig");
const types = @import("../types.zig");
const root = @import("../root.zig");

pub const usage =
    \\usage: scratchdb [-c <sql>] [--format table|csv|json] [--data-dir <dir>]
    \\                 [--config <file>]
    \\       scratchdb serve [--listen <list>] [--memory | --data-dir <dir>]
    \\                 [--config <file>]
    \\
    \\Runs SQL given with -c, or read from stdin, and prints each result.
    \\Without -c and with stdin a terminal, an interactive shell starts.
    \\
    \\options:
    \\  -c <sql>          SQL to run; several statements are separated by ;
    \\  --format <f>      output format: table (default), csv or json
    \\  --data-dir <dir>  keep the database in <dir> (created if missing);
    \\                    default: $SCRATCHDB_DATA_DIR, else in memory only
    \\  --config <file>   read settings from the TOML file <file>;
    \\                    default: $SCRATCHDB_CONFIG, else
    \\                    <data-dir>/scratchdb.toml if it exists
    \\  --version         print the version
    \\  --help            print this help
    \\
    \\serve: serves the database over Arrow Flight SQL on 127.0.0.1 until
    \\SIGINT (Ctrl-C) or SIGTERM. It needs --data-dir (or SCRATCHDB_DATA_DIR,
    \\or data_dir in the config file) or --memory.
    \\  --listen <list>   listeners, e.g. flight=0 (a free port) or
    \\                    flight=127.0.0.1:50051; default: $SCRATCHDB_LISTEN,
    \\                    else listen in the config file, else flight=50051
    \\  --memory          hold the database in memory only
    \\The password of the user scratchdb is $SCRATCHDB_PASSWORD, else one
    \\generated at start and printed to stderr.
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
    /// `SCRATCHDB_CONFIG`, set by the binary; empty counts as unset.
    config: ?[]const u8 = null,
    /// `SCRATCHDB_PASSWORD` and `SCRATCHDB_LISTEN` for `serve`; empty
    /// counts as unset.
    password: ?[]const u8 = null,
    listen: ?[]const u8 = null,
    /// For in-process tests of `serve`: how they stop it and learn its
    /// port. Null: signal handlers stop it.
    control: ?*serve.Control = null,
};

/// How the database is opened: the data directory and the config file,
/// each with where it was named.
pub const Start = struct {
    data_dir: ?[]const u8 = null,
    data_dir_source: session.settings.Source = .command_line,
    config: ?[]const u8 = null,
    config_origin: session.config.Origin = .command_line,
};

/// Runs the command line `args` (without the program name) and returns the
/// exit code. Output goes to `io`; the caller flushes.
pub fn run(gpa: std.mem.Allocator, args: []const []const u8, io: Io) !u8 {
    if (args.len > 0 and std.mem.eql(u8, args[0], "serve")) return serve.run(gpa, args[1..], io);
    var command: ?[]const u8 = null;
    var format: output.Format = .table;
    var start: Start = .{};
    if (io.data_dir) |dir| if (dir.len > 0) {
        start.data_dir = dir;
        start.data_dir_source = .environment;
    };
    if (io.config) |file| if (file.len > 0) {
        start.config = file;
        start.config_origin = .environment;
    };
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
            const value = if (std.mem.startsWith(u8, arg, "--data-dir=")) arg["--data-dir=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --data-dir needs a value", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --data-dir needs a value", .{});
            start.data_dir = value;
            start.data_dir_source = .command_line;
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.startsWith(u8, arg, "--config=")) {
            const value = if (std.mem.startsWith(u8, arg, "--config=")) arg["--config=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --config needs a value", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --config needs a value", .{});
            start.config = value;
            start.config_origin = .command_line;
        } else if (std.mem.eql(u8, arg, "--listen") or std.mem.startsWith(u8, arg, "--listen=") or std.mem.eql(u8, arg, "--memory")) {
            const name = if (std.mem.startsWith(u8, arg, "--listen")) "--listen" else "--memory";
            return usageError(io, "option {s} needs the subcommand serve first: scratchdb serve {s} ...", .{ name, name });
        } else if (std.mem.eql(u8, arg, "serve")) {
            return usageError(io, "serve must be the first argument: scratchdb serve [options]", .{});
        } else {
            return usageError(io, "unknown option '{s}'", .{arg});
        }
    }

    var db = session.Database.init(gpa, io.system, io.database);
    defer db.deinit();
    if (!try openDatabase(gpa, &db, start, io.stderr)) return 1;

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

/// Reads the config file and opens `db`'s data directory (cli-shell spec,
/// "Data directory option", "Config file option"; design D3 of
/// config-file): a named file first, whose `data_dir` applies when
/// neither the option nor the variable gave one; else, with a data
/// directory, its `scratchdb.toml` if it exists. On failure, writes the
/// error to `stderr` as a failed statement's and returns false.
pub fn openDatabase(gpa: std.mem.Allocator, db: *session.Database, start: Start, stderr: *std.Io.Writer) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var d: types.Diagnostic = .{ .arena = arena.allocator() };
    open(arena.allocator(), db, start, &d) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Sql => {
            const f: session.Failure = .{ .arena = arena, .category = d.category, .message = d.message, .hint = d.hint };
            try stderr.print("{f}\n", .{&f});
            return false;
        },
    };
    return true;
}

fn open(a: std.mem.Allocator, db: *session.Database, start: Start, d: *types.Diagnostic) error{ Sql, OutOfMemory }!void {
    var data_dir = start.data_dir;
    db.data_dir_source = start.data_dir_source;
    if (start.config) |file| {
        try db.loadConfig(file, start.config_origin, d);
        if (data_dir == null) if (db.config_data_dir) |dir| {
            data_dir = dir;
            db.data_dir_source = .config_file;
        };
    } else if (data_dir) |dir| {
        try db.loadConfig(try std.fs.path.join(a, &.{ dir, session.config.data_dir_file }), .data_dir, d);
    }
    if (data_dir) |dir| try db.openDirectory(dir, d);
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
    return runWithEnvironment(args, stdin, data_dir, null);
}

/// `run` with `SCRATCHDB_DATA_DIR` and `SCRATCHDB_CONFIG` set.
fn runWithEnvironment(args: []const []const u8, stdin: []const u8, data_dir: ?[]const u8, config: ?[]const u8) !Captured {
    var c: Captured = .{ .code = 0, .stdout = .init(testing.allocator), .stderr = .init(testing.allocator) };
    errdefer c.deinit();
    var in: std.Io.Reader = .fixed(stdin);
    c.code = try run(testing.allocator, args, .{ .system = testing.io, .stdin = &in, .stdout = &c.stdout.writer, .stderr = &c.stderr.writer, .data_dir = data_dir, .config = config });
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

// The config file option (cli-shell spec, "Config file option").

/// A temporary directory and paths in it.
const Tmp = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,

    fn init() Tmp {
        return .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
    }

    fn deinit(t: *Tmp) void {
        t.arena_state.deinit();
        t.tmp.cleanup();
    }

    fn path(t: *Tmp, name: []const u8) []const u8 {
        return std.fmt.allocPrint(t.arena_state.allocator(), ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, name }) catch "";
    }

    fn write(t: *Tmp, name: []const u8, text: []const u8) ![]const u8 {
        if (std.fs.path.dirname(name)) |dir| try t.tmp.dir.createDirPath(testing.io, dir);
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = text });
        return t.path(name);
    }

    fn exists(t: *Tmp, name: []const u8) bool {
        t.tmp.dir.access(testing.io, name, .{}) catch return false;
        return true;
    }
};

fn expectOutput(c: *Captured, code: u8, stdout: []const u8) !void {
    if (c.code != code) std.debug.print("stderr: {s}\n", .{c.stderr.written()});
    try testing.expectEqual(code, c.code);
    try testing.expectEqualStrings(stdout, c.stdout.written());
}

test "a named config file, the variable, and the option wins" {
    var t = Tmp.init();
    defer t.deinit();
    const a = try t.write("a.toml", "checkpoint_threshold = \"64MiB\"\n");
    const b = try t.write("b.toml", "checkpoint_threshold = \"2MiB\"\n");
    const query = "SELECT current_setting('checkpoint_threshold') AS t";
    {
        var c = try runWithEnvironment(&.{ "--config", a, "-c", query, "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "t\n64.0 MiB\n");
    }
    {
        var c = try runWithEnvironment(&.{ "-c", query, "--format", "csv" }, "", null, a);
        defer c.deinit();
        try expectOutput(&c, 0, "t\n64.0 MiB\n");
    }
    {
        const option = try std.fmt.allocPrint(t.arena_state.allocator(), "--config={s}", .{b});
        var c = try runWithEnvironment(&.{ option, "-c", query, "--format", "csv" }, "", null, a);
        defer c.deinit();
        try expectOutput(&c, 0, "t\n2.0 MiB\n");
    }
    {
        // An empty variable is unset.
        var c = try runWithEnvironment(&.{ "-c", query, "--format", "csv" }, "", null, "");
        defer c.deinit();
        try expectOutput(&c, 0, "t\n16.0 MiB\n");
    }
}

test "the data directory from a named config file" {
    var t = Tmp.init();
    defer t.deinit();
    const file = try t.write("c.toml", "data_dir = \"db\"\n");
    {
        var c = try runWithEnvironment(&.{ "--config", file, "-c", "CREATE TABLE t AS SELECT 1 AS a" }, "", null, null);
        defer c.deinit();
        try testing.expectEqual(0, c.code);
    }
    try testing.expect(t.exists("db/scratchdb.format"));
    {
        var c = try runWithEnvironment(&.{ "--data-dir", t.path("db"), "-c", "SELECT a FROM t", "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "a\n1\n");
    }
    {
        // The option and the variable win over the file's data_dir.
        var c = try runWithEnvironment(&.{ "--config", file, "-c", "SELECT current_setting('data_dir') LIKE '%/other' AS o", "--format", "csv" }, "", t.path("other"), null);
        defer c.deinit();
        try expectOutput(&c, 0, "o\ntrue\n");
    }
    {
        var c = try runWithEnvironment(&.{ "--config", file, "-c", "SELECT source FROM information_schema.settings WHERE name = 'data_dir'", "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "source\nconfig file\n");
    }
}

test "the data directory's own config file" {
    var t = Tmp.init();
    defer t.deinit();
    _ = try t.write("d/scratchdb.toml", "TimeZone = \"Asia/Tokyo\"\n");
    {
        var c = try runWithEnvironment(&.{ "--data-dir", t.path("d"), "-c", "SELECT current_setting('TimeZone') AS z, current_setting('config_file') LIKE '%/d/scratchdb.toml' AS f", "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "z,f\nAsia/Tokyo,true\n");
    }
    try testing.expect(t.exists("d/scratchdb.format"));
    try testing.expect(t.exists("d/scratchdb.toml"));
    // data_dir there is an error.
    _ = try t.write("e/scratchdb.toml", "data_dir = \"/elsewhere\"\n");
    var c = try runWithEnvironment(&.{ "--data-dir", t.path("e"), "-c", "SELECT 1" }, "", null, null);
    defer c.deinit();
    try expectOutput(&c, 1, "");
    for ([_][]const u8{ "Error [binding]:", "data_dir", "--data-dir" }) |want| try testing.expect(contains(c.stderr.written(), want));
    try testing.expect(!t.exists("e/scratchdb.format"));
}

test "a missing or invalid config file stops startup" {
    var t = Tmp.init();
    defer t.deinit();
    {
        var c = try runWithEnvironment(&.{ "--config", t.path("none.toml"), "--data-dir", t.path("f"), "-c", "SELECT 1" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 1, "");
        try testing.expect(contains(c.stderr.written(), "Error [io]:"));
        try testing.expect(contains(c.stderr.written(), "none.toml"));
        try testing.expect(!t.exists("f"));
    }
    {
        const file = try t.write("b.toml", "# x\n\ncheckpoint_treshold = \"1MiB\"\n");
        var c = try runWithEnvironment(&.{ "--config", file, "--data-dir", t.path("g"), "-c", "SELECT 1" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 1, "");
        for ([_][]const u8{ "Error [binding]:", "b.toml:3:", "unknown setting", "did you mean \"checkpoint_threshold\"?" }) |want| try testing.expect(contains(c.stderr.written(), want));
        try testing.expect(!t.exists("g"));
    }
    for ([_][]const u8{ "--config", "--config=" }) |arg| {
        var c = try runWithEnvironment(&.{arg}, "", null, null);
        defer c.deinit();
        try testing.expectEqual(2, c.code);
        try testing.expect(contains(c.stderr.written(), "--config"));
        try testing.expect(contains(c.stderr.written(), "usage:"));
    }
}

// `serve` on the command line (server spec; cli-shell spec, "Single
// binary").

/// `run` with `args`, expecting `code` and every one of `words` on stderr.
fn expectServeError(args: []const []const u8, code: u8, words: []const []const u8) !void {
    var c = try runCaptured(args, "");
    defer c.deinit();
    if (c.code != code) std.debug.print("{any}: stderr: {s}\n", .{ args, c.stderr.written() });
    try testing.expectEqual(code, c.code);
    for (words) |w| {
        if (!contains(c.stderr.written(), w)) {
            std.debug.print("{any}: no '{s}' in: {s}\n", .{ args, w, c.stderr.written() });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(!contains(c.stderr.written(), "listening on"));
}

test "help names serve and its options" {
    for ([_][]const []const u8{ &.{"--help"}, &.{ "serve", "--help" } }) |args| {
        var c = try runCaptured(args, "");
        defer c.deinit();
        try testing.expectEqual(0, c.code);
        for ([_][]const u8{ "serve", "--listen", "--memory", "SCRATCHDB_PASSWORD", "SCRATCHDB_DATA_DIR", "interactive" }) |word| try testing.expect(contains(c.stdout.written(), word));
    }
}

test "serve: usage errors" {
    try expectServeError(&.{ "serve", "--memory", "--listen" }, 2, &.{ "--listen", "usage:" });
    try expectServeError(&.{ "serve", "--memory", "-c", "SELECT 1" }, 2, &.{ "-c", "usage:" });
    try expectServeError(&.{ "serve", "--memory", "--format", "csv" }, 2, &.{ "--format", "usage:" });
    try expectServeError(&.{ "--listen", "flight=6000", "-c", "SELECT 1" }, 2, &.{ "--listen", "usage:" });
    try expectServeError(&.{ "--memory", "-c", "SELECT 1" }, 2, &.{ "--memory", "usage:" });
    try expectServeError(&.{ "serve", "--memory", "now" }, 2, &.{ "now", "usage:" });
    try expectServeError(&.{"serve"}, 2, &.{ "--data-dir", "--memory" });
    // The listener list.
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=off" }, 2, &.{"at least one"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "pg=5433" }, 2, &.{ "pg", "flight" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0,flight=off" }, 2, &.{"flight"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=70000" }, 2, &.{"flight=70000"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=abc" }, 2, &.{"flight=abc"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0," }, 2, &.{});
    try expectServeError(&.{ "serve", "--memory", "--listen", "" }, 2, &.{});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0.0.0.0:50051" }, 2, &.{"127.0.0.1"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=localhost:0" }, 2, &.{"127.0.0.1"});
}

test "serve: --memory with --data-dir, and a fault in the config key listen" {
    var t = Tmp.init();
    defer t.deinit();
    try expectServeError(&.{ "serve", "--memory", "--data-dir", t.path("db") }, 2, &.{ "--memory", "--data-dir" });
    try testing.expect(!t.exists("db"));
    const config = try t.write("s.toml", "\n\nlisten = \"pg=1\"\n");
    const at = try std.fmt.allocPrint(t.arena_state.allocator(), "{s}:3:", .{config});
    try expectServeError(&.{ "serve", "--memory", "--config", config }, 1, &.{at});
}
