//! The Flight SQL calls (flight-sql spec; design D5, D6, D8 and D9 of
//! flight-sql-server, D5 of streamed-results, D1 to D8 of
//! flight-sql-prepared-statements): `Service.handle` answers one request
//! on its own task: `Handshake`, `GetFlightInfo` of a statement query or a
//! prepared statement (a query is bound there and runs at `DoGet`, which
//! sends its batches as they come), of `CommandGetSqlInfo` or of a
//! metadata command (`metadata.zig`), `DoGet` of their tickets, `DoPut` of statement updates, parameter values,
//! prepared updates and bulk ingest (`ingest.zig`), and the actions `CloseSession`,
//! `CreatePreparedStatement` and `ClosePreparedStatement`. Everything else
//! is `UNIMPLEMENTED`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("../types.zig");
const session = @import("../session.zig");
const wire = @import("../wire.zig");
const http2 = wire.http2;
const grpc = wire.grpc;
const flight = wire.flight;
const arrow = wire.arrow;
const sessions = @import("sessions.zig");
const results = @import("results.zig");
const sql_info = @import("sql_info.zig");
const params = @import("params.zig");
const metadata = @import("metadata.zig");
const ingest = @import("ingest.zig");

pub const Service = struct {
    gpa: Allocator,
    io: Io,
    registry: *sessions.Registry,

    /// Answers the request on `stream` and releases it.
    pub fn handle(svc: *Service, conn: *http2.Connection, stream: *http2.Stream) void {
        defer conn.release(stream);
        var arena = std.heap.ArenaAllocator.init(svc.gpa);
        defer arena.deinit();
        var call: grpc.Call = .{ .conn = conn, .stream = stream };
        svc.dispatch(arena.allocator(), &call) catch |err| switch (err) {
            // The server's own failure; the connection stays.
            error.OutOfMemory => call.finish(.resource_exhausted, "the server ran out of memory") catch {},
            error.StreamClosed, error.ConnectionClosed => {},
        };
    }

    /// Takes the session of `entry` for `call`: its statements stop at the
    /// call's deadline (design D1 of flight-sql-limits).
    fn lockFor(svc: *Service, entry: *sessions.Entry, call: *const grpc.Call) void {
        entry.call_lock.lockUncancelable(svc.io);
        entry.session.call_deadline = call.deadline;
    }

    fn unlockFor(svc: *Service, entry: *sessions.Entry) void {
        entry.session.call_deadline = null;
        entry.call_lock.unlock(svc.io);
    }

    fn dispatch(svc: *Service, a: Allocator, call: *grpc.Call) http2.SendError!void {
        const stream = call.stream;
        // The call's deadline, and how long its sends wait for a client
        // that reads nothing (design D1, D3 of flight-sql-limits).
        if (stream.header("grpc-timeout")) |t| if (grpc.parseTimeout(t)) |ns| {
            call.deadline = Io.Clock.Timestamp.now(svc.io, .awake).addDuration(.{ .raw = .{ .nanoseconds = ns }, .clock = .awake });
        };
        stream.deadline = call.deadline;
        stream.stall_ns = svc.registry.db.limits.stream_ms.load(.monotonic) * std.time.ns_per_ms;
        if (grpc.checkRequest(stream)) |f| return call.fail(f);
        if (stream.oversize) return call.fail(grpc.messageFailure(error.TooLarge));
        const path = stream.header(":path") orelse "";
        const method = flight.Method.fromPath(path) orelse
            return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{path}));
        const authorization = stream.header("authorization");
        if (method == .Handshake) return svc.handshake(a, call, authorization);

        const entry = svc.registry.acquire(authorization) orelse
            return call.finish(.unauthenticated, "this call needs authorization: Bearer <token> from a Handshake; a token whose session has ended (idle_session_timeout, CloseSession) is unknown: sign in again with a Handshake");
        defer svc.registry.release(entry);
        // `KILL SESSION` ended it: the token goes (design D6 of
        // sessions-and-kill).
        if (entry.session.killed()) {
            svc.registry.close(entry);
            return call.finish(.unauthenticated, "the session was ended by KILL: sign in again with a Handshake");
        }
        // A stream of messages (design D4 of flight-sql-prepared-statements).
        if (method == .DoPut) {
            // An early statement update: only its first message counts.
            const items = stream.body.items;
            const body = if (!stream.early) items else if (grpc.firstMessage(items)) |m| items[0 .. 5 + m.len] else items;
            return svc.doPut(a, call, entry, body);
        }
        const message = switch (grpc.singleMessage(stream.body.items)) {
            .message => |m| m,
            .failure => |f| return call.fail(f),
        };
        switch (method) {
            .GetFlightInfo => try svc.getFlightInfo(a, call, entry, message),
            .DoGet => try svc.doGet(a, call, entry, message),
            .DoAction => try svc.doAction(a, call, entry, message),
            else => try call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{@tagName(method)})),
        }
    }

    fn handshake(svc: *Service, a: Allocator, call: *grpc.Call, authorization: ?[]const u8) http2.SendError!void {
        switch (try svc.registry.handshake(a, authorization, call.conn.remote)) {
            .failure => |f| return call.fail(f),
            .token => |token| {
                const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{&token});
                call.extra_headers = try a.dupe(grpc.Header, &.{.{ .name = "authorization", .value = bearer }});
                try call.send(try flight.encodeAlloc(a, flight.Handshake{ .payload = try a.dupe(u8, &token) }));
                try call.finish(.ok, "");
            },
        }
    }

    fn getFlightInfo(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, message: []const u8) http2.SendError!void {
        const descriptor = flight.FlightDescriptor.decode(message) catch return malformed(call, "FlightDescriptor");
        if (descriptor.type != .cmd) return call.finish(.unimplemented, "path descriptors are not supported");
        const any = flight.Any.decode(descriptor.cmd) catch return malformed(call, "command");
        const command = any.command() orelse
            return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{any.typeName()}));
        switch (command) {
            .CommandStatementQuery => {
                const q = flight.CommandStatementQuery.decode(any.value) catch return malformed(call, "CommandStatementQuery");
                if (q.transaction_id != null) return call.finish(.unimplemented, "Flight SQL transactions are not supported: use BEGIN and COMMIT in statements");
                try svc.statementQuery(a, call, entry, descriptor, q.query);
            },
            .CommandPreparedStatementQuery => {
                const q = flight.PreparedStatementHandle.decode(any.value) catch return malformed(call, "CommandPreparedStatementQuery");
                try svc.preparedQuery(a, call, entry, descriptor, q.handle);
            },
            .CommandGetSqlInfo => {
                const ids = flight.decodeSqlInfo(a, any.value) catch return malformed(call, "CommandGetSqlInfo");
                const table = try sql_info.build(a, ids);
                // The ticket is the command itself (as Arrow's servers do).
                try sendInfo(a, call, descriptor, &sql_info.fields, descriptor.cmd, @intCast(table.length));
            },
            .CommandStatementSubstraitPlan => try call.finish(.unimplemented, "CommandStatementSubstraitPlan is not supported: Substrait plans are not supported"),
            else => {
                const request = metadata.Request.decode(a, command, any.value) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Malformed => return malformed(call, @tagName(command)),
                } orelse return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{@tagName(command)}));
                // The rows are read at `DoGet`, whose ticket is the command
                // (design D2 of flight-sql-metadata).
                try sendInfo(a, call, descriptor, request.fields(), descriptor.cmd, -1);
            },
        }
    }

    fn statementQuery(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, descriptor: flight.FlightDescriptor, text: []const u8) http2.SendError!void {
        const statement = try oneStatement(a, call, text) orelse return;
        // A query is only bound here and runs at `DoGet`; other statements
        // run now (design D1, D2 of streamed-results).
        const opened = blk: {
            svc.lockFor(entry, call);
            defer svc.unlockFor(entry);
            break :blk try entry.session.open(statement);
        };
        try svc.replyOpened(a, call, entry, descriptor, opened);
    }

    /// A prepared statement executed with the values bound last (design
    /// D8 of flight-sql-prepared-statements), answered as a statement
    /// query is.
    fn preparedQuery(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, descriptor: flight.FlightDescriptor, handle_bytes: []const u8) http2.SendError!void {
        const opened = blk: {
            svc.lockFor(entry, call);
            defer svc.unlockFor(entry);
            const h = entry.findHandle(handle_bytes) orelse return handleNotFound(call);
            const p = h.prepared;
            const values: []const session.ParameterValue = if (h.bound) |b| b.values else if (p.types.len == 0) &.{} else {
                return failSql(a, call, .binding, "the prepared statement takes {d} parameter{s}, but no parameter values are bound: bind them with DoPut and CommandPreparedStatementQuery first", .{ p.types.len, plural(p.types.len) });
            };
            break :blk try entry.session.openPrepared(p, values);
        };
        try svc.replyOpened(a, call, entry, descriptor, opened);
    }

    /// The `FlightInfo` of what `open` gave: the failure, or a ticket for
    /// the result or query.
    fn replyOpened(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, descriptor: flight.FlightDescriptor, opened_in: session.Opened) http2.SendError!void {
        var opened = opened_in;
        var held: sessions.Held = switch (opened) {
            .failure => |*f| {
                defer f.deinit();
                return call.finish(statusIn(call, f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
            },
            .result => |r| .{ .result = r },
            .query => |q| .{ .query = q },
        };
        var kept = false;
        defer if (!kept) held.deinit();
        const columns, const zone, const rows: i64 = switch (held) {
            .result => |*r| .{ r.columns, r.time_zone, @intCast(r.row_count) },
            // Not known before the query has run.
            .query => |q| .{ q.columns, q.time_zone, -1 },
        };
        if (held == .result) {
            if (try intervalFailure(a, held.result.columns, held.result.batches)) |failure| return call.finish(failure.status, failure.message);
        }
        var zone_buf: [64]u8 = undefined;
        const fields = try results.fields(a, columns, try a.dupe(u8, zone.name(&zone_buf)));
        const ticket = try entry.hold(svc.gpa, svc.io, held);
        kept = true;
        const statement_ticket = try flight.packAlloc(a, .TicketStatementQuery, flight.TicketStatementQuery{ .statement_handle = try a.dupe(u8, &ticket) });
        try sendInfo(a, call, descriptor, fields, statement_ticket, rows);
    }

    fn doGet(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, message: []const u8) http2.SendError!void {
        const ticket = flight.Ticket.decode(message) catch return malformed(call, "Ticket");
        const any = flight.Any.decode(ticket.ticket) catch return notFound(call);
        switch (any.command() orelse return notFound(call)) {
            .TicketStatementQuery => {
                const t = flight.TicketStatementQuery.decode(any.value) catch return notFound(call);
                var held = entry.take(svc.io, t.statement_handle) orelse return notFound(call);
                defer held.deinit();
                switch (held) {
                    .result => |*r| {
                        try svc.sendSchema(a, call, r.columns, r.time_zone);
                        try svc.sendBatches(call, r.columns, r.batches);
                        try call.finish(.ok, "");
                    },
                    .query => |q| {
                        // Before the query is released (defers run in
                        // reverse).
                        defer entry.endStream(svc.io, t.statement_handle);
                        // `DoGet`'s deadline, not its `GetFlightInfo`'s
                        // (design D1 of flight-sql-limits).
                        q.limitTo(call.deadline);
                        try svc.streamQuery(a, call, q);
                    },
                }
            },
            .CommandGetSqlInfo => {
                const ids = flight.decodeSqlInfo(a, any.value) catch return notFound(call);
                const table = try sql_info.build(a, ids);
                try sendSchemaFields(a, call, &sql_info.fields);
                try sendBatch(a, call, table.length, table.columns);
                try call.finish(.ok, "");
            },
            else => |command| {
                const request = metadata.Request.decode(a, command, any.value) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Malformed => return notFound(call),
                } orelse return notFound(call);
                const answer = blk: {
                    svc.lockFor(entry, call);
                    defer svc.unlockFor(entry);
                    break :blk try metadata.answer(a, &entry.session, request);
                };
                const rows = switch (answer) {
                    .failure => |f| return call.finish(statusIn(call, f.category), f.message),
                    .rows => |r| r,
                };
                try sendSchemaFields(a, call, rows.fields);
                var start: usize = 0;
                while (start < rows.rows.len) {
                    const end = @min(rows.rows.len, start + results.max_rows);
                    const part = rows.rows[start..end];
                    try sendBatch(a, call, part.len, try metadata.build(a, rows.fields, part));
                    start = end;
                }
                try call.finish(.ok, "");
            },
        }
    }

    /// Runs `q` and sends its batches as they come (design D3, D5 of
    /// streamed-results). A failed send leaves the query to the caller's
    /// `deinit`, which cancels it.
    fn streamQuery(svc: *Service, a: Allocator, call: *grpc.Call, q: *session.Query) http2.SendError!void {
        try svc.sendSchema(a, call, q.columns, q.time_zone);
        q.stream();
        while (true) {
            var next = q.next();
            switch (next) {
                .chunk => |c| {
                    defer c.destroy(svc.registry.db.allocator());
                    const batches: []const session.Batch = (&c.batch)[0..1];
                    if (try intervalFailure(a, q.columns, batches)) |failure| return call.finish(failure.status, failure.message);
                    try svc.sendBatches(call, q.columns, batches);
                },
                .end => return call.finish(.ok, ""),
                .failure => |*f| {
                    defer f.deinit();
                    return call.finish(statusIn(call, f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
                },
            }
        }
    }

    fn sendSchema(_: *Service, a: Allocator, call: *grpc.Call, columns: []const session.Column, zone: types.Zone) http2.SendError!void {
        var zone_buf: [64]u8 = undefined;
        const fields = try results.fields(a, columns, try a.dupe(u8, zone.name(&zone_buf)));
        try sendSchemaFields(a, call, fields);
    }

    /// Sends `batches` as record batches of at most 2,048 rows and 4 MiB.
    fn sendBatches(svc: *Service, call: *grpc.Call, columns: []const session.Column, batches: []const session.Batch) http2.SendError!void {
        var sender: results.Sender = .{ .columns = columns, .batches = batches };
        var batch_arena = std.heap.ArenaAllocator.init(svc.gpa);
        defer batch_arena.deinit();
        while (true) {
            _ = batch_arena.reset(.retain_capacity);
            const ba = batch_arena.allocator();
            const chunk = sender.next(ba) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => return call.finish(.internal, "a value is too large for an Arrow batch"),
            } orelse return;
            try sendBatch(ba, call, chunk.length, chunk.columns);
        }
    }

    fn doAction(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, message: []const u8) http2.SendError!void {
        const action = flight.Action.decode(message) catch return malformed(call, "Action");
        if (std.mem.eql(u8, action.type, "CreatePreparedStatement")) return svc.createPrepared(a, call, entry, action.body);
        if (std.mem.eql(u8, action.type, "ClosePreparedStatement")) return svc.closePrepared(call, entry, action.body);
        if (std.mem.eql(u8, action.type, "CancelFlightInfo")) return svc.cancelFlightInfo(a, call, entry, action.body);
        if (!std.mem.eql(u8, action.type, "CloseSession"))
            return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{action.type}));
        svc.registry.close(entry);
        const body = try flight.encodeAlloc(a, flight.CloseSessionResult{ .status = .closed });
        try call.send(try flight.encodeAlloc(a, flight.ActionResult{ .body = body }));
        try call.finish(.ok, "");
    }

    /// `CancelFlightInfo` (design D2 of flight-sql-limits): drops a held
    /// ticket or stops its stream.
    fn cancelFlightInfo(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, body: []const u8) http2.SendError!void {
        const request = flight.CancelFlightInfoRequest.decode(body) catch return malformed(call, "CancelFlightInfoRequest");
        const ticket_bytes = request.info.ticket orelse return notFound(call);
        const any = flight.Any.decode(ticket_bytes) catch return notFound(call);
        const command = any.command() orelse return notFound(call);
        const status: flight.CancelStatus = switch (command) {
            .TicketStatementQuery => blk: {
                const t = flight.TicketStatementQuery.decode(any.value) catch return notFound(call);
                break :blk switch (entry.cancelTicket(svc.io, t.statement_handle)) {
                    .dropped => .cancelled,
                    .stopping => .cancelling,
                    .unknown => return notFound(call),
                };
            },
            // Nothing is held or runs for these (the ticket is the
            // command).
            else => if (command == .CommandGetSqlInfo or (metadata.Request.decode(a, command, any.value) catch null) != null) .not_cancellable else return notFound(call),
        };
        const result = try flight.encodeAlloc(a, flight.CancelFlightInfoResult{ .status = status });
        try call.send(try flight.encodeAlloc(a, flight.ActionResult{ .body = result }));
        try call.finish(.ok, "");
    }

    /// `CreatePreparedStatement`: the statement prepared in the session
    /// and kept under a new handle, with its result and parameter schemas
    /// (design D1 of flight-sql-prepared-statements).
    fn createPrepared(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, body: []const u8) http2.SendError!void {
        const any = flight.Any.decode(body) catch return malformed(call, "ActionCreatePreparedStatementRequest");
        if (any.command() != .ActionCreatePreparedStatementRequest) return malformed(call, "ActionCreatePreparedStatementRequest");
        const request = flight.ActionCreatePreparedStatementRequest.decode(any.value) catch return malformed(call, "ActionCreatePreparedStatementRequest");
        if (request.transaction_id != null) return call.finish(.unimplemented, "Flight SQL transactions are not supported: use BEGIN and COMMIT in statements");
        const statement = try oneStatement(a, call, request.query) orelse return;
        svc.lockFor(entry, call);
        defer svc.unlockFor(entry);
        var outcome = try entry.session.prepare(statement);
        const p = switch (outcome) {
            .failure => |*f| {
                defer f.deinit();
                return call.finish(statusIn(call, f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
            },
            .prepared => |p| p,
        };
        const new_handle = entry.addHandle(svc.gpa, p) catch |err| {
            p.destroy();
            return err;
        };
        var zone_buf: [64]u8 = undefined;
        const zone = try a.dupe(u8, entry.session.timeZone().name(&zone_buf));
        const parameter_columns = try a.alloc(session.Column, p.types.len);
        for (parameter_columns, p.types, 1..) |*c, t, n| c.* = .{ .name = try std.fmt.allocPrint(a, "${d}", .{n}), .type = t };
        const result: flight.ActionCreatePreparedStatementResult = .{
            .handle = try a.dupe(u8, &new_handle),
            .dataset_schema = try encapsulatedSchema(a, try results.fields(a, p.columns orelse &.{}, zone)),
            .parameter_schema = try encapsulatedSchema(a, try results.fields(a, parameter_columns, zone)),
        };
        const packed_result = try flight.packAlloc(a, .ActionCreatePreparedStatementResult, result);
        try call.send(try flight.encodeAlloc(a, flight.ActionResult{ .body = packed_result }));
        try call.finish(.ok, "");
    }

    /// `ClosePreparedStatement`: the handle and its values discarded.
    fn closePrepared(svc: *Service, call: *grpc.Call, entry: *sessions.Entry, body: []const u8) http2.SendError!void {
        const any = flight.Any.decode(body) catch return malformed(call, "ActionClosePreparedStatementRequest");
        if (any.command() != .ActionClosePreparedStatementRequest) return malformed(call, "ActionClosePreparedStatementRequest");
        const request = flight.PreparedStatementHandle.decode(any.value) catch return malformed(call, "ActionClosePreparedStatementRequest");
        svc.lockFor(entry, call);
        defer svc.unlockFor(entry);
        if (!entry.closeHandle(svc.gpa, request.handle)) return handleNotFound(call);
        try call.finish(.ok, "");
    }

    /// `DoPut` (design D4 of flight-sql-prepared-statements): the
    /// descriptor of the first message names the command; the messages'
    /// Arrow schema and batches are the parameter values, if it takes any.
    fn doPut(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, body: []const u8) http2.SendError!void {
        var datas: std.ArrayList(flight.FlightData) = .empty;
        var it: grpc.Messages = .{ .body = body };
        while (it.next() catch |err| return call.fail(grpc.messageFailure(err))) |m| {
            try datas.append(a, flight.FlightData.decode(m) catch return malformed(call, "FlightData"));
        }
        if (datas.items.len == 0 or datas.items[0].descriptor == null)
            return call.finish(.invalid_argument, "the first message of a DoPut carries its FlightDescriptor");
        const descriptor = datas.items[0].descriptor.?;
        if (descriptor.type != .cmd) return call.finish(.unimplemented, "path descriptors are not supported");
        const any = flight.Any.decode(descriptor.cmd) catch return malformed(call, "command");
        const command = any.command() orelse
            return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{any.typeName()}));
        switch (command) {
            .CommandStatementUpdate => {
                const q = flight.CommandStatementUpdate.decode(any.value) catch return malformed(call, "CommandStatementUpdate");
                if (q.transaction_id != null) return call.finish(.unimplemented, "Flight SQL transactions are not supported: use BEGIN and COMMIT in statements");
                try svc.statementUpdate(a, call, entry, q.query);
            },
            .CommandPreparedStatementQuery => {
                const q = flight.PreparedStatementHandle.decode(any.value) catch return malformed(call, "CommandPreparedStatementQuery");
                try svc.bindValues(a, call, entry, q.handle, datas.items);
            },
            .CommandPreparedStatementUpdate => {
                const q = flight.PreparedStatementHandle.decode(any.value) catch return malformed(call, "CommandPreparedStatementUpdate");
                try svc.preparedUpdate(a, call, entry, q.handle, datas.items);
            },
            .CommandStatementIngest => {
                const q = flight.CommandStatementIngest.decode(any.value) catch return malformed(call, "CommandStatementIngest");
                try svc.bulkIngest(a, call, entry, q, datas.items);
            },
            else => try call.finish(.unimplemented, try std.fmt.allocPrint(a, "DoPut with {s} is not supported", .{@tagName(command)})),
        }
    }

    /// A statement update: one statement without rows, run as the CLI runs
    /// it, its count returned.
    fn statementUpdate(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, text: []const u8) http2.SendError!void {
        const statement = try oneStatement(a, call, text) orelse return;
        var outcome = blk: {
            svc.lockFor(entry, call);
            defer svc.unlockFor(entry);
            if (try entry.session.returnsRows(statement)) return returnsRows(a, call);
            break :blk try entry.session.execute(statement);
        };
        defer outcome.deinit();
        switch (outcome) {
            .failure => |*f| return call.finish(statusIn(call, f.category), try std.fmt.allocPrint(a, "{f}", .{f})),
            .result => |r| try sendUpdateCount(a, call, r.count orelse 0),
        }
    }

    /// Parameter values bound to a handle for its next executions.
    fn bindValues(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, handle_bytes: []const u8, datas: []const flight.FlightData) http2.SendError!void {
        svc.lockFor(entry, call);
        defer svc.unlockFor(entry);
        const h = entry.findHandle(handle_bytes) orelse return handleNotFound(call);
        const n = h.prepared.types.len;
        const rows = try readParameters(a, call, datas, n) orelse return;
        if (rows.len > 1 or (rows.len == 0 and n > 0)) {
            return failSql(a, call, .binding, "a prepared query takes one row of parameter values, but {d} row{s} given", .{ rows.len, if (rows.len == 1) " was" else "s were" });
        }
        try h.bind(svc.gpa, if (rows.len == 1) rows[0] else &.{});
        const result = try flight.encodeAlloc(a, flight.PreparedStatementHandle{ .handle = handle_bytes });
        try call.send(try flight.encodeAlloc(a, flight.PutResult{ .app_metadata = result }));
        try call.finish(.ok, "");
    }

    /// Bulk ingest (design D4 to D6 of bulk-ingest): the stream's schema
    /// mapped to columns and its arrays checked, then loaded by the
    /// session as one statement.
    fn bulkIngest(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, q: flight.CommandStatementIngest, datas: []const flight.FlightData) http2.SendError!void {
        if (q.transaction_id != null) return call.finish(.unimplemented, "Flight SQL transactions are not supported: use BEGIN and COMMIT in statements");
        if (q.temporary) return call.finish(.unimplemented, "temporary tables are not supported");
        const options = q.options orelse return call.finish(.invalid_argument, "CommandStatementIngest needs table definition options");
        const if_missing: session.ingest.IfMissing = switch (options.if_not_exist) {
            .create => .create,
            .fail => .fail,
            else => return call.finish(.invalid_argument, "the table definition option for a missing table must be CREATE or FAIL"),
        };
        const if_exists: session.ingest.IfExists = switch (options.if_exists) {
            .fail => .fail,
            .append => .append,
            .replace => .replace,
            else => return call.finish(.invalid_argument, "the table definition option for an existing table must be FAIL, APPEND or REPLACE"),
        };
        const stream = try readStream(a, call, datas) orelse return;
        const lists = &svc.registry.db.lists;
        const columns = switch (try ingest.columns(a, lists, stream.fields, .{})) {
            .ok => |c| c,
            .problem => |p| return ingestProblem(a, call, p),
        };
        const batches = switch (try ingest.readers(a, stream.fields, columns, stream.batches)) {
            .ok => |b| b,
            .problem => |p| return ingestProblem(a, call, p),
        };
        const request: session.ingest.Request = .{
            .catalog = q.catalog,
            .schema = q.schema,
            .table = q.table,
            .columns = columns,
            .batches = batches,
            .if_missing = if_missing,
            .if_exists = if_exists,
        };
        var outcome = blk: {
            svc.lockFor(entry, call);
            defer svc.unlockFor(entry);
            break :blk try entry.session.ingest(&request);
        };
        switch (outcome) {
            .failure => |*f| {
                defer f.deinit();
                return call.finish(statusIn(call, f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
            },
            .count => |n| try sendUpdateCount(a, call, n),
        }
    }

    /// A prepared update: the statement once per row of values (once
    /// without parameters), the counts summed (design D7 of
    /// flight-sql-prepared-statements).
    fn preparedUpdate(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, handle_bytes: []const u8, datas: []const flight.FlightData) http2.SendError!void {
        var outcome = blk: {
            svc.lockFor(entry, call);
            defer svc.unlockFor(entry);
            const h = entry.findHandle(handle_bytes) orelse return handleNotFound(call);
            const p = h.prepared;
            if (p.columns != null) return returnsRows(a, call);
            const once: []const []const session.ParameterValue = &.{&.{}};
            const rows = if (p.types.len == 0) once else try readParameters(a, call, datas, p.types.len) orelse return;
            if (rows.len == 0) {
                return failSql(a, call, .binding, "the prepared statement takes {d} parameter{s}, but no rows of parameter values were given", .{ p.types.len, plural(p.types.len) });
            }
            break :blk try entry.session.executeRows(p, rows);
        };
        switch (outcome) {
            .failure => |*f| {
                defer f.deinit();
                return call.finish(statusIn(call, f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
            },
            .count => |n| try sendUpdateCount(a, call, n),
        }
    }
};

/// The one statement of `text`, or null after failing the call.
fn oneStatement(a: Allocator, call: *grpc.Call, text: []const u8) http2.SendError!?[]const u8 {
    const statements = try session.splitScript(a, text);
    if (statements.len != 1) {
        const what = if (statements.len == 0) "no statement" else "several statements";
        try call.finish(.invalid_argument, try std.fmt.allocPrint(a, "Error [syntax]: expected one statement, found {s}", .{what}));
        return null;
    }
    return statements[0].text(text);
}

/// Whether a request still arriving can be answered now: a `DoPut` of a
/// statement update, whose first message says everything. The Flight SQL
/// JDBC driver ends such a stream only after it has the answer.
pub fn answersEarly(stream: *const http2.Stream) bool {
    const path = stream.header(":path") orelse return false;
    if (!std.mem.eql(u8, path, flight.Method.DoPut.path())) return false;
    const first = grpc.firstMessage(stream.body.items) orelse return false;
    const data = flight.FlightData.decode(first) catch return false;
    const descriptor = data.descriptor orelse return false;
    if (descriptor.type != .cmd) return false;
    const any = flight.Any.decode(descriptor.cmd) catch return false;
    return any.command() == .CommandStatementUpdate;
}

const Stream = struct { fields: []const arrow.Field, batches: []const arrow.RecordBatch };

/// The Arrow schema and record batches of an ingest's messages; null after
/// failing the call (design D6 of bulk-ingest).
fn readStream(a: Allocator, call: *grpc.Call, datas: []const flight.FlightData) http2.SendError!?Stream {
    var fields: ?[]arrow.Field = null;
    var batches: std.ArrayList(arrow.RecordBatch) = .empty;
    for (datas) |fd| {
        if (fd.data_header.len == 0) continue;
        const m = arrow.decodeMessage(fd.data_header, fd.data_body) catch |err| {
            try streamFailure(a, call, err);
            return null;
        };
        switch (m.header) {
            .schema => {
                if (fields != null) {
                    try call.finish(.invalid_argument, "malformed ingest stream: a second schema");
                    return null;
                }
                fields = arrow.readSchema(a, m) catch |err| {
                    try streamFailure(a, call, err);
                    return null;
                };
            },
            .record_batch => {
                const f = fields orelse {
                    try call.finish(.invalid_argument, "malformed ingest stream: a record batch before the schema");
                    return null;
                };
                try batches.append(a, arrow.readBatch(a, m, f) catch |err| {
                    try streamFailure(a, call, err);
                    return null;
                });
            },
            .dictionary_batch => {
                try streamFailure(a, call, error.Unsupported);
                return null;
            },
            else => {
                try call.finish(.invalid_argument, "malformed ingest stream: an unknown Arrow message");
                return null;
            },
        }
    }
    const f = fields orelse {
        try call.finish(.invalid_argument, "malformed ingest stream: no Arrow schema");
        return null;
    };
    return .{ .fields = f, .batches = batches.items };
}

fn streamFailure(a: Allocator, call: *grpc.Call, err: arrow.Error) http2.SendError!void {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => call.finish(statusIn(call, .type), try std.fmt.allocPrint(a, "Error [{s}]: the Arrow stream has a field of a type that cannot be ingested\nHint: {s}", .{ @tagName(types.Category.type), ingest_unsupported })),
        error.Malformed => call.finish(.invalid_argument, "malformed ingest stream: not an Arrow IPC schema or record batch"),
    };
}

const ingest_unsupported = "dictionary-encoded fields, view types (Utf8View, ListView), run-end encoding, Date64, Duration, intervals other than MONTH_DAY_NANO, Decimal256 and compressed batches are not supported";

fn ingestProblem(a: Allocator, call: *grpc.Call, p: ingest.Problem) http2.SendError!void {
    return switch (p.kind) {
        .unsupported => failSql(a, call, .type, "field \"{s}\": the Arrow type {s} has no SQL type", .{ p.path, p.type_name }),
        .range => failSql(a, call, .type, "field \"{s}\": a value is out of range for its SQL type or not valid UTF-8", .{p.path}),
        .null_key => failSql(a, call, .execution, "field \"{s}\": map keys cannot be NULL", .{p.path}),
        .repeated_key => failSql(a, call, .execution, "field \"{s}\": map keys must be unique", .{p.path}),
        .malformed => call.finish(.invalid_argument, try std.fmt.allocPrint(a, "malformed ingest stream: the buffers of field \"{s}\" do not fit its arrays", .{p.path})),
    };
}

/// The parameter rows of a `DoPut`'s messages, `n` columns each; null
/// after failing the call.
fn readParameters(a: Allocator, call: *grpc.Call, datas: []const flight.FlightData, n: usize) http2.SendError!?[]const []const session.ParameterValue {
    var fields: ?[]arrow.Field = null;
    var batches: std.ArrayList(arrow.RecordBatch) = .empty;
    for (datas) |fd| {
        if (fd.data_header.len == 0) continue;
        const m = arrow.decodeMessage(fd.data_header, fd.data_body) catch |err| {
            try arrowFailure(a, call, err);
            return null;
        };
        switch (m.header) {
            .schema => fields = arrow.readSchema(a, m) catch |err| {
                try arrowFailure(a, call, err);
                return null;
            },
            .record_batch => {
                const f = fields orelse {
                    try call.finish(.invalid_argument, "malformed parameter values: a record batch before the schema");
                    return null;
                };
                try batches.append(a, arrow.readBatch(a, m, f) catch |err| {
                    try arrowFailure(a, call, err);
                    return null;
                });
            },
            .dictionary_batch => {
                try failSql(a, call, .type, "dictionary-encoded parameter values are not supported", .{});
                return null;
            },
            else => {
                try call.finish(.invalid_argument, "malformed parameter values: an unknown Arrow message");
                return null;
            },
        }
    }
    const columns = fields orelse &.{};
    if (columns.len != n) {
        try failSql(a, call, .binding, "the prepared statement takes {d} parameter{s}, but {d} parameter column{s} given", .{ n, plural(n), columns.len, if (columns.len == 1) " was" else "s were" });
        return null;
    }
    switch (try params.rows(a, columns, batches.items)) {
        .rows => |r| return r,
        .problem => |problem| {
            switch (problem) {
                .unsupported => |u| try failSql(a, call, .type, "parameter ${d}: values of the Arrow type {s} are not supported", .{ u.column + 1, u.type }),
                .range => |r| try failSql(a, call, .type, "parameter ${d}: the value of row {d} is out of range or not valid UTF-8", .{ r.column + 1, r.row + 1 }),
                .malformed => try call.finish(.invalid_argument, "malformed parameter values: the buffers do not fit the arrays"),
            }
            return null;
        },
    }
}

fn arrowFailure(a: Allocator, call: *grpc.Call, err: arrow.Error) http2.SendError!void {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => failSql(a, call, .type, "the Arrow type or encoding of a parameter value is not supported (dictionaries, compression, LargeUtf8, Date64, ...)", .{}),
        error.Malformed => call.finish(.invalid_argument, "malformed parameter values: not an Arrow IPC schema or record batch"),
    };
}

/// Fails the call as a statement failing with `category` would.
fn failSql(a: Allocator, call: *grpc.Call, category: types.Category, comptime fmt: []const u8, args: anytype) http2.SendError!void {
    const message = try std.fmt.allocPrint(a, "Error [{s}]: " ++ fmt, .{@tagName(category)} ++ args);
    return call.finish(statusIn(call, category), message);
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn returnsRows(a: Allocator, call: *grpc.Call) http2.SendError!void {
    return failSql(a, call, .binding, "the statement returns rows, which a statement update does not take: run it as a query (GetFlightInfo)", .{});
}

fn handleNotFound(call: *grpc.Call) http2.SendError!void {
    return call.finish(.not_found, "unknown prepared statement handle: a handle is valid until ClosePreparedStatement, with the token that created it");
}

fn sendUpdateCount(a: Allocator, call: *grpc.Call, count: u64) http2.SendError!void {
    const result = try flight.encodeAlloc(a, flight.DoPutUpdateResult{ .record_count = std.math.cast(i64, count) orelse std.math.maxInt(i64) });
    try call.send(try flight.encodeAlloc(a, flight.PutResult{ .app_metadata = result }));
    try call.finish(.ok, "");
}

fn encapsulatedSchema(a: Allocator, fields: []const arrow.Field) Allocator.Error![]const u8 {
    var schema: std.ArrayList(u8) = .empty;
    try arrow.encapsulate(a, &schema, try arrow.schemaMessage(a, fields), &.{});
    return schema.items;
}

/// The status of a failure's category (design D8).
/// The status of a failure of `category` in `call`: `cancelled` once the
/// call's deadline has passed is `DEADLINE_EXCEEDED` (design D1 of
/// flight-sql-limits).
fn statusIn(call: *const grpc.Call, category: types.Category) grpc.Status {
    if (category == .cancelled) if (call.deadline) |dl| {
        if (!Io.Clock.Timestamp.now(call.conn.io, .awake).compare(.lt, dl)) return .deadline_exceeded;
    };
    return statusOf(category);
}

pub fn statusOf(c: types.Category) grpc.Status {
    return switch (c) {
        .syntax, .binding, .type, .execution, .io => .invalid_argument,
        .constraint => .failed_precondition,
        .conflict => .aborted,
        .permission => .permission_denied,
        .cancelled => .cancelled,
        .resources => .resource_exhausted,
        .internal => .internal,
    };
}

const StatusText = struct { status: grpc.Status, message: []const u8 };

/// The failure of an `INTERVAL` too long for Arrow in `batches`, if any.
fn intervalFailure(a: Allocator, columns: []const session.Column, batches: []const session.Batch) Allocator.Error!?StatusText {
    var d: types.Diagnostic = .{ .arena = a };
    results.checkIntervals(columns, batches, &d) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Sql => {
            const text = if (d.hint) |h| try std.fmt.allocPrint(a, "Error [{s}]: {s}\nHint: {s}", .{ @tagName(d.category), d.message, h }) else try std.fmt.allocPrint(a, "Error [{s}]: {s}", .{ @tagName(d.category), d.message });
            return .{ .status = statusOf(d.category), .message = text };
        },
    };
    return null;
}

fn malformed(call: *grpc.Call, what: []const u8) http2.SendError!void {
    var buf: [128]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "malformed {s} message", .{what}) catch "malformed message";
    return call.finish(.invalid_argument, text);
}

fn notFound(call: *grpc.Call) http2.SendError!void {
    return call.finish(.not_found, "unknown ticket: a ticket is redeemed once, with the token that got it");
}

fn sendInfo(a: Allocator, call: *grpc.Call, descriptor: flight.FlightDescriptor, fields: []const arrow.Field, ticket: []const u8, rows: i64) http2.SendError!void {
    const info: flight.FlightInfo = .{
        .schema = try encapsulatedSchema(a, fields),
        .descriptor = descriptor,
        .ticket = ticket,
        .total_records = rows,
        .total_bytes = -1,
    };
    try call.send(try flight.encodeAlloc(a, info));
    try call.finish(.ok, "");
}

fn sendSchemaFields(a: Allocator, call: *grpc.Call, fields: []const arrow.Field) http2.SendError!void {
    const header = try arrow.schemaMessage(a, fields);
    var head: std.ArrayList(u8) = .empty;
    try flight.FlightData.writeHead(a, &head, header, 0);
    try call.send(head.items);
}

fn sendBatch(a: Allocator, call: *grpc.Call, length: usize, columns: []const arrow.Array) http2.SendError!void {
    const batch = try arrow.batchMessage(a, length, columns);
    var head: std.ArrayList(u8) = .empty;
    try flight.FlightData.writeHead(a, &head, batch.metadata, batch.body_len);
    const parts = try a.alloc([]const u8, batch.parts.len + 1);
    parts[0] = head.items;
    @memcpy(parts[1..], batch.parts);
    try call.sendParts(parts);
}
