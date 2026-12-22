//! The Arrow Flight and Flight SQL messages the server and its clients use
//! (design D4 of flight-sql-server), with the field numbers of
//! `Flight.proto` and `FlightSql.proto`. Decoded messages borrow the input
//! bytes; encoding appends to a byte list. Unknown fields are skipped, as
//! protobuf requires.
const std = @import("std");
const Allocator = std.mem.Allocator;
const protobuf = @import("protobuf.zig");

pub const Error = protobuf.Error;
const Reader = protobuf.Reader;
const Writer = protobuf.Writer;

pub const service = "arrow.flight.protocol.FlightService";

/// The gRPC methods of `FlightService`.
pub const Method = enum {
    Handshake,
    ListFlights,
    GetFlightInfo,
    PollFlightInfo,
    GetSchema,
    DoGet,
    DoPut,
    DoExchange,
    DoAction,
    ListActions,

    /// The method a request path names (`/arrow.flight.protocol.FlightService/DoGet`).
    pub fn fromPath(request_path: []const u8) ?Method {
        const prefix = "/" ++ service ++ "/";
        if (!std.mem.startsWith(u8, request_path, prefix)) return null;
        return std.meta.stringToEnum(Method, request_path[prefix.len..]);
    }

    pub fn path(m: Method) []const u8 {
        return switch (m) {
            inline else => |t| "/" ++ service ++ "/" ++ @tagName(t),
        };
    }
};

/// `HandshakeRequest` and `HandshakeResponse`.
pub const Handshake = struct {
    protocol_version: u64 = 0,
    payload: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!Handshake {
        var h: Handshake = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => h.protocol_version = try f.varint(),
            2 => h.payload = try f.bytes(),
            else => {},
        };
        return h;
    }

    pub fn encode(h: Handshake, w: Writer) Allocator.Error!void {
        try w.varint(1, h.protocol_version);
        try w.bytes(2, h.payload);
    }
};

pub const FlightDescriptor = struct {
    type: Type = .unknown,
    cmd: []const u8 = "",
    /// Path descriptors are not used by Flight SQL: only counted.
    paths: usize = 0,

    pub const Type = enum(u32) { unknown = 0, path = 1, cmd = 2, _ };

    pub fn decode(bytes: []const u8) Error!FlightDescriptor {
        var d: FlightDescriptor = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => d.type = @fromBackingInt(@intCast(try f.uint32())),
            2 => d.cmd = try f.bytes(),
            3 => {
                _ = try f.bytes();
                d.paths += 1;
            },
            else => {},
        };
        return d;
    }

    pub fn encode(d: FlightDescriptor, w: Writer) Allocator.Error!void {
        try w.varint(1, @backingInt(d.type));
        try w.bytes(2, d.cmd);
    }
};

/// `FlightInfo` with one endpoint without locations (all the server
/// sends); decoding keeps the first endpoint's ticket.
pub const FlightInfo = struct {
    /// The encapsulated IPC schema message.
    schema: []const u8 = "",
    descriptor: ?FlightDescriptor = null,
    ticket: ?[]const u8 = null,
    endpoints: usize = 0,
    total_records: i64 = -1,
    total_bytes: i64 = -1,
    ordered: bool = false,

    pub fn decode(bytes: []const u8) Error!FlightInfo {
        var info: FlightInfo = .{ .total_records = 0, .total_bytes = 0 };
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => info.schema = try f.bytes(),
            2 => info.descriptor = try FlightDescriptor.decode(try f.bytes()),
            3 => {
                const endpoint = try Endpoint.decode(try f.bytes());
                if (info.endpoints == 0) info.ticket = endpoint.ticket;
                info.endpoints += 1;
            },
            4 => info.total_records = try f.int64(),
            5 => info.total_bytes = try f.int64(),
            6 => info.ordered = try f.boolean(),
            else => {},
        };
        return info;
    }

    pub fn encode(info: FlightInfo, w: Writer) Allocator.Error!void {
        try w.bytes(1, info.schema);
        if (info.descriptor) |d| {
            var n = w.begin();
            errdefer n.deinit();
            try d.encode(n.writer());
            try n.end(2);
        }
        if (info.ticket) |t| {
            var endpoint = w.begin();
            errdefer endpoint.deinit();
            var ticket = endpoint.writer().begin();
            errdefer ticket.deinit();
            try (Ticket{ .ticket = t }).encode(ticket.writer());
            try ticket.end(1);
            try endpoint.end(3);
        }
        try w.int64(4, info.total_records);
        try w.int64(5, info.total_bytes);
        try w.boolean(6, info.ordered);
    }
};

pub const Endpoint = struct {
    ticket: ?[]const u8 = null,
    locations: usize = 0,

    pub fn decode(bytes: []const u8) Error!Endpoint {
        var e: Endpoint = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => e.ticket = (try Ticket.decode(try f.bytes())).ticket,
            2 => {
                _ = try f.bytes();
                e.locations += 1;
            },
            else => {},
        };
        return e;
    }
};

pub const Ticket = struct {
    ticket: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!Ticket {
        var t: Ticket = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => t.ticket = try f.bytes(),
            else => {},
        };
        return t;
    }

    pub fn encode(t: Ticket, w: Writer) Allocator.Error!void {
        try w.bytes(1, t.ticket);
    }
};

pub const FlightData = struct {
    descriptor: ?FlightDescriptor = null,
    /// The IPC message's flatbuffer (without the encapsulation prefix).
    data_header: []const u8 = "",
    app_metadata: []const u8 = "",
    data_body: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!FlightData {
        var d: FlightData = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => d.descriptor = try FlightDescriptor.decode(try f.bytes()),
            2 => d.data_header = try f.bytes(),
            3 => d.app_metadata = try f.bytes(),
            1000 => d.data_body = try f.bytes(),
            else => {},
        };
        return d;
    }

    pub fn encode(d: FlightData, w: Writer) Allocator.Error!void {
        if (d.descriptor) |fd| {
            var n = w.begin();
            errdefer n.deinit();
            try fd.encode(n.writer());
            try n.end(1);
        }
        try w.bytes(2, d.data_header);
        try w.bytes(3, d.app_metadata);
        try w.bytes(1000, d.data_body);
    }

    /// Writes a message's bytes up to its body: `data_header`, then the
    /// tag and length of `data_body`. The body's `body_len` bytes follow
    /// as they are, so a sender need not copy them.
    pub fn writeHead(gpa: Allocator, out: *std.ArrayList(u8), header: []const u8, body_len: usize) Allocator.Error!void {
        const w: Writer = .{ .gpa = gpa, .out = out };
        try w.bytes(2, header);
        if (body_len == 0) return;
        try protobuf.appendVarint(gpa, out, (1000 << 3) | 2);
        try protobuf.appendVarint(gpa, out, body_len);
    }

    /// The encoded length of a message with a header of `header` bytes and
    /// a body of `body` bytes, for keeping messages under a size.
    pub fn encodedLen(header: usize, body: usize) usize {
        return 1 + varintLen(header) + header + 2 + varintLen(body) + body;
    }
};

fn varintLen(v: usize) usize {
    var n: usize = 1;
    var x = v;
    while (x >= 0x80) : (x >>= 7) n += 1;
    return n;
}

pub const Action = struct {
    type: []const u8 = "",
    body: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!Action {
        var a: Action = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => a.type = try f.bytes(),
            2 => a.body = try f.bytes(),
            else => {},
        };
        return a;
    }

    pub fn encode(a: Action, w: Writer) Allocator.Error!void {
        try w.bytes(1, a.type);
        try w.bytes(2, a.body);
    }
};

/// `Result` of `DoAction`.
pub const ActionResult = struct {
    body: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!ActionResult {
        var a: ActionResult = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => a.body = try f.bytes(),
            else => {},
        };
        return a;
    }

    pub fn encode(a: ActionResult, w: Writer) Allocator.Error!void {
        try w.bytes(1, a.body);
    }
};

/// `CloseSessionResult.Status`.
pub const CloseStatus = enum(u32) { unspecified = 0, closed = 1, closing = 2, not_closeable = 3, _ };

pub const CloseSessionResult = struct {
    status: CloseStatus = .unspecified,

    pub fn decode(bytes: []const u8) Error!CloseSessionResult {
        var c: CloseSessionResult = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.status = @fromBackingInt(@intCast(try f.uint32())),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CloseSessionResult, w: Writer) Allocator.Error!void {
        try w.varint(1, @backingInt(c.status));
    }
};

/// `CancelStatus` of `CancelFlightInfoResult`.
pub const CancelStatus = enum(u32) { unspecified = 0, cancelled = 1, cancelling = 2, not_cancellable = 3, _ };

/// The body of the action `CancelFlightInfo`: the `FlightInfo` to cancel.
pub const CancelFlightInfoRequest = struct {
    info: FlightInfo = .{},

    pub fn decode(bytes: []const u8) Error!CancelFlightInfoRequest {
        var c: CancelFlightInfoRequest = .{};
        var r: Reader = .init(bytes);
        var seen = false;
        while (try r.next()) |f| switch (f.number) {
            1 => {
                c.info = try FlightInfo.decode(try f.bytes());
                seen = true;
            },
            else => {},
        };
        if (!seen) return error.Malformed;
        return c;
    }

    pub fn encode(c: CancelFlightInfoRequest, w: Writer) Allocator.Error!void {
        var info = w.begin();
        errdefer info.deinit();
        try c.info.encode(info.writer());
        try info.end(1);
    }
};

pub const CancelFlightInfoResult = struct {
    status: CancelStatus = .unspecified,

    pub fn decode(bytes: []const u8) Error!CancelFlightInfoResult {
        var c: CancelFlightInfoResult = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.status = @fromBackingInt(@intCast(try f.uint32())),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CancelFlightInfoResult, w: Writer) Allocator.Error!void {
        try w.varint(1, @backingInt(c.status));
    }
};

/// `google.protobuf.Any`, which Flight SQL packs its commands into.
pub const Any = struct {
    type_url: []const u8 = "",
    value: []const u8 = "",

    pub const prefix = "type.googleapis.com/";
    pub const sql_prefix = prefix ++ "arrow.flight.protocol.sql.";

    pub fn decode(bytes: []const u8) Error!Any {
        var a: Any = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => a.type_url = try f.bytes(),
            2 => a.value = try f.bytes(),
            else => {},
        };
        return a;
    }

    pub fn encode(a: Any, w: Writer) Allocator.Error!void {
        try w.bytes(1, a.type_url);
        try w.bytes(2, a.value);
    }

    /// The type's name without the `type.googleapis.com/` prefix.
    pub fn typeName(a: Any) []const u8 {
        return if (std.mem.startsWith(u8, a.type_url, prefix)) a.type_url[prefix.len..] else a.type_url;
    }

    /// The Flight SQL command it holds, if it is one we know.
    pub fn command(a: Any) ?Command {
        if (!std.mem.startsWith(u8, a.type_url, sql_prefix)) return null;
        return std.meta.stringToEnum(Command, a.type_url[sql_prefix.len..]);
    }
};

/// The Flight SQL messages a descriptor, ticket or action can carry.
pub const Command = enum {
    CommandStatementQuery,
    CommandStatementSubstraitPlan,
    CommandStatementUpdate,
    CommandStatementIngest,
    CommandPreparedStatementQuery,
    CommandPreparedStatementUpdate,
    CommandGetSqlInfo,
    CommandGetXdbcTypeInfo,
    CommandGetCatalogs,
    CommandGetDbSchemas,
    CommandGetTables,
    CommandGetTableTypes,
    CommandGetPrimaryKeys,
    CommandGetExportedKeys,
    CommandGetImportedKeys,
    CommandGetCrossReference,
    TicketStatementQuery,
    ActionCreatePreparedStatementRequest,
    ActionCreatePreparedStatementResult,
    ActionClosePreparedStatementRequest,

    pub fn typeUrl(c: Command) []const u8 {
        return switch (c) {
            inline else => |t| Any.sql_prefix ++ @tagName(t),
        };
    }
};

pub const CommandStatementQuery = struct {
    query: []const u8 = "",
    transaction_id: ?[]const u8 = null,

    pub fn decode(bytes: []const u8) Error!CommandStatementQuery {
        var c: CommandStatementQuery = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.query = try f.bytes(),
            2 => c.transaction_id = try f.bytes(),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CommandStatementQuery, w: Writer) Allocator.Error!void {
        try w.bytes(1, c.query);
        if (c.transaction_id) |t| try w.bytesAlways(2, t);
    }
};

/// `CommandGetDbSchemas`: the optional catalog and schema pattern (an
/// absent field is null, an empty one "").
pub const CommandGetDbSchemas = struct {
    catalog: ?[]const u8 = null,
    db_schema_filter_pattern: ?[]const u8 = null,

    pub fn decode(bytes: []const u8) Error!CommandGetDbSchemas {
        var c: CommandGetDbSchemas = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.catalog = try f.bytes(),
            2 => c.db_schema_filter_pattern = try f.bytes(),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CommandGetDbSchemas, w: Writer) Allocator.Error!void {
        if (c.catalog) |v| try w.bytesAlways(1, v);
        if (c.db_schema_filter_pattern) |v| try w.bytesAlways(2, v);
    }
};

/// `CommandGetTables`; `table_types` in the decoder's allocator.
pub const CommandGetTables = struct {
    catalog: ?[]const u8 = null,
    db_schema_filter_pattern: ?[]const u8 = null,
    table_name_filter_pattern: ?[]const u8 = null,
    table_types: []const []const u8 = &.{},
    include_schema: bool = false,

    pub fn decode(gpa: Allocator, bytes: []const u8) (Error || Allocator.Error)!CommandGetTables {
        var c: CommandGetTables = .{};
        var kinds: std.ArrayList([]const u8) = .empty;
        errdefer kinds.deinit(gpa);
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.catalog = try f.bytes(),
            2 => c.db_schema_filter_pattern = try f.bytes(),
            3 => c.table_name_filter_pattern = try f.bytes(),
            4 => try kinds.append(gpa, try f.bytes()),
            5 => c.include_schema = try f.boolean(),
            else => {},
        };
        c.table_types = try kinds.toOwnedSlice(gpa);
        return c;
    }

    pub fn encode(c: CommandGetTables, w: Writer) Allocator.Error!void {
        if (c.catalog) |v| try w.bytesAlways(1, v);
        if (c.db_schema_filter_pattern) |v| try w.bytesAlways(2, v);
        if (c.table_name_filter_pattern) |v| try w.bytesAlways(3, v);
        for (c.table_types) |t| try w.bytesAlways(4, t);
        if (c.include_schema) try w.boolean(5, true);
    }
};

/// `CommandGetPrimaryKeys`, `CommandGetExportedKeys` and
/// `CommandGetImportedKeys`, which share their fields.
pub const TableRef = struct {
    catalog: ?[]const u8 = null,
    db_schema: ?[]const u8 = null,
    table: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!TableRef {
        var c: TableRef = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.catalog = try f.bytes(),
            2 => c.db_schema = try f.bytes(),
            3 => c.table = try f.bytes(),
            else => {},
        };
        return c;
    }

    pub fn encode(c: TableRef, w: Writer) Allocator.Error!void {
        if (c.catalog) |v| try w.bytesAlways(1, v);
        if (c.db_schema) |v| try w.bytesAlways(2, v);
        try w.bytes(3, c.table);
    }
};

/// `CommandGetCrossReference`: the primary key's table, then the foreign
/// key's.
pub const CommandGetCrossReference = struct {
    pk: TableRef = .{},
    fk: TableRef = .{},

    pub fn decode(bytes: []const u8) Error!CommandGetCrossReference {
        var c: CommandGetCrossReference = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.pk.catalog = try f.bytes(),
            2 => c.pk.db_schema = try f.bytes(),
            3 => c.pk.table = try f.bytes(),
            4 => c.fk.catalog = try f.bytes(),
            5 => c.fk.db_schema = try f.bytes(),
            6 => c.fk.table = try f.bytes(),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CommandGetCrossReference, w: Writer) Allocator.Error!void {
        if (c.pk.catalog) |v| try w.bytesAlways(1, v);
        if (c.pk.db_schema) |v| try w.bytesAlways(2, v);
        try w.bytes(3, c.pk.table);
        if (c.fk.catalog) |v| try w.bytesAlways(4, v);
        if (c.fk.db_schema) |v| try w.bytesAlways(5, v);
        try w.bytes(6, c.fk.table);
    }
};

/// `CommandGetXdbcTypeInfo`: an optional XDBC type code.
pub const CommandGetXdbcTypeInfo = struct {
    data_type: ?i32 = null,

    pub fn decode(bytes: []const u8) Error!CommandGetXdbcTypeInfo {
        var c: CommandGetXdbcTypeInfo = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.data_type = @bitCast(try f.uint32()),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CommandGetXdbcTypeInfo, w: Writer) Allocator.Error!void {
        if (c.data_type) |v| try w.int64(1, v);
    }
};

/// An empty message (`CommandGetCatalogs`, `CommandGetTableTypes`).
pub const Empty = struct {
    pub fn encode(_: Empty, _: Writer) Allocator.Error!void {}
};

pub const TicketStatementQuery = struct {
    statement_handle: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!TicketStatementQuery {
        var t: TicketStatementQuery = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => t.statement_handle = try f.bytes(),
            else => {},
        };
        return t;
    }

    pub fn encode(t: TicketStatementQuery, w: Writer) Allocator.Error!void {
        try w.bytes(1, t.statement_handle);
    }
};

/// `CommandStatementIngest` (design D4, D6 of bulk-ingest): the target,
/// its table definition options (null when the message has none), and
/// the flags that are refused. Backend `options` (field 1000) are
/// skipped.
pub const CommandStatementIngest = struct {
    options: ?TableDefinitionOptions = null,
    table: []const u8 = "",
    schema: ?[]const u8 = null,
    catalog: ?[]const u8 = null,
    temporary: bool = false,
    transaction_id: ?[]const u8 = null,

    pub const IfNotExist = enum(u32) { unspecified = 0, create = 1, fail = 2, _ };
    pub const IfExists = enum(u32) { unspecified = 0, fail = 1, append = 2, replace = 3, _ };

    pub const TableDefinitionOptions = struct {
        if_not_exist: IfNotExist = .unspecified,
        if_exists: IfExists = .unspecified,
    };

    pub fn decode(bytes: []const u8) Error!CommandStatementIngest {
        var c: CommandStatementIngest = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => {
                var o: TableDefinitionOptions = .{};
                var inner: Reader = .init(try f.bytes());
                while (try inner.next()) |g| switch (g.number) {
                    1 => o.if_not_exist = @fromBackingInt(@intCast(try g.uint32())),
                    2 => o.if_exists = @fromBackingInt(@intCast(try g.uint32())),
                    else => {},
                };
                c.options = o;
            },
            2 => c.table = try f.bytes(),
            3 => c.schema = try f.bytes(),
            4 => c.catalog = try f.bytes(),
            5 => c.temporary = try f.boolean(),
            6 => c.transaction_id = try f.bytes(),
            else => {},
        };
        return c;
    }

    pub fn encode(c: CommandStatementIngest, w: Writer) Allocator.Error!void {
        if (c.options) |o| {
            var n = w.begin();
            errdefer n.deinit();
            try n.writer().varint(1, @backingInt(o.if_not_exist));
            try n.writer().varint(2, @backingInt(o.if_exists));
            try n.end(1);
        }
        try w.bytes(2, c.table);
        if (c.schema) |v| try w.bytesAlways(3, v);
        if (c.catalog) |v| try w.bytesAlways(4, v);
        try w.boolean(5, c.temporary);
        if (c.transaction_id) |t| try w.bytesAlways(6, t);
    }
};

/// `CommandStatementUpdate`, and `ActionCreatePreparedStatementRequest`
/// (the same fields: the text and an optional transaction id).
pub const CommandStatementUpdate = CommandStatementQuery;
pub const ActionCreatePreparedStatementRequest = CommandStatementQuery;

/// `CommandPreparedStatementQuery`, `CommandPreparedStatementUpdate`,
/// `ActionClosePreparedStatementRequest` and
/// `DoPutPreparedStatementResult`: one handle (field 1).
pub const PreparedStatementHandle = struct {
    handle: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!PreparedStatementHandle {
        var h: PreparedStatementHandle = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => h.handle = try f.bytes(),
            else => {},
        };
        return h;
    }

    pub fn encode(h: PreparedStatementHandle, w: Writer) Allocator.Error!void {
        try w.bytes(1, h.handle);
    }
};

/// `ActionCreatePreparedStatementResult`: the handle and the two
/// encapsulated IPC schema messages.
pub const ActionCreatePreparedStatementResult = struct {
    handle: []const u8 = "",
    dataset_schema: []const u8 = "",
    parameter_schema: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!ActionCreatePreparedStatementResult {
        var c: ActionCreatePreparedStatementResult = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => c.handle = try f.bytes(),
            2 => c.dataset_schema = try f.bytes(),
            3 => c.parameter_schema = try f.bytes(),
            else => {},
        };
        return c;
    }

    pub fn encode(c: ActionCreatePreparedStatementResult, w: Writer) Allocator.Error!void {
        try w.bytes(1, c.handle);
        try w.bytes(2, c.dataset_schema);
        try w.bytes(3, c.parameter_schema);
    }
};

/// `PutResult`, the reply messages of `DoPut`.
pub const PutResult = struct {
    app_metadata: []const u8 = "",

    pub fn decode(bytes: []const u8) Error!PutResult {
        var p: PutResult = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => p.app_metadata = try f.bytes(),
            else => {},
        };
        return p;
    }

    pub fn encode(p: PutResult, w: Writer) Allocator.Error!void {
        try w.bytes(1, p.app_metadata);
    }
};

/// `DoPutUpdateResult`: the record count of a statement update.
pub const DoPutUpdateResult = struct {
    record_count: i64 = 0,

    pub fn decode(bytes: []const u8) Error!DoPutUpdateResult {
        var d: DoPutUpdateResult = .{};
        var r: Reader = .init(bytes);
        while (try r.next()) |f| switch (f.number) {
            1 => d.record_count = try f.int64(),
            else => {},
        };
        return d;
    }

    pub fn encode(d: DoPutUpdateResult, w: Writer) Allocator.Error!void {
        try w.int64(1, d.record_count);
    }
};

/// `CommandGetSqlInfo`: the ids asked for (empty: all), in `gpa`.
pub fn decodeSqlInfo(gpa: Allocator, bytes: []const u8) (Error || Allocator.Error)![]u32 {
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(gpa);
    var r: Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => try protobuf.appendVarints(gpa, &ids, f),
        else => {},
    };
    const out = try gpa.alloc(u32, ids.items.len);
    for (ids.items, out) |v, *o| o.* = @truncate(v);
    return out;
}

pub fn encodeSqlInfo(ids: []const u32, w: Writer) Allocator.Error!void {
    if (ids.len == 0) return;
    var packed_ids: std.ArrayList(u8) = .empty;
    defer packed_ids.deinit(w.gpa);
    for (ids) |id| try protobuf.appendVarint(w.gpa, &packed_ids, id);
    try w.bytes(1, packed_ids.items);
}

/// Encodes `message` (anything with `encode(Writer)`) into a fresh list.
pub fn encodeAlloc(gpa: Allocator, message: anytype) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try message.encode(.{ .gpa = gpa, .out = &out });
    return out.toOwnedSlice(gpa);
}

/// Packs a Flight SQL command into an `Any` and encodes it.
pub fn packAlloc(gpa: Allocator, command: Command, message: anytype) Allocator.Error![]u8 {
    const value = try encodeAlloc(gpa, message);
    defer gpa.free(value);
    return encodeAlloc(gpa, Any{ .type_url = command.typeUrl(), .value = value });
}

const testing = std.testing;

test "a FlightData head and its body decode as one message" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try FlightData.writeHead(testing.allocator, &out, "head", 300);
    try testing.expectEqual(FlightData.encodedLen(4, 300), out.items.len + 300);
    const body: [300]u8 = @splat(7);
    try out.appendSlice(testing.allocator, &body);
    const d = try FlightData.decode(out.items);
    try testing.expectEqualStrings("head", d.data_header);
    try testing.expectEqualSlices(u8, &body, d.data_body);
}

test "pyarrow's FlightInfo, descriptor, ticket and action" {
    const info = try FlightInfo.decode(@embedFile("fixtures/flight/flight_info.bin"));
    try testing.expectEqual(@as(i64, 2), info.total_records);
    try testing.expectEqual(@as(i64, -1), info.total_bytes);
    try testing.expectEqual(@as(usize, 1), info.endpoints);
    try testing.expectEqualStrings("t0000000000000001", info.ticket.?);
    try testing.expectEqual(FlightDescriptor.Type.cmd, info.descriptor.?.type);
    try testing.expectEqualStrings("command bytes", info.descriptor.?.cmd);
    // The schema is an encapsulated IPC message: continuation marker first.
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff, 0xff }, info.schema[0..4]);

    const descriptor = try FlightDescriptor.decode(@embedFile("fixtures/flight/descriptor.bin"));
    try testing.expectEqualStrings("command bytes", descriptor.cmd);
    try testing.expectEqualStrings("t0000000000000001", (try Ticket.decode(@embedFile("fixtures/flight/ticket.bin"))).ticket);
    const action = try Action.decode(@embedFile("fixtures/flight/action.bin"));
    try testing.expectEqualStrings("CloseSession", action.type);
    try testing.expectEqualStrings("", action.body);

    // Encoding gives pyarrow's bytes back.
    const again = try encodeAlloc(testing.allocator, info);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, @embedFile("fixtures/flight/flight_info.bin"), again);
    const ticket = try encodeAlloc(testing.allocator, Ticket{ .ticket = "t0000000000000001" });
    defer testing.allocator.free(ticket);
    try testing.expectEqualSlices(u8, @embedFile("fixtures/flight/ticket.bin"), ticket);
    const action_bytes = try encodeAlloc(testing.allocator, action);
    defer testing.allocator.free(action_bytes);
    try testing.expectEqualSlices(u8, @embedFile("fixtures/flight/action.bin"), action_bytes);
}

/// What ADBC's Go driver sent in the spike (task 1.1): the descriptor
/// commands of `GetSqlInfo` and of `SELECT 1` as a statement query.
const adbc_sql_info = "\x08\x02\x12\x46\x0a\x3ftype.googleapis.com/arrow.flight.protocol.sql.CommandGetSqlInfo\x12\x03\x0a\x01\x08";
const adbc_query = "\x0a\x43type.googleapis.com/arrow.flight.protocol.sql.CommandStatementQuery\x12\x0a\x0a\x08SELECT 1";

test "the commands ADBC sends" {
    const descriptor = try FlightDescriptor.decode(adbc_sql_info);
    try testing.expectEqual(FlightDescriptor.Type.cmd, descriptor.type);
    const any = try Any.decode(descriptor.cmd);
    try testing.expectEqual(Command.CommandGetSqlInfo, any.command().?);
    const ids = try decodeSqlInfo(testing.allocator, any.value);
    defer testing.allocator.free(ids);
    try testing.expectEqualSlices(u32, &.{8}, ids);

    const query = try Any.decode(adbc_query);
    try testing.expectEqual(Command.CommandStatementQuery, query.command().?);
    try testing.expectEqualStrings("SELECT 1", (try CommandStatementQuery.decode(query.value)).query);
    const packed_query = try packAlloc(testing.allocator, .CommandStatementQuery, CommandStatementQuery{ .query = "SELECT 1" });
    defer testing.allocator.free(packed_query);
    try testing.expectEqualSlices(u8, adbc_query, packed_query);
}

test "messages round trip" {
    const gpa = testing.allocator;
    const data = try encodeAlloc(gpa, FlightData{ .data_header = "head", .data_body = "body" });
    defer gpa.free(data);
    try testing.expectEqual(FlightData.encodedLen(4, 4), data.len);
    const back = try FlightData.decode(data);
    try testing.expectEqualStrings("head", back.data_header);
    try testing.expectEqualStrings("body", back.data_body);
    try testing.expect(back.descriptor == null);
    const with_descriptor = try encodeAlloc(gpa, FlightData{ .descriptor = .{ .type = .cmd, .cmd = "cmd" }, .data_header = "head" });
    defer gpa.free(with_descriptor);
    const back_descriptor = try FlightData.decode(with_descriptor);
    try testing.expectEqualStrings("cmd", back_descriptor.descriptor.?.cmd);
    try testing.expectEqualStrings("head", back_descriptor.data_header);

    const cancel = try encodeAlloc(gpa, CancelFlightInfoRequest{ .info = .{ .ticket = "t1" } });
    defer gpa.free(cancel);
    try testing.expectEqualStrings("t1", (try CancelFlightInfoRequest.decode(cancel)).info.ticket.?);
    try testing.expectError(error.Malformed, CancelFlightInfoRequest.decode(""));
    const cancelled = try encodeAlloc(gpa, CancelFlightInfoResult{ .status = .cancelling });
    defer gpa.free(cancelled);
    try testing.expectEqual(CancelStatus.cancelling, (try CancelFlightInfoResult.decode(cancelled)).status);

    const update = try packAlloc(gpa, .CommandPreparedStatementUpdate, PreparedStatementHandle{ .handle = "h1" });
    defer gpa.free(update);
    const update_any = try Any.decode(update);
    try testing.expectEqual(Command.CommandPreparedStatementUpdate, update_any.command().?);
    try testing.expectEqualStrings("h1", (try PreparedStatementHandle.decode(update_any.value)).handle);
    const created = try encodeAlloc(gpa, ActionCreatePreparedStatementResult{ .handle = "h", .dataset_schema = "d", .parameter_schema = "p" });
    defer gpa.free(created);
    const created_back = try ActionCreatePreparedStatementResult.decode(created);
    try testing.expectEqualStrings("h", created_back.handle);
    try testing.expectEqualStrings("d", created_back.dataset_schema);
    try testing.expectEqualStrings("p", created_back.parameter_schema);
    const count = try encodeAlloc(gpa, DoPutUpdateResult{ .record_count = 3 });
    defer gpa.free(count);
    const put = try encodeAlloc(gpa, PutResult{ .app_metadata = count });
    defer gpa.free(put);
    try testing.expectEqual(@as(i64, 3), (try DoPutUpdateResult.decode((try PutResult.decode(put)).app_metadata)).record_count);

    const hs = try encodeAlloc(gpa, Handshake{ .payload = "tok" });
    defer gpa.free(hs);
    try testing.expectEqualStrings("tok", (try Handshake.decode(hs)).payload);
    const close = try encodeAlloc(gpa, CloseSessionResult{ .status = .closed });
    defer gpa.free(close);
    try testing.expectEqual(CloseStatus.closed, (try CloseSessionResult.decode(close)).status);
    const ids_bytes = try encodeAlloc(gpa, struct {
        fn encode(_: @This(), w: Writer) Allocator.Error!void {
            try encodeSqlInfo(&.{ 0, 1, 504 }, w);
        }
    }{});
    defer gpa.free(ids_bytes);
    const ids = try decodeSqlInfo(gpa, ids_bytes);
    defer gpa.free(ids);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 504 }, ids);
    const tables = try encodeAlloc(gpa, CommandGetTables{ .catalog = "", .table_name_filter_pattern = "t%", .table_types = &.{ "TABLE", "VIEW" }, .include_schema = true });
    defer gpa.free(tables);
    const tables_back = try CommandGetTables.decode(gpa, tables);
    defer gpa.free(tables_back.table_types);
    try testing.expectEqualStrings("", tables_back.catalog.?);
    try testing.expect(tables_back.db_schema_filter_pattern == null);
    try testing.expectEqualStrings("t%", tables_back.table_name_filter_pattern.?);
    try testing.expectEqual(@as(usize, 2), tables_back.table_types.len);
    try testing.expectEqualStrings("VIEW", tables_back.table_types[1]);
    try testing.expect(tables_back.include_schema);
    const ingest = try encodeAlloc(gpa, CommandStatementIngest{ .options = .{ .if_not_exist = .create, .if_exists = .append }, .table = "t", .schema = "", .temporary = true });
    defer gpa.free(ingest);
    const ingest_back = try CommandStatementIngest.decode(ingest);
    try testing.expectEqual(CommandStatementIngest.IfNotExist.create, ingest_back.options.?.if_not_exist);
    try testing.expectEqual(CommandStatementIngest.IfExists.append, ingest_back.options.?.if_exists);
    try testing.expectEqualStrings("t", ingest_back.table);
    try testing.expectEqualStrings("", ingest_back.schema.?);
    try testing.expect(ingest_back.catalog == null and ingest_back.transaction_id == null and ingest_back.temporary);
    const bare = try CommandStatementIngest.decode(&.{});
    try testing.expect(bare.options == null);
    const schemas = try encodeAlloc(gpa, CommandGetDbSchemas{ .db_schema_filter_pattern = "p%" });
    defer gpa.free(schemas);
    const schemas_back = try CommandGetDbSchemas.decode(schemas);
    try testing.expect(schemas_back.catalog == null);
    try testing.expectEqualStrings("p%", schemas_back.db_schema_filter_pattern.?);
    const cross = try encodeAlloc(gpa, CommandGetCrossReference{ .pk = .{ .table = "a" }, .fk = .{ .db_schema = "s", .table = "b" } });
    defer gpa.free(cross);
    const cross_back = try CommandGetCrossReference.decode(cross);
    try testing.expectEqualStrings("a", cross_back.pk.table);
    try testing.expectEqualStrings("s", cross_back.fk.db_schema.?);
    try testing.expectEqualStrings("b", cross_back.fk.table);
    const keys = try encodeAlloc(gpa, TableRef{ .db_schema = "sales", .table = "orders" });
    defer gpa.free(keys);
    const keys_back = try TableRef.decode(keys);
    try testing.expect(keys_back.catalog == null);
    try testing.expectEqualStrings("orders", keys_back.table);
    inline for (.{ @as(?i32, null), @as(?i32, 93), @as(?i32, -7) }) |code| {
        const info = try encodeAlloc(gpa, CommandGetXdbcTypeInfo{ .data_type = code });
        defer gpa.free(info);
        try testing.expectEqual(code, (try CommandGetXdbcTypeInfo.decode(info)).data_type);
    }

    const ticket = try packAlloc(gpa, .TicketStatementQuery, TicketStatementQuery{ .statement_handle = "h" });
    defer gpa.free(ticket);
    const any = try Any.decode(ticket);
    try testing.expectEqual(Command.TicketStatementQuery, any.command().?);
    try testing.expectEqualStrings("h", (try TicketStatementQuery.decode(any.value)).statement_handle);

    try testing.expectEqual(Method.DoGet, Method.fromPath("/arrow.flight.protocol.FlightService/DoGet").?);
    try testing.expectEqual(@as(?Method, null), Method.fromPath("/other.Service/DoGet"));
    try testing.expectEqualStrings("/arrow.flight.protocol.FlightService/Handshake", Method.Handshake.path());
    const x: Any = .{ .type_url = "type.googleapis.com/x.Unknown" };
    try testing.expectEqualStrings("x.Unknown", x.typeName());
    try testing.expectEqual(@as(?Command, null), x.command());
}

fn fuzzDecoders(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    _ = FlightInfo.decode(input) catch {};
    _ = FlightData.decode(input) catch {};
    _ = Handshake.decode(input) catch {};
    _ = Action.decode(input) catch {};
    _ = CommandStatementQuery.decode(input) catch {};
    _ = TicketStatementQuery.decode(input) catch {};
    _ = PreparedStatementHandle.decode(input) catch {};
    _ = ActionCreatePreparedStatementResult.decode(input) catch {};
    _ = PutResult.decode(input) catch {};
    _ = DoPutUpdateResult.decode(input) catch {};
    _ = CommandGetDbSchemas.decode(input) catch {};
    if (CommandGetTables.decode(testing.allocator, input)) |t| testing.allocator.free(t.table_types) else |_| {}
    _ = TableRef.decode(input) catch {};
    _ = CommandGetCrossReference.decode(input) catch {};
    _ = CommandGetXdbcTypeInfo.decode(input) catch {};
    if (Any.decode(input)) |a| {
        _ = a.command();
        _ = a.typeName();
    } else |_| {}
    if (decodeSqlInfo(testing.allocator, input)) |ids| testing.allocator.free(ids) else |_| {}
}

test "fuzz: Flight message decoders" {
    try testing.fuzz({}, fuzzDecoders, .{
        .corpus = &.{
            adbc_sql_info,
            adbc_query,
            @embedFile("fixtures/flight/flight_info.bin"),
            @embedFile("fixtures/flight/action.bin"),
            // CommandGetTables: catalog "", table pattern "t%", type TABLE, include_schema.
            "\x0a\x00\x1a\x02t%\x22\x05TABLE\x28\x01",
            // CommandGetXdbcTypeInfo with -7, sign-extended.
            "\x08\xf9\xff\xff\xff\xff\xff\xff\xff\xff\x01",
        },
    });
}
