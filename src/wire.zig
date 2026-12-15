//! Network protocols of the Flight SQL server and its clients (design D1
//! of flight-sql-server): HTTP/2 with HPACK, gRPC message framing,
//! Protocol Buffers and the Flight and Flight SQL messages, flatbuffers
//! and Arrow IPC. Our own code, as the owner decided (2026-12-14). It knows
//! nothing of sessions, plans or vectors, so the server and the CLI's
//! client (step 16.6) share it. Imports: `std` only.

pub const protobuf = @import("wire/protobuf.zig");
pub const flight = @import("wire/flight.zig");
pub const huffman = @import("wire/huffman.zig");
pub const hpack = @import("wire/hpack.zig");
pub const http2 = @import("wire/http2.zig");
pub const grpc = @import("wire/grpc.zig");
pub const flatbuffers = @import("wire/flatbuffers.zig");
pub const arrow = @import("wire/arrow.zig");

test {
    _ = protobuf;
    _ = flight;
    _ = huffman;
    _ = hpack;
    _ = http2;
    _ = grpc;
    _ = flatbuffers;
    _ = arrow;
}

const std = @import("std");

test "the schema of pyarrow's FlightInfo is an encapsulated IPC message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const info = try flight.FlightInfo.decode(@embedFile("fixtures/flight/flight_info.bin"));
    var r: arrow.StreamReader = .{ .bytes = info.schema };
    const fields = try arrow.readSchema(a, (try r.next()).?);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("id", fields[0].name);
    try std.testing.expect(fields[0].type.eql(.{ .int = .{ .bits = 64, .signed = true } }));
    try std.testing.expect(fields[1].type == .utf8);
    // Ours decodes the same way.
    var out: std.ArrayList(u8) = .empty;
    try arrow.encapsulate(a, &out, try arrow.schemaMessage(a, fields), &.{});
    var r2: arrow.StreamReader = .{ .bytes = out.items };
    const again = try arrow.readSchema(a, (try r2.next()).?);
    for (fields, again) |x, y| try std.testing.expect(x.eql(y));
}
