//! The Arrow Flight SQL server of `scratchdb serve` (server and flight-sql
//! specs; change flight-sql-server): results as Arrow arrays
//! (`results.zig`), tokens, sessions and prepared statement handles
//! (`sessions.zig`), the Flight SQL calls (`flight_sql.zig`,
//! `sql_info.zig`, `metadata.zig`), parameter values from Arrow
//! (`params.zig`), bulk ingest's Arrow arrays (`ingest.zig`), the client
//! of the CLI's client mode (`client.zig`, change cli-client-mode), TLS
//! (`tls.zig`, change tls-serve), and here the listener, its connections
//! and shutdown (design D2 and D10).
//! Imports `session` and below, and `wire` for the protocols; `cli`
//! imports it for `serve` and `--connect`.
//!
//! `Server.run` accepts on the caller's task; each connection runs on a
//! task of `connections`, each request on a task of its connection's
//! `calls`. `stop` (from a signal's watcher, or a test) closes the
//! listener, sends `GOAWAY` everywhere, gives running calls up to a second,
//! then shuts every socket down, which ends the connections' readers.
//! With TLS, a connection's handshake runs on its own task before HTTP/2
//! starts (design D2 of tls-serve); a connection is in `open` from its
//! start, so `stop` also ends one still in its handshake.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const session = @import("session.zig");
const wire = @import("wire.zig");
const http2 = wire.http2;

pub const results = @import("server/results.zig");
pub const sessions = @import("server/sessions.zig");
pub const sql_info = @import("server/sql_info.zig");
pub const flight_sql = @import("server/flight_sql.zig");
pub const params = @import("server/params.zig");
pub const metadata = @import("server/metadata.zig");
pub const ingest = @import("server/ingest.zig");
pub const client = @import("server/client.zig");
pub const Client = client.Client;
pub const tls = @import("server/tls.zig");

/// How long `stop` waits for running calls.
pub const grace_ns: u64 = std.time.ns_per_s;

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    db: *session.Database,
    registry: sessions.Registry,
    service: flight_sql.Service,
    listener: Io.net.Server,
    /// The port the listener is bound to.
    port: u16,
    connections: Io.Group = .init,
    lock: Io.Mutex = .init,
    open: std.ArrayList(*Connection) = .empty,
    stopping: bool = false,
    /// The certificate and key of TLS; null: plaintext.
    tls_pair: ?*tls.Pair,
    /// Tests: key updates after this many records the server sends.
    test_max_encrypt_seq: ?u64 = null,

    pub const BindError = Io.net.IpAddress.ListenError;
    /// Binding, or setting up the credential check (design D6 of
    /// users-and-sign-in).
    pub const InitError = BindError || error{ OutOfMemory, NoSecureRandom };

    /// Binds 127.0.0.1:`port` (0: a free port), speaking TLS with
    /// `tls_pair` when it is given (the caller keeps it until `deinit`).
    /// The server must not move once `run` starts (`service` points to
    /// `registry`). Clients sign in as users of `db` (change
    /// users-and-sign-in).
    pub fn init(gpa: Allocator, io: Io, db: *session.Database, port: u16, tls_pair: ?*tls.Pair) InitError!Server {
        var registry = try sessions.Registry.init(gpa, io, db);
        errdefer registry.deinit();
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const listener = try address.listen(io, .{ .reuse_address = true });
        return .{
            .gpa = gpa,
            .io = io,
            .db = db,
            .registry = registry,
            .service = undefined,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .tls_pair = tls_pair,
        };
    }

    /// Ends every session; after `run` returned.
    pub fn deinit(s: *Server) void {
        s.listener.deinit(s.io);
        s.registry.deinit();
        s.open.deinit(s.gpa);
    }

    /// Accepts until `stop`, then waits for every connection to end.
    pub fn run(s: *Server) void {
        s.service = .{ .gpa = s.gpa, .io = s.io, .registry = &s.registry };
        while (true) {
            const stream = s.listener.accept(s.io) catch |err| {
                if (s.isStopping()) break;
                switch (err) {
                    // Too many connections or a client that left: go on.
                    error.ConnectionAborted, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => continue,
                    else => break,
                }
            };
            if (s.isStopping()) {
                stream.close(s.io);
                break;
            }
            s.connections.concurrent(s.io, serveConnection, .{ s, stream }) catch {
                // No task for it: refuse the connection.
                stream.close(s.io);
            };
        }
        s.connections.await(s.io) catch {};
    }

    fn isStopping(s: *Server) bool {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return s.stopping;
    }

    /// Stops accepting, ends the connections (design D10).
    pub fn stop(s: *Server) void {
        s.lock.lockUncancelable(s.io);
        if (s.stopping) {
            s.lock.unlock(s.io);
            return;
        }
        s.stopping = true;
        s.lock.unlock(s.io);
        // Wakes a blocked `accept` by connecting to it (`shutdown` of a
        // listening socket does not on macOS); `run` sees `stopping`.
        const self: Io.net.IpAddress = .{ .ip4 = .loopback(s.port) };
        if (self.connect(s.io, .{ .mode = .stream })) |wake| wake.close(s.io) else |_| {}
        s.forEach(goAway);
        // Up to a second for the calls that run.
        const start = Io.Clock.awake.now(s.io).nanoseconds;
        while (s.callsRunning() and Io.Clock.awake.now(s.io).nanoseconds - start < grace_ns) {
            Io.sleep(s.io, .fromMilliseconds(10), .awake) catch break;
        }
        s.forEach(shutdownSocket);
    }

    fn forEach(s: *Server, f: fn (*Connection, Io) void) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        for (s.open.items) |c| f(c, s.io);
    }

    fn goAway(c: *Connection, _: Io) void {
        if (c.ready) c.http.goAway(.no_error);
    }

    fn shutdownSocket(c: *Connection, io: Io) void {
        c.stream.shutdown(io, .both) catch {};
    }

    fn callsRunning(s: *Server) bool {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        for (s.open.items) |c| {
            if (!c.ready) continue;
            c.http.lock.lockUncancelable(s.io);
            const n = c.http.in_calls;
            c.http.lock.unlock(s.io);
            if (n > 0) return true;
        }
        return false;
    }

    fn serveConnection(s: *Server, stream: Io.net.Stream) void {
        defer stream.close(s.io);
        // The socket's buffers; with TLS they carry ciphertext, and the
        // reader's holds a whole record (`tls.lib.input_buffer_len`).
        var read_buffer: [32 * 1024]u8 = undefined;
        var write_buffer: [32 * 1024]u8 = undefined;
        var reader = stream.reader(s.io, &read_buffer);
        var writer = stream.writer(s.io, &write_buffer);
        var c: Connection = .{ .server = s, .stream = stream, .http = undefined };
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (s.stopping) return;
            s.open.append(s.gpa, &c) catch return;
        }
        defer {
            s.lock.lockUncancelable(s.io);
            for (s.open.items, 0..) |x, i| if (x == &c) {
                _ = s.open.swapRemove(i);
                break;
            };
            s.lock.unlock(s.io);
        }
        var input: *Io.Reader = &reader.interface;
        var output: *Io.Writer = &writer.interface;
        // With TLS: the handshake, then HTTP/2 over the cleartext reader
        // and writer (design D2 of tls-serve). A failed handshake closes
        // the connection, quietly.
        var secure: tls.lib.Connection = undefined;
        var clear_read_buffer: [32 * 1024]u8 = undefined;
        var clear_write_buffer: [32 * 1024]u8 = undefined;
        var clear_reader: tls.lib.Connection.Reader = undefined;
        var clear_writer: tls.lib.Connection.Writer = undefined;
        if (s.tls_pair) |pair| {
            secure = tls.accept(s.io, input, output, pair) catch return;
            if (s.test_max_encrypt_seq) |m| secure.max_encrypt_seq = m;
            clear_reader = secure.reader(&clear_read_buffer);
            clear_writer = secure.writer(&clear_write_buffer);
            input = &clear_reader.interface;
            output = &clear_writer.interface;
        }
        defer if (s.tls_pair != null) secure.close() catch {};
        c.http = .init(s.gpa, s.io, input, output, .{}, .{ .ctx = &c, .request = Connection.onRequest, .early = Connection.early });
        defer c.http.deinit();
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            c.ready = true;
        }
        defer {
            s.lock.lockUncancelable(s.io);
            c.ready = false;
            s.lock.unlock(s.io);
        }
        c.http.serve() catch {};
        c.http.awaitCalls();
        c.calls.await(s.io) catch {};
    }
};

const Connection = struct {
    server: *Server,
    stream: Io.net.Stream,
    http: http2.Connection,
    calls: Io.Group = .init,
    /// `http` is set up (under the server's lock): `stop` sends `GOAWAY`
    /// to ready connections only, and shuts every socket down.
    ready: bool = false,

    fn early(_: *anyopaque, stream: *const http2.Stream) bool {
        return flight_sql.answersEarly(stream);
    }

    fn onRequest(ctx: *anyopaque, conn: *http2.Connection, stream: *http2.Stream) void {
        const c: *Connection = @ptrCast(@alignCast(ctx));
        const svc = &c.server.service;
        c.calls.concurrent(c.server.io, flight_sql.Service.handle, .{ svc, conn, stream }) catch svc.handle(conn, stream);
    }
};

test {
    _ = results;
    _ = sessions;
    _ = sql_info;
    _ = flight_sql;
    _ = params;
    _ = ingest;
    _ = client;
    _ = metadata;
    _ = @import("server/tests.zig");
    _ = @import("server/tls.zig");
}
