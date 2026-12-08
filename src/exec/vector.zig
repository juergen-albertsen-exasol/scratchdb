//! Vectors and batches (design D4).
//!
//! A vector holds the values of one column for up to `batch_size` rows:
//! a validity bitmap (bit set = value present, 64 rows per word) and the
//! values in the type's physical layout. A constant vector stores one value
//! that stands for every row. Strings are 16-byte views: up to 12 bytes
//! inline, otherwise length, 4-byte prefix and a pointer to bytes owned by
//! the vector's allocator. Lists are Arrow `ListView`s (design D6 of
//! binary-lists-lz4): an offset and a size per row into a child vector of
//! the element type, which grows as rows are set and which gathers of the
//! vector share.
const std = @import("std");
const build_options = @import("build_options");
const types = @import("../types.zig");
const SqlType = types.SqlType;
const Value = types.Value;

pub const batch_size: u32 = build_options.batch_size;

pub const StringView = types.StringView;

pub const Data = union(enum) {
    none,
    boolean: []u8,
    i8: []i8,
    i16: []i16,
    i32: []i32,
    i64: []i64,
    i128: []i128,
    f32: []f32,
    f64: []f64,
    string: []StringView,
    interval: []types.Interval,
    list: List,
    /// One vector per field, each with the struct vector's slots (design
    /// D2 of structs). A NULL struct's fields are NULL.
    @"struct": []Vector,
};

/// A list vector's rows: row `i` (if valid) is the elements
/// `offsets[i] .. offsets[i] + sizes[i]` of `child`.
pub const List = struct {
    offsets: []u32,
    sizes: []u32,
    child: *Child,
};

/// The elements of a list vector: a vector of the element type whose
/// first `used` slots are taken. Appending grows it by doubling, in the
/// allocator of the rows set; old slots stay where they are until that
/// allocator frees them (arenas).
pub const Child = struct {
    vector: Vector,
    used: u32 = 0,

    /// Room for `extra` more elements. More than 2^32 - 1 elements in one
    /// vector fail as running out of memory (`resources`).
    fn reserve(c: *Child, a: std.mem.Allocator, extra: u32) error{OutOfMemory}!void {
        const need = std.math.add(u32, c.used, extra) catch return error.OutOfMemory;
        if (need <= c.vector.len) return;
        const doubled: u64 = @max(@as(u64, c.vector.len) * 2, 16);
        const capacity: u32 = @intCast(@min(@max(doubled, need), std.math.maxInt(u32)));
        c.vector = try c.vector.resized(a, capacity, c.used);
    }
};

fn childElement(ctx: *const anyopaque, index: u32) Value {
    const v: *const Vector = @ptrCast(@alignCast(ctx));
    return v.get(index);
}

/// The child vector a list value points into, when it is a list
/// vector's (so its storage can be read directly), else null.
pub fn listChild(ref: types.value.ListRef) ?*const Vector {
    if (ref.get != childElement) return null;
    return @ptrCast(@alignCast(ref.ctx));
}

/// Row `row` of the field vectors `fields` as a struct value, valid as
/// long as they are (design D2 of structs).
pub fn structValue(fields: []const Vector, row: u32) Value {
    return .{ .@"struct" = .{ .ctx = fields.ptr, .get = structField, .row = row } };
}

/// Field `field` at slot `row` of a struct vector's fields (`ctx` points
/// at the first field vector).
fn structField(ctx: *const anyopaque, field: u32, row: u32) Value {
    const fields: [*]const Vector = @ptrCast(@alignCast(ctx));
    return fields[field].get(row);
}

pub const Vector = struct {
    type: SqlType,
    /// Number of rows; 1 storage slot when `constant`.
    len: u32,
    constant: bool,
    validity: []u64,
    data: Data,

    /// A flat vector with `len` rows, all NULL until set.
    pub fn init(a: std.mem.Allocator, t: SqlType, len: u32) error{OutOfMemory}!Vector {
        return initSlots(a, t, len, len, false);
    }

    /// A vector of `len` rows that all have the value `v`.
    pub fn initConstant(a: std.mem.Allocator, t: SqlType, v: Value, len: u32) error{OutOfMemory}!Vector {
        var vec = try initSlots(a, t, len, 1, true);
        try vec.set(a, 0, v);
        return vec;
    }

    fn initSlots(a: std.mem.Allocator, t: SqlType, len: u32, slots: u32, constant: bool) error{OutOfMemory}!Vector {
        const words = (slots + 63) / 64;
        const validity = try a.alloc(u64, words);
        @memset(validity, 0);
        const data: Data = switch (t.physical()) {
            .none => .none,
            .boolean => .{ .boolean = try a.alloc(u8, slots) },
            .i8 => .{ .i8 = try a.alloc(i8, slots) },
            .i16 => .{ .i16 = try a.alloc(i16, slots) },
            .i32 => .{ .i32 = try a.alloc(i32, slots) },
            .i64 => .{ .i64 = try a.alloc(i64, slots) },
            .i128 => .{ .i128 = try a.alloc(i128, slots) },
            .f32 => .{ .f32 = try a.alloc(f32, slots) },
            .f64 => .{ .f64 = try a.alloc(f64, slots) },
            .string => .{ .string = try a.alloc(StringView, slots) },
            .interval => .{ .interval = try a.alloc(types.Interval, slots) },
            .list => blk: {
                const child = try a.create(Child);
                child.* = .{ .vector = try Vector.init(a, t.elementType(), 0) };
                break :blk .{ .list = .{ .offsets = try a.alloc(u32, slots), .sizes = try a.alloc(u32, slots), .child = child } };
            },
            .@"struct" => blk: {
                const st = t.@"struct";
                const fields = try a.alloc(Vector, st.fields.len);
                for (fields, st.fields) |*f, field| f.* = try initSlots(a, field.type, slots, slots, false);
                break :blk .{ .@"struct" = fields };
            },
        };
        return .{ .type = t, .len = len, .constant = constant, .validity = validity, .data = data };
    }

    /// A copy of the first `keep` slots of a flat vector in one of
    /// `capacity` slots (a list child growing); a list's child is shared.
    fn resized(v: *const Vector, a: std.mem.Allocator, capacity: u32, keep: u32) error{OutOfMemory}!Vector {
        const words = (capacity + 63) / 64;
        const validity = try a.alloc(u64, words);
        @memset(validity, 0);
        const old_words = (keep + 63) / 64;
        @memcpy(validity[0..old_words], v.validity[0..old_words]);
        const data: Data = switch (v.data) {
            .none => .none,
            .list => |l| blk: {
                const offsets = try a.alloc(u32, capacity);
                const sizes = try a.alloc(u32, capacity);
                @memcpy(offsets[0..keep], l.offsets[0..keep]);
                @memcpy(sizes[0..keep], l.sizes[0..keep]);
                break :blk .{ .list = .{ .offsets = offsets, .sizes = sizes, .child = l.child } };
            },
            .@"struct" => |fields| blk: {
                const copy = try a.alloc(Vector, fields.len);
                for (copy, fields) |*c, *f| c.* = try f.resized(a, capacity, keep);
                break :blk .{ .@"struct" = copy };
            },
            inline else => |d, tag| blk: {
                const copy = try a.alloc(std.meta.Elem(@TypeOf(d)), capacity);
                @memcpy(copy[0..keep], d[0..keep]);
                break :blk @unionInit(Data, @tagName(tag), copy);
            },
        };
        return .{ .type = v.type, .len = capacity, .constant = false, .validity = validity, .data = data };
    }

    fn slot(v: *const Vector, row: u32) u32 {
        return if (v.constant) 0 else row;
    }

    pub fn isValid(v: *const Vector, row: u32) bool {
        const s = v.slot(row);
        return (v.validity[s / 64] >> @intCast(s % 64)) & 1 == 1;
    }

    pub fn setValid(v: *Vector, row: u32, valid: bool) void {
        const s = v.slot(row);
        const bit = @as(u64, 1) << @intCast(s % 64);
        if (valid) v.validity[s / 64] |= bit else v.validity[s / 64] &= ~bit;
    }

    /// The value at `row`. Strings point into the vector's storage.
    pub fn get(v: *const Vector, row: u32) Value {
        if (!v.isValid(row)) return .null;
        const s = v.slot(row);
        return switch (v.data) {
            .none => .null,
            .boolean => |d| .{ .boolean = d[s] != 0 },
            .i8 => |d| .{ .int = d[s] },
            .i16 => |d| .{ .int = d[s] },
            .i32 => |d| .{ .int = d[s] },
            .i64 => |d| if (v.type.base() == .decimal) .{ .decimal = d[s] } else .{ .int = d[s] },
            .i128 => |d| .{ .decimal = d[s] },
            .f32 => |d| .{ .double = d[s] },
            .f64 => |d| .{ .double = d[s] },
            .string => |d| .{ .varchar = d[s].slice() },
            .interval => |d| .{ .interval = d[s] },
            .list => |l| .{ .list = .{ .ctx = &l.child.vector, .get = childElement, .offset = l.offsets[s], .len = l.sizes[s] } },
            .@"struct" => |fields| .{ .@"struct" = .{ .ctx = fields.ptr, .get = structField, .row = s } },
        };
    }

    /// Sets `row` to `value` (NULL clears the validity bit). Long strings and
    /// a list's elements are copied into `a`, which must outlive the
    /// vector's use (and must be the allocator of every `set` of a list
    /// vector, whose child it grows). Values are in
    /// the type's range by construction (casts and the scan check), so
    /// narrowing is exact.
    pub fn set(v: *Vector, a: std.mem.Allocator, row: u32, value: Value) error{OutOfMemory}!void {
        const s = v.slot(row);
        if (value == .null) {
            v.setValid(row, false);
            // A NULL struct's fields are NULL (design D2 of structs).
            if (v.data == .@"struct") for (v.data.@"struct") |*f| try f.set(a, s, .null);
            return;
        }
        v.setValid(row, true);
        switch (v.data) {
            .none => v.setValid(row, false),
            .boolean => |d| d[s] = @intFromBool(value.boolean),
            .i8 => |d| d[s] = @intCast(value.int),
            .i16 => |d| d[s] = @intCast(value.int),
            .i32 => |d| d[s] = @intCast(value.int),
            .i64 => |d| d[s] = if (v.type.base() == .decimal) @intCast(value.decimal) else value.int,
            .i128 => |d| d[s] = value.decimal,
            .f32 => |d| d[s] = @floatCast(value.double),
            .f64 => |d| d[s] = value.double,
            .string => |d| {
                const bytes = value.varchar;
                d[s] = StringView.init(if (bytes.len > StringView.max_inline) try a.dupe(u8, bytes) else bytes);
            },
            .interval => |d| d[s] = value.interval,
            .list => |l| {
                const ref = value.list;
                try l.child.reserve(a, ref.len);
                const start = l.child.used;
                // Taken before the elements are set: a nested list appends
                // to its own child, never to this one.
                l.child.used = start + ref.len;
                for (0..ref.len) |i| {
                    const k: u32 = @intCast(i);
                    try l.child.vector.set(a, start + k, ref.element(k));
                }
                l.offsets[s] = start;
                l.sizes[s] = ref.len;
            },
            .@"struct" => |fields| {
                const ref = value.@"struct";
                for (fields, 0..) |*f, i| try f.set(a, s, ref.field(@intCast(i)));
            },
        }
    }
};

/// The elements `offset .. offset + len` of `v` as a list value, valid as
/// long as `v` is.
pub fn listValue(v: *const Vector, offset: u32, len: u32) Value {
    return .{ .list = .{ .ctx = v, .get = childElement, .offset = offset, .len = len } };
}

/// Sets `row` of the list vector `v` to the list of the values at
/// `src_row` of `sources`, in order (list literals, design D1 of
/// list-values); `a` as for `set`.
pub fn setListOf(v: *Vector, a: std.mem.Allocator, row: u32, sources: []const Vector, src_row: u32) error{OutOfMemory}!void {
    const l = v.data.list;
    const len: u32 = @intCast(sources.len);
    try l.child.reserve(a, len);
    const start = l.child.used;
    l.child.used = start + len;
    for (sources, 0..) |*src, k| try l.child.vector.set(a, start + @as(u32, @intCast(k)), src.get(src_row));
    const s = v.slot(row);
    l.offsets[s] = start;
    l.sizes[s] = len;
    v.setValid(row, true);
}

/// Sets `row` of the list vector `v` to the list of `values` (each of
/// the element type), in order; `a` as for `set`.
pub fn setListValues(v: *Vector, a: std.mem.Allocator, row: u32, values: []const Value) error{OutOfMemory}!void {
    const l = v.data.list;
    const len: u32 = @intCast(values.len);
    try l.child.reserve(a, len);
    const start = l.child.used;
    l.child.used = start + len;
    for (values, 0..) |x, k| try l.child.vector.set(a, start + @as(u32, @intCast(k)), x);
    const s = v.slot(row);
    l.offsets[s] = start;
    l.sizes[s] = len;
    v.setValid(row, true);
}

/// `v`, a value of type `t`, copied into `a` so that it outlives the vector
/// it came from: the bytes of a string, the elements of a list (into a
/// one-row vector of `a`).
pub fn ownValue(a: std.mem.Allocator, t: SqlType, v: Value) error{OutOfMemory}!Value {
    switch (v) {
        .varchar => |s| return .{ .varchar = try a.dupe(u8, s) },
        .list, .@"struct" => {
            var one = try Vector.init(a, t, 1);
            try one.set(a, 0, v);
            return one.get(0);
        },
        else => return v,
    }
}

/// The rows an operator works on: all rows `0..count` of the input, or the
/// rows listed in `sel` (indexes into the input).
pub const Rows = struct {
    count: u32,
    sel: ?[]const u16 = null,

    pub fn index(r: Rows, i: u32) u32 {
        return if (r.sel) |s| s[i] else i;
    }
};

pub const Batch = struct {
    /// Number of rows.
    len: u32,
    columns: []Vector,
};

/// What a sink tells its source after a push (design D3 of
/// zig-filters-sorting-limits): go on, or stop because nothing more is
/// needed (a `LIMIT` was reached).
pub const Flow = enum { more, stop };

/// Where a pipeline part pushes its batches. A batch is valid only during
/// the push; sinks copy what they keep.
pub const Sink = struct {
    ctx: *anyopaque,
    push: *const fn (ctx: *anyopaque, batch: *const Batch) error{ Sql, OutOfMemory }!Flow,

    pub fn send(s: Sink, batch: *const Batch) error{ Sql, OutOfMemory }!Flow {
        return s.push(s.ctx, batch);
    }
};

const testing = std.testing;

test "flat vectors with validity" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var v = try Vector.init(a, .bigint, 130);
    try v.set(a, 0, .{ .int = 7 });
    try v.set(a, 129, .{ .int = -1 });
    try testing.expectEqual(Value{ .int = 7 }, v.get(0));
    try testing.expectEqual(Value.null, v.get(1));
    try testing.expectEqual(Value{ .int = -1 }, v.get(129));
    try v.set(a, 0, .null);
    try testing.expectEqual(Value.null, v.get(0));

    var d = try Vector.init(a, types.sql_type.decimal(20, 2), 2);
    try d.set(a, 1, .{ .decimal = 12345 });
    try testing.expectEqual(Value{ .decimal = 12345 }, d.get(1));
    var small = try Vector.init(a, types.sql_type.decimal(5, 2), 1);
    try small.set(a, 0, .{ .decimal = -150 });
    try testing.expectEqual(Value{ .decimal = -150 }, small.get(0));
    try testing.expect(small.data == .i64);

    var s = try Vector.init(a, .varchar, 2);
    var source = "not inline because long".*;
    try s.set(a, 0, .{ .varchar = &source });
    source[0] = 'X'; // the vector owns a copy
    try testing.expectEqualStrings("not inline because long", s.get(0).varchar);

    var t = try Vector.init(a, .tinyint, 2);
    try t.set(a, 0, .{ .int = -128 });
    try t.set(a, 1, .{ .int = 127 });
    try testing.expect(t.data == .i8);
    try testing.expectEqual(Value{ .int = -128 }, t.get(0));
    try testing.expectEqual(Value{ .int = 127 }, t.get(1));
    var sm = try Vector.init(a, .smallint, 1);
    try sm.set(a, 0, .{ .int = -32768 });
    try testing.expect(sm.data == .i16);
    try testing.expectEqual(Value{ .int = -32768 }, sm.get(0));
    var r = try Vector.init(a, .real, 2);
    const f32_1_1: f64 = @as(f32, 1.1);
    try r.set(a, 0, .{ .double = f32_1_1 });
    try r.set(a, 1, .{ .double = std.math.nan(f64) });
    try testing.expect(r.data == .f32);
    try testing.expectEqual(Value{ .double = f32_1_1 }, r.get(0));
    try testing.expect(std.math.isNan(r.get(1).double));

    var iv = try Vector.init(a, .interval, 2);
    try iv.set(a, 1, .{ .interval = .{ .months = 1, .days = -2, .micros = 3 } });
    try testing.expect(iv.data == .interval);
    try testing.expectEqual(Value{ .interval = .{ .months = 1, .days = -2, .micros = 3 } }, iv.get(1));
    try testing.expectEqual(Value.null, iv.get(0));
    var dt = try Vector.init(a, .date, 1);
    try dt.set(a, 0, .{ .int = -719162 });
    try testing.expect(dt.data == .i32);
    try testing.expectEqual(Value{ .int = -719162 }, dt.get(0));

    var n = try Vector.init(a, .null, 3);
    try testing.expectEqual(Value.null, n.get(2));
}

test "constant vectors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try Vector.initConstant(a, .varchar, .{ .varchar = "x" }, 2048);
    try testing.expectEqualStrings("x", c.get(2047).varchar);
    try testing.expectEqual(@as(usize, 1), c.data.string.len);
    const nulls = try Vector.initConstant(a, .bigint, .null, 10);
    try testing.expectEqual(Value.null, nulls.get(9));
}

/// A list vector of `rows` rows from nested arrays, for tests: `null` is a
/// NULL list.
fn testList(a: std.mem.Allocator, t: SqlType, rows: []const ?[]const Value) !Vector {
    var v = try Vector.init(a, t, @intCast(rows.len));
    var source = try Vector.init(a, t.list.*, 64);
    var at: u32 = 0;
    for (rows, 0..) |row, i| {
        const r = row orelse continue;
        for (r, 0..) |x, k| try source.set(a, at + @as(u32, @intCast(k)), x);
        try v.set(a, @intCast(i), .{ .list = .{ .ctx = &source, .get = childElement, .offset = at, .len = @intCast(r.len) } });
        at += @intCast(r.len);
    }
    return v;
}

fn expectListText(expected: []const u8, v: *const Vector, row: u32) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try types.value.writeText(&w, v.get(row), v.type, .utc);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "list vectors: NULL, empty and nested lists, long strings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const int: SqlType = .bigint;
    const ints: SqlType = .{ .list = &int };
    var v = try testList(a, ints, &.{ &.{ .{ .int = 1 }, .null, .{ .int = -3 } }, null, &.{} });
    try expectListText("[1, NULL, -3]", &v, 0);
    try testing.expectEqual(Value.null, v.get(1));
    try expectListText("[]", &v, 2);

    // Copying a row copies its elements (as breakers do with set(get)).
    var copy = try Vector.init(a, ints, 3);
    for (0..3) |i| try copy.set(a, @intCast(i), v.get(@intCast(i)));
    try expectListText("[1, NULL, -3]", &copy, 0);
    try testing.expectEqual(Value.null, copy.get(1));

    // Nested lists, set into a vector whose child grows many times.
    const nested: SqlType = .{ .list = &ints };
    var outer = try Vector.init(a, nested, 100);
    var inner = try Vector.init(a, ints, 2);
    try inner.set(a, 0, v.get(0));
    try inner.set(a, 1, v.get(2));
    const both: Value = .{ .list = .{ .ctx = &inner, .get = childElement, .offset = 0, .len = 2 } };
    for (0..100) |i| try outer.set(a, @intCast(i), both);
    try expectListText("[[1, NULL, -3], []]", &outer, 0);
    try expectListText("[[1, NULL, -3], []]", &outer, 99);
    try testing.expectEqual(@as(u32, 200), outer.data.list.child.used);

    // Strings beyond the inline length are copied, and quoted in text.
    const text: SqlType = .varchar;
    const texts: SqlType = .{ .list = &text };
    var long = "a string longer than twelve bytes".*;
    var s = try testList(a, texts, &.{&.{ .{ .varchar = &long }, .{ .varchar = "it's" } }});
    long[0] = 'X';
    try expectListText("['a string longer than twelve bytes', 'it''s']", &s, 0);

    // A constant NULL list.
    const c = try Vector.initConstant(a, ints, .null, 2048);
    try testing.expectEqual(Value.null, c.get(2047));
}

test "rows with and without selection" {
    const all: Rows = .{ .count = 3 };
    try testing.expectEqual(2, all.index(2));
    const sel = [_]u16{ 0, 5, 9 };
    const some: Rows = .{ .count = 3, .sel = &sel };
    try testing.expectEqual(9, some.index(2));
}
