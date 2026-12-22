//! Process checks of `scratchdb serve` (server spec; change
//! flight-sql-server, task 2.9): each test starts the built binary, reads
//! its startup lines from stderr, talks Flight SQL to it through the
//! library's `wire` client, and stops it with a signal. Run by `zig build
//! unit` with the binary's path and the test extensions' directory as
//! `serve_options`. Scenarios that need port 50051 are skipped (the test
//! runner counts them) when another process holds it.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const scratchdb = @import("scratchdb");
const options = @import("serve_options");
const http2 = scratchdb.wire.http2;
const grpc = scratchdb.wire.grpc;
const flight = scratchdb.wire.flight;
const arrow = scratchdb.wire.arrow;

const io = testing.io;
const gpa = testing.allocator;

/// A running `scratchdb serve`.
const Proc = struct {
    child: std.process.Child,
    env: std.process.Environ.Map,
    buf: [4096]u8 = undefined,
    reader: Io.File.Reader = undefined,
    /// Everything read from stderr (the startup lines, or all of it when
    /// the process ended first).
    stderr: std.ArrayList(u8) = .empty,
    /// The port of the first `listening on` line, whatever its address.
    port: u16 = 0,
    /// The ports of every `listening on` line, in order.
    ports: [16]u16 = undefined,
    listeners: usize = 0,
    /// The generated password the hint shows, if any.
    password: ?[]const u8 = null,

    /// Starts the binary with `args` and only the variables `vars`, and
    /// reads stderr until the connection hint or its end.
    fn start(p: *Proc, args: []const []const u8, vars: []const [2][]const u8) !void {
        p.* = .{ .child = undefined, .env = .init(gpa) };
        errdefer p.env.deinit();
        for (vars) |v| try p.env.put(v[0], v[1]);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, options.binary);
        try argv.appendSlice(gpa, args);
        p.child = try std.process.spawn(io, .{ .argv = argv.items, .environ_map = &p.env, .stdin = .ignore, .stdout = .ignore, .stderr = .pipe });
        p.reader = p.child.stderr.?.readerStreaming(io, &p.buf);
        while (true) {
            const line = p.reader.interface.takeDelimiterInclusive('\n') catch break;
            try p.stderr.appendSlice(gpa, line);
            if (std.mem.indexOf(u8, line, "listening on ")) |at| {
                const rest = line[at + "listening on ".len ..];
                const address = rest[0..std.mem.indexOfScalar(u8, rest, ' ').?];
                const port = try std.fmt.parseInt(u16, address[std.mem.lastIndexOfScalar(u8, address, ':').? + 1 ..], 10);
                if (p.listeners == 0) p.port = port;
                p.ports[p.listeners] = port;
                p.listeners += 1;
            }
            if (std.mem.indexOf(u8, line, "(user scratchdb, password ")) |at| {
                const rest = line[at + "(user scratchdb, password ".len ..];
                const end = std.mem.indexOfScalar(u8, rest, ')').?;
                const start_at = p.stderr.items.len - line.len + at + "(user scratchdb, password ".len;
                if (!std.mem.startsWith(u8, rest, "from ")) p.password = p.stderr.items[start_at..][0..end];
                break;
            }
            // A data directory with users: no password line follows.
            if (std.mem.indexOf(u8, line, "(users of the data directory)") != null) break;
        }
    }

    /// Reads the rest of stderr and waits for the exit.
    fn wait(p: *Proc) !std.process.Child.Term {
        while (true) {
            const line = p.reader.interface.takeDelimiterInclusive('\n') catch break;
            try p.stderr.appendSlice(gpa, line);
        }
        return p.child.wait(io);
    }

    fn signal(p: *Proc, sig: std.posix.SIG) !std.process.Child.Term {
        _ = std.posix.system.kill(p.child.id.?, sig);
        return p.wait();
    }

    fn deinit(p: *Proc) void {
        if (p.child.id != null) p.child.kill(io);
        p.stderr.deinit(gpa);
        p.env.deinit();
    }

    fn expectStderr(p: *Proc, part: []const u8) !void {
        if (std.mem.indexOf(u8, p.stderr.items, part) == null) {
            std.debug.print("no '{s}' in stderr: {s}\n", .{ part, p.stderr.items });
            return error.TestUnexpectedResult;
        }
    }
};

/// A Flight SQL client over one connection.
const Client = struct {
    stream: Io.net.Stream,
    rbuf: [32 * 1024]u8 = undefined,
    wbuf: [32 * 1024]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    http: http2.Client = undefined,
    arena: std.heap.ArenaAllocator,
    bearer: []const u8 = "",

    fn connect(c: *Client, port: u16) !void {
        return c.connectAt(.{ .ip4 = .loopback(port) });
    }

    fn connectAt(c: *Client, to: Io.net.IpAddress) !void {
        c.* = .{ .stream = try to.connect(io, .{ .mode = .stream }), .arena = .init(gpa) };
        c.reader = c.stream.reader(io, &c.rbuf);
        c.writer = c.stream.writer(io, &c.wbuf);
        c.http = .init(gpa, &c.reader.interface, &c.writer.interface);
        try c.http.start();
    }

    fn close(c: *Client) void {
        c.http.deinit();
        c.stream.close(io);
        c.arena.deinit();
    }

    /// `Handshake` as `scratchdb` with `password`; its status.
    fn handshake(c: *Client, password: []const u8) !grpc.Status {
        const a = c.arena.allocator();
        const pair = try std.fmt.allocPrint(a, "scratchdb:{s}", .{password});
        const encoded = try a.alloc(u8, std.base64.standard.Encoder.calcSize(pair.len));
        const header = try std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(encoded, pair)});
        const r = try grpc.call(&c.http, a, flight.Method.Handshake.path(), &.{.{ .name = "authorization", .value = header }}, try flight.encodeAlloc(a, flight.Handshake{}));
        if (r.status == .ok) c.bearer = r.response.header("authorization").?;
        return r.status;
    }

    /// The first value of `text`'s result as text (integers, booleans,
    /// strings), or `Error ...` with the failure's message.
    fn single(c: *Client, text: []const u8) ![]const u8 {
        const a = c.arena.allocator();
        const auth: []const grpc.Header = &.{.{ .name = "authorization", .value = c.bearer }};
        const cmd = try flight.packAlloc(a, .CommandStatementQuery, flight.CommandStatementQuery{ .query = text });
        const info = try grpc.call(&c.http, a, flight.Method.GetFlightInfo.path(), auth, try flight.encodeAlloc(a, flight.FlightDescriptor{ .type = .cmd, .cmd = cmd }));
        if (info.status != .ok) return std.fmt.allocPrint(a, "{s}: {s}", .{ @tagName(info.status), info.message });
        const ticket = (try flight.FlightInfo.decode(info.messages[0])).ticket.?;
        const got = try grpc.call(&c.http, a, flight.Method.DoGet.path(), auth, try flight.encodeAlloc(a, flight.Ticket{ .ticket = ticket }));
        if (got.status != .ok) return std.fmt.allocPrint(a, "{s}: {s}", .{ @tagName(got.status), got.message });
        var fields: []arrow.Field = &.{};
        for (got.messages, 0..) |m, i| {
            const fd = try flight.FlightData.decode(m);
            const msg = try arrow.decodeMessage(fd.data_header, fd.data_body);
            if (i == 0) {
                fields = try arrow.readSchema(a, msg);
                continue;
            }
            const b = try arrow.readBatch(a, msg, fields);
            const col = fields.len - 1;
            const x = b.columns[col];
            if (!arrow.isValid(x, 0)) return "NULL";
            return switch (fields[col].type) {
                .int => |t| if (t.bits == 64) std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i64, x.buffers[1][0..8], .little)}) else std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i32, x.buffers[1][0..4], .little)}),
                .bool => if (x.buffers[1][0] & 1 != 0) "true" else "false",
                .utf8 => x.buffers[2][@intCast(std.mem.readInt(i32, x.buffers[1][0..4], .little))..@intCast(std.mem.readInt(i32, x.buffers[1][4..8], .little))],
                else => error.TestUnexpectedResult,
            };
        }
        return "(no rows)";
    }
};

/// Skips the test (the runner counts it) when 127.0.0.1:50051 is taken.
fn needDefaultPort() !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(50051) };
    var probe = address.listen(io, .{}) catch return error.SkipZigTest;
    probe.deinit(io);
}

fn queryOnce(port: u16, password: []const u8, text: []const u8) ![]const u8 {
    return queryAt(.{ .ip4 = .loopback(port) }, password, text);
}

fn queryAt(to: Io.net.IpAddress, password: []const u8, text: []const u8) ![]const u8 {
    var c: Client = undefined;
    try c.connectAt(to);
    defer c.close();
    try testing.expectEqual(grpc.Status.ok, try c.handshake(password));
    return gpa.dupe(u8, try c.single(text));
}

fn expectExit(term: std.process.Child.Term, code: u8) !void {
    switch (term) {
        .exited => |c| try testing.expectEqual(code, c),
        else => {
            std.debug.print("expected exit code {d}, got {f}\n", .{ code, term });
            return error.TestUnexpectedResult;
        },
    }
}

const pw = [2][]const u8{ "SCRATCHDB_PASSWORD", "pw" };

test "Start and query; the default port" {
    for ([_][]const []const u8{ &.{ "serve", "--memory" }, &.{ "serve", "--memory", "--listen", "flight" } }) |args| {
        try needDefaultPort();
        var p: Proc = undefined;
        try p.start(args, &.{pw});
        defer p.deinit();
        // Taken between the probe and the start (the library's tests run
        // in parallel): a skip, too.
        if (p.port == 0 and std.mem.indexOf(u8, p.stderr.items, "50051") != null) {
            _ = try p.wait();
            return error.SkipZigTest;
        }
        try p.expectStderr("listening on 127.0.0.1:50051 (Arrow Flight SQL)");
        const one = try queryOnce(p.port, "pw", "SELECT 1 AS a");
        defer gpa.free(one);
        try testing.expectEqualStrings("1", one);
        try expectExit(try p.signal(.TERM), 0);
    }
}

test "Stop with a signal; stop with Ctrl-C" {
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=0" }, &.{pw});
        defer p.deinit();
        var c: Client = undefined;
        try c.connect(p.port);
        defer c.close();
        try testing.expectEqual(grpc.Status.ok, try c.handshake("pw"));
        try expectExit(try p.signal(.TERM), 0);
        // The connection is gone: the client's next call fails.
        const after = c.single("SELECT 1");
        try testing.expect(if (after) |text| std.mem.startsWith(u8, text, "unavailable") else |_| true);
    }
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=0" }, &.{pw});
        defer p.deinit();
        try expectExit(try p.signal(.INT), 0);
    }
}

test "The data directory is closed at the end; held by another process" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const db = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--data-dir", db, "--listen", "flight=0" }, &.{pw});
        defer p.deinit();
        // A second server on the same directory.
        {
            var q: Proc = undefined;
            try q.start(&.{ "serve", "--data-dir", db, "--listen", "flight=0" }, &.{pw});
            defer q.deinit();
            try expectExit(try q.wait(), 1);
            try q.expectStderr("Error [io]:");
            try testing.expect(std.mem.indexOf(u8, q.stderr.items, "listening on") == null);
        }
        const count = try queryOnce(p.port, "pw", "CREATE TABLE t AS SELECT 42 AS a");
        defer gpa.free(count);
        try expectExit(try p.signal(.TERM), 0);
    }
    const r = try std.process.run(gpa, io, .{ .argv = &.{ options.binary, "--data-dir", db, "-c", "SELECT a FROM t", "--format", "csv" } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try expectExit(r.term, 0);
    try testing.expectEqualStrings("a\n42\n", r.stdout);
}

test "Users made in the CLI: an admin made with ADMIN reads every table (privileges spec, Admins)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const db = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    const r = try std.process.run(gpa, io, .{ .argv = &.{ options.binary, "--data-dir", db, "-c", "CREATE USER scratchdb PASSWORD 'cli-pw' ADMIN; CREATE TABLE t AS SELECT 7 AS a" } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try expectExit(r.term, 0);
    // With users, serve makes no first admin: the CLI's signs in.
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--data-dir", db, "--listen", "flight=0" }, &.{pw});
    defer p.deinit();
    try p.expectStderr("(users of the data directory)");
    const a = try queryOnce(p.port, "cli-pw", "SELECT a FROM t");
    defer gpa.free(a);
    try testing.expectEqualStrings("7", a);
    try expectExit(try p.signal(.TERM), 0);
}

test "Ports: a chosen one, the explicit host, from the variable and the config file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.toml", .data = "listen = \"flight=0\"\n" });
    var buf: [128]u8 = undefined;
    const config = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/s.toml", .{tmp.sub_path});
    const cases = [_]struct { args: []const []const u8, vars: []const [2][]const u8 }{
        .{ .args = &.{ "serve", "--memory", "--listen", "flight=0" }, .vars = &.{pw} },
        .{ .args = &.{ "serve", "--memory", "--listen", "flight=127.0.0.1:0" }, .vars = &.{pw} },
        .{ .args = &.{ "serve", "--memory", "--config", config }, .vars = &.{pw} },
        .{ .args = &.{ "serve", "--memory" }, .vars = &.{ pw, .{ "SCRATCHDB_LISTEN", "flight=0" } } },
    };
    for (cases) |case| {
        var p: Proc = undefined;
        try p.start(case.args, case.vars);
        defer p.deinit();
        try testing.expect(p.port != 0 and p.port != 50051);
        const one = try queryOnce(p.port, "pw", "SELECT 1 AS a");
        defer gpa.free(one);
        try testing.expectEqualStrings("1", one);
        // Not reachable on other addresses. Linux routes all of 127/8 to
        // the loopback interface, so a server bound to 127.0.0.1 refuses
        // 127.0.0.2 at once and one bound to 0.0.0.0 accepts it. macOS
        // has only 127.0.0.1 configured: a connect to 127.0.0.2 waits for
        // the 75-second connect timeout (std.Io has no connect timeout
        // yet), so the check runs on Linux only, as on every CI push.
        if (builtin.os.tag == .linux) {
            const other: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 2 }, .port = p.port } };
            if (other.connect(io, .{ .mode = .stream })) |s| {
                s.close(io);
                return error.TestUnexpectedResult;
            } else |_| {}
        }
        try expectExit(try p.signal(.TERM), 0);
    }
}

test "Port already taken" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var taken = try address.listen(io, .{});
    defer taken.deinit(io);
    var buf: [32]u8 = undefined;
    const port = taken.socket.address.getPort();
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--memory", "--listen", try std.fmt.bufPrint(&buf, "flight={d}", .{port}) }, &.{pw});
    defer p.deinit();
    try expectExit(try p.wait(), 1);
    try p.expectStderr("Error [io]:");
    try p.expectStderr(buf["flight=".len..][0..std.fmt.count("{d}", .{port})]);
    try p.expectStderr("--listen");
    try testing.expect(std.mem.indexOf(u8, p.stderr.items, "listening on") == null);
}

test "Passwords: generated, new per start, from the environment, an empty variable" {
    var first: [24]u8 = undefined;
    for ([_][]const [2][]const u8{ &.{}, &.{.{ "SCRATCHDB_PASSWORD", "" }} }, 0..) |vars, i| {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=0" }, vars);
        defer p.deinit();
        const password = p.password.?;
        try testing.expectEqual(@as(usize, 24), password.len);
        for (password) |ch| try testing.expect(std.ascii.isAlphanumeric(ch));
        const one = try queryOnce(p.port, password, "SELECT 1 AS a");
        defer gpa.free(one);
        try testing.expectEqualStrings("1", one);
        if (i == 0) @memcpy(&first, password) else try testing.expect(!std.mem.eql(u8, &first, password));
        try expectExit(try p.signal(.TERM), 0);
    }
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--memory", "--listen", "flight=0" }, &.{.{ "SCRATCHDB_PASSWORD", "s3cret-pw" }});
    defer p.deinit();
    try p.expectStderr("(user scratchdb, password from SCRATCHDB_PASSWORD)");
    const one = try queryOnce(p.port, "s3cret-pw", "SELECT 1 AS a");
    defer gpa.free(one);
    try testing.expectEqualStrings("1", one);
    try expectExit(try p.signal(.TERM), 0);
    try testing.expect(std.mem.indexOf(u8, p.stderr.items, "s3cret-pw") == null);
}

test "LOAD over Flight SQL, of a valid test extension" {
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--memory", "--listen", "flight=0" }, &.{pw});
    defer p.deinit();
    const path = try std.fs.path.join(gpa, &.{ options.extension_dir, "hello.sdbx" });
    defer gpa.free(path);
    const text = try std.fmt.allocPrint(gpa, "LOAD '{s}'", .{path});
    defer gpa.free(text);
    const failed = try queryOnce(p.port, "pw", text);
    defer gpa.free(failed);
    try testing.expect(std.mem.startsWith(u8, failed, "invalid_argument: Error [binding]:"));
    try testing.expect(std.mem.indexOf(u8, failed, "LOAD") != null and std.mem.indexOf(u8, failed, "server") != null);
    try expectExit(try p.signal(.TERM), 0);
}

test "TLS: the binary serves over TLS, and its CLI connects with grpc+tls://" {
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--memory", "--listen", "flight=0", "--tls-cert", "testdata/tls/server-ec.pem", "--tls-key", "testdata/tls/server-ec.key" }, &.{pw});
    defer p.deinit();
    try p.expectStderr("(Arrow Flight SQL over TLS)");
    try p.expectStderr("connect: grpc+tls://127.0.0.1:");
    var buf: [64]u8 = undefined;
    const uri = try std.fmt.bufPrint(&buf, "grpc+tls://localhost:{d}", .{p.port});
    const r = try std.process.run(gpa, io, .{ .argv = &.{ options.binary, "--connect", uri, "--tls-ca", "testdata/tls/ca.pem", "--password", "pw", "-c", "SELECT 1 AS a", "--format", "csv" } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try expectExit(r.term, 0);
    try testing.expectEqualStrings("a\n1\n", r.stdout);
    try expectExit(try p.signal(.TERM), 0);
}

test "TLS: a missing key file stops the start" {
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--memory", "--listen", "flight=0", "--tls-cert", "testdata/tls/server-ec.pem", "--tls-key", "/nonexistent/none.key" }, &.{pw});
    defer p.deinit();
    try expectExit(try p.wait(), 1);
    try p.expectStderr("Error [io]:");
    try p.expectStderr("/nonexistent/none.key");
    try testing.expect(std.mem.indexOf(u8, p.stderr.items, "listening on") == null);
}

// Listening beyond localhost (server spec, "Listener selection", "Listen
// addresses", "TLS beyond localhost"; change listen-beyond-localhost):
// wildcards are reached through loopback, so no traffic from other
// machines is needed.

test "Several listeners: a client on each, then a stop" {
    var p: Proc = undefined;
    try p.start(&.{ "serve", "--memory", "--listen", "flight=0,flight=[::1]:0" }, &.{pw});
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.listeners);
    const one = try queryAt(.{ .ip4 = .loopback(p.ports[0]) }, "pw", "SELECT 1 AS a");
    defer gpa.free(one);
    try testing.expectEqualStrings("1", one);
    const two = try queryAt(.{ .ip6 = .loopback(p.ports[1]) }, "pw", "SELECT current_setting('listen')");
    defer gpa.free(two);
    try testing.expectEqualStrings("flight=127.0.0.1:0,flight=[::1]:0", two);
    try expectExit(try p.signal(.TERM), 0);
}

test "Every address of the machine: refused without TLS, served with --allow-plaintext or TLS" {
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=0.0.0.0:0" }, &.{pw});
        defer p.deinit();
        try expectExit(try p.wait(), 2);
        try p.expectStderr("--allow-plaintext");
        try testing.expect(std.mem.indexOf(u8, p.stderr.items, "listening on") == null);
    }
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=0.0.0.0:0", "--allow-plaintext" }, &.{pw});
        defer p.deinit();
        try p.expectStderr("warning:");
        try p.expectStderr("listening on 0.0.0.0:");
        const one = try queryOnce(p.port, "pw", "SELECT current_setting('allow_plaintext')");
        defer gpa.free(one);
        try testing.expectEqualStrings("true", one);
        try expectExit(try p.signal(.TERM), 0);
    }
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=[::]:0", "--allow-plaintext" }, &.{pw});
        defer p.deinit();
        try p.expectStderr("listening on [::]:");
        const one = try queryAt(.{ .ip6 = .loopback(p.port) }, "pw", "SELECT 1 AS a");
        defer gpa.free(one);
        try testing.expectEqualStrings("1", one);
        try expectExit(try p.signal(.TERM), 0);
    }
    {
        var p: Proc = undefined;
        try p.start(&.{ "serve", "--memory", "--listen", "flight=0.0.0.0:0", "--tls-cert", "testdata/tls/server-ec.pem", "--tls-key", "testdata/tls/server-ec.key" }, &.{pw});
        defer p.deinit();
        try p.expectStderr("listening on 0.0.0.0:");
        try p.expectStderr("(Arrow Flight SQL over TLS)");
        try testing.expect(std.mem.indexOf(u8, p.stderr.items, "warning:") == null);
        var buf: [64]u8 = undefined;
        const uri = try std.fmt.bufPrint(&buf, "grpc+tls://localhost:{d}", .{p.port});
        const r = try std.process.run(gpa, io, .{ .argv = &.{ options.binary, "--connect", uri, "--tls-ca", "testdata/tls/ca.pem", "--password", "pw", "-c", "SELECT 1 AS a", "--format", "csv" } });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try expectExit(r.term, 0);
        try testing.expectEqualStrings("a\n1\n", r.stdout);
        try expectExit(try p.signal(.TERM), 0);
    }
}
