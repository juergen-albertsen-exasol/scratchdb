//! The Flight SQL calls (flight-sql spec; design D5, D6, D8 and D9 of
//! flight-sql-server, D5 of streamed-results): `Service.handle` answers one
//! request on its own task: `Handshake`, `GetFlightInfo` of a statement
//! query (a query is bound there and runs at `DoGet`, which sends its
//! batches as they come) or of `CommandGetSqlInfo`, `DoGet` of their
//! tickets, and the action `CloseSession`. Everything else is
//! `UNIMPLEMENTED`.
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

    fn dispatch(svc: *Service, a: Allocator, call: *grpc.Call) http2.SendError!void {
        const stream = call.stream;
        if (grpc.checkRequest(stream)) |f| return call.fail(f);
        if (stream.oversize) return call.fail(grpc.messageFailure(error.TooLarge));
        const path = stream.header(":path") orelse "";
        const method = flight.Method.fromPath(path) orelse
            return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{path}));
        const authorization = stream.header("authorization");
        if (method == .Handshake) return svc.handshake(a, call, authorization);

        const entry = svc.registry.acquire(authorization) orelse
            return call.finish(.unauthenticated, "this call needs authorization: Bearer <token> from a Handshake");
        defer svc.registry.release(entry);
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
        switch (try svc.registry.handshake(authorization)) {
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
            .CommandGetSqlInfo => {
                const ids = flight.decodeSqlInfo(a, any.value) catch return malformed(call, "CommandGetSqlInfo");
                const table = try sql_info.build(a, ids);
                // The ticket is the command itself (as Arrow's servers do).
                try sendInfo(a, call, descriptor, &sql_info.fields, descriptor.cmd, @intCast(table.length));
            },
            .CommandStatementSubstraitPlan => try call.finish(.unimplemented, "CommandStatementSubstraitPlan is not supported: Substrait plans are not supported"),
            else => try call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{@tagName(command)})),
        }
    }

    fn statementQuery(svc: *Service, a: Allocator, call: *grpc.Call, entry: *sessions.Entry, descriptor: flight.FlightDescriptor, text: []const u8) http2.SendError!void {
        const statements = try session.splitScript(a, text);
        if (statements.len != 1) {
            const what = if (statements.len == 0) "no statement" else "several statements";
            return call.finish(.invalid_argument, try std.fmt.allocPrint(a, "Error [syntax]: expected one statement, found {s}", .{what}));
        }
        // A query is only bound here and runs at `DoGet`; other statements
        // run now (design D1, D2 of streamed-results).
        var opened = blk: {
            entry.call_lock.lockUncancelable(svc.io);
            defer entry.call_lock.unlock(svc.io);
            break :blk try entry.session.open(statements[0].text(text));
        };
        var held: sessions.Held = switch (opened) {
            .failure => |*f| {
                defer f.deinit();
                return call.finish(statusOf(f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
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
                    .query => |q| try svc.streamQuery(a, call, q),
                }
            },
            .CommandGetSqlInfo => {
                const ids = flight.decodeSqlInfo(a, any.value) catch return notFound(call);
                const table = try sql_info.build(a, ids);
                try sendSchemaFields(a, call, &sql_info.fields);
                try sendBatch(a, call, table.length, table.columns);
                try call.finish(.ok, "");
            },
            else => return notFound(call),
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
                    return call.finish(statusOf(f.category), try std.fmt.allocPrint(a, "{f}", .{f}));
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
        if (!std.mem.eql(u8, action.type, "CloseSession"))
            return call.finish(.unimplemented, try std.fmt.allocPrint(a, "{s} is not supported", .{action.type}));
        svc.registry.close(entry);
        const body = try flight.encodeAlloc(a, flight.CloseSessionResult{ .status = .closed });
        try call.send(try flight.encodeAlloc(a, flight.ActionResult{ .body = body }));
        try call.finish(.ok, "");
    }
};

/// The status of a failure's category (design D8).
pub fn statusOf(c: types.Category) grpc.Status {
    return switch (c) {
        .syntax, .binding, .type, .execution, .io => .invalid_argument,
        .constraint => .failed_precondition,
        .conflict => .aborted,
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
    var schema: std.ArrayList(u8) = .empty;
    try arrow.encapsulate(a, &schema, try arrow.schemaMessage(a, fields), &.{});
    const info: flight.FlightInfo = .{
        .schema = schema.items,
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
