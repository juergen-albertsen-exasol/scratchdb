//! Hashing and "not distinct" equality of vector values (design D5 of
//! zig-filters-sorting-limits), shared by `DISTINCT`, long `IN` lists and,
//! later, hash aggregation and joins. Two values are not distinct when both
//! are NULL, or both are equal as `=` compares them: NaN equals NaN, -0.0
//! equals 0.0. Values compared or hashed together have the same type.
const std = @import("std");
const vector = @import("vector.zig");
const Vector = vector.Vector;

const null_hash: u64 = 0x9e37_79b9_7f4a_7c15;

fn slot(v: *const Vector, row: u32) u32 {
    return if (v.constant) 0 else row;
}

fn mix(seed: u64, bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, bytes);
}

/// The hash of the value at `row`, combined with `seed`.
pub fn hashValue(v: *const Vector, row: u32, seed: u64) u64 {
    if (!v.isValid(row)) return mix(seed, std.mem.asBytes(&null_hash));
    const s = slot(v, row);
    return switch (v.data) {
        .none => mix(seed, std.mem.asBytes(&null_hash)),
        .boolean => |d| mix(seed, d[s .. s + 1]),
        .i32 => |d| mix(seed, std.mem.asBytes(&d[s])),
        .i64 => |d| mix(seed, std.mem.asBytes(&d[s])),
        .i128 => |d| mix(seed, std.mem.asBytes(&d[s])),
        .f64 => |d| blk: {
            const x = canonical(d[s]);
            break :blk mix(seed, std.mem.asBytes(&x));
        },
        .string => |d| mix(seed, d[s].slice()),
    };
}

/// One NaN, and 0.0 for both zeros, so that values equal as `=` compares
/// them hash alike.
fn canonical(x: f64) f64 {
    if (std.math.isNan(x)) return std.math.nan(f64);
    if (x == 0) return 0;
    return x;
}

/// The hash of a row over several columns.
pub fn hashRow(columns: []const Vector, row: u32) u64 {
    var h: u64 = 0;
    for (columns) |*c| h = hashValue(c, row, h);
    return h;
}

/// Whether the value at row `i` of `x` and row `j` of `y` are not distinct.
pub fn equalAt(x: *const Vector, i: u32, y: *const Vector, j: u32) bool {
    const xv = x.isValid(i);
    const yv = y.isValid(j);
    if (!xv or !yv) return xv == yv;
    const a = slot(x, i);
    const b = slot(y, j);
    return switch (x.data) {
        .none => true,
        .boolean => |d| d[a] == y.data.boolean[b],
        .i32 => |d| d[a] == y.data.i32[b],
        .i64 => |d| d[a] == y.data.i64[b],
        .i128 => |d| d[a] == y.data.i128[b],
        .f64 => |d| blk: {
            const p = d[a];
            const q = y.data.f64[b];
            break :blk (std.math.isNan(p) and std.math.isNan(q)) or p == q;
        },
        .string => |d| std.mem.eql(u8, d[a].slice(), y.data.string[b].slice()),
    };
}

/// Whether row `i` of `xs` and row `j` of `ys` are not distinct in every
/// column.
pub fn equalRows(xs: []const Vector, i: u32, ys: []const Vector, j: u32) bool {
    for (xs, ys) |*x, *y| {
        if (!equalAt(x, i, y, j)) return false;
    }
    return true;
}

/// The size of an open-addressing table for `n` entries at most half full:
/// a power of two.
pub fn tableSize(n: usize) usize {
    return std.math.ceilPowerOfTwoAssert(usize, @max(16, n * 2));
}

const testing = std.testing;

test "NULLs, NaN and signed zeros are not distinct; hashes agree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const values = [_]?f64{ null, null, std.math.nan(f64), -std.math.nan(f64), 0.0, -0.0, 1.5, 2.5 };
    var v = try Vector.init(a, .double, values.len);
    for (values, 0..) |x, i| try v.set(a, @intCast(i), if (x) |d| .{ .double = d } else .null);
    // Pairs (0,1), (2,3), (4,5) are not distinct; 6 and 7 differ.
    var i: u32 = 0;
    while (i < 6) : (i += 2) {
        try testing.expect(equalAt(&v, i, &v, i + 1));
        try testing.expectEqual(hashValue(&v, i, 7), hashValue(&v, i + 1, 7));
    }
    try testing.expect(!equalAt(&v, 6, &v, 7));
    try testing.expect(!equalAt(&v, 0, &v, 4)); // NULL vs 0.0
    try testing.expect(!equalAt(&v, 2, &v, 6)); // NaN vs 1.5
}

test "strings, integers, decimals, booleans; rows over columns" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s = try Vector.init(a, .varchar, 3);
    try s.set(a, 0, .{ .varchar = "a string longer than twelve" });
    try s.set(a, 1, .{ .varchar = "a string longer than twelve" });
    try s.set(a, 2, .{ .varchar = "short" });
    var n = try Vector.init(a, .bigint, 3);
    try n.set(a, 0, .{ .int = 1 });
    try n.set(a, 1, .{ .int = 2 });
    try n.set(a, 2, .{ .int = 1 });
    try testing.expect(equalAt(&s, 0, &s, 1));
    try testing.expect(!equalAt(&s, 0, &s, 2));
    try testing.expectEqual(hashValue(&s, 0, 0), hashValue(&s, 1, 0));
    const columns = [_]Vector{ s, n };
    try testing.expect(!equalRows(&columns, 0, &columns, 1));
    try testing.expect(hashRow(&columns, 0) != hashRow(&columns, 1));
    var d = try Vector.init(a, @import("../types.zig").sql_type.decimal(30, 2), 2);
    try d.set(a, 0, .{ .decimal = 150 });
    try d.set(a, 1, .{ .decimal = 150 });
    try testing.expect(equalAt(&d, 0, &d, 1));
    var b = try Vector.init(a, .boolean, 2);
    try b.set(a, 0, .{ .boolean = true });
    try b.set(a, 1, .{ .boolean = false });
    try testing.expect(!equalAt(&b, 0, &b, 1));
    // A constant vector compares at any row.
    const c = try Vector.initConstant(a, .bigint, .{ .int = 1 }, 3);
    try testing.expect(equalAt(&c, 2, &n, 0));
    try testing.expectEqual(hashValue(&c, 2, 0), hashValue(&n, 2, 0));
}
