//! Tests of the server over sockets: a `Server` on a free port of
//! 127.0.0.1, clients through `wire.http2.Client` and `wire.grpc.call`
//! (flight-sql and server specs of flight-sql-server).
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const session = @import("../session.zig");
const wire = @import("../wire.zig");
const http2 = wire.http2;
const grpc = wire.grpc;
const flight = wire.flight;
const arrow = wire.arrow;
const Server = @import("../server.zig").Server;

const password = "compat-pw";
/// base64 of `scratchdb:compat-pw`, without its `=`.
const basic = "Basic c2NyYXRjaGRiOmNvbXBhdC1wdw";

const Fixture = struct {
    db: session.Database,
    server: Server,
    run: std.Io.Future(void),

    fn start(f: *Fixture) !void {
        return f.startIn(null);
    }

    /// With a data directory at `dir` (else in memory).
    fn startIn(f: *Fixture, dir: ?[]const u8) !void {
        f.db = session.Database.init(testing.allocator, testing.io, .{});
        errdefer f.db.deinit();
        if (dir) |path| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var d: @import("../types.zig").Diagnostic = .{ .arena = arena_state.allocator() };
            try f.db.openDirectory(path, &d);
        }
        f.server = try Server.init(testing.allocator, testing.io, &f.db, password, 0);
        f.run = try testing.io.concurrent(Server.run, .{&f.server});
    }

    fn stop(f: *Fixture) void {
        f.server.stop();
        f.run.await(testing.io);
        f.server.deinit();
        f.db.deinit();
    }
};

pub const Client = struct {
    stream: std.Io.net.Stream,
    rbuf: [32 * 1024]u8 = undefined,
    wbuf: [32 * 1024]u8 = undefined,
    reader: std.Io.net.Stream.Reader = undefined,
    writer: std.Io.net.Stream.Writer = undefined,
    http: http2.Client = undefined,
    arena: std.heap.ArenaAllocator,
    /// `Bearer <token>` after `handshake`.
    bearer: []const u8 = "",

    pub fn connect(c: *Client, port: u16) !void {
        return c.connectWindow(port, null);
    }

    /// With the stream and connection window `window` (HTTP/2's default
    /// 65,535 bytes at least), so that a client that stops reading stops
    /// the server's sending soon.
    pub fn connectWindow(c: *Client, port: u16, window: ?u32) !void {
        const to: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        c.* = .{ .stream = try to.connect(testing.io, .{ .mode = .stream }), .arena = .init(testing.allocator) };
        c.reader = c.stream.reader(testing.io, &c.rbuf);
        c.writer = c.stream.writer(testing.io, &c.wbuf);
        c.http = .init(testing.allocator, &c.reader.interface, &c.writer.interface);
        if (window) |w| c.http.window = w;
        try c.http.start();
    }

    pub fn close(c: *Client) void {
        c.http.deinit();
        c.stream.close(testing.io);
        c.arena.deinit();
    }

    pub fn a(c: *Client) Allocator {
        return c.arena.allocator();
    }

    fn call(c: *Client, method: flight.Method, authorization: ?[]const u8, request: []const u8) !grpc.Reply {
        const headers: []const grpc.Header = if (authorization) |v| &.{.{ .name = "authorization", .value = v }} else &.{};
        return grpc.call(&c.http, c.a(), method.path(), headers, request);
    }

    pub fn handshake(c: *Client, authorization: ?[]const u8) !grpc.Reply {
        const r = try c.call(.Handshake, authorization, try flight.encodeAlloc(c.a(), flight.Handshake{}));
        if (r.status == .ok) c.bearer = r.response.header("authorization") orelse "";
        return r;
    }

    fn info(c: *Client, authorization: ?[]const u8, command: flight.Command, message: anytype) !grpc.Reply {
        const cmd = try flight.packAlloc(c.a(), command, message);
        const d = try flight.encodeAlloc(c.a(), flight.FlightDescriptor{ .type = .cmd, .cmd = cmd });
        return c.call(.GetFlightInfo, authorization, d);
    }

    pub const Rows = struct {
        status: grpc.Status,
        message: []const u8,
        fields: []const arrow.Field = &.{},
        batches: []const arrow.RecordBatch = &.{},
        total_records: i64 = -1,
        /// The schema `GetFlightInfo` returned.
        info_fields: []const arrow.Field = &.{},
        /// The longest `FlightData` message.
        longest: usize = 0,

        fn count(r: Rows) usize {
            var n: usize = 0;
            for (r.batches) |b| n += b.length;
            return n;
        }

        /// The sum of the first column, an `Int64`.
        fn sum(r: Rows) i64 {
            var n: i64 = 0;
            for (r.batches) |b| {
                for (0..b.length) |i| n += std.mem.readInt(i64, b.columns[0].buffers[1][i * 8 ..][0..8], .little);
            }
            return n;
        }
    };

    /// `GetFlightInfo` of `text`, then `DoGet` of its ticket.
    pub fn query(c: *Client, text: []const u8) !Rows {
        const r = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = text });
        if (r.status != .ok) return .{ .status = r.status, .message = r.message };
        const fi = try flight.FlightInfo.decode(r.messages[0]);
        var rows = try c.doGet(fi.ticket.?);
        rows.total_records = fi.total_records;
        var schema: arrow.StreamReader = .{ .bytes = fi.schema };
        rows.info_fields = try arrow.readSchema(c.a(), (try schema.next()).?);
        return rows;
    }

    fn doGet(c: *Client, ticket: []const u8) !Rows {
        var st = try c.startGet(ticket);
        return c.finishGet(&st);
    }

    /// The ticket of a statement query's `FlightInfo`.
    fn ticketOf(c: *Client, text: []const u8) ![]const u8 {
        const r = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = text });
        if (r.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ text, r.message });
            return error.TestUnexpectedResult;
        }
        return (try flight.FlightInfo.decode(r.messages[0])).ticket.?;
    }

    /// Sends a `DoGet` without reading its reply.
    fn startGet(c: *Client, ticket: []const u8) !http2.Client.State {
        const headers: []const grpc.Header = &.{.{ .name = "authorization", .value = c.bearer }};
        return grpc.begin(&c.http, c.a(), flight.Method.DoGet.path(), headers, try flight.encodeAlloc(c.a(), flight.Ticket{ .ticket = ticket }));
    }

    /// Reads a `DoGet`'s reply: its batches also when it failed after
    /// them.
    fn finishGet(c: *Client, st: *http2.Client.State) !Rows {
        const r = try grpc.end(&c.http, c.a(), st);
        var fields: []arrow.Field = &.{};
        var batches: std.ArrayList(arrow.RecordBatch) = .empty;
        var longest: usize = 0;
        for (r.messages, 0..) |m, i| {
            longest = @max(longest, m.len);
            const fd = try flight.FlightData.decode(m);
            const msg = try arrow.decodeMessage(fd.data_header, fd.data_body);
            if (i == 0) {
                fields = try arrow.readSchema(c.a(), msg);
            } else try batches.append(c.a(), try arrow.readBatch(c.a(), msg, fields));
        }
        return .{ .status = r.status, .message = r.message, .fields = fields, .batches = batches.items, .longest = longest };
    }

    /// The value of a one-row, one-column query, as text.
    pub fn single(c: *Client, text: []const u8) ![]const u8 {
        const r = try c.query(text);
        if (r.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ text, r.message });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(usize, 1), r.count());
        return cell(c.a(), r, r.fields.len - 1);
    }

    pub fn exec(c: *Client, text: []const u8) !void {
        const r = try c.query(text);
        if (r.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ text, r.message });
            return error.TestUnexpectedResult;
        }
    }
};

/// The first row's value of column `col`, as text.
pub fn cell(a: Allocator, r: Client.Rows, col: usize) ![]const u8 {
    const b = r.batches[0];
    const x = b.columns[col];
    if (!arrow.isValid(x, 0)) return "NULL";
    return switch (r.fields[col].type) {
        .int => |t| switch (t.bits) {
            64 => std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i64, x.buffers[1][0..8], .little)}),
            32 => std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i32, x.buffers[1][0..4], .little)}),
            else => error.TestUnexpectedResult,
        },
        .bool => if (x.buffers[1][0] & 1 != 0) "true" else "false",
        .decimal => |t| if (t.scale == 0) std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i128, x.buffers[1][0..16], .little)}) else error.TestUnexpectedResult,
        .utf8 => x.buffers[2][@intCast(std.mem.readInt(i32, x.buffers[1][0..4], .little))..@intCast(std.mem.readInt(i32, x.buffers[1][4..8], .little))],
        else => error.TestUnexpectedResult,
    };
}

pub fn startsWith(text: []const u8, prefix: []const u8) !void {
    if (!std.mem.startsWith(u8, text, prefix)) {
        std.debug.print("expected a message starting with {s}, got {s}\n", .{ prefix, text });
        return error.TestUnexpectedResult;
    }
}

pub fn contains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("expected a message containing {s}, got {s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

test "handshakes and bearer tokens" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();

    // Successful handshake, credentials without padding.
    const ok = try c.handshake(basic);
    try testing.expectEqual(grpc.Status.ok, ok.status);
    try startsWith(c.bearer, "Bearer ");
    try testing.expectEqual(@as(usize, 7 + 64), c.bearer.len);
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
    // Two handshakes, two tokens.
    const first = c.bearer;
    _ = try c.handshake("Basic c2NyYXRjaGRiOmNvbXBhdC1wdw==");
    try testing.expect(!std.mem.eql(u8, first, c.bearer));
    c.bearer = first;

    // Wrong password, unknown user, malformed credentials.
    const wrong = try c.handshake("Basic c2NyYXRjaGRiOndyb25n");
    try testing.expectEqual(grpc.Status.unauthenticated, wrong.status);
    try contains(wrong.message, "password authentication failed");
    const postgres = try c.handshake("Basic cG9zdGdyZXM6Y29tcGF0LXB3"); // postgres:compat-pw
    try testing.expectEqual(grpc.Status.unauthenticated, postgres.status);
    try contains(postgres.message, "scratchdb");
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.handshake(null)).status);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.handshake("Basic !!!")).status);
    c.bearer = first;

    // Calls without a token, with an unknown one, with Basic credentials.
    const q: flight.CommandStatementQuery = .{ .query = "SELECT 1" };
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.info(null, .CommandStatementQuery, q)).status);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.info("Bearer not-a-token", .CommandStatementQuery, q)).status);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.info(basic, .CommandStatementQuery, q)).status);
}

test "statement queries: rows, an empty result, tickets" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);

    const r = try c.query("SELECT i, 'x' || i AS s FROM range(5000) AS t(i)");
    try testing.expectEqual(grpc.Status.ok, r.status);
    try testing.expectEqual(@as(usize, 5000), r.count());
    // Not known before the query runs (design D5 of streamed-results).
    try testing.expectEqual(@as(i64, -1), r.total_records);
    try testing.expectEqualStrings("s", r.fields[1].name);
    for (r.batches) |b| try testing.expect(b.length <= 2048);

    const empty = try c.query("SELECT 1 AS a WHERE false");
    try testing.expectEqual(@as(usize, 1), empty.fields.len);
    try testing.expectEqual(@as(usize, 0), empty.count());

    // DDL and DML return their results like queries.
    try c.exec("CREATE TABLE t (id INTEGER)");
    try testing.expectEqualStrings("2", try c.single("INSERT INTO t VALUES (1), (2)"));

    // A ticket is redeemed once.
    const fi_reply = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = "SELECT 1" });
    const ticket = (try flight.FlightInfo.decode(fi_reply.messages[0])).ticket.?;
    try testing.expectEqual(grpc.Status.ok, (try c.doGet(ticket)).status);
    try testing.expectEqual(grpc.Status.not_found, (try c.doGet(ticket)).status);

    // One statement per call.
    const two = try c.query("SELECT 1; SELECT 2");
    try testing.expectEqual(grpc.Status.invalid_argument, two.status);
    try startsWith(two.message, "Error [syntax]:");
}

test "a token is a session" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    // Token B comes over a second connection.
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);

    // Settings persist across calls of one token, and are per token.
    try c.exec("SET TimeZone = 'Asia/Tokyo'");
    try testing.expectEqualStrings("Asia/Tokyo", try c.single("SHOW TimeZone"));
    try testing.expectEqualStrings("false", try d.single("SELECT current_setting('TimeZone') = 'Asia/Tokyo' AS same"));
    // Tables are shared.
    try c.exec("CREATE TABLE t (id INTEGER)");
    try c.exec("INSERT INTO t VALUES (1), (2)");
    try testing.expectEqualStrings("2", try d.single("SELECT count(*) AS n FROM t"));
    // Global settings reach open sessions.
    try c.exec("SET GLOBAL memory_limit = '2GiB'");
    try testing.expectEqualStrings("2.0 GiB", try d.single("SHOW memory_limit"));
    try c.exec("RESET GLOBAL memory_limit");
    // A transaction across calls.
    try c.exec("BEGIN");
    try c.exec("INSERT INTO t VALUES (3)");
    try testing.expectEqualStrings("2", try d.single("SELECT count(*) AS n FROM t"));
    try c.exec("COMMIT");
    try testing.expectEqualStrings("3", try d.single("SELECT count(*) AS n FROM t"));

    // Closing rolls back, and the token is gone.
    try c.exec("BEGIN");
    try c.exec("CREATE TABLE gone (a INTEGER)");
    const action = try flight.encodeAlloc(c.a(), flight.Action{ .type = "CloseSession" });
    const closed = try c.call(.DoAction, c.bearer, action);
    try testing.expectEqual(grpc.Status.ok, closed.status);
    const result = try flight.ActionResult.decode(closed.messages[0]);
    try testing.expectEqual(flight.CloseStatus.closed, (try flight.CloseSessionResult.decode(result.body)).status);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.query("SELECT 1")).status);
    const gone = try d.query("SELECT * FROM gone");
    try testing.expectEqual(grpc.Status.invalid_argument, gone.status);
    try startsWith(gone.message, "Error [binding]:");
    try testing.expectEqual(@as(usize, 1), f.server.registry.count());
}

test "errors as gRPC status" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);

    const cases = [_][2][]const u8{
        .{ "SELEC 1", "Error [syntax]:" },
        .{ "SELECT foo", "Error [binding]:" },
        .{ "SELECT CAST('abc' AS INTEGER)", "Error [type]:" },
        .{ "SELECT 1 / 0", "Error [execution]:" },
        .{ "SELECT * FROM 'testdata/does_not_exist.parquet'", "Error [io]:" },
    };
    for (cases, 0..) |case, i| {
        const r = try c.query(case[0]);
        try testing.expectEqual(grpc.Status.invalid_argument, r.status);
        try startsWith(r.message, case[1]);
        if (i == 1) try contains(r.message, "foo");
        if (i == 3) {
            try contains(r.message, "Hint:");
            try contains(r.message, "NULLIF");
        }
    }
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));

    try c.exec("CREATE TABLE nn (id INTEGER NOT NULL)");
    const nn = try c.query("INSERT INTO nn VALUES (NULL)");
    try testing.expectEqual(grpc.Status.failed_precondition, nn.status);
    try startsWith(nn.message, "Error [constraint]:");
    try contains(nn.message, "id");

    try c.exec("BEGIN");
    try c.exec("CREATE TABLE cc (a INTEGER)");
    try d.exec("BEGIN");
    try d.exec("CREATE TABLE cc (b INTEGER)");
    try c.exec("COMMIT");
    const conflict = try d.query("COMMIT");
    try testing.expectEqual(grpc.Status.aborted, conflict.status);
    try startsWith(conflict.message, "Error [conflict]:");

    try c.exec("SET GLOBAL memory_limit = '8MiB'");
    // A result is streamed, not held: the query itself must need the
    // memory.
    const big = try c.query("SELECT length(string_agg(generate_series::VARCHAR, ',')) AS n FROM generate_series(1, 5000000)");
    try testing.expectEqual(grpc.Status.resource_exhausted, big.status);
    try contains(big.message, "memory limit");
    try c.exec("RESET GLOBAL memory_limit");
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

test "server information and unsupported commands" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);

    const SqlInfo = struct {
        ids: []const u32,
        pub fn encode(s: @This(), w: wire.protobuf.Writer) !void {
            try flight.encodeSqlInfo(s.ids, w);
        }
    };
    inline for (.{ .{ &[_]u32{ 0, 8 }, 2 }, .{ &[_]u32{}, 7 }, .{ &[_]u32{ 0, 999999 }, 1 } }) |case| {
        const r = try c.info(c.bearer, .CommandGetSqlInfo, SqlInfo{ .ids = case[0] });
        try testing.expectEqual(grpc.Status.ok, r.status);
        const fi = try flight.FlightInfo.decode(r.messages[0]);
        const rows = try c.doGet(fi.ticket.?);
        try testing.expectEqual(@as(usize, case[1]), rows.count());
        try testing.expectEqualStrings("info_name", rows.fields[0].name);
    }

    const Empty = struct {
        pub fn encode(_: @This(), _: anytype) !void {}
    };
    const substrait = try c.info(c.bearer, .CommandStatementSubstraitPlan, Empty{});
    try testing.expectEqual(grpc.Status.unimplemented, substrait.status);
    try contains(substrait.message, "Substrait");
    const tables = try c.info(c.bearer, .CommandGetTables, Empty{});
    try testing.expectEqual(grpc.Status.unimplemented, tables.status);
    try contains(tables.message, "CommandGetTables");
    const unknown_any = try flight.encodeAlloc(c.a(), flight.Any{ .type_url = "type.googleapis.com/x.Unknown" });
    const unknown = try c.call(.GetFlightInfo, c.bearer, try flight.encodeAlloc(c.a(), flight.FlightDescriptor{ .type = .cmd, .cmd = unknown_any }));
    try testing.expectEqual(grpc.Status.unimplemented, unknown.status);
    try contains(unknown.message, "x.Unknown");
    const begin = try c.call(.DoAction, c.bearer, try flight.encodeAlloc(c.a(), flight.Action{ .type = "BeginTransaction" }));
    try testing.expectEqual(grpc.Status.unimplemented, begin.status);
    try contains(begin.message, "BeginTransaction");
    try testing.expectEqual(grpc.Status.unimplemented, (try c.call(.ListFlights, c.bearer, "")).status);
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

test "stop ends idle connections and refuses new ones" {
    var f: Fixture = undefined;
    try f.start();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
    const port = f.server.port;
    f.stop();
    // The connection is gone, and nothing listens any more.
    try testing.expect(if (c.query("SELECT 1")) |_| false else |_| true);
    const to: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    try testing.expect(if (to.connect(testing.io, .{ .mode = .stream })) |s| blk: {
        s.close(testing.io);
        break :blk false;
    } else |_| true);
}

test "statement queries and their results" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);

    // Query.
    const q = try c.query("SELECT id, name FROM (VALUES (1, 'alice'), (2, 'bob')) AS t(id, name) ORDER BY id");
    try testing.expectEqual(@as(usize, 2), q.info_fields.len);
    try testing.expectEqualStrings("id", q.info_fields[0].name);
    try testing.expectEqualStrings("name", q.info_fields[1].name);
    try testing.expectEqual(@as(i64, -1), q.total_records);
    try testing.expectEqual(@as(usize, 2), q.count());
    try testing.expectEqualStrings("1", try cell(c.a(), q, 0));
    try testing.expectEqualStrings("alice", try cell(c.a(), q, 1));
    // Empty result.
    const empty = try c.query("SELECT 1 AS a WHERE false");
    try testing.expectEqualStrings("a", empty.info_fields[0].name);
    try testing.expectEqual(@as(i64, -1), empty.total_records);
    try testing.expectEqual(@as(usize, 0), empty.count());
    // DDL through a statement query, without DoGet.
    const ddl = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = "CREATE TABLE q (id INTEGER)" });
    try testing.expectEqual(grpc.Status.ok, ddl.status);
    var ddl_schema: arrow.StreamReader = .{ .bytes = (try flight.FlightInfo.decode(ddl.messages[0])).schema };
    try testing.expectEqual(@as(usize, 0), (try arrow.readSchema(c.a(), (try ddl_schema.next()).?)).len);
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) AS n FROM q"));
    // Insert through a statement query.
    const insert = try c.query("INSERT INTO q VALUES (1), (2)");
    try testing.expectEqual(@as(i64, 1), insert.total_records);
    try testing.expectEqualStrings("count", insert.fields[0].name);
    try testing.expectEqualStrings("2", try cell(c.a(), insert, 0));

    // Ticket of another session; a ticket that was never issued.
    const fi_reply = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = "SELECT 1 AS a" });
    const ticket = (try flight.FlightInfo.decode(fi_reply.messages[0])).ticket.?;
    try testing.expectEqual(grpc.Status.not_found, (try d.doGet(ticket)).status);
    const mine = try c.doGet(ticket);
    try testing.expectEqualStrings("1", try cell(c.a(), mine, 0));
    try testing.expectEqual(grpc.Status.not_found, (try c.doGet("nope")).status);
    // No statement.
    const none = try c.query("  -- nothing");
    try testing.expectEqual(grpc.Status.invalid_argument, none.status);
    try startsWith(none.message, "Error [syntax]:");

    // Large result.
    const large = try c.query("SELECT generate_series AS v FROM generate_series(1, 1000000)");
    try testing.expectEqual(@as(usize, 1000000), large.count());
    var sum: i64 = 0;
    for (large.batches) |b| {
        try testing.expect(b.length <= 2048);
        for (0..b.length) |i| sum += std.mem.readInt(i64, b.columns[0].buffers[1][i * 8 ..][0..8], .little);
    }
    try testing.expectEqual(@as(i64, 500000500000), sum);
    // Long strings: no message above 4 MiB.
    const long = try c.query("SELECT repeat('x', 1000000) AS s FROM generate_series(1, 20)");
    try testing.expectEqual(@as(usize, 20), long.count());
    try testing.expect(long.longest <= 4 << 20);
    try testing.expectEqual(@as(usize, 1000000), (try cell(c.a(), long, 0)).len);
    // Error while the query runs, after the first rows (Streamed
    // results): GetFlightInfo succeeds, the stream ends with the error.
    const failed = try c.query("SELECT 1 / (generate_series - 100000) AS x FROM generate_series(1, 200000)");
    try testing.expectEqual(grpc.Status.invalid_argument, failed.status);
    try startsWith(failed.message, "Error [execution]:");
    try testing.expect(failed.batches.len >= 1);
    try testing.expect(failed.count() < 100000);
    // A query that does not bind: no ticket.
    const unbound = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = "SELECT nope FROM (VALUES (1)) AS t(a)" });
    try testing.expectEqual(grpc.Status.invalid_argument, unbound.status);
    try startsWith(unbound.message, "Error [binding]:");
    try testing.expectEqual(@as(usize, 0), unbound.messages.len);
    // An interval too long for nanoseconds fails the stream.
    const long_iv = try c.query("SELECT INTERVAL '3000000 hours' AS iv");
    try testing.expectEqual(grpc.Status.invalid_argument, long_iv.status);
    try startsWith(long_iv.message, "Error [execution]:");
    try contains(long_iv.message, "INTERVAL");
    const fits = try c.query("SELECT INTERVAL '2000000 hours' AS iv");
    try testing.expectEqual(grpc.Status.ok, fits.status);
    try testing.expectEqual(@as(i64, 7200000000000000000), std.mem.readInt(i64, fits.batches[0].columns[0].buffers[1][8..16], .little));
    // Another session runs while a result is held.
    const held = try c.info(c.bearer, .CommandStatementQuery, flight.CommandStatementQuery{ .query = "SELECT generate_series FROM generate_series(1, 1000000)" });
    try testing.expectEqualStrings("1", try d.single("SELECT 1 AS a"));
    try testing.expectEqual(@as(usize, 1000000), (try c.doGet((try flight.FlightInfo.decode(held.messages[0])).ticket.?)).count());

    // Table column of type VARCHAR; column names as the CLI shows them.
    try c.exec("CREATE TABLE p (id INTEGER, name VARCHAR)");
    try c.exec("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')");
    const names = try c.query("SELECT name FROM p ORDER BY id");
    try testing.expect(names.fields[0].type == .utf8);
    try testing.expectEqualStrings("alice", try cell(c.a(), names, 0));
    const columns = try c.query("SELECT 1 + 1, 2 AS \"Two words\"");
    try testing.expectEqualStrings("1 + 1", columns.fields[0].name);
    try testing.expectEqualStrings("Two words", columns.fields[1].name);
}

test "connections: two clients, no HTTP/2, a request too large" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();

    // A connection that is no HTTP/2 is closed.
    {
        const to: std.Io.net.IpAddress = .{ .ip4 = .loopback(f.server.port) };
        const raw = try to.connect(testing.io, .{ .mode = .stream });
        defer raw.close(testing.io);
        var wbuf: [256]u8 = undefined;
        var w = raw.writer(testing.io, &wbuf);
        try w.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
        try w.interface.flush();
        var rbuf: [256]u8 = undefined;
        var r = raw.reader(testing.io, &rbuf);
        // Whatever comes (a GOAWAY), the connection ends.
        _ = r.interface.discardRemaining() catch {};
    }

    // Two clients at once.
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);
    try c.exec("CREATE TABLE t AS SELECT 1 AS a");
    try d.exec("INSERT INTO t VALUES (2)");
    try testing.expectEqualStrings("3", try c.single("SELECT sum(a) AS s FROM t"));

    // A request too large: the prefix declares 300 MiB.
    const prefix = grpc.prefix(300 << 20);
    const r = try c.http.call(c.a(), &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = flight.Method.GetFlightInfo.path() },
        .{ .name = ":authority", .value = "localhost" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "te", .value = "trailers" },
        .{ .name = "authorization", .value = c.bearer },
    }, &prefix);
    try testing.expectEqualStrings("8", r.header("grpc-status").?); // RESOURCE_EXHAUSTED
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

/// Holds the first query that leaves the database lock until released
/// (`Database.test_running`; design D6 of concurrent-queries); waits end
/// after 10 s.
const HoldFirst = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    taken: bool = false,
    entered: bool = false,
    released: bool = false,
    timed_out: bool = false,

    const wait_time: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

    fn run(ctx: *anyopaque) void {
        const h: *HoldFirst = @ptrCast(@alignCast(ctx));
        const io = testing.io;
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        if (h.taken) return;
        h.taken = true;
        h.entered = true;
        h.cond.broadcast(io);
        while (!h.released) h.cond.waitTimeout(io, &h.mutex, wait_time) catch {
            h.timed_out = true;
            return;
        };
    }

    fn awaitEntered(h: *HoldFirst) bool {
        const io = testing.io;
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        while (!h.entered) h.cond.waitTimeout(io, &h.mutex, wait_time) catch return false;
        return true;
    }

    fn release(h: *HoldFirst) void {
        const io = testing.io;
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        h.released = true;
        h.cond.broadcast(io);
    }
};

/// A client's query on a thread of its own.
const QueryThread = struct {
    client: *Client,
    text: []const u8,
    value: ?[]const u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn work(q: *QueryThread) void {
        defer q.done.store(true, .release);
        q.value = q.client.single(q.text) catch null;
    }
};

test "a running query does not hold up another client (flight-sql spec, Flight SQL over gRPC)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);
    try c.exec("CREATE TABLE t AS SELECT 1 AS a");

    var hold: HoldFirst = .{};
    f.db.test_running = .{ .ctx = &hold, .run = HoldFirst.run };
    var q: QueryThread = .{ .client = &c, .text = "SELECT sum(a) AS s FROM t" };
    const thread = try std.Thread.spawn(.{}, QueryThread.work, .{&q});
    try testing.expect(hold.awaitEntered());
    try d.exec("INSERT INTO t VALUES (2)");
    try testing.expectEqualStrings("3", try d.single("SELECT sum(a) AS s FROM t"));
    try testing.expect(!q.done.load(.acquire));
    hold.release();
    thread.join();
    try testing.expect(!hold.timed_out);
    try testing.expectEqualStrings("1", q.value orelse return error.TestUnexpectedResult);
}

// Streamed results (flight-sql spec, "Statement queries", "Streamed
// results"; persistence spec, "Checkpoints"; design D2 to D5 of
// streamed-results).

test "queries are bound at GetFlightInfo and run at DoGet" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);
    try c.exec("CREATE TABLE t AS SELECT 1 AS a");
    // The data as of GetFlightInfo.
    const ticket = try c.ticketOf("SELECT sum(a) AS s FROM t");
    try d.exec("INSERT INTO t VALUES (2)");
    try testing.expectEqualStrings("1", try cell(c.a(), try c.doGet(ticket), 0));
    try testing.expectEqualStrings("3", try c.single("SELECT sum(a) AS s FROM t"));
    // Bound in a transaction that ended before the ticket was redeemed.
    try c.exec("BEGIN");
    try c.exec("INSERT INTO t VALUES (4)");
    const in_tx = try c.ticketOf("SELECT sum(a) AS s FROM t");
    try c.exec("ROLLBACK");
    try testing.expectEqualStrings("7", try cell(c.a(), try c.doGet(in_tx), 0));
    try testing.expectEqualStrings("3", try c.single("SELECT sum(a) AS s FROM t"));
    // SHOW TABLES is a query too.
    const show = try c.query("SHOW TABLES");
    try testing.expectEqual(grpc.Status.ok, show.status);
    try testing.expectEqual(@as(i64, -1), show.total_records);
    try testing.expectEqual(@as(usize, 4), show.info_fields.len);
    try testing.expectEqualStrings("table_name", show.info_fields[2].name);
    try testing.expectEqual(@as(usize, 1), show.count());
}

/// Set when a streamed query first waits for its client.
const StreamFull = struct {
    hit: std.atomic.Value(bool) = .init(false),

    fn hook(s: *StreamFull) session.Database.Hook {
        return .{ .ctx = s, .run = run };
    }

    fn run(ctx: *anyopaque) void {
        const s: *StreamFull = @ptrCast(@alignCast(ctx));
        s.hit.store(true, .release);
    }
};

/// Waits up to 10 s for `flag`.
fn awaitFlag(flag: *const std.atomic.Value(bool)) bool {
    for (0..10_000) |_| {
        if (flag.load(.acquire)) return true;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    return false;
}

/// A client's statements on a thread of its own: each must succeed; the
/// last one's single value is kept.
const Statements = struct {
    client: *Client,
    texts: []const []const u8,
    value: ?[]const u8 = null,
    failed: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    fn work(s: *Statements) void {
        defer s.done.store(true, .release);
        for (s.texts, 0..) |text, i| {
            if (i + 1 == s.texts.len) {
                s.value = s.client.single(text) catch null;
                if (s.value == null) s.failed = true;
            } else s.client.exec(text) catch {
                s.failed = true;
                return;
            };
        }
    }
};

fn runningQueries(db: *session.Database) usize {
    db.lock.lockUncancelable(db.io);
    defer db.lock.unlock(db.io);
    return db.running;
}

test "a client that stops reading holds up only its own query, also CHECKPOINT (flight-sql and persistence specs)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/db", .{tmp.sub_path});
    var f: Fixture = undefined;
    try f.startIn(dir);
    defer f.stop();
    var full: StreamFull = .{};
    f.db.test_stream_full = full.hook();
    var c: Client = undefined;
    try c.connectWindow(f.server.port, 65535);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);

    var get = try c.startGet(try c.ticketOf("SELECT generate_series AS v FROM generate_series(1, 3000000)"));
    // A reads nothing; its query fills the buffer and waits.
    try testing.expect(awaitFlag(&full.hit));
    var b: Statements = .{ .client = &d, .texts = &.{ "CREATE TABLE t AS SELECT 1 AS a", "CHECKPOINT", "SELECT count(*) AS n FROM t" } };
    const thread = try std.Thread.spawn(.{}, Statements.work, .{&b});
    const done = awaitFlag(&b.done);
    // Read in any case, so that a failure does not leave B waiting.
    const rows = try c.finishGet(&get);
    thread.join();
    try testing.expect(done);
    try testing.expect(!b.failed);
    try testing.expectEqualStrings("1", b.value.?);
    try testing.expectEqual(grpc.Status.ok, rows.status);
    try testing.expectEqual(@as(usize, 3000000), rows.count());
    try testing.expectEqual(@as(i64, 4500001500000), rows.sum());
    // The checkpoint emptied the log.
    try testing.expectEqual(@as(u64, 8), (try tmp.dir.statFile(testing.io, "db/scratchdb.wal", .{})).size);
}

test "a client that goes away ends its query (flight-sql spec, Streamed results)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var full: StreamFull = .{};
    f.db.test_stream_full = full.hook();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try d.handshake(basic);
    {
        var c: Client = undefined;
        try c.connectWindow(f.server.port, 65535);
        defer c.close();
        _ = try c.handshake(basic);
        _ = try c.startGet(try c.ticketOf("SELECT generate_series AS v FROM generate_series(1, 3000000)"));
        try testing.expect(awaitFlag(&full.hit));
    }
    try d.exec("CHECKPOINT");
    try testing.expectEqualStrings("1", try d.single("SELECT 1 AS a"));
    var ended = false;
    for (0..10_000) |_| {
        if (runningQueries(&f.db) == 0) {
            ended = true;
            break;
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(ended);
}
