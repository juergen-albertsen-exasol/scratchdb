//! `scratchdb` command-line handling (cli-shell spec): `--version`,
//! `--help`, `-c <sql>`, SQL from stdin or the interactive shell,
//! `--format table|csv|json`, `--data-dir <dir>` (or
//! `SCRATCHDB_DATA_DIR`), `--config <file>` (or `SCRATCHDB_CONFIG`, else
//! `<data-dir>/scratchdb.toml`; `openDatabase`), `--connect <uri>` and
//! `--password` (client mode: the statements run on a server through
//! `server.Client`; change cli-client-mode), and the subcommand `serve`
//! (`serve.zig`). Exit codes: 0 success, 1 a statement failed or the
//! database (or server) could not be opened (reached), 2 a usage error.
const std = @import("std");
const session = @import("../session.zig");
const output = @import("output.zig");
const shell = @import("shell.zig");
const editor = @import("editor.zig");
const serve = @import("serve.zig");
const types = @import("../types.zig");
const root = @import("../root.zig");
const server = @import("../server.zig");

pub const usage =
    \\usage: scratchdb [-c <sql>] [--format table|csv|json] [--data-dir <dir>]
    \\                 [--config <file>]
    \\       scratchdb --connect <uri> [--user <name>] [--password <pw>]
    \\                 [--tls-ca <file>] [-c <sql>] [--format table|csv|json]
    \\       scratchdb serve [--listen <list>] [--memory | --data-dir <dir>]
    \\                 [--config <file>] [--tls-cert <file> --tls-key <file>]
    \\                 [--allow-plaintext]
    \\
    \\Runs SQL given with -c, or read from stdin, and prints each result.
    \\Without -c and with stdin a terminal, an interactive shell starts; it
    \\keeps its history in ~/.scratchdb/history, or in $SCRATCHDB_HISTORY
    \\(empty: no history file).
    \\
    \\options:
    \\  -c <sql>          SQL to run; several statements are separated by ;
    \\  --format <f>      output format: table (default), csv or json
    \\  --data-dir <dir>  keep the database in <dir> (created if missing);
    \\                    default: $SCRATCHDB_DATA_DIR, else in memory only;
    \\                    :memory: means in memory only, also in the
    \\                    variable and in data_dir of the config file
    \\  --config <file>   read settings from the TOML file <file>;
    \\                    default: $SCRATCHDB_CONFIG, else
    \\                    <data-dir>/scratchdb.toml if it exists
    \\  --connect <uri>   run the SQL on a running scratchdb serve instead,
    \\                    e.g. grpc://127.0.0.1:50051 or grpc+tls://... (the
    \\                    address serve prints); host:port alone works too
    \\  --tls-ca <file>   with grpc+tls://, trust the PEM certificates in
    \\                    <file>; default: $SCRATCHDB_TLS_CA, else the
    \\                    system's trusted roots
    \\  --user <name>     the user to sign in as on that server; default:
    \\                    $SCRATCHDB_USER, else scratchdb
    \\  --password <pw>   that user's password; default: $SCRATCHDB_PASSWORD,
    \\                    else asked for when stdin is a terminal
    \\  --version         print the version
    \\  --help            print this help
    \\
    \\serve: serves the database over Arrow Flight SQL (on 127.0.0.1 unless
    \\--listen says otherwise) until SIGINT (Ctrl-C) or SIGTERM. It needs
    \\--data-dir (or SCRATCHDB_DATA_DIR, or data_dir in the config file) or
    \\--memory.
    \\  --listen <list>   listeners, comma-separated, e.g. flight=0 (a free
    \\                    port), flight=0.0.0.0:50051 (every IPv4 address),
    \\                    flight=[::]:50051 (every IPv6 address); default:
    \\                    $SCRATCHDB_LISTEN, else listen in the config file,
    \\                    else flight=127.0.0.1:50051
    \\  --memory          hold the database in memory only (as --data-dir
    \\                    :memory: does)
    \\  --tls-cert <file> speak TLS with the PEM certificate chain in <file>;
    \\                    default: $SCRATCHDB_TLS_CERT, else tls_cert in the
    \\                    config file, else no TLS
    \\  --tls-key <file>  the private key of that certificate (PKCS #8 or
    \\                    SEC 1 PEM); default: $SCRATCHDB_TLS_KEY, else
    \\                    tls_key in the config file
    \\  --allow-plaintext listen beyond localhost without TLS (passwords
    \\                    travel in clear text), for a trusted network or
    \\                    a TLS proxy in front; default:
    \\                    $SCRATCHDB_ALLOW_PLAINTEXT, else allow_plaintext in
    \\                    the config file; without it, a listener beyond
    \\                    localhost needs --tls-cert and --tls-key
    \\On a database without users (a new data directory, or --memory), serve
    \\creates the user scratchdb with the password $SCRATCHDB_PASSWORD, else
    \\one generated and printed to stderr; users are kept with the data
    \\directory and managed with CREATE USER, ALTER USER and DROP USER.
    \\
;

/// The name of an option only `serve` takes, if `arg` is one.
fn serveOnly(arg: []const u8) ?[]const u8 {
    for ([_][]const u8{ "--listen", "--tls-cert", "--tls-key" }) |name| {
        if (std.mem.eql(u8, arg, name)) return name;
        if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') return name;
    }
    if (std.mem.eql(u8, arg, "--memory")) return "--memory";
    if (std.mem.eql(u8, arg, "--allow-plaintext") or std.mem.startsWith(u8, arg, "--allow-plaintext=")) return "--allow-plaintext";
    return null;
}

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
    /// `SCRATCHDB_USER` for `--connect` (change users-and-sign-in); empty
    /// counts as unset.
    user: ?[]const u8 = null,
    /// `SCRATCHDB_TLS_CERT` and `SCRATCHDB_TLS_KEY` for `serve`, and
    /// `SCRATCHDB_TLS_CA` for `--connect` (change tls-serve); empty counts
    /// as unset.
    tls_cert: ?[]const u8 = null,
    tls_key: ?[]const u8 = null,
    tls_ca: ?[]const u8 = null,
    /// `SCRATCHDB_ALLOW_PLAINTEXT` for `serve` (change
    /// listen-beyond-localhost); empty counts as unset.
    allow_plaintext: ?[]const u8 = null,
    /// For in-process tests of `serve`: how they stop it and learn its
    /// port. Null: signal handlers stop it.
    control: ?*serve.Control = null,
    /// Set by the caller when stdin is a terminal: reads a password
    /// without echo (`--connect` without `--password` or
    /// `SCRATCHDB_PASSWORD`; design D7 of cli-client-mode).
    secret: ?SecretSource = null,
};

pub const SecretSource = shell.SecretSource;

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
    var connect: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    var user: ?[]const u8 = null;
    var tls_ca: ?[]const u8 = null;
    // Named on the command line (not by a variable): refused with --connect.
    var local_option: ?[]const u8 = null;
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
            local_option = "--data-dir";
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.startsWith(u8, arg, "--config=")) {
            const value = if (std.mem.startsWith(u8, arg, "--config=")) arg["--config=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --config needs a value", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --config needs a value", .{});
            start.config = value;
            start.config_origin = .command_line;
            local_option = "--config";
        } else if (std.mem.eql(u8, arg, "--tls-ca") or std.mem.startsWith(u8, arg, "--tls-ca=")) {
            const value = if (std.mem.startsWith(u8, arg, "--tls-ca=")) arg["--tls-ca=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --tls-ca needs a value: a PEM file of trusted certificates", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --tls-ca needs a value: a PEM file of trusted certificates", .{});
            tls_ca = value;
        } else if (std.mem.eql(u8, arg, "--connect") or std.mem.startsWith(u8, arg, "--connect=")) {
            const value = if (std.mem.startsWith(u8, arg, "--connect=")) arg["--connect=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --connect needs a value: the server's address, e.g. grpc://127.0.0.1:50051", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --connect needs a value: the server's address, e.g. grpc://127.0.0.1:50051", .{});
            connect = value;
        } else if (std.mem.eql(u8, arg, "--password") or std.mem.startsWith(u8, arg, "--password=")) {
            const value = if (std.mem.startsWith(u8, arg, "--password=")) arg["--password=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --password needs a value", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --password needs a value", .{});
            password = value;
        } else if (std.mem.eql(u8, arg, "--user") or std.mem.startsWith(u8, arg, "--user=")) {
            const value = if (std.mem.startsWith(u8, arg, "--user=")) arg["--user=".len..] else blk: {
                i += 1;
                if (i == args.len) return usageError(io, "option --user needs a value: the user to sign in as", .{});
                break :blk args[i];
            };
            if (value.len == 0) return usageError(io, "option --user needs a value: the user to sign in as", .{});
            user = value;
        } else if (serveOnly(arg)) |name| {
            return usageError(io, "option {s} needs the subcommand serve first: scratchdb serve {s} ...", .{ name, name });
        } else if (std.mem.eql(u8, arg, "serve")) {
            return usageError(io, "serve must be the first argument: scratchdb serve [options]", .{});
        } else {
            return usageError(io, "unknown option '{s}'", .{arg});
        }
    }

    if (connect) |uri| {
        if (local_option) |name| return usageError(io, "option {s} cannot be used with --connect: the server opens its own database", .{name});
        return runClient(gpa, uri, user, password, tls_ca, command, format, io);
    }
    if (tls_ca != null) return usageError(io, "option --tls-ca needs --connect grpc+tls://<host>:<port>: it is the trusted roots of a server's certificate", .{});
    if (password != null) return usageError(io, "option --password needs --connect <uri>: it is the password of a server", .{});
    if (user != null) return usageError(io, "option --user needs --connect <uri>: it is the user to sign in as on a server", .{});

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

/// Client mode (cli-shell spec, "Client mode" and "Password in client
/// mode"): `-c`, stdin or the shell run on the server at `uri`.
fn runClient(gpa: std.mem.Allocator, uri: []const u8, option_user: ?[]const u8, option_password: ?[]const u8, option_ca: ?[]const u8, command: ?[]const u8, format: output.Format, io: Io) !u8 {
    const address = switch (server.client.Address.parse(uri)) {
        .ok => |a| a,
        .problem => |p| {
            try io.stderr.writeAll("scratchdb: option --connect: ");
            try p.describe(io.stderr, uri);
            try io.stderr.writeAll("\n\n");
            try io.stderr.writeAll(usage);
            return 2;
        },
    };
    if (option_ca != null and !address.tls) return usageError(io, "option --tls-ca needs a grpc+tls:// address: '{s}' does not use TLS", .{uri});
    // The variable counts only for TLS (and empty as unset).
    const env_ca: ?[]const u8 = if (io.tls_ca) |p| (if (p.len > 0) p else null) else null;
    const ca: ?[]const u8 = if (address.tls) option_ca orelse env_ca else null;
    const env_user: ?[]const u8 = if (io.user) |u| (if (u.len > 0) u else null) else null;
    const user = option_user orelse env_user orelse server.client.default_user;
    const env_password: ?[]const u8 = if (io.password) |p| (if (p.len > 0) p else null) else null;
    const password = option_password orelse env_password orelse blk: {
        const secret = io.secret orelse return usageError(io, "--connect needs the server's password: give --password <pw> or set SCRATCHDB_PASSWORD", .{});
        const prompt = try std.fmt.allocPrint(gpa, "Password for {s} at {f}: ", .{ user, address });
        defer gpa.free(prompt);
        const line = (try secret.read(prompt)) orelse return usageError(io, "--connect needs the server's password: give --password <pw> or set SCRATCHDB_PASSWORD", .{});
        break :blk line;
    };
    var client = switch (try server.Client.connect(gpa, io.system, address, user, password, io.database.zoneinfo_dir, ca)) {
        .client => |c| c,
        .failure => |failure| {
            var f = failure;
            defer f.deinit();
            try io.stderr.print("{f}\n", .{&f});
            return 1;
        },
    };
    defer client.close();
    const runner: shell.Runner = .{ .ctx = client, .executeFn = executeRemote };
    if (command == null) {
        if (io.lines) |lines| return shell.runWith(gpa, runner, client.uri, lines, format, io.stdout, io.stderr);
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
    return runStatements(gpa, runner, script, format, io);
}

fn executeRemote(ctx: *anyopaque, text: []const u8) error{OutOfMemory}!session.Outcome {
    const c: *server.Client = @ptrCast(@alignCast(ctx));
    return c.execute(text);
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
        if (!isMemory(dir)) try db.loadConfig(try std.fs.path.join(a, &.{ dir, session.config.data_dir_file }), .data_dir, d);
    }
    if (data_dir) |dir| if (!isMemory(dir)) try db.openDirectory(dir, d);
}

/// The data directory `:memory:`: a database held in memory (change
/// memory-data-dir).
pub fn isMemory(dir: []const u8) bool {
    return std.mem.eql(u8, dir, session.config.memory_dir);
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
    return runStatements(gpa, .local(&s), script, format, io);
}

/// `runScript` over `runner` (a session or a server's client).
fn runStatements(gpa: std.mem.Allocator, runner: shell.Runner, script: []const u8, format: output.Format, io: Io) !u8 {
    const statements = try session.splitScript(gpa, script);
    defer gpa.free(statements);
    // A blank line between printed results; LOAD prints nothing.
    var printed = false;
    for (statements) |statement| {
        var outcome = try runner.execute(statement.text(script));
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

test "no colors without line editing" {
    // cli-shell spec, "Syntax highlighting": SQL piped into stdin.
    var c = try runCaptured(&.{ "--format", "csv" }, "SELECT 'a' AS s;");
    defer c.deinit();
    try testing.expectEqualStrings("s\na\n", c.stdout.written());
    try testing.expect(std.mem.indexOfScalar(u8, c.stdout.written(), 0x1b) == null);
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

test "Table output aligned by display width" {
    // 漢 and 字 take two columns each, the combining accent after e none.
    try expectRun(&.{ "-c", "SELECT '漢字' AS a, 'e' || chr(769) AS b, 'x' AS c UNION ALL SELECT 'ab', 'e', 'y'" }, "", 0, "+------+---+---+\n" ++
        "| a    | b | c |\n" ++
        "+------+---+---+\n" ++
        "| 漢字 | e\u{301} | x |\n" ++
        "| ab   | e | y |\n" ++
        "+------+---+---+\n");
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
        try expectOutput(&c, 0, "t\n67108864\n");
    }
    {
        var c = try runWithEnvironment(&.{ "-c", query, "--format", "csv" }, "", null, a);
        defer c.deinit();
        try expectOutput(&c, 0, "t\n67108864\n");
    }
    {
        const option = try std.fmt.allocPrint(t.arena_state.allocator(), "--config={s}", .{b});
        var c = try runWithEnvironment(&.{ option, "-c", query, "--format", "csv" }, "", null, a);
        defer c.deinit();
        try expectOutput(&c, 0, "t\n2097152\n");
    }
    {
        // An empty variable is unset.
        var c = try runWithEnvironment(&.{ "-c", query, "--format", "csv" }, "", null, "");
        defer c.deinit();
        try expectOutput(&c, 0, "t\n16777216\n");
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

// The data directory :memory: (cli-shell spec, "Data directory option";
// sql-admin spec, "Config file"; change memory-data-dir).

test "the data directory :memory: from the option, the variable and the config file" {
    var t = Tmp.init();
    defer t.deinit();
    const query = "SELECT current_setting('data_dir') IS NULL AS mem";
    {
        var c = try runWithEnvironment(&.{ "--data-dir", ":memory:", "-c", query, "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "mem\ntrue\n");
    }
    {
        var c = try runWithEnvironment(&.{ "-c", query, "--format", "csv" }, "", ":memory:", null);
        defer c.deinit();
        try expectOutput(&c, 0, "mem\ntrue\n");
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, ":memory:", .{}));
    // The config file: tables live in memory, nothing is written.
    const file = try t.write("m.toml", "data_dir = \":memory:\"\ncheckpoint_threshold = \"8MiB\"\n");
    {
        var c = try runWithEnvironment(&.{ "--config", file, "-c", "CREATE TABLE t AS SELECT 1 AS a; SELECT current_setting('data_dir') IS NULL AS mem, count(*) AS n FROM t", "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "count\n1\n\nmem,n\ntrue,1\n");
    }
    {
        var c = try runWithEnvironment(&.{ "--config", file, "-c", "SELECT current_setting('data_dir') IS NULL AS mem, current_setting('checkpoint_threshold') AS t", "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "mem,t\ntrue,8388608\n");
    }
    try testing.expect(!t.exists(":memory:"));
    // The variable wins over the file's memory, the option over the
    // variable's.
    {
        var c = try runWithEnvironment(&.{ "--config", file, "-c", "SELECT current_setting('data_dir') LIKE '%/db2' AS d", "--format", "csv" }, "", t.path("db2"), null);
        defer c.deinit();
        try expectOutput(&c, 0, "d\ntrue\n");
    }
    {
        var c = try runWithEnvironment(&.{ "--data-dir", t.path("db3"), "-c", "SELECT current_setting('data_dir') LIKE '%/db3' AS d", "--format", "csv" }, "", ":memory:", null);
        defer c.deinit();
        try expectOutput(&c, 0, "d\ntrue\n");
    }
    try testing.expect(t.exists("db2/scratchdb.format"));
    try testing.expect(t.exists("db3/scratchdb.format"));
    // A directory named :memory:, spelled with its directory.
    {
        var c = try runWithEnvironment(&.{ "--data-dir", t.path(":memory:"), "-c", "SELECT current_setting('data_dir') LIKE '%/:memory:' AS d", "--format", "csv" }, "", null, null);
        defer c.deinit();
        try expectOutput(&c, 0, "d\ntrue\n");
    }
    try testing.expect(t.exists(":memory:/scratchdb.format"));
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
        for ([_][]const u8{ "serve", "--listen", "--memory", "SCRATCHDB_PASSWORD", "SCRATCHDB_DATA_DIR", "interactive", "--connect", "--password", "--user", "SCRATCHDB_USER", "--tls-cert", "--tls-key", "SCRATCHDB_TLS_CERT", "--tls-ca", "SCRATCHDB_TLS_CA", "grpc+tls://", "--allow-plaintext", "SCRATCHDB_ALLOW_PLAINTEXT", "0.0.0.0" }) |word| try testing.expect(contains(c.stdout.written(), word));
    }
}

test "serve: usage errors" {
    try expectServeError(&.{ "serve", "--memory", "--listen" }, 2, &.{ "--listen", "usage:" });
    try expectServeError(&.{ "serve", "--memory", "-c", "SELECT 1" }, 2, &.{ "-c", "usage:" });
    try expectServeError(&.{ "serve", "--memory", "--format", "csv" }, 2, &.{ "--format", "usage:" });
    try expectServeError(&.{ "--listen", "flight=6000", "-c", "SELECT 1" }, 2, &.{ "--listen", "usage:" });
    try expectServeError(&.{ "--memory", "-c", "SELECT 1" }, 2, &.{ "--memory", "usage:" });
    try expectServeError(&.{ "--tls-cert", "c.pem", "-c", "SELECT 1" }, 2, &.{ "--tls-cert", "usage:" });
    try expectServeError(&.{ "--tls-key=k.pem", "-c", "SELECT 1" }, 2, &.{ "--tls-key", "usage:" });
    try expectServeError(&.{ "--allow-plaintext", "-c", "SELECT 1" }, 2, &.{ "--allow-plaintext", "usage:" });
    try expectServeError(&.{ "serve", "--memory", "--allow-plaintext=yes" }, 2, &.{ "--allow-plaintext", "no value" });
    try expectServeError(&.{ "serve", "--memory", "now" }, 2, &.{ "now", "usage:" });
    try expectServeError(&.{"serve"}, 2, &.{ "--data-dir", "--memory" });
    // The listener list.
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=off" }, 2, &.{"at least one"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "pg=5433" }, 2, &.{ "pg", "flight" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0,flight=off" }, 2, &.{ "flight", "off" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=6000,flight=127.0.0.1:6000" }, 2, &.{ "twice", "flight=127.0.0.1:6000" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=localhost:6001,flight=6001" }, 2, &.{ "twice", "flight=6001" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0,flight=0" }, 2, &.{"16"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=70000" }, 2, &.{"flight=70000"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=abc" }, 2, &.{"flight=abc"});
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0," }, 2, &.{});
    try expectServeError(&.{ "serve", "--memory", "--listen", "" }, 2, &.{});
    // Hosts (server spec, "Listen addresses").
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=db.example.com:6000" }, 2, &.{ "db.example.com", "IP address" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=::1:6000" }, 2, &.{ "flight=::1:6000", "[" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=[fe80::1%en0]:6000" }, 2, &.{"zone"});
    // Beyond localhost only with TLS (server spec, "TLS beyond
    // localhost"): refused before anything is bound.
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0.0.0.0:0" }, 2, &.{ "0.0.0.0:0", "--tls-cert", "--allow-plaintext" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=0,flight=[::]:6000" }, 2, &.{ "[::]:6000", "--tls-cert", "--allow-plaintext" });
    try expectServeError(&.{ "serve", "--memory", "--listen", "flight=10.0.0.5:6000" }, 2, &.{ "10.0.0.5:6000", "--allow-plaintext" });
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

// Client mode (cli-shell spec, "Client mode" and "Password in client
// mode"): a server in this process on a free port, the CLI against it.

const Remote = struct {
    db: session.Database,
    server: server.Server,
    task: std.Io.Future(void),
    stopped: bool = false,
    uri_buf: [64]u8 = undefined,
    uri: []const u8 = "",

    /// With TLS: the pair the server speaks it with.
    pair: ?server.tls.Pair = null,

    fn start(r: *Remote) !void {
        return r.startWith(null);
    }

    /// A server speaking TLS with `testdata/tls/<name>.pem` and `.key`.
    fn startTls(r: *Remote, name: []const u8) !void {
        return r.startWith(name);
    }

    fn startWith(r: *Remote, tls_name: ?[]const u8) !void {
        r.* = .{ .db = session.Database.init(testing.allocator, testing.io, .{}), .server = undefined, .task = undefined };
        errdefer r.db.deinit();
        if (tls_name) |name| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            var d: types.Diagnostic = .{ .arena = a };
            r.pair = try server.tls.load(testing.allocator, testing.io, try std.fmt.allocPrint(a, "testdata/tls/{s}.pem", .{name}), try std.fmt.allocPrint(a, "testdata/tls/{s}.key", .{name}), &d);
        }
        errdefer if (r.pair) |*p| p.deinit(testing.allocator);
        r.db.password_params = session.users.test_params;
        {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var d: types.Diagnostic = .{ .arena = arena_state.allocator() };
            try r.db.firstAdmin("pw", &d);
        }
        r.server = try server.Server.init(testing.allocator, testing.io, &r.db, &.{.{ .ip4 = .loopback(0) }}, if (r.pair) |*p| p else null, null);
        r.task = try testing.io.concurrent(server.Server.run, .{&r.server});
        const scheme = if (tls_name != null) "grpc+tls" else "grpc";
        r.uri = try std.fmt.bufPrint(&r.uri_buf, "{s}://127.0.0.1:{d}", .{ scheme, r.server.port });
    }

    /// Stops the server; `deinit` frees it.
    fn stop(r: *Remote) void {
        if (r.stopped) return;
        r.stopped = true;
        r.server.stop();
        r.task.await(testing.io);
    }

    fn deinit(r: *Remote) void {
        r.stop();
        r.server.deinit();
        r.db.deinit();
        if (r.pair) |*p| p.deinit(testing.allocator);
    }
};

const ClientEnv = struct {
    stdin: []const u8 = "",
    password: ?[]const u8 = null,
    user: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    secret: ?shell.SecretSource = null,
    lines: ?shell.LineSource = null,
    tls_ca: ?[]const u8 = null,
};

fn runClientCaptured(args: []const []const u8, env: ClientEnv) !Captured {
    var c: Captured = .{ .code = 0, .stdout = .init(testing.allocator), .stderr = .init(testing.allocator) };
    errdefer c.deinit();
    var in: std.Io.Reader = .fixed(env.stdin);
    c.code = try run(testing.allocator, args, .{ .system = testing.io, .stdin = &in, .stdout = &c.stdout.writer, .stderr = &c.stderr.writer, .password = env.password, .user = env.user, .data_dir = env.data_dir, .secret = env.secret, .lines = env.lines, .tls_ca = env.tls_ca });
    return c;
}

/// `--connect <uri> --password pw` and `args`, expecting `code` and stdout.
fn expectRemote(r: *const Remote, args: []const []const u8, code: u8, stdout: []const u8) !void {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(testing.allocator);
    try all.appendSlice(testing.allocator, &.{ "--connect", r.uri, "--password", "pw" });
    try all.appendSlice(testing.allocator, args);
    var c = try runClientCaptured(all.items, .{});
    defer c.deinit();
    try expectOutput(&c, code, stdout);
}

fn expectContains(text: []const u8, words: []const []const u8) !void {
    for (words) |w| {
        if (!contains(text, w)) {
            std.debug.print("no '{s}' in: {s}\n", .{ w, text });
            return error.TestUnexpectedResult;
        }
    }
}

test "client mode: a query, a bare address, and statements sharing one server session" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    try expectRemote(&r, &.{ "-c", "SELECT 10 AS a, 'x' AS name, NULL AS b" }, 0,
        \\+----+------+------+
        \\|  a | name | b    |
        \\+----+------+------+
        \\| 10 | x    | NULL |
        \\+----+------+------+
        \\
    );
    {
        const bare = r.uri["grpc://".len..];
        var c = try runClientCaptured(&.{ "--connect", bare, "--password", "pw", "-c", "SELECT 1 AS a", "--format", "csv" }, .{});
        defer c.deinit();
        try expectOutput(&c, 0, "a\n1\n");
        const eq = try std.fmt.allocPrint(testing.allocator, "--connect={s}", .{r.uri});
        defer testing.allocator.free(eq);
        var d = try runClientCaptured(&.{ eq, "--password=pw", "-c", "SELECT 2 AS b", "--format=csv" }, .{});
        defer d.deinit();
        try expectOutput(&d, 0, "b\n2\n");
    }
    try expectRemote(&r, &.{ "--format", "csv", "-c", "SET TimeZone = 'Asia/Tokyo'; CREATE TABLE t (x INTEGER); BEGIN; INSERT INTO t VALUES (1), (NULL); SELECT current_setting('TimeZone') AS z, count(*) AS n, count(x) AS nx FROM t; COMMIT" }, 0, "count\n2\n\nz,n,nx\nAsia/Tokyo,2,1\n");
    // Changes are the server's.
    try expectRemote(&r, &.{ "-c", "SELECT count(*) AS n FROM t", "--format", "csv" }, 0, "n\n2\n");
    // A transaction left open is rolled back when the CLI ends.
    try expectRemote(&r, &.{ "-c", "BEGIN; INSERT INTO t VALUES (3)" }, 0, "+-------+\n| count |\n+-------+\n|     1 |\n+-------+\n");
    try expectRemote(&r, &.{ "-c", "SELECT count(*) AS n FROM t", "--format", "csv" }, 0, "n\n2\n");
    // The time zone of the server session; an empty result; no columns.
    try expectRemote(&r, &.{ "--format", "csv", "-c", "SET TimeZone = 'Asia/Kolkata'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t" }, 0, "t\n2024-07-01 17:30:00+05:30\n");
    try expectRemote(&r, &.{ "--format", "json", "-c", "SET TimeZone = 'UTC'; SELECT 1 AS x WHERE false" }, 0, "[]\n");
    // Statements from stdin.
    var all = [_][]const u8{ "--connect", r.uri, "--password", "pw", "--format", "csv" };
    var c = try runClientCaptured(&all, .{ .stdin = "SELECT 1 AS a; SELECT 2 AS b;" });
    defer c.deinit();
    try expectOutput(&c, 0, "a\n1\n\nb\n2\n");
}

test "client mode: every format and type prints as locally" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    const query = "SET TimeZone = 'Asia/Kolkata'; SELECT [1, NULL, 3] AS l, {'a': 1, 'b': 'x'} AS s, MAP {'k': 2} AS m, X'AB01' AS b, '' AS e, CAST('1.50' AS DECIMAL(5,2)) AS d, DATE '2024-01-05' AS dt, INTERVAL '1 day' AS i, CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS u, CAST(1.5 AS REAL) AS r, true AS t, TIME '10:00:01.5' AS tm, TIMESTAMP '2024-01-05 10:00' AS ts, CAST(5 AS TINYINT) AS ti, CAST(7 AS SMALLINT) AS si, CAST([1.5, 2] AS DOUBLE[2]) AS arr, [] AS el, NULL AS n, [[1], [2, 3]] AS nn, TIMESTAMPTZ '2024-07-01 12:00:00+00' AS tz, CAST(NULL AS INTEGER) AS ni, 'héllo' AS h UNION ALL SELECT NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 1, NULL";
    for ([_][]const u8{ "table", "csv", "json" }) |format| {
        var local = try runCaptured(&.{ "--format", format, "-c", query }, "");
        defer local.deinit();
        try testing.expectEqual(0, local.code);
        var remote = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "--format", format, "-c", query }, .{});
        defer remote.deinit();
        if (remote.code != 0) std.debug.print("stderr: {s}\n", .{remote.stderr.written()});
        try testing.expectEqual(0, remote.code);
        try testing.expectEqualStrings(local.stdout.written(), remote.stdout.written());
    }
}

test "client mode: failures" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    {
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "--format", "csv", "-c", "SELECT 1 AS a; SELECT 1 / 0; SELECT 3 AS c" }, .{});
        defer c.deinit();
        try expectOutput(&c, 1, "a\n1\n");
        try expectContains(c.stderr.written(), &.{ "Error [execution]:", "division by zero", "\nHint: " });
    }
    {
        // A refused password.
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "wrong", "-c", "SELECT 1" }, .{});
        defer c.deinit();
        try expectOutput(&c, 1, "");
        try expectContains(c.stderr.written(), &.{ "Error [io]:", r.uri, "password authentication failed" });
    }
}

test "client mode: no server" {
    // A port that was free a moment ago: a server bound it and was freed
    // (a stopped server keeps its listener until it is freed).
    var r: Remote = undefined;
    try r.start();
    var uri_buf: [64]u8 = undefined;
    const uri = try std.fmt.bufPrint(&uri_buf, "{s}", .{r.uri});
    r.deinit();
    var c = try runClientCaptured(&.{ "--connect", uri, "--password", "pw", "-c", "SELECT 1" }, .{});
    defer c.deinit();
    try expectOutput(&c, 1, "");
    try expectContains(c.stderr.written(), &.{ "Error [io]:", uri, "cannot connect" });
}

/// Replays lines and stops the server before line `stop_at`.
const StoppingLines = struct {
    reads: []const shell.Line,
    out: *std.Io.Writer,
    remote: *Remote,
    stop_at: usize,
    next: usize = 0,

    fn source(s: *StoppingLines) shell.LineSource {
        return .{ .ctx = s, .readLineFn = readLine };
    }

    fn readLine(ctx: *anyopaque, p: []const u8) shell.ReadError!shell.Line {
        const s: *StoppingLines = @ptrCast(@alignCast(ctx));
        try s.out.writeAll(p);
        if (s.next == s.stop_at) s.remote.stop();
        if (s.next == s.reads.len) return .eof;
        s.next += 1;
        return s.reads[s.next - 1];
    }
};

test "client mode: the interactive shell, and a lost connection" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var in: std.Io.Reader = .fixed("");
    var lines: StoppingLines = .{
        .reads = &.{ .{ .line = "SET TimeZone = 'UTC';" }, .{ .line = "SELECT 1" }, .{ .line = "AS a;" }, .{ .line = "SELEC 2;" }, .{ .line = "SELECT 3 AS c;" }, .{ .line = "SELECT 4 AS d;" }, .{ .line = ".quit" } },
        .out = &out.writer,
        .remote = &r,
        .stop_at = 4,
    };
    const code = try run(testing.allocator, &.{ "--connect", r.uri, "--password", "pw", "--format", "csv" }, .{ .system = testing.io, .stdin = &in, .stdout = &out.writer, .stderr = &err.writer, .lines = lines.source() });
    try testing.expectEqual(0, code);
    const first = try std.fmt.allocPrint(testing.allocator, "scratchdb {s} (connected to {s})\nEnter \".help\" for usage hints.\n", .{ root.version, r.uri });
    defer testing.allocator.free(first);
    try testing.expect(std.mem.startsWith(u8, out.written(), first));
    try testing.expectEqualStrings("scratchdb> scratchdb>      -> a\n1\n\nscratchdb> scratchdb> scratchdb> scratchdb> ", out.written()[first.len..]);
    // The syntax error, then the lost connection twice.
    const e = err.written();
    try expectContains(e, &.{"Error [syntax]:"});
    const lost = try std.fmt.allocPrint(testing.allocator, "Error [io]: the connection to {s} was lost\n", .{r.uri});
    defer testing.allocator.free(lost);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, e, lost));
}

test "client mode: usage errors" {
    const cases = [_]struct { args: []const []const u8, word: []const u8 }{
        .{ .args = &.{"--connect"}, .word = "--connect" },
        .{ .args = &.{ "--connect", "" }, .word = "--connect" },
        .{ .args = &.{ "--tls-ca", "ca.pem", "-c", "SELECT 1" }, .word = "--tls-ca" },
        .{ .args = &.{ "--connect", "grpc://127.0.0.1:50051", "--tls-ca", "ca.pem", "-c", "SELECT 1" }, .word = "--tls-ca" },
        .{ .args = &.{ "--connect", "grpc+tls://127.0.0.1:50051", "--tls-ca=", "-c", "SELECT 1" }, .word = "--tls-ca" },
        .{ .args = &.{ "--connect", "http://127.0.0.1:50051", "-c", "SELECT 1" }, .word = "http://" },
        .{ .args = &.{ "--connect", "grpc://127.0.0.1:70000", "-c", "SELECT 1" }, .word = "70000" },
        .{ .args = &.{ "--connect", "grpc://", "-c", "SELECT 1" }, .word = "'grpc://'" },
        .{ .args = &.{ "--connect", "grpc://127.0.0.1:50051/db", "-c", "SELECT 1" }, .word = "grpc://127.0.0.1:50051/db" },
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "--data-dir", "d", "-c", "SELECT 1" }, .word = "--data-dir" },
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "--config", "c.toml", "-c", "SELECT 1" }, .word = "--config" },
        .{ .args = &.{ "--password", "pw", "-c", "SELECT 1" }, .word = "--connect" },
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "--password" }, .word = "--password" },
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "--password=" }, .word = "--password" },
        .{ .args = &.{ "--user", "alice", "-c", "SELECT 1" }, .word = "--user" },
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "--user=", "--password", "pw", "-c", "SELECT 1" }, .word = "--user" },
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "--password", "pw", "--user" }, .word = "--user" },
        // No password from anywhere (stdin not a terminal).
        .{ .args = &.{ "--connect", "127.0.0.1:50051", "-c", "SELECT 1" }, .word = "SCRATCHDB_PASSWORD" },
    };
    for (cases) |case| {
        var c = try runClientCaptured(case.args, .{});
        defer c.deinit();
        if (c.code != 2) std.debug.print("{any}: {s}\n", .{ case.args, c.stderr.written() });
        try testing.expectEqual(2, c.code);
        try expectContains(c.stderr.written(), &.{ case.word, "usage:" });
        try testing.expectEqualStrings("", c.stdout.written());
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, "d", .{}));
}

/// A password typed at a prompt: records the prompt, echoes nothing.
const FakeSecret = struct {
    out: *std.Io.Writer,
    answer: ?[]const u8,
    asked: usize = 0,

    fn source(f: *FakeSecret) shell.SecretSource {
        return .{ .ctx = f, .readFn = read };
    }

    fn read(ctx: *anyopaque, prompt: []const u8) shell.ReadError!?[]const u8 {
        const f: *FakeSecret = @ptrCast(@alignCast(ctx));
        f.asked += 1;
        try f.out.writeAll(prompt);
        try f.out.writeByte('\n');
        return f.answer;
    }
};

test "client mode: another user (cli-shell spec, Password in client mode)" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    {
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "-c", "CREATE USER alice PASSWORD 'apw'" }, .{});
        defer c.deinit();
        try testing.expectEqual(0, c.code);
    }
    {
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--user", "alice", "--password", "apw", "-c", "SELECT current_user AS u", "--format", "csv" }, .{ .user = "nobody" });
        defer c.deinit();
        try expectOutput(&c, 0, "u\nalice\n");
    }
    {
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "apw", "-c", "SELECT current_user AS u", "--format", "csv" }, .{ .user = "alice" });
        defer c.deinit();
        try expectOutput(&c, 0, "u\nalice\n");
    }
    {
        // An empty variable is unset: scratchdb.
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "-c", "SELECT current_user AS u", "--format", "csv" }, .{ .user = "" });
        defer c.deinit();
        try expectOutput(&c, 0, "u\nscratchdb\n");
    }
    {
        // The prompt names the user.
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        var in: std.Io.Reader = .fixed("");
        var secret: FakeSecret = .{ .out = &out.writer, .answer = "apw" };
        const code = try run(testing.allocator, &.{ "--connect", r.uri, "--user=alice", "-c", "SELECT 1 AS a", "--format", "csv" }, .{ .system = testing.io, .stdin = &in, .stdout = &out.writer, .stderr = &err.writer, .secret = secret.source() });
        try testing.expectEqual(0, code);
        const expected = try std.fmt.allocPrint(testing.allocator, "Password for alice at {s}: \na\n1\n", .{r.uri});
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, out.written());
    }
    {
        // A refused user.
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--user", "mallory", "--password", "pw", "-c", "SELECT 1" }, .{});
        defer c.deinit();
        try testing.expectEqual(1, c.code);
        try expectContains(c.stderr.written(), &.{ "Error [io]:", r.uri, "password authentication failed for user \"mallory\"" });
    }
}

test "client mode: where the password comes from" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    {
        // The option wins over the variable.
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "-c", "SELECT 1 AS a", "--format", "csv" }, .{ .password = "wrong" });
        defer c.deinit();
        try expectOutput(&c, 0, "a\n1\n");
    }
    {
        var c = try runClientCaptured(&.{ "--connect", r.uri, "-c", "SELECT 1 AS a", "--format", "csv" }, .{ .password = "pw" });
        defer c.deinit();
        try expectOutput(&c, 0, "a\n1\n");
    }
    {
        // A prompt on a terminal; an empty variable is unset.
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        var in: std.Io.Reader = .fixed("");
        var secret: FakeSecret = .{ .out = &out.writer, .answer = "pw" };
        const code = try run(testing.allocator, &.{ "--connect", r.uri, "-c", "SELECT 1 AS a", "--format", "csv" }, .{ .system = testing.io, .stdin = &in, .stdout = &out.writer, .stderr = &err.writer, .password = "", .secret = secret.source() });
        try testing.expectEqual(0, code);
        try testing.expectEqual(@as(usize, 1), secret.asked);
        const expected = try std.fmt.allocPrint(testing.allocator, "Password for scratchdb at {s}: \na\n1\n", .{r.uri});
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, out.written());
    }
    {
        // A prompt that ends without a line.
        var c: Captured = .{ .code = 0, .stdout = .init(testing.allocator), .stderr = .init(testing.allocator) };
        defer c.deinit();
        var in: std.Io.Reader = .fixed("");
        var secret: FakeSecret = .{ .out = &c.stdout.writer, .answer = null };
        c.code = try run(testing.allocator, &.{ "--connect", r.uri, "-c", "SELECT 1" }, .{ .system = testing.io, .stdin = &in, .stdout = &c.stdout.writer, .stderr = &c.stderr.writer, .secret = secret.source() });
        try testing.expectEqual(2, c.code);
        try expectContains(c.stderr.written(), &.{ "--password", "SCRATCHDB_PASSWORD" });
    }
    {
        // The data directory variable is ignored.
        var t = Tmp.init();
        defer t.deinit();
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "-c", "SELECT current_setting('data_dir') IS NULL AS mem", "--format", "csv" }, .{ .data_dir = t.path("other") });
        defer c.deinit();
        try expectOutput(&c, 0, "mem\ntrue\n");
        try testing.expect(!t.exists("other"));
    }
}

// Client mode over TLS (cli-shell spec, "Client mode"; change tls-serve).

const test_ca = "testdata/tls/ca.pem";

test "client mode: Tab completes the server's names" {
    var r: Remote = undefined;
    try r.start();
    defer r.deinit();
    try expectRemote(&r, &.{ "-c", "CREATE TABLE remote_items (a INTEGER)" }, 0, "");
    var e: editor.Editor = .init(testing.allocator);
    defer e.deinit();
    var keys: std.Io.Reader = .fixed("SELECT count(*) AS n FROM remote_\t;\r");
    var screen: std.Io.Writer.Discarding = .init(&.{});
    var lines: editor.Source = .{ .editor = &e, .in = &keys, .out = &screen.writer };
    var in: std.Io.Reader = .fixed("");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const code = try run(testing.allocator, &.{ "--connect", r.uri, "--password", "pw", "--format", "csv" }, .{ .system = testing.io, .stdin = &in, .stdout = &out.writer, .stderr = &err.writer, .lines = lines.source() });
    try testing.expectEqual(0, code);
    try testing.expectEqualStrings("", err.written());
    try testing.expect(contains(out.written(), "n\n0\n"));
    try testing.expectEqualStrings("SELECT count(*) AS n FROM remote_items ;", e.history.items[0]);
}

test "client mode over TLS: a query, localhost, roots from the variable, the shell" {
    var r: Remote = undefined;
    try r.startTls("server-ec");
    defer r.deinit();
    try expectRemote(&r, &.{ "--tls-ca", test_ca, "-c", "SELECT 1 AS a", "--format", "csv" }, 0, "a\n1\n");
    {
        var buf: [64]u8 = undefined;
        const local = try std.fmt.bufPrint(&buf, "grpc+tls://localhost:{d}", .{r.server.port});
        var c = try runClientCaptured(&.{ "--connect", local, "--tls-ca=" ++ test_ca, "--password", "pw", "-c", "SELECT 1 AS a", "--format", "csv" }, .{});
        defer c.deinit();
        try expectOutput(&c, 0, "a\n1\n");
    }
    {
        var c = try runClientCaptured(&.{ "--connect", r.uri, "--password", "pw", "-c", "SELECT 1 AS a", "--format", "csv" }, .{ .tls_ca = test_ca });
        defer c.deinit();
        try expectOutput(&c, 0, "a\n1\n");
    }
    // The shell's first line.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var in: std.Io.Reader = .fixed("");
    var lines: StoppingLines = .{ .reads = &.{.{ .line = ".quit" }}, .out = &out.writer, .remote = &r, .stop_at = 99 };
    const code = try run(testing.allocator, &.{ "--connect", r.uri, "--tls-ca", test_ca, "--password", "pw" }, .{ .system = testing.io, .stdin = &in, .stdout = &out.writer, .stderr = &err.writer, .lines = lines.source() });
    try testing.expectEqual(0, code);
    const first = try std.fmt.allocPrint(testing.allocator, "scratchdb {s} (connected to {s})\n", .{ root.version, r.uri });
    defer testing.allocator.free(first);
    try testing.expect(std.mem.startsWith(u8, out.written(), first));
}

/// `--connect <uri> --password pw -c "SELECT 1"` and `extra`, failing
/// with exit code 1 and every one of `words` on stderr, nothing on stdout.
fn expectClientFailure(uri: []const u8, extra: []const []const u8, env: ClientEnv, words: []const []const u8) !void {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(testing.allocator);
    try all.appendSlice(testing.allocator, &.{ "--connect", uri, "--password", "pw", "-c", "SELECT 1" });
    try all.appendSlice(testing.allocator, extra);
    var c = try runClientCaptured(all.items, env);
    defer c.deinit();
    if (c.code != 1) std.debug.print("{any}: {s}\n", .{ all.items, c.stderr.written() });
    try testing.expectEqual(1, c.code);
    try expectContains(c.stderr.written(), words);
    try testing.expectEqualStrings("", c.stdout.written());
}

test "client mode over TLS: certificates that are refused, files of roots" {
    var r: Remote = undefined;
    try r.startTls("server-ec");
    defer r.deinit();
    // The system's roots do not hold the test authority.
    try expectClientFailure(r.uri, &.{}, .{}, &.{ "Error [io]:", r.uri, "certificate" });
    // Files of roots that hold no certificate.
    try expectClientFailure(r.uri, &.{ "--tls-ca", "/nonexistent/none.pem" }, .{}, &.{ "Error [io]:", "/nonexistent/none.pem" });
    try expectClientFailure(r.uri, &.{ "--tls-ca", "testdata/tls/server-ec.key" }, .{}, &.{ "Error [io]:", "testdata/tls/server-ec.key" });
    // The variable is ignored for grpc://; a grpc:// client of a TLS
    // server fails as a connection.
    var buf: [64]u8 = undefined;
    const plain = try std.fmt.bufPrint(&buf, "grpc://127.0.0.1:{d}", .{r.server.port});
    try expectClientFailure(plain, &.{}, .{ .tls_ca = test_ca }, &.{ "Error [io]:", plain });
    // The server goes on.
    try expectRemote(&r, &.{ "--tls-ca", test_ca, "-c", "SELECT 2 AS b", "--format", "csv" }, 0, "b\n2\n");
}

test "client mode over TLS: another host, expired, a plaintext server" {
    {
        var r: Remote = undefined;
        try r.startTls("wronghost");
        defer r.deinit();
        try expectClientFailure(r.uri, &.{ "--tls-ca", test_ca }, .{}, &.{ "Error [io]:", "certificate" });
    }
    {
        var r: Remote = undefined;
        try r.startTls("expired");
        defer r.deinit();
        try expectClientFailure(r.uri, &.{ "--tls-ca", test_ca }, .{}, &.{ "Error [io]:", "certificate" });
    }
    {
        var r: Remote = undefined;
        try r.start();
        defer r.deinit();
        var buf: [64]u8 = undefined;
        const secure = try std.fmt.bufPrint(&buf, "grpc+tls://127.0.0.1:{d}", .{r.server.port});
        try expectClientFailure(secure, &.{ "--tls-ca", test_ca }, .{}, &.{ "Error [io]:", secure });
    }
}
