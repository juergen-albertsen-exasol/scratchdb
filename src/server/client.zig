//! The Flight SQL client of the CLI's client mode (cli-shell spec, "Client
//! mode"; design of cli-client-mode): the server's address (`Address`,
//! from `--connect`), and `Client`, which connects, authenticates as
//! `scratchdb` and runs one statement at a time in one server session,
//! each as `GetFlightInfo` of a `CommandStatementQuery` and `DoGet` of its
//! ticket (design D2). Replies become `session.Outcome`s: the Arrow
//! batches through `ingest.zig`'s checked readers into a `session.Result`
//! (D3), failures parsed back into category, message and hint (D4), so
//! the CLI prints them as it prints its own. It lives in `server`, the
//! only module that imports `wire` (D1).
//!
//! Nothing the server sends can make the client panic: every reply is
//! decoded with errors, every array checked before it is read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");
const session = @import("../session.zig");
const wire = @import("../wire.zig");
const ingest = @import("ingest.zig");
const http2 = wire.http2;
const grpc = wire.grpc;
const flight = wire.flight;
const arrow = wire.arrow;

/// The port when `--connect` names none: `serve`'s default listener.
pub const default_port: u16 = 50051;

/// The user every client signs in as (until step 20).
pub const user = "scratchdb";

/// A server named by `--connect` (design D9).
pub const Address = struct {
    /// Without brackets.
    host: []const u8,
    port: u16,

    pub const Problem = enum {
        /// `grpc+tls://`: step 16.7.
        tls,
        /// Any other `<scheme>://`.
        scheme,
        /// Nothing before the port.
        no_host,
        /// A port that is no number from 1 to 65535.
        port,
        /// A path, query or anything else after the port.
        trailing,
        /// `[` without its `]`.
        bracket,

        /// The usage message for `uri`.
        pub fn describe(p: Problem, w: *std.Io.Writer, uri: []const u8) std.Io.Writer.Error!void {
            switch (p) {
                .tls => try w.print("TLS is not supported yet: '{s}' needs grpc+tls://; connect with grpc://host:port", .{uri}),
                .scheme => try w.print("unsupported scheme in '{s}': use grpc://host:port", .{uri}),
                .no_host => try w.print("no host in '{s}': use grpc://host:port", .{uri}),
                .port => try w.print("the port in '{s}' must be a number from 1 to 65535", .{uri}),
                .trailing => try w.print("'{s}' has something after the port: use grpc://host:port", .{uri}),
                .bracket => try w.print("an IPv6 address in '{s}' needs its closing ]", .{uri}),
            }
        }
    };

    pub const Parsed = union(enum) { ok: Address, problem: Problem };

    /// `grpc://host:port`, `host:port` or either without the port. The
    /// host is a slice of `uri`.
    pub fn parse(uri: []const u8) Parsed {
        var rest = uri;
        if (std.mem.indexOf(u8, rest, "://")) |i| {
            const scheme = rest[0..i];
            if (std.ascii.eqlIgnoreCase(scheme, "grpc+tls")) return .{ .problem = .tls };
            if (!std.ascii.eqlIgnoreCase(scheme, "grpc") and !std.ascii.eqlIgnoreCase(scheme, "grpc+tcp")) return .{ .problem = .scheme };
            rest = rest[i + 3 ..];
        }
        var host: []const u8 = undefined;
        var after: []const u8 = undefined;
        if (std.mem.startsWith(u8, rest, "[")) {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return .{ .problem = .bracket };
            host = rest[1..close];
            after = rest[close + 1 ..];
        } else {
            const end = std.mem.indexOfAny(u8, rest, ":/?#") orelse rest.len;
            host = rest[0..end];
            after = rest[end..];
        }
        if (host.len == 0) return .{ .problem = .no_host };
        var port = default_port;
        if (std.mem.startsWith(u8, after, ":")) {
            const digits_end = std.mem.indexOfAny(u8, after[1..], "/?#") orelse after.len - 1;
            const digits = after[1..][0..digits_end];
            port = std.fmt.parseInt(u16, digits, 10) catch return .{ .problem = .port };
            if (port == 0 or digits[0] == '+' or digits[0] == '-') return .{ .problem = .port };
            after = after[1 + digits_end ..];
        }
        // A single trailing `/` is allowed, nothing more.
        if (after.len > 0 and !std.mem.eql(u8, after, "/")) return .{ .problem = .trailing };
        return .{ .ok = .{ .host = host, .port = port } };
    }

    /// `grpc://host:port`, an IPv6 address in brackets.
    pub fn format(a: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.mem.indexOfScalar(u8, a.host, ':') != null)
            try w.print("grpc://[{s}]:{d}", .{ a.host, a.port })
        else
            try w.print("grpc://{s}:{d}", .{ a.host, a.port });
    }
};

/// What `connect` gives: a client, or the failure (an `io` error naming
/// the server).
pub const Connected = union(enum) {
    client: *Client,
    failure: session.Failure,
};

pub const Client = struct {
    gpa: Allocator,
    io: std.Io,
    /// `grpc://host:port`, for messages.
    uri: []u8,
    stream: std.Io.net.Stream,
    rbuf: [32 * 1024]u8 = undefined,
    wbuf: [32 * 1024]u8 = undefined,
    reader: std.Io.net.Stream.Reader = undefined,
    writer: std.Io.net.Stream.Writer = undefined,
    http: http2.Client = undefined,
    /// `Bearer <token>`, the server session (design D5).
    bearer: []u8 = &.{},
    /// Nested types of results (D3); outlive every result.
    lists: types.ListTypes,
    /// Zones of `TIMESTAMP WITH TIME ZONE` results.
    zones: types.Zones,
    /// Set when the connection was lost: every later statement fails.
    lost: bool = false,

    /// Connects to `address`, starts HTTP/2 and signs in with `password`.
    /// `zoneinfo_dir` must outlive the client.
    pub fn connect(gpa: Allocator, io: std.Io, address: Address, password: []const u8, zoneinfo_dir: []const u8) Allocator.Error!Connected {
        const uri = try std.fmt.allocPrint(gpa, "{f}", .{address});
        errdefer gpa.free(uri);
        const stream = open(io, address) catch |err| {
            defer gpa.free(uri);
            return .{ .failure = try ioFailure(gpa, "cannot connect to {s}: {s}", .{ uri, reason(err) }) };
        };
        const c = gpa.create(Client) catch |err| {
            stream.close(io);
            return err;
        };
        c.* = .{ .gpa = gpa, .io = io, .uri = uri, .stream = stream, .lists = .init(gpa, io), .zones = .init(gpa, io, zoneinfo_dir) };
        c.reader = c.stream.reader(io, &c.rbuf);
        c.writer = c.stream.writer(io, &c.wbuf);
        c.http = .init(gpa, &c.reader.interface, &c.writer.interface);
        const refused = c.handshake(password) catch |err| {
            c.lost = true;
            c.close();
            return err;
        };
        if (refused) |failure| {
            c.lost = true;
            c.close();
            return .{ .failure = failure };
        }
        return .{ .client = c };
    }

    fn open(io: std.Io, address: Address) !std.Io.net.Stream {
        if (std.Io.net.IpAddress.parse(address.host, address.port)) |ip| {
            return ip.connect(io, .{ .mode = .stream });
        } else |_| {}
        const name = try std.Io.net.HostName.init(address.host);
        return name.connect(io, address.port, .{ .mode = .stream });
    }

    /// Sends the `Handshake` with Basic credentials and keeps the bearer
    /// token; the failure, if any.
    fn handshake(c: *Client, password: []const u8) Allocator.Error!?session.Failure {
        var arena_state = std.heap.ArenaAllocator.init(c.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        c.http.start() catch |err| return try c.lostFailure(err);
        const credentials = try std.fmt.allocPrint(a, "{s}:{s}", .{ user, password });
        const encoder = std.base64.standard.Encoder;
        const encoded = try a.alloc(u8, encoder.calcSize(credentials.len));
        _ = encoder.encode(encoded, credentials);
        const basic = try std.fmt.allocPrint(a, "Basic {s}", .{encoded});
        const request = try flight.encodeAlloc(a, flight.Handshake{});
        const r = grpc.call(&c.http, a, flight.Method.Handshake.path(), &.{.{ .name = "authorization", .value = basic }}, request) catch |err| return try c.lostFailure(err);
        if (r.status != .ok) return try ioFailure(c.gpa, "{s}: {s}", .{ c.uri, if (r.message.len > 0) r.message else statusName(r.status) });
        const bearer = r.response.header("authorization") orelse return try ioFailure(c.gpa, "{s}: the server sent no session token", .{c.uri});
        c.bearer = try c.gpa.dupe(u8, bearer);
        return null;
    }

    /// Ends the server session (`CloseSession`, best effort) and the
    /// connection, and frees the client.
    pub fn close(c: *Client) void {
        if (!c.lost and c.bearer.len > 0) {
            var arena_state = std.heap.ArenaAllocator.init(c.gpa);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            if (flight.encodeAlloc(a, flight.Action{ .type = "CloseSession" })) |action| {
                _ = grpc.call(&c.http, a, flight.Method.DoAction.path(), &.{c.authorization()}, action) catch {};
            } else |_| {}
        }
        c.http.deinit();
        c.stream.close(c.io);
        c.zones.deinit();
        c.lists.deinit();
        const gpa = c.gpa;
        gpa.free(c.bearer);
        gpa.free(c.uri);
        gpa.destroy(c);
    }

    fn authorization(c: *const Client) grpc.Header {
        return .{ .name = "authorization", .value = c.bearer };
    }

    /// Runs one statement in the server session: its result, or its
    /// failure as the server reported it (or an `io` failure of the
    /// connection).
    pub fn execute(c: *Client, text: []const u8) Allocator.Error!session.Outcome {
        if (c.lost) return .{ .failure = try c.lostMessage() };
        var arena_state = std.heap.ArenaAllocator.init(c.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // GetFlightInfo of the statement.
        const command = try flight.packAlloc(a, .CommandStatementQuery, flight.CommandStatementQuery{ .query = text });
        const descriptor = try flight.encodeAlloc(a, flight.FlightDescriptor{ .type = .cmd, .cmd = command });
        const info = grpc.call(&c.http, a, flight.Method.GetFlightInfo.path(), &.{c.authorization()}, descriptor) catch |err| return .{ .failure = try c.lostFailure(err) };
        if (info.status != .ok) return .{ .failure = try c.statusFailure(info.status, info.message) };
        if (info.messages.len != 1) return .{ .failure = try c.malformed() };
        const fi = flight.FlightInfo.decode(info.messages[0]) catch return .{ .failure = try c.malformed() };
        const ticket = fi.ticket orelse return .{ .failure = try c.malformed() };

        // DoGet of its ticket: the schema, then the batches.
        const get = try flight.encodeAlloc(a, flight.Ticket{ .ticket = ticket });
        const reply = grpc.call(&c.http, a, flight.Method.DoGet.path(), &.{c.authorization()}, get) catch |err| return .{ .failure = try c.lostFailure(err) };
        if (reply.status != .ok) return .{ .failure = try c.statusFailure(reply.status, reply.message) };
        return c.resultOf(a, reply.messages) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => .{ .failure = try c.malformed() },
        };
    }

    /// The `Result` of `DoGet`'s messages (design D3).
    fn resultOf(c: *Client, a: Allocator, messages: []const []const u8) error{ Malformed, OutOfMemory }!session.Outcome {
        if (messages.len == 0) return error.Malformed;
        var fields: []arrow.Field = &.{};
        var batches: std.ArrayList(arrow.RecordBatch) = .empty;
        for (messages, 0..) |m, i| {
            const fd = flight.FlightData.decode(m) catch return error.Malformed;
            const msg = arrow.decodeMessage(fd.data_header, fd.data_body) catch |err| return mapArrow(err);
            if (i == 0) {
                fields = arrow.readSchema(a, msg) catch |err| return mapArrow(err);
            } else try batches.append(a, arrow.readBatch(a, msg, fields) catch |err| return mapArrow(err));
        }
        const cols = switch (try ingest.columns(a, &c.lists, fields, .{ .null_type = true })) {
            .ok => |cs| cs,
            .problem => return error.Malformed,
        };
        const rs = switch (try ingest.readers(a, fields, cols, batches.items)) {
            .ok => |rs| rs,
            .problem => return error.Malformed,
        };
        return .{ .result = try session.ingest.resultOf(c.gpa, cols, rs, c.zoneOf(fields)) };
    }

    /// The zone the first `TIMESTAMP WITH TIME ZONE` field names (every
    /// such field names the server session's); UTC when there is none or
    /// it cannot be resolved here.
    fn zoneOf(c: *Client, fields: []const arrow.Field) types.Zone {
        const name = zoneName(fields) orelse return .utc;
        return c.zones.lookup(name) catch .utc;
    }

    fn zoneName(fields: []const arrow.Field) ?[]const u8 {
        for (fields) |f| {
            switch (f.type) {
                .timestamp => |ts| if (ts.zone) |z| return z,
                else => {},
            }
            if (zoneName(f.children)) |z| return z;
        }
        return null;
    }

    /// A failure the server reported: its own text parsed back into
    /// category, message and hint, or an `io` failure for a status of the
    /// protocol (design D4).
    fn statusFailure(c: *Client, status: grpc.Status, message: []const u8) Allocator.Error!session.Failure {
        if (parseFailure(message)) |p| {
            var arena_state = std.heap.ArenaAllocator.init(c.gpa);
            errdefer arena_state.deinit();
            const fa = arena_state.allocator();
            const m = try fa.dupe(u8, p.message);
            const h = if (p.hint) |h| try fa.dupe(u8, h) else null;
            return .{ .arena = arena_state, .category = p.category, .message = m, .hint = h };
        }
        return ioFailure(c.gpa, "{s}: {s}", .{ c.uri, if (message.len > 0) message else statusName(status) });
    }

    fn malformed(c: *Client) Allocator.Error!session.Failure {
        return ioFailure(c.gpa, "{s}: the server sent a malformed reply", .{c.uri});
    }

    /// Marks the connection lost and returns its failure; out of memory
    /// stays out of memory.
    fn lostFailure(c: *Client, err: anyerror) Allocator.Error!session.Failure {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        c.lost = true;
        return c.lostMessage();
    }

    fn lostMessage(c: *Client) Allocator.Error!session.Failure {
        return ioFailure(c.gpa, "the connection to {s} was lost", .{c.uri});
    }
};

/// A status's name; a code the enum does not name is the server's, so no
/// `@tagName` (it would panic).
fn statusName(status: grpc.Status) []const u8 {
    return std.enums.tagName(grpc.Status, status) orelse "unknown gRPC status";
}

fn mapArrow(err: arrow.Error) error{ Malformed, OutOfMemory } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed, error.Unsupported => error.Malformed,
    };
}

/// An `io` failure with a message of its own.
fn ioFailure(gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!session.Failure {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const message = try std.fmt.allocPrint(arena_state.allocator(), fmt, args);
    return .{ .arena = arena_state, .category = .io, .message = message, .hint = null };
}

/// Why a connection could not be made, in words.
fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectionRefused => "connection refused",
        error.UnknownHostName, error.NameServerFailure, error.InvalidHostName, error.NameTooLong => "unknown host",
        error.NetworkUnreachable, error.HostUnreachable, error.NetworkDown => "unreachable",
        error.Timeout, error.ConnectionTimedOut => "timed out",
        error.AddressUnavailable => "address unavailable",
        else => @errorName(err),
    };
}

pub const ParsedFailure = struct {
    category: types.Category,
    message: []const u8,
    hint: ?[]const u8,
};

/// `Error [<category>]: <message>` with an optional `\nHint: <hint>`, as
/// `session.Failure.format` writes it; null for any other text. Slices of
/// `text`.
pub fn parseFailure(text: []const u8) ?ParsedFailure {
    const prefix = "Error [";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const close = std.mem.indexOfPos(u8, text, prefix.len, "]: ") orelse return null;
    const category = std.meta.stringToEnum(types.Category, text[prefix.len..close]) orelse return null;
    const body = text[close + 3 ..];
    const marker = "\nHint: ";
    if (std.mem.lastIndexOf(u8, body, marker)) |i| {
        return .{ .category = category, .message = body[0..i], .hint = body[i + marker.len ..] };
    }
    return .{ .category = category, .message = body, .hint = null };
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

fn expectAddress(uri: []const u8, text: []const u8) !void {
    const parsed = Address.parse(uri);
    if (parsed != .ok) {
        std.debug.print("{s}: {t}\n", .{ uri, parsed.problem });
        return error.TestUnexpectedResult;
    }
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(text, try std.fmt.bufPrint(&buf, "{f}", .{parsed.ok}));
}

fn expectProblem(uri: []const u8, problem: Address.Problem) !void {
    const parsed = Address.parse(uri);
    if (parsed != .problem) {
        std.debug.print("{s}: parsed\n", .{uri});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(problem, parsed.problem);
}

test "addresses of --connect (design D9 of cli-client-mode)" {
    try expectAddress("grpc://127.0.0.1:50051", "grpc://127.0.0.1:50051");
    try expectAddress("127.0.0.1:6000", "grpc://127.0.0.1:6000");
    try expectAddress("localhost", "grpc://localhost:50051");
    try expectAddress("GRPC://db.example:1", "grpc://db.example:1");
    try expectAddress("grpc+tcp://h:2", "grpc://h:2");
    try expectAddress("grpc://h:3/", "grpc://h:3");
    try expectAddress("grpc://[::1]:7000", "grpc://[::1]:7000");
    try expectAddress("[::1]", "grpc://[::1]:50051");
    try expectAddress("grpc://h:65535", "grpc://h:65535");

    try expectProblem("grpc+tls://127.0.0.1:50051", .tls);
    try expectProblem("http://127.0.0.1:50051", .scheme);
    try expectProblem("grpc://", .no_host);
    try expectProblem(":50051", .no_host);
    try expectProblem("grpc://[]:1", .no_host);
    try expectProblem("grpc://h:70000", .port);
    try expectProblem("grpc://h:0", .port);
    try expectProblem("grpc://h:", .port);
    try expectProblem("grpc://h:+5", .port);
    try expectProblem("grpc://h:x", .port);
    try expectProblem("grpc://h:1/db", .trailing);
    try expectProblem("grpc://h/db", .trailing);
    try expectProblem("grpc://h:1?x=1", .trailing);
    try expectProblem("grpc://[::1:1", .bracket);
    try expectProblem("grpc://[::1]x", .trailing);

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try Address.Problem.tls.describe(&w, "grpc+tls://h:1");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "TLS") != null);
}

test "status names, also of codes the enum does not name" {
    try testing.expectEqualStrings("unauthenticated", statusName(.unauthenticated));
    try testing.expectEqualStrings("unknown gRPC status", statusName(@fromBackingInt(@intCast(99))));
}

test "failures parsed back from their text (design D4 of cli-client-mode)" {
    const plain = parseFailure("Error [binding]: column \"foo\" does not exist").?;
    try testing.expectEqual(types.Category.binding, plain.category);
    try testing.expectEqualStrings("column \"foo\" does not exist", plain.message);
    try testing.expect(plain.hint == null);

    const hinted = parseFailure("Error [execution]: division by zero\nwith a second line\nHint: use NULLIF").?;
    try testing.expectEqual(types.Category.execution, hinted.category);
    try testing.expectEqualStrings("division by zero\nwith a second line", hinted.message);
    try testing.expectEqualStrings("use NULLIF", hinted.hint.?);

    try testing.expect(parseFailure("password authentication failed for user scratchdb") == null);
    try testing.expect(parseFailure("Error [nonsense]: x") == null);
    try testing.expect(parseFailure("Error [io] no colon") == null);
    try testing.expect(parseFailure("") == null);
}
