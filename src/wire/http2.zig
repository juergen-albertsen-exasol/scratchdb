//! HTTP/2 (RFC 9113; design D2 of flight-sql-server): frames, and the two
//! ends of a connection. Only cleartext HTTP/2 with prior knowledge: no
//! upgrade from HTTP/1.1, no server push, priorities ignored.
//!
//! `Connection` is the server's end. One task runs `serve`, which reads
//! every frame; when a request has arrived (its headers and its body up to
//! `END_STREAM`, or earlier when `Handler.early` says the body so far
//! suffices) it hands the stream to `Handler.request`, which answers it
//! on a task of its own with `sendHeaders`, `sendData` and `release`. Those
//! wait for flow-control window that the reader's `WINDOW_UPDATE`s grant.
//! Every resource of a connection is bounded (`Limits`), and a protocol
//! error ends the connection with `GOAWAY`.
//!
//! `Client` is a client's end without tasks: `call` sends one request and
//! reads frames until its stream ends, handling whatever else arrives. It
//! serves tests now and the CLI's client later (step 16.6).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hpack = @import("hpack.zig");

pub const Header = hpack.Header;

pub const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub const FrameType = enum(u8) {
    data = 0,
    headers = 1,
    priority = 2,
    rst_stream = 3,
    settings = 4,
    push_promise = 5,
    ping = 6,
    goaway = 7,
    window_update = 8,
    continuation = 9,
    _,
};

pub const flag = struct {
    pub const end_stream: u8 = 0x1;
    pub const ack: u8 = 0x1;
    pub const end_headers: u8 = 0x4;
    pub const padded: u8 = 0x8;
    pub const priority: u8 = 0x20;
};

pub const ErrorCode = enum(u32) {
    no_error = 0,
    protocol_error = 1,
    internal_error = 2,
    flow_control_error = 3,
    settings_timeout = 4,
    stream_closed = 5,
    frame_size_error = 6,
    refused_stream = 7,
    cancel = 8,
    compression_error = 9,
    connect_error = 10,
    enhance_your_calm = 11,
    inadequate_security = 12,
    http_1_1_required = 13,
    _,
};

/// Errors that end a connection.
pub const ConnectionError = error{
    Protocol,
    FrameSize,
    Compression,
    FlowControl,
    /// Too many frames of a kind in a short time (RFC 9113, 10.5).
    Calm,
};

pub fn codeOf(err: ConnectionError) ErrorCode {
    return switch (err) {
        error.Protocol => .protocol_error,
        error.FrameSize => .frame_size_error,
        error.Compression => .compression_error,
        error.FlowControl => .flow_control_error,
        error.Calm => .enhance_your_calm,
    };
}

pub const FrameHeader = struct {
    length: u24,
    type: FrameType,
    flags: u8,
    stream: u31,

    pub fn parse(b: *const [9]u8) FrameHeader {
        return .{
            .length = std.mem.readInt(u24, b[0..3], .big),
            .type = @fromBackingInt(@intCast(b[3])),
            .flags = b[4],
            .stream = @truncate(std.mem.readInt(u32, b[5..9], .big)),
        };
    }

    pub fn encode(h: FrameHeader) [9]u8 {
        var b: [9]u8 = undefined;
        std.mem.writeInt(u24, b[0..3], h.length, .big);
        b[3] = @backingInt(h.type);
        b[4] = h.flags;
        std.mem.writeInt(u32, b[5..9], h.stream, .big);
        return b;
    }
};

pub const max_window: i64 = std.math.maxInt(u31);
/// The window every stream and the connection start with.
const default_window: i64 = 65535;

pub const Settings = struct {
    header_table_size: u32 = 4096,
    enable_push: bool = true,
    max_concurrent_streams: u32 = std.math.maxInt(u32),
    initial_window_size: u32 = 65535,
    max_frame_size: u32 = 16384,
    max_header_list_size: u32 = std.math.maxInt(u32),

    /// Applies a SETTINGS payload (a multiple of 6 bytes, checked).
    pub fn apply(s: *Settings, payload: []const u8) ConnectionError!void {
        if (payload.len % 6 != 0) return error.FrameSize;
        var i: usize = 0;
        while (i < payload.len) : (i += 6) {
            const id = std.mem.readInt(u16, payload[i..][0..2], .big);
            const value = std.mem.readInt(u32, payload[i + 2 ..][0..4], .big);
            switch (id) {
                1 => s.header_table_size = value,
                2 => s.enable_push = switch (value) {
                    0 => false,
                    1 => true,
                    else => return error.Protocol,
                },
                3 => s.max_concurrent_streams = value,
                4 => {
                    if (value > max_window) return error.FlowControl;
                    s.initial_window_size = value;
                },
                5 => {
                    if (value < 16384 or value > (1 << 24) - 1) return error.Protocol;
                    s.max_frame_size = value;
                },
                6 => s.max_header_list_size = value,
                // Unknown settings are ignored (RFC 9113, 6.5.2).
                else => {},
            }
        }
    }
};

pub const Frame = struct {
    header: FrameHeader,
    /// Valid until the next read.
    payload: []const u8,
};

/// Reads one frame. The reader's buffer must hold `max_frame` + 9 bytes.
pub fn readFrame(r: *Io.Reader, max_frame: u32) (ConnectionError || Io.Reader.Error)!Frame {
    const head = try r.takeArray(9);
    const h = FrameHeader.parse(head);
    if (h.length > max_frame) return error.FrameSize;
    return .{ .header = h, .payload = try r.take(h.length) };
}

/// The payload of a DATA or HEADERS frame without its padding (and, for
/// HEADERS with the PRIORITY flag, without the priority fields).
fn content(f: Frame) ConnectionError![]const u8 {
    var p = f.payload;
    var pad: usize = 0;
    if (f.header.flags & flag.padded != 0) {
        if (p.len < 1) return error.FrameSize;
        pad = p[0];
        p = p[1..];
    }
    if (f.header.type == .headers and f.header.flags & flag.priority != 0) {
        if (p.len < 5) return error.FrameSize;
        p = p[5..];
    }
    if (pad > p.len) return error.Protocol;
    return p[0 .. p.len - pad];
}

fn writeFrame(w: *Io.Writer, frame_type: FrameType, flags: u8, stream: u31, payload: []const u8) Io.Writer.Error!void {
    const head = (FrameHeader{ .length = @intCast(payload.len), .type = frame_type, .flags = flags, .stream = stream }).encode();
    try w.writeAll(&head);
    try w.writeAll(payload);
}

/// Writes a header block as HEADERS and as many CONTINUATION frames as
/// `max_frame` needs.
fn writeHeaderBlock(w: *Io.Writer, stream: u31, block: []const u8, end_stream: bool, max_frame: u32) Io.Writer.Error!void {
    var rest = block;
    var first = true;
    while (true) {
        const n = @min(rest.len, max_frame);
        const last = n == rest.len;
        var flags: u8 = if (last) flag.end_headers else 0;
        if (first and end_stream) flags |= flag.end_stream;
        try writeFrame(w, if (first) .headers else .continuation, flags, stream, rest[0..n]);
        rest = rest[n..];
        first = false;
        if (last) return;
    }
}

fn encodeHeaders(gpa: Allocator, headers: []const Header) Allocator.Error!std.ArrayList(u8) {
    var block: std.ArrayList(u8) = .empty;
    errdefer block.deinit(gpa);
    for (headers) |h| {
        if (std.mem.eql(u8, h.name, ":status") or std.mem.eql(u8, h.name, ":method") or std.mem.eql(u8, h.name, ":scheme"))
            try hpack.Encoder.indexed(gpa, &block, h.name, h.value)
        else
            try hpack.Encoder.header(gpa, &block, h.name, h.value);
    }
    return block;
}

fn settingsPayload(entries: []const [2]u32) [6 * 8]u8 {
    var out: [6 * 8]u8 = undefined;
    for (entries, 0..) |e, i| {
        std.mem.writeInt(u16, out[i * 6 ..][0..2], @intCast(e[0]), .big);
        std.mem.writeInt(u32, out[i * 6 + 2 ..][0..4], e[1], .big);
    }
    return out;
}

fn windowUpdate(increment: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, increment, .big);
    return b;
}

/// The bounds of a server connection (design D2).
pub const Limits = struct {
    max_streams: u32 = 64,
    max_header_list: u32 = 16 * 1024,
    header_table: u32 = 4096,
    /// The largest frame we accept (our `SETTINGS_MAX_FRAME_SIZE`).
    max_frame: u32 = 16384,
    stream_window: u32 = 1 << 20,
    connection_window: u32 = 16 << 20,
    /// gRPC: the longest message a request may carry; a longer one, by its
    /// length prefix, makes the stream `oversize` before its bytes arrive.
    grpc_message_limit: ?u32 = 256 << 20,
    /// A request body longer than this is `oversize` too.
    max_body: usize = (256 << 20) + 5,
    /// More RST_STREAM, PING or SETTINGS frames than this within
    /// `abuse_seconds` end the connection with ENHANCE_YOUR_CALM.
    abuse_frames: u32 = 1000,
    abuse_seconds: u32 = 10,
};

pub const Handler = struct {
    ctx: *anyopaque,
    /// A request has arrived (or is `oversize`). Called on the reader's
    /// task: start a task that answers it and calls `release`.
    request: *const fn (ctx: *anyopaque, conn: *Connection, stream: *Stream) void,
    /// Whether a request still arriving can be answered from its body so
    /// far (a client that waits for the answer before it ends its stream).
    /// Called on the reader's task under the connection's lock after each
    /// DATA frame without `END_STREAM`; it only reads the stream. Once it
    /// says yes, the stream is `early` and later data is dropped.
    early: ?*const fn (ctx: *anyopaque, stream: *const Stream) bool = null,
};

pub const Stream = struct {
    id: u31,
    arena: std.heap.ArenaAllocator,
    /// The request's headers (in `arena`).
    headers: []const Header = &.{},
    body: std.ArrayList(u8) = .empty,
    /// The request body exceeded a limit: it is dropped.
    oversize: bool = false,
    remote_closed: bool = false,
    local_closed: bool = false,
    reset: bool = false,
    /// The handler has it until `release`.
    in_call: bool = false,
    dispatched: bool = false,
    /// Dispatched before `END_STREAM` by `Handler.early`: `body` holds what
    /// had arrived then, possibly ending in part of a message.
    early: bool = false,
    send_window: i64,
    recv_window: i64,
    recv_unacked: u32 = 0,
    /// Where the next gRPC message's length prefix starts in `body`.
    grpc_next: usize = 0,
    /// The longest a send waits for flow-control window before the stream
    /// is reset; 0: no limit (design D3 of flight-sql-limits). Set by the
    /// call that answers the stream.
    stall_ns: u64 = 0,
    /// No send waits beyond it (a call's deadline); null: none.
    deadline: ?Io.Clock.Timestamp = null,

    /// The value of request header `name`.
    pub fn header(s: *const Stream, name: []const u8) ?[]const u8 {
        for (s.headers) |h| {
            if (std.mem.eql(u8, h.name, name)) return h.value;
        }
        return null;
    }
};

pub const SendError = error{ StreamClosed, ConnectionClosed, OutOfMemory };

pub const Connection = struct {
    gpa: Allocator,
    io: Io,
    reader: *Io.Reader,
    writer: *Io.Writer,
    limits: Limits,
    handler: Handler,
    /// The client's address and port as text, for the handler (the
    /// server's sessions list it); null when unknown.
    remote: ?[]const u8 = null,

    /// Guards everything below except the HPACK decoder (reader only).
    lock: Io.Mutex = .init,
    /// Signalled when windows grow, streams reset, or the connection ends.
    changed: Io.Condition = .init,
    /// Held while a frame sequence is written.
    write_lock: Io.Mutex = .init,

    decoder: hpack.Decoder,
    peer: Settings = .{},
    streams: std.AutoHashMapUnmanaged(u31, *Stream) = .empty,
    last_stream: u31 = 0,
    send_window: i64 = default_window,
    recv_window: i64 = default_window,
    recv_unacked: u32 = 0,
    /// No more frames can be sent (`GOAWAY` sent, the socket failed or the
    /// reader ended).
    closed: bool = false,
    /// New streams are refused (graceful shutdown).
    draining: bool = false,
    /// Streams the handler holds.
    in_calls: usize = 0,

    /// A header block spread over HEADERS and CONTINUATION frames.
    block: std.ArrayList(u8) = .empty,
    block_stream: u31 = 0,
    block_end_stream: bool = false,
    abuse_start: i96 = 0,
    abuse_count: u32 = 0,

    pub fn init(gpa: Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, limits: Limits, handler: Handler) Connection {
        return .{
            .gpa = gpa,
            .io = io,
            .reader = reader,
            .writer = writer,
            .limits = limits,
            .handler = handler,
            .decoder = .init(gpa, limits.header_table),
        };
    }

    /// Frees every stream; no call may hold one any more.
    pub fn deinit(c: *Connection) void {
        var it = c.streams.valueIterator();
        while (it.next()) |s| c.destroyStream(s.*);
        c.streams.deinit(c.gpa);
        c.decoder.deinit();
        c.block.deinit(c.gpa);
    }

    pub const ServeError = ConnectionError || Io.Reader.Error || Io.Writer.Error || Allocator.Error || error{NotHttp2};

    /// Reads and handles frames until the peer closes the connection, the
    /// socket fails, or a protocol error ends it (after `GOAWAY`). Marks
    /// the connection closed before it returns, waking every sender.
    pub fn serve(c: *Connection) ServeError!void {
        defer c.markClosed();
        const got = c.reader.take(preface.len) catch |err| switch (err) {
            error.EndOfStream => return error.NotHttp2,
            else => |e| return e,
        };
        if (!std.mem.eql(u8, got, preface)) return error.NotHttp2;
        {
            c.write_lock.lockUncancelable(c.io);
            defer c.write_lock.unlock(c.io);
            const settings = settingsPayload(&.{
                .{ 3, c.limits.max_streams },
                .{ 4, c.limits.stream_window },
                .{ 5, c.limits.max_frame },
                .{ 6, c.limits.max_header_list },
                .{ 1, c.limits.header_table },
            });
            try writeFrame(c.writer, .settings, 0, 0, settings[0 .. 5 * 6]);
            const extra: u32 = c.limits.connection_window - @as(u32, @intCast(default_window));
            if (extra > 0) try writeFrame(c.writer, .window_update, 0, 0, &windowUpdate(extra));
            try c.writer.flush();
        }
        c.lock.lockUncancelable(c.io);
        c.recv_window = c.limits.connection_window;
        c.lock.unlock(c.io);
        while (true) {
            const f = readFrame(c.reader, c.limits.max_frame) catch |err| switch (err) {
                error.FrameSize => return c.fail(error.FrameSize),
                else => |e| return e,
            };
            c.handle(f) catch |err| switch (err) {
                error.OutOfMemory => return c.fail(error.Protocol),
                error.WriteFailed => return error.WriteFailed,
                else => |e| return c.fail(e),
            };
        }
    }

    /// Sends `GOAWAY` with the error's code and returns the error.
    fn fail(c: *Connection, err: ConnectionError) ServeError {
        c.goAway(codeOf(err));
        return err;
    }

    /// Sends `GOAWAY` (once) and refuses new streams. Streams below the
    /// last one we saw go on until they end.
    pub fn goAway(c: *Connection, code: ErrorCode) void {
        c.lock.lockUncancelable(c.io);
        const last = c.last_stream;
        const first = !c.draining;
        c.draining = true;
        c.lock.unlock(c.io);
        if (!first and code == .no_error) return;
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u32, payload[0..4], last, .big);
        std.mem.writeInt(u32, payload[4..8], @backingInt(code), .big);
        c.write_lock.lockUncancelable(c.io);
        defer c.write_lock.unlock(c.io);
        writeFrame(c.writer, .goaway, 0, 0, &payload) catch return;
        c.writer.flush() catch {};
    }

    fn markClosed(c: *Connection) void {
        c.lock.lockUncancelable(c.io);
        c.closed = true;
        c.changed.broadcast(c.io);
        c.lock.unlock(c.io);
    }

    /// Counts a frame that a peer could send in floods.
    fn noteAbuse(c: *Connection) ConnectionError!void {
        const now = Io.Clock.awake.now(c.io).nanoseconds;
        if (now - c.abuse_start > @as(i96, c.limits.abuse_seconds) * std.time.ns_per_s) {
            c.abuse_start = now;
            c.abuse_count = 0;
        }
        c.abuse_count += 1;
        if (c.abuse_count > c.limits.abuse_frames) return error.Calm;
    }

    const HandleError = ConnectionError || Allocator.Error || Io.Writer.Error;

    fn handle(c: *Connection, f: Frame) HandleError!void {
        const h = f.header;
        if (c.block.items.len > 0 or c.block_stream != 0) {
            // Inside a header block only its CONTINUATION frames may come.
            if (h.type != .continuation or h.stream != c.block_stream) return error.Protocol;
        }
        switch (h.type) {
            .data => try c.onData(f),
            .headers => {
                if (h.stream == 0 or h.stream % 2 == 0) return error.Protocol;
                const fragment = try content(f);
                c.block.clearRetainingCapacity();
                try c.appendBlock(fragment);
                c.block_stream = h.stream;
                c.block_end_stream = h.flags & flag.end_stream != 0;
                if (h.flags & flag.end_headers != 0) try c.onHeaderBlock();
            },
            .continuation => {
                if (c.block_stream == 0 or h.stream != c.block_stream) return error.Protocol;
                try c.appendBlock(f.payload);
                if (h.flags & flag.end_headers != 0) try c.onHeaderBlock();
            },
            .priority => {
                if (h.stream == 0) return error.Protocol;
                if (f.payload.len != 5) return error.FrameSize;
            },
            .rst_stream => {
                if (h.stream == 0) return error.Protocol;
                if (f.payload.len != 4) return error.FrameSize;
                try c.noteAbuse();
                c.lock.lockUncancelable(c.io);
                defer c.lock.unlock(c.io);
                if (h.stream > c.last_stream) return error.Protocol;
                if (c.streams.get(h.stream)) |s| {
                    s.reset = true;
                    c.maybeDestroy(s);
                    c.changed.broadcast(c.io);
                }
            },
            .settings => {
                if (h.stream != 0) return error.Protocol;
                try c.noteAbuse();
                if (h.flags & flag.ack != 0) {
                    if (f.payload.len != 0) return error.FrameSize;
                    return;
                }
                c.lock.lockUncancelable(c.io);
                const before = c.peer.initial_window_size;
                c.peer.apply(f.payload) catch |err| {
                    c.lock.unlock(c.io);
                    return err;
                };
                const delta = @as(i64, c.peer.initial_window_size) - before;
                var it = c.streams.valueIterator();
                while (it.next()) |s| {
                    s.*.send_window += delta;
                    if (s.*.send_window > max_window) {
                        c.lock.unlock(c.io);
                        return error.FlowControl;
                    }
                }
                c.changed.broadcast(c.io);
                c.lock.unlock(c.io);
                try c.writeLocked(.settings, flag.ack, 0, "");
            },
            .push_promise => return error.Protocol,
            .ping => {
                if (h.stream != 0) return error.Protocol;
                if (f.payload.len != 8) return error.FrameSize;
                if (h.flags & flag.ack != 0) return;
                try c.noteAbuse();
                var payload: [8]u8 = undefined;
                @memcpy(&payload, f.payload);
                try c.writeLocked(.ping, flag.ack, 0, &payload);
            },
            .goaway => {
                if (h.stream != 0) return error.Protocol;
                if (f.payload.len < 8) return error.FrameSize;
                c.lock.lockUncancelable(c.io);
                c.draining = true;
                c.lock.unlock(c.io);
            },
            .window_update => {
                if (f.payload.len != 4) return error.FrameSize;
                const increment: i64 = std.mem.readInt(u32, f.payload[0..4], .big) & 0x7fffffff;
                c.lock.lockUncancelable(c.io);
                defer c.lock.unlock(c.io);
                if (h.stream == 0) {
                    if (increment == 0) return error.Protocol;
                    c.send_window += increment;
                    if (c.send_window > max_window) return error.FlowControl;
                } else if (c.streams.get(h.stream)) |s| {
                    if (increment == 0) {
                        c.lock.unlock(c.io);
                        defer c.lock.lockUncancelable(c.io);
                        return c.resetStream(h.stream, .protocol_error);
                    }
                    s.send_window += increment;
                    if (s.send_window > max_window) {
                        c.lock.unlock(c.io);
                        defer c.lock.lockUncancelable(c.io);
                        return c.resetStream(h.stream, .flow_control_error);
                    }
                } else if (h.stream > c.last_stream) return error.Protocol;
                c.changed.broadcast(c.io);
            },
            // Unknown frame types are ignored (RFC 9113, 4.1).
            _ => {},
        }
    }

    fn appendBlock(c: *Connection, fragment: []const u8) HandleError!void {
        // A compressed block longer than the decoded list may be is refused.
        if (c.block.items.len + fragment.len > 4 * @as(usize, c.limits.max_header_list)) return error.Protocol;
        try c.block.appendSlice(c.gpa, fragment);
    }

    fn onHeaderBlock(c: *Connection) HandleError!void {
        const id = c.block_stream;
        const end_stream = c.block_end_stream;
        defer {
            c.block.clearRetainingCapacity();
            c.block_stream = 0;
        }
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        var keep_arena = false;
        defer if (!keep_arena) arena.deinit();
        var headers: std.ArrayList(Header) = .empty;
        var too_large = false;
        c.decoder.decode(arena.allocator(), c.block.items, &headers, c.limits.max_header_list) catch |err| switch (err) {
            error.Compression => return error.Compression,
            error.HeaderListTooLarge => too_large = true,
            error.OutOfMemory => return error.OutOfMemory,
        };

        c.lock.lockUncancelable(c.io);
        if (c.streams.get(id)) |s| {
            // Trailers of a request: they must end the stream.
            if (!end_stream or s.remote_closed) {
                c.lock.unlock(c.io);
                return c.resetStream(id, .protocol_error);
            }
            return c.endStreamLocked(s);
        }
        if (id <= c.last_stream) {
            c.lock.unlock(c.io);
            return c.resetStream(id, .stream_closed);
        }
        c.last_stream = id;
        const refuse = c.draining or c.streams.count() >= c.limits.max_streams or too_large;
        if (refuse) {
            c.lock.unlock(c.io);
            return c.resetStream(id, .refused_stream);
        }
        const s = c.gpa.create(Stream) catch |err| {
            c.lock.unlock(c.io);
            return err;
        };
        s.* = .{
            .id = id,
            .arena = arena,
            .headers = headers.items,
            .send_window = c.peer.initial_window_size,
            .recv_window = c.limits.stream_window,
        };
        keep_arena = true;
        c.streams.put(c.gpa, id, s) catch |err| {
            c.lock.unlock(c.io);
            s.arena.deinit();
            c.gpa.destroy(s);
            return err;
        };
        if (end_stream) return c.endStreamLocked(s);
        c.lock.unlock(c.io);
    }

    fn onData(c: *Connection, f: Frame) HandleError!void {
        const h = f.header;
        if (h.stream == 0) return error.Protocol;
        const data = try content(f);
        const len: i64 = @intCast(f.payload.len);
        // Everything about the stream happens under `lock`: once a call
        // holds it, its task may release (and free) it at any moment. Frames
        // are written after unlocking (writers take `write_lock`, then `lock`).
        c.lock.lockUncancelable(c.io);
        // Flow control counts the whole payload, padding included.
        c.recv_window -= len;
        if (c.recv_window < 0) {
            c.lock.unlock(c.io);
            return error.FlowControl;
        }
        c.recv_unacked += @intCast(len);
        const conn_credit = takeCredit(&c.recv_unacked, &c.recv_window, c.limits.connection_window);
        const s = c.streams.get(h.stream) orelse {
            const idle = h.stream > c.last_stream;
            c.lock.unlock(c.io);
            if (idle) return error.Protocol;
            // A stream we reset or finished: its data is dropped.
            if (conn_credit > 0) try c.writeLocked(.window_update, 0, 0, &windowUpdate(conn_credit));
            return;
        };
        var reset: ?ErrorCode = null;
        if (s.remote_closed) {
            reset = .stream_closed;
        } else {
            s.recv_window -= len;
            if (s.recv_window < 0) reset = .flow_control_error;
        }
        if (reset) |code| {
            c.lock.unlock(c.io);
            if (conn_credit > 0) try c.writeLocked(.window_update, 0, 0, &windowUpdate(conn_credit));
            return c.resetStream(h.stream, code);
        }
        if (!s.oversize and !s.reset and !s.dispatched) {
            if (s.body.items.len + data.len > c.limits.max_body) {
                c.setOversize(s);
            } else {
                s.body.appendSlice(c.gpa, data) catch |err| {
                    c.lock.unlock(c.io);
                    return err;
                };
                if (c.limits.grpc_message_limit) |limit| {
                    while (s.grpc_next + 5 <= s.body.items.len) {
                        const n = std.mem.readInt(u32, s.body.items[s.grpc_next + 1 ..][0..4], .big);
                        if (n > limit) {
                            c.setOversize(s);
                            break;
                        }
                        s.grpc_next += 5 + n;
                    }
                }
            }
        }
        s.recv_unacked += @intCast(len);
        if (h.flags & flag.end_stream != 0) {
            if (conn_credit > 0) {
                c.lock.unlock(c.io);
                try c.writeLocked(.window_update, 0, 0, &windowUpdate(conn_credit));
                c.lock.lockUncancelable(c.io);
                // The stream cannot have gone: it is neither held nor closed.
            }
            return c.endStreamLocked(s);
        }
        const credit = takeCredit(&s.recv_unacked, &s.recv_window, c.limits.stream_window);
        var start_call = s.oversize and !s.dispatched;
        if (!start_call and !s.dispatched and !s.reset) if (c.handler.early) |early| {
            if (early(c.handler.ctx, s)) {
                s.early = true;
                start_call = true;
            }
        };
        if (start_call) c.markDispatched(s);
        c.lock.unlock(c.io);
        if (conn_credit > 0) try c.writeLocked(.window_update, 0, 0, &windowUpdate(conn_credit));
        if (credit > 0) try c.writeLocked(.window_update, 0, h.stream, &windowUpdate(credit));
        if (start_call) c.handler.request(c.handler.ctx, c, s);
    }

    /// Returns the bytes to credit back once half the window is used.
    fn takeCredit(unacked: *u32, window: *i64, full: u32) u32 {
        if (unacked.* < full / 2) return 0;
        const credit = unacked.*;
        unacked.* = 0;
        window.* += credit;
        return credit;
    }

    fn setOversize(c: *Connection, s: *Stream) void {
        s.oversize = true;
        s.body.clearAndFree(c.gpa);
    }

    /// The request has ended. Called under `lock`, which it releases.
    fn endStreamLocked(c: *Connection, s: *Stream) HandleError!void {
        s.remote_closed = true;
        if (s.dispatched) {
            c.maybeDestroy(s);
            c.lock.unlock(c.io);
            return;
        }
        c.markDispatched(s);
        c.lock.unlock(c.io);
        c.handler.request(c.handler.ctx, c, s);
    }

    /// Under `lock`: the handler holds `s` from now on.
    fn markDispatched(c: *Connection, s: *Stream) void {
        s.dispatched = true;
        s.in_call = true;
        c.in_calls += 1;
    }

    /// Frees a stream nobody needs any more. Under `lock`.
    fn maybeDestroy(c: *Connection, s: *Stream) void {
        if (s.in_call) return;
        if (!s.reset and !(s.local_closed and s.remote_closed)) return;
        _ = c.streams.remove(s.id);
        c.destroyStream(s);
    }

    fn destroyStream(c: *Connection, s: *Stream) void {
        s.body.deinit(c.gpa);
        s.arena.deinit();
        c.gpa.destroy(s);
    }

    fn resetStream(c: *Connection, id: u31, code: ErrorCode) HandleError!void {
        c.lock.lockUncancelable(c.io);
        if (c.streams.get(id)) |s| {
            s.reset = true;
            c.maybeDestroy(s);
            c.changed.broadcast(c.io);
        }
        c.lock.unlock(c.io);
        try c.writeLocked(.rst_stream, 0, id, &windowUpdate(@backingInt(code)));
    }

    fn writeLocked(c: *Connection, frame_type: FrameType, flags: u8, stream: u31, payload: []const u8) Io.Writer.Error!void {
        c.write_lock.lockUncancelable(c.io);
        defer c.write_lock.unlock(c.io);
        try writeFrame(c.writer, frame_type, flags, stream, payload);
        try c.writer.flush();
    }

    // --- Sending, from a call's task ---

    fn sendable(c: *Connection, s: *Stream) SendError!void {
        if (c.closed) return error.ConnectionClosed;
        if (s.reset or s.local_closed) return error.StreamClosed;
    }

    pub fn sendHeaders(c: *Connection, s: *Stream, headers: []const Header, end_stream: bool) SendError!void {
        var block = try encodeHeaders(c.gpa, headers);
        defer block.deinit(c.gpa);
        c.lock.lockUncancelable(c.io);
        c.sendable(s) catch |err| {
            c.lock.unlock(c.io);
            return err;
        };
        const max_frame = c.peer.max_frame_size;
        if (end_stream) s.local_closed = true;
        c.lock.unlock(c.io);
        c.write_lock.lockUncancelable(c.io);
        defer c.write_lock.unlock(c.io);
        writeHeaderBlock(c.writer, s.id, block.items, end_stream, max_frame) catch return c.writeFailed();
        c.writer.flush() catch return c.writeFailed();
    }

    /// Sends `parts` as DATA frames, waiting for window as needed: at
    /// most `s.stall_ns` at a time and never beyond `s.deadline`, after
    /// which the stream is reset with `CANCEL` (design D3 of
    /// flight-sql-limits).
    pub fn sendData(c: *Connection, s: *Stream, parts: []const []const u8, end_stream: bool) SendError!void {
        var total: usize = 0;
        for (parts) |p| total += p.len;
        var part: usize = 0;
        var offset: usize = 0;
        var sent: usize = 0;
        while (true) {
            c.lock.lockUncancelable(c.io);
            // Each wait for window counts from its start.
            const give_up = waitLimit(c.io, s.stall_ns, s.deadline);
            while (true) {
                c.sendable(s) catch |err| {
                    c.lock.unlock(c.io);
                    return err;
                };
                if (sent == total or (c.send_window > 0 and s.send_window > 0)) break;
                if (give_up) |at| {
                    c.changed.waitTimeout(c.io, &c.lock, .{ .deadline = at }) catch {};
                    if (!Io.Clock.Timestamp.now(c.io, .awake).compare(.lt, at) and !(c.send_window > 0 and s.send_window > 0)) {
                        const unfinished = !s.reset and !c.closed;
                        s.reset = true;
                        const id = s.id;
                        c.changed.broadcast(c.io);
                        c.lock.unlock(c.io);
                        if (unfinished) c.writeLocked(.rst_stream, 0, id, &windowUpdate(@backingInt(ErrorCode.cancel))) catch {};
                        return error.StreamClosed;
                    }
                } else c.changed.waitUncancelable(c.io, &c.lock);
            }
            const room: usize = @intCast(@min(c.send_window, s.send_window));
            const n = @min(total - sent, room, c.peer.max_frame_size);
            c.send_window -= @intCast(n);
            s.send_window -= @intCast(n);
            const last = sent + n == total;
            if (last and end_stream) s.local_closed = true;
            c.lock.unlock(c.io);

            c.write_lock.lockUncancelable(c.io);
            defer c.write_lock.unlock(c.io);
            const head = (FrameHeader{
                .length = @intCast(n),
                .type = .data,
                .flags = if (last and end_stream) flag.end_stream else 0,
                .stream = s.id,
            }).encode();
            c.writer.writeAll(&head) catch return c.writeFailed();
            var left = n;
            while (left > 0) {
                const p = parts[part];
                const take = @min(left, p.len - offset);
                c.writer.writeAll(p[offset..][0..take]) catch return c.writeFailed();
                left -= take;
                offset += take;
                if (offset == p.len) {
                    part += 1;
                    offset = 0;
                }
            }
            sent += n;
            if (last) {
                c.writer.flush() catch return c.writeFailed();
                return;
            }
        }
    }

    /// When a wait for window that starts now gives up: after `stall_ns`
    /// (0: never), and no later than `deadline`.
    fn waitLimit(io: Io, stall_ns: u64, deadline: ?Io.Clock.Timestamp) ?Io.Clock.Timestamp {
        const stall: ?Io.Clock.Timestamp = if (stall_ns == 0) null else Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .{ .nanoseconds = stall_ns }, .clock = .awake });
        const a = stall orelse return deadline;
        const b = deadline orelse return a;
        return if (a.compare(.lte, b)) a else b;
    }

    fn writeFailed(c: *Connection) SendError {
        c.lock.lockUncancelable(c.io);
        c.closed = true;
        c.changed.broadcast(c.io);
        c.lock.unlock(c.io);
        return error.ConnectionClosed;
    }

    /// The call is done with `s`. A request whose body is still arriving
    /// (an oversize one) is reset with `NO_ERROR`, as RFC 9113 8.1 allows
    /// once the response is complete.
    pub fn release(c: *Connection, s: *Stream) void {
        c.lock.lockUncancelable(c.io);
        const unfinished = !s.remote_closed and !s.reset and !c.closed;
        s.in_call = false;
        c.in_calls -= 1;
        if (unfinished) s.reset = true;
        const id = s.id;
        c.maybeDestroy(s);
        c.changed.broadcast(c.io);
        c.lock.unlock(c.io);
        if (unfinished) c.writeLocked(.rst_stream, 0, id, &windowUpdate(@backingInt(ErrorCode.no_error))) catch {};
    }

    /// Waits until every call has released its stream.
    pub fn awaitCalls(c: *Connection) void {
        c.lock.lockUncancelable(c.io);
        defer c.lock.unlock(c.io);
        while (c.in_calls > 0) c.changed.waitUncancelable(c.io, &c.lock);
    }
};

/// A client's end of a connection, without tasks (see the file comment).
pub const Client = struct {
    gpa: Allocator,
    reader: *Io.Reader,
    writer: *Io.Writer,
    decoder: hpack.Decoder,
    peer: Settings = .{},
    next_stream: u31 = 1,
    send_window: i64 = default_window,
    /// The stream window we advertise; large, so results arrive quickly.
    window: u32 = 16 << 20,
    recv_unacked: u32 = 0,
    goaway: ?struct { last_stream: u31, code: ErrorCode } = null,

    pub fn init(gpa: Allocator, reader: *Io.Reader, writer: *Io.Writer) Client {
        return .{ .gpa = gpa, .reader = reader, .writer = writer, .decoder = .init(gpa, 4096) };
    }

    pub fn deinit(c: *Client) void {
        c.decoder.deinit();
    }

    pub const Error = ConnectionError || Io.Reader.Error || Io.Writer.Error || Allocator.Error || error{ GoAway, ConnectionClosed };

    /// Sends the preface and our settings.
    pub fn start(c: *Client) Error!void {
        try c.writer.writeAll(preface);
        const settings = settingsPayload(&.{ .{ 2, 0 }, .{ 4, c.window } });
        try writeFrame(c.writer, .settings, 0, 0, settings[0..12]);
        if (c.window > default_window)
            try writeFrame(c.writer, .window_update, 0, 0, &windowUpdate(c.window - @as(u32, @intCast(default_window))));
        try c.writer.flush();
    }

    pub const Response = struct {
        headers: []const Header = &.{},
        trailers: []const Header = &.{},
        body: []const u8 = "",
        /// The server reset the stream.
        reset: ?ErrorCode = null,

        pub fn header(r: Response, name: []const u8) ?[]const u8 {
            for (r.headers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
            for (r.trailers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
            return null;
        }
    };

    /// Sends a request with `body` and reads until its stream ends. The
    /// response lives in `arena`.
    pub fn call(c: *Client, arena: Allocator, headers: []const Header, body: []const u8) Error!Response {
        var st = try c.request(arena, headers, body);
        return c.response(arena, &st);
    }

    /// Sends a request with `body` without reading its response (tests of
    /// clients that stop reading); `response` reads it.
    pub fn request(c: *Client, arena: Allocator, headers: []const Header, body: []const u8) Error!State {
        return c.requestEnding(arena, headers, body, true);
    }

    /// `request`, but with `end_stream` false the stream stays open after
    /// `body` (a client that waits for the response first).
    pub fn requestEnding(c: *Client, arena: Allocator, headers: []const Header, body: []const u8, end_stream: bool) Error!State {
        const id = c.next_stream;
        c.next_stream += 2;
        var block = try encodeHeaders(c.gpa, headers);
        defer block.deinit(c.gpa);
        try writeHeaderBlock(c.writer, id, block.items, end_stream and body.len == 0, c.peer.max_frame_size);
        try c.writer.flush();
        var st: State = .{ .id = id, .send_window = c.peer.initial_window_size };
        var sent: usize = 0;
        while (sent < body.len) {
            if (st.done) break;
            const room = @min(c.send_window, st.send_window);
            if (room <= 0) {
                try c.readOne(arena, &st);
                continue;
            }
            const n = @min(body.len - sent, @as(usize, @intCast(room)), c.peer.max_frame_size);
            const last = sent + n == body.len;
            try writeFrame(c.writer, .data, if (last and end_stream) flag.end_stream else 0, id, body[sent..][0..n]);
            c.send_window -= @intCast(n);
            st.send_window -= @intCast(n);
            sent += n;
            if (last) try c.writer.flush();
        }
        try c.writer.flush();
        return st;
    }

    /// Reads until the stream of `st` ends.
    pub fn response(c: *Client, arena: Allocator, st: *State) Error!Response {
        while (!st.done) try c.readOne(arena, st);
        return st.response;
    }

    /// A request sent, its response not yet read.
    pub const State = struct {
        id: u31,
        send_window: i64,
        response: Response = .{},
        body: std.ArrayList(u8) = .empty,
        got_headers: bool = false,
        done: bool = false,
    };

    fn readOne(c: *Client, arena: Allocator, st: *State) Error!void {
        const f = readFrame(c.reader, c.peer.max_frame_size) catch |err| switch (err) {
            error.EndOfStream => return error.ConnectionClosed,
            else => |e| return e,
        };
        const h = f.header;
        switch (h.type) {
            .settings => {
                if (h.flags & flag.ack != 0) return;
                const before = c.peer.initial_window_size;
                try c.peer.apply(f.payload);
                st.send_window += @as(i64, c.peer.initial_window_size) - before;
                try writeFrame(c.writer, .settings, flag.ack, 0, "");
                try c.writer.flush();
            },
            .ping => if (h.flags & flag.ack == 0) {
                try writeFrame(c.writer, .ping, flag.ack, 0, f.payload);
                try c.writer.flush();
            },
            .window_update => {
                const increment: i64 = std.mem.readInt(u32, f.payload[0..4], .big) & 0x7fffffff;
                if (h.stream == 0) c.send_window += increment else if (h.stream == st.id) st.send_window += increment;
            },
            .headers, .continuation => {
                var block: std.ArrayList(u8) = .empty;
                defer block.deinit(c.gpa);
                try block.appendSlice(c.gpa, try content(f));
                var flags = h.flags;
                const end_stream = flags & flag.end_stream != 0;
                while (flags & flag.end_headers == 0) {
                    const more = try readFrame(c.reader, c.peer.max_frame_size);
                    if (more.header.type != .continuation) return error.Protocol;
                    try block.appendSlice(c.gpa, more.payload);
                    flags = more.header.flags;
                }
                var list: std.ArrayList(Header) = .empty;
                c.decoder.decode(arena, block.items, &list, 1 << 20) catch |err| switch (err) {
                    error.Compression, error.HeaderListTooLarge => return error.Compression,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                if (h.stream != st.id) return;
                if (!st.got_headers and !end_stream) {
                    st.response.headers = list.items;
                    st.got_headers = true;
                } else if (!st.got_headers) {
                    // Trailers-only.
                    st.response.headers = list.items;
                    st.got_headers = true;
                    st.response.trailers = list.items;
                } else st.response.trailers = list.items;
                if (end_stream) c.finish(arena, st);
            },
            .data => {
                const data = try content(f);
                c.recv_unacked += @intCast(f.payload.len);
                if (h.stream == st.id) try st.body.appendSlice(arena, data);
                if (c.recv_unacked >= c.window / 2) {
                    try writeFrame(c.writer, .window_update, 0, 0, &windowUpdate(c.recv_unacked));
                    if (h.stream == st.id and h.flags & flag.end_stream == 0)
                        try writeFrame(c.writer, .window_update, 0, h.stream, &windowUpdate(c.recv_unacked));
                    c.recv_unacked = 0;
                    try c.writer.flush();
                }
                if (h.stream == st.id and h.flags & flag.end_stream != 0) c.finish(arena, st);
            },
            .rst_stream => if (h.stream == st.id) {
                st.response.reset = @fromBackingInt(@intCast(std.mem.readInt(u32, f.payload[0..4], .big)));
                // A response already complete except for its end stands.
                c.finish(arena, st);
            },
            .goaway => {
                const last: u31 = @truncate(std.mem.readInt(u32, f.payload[0..4], .big));
                c.goaway = .{ .last_stream = last, .code = @fromBackingInt(@intCast(std.mem.readInt(u32, f.payload[4..8], .big))) };
                if (st.id > last) return error.GoAway;
            },
            else => {},
        }
    }

    fn finish(_: *Client, _: Allocator, st: *State) void {
        st.response.body = st.body.items;
        st.done = true;
    }
};

const testing = std.testing;

test "frame headers and settings" {
    const h: FrameHeader = .{ .length = 16384, .type = .headers, .flags = flag.end_headers | flag.end_stream, .stream = 3 };
    try testing.expectEqual(h, FrameHeader.parse(&h.encode()));
    var s: Settings = .{};
    const payload = settingsPayload(&.{ .{ 4, 1 << 20 }, .{ 5, 1 << 15 }, .{ 99, 7 } });
    try s.apply(payload[0..18]);
    try testing.expectEqual(@as(u32, 1 << 20), s.initial_window_size);
    try testing.expectEqual(@as(u32, 1 << 15), s.max_frame_size);
    try testing.expectError(error.FlowControl, s.apply(&settingsPayload(&.{.{ 4, 1 << 31 }})[0..6].*));
    try testing.expectError(error.Protocol, s.apply(&settingsPayload(&.{.{ 5, 100 }})[0..6].*));
    try testing.expectError(error.Protocol, s.apply(&settingsPayload(&.{.{ 2, 2 }})[0..6].*));
    try testing.expectError(error.FrameSize, s.apply("12345"));
}

test "padding and priority are stripped" {
    const padded: Frame = .{ .header = .{ .length = 0, .type = .data, .flags = flag.padded, .stream = 1 }, .payload = "\x02abc\x00\x00" };
    try testing.expectEqualStrings("abc", try content(padded));
    const prio: Frame = .{ .header = .{ .length = 0, .type = .headers, .flags = flag.priority, .stream = 1 }, .payload = "\x00\x00\x00\x00\x10block" };
    try testing.expectEqualStrings("block", try content(prio));
    const bad: Frame = .{ .header = .{ .length = 0, .type = .data, .flags = flag.padded, .stream = 1 }, .payload = "\x09ab" };
    try testing.expectError(error.Protocol, content(bad));
}

/// A server connection fed with fixed input, its output captured: drives
/// the frame handling without sockets.
const Fixture = struct {
    out: std.Io.Writer.Allocating,
    requests: std.ArrayList(*Stream) = .empty,
    /// Release each stream as soon as it arrives (a handler that answers
    /// at once); otherwise `run` releases them after `serve`.
    release_now: bool = false,
    count: usize = 0,

    fn onRequest(ctx: *anyopaque, conn: *Connection, s: *Stream) void {
        const fx: *Fixture = @ptrCast(@alignCast(ctx));
        fx.count += 1;
        if (fx.release_now) return conn.release(s);
        fx.requests.append(testing.allocator, s) catch @panic("test out of memory");
    }

    fn run(fx: *Fixture, input: []const u8, limits: Limits) !Connection.ServeError!void {
        var reader: std.Io.Reader = .fixed(input);
        var conn: Connection = .init(testing.allocator, testing.io, &reader, &fx.out.writer, limits, .{ .ctx = fx, .request = onRequest });
        defer conn.deinit();
        const result = conn.serve();
        for (fx.requests.items) |s| conn.release(s);
        return result;
    }

    /// The frames the server wrote.
    fn frames(fx: *Fixture, a: Allocator) ![]Frame {
        var list: std.ArrayList(Frame) = .empty;
        var reader: std.Io.Reader = .fixed(fx.out.written());
        while (true) {
            const f = readFrame(&reader, 1 << 24) catch break;
            try list.append(a, .{ .header = f.header, .payload = try a.dupe(u8, f.payload) });
        }
        return list.items;
    }
};

fn requestBytes(a: Allocator, frames: []const struct { FrameType, u8, u31, []const u8 }) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll(preface);
    for (frames) |f| try writeFrame(&out.writer, f[0], f[1], f[2], f[3]);
    return out.written();
}

fn headerBlock(a: Allocator, headers: []const Header) ![]u8 {
    var block = try encodeHeaders(a, headers);
    return block.toOwnedSlice(a);
}

test "a request reaches the handler" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const block = try headerBlock(a, &.{ .{ .name = ":method", .value = "POST" }, .{ .name = ":path", .value = "/x" } });
    const input = try requestBytes(a, &.{
        .{ .settings, 0, 0, "" },
        .{ .headers, flag.end_headers, 1, block },
        .{ .data, 0, 1, "hello " },
        .{ .data, flag.end_stream, 1, "world" },
        .{ .ping, 0, 0, "12345678" },
    });
    var fx: Fixture = .{ .out = .init(testing.allocator) };
    defer fx.out.deinit();
    defer fx.requests.deinit(testing.allocator);
    var seen: [2][]const u8 = undefined;
    const Check = struct {
        var paths: *[2][]const u8 = undefined;
        fn onRequest(ctx: *anyopaque, conn: *Connection, s: *Stream) void {
            Fixture.onRequest(ctx, conn, s);
            paths[0] = a_dupe(s.header(":path").?);
            paths[1] = a_dupe(s.body.items);
        }
        var buf: [2][64]u8 = undefined;
        var n: usize = 0;
        fn a_dupe(x: []const u8) []const u8 {
            const i = n;
            n += 1;
            @memcpy(buf[i][0..x.len], x);
            return buf[i][0..x.len];
        }
    };
    Check.paths = &seen;
    var reader: std.Io.Reader = .fixed(input);
    var conn: Connection = .init(testing.allocator, testing.io, &reader, &fx.out.writer, .{ .grpc_message_limit = null }, .{ .ctx = &fx, .request = Check.onRequest });
    defer conn.deinit();
    try testing.expectError(error.EndOfStream, conn.serve());
    try testing.expectEqualStrings("/x", seen[0]);
    try testing.expectEqualStrings("hello world", seen[1]);
    for (fx.requests.items) |s| conn.release(s);
    const out = try fx.frames(a);
    // Our SETTINGS, the connection WINDOW_UPDATE, the SETTINGS ACK, the PING ACK.
    try testing.expectEqual(FrameType.settings, out[0].header.type);
    try testing.expectEqual(FrameType.window_update, out[1].header.type);
    try testing.expectEqual(FrameType.settings, out[2].header.type);
    try testing.expectEqual(flag.ack, out[2].header.flags);
    try testing.expectEqual(FrameType.ping, out[3].header.type);
    try testing.expectEqualStrings("12345678", out[3].payload);
}

test "a send that waits too long for window resets the stream" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const block = try headerBlock(a, &.{ .{ .name = ":method", .value = "POST" }, .{ .name = ":path", .value = "/x" } });
    // A peer that grants no window to streams (INITIAL_WINDOW_SIZE 0).
    const input = try requestBytes(a, &.{
        .{ .settings, 0, 0, "\x00\x04\x00\x00\x00\x00" },
        .{ .headers, flag.end_headers | flag.end_stream, 1, block },
    });
    const Answer = struct {
        var outcome: ?SendError = null;
        var waited_ns: i96 = 0;
        fn onRequest(ctx: *anyopaque, conn: *Connection, s: *Stream) void {
            _ = ctx;
            defer conn.release(s);
            s.stall_ns = 50 * std.time.ns_per_ms;
            const start = Io.Clock.Timestamp.now(testing.io, .awake);
            conn.sendData(s, &.{"hello"}, false) catch |err| {
                outcome = err;
            };
            waited_ns = start.durationTo(Io.Clock.Timestamp.now(testing.io, .awake)).raw.nanoseconds;
        }
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var reader: std.Io.Reader = .fixed(input);
    var conn: Connection = .init(testing.allocator, testing.io, &reader, &out.writer, .{ .grpc_message_limit = null }, .{ .ctx = undefined, .request = Answer.onRequest });
    defer conn.deinit();
    try testing.expectError(error.EndOfStream, conn.serve());
    try testing.expectEqual(@as(?SendError, error.StreamClosed), Answer.outcome);
    try testing.expect(Answer.waited_ns >= 50 * std.time.ns_per_ms);
    var r: std.Io.Reader = .fixed(out.written());
    var reset = false;
    while (readFrame(&r, 1 << 24)) |f| {
        if (f.header.type == .rst_stream and f.header.stream == 1) {
            reset = true;
            try testing.expectEqual(@as(u32, @backingInt(ErrorCode.cancel)), std.mem.readInt(u32, f.payload[0..4], .big));
        }
        try testing.expect(f.header.type != .data);
    } else |_| {}
    try testing.expect(reset);
}

test "protocol errors end the connection with GOAWAY" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const block = try headerBlock(a, &.{.{ .name = ":path", .value = "/x" }});
    const cases = [_]struct { []const struct { FrameType, u8, u31, []const u8 }, ErrorCode }{
        .{ &.{.{ .data, 0, 0, "x" }}, .protocol_error }, // DATA on stream 0
        .{ &.{.{ .headers, flag.end_headers, 2, block }}, .protocol_error }, // even stream id
        .{ &.{.{ .headers, flag.end_headers, 1, "\xbe" }}, .compression_error }, // bad index
        .{ &.{.{ .push_promise, 0, 1, "\x00\x00\x00\x02" }}, .protocol_error },
        .{ &.{.{ .continuation, flag.end_headers, 1, block }}, .protocol_error }, // without HEADERS
        .{ &.{ .{ .headers, 0, 1, block }, .{ .ping, 0, 0, "12345678" } }, .protocol_error }, // frame inside a header block
        .{ &.{.{ .ping, 0, 0, "1234" }}, .frame_size_error },
        .{ &.{.{ .window_update, 0, 0, "\x00\x00\x00\x00" }}, .protocol_error },
        .{ &.{.{ .window_update, 0, 0, "\x7f\xff\xff\xff" }}, .flow_control_error },
        .{ &.{.{ .settings, 0, 0, "\x00\x04\x80\x00\x00\x00" }}, .flow_control_error },
        .{ &.{.{ .data, 0, 7, "x" }}, .protocol_error }, // DATA on an idle stream
    };
    for (cases) |case| {
        var fx: Fixture = .{ .out = .init(testing.allocator) };
        defer fx.out.deinit();
        defer fx.requests.deinit(testing.allocator);
        (try fx.run(try requestBytes(a, case[0]), .{})) catch {};
        const out = try fx.frames(a);
        const last = out[out.len - 1];
        try testing.expectEqual(FrameType.goaway, last.header.type);
        try testing.expectEqual(case[1], @as(ErrorCode, @fromBackingInt(@intCast(std.mem.readInt(u32, last.payload[4..8], .big)))));
    }
}

test "not HTTP/2" {
    var fx: Fixture = .{ .out = .init(testing.allocator) };
    defer fx.out.deinit();
    defer fx.requests.deinit(testing.allocator);
    try testing.expectError(error.NotHttp2, try fx.run("GET / HTTP/1.1\r\nHost: x\r\n\r\n", .{}));
    try testing.expectError(error.NotHttp2, try fx.run("GET", .{}));
    try testing.expectEqual(@as(usize, 0), fx.out.written().len);
}

test "an oversize gRPC message is dispatched early, then reset" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const block = try headerBlock(a, &.{.{ .name = ":path", .value = "/x" }});
    const input = try requestBytes(a, &.{
        .{ .headers, flag.end_headers, 1, block },
        // A message announcing 300 MiB.
        .{ .data, 0, 1, "\x00\x12\xc0\x00\x00abc" },
        .{ .data, 0, 1, "more" },
    });
    var fx: Fixture = .{ .out = .init(testing.allocator), .release_now = true };
    defer fx.out.deinit();
    defer fx.requests.deinit(testing.allocator);
    try testing.expectError(error.EndOfStream, try fx.run(input, .{}));
    try testing.expectEqual(@as(usize, 1), fx.count);
    const out = try fx.frames(a);
    // `release` reset the unfinished stream with NO_ERROR.
    const last = out[out.len - 1];
    try testing.expectEqual(FrameType.rst_stream, last.header.type);
    try testing.expectEqual(@as(u31, 1), last.header.stream);
}

test "too many streams, too many pings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const block = try headerBlock(a, &.{.{ .name = ":path", .value = "/x" }});
    // With room for one stream, the second open one is refused.
    var fx: Fixture = .{ .out = .init(testing.allocator) };
    defer fx.out.deinit();
    defer fx.requests.deinit(testing.allocator);
    (try fx.run(try requestBytes(a, &.{ .{ .headers, flag.end_headers, 1, block }, .{ .headers, flag.end_headers, 3, block } }), .{ .max_streams = 1 })) catch {};
    const out = try fx.frames(a);
    try testing.expectEqual(FrameType.rst_stream, out[out.len - 1].header.type);
    try testing.expectEqual(@as(u31, 3), out[out.len - 1].header.stream);
    try testing.expectEqual(@as(u32, @backingInt(ErrorCode.refused_stream)), std.mem.readInt(u32, out[out.len - 1].payload[0..4], .big));

    var pings: std.ArrayList(struct { FrameType, u8, u31, []const u8 }) = .empty;
    for (0..4) |_| try pings.append(a, .{ .ping, 0, 0, "12345678" });
    var fx2: Fixture = .{ .out = .init(testing.allocator) };
    defer fx2.out.deinit();
    defer fx2.requests.deinit(testing.allocator);
    (try fx2.run(try requestBytes(a, pings.items), .{ .abuse_frames = 3 })) catch {};
    const out2 = try fx2.frames(a);
    const last = out2[out2.len - 1];
    try testing.expectEqual(FrameType.goaway, last.header.type);
    try testing.expectEqual(ErrorCode.enhance_your_calm, @as(ErrorCode, @fromBackingInt(@intCast(std.mem.readInt(u32, last.payload[4..8], .big)))));
}

/// A server on a loopback socket that answers each request on a task of
/// its own: headers, the request body twice, then trailers.
const EchoServer = struct {
    listener: Io.net.Server,
    calls: Io.Group = .init,

    fn answer(conn: *Connection, s: *Stream) void {
        defer conn.release(s);
        conn.sendHeaders(s, &.{ .{ .name = ":status", .value = "200" }, .{ .name = "x-path", .value = s.header(":path") orelse "" } }, false) catch return;
        conn.sendData(s, &.{ s.body.items, s.body.items }, false) catch return;
        conn.sendHeaders(s, &.{.{ .name = "x-done", .value = "yes" }}, true) catch return;
    }

    fn onRequest(ctx: *anyopaque, conn: *Connection, s: *Stream) void {
        const es: *EchoServer = @ptrCast(@alignCast(ctx));
        es.calls.concurrent(testing.io, answer, .{ conn, s }) catch answer(conn, s);
    }

    fn connection(es: *EchoServer) !void {
        const stream = try es.listener.accept(testing.io);
        defer stream.close(testing.io);
        var rbuf: [32 * 1024]u8 = undefined;
        var wbuf: [32 * 1024]u8 = undefined;
        var reader = stream.reader(testing.io, &rbuf);
        var writer = stream.writer(testing.io, &wbuf);
        var conn: Connection = .init(testing.allocator, testing.io, &reader.interface, &writer.interface, .{}, .{ .ctx = es, .request = onRequest });
        defer conn.deinit();
        conn.serve() catch {};
        conn.awaitCalls();
    }
};

fn echoClient(port: u16, window: u32, size: usize) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var rbuf: [32 * 1024]u8 = undefined;
    var wbuf: [32 * 1024]u8 = undefined;
    var reader = stream.reader(testing.io, &rbuf);
    var writer = stream.writer(testing.io, &wbuf);
    var client: Client = .init(testing.allocator, &reader.interface, &writer.interface);
    defer client.deinit();
    client.window = window;
    try client.start();
    const body = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 7);
    for (0..3) |round| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const r = try client.call(arena_state.allocator(), &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":path", .value = if (round == 0) "/a" else "/b" },
        }, body);
        try testing.expectEqual(@as(?ErrorCode, null), r.reset);
        try testing.expectEqualStrings("200", r.header(":status").?);
        try testing.expectEqualStrings(if (round == 0) "/a" else "/b", r.header("x-path").?);
        try testing.expectEqualStrings("yes", r.header("x-done").?);
        try testing.expectEqual(2 * size, r.body.len);
        try testing.expectEqualSlices(u8, body, r.body[0..size]);
        try testing.expectEqualSlices(u8, body, r.body[size..]);
    }
}

test "clients and server over a socket, with flow control both ways" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var es: EchoServer = .{ .listener = try address.listen(testing.io, .{}) };
    defer es.listener.deinit(testing.io);
    const port = es.listener.socket.address.getPort();
    // Two connections at once: one with a small window, so the server's
    // sends wait for its WINDOW_UPDATEs; the bodies exceed the server's
    // stream window of 1 MiB, so the client waits for the server's.
    var server_a = try testing.io.concurrent(EchoServer.connection, .{&es});
    var server_b = try testing.io.concurrent(EchoServer.connection, .{&es});
    var client_a = try testing.io.concurrent(echoClient, .{ port, 100_000, 3 << 20 });
    var client_b = try testing.io.concurrent(echoClient, .{ port, 16 << 20, 100 });
    const ra = client_a.await(testing.io);
    const rb = client_b.await(testing.io);
    try server_a.await(testing.io);
    try server_b.await(testing.io);
    try es.calls.await(testing.io);
    try ra;
    try rb;
}

fn fuzzConnection(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var with_preface: [preface.len + 1024]u8 = undefined;
    @memcpy(with_preface[0..preface.len], preface);
    @memcpy(with_preface[preface.len..][0..input.len], input);
    var fx: Fixture = .{ .out = .init(testing.allocator) };
    defer fx.out.deinit();
    defer fx.requests.deinit(testing.allocator);
    (try fx.run(with_preface[0 .. preface.len + input.len], .{ .max_streams = 4, .max_body = 256, .grpc_message_limit = 64 })) catch {};
}

test "fuzz: HTTP/2 server frames" {
    try testing.fuzz({}, fuzzConnection, .{ .corpus = &.{
        "\x00\x00\x00\x04\x00\x00\x00\x00\x00",
        "\x00\x00\x08\x06\x00\x00\x00\x00\x0012345678",
        "\x00\x00\x05\x01\x05\x00\x00\x00\x01\x44\x02/x\x80\x80",
        "\x00\x00\x0a\x01\x04\x00\x00\x00\x01\x83\x86\x44\x02/x\x40\x01a\x01b\x00\x00\x03\x00\x01\x00\x00\x00\x01abc",
    } });
}
