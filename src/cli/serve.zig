//! `scratchdb serve` (server spec; design D10 of flight-sql-server): the
//! options after `serve`, the data directory rule (`--memory` or a data
//! directory), the listener list (`--listen`, else `SCRATCHDB_LISTEN`, else
//! the config key `listen`), the password (`SCRATCHDB_PASSWORD`, else
//! generated), the two startup lines, and a stop on SIGINT or SIGTERM.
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

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try io.stdout.writeAll(run_mod.usage);
            return 0;
        } else if (std.mem.eql(u8, arg, "--memory")) {
            memory = true;
        } else if (optionValue(args, &i, "--listen")) |value| {
            listen_text = value orelse return usageError(io, "option --listen needs a value", .{});
            listen_source = .command_line;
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
    const chosen = listen orelse session.listen.Listen{};
    // `parse` refuses a list with every protocol off.
    const port = chosen.flight orelse return usageError(io, "at least one protocol must listen", .{});

    var password_buf: [24]u8 = undefined;
    const from_env = if (io.password) |p| p.len > 0 else false;
    const password: []const u8 = if (from_env) io.password.? else blk: {
        password_buf = server_mod.sessions.generatePassword(io.system) catch {
            try io.stderr.writeAll("Error [internal]: no secure random source for the server password\n");
            return 1;
        };
        break :blk &password_buf;
    };

    var server = server_mod.Server.init(gpa, io.system, &db, password, port) catch |err| {
        try io.stderr.print("Error [io]: cannot listen on 127.0.0.1:{d}: {s}; choose another port with --listen\n", .{ port, @errorName(err) });
        return 1;
    };
    defer server.deinit();
    try db.startServing(chosen, listen_source, server.port);

    // Handlers before the announcement (AGENTS.md, "Client protocol notes").
    const control = io.control orelse blk: {
        installSignalHandlers();
        break :blk &signal_control;
    };
    try io.stderr.print("listening on 127.0.0.1:{d} (Arrow Flight SQL)\n", .{server.port});
    if (from_env) {
        try io.stderr.print("connect: grpc://127.0.0.1:{d} (user scratchdb, password from SCRATCHDB_PASSWORD)\n", .{server.port});
    } else {
        try io.stderr.print("connect: grpc://127.0.0.1:{d} (user scratchdb, password {s})\n", .{ server.port, password });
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
        try db.loadConfig(try std.fs.path.join(a, &.{ dir, session.config.data_dir_file }), .data_dir, d);
    }
    if (data_dir) |dir| {
        try db.openDirectory(dir, d);
    } else if (!memory) return error.NoDatabase;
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

    fn start(s: *Served, args: []const []const u8, env: struct { data_dir: ?[]const u8 = null, password: ?[]const u8 = null }) !void {
        s.* = .{ .stderr = .init(testing.allocator), .stdout = .init(testing.allocator) };
        s.task = try testing.io.concurrent(runIt, .{ s, args, env.data_dir, env.password });
        // Until the startup lines are out, or `run` ended early.
        while (s.control.port.load(.acquire) == 0) try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }

    fn runIt(s: *Served, args: []const []const u8, data_dir: ?[]const u8, password: ?[]const u8) anyerror!u8 {
        const code = try run(testing.allocator, args, .{ .system = testing.io, .stdin = &s.in, .stdout = &s.stdout.writer, .stderr = &s.stderr.writer, .data_dir = data_dir, .password = password, .control = &s.control });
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
    try client.contains(err, entry[7..]);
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
        try testing.expectEqualStrings("50051", try client.cell(c.a(), r, 0));
        try testing.expectEqualStrings("flight=127.0.0.1:50051", try client.cell(c.a(), r, 1));
    }
    try testing.expectEqual(@as(u8, 0), try s.stop());
    try client.contains(s.stderr.written(), "listening on 127.0.0.1:50051 (Arrow Flight SQL)");
}
