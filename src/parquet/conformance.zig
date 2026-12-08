//! Tests over files of `apache/parquet-testing` (design D9 of
//! zig-parquet-encodings): every column of a supported type is compared
//! with the file's `*_expect.csv` or with values checked in DuckDB and
//! pyarrow, and every file, damaged ones included, either reads or fails
//! with `error.Sql`. Test-only: the files are embedded through
//! `unit_fixtures` in `build.zig` (origin in `testdata/README.md`).
const std = @import("std");
const types = @import("../types.zig");
const file = @import("file.zig");
const thrift = @import("thrift.zig");
const metadata = @import("metadata.zig");
const codec = @import("codec.zig");
const testing = std.testing;
const Diagnostic = types.Diagnostic;
const StringView = types.StringView;

fn fixture(comptime name: []const u8) []const u8 {
    return @embedFile("fixtures/parquet-testing/" ++ name);
}

/// An opened file whose columns are read whole into its arena.
const Opened = struct {
    arena_state: std.heap.ArenaAllocator,
    d: Diagnostic,
    file: file.File,
    bytes: []const u8,

    fn open(o: *Opened, name: []const u8, bytes: []const u8) !void {
        o.arena_state = .init(testing.allocator);
        o.d = .{ .arena = o.arena_state.allocator() };
        o.bytes = bytes;
        o.file = file.File.openWhole(o.arena_state.allocator(), name, bytes, &o.d) catch |err| {
            o.arena_state.deinit();
            return err;
        };
    }

    fn deinit(o: *Opened) void {
        o.arena_state.deinit();
    }

    fn column(o: *const Opened, name: []const u8) usize {
        for (o.file.columns, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name)) return i;
        }
        std.debug.panic("no column {s}", .{name}); // test helper
    }

    /// Every row of column `c`, read in steps of `step`; strings are
    /// copied into the arena.
    fn readAll(o: *Opened, c: usize, step: u32) !Column {
        const a = o.arena_state.allocator();
        var rows: usize = 0;
        for (o.file.row_groups) |rg| rows += @intCast(rg.num_rows);
        const t = o.file.columns[c].kind.supported.type;
        const out: file.Output = .{
            .validity = try a.alloc(u64, (rows + 63) / 64),
            .data = switch (t.physical()) {
                .boolean => .{ .boolean = try a.alloc(u8, rows) },
                .i8 => .{ .i8 = try a.alloc(i8, rows) },
                .i16 => .{ .i16 = try a.alloc(i16, rows) },
                .i32 => .{ .i32 = try a.alloc(i32, rows) },
                .i64 => .{ .i64 = try a.alloc(i64, rows) },
                .i128 => .{ .i128 = try a.alloc(i128, rows) },
                .f32 => .{ .f32 = try a.alloc(f32, rows) },
                .f64 => .{ .f64 = try a.alloc(f64, rows) },
                .string => .{ .string = try a.alloc(StringView, rows) },
                .none, .interval, .list, .@"struct" => return error.TestUnexpectedResult,
            },
        };
        @memset(out.validity, 0);
        var at: u32 = 0;
        for (0..o.file.row_groups.len) |g| {
            var r: file.ColumnReader = try .initWhole(&o.file, o.bytes, c, g, testing.allocator, &o.d);
            defer r.deinit();
            var left: u32 = @intCast(o.file.row_groups[g].num_rows);
            while (left > 0) {
                const n = @min(step, left);
                try r.read(n, out, at);
                if (out.data == .string) for (at..at + n) |i| {
                    if ((out.validity[i / 64] >> @intCast(i % 64)) & 1 == 0) continue;
                    const v = &out.data.string[i];
                    v.* = StringView.init(try a.dupe(u8, v.slice()));
                };
                at += n;
                left -= n;
                r.releaseRetired();
            }
        }
        return .{ .validity = out.validity, .data = out.data, .scale = if (t == .decimal) t.decimal.scale else 0 };
    }
};

const Column = struct {
    validity: []const u64,
    data: file.Values,
    scale: u8,

    fn valid(c: Column, i: usize) bool {
        return (c.validity[i / 64] >> @intCast(i % 64)) & 1 == 1;
    }

    fn len(c: Column) usize {
        return switch (c.data) {
            inline else => |s| s.len,
        };
    }

    /// Value `i` as text (CSV style; decimals with their scale), or null.
    fn text(c: Column, buf: []u8, i: usize) !?[]const u8 {
        if (!c.valid(i)) return null;
        var w: std.Io.Writer = .fixed(buf);
        switch (c.data) {
            .boolean => |s| return if (s[i] == 1) "true" else "false",
            .string => |s| return s[i].slice(),
            .f32 => |s| try types.text.writeFloat(f32, &w, s[i]),
            .f64 => |s| try types.text.writeDouble(&w, s[i]),
            .interval => |s| try types.interval.write(&w, s[i]),
            inline .i8, .i16, .i32, .i64, .i128 => |s| if (c.scale == 0)
                try types.text.writeInt(&w, s[i])
            else
                try types.text.writeDecimal(&w, s[i], c.scale),
        }
        return w.buffered();
    }
};

// CSV ------------------------------------------------------------------------

/// A field: null for an empty unquoted field.
const Field = ?[]const u8;

/// Reads one CSV record (fields separated by commas, optionally quoted with
/// `""` as an escaped quote) into `fields`, unescaping into `buf`. Returns
/// null at the end of the input.
fn csvRecord(input: []const u8, pos: *usize, fields: []Field, buf: []u8) !?[]Field {
    if (pos.* >= input.len) return null;
    var n: usize = 0;
    var used: usize = 0;
    while (true) {
        if (n == fields.len) return error.TooManyFields;
        if (pos.* < input.len and input[pos.*] == '"') {
            pos.* += 1;
            const start = used;
            while (true) {
                if (pos.* >= input.len) return error.UnterminatedQuote;
                const ch = input[pos.*];
                pos.* += 1;
                if (ch == '"') {
                    if (pos.* < input.len and input[pos.*] == '"') {
                        pos.* += 1;
                    } else break;
                }
                buf[used] = ch;
                used += 1;
            }
            fields[n] = buf[start..used];
        } else {
            const start = pos.*;
            while (pos.* < input.len and input[pos.*] != ',' and input[pos.*] != '\n' and input[pos.*] != '\r') pos.* += 1;
            fields[n] = if (pos.* == start) null else input[start..pos.*];
        }
        n += 1;
        if (pos.* < input.len and input[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        if (pos.* < input.len and input[pos.*] == '\r') pos.* += 1;
        if (pos.* < input.len and input[pos.*] == '\n') pos.* += 1;
        return fields[0..n];
    }
}

test "CSV records: quotes, escaped quotes, empty fields" {
    const input = "a,\"b,c\",,\"say \"\"hi\"\"\",\"\"\r\nx\n";
    var pos: usize = 0;
    var fields: [8]Field = undefined;
    var buf: [64]u8 = undefined;
    const r = (try csvRecord(input, &pos, &fields, &buf)).?;
    try testing.expectEqual(5, r.len);
    try testing.expectEqualStrings("a", r[0].?);
    try testing.expectEqualStrings("b,c", r[1].?);
    try testing.expect(r[2] == null);
    try testing.expectEqualStrings("say \"hi\"", r[3].?);
    try testing.expectEqualStrings("", r[4].?);
    try testing.expectEqualStrings("x", (try csvRecord(input, &pos, &fields, &buf)).?[0].?);
    try testing.expect(try csvRecord(input, &pos, &fields, &buf) == null);
}

/// Every column of `parquet` equals the CSV's column at the same position
/// (the CSV headers do not always spell the column names the same way).
fn expectMatchesCsv(name: []const u8, parquet: []const u8, csv: []const u8, step: u32) !void {
    var o: Opened = undefined;
    try o.open(name, parquet);
    defer o.deinit();
    var fields: [128]Field = undefined;
    var unescaped: [4096]u8 = undefined;
    var pos: usize = 0;
    const header = (try csvRecord(csv, &pos, &fields, &unescaped)).?;
    try testing.expectEqual(o.file.columns.len, header.len);
    const columns = try o.arena_state.allocator().alloc(Column, header.len);
    for (columns, 0..) |*c, i| c.* = try o.readAll(i, step);
    var row: usize = 0;
    var text: [64]u8 = undefined;
    while (try csvRecord(csv, &pos, &fields, &unescaped)) |record| : (row += 1) {
        try testing.expectEqual(header.len, record.len);
        for (columns, record, 0..) |c, expected, ci| {
            const got = try c.text(&text, row);
            if (expected == null and got == null) continue;
            if (expected == null or got == null or !std.mem.eql(u8, expected.?, got.?)) {
                std.debug.print("{s} row {d} column {s}: expected {?s}, got {?s}\n", .{ name, row, o.file.columns[ci].name, expected, got });
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqual(columns[0].len(), row);
}

test "delta encodings from parquet-mr equal their CSV" {
    for ([_]u32{ 1, 2048 }) |step| {
        try expectMatchesCsv("delta_binary_packed.parquet", fixture("delta_binary_packed.parquet"), fixture("delta_binary_packed_expect.csv"), step);
        try expectMatchesCsv("delta_byte_array.parquet", fixture("delta_byte_array.parquet"), fixture("delta_byte_array_expect.csv"), step);
        try expectMatchesCsv("delta_encoding_optional_column.parquet", fixture("delta_encoding_optional_column.parquet"), fixture("delta_encoding_optional_column_expect.csv"), step);
        try expectMatchesCsv("delta_encoding_required_column.parquet", fixture("delta_encoding_required_column.parquet"), fixture("delta_encoding_required_column_expect.csv"), step);
    }
}

test "delta_length_byte_array.parquet" {
    var o: Opened = undefined;
    try o.open("delta_length_byte_array.parquet", fixture("delta_length_byte_array.parquet"));
    defer o.deinit();
    const c = try o.readAll(0, 333);
    try testing.expectEqual(1000, c.len());
    var buf: [64]u8 = undefined;
    for (c.data.string, 0..) |*v, i| {
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "apple_banana_mango{d}", .{i * i}), v.slice());
    }
}

test "rle_boolean_encoding.parquet: all 68 values" {
    var o: Opened = undefined;
    try o.open("rle_boolean_encoding.parquet", fixture("rle_boolean_encoding.parquet"));
    defer o.deinit();
    // t = true, f = false, n = NULL (file order, checked with DuckDB)
    const expected = "tfnttffttt" ++ "ffttfnttff" ++ "ttfnttfftt" ++ "tffffttfnt" ++ "tffttt" ++ "ffnttffttt" ++ "fttfnttfft" ++ "tt";
    try testing.expectEqual(68, expected.len);
    for ([_]u32{ 1, 2048 }) |step| {
        const c = try o.readAll(0, step);
        try testing.expectEqual(68, c.len());
        for (expected, 0..) |e, i| {
            try testing.expectEqual(e != 'n', c.valid(i));
            if (e != 'n') try testing.expectEqual(@intFromBool(e == 't'), c.data.boolean[i]);
        }
    }
}

test "byte_stream_split.zstd.parquet and byte_stream_split_extended.gzip.parquet" {
    var o: Opened = undefined;
    try o.open("byte_stream_split.zstd.parquet", fixture("byte_stream_split.zstd.parquet"));
    const f64s = try o.readAll(o.column("f64"), 7);
    try testing.expectEqual(300, f64s.len());
    try testing.expectEqual(-1.3065268517353166, f64s.data.f64[0]);
    try testing.expectEqual(1.658130679618188, f64s.data.f64[1]);
    const f32s = try o.readAll(o.column("f32"), 7);
    try testing.expectEqual(300, f32s.len());
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (f32s.data.f32) |x| {
        lo = @min(lo, x);
        hi = @max(hi, x);
    }
    // As DuckDB 2.0.1 reads them.
    var range_buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&range_buf);
    try types.text.writeFloat(f32, &w, lo);
    try w.writeByte(' ');
    try types.text.writeFloat(f32, &w, hi);
    try testing.expectEqualStrings("-2.7725928 2.3831449", w.buffered());
    o.deinit();

    try o.open("byte_stream_split_extended.gzip.parquet", fixture("byte_stream_split_extended.gzip.parquet"));
    defer o.deinit();
    var compared: usize = 0;
    for (o.file.columns) |c| {
        const stem = c.name[0 .. std.mem.lastIndexOf(u8, c.name, "_byte_stream_split") orelse continue];
        if (c.kind != .supported) continue;
        var buf: [64]u8 = undefined;
        const plain = try o.readAll(o.column(try std.fmt.bufPrint(&buf, "{s}_plain", .{stem})), 2048);
        const split = try o.readAll(o.column(c.name), 3);
        var ta: [64]u8 = undefined;
        var tb: [64]u8 = undefined;
        for (0..plain.len()) |i| {
            const a = try plain.text(&ta, i);
            const b = try split.text(&tb, i);
            try testing.expectEqual(a == null, b == null);
            if (a) |x| try testing.expectEqualStrings(x, b.?);
        }
        compared += 1;
    }
    // float, double, int32, int64, the decimal and the binary
    // FIXED_LEN_BYTE_ARRAY (step 5.4.1); FLOAT16 is unsupported.
    try testing.expectEqual(6, compared);
}

test "Impala files with dictionary pages" {
    for ([_][]const u8{ fixture("alltypes_plain.parquet"), fixture("alltypes_plain.snappy.parquet"), fixture("alltypes_dictionary.parquet") }, [_][]const i32{
        &.{ 4, 5, 6, 7, 2, 3, 0, 1 },
        &.{ 6, 7 },
        &.{ 0, 1 },
    }) |bytes, ids| {
        var o: Opened = undefined;
        try o.open("alltypes.parquet", bytes);
        defer o.deinit();
        const id = try o.readAll(o.column("id"), 3);
        try testing.expectEqualSlices(i32, ids, id.data.i32);
        const b = try o.readAll(o.column("bool_col"), 2048);
        const d = try o.readAll(o.column("double_col"), 1);
        const l = try o.readAll(o.column("bigint_col"), 2048);
        for (ids, 0..) |v, i| {
            const odd = @mod(v, 2) == 1;
            try testing.expectEqual(@intFromBool(!odd), b.data.boolean[i]);
            try testing.expectEqual(@as(f64, if (odd) 10.1 else 0), d.data.f64[i]);
            try testing.expectEqual(@as(i64, if (odd) 10 else 0), l.data.i64[i]);
        }
    }
}

test "dict-page-offset-zero.parquet" {
    var o: Opened = undefined;
    try o.open("dict-page-offset-zero.parquet", fixture("dict-page-offset-zero.parquet"));
    defer o.deinit();
    const c = try o.readAll(0, 2048);
    try testing.expectEqual(39, c.len());
    for (c.data.i32) |v| try testing.expectEqual(1552, v);
}

test "data page v2 files" {
    var o: Opened = undefined;
    try o.open("datapage_v2.snappy.parquet", fixture("datapage_v2.snappy.parquet"));
    const a = try o.readAll(o.column("a"), 1);
    try testing.expect(!a.valid(3));
    try testing.expectEqualStrings("abc", a.data.string[4].slice());
    const b = try o.readAll(o.column("b"), 2048);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3, 4, 5 }, b.data.i32);
    const c = try o.readAll(o.column("c"), 2);
    try testing.expectEqualSlices(f64, &.{ 2, 3, 4, 5, 2 }, c.data.f64);
    const d = try o.readAll(o.column("d"), 2048);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 0, 1 }, d.data.boolean);
    o.deinit();

    for ([_][]const u8{ fixture("empty_data_pages_v1.parquet"), fixture("empty_data_pages_v2.parquet") }) |bytes| {
        try o.open("empty_data_pages.parquet", bytes);
        defer o.deinit();
        const v = try o.readAll(o.column("int64"), 1);
        try testing.expectEqualSlices(i64, &.{ 1, 2, 3 }, v.data.i64);
    }

    try o.open("page_v2_empty_compressed.parquet", fixture("page_v2_empty_compressed.parquet"));
    defer o.deinit();
    const n = try o.readAll(0, 2048);
    try testing.expectEqual(10, n.len());
    for (0..10) |i| try testing.expect(!n.valid(i));
}

test "Spark decimals, pages of NULLs, an old writer's page metadata" {
    for ([_][]const u8{ fixture("int32_decimal.parquet"), fixture("int64_decimal.parquet"), fixture("fixed_length_decimal.parquet"), fixture("fixed_length_decimal_legacy.parquet") }) |bytes| {
        var o: Opened = undefined;
        try o.open("decimal.parquet", bytes);
        defer o.deinit();
        const v = try o.readAll(0, 5);
        try testing.expectEqual(24, v.len());
        var buf: [64]u8 = undefined;
        var expected: [64]u8 = undefined;
        for (0..24) |i| try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}.00", .{i + 1}), (try v.text(&buf, i)).?);
    }

    var o: Opened = undefined;
    try o.open("int32_with_null_pages.parquet", fixture("int32_with_null_pages.parquet"));
    const v = try o.readAll(0, 100);
    var nulls: usize = 0;
    for (0..v.len()) |i| nulls += @intFromBool(!v.valid(i));
    try testing.expectEqual(275, nulls);
    o.deinit();

    try o.open("nation.dict-malformed.parquet", fixture("nation.dict-malformed.parquet"));
    defer o.deinit();
    const key = try o.readAll(o.column("nation_key"), 2048);
    for (key.data.i32, 0..) |k, i| try testing.expectEqual(@as(i32, @intCast(i)), k);
    const region = try o.readAll(o.column("region_key"), 2048);
    try testing.expectEqual(0, region.data.i32[0]);
    try testing.expectEqual(1, region.data.i32[24]);
}

test "concatenated_gzip_members.parquet: one page of several gzip members" {
    // The column is UINT_64 (SQL-readable with step 5.1), so the page is read
    // here directly: an optional INT64 column, one data page v2, gzip.
    var o: Opened = undefined;
    try o.open("concatenated_gzip_members.parquet", fixture("concatenated_gzip_members.parquet"));
    defer o.deinit();
    const chunk = o.file.row_groups[0].columns[0];
    try testing.expectEqual(metadata.Codec.gzip, chunk.codec);
    const start: usize = @intCast(chunk.data_page_offset);
    var tr: thrift.Reader = .init(o.bytes[start..]);
    const h = try metadata.decodePageHeader(&tr);
    const v2 = h.data_page_v2.?;
    const levels_len: usize = @intCast(v2.definition_levels_byte_length + v2.repetition_levels_byte_length);
    const body = o.bytes[start + tr.pos ..][0..@intCast(h.compressed_page_size)];
    const values = try codec.decompress(testing.allocator, .gzip, body[levels_len..], @as(usize, @intCast(h.uncompressed_page_size)) - levels_len, null);
    defer testing.allocator.free(values);
    try testing.expectEqual(513 * 8, values.len);
    for (0..513) |i| try testing.expectEqual(i + 1, std.mem.readInt(u64, values[i * 8 ..][0..8], .little));
}

/// Opens `bytes` and reads every supported column in steps of `step` into
/// one reused batch; anything but success or `error.Sql` fails the test.
fn readEverything(name: []const u8, bytes: []const u8, step: u32) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const f = file.File.openWhole(a, name, bytes, &d) catch |err| switch (err) {
        error.Sql => return try testing.expectEqual(types.Category.io, d.category),
        else => |e| return e,
    };
    var validity: [2048 / 64]u64 = undefined;
    for (f.columns, 0..) |c, ci| {
        if (c.kind != .supported) continue;
        const out: file.Output = .{
            .validity = &validity,
            .data = switch (c.kind.supported.type.physical()) {
                .boolean => .{ .boolean = try a.alloc(u8, 2048) },
                .i8 => .{ .i8 = try a.alloc(i8, 2048) },
                .i16 => .{ .i16 = try a.alloc(i16, 2048) },
                .i32 => .{ .i32 = try a.alloc(i32, 2048) },
                .i64 => .{ .i64 = try a.alloc(i64, 2048) },
                .i128 => .{ .i128 = try a.alloc(i128, 2048) },
                .f32 => .{ .f32 = try a.alloc(f32, 2048) },
                .f64 => .{ .f64 = try a.alloc(f64, 2048) },
                .string => .{ .string = try a.alloc(StringView, 2048) },
                .none, .interval => continue,
                // Read by readLists into the arena.
                .list, .@"struct" => .{ .boolean = &.{} },
            },
        };
        groups: for (0..f.row_groups.len) |g| {
            var r = file.ColumnReader.initWhole(&f, bytes, ci, g, testing.allocator, &d) catch |err| switch (err) {
                error.Sql => break :groups,
                else => |e| return e,
            };
            defer r.deinit();
            var left: u64 = @intCast(f.row_groups[g].num_rows);
            while (left > 0) {
                const n: u32 = @intCast(@min(step, left));
                @memset(&validity, 0);
                const read: file.Error!void = if (c.kind.supported.list != null) blk: {
                    _ = r.readLists(a, n) catch |err| break :blk err;
                } else r.read(n, out, 0);
                read catch |err| switch (err) {
                    error.Sql => {
                        try testing.expectEqual(types.Category.io, d.category);
                        break :groups;
                    },
                    else => |e| return e,
                };
                r.releaseRetired();
                left -= n;
            }
        }
    }
}

const all_files = [_][]const u8{
    "alltypes_dictionary.parquet",                  "alltypes_plain.parquet",                       "alltypes_plain.snappy.parquet",
    "byte_stream_split.zstd.parquet",               "byte_stream_split_extended.gzip.parquet",      "concatenated_gzip_members.parquet",
    "datapage_v2.snappy.parquet",                   "datapage_v2_empty_datapage.snappy.parquet",    "delta_binary_packed.parquet",
    "delta_byte_array.parquet",                     "delta_encoding_optional_column.parquet",       "delta_encoding_required_column.parquet",
    "delta_length_byte_array.parquet",              "dict-page-offset-zero.parquet",                "empty_data_pages_v1.parquet",
    "empty_data_pages_v2.parquet",                  "fixed_length_decimal.parquet",                 "fixed_length_decimal_legacy.parquet",
    "int32_decimal.parquet",                        "int32_with_null_pages.parquet",                "int64_decimal.parquet",
    "nation.dict-malformed.parquet",                "nulls.snappy.parquet",                         "page_v2_empty_compressed.parquet",
    "rle_boolean_encoding.parquet",                 "bad_data/ARROW-GH-41317.parquet",              "bad_data/ARROW-GH-41321.parquet",
    "bad_data/ARROW-GH-43605.parquet",              "bad_data/ARROW-GH-45185.parquet",              "bad_data/ARROW-GH-47662.parquet",
    "bad_data/ARROW-RS-GH-11261-FLBA-DICT.parquet", "bad_data/ARROW-RS-GH-6229-DICTHEADER.parquet", "bad_data/ARROW-RS-GH-6229-LEVELS.parquet",
    "bad_data/PARQUET-1481.parquet",                "lz4_raw_compressed.parquet",                   "lz4_raw_compressed_larger.parquet",
    "hadoop_lz4_compressed.parquet",                "list_columns.parquet",                         "nested_lists.snappy.parquet",
    "null_list.parquet",                            "old_list_structure.parquet",                   "repeated_primitive_no_list.parquet",
    "repeated_no_annotation.parquet",
};

test "damaged files never end the process" {
    inline for (all_files) |name| {
        for ([_]u32{ 1, 2048 }) |step| try readEverything(name, fixture(name), step);
    }
}

/// The rows of list column `name`, as `file.zig`'s tests render them.
fn listRows(o: *Opened, name: []const u8) ![]const []const u8 {
    const a = o.arena_state.allocator();
    var rows: std.ArrayList([]const u8) = .empty;
    for (0..o.file.row_groups.len) |g| {
        var r = try file.ColumnReader.initWhole(&o.file, o.bytes, o.column(name), g, testing.allocator, &o.d);
        defer r.deinit();
        const n: u32 = @intCast(o.file.row_groups[g].num_rows);
        const lists = try r.readLists(a, n);
        for (0..n) |i| {
            var out: std.Io.Writer.Allocating = .init(a);
            try writeList(&out.writer, lists, 0, @intCast(i));
            try rows.append(a, out.written());
        }
    }
    return rows.items;
}

fn writeList(w: *std.Io.Writer, lists: file.Lists, k: usize, i: u32) !void {
    const level = lists.levels[k];
    if ((level.validity[i / 64] >> @intCast(i % 64)) & 1 == 0) return w.writeAll("NULL");
    try w.writeByte('[');
    for (0..level.sizes[i]) |j| {
        if (j > 0) try w.writeAll(", ");
        const e: u32 = level.offsets[i] + @as(u32, @intCast(j));
        if (k + 1 < lists.levels.len) {
            try writeList(w, lists, k + 1, e);
        } else if ((lists.leaf.validity[e / 64] >> @intCast(e % 64)) & 1 == 0) {
            try w.writeAll("NULL");
        } else switch (lists.leaf.data) {
            .i32 => |x| try w.print("{d}", .{x[e]}),
            .i64 => |x| try w.print("{d}", .{x[e]}),
            .string => |x| try w.writeAll(x[e].slice()),
            else => return error.TestUnexpectedResult,
        }
    }
    try w.writeByte(']');
}

fn expectRows(expected: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expectEqualStrings(e, g);
}

test "list files: values as DuckDB 2.0.1 reads them" {
    var o: Opened = undefined;
    try o.open("list_columns.parquet", fixture("list_columns.parquet"));
    try expectRows(&.{ "[1, 2, 3]", "[NULL, 1]", "[4]" }, try listRows(&o, "int64_list"));
    try expectRows(&.{ "[abc, efg, hij]", "NULL", "[efg, NULL, hij, xyz]" }, try listRows(&o, "utf8_list"));
    o.deinit();
    try o.open("nested_lists.snappy.parquet", fixture("nested_lists.snappy.parquet"));
    try expectRows(&.{ "[[[a, b], [c]], [NULL, [d]]]", "[[[a, b], [c, d]], [NULL, [e]]]", "[[[a, b], [c, d], [e]], [NULL, [f]]]" }, try listRows(&o, "a"));
    o.deinit();
    try o.open("old_list_structure.parquet", fixture("old_list_structure.parquet"));
    try expectRows(&.{"[[1, 2], [3, 4]]"}, try listRows(&o, "a"));
    o.deinit();
    try o.open("repeated_primitive_no_list.parquet", fixture("repeated_primitive_no_list.parquet"));
    try expectRows(&.{ "[0, 1, 2, 3]", "[]", "[4]", "[5, 6, 7, 8]" }, try listRows(&o, "Int32_list"));
    try expectRows(&.{ "[foo, zero, one, two]", "[three]", "[four]", "[five, six, seven, eight]" }, try listRows(&o, "String_list"));
    try testing.expect(o.file.columns[o.column("group_of_lists")].kind == .unsupported);
    o.deinit();
    try o.open("repeated_no_annotation.parquet", fixture("repeated_no_annotation.parquet"));
    defer o.deinit();
    try testing.expectEqualStrings("STRUCT<LIST>", o.file.columns[o.column("phoneNumbers")].kind.unsupported);
}

test "LZ4_RAW files and the deprecated LZ4 codec in Hadoop's framing" {
    var o: Opened = undefined;
    try o.open("lz4_raw_compressed.parquet", fixture("lz4_raw_compressed.parquet"));
    const c0 = try o.readAll(o.column("c0"), 3);
    try testing.expectEqualSlices(i64, &.{ 1593604800, 1593604800, 1593604801, 1593604801 }, c0.data.i64);
    const c1 = try o.readAll(o.column("c1"), 3);
    try testing.expectEqualStrings("abc", c1.data.string[0].slice());
    try testing.expectEqualStrings("def", c1.data.string[3].slice());
    const v11 = try o.readAll(o.column("v11"), 3);
    try testing.expectEqualSlices(f64, &.{ 42.0, 7.7, 42.125, 7.7 }, v11.data.f64);
    o.deinit();
    try o.open("lz4_raw_compressed_larger.parquet", fixture("lz4_raw_compressed_larger.parquet"));
    const a = try o.readAll(o.column("a"), 2048);
    try testing.expectEqual(10000, a.len());
    try testing.expectEqualStrings("c7ce6bef-d5b0-4863-b199-8ea8c7fb117b", a.data.string[0].slice());
    try testing.expectEqualStrings("e8fb9197-cb9f-4118-b67f-fbfa65f61843", a.data.string[1].slice());
    o.deinit();
    try o.open("hadoop_lz4_compressed.parquet", fixture("hadoop_lz4_compressed.parquet"));
    defer o.deinit();
    const h0 = try o.readAll(o.column("c0"), 3);
    try testing.expectEqualSlices(i64, &.{ 1593604800, 1593604800, 1593604801, 1593604801 }, h0.data.i64);
    const h11 = try o.readAll(o.column("v11"), 3);
    try testing.expectEqualSlices(f64, &.{ 42.0, 7.7, 42.125, 7.7 }, h11.data.f64);
}

test "PARQUET-1481.parquet: corrupt schema" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{ .arena = arena_state.allocator() };
    try testing.expectError(error.Sql, file.File.openWhole(arena_state.allocator(), "PARQUET-1481.parquet", fixture("bad_data/PARQUET-1481.parquet"), &d));
    try testing.expectEqual(types.Category.io, d.category);
    try testing.expect(std.mem.indexOf(u8, d.message, "invalid physical type") != null);
}
