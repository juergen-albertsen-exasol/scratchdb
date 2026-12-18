//! `GetSqlInfo` (flight-sql spec, "Server information"; design D9 of
//! flight-sql-server): nine values in the schema Flight SQL fixes, built
//! directly as Arrow arrays since they are no SQL result.
const std = @import("std");
const Allocator = std.mem.Allocator;
const arrow = @import("../wire.zig").arrow;
const build_options = @import("build_options");

/// The ids of `SqlInfo` we answer, in id order.
pub const Id = enum(u32) {
    server_name = 0,
    server_version = 1,
    server_arrow_version = 2,
    server_read_only = 3,
    server_sql = 4,
    server_substrait = 5,
    server_transaction = 8,
    server_bulk_ingestion = 10,
    server_ingest_transactions_supported = 11,
};

/// The version of the Arrow columnar format whose features we write: no
/// views, no run-end encoding, no list views.
pub const arrow_version = "1.0.0";

const Value = union(enum) {
    string: []const u8,
    boolean: bool,
    /// An `int32` enum (`SqlSupportedTransaction`), in `int32_bitmask` as
    /// Arrow's Go and C++ servers send it (and ADBC reads it).
    int32: i32,
};

fn valueOf(id: Id) Value {
    return switch (id) {
        .server_name => .{ .string = "scratchdb" },
        .server_version => .{ .string = build_options.version },
        .server_arrow_version => .{ .string = arrow_version },
        .server_read_only => .{ .boolean = false },
        .server_sql => .{ .boolean = true },
        .server_substrait => .{ .boolean = false },
        // SQL_SUPPORTED_TRANSACTION_NONE: no Flight SQL transaction calls.
        .server_transaction => .{ .int32 = 0 },
        // Bulk ingest (design D8 of bulk-ingest), without Flight SQL
        // transaction ids.
        .server_bulk_ingestion => .{ .boolean = true },
        .server_ingest_transactions_supported => .{ .boolean = false },
    };
}

const int32_field: arrow.Type = .{ .int = .{ .bits = 32, .signed = true } };

const list_item = [_]arrow.Field{.{ .name = "item", .type = .utf8 }};
const int_item = [_]arrow.Field{.{ .name = "item", .type = int32_field }};
const map_entry = [_]arrow.Field{
    .{ .name = "key", .nullable = false, .type = int32_field },
    .{ .name = "value", .type = .list, .children = &int_item },
};
const map_entries = [_]arrow.Field{.{ .name = "entries", .nullable = false, .type = .struct_, .children = &map_entry }};
const union_children = [_]arrow.Field{
    .{ .name = "string_value", .type = .utf8 },
    .{ .name = "bool_value", .type = .bool },
    .{ .name = "bigint_value", .type = .{ .int = .{ .bits = 64, .signed = true } } },
    .{ .name = "int32_bitmask", .type = int32_field },
    .{ .name = "string_list", .type = .list, .children = &list_item },
    .{ .name = "int32_to_int32_list_map", .type = .{ .map = .{} }, .children = &map_entries },
};

pub const fields = [_]arrow.Field{
    .{ .name = "info_name", .nullable = false, .type = .{ .int = .{ .bits = 32, .signed = false } } },
    .{ .name = "value", .nullable = false, .type = .{ .dense_union = &.{ 0, 1, 2, 3, 4, 5 } }, .children = &union_children },
};

pub const Table = struct {
    length: usize,
    columns: []arrow.Array,
};

/// The values of `requested` (all, in id order, when empty), in the order
/// asked; unknown ids are left out. Arrays in `a`.
pub fn build(a: Allocator, requested: []const u32) Allocator.Error!Table {
    var ids: std.ArrayList(Id) = .empty;
    if (requested.len == 0) {
        try ids.appendSlice(a, std.enums.values(Id));
    } else for (requested) |r| {
        if (std.enums.fromInt(Id, r)) |id| try ids.append(a, id);
    }
    const n = ids.items.len;
    const names = try a.alloc(u8, n * 4);
    const type_ids = try a.alloc(u8, n);
    const offsets = try a.alloc(u8, n * 4);
    var strings: std.ArrayList(u8) = .empty;
    var string_offsets: std.ArrayList(u8) = .empty;
    try appendI32(a, &string_offsets, 0);
    var bools: std.ArrayList(bool) = .empty;
    var ints: std.ArrayList(u8) = .empty;
    for (ids.items, 0..) |id, i| {
        std.mem.writeInt(u32, names[i * 4 ..][0..4], @backingInt(id), .little);
        const slot: i32, const kind: u8 = switch (valueOf(id)) {
            .string => |s| blk: {
                try strings.appendSlice(a, s);
                try appendI32(a, &string_offsets, @intCast(strings.items.len));
                break :blk .{ @intCast(string_offsets.items.len / 4 - 2), 0 };
            },
            .boolean => |b| blk: {
                try bools.append(a, b);
                break :blk .{ @intCast(bools.items.len - 1), 1 };
            },
            .int32 => |v| blk: {
                try appendI32(a, &ints, v);
                break :blk .{ @intCast(ints.items.len / 4 - 1), 3 };
            },
        };
        type_ids[i] = kind;
        std.mem.writeInt(i32, offsets[i * 4 ..][0..4], slot, .little);
    }
    const bool_bits = try a.alloc(u8, (bools.items.len + 7) / 8);
    @memset(bool_bits, 0);
    for (bools.items, 0..) |b, i| {
        if (b) bool_bits[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    }
    const zero_offset = "\x00\x00\x00\x00";
    const empty_utf8: arrow.Array = .{ .length = 0, .buffers = &.{ "", zero_offset, "" } };
    const empty_int: arrow.Array = .{ .length = 0, .buffers = &.{ "", "" } };
    const empty_int_list: arrow.Array = .{ .length = 0, .buffers = &.{ "", zero_offset }, .children = try dupe(a, &.{empty_int}) };
    const entries: arrow.Array = .{ .length = 0, .buffers = &.{""}, .children = try dupe(a, &.{ empty_int, empty_int_list }) };
    const children = try dupe(a, &.{
        .{ .length = string_offsets.items.len / 4 - 1, .buffers = try dupeBuffers(a, &.{ "", string_offsets.items, strings.items }) },
        .{ .length = bools.items.len, .buffers = try dupeBuffers(a, &.{ "", bool_bits }) },
        empty_int,
        .{ .length = ints.items.len / 4, .buffers = try dupeBuffers(a, &.{ "", ints.items }) },
        .{ .length = 0, .buffers = &.{ "", zero_offset }, .children = try dupe(a, &.{empty_utf8}) },
        .{ .length = 0, .buffers = &.{ "", zero_offset }, .children = try dupe(a, &.{entries}) },
    });
    const columns = try dupe(a, &.{
        .{ .length = n, .buffers = try dupeBuffers(a, &.{ "", names }) },
        .{ .length = n, .buffers = try dupeBuffers(a, &.{ type_ids, offsets }), .children = children },
    });
    return .{ .length = n, .columns = columns };
}

fn appendI32(a: Allocator, list: *std.ArrayList(u8), v: i32) Allocator.Error!void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, v, .little);
    try list.appendSlice(a, &b);
}

fn dupe(a: Allocator, arrays: []const arrow.Array) Allocator.Error![]arrow.Array {
    return a.dupe(arrow.Array, arrays);
}

fn dupeBuffers(a: Allocator, bufs: []const []const u8) Allocator.Error![]const []const u8 {
    return a.dupe([]const u8, bufs);
}

const testing = std.testing;

test "the schema matches pyarrow's GetSqlInfo shape" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pyarrow = try arrow.readStream(a, @embedFile("fixtures/arrow/sql_info.arrows"));
    try testing.expectEqual(pyarrow.fields.len, fields.len);
    for (pyarrow.fields, fields) |x, y| try testing.expect(x.eql(y));
}

test "values by id, in the order asked, through an IPC round trip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    inline for (.{ .{ &[_]u32{}, 9 }, .{ &[_]u32{ 8, 0 }, 2 }, .{ &[_]u32{ 0, 999999 }, 1 } }) |case| {
        const t = try build(a, case[0]);
        var out: std.ArrayList(u8) = .empty;
        try arrow.writeStream(a, &out, &fields, &.{t.columns}, &.{t.length});
        const s = try arrow.readStream(a, out.items);
        const b = s.batches[0];
        try testing.expectEqual(@as(usize, case[1]), b.length);
        const union_col = b.columns[1];
        if (case[1] == 2) {
            // FLIGHT_SQL_SERVER_TRANSACTION first: int32_bitmask 0 (NONE).
            try testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, b.columns[0].buffers[1][0..4], .little));
            try testing.expectEqual(@as(u8, 3), union_col.buffers[0][0]);
            try testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, union_col.children[3].buffers[1][0..4], .little));
            try testing.expectEqual(@as(u8, 0), union_col.buffers[0][1]);
            const strs = union_col.children[0];
            try testing.expectEqualStrings("scratchdb", strs.buffers[2][0..9]);
        }
        if (case[0].len == 0) {
            const strs = union_col.children[0];
            try testing.expectEqual(@as(usize, 3), strs.length);
            try testing.expect(std.mem.indexOf(u8, strs.buffers[2], build_options.version) != null);
            try testing.expectEqual(@as(usize, 5), union_col.children[1].length);
        }
    }
}
