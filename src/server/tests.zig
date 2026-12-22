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
const tls = @import("tls.zig");

const password = "compat-pw";
/// base64 of `scratchdb:compat-pw`, without its `=`.
const basic = "Basic c2NyYXRjaGRiOmNvbXBhdC1wdw";

const Fixture = struct {
    db: session.Database,
    server: Server,
    run: std.Io.Future(void),
    /// The certificate and key of a TLS server.
    pair: ?tls.Pair = null,

    fn start(f: *Fixture) !void {
        return f.startIn(null);
    }

    /// A server in memory speaking TLS with `testdata/tls/<name>.pem` and
    /// `<name>.key`.
    fn startTls(f: *Fixture, name: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var d: @import("../types.zig").Diagnostic = .{ .arena = a };
        f.pair = try tls.load(testing.allocator, testing.io, try std.fmt.allocPrint(a, "testdata/tls/{s}.pem", .{name}), try std.fmt.allocPrint(a, "testdata/tls/{s}.key", .{name}), &d);
        errdefer f.pair.?.deinit(testing.allocator);
        return f.startWith(null, &f.pair.?);
    }

    /// With a data directory at `dir` (else in memory).
    fn startIn(f: *Fixture, dir: ?[]const u8) !void {
        f.pair = null;
        return f.startWith(dir, null);
    }

    fn startWith(f: *Fixture, dir: ?[]const u8, pair: ?*tls.Pair) !void {
        f.db = session.Database.init(testing.allocator, testing.io, .{});
        errdefer f.db.deinit();
        if (dir) |path| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var d: @import("../types.zig").Diagnostic = .{ .arena = arena_state.allocator() };
            try f.db.openDirectory(path, &d);
        }
        // Light hashes: tests sign in many times in debug builds (design
        // D5 of users-and-sign-in).
        f.db.password_params = session.users.test_params;
        if (!f.db.hasUsers()) {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var d: @import("../types.zig").Diagnostic = .{ .arena = arena_state.allocator() };
            try f.db.firstAdmin(password, &d);
        }
        f.server = try Server.init(testing.allocator, testing.io, &f.db, &.{.{ .ip4 = .loopback(0) }}, pair, null);
        f.run = try testing.io.concurrent(Server.run, .{&f.server});
    }

    fn stop(f: *Fixture) void {
        f.server.stop();
        f.run.await(testing.io);
        f.server.deinit();
        f.db.deinit();
        if (f.pair) |*p| p.deinit(testing.allocator);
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
    /// With TLS (`connectTls`): the connection and its cleartext reader
    /// and writer, which HTTP/2 uses.
    secure: ?tls.lib.Connection = null,
    crbuf: [32 * 1024]u8 = undefined,
    cwbuf: [32 * 1024]u8 = undefined,
    creader: tls.lib.Connection.Reader = undefined,
    cwriter: tls.lib.Connection.Writer = undefined,

    pub const TlsOptions = struct {
        /// The roots to trust; null: none.
        ca: ?[]const u8 = "testdata/tls/ca.pem",
        host: []const u8 = "127.0.0.1",
        suites: []const tls.lib.config.CipherSuite = tls.lib.config.cipher_suites.all,
        alpn: []const []const u8 = tls.alpn,
        diagnostic: ?*tls.lib.config.Client.Diagnostic = null,
        /// Key updates after this many records (design D2's test).
        max_encrypt_seq: ?u64 = null,
    };

    /// Connects over TLS; fails when the handshake fails.
    pub fn connectTls(c: *Client, port: u16, o: TlsOptions) !void {
        const to: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        c.* = .{ .stream = try to.connect(testing.io, .{ .mode = .stream }), .arena = .init(testing.allocator) };
        errdefer {
            c.stream.close(testing.io);
            c.arena.deinit();
        }
        c.reader = c.stream.reader(testing.io, &c.rbuf);
        c.writer = c.stream.writer(testing.io, &c.wbuf);
        var roots: std.crypto.Certificate.Bundle = .empty;
        defer roots.deinit(testing.allocator);
        const now = std.Io.Clock.real.now(testing.io);
        if (o.ca) |path| try roots.addCertsFromFilePath(testing.allocator, testing.io, now, std.Io.Dir.cwd(), path);
        var rng = try tls.Random.init(testing.io);
        c.secure = try tls.lib.client(&c.reader.interface, &c.writer.interface, .{
            .rng = rng.random(),
            .now = now,
            .host = o.host,
            .root_ca = roots,
            .cipher_suites = o.suites,
            .alpn_protocols = o.alpn,
            .diagnostic = o.diagnostic,
        });
        if (o.max_encrypt_seq) |m| c.secure.?.max_encrypt_seq = m;
        c.creader = c.secure.?.reader(&c.crbuf);
        c.cwriter = c.secure.?.writer(&c.cwbuf);
        c.http = .init(testing.allocator, &c.creader.interface, &c.cwriter.interface);
        try c.http.start();
    }

    pub fn connect(c: *Client, port: u16) !void {
        return c.connectWindow(port, null);
    }

    /// With the stream and connection window `window` (HTTP/2's default
    /// 65,535 bytes at least), so that a client that stops reading stops
    /// the server's sending soon.
    pub fn connectWindow(c: *Client, port: u16, window: ?u32) !void {
        return c.connectAt(.{ .ip4 = .loopback(port) }, window);
    }

    /// To the address `to` (change listen-beyond-localhost).
    pub fn connectAt(c: *Client, to: std.Io.net.IpAddress, window: ?u32) !void {
        c.* = .{ .stream = try to.connect(testing.io, .{ .mode = .stream }), .arena = .init(testing.allocator) };
        c.reader = c.stream.reader(testing.io, &c.rbuf);
        c.writer = c.stream.writer(testing.io, &c.wbuf);
        c.http = .init(testing.allocator, &c.reader.interface, &c.writer.interface);
        if (window) |w| c.http.window = w;
        try c.http.start();
    }

    pub fn close(c: *Client) void {
        c.http.deinit();
        if (c.secure) |*sc| sc.close() catch {};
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

    /// A call with the bearer token and `extra` headers.
    fn callWith(c: *Client, method: flight.Method, extra: []const grpc.Header, request: []const u8) !grpc.Reply {
        const headers = try std.mem.concat(c.a(), grpc.Header, &.{ &.{.{ .name = "authorization", .value = c.bearer }}, extra });
        return grpc.call(&c.http, c.a(), method.path(), headers, request);
    }

    /// `GetFlightInfo` of a statement query with `extra` headers.
    fn infoWith(c: *Client, text: []const u8, extra: []const grpc.Header) !grpc.Reply {
        const cmd = try flight.packAlloc(c.a(), .CommandStatementQuery, flight.CommandStatementQuery{ .query = text });
        return c.callWith(.GetFlightInfo, extra, try flight.encodeAlloc(c.a(), flight.FlightDescriptor{ .type = .cmd, .cmd = cmd }));
    }

    /// The action `CancelFlightInfo` of the `FlightInfo` in `info_bytes`:
    /// the reply, and the status it answered when it succeeded.
    fn cancelInfo(c: *Client, info_bytes: []const u8) !struct { grpc.Reply, flight.CancelStatus } {
        const body = try flight.encodeAlloc(c.a(), flight.CancelFlightInfoRequest{ .info = try flight.FlightInfo.decode(info_bytes) });
        const r = try c.callWith(.DoAction, &.{}, try flight.encodeAlloc(c.a(), flight.Action{ .type = "CancelFlightInfo", .body = body }));
        if (r.status != .ok) return .{ r, .unspecified };
        try testing.expectEqual(@as(usize, 1), r.messages.len);
        const result = try flight.ActionResult.decode(r.messages[0]);
        return .{ r, (try flight.CancelFlightInfoResult.decode(result.body)).status };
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
        return c.startGetWith(ticket, &.{});
    }

    /// With `extra` headers.
    fn startGetWith(c: *Client, ticket: []const u8, extra: []const grpc.Header) !http2.Client.State {
        const headers = try std.mem.concat(c.a(), grpc.Header, &.{ &.{.{ .name = "authorization", .value = c.bearer }}, extra });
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

    /// `DoPut` with `command`: the descriptor, then the schema and one
    /// batch of `values`, if any.
    fn doPut(c: *Client, command: flight.Command, message: anytype, values: ?Values) !grpc.Reply {
        const cmd = try flight.packAlloc(c.a(), command, message);
        const descriptor: flight.FlightDescriptor = .{ .type = .cmd, .cmd = cmd };
        var messages: std.ArrayList([]const u8) = .empty;
        if (values) |v| {
            const schema = try arrow.schemaMessage(c.a(), v.fields);
            try messages.append(c.a(), try flight.encodeAlloc(c.a(), flight.FlightData{ .descriptor = descriptor, .data_header = schema }));
            const batch = try arrow.batchMessage(c.a(), v.length, v.columns);
            const body = try std.mem.concat(c.a(), u8, batch.parts);
            try messages.append(c.a(), try flight.encodeAlloc(c.a(), flight.FlightData{ .data_header = batch.metadata, .data_body = body }));
        } else try messages.append(c.a(), try flight.encodeAlloc(c.a(), flight.FlightData{ .descriptor = descriptor }));
        const headers: []const grpc.Header = &.{.{ .name = "authorization", .value = c.bearer }};
        return grpc.callMessages(&c.http, c.a(), flight.Method.DoPut.path(), headers, messages.items);
    }

    pub const Update = struct { status: grpc.Status, message: []const u8, count: i64 = 0 };

    fn updateOf(r: grpc.Reply) !Update {
        if (r.status != .ok) return .{ .status = r.status, .message = r.message };
        try testing.expectEqual(@as(usize, 1), r.messages.len);
        const put = try flight.PutResult.decode(r.messages[0]);
        return .{ .status = .ok, .message = "", .count = (try flight.DoPutUpdateResult.decode(put.app_metadata)).record_count };
    }

    /// A statement update whose request stream stays open until the
    /// answer has come, as the Flight SQL JDBC driver sends it.
    pub fn updateOpen(c: *Client, text: []const u8) !Update {
        const cmd = try flight.packAlloc(c.a(), .CommandStatementUpdate, flight.CommandStatementUpdate{ .query = text });
        const first = try flight.encodeAlloc(c.a(), flight.FlightData{ .descriptor = .{ .type = .cmd, .cmd = cmd } });
        const headers: []const grpc.Header = &.{.{ .name = "authorization", .value = c.bearer }};
        var st = try grpc.beginEnding(&c.http, c.a(), flight.Method.DoPut.path(), headers, &.{first}, false);
        return updateOf(try grpc.end(&c.http, c.a(), &st));
    }

    /// A statement update.
    pub fn update(c: *Client, text: []const u8) !Update {
        return updateOf(try c.doPut(.CommandStatementUpdate, flight.CommandStatementUpdate{ .query = text }, null));
    }

    /// The record count of a statement update that must succeed.
    pub fn updateCount(c: *Client, text: []const u8) !i64 {
        const u = try c.update(text);
        if (u.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ text, u.message });
            return error.TestUnexpectedResult;
        }
        return u.count;
    }

    pub const Prepared = struct {
        status: grpc.Status,
        message: []const u8,
        handle: []const u8 = "",
        dataset: []const arrow.Field = &.{},
        parameters: []const arrow.Field = &.{},
    };

    /// `CreatePreparedStatement`.
    pub fn prepare(c: *Client, text: []const u8) !Prepared {
        const body = try flight.packAlloc(c.a(), .ActionCreatePreparedStatementRequest, flight.ActionCreatePreparedStatementRequest{ .query = text });
        const r = try c.call(.DoAction, c.bearer, try flight.encodeAlloc(c.a(), flight.Action{ .type = "CreatePreparedStatement", .body = body }));
        if (r.status != .ok) return .{ .status = r.status, .message = r.message };
        try testing.expectEqual(@as(usize, 1), r.messages.len);
        const any = try flight.Any.decode((try flight.ActionResult.decode(r.messages[0])).body);
        try testing.expectEqual(flight.Command.ActionCreatePreparedStatementResult, any.command().?);
        const p = try flight.ActionCreatePreparedStatementResult.decode(any.value);
        return .{ .status = .ok, .message = "", .handle = p.handle, .dataset = try c.schemaOf(p.dataset_schema), .parameters = try c.schemaOf(p.parameter_schema) };
    }

    /// The handle of a statement that must prepare.
    pub fn handleOf(c: *Client, text: []const u8) ![]const u8 {
        const p = try c.prepare(text);
        if (p.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ text, p.message });
            return error.TestUnexpectedResult;
        }
        return p.handle;
    }

    fn schemaOf(c: *Client, bytes: []const u8) ![]const arrow.Field {
        var r: arrow.StreamReader = .{ .bytes = bytes };
        return arrow.readSchema(c.a(), (try r.next()).?);
    }

    /// `ClosePreparedStatement`.
    pub fn closePrepared(c: *Client, handle: []const u8) !grpc.Reply {
        const body = try flight.packAlloc(c.a(), .ActionClosePreparedStatementRequest, flight.PreparedStatementHandle{ .handle = handle });
        return c.call(.DoAction, c.bearer, try flight.encodeAlloc(c.a(), flight.Action{ .type = "ClosePreparedStatement", .body = body }));
    }

    /// `DoPut` with `CommandPreparedStatementQuery`: values bound.
    pub fn bind(c: *Client, handle: []const u8, values: ?Values) !grpc.Reply {
        return c.doPut(.CommandPreparedStatementQuery, flight.PreparedStatementHandle{ .handle = handle }, values);
    }

    /// `DoPut` with `CommandPreparedStatementUpdate`.
    pub fn executeUpdate(c: *Client, handle: []const u8, values: ?Values) !Update {
        return updateOf(try c.doPut(.CommandPreparedStatementUpdate, flight.PreparedStatementHandle{ .handle = handle }, values));
    }

    /// `GetFlightInfo` of a prepared statement, then `DoGet`.
    pub fn executeQuery(c: *Client, handle: []const u8) !Rows {
        const r = try c.info(c.bearer, .CommandPreparedStatementQuery, flight.PreparedStatementHandle{ .handle = handle });
        if (r.status != .ok) return .{ .status = r.status, .message = r.message };
        const fi = try flight.FlightInfo.decode(r.messages[0]);
        var rows = try c.doGet(fi.ticket.?);
        rows.total_records = fi.total_records;
        return rows;
    }

    /// The value of a prepared query's one row and last column, as text.
    pub fn executeSingle(c: *Client, handle: []const u8) ![]const u8 {
        const r = try c.executeQuery(handle);
        if (r.status != .ok) {
            std.debug.print("{s}\n", .{r.message});
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(usize, 1), r.count());
        return cell(c.a(), r, r.fields.len - 1);
    }

    /// `GetFlightInfo` of a metadata command, then `DoGet` of its ticket.
    pub fn meta(c: *Client, command: flight.Command, message: anytype) !Rows {
        const r = try c.info(c.bearer, command, message);
        if (r.status != .ok) return .{ .status = r.status, .message = r.message };
        const fi = try flight.FlightInfo.decode(r.messages[0]);
        var rows = try c.doGet(fi.ticket.?);
        rows.total_records = fi.total_records;
        var schema: arrow.StreamReader = .{ .bytes = fi.schema };
        rows.info_fields = try arrow.readSchema(c.a(), (try schema.next()).?);
        return rows;
    }

    /// The rows of a metadata command that must succeed, each as its
    /// first `n` columns' values joined by `|` (`Utf8` or `Int32`).
    pub fn metaText(c: *Client, command: flight.Command, message: anytype, n: usize) ![]const []const u8 {
        const r = try c.meta(command, message);
        if (r.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ @tagName(command), r.message });
            return error.TestUnexpectedResult;
        }
        return rowTexts(c.a(), r, n);
    }

    pub fn exec(c: *Client, text: []const u8) !void {
        const r = try c.query(text);
        if (r.status != .ok) {
            std.debug.print("{s}: {s}\n", .{ text, r.message });
            return error.TestUnexpectedResult;
        }
    }
};

/// Parameter values for a `DoPut`: fields and one batch.
pub const Values = struct {
    fields: []const arrow.Field,
    columns: []const arrow.Array,
    length: usize,
};

const int64_type: arrow.Type = .{ .int = .{ .bits = 64, .signed = true } };

/// An `Int64` array; null entries are NULL.
fn int64s(a: Allocator, values: []const ?i64) !arrow.Array {
    const data = try a.alloc(u8, values.len * 8);
    const validity = try a.alloc(u8, (values.len + 7) / 8);
    @memset(validity, 0);
    var nulls: usize = 0;
    for (values, 0..) |v, i| {
        std.mem.writeInt(i64, data[i * 8 ..][0..8], v orelse 0, .little);
        if (v != null) validity[i / 8] |= @as(u8, 1) << @intCast(i % 8) else nulls += 1;
    }
    return .{ .length = values.len, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, data }) };
}

/// A `Utf8` array; null entries are NULL.
fn utf8s(a: Allocator, values: []const ?[]const u8) !arrow.Array {
    const offsets = try a.alloc(u8, (values.len + 1) * 4);
    const validity = try a.alloc(u8, (values.len + 7) / 8);
    @memset(validity, 0);
    var data: std.ArrayList(u8) = .empty;
    var nulls: usize = 0;
    std.mem.writeInt(i32, offsets[0..4], 0, .little);
    for (values, 0..) |v, i| {
        if (v) |text| {
            try data.appendSlice(a, text);
            validity[i / 8] |= @as(u8, 1) << @intCast(i % 8);
        } else nulls += 1;
        std.mem.writeInt(i32, offsets[(i + 1) * 4 ..][0..4], @intCast(data.items.len), .little);
    }
    return .{ .length = values.len, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, offsets, data.items }) };
}

/// One `Int64` parameter column.
fn oneInt(a: Allocator, values: []const ?i64) !Values {
    return .{ .fields = try a.dupe(arrow.Field, &.{.{ .name = "$1", .type = int64_type }}), .columns = try a.dupe(arrow.Array, &.{try int64s(a, values)}), .length = values.len };
}

/// One `Utf8` parameter column.
fn oneText(a: Allocator, values: []const ?[]const u8) !Values {
    return .{ .fields = try a.dupe(arrow.Field, &.{.{ .name = "$1", .type = .utf8 }}), .columns = try a.dupe(arrow.Array, &.{try utf8s(a, values)}), .length = values.len };
}

/// An `Int64` and a `Utf8` parameter column.
fn intAndText(a: Allocator, ids: []const ?i64, names: []const ?[]const u8) !Values {
    return .{
        .fields = try a.dupe(arrow.Field, &.{ .{ .name = "$1", .type = int64_type }, .{ .name = "$2", .type = .utf8 } }),
        .columns = try a.dupe(arrow.Array, &.{ try int64s(a, ids), try utf8s(a, names) }),
        .length = ids.len,
    };
}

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

/// Every row's first `n` values as text, joined by `|`.
pub fn rowTexts(a: Allocator, r: Client.Rows, n: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (r.batches) |b| {
        for (0..b.length) |row| {
            var line: std.ArrayList(u8) = .empty;
            for (0..n) |col| {
                if (col > 0) try line.append(a, '|');
                const x = b.columns[col];
                if (!arrow.isValid(x, row)) {
                    try line.appendSlice(a, "NULL");
                    continue;
                }
                switch (r.fields[col].type) {
                    .utf8 => {
                        const o = x.buffers[1];
                        const from: usize = @intCast(std.mem.readInt(i32, o[row * 4 ..][0..4], .little));
                        const to: usize = @intCast(std.mem.readInt(i32, o[(row + 1) * 4 ..][0..4], .little));
                        try line.appendSlice(a, x.buffers[2][from..to]);
                    },
                    .int => try line.print(a, "{d}", .{std.mem.readInt(i32, x.buffers[1][row * 4 ..][0..4], .little)}),
                    else => return error.TestUnexpectedResult,
                }
            }
            try out.append(a, line.items);
        }
    }
    return out.items;
}

/// The Arrow schema in the `table_schema` (column 4) of row `row`.
fn tableSchemaOf(a: Allocator, r: Client.Rows, row: usize) ![]const arrow.Field {
    const x = r.batches[0].columns[4];
    const o = x.buffers[1];
    const from: usize = @intCast(std.mem.readInt(i32, o[row * 4 ..][0..4], .little));
    const to: usize = @intCast(std.mem.readInt(i32, o[(row + 1) * 4 ..][0..4], .little));
    var reader: arrow.StreamReader = .{ .bytes = x.buffers[2][from..to] };
    return arrow.readSchema(a, (try reader.next()).?);
}

fn expectLines(expected: []const []const u8, actual: []const []const u8) !void {
    if (expected.len != actual.len) {
        std.debug.print("expected {d} rows, got {d}:\n", .{ expected.len, actual.len });
        for (actual) |l| std.debug.print("  {s}\n", .{l});
        return error.TestUnexpectedResult;
    }
    for (expected, actual) |e, x| try testing.expectEqualStrings(e, x);
}

const Empty = struct {
    pub fn encode(_: @This(), _: anytype) !void {}
};

/// The schema of the "Catalog metadata" and "Keys" scenarios.
fn metadataSetup(c: *Client) !void {
    for ([_][]const u8{
        "CREATE SCHEMA sales",
        "CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL, amount DECIMAL(10,2))",
        "CREATE TABLE t (a BIGINT)",
        "CREATE VIEW v AS SELECT 1 AS one",
    }) |text| _ = try c.updateCount(text);
}

test "catalog metadata (flight-sql spec, Catalog metadata)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/att", .{tmp.sub_path});
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    try metadataSetup(&c);

    // Catalogs.
    try expectLines(&.{"scratchdb"}, try c.metaText(.CommandGetCatalogs, Empty{}, 1));
    // Schemas, and their patterns.
    try expectLines(&.{ "scratchdb|information_schema", "scratchdb|public", "scratchdb|sales" }, try c.metaText(.CommandGetDbSchemas, flight.CommandGetDbSchemas{}, 2));
    try expectLines(&.{"scratchdb|public"}, try c.metaText(.CommandGetDbSchemas, flight.CommandGetDbSchemas{ .db_schema_filter_pattern = "p%" }, 2));
    try expectLines(&.{}, try c.metaText(.CommandGetDbSchemas, flight.CommandGetDbSchemas{ .db_schema_filter_pattern = "SALES" }, 2));
    try expectLines(&.{}, try c.metaText(.CommandGetDbSchemas, flight.CommandGetDbSchemas{ .catalog = "other" }, 2));
    try expectLines(&.{}, try c.metaText(.CommandGetDbSchemas, flight.CommandGetDbSchemas{ .catalog = "" }, 2));
    // User tables and views.
    const user_types: []const []const u8 = &.{ "TABLE", "VIEW" };
    try expectLines(&.{ "scratchdb|public|t|TABLE", "scratchdb|public|v|VIEW", "scratchdb|sales|orders|TABLE" }, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .table_types = user_types }, 4));
    // System tables and the pattern's escape.
    try expectLines(&.{"scratchdb|information_schema|columns|SYSTEM TABLE"}, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .db_schema_filter_pattern = "information_schema", .table_name_filter_pattern = "col%" }, 4));
    try expectLines(&.{"scratchdb|information_schema|tables|SYSTEM TABLE"}, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .db_schema_filter_pattern = "information\\_schema", .table_name_filter_pattern = "t_bles" }, 4));
    try expectLines(&.{}, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "t\\_bles" }, 4));
    // Table name pattern.
    try expectLines(&.{ "scratchdb|public|t|TABLE", "scratchdb|public|v|VIEW" }, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "_", .table_types = user_types }, 4));
    // Unknown table.
    try expectLines(&.{}, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "nope" }, 4));
    // Table types.
    try expectLines(&.{ "SYSTEM TABLE", "TABLE", "VIEW" }, try c.metaText(.CommandGetTableTypes, Empty{}, 1));

    // Table schemas.
    const orders = try c.meta(.CommandGetTables, flight.CommandGetTables{ .db_schema_filter_pattern = "sales", .table_name_filter_pattern = "orders", .include_schema = true });
    try testing.expectEqual(grpc.Status.ok, orders.status);
    try testing.expectEqual(@as(usize, 1), orders.count());
    const of = try tableSchemaOf(c.a(), orders, 0);
    try testing.expectEqual(@as(usize, 3), of.len);
    try testing.expectEqualStrings("id", of[0].name);
    try testing.expect(of[0].type.eql(.{ .int = .{ .bits = 32, .signed = true } }) and !of[0].nullable);
    try testing.expectEqualStrings("note", of[1].name);
    try testing.expect(of[1].type.eql(.utf8) and !of[1].nullable);
    try testing.expectEqualStrings("amount", of[2].name);
    try testing.expect(of[2].type.eql(.{ .decimal = .{ .precision = 10, .scale = 2 } }) and of[2].nullable);
    const view = try c.meta(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "v", .include_schema = true });
    const vf = try tableSchemaOf(c.a(), view, 0);
    try testing.expectEqual(@as(usize, 1), vf.len);
    try testing.expectEqualStrings("one", vf[0].name);
    try testing.expect(vf[0].type.eql(.{ .int = .{ .bits = 64, .signed = true } }) and vf[0].nullable);
    // Ticket from GetFlightInfo: the schema with table_schema.
    try testing.expectEqual(@as(usize, 5), orders.info_fields.len);
    try testing.expectEqualStrings("table_schema", orders.info_fields[4].name);
    try testing.expect(orders.info_fields[4].type.eql(.binary) and !orders.info_fields[4].nullable);
    try testing.expectEqual(@as(i64, -1), orders.total_records);
    try testing.expectEqual(@as(usize, 4), (try c.meta(.CommandGetTables, flight.CommandGetTables{})).info_fields.len);

    // A view that no longer binds.
    _ = try c.updateCount("CREATE TABLE b (x INTEGER)");
    _ = try c.updateCount("CREATE VIEW w AS SELECT x FROM b");
    _ = try c.updateCount("DROP TABLE b");
    const broken = try c.meta(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "w", .include_schema = true });
    try expectLines(&.{"scratchdb|public|w|VIEW"}, try rowTexts(c.a(), broken, 4));
    try testing.expectEqual(@as(usize, 0), (try tableSchemaOf(c.a(), broken, 0)).len);

    // A failing pattern fails the call, and the session goes on.
    const bad = try c.meta(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "x\\" });
    try testing.expectEqual(grpc.Status.invalid_argument, bad.status);
    try startsWith(bad.message, "Error [execution]:");
    try contains(bad.message, "escape");
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));

    // Attached catalogs.
    _ = try c.updateCount(try std.fmt.allocPrint(c.a(), "ATTACH '{s}' AS att", .{dir}));
    _ = try c.updateCount("CREATE TABLE att.t3 (x INTEGER)");
    try expectLines(&.{ "att", "scratchdb" }, try c.metaText(.CommandGetCatalogs, Empty{}, 1));
    try expectLines(&.{"att|public|t3|TABLE"}, try c.metaText(.CommandGetTables, flight.CommandGetTables{ .catalog = "att", .table_types = &.{"TABLE"} }, 4));
}

test "metadata of a user who is no admin (privileges spec, What a user sees)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var admin: Client = undefined;
    try signIn(&admin, f.server.port, "scratchdb", password);
    defer admin.close();
    try metadataSetup(&admin);
    _ = try admin.updateCount("CREATE USER dave PASSWORD 'd'");
    _ = try admin.updateCount("GRANT INSERT ON sales.orders TO dave");
    var dave: Client = undefined;
    try signIn(&dave, f.server.port, "dave", "d");
    defer dave.close();
    const user_types: []const []const u8 = &.{ "TABLE", "VIEW" };
    try expectLines(&.{"scratchdb|sales|orders|TABLE"}, try dave.metaText(.CommandGetTables, flight.CommandGetTables{ .table_types = user_types }, 4));
    try expectLines(&.{ "scratchdb|information_schema", "scratchdb|sales" }, try dave.metaText(.CommandGetDbSchemas, flight.CommandGetDbSchemas{}, 2));
    // The schema of a table dave may only insert into.
    const orders = try dave.meta(.CommandGetTables, flight.CommandGetTables{ .table_name_filter_pattern = "orders", .include_schema = true });
    try testing.expectEqual(@as(usize, 3), (try tableSchemaOf(dave.a(), orders, 0)).len);
    // Reading it is refused with PERMISSION_DENIED.
    const read = try dave.query("SELECT * FROM sales.orders");
    try testing.expectEqual(grpc.Status.permission_denied, read.status);
}

test "metadata follows DDL and the own transaction (flight-sql spec, Catalog metadata)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c1: Client = undefined;
    try c1.connect(f.server.port);
    defer c1.close();
    _ = try c1.handshake(basic);
    var c2: Client = undefined;
    try c2.connect(f.server.port);
    defer c2.close();
    _ = try c2.handshake(basic);

    // Metadata follows DDL.
    const t2: flight.CommandGetTables = .{ .table_name_filter_pattern = "t2" };
    try expectLines(&.{}, try c1.metaText(.CommandGetTables, t2, 4));
    _ = try c2.updateCount("CREATE TABLE t2 (x INTEGER)");
    try expectLines(&.{"scratchdb|public|t2|TABLE"}, try c1.metaText(.CommandGetTables, t2, 4));
    // Uncommitted DDL of the own session.
    _ = try c1.updateCount("BEGIN");
    _ = try c1.updateCount("CREATE TABLE t4 (x INTEGER)");
    const t4: flight.CommandGetTables = .{ .table_name_filter_pattern = "t4", .include_schema = true };
    try expectLines(&.{"scratchdb|public|t4|TABLE"}, try c1.metaText(.CommandGetTables, t4, 4));
    try expectLines(&.{}, try c2.metaText(.CommandGetTables, t4, 4));
    _ = try c1.updateCount("ROLLBACK");
    try expectLines(&.{}, try c1.metaText(.CommandGetTables, t4, 4));
}

test "type information (flight-sql spec, Type information)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);

    const all = try c.meta(.CommandGetXdbcTypeInfo, flight.CommandGetXdbcTypeInfo{});
    try testing.expectEqual(grpc.Status.ok, all.status);
    try expectLines(&.{
        "BOOLEAN|-7", "TINYINT|-6", "BIGINT|-5",    "BYTEA|-3",                    "UUID|-2",     "DECIMAL|3",
        "INTEGER|4",  "SMALLINT|5", "REAL|7",       "DOUBLE|8",                    "INTERVAL|10", "VARCHAR|12",
        "DATE|91",    "TIME|92",    "TIMESTAMP|93", "TIMESTAMP WITH TIME ZONE|93",
    }, try rowTexts(c.a(), all, 2));
    try testing.expectEqual(@as(usize, 19), all.fields.len);
    // DECIMAL: column_size 38, create_params, nullable 1, scales 0 to 38.
    const b = all.batches[0];
    const int32At = struct {
        fn get(x: arrow.Array, row: usize) i32 {
            return std.mem.readInt(i32, x.buffers[1][row * 4 ..][0..4], .little);
        }
    }.get;
    try testing.expectEqual(@as(i32, 38), int32At(b.columns[2], 5));
    try testing.expectEqual(@as(i32, 1), int32At(b.columns[6], 5));
    try testing.expectEqual(@as(i32, 0), int32At(b.columns[13], 5));
    try testing.expectEqual(@as(i32, 38), int32At(b.columns[14], 5));
    const params_col = b.columns[5];
    const items = params_col.children[0];
    try testing.expectEqual(@as(i32, 0), int32At(params_col, 5));
    try testing.expectEqual(@as(i32, 2), int32At(params_col, 6));
    try testing.expectEqualStrings("precisionscale", items.buffers[2]);
    // VARCHAR: case sensitive, no column size; BOOLEAN not case sensitive.
    try testing.expect(!arrow.isValid(b.columns[2], 11));
    try testing.expect(b.columns[7].buffers[1][11 / 8] & (1 << (11 % 8)) != 0);
    try testing.expect(b.columns[7].buffers[1][0] & 1 == 0);
    // One type code.
    try expectLines(&.{ "TIMESTAMP|93", "TIMESTAMP WITH TIME ZONE|93" }, try c.metaText(.CommandGetXdbcTypeInfo, flight.CommandGetXdbcTypeInfo{ .data_type = 93 }, 2));
    try expectLines(&.{}, try c.metaText(.CommandGetXdbcTypeInfo, flight.CommandGetXdbcTypeInfo{ .data_type = 1 }, 2));
}

test "keys (flight-sql spec, Keys)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    try metadataSetup(&c);

    try expectLines(&.{"scratchdb|sales|orders|id|orders_id_pkey|1"}, try c.metaText(.CommandGetPrimaryKeys, flight.TableRef{ .db_schema = "sales", .table = "orders" }, 6));
    _ = try c.updateCount("CREATE TABLE k (b INTEGER, a INTEGER, PRIMARY KEY (a, b))");
    try expectLines(&.{ "scratchdb|public|k|a|k_a_b_pkey|1", "scratchdb|public|k|b|k_a_b_pkey|2" }, try c.metaText(.CommandGetPrimaryKeys, flight.TableRef{ .table = "k" }, 6));
    _ = try c.updateCount("CREATE TABLE u (x INTEGER UNIQUE)");
    for ([_][]const u8{ "u", "t", "nope", "ORDERS", "v" }) |name| {
        try expectLines(&.{}, try c.metaText(.CommandGetPrimaryKeys, flight.TableRef{ .table = name }, 6));
    }
    try expectLines(&.{}, try c.metaText(.CommandGetPrimaryKeys, flight.TableRef{ .catalog = "", .table = "orders" }, 6));
    // Foreign keys.
    inline for (.{ flight.Command.CommandGetExportedKeys, flight.Command.CommandGetImportedKeys }) |command| {
        const r = try c.meta(command, flight.TableRef{ .table = "orders" });
        try testing.expectEqual(grpc.Status.ok, r.status);
        try testing.expectEqual(@as(usize, 0), r.count());
        try testing.expectEqual(@as(usize, 13), r.fields.len);
        try testing.expectEqualStrings("delete_rule", r.fields[12].name);
    }
    const cross = try c.meta(.CommandGetCrossReference, flight.CommandGetCrossReference{ .pk = .{ .table = "orders" }, .fk = .{ .table = "t" } });
    try testing.expectEqual(grpc.Status.ok, cross.status);
    try testing.expectEqual(@as(usize, 0), cross.count());
    try testing.expectEqual(@as(usize, 13), cross.fields.len);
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

/// `Basic <base64(user:password)>` in the client's arena.
fn basicOf(c: *Client, user: []const u8, pw: []const u8) ![]const u8 {
    const plain = try std.fmt.allocPrint(c.a(), "{s}:{s}", .{ user, pw });
    const enc = std.base64.standard.Encoder;
    const out = try c.a().alloc(u8, enc.calcSize(plain.len));
    return std.fmt.allocPrint(c.a(), "Basic {s}", .{enc.encode(out, plain)});
}

/// A client signed in as `user`.
fn signIn(c: *Client, port: u16, user: []const u8, pw: []const u8) !void {
    try c.connect(port);
    errdefer c.close();
    const r = try c.handshake(try basicOf(c, user, pw));
    if (r.status != .ok) {
        std.debug.print("sign-in as {s}: {s}\n", .{ user, r.message });
        return error.TestUnexpectedResult;
    }
}

test "users sign in (users spec; flight-sql spec, Handshake and bearer tokens)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var admin: Client = undefined;
    try signIn(&admin, f.server.port, "scratchdb", password);
    defer admin.close();
    _ = try admin.updateCount("CREATE USER alice PASSWORD 'apw' ADMIN");
    _ = try admin.updateCount("CREATE USER bob PASSWORD 'a:b'");

    // Another user, any spelling; current_user is the stored spelling.
    var alice: Client = undefined;
    try signIn(&alice, f.server.port, "ALICE", "apw");
    defer alice.close();
    try testing.expectEqualStrings("alice", try alice.single("SELECT current_user AS u"));
    try testing.expectEqualStrings("alice", try alice.single("SELECT session_user AS s"));
    try testing.expectEqualStrings("scratchdb", try admin.single("SELECT current_user AS u"));
    // A password with ':'.
    var bob: Client = undefined;
    try signIn(&bob, f.server.port, "bob", "a:b");
    bob.close();

    // Not the user one is signed in as.
    const own = try alice.update("DROP USER alice");
    try testing.expect(own.status != .ok);
    try contains(own.message, "cannot drop the current user");

    // An admin may do everything.
    _ = try alice.updateCount("CREATE TABLE t (a INTEGER)");
    try testing.expectEqual(@as(i64, 1), try alice.updateCount("INSERT INTO t VALUES (1)"));
    _ = try alice.updateCount("CREATE USER carol PASSWORD 'c'");

    // A dropped user cannot sign in; its open session goes on. What it
    // owns goes first.
    _ = try admin.updateCount("DROP TABLE t");
    _ = try admin.updateCount("DROP USER alice");
    var again: Client = undefined;
    try again.connect(f.server.port);
    defer again.close();
    const refused = try again.handshake(try basicOf(&again, "alice", "apw"));
    try testing.expectEqual(grpc.Status.unauthenticated, refused.status);
    try contains(refused.message, "password authentication failed");
    try testing.expectEqualStrings("1", try alice.single("SELECT 1 AS a"));

    // A changed password: only the new one signs in.
    // The dropped user's session keeps nothing it could do.
    const gone = try alice.update("ALTER USER carol PASSWORD 'x'");
    try testing.expectEqual(grpc.Status.permission_denied, gone.status);
    _ = try admin.updateCount("ALTER USER carol PASSWORD 'new'");
    const old = try again.handshake(try basicOf(&again, "carol", "c"));
    try testing.expectEqual(grpc.Status.unauthenticated, old.status);
    const new = try again.handshake(try basicOf(&again, "carol", "new"));
    try testing.expectEqual(grpc.Status.ok, new.status);
    try testing.expectEqualStrings("carol", try again.single("SELECT current_user AS u"));
    // A user who is no admin is refused with PERMISSION_DENIED
    // (privileges spec, Admins; flight-sql spec, Errors as gRPC status).
    const denied = try again.update("DROP USER scratchdb");
    try testing.expectEqual(grpc.Status.permission_denied, denied.status);
    try contains(denied.message, "Error [permission]: permission denied: DROP USER needs an admin");
    // Even the first admin may be dropped by another admin.
    _ = try admin.updateCount("ALTER USER carol ADMIN");
    _ = try again.updateCount("DROP USER scratchdb");
    try testing.expectEqualStrings("bob,carol", try again.single("SELECT string_agg(user_name, ',') FROM information_schema.users"));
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
    try contains(postgres.message, "password authentication failed for user \"postgres\"");
    try contains(wrong.message, "password authentication failed for user \"scratchdb\"");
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

test "cancelled statements as CANCELLED (flight-sql spec, Errors as gRPC status)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    // Scenario: Cancelled errors.
    try c.exec("SET statement_timeout = '50ms'");
    const r = try c.query("SELECT count(*) FROM range(10000000000)");
    try testing.expectEqual(grpc.Status.cancelled, r.status);
    try startsWith(r.message, "Error [cancelled]:");
    try contains(r.message, "statement timeout");
    try c.exec("RESET statement_timeout");
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
    // Scenario: A stream its client does not read. The deadline counts
    // from GetFlightInfo, so the stream read a second later fails.
    try c.exec("SET statement_timeout = '200ms'");
    const ticket = try c.ticketOf("SELECT range FROM range(100000000)");
    std.Io.sleep(testing.io, .fromSeconds(1), .awake) catch {};
    const late = try c.doGet(ticket);
    try testing.expectEqual(grpc.Status.cancelled, late.status);
    try contains(late.message, "statement timeout");
    try c.exec("RESET statement_timeout");
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

test "sessions listed with their address, ended by KILL (flight-sql spec, Sessions ended by KILL)" {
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
    // Scenario: Listed with its address.
    try testing.expectEqualStrings("2", try c.single("SELECT count(*) FROM information_schema.sessions WHERE protocol = 'flight' AND user_name = 'scratchdb' AND client_address LIKE '127.0.0.1:%'"));
    // Scenario: A stream of a killed statement.
    const ticket = try c.ticketOf("SELECT range FROM range(100000000)");
    try testing.expectEqualStrings("waiting for client", try d.single("SELECT state FROM information_schema.queries WHERE statement LIKE '%range(100000000)'"));
    const query_id = try d.single("SELECT query_id FROM information_schema.queries WHERE statement LIKE '%range(100000000)'");
    try d.exec(try std.fmt.allocPrint(d.a(), "KILL QUERY {s}", .{query_id}));
    const killed = try c.doGet(ticket);
    try testing.expectEqual(grpc.Status.cancelled, killed.status);
    try contains(killed.message, "the statement was cancelled by KILL");
    // Scenario: The token of a killed session.
    const session_id = try c.single("SELECT session_id FROM information_schema.queries WHERE statement LIKE '%session_id FROM%'");
    try d.exec(try std.fmt.allocPrint(d.a(), "KILL SESSION {s}", .{session_id}));
    const refused = try c.query("SELECT 1");
    try testing.expectEqual(grpc.Status.unauthenticated, refused.status);
    try contains(refused.message, "the session was ended by KILL");
    // The token is gone; a new handshake signs in again.
    const again = try c.query("SELECT 1");
    try testing.expectEqual(grpc.Status.unauthenticated, again.status);
    _ = try c.handshake(basic);
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
    try testing.expectEqualStrings("2", try d.single("SELECT count(*) FROM information_schema.sessions WHERE protocol = 'flight'"));
}

fn elapsedMs(start: std.Io.Clock.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(std.Io.Clock.Timestamp.now(testing.io, .awake)).raw.nanoseconds, std.time.ns_per_ms));
}

fn sleepMs(ms: i64) void {
    std.Io.sleep(testing.io, .fromMilliseconds(ms), .awake) catch {};
}

/// Waits up to two seconds until `information_schema.queries` lists a
/// statement containing `part` in `state` (or, for null, none).
fn awaitQuery(c: *Client, part: []const u8, state: ?[]const u8) !bool {
    for (0..200) |_| {
        const n = try c.single(try std.fmt.allocPrint(c.a(), "SELECT count(*) FROM information_schema.queries WHERE strpos(statement, '{s}') > 0 AND strpos(statement, 'information_schema') = 0{s}{s}{s}", .{ part, if (state != null) " AND state = '" else "", state orelse "", if (state != null) "'" else "" }));
        if (std.mem.eql(u8, n, if (state == null) "0" else "1")) return true;
        sleepMs(10);
    }
    return false;
}

test "call deadlines (flight-sql spec, Call deadlines)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const create = "CREATE TABLE t AS SELECT range AS a FROM range(10000000000)";
    // Scenario: A call's deadline stops its statement.
    const stopped = try c.infoWith(create, &.{.{ .name = "grpc-timeout", .value = "100m" }});
    try testing.expectEqual(grpc.Status.deadline_exceeded, stopped.status);
    try contains(stopped.message, "the call's deadline passed (grpc-timeout)");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM information_schema.tables WHERE table_name = 't'"));
    // Scenario: A stream's deadline.
    var get = try c.startGetWith(try c.ticketOf("SELECT count(*) FROM range(10000000000)"), &.{.{ .name = "grpc-timeout", .value = "100m" }});
    const streamed = try c.finishGet(&get);
    try testing.expectEqual(grpc.Status.deadline_exceeded, streamed.status);
    // Scenario: The earlier of the two wins.
    try c.exec("SET statement_timeout = '50ms'");
    const earlier = try c.infoWith(create, &.{.{ .name = "grpc-timeout", .value = "1M" }});
    try testing.expectEqual(grpc.Status.cancelled, earlier.status);
    try contains(earlier.message, "statement timeout");
    try c.exec("RESET statement_timeout");
    // Scenario: A generous deadline changes nothing.
    const generous = try c.infoWith("SELECT 42 AS a", &.{.{ .name = "grpc-timeout", .value = "10S" }});
    try testing.expectEqual(grpc.Status.ok, generous.status);
    var get42 = try c.startGetWith((try flight.FlightInfo.decode(generous.messages[0])).ticket.?, &.{.{ .name = "grpc-timeout", .value = "10S" }});
    const rows42 = try c.finishGet(&get42);
    try testing.expectEqual(grpc.Status.ok, rows42.status);
    try testing.expectEqualStrings("42", try cell(c.a(), rows42, 0));
    // Scenario: A malformed deadline is ignored.
    const malformed = try c.infoWith("SELECT 42 AS a", &.{.{ .name = "grpc-timeout", .value = "soon" }});
    try testing.expectEqual(grpc.Status.ok, malformed.status);
}

test "CancelFlightInfo (flight-sql spec, Cancelling a FlightInfo)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    // Scenario: Dropping a ticket.
    const held = try c.infoWith("SELECT 1 AS a", &.{});
    const dropped = try c.cancelInfo(held.messages[0]);
    try testing.expectEqual(flight.CancelStatus.cancelled, dropped[1]);
    const gone = try c.doGet((try flight.FlightInfo.decode(held.messages[0])).ticket.?);
    try testing.expectEqual(grpc.Status.not_found, gone.status);
    // Scenario: Stopping a stream: a second connection with the same token.
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    d.bearer = c.bearer;
    var e: Client = undefined;
    try e.connect(f.server.port);
    defer e.close();
    _ = try e.handshake(basic);
    const long = try c.infoWith("SELECT count(*) FROM range(10000000000)", &.{});
    var get = try c.startGet((try flight.FlightInfo.decode(long.messages[0])).ticket.?);
    try testing.expect(try awaitQuery(&e, "range(10000000000)", "running"));
    const stopping = try d.cancelInfo(long.messages[0]);
    try testing.expectEqual(flight.CancelStatus.cancelling, stopping[1]);
    const ended = try c.finishGet(&get);
    try testing.expectEqual(grpc.Status.cancelled, ended.status);
    try contains(ended.message, "the statement was cancelled by its client");
    // Scenario: Nothing to cancel.
    const SqlInfo = struct {
        ids: []const u32,
        pub fn encode(x: @This(), w: wire.protobuf.Writer) !void {
            try flight.encodeSqlInfo(x.ids, w);
        }
    };
    const info = try c.info(c.bearer, .CommandGetSqlInfo, SqlInfo{ .ids = &.{0} });
    try testing.expectEqual(flight.CancelStatus.not_cancellable, (try c.cancelInfo(info.messages[0]))[1]);
    const done = try c.infoWith("SELECT 1 AS a", &.{});
    _ = try c.doGet((try flight.FlightInfo.decode(done.messages[0])).ticket.?);
    try testing.expectEqual(grpc.Status.not_found, (try c.cancelInfo(done.messages[0]))[0].status);
    // A body that is no request.
    const bad = try c.callWith(.DoAction, &.{}, try flight.encodeAlloc(c.a(), flight.Action{ .type = "CancelFlightInfo", .body = "" }));
    try testing.expectEqual(grpc.Status.invalid_argument, bad.status);
}

test "tickets, streams and sessions expire (flight-sql spec, Expiring tickets, streams and sessions)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connectWindow(f.server.port, 65535);
    defer c.close();
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);
    // Scenario: A ticket never redeemed.
    try d.exec("SET GLOBAL ticket_timeout = '200ms'");
    const ticket = try c.ticketOf("SELECT 1 AS a");
    sleepMs(1000);
    try testing.expectEqual(grpc.Status.not_found, (try c.doGet(ticket)).status);
    try d.exec("RESET GLOBAL ticket_timeout");
    // Scenario: A stream nobody reads.
    try d.exec("SET GLOBAL stream_timeout = '200ms'");
    var get = try c.startGet(try c.ticketOf("SELECT range FROM range(100000000)"));
    try testing.expect(try awaitQuery(&d, "range(100000000)", "waiting for client"));
    try testing.expect(try awaitQuery(&d, "range(100000000)", null));
    const reply = try grpc.end(&c.http, c.a(), &get);
    try testing.expectEqual(@as(?http2.ErrorCode, .cancel), reply.response.reset);
    try d.exec("RESET GLOBAL stream_timeout");
    // Scenario: A session in use does not expire.
    try d.exec("CREATE TABLE t (a BIGINT)");
    try d.exec("SET GLOBAL idle_session_timeout = '500ms'");
    for (0..10) |_| {
        try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
        try testing.expectEqualStrings("1", try d.single("SELECT 1 AS a"));
        sleepMs(200);
    }
    // Scenario: An idle session.
    try d.exec("SET GLOBAL idle_session_timeout = '200ms'");
    try c.exec("BEGIN");
    try testing.expectEqual(@as(i64, 1), try c.updateCount("INSERT INTO t VALUES (1)"));
    sleepMs(1000);
    const refused = try c.query("SELECT 1 AS a");
    try testing.expectEqual(grpc.Status.unauthenticated, refused.status);
    try contains(refused.message, "sign in again");
    // D was idle too.
    _ = try d.handshake(basic);
    try testing.expectEqualStrings("0", try d.single("SELECT count(*) FROM t"));
    try d.exec("RESET GLOBAL idle_session_timeout");
}

test "sign-in limits (flight-sql spec, Sign-in limits)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    // A unit of 300 ms instead of a second.
    f.server.registry.delay_unit_ns = 300 * std.time.ns_per_ms;
    const wrong = "Basic c2NyYXRjaGRiOndyb25n"; // scratchdb:wrong
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    // Scenario: A success clears the count.
    for ([_][]const u8{ wrong, wrong, basic, wrong, wrong }) |credentials| {
        const start = std.Io.Clock.Timestamp.now(testing.io, .awake);
        _ = try c.handshake(credentials);
        try testing.expect(elapsedMs(start) < 250);
    }
    // Scenario: Failures slow an address down: the third failure is
    // answered at once, the fourth after a unit, the fifth after two.
    const third_start = std.Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.handshake(wrong)).status);
    try testing.expect(elapsedMs(third_start) < 250);
    const fourth_start = std.Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.handshake(wrong)).status);
    try testing.expect(elapsedMs(fourth_start) >= 300);
    // Even the right password waits now; then the count is cleared.
    const fifth_start = std.Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectEqual(grpc.Status.ok, (try c.handshake(basic)).status);
    try testing.expect(elapsedMs(fifth_start) >= 600);
    const after = std.Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectEqual(grpc.Status.unauthenticated, (try c.handshake(wrong)).status);
    try testing.expect(elapsedMs(after) < 250);

    // Scenario: Too many sessions.
    try c.exec("SET GLOBAL max_sessions = 3");
    var d: Client = undefined;
    try d.connect(f.server.port);
    defer d.close();
    var e: Client = undefined;
    try e.connect(f.server.port);
    defer e.close();
    // C holds two sessions (its two successful sign-ins); D the third.
    _ = try d.handshake(basic);
    const full = try e.handshake(basic);
    try testing.expectEqual(grpc.Status.resource_exhausted, full.status);
    try contains(full.message, "max_sessions");
    const closed = try d.callWith(.DoAction, &.{}, try flight.encodeAlloc(d.a(), flight.Action{ .type = "CloseSession" }));
    try testing.expectEqual(grpc.Status.ok, closed.status);
    try testing.expectEqual(grpc.Status.ok, (try e.handshake(basic)).status);
    try e.exec("RESET GLOBAL max_sessions");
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
    inline for (.{ .{ &[_]u32{ 0, 8 }, 2 }, .{ &[_]u32{}, 9 }, .{ &[_]u32{ 0, 999999 }, 1 } }) |case| {
        const r = try c.info(c.bearer, .CommandGetSqlInfo, SqlInfo{ .ids = case[0] });
        try testing.expectEqual(grpc.Status.ok, r.status);
        const fi = try flight.FlightInfo.decode(r.messages[0]);
        const rows = try c.doGet(fi.ticket.?);
        try testing.expectEqual(@as(usize, case[1]), rows.count());
        try testing.expectEqualStrings("info_name", rows.fields[0].name);
    }

    const substrait = try c.info(c.bearer, .CommandStatementSubstraitPlan, Empty{});
    try testing.expectEqual(grpc.Status.unimplemented, substrait.status);
    try contains(substrait.message, "Substrait");
    const unknown_any = try flight.encodeAlloc(c.a(), flight.Any{ .type_url = "type.googleapis.com/x.Unknown" });
    const unknown = try c.call(.GetFlightInfo, c.bearer, try flight.encodeAlloc(c.a(), flight.FlightDescriptor{ .type = .cmd, .cmd = unknown_any }));
    try testing.expectEqual(grpc.Status.unimplemented, unknown.status);
    try contains(unknown.message, "x.Unknown");
    const begin = try c.call(.DoAction, c.bearer, try flight.encodeAlloc(c.a(), flight.Action{ .type = "BeginTransaction" }));
    try testing.expectEqual(grpc.Status.unimplemented, begin.status);
    try contains(begin.message, "BeginTransaction");
    const put_catalogs = try c.doPut(.CommandGetCatalogs, Empty{}, null);
    try testing.expectEqual(grpc.Status.unimplemented, put_catalogs.status);
    try contains(put_catalogs.message, "CommandGetCatalogs");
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

test "statement updates (flight-sql spec, Statement updates)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);

    // Update counts.
    try testing.expectEqual(@as(i64, 0), try c.updateCount("CREATE TABLE u (id INTEGER)"));
    try testing.expectEqual(@as(i64, 3), try c.updateCount("INSERT INTO u VALUES (1), (2), (3)"));
    try testing.expectEqual(@as(i64, 2), try c.updateCount("CREATE TABLE u2 AS SELECT * FROM u WHERE id > 1"));
    try testing.expectEqual(@as(i64, 2), try c.updateCount("DELETE FROM u WHERE id < 3"));
    try testing.expectEqual(@as(i64, 1), try c.updateCount("UPDATE u SET id = 4"));
    try testing.expectEqual(@as(i64, 0), try c.updateCount("DROP TABLE u2"));
    try testing.expectEqualStrings("4", try c.single("SELECT id FROM u"));
    // Answered before the request stream ends (the JDBC driver's way).
    try testing.expectEqual(@as(i64, 1), (try c.updateOpen("INSERT INTO u VALUES (5)")).count);
    try testing.expectEqualStrings("2", try c.single("SELECT count(*) AS n FROM u"));

    // A query as an update.
    for ([_][]const u8{ "SELECT 1", "SHOW threads" }) |text| {
        const u = try c.update(text);
        try testing.expectEqual(grpc.Status.invalid_argument, u.status);
        try startsWith(u.message, "Error [binding]:");
        try contains(u.message, "returns rows");
    }

    // A failing update; several statements.
    const nope = try c.update("INSERT INTO nope VALUES (1)");
    try testing.expectEqual(grpc.Status.invalid_argument, nope.status);
    try startsWith(nope.message, "Error [binding]:");
    const several = try c.update("CREATE TABLE a (x INTEGER); CREATE TABLE b (x INTEGER)");
    try testing.expectEqual(grpc.Status.invalid_argument, several.status);
    try startsWith(several.message, "Error [syntax]:");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) AS n FROM information_schema.tables WHERE table_name IN ('a', 'b')"));
}

test "prepared statements: schemas, binding, reuse (flight-sql spec, Prepared statements)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    try c.exec("CREATE TABLE p (id INTEGER, name VARCHAR)");
    try c.exec("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')");

    // Schemas are reported.
    const by_id = try c.prepare("SELECT name FROM p WHERE id = $1");
    try testing.expectEqual(grpc.Status.ok, by_id.status);
    try testing.expectEqual(@as(usize, 1), by_id.parameters.len);
    try testing.expectEqualStrings("$1", by_id.parameters[0].name);
    try testing.expect(by_id.parameters[0].type.eql(.{ .int = .{ .bits = 32, .signed = true } }));
    try testing.expectEqual(@as(usize, 1), by_id.dataset.len);
    try testing.expectEqualStrings("name", by_id.dataset[0].name);
    try testing.expect(by_id.dataset[0].type.eql(.utf8));
    const insert = try c.prepare("INSERT INTO p VALUES (?, ?)");
    try testing.expectEqual(@as(usize, 2), insert.parameters.len);
    try testing.expectEqualStrings("$2", insert.parameters[1].name);
    try testing.expect(insert.parameters[0].type.eql(.{ .int = .{ .bits = 32, .signed = true } }));
    try testing.expect(insert.parameters[1].type.eql(.utf8));
    try testing.expectEqual(@as(usize, 0), insert.dataset.len);

    // Schemas of SHOW and DESCRIBE.
    inline for (.{ .{ "SHOW threads", "value", 2 }, .{ "SHOW TABLES", "table_type", 4 }, .{ "DESCRIBE p", "is_nullable", 3 } }) |case| {
        const shown = try c.prepare(case[0]);
        try testing.expectEqual(@as(usize, case[2]), shown.dataset.len);
        try testing.expectEqualStrings(case[1], shown.dataset[case[2] - 1].name);
    }

    // Query with a parameter; reuse; values bound again.
    try testing.expectEqual(grpc.Status.ok, (try c.bind(by_id.handle, try oneInt(a, &.{2}))).status);
    try testing.expectEqualStrings("bob", try c.executeSingle(by_id.handle));
    const bound = try c.bind(by_id.handle, try oneInt(a, &.{1}));
    try testing.expectEqual(grpc.Status.ok, bound.status);
    const ack = try flight.PutResult.decode(bound.messages[0]);
    try testing.expectEqualStrings(by_id.handle, (try flight.PreparedStatementHandle.decode(ack.app_metadata)).handle);
    try testing.expectEqualStrings("alice", try c.executeSingle(by_id.handle));
    try testing.expectEqualStrings("alice", try c.executeSingle(by_id.handle));
    // Text values, read like quoted literals.
    _ = try c.bind(by_id.handle, try oneText(a, &.{"2"}));
    try testing.expectEqualStrings("bob", try c.executeSingle(by_id.handle));
    // A NULL value.
    _ = try c.bind(by_id.handle, try oneInt(a, &.{null}));
    const none = try c.executeQuery(by_id.handle);
    try testing.expectEqual(grpc.Status.ok, none.status);
    try testing.expectEqual(@as(usize, 0), none.count());

    // Question-mark parameters.
    const marks = try c.prepare("SELECT name FROM p WHERE id = ? AND name <> '?'");
    try testing.expectEqual(@as(usize, 1), marks.parameters.len);
    try testing.expectEqualStrings("$1", marks.parameters[0].name);
    _ = try c.bind(marks.handle, try oneInt(a, &.{2}));
    try testing.expectEqualStrings("bob", try c.executeSingle(marks.handle));
    const mixed = try c.prepare("SELECT ? + $1");
    try testing.expectEqual(grpc.Status.invalid_argument, mixed.status);
    try startsWith(mixed.message, "Error [syntax]:");

    // Without parameters, executed without binding.
    const count = try c.prepare("SELECT count(*) AS n FROM p");
    try testing.expectEqual(@as(usize, 0), count.parameters.len);
    try testing.expectEqualStrings("2", try c.executeSingle(count.handle));

    // Binding errors at prepare: no handle.
    const nope = try c.prepare("SELECT nope FROM p");
    try testing.expectEqual(grpc.Status.invalid_argument, nope.status);
    try startsWith(nope.message, "Error [binding]:");
    // Handles are not the SQL statements' prepared statements.
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) AS n FROM information_schema.prepared_statements"));
}

test "prepared updates (flight-sql spec, Prepared statements)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    try c.exec("CREATE TABLE p (id INTEGER, name VARCHAR)");
    try c.exec("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')");

    // Several parameter rows.
    const insert = try c.handleOf("INSERT INTO p VALUES ($1, $2)");
    const two = try c.executeUpdate(insert, try intAndText(a, &.{ 3, 4 }, &.{ "carol", "dave" }));
    try testing.expectEqual(grpc.Status.ok, two.status);
    try testing.expectEqual(@as(i64, 2), two.count);
    try testing.expectEqualStrings("4", try c.single("SELECT count(*) AS n FROM p"));

    // A failing row leaves no rows.
    const texts: Values = .{
        .fields = &.{ .{ .name = "$1", .type = .utf8 }, .{ .name = "$2", .type = .utf8 } },
        .columns = &.{ try utf8s(a, &.{ "5", "x" }), try utf8s(a, &.{ "eve", "frank" }) },
        .length = 2,
    };
    const failed = try c.executeUpdate(insert, texts);
    try testing.expectEqual(grpc.Status.invalid_argument, failed.status);
    try startsWith(failed.message, "Error [type]:");
    try testing.expectEqualStrings("4", try c.single("SELECT count(*) AS n FROM p"));

    // An update without parameters; a query as an update.
    const create = try c.handleOf("CREATE TABLE q (a INTEGER)");
    const created = try c.executeUpdate(create, null);
    try testing.expectEqual(grpc.Status.ok, created.status);
    try testing.expectEqual(@as(i64, 0), created.count);
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) AS n FROM q"));
    const query = try c.handleOf("SELECT 1 AS a");
    const as_update = try c.executeUpdate(query, null);
    try testing.expectEqual(grpc.Status.invalid_argument, as_update.status);
    try contains(as_update.message, "returns rows");

    // DML through a prepared query.
    _ = try c.bind(insert, try intAndText(a, &.{5}, &.{"eve"}));
    const inserted = try c.executeQuery(insert);
    try testing.expectEqual(grpc.Status.ok, inserted.status);
    try testing.expectEqual(@as(i64, 1), inserted.total_records);
    try testing.expectEqualStrings("count", inserted.fields[0].name);
    try testing.expectEqualStrings("1", try cell(a, inserted, 0));
    try testing.expectEqualStrings("5", try c.single("SELECT count(*) AS n FROM p"));
}

test "prepared statement errors (flight-sql spec, Prepared statements)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    try c.exec("CREATE TABLE p (id INTEGER, name VARCHAR)");
    try c.exec("INSERT INTO p VALUES (1, 'alice'), (2, 'bob')");
    const by_id = try c.handleOf("SELECT name FROM p WHERE id = $1");

    // Missing values, before anything is bound.
    const missing = try c.executeQuery(by_id);
    try testing.expectEqual(grpc.Status.invalid_argument, missing.status);
    try startsWith(missing.message, "Error [binding]:");
    try contains(missing.message, "parameter");
    const insert = try c.handleOf("INSERT INTO p VALUES ($1, $2)");
    const no_rows = try c.executeUpdate(insert, try intAndText(a, &.{}, &.{}));
    try testing.expectEqual(grpc.Status.invalid_argument, no_rows.status);
    try contains(no_rows.message, "parameter");

    // An unconvertible value.
    _ = try c.bind(by_id, try oneText(a, &.{"abc"}));
    const abc = try c.executeQuery(by_id);
    try testing.expectEqual(grpc.Status.invalid_argument, abc.status);
    try startsWith(abc.message, "Error [type]:");

    // An unsupported Arrow type.
    const item = [_]arrow.Field{.{ .name = "item", .type = int64_type }};
    const offsets = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0 };
    const list: Values = .{
        .fields = &.{.{ .name = "$1", .type = .list, .children = &item }},
        .columns = &.{.{ .length = 1, .buffers = &.{ "", &offsets }, .children = &.{try int64s(a, &.{7})} }},
        .length = 1,
    };
    const listed = try c.bind(by_id, list);
    try testing.expectEqual(grpc.Status.invalid_argument, listed.status);
    try startsWith(listed.message, "Error [type]:");
    try contains(listed.message, "parameter");

    // Wrong number of columns; several rows for a query.
    const columns = try c.bind(by_id, try intAndText(a, &.{1}, &.{"x"}));
    try testing.expectEqual(grpc.Status.invalid_argument, columns.status);
    try startsWith(columns.message, "Error [binding]:");
    try contains(columns.message, "parameter");
    const rows = try c.bind(by_id, try oneInt(a, &.{ 1, 2 }));
    try testing.expectEqual(grpc.Status.invalid_argument, rows.status);
    try contains(rows.message, "parameter");

    // A parameter in SET.
    const set = try c.prepare("SET threads = $1");
    try testing.expectEqual(grpc.Status.invalid_argument, set.status);
    try startsWith(set.message, "Error [syntax]:");

    // A closed handle.
    try testing.expectEqual(grpc.Status.ok, (try c.closePrepared(by_id)).status);
    try testing.expectEqual(grpc.Status.not_found, (try c.executeQuery(by_id)).status);
    try testing.expectEqual(grpc.Status.not_found, (try c.bind(by_id, try oneInt(a, &.{1}))).status);
    try testing.expectEqual(grpc.Status.not_found, (try c.closePrepared(by_id)).status);

    // A handle of another session.
    const theirs = try c.handleOf("SELECT 1 AS a");
    const first = c.bearer;
    _ = try c.handshake(basic);
    try testing.expectEqual(grpc.Status.not_found, (try c.executeQuery(theirs)).status);
    try testing.expectEqual(grpc.Status.not_found, (try c.executeUpdate(theirs, null)).status);
    c.bearer = first;
    try testing.expectEqualStrings("1", try c.executeSingle(theirs));
}

// --- Bulk ingest (flight-sql spec, "Bulk ingest") ---

const Ingest = flight.CommandStatementIngest;

fn ingestCommand(table: []const u8, if_not_exist: Ingest.IfNotExist, if_exists: Ingest.IfExists) Ingest {
    return .{ .table = table, .options = .{ .if_not_exist = if_not_exist, .if_exists = if_exists } };
}

fn mode(table: []const u8, comptime m: enum { create, append, replace, create_append }) Ingest {
    return switch (m) {
        .create => ingestCommand(table, .create, .fail),
        .append => ingestCommand(table, .fail, .append),
        .replace => ingestCommand(table, .create, .replace),
        .create_append => ingestCommand(table, .create, .append),
    };
}

const Batch = struct { length: usize, columns: []const arrow.Array };

/// `DoPut` with `CommandStatementIngest`: the schema of `fields` with the
/// descriptor, then each batch.
fn ingestPut(c: *Client, command: Ingest, fields: []const arrow.Field, batches: []const Batch) !Client.Update {
    const a = c.a();
    const cmd = try flight.packAlloc(a, .CommandStatementIngest, command);
    const descriptor: flight.FlightDescriptor = .{ .type = .cmd, .cmd = cmd };
    var messages: std.ArrayList([]const u8) = .empty;
    try messages.append(a, try flight.encodeAlloc(a, flight.FlightData{ .descriptor = descriptor, .data_header = try arrow.schemaMessage(a, fields) }));
    for (batches) |b| {
        const batch = try arrow.batchMessage(a, b.length, b.columns);
        try messages.append(a, try flight.encodeAlloc(a, flight.FlightData{ .data_header = batch.metadata, .data_body = try std.mem.concat(a, u8, batch.parts) }));
    }
    const headers: []const grpc.Header = &.{.{ .name = "authorization", .value = c.bearer }};
    return Client.updateOf(try grpc.callMessages(&c.http, a, flight.Method.DoPut.path(), headers, messages.items));
}

/// One batch.
fn ingestOne(c: *Client, command: Ingest, fields: []const arrow.Field, columns: []const arrow.Array) !Client.Update {
    return ingestPut(c, command, fields, &.{.{ .length = if (columns.len > 0) columns[0].length else 0, .columns = columns }});
}

fn expectCount(u: Client.Update, n: i64) !void {
    if (u.status != .ok) {
        std.debug.print("ingest failed: {s}\n", .{u.message});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(n, u.count);
}

fn expectFailed(u: Client.Update, status: grpc.Status, prefix: []const u8, part: []const u8) !void {
    if (u.status != status) {
        std.debug.print("expected {s}, got {s}: {s}\n", .{ @tagName(status), @tagName(u.status), u.message });
        return error.TestUnexpectedResult;
    }
    try startsWith(u.message, prefix);
    try contains(u.message, part);
}

fn validityOf(a: Allocator, comptime T: type, values: []const ?T) !struct { []u8, usize } {
    const validity = try a.alloc(u8, (values.len + 7) / 8);
    @memset(validity, 0);
    var nulls: usize = 0;
    for (values, 0..) |v, i| {
        if (v != null) validity[i / 8] |= @as(u8, 1) << @intCast(i % 8) else nulls += 1;
    }
    return .{ validity, nulls };
}

/// An array of fixed-width little-endian values; null entries are NULL.
fn fixedArray(a: Allocator, comptime T: type, values: []const ?T) !arrow.Array {
    const data = try a.alloc(u8, values.len * @sizeOf(T));
    for (values, 0..) |v, i| {
        const U = @Int(.unsigned, @bitSizeOf(T));
        std.mem.writeInt(U, data[i * @sizeOf(T) ..][0..@sizeOf(T)], @bitCast(v orelse std.mem.zeroes(T)), .little);
    }
    const validity, const nulls = try validityOf(a, T, values);
    return .{ .length = values.len, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, data }) };
}

fn boolArray(a: Allocator, values: []const ?bool) !arrow.Array {
    const data = try a.alloc(u8, (values.len + 7) / 8);
    @memset(data, 0);
    for (values, 0..) |v, i| if (v orelse false) {
        data[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    };
    const validity, const nulls = try validityOf(a, bool, values);
    return .{ .length = values.len, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, data }) };
}

/// A `Utf8` (or, `large`, `LargeUtf8`) array.
fn textArray(a: Allocator, values: []const ?[]const u8, large: bool) !arrow.Array {
    const width: usize = if (large) 8 else 4;
    const offsets = try a.alloc(u8, (values.len + 1) * width);
    var data: std.ArrayList(u8) = .empty;
    for (0..values.len + 1) |i| {
        if (i > 0) if (values[i - 1]) |text| try data.appendSlice(a, text);
        if (large) std.mem.writeInt(i64, offsets[i * 8 ..][0..8], @intCast(data.items.len), .little) else std.mem.writeInt(i32, offsets[i * 4 ..][0..4], @intCast(data.items.len), .little);
    }
    const validity, const nulls = try validityOf(a, []const u8, values);
    return .{ .length = values.len, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, offsets, data.items }) };
}

/// A list array of `lengths` elements per row (null: a NULL list) over
/// `child`; `large` writes 64-bit offsets.
fn listArray(a: Allocator, lengths: []const ?usize, child: arrow.Array, large: bool) !arrow.Array {
    const width: usize = if (large) 8 else 4;
    const offsets = try a.alloc(u8, (lengths.len + 1) * width);
    var at: usize = 0;
    for (0..lengths.len + 1) |i| {
        if (i > 0) at += lengths[i - 1] orelse 0;
        if (large) std.mem.writeInt(i64, offsets[i * 8 ..][0..8], @intCast(at), .little) else std.mem.writeInt(i32, offsets[i * 4 ..][0..4], @intCast(at), .little);
    }
    const validity, const nulls = try validityOf(a, usize, lengths);
    return .{ .length = lengths.len, .null_count = nulls, .buffers = try a.dupe([]const u8, &.{ validity, offsets }), .children = try a.dupe(arrow.Array, &.{child}) };
}

fn structArray(a: Allocator, length: usize, children: []const arrow.Array) !arrow.Array {
    return .{ .length = length, .buffers = try a.dupe([]const u8, &.{""}), .children = try a.dupe(arrow.Array, children) };
}

const int32_t: arrow.Type = .{ .int = .{ .bits = 32, .signed = true } };
const int64_t: arrow.Type = .{ .int = .{ .bits = 64, .signed = true } };

fn field(name: []const u8, t: arrow.Type) arrow.Field {
    return .{ .name = name, .type = t };
}

test "bulk ingest: create (flight-sql spec, Bulk ingest)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();

    // Create a table from an Arrow schema.
    const item = [_]arrow.Field{field("item", .utf8)};
    const people_fields = [_]arrow.Field{
        .{ .name = "id", .nullable = false, .type = int32_t },
        field("name", .utf8),
        field("score", .{ .float = .double }),
        field("born", .date_day),
        field("seen", .{ .timestamp = .{ .unit = .microsecond } }),
        field("price", .{ .decimal = .{ .precision = 5, .scale = 2 } }),
        field("ok", .bool),
        .{ .name = "tags", .type = .list, .children = &item },
    };
    const seen: i64 = 1704164645 * 1_000_000; // 2024-01-02 03:04:05
    try expectCount(try ingestOne(&c, mode("people", .create), &people_fields, &.{
        try fixedArray(a, i32, &.{ 1, 2 }),
        try textArray(a, &.{ "alice", null }, false),
        try fixedArray(a, f64, &.{ 1.5, null }),
        try fixedArray(a, i32, &.{ 19724, null }),
        try fixedArray(a, i64, &.{ seen, null }),
        try fixedArray(a, i128, &.{ 125, null }),
        try boolArray(a, &.{ true, null }),
        try listArray(a, &.{ 1, null }, try textArray(a, &.{"a"}, false), false),
    }), 2);
    try testing.expectEqualStrings(
        "id INTEGER NO, name VARCHAR YES, score DOUBLE YES, born DATE YES, seen TIMESTAMP YES, price DECIMAL(5,2) YES, ok BOOLEAN YES, tags VARCHAR[] YES",
        try c.single("SELECT string_agg(column_name || ' ' || data_type || ' ' || is_nullable, ', ' ORDER BY ordinal_position) FROM information_schema.columns WHERE table_name = 'people'"),
    );
    try testing.expectEqualStrings(
        "1 alice 2024-01-02 03:04:05 ['a'] 1.5 2024-01-02 true; 2 NULL NULL NULL NULL NULL NULL",
        try c.single("SELECT string_agg(concat_ws(' ', id, coalesce(name, 'NULL'), coalesce(CAST(seen AS VARCHAR), 'NULL'), coalesce(CAST(tags AS VARCHAR), 'NULL'), coalesce(CAST(score AS VARCHAR), 'NULL'), coalesce(CAST(born AS VARCHAR), 'NULL'), coalesce(CAST(ok AS VARCHAR), 'NULL')), '; ' ORDER BY id) FROM people"),
    );

    // Nested and other types.
    const xy = [_]arrow.Field{ field("x", int64_t), field("y", .utf8) };
    const kv = [_]arrow.Field{ .{ .name = "key", .nullable = false, .type = .utf8 }, field("value", int32_t) };
    const entries = [_]arrow.Field{.{ .name = "entries", .nullable = false, .type = .struct_, .children = &kv }};
    const f32_item = [_]arrow.Field{field("item", .{ .float = .single })};
    const i64_item = [_]arrow.Field{field("item", int64_t)};
    const nested_fields = [_]arrow.Field{
        .{ .name = "p", .type = .struct_, .children = &xy },
        .{ .name = "m", .type = .{ .map = .{} }, .children = &entries },
        .{ .name = "v", .type = .{ .fixed_list = 2 }, .children = &f32_item },
        .{ .name = "l", .type = .large_list, .children = &i64_item },
        field("s", .large_utf8),
        field("u", .{ .int = .{ .bits = 64, .signed = false } }),
        field("z", .{ .timestamp = .{ .unit = .nanosecond, .zone = "UTC" } }),
    };
    try expectCount(try ingestOne(&c, mode("nested", .create), &nested_fields, &.{
        try structArray(a, 1, &.{ try fixedArray(a, i64, &.{1}), try textArray(a, &.{"a"}, false) }),
        try listArray(a, &.{1}, try structArray(a, 1, &.{ try textArray(a, &.{"k"}, false), try fixedArray(a, i32, &.{7}) }), false),
        .{ .length = 1, .buffers = try a.dupe([]const u8, &.{""}), .children = try a.dupe(arrow.Array, &.{try fixedArray(a, f32, &.{ 0.5, 1.5 })}) },
        try listArray(a, &.{2}, try fixedArray(a, i64, &.{ 1, null }), true),
        try textArray(a, &.{"é"}, true),
        try fixedArray(a, u64, &.{std.math.maxInt(u64)}),
        try fixedArray(a, i64, &.{1500}),
    }), 1);
    try testing.expectEqualStrings(
        "STRUCT(x BIGINT, y VARCHAR), MAP(VARCHAR, INTEGER), REAL[2], BIGINT[], VARCHAR, DECIMAL(20,0), TIMESTAMP WITH TIME ZONE",
        try c.single("SELECT string_agg(data_type, ', ' ORDER BY ordinal_position) FROM information_schema.columns WHERE table_name = 'nested'"),
    );
    try testing.expectEqualStrings(
        "a 7 1.5 [1, NULL] é 18446744073709551615 true",
        try c.single("SELECT concat_ws(' ', p.y, m['k'], v[2], CAST(l AS VARCHAR), s, u, z = TIMESTAMPTZ '1970-01-01 00:00:00.000002+00') FROM nested"),
    );

    // Empty stream.
    try expectCount(try ingestPut(&c, mode("empty", .create), &.{field("id", int32_t)}, &.{}), 0);
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM empty"));
    try testing.expectEqualStrings("id INTEGER", try c.single("SELECT column_name || ' ' || data_type FROM information_schema.columns WHERE table_name = 'empty'"));

    // Large ingest.
    const large_values = try a.alloc(?i64, 1_000_000);
    for (large_values, 1..) |*v, i| v.* = @intCast(i);
    try expectCount(try ingestOne(&c, mode("large", .create), &.{field("v", int64_t)}, &.{try fixedArray(a, i64, large_values)}), 1_000_000);
    try testing.expectEqualStrings("500000500000", try c.single("SELECT CAST(sum(v) AS VARCHAR) FROM large"));
}

test "bulk ingest: modes (flight-sql spec, Bulk ingest)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    const id_field = [_]arrow.Field{field("id", int64_t)};

    // Create fails when the table exists.
    _ = try c.updateCount("CREATE TABLE t (id INTEGER)");
    _ = try c.updateCount("INSERT INTO t VALUES (1)");
    try expectFailed(try ingestOne(&c, mode("t", .create), &id_field, &.{try fixedArray(a, i64, &.{2})}), .invalid_argument, "Error [binding]:", "already exists");
    try testing.expectEqualStrings("1", try c.single("SELECT count(*) FROM t"));

    // Append by name.
    _ = try c.updateCount("CREATE TABLE a (id INTEGER NOT NULL, name VARCHAR, n INTEGER DEFAULT 7)");
    try expectCount(try ingestOne(&c, mode("a", .append), &.{ field("name", .utf8), field("id", int64_t) }, &.{ try textArray(a, &.{ "x", "y" }, false), try fixedArray(a, i64, &.{ 1, 2 }) }), 2);
    try testing.expectEqualStrings("1 x 7, 2 y 7", try c.single("SELECT string_agg(concat_ws(' ', id, name, n), ', ' ORDER BY id) FROM a"));

    // Append fails when the table is missing.
    try expectFailed(try ingestOne(&c, mode("missing", .append), &id_field, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "does not exist");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM information_schema.tables WHERE table_name = 'missing'"));

    // Replace a table.
    _ = try c.updateCount("CREATE TABLE r (id INTEGER PRIMARY KEY, x INTEGER DEFAULT 5)");
    _ = try c.updateCount("INSERT INTO r (id) VALUES (1), (2)");
    try expectCount(try ingestOne(&c, mode("r", .replace), &.{field("y", .utf8)}, &.{try textArray(a, &.{ "p", "p" }, false)}), 2);
    try testing.expectEqualStrings("y VARCHAR YES", try c.single("SELECT string_agg(column_name || ' ' || data_type || ' ' || is_nullable, ', ') FROM information_schema.columns WHERE table_name = 'r'"));
    try testing.expectEqualStrings("p,p", try c.single("SELECT string_agg(y, ',') FROM r"));
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM information_schema.table_constraints WHERE table_name = 'r'"));

    // Replace creates a missing table; with FAIL for a missing one it fails.
    try expectCount(try ingestOne(&c, mode("fresh", .replace), &id_field, &.{try fixedArray(a, i64, &.{1})}), 1);
    try testing.expectEqualStrings("1", try c.single("SELECT id FROM fresh"));
    try expectFailed(try ingestOne(&c, ingestCommand("nothere", .fail, .replace), &id_field, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "does not exist");

    // Create or append.
    try expectCount(try ingestOne(&c, mode("ca", .create_append), &id_field, &.{try fixedArray(a, i64, &.{1})}), 1);
    try expectCount(try ingestOne(&c, mode("ca", .create_append), &id_field, &.{try fixedArray(a, i64, &.{2})}), 1);
    try testing.expectEqualStrings("1,2", try c.single("SELECT string_agg(CAST(id AS VARCHAR), ',' ORDER BY id) FROM ca"));
}

test "bulk ingest: errors (flight-sql spec, Bulk ingest)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    _ = try c.updateCount("CREATE TABLE a (id INTEGER NOT NULL, name VARCHAR)");

    // Unknown column, failed cast, NULL into NOT NULL.
    try expectFailed(try ingestOne(&c, mode("a", .append), &.{ field("id", int32_t), field("extra", .utf8) }, &.{ try fixedArray(a, i32, &.{1}), try textArray(a, &.{"e"}, false) }), .invalid_argument, "Error [binding]:", "extra");
    try expectFailed(try ingestOne(&c, mode("a", .append), &.{field("id", .utf8)}, &.{try textArray(a, &.{"abc"}, false)}), .invalid_argument, "Error [type]:", "id");
    try expectFailed(try ingestOne(&c, mode("a", .append), &.{field("name", .utf8)}, &.{try textArray(a, &.{"z"}, false)}), .failed_precondition, "Error [constraint]:", "id");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM a"));

    // Constraint violation in a later batch leaves the table unchanged.
    _ = try c.updateCount("CREATE TABLE k1 (id INTEGER PRIMARY KEY)");
    _ = try c.updateCount("INSERT INTO k1 VALUES (1)");
    const k_field = [_]arrow.Field{field("id", int32_t)};
    try expectFailed(try ingestPut(&c, mode("k1", .append), &k_field, &.{
        .{ .length = 2, .columns = &.{try fixedArray(a, i32, &.{ 2, 3 })} },
        .{ .length = 1, .columns = &.{try fixedArray(a, i32, &.{3})} },
    }), .failed_precondition, "Error [constraint]:", "");
    try testing.expectEqualStrings("1", try c.single("SELECT count(*) FROM k1"));

    // Unsupported Arrow type; values out of range; a repeated map key.
    try expectFailed(try ingestOne(&c, mode("bad", .create), &.{ field("id", int32_t), field("h", .{ .float = .half }) }, &.{ try fixedArray(a, i32, &.{1}), try fixedArray(a, u16, &.{0}) }), .invalid_argument, "Error [type]:", "\"h\"");
    try expectFailed(try ingestOne(&c, mode("bad", .create), &.{field("d", .{ .decimal = .{ .precision = 3, .scale = 0 } })}, &.{try fixedArray(a, i128, &.{12345})}), .invalid_argument, "Error [type]:", "\"d\"");
    try expectFailed(try ingestOne(&c, mode("bad", .create), &.{field("day", .date_day)}, &.{try fixedArray(a, i32, &.{3_000_000})}), .invalid_argument, "Error [type]:", "\"day\"");
    const kv = [_]arrow.Field{ .{ .name = "key", .nullable = false, .type = .utf8 }, field("value", int32_t) };
    const entries = [_]arrow.Field{.{ .name = "entries", .nullable = false, .type = .struct_, .children = &kv }};
    try expectFailed(try ingestOne(&c, mode("bad", .create), &.{.{ .name = "m", .type = .{ .map = .{} }, .children = &entries }}, &.{
        try listArray(a, &.{2}, try structArray(a, 2, &.{ try textArray(a, &.{ "k", "k" }, false), try fixedArray(a, i32, &.{ 1, 2 }) }), false),
    }), .invalid_argument, "Error [execution]:", "unique");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM information_schema.tables WHERE table_name = 'bad'"));

    // System schemas and views.
    const one = [_]arrow.Field{field("id", int64_t)};
    var sys = mode("x", .create);
    sys.schema = "information_schema";
    try expectFailed(try ingestOne(&c, sys, &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "information_schema");
    sys.schema = "pg_catalog";
    try expectFailed(try ingestOne(&c, sys, &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "pg_catalog");
    _ = try c.updateCount("CREATE VIEW vw AS SELECT 1 AS id");
    try expectFailed(try ingestOne(&c, mode("vw", .replace), &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "vw");
    try testing.expectEqualStrings("1", try c.single("SELECT id FROM vw"));

    // Temporary tables, transaction ids, options.
    var temp = mode("tmp", .create);
    temp.temporary = true;
    try expectFailed(try ingestOne(&c, temp, &one, &.{try fixedArray(a, i64, &.{1})}), .unimplemented, "", "temporary tables are not supported");
    var with_tx = mode("tmp", .create);
    with_tx.transaction_id = "t1";
    try expectFailed(try ingestOne(&c, with_tx, &one, &.{try fixedArray(a, i64, &.{1})}), .unimplemented, "", "transactions");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM information_schema.tables WHERE table_name = 'tmp'"));
    try expectFailed(try ingestOne(&c, ingestCommand("u", .create, .unspecified), &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "", "");
    try expectFailed(try ingestOne(&c, .{ .table = "u" }, &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "", "");
    try expectFailed(try ingestOne(&c, mode("", .create), &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "empty");

    // Malformed buffers: a short data buffer.
    try expectFailed(try ingestOne(&c, mode("bad", .create), &one, &.{.{ .length = 4, .buffers = try a.dupe([]const u8, &.{ "", "\x01\x00\x00\x00\x00\x00\x00\x00" }) }}), .invalid_argument, "malformed", "id");
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

test "bulk ingest: targets (flight-sql spec, Bulk ingest)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/side", .{tmp.sub_path});
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    const one = [_]arrow.Field{field("id", int64_t)};

    // Another schema.
    _ = try c.updateCount("CREATE SCHEMA sales");
    var daily = mode("daily", .create);
    daily.schema = "sales";
    try expectCount(try ingestOne(&c, daily, &one, &.{try fixedArray(a, i64, &.{1})}), 1);
    try testing.expectEqualStrings("1", try c.single("SELECT id FROM sales.daily"));
    daily.schema = "nope";
    try expectFailed(try ingestOne(&c, daily, &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "nope");

    // An attached catalog; an unknown one.
    _ = try c.updateCount(try std.fmt.allocPrint(a, "ATTACH '{s}' AS side", .{dir}));
    var side = mode("t", .create);
    side.catalog = "side";
    try expectCount(try ingestOne(&c, side, &one, &.{try fixedArray(a, i64, &.{1})}), 1);
    try testing.expectEqualStrings("1", try c.single("SELECT id FROM side.public.t"));
    side.catalog = "other";
    try expectFailed(try ingestOne(&c, side, &one, &.{try fixedArray(a, i64, &.{1})}), .invalid_argument, "Error [binding]:", "other");

    // Names keep their spelling.
    try expectCount(try ingestOne(&c, mode("Mixed Case", .create), &.{field("Col A", int64_t)}, &.{try fixedArray(a, i64, &.{1})}), 1);
    try expectCount(try ingestOne(&c, mode("mixed case", .append), &.{field("col a", int64_t)}, &.{try fixedArray(a, i64, &.{2})}), 1);
    try testing.expectEqualStrings("Mixed Case", try c.single("SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_name ILIKE 'mixed%'"));
    try testing.expectEqualStrings("1,2", try c.single("SELECT string_agg(CAST(\"Col A\" AS VARCHAR), ',' ORDER BY 1) FROM \"Mixed Case\""));

    // In an open transaction.
    _ = try c.updateCount("BEGIN");
    try expectCount(try ingestOne(&c, mode("tx", .create), &one, &.{try fixedArray(a, i64, &.{1})}), 1);
    try testing.expectEqualStrings("1", try c.single("SELECT count(*) FROM tx"));
    _ = try c.updateCount("ROLLBACK");
    try testing.expectEqualStrings("0", try c.single("SELECT count(*) FROM information_schema.tables WHERE table_name = 'tx'"));
}

test "bulk ingest under the memory limit (flight-sql spec, Bulk ingest)" {
    var f: Fixture = undefined;
    try f.start();
    defer f.stop();
    var c: Client = undefined;
    try c.connect(f.server.port);
    defer c.close();
    _ = try c.handshake(basic);
    const a = c.a();
    _ = try c.updateCount("CREATE TABLE big (id INTEGER)");
    _ = try c.updateCount("INSERT INTO big VALUES (1)");
    _ = try c.updateCount("SET GLOBAL memory_limit = '8MiB'");
    const values = try a.alloc(?i64, 2_000_000);
    for (values, 0..) |*v, i| v.* = @intCast(i);
    try expectFailed(try ingestOne(&c, mode("big", .replace), &.{field("v", int64_t)}, &.{try fixedArray(a, i64, values)}), .resource_exhausted, "Error [resources]:", "");
    _ = try c.updateCount("RESET GLOBAL memory_limit");
    try testing.expectEqualStrings("1", try c.single("SELECT CAST(id AS VARCHAR) FROM big"));
}

// TLS (server spec, "TLS"; flight-sql spec, "Flight SQL over gRPC"; change
// tls-serve).

test "TLS: handshake, ALPN and every kind of key (server spec, TLS)" {
    for ([_][]const u8{ "server-ec", "server-rsa", "server-ed25519", "server-chain" }) |name| {
        var f: Fixture = undefined;
        try f.startTls(name);
        defer f.stop();
        var diag: tls.lib.config.Client.Diagnostic = .{};
        var c: Client = undefined;
        try c.connectTls(f.server.port, .{ .diagnostic = &diag });
        defer c.close();
        try testing.expectEqual(tls.lib.config.Version.tls_1_3, diag.tls_version);
        try testing.expectEqualStrings("h2", c.secure.?.alpn_protocol.?);
        try testing.expectEqual(grpc.Status.ok, (try c.handshake(basic)).status);
        try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
    }
}

test "TLS: failed handshakes close only their connection (server spec, TLS)" {
    var f: Fixture = undefined;
    try f.startTls("server-ec");
    defer f.stop();

    // A plaintext client: the HTTP/2 preface is no ClientHello.
    {
        var c: Client = undefined;
        try c.connect(f.server.port);
        defer c.close();
        try testing.expect(if (c.handshake(basic)) |_| false else |_| true);
    }
    // A client that trusts no authority refuses the certificate.
    {
        var c: Client = undefined;
        try testing.expect(if (c.connectTls(f.server.port, .{ .ca = null })) |_| blk: {
            c.close();
            break :blk false;
        } else |_| true);
    }
    // TLS 1.2 only, and an ALPN protocol other than h2.
    {
        var c: Client = undefined;
        try testing.expect(if (c.connectTls(f.server.port, .{ .suites = tls.lib.config.cipher_suites.tls12 })) |_| blk: {
            c.close();
            break :blk false;
        } else |_| true);
    }
    {
        var c: Client = undefined;
        try testing.expect(if (c.connectTls(f.server.port, .{ .alpn = &.{"http/1.1"} })) |_| blk: {
            c.close();
            break :blk false;
        } else |_| true);
    }
    // No ALPN at all is accepted, and the server goes on.
    var c: Client = undefined;
    try c.connectTls(f.server.port, .{ .alpn = &.{} });
    defer c.close();
    _ = try c.handshake(basic);
    try testing.expectEqualStrings("1", try c.single("SELECT 1 AS a"));
}

test "TLS: two clients at once (flight-sql spec, Flight SQL inside TLS)" {
    var f: Fixture = undefined;
    try f.startTls("server-ec");
    defer f.stop();
    var c: Client = undefined;
    try c.connectTls(f.server.port, .{});
    defer c.close();
    var d: Client = undefined;
    try d.connectTls(f.server.port, .{ .host = "localhost" });
    defer d.close();
    _ = try c.handshake(basic);
    _ = try d.handshake(basic);
    try c.exec("CREATE TABLE t AS SELECT 1 AS a");
    try d.exec("INSERT INTO t VALUES (2)");
    try testing.expectEqualStrings("3", try c.single("SELECT sum(a) AS s FROM t"));
}

test "TLS: reads and writes on different tasks with key updates (design D2 of tls-serve)" {
    var f: Fixture = undefined;
    try f.startTls("server-ec");
    defer f.stop();
    // The server updates its keys every 7 records it sends, the client
    // every 5; a large result goes out while the client sends window
    // updates, so both directions update while the other one runs.
    f.server.test_max_encrypt_seq = 7;
    var c: Client = undefined;
    try c.connectTls(f.server.port, .{ .max_encrypt_seq = 5 });
    defer c.close();
    _ = try c.handshake(basic);
    const r = try c.query("SELECT CAST(i AS BIGINT) AS i FROM range(300000) t(i)");
    try testing.expectEqual(grpc.Status.ok, r.status);
    try testing.expectEqual(@as(usize, 300000), r.count());
    try testing.expectEqual(@as(i64, 299999 * 300000 / 2), r.sum());
    try testing.expectEqualStrings("2", try c.single("SELECT 2 AS b"));
}

test "TLS: stop ends a connection still in its handshake" {
    var f: Fixture = undefined;
    try f.startTls("server-ec");
    const to: std.Io.net.IpAddress = .{ .ip4 = .loopback(f.server.port) };
    const raw = try to.connect(testing.io, .{ .mode = .stream });
    defer raw.close(testing.io);
    // Sends nothing; `stop` must not wait for it.
    f.stop();
}
