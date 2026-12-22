//! `scratchdb serve` (server spec; design D10 of flight-sql-server): the
//! options after `serve`, the data directory rule (`--memory` or a data
//! directory), the listener list (`--listen`, else `SCRATCHDB_LISTEN`, else
//! the config key `listen`), the password (`SCRATCHDB_PASSWORD`, else
//! generated), TLS (`--tls-cert`/`--tls-key`, else `SCRATCHDB_TLS_CERT`/
//! `SCRATCHDB_TLS_KEY`, else the config keys; change tls-serve), the rule
//! that listeners beyond localhost need TLS unless plaintext is allowed
//! (`--allow-plaintext`, else `SCRATCHDB_ALLOW_PLAINTEXT`, else the config
//! key; change listen-beyond-localhost), the startup lines, and a stop on
//! SIGINT or SIGTERM.
//!
//! Signal handlers only set an atomic flag (async-signal-safe); a watcher
//! task polls it and calls `Server.stop`. In-process tests pass their own
//! `Control` instead: no handlers, and they set `stop` themselves.
const std = @import("std");
const builtin = @import("builtin");
const session = @import("../session.zig");
const types = @import("../types.zig");
const server_mod = @import("../server.zig");
const run_mod = @import("run.zig");

pub const Control = struct {
    /// Set to end the server (by a signal handler or a test).
    stop: std.atomic.Value(bool) = .init(false),
    /// The bound port, once the startup lines are written (tests).
    port: std.atomic.Value(u16) = .init(0),
    /// Light password hashes, for tests in debug builds (design D5 of
    /// users-and-sign-in).
    light_hashes: bool = false,
};

/// The control signal handlers reach.
var signal_control: Control = .{};

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    signal_control.stop.store(true, .release);
}

fn installSignalHandlers() void {
    if (std.posix.Sigaction == void) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

/// How often the watcher looks at `Control.stop`.
const poll_ms = 50;

/// Runs `scratchdb serve` with the arguments after `serve`; returns the
/// exit code.
pub fn run(gpa: std.mem.Allocator, args: []const []const u8, io: run_mod.Io) !u8 {
    var start: run_mod.Start = .{};
    if (io.data_dir) |dir| if (dir.len > 0) {
        start.data_dir = dir;
        start.data_dir_source = .environment;
    };
    if (io.config) |file| if (file.len > 0) {
        start.config = file;
        start.config_origin = .environment;
    };
    var memory = false;
    var data_dir_option = false;
    var listen_text: ?[]const u8 = null;
    var listen_source: session.settings.Source = .default;
    if (io.listen) |text| if (text.len > 0) {
        listen_text = text;
        listen_source = .environment;
    };
    // TLS: each of certificate and key from the highest source that has it.
    var tls_cert: ?[]const u8 = null;
    var tls_cert_source: session.settings.Source = .default;
    var tls_key: ?[]const u8 = null;
    var tls_key_source: session.settings.Source = .default;
    if (io.tls_cert) |p| if (p.len > 0) {
        tls_cert = p;
        tls_cert_source = .environment;
    };
    if (io.tls_key) |p| if (p.len > 0) {
        tls_key = p;
        tls_key_source = .environment;
    };
    // Plaintext beyond localhost: from the highest source that says so.
    var allow_plaintext: ?bool = null;
    var allow_plaintext_source: session.settings.Source = .default;
    if (io.allow_plaintext) |text| if (text.len > 0) {
        allow_plaintext = parseBool(text) orelse
            return usageError(io, "SCRATCHDB_ALLOW_PLAINTEXT is \"{s}\": it takes true, false, 1 or 0", .{text});
        allow_plaintext_source = .environment;
    };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try io.stdout.writeAll(run_mod.usage);
            return 0;
        } else if (std.mem.eql(u8, arg, "--memory")) {
            memory = true;
        } else if (std.mem.eql(u8, arg, "--allow-plaintext")) {
            allow_plaintext = true;
            allow_plaintext_source = .command_line;
        } else if (std.mem.startsWith(u8, arg, "--allow-plaintext=")) {
            return usageError(io, "option --allow-plaintext takes no value", .{});
        } else if (optionValue(args, &i, "--listen")) |value| {
            listen_text = value orelse return usageError(io, "option --listen needs a value", .{});
            listen_source = .command_line;
        } else if (optionValue(args, &i, "--tls-cert")) |value| {
            const path = value orelse return usageError(io, "option --tls-cert needs a value", .{});
            if (path.len == 0) return usageError(io, "option --tls-cert needs a value", .{});
            tls_cert = path;
            tls_cert_source = .command_line;
        } else if (optionValue(args, &i, "--tls-key")) |value| {
            const path = value orelse return usageError(io, "option --tls-key needs a value", .{});
            if (path.len == 0) return usageError(io, "option --tls-key needs a value", .{});
            tls_key = path;
            tls_key_source = .command_line;
        } else if (optionValue(args, &i, "--data-dir")) |value| {
            const dir = value orelse return usageError(io, "option --data-dir needs a value", .{});
            if (dir.len == 0) return usageError(io, "option --data-dir needs a value", .{});
            start.data_dir = dir;
            start.data_dir_source = .command_line;
            data_dir_option = true;
        } else if (optionValue(args, &i, "--config")) |value| {
            const file = value orelse return usageError(io, "option --config needs a value", .{});
            if (file.len == 0) return usageError(io, "option --config needs a value", .{});
            start.config = file;
            start.config_origin = .command_line;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--format") or std.mem.startsWith(u8, arg, "--format=")) {
            const name = if (std.mem.startsWith(u8, arg, "--format=")) "--format" else arg;
            return usageError(io, "option {s} cannot be used with serve: clients send SQL over Arrow Flight SQL", .{name});
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usageError(io, "unknown option '{s}'", .{arg});
        } else {
            return usageError(io, "unexpected argument '{s}' after serve", .{arg});
        }
    }

    // The data directory rule (spec "Database of the server").
    if (memory and data_dir_option) return usageError(io, "--memory and --data-dir exclude each other: --memory holds the database in memory only", .{});
    if (memory) start.data_dir = null;
    if (!memory and start.data_dir == null and start.config == null) return noDatabase(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d: types.Diagnostic = .{ .arena = arena };

    // The list from the option or the variable: a fault is a usage error.
    var listen: ?session.listen.Listen = null;
    if (listen_text) |text| {
        listen = session.listen.parse(text, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Sql => return listenError(io, &d),
        };
    }

    var db = session.Database.init(gpa, io.system, io.database);
    defer db.deinit();
    open(arena, &db, start, memory, &d) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Sql => return failure(io, &d),
        error.NoDatabase => return noDatabase(io),
    };
    if (listen == null) if (db.config_listen) |l| {
        listen = l;
        listen_source = .config_file;
    };
    // `parse` refuses a list with every protocol off.
    const chosen = listen orelse session.listen.Listen.default;
    if (allow_plaintext == null) if (db.config_allow_plaintext) |b| {
        allow_plaintext = b;
        allow_plaintext_source = .config_file;
    };
    const plaintext: session.Database.Plaintext = .{ .allowed = allow_plaintext orelse false, .source = allow_plaintext_source };

    // TLS: both or neither (design D5 of tls-serve), then the files.
    if (tls_cert == null) if (db.config_tls_cert) |p| {
        tls_cert = p;
        tls_cert_source = .config_file;
    };
    if (tls_key == null) if (db.config_tls_key) |p| {
        tls_key = p;
        tls_key_source = .config_file;
    };
    if ((tls_cert == null) != (tls_key == null)) {
        const given = if (tls_cert != null) "a certificate" else "a key";
        return usageError(io, "TLS needs both --tls-cert and --tls-key (or SCRATCHDB_TLS_CERT and SCRATCHDB_TLS_KEY, or tls_cert and tls_key in the config file); only {s} was given", .{given});
    }
    // Beyond localhost only with TLS, unless allowed (server spec, "TLS
    // beyond localhost"; design D3 of listen-beyond-localhost).
    if (tls_cert == null and !plaintext.allowed) for (chosen.entries()) |e| {
        if (session.listen.isLocal(e.address)) continue;
        return usageError(io, "--listen: {s}={f} listens beyond localhost without TLS, so passwords would travel in clear text; give a certificate and key (--tls-cert and --tls-key), or --allow-plaintext for a trusted network or a TLS proxy in front", .{ e.protocol.name(), e.address });
    };
    var pair: ?server_mod.tls.Pair = null;
    defer if (pair) |*p| p.deinit(gpa);
    var serving_tls: ?session.Database.ServingTls = null;
    if (tls_cert) |cert| {
        const key = tls_key.?;
        pair = server_mod.tls.load(gpa, io.system, cert, key, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Sql => return failure(io, &d),
        };
        serving_tls = .{
            .cert = try absolute(arena, io.system, cert),
            .cert_source = tls_cert_source,
            .key = try absolute(arena, io.system, key),
            .key_source = tls_key_source,
        };
    }

    if (io.control) |c| if (c.light_hashes) {
        db.password_params = session.users.test_params;
    };
    var addresses: [session.listen.max_entries]std.Io.net.IpAddress = undefined;
    for (chosen.entries(), 0..) |e, k| addresses[k] = e.address;
    var failed: usize = 0;
    var server = server_mod.Server.init(gpa, io.system, &db, addresses[0..chosen.len], if (pair) |*p| p else null, &failed) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSecureRandom => try io.stderr.writeAll("Error [internal]: no secure random source\n"),
            else => try io.stderr.print("Error [io]: cannot listen on {f}: {s}; choose another address or port with --listen\n", .{ addresses[failed], @errorName(err) }),
        }
        return 1;
    };
    defer server.deinit();
    server.start() catch {
        try io.stderr.writeAll("Error [resources]: no task to accept connections on every listener\n");
        return 1;
    };

    // The first admin of a database without users (design D8 of
    // users-and-sign-in); a database with users keeps them.
    const from_env = if (io.password) |p| p.len > 0 else false;
    var password_buf: [24]u8 = undefined;
    var admin: enum { generated, from_env, none } = .none;
    if (!db.hasUsers()) {
        const password: []const u8 = if (from_env) io.password.? else blk: {
            password_buf = server_mod.sessions.generatePassword(io.system) catch {
                try io.stderr.writeAll("Error [internal]: no secure random source for the server password\n");
                return 1;
            };
            break :blk &password_buf;
        };
        db.firstAdmin(password, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Sql => return failure(io, &d),
        };
        admin = if (from_env) .from_env else .generated;
    }
    try db.startServing(chosen, listen_source, server.port, serving_tls, plaintext);

    // Handlers before the announcement (AGENTS.md, "Client protocol notes").
    const control = io.control orelse blk: {
        installSignalHandlers();
        break :blk &signal_control;
    };
    if (pair) |*p| {
        var buf: [160]u8 = undefined;
        const now = std.Io.Clock.real.now(io.system).toSeconds();
        if (p.warning(now, &buf)) |line| try io.stderr.print("{s}\n", .{line});
    }
    // One warning per listener beyond localhost without TLS (design D7 of
    // listen-beyond-localhost).
    if (pair == null) for (chosen.entries()) |e| {
        if (session.listen.isLocal(e.address)) continue;
        try io.stderr.print("warning: {s}={f} listens without TLS: passwords and data travel in clear text\n", .{ e.protocol.name(), e.address });
    };
    const over_tls = if (pair != null) " over TLS" else "";
    const scheme = if (pair != null) "grpc+tls" else "grpc";
    for (0..server.count) |k| try io.stderr.print("listening on {f} (Arrow Flight SQL{s})\n", .{ server.address(k), over_tls });
    // The hint names the first listener, a wildcard as loopback.
    const hint = session.listen.reachable(server.address(0));
    switch (admin) {
        .from_env => try io.stderr.print("connect: {s}://{f} (user scratchdb, password from SCRATCHDB_PASSWORD)\n", .{ scheme, hint }),
        .generated => try io.stderr.print("connect: {s}://{f} (user scratchdb, password {s})\n", .{ scheme, hint, &password_buf }),
        .none => {
            try io.stderr.print("connect: {s}://{f} (users of the data directory)\n", .{ scheme, hint });
            if (from_env) try io.stderr.writeAll("note: SCRATCHDB_PASSWORD is ignored: the data directory has users; they sign in with their own passwords\n");
        },
    }
    try io.stderr.flush();
    control.port.store(server.port, .release);

    var done: std.atomic.Value(bool) = .init(false);
    var watcher = io.system.concurrent(watch, .{ io.system, control, &server, &done }) catch null;
    server.run();
    done.store(true, .release);
    if (watcher) |*w| w.await(io.system) else server.stop();
    return 0;
}

/// Stops the server when `control.stop` is set; ends when `done` is.
fn watch(io: std.Io, control: *Control, server: *server_mod.Server, done: *std.atomic.Value(bool)) void {
    while (!done.load(.acquire)) {
        if (control.stop.load(.acquire)) {
            server.stop();
            return;
        }
        std.Io.sleep(io, .fromMilliseconds(poll_ms), .awake) catch return;
    }
}

/// `true`, `false`, `1` or `0` in any case; null for anything else.
fn parseBool(text: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(text, "true") or std.mem.eql(u8, text, "1")) return true;
    if (std.ascii.eqlIgnoreCase(text, "false") or std.mem.eql(u8, text, "0")) return false;
    return null;
}

/// `--name value` or `--name=value`: null when `args[i]` is another
/// argument; `.{null}` when the value is missing.
fn optionValue(args: []const []const u8, i: *usize, comptime name: []const u8) ??[]const u8 {
    const arg = args[i.*];
    if (std.mem.startsWith(u8, arg, name ++ "=")) return arg[name.len + 1 ..];
    if (!std.mem.eql(u8, arg, name)) return null;
    i.* += 1;
    if (i.* == args.len) return @as(?[]const u8, null);
    return args[i.*];
}

/// The config file, then the data directory (as `run.zig`'s `open`), with
/// `--memory` ignoring every data directory.
fn open(a: std.mem.Allocator, db: *session.Database, start: run_mod.Start, memory: bool, d: *types.Diagnostic) error{ Sql, OutOfMemory, NoDatabase }!void {
    var data_dir = start.data_dir;
    db.data_dir_source = start.data_dir_source;
    if (start.config) |file| {
        try db.loadConfig(file, start.config_origin, d);
        if (data_dir == null and !memory) if (db.config_data_dir) |dir| {
            data_dir = dir;
            db.data_dir_source = .config_file;
        };
    } else if (data_dir) |dir| {
        if (!run_mod.isMemory(dir)) try db.loadConfig(try std.fs.path.join(a, &.{ dir, session.config.data_dir_file }), .data_dir, d);
    }
    // `:memory:` from any source counts as --memory (change
    // memory-data-dir).
    if (data_dir) |dir| {
        if (!run_mod.isMemory(dir)) try db.openDirectory(dir, d);
    } else if (!memory) return error.NoDatabase;
}

/// The absolute path of an existing file, as the settings show it.
fn absolute(a: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}![]const u8 {
    if (std.fs.path.isAbsolute(path)) return a.dupe(u8, path);
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // It was just read; keep it as given if it cannot be resolved.
        else => a.dupe(u8, path),
    };
}

fn usageError(io: run_mod.Io, comptime fmt: []const u8, args: anytype) !u8 {
    try io.stderr.print("scratchdb serve: " ++ fmt ++ "\n\n", args);
    try io.stderr.writeAll(run_mod.usage);
    return 2;
}

fn noDatabase(io: run_mod.Io) !u8 {
    return usageError(io, "serve needs a database: --data-dir <dir> (or SCRATCHDB_DATA_DIR, or data_dir in the config file) to keep it, or --memory to hold it in memory only", .{});
}

fn listenError(io: run_mod.Io, d: *const types.Diagnostic) !u8 {
    if (d.hint) |h| return usageError(io, "--listen: {s} ({s})", .{ d.message, h });
    return usageError(io, "--listen: {s}", .{d.message});
}

fn failure(io: run_mod.Io, d: *const types.Diagnostic) !u8 {
    try io.stderr.print("Error [{s}]: {s}\n", .{ @tagName(d.category), d.message });
    if (d.hint) |h| try io.stderr.print("Hint: {s}\n", .{h});
    return 1;
}

const testing = std.testing;
const client = @import("../server/tests.zig");

/// `run` of `serve` on a task of its own, with a `Control`.
const Served = struct {
    control: Control = .{},
    stderr: std.Io.Writer.Allocating,
    stdout: std.Io.Writer.Allocating,
    in: std.Io.Reader = .fixed(""),
    task: std.Io.Future(anyerror!u8) = undefined,

    const Env = struct { data_dir: ?[]const u8 = null, password: ?[]const u8 = null, tls_cert: ?[]const u8 = null, tls_key: ?[]const u8 = null, allow_plaintext: ?[]const u8 = null };

    fn start(s: *Served, args: []const []const u8, env: Env) !void {
        s.* = .{ .control = .{ .light_hashes = true }, .stderr = .init(testing.allocator), .stdout = .init(testing.allocator) };
        s.task = try testing.io.concurrent(runIt, .{ s, args, env });
        // Until the startup lines are out, or `run` ended early.
        while (s.control.port.load(.acquire) == 0) try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }

    fn runIt(s: *Served, args: []const []const u8, env: Env) anyerror!u8 {
        const code = try run(testing.allocator, args, .{ .system = testing.io, .stdin = &s.in, .stdout = &s.stdout.writer, .stderr = &s.stderr.writer, .data_dir = env.data_dir, .password = env.password, .tls_cert = env.tls_cert, .tls_key = env.tls_key, .allow_plaintext = env.allow_plaintext, .control = &s.control });
        // `start` waits for a port; a failed start sets one too.
        if (s.control.port.load(.acquire) == 0) s.control.port.store(1, .release);
        return code;
    }

    fn stop(s: *Served) !u8 {
        s.control.stop.store(true, .release);
        const code = try s.task.await(testing.io);
        return code;
    }

    fn deinit(s: *Served) void {
        s.stderr.deinit();
        s.stdout.deinit();
    }

    fn port(s: *Served) u16 {
        return s.control.port.load(.acquire);
    }
};

test "start, query, and stop" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=0" }, .{ .password = "s3cret-pw" });
    defer s.deinit();
    {
        var c: client.Client = undefined;
        try c.connect(s.port());
        defer c.close();
        _ = try c.handshake("Basic c2NyYXRjaGRiOnMzY3JldC1wdw"); // scratchdb:s3cret-pw
        try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
        // Ports of the running server.
        const port_text = try std.fmt.allocPrint(c.a(), "{d}", .{s.port()});
        try testing.expectEqualStrings(port_text, try c.single("SHOW flight_port"));
        try testing.expectEqualStrings("flight=127.0.0.1:0", try c.single("SHOW listen"));
        // --memory: no data directory.
        try testing.expectEqualStrings("true", try c.single("SELECT current_setting('data_dir') IS NULL AS mem"));
        // LOAD over Flight SQL; a missing file is not opened.
        for ([_][]const u8{ "LOAD 'zig-out/test-extensions/hello.sdbx'", "LOAD '/nonexistent.sdbx'" }) |text| {
            const r = try c.query(text);
            try client.startsWith(r.message, "Error [binding]:");
            try client.contains(r.message, "LOAD");
            try client.contains(r.message, "server");
            try testing.expect(std.mem.indexOf(u8, r.message, "not found") == null);
        }
        try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
        // Password not in settings.
        const all = try c.query("SELECT name || ' ' || coalesce(value, '') AS t FROM information_schema.settings");
        for (all.batches) |b| {
            const x = b.columns[0];
            const text = x.buffers[2];
            try testing.expect(std.mem.indexOf(u8, text, "password") == null);
            try testing.expect(std.mem.indexOf(u8, text, "s3cret-pw") == null);
        }
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const err = s.stderr.written();
    const line = try std.fmt.allocPrint(testing.allocator, "listening on 127.0.0.1:{d} (Arrow Flight SQL)", .{s.port()});
    defer testing.allocator.free(line);
    try client.contains(err, line);
    try client.contains(err, "(user scratchdb, password from SCRATCHDB_PASSWORD)");
    try testing.expect(std.mem.indexOf(u8, err, "s3cret-pw") == null);
}

test "a generated password, printed" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen=flight=127.0.0.1:0" }, .{ .password = "" });
    defer s.deinit();
    const err = s.stderr.written();
    const at = std.mem.indexOf(u8, err, "password ").? + "password ".len;
    const password = err[at..][0..24];
    for (password) |ch| try testing.expect(std.ascii.isAlphanumeric(ch));
    try testing.expectEqual(@as(u8, ')'), err[at + 24]);
    {
        var c: client.Client = undefined;
        try c.connect(s.port());
        defer c.close();
        var basic_buf: [128]u8 = undefined;
        var b64: [64]u8 = undefined;
        const pair = try std.fmt.bufPrint(&basic_buf, "scratchdb:{s}", .{password});
        const encoded = std.base64.standard.Encoder.encode(&b64, pair);
        const header = try std.fmt.allocPrint(c.a(), "Basic {s}", .{encoded});
        try testing.expectEqual(@import("../wire.zig").grpc.Status.ok, (try c.handshake(header)).status);
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
}

test "the data directory from the variable, and --memory wins over it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [2][128]u8 = undefined;
    const db_dir = try std.fmt.bufPrint(&buf[0], ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    const other = try std.fmt.bufPrint(&buf[1], ".zig-cache/tmp/{s}/other", .{tmp.sub_path});
    {
        var s: Served = undefined;
        try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir, .password = "pw" });
        defer s.deinit();
        {
            var c: client.Client = undefined;
            try c.connect(s.port());
            defer c.close();
            _ = try c.handshake("Basic c2NyYXRjaGRiOnB3");
            try testing.expectEqualStrings("true", try c.single("SELECT current_setting('data_dir') LIKE '%/db' AS d"));
        }
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0" }, .{ .data_dir = other, .password = "pw" });
        defer s.deinit();
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "other", .{}));
    }
}

/// Signs in to the server of `s` as `user`; the status of the handshake.
fn signInStatus(s: *Served, user: []const u8, pw: []const u8) !@import("../wire.zig").grpc.Status {
    var c: client.Client = undefined;
    try c.connect(s.port());
    defer c.close();
    const plain = try std.fmt.allocPrint(c.a(), "{s}:{s}", .{ user, pw });
    const enc = std.base64.standard.Encoder;
    const out = try c.a().alloc(u8, enc.calcSize(plain.len));
    return (try c.handshake(try std.fmt.allocPrint(c.a(), "Basic {s}", .{enc.encode(out, plain)}))).status;
}

/// Runs `text` on the server of `s`, signed in as `user`.
fn runAs(s: *Served, user: []const u8, pw: []const u8, text: []const u8) ![]const u8 {
    var c: client.Client = undefined;
    try c.connect(s.port());
    defer c.close();
    const plain = try std.fmt.allocPrint(c.a(), "{s}:{s}", .{ user, pw });
    const enc = std.base64.standard.Encoder;
    const out = try c.a().alloc(u8, enc.calcSize(plain.len));
    try testing.expectEqual(@import("../wire.zig").grpc.Status.ok, (try c.handshake(try std.fmt.allocPrint(c.a(), "Basic {s}", .{enc.encode(out, plain)}))).status);
    return testing.allocator.dupe(u8, try c.single(text));
}

test "the first admin is stored; a data directory with users keeps them (users spec, The first admin; server spec)" {
    const ok = @import("../wire.zig").grpc.Status.ok;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const db_dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    {
        var s: Served = undefined;
        try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir, .password = "first" });
        defer s.deinit();
        try testing.expectEqual(ok, try signInStatus(&s, "scratchdb", "first"));
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "(user scratchdb, password from SCRATCHDB_PASSWORD)");
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir, .password = "second" });
        defer s.deinit();
        try testing.expectEqual(ok, try signInStatus(&s, "scratchdb", "first"));
        try testing.expect(try signInStatus(&s, "scratchdb", "second") != ok);
        const r = try runAs(&s, "scratchdb", "first", "SELECT count(*) FROM information_schema.users");
        defer testing.allocator.free(r);
        try testing.expectEqualStrings("1", r);
        // A changed admin password lasts.
        const changed = try runAs(&s, "scratchdb", "first", "SELECT 1 AS a");
        testing.allocator.free(changed);
        {
            var c: client.Client = undefined;
            try c.connect(s.port());
            defer c.close();
            _ = try c.handshake("Basic c2NyYXRjaGRiOmZpcnN0"); // scratchdb:first
            _ = try c.updateCount("ALTER USER scratchdb PASSWORD 'changed'");
        }
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const err = s.stderr.written();
        try client.contains(err, "(users of the data directory)");
        try client.contains(err, "SCRATCHDB_PASSWORD is ignored");
        try testing.expect(std.mem.indexOf(u8, err, "second") == null);
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir });
        defer s.deinit();
        try testing.expectEqual(ok, try signInStatus(&s, "scratchdb", "changed"));
        try testing.expect(try signInStatus(&s, "scratchdb", "first") != ok);
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try testing.expect(std.mem.indexOf(u8, s.stderr.written(), "SCRATCHDB_PASSWORD") == null);
    }
}

test "a generated password is printed once (server spec, Server password)" {
    const ok = @import("../wire.zig").grpc.Status.ok;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const db_dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    var password: [24]u8 = undefined;
    {
        var s: Served = undefined;
        try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir });
        defer s.deinit();
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const err = s.stderr.written();
        const at = std.mem.indexOf(u8, err, "(user scratchdb, password ").? + "(user scratchdb, password ".len;
        password = err[at..][0..24].*;
    }
    var s: Served = undefined;
    try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir });
    defer s.deinit();
    try testing.expectEqual(ok, try signInStatus(&s, "scratchdb", &password));
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const err = s.stderr.written();
    try client.contains(err, "(users of the data directory)");
    try testing.expect(std.mem.indexOf(u8, err, &password) == null);
}

test "users made before serve starts (users spec, The first admin)" {
    const ok = @import("../wire.zig").grpc.Status.ok;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const db_dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    {
        var db = session.Database.init(testing.allocator, testing.io, .{});
        defer db.deinit();
        db.password_params = session.users.test_params;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var d: types.Diagnostic = .{ .arena = arena.allocator() };
        try db.openDirectory(db_dir, &d);
        var se = db.session();
        defer se.deinit();
        var outcome = try se.execute("CREATE USER alice PASSWORD 'pw'");
        defer outcome.deinit();
        try testing.expect(outcome == .result);
    }
    var s: Served = undefined;
    try s.start(&.{ "--listen", "flight=0" }, .{ .data_dir = db_dir, .password = "x" });
    defer s.deinit();
    try testing.expect(try signInStatus(&s, "scratchdb", "x") != ok);
    const users = try runAs(&s, "alice", "pw", "SELECT string_agg(user_name, ',') FROM information_schema.users");
    defer testing.allocator.free(users);
    try testing.expectEqualStrings("alice", users);
    try testing.expectEqual(@as(u8, 0), try s.stop());
}

test "a port already taken" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var taken = try address.listen(testing.io, .{});
    defer taken.deinit(testing.io);
    const port = taken.socket.address.getPort();
    var buf: [32]u8 = undefined;
    const entry = try std.fmt.bufPrint(&buf, "flight={d}", .{port});
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", entry }, .{ .password = "pw" });
    defer s.deinit();
    try testing.expectEqual(@as(u8, 1), try s.task.await(testing.io));
    const err = s.stderr.written();
    try client.startsWith(err, "Error [io]:");
    const shown = try std.fmt.allocPrint(testing.allocator, "127.0.0.1:{d}", .{port});
    defer testing.allocator.free(shown);
    try client.contains(err, shown);
    try client.contains(err, "--listen");
    try testing.expect(std.mem.indexOf(u8, err, "listening on") == null);
}

test "the default port" {
    // Skipped (the runner counts it) when another process holds 50051,
    // also when it takes the port between the probe and the start (the
    // process checks of tests/serve run in parallel).
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(session.listen.default_flight_port) };
    var probe = address.listen(testing.io, .{}) catch return error.SkipZigTest;
    probe.deinit(testing.io);
    var s: Served = undefined;
    try s.start(&.{"--memory"}, .{ .password = "pw" });
    defer s.deinit();
    if (s.port() != session.listen.default_flight_port) {
        _ = try s.task.await(testing.io);
        return error.SkipZigTest;
    }
    {
        var c: client.Client = undefined;
        try c.connect(s.port());
        defer c.close();
        _ = try c.handshake("Basic c2NyYXRjaGRiOnB3");
        const r = try c.query("SELECT current_setting('flight_port') AS p, current_setting('listen') AS l");
        // A number, not text (sql-admin spec, "Typed setting values").
        try testing.expect(r.fields[0].type == .int);
        try testing.expectEqualStrings("50051", try client.cell(c.a(), r, 0));
        try testing.expectEqualStrings("flight=127.0.0.1:50051", try client.cell(c.a(), r, 1));
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
    try client.contains(s.stderr.written(), "listening on 127.0.0.1:50051 (Arrow Flight SQL)");
}

// TLS (server spec, "TLS"; sql-admin spec, "Bootstrap settings"; change
// tls-serve).

const ec_cert = "testdata/tls/server-ec.pem";
const ec_key = "testdata/tls/server-ec.key";

/// `SELECT 1 AS a` over TLS, trusting `ca.pem`; the client is closed.
fn queryTls(port: u16) !void {
    var c: client.Client = undefined;
    try c.connectTls(port, .{});
    defer c.close();
    _ = try c.handshake("Basic c2NyYXRjaGRiOnB3"); // scratchdb:pw
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

/// A server that failed to start: `code`, every one of `words` on stderr,
/// no `listening on` line.
fn expectStartFailure(args: []const []const u8, env: Served.Env, code: u8, words: []const []const u8) !void {
    var s: Served = undefined;
    try s.start(args, env);
    defer s.deinit();
    const got = try s.task.await(testing.io);
    const err = s.stderr.written();
    if (got != code) std.debug.print("{any}: {s}\n", .{ args, err });
    try testing.expectEqual(code, got);
    for (words) |w| try client.contains(err, w);
    try testing.expect(std.mem.indexOf(u8, err, "listening on") == null);
}

test "TLS: a TLS server, its lines and settings" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=0", "--tls-cert", ec_cert, "--tls-key=" ++ ec_key }, .{ .password = "pw" });
    defer s.deinit();
    {
        var c: client.Client = undefined;
        try c.connectTls(s.port(), .{});
        defer c.close();
        _ = try c.handshake("Basic c2NyYXRjaGRiOnB3");
        try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
        // sql-admin spec, "Paths of a TLS server": absolute, from the
        // command line.
        try testing.expectEqualStrings("true", try c.single("SELECT current_setting('tls_cert') LIKE '/%/testdata/tls/server-ec.pem' AS p"));
        try testing.expectEqualStrings("true", try c.single("SELECT current_setting('tls_key') LIKE '/%/testdata/tls/server-ec.key' AS p"));
        try testing.expectEqualStrings("command line", try c.single("SELECT source FROM information_schema.settings WHERE name = 'tls_cert'"));
        const r = try c.query("SET tls_cert = 'x.pem'");
        try client.contains(r.message, "--tls-cert");
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const err = s.stderr.written();
    const line = try std.fmt.allocPrint(testing.allocator, "listening on 127.0.0.1:{d} (Arrow Flight SQL over TLS)\nconnect: grpc+tls://127.0.0.1:{d} (user scratchdb, password from SCRATCHDB_PASSWORD)\n", .{ s.port(), s.port() });
    defer testing.allocator.free(line);
    try client.contains(err, line);
    try testing.expect(std.mem.indexOf(u8, err, "warning:") == null);
}

test "TLS: a generated password in the grpc+tls hint" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=0" }, .{ .password = "", .tls_cert = ec_cert, .tls_key = ec_key });
    defer s.deinit();
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const err = s.stderr.written();
    const hint = try std.fmt.allocPrint(testing.allocator, "connect: grpc+tls://127.0.0.1:{d} (user scratchdb, password ", .{s.port()});
    defer testing.allocator.free(hint);
    try client.contains(err, hint);
}

test "TLS: from the variables and the config file; the option wins" {
    // The variables.
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0" }, .{ .password = "pw", .tls_cert = ec_cert, .tls_key = ec_key });
        defer s.deinit();
        try queryTls(s.port());
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "(Arrow Flight SQL over TLS)");
    }
    // The config file, paths relative to it.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cwd = std.Io.Dir.cwd();
    try cwd.copyFile(ec_cert, tmp.dir, "server-ec.pem", testing.io, .{});
    try cwd.copyFile(ec_key, tmp.dir, "server-ec.key", testing.io, .{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.toml", .data = "listen = \"flight=0\"\ntls_cert = \"server-ec.pem\"\ntls_key = \"server-ec.key\"\n" });
    var cbuf: [160]u8 = undefined;
    const config = try std.fmt.bufPrint(&cbuf, "{s}/s.toml", .{dir});
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--config", config }, .{ .password = "pw" });
        defer s.deinit();
        {
            var c: client.Client = undefined;
            try c.connectTls(s.port(), .{});
            defer c.close();
            _ = try c.handshake("Basic c2NyYXRjaGRiOnB3");
            try testing.expectEqualStrings("config file", try c.single("SELECT source FROM information_schema.settings WHERE name = 'tls_key'"));
            try testing.expectEqualStrings("true", try c.single("SELECT current_setting('tls_key') LIKE '/%/server-ec.key' AS p"));
        }
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "(Arrow Flight SQL over TLS)");
    }
    // The options win over variables naming files that do not exist.
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0", "--tls-cert", ec_cert, "--tls-key", ec_key }, .{ .password = "pw", .tls_cert = "/nonexistent.pem", .tls_key = "/nonexistent.key" });
        defer s.deinit();
        try queryTls(s.port());
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
}

test "TLS: plaintext with empty variables" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=0" }, .{ .password = "pw", .tls_cert = "", .tls_key = "" });
    defer s.deinit();
    {
        var c: client.Client = undefined;
        try c.connect(s.port());
        defer c.close();
        _ = try c.handshake("Basic c2NyYXRjaGRiOnB3");
        try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
        // sql-admin spec, "A plaintext server".
        try testing.expectEqualStrings("true", try c.single("SELECT current_setting('tls_cert') IS NULL AND current_setting('tls_key') IS NULL AS n"));
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const line = try std.fmt.allocPrint(testing.allocator, "listening on 127.0.0.1:{d} (Arrow Flight SQL)\nconnect: grpc://127.0.0.1:{d}", .{ s.port(), s.port() });
    defer testing.allocator.free(line);
    try client.contains(s.stderr.written(), line);
}

test "TLS: start failures" {
    const mem = [_][]const u8{ "--memory", "--listen", "flight=0" };
    const pw: Served.Env = .{ .password = "pw" };
    // Only one of certificate and key.
    try expectStartFailure(&(mem ++ [_][]const u8{ "--tls-cert", ec_cert }), pw, 2, &.{ "--tls-cert", "--tls-key" });
    try expectStartFailure(&mem, .{ .password = "pw", .tls_key = ec_key }, 2, &.{ "--tls-cert", "--tls-key" });
    try expectStartFailure(&(mem ++ [_][]const u8{"--tls-cert"}), pw, 2, &.{"--tls-cert"});
    try expectStartFailure(&(mem ++ [_][]const u8{ "--tls-key=", "x" }), pw, 2, &.{"--tls-key"});
    // Missing files.
    try expectStartFailure(&(mem ++ [_][]const u8{ "--tls-cert", "/nonexistent/none.pem", "--tls-key", ec_key }), pw, 1, &.{ "Error [io]:", "/nonexistent/none.pem" });
    try expectStartFailure(&(mem ++ [_][]const u8{ "--tls-cert", ec_cert, "--tls-key", "/nonexistent/none.key" }), pw, 1, &.{ "Error [io]:", "/nonexistent/none.key" });
    // Files of the wrong kind.
    const Case = struct { cert: []const u8, key: []const u8, words: []const []const u8 };
    const cases = [_]Case{
        .{ .cert = ec_key, .key = ec_key, .words = &.{ ec_key, "certificate" } },
        .{ .cert = ec_cert, .key = ec_cert, .words = &.{ ec_cert, "key" } },
        .{ .cert = ec_cert, .key = "testdata/tls/encrypted.key", .words = &.{ "testdata/tls/encrypted.key", "key" } },
        .{ .cert = "testdata/tls/p521.pem", .key = "testdata/tls/p521.key", .words = &.{ "testdata/tls/p521.key", "key" } },
        .{ .cert = "testdata/tls/long-chain.pem", .key = ec_key, .words = &.{ "testdata/tls/long-chain.pem", "certificate" } },
        .{ .cert = "testdata/tls/server-rsa.pem", .key = "testdata/tls/server-rsa-pkcs1.key", .words = &.{ "testdata/tls/server-rsa-pkcs1.key", "key", "openssl pkcs8 -topk8 -nocrypt" } },
        // A key of another certificate.
        .{ .cert = ec_cert, .key = "testdata/tls/server-rsa.key", .words = &.{"does not match"} },
        .{ .cert = ec_cert, .key = "testdata/tls/other-ec.key", .words = &.{"does not match"} },
    };
    for (cases) |case| {
        try expectStartFailure(&(mem ++ [_][]const u8{ "--tls-cert", case.cert, "--tls-key", case.key }), pw, 1, &.{"Error [io]:"});
        try expectStartFailure(&(mem ++ [_][]const u8{ "--tls-cert", case.cert, "--tls-key", case.key }), pw, 1, case.words);
    }
}

test "TLS: an expired certificate starts with a warning" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=0", "--tls-cert", "testdata/tls/expired.pem", "--tls-key", "testdata/tls/expired.key" }, .{ .password = "pw" });
    defer s.deinit();
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const err = s.stderr.written();
    const warn = std.mem.indexOf(u8, err, "warning:") orelse return error.TestUnexpectedResult;
    const listening = std.mem.indexOf(u8, err, "(Arrow Flight SQL over TLS)") orelse return error.TestUnexpectedResult;
    try testing.expect(warn < listening);
    const line_end = std.mem.indexOfScalarPos(u8, err, warn, '\n').?;
    try client.contains(err[warn..line_end], "certificate");
    try client.contains(err[warn..line_end], "2001-01-01");
}

test "TLS: a config file fault" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.toml", .data = "listen = \"flight=0\"\ntls_cert = 7\n" });
    var buf: [160]u8 = undefined;
    const config = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/s.toml", .{tmp.sub_path});
    var at_buf: [180]u8 = undefined;
    const at = try std.fmt.bufPrint(&at_buf, "{s}:2:", .{config});
    try expectStartFailure(&.{ "--memory", "--config", config }, .{ .password = "pw" }, 1, &.{ at, "tls_cert" });
}

// The data directory :memory: (server spec, "Database of the server";
// change memory-data-dir).

/// `SELECT current_setting('data_dir') IS NULL` on a running server.
fn expectMemory(port: u16) !void {
    var c: client.Client = undefined;
    try c.connect(port);
    defer c.close();
    _ = try c.handshake("Basic c2NyYXRjaGRiOnB3");
    try testing.expectEqualStrings("true", try c.single("SELECT current_setting('data_dir') IS NULL AS mem"));
}

test "in memory from the config file, the option and the variable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.toml", .data = "data_dir = \":memory:\"\nlisten = \"flight=0\"\n" });
    var buf: [160]u8 = undefined;
    const config = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/s.toml", .{tmp.sub_path});
    {
        var s: Served = undefined;
        try s.start(&.{ "--config", config }, .{ .password = "pw" });
        defer s.deinit();
        try expectMemory(s.port());
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "(Arrow Flight SQL)");
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, ":memory:", .{}));
    {
        var s: Served = undefined;
        try s.start(&.{ "--data-dir", ":memory:", "--listen", "flight=0" }, .{ .password = "pw" });
        defer s.deinit();
        try expectMemory(s.port());
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--listen", "flight=0" }, .{ .password = "pw", .data_dir = ":memory:" });
        defer s.deinit();
        try expectMemory(s.port());
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, ":memory:", .{}));
    // --memory with --data-dir stays refused, also for :memory:.
    try expectStartFailure(&.{ "--memory", "--data-dir", ":memory:" }, .{ .password = "pw" }, 2, &.{ "--memory", "--data-dir" });
}

// Listening beyond localhost (server spec, "Listener selection", "Listen
// addresses", "TLS beyond localhost"; sql-admin spec, "Bootstrap
// settings"; change listen-beyond-localhost). Wildcards are reached
// through loopback, so no traffic from other machines is needed.

/// The ports of the `listening on` lines of `err`, in order.
fn listenerPorts(err: []const u8, out: []u16) ![]u16 {
    var n: usize = 0;
    var rest = err;
    while (std.mem.indexOf(u8, rest, "listening on ")) |at| {
        const line = rest[at..][0..std.mem.indexOfScalar(u8, rest[at..], '\n').?];
        const close = std.mem.indexOf(u8, line, " (").?;
        const colon = std.mem.lastIndexOfScalar(u8, line[0..close], ':').?;
        out[n] = try std.fmt.parseInt(u16, line[colon + 1 .. close], 10);
        n += 1;
        rest = rest[at + line.len ..];
    }
    return out[0..n];
}

/// Signs in as scratchdb with `pw` at `to`, runs `text`, returns its
/// single value (allocated).
fn queryAt(to: std.Io.net.IpAddress, text: []const u8) ![]const u8 {
    var c: client.Client = undefined;
    try c.connectAt(to, null);
    defer c.close();
    _ = try c.handshake("Basic c2NyYXRjaGRiOnB3"); // scratchdb:pw
    return testing.allocator.dupe(u8, try c.single(text));
}

fn expectQueryAt(to: std.Io.net.IpAddress, text: []const u8, expected: []const u8) !void {
    const got = try queryAt(to, text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

test "several listeners: a client on each, in order, stopped together" {
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=0,flight=[::1]:0" }, .{ .password = "pw" });
    defer s.deinit();
    var buf: [4]u16 = undefined;
    const ports = try listenerPorts(s.stderr.written(), &buf);
    try testing.expectEqual(@as(usize, 2), ports.len);
    try testing.expectEqual(s.port(), ports[0]);
    try expectQueryAt(.{ .ip4 = .loopback(ports[0]) }, "SELECT 1 AS a", "1");
    try expectQueryAt(.{ .ip6 = .loopback(ports[1]) }, "SELECT 1 AS a", "1");
    // sql-admin spec, "Bootstrap settings": every entry, the first port.
    try expectQueryAt(.{ .ip6 = .loopback(ports[1]) }, "SELECT current_setting('listen')", "flight=127.0.0.1:0,flight=[::1]:0");
    const first = try std.fmt.allocPrint(testing.allocator, "SELECT current_setting('flight_port') = {d}", .{ports[0]});
    defer testing.allocator.free(first);
    try expectQueryAt(.{ .ip4 = .loopback(ports[0]) }, first, "true");
    try expectQueryAt(.{ .ip4 = .loopback(ports[0]) }, "SELECT current_setting('allow_plaintext')", "false");
    try testing.expectEqual(@as(u8, 0), try s.stop());
    const err = s.stderr.written();
    const lines = try std.fmt.allocPrint(testing.allocator, "listening on 127.0.0.1:{d} (Arrow Flight SQL)\nlistening on [::1]:{d} (Arrow Flight SQL)\nconnect: grpc://127.0.0.1:{d} (user scratchdb, password from SCRATCHDB_PASSWORD)\n", .{ ports[0], ports[1], ports[0] });
    defer testing.allocator.free(lines);
    try client.contains(err, lines);
    try testing.expect(std.mem.indexOf(u8, err, "warning:") == null);
}

test "two free ports on one address; LOCALHOST; the normal form of an IPv6 address" {
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0,flight=0" }, .{ .password = "pw" });
        defer s.deinit();
        var buf: [4]u16 = undefined;
        const ports = try listenerPorts(s.stderr.written(), &buf);
        try testing.expectEqual(@as(usize, 2), ports.len);
        try testing.expect(ports[0] != ports[1]);
        try testing.expectEqual(@as(usize, 2), count(s.stderr.written(), "listening on 127.0.0.1:"));
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=LOCALHOST:0" }, .{ .password = "pw" });
        defer s.deinit();
        try client.contains(s.stderr.written(), "listening on 127.0.0.1:");
        // sql-admin spec, "Plaintext not allowed".
        try expectQueryAt(.{ .ip4 = .loopback(s.port()) }, "SELECT current_setting('allow_plaintext') || ' ' || current_setting('listen')", "false flight=127.0.0.1:0");
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=[0:0:0:0:0:0:0:1]:0" }, .{ .password = "pw" });
        defer s.deinit();
        const line = try std.fmt.allocPrint(testing.allocator, "listening on [::1]:{d} (Arrow Flight SQL)", .{s.port()});
        defer testing.allocator.free(line);
        try client.contains(s.stderr.written(), line);
        try testing.expectEqual(@as(u8, 0), try s.stop());
    }
}

test "a host without a port takes the default port" {
    // Skipped (the runner counts it) when [::1]:50051 is taken.
    const address: std.Io.net.IpAddress = .{ .ip6 = .loopback(session.listen.default_flight_port) };
    var probe = address.listen(testing.io, .{}) catch return error.SkipZigTest;
    probe.deinit(testing.io);
    var s: Served = undefined;
    try s.start(&.{ "--memory", "--listen", "flight=[::1]" }, .{ .password = "pw" });
    defer s.deinit();
    if (s.port() != session.listen.default_flight_port) {
        _ = try s.task.await(testing.io);
        return error.SkipZigTest;
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
    try client.contains(s.stderr.written(), "listening on [::1]:50051 (Arrow Flight SQL)");
}

test "every address of the machine, with --allow-plaintext and a warning" {
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0,flight=0.0.0.0:0", "--allow-plaintext" }, .{ .password = "pw" });
        defer s.deinit();
        var buf: [4]u16 = undefined;
        const ports = try listenerPorts(s.stderr.written(), &buf);
        try testing.expectEqual(@as(usize, 2), ports.len);
        try expectQueryAt(.{ .ip4 = .loopback(ports[1]) }, "SELECT 1 AS a", "1");
        try expectQueryAt(.{ .ip4 = .loopback(ports[1]) }, "SELECT current_setting('allow_plaintext') AND typeof(current_setting('allow_plaintext')) = 'BOOLEAN'", "true");
        try expectQueryAt(.{ .ip4 = .loopback(ports[1]) }, "SELECT source FROM information_schema.settings WHERE name = 'allow_plaintext'", "command line");
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const err = s.stderr.written();
        try testing.expectEqual(@as(usize, 1), count(err, "warning:"));
        const warning = std.mem.indexOf(u8, err, "warning:").?;
        const line = err[warning..][0..std.mem.indexOfScalar(u8, err[warning..], '\n').?];
        try client.contains(line, "0.0.0.0:0");
        try client.contains(line, "clear text");
        try testing.expect(warning < std.mem.indexOf(u8, err, "listening on").?);
        const shown = try std.fmt.allocPrint(testing.allocator, "listening on 0.0.0.0:{d} (Arrow Flight SQL)", .{ports[1]});
        defer testing.allocator.free(shown);
        try client.contains(err, shown);
    }
    {
        // A wildcard first: the hint names loopback.
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=[::]:0", "--allow-plaintext" }, .{ .password = "pw" });
        defer s.deinit();
        try expectQueryAt(.{ .ip6 = .loopback(s.port()) }, "SELECT 1 AS a", "1");
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const lines = try std.fmt.allocPrint(testing.allocator, "listening on [::]:{d} (Arrow Flight SQL)\nconnect: grpc://[::1]:{d} (user scratchdb", .{ s.port(), s.port() });
        defer testing.allocator.free(lines);
        try client.contains(s.stderr.written(), lines);
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0.0.0.0:0", "--allow-plaintext" }, .{ .password = "pw" });
        defer s.deinit();
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const hint = try std.fmt.allocPrint(testing.allocator, "connect: grpc://127.0.0.1:{d} (user scratchdb", .{s.port()});
        defer testing.allocator.free(hint);
        try client.contains(s.stderr.written(), hint);
    }
    {
        // The hint names the first listener.
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=[::1]:0,flight=0" }, .{ .password = "pw" });
        defer s.deinit();
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const hint = try std.fmt.allocPrint(testing.allocator, "connect: grpc://[::1]:{d} (user scratchdb, password from SCRATCHDB_PASSWORD)", .{s.port()});
        defer testing.allocator.free(hint);
        try client.contains(s.stderr.written(), hint);
    }
}

test "local listeners need no permission; with TLS beyond localhost no warning" {
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0,flight=[::1]:0", "--allow-plaintext" }, .{ .password = "pw" });
        defer s.deinit();
        try expectQueryAt(.{ .ip4 = .loopback(s.port()) }, "SELECT current_setting('allow_plaintext')", "true");
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try testing.expect(std.mem.indexOf(u8, s.stderr.written(), "warning:") == null);
    }
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0.0.0.0:0" }, .{ .password = "pw", .tls_cert = ec_cert, .tls_key = ec_key });
        defer s.deinit();
        try queryTls(s.port());
        try testing.expectEqual(@as(u8, 0), try s.stop());
        const err = s.stderr.written();
        const line = try std.fmt.allocPrint(testing.allocator, "listening on 0.0.0.0:{d} (Arrow Flight SQL over TLS)", .{s.port()});
        defer testing.allocator.free(line);
        try client.contains(err, line);
        try testing.expect(std.mem.indexOf(u8, err, "warning:") == null);
    }
}

test "plaintext allowed by the variable and the config file; the variable wins; bad values" {
    try expectStartFailure(&.{ "--memory", "--listen", "flight=0.0.0.0:0" }, .{ .password = "pw" }, 2, &.{ "0.0.0.0:0", "--tls-cert", "--allow-plaintext" });
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0.0.0.0:0" }, .{ .password = "pw", .allow_plaintext = "TRUE" });
        defer s.deinit();
        try expectQueryAt(.{ .ip4 = .loopback(s.port()) }, "SELECT source FROM information_schema.settings WHERE name = 'allow_plaintext'", "environment");
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "listening on 0.0.0.0:");
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.toml", .data = "listen = \"flight=0.0.0.0:0\"\nallow_plaintext = true\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.toml", .data = "allow_plaintext = \"yes\"\n" });
    var buf: [160]u8 = undefined;
    const config = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/s.toml", .{tmp.sub_path});
    var bad_buf: [160]u8 = undefined;
    const bad = try std.fmt.bufPrint(&bad_buf, ".zig-cache/tmp/{s}/bad.toml", .{tmp.sub_path});
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--config", config }, .{ .password = "pw" });
        defer s.deinit();
        try expectQueryAt(.{ .ip4 = .loopback(s.port()) }, "SELECT source FROM information_schema.settings WHERE name = 'allow_plaintext'", "config file");
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "listening on 0.0.0.0:");
    }
    // An empty variable counts as unset: the file allows it.
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--config", config }, .{ .password = "pw", .allow_plaintext = "" });
        defer s.deinit();
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "listening on 0.0.0.0:");
    }
    try expectStartFailure(&.{ "--memory", "--config", config }, .{ .password = "pw", .allow_plaintext = "0" }, 2, &.{"--allow-plaintext"});
    try expectStartFailure(&.{ "--memory", "--listen", "flight=0" }, .{ .password = "pw", .allow_plaintext = "yes" }, 2, &.{"SCRATCHDB_ALLOW_PLAINTEXT"});
    try expectStartFailure(&.{ "--memory", "--config", bad }, .{ .password = "pw" }, 1, &.{ "bad.toml:1:", "allow_plaintext" });
    // The option wins over the variable.
    {
        var s: Served = undefined;
        try s.start(&.{ "--memory", "--listen", "flight=0.0.0.0:0", "--allow-plaintext" }, .{ .password = "pw", .allow_plaintext = "false" });
        defer s.deinit();
        try testing.expectEqual(@as(u8, 0), try s.stop());
        try client.contains(s.stderr.written(), "listening on 0.0.0.0:");
    }
}

test "the second listener cannot be bound" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var taken = try address.listen(testing.io, .{});
    defer taken.deinit(testing.io);
    const port = taken.socket.address.getPort();
    var buf: [48]u8 = undefined;
    const list = try std.fmt.bufPrint(&buf, "flight=[::1]:0,flight={d}", .{port});
    var shown_buf: [32]u8 = undefined;
    const shown = try std.fmt.bufPrint(&shown_buf, "127.0.0.1:{d}", .{port});
    try expectStartFailure(&.{ "--memory", "--listen", list }, .{ .password = "pw" }, 1, &.{ "Error [io]:", shown, "--listen" });
}
