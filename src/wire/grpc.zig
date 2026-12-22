//! gRPC over HTTP/2 (design D3 of flight-sql-server): request checks,
//! length-prefixed messages, responses with trailers, status codes and the
//! percent-encoding of `grpc-message`. `Call` is the server's side of one
//! request; `call` is a client's (tests now, the CLI in step 16.6).
const std = @import("std");
const Allocator = std.mem.Allocator;
const http2 = @import("http2.zig");

pub const Header = http2.Header;

pub const Status = enum(u8) {
    ok = 0,
    cancelled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    out_of_range = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    data_loss = 15,
    unauthenticated = 16,
    _,
};

/// The largest request message (design D2).
pub const max_message: u32 = 256 << 20;

pub const Failure = struct {
    status: Status,
    message: []const u8,
};

/// Checks a request's headers: `POST`, `content-type: application/grpc`
/// (optionally `+proto` or `;...`) and `te: trailers`.
pub fn checkRequest(s: *const http2.Stream) ?Failure {
    const method = s.header(":method") orelse "";
    if (!std.mem.eql(u8, method, "POST")) return .{ .status = .unimplemented, .message = "gRPC requests use POST" };
    const content_type = s.header("content-type") orelse "";
    if (!isGrpcContentType(content_type)) return .{ .status = .invalid_argument, .message = "content-type must be application/grpc" };
    const te = s.header("te") orelse "";
    if (!std.mem.eql(u8, te, "trailers")) return .{ .status = .invalid_argument, .message = "te must be trailers" };
    return null;
}

fn isGrpcContentType(v: []const u8) bool {
    const base = "application/grpc";
    if (!std.ascii.startsWithIgnoreCase(v, base)) return false;
    const rest = v[base.len..];
    return rest.len == 0 or rest[0] == '+' or rest[0] == ';';
}

/// Splits a request body into its messages.
pub const Messages = struct {
    body: []const u8,
    pos: usize = 0,

    pub fn next(m: *Messages) error{ Malformed, Compressed, TooLarge }!?[]const u8 {
        if (m.pos == m.body.len) return null;
        if (m.body.len - m.pos < 5) return error.Malformed;
        const compressed = m.body[m.pos];
        const len = std.mem.readInt(u32, m.body[m.pos + 1 ..][0..4], .big);
        if (compressed > 1) return error.Malformed;
        if (len > max_message) return error.TooLarge;
        if (compressed == 1) return error.Compressed;
        if (len > m.body.len - m.pos - 5) return error.Malformed;
        const msg = m.body[m.pos + 5 ..][0..len];
        m.pos += 5 + len;
        return msg;
    }
};

/// The one message of a unary or server-streaming request, or the failure
/// to answer with.
pub fn singleMessage(body: []const u8) union(enum) { message: []const u8, failure: Failure } {
    var it: Messages = .{ .body = body };
    const first = it.next() catch |err| return .{ .failure = messageFailure(err) };
    const msg = first orelse return .{ .failure = .{ .status = .internal, .message = "the request has no message" } };
    const second = it.next() catch |err| return .{ .failure = messageFailure(err) };
    if (second != null) return .{ .failure = .{ .status = .internal, .message = "the request has more than one message" } };
    return .{ .message = msg };
}

/// The first message of `body`, if it has arrived whole.
pub fn firstMessage(body: []const u8) ?[]const u8 {
    if (body.len < 5 or body[0] != 0) return null;
    const len = std.mem.readInt(u32, body[1..5], .big);
    if (len > body.len - 5) return null;
    return body[5..][0..len];
}

pub fn messageFailure(err: error{ Malformed, Compressed, TooLarge }) Failure {
    return switch (err) {
        error.Malformed => .{ .status = .internal, .message = "malformed gRPC message" },
        error.Compressed => .{ .status = .unimplemented, .message = "compressed messages are not supported" },
        error.TooLarge => .{ .status = .resource_exhausted, .message = "the request message is larger than 256 MiB" },
    };
}

/// Appends `message` with its 5-byte prefix.
pub fn appendMessage(gpa: Allocator, out: *std.ArrayList(u8), message: []const u8) Allocator.Error!void {
    try out.appendSlice(gpa, &prefix(message.len));
    try out.appendSlice(gpa, message);
}

pub fn prefix(len: usize) [5]u8 {
    var p: [5]u8 = undefined;
    p[0] = 0;
    std.mem.writeInt(u32, p[1..5], @intCast(len), .big);
    return p;
}

/// Percent-encodes `grpc-message`: bytes outside printable ASCII and `%`
/// become `%XX` (gRPC's HTTP/2 protocol spec).
pub fn percentEncode(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (text) |b| {
        if (b >= 0x20 and b <= 0x7e and b != '%') {
            try out.append(gpa, b);
        } else {
            const digits = "0123456789ABCDEF";
            try out.appendSlice(gpa, &.{ '%', digits[b >> 4], digits[b & 15] });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Decodes `grpc-message`; a malformed escape is kept as it is.
pub fn percentDecode(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '%' and i + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16)) |b| {
                try out.append(gpa, b);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn decimal(buf: *[3]u8, v: u8) []const u8 {
    var n: usize = 3;
    var x = v;
    while (true) {
        n -= 1;
        buf[n] = '0' + x % 10;
        x /= 10;
        if (x == 0) return buf[n..];
    }
}

const response_headers = [_]Header{
    .{ .name = ":status", .value = "200" },
    .{ .name = "content-type", .value = "application/grpc" },
};

/// The server's side of one call: headers go out with the first message;
/// `finish` sends the trailers, or a trailers-only response when no
/// message was sent.
/// The nanoseconds of a `grpc-timeout` value: 1 to 8 digits and a unit
/// `H`, `M`, `S`, `m`, `u` or `n`; null when malformed.
pub fn parseTimeout(value: []const u8) ?u64 {
    if (value.len < 2 or value.len > 9) return null;
    const digits = value[0 .. value.len - 1];
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const unit: u64 = switch (value[value.len - 1]) {
        'H' => std.time.ns_per_hour,
        'M' => std.time.ns_per_min,
        'S' => std.time.ns_per_s,
        'm' => std.time.ns_per_ms,
        'u' => std.time.ns_per_us,
        'n' => 1,
        else => return null,
    };
    return std.math.mul(u64, n, unit) catch std.math.maxInt(u64);
}

pub const Call = struct {
    conn: *http2.Connection,
    stream: *http2.Stream,
    /// The deadline `grpc-timeout` gave, on the awake clock; null: none.
    deadline: ?std.Io.Clock.Timestamp = null,
    headers_sent: bool = false,
    /// Sent with the response headers (the handshake's `authorization`).
    extra_headers: []const Header = &.{},

    fn sendResponseHeaders(c: *Call) http2.SendError!void {
        var list: std.ArrayList(Header) = .empty;
        defer list.deinit(c.conn.gpa);
        try list.appendSlice(c.conn.gpa, &response_headers);
        try list.appendSlice(c.conn.gpa, c.extra_headers);
        try c.conn.sendHeaders(c.stream, list.items, false);
        c.headers_sent = true;
    }

    pub fn send(c: *Call, message: []const u8) http2.SendError!void {
        try c.sendParts(&.{message});
    }

    /// Sends one message made of `parts` (its prefix counts them all).
    pub fn sendParts(c: *Call, parts: []const []const u8) http2.SendError!void {
        if (!c.headers_sent) try c.sendResponseHeaders();
        var len: usize = 0;
        for (parts) |p| len += p.len;
        const head = prefix(len);
        const all = try c.conn.gpa.alloc([]const u8, parts.len + 1);
        defer c.conn.gpa.free(all);
        all[0] = &head;
        @memcpy(all[1..], parts);
        try c.conn.sendData(c.stream, all, false);
    }

    pub fn finish(c: *Call, status: Status, message: []const u8) http2.SendError!void {
        var code_buf: [3]u8 = undefined;
        const code = decimal(&code_buf, @backingInt(status));
        const text = if (status == .ok) "" else try percentEncode(c.conn.gpa, message);
        defer if (status != .ok) c.conn.gpa.free(text);
        var list: std.ArrayList(Header) = .empty;
        defer list.deinit(c.conn.gpa);
        // Trailers-only when no message went out.
        if (!c.headers_sent) {
            try list.appendSlice(c.conn.gpa, &response_headers);
            try list.appendSlice(c.conn.gpa, c.extra_headers);
        }
        try list.append(c.conn.gpa, .{ .name = "grpc-status", .value = code });
        if (status != .ok) try list.append(c.conn.gpa, .{ .name = "grpc-message", .value = text });
        c.headers_sent = true;
        try c.conn.sendHeaders(c.stream, list.items, true);
    }

    pub fn fail(c: *Call, f: Failure) http2.SendError!void {
        try c.finish(f.status, f.message);
    }
};

/// A client's call and its outcome.
pub const Reply = struct {
    status: Status,
    /// Percent-decoded.
    message: []const u8,
    messages: []const []const u8,
    response: http2.Client.Response,
};

pub const CallError = http2.Client.Error || error{MalformedReply};

/// Calls `path` with one request message (in `arena`) and the extra
/// `headers` (`authorization` and the like).
pub fn call(client: *http2.Client, arena: Allocator, path: []const u8, headers: []const Header, request: []const u8) CallError!Reply {
    var st = try begin(client, arena, path, headers, request);
    return end(client, arena, &st);
}

/// Calls `path` with several request messages (a client stream, as
/// `DoPut` takes).
pub fn callMessages(client: *http2.Client, arena: Allocator, path: []const u8, headers: []const Header, requests: []const []const u8) CallError!Reply {
    var st = try beginMessages(client, arena, path, headers, requests);
    return end(client, arena, &st);
}

/// Sends the request of `call` without reading the reply; `end` reads it.
pub fn begin(client: *http2.Client, arena: Allocator, path: []const u8, headers: []const Header, request: []const u8) CallError!http2.Client.State {
    return beginMessages(client, arena, path, headers, &.{request});
}

pub fn beginMessages(client: *http2.Client, arena: Allocator, path: []const u8, headers: []const Header, requests: []const []const u8) CallError!http2.Client.State {
    return beginEnding(client, arena, path, headers, requests, true);
}

/// `beginMessages`; with `end_stream` false the request stream stays open
/// (as the Flight SQL JDBC driver's statement updates do until answered).
pub fn beginEnding(client: *http2.Client, arena: Allocator, path: []const u8, headers: []const Header, requests: []const []const u8, end_stream: bool) CallError!http2.Client.State {
    var list: std.ArrayList(Header) = .empty;
    try list.appendSlice(arena, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = path },
        .{ .name = ":authority", .value = "localhost" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "te", .value = "trailers" },
    });
    try list.appendSlice(arena, headers);
    var body: std.ArrayList(u8) = .empty;
    for (requests) |request| try appendMessage(arena, &body, request);
    return client.requestEnding(arena, list.items, body.items, end_stream);
}

/// Reads the reply of a call `begin` sent.
pub fn end(client: *http2.Client, arena: Allocator, st: *http2.Client.State) CallError!Reply {
    const r = try client.response(arena, st);
    var messages: std.ArrayList([]const u8) = .empty;
    var it: Messages = .{ .body = r.body };
    while (it.next() catch {
        // A reset may cut a message off.
        if (r.reset != null) return .{ .status = .unavailable, .message = "stream reset", .messages = messages.items, .response = r };
        return error.MalformedReply;
    }) |m| try messages.append(arena, m);
    const code_text = r.header("grpc-status") orelse {
        if (r.reset != null) return .{ .status = .unavailable, .message = "stream reset", .messages = messages.items, .response = r };
        return error.MalformedReply;
    };
    const code = std.fmt.parseInt(u8, code_text, 10) catch return error.MalformedReply;
    return .{
        .status = @fromBackingInt(@intCast(code)),
        .message = try percentDecode(arena, r.header("grpc-message") orelse ""),
        .messages = messages.items,
        .response = r,
    };
}

const testing = std.testing;

test "grpc-timeout values" {
    try std.testing.expectEqual(@as(?u64, 100 * std.time.ns_per_ms), parseTimeout("100m"));
    try std.testing.expectEqual(@as(?u64, 2 * std.time.ns_per_hour), parseTimeout("2H"));
    try std.testing.expectEqual(@as(?u64, 5), parseTimeout("5n"));
    try std.testing.expectEqual(@as(?u64, 99999999 * std.time.ns_per_s), parseTimeout("99999999S"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseTimeout("99999999H"));
    for ([_][]const u8{ "", "S", "10", "soon", "1s", "-1S", "123456789S", "1.5S" }) |bad| try std.testing.expect(parseTimeout(bad) == null);
}

test "message framing" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try appendMessage(testing.allocator, &body, "abc");
    try appendMessage(testing.allocator, &body, "");
    var it: Messages = .{ .body = body.items };
    try testing.expectEqualStrings("abc", (try it.next()).?);
    try testing.expectEqualStrings("", (try it.next()).?);
    try testing.expectEqual(@as(?[]const u8, null), try it.next());

    try testing.expectEqualStrings("abc", singleMessage(body.items[0..8]).message);
    try testing.expectEqual(Status.internal, singleMessage(body.items).failure.status);
    try testing.expectEqual(Status.internal, singleMessage("").failure.status);
    try testing.expectEqual(Status.internal, singleMessage("\x00\x00\x00\x00\x05ab").failure.status);
    try testing.expectEqual(Status.unimplemented, singleMessage("\x01\x00\x00\x00\x01a").failure.status);
    // A length above 256 MiB fails before the bytes are there.
    try testing.expectEqual(Status.resource_exhausted, singleMessage("\x00\x10\x00\x00\x01").failure.status);
    try testing.expectEqual(Status.internal, singleMessage("\x02\x00\x00\x00\x00").failure.status);
}

test "percent-encoding of grpc-message" {
    const encoded = try percentEncode(testing.allocator, "100% sure\nüber");
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings("100%25 sure%0A%C3%BCber", encoded);
    const decoded = try percentDecode(testing.allocator, encoded);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings("100% sure\nüber", decoded);
    const odd = try percentDecode(testing.allocator, "50%zz%4");
    defer testing.allocator.free(odd);
    try testing.expectEqualStrings("50%zz%4", odd);
}

test "content types" {
    try testing.expect(isGrpcContentType("application/grpc"));
    try testing.expect(isGrpcContentType("application/grpc+proto"));
    try testing.expect(isGrpcContentType("Application/GRPC;charset=utf-8"));
    try testing.expect(!isGrpcContentType("application/grpc-web"));
    try testing.expect(!isGrpcContentType("application/json"));
}

test "decimal" {
    var buf: [3]u8 = undefined;
    try testing.expectEqualStrings("0", decimal(&buf, 0));
    try testing.expectEqualStrings("16", decimal(&buf, 16));
    try testing.expectEqualStrings("255", decimal(&buf, 255));
}

/// Answers `/echo` with its message twice, anything else with a
/// trailers-only `NOT_FOUND` whose message needs percent-encoding.
const Echo = struct {
    listener: std.Io.net.Server,
    calls: std.Io.Group = .init,

    fn answer(conn: *http2.Connection, s: *http2.Stream) void {
        defer conn.release(s);
        var c: Call = .{ .conn = conn, .stream = s };
        if (checkRequest(s)) |f| return c.fail(f) catch {};
        const msg = switch (singleMessage(s.body.items)) {
            .message => |m| m,
            .failure => |f| return c.fail(f) catch {},
        };
        if (!std.mem.eql(u8, s.header(":path").?, "/echo")) return c.finish(.not_found, "no such method: 100%\n") catch {};
        c.send(msg) catch return;
        c.sendParts(&.{ msg[0..1], msg[1..] }) catch return;
        c.finish(.ok, "") catch {};
    }

    fn onRequest(ctx: *anyopaque, conn: *http2.Connection, s: *http2.Stream) void {
        const e: *Echo = @ptrCast(@alignCast(ctx));
        e.calls.concurrent(testing.io, answer, .{ conn, s }) catch answer(conn, s);
    }

    fn serve(e: *Echo) !void {
        const stream = try e.listener.accept(testing.io);
        defer stream.close(testing.io);
        var rbuf: [32 * 1024]u8 = undefined;
        var wbuf: [32 * 1024]u8 = undefined;
        var reader = stream.reader(testing.io, &rbuf);
        var writer = stream.writer(testing.io, &wbuf);
        var conn: http2.Connection = .init(testing.allocator, testing.io, &reader.interface, &writer.interface, .{}, .{ .ctx = e, .request = onRequest });
        defer conn.deinit();
        conn.serve() catch {};
        conn.awaitCalls();
    }
};

test "calls over a socket" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var e: Echo = .{ .listener = try address.listen(testing.io, .{}) };
    defer e.listener.deinit(testing.io);
    var server = try testing.io.concurrent(Echo.serve, .{&e});
    defer {
        server.await(testing.io) catch {};
        e.calls.await(testing.io) catch {};
    }
    const to: std.Io.net.IpAddress = .{ .ip4 = .loopback(e.listener.socket.address.getPort()) };
    const stream = try to.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var rbuf: [32 * 1024]u8 = undefined;
    var wbuf: [32 * 1024]u8 = undefined;
    var reader = stream.reader(testing.io, &rbuf);
    var writer = stream.writer(testing.io, &wbuf);
    var client: http2.Client = .init(testing.allocator, &reader.interface, &writer.interface);
    defer client.deinit();
    try client.start();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ok = try call(&client, a, "/echo", &.{}, "hello");
    try testing.expectEqual(Status.ok, ok.status);
    try testing.expectEqual(@as(usize, 2), ok.messages.len);
    try testing.expectEqualStrings("hello", ok.messages[0]);
    try testing.expectEqualStrings("hello", ok.messages[1]);

    const missing = try call(&client, a, "/nope", &.{}, "");
    try testing.expectEqual(Status.not_found, missing.status);
    try testing.expectEqualStrings("no such method: 100%\n", missing.message);
    try testing.expectEqual(@as(usize, 0), missing.messages.len);
    // Trailers-only: one header block, with the status in it.
    try testing.expectEqualStrings("200", missing.response.headers[0].value);

    // Not gRPC: a plain POST without content-type.
    const r = try client.call(a, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = "/echo" },
    }, "");
    try testing.expectEqualStrings("3", r.header("grpc-status").?);
}
