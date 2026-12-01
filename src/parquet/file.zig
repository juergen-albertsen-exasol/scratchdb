//! An opened Parquet file and its column readers (design D2, D7, D10).
//!
//! `File.open` checks the magic bytes, decodes the footer and maps the
//! schema; a `ColumnReader` walks one column chunk's pages and decodes
//! `PLAIN` values (data page v1, uncompressed or Snappy) into arrays the
//! caller provides. Everything the file says is checked before use; errors
//! fill the diagnostic with category `io`.
const std = @import("std");
const types = @import("../types.zig");
const thrift = @import("thrift.zig");
const metadata = @import("metadata.zig");
const snappy = @import("snappy.zig");
const levels = @import("levels.zig");
const Diagnostic = types.Diagnostic;
const StringView = types.StringView;
const Allocator = std.mem.Allocator;

pub const Error = error{ Sql, OutOfMemory };

pub const Column = metadata.Column;
pub const RowGroup = metadata.RowGroup;

pub const File = struct {
    /// The path as written in SQL, for messages.
    path: []const u8,
    /// The whole file.
    bytes: []const u8,
    columns: []const Column,
    row_groups: []const RowGroup,

    /// Opens a file from its bytes. `a` holds the metadata; `path` and
    /// `bytes` must outlive the file.
    pub fn open(a: Allocator, path: []const u8, bytes: []const u8, d: *Diagnostic) Error!File {
        const magic = "PAR1";
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], magic) or !std.mem.eql(u8, bytes[bytes.len - 4 ..], magic)) {
            return d.fail(.io, "\"{s}\" is not a Parquet file", .{path});
        }
        const footer_len = std.mem.readInt(u32, bytes[bytes.len - 8 ..][0..4], .little);
        if (footer_len > bytes.len - 12) return corrupt(d, path, "footer length out of range");
        const data_end = bytes.len - 8 - footer_len;
        var r: thrift.Reader = .init(bytes[data_end .. bytes.len - 8]);
        const meta = metadata.decodeFileMetaData(a, &r) catch |err| switch (err) {
            error.Invalid => return corrupt(d, path, r.why),
            error.OutOfMemory => return error.OutOfMemory,
        };
        var leaf_count: u32 = 0;
        const columns = metadata.mapSchema(a, &r, meta.schema, &leaf_count) catch |err| switch (err) {
            error.Invalid => return corrupt(d, path, r.why),
            error.OutOfMemory => return error.OutOfMemory,
        };
        for (meta.row_groups) |rg| {
            if (rg.num_rows < 0) return corrupt(d, path, "negative number of rows");
            if (rg.columns.len != leaf_count) return corrupt(d, path, "a row group does not have one column chunk per column");
            for (rg.columns) |c| {
                if (c.num_values < 0) return corrupt(d, path, "negative number of values");
                if (c.num_values == 0) continue;
                const start = chunkStart(c);
                if (start < 4 or c.total_compressed_size < 0 or c.total_compressed_size > data_end or start > data_end - @as(usize, @intCast(c.total_compressed_size))) {
                    return corrupt(d, path, "a column chunk lies outside the file");
                }
            }
        }
        return .{ .path = path, .bytes = bytes, .columns = columns, .row_groups = meta.row_groups };
    }
};

fn chunkStart(c: metadata.ColumnChunk) usize {
    if (c.dictionary_page_offset) |o| if (o >= 4 and o < c.data_page_offset) return @intCast(o);
    return if (c.data_page_offset < 0) 0 else @intCast(c.data_page_offset);
}

fn corrupt(d: *Diagnostic, path: []const u8, detail: []const u8) Error {
    return d.fail(.io, "\"{s}\" is not a valid Parquet file: {s}", .{ path, detail });
}

/// Where a column reader puts values: a validity bitmap (bits set for
/// present values; the caller clears it) and the values in the SQL type's
/// physical layout (`SqlType.physical`).
pub const Output = struct {
    validity: []u64,
    data: union(enum) {
        boolean: []u8,
        i32: []i32,
        i64: []i64,
        i128: []i128,
        f64: []f64,
        string: []StringView,
    },
};

/// How values are decoded: physical type × output layout.
const Kind = enum {
    boolean,
    int32,
    int64,
    double,
    string,
    int32_dec64,
    int32_dec128,
    int64_dec64,
    int64_dec128,
    flba_dec64,
    flba_dec128,
};

/// Reads one column chunk of one row group, page by page.
pub const ColumnReader = struct {
    file: *const File,
    name: []const u8,
    column: Column.Supported,
    kind: Kind,
    /// 10^precision for decimals: values must be smaller in magnitude.
    decimal_limit: i128 = 0,
    codec: metadata.Codec,
    gpa: Allocator,
    d: *Diagnostic,
    /// Next page header and the end of the chunk, in `file.bytes`.
    pos: usize,
    end: usize,
    chunk_values_left: i64,
    /// Values (NULLs included) left in the current page.
    page_left: u32 = 0,
    def_levels: levels.Decoder = undefined,
    values: []const u8 = &.{},
    value_pos: usize = 0,
    /// The current page's decompressed bytes, owned.
    page_buf: ?[]u8 = null,
    /// Finished pages whose bytes batches may still reference.
    retired: std.ArrayList([]u8) = .empty,

    pub fn init(file: *const File, column: usize, row_group: usize, gpa: Allocator, d: *Diagnostic) Error!ColumnReader {
        const col = file.columns[column];
        const s = col.kind.supported;
        const rg = file.row_groups[row_group];
        const chunk = rg.columns[s.leaf];
        if (chunk.type != s.physical) return corrupt(d, file.path, "a column chunk's type differs from the schema");
        if (chunk.num_values != rg.num_rows) return corrupt(d, file.path, "a column chunk's number of values differs from its row group's");
        var r: ColumnReader = .{
            .file = file,
            .name = col.name,
            .column = s,
            .kind = kindOf(s),
            .codec = chunk.codec,
            .gpa = gpa,
            .d = d,
            .pos = 0,
            .end = 0,
            .chunk_values_left = chunk.num_values,
        };
        if (s.type == .decimal) r.decimal_limit = std.math.pow(i128, 10, s.type.decimal.precision);
        if (chunk.num_values == 0) return r;
        if (chunk.codec != .uncompressed and chunk.codec != .snappy) {
            return r.failUnsupported("compression codec {s}", .{chunk.codec.name()});
        }
        r.pos = @intCast(chunkStart(chunk));
        r.end = r.pos + @as(usize, @intCast(chunk.total_compressed_size));
        return r;
    }

    pub fn deinit(r: *ColumnReader) void {
        r.releaseRetired();
        r.retired.deinit(r.gpa);
        if (r.page_buf) |b| r.gpa.free(b);
        r.page_buf = null;
    }

    /// Frees pages finished before the last `read`; call once nothing
    /// references the values read so far.
    pub fn releaseRetired(r: *ColumnReader) void {
        for (r.retired.items) |b| r.gpa.free(b);
        r.retired.clearRetainingCapacity();
    }

    fn failUnsupported(r: *ColumnReader, comptime what: []const u8, args: anytype) Error {
        const detail = try std.fmt.allocPrint(r.d.arena, what, args);
        return r.d.fail(.io, "\"{s}\": column \"{s}\" uses {s}, which is not supported yet", .{ r.file.path, r.name, detail });
    }

    fn failCorrupt(r: *ColumnReader, detail: []const u8) Error {
        return r.d.fail(.io, "\"{s}\" is not a valid Parquet file: column \"{s}\": {s}", .{ r.file.path, r.name, detail });
    }

    /// Reads the next `n` values into `out` at slots `at..at + n`.
    pub fn read(r: *ColumnReader, n: u32, out: Output, at: u32) Error!void {
        var done: u32 = 0;
        while (done < n) {
            if (r.page_left == 0) try r.nextPage();
            const count = @min(n - done, r.page_left);
            switch (r.kind) {
                inline else => |k| try r.decode(k, count, out, at + done),
            }
            done += count;
            r.page_left -= count;
        }
    }

    fn nextPage(r: *ColumnReader) Error!void {
        if (r.page_buf) |b| {
            try r.retired.append(r.gpa, b);
            r.page_buf = null;
        }
        while (true) {
            if (r.chunk_values_left <= 0 or r.pos >= r.end) return r.failCorrupt("fewer values in pages than the column chunk declares");
            var tr: thrift.Reader = .init(r.file.bytes[r.pos..r.end]);
            const h = metadata.decodePageHeader(&tr) catch return r.failCorrupt(tr.why);
            const body_start = r.pos + tr.pos;
            const size: usize = @intCast(h.compressed_page_size);
            if (size > r.end - body_start) return r.failCorrupt("a page extends beyond its column chunk");
            const body = r.file.bytes[body_start..][0..size];
            r.pos = body_start + size;
            switch (h.type) {
                .data_page => {},
                .index_page => continue,
                .dictionary_page => return r.failUnsupported("a dictionary page (DICTIONARY_PAGE)", .{}),
                .data_page_v2 => return r.failUnsupported("data page version 2 (DATA_PAGE_V2)", .{}),
                _ => return r.failUnsupported("page type {d}", .{@backingInt(h.type)}),
            }
            const dp = h.data_page orelse return r.failCorrupt("a data page has no data page header");
            if (dp.encoding != .plain) return r.failUnsupported("encoding {s}", .{dp.encoding.name()});
            if (dp.num_values > r.chunk_values_left) return r.failCorrupt("more values in pages than the column chunk declares");
            if (dp.num_values == 0) continue;

            var data: []const u8 = body;
            if (r.codec == .snappy) {
                const len: usize = @intCast(h.uncompressed_page_size);
                const declared = snappy.decodedLen(body) catch return r.failCorrupt("invalid Snappy data");
                if (declared != len) return r.failCorrupt("Snappy data does not match the page size");
                const buf = try r.gpa.alloc(u8, len);
                r.page_buf = buf;
                snappy.decode(buf, body) catch return r.failCorrupt("invalid Snappy data");
                data = buf;
            }
            if (r.column.optional) {
                if (dp.definition_level_encoding != .rle) {
                    return r.failUnsupported("definition level encoding {s}", .{dp.definition_level_encoding.name()});
                }
                if (data.len < 4) return r.failCorrupt("a page is too short for its definition levels");
                const len = std.mem.readInt(u32, data[0..4], .little);
                if (len > data.len - 4) return r.failCorrupt("definition levels extend beyond their page");
                r.def_levels = levels.Decoder.init(data[4..][0..len], 1) catch return r.failCorrupt("invalid definition levels");
                data = data[4 + len ..];
            }
            r.values = data;
            r.value_pos = 0;
            r.page_left = @intCast(dp.num_values);
            r.chunk_values_left -= dp.num_values;
            return;
        }
    }

    fn present(r: *ColumnReader) Error!bool {
        if (!r.column.optional) return true;
        const level = r.def_levels.next() catch return r.failCorrupt("invalid definition levels");
        return level == 1;
    }

    fn bytesOf(r: *ColumnReader, len: usize) Error![]const u8 {
        if (len > r.values.len - r.value_pos) return r.failCorrupt("a page has fewer values than it declares");
        const bytes = r.values[r.value_pos..][0..len];
        r.value_pos += len;
        return bytes;
    }

    fn checkDecimal(r: *ColumnReader, v: i128) Error!i128 {
        if (v >= r.decimal_limit or v <= -r.decimal_limit) return r.failCorrupt("a decimal value exceeds its precision");
        return v;
    }

    fn decode(r: *ColumnReader, comptime kind: Kind, n: u32, out: Output, at: u32) Error!void {
        for (at..at + n) |slot| {
            if (!try r.present()) continue;
            out.validity[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
            switch (kind) {
                .boolean => {
                    // Bit-packed, LSB first; value_pos counts bits here.
                    const byte = r.value_pos / 8;
                    if (byte >= r.values.len) return r.failCorrupt("a page has fewer values than it declares");
                    out.data.boolean[slot] = @intFromBool((r.values[byte] >> @intCast(r.value_pos % 8)) & 1 == 1);
                    r.value_pos += 1;
                },
                .int32 => out.data.i32[slot] = std.mem.readInt(i32, (try r.bytesOf(4))[0..4], .little),
                .int64 => out.data.i64[slot] = std.mem.readInt(i64, (try r.bytesOf(8))[0..8], .little),
                .double => out.data.f64[slot] = @bitCast(std.mem.readInt(u64, (try r.bytesOf(8))[0..8], .little)),
                .string => {
                    const len = std.mem.readInt(u32, (try r.bytesOf(4))[0..4], .little);
                    const bytes = try r.bytesOf(len);
                    if (!std.unicode.utf8ValidateSlice(bytes)) {
                        return r.d.fail(.io, "\"{s}\": column \"{s}\" contains a string that is not valid UTF-8", .{ r.file.path, r.name });
                    }
                    out.data.string[slot] = StringView.init(bytes);
                },
                .int32_dec64 => out.data.i64[slot] = @intCast(try r.checkDecimal(std.mem.readInt(i32, (try r.bytesOf(4))[0..4], .little))),
                .int32_dec128 => out.data.i128[slot] = try r.checkDecimal(std.mem.readInt(i32, (try r.bytesOf(4))[0..4], .little)),
                .int64_dec64 => out.data.i64[slot] = @intCast(try r.checkDecimal(std.mem.readInt(i64, (try r.bytesOf(8))[0..8], .little))),
                .int64_dec128 => out.data.i128[slot] = try r.checkDecimal(std.mem.readInt(i64, (try r.bytesOf(8))[0..8], .little)),
                .flba_dec64 => out.data.i64[slot] = @intCast(try r.checkDecimal(bigEndian(try r.bytesOf(r.column.type_length)))),
                .flba_dec128 => out.data.i128[slot] = try r.checkDecimal(bigEndian(try r.bytesOf(r.column.type_length))),
            }
        }
    }
};

/// A big-endian two's complement integer of 1 to 16 bytes.
fn bigEndian(bytes: []const u8) i128 {
    var v: u128 = 0;
    for (bytes) |b| v = (v << 8) | b;
    const bits: u8 = @intCast(bytes.len * 8);
    if (bits == 128) return @bitCast(v);
    const shift: u7 = @intCast(128 - @as(u16, bits));
    return @as(i128, @bitCast(v << shift)) >> shift;
}

fn kindOf(s: Column.Supported) Kind {
    const wide = s.type.physical() == .i128;
    return switch (s.type) {
        .decimal => switch (s.physical) {
            .int32 => if (wide) .int32_dec128 else .int32_dec64,
            .int64 => if (wide) .int64_dec128 else .int64_dec64,
            else => if (wide) .flba_dec128 else .flba_dec64,
        },
        .boolean => .boolean,
        .integer => .int32,
        .bigint => .int64,
        .double => .double,
        else => .string,
    };
}

// Tests

const testing = std.testing;

test "big-endian decimals" {
    try testing.expectEqual(-1, bigEndian(&.{0xff}));
    try testing.expectEqual(258, bigEndian(&.{ 0x01, 0x02 }));
    try testing.expectEqual(-2, bigEndian(&.{ 0xff, 0xff, 0xfe }));
    var sixteen: [16]u8 = @splat(0xff);
    try testing.expectEqual(-1, bigEndian(&sixteen));
    sixteen[0] = 0x7f;
    try testing.expectEqual(std.math.maxInt(i128), bigEndian(&sixteen));
}

/// One column read completely, for tests.
const ReadColumn = struct {
    valid: []bool,
    out: Output,
};

const TestFile = struct {
    arena_state: std.heap.ArenaAllocator,
    d: Diagnostic,
    file: File,

    fn deinit(t: *TestFile) void {
        t.arena_state.deinit();
    }

    /// Reads every row of column `c` in steps of `step` rows.
    fn readAll(t: *TestFile, c: usize, step: u32) Error!ReadColumn {
        const a = t.arena_state.allocator();
        var rows: usize = 0;
        for (t.file.row_groups) |rg| rows += @intCast(rg.num_rows);
        const s = t.file.columns[c].kind.supported;
        const out: Output = .{
            .validity = try a.alloc(u64, (rows + 63) / 64),
            .data = switch (s.type.physical()) {
                .boolean => .{ .boolean = try a.alloc(u8, rows) },
                .i32 => .{ .i32 = try a.alloc(i32, rows) },
                .i64 => .{ .i64 = try a.alloc(i64, rows) },
                .i128 => .{ .i128 = try a.alloc(i128, rows) },
                .f64 => .{ .f64 = try a.alloc(f64, rows) },
                .string => .{ .string = try a.alloc(StringView, rows) },
                .none => unreachable,
            },
        };
        @memset(out.validity, 0);
        var at: u32 = 0;
        for (0..t.file.row_groups.len) |g| {
            // Pages are freed as the reader goes; strings of Snappy pages must
            // be copied before that, so tests keep retired pages until the end.
            var r: ColumnReader = try .init(&t.file, c, g, testing.allocator, &t.d);
            defer r.deinit();
            var left: u32 = @intCast(t.file.row_groups[g].num_rows);
            while (left > 0) {
                const n = @min(step, left);
                const before = at;
                try r.read(n, out, at);
                at += n;
                left -= n;
                if (out.data == .string) for (before..at) |i| {
                    if ((out.validity[i / 64] >> @intCast(i % 64)) & 1 == 0) continue;
                    const v = &out.data.string[i];
                    v.* = StringView.init(try a.dupe(u8, v.slice()));
                };
                r.releaseRetired();
            }
        }
        const valid = try a.alloc(bool, rows);
        for (valid, 0..) |*v, i| v.* = (out.validity[i / 64] >> @intCast(i % 64)) & 1 == 1;
        return .{ .valid = valid, .out = out };
    }
};

fn openFixture(t: *TestFile, path: []const u8, bytes: []const u8) Error!void {
    t.arena_state = .init(testing.allocator);
    t.d = .{ .arena = t.arena_state.allocator() };
    t.file = try File.open(t.arena_state.allocator(), path, bytes, &t.d);
}

fn columnIndex(f: *const File, name: []const u8) usize {
    for (f.columns, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, name)) return i;
    }
    unreachable; // test helper
}

test "people.parquet: schema and values" {
    var t: TestFile = undefined;
    try openFixture(&t, "people.parquet", @embedFile("fixtures/people.parquet"));
    defer t.deinit();
    try testing.expectEqual(3, t.file.columns.len);
    try testing.expectEqualStrings("id", t.file.columns[0].name);
    try testing.expect(t.file.columns[0].kind.supported.type == .integer);
    try testing.expect(!t.file.columns[0].kind.supported.optional);
    try testing.expect(t.file.columns[1].kind.supported.type == .varchar);
    try testing.expect(t.file.columns[2].kind.supported.optional);

    const id = try t.readAll(0, 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, id.out.data.i32);
    try testing.expectEqualSlices(bool, &.{ true, true, true }, id.valid);
    const name = try t.readAll(1, 2);
    try testing.expectEqualStrings("alice", name.out.data.string[0].slice());
    try testing.expectEqualStrings("carol", name.out.data.string[2].slice());
    const age = try t.readAll(2, 1);
    try testing.expectEqualSlices(bool, &.{ true, false, true }, age.valid);
    try testing.expectEqual(34, age.out.data.i32[0]);
    try testing.expectEqual(27, age.out.data.i32[2]);
}

test "uncompressed and empty files" {
    var t: TestFile = undefined;
    try openFixture(&t, "people_uncompressed.parquet", @embedFile("fixtures/people_uncompressed.parquet"));
    const name = try t.readAll(1, 3);
    try testing.expectEqualStrings("bob", name.out.data.string[1].slice());
    t.deinit();

    try openFixture(&t, "empty.parquet", @embedFile("fixtures/empty.parquet"));
    defer t.deinit();
    try testing.expectEqual(3, t.file.columns.len);
    const id = try t.readAll(0, 2048);
    try testing.expectEqual(0, id.valid.len);
}

test "types.parquet: every supported type" {
    var t: TestFile = undefined;
    try openFixture(&t, "types.parquet", @embedFile("fixtures/types.parquet"));
    defer t.deinit();
    const f = &t.file;
    const b = try t.readAll(columnIndex(f, "b"), 2048);
    try testing.expectEqualSlices(u8, &.{ 1, 0 }, b.out.data.boolean[0..2]);
    try testing.expectEqualSlices(bool, &.{ true, true, false }, b.valid);
    const i = try t.readAll(columnIndex(f, "i"), 2048);
    try testing.expectEqualSlices(i32, &.{ std.math.minInt(i32), std.math.maxInt(i32) }, i.out.data.i32[0..2]);
    const l = try t.readAll(columnIndex(f, "l"), 2048);
    try testing.expectEqualSlices(i64, &.{ std.math.minInt(i64), std.math.maxInt(i64) }, l.out.data.i64[0..2]);
    const dbl = try t.readAll(columnIndex(f, "d"), 2048);
    try testing.expectEqualSlices(f64, &.{ -1.5, 2.25 }, dbl.out.data.f64[0..2]);
    const s = try t.readAll(columnIndex(f, "s"), 2048);
    try testing.expectEqualStrings("", s.out.data.string[0].slice());
    try testing.expectEqualStrings("a string longer than twelve bytes", s.out.data.string[1].slice());
    const d1 = try t.readAll(columnIndex(f, "d1"), 2048);
    try testing.expectEqualSlices(i64, &.{ -99999, 12345 }, d1.out.data.i64[0..2]);
    const d2 = try t.readAll(columnIndex(f, "d2"), 2048);
    try testing.expectEqualSlices(i64, &.{ -123456789012345678, 1 }, d2.out.data.i64[0..2]);
    const d3 = try t.readAll(columnIndex(f, "d3"), 2048);
    try testing.expectEqualSlices(i128, &.{ -12345678901234567890123456780123456789, 1 }, d3.out.data.i128[0..2]);
    try testing.expectEqualSlices(bool, &.{ true, true, false }, d3.valid);
}

test "many_rows.parquet: row groups, pages and NULLs in odd steps" {
    var t: TestFile = undefined;
    try openFixture(&t, "many_rows.parquet", @embedFile("fixtures/many_rows.parquet"));
    defer t.deinit();
    try testing.expectEqual(2, t.file.row_groups.len);
    const n = try t.readAll(0, 777);
    for (n.out.data.i64, 0..) |v, i| try testing.expectEqual(@as(i64, @intCast(i)), v);
    const s = try t.readAll(1, 333);
    var buf: [64]u8 = undefined;
    for (s.valid, s.out.data.string, 0..) |valid, *v, i| {
        try testing.expectEqual(i % 7 != 0, valid);
        if (!valid) continue;
        const expected = try std.fmt.bufPrint(&buf, "value {d}{s}", .{ i, if (i % 3 == 0) " with a long tail" else "" });
        try testing.expectEqualStrings(expected, v.slice());
    }
}

fn expectReadError(fixture: []const u8, bytes: []const u8, column: []const u8, fragments: []const []const u8) !void {
    var t: TestFile = undefined;
    try openFixture(&t, fixture, bytes);
    defer t.deinit();
    try testing.expectError(error.Sql, t.readAll(columnIndex(&t.file, column), 2048));
    try testing.expectEqual(types.Category.io, t.d.category);
    for (fragments) |f| {
        if (std.mem.indexOf(u8, t.d.message, f) == null) {
            std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ t.d.message, f });
            return error.TestUnexpectedResult;
        }
    }
}

test "unsupported encodings and codecs, invalid UTF-8" {
    try expectReadError("people_dictionary.parquet", @embedFile("fixtures/people_dictionary.parquet"), "name", &.{ "people_dictionary.parquet", "\"name\"", "DICTIONARY" });
    try expectReadError("people_brotli.parquet", @embedFile("fixtures/people_brotli.parquet"), "name", &.{ "people_brotli.parquet", "BROTLI" });
    try expectReadError("bad_utf8.parquet", @embedFile("fixtures/bad_utf8.parquet"), "s", &.{ "\"s\"", "UTF-8" });
}

test "events.parquet: unsupported column described" {
    var t: TestFile = undefined;
    try openFixture(&t, "events.parquet", @embedFile("fixtures/events.parquet"));
    defer t.deinit();
    try testing.expectEqualStrings("TIMESTAMP(MICROS)", t.file.columns[1].kind.unsupported);
    const id = try t.readAll(0, 2048);
    try testing.expectEqualSlices(i64, &.{ 1, 2 }, id.out.data.i64);
}

fn expectOpenError(bytes: []const u8, fragment: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, File.open(arena_state.allocator(), "f.parquet", bytes, &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, fragment) != null);
    try testing.expect(std.mem.indexOf(u8, d.message, "f.parquet") != null);
}

test "files that are not Parquet or are corrupt" {
    try expectOpenError("", "is not a Parquet file");
    try expectOpenError("PAR1PAR1", "is not a Parquet file");
    try expectOpenError("this is plain text, not a Parquet file\n", "is not a Parquet file");
    try expectOpenError("PAR1\x00\x00\x00\x00\xff\x00\x00\x00PAR1", "footer length out of range");
    try expectOpenError(@embedFile("fixtures/corrupt.parquet"), "is not a valid Parquet file");
    // A chunk offset pointing beyond the data: patch people.parquet's footer
    // by truncating the data before it.
    const people = @embedFile("fixtures/people.parquet");
    const footer_len = std.mem.readInt(u32, people[people.len - 8 ..][0..4], .little);
    const footer = people[people.len - 8 - footer_len ..];
    var shifted: [4096]u8 = undefined;
    const bytes = shifted[0 .. 4 + footer.len];
    @memcpy(bytes[0..4], "PAR1");
    @memcpy(bytes[4..], footer);
    try expectOpenError(bytes, "outside the file");
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const sources = [_][]const u8{ @embedFile("fixtures/people.parquet"), @embedFile("fixtures/types.parquet") };
    var mutations: [64]u8 = undefined;
    const m = mutations[0..smith.slice(&mutations)];
    if (m.len == 0) return;
    const source = sources[m[0] % sources.len];
    const bytes = try testing.allocator.dupe(u8, source);
    defer testing.allocator.free(bytes);
    // Each (2-byte position, value) triple overwrites one byte.
    var i: usize = 1;
    while (i + 3 <= m.len) : (i += 3) {
        const pos = std.mem.readInt(u16, m[i..][0..2], .little) % bytes.len;
        bytes[pos] = m[i + 2];
    }
    var t: TestFile = undefined;
    openFixture(&t, "fuzz.parquet", bytes) catch |err| switch (err) {
        error.Sql => {
            t.deinit();
            return;
        },
        else => |e| {
            t.deinit();
            return e;
        },
    };
    defer t.deinit();
    for (t.file.columns, 0..) |c, ci| {
        if (c.kind != .supported) continue;
        var rows: u64 = 0;
        for (t.file.row_groups) |rg| rows += @intCast(rg.num_rows);
        if (rows > 1 << 16) return; // mutated row counts: avoid huge buffers
        _ = t.readAll(ci, 2) catch |err| switch (err) {
            error.Sql => continue,
            else => |e| return e,
        };
    }
}

test "fuzz: opening and reading mutated files never panics or leaks" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        &.{ 0, 0x10, 0x00, 0x00 },
        &.{ 1, 0x20, 0x01, 0xff, 0x40, 0x00, 0x15 },
    } });
}
