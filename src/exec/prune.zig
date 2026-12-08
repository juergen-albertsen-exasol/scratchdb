//! Row-group and file pruning (design D8 of zig-parquet-file-sets): can the
//! statistics of a row group (or what is known of a whole file) prove that
//! no row satisfies the query's filter? Conservative by construction: every
//! case not listed returns false, so results never change.
//!
//! Handled: `AND` (either side skips), `OR` (both sides skip); a column,
//! possibly under widening casts, compared with a constant (`=`, `<>`, `<`,
//! `<=`, `>`, `>=`, either side); `IS [NOT] NULL`; constants that are false
//! or NULL; any comparison on a column whose values are all NULL; and
//! `IN` lists of constants, which skip when every non-NULL item skips as
//! `=` would. `BETWEEN` arrives as `>= AND <=`; `NOT` forms prune nothing.
//! `DOUBLE` columns skip only for `=`, `<` and `<=`: writers leave NaN out of
//! their statistics, and NaN sorts above every number in PostgreSQL and
//! DuckDB, so bounds do not prove `>`, `>=` or `<>` false.
//! `c LIKE k [ESCAPE k2]` on a `VARCHAR` column skips when no value between
//! the bounds can start with the pattern's literal prefix (design D6 of
//! like-and-string-functions); `NOT LIKE` arrives under `NOT` and `ILIKE`
//! is another function, so neither prunes.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const SqlType = types.SqlType;
const Value = types.Value;

/// What is known of one source column in a row group or file.
pub const ColumnStats = struct {
    /// Bounds in the source column's type.
    min: ?Value = null,
    max: ?Value = null,
    null_count: ?u64 = null,
};

pub const Stats = struct {
    /// Per source column; null where nothing is known.
    columns: []const ?ColumnStats,
    rows: u64,
    /// The statement's zone, for casts between local times and instants.
    tz: types.timezone.Context = .{},
};

/// Whether no row described by `s` can satisfy `filter`. `a` holds
/// converted bounds; reset it between calls.
pub fn canSkip(a: std.mem.Allocator, filter: *const bound.Expr, s: Stats) bool {
    if (s.rows == 0) return true;
    return skip(a, filter, s);
}

fn skip(a: std.mem.Allocator, e: *const bound.Expr, s: Stats) bool {
    switch (e.kind) {
        .constant => |v| return v == .null or (v == .boolean and !v.boolean),
        .logic => |l| {
            if (l.is_and) return skip(a, l.left, s) or skip(a, l.right, s);
            return skip(a, l.left, s) and skip(a, l.right, s);
        },
        .is_null => |x| {
            const col = columnOf(x.operand) orelse return false;
            const st = s.columns[col.index] orelse return false;
            const nulls = st.null_count orelse return false;
            return if (x.negated) nulls == s.rows else nulls == 0;
        },
        .compare => |c| {
            var op = c.op;
            var col_side = c.left;
            var const_side = c.right;
            if (columnOf(c.left) == null) {
                col_side = c.right;
                const_side = c.left;
                op = flip(op);
            }
            const col = columnOf(col_side) orelse return false;
            const k = constantOf(a, const_side, s.tz) orelse return false;
            return skipCompare(a, op, col, k, s);
        },
        .in_list => |l| {
            if (l.negated) return false;
            const col = columnOf(l.operand) orelse return false;
            for (l.items) |item| {
                const k = constantOf(a, item, s.tz) orelse return false;
                if (!skipCompare(a, .eq, col, k, s)) return false;
            }
            return true;
        },
        .call => |c| return c.function == .like and skipLike(a, c.args, s),
        else => return false,
    }
}

/// Whether `column LIKE pattern ESCAPE escape` (constants) is false or
/// NULL for every row.
fn skipLike(a: std.mem.Allocator, args: []const *const bound.Expr, s: Stats) bool {
    const col = columnOf(args[0]) orelse return false;
    if (col.base != .varchar or col.n_casts != 0) return false;
    const p = constantOf(a, args[1], s.tz) orelse return false;
    const e = constantOf(a, args[2], s.tz) orelse return false;
    if (p == .null or e == .null) return true;
    const pattern = types.like.compile(a, p.varchar, e.varchar, false) catch return false;
    const lp = pattern.literalPrefix();
    if (lp.exact) return skipCompare(a, .eq, col, .{ .varchar = lp.prefix }, s);
    if (lp.prefix.len == 0) return false;
    const st = s.columns[col.index] orelse return false;
    if (st.null_count) |n| if (n == s.rows) return true;
    if (st.max) |m| if (m == .varchar and std.mem.order(u8, m.varchar, lp.prefix) == .lt) return true;
    const upper = succ(a, lp.prefix) orelse return false;
    if (st.min) |m| if (m == .varchar and std.mem.order(u8, m.varchar, upper) != .lt) return true;
    return false;
}

/// The smallest string above every string that starts with `prefix`:
/// trailing `0xFF` bytes dropped, the last byte incremented; null when
/// there is none (only `0xFF` bytes).
fn succ(a: std.mem.Allocator, prefix: []const u8) ?[]const u8 {
    var end = prefix.len;
    while (end > 0 and prefix[end - 1] == 0xFF) end -= 1;
    if (end == 0) return null;
    const out = a.dupe(u8, prefix[0..end]) catch return null;
    out[end - 1] += 1;
    return out;
}

/// Whether `column op k` is false or NULL for every row.
fn skipCompare(a: std.mem.Allocator, op: bound.CompareOp, col: ColumnRef, k: Value, s: Stats) bool {
    if (k == .null) return true;
    const st = s.columns[col.index] orelse return false;
    // Every value NULL: no comparison is true.
    if (st.null_count) |n| if (n == s.rows) return true;
    if (col.base.isFloat() and (op == .gt or op == .ge or op == .neq)) return false;
    const min = if (st.min) |m| convertBound(a, m, col, s.tz) else null;
    const max = if (st.max) |m| convertBound(a, m, col, s.tz) else null;
    return switch (op) {
        .eq => (min != null and less(k, min.?)) or (max != null and less(max.?, k)),
        .lt => min != null and !less(min.?, k) and comparable(min.?, k),
        .le => min != null and less(k, min.?),
        .gt => max != null and !less(k, max.?) and comparable(max.?, k),
        .ge => max != null and less(max.?, k),
        .neq => min != null and max != null and equal(min.?, k) and equal(max.?, k),
    };
}

fn flip(op: bound.CompareOp) bound.CompareOp {
    return switch (op) {
        .lt => .gt,
        .le => .ge,
        .gt => .lt,
        .ge => .le,
        .eq, .neq => op,
    };
}

/// A source column under zero or more widening casts.
const ColumnRef = struct {
    index: u32,
    /// The column's own type.
    base: SqlType,
    /// The casts from inside out, as expressions (each one's type is the
    /// target).
    casts: [4]*const bound.Expr = undefined,
    n_casts: usize = 0,
};

fn columnOf(e: *const bound.Expr) ?ColumnRef {
    var casts: [4]*const bound.Expr = undefined;
    var n: usize = 0;
    var cur = e;
    while (cur.kind == .cast) {
        const inner = cur.kind.cast;
        if (n == casts.len or !widening(inner.type, cur.type)) return null;
        casts[n] = cur;
        n += 1;
        cur = inner;
    }
    if (cur.kind != .column) return null;
    var r: ColumnRef = .{ .index = cur.kind.column, .base = cur.type, .n_casts = n };
    // Inside out.
    for (0..n) |i| r.casts[i] = casts[n - 1 - i];
    return r;
}

/// Conversions that keep the order of values (never reverse two values),
/// so bounds convert to bounds: an integer to a wider integer, a decimal
/// or a double; a decimal to a decimal or a double; a `REAL` to a double;
/// a `DATE` to a `TIMESTAMP`.
fn widening(from: SqlType, to: SqlType) bool {
    return switch (from) {
        .tinyint, .smallint, .integer, .bigint => (to.isInteger() and to.asDecimal().?.precision > from.asDecimal().?.precision) or to == .decimal or to == .double,
        .decimal => to == .decimal or to == .double,
        .real => to == .double,
        .date => to == .timestamp,
        else => false,
    };
}

fn convertBound(a: std.mem.Allocator, v: Value, col: ColumnRef, tz: types.timezone.Context) ?Value {
    var cur = v;
    var t = col.base;
    for (col.casts[0..col.n_casts]) |c| {
        cur = types.value.convert(a, cur, t, c.type, tz) catch return null;
        t = c.type;
    }
    return cur;
}

/// A constant, possibly under casts and negations (`-998`), evaluated.
fn constantOf(a: std.mem.Allocator, e: *const bound.Expr, tz: types.timezone.Context) ?Value {
    return switch (e.kind) {
        .constant => |v| v,
        .neg => |inner| switch (constantOf(a, inner, tz) orelse return null) {
            .int => |i| .{ .int = std.math.negate(i) catch return null },
            .decimal => |d| .{ .decimal = -d },
            .double => |d| .{ .double = -d },
            .null => .null,
            else => null,
        },
        .cast => |inner| {
            const v = constantOf(a, inner, tz) orelse return null;
            return types.value.convert(a, v, inner.type, e.type, tz) catch null;
        },
        else => null,
    };
}

fn order(x: Value, y: Value) ?std.math.Order {
    return switch (x) {
        .int => |i| if (y == .int) std.math.order(i, y.int) else null,
        .decimal => |i| if (y == .decimal) std.math.order(i, y.decimal) else null,
        .double => |d| if (y == .double and !std.math.isNan(d) and !std.math.isNan(y.double)) std.math.order(d, y.double) else null,
        .varchar => |s| if (y == .varchar) std.mem.order(u8, s, y.varchar) else null,
        .boolean => |b| if (y == .boolean) std.math.order(@intFromBool(b), @intFromBool(y.boolean)) else null,
        .interval => |i| if (y == .interval) types.interval.compare(i, y.interval) else null,
        .null, .list, .@"struct" => null,
    };
}

fn comparable(x: Value, y: Value) bool {
    return order(x, y) != null;
}

fn less(x: Value, y: Value) bool {
    return order(x, y) == .lt;
}

fn equal(x: Value, y: Value) bool {
    return order(x, y) == .eq;
}

// Tests

const testing = std.testing;

const T = struct {
    var exprs: [64]bound.Expr = undefined;
    var n: usize = 0;

    fn new(e: bound.Expr) *const bound.Expr {
        exprs[n] = e;
        n += 1;
        return &exprs[n - 1];
    }
    fn col(i: u32, t: SqlType) *const bound.Expr {
        return new(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = i } });
    }
    fn k(v: Value, t: SqlType) *const bound.Expr {
        return new(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = v } });
    }
    fn cast(e: *const bound.Expr, t: SqlType) *const bound.Expr {
        return new(.{ .type = t, .span = .{ .start = 0, .end = 0 }, .kind = .{ .cast = e } });
    }
    fn cmp(op: bound.CompareOp, l: *const bound.Expr, r: *const bound.Expr) *const bound.Expr {
        return new(.{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .compare = .{ .op = op, .left = l, .right = r } } });
    }
    fn logic(is_and: bool, l: *const bound.Expr, r: *const bound.Expr) *const bound.Expr {
        return new(.{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .logic = .{ .is_and = is_and, .left = l, .right = r } } });
    }
    fn isNull(e: *const bound.Expr, negated: bool) *const bound.Expr {
        return new(.{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .is_null = .{ .operand = e, .negated = negated } } });
    }
    fn not(e: *const bound.Expr) *const bound.Expr {
        return new(.{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .not = e } });
    }
    fn in(e: *const bound.Expr, items: []const *const bound.Expr, negated: bool) *const bound.Expr {
        return new(.{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .in_list = .{ .operand = e, .items = items, .negated = negated } } });
    }
};

fn expectSkip(expected: bool, e: *const bound.Expr, s: Stats) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(expected, canSkip(arena_state.allocator(), e, s));
}

/// Column 0: BIGINT 10..20, no NULLs, of 100 rows.
const ints: Stats = .{ .columns = &.{.{ .min = .{ .int = 10 }, .max = .{ .int = 20 }, .null_count = 0 }}, .rows = 100 };

test "comparisons with a constant, either side" {
    T.n = 0;
    const n = T.col(0, .bigint);
    const c = struct {
        fn of(i: i64) *const bound.Expr {
            return T.k(.{ .int = i }, .bigint);
        }
    };
    try expectSkip(true, T.cmp(.eq, n, c.of(9)), ints);
    try expectSkip(true, T.cmp(.eq, n, c.of(21)), ints);
    try expectSkip(false, T.cmp(.eq, n, c.of(10)), ints);
    try expectSkip(true, T.cmp(.lt, n, c.of(10)), ints);
    try expectSkip(false, T.cmp(.lt, n, c.of(11)), ints);
    try expectSkip(true, T.cmp(.le, n, c.of(9)), ints);
    try expectSkip(false, T.cmp(.le, n, c.of(10)), ints);
    try expectSkip(true, T.cmp(.gt, n, c.of(20)), ints);
    try expectSkip(false, T.cmp(.gt, n, c.of(19)), ints);
    try expectSkip(true, T.cmp(.ge, n, c.of(21)), ints);
    try expectSkip(false, T.cmp(.ge, n, c.of(20)), ints);
    try expectSkip(false, T.cmp(.neq, n, c.of(10)), ints);
    // 3 > n is n < 3.
    try expectSkip(true, T.cmp(.gt, c.of(3), n), ints);
    try expectSkip(false, T.cmp(.lt, c.of(3), n), ints);
    // <> skips only a chunk of one value.
    const one: Stats = .{ .columns = &.{.{ .min = .{ .int = 5 }, .max = .{ .int = 5 }, .null_count = 0 }}, .rows = 3 };
    try expectSkip(true, T.cmp(.neq, n, c.of(5)), one);
    // Two columns, or no column: no skipping.
    try expectSkip(false, T.cmp(.lt, n, n), ints);
}

test "AND, OR, NOT and other expressions" {
    T.n = 0;
    const n = T.col(0, .bigint);
    const low = T.cmp(.lt, n, T.k(.{ .int = 5 }, .bigint)); // skips
    const mid = T.cmp(.eq, n, T.k(.{ .int = 15 }, .bigint)); // does not
    try expectSkip(true, T.logic(true, low, mid), ints);
    try expectSkip(true, T.logic(true, mid, low), ints);
    try expectSkip(false, T.logic(false, low, mid), ints);
    try expectSkip(true, T.logic(false, low, low), ints);
    try expectSkip(false, T.not(T.cmp(.ge, n, T.k(.{ .int = 5 }, .bigint))), ints);
    // A cast that is not a widening one (BIGINT to VARCHAR) hides the column.
    try expectSkip(false, T.cmp(.eq, T.cast(n, .varchar), T.k(.{ .varchar = "1" }, .varchar)), ints);
}

test "constants: NULL, false, and casts of constants" {
    T.n = 0;
    const n = T.col(0, .bigint);
    try expectSkip(true, T.cmp(.eq, n, T.k(.null, .bigint)), ints);
    try expectSkip(true, T.k(.{ .boolean = false }, .boolean), ints);
    try expectSkip(true, T.k(.null, .boolean), ints);
    try expectSkip(false, T.k(.{ .boolean = true }, .boolean), ints);
    // n = CAST(9 AS BIGINT), written as an INTEGER constant under a cast.
    try expectSkip(true, T.cmp(.eq, n, T.cast(T.k(.{ .int = 9 }, .integer), .bigint)), ints);
    // n = -9, a negated constant.
    try expectSkip(true, T.cmp(.eq, n, T.new(.{ .type = .bigint, .span = .{ .start = 0, .end = 0 }, .kind = .{ .neg = T.k(.{ .int = 9 }, .bigint) } })), ints);
    try expectSkip(false, T.cmp(.gt, n, T.new(.{ .type = .bigint, .span = .{ .start = 0, .end = 0 }, .kind = .{ .neg = T.k(.{ .int = 9 }, .bigint) } })), ints);
    // A constant whose conversion fails: no skipping.
    try expectSkip(false, T.cmp(.eq, n, T.cast(T.k(.{ .varchar = "x" }, .varchar), .bigint)), ints);
}

test "widening casts of the small types and REAL" {
    T.n = 0;
    const t = T.col(0, .smallint);
    try expectSkip(true, T.cmp(.lt, T.cast(t, .bigint), T.k(.{ .int = 5 }, .bigint)), ints);
    try expectSkip(true, T.cmp(.gt, T.cast(T.cast(t, .integer), .bigint), T.k(.{ .int = 25 }, .bigint)), ints);
    try expectSkip(false, T.cmp(.lt, T.cast(t, .bigint), T.k(.{ .int = 15 }, .bigint)), ints);
    // A narrowing cast hides the column.
    try expectSkip(false, T.cmp(.lt, T.cast(t, .tinyint), T.k(.{ .int = 5 }, .tinyint)), ints);
    const r = T.col(0, .real);
    const reals: Stats = .{ .columns = &.{.{ .min = .{ .double = -0.0 }, .max = .{ .double = 0.5 }, .null_count = 0 }}, .rows = 100 };
    try expectSkip(true, T.cmp(.lt, T.cast(r, .double), T.k(.{ .double = -1 }, .double)), reals);
    // -0.0 equals 0.0: nothing below 0.0 does not mean nothing equals it.
    try expectSkip(false, T.cmp(.le, T.cast(r, .double), T.k(.{ .double = 0 }, .double)), reals);
    // Above the max of a float column may be NaN, which the bounds leave out.
    try expectSkip(false, T.cmp(.gt, T.cast(r, .double), T.k(.{ .double = 1 }, .double)), reals);
}

test "widening casts of the column" {
    T.n = 0;
    const n = T.col(0, .integer);
    const dec = types.sql_type.decimal(11, 1);
    // n < 9.5 over 10..20: CAST(n AS DECIMAL(11,1)) bounds 100..200.
    try expectSkip(true, T.cmp(.lt, T.cast(n, dec), T.k(.{ .decimal = 95 }, dec)), ints);
    try expectSkip(false, T.cmp(.lt, T.cast(n, dec), T.k(.{ .decimal = 105 }, dec)), ints);
    try expectSkip(true, T.cmp(.gt, T.cast(T.cast(n, .bigint), .double), T.k(.{ .double = 20.5 }, .double)), ints);
}

test "dates: their own bounds and as timestamps" {
    T.n = 0;
    const d = T.col(0, .date);
    // Days 10..20.
    try expectSkip(true, T.cmp(.lt, d, T.k(.{ .int = 10 }, .date)), ints);
    try expectSkip(false, T.cmp(.le, d, T.k(.{ .int = 10 }, .date)), ints);
    const day = types.datetime.day_us;
    try expectSkip(true, T.cmp(.lt, T.cast(d, .timestamp), T.k(.{ .int = 10 * day }, .timestamp)), ints);
    try expectSkip(false, T.cmp(.lt, T.cast(d, .timestamp), T.k(.{ .int = 10 * day + 1 }, .timestamp)), ints);
    try expectSkip(true, T.cmp(.gt, T.cast(d, .timestamp), T.k(.{ .int = 20 * day }, .timestamp)), ints);
    // TIMESTAMP to DATE drops the time: not a widening.
    const ts = T.col(0, .timestamp);
    try expectSkip(false, T.cmp(.lt, T.cast(ts, .date), T.k(.{ .int = 0 }, .date)), ints);
}

test "IS NULL and IS NOT NULL; all-NULL chunks" {
    T.n = 0;
    const z = T.col(0, .integer);
    const all_null: Stats = .{ .columns = &.{.{ .null_count = 100 }}, .rows = 100 };
    const some_null: Stats = .{ .columns = &.{.{ .min = .{ .int = 1 }, .max = .{ .int = 2 }, .null_count = 3 }}, .rows = 100 };
    try expectSkip(true, T.isNull(z, false), ints);
    try expectSkip(false, T.isNull(z, true), ints);
    try expectSkip(true, T.isNull(z, true), all_null);
    try expectSkip(false, T.isNull(z, false), all_null);
    try expectSkip(false, T.isNull(z, false), some_null);
    try expectSkip(false, T.isNull(z, true), some_null);
    // Without bounds, an all-NULL chunk still fails every comparison.
    try expectSkip(true, T.cmp(.neq, z, T.k(.{ .int = 1 }, .integer)), all_null);
}

test "missing statistics never skip; empty row groups always do" {
    T.n = 0;
    const n = T.col(0, .bigint);
    const unknown: Stats = .{ .columns = &.{null}, .rows = 10 };
    const no_bounds: Stats = .{ .columns = &.{.{ .null_count = 0 }}, .rows = 10 };
    const only_min: Stats = .{ .columns = &.{.{ .min = .{ .int = 10 } }}, .rows = 10 };
    const e = T.cmp(.eq, n, T.k(.{ .int = 1 }, .bigint));
    try expectSkip(false, e, unknown);
    try expectSkip(false, T.isNull(n, false), unknown);
    try expectSkip(false, e, no_bounds);
    try expectSkip(true, e, only_min);
    try expectSkip(false, T.cmp(.gt, n, T.k(.{ .int = 1 }, .bigint)), only_min);
    try expectSkip(true, e, .{ .columns = &.{null}, .rows = 0 });
}

test "doubles: NaN, signed zeros, and the operators NaN would satisfy" {
    T.n = 0;
    const d = T.col(0, .double);
    const zeros: Stats = .{ .columns = &.{.{ .min = .{ .double = -0.0 }, .max = .{ .double = 0.0 }, .null_count = 0 }}, .rows = 2 };
    try expectSkip(false, T.cmp(.eq, d, T.k(.{ .double = 0.0 }, .double)), zeros);
    try expectSkip(false, T.cmp(.eq, d, T.k(.{ .double = -0.0 }, .double)), zeros);
    try expectSkip(true, T.cmp(.lt, d, T.k(.{ .double = 0.0 }, .double)), zeros);
    try expectSkip(false, T.cmp(.le, d, T.k(.{ .double = -0.0 }, .double)), zeros);
    // > and <> could be true for NaN values, which statistics leave out.
    try expectSkip(false, T.cmp(.gt, d, T.k(.{ .double = 5 }, .double)), zeros);
    try expectSkip(false, T.cmp(.ge, d, T.k(.{ .double = 5 }, .double)), zeros);
    try expectSkip(false, T.cmp(.neq, d, T.k(.{ .double = 0 }, .double)), zeros);
    // A NaN constant proves nothing.
    try expectSkip(false, T.cmp(.lt, d, T.k(.{ .double = std.math.nan(f64) }, .double)), zeros);
    try expectSkip(false, T.cmp(.eq, d, T.k(.{ .double = std.math.nan(f64) }, .double)), zeros);
}

test "strings and booleans" {
    T.n = 0;
    const s = T.col(0, .varchar);
    const strings: Stats = .{ .columns = &.{.{ .min = .{ .varchar = "v01000" }, .max = .{ .varchar = "v01999" }, .null_count = 0 }}, .rows = 1000 };
    try expectSkip(true, T.cmp(.lt, s, T.k(.{ .varchar = "v00002" }, .varchar)), strings);
    try expectSkip(false, T.cmp(.lt, s, T.k(.{ .varchar = "v01001" }, .varchar)), strings);
    try expectSkip(true, T.cmp(.eq, s, T.k(.{ .varchar = "w" }, .varchar)), strings);
    const b = T.col(0, .boolean);
    const falses: Stats = .{ .columns = &.{.{ .min = .{ .boolean = false }, .max = .{ .boolean = false }, .null_count = 0 }}, .rows = 10 };
    try expectSkip(true, T.cmp(.eq, b, T.k(.{ .boolean = true }, .boolean)), falses);
    try expectSkip(false, T.cmp(.eq, b, T.k(.{ .boolean = false }, .boolean)), falses);
}

test "LIKE with a literal prefix" {
    T.n = 0;
    const s = T.col(0, .varchar);
    const strings: Stats = .{ .columns = &.{.{ .min = .{ .varchar = "v01000" }, .max = .{ .varchar = "v01999" }, .null_count = 0 }}, .rows = 1000 };
    const like = struct {
        fn of(col: *const bound.Expr, pattern: []const u8, escape: []const u8, f: bound.Function) *const bound.Expr {
            const args = T.new(.{ .type = .varchar, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .{ .varchar = pattern } } });
            const esc = T.k(.{ .varchar = escape }, .varchar);
            const list = struct {
                var items: [16][3]*const bound.Expr = undefined;
                var n: usize = 0;
            };
            list.items[list.n] = .{ col, args, esc };
            list.n += 1;
            return T.new(.{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .call = .{ .function = f, .args = &list.items[list.n - 1] } } });
        }
    };
    try expectSkip(true, like.of(s, "v00%", "\\", .like), strings);
    try expectSkip(true, like.of(s, "v02%", "\\", .like), strings);
    try expectSkip(false, like.of(s, "v01%", "\\", .like), strings);
    try expectSkip(false, like.of(s, "v019%", "\\", .like), strings);
    try expectSkip(true, like.of(s, "v0!_%", "!", .like), strings); // prefix "v0_"
    try expectSkip(true, like.of(s, "v0\\_%", "", .like), strings); // prefix "v0\\", above every "v01..."
    try expectSkip(true, like.of(s, "v00001", "\\", .like), strings); // as =
    try expectSkip(false, like.of(s, "v01001", "\\", .like), strings);
    try expectSkip(false, like.of(s, "_0000%", "\\", .like), strings);
    try expectSkip(false, like.of(s, "%", "\\", .like), strings);
    try expectSkip(false, like.of(s, "v00%", "\\", .ilike), strings);
    try expectSkip(false, T.not(like.of(s, "v02%", "\\", .like)), strings);
    // A pattern ending in its escape character proves nothing.
    try expectSkip(false, like.of(s, "v00\\", "\\", .like), strings);
    // Upper bounds made of 0xFF bytes.
    const high: Stats = .{ .columns = &.{.{ .min = .{ .varchar = "a\xFF\xFF" }, .max = .{ .varchar = "b" }, .null_count = 0 }}, .rows = 10 };
    try expectSkip(false, like.of(s, "a\xFF%", "\\", .like), high);
    try expectSkip(true, like.of(s, "a\xFE%", "\\", .like), high);
    try expectSkip(true, like.of(s, "c%", "\\", .like), high);
}

test "succ" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("abd", succ(a, "abc").?);
    try testing.expectEqualStrings("b", succ(a, "a\xFF\xFF").?);
    try testing.expectEqual(null, succ(a, "\xFF\xFF"));
}

test "IN lists of constants" {
    T.n = 0;
    const n = T.col(0, .bigint);
    const c = struct {
        fn of(i: i64) *const bound.Expr {
            return T.k(.{ .int = i }, .bigint);
        }
    };
    const nul = T.k(.null, .bigint);
    // Over 10..20: every item outside skips; one inside does not.
    try expectSkip(true, T.in(n, &.{ c.of(1), c.of(2) }, false), ints);
    try expectSkip(false, T.in(n, &.{ c.of(1), c.of(15) }, false), ints);
    // NULL items never match: they do not prevent skipping.
    try expectSkip(true, T.in(n, &.{ c.of(1), nul }, false), ints);
    try expectSkip(true, T.in(n, &.{nul}, false), ints);
    // NOT IN, and items that are not constants, never skip.
    try expectSkip(false, T.in(n, &.{ c.of(1), c.of(2) }, true), ints);
    try expectSkip(false, T.in(n, &.{ c.of(1), n }, false), ints);
    // A widened column, and an all-NULL column.
    const z = T.col(0, .integer);
    try expectSkip(true, T.in(T.cast(z, .bigint), &.{c.of(30)}, false), ints);
    try expectSkip(true, T.in(z, &.{T.k(.{ .int = 15 }, .integer)}, false), .{ .columns = &.{.{ .null_count = 5 }}, .rows = 5 });
    // A double column: = skips, NaN constants never do.
    const d = T.col(0, .double);
    const doubles: Stats = .{ .columns = &.{.{ .min = .{ .double = 1 }, .max = .{ .double = 2 }, .null_count = 0 }}, .rows = 10 };
    try expectSkip(true, T.in(d, &.{T.k(.{ .double = 5 }, .double)}, false), doubles);
    try expectSkip(false, T.in(d, &.{T.k(.{ .double = std.math.nan(f64) }, .double)}, false), doubles);
}
