//! Expression evaluation over batches (design D8).
//!
//! `eval` computes a bound expression for the given rows of an input batch
//! and returns a dense vector with one value per row (or a constant vector).
//! Arithmetic and comparisons run as typed loops; casts and string functions
//! go row by row through the scalar conversions in `types`. `CASE` and
//! `coalesce` evaluate a branch only on the rows that reach it, so a branch
//! that would fail (`x / y` where `y = 0`) does not fail for rows that take
//! another branch. A subquery node asks the statement's runner for its
//! result (`exec/subquery.zig`) only when it has rows to compute, so a
//! subquery that no row needs never runs.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const vector = @import("vector.zig");
const external = @import("external.zig");
const hash = @import("hash.zig");
const sort = @import("sort.zig");
const Vector = vector.Vector;
const Batch = vector.Batch;
const Rows = vector.Rows;
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;
const decimal = types.decimal;

pub const Error = error{ Sql, OutOfMemory };

/// The result of a subquery (design D4 of zig-ctes-subqueries).
pub const SubqueryResult = union(enum) {
    /// A scalar subquery's value (strings owned by the runner).
    value: Value,
    /// Whether an `EXISTS` subquery returned a row.
    exists: bool,
    /// The rows of an `IN` or quantified subquery.
    set: *const SubquerySet,
};

pub const SubquerySet = struct {
    /// The distinct non-NULL values of the one column.
    values: hash.GroupTable,
    /// Whether some row was NULL.
    has_null: bool,
    /// Number of rows.
    rows: u64,
    /// The smallest (row 0) and the largest (row 1) non-NULL value, in
    /// the order of `<`; both NULL when there is none.
    bounds: Vector,
};

/// The results of a correlated subquery so far, per entry (one per
/// distinct parameter tuple; design D6 of zig-correlated-subqueries).
/// Strings are owned by the runner.
pub const Entries = struct {
    /// Rows the subquery returned for the entry.
    rows: std.ArrayList(u64) = .empty,
    /// Scalar: the value (NULL without rows).
    values: std.ArrayList(Value) = .empty,
    /// `IN` and quantified: whether a row was NULL, the number of distinct
    /// non-NULL values, the first of them, the smallest and the largest.
    has_null: std.ArrayList(bool) = .empty,
    distinct: std.ArrayList(u64) = .empty,
    first: std.ArrayList(Value) = .empty,
    min: std.ArrayList(Value) = .empty,
    max: std.ArrayList(Value) = .empty,
    /// `IN` and quantified: the (entry id, value) pairs seen.
    set: ?hash.GroupTable = null,
};

/// Per row: its entry.
pub const Lookup = struct {
    ids: []const u32,
    entries: *const Entries,
};

/// How expressions reach the statement's subqueries: their plans, and
/// their results, run when first asked for. `eval` cannot import the
/// pipeline that runs them, hence the function pointers.
pub const Subqueries = struct {
    list: []const bound.Subquery,
    ctx: *anyopaque,
    result: *const fn (ctx: *anyopaque, index: u32) Error!*const SubqueryResult,
    /// A correlated subquery's entries for `n` rows whose parameter values
    /// are `args`; runs it for the tuples not seen before.
    correlated: *const fn (ctx: *anyopaque, index: u32, args: []const Vector, n: u32, arena: std.mem.Allocator) Error!Lookup,
};

pub const Context = struct {
    /// Allocations for this batch; reset by the caller between batches.
    arena: std.mem.Allocator,
    d: *Diagnostic,
    /// The statement's SQL text, which expression spans point into.
    text: []const u8,
    /// The statement's subqueries; null where a plan has none.
    subqueries: ?Subqueries = null,
    /// The statement's time zone and the zones to look names up in.
    tz: types.timezone.Context = .{},

    fn exprText(ctx: *const Context, e: *const bound.Expr) []const u8 {
        return e.span.text(ctx.text);
    }

    fn divisionByZero(ctx: *const Context, e: *const bound.Expr) Error {
        const a = e.kind.arith;
        return ctx.d.failHint(.execution, "division by zero in {s}", .{ctx.exprText(e)}, "to get NULL instead, write {s} {s} NULLIF({s}, 0)", .{ ctx.exprText(a.left), a.op.symbol(), ctx.exprText(a.right) });
    }

    fn outOfRange(ctx: *const Context, e: *const bound.Expr) Error {
        return ctx.d.fail(.execution, "{s} is out of range: {f} values are from the years 1 to 9999", .{ ctx.exprText(e), e.type });
    }

    fn overflow(ctx: *const Context, e: *const bound.Expr) Error {
        return ctx.d.failHint(.execution, "overflow in {s}: the result does not fit {f}", .{ ctx.exprText(e), e.type }, "CAST an operand to a wider type, e.g. CAST(... AS DECIMAL(38,0))", .{});
    }
};

pub fn eval(ctx: *const Context, e: *const bound.Expr, input: *const Batch, rows: Rows) Error!Vector {
    const n = rows.count;
    switch (e.kind) {
        .constant => |v| return Vector.initConstant(ctx.arena, e.type, v, n),
        .column => |i| return gather(ctx.arena, &input.columns[i], rows),
        .arith => |a| {
            const l = try eval(ctx, a.left, input, rows);
            const r = try eval(ctx, a.right, input, rows);
            return arith(ctx, e, a.op, &l, &r, n);
        },
        .temporal => |t| {
            const l = try eval(ctx, t.left, input, rows);
            const r = try eval(ctx, t.right, input, rows);
            return temporal(ctx, e, t.op, &l, &r, n);
        },
        .compare => |c| {
            const l = try eval(ctx, c.left, input, rows);
            const r = try eval(ctx, c.right, input, rows);
            return compare(ctx, c.op, &l, &r, n);
        },
        .logic => |lg| {
            const l = try eval(ctx, lg.left, input, rows);
            const r = try eval(ctx, lg.right, input, rows);
            var out = try Vector.init(ctx.arena, .boolean, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const lv = l.get(i);
                const rv = r.get(i);
                // SQL three-valued logic: false wins for AND, true wins for OR.
                const decisive = !lg.is_and;
                const result: Value = if ((lv == .boolean and lv.boolean == decisive) or (rv == .boolean and rv.boolean == decisive))
                    .{ .boolean = decisive }
                else if (lv == .null or rv == .null)
                    .null
                else
                    .{ .boolean = !decisive };
                try out.set(ctx.arena, i, result);
            }
            return out;
        },
        .not => |operand| {
            const v = try eval(ctx, operand, input, rows);
            var out = try Vector.init(ctx.arena, .boolean, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const x = v.get(i);
                try out.set(ctx.arena, i, if (x == .null) .null else .{ .boolean = !x.boolean });
            }
            return out;
        },
        .is_null => |isn| {
            const v = try eval(ctx, isn.operand, input, rows);
            var out = try Vector.init(ctx.arena, .boolean, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                try out.set(ctx.arena, i, .{ .boolean = v.isValid(i) == isn.negated });
            }
            return out;
        },
        .neg => |operand| {
            const v = try eval(ctx, operand, input, rows);
            var out = try Vector.init(ctx.arena, e.type, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const x = v.get(i);
                const result: Value = switch (x) {
                    .null => .null,
                    .int => |iv| .{ .int = std.math.negate(iv) catch return ctx.overflow(e) },
                    .decimal => |dv| .{ .decimal = -dv },
                    .double => |dv| .{ .double = -dv },
                    .interval => |iv| .{ .interval = types.interval.negate(iv) catch return ctx.overflow(e) },
                    else => unreachable,
                };
                try out.set(ctx.arena, i, result);
            }
            return out;
        },
        .concat => |c| {
            const l = try eval(ctx, c.left, input, rows);
            const r = try eval(ctx, c.right, input, rows);
            // `VARCHAR`, or `BYTEA` for two binary operands.
            var out = try Vector.init(ctx.arena, e.type, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const lv = l.get(i);
                const rv = r.get(i);
                if (lv == .null or rv == .null) continue;
                const joined = try std.mem.concat(ctx.arena, u8, &.{ lv.varchar, rv.varchar });
                try out.set(ctx.arena, i, .{ .varchar = joined });
            }
            return out;
        },
        .cast => |operand| {
            const v = try eval(ctx, operand, input, rows);
            if (zoneCast(operand.type, e.type)) return castInZone(ctx, e, operand.type, &v, n);
            var out = try Vector.init(ctx.arena, e.type, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const x = v.get(i);
                if (x == .null) continue;
                try out.set(ctx.arena, i, try convertValue(ctx, x, operand.type, e.type));
            }
            return out;
        },
        .case => |c| return caseExpr(ctx, e, c.whens, c.else_result, input, rows),
        .call => |c| return call(ctx, e, c.function, c.args, input, rows),
        .external_call => |c| {
            // Arguments for the given rows only, as dense vectors.
            const args = try ctx.arena.alloc(Vector, c.args.len);
            for (c.args, args) |arg, *v| v.* = try eval(ctx, arg, input, rows);
            return external.call(ctx.arena, ctx.d, c.function, args, n);
        },
        .in_list => |l| return inList(ctx, l.operand, l.items, l.negated, input, rows),
        .aggregate => return ctx.d.fail(.internal, "aggregate {s} outside a grouped query level", .{ctx.exprText(e)}),
        .window => return ctx.d.fail(.internal, "window function {s} outside a window", .{ctx.exprText(e)}),
        .subquery => |s| {
            if (s.params.len > 0) return correlatedSubquery(ctx, e, s.index, s.operand, s.params, input, rows);
            return subquery(ctx, e, s.index, s.operand, input, rows);
        },
        .param => return ctx.d.fail(.internal, "parameter {s} was not decorrelated", .{ctx.exprText(e)}),
    }
}

/// A subquery node: its result for the given rows. Without rows the
/// subquery does not run (design D4 of zig-ctes-subqueries).
fn subquery(ctx: *const Context, e: *const bound.Expr, index: u32, operand: ?*const bound.Expr, input: *const Batch, rows: Rows) Error!Vector {
    const n = rows.count;
    if (n == 0) return Vector.init(ctx.arena, e.type, 0);
    const access = ctx.subqueries orelse return ctx.d.fail(.internal, "subquery {s} has no runner", .{ctx.exprText(e)});
    if (index >= access.list.len) return ctx.d.fail(.internal, "subquery {s} is not in the plan", .{ctx.exprText(e)});
    const result = try access.result(access.ctx, index);
    switch (result.*) {
        .value => |v| return Vector.initConstant(ctx.arena, e.type, v, n),
        .exists => |found| return Vector.initConstant(ctx.arena, .boolean, .{ .boolean = found }, n),
        .set => |set| {
            const o = operand orelse return ctx.d.fail(.internal, "subquery {s} has no operand", .{ctx.exprText(e)});
            const x = try eval(ctx, o, input, rows);
            var out = try Vector.init(ctx.arena, .boolean, n);
            const kind = access.list[index].kind;
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const summary = setSummary(set, kind, &x, i);
                try out.set(ctx.arena, i, decide(kind, &summary, &x, i));
            }
            return out;
        },
    }
}

/// A correlated subquery node (design D6 of zig-correlated-subqueries):
/// its parameters for the given rows, each row's entry from the runner,
/// which runs the subquery for new tuples, and the answer per row.
fn correlatedSubquery(ctx: *const Context, e: *const bound.Expr, index: u32, operand: ?*const bound.Expr, params: []const *const bound.Expr, input: *const Batch, rows: Rows) Error!Vector {
    const n = rows.count;
    if (n == 0) return Vector.init(ctx.arena, e.type, 0);
    const access = ctx.subqueries orelse return ctx.d.fail(.internal, "subquery {s} has no runner", .{ctx.exprText(e)});
    if (index >= access.list.len) return ctx.d.fail(.internal, "subquery {s} is not in the plan", .{ctx.exprText(e)});
    const args = try ctx.arena.alloc(Vector, params.len);
    for (args, params) |*v, p| v.* = try eval(ctx, p, input, rows);
    const look = try access.correlated(access.ctx, index, args, n, ctx.arena);
    const entries = look.entries;
    const kind = access.list[index].kind;
    var out = try Vector.init(ctx.arena, e.type, n);
    switch (kind) {
        .scalar => for (look.ids, 0..) |id, i| try out.set(ctx.arena, @intCast(i), entries.values.items[id]),
        .exists => for (look.ids, 0..) |id, i| try out.set(ctx.arena, @intCast(i), .{ .boolean = entries.rows.items[id] > 0 }),
        .in, .quantified => {
            const o = operand orelse return ctx.d.fail(.internal, "subquery {s} has no operand", .{ctx.exprText(e)});
            const x = try eval(ctx, o, input, rows);
            var id_vector = try Vector.init(ctx.arena, .bigint, n);
            for (look.ids, 0..) |id, i| try id_vector.set(ctx.arena, @intCast(i), .{ .int = id });
            const probe = [_]Vector{ id_vector, x };
            const in_like = asIn(kind) != null;
            for (look.ids, 0..) |id, ii| {
                const i: u32 = @intCast(ii);
                var summary: Summary = .{
                    .rows = entries.rows.items[id],
                    .has_null = entries.has_null.items[id],
                    .distinct = entries.distinct.items[id],
                    .first = entries.first.items[id],
                    .min = entries.min.items[id],
                    .max = entries.max.items[id],
                };
                if (in_like and x.isValid(i)) {
                    if (entries.set) |*set| summary.found = set.find(&probe, i) != null;
                }
                try out.set(ctx.arena, i, decide(kind, &summary, &x, i));
            }
        },
    }
    return out;
}

/// What `decide` needs of a subquery's rows (for one outer row).
pub const Summary = struct {
    rows: u64,
    has_null: bool,
    /// Number of distinct non-NULL values.
    distinct: u64,
    /// Whether the outer value is among them (asked for `IN` forms only).
    found: bool = false,
    /// The first distinct value; the smallest and largest (NULL for none).
    first: Value = .null,
    min: Value = .null,
    max: Value = .null,
};

/// The summary of an uncorrelated subquery's set for row `i` of `x`.
fn setSummary(set: *const SubquerySet, kind: @FieldType(bound.Subquery, "kind"), x: *const Vector, i: u32) Summary {
    var summary: Summary = .{ .rows = set.rows, .has_null = set.has_null, .distinct = set.values.count() };
    if (summary.distinct > 0) {
        const first = set.values.row(0);
        summary.first = first.columns[0].get(first.row);
    }
    summary.min = set.bounds.get(0);
    summary.max = set.bounds.get(1);
    summary.found = asIn(kind) != null and x.isValid(i) and set.values.find(&.{x.*}, i) != null;
    return summary;
}

/// For `IN`, `= ANY`, `NOT IN` and `<> ALL`: whether negated.
fn asIn(kind: @FieldType(bound.Subquery, "kind")) ?bool {
    return switch (kind) {
        .in => |k| k.negated,
        .quantified => |q| if (q.op == .eq and !q.all) false else if (q.op == .neq and q.all) true else null,
        .scalar, .exists => null,
    };
}

/// The order of the non-NULL value at row `i` of `x` and `v` (of the same
/// SQL type), as `<` orders them.
fn orderValue(x: *const Vector, i: u32, v: Value) std.math.Order {
    const k = slot(x, i);
    return switch (x.data) {
        .none => .eq,
        .boolean => |d| std.math.order(@intFromBool(d[k] != 0), @intFromBool(v.boolean)),
        .i8 => |d| std.math.order(@as(i128, d[k]), intOf(v)),
        .i16 => |d| std.math.order(@as(i128, d[k]), intOf(v)),
        .i32 => |d| std.math.order(@as(i128, d[k]), intOf(v)),
        .i64 => |d| std.math.order(@as(i128, d[k]), intOf(v)),
        .i128 => |d| std.math.order(d[k], intOf(v)),
        .f32 => |d| orderDouble(d[k], v.double),
        .f64 => |d| orderDouble(d[k], v.double),
        .string => |d| std.mem.order(u8, d[k].slice(), v.varchar),
        .interval => |d| types.interval.compare(d[k], v.interval),
        .list, .@"struct" => types.value.order(x.type, x.get(i), v),
    };
}

fn intOf(v: Value) i128 {
    return switch (v) {
        .int => |x| x,
        .decimal => |x| x,
        else => 0,
    };
}

/// `x op ANY|ALL (set)` or `x [NOT] IN (set)` for the value at row `i` of
/// `x`, with three-valued logic (the table of design D4).
fn decide(kind: @FieldType(bound.Subquery, "kind"), set: *const Summary, x: *const Vector, i: u32) Value {
    // Over no rows: ANY and IN are false, ALL and NOT IN true.
    if (set.rows == 0) return .{ .boolean = switch (kind) {
        .in => |k| k.negated,
        .quantified => |q| q.all,
        .scalar, .exists => false,
    } };
    if (!x.isValid(i)) return .null;
    // `= ANY` is `IN` and `<> ALL` is `NOT IN` (the binder makes them so).
    if (asIn(kind)) |negated| {
        const found = set.found;
        if (!found and set.has_null) return .null;
        return .{ .boolean = found != negated };
    }
    const q = switch (kind) {
        .quantified => |q| q,
        .in, .scalar, .exists => return .null,
    };
    // ANY: true if some comparison is; ALL: false if some is not. Either
    // way, NULL rows make an undecided result NULL.
    const decisive = !q.all;
    const some: bool = switch (q.op) {
        // `= ALL` and `<> ANY`: decided by a value different from x.
        .eq, .neq => blk: {
            const count = set.distinct;
            if (count == 0) break :blk false;
            break :blk count >= 2 or orderValue(x, i, set.first) != .eq;
        },
        // `< ANY` holds when x < max, `< ALL` fails when not x < min.
        .lt, .le, .gt, .ge => blk: {
            if (set.min == .null) break :blk false;
            const lower = q.op == .lt or q.op == .le;
            const limit = if (lower == q.all) set.min else set.max;
            const holds = orderHolds(q.op, orderValue(x, i, limit));
            break :blk holds != q.all;
        },
    };
    if (some) return .{ .boolean = decisive };
    if (set.has_null or set.distinct == 0) return .null;
    return .{ .boolean = !decisive };
}

/// Lists longer than this, of constants only, are probed through a hash
/// set (design D6).
pub const in_hash_threshold = 16;

/// `x [NOT] IN (items)` with three-valued logic: true if some item equals
/// `x`, else NULL if `x` or some item is NULL, else false.
fn inList(ctx: *const Context, operand: *const bound.Expr, items: []const *const bound.Expr, negated: bool, input: *const Batch, rows: Rows) Error!Vector {
    const n = rows.count;
    const x = try eval(ctx, operand, input, rows);
    var out = try Vector.init(ctx.arena, .boolean, n);
    const all_constant = for (items) |item| {
        if (item.kind != .constant) break false;
    } else true;
    if (all_constant and items.len > in_hash_threshold) {
        try inHashSet(ctx, &x, items, &out, n);
    } else {
        // 0: false so far, 1: NULL so far, 2: true.
        const state = try ctx.arena.alloc(u8, n);
        @memset(state, 0);
        for (items) |item| {
            const v = try eval(ctx, item, input, rows);
            const eq = try compare(ctx, .eq, &x, &v, n);
            for (state, 0..) |*st, ii| {
                const i: u32 = @intCast(ii);
                if (!eq.isValid(i)) {
                    st.* = @max(st.*, 1);
                } else if (eq.data.boolean[i] != 0) st.* = 2;
            }
        }
        for (state, 0..) |st, ii| {
            const i: u32 = @intCast(ii);
            if (st == 1) continue;
            out.setValid(i, true);
            out.data.boolean[i] = @intFromBool(st == 2);
        }
    }
    if (negated) {
        for (0..n) |ii| {
            const i: u32 = @intCast(ii);
            if (out.isValid(i)) out.data.boolean[i] ^= 1;
        }
    }
    return out;
}

/// The hash-set path of `inList` for constant items: the items go into an
/// open-addressing table, built per batch, and each row probes it.
fn inHashSet(ctx: *const Context, x: *const Vector, items: []const *const bound.Expr, out: *Vector, n: u32) Error!void {
    var values = try Vector.init(ctx.arena, x.type, @intCast(items.len));
    var any_null = false;
    for (items, 0..) |item, i| {
        const v = item.kind.constant;
        if (v == .null) any_null = true;
        try values.set(ctx.arena, @intCast(i), v);
    }
    const size = hash.tableSize(items.len);
    const table = try ctx.arena.alloc(u32, size);
    @memset(table, 0);
    for (0..items.len) |ii| {
        const i: u32 = @intCast(ii);
        if (!values.isValid(i)) continue;
        var pos = hash.hashValue(&values, i, 0) & (size - 1);
        while (table[pos] != 0) pos = (pos + 1) & (size - 1);
        table[pos] = i + 1;
    }
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        if (!x.isValid(i)) continue;
        var pos = hash.hashValue(x, i, 0) & (size - 1);
        const found = while (table[pos] != 0) : (pos = (pos + 1) & (size - 1)) {
            if (hash.equalAt(x, i, &values, table[pos] - 1)) break true;
        } else false;
        if (!found and any_null) continue;
        out.setValid(i, true);
        out.data.boolean[i] = @intFromBool(found);
    }
}

/// The rows of `src` as a dense vector: `src` itself when all rows are taken
/// in order, otherwise a copy of the selected rows.
pub fn gather(a: std.mem.Allocator, src: *const Vector, rows: Rows) Error!Vector {
    const sel = rows.sel orelse return src.*;
    if (src.constant) {
        var c = src.*;
        c.len = rows.count;
        return c;
    }
    var out = try Vector.init(a, src.type, rows.count);
    for (sel, 0..) |from, to| {
        const valid = src.isValid(from);
        out.setValid(@intCast(to), valid);
        if (!valid) continue;
        switch (src.data) {
            .none => {},
            // Offsets and sizes into the source's child, which the gathered
            // vector shares (design D6 of binary-lists-lz4).
            .list => |l| {
                out.data.list.child = l.child;
                out.data.list.offsets[to] = l.offsets[from];
                out.data.list.sizes[to] = l.sizes[from];
            },
            // Each field is gathered on its own, below.
            .@"struct" => {},
            // Views may point into the source's storage, which outlives the batch.
            inline else => |d, tag| @field(out.data, @tagName(tag))[to] = d[from],
        }
    }
    if (src.data == .list) out.data.list.child = src.data.list.child;
    if (src.data == .@"struct") {
        for (out.data.@"struct", src.data.@"struct") |*o, *f| o.* = try gather(a, f, rows);
    }
    return out;
}

fn slot(v: *const Vector, i: u32) u32 {
    return if (v.constant) 0 else i;
}

fn decimalAt(v: *const Vector, i: u32) i128 {
    return switch (v.data) {
        .i64 => |d| d[slot(v, i)],
        .i128 => |d| d[slot(v, i)],
        else => unreachable,
    };
}

fn arith(ctx: *const Context, e: *const bound.Expr, op: bound.ArithOp, l: *const Vector, r: *const Vector, n: u32) Error!Vector {
    var out = try Vector.init(ctx.arena, e.type, n);
    switch (e.type) {
        .bigint => {
            const ld = l.data.i64;
            const rd = r.data.i64;
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                if (!l.isValid(i) or !r.isValid(i)) continue;
                const x = ld[slot(l, i)];
                const y = rd[slot(r, i)];
                const result: i64 = switch (op) {
                    .add => std.math.add(i64, x, y) catch return ctx.overflow(e),
                    .sub => std.math.sub(i64, x, y) catch return ctx.overflow(e),
                    .mul => std.math.mul(i64, x, y) catch return ctx.overflow(e),
                    .int_div => blk: {
                        if (y == 0) return ctx.divisionByZero(e);
                        break :blk std.math.divTrunc(i64, x, y) catch return ctx.overflow(e);
                    },
                    .mod => blk: {
                        if (y == 0) return ctx.divisionByZero(e);
                        break :blk if (y == -1) 0 else @rem(x, y);
                    },
                    .div => unreachable,
                };
                out.setValid(i, true);
                out.data.i64[i] = result;
            }
        },
        .double => {
            const ld = l.data.f64;
            const rd = r.data.f64;
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                if (!l.isValid(i) or !r.isValid(i)) continue;
                const x = ld[slot(l, i)];
                const y = rd[slot(r, i)];
                const result: f64 = switch (op) {
                    .add => x + y,
                    .sub => x - y,
                    .mul => x * y,
                    .div => if (y == 0) return ctx.divisionByZero(e) else x / y,
                    .mod => if (y == 0) return ctx.divisionByZero(e) else @rem(x, y),
                    .int_div => unreachable,
                };
                if (std.math.isInf(result) or std.math.isNan(result)) return ctx.overflow(e);
                out.setValid(i, true);
                out.data.f64[i] = result;
            }
        },
        .decimal => |rt| {
            const ls = l.type.decimal.scale;
            const rs = r.type.decimal.scale;
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                if (!l.isValid(i) or !r.isValid(i)) continue;
                const x = decimalAt(l, i);
                const y = decimalAt(r, i);
                const result = switch (op) {
                    .add => decimal.add(x, ls, y, rs, rt),
                    .sub => decimal.sub(x, ls, y, rs, rt),
                    .mul => decimal.mul(x, y, rt),
                    .div => decimal.div(x, ls, y, rs, rt),
                    .mod => decimal.mod(x, ls, y, rs, rt),
                    .int_div => unreachable,
                } catch |err| return switch (err) {
                    error.DivisionByZero => ctx.divisionByZero(e),
                    error.Overflow => ctx.overflow(e),
                };
                out.setValid(i, true);
                switch (out.data) {
                    .i64 => |d| d[i] = @intCast(result),
                    .i128 => |d| d[i] = result,
                    else => unreachable,
                }
            }
        },
        else => unreachable,
    }
    return out;
}

/// Whether `x op y` holds for values ordered `ord`.
fn orderHolds(op: bound.CompareOp, ord: std.math.Order) bool {
    return switch (op) {
        .eq => ord == .eq,
        .neq => ord != .eq,
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        .ge => ord != .lt,
    };
}

fn compare(ctx: *const Context, op: bound.CompareOp, l: *const Vector, r: *const Vector, n: u32) Error!Vector {
    var out = try Vector.init(ctx.arena, .boolean, n);
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        if (!l.isValid(i) or !r.isValid(i)) continue;
        const ord: std.math.Order = switch (l.data) {
            .none => continue,
            .boolean => |d| std.math.order(d[slot(l, i)], r.data.boolean[slot(r, i)]),
            .i8 => |d| std.math.order(d[slot(l, i)], r.data.i8[slot(r, i)]),
            .i16 => |d| std.math.order(d[slot(l, i)], r.data.i16[slot(r, i)]),
            .i32 => |d| std.math.order(d[slot(l, i)], r.data.i32[slot(r, i)]),
            .i64 => |d| std.math.order(d[slot(l, i)], r.data.i64[slot(r, i)]),
            .i128 => |d| std.math.order(d[slot(l, i)], r.data.i128[slot(r, i)]),
            .f32 => |d| orderDouble(d[slot(l, i)], r.data.f32[slot(r, i)]),
            .f64 => |d| orderDouble(d[slot(l, i)], r.data.f64[slot(r, i)]),
            .string => |d| d[slot(l, i)].order(&r.data.string[slot(r, i)]),
            .interval => |d| types.interval.compare(d[slot(l, i)], r.data.interval[slot(r, i)]),
            .list, .@"struct" => types.value.order(l.type, l.get(i), r.get(i)),
        };
        const result = orderHolds(op, ord);
        out.setValid(i, true);
        out.data.boolean[i] = @intFromBool(result);
    }
    return out;
}

/// Orders doubles totally (`types.value.orderDouble`).
pub const orderDouble = types.value.orderDouble;

/// Evaluates `e` on the rows of `rows` listed in `subset` (positions within
/// `rows`) and writes the results into `out` at those positions.
fn evalInto(ctx: *const Context, e: *const bound.Expr, input: *const Batch, rows: Rows, subset: []const u16, out: *Vector) Error!void {
    if (subset.len == 0) return;
    const sel = try ctx.arena.alloc(u16, subset.len);
    for (subset, sel) |pos, *s| s.* = @intCast(rows.index(pos));
    const v = try eval(ctx, e, input, .{ .count = @intCast(subset.len), .sel = sel });
    for (subset, 0..) |pos, j| try out.set(ctx.arena, pos, v.get(@intCast(j)));
}

fn caseExpr(ctx: *const Context, e: *const bound.Expr, whens: []const bound.When, else_result: ?*const bound.Expr, input: *const Batch, rows: Rows) Error!Vector {
    var out = try Vector.init(ctx.arena, e.type, rows.count);
    // Positions (within `rows`) not yet decided by an earlier WHEN.
    var remaining: std.ArrayList(u16) = .empty;
    for (0..rows.count) |i| try remaining.append(ctx.arena, @intCast(i));
    for (whens) |w| {
        if (remaining.items.len == 0) break;
        const sel = try ctx.arena.alloc(u16, remaining.items.len);
        for (remaining.items, sel) |pos, *s| s.* = @intCast(rows.index(pos));
        const cond = try eval(ctx, w.condition, input, .{ .count = @intCast(sel.len), .sel = sel });
        var taken: std.ArrayList(u16) = .empty;
        var rest: std.ArrayList(u16) = .empty;
        for (remaining.items, 0..) |pos, j| {
            const c = cond.get(@intCast(j));
            if (c == .boolean and c.boolean) try taken.append(ctx.arena, pos) else try rest.append(ctx.arena, pos);
        }
        try evalInto(ctx, w.result, input, rows, taken.items, &out);
        remaining = rest;
    }
    if (else_result) |er| try evalInto(ctx, er, input, rows, remaining.items, &out);
    return out;
}

fn call(ctx: *const Context, e: *const bound.Expr, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows) Error!Vector {
    const n = rows.count;
    var out = try Vector.init(ctx.arena, e.type, n);
    switch (f) {
        .upper, .lower => {
            const v = try eval(ctx, args[0], input, rows);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const x = v.get(i);
                if (x == .null) continue;
                const changed = types.case.mapString(ctx.arena, x.varchar, if (f == .upper) .upper else .lower) catch |err| return stringError(ctx, err, @tagName(f));
                try out.set(ctx.arena, i, .{ .varchar = changed });
            }
        },
        .length => {
            const v = try eval(ctx, args[0], input, rows);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const x = v.get(i);
                if (x == .null) continue;
                const count = if (args[0].type == .bytea) x.varchar.len else types.utf8.count(x.varchar);
                try out.set(ctx.arena, i, .{ .int = @intCast(count) });
            }
        },
        .coalesce => {
            var remaining: std.ArrayList(u16) = .empty;
            for (0..n) |i| try remaining.append(ctx.arena, @intCast(i));
            for (args) |arg| {
                if (remaining.items.len == 0) break;
                try evalInto(ctx, arg, input, rows, remaining.items, &out);
                var rest: std.ArrayList(u16) = .empty;
                for (remaining.items) |pos| {
                    if (!out.isValid(pos)) try rest.append(ctx.arena, pos);
                }
                remaining = rest;
            }
        },
        .nullif => {
            const a = try eval(ctx, args[0], input, rows);
            const b = try eval(ctx, args[1], input, rows);
            const eq = try compare(ctx, .eq, &a, &b, n);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const same = eq.get(i);
                try out.set(ctx.arena, i, if (same == .boolean and same.boolean) .null else a.get(i));
            }
        },
        .date_part, .date_trunc, .make_date, .make_time, .make_timestamp, .make_timestamptz, .date_diff, .age, .last_day, .dayname, .monthname, .to_timestamp => try dateTimeCall(ctx, e, f, args, input, rows, &out),
        .make_interval => try makeInterval(ctx, e, args, input, rows, &out),
        .at_time_zone => try atTimeZone(ctx, e, args, input, rows, &out),
        .like, .ilike => try likeCall(ctx, f == .ilike, args, input, rows, &out),
        .regexp_like, .regexp_replace, .regexp_count, .regexp_substr, .regexp_extract, .similar_to => try regexCall(ctx, f, args, input, rows, &out),
        .concat, .concat_ws => try concatCall(ctx, f, args, input, rows, &out),
        .greatest, .least => {
            var current = try eval(ctx, args[0], input, rows);
            const op: bound.CompareOp = if (f == .greatest) .gt else .lt;
            for (args[1..]) |arg| {
                const next = try eval(ctx, arg, input, rows);
                const wins = try compare(ctx, op, &next, &current, n);
                var merged = try Vector.init(ctx.arena, e.type, n);
                for (0..n) |ii| {
                    const i: u32 = @intCast(ii);
                    const w = wins.get(i);
                    const take = !current.isValid(i) or (w == .boolean and w.boolean);
                    try merged.set(ctx.arena, i, if (take) next.get(i) else current.get(i));
                }
                current = merged;
            }
            return current;
        },
        .abs, .sign, .round, .trunc, .ceil, .floor => try roundingCall(ctx, e, f, args, input, rows, &out),
        .list_value, .list_extract, .list_slice, .list_length => try listCall(ctx, f, args, input, rows, &out),
        .list_concat, .list_append, .list_prepend, .list_contains, .list_position, .list_has_any, .list_has_all, .list_distinct, .list_unique, .list_sort, .list_reverse, .flatten, .array_to_string, .string_to_array => try listFunction(ctx, e, f, args, input, rows, &out),
        .list_aggregate => try listAggregate(ctx, e, args, input, rows, &out),
        .struct_pack => {
            const vs = try ctx.arena.alloc(Vector, args.len);
            for (vs, args) |*v, a| v.* = try eval(ctx, a, input, rows);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                try out.set(ctx.arena, i, vector.structValue(vs, i));
            }
        },
        .map_value, .map_from_entries, .map_extract_value, .map_contains, .map_keys, .map_values, .map_entries => try mapCall(ctx, e, f, args, input, rows, &out),
        .vector_distance => try vectorDistance(ctx, e, args, input, rows, &out),
        .struct_extract => {
            const v = try eval(ctx, args[0], input, rows);
            const index: u32 = @intCast(args[1].kind.constant.int);
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                const x = v.get(i);
                if (x == .null) continue;
                try out.set(ctx.arena, i, x.@"struct".field(index));
            }
        },
        .sqrt, .cbrt, .power, .exp, .ln, .log, .log10, .log2, .degrees, .radians, .sin, .cos, .tan, .cot, .asin, .acos, .atan, .atan2 => try doubleCall(ctx, e, f, args, input, rows, &out),
        else => try stringCall(ctx, f, args, input, rows, &out),
    }
    return out;
}

/// `make_interval(years, months, weeks, days, hours, mins, secs)` (design
/// D3 of date-time-library): missing arguments are 0, a NULL one gives
/// NULL; a part that does not fit fails.
fn makeInterval(ctx: *const Context, e: *const bound.Expr, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const vs = try ctx.arena.alloc(Vector, args.len);
    for (vs, args) |*v, a| v.* = try eval(ctx, a, input, rows);
    const dt = types.datetime;
    row: for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        var parts: [7]i128 = @splat(0);
        for (vs, 0..) |*v, k| {
            const x = v.get(i);
            if (x == .null) continue :row;
            parts[k] = if (k == 6) x.decimal else x.int;
        }
        const months = parts[0] * 12 + parts[1];
        const days = parts[2] * 7 + parts[3];
        const micros = parts[4] * dt.hour_us + parts[5] * dt.minute_us + parts[6];
        const iv: types.Interval = .{
            .months = std.math.cast(i32, months) orelse return ctx.overflow(e),
            .days = std.math.cast(i32, days) orelse return ctx.overflow(e),
            .micros = std.math.cast(i64, micros) orelse return ctx.overflow(e),
        };
        try out.set(ctx.arena, i, .{ .interval = iv });
    }
}

/// `abs`, `sign`, `round`, `trunc`, `ceil` and `floor` over `BIGINT`,
/// `DOUBLE` or decimal arguments (design D1 and D2 of math-functions); the
/// result type was chosen by the binder.
fn roundingCall(ctx: *const Context, e: *const bound.Expr, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const x = try eval(ctx, args[0], input, rows);
    const places: ?Vector = if (args.len > 1) try eval(ctx, args[1], input, rows) else null;
    const mode: decimal.RoundMode = switch (f) {
        .trunc => .toward_zero,
        .ceil => .up,
        .floor => .down,
        else => .half_away,
    };
    for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        const v = x.get(i);
        if (v == .null) continue;
        var n: i64 = 0;
        if (places) |*p| n = intAt(p, i) orelse continue;
        const result: Value = switch (args[0].type) {
            .double => .{ .double = switch (f) {
                .abs => @abs(v.double),
                .sign => if (std.math.isNan(v.double)) v.double else if (v.double > 0) 1 else if (v.double < 0) -1 else 0,
                else => roundDouble(v.double, n, mode),
            } },
            .decimal => |d| switch (f) {
                .abs => .{ .decimal = @intCast(@abs(v.decimal)) },
                .sign => .{ .int = @intCast(std.math.sign(v.decimal)) },
                else => .{ .decimal = decimal.roundScaled(v.decimal, d.scale, n, mode, e.type.decimal.scale, e.type.decimal.precision) catch return ctx.overflow(e) },
            },
            else => switch (f) {
                .abs => .{ .int = if (v.int == std.math.minInt(i64)) return ctx.overflow(e) else @intCast(@abs(v.int)) },
                .sign => .{ .int = std.math.sign(v.int) },
                // Integers have no decimal places: only a negative `n` changes them.
                else => .{ .int = if (n >= 0) v.int else blk: {
                    const r = decimal.roundScaled(v.int, 0, n, mode, 0, 19) catch return ctx.overflow(e);
                    break :blk std.math.cast(i64, r) orelse return ctx.overflow(e);
                } },
            },
        };
        try out.set(ctx.arena, i, result);
    }
}

/// `x` rounded by `mode` to `n` decimal places: scaled by 10^n, rounded,
/// scaled back; a value with no digits at that place is returned as it is
/// (design D1 of math-functions).
pub fn roundDouble(x: f64, n: i64, mode: decimal.RoundMode) f64 {
    if (!std.math.isFinite(x)) return x;
    const apply = struct {
        fn f(y: f64, m: decimal.RoundMode) f64 {
            return switch (m) {
                .half_away => @round(y),
                .toward_zero => @trunc(y),
                .up => @ceil(y),
                .down => @floor(y),
            };
        }
    }.f;
    if (n == 0) return apply(x, mode);
    const scale = std.math.pow(f64, 10, @floatFromInt(@min(@abs(n), 400)));
    if (n > 0) {
        const y = x * scale;
        if (!std.math.isFinite(scale) or !std.math.isFinite(y)) return x;
        return apply(y, mode) / scale;
    }
    if (!std.math.isFinite(scale)) return std.math.copysign(@as(f64, 0), x);
    return apply(x / scale, mode) * scale;
}

/// The functions with `DOUBLE` arguments and result (design D3 and D4 of
/// math-functions): with finite arguments, a result that is no real
/// number fails.
fn doubleCall(ctx: *const Context, e: *const bound.Expr, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const fname = calledName(ctx, e);
    const xs = try eval(ctx, args[0], input, rows);
    const ys: ?Vector = if (args.len > 1) try eval(ctx, args[1], input, rows) else null;
    for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        const xv = xs.get(i);
        if (xv == .null) continue;
        var y: f64 = 0;
        if (ys) |*v| {
            const yv = v.get(i);
            if (yv == .null) continue;
            y = yv.double;
        }
        const x = xv.double;
        const finite = std.math.isFinite(x) and std.math.isFinite(y);
        if (finite) try checkDomain(ctx, f, fname, x, y);
        const r: f64 = switch (f) {
            .sqrt => @sqrt(x),
            .cbrt => std.math.cbrt(x),
            .power => std.math.pow(f64, x, y),
            .exp => @exp(x),
            .ln => @log(x),
            .log10 => @log10(x),
            .log2 => @log2(x),
            // `log(base, x)`.
            .log => @log(y) / @log(x),
            .degrees => x * (180.0 / std.math.pi),
            .radians => x * (std.math.pi / 180.0),
            .sin => @sin(x),
            .cos => @cos(x),
            .tan => @tan(x),
            .cot => 1.0 / @tan(x),
            .asin => std.math.asin(x),
            .acos => std.math.acos(x),
            .atan => std.math.atan(x),
            .atan2 => std.math.atan2(x, y),
            else => unreachable, // only the DOUBLE functions come here
        };
        if (finite and !std.math.isFinite(r)) {
            return ctx.d.fail(.execution, "{s}: the result of {s} does not fit DOUBLE", .{ fname, ctx.exprText(e) });
        }
        try out.set(ctx.arena, i, .{ .double = r });
    }
}

/// The function's name as the call spells it (`log`, `pow`), for messages.
fn calledName(ctx: *const Context, e: *const bound.Expr) []const u8 {
    const text = ctx.exprText(e);
    const end = std.mem.indexOfScalar(u8, text, '(') orelse text.len;
    return std.mem.trim(u8, text[0..end], " \t\r\n");
}

/// The arguments for which a `DOUBLE` function has no real result
/// (design D4 of math-functions); `x` and `y` are finite.
fn checkDomain(ctx: *const Context, f: bound.Function, fname: []const u8, x: f64, y: f64) Error!void {
    switch (f) {
        .sqrt => if (x < 0) return ctx.d.fail(.execution, "{s}: cannot take the square root of a negative number", .{fname}),
        .ln, .log10, .log2, .log => {
            // `log(base, x)`: the base first.
            for ([_]f64{ x, y }, 0..) |v, k| {
                if (k == 1 and f != .log) break;
                if (v == 0) return ctx.d.fail(.execution, "{s}: cannot take the logarithm of zero", .{fname});
                if (v < 0) return ctx.d.fail(.execution, "{s}: cannot take the logarithm of a negative number", .{fname});
            }
            if (f == .log and x == 1) return ctx.d.fail(.execution, "{s}: the base must not be 1", .{fname});
        },
        .power => {
            if (x == 0 and y < 0) return ctx.d.fail(.execution, "{s}: zero raised to a negative power is undefined", .{fname});
            if (x < 0 and y != @trunc(y)) return ctx.d.fail(.execution, "{s}: a negative number raised to a non-integer power has no real result", .{fname});
        },
        .asin, .acos => if (x < -1 or x > 1) return ctx.d.fail(.execution, "{s}: the argument must be between -1 and 1", .{fname}),
        else => {},
    }
}

/// An error of a string function as an `execution` failure (design D5 of
/// like-and-string-functions).
fn stringError(ctx: *const Context, err: anyerror, name: []const u8) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLong => ctx.d.fail(.execution, "{s}: the result is too long (more than 1 GiB)", .{name}),
        error.NegativeLength => ctx.d.fail(.execution, "{s}: negative substring length not allowed", .{name}),
        error.FieldPosition => ctx.d.fail(.execution, "{s}: field position must not be zero", .{name}),
        error.TrailingEscape => ctx.d.failHint(.execution, "{s} pattern must not end with the escape character", .{name}, "to match the escape character itself, write it twice", .{}),
        error.LongEscape => ctx.d.fail(.execution, "{s}: ESCAPE must be one character or empty", .{name}),
        else => ctx.d.fail(.internal, "{s}: {s}", .{ name, @errorName(err) }),
    };
}

fn textAt(v: *const Vector, i: u32) ?[]const u8 {
    const x = v.get(i);
    return if (x == .null) null else x.varchar;
}

fn intAt(v: *const Vector, i: u32) ?i64 {
    const x = v.get(i);
    return if (x == .null) null else x.int;
}

/// `like`/`ilike(s, pattern, escape)`: a constant pattern and escape are
/// compiled once per batch, others per row (design D3).
fn likeCall(ctx: *const Context, insensitive: bool, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const name = if (insensitive) "ILIKE" else "LIKE";
    const like = types.like;
    const s = try eval(ctx, args[0], input, rows);
    const p = try eval(ctx, args[1], input, rows);
    const esc = try eval(ctx, args[2], input, rows);
    var fixed: ?like.Pattern = null;
    if (args[1].kind == .constant and args[2].kind == .constant and rows.count > 0) {
        if (textAt(&p, 0)) |pt| if (textAt(&esc, 0)) |et| {
            fixed = like.compile(ctx.arena, pt, et, insensitive) catch |err| return stringError(ctx, err, name);
        };
    }
    for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        const text = textAt(&s, i) orelse continue;
        const pattern = textAt(&p, i) orelse continue;
        const escape = textAt(&esc, i) orelse continue;
        const compiled = fixed orelse like.compile(ctx.arena, pattern, escape, insensitive) catch |err| return stringError(ctx, err, name);
        const subject = if (insensitive) like.lowerString(ctx.arena, text) catch |err| return stringError(ctx, err, name) else text;
        try out.set(ctx.arena, i, .{ .boolean = compiled.matches(subject) });
    }
}

/// The compiled pattern of the previous row (design D5 of
/// regular-expressions): a row with the same pattern and options (flags,
/// or the escape of `SIMILAR TO`) reuses it, so a constant pattern
/// compiles once per batch.
const RegexCache = struct {
    pattern: []const u8 = "",
    options: []const u8 = "",
    valid: bool = false,
    re: types.regex.Regex = undefined,
    matcher: types.regex.Matcher = undefined,

    fn get(c: *RegexCache, ctx: *const Context, f: bound.Function, pattern: []const u8, options: []const u8) Error!*types.regex.Matcher {
        if (c.valid and std.mem.eql(u8, c.pattern, pattern) and std.mem.eql(u8, c.options, options)) return &c.matcher;
        const regex = types.regex;
        const name = regexName(f);
        var flags: regex.Flags = .{};
        var source = pattern;
        if (f == .similar_to) {
            source = regex.similarToRegex(ctx.arena, pattern, options) catch |err| return stringError(ctx, err, name);
        } else for (options) |letter| switch (letter) {
            'i' => flags.insensitive = true,
            'c' => flags.insensitive = false,
            'n', 'm' => flags.newline = true,
            's' => flags.newline = false,
            'g' => if (f != .regexp_replace) return ctx.d.fail(.execution, "{s} does not support the global option", .{name}),
            else => return ctx.d.fail(.execution, "invalid regular expression option: \"{s}\"", .{options[std.mem.indexOfScalar(u8, options, letter).?..][0..1]}),
        };
        var problem: []const u8 = "";
        c.re = regex.compile(ctx.arena, source, flags, &problem) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidPattern => ctx.d.fail(.execution, "invalid regular expression: {s}", .{problem}),
            error.Backreference => ctx.d.failHint(.execution, "invalid regular expression: backreferences (\\1 to \\9) are not supported", .{}, "they would make matching time unbounded", .{}),
            error.TooLarge => ctx.d.failHint(.execution, "invalid regular expression: the pattern is too large", .{}, "at most 10,000 instructions and 1,000 groups and quantifiers", .{}),
        };
        c.matcher = try regex.Matcher.init(ctx.arena, &c.re);
        c.pattern = pattern;
        c.options = options;
        c.valid = true;
        return &c.matcher;
    }
};

fn regexName(f: bound.Function) []const u8 {
    return if (f == .similar_to) "SIMILAR TO" else @tagName(f);
}

/// The regular expression functions and `SIMILAR TO` (design D5, D6 of
/// regular-expressions): NULL when any argument is NULL.
fn regexCall(ctx: *const Context, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const vs = try ctx.arena.alloc(Vector, args.len);
    for (args, vs) |a, *v| v.* = try eval(ctx, a, input, rows);
    const name = regexName(f);
    var cache: RegexCache = .{};
    // Argument positions of the options and the optional numbers.
    const options_at: ?usize = switch (f) {
        .regexp_like, .similar_to => 2,
        .regexp_replace => 3,
        .regexp_count, .regexp_extract => 3,
        .regexp_substr => 4,
        else => unreachable, // only the regex functions come here
    };
    row: for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        for (vs) |*v| if (!v.isValid(i)) continue :row;
        const s = textAt(&vs[0], i).?;
        const pattern = textAt(&vs[1], i).?;
        const options: []const u8 = if (options_at) |k| (if (k < vs.len) textAt(&vs[k], i).? else "") else "";
        const m = try cache.get(ctx, f, pattern, options);
        const result: Value = switch (f) {
            .regexp_like, .similar_to => .{ .boolean = try m.find(s, 0) != null },
            .regexp_replace => blk: {
                const global = std.mem.indexOfScalar(u8, options, 'g') != null;
                break :blk .{ .varchar = try regexReplace(ctx, m, s, textAt(&vs[2], i).?, global) };
            },
            .regexp_count => blk: {
                const start = try regexPosition(ctx, name, "start", if (vs.len > 2) intAt(&vs[2], i).? else 1, 1);
                var count: i64 = 0;
                var pos = types.utf8.offset(s, start - 1);
                while (pos <= s.len) {
                    const caps = try m.find(s, pos) orelse break;
                    count += 1;
                    pos = nextSearch(s, caps) orelse break;
                }
                break :blk .{ .int = count };
            },
            .regexp_substr, .regexp_extract => blk: {
                var start: usize = 1;
                var nth: usize = 1;
                var group: i64 = 0;
                if (f == .regexp_substr) {
                    if (vs.len > 2) start = try regexPosition(ctx, name, "start", intAt(&vs[2], i).?, 1);
                    if (vs.len > 3) nth = try regexPosition(ctx, name, "n", intAt(&vs[3], i).?, 1);
                    if (vs.len > 5) group = intAt(&vs[5], i).?;
                } else if (vs.len > 2) group = intAt(&vs[2], i).?;
                if (group < 0) return ctx.d.fail(.execution, "{s}: group must not be negative, not {d}", .{ name, group });
                var pos = types.utf8.offset(s, start - 1);
                var found: ?[]const usize = null;
                var k: usize = 0;
                while (pos <= s.len) {
                    const caps = try m.find(s, pos) orelse break;
                    k += 1;
                    if (k == nth) {
                        found = caps;
                        break;
                    }
                    pos = nextSearch(s, caps) orelse break;
                }
                const caps = found orelse break :blk .null;
                const g: usize = @intCast(group);
                if (g >= caps.len / 2 or caps[2 * g] == std.math.maxInt(usize)) break :blk .null;
                break :blk .{ .varchar = s[caps[2 * g]..caps[2 * g + 1]] };
            },
            else => unreachable, // only the regex functions come here
        };
        try out.set(ctx.arena, i, result);
    }
}

/// A 1-based position argument: at least `min`, else an `execution` error.
fn regexPosition(ctx: *const Context, name: []const u8, what: []const u8, v: i64, min: i64) Error!usize {
    if (v < min) return ctx.d.fail(.execution, "{s}: invalid value for {s}: {d} (must be at least {d})", .{ name, what, v, min });
    return std.math.cast(usize, v) orelse std.math.maxInt(usize) / 2;
}

/// Where the search after the match `caps` continues: its end, or one
/// character later after an empty match; null at the end of `s`.
fn nextSearch(s: []const u8, caps: []const usize) ?usize {
    if (caps[1] > caps[0]) return caps[1];
    if (caps[1] >= s.len) return null;
    return caps[1] + types.utf8.next(s, caps[1]).len;
}

/// `regexp_replace`: the first match, or every one (`global`), replaced;
/// `\0` and `\&` insert the match, `\1`..`\9` a group, `\\` a backslash.
fn regexReplace(ctx: *const Context, m: *types.regex.Matcher, s: []const u8, replacement: []const u8, global: bool) Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var pos: usize = 0;
    while (pos <= s.len) {
        const caps = try m.find(s, pos) orelse break;
        try buf.appendSlice(ctx.arena, s[copied..caps[0]]);
        var k: usize = 0;
        while (k < replacement.len) : (k += 1) {
            const c = replacement[k];
            if (c != '\\' or k + 1 == replacement.len) {
                try buf.append(ctx.arena, c);
                continue;
            }
            const d = replacement[k + 1];
            const group: ?usize = switch (d) {
                '0'...'9' => d - '0',
                '&' => 0,
                else => null,
            };
            if (group) |g| {
                if (2 * g + 1 < caps.len and caps[2 * g] != std.math.maxInt(usize)) try buf.appendSlice(ctx.arena, s[caps[2 * g]..caps[2 * g + 1]]);
                k += 1;
            } else if (d == '\\') {
                try buf.append(ctx.arena, '\\');
                k += 1;
            } else try buf.append(ctx.arena, c);
        }
        if (buf.items.len > types.utf8.max_len) return stringError(ctx, error.TooLong, "regexp_replace");
        copied = caps[1];
        if (!global) break;
        pos = nextSearch(s, caps) orelse break;
    }
    try buf.appendSlice(ctx.arena, s[copied..]);
    if (buf.items.len > types.utf8.max_len) return stringError(ctx, error.TooLong, "regexp_replace");
    return buf.items;
}

/// `concat(x, ...)` and `concat_ws(sep, x, ...)`: the value texts of the
/// non-NULL arguments, as `||` writes them.
fn concatCall(ctx: *const Context, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const vs = try ctx.arena.alloc(Vector, args.len);
    for (args, vs) |a, *v| v.* = try eval(ctx, a, input, rows);
    const first: usize = if (f == .concat_ws) 1 else 0;
    var buf: std.ArrayList(u8) = .empty;
    for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        const sep: []const u8 = if (f == .concat_ws) textAt(&vs[0], i) orelse continue else "";
        buf = .empty;
        var any = false;
        for (args[first..], vs[first..]) |a, *v| {
            const x = v.get(i);
            if (x == .null) continue;
            const t = if (a.type == .varchar) x.varchar else try types.value.toText(ctx.arena, x, a.type, ctx.tz.zone);
            if (any) try buf.appendSlice(ctx.arena, sep);
            try buf.appendSlice(ctx.arena, t);
            if (buf.items.len > types.utf8.max_len) return stringError(ctx, error.TooLong, @tagName(f));
            any = true;
        }
        try out.set(ctx.arena, i, .{ .varchar = buf.items });
    }
}

/// The string functions with fixed arguments (`VARCHAR` text, `BIGINT`
/// counts): NULL when any argument is NULL.
fn stringCall(ctx: *const Context, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const str = types.strings;
    const vs = try ctx.arena.alloc(Vector, args.len);
    for (args, vs) |a, *v| v.* = try eval(ctx, a, input, rows);
    const a = ctx.arena;
    const name = @tagName(f);
    row: for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        for (vs) |*v| if (!v.isValid(i)) continue :row;
        const result: Value = switch (f) {
            .octet_length => .{ .int = @intCast(textAt(&vs[0], i).?.len) },
            .substring => .{ .varchar = str.substring(textAt(&vs[0], i).?, intAt(&vs[1], i).?, if (vs.len > 2) intAt(&vs[2], i).? else null) catch |err| return stringError(ctx, err, name) },
            .left => .{ .varchar = str.left(textAt(&vs[0], i).?, intAt(&vs[1], i).?) },
            .right => .{ .varchar = str.right(textAt(&vs[0], i).?, intAt(&vs[1], i).?) },
            .overlay => .{ .varchar = str.overlay(a, textAt(&vs[0], i).?, textAt(&vs[1], i).?, intAt(&vs[2], i).?, if (vs.len > 3) intAt(&vs[3], i).? else null) catch |err| return stringError(ctx, err, name) },
            .split_part => .{ .varchar = str.splitPart(textAt(&vs[0], i).?, textAt(&vs[1], i).?, intAt(&vs[2], i).?) catch |err| return stringError(ctx, err, name) },
            .strpos => .{ .int = str.strpos(textAt(&vs[0], i).?, textAt(&vs[1], i).?) },
            .starts_with => .{ .boolean = str.startsWith(textAt(&vs[0], i).?, textAt(&vs[1], i).?) },
            .ends_with => .{ .boolean = str.endsWith(textAt(&vs[0], i).?, textAt(&vs[1], i).?) },
            .contains => .{ .boolean = str.contains(textAt(&vs[0], i).?, textAt(&vs[1], i).?) },
            .btrim, .ltrim, .rtrim => .{ .varchar = str.trim(textAt(&vs[0], i).?, if (vs.len > 1) textAt(&vs[1], i).? else " ", switch (f) {
                .ltrim => .leading,
                .rtrim => .trailing,
                else => .both,
            }) },
            .lpad, .rpad => .{ .varchar = str.pad(a, textAt(&vs[0], i).?, intAt(&vs[1], i).?, if (vs.len > 2) textAt(&vs[2], i).? else " ", f == .lpad) catch |err| return stringError(ctx, err, name) },
            .repeat => .{ .varchar = str.repeat(a, textAt(&vs[0], i).?, intAt(&vs[1], i).?) catch |err| return stringError(ctx, err, name) },
            .replace => .{ .varchar = str.replace(a, textAt(&vs[0], i).?, textAt(&vs[1], i).?, textAt(&vs[2], i).?) catch |err| return stringError(ctx, err, name) },
            .translate => .{ .varchar = str.translate(a, textAt(&vs[0], i).?, textAt(&vs[1], i).?, textAt(&vs[2], i).?) catch |err| return stringError(ctx, err, name) },
            .reverse => .{ .varchar = str.reverse(a, textAt(&vs[0], i).?) catch |err| return stringError(ctx, err, name) },
            .initcap => .{ .varchar = str.initcap(a, textAt(&vs[0], i).?) catch |err| return stringError(ctx, err, name) },
            .ascii => .{ .int = str.ascii(textAt(&vs[0], i).?) },
            .chr => blk: {
                const n = intAt(&vs[0], i).?;
                break :blk .{ .varchar = str.chr(a, n) catch |err| switch (err) {
                    error.InvalidCodePoint => return ctx.d.fail(.execution, "chr: {d} is not a valid character code (1 to 1114111, not a surrogate)", .{n}),
                    else => return stringError(ctx, err, name),
                } };
            },
            else => return ctx.d.fail(.internal, "function {s} has no evaluation", .{name}),
        };
        try out.set(a, i, result);
    }
}

/// Whether a cast converts between local times and instants: done per
/// row with a zone cursor instead of `value.convert` (design D6 of
/// time-zones).
fn zoneCast(from: SqlType, to: SqlType) bool {
    return switch (from) {
        .timestamptz => to == .date or to == .timestamp or to == .time,
        .date, .timestamp => to == .timestamptz,
        else => false,
    };
}

/// Casts between `TIMESTAMP WITH TIME ZONE` and `DATE`, `TIMESTAMP` or
/// `TIME` in the statement's zone.
/// `x` (non-NULL, of type `from`) converted to `to` as `CAST` does; a list
/// type is built element by element into a fresh vector of the arena
/// (design D4 of list-values).
fn convertValue(ctx: *const Context, x: Value, from: SqlType, to: SqlType) Error!Value {
    if (to.isListLike() and !from.eql(to)) return convertToList(ctx, x, from, to);
    if (to == .@"struct" and !from.eql(to)) return convertToStruct(ctx, x, from, to);
    if (to == .map and !from.eql(to)) return convertToMap(ctx, x, from, to);
    return types.value.convert(ctx.arena, x, from, to, ctx.tz) catch |err| castError(ctx, err, x, from, to);
}

fn castError(ctx: *const Context, err: types.value.Error, x: Value, from: SqlType, to: SqlType) Error {
    const shown = try types.value.toText(ctx.arena, x, from, ctx.tz.zone);
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.OutOfRange => ctx.d.fail(.type, "{s} is out of range for {f}", .{ shown, to }),
        error.InvalidText => ctx.d.fail(.type, "'{s}' is not a valid {f}", .{ shown, to }),
        error.TimeZone => ctx.d.failHint(.type, "'{s}' has a time zone, which {f} does not take", .{ shown, to }, "for text with a time zone, use TIMESTAMPTZ (TIMESTAMP WITH TIME ZONE)", .{}),
    };
}

/// A list or array (of another type) or list text as a list or array of
/// type `to`; an array takes only values of its size (design D3 of
/// fixed-size-arrays).
fn convertToList(ctx: *const Context, x: Value, from: SqlType, to: SqlType) Error!Value {
    const element = to.elementType();
    const child = try ctx.arena.create(Vector);
    if (from == .varchar) {
        const parts = types.text.splitList(ctx.arena, x.varchar) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidText => castError(ctx, error.InvalidText, x, from, to),
        };
        if (to == .array and parts.len != to.array.size) return lengthError(ctx, parts.len, to);
        child.* = try Vector.init(ctx.arena, element, @intCast(parts.len));
        for (parts, 0..) |part, k| switch (part) {
            .null => {},
            .text => |t| try child.set(ctx.arena, @intCast(k), try convertValue(ctx, .{ .varchar = t }, .varchar, element)),
        };
        return vector.listValue(child, 0, @intCast(parts.len));
    }
    if (!from.isListLike()) return castError(ctx, error.InvalidText, x, from, to);
    const l = x.list;
    if (to == .array and l.len != to.array.size) return lengthError(ctx, l.len, to);
    child.* = try Vector.init(ctx.arena, element, l.len);
    for (0..l.len) |k| {
        const ev = l.element(@intCast(k));
        if (ev == .null) continue;
        try child.set(ctx.arena, @intCast(k), try convertValue(ctx, ev, from.elementType(), element));
    }
    return vector.listValue(child, 0, l.len);
}

fn lengthError(ctx: *const Context, len: usize, to: SqlType) Error {
    return ctx.d.failHint(.type, "a list of {d} element{s} cannot be cast to {f}", .{ len, if (len == 1) "" else "s", to }, "{f} holds exactly {d}", .{ to, to.array.size });
}

/// A struct (of another struct type with the same field names, matched
/// by name) or struct text as a struct of type `to` (design D5 of
/// structs).
fn convertToStruct(ctx: *const Context, x: Value, from: SqlType, to: SqlType) Error!Value {
    const st = to.@"struct";
    const fields = try ctx.arena.alloc(Vector, st.fields.len);
    for (fields, st.fields) |*v, f| v.* = try Vector.init(ctx.arena, f.type, 1);
    if (from == .varchar) {
        const texts = types.value.structFields(ctx.arena, x.varchar, st, ctx.tz) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => castError(ctx, error.InvalidText, x, from, to),
        };
        for (fields, st.fields, texts) |*v, f, t| {
            if (t) |s| try v.set(ctx.arena, 0, try convertValue(ctx, .{ .varchar = s }, .varchar, f.type));
        }
        return vector.structValue(fields, 0);
    }
    if (from != .@"struct") return castError(ctx, error.InvalidText, x, from, to);
    const source = from.@"struct";
    for (fields, st.fields) |*v, f| {
        const k = source.find(f.name) orelse return castError(ctx, error.InvalidText, x, from, to);
        const fv = x.@"struct".field(@intCast(k));
        if (fv == .null) continue;
        try v.set(ctx.arena, 0, try convertValue(ctx, fv, source.fields[k].type, f.type));
    }
    return vector.structValue(fields, 0);
}

/// The distance functions (design D6 of fixed-size-arrays), row by row
/// over arrays of one size whose elements are `REAL` or `DOUBLE`; sums in
/// `DOUBLE`. A NULL element fails.
fn vectorDistance(ctx: *const Context, e: *const bound.Expr, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const metric: bound.VectorMetric = @fromBackingInt(@intCast(e.kind.call.option));
    const a = try eval(ctx, args[0], input, rows);
    const b = try eval(ctx, args[1], input, rows);
    const name = switch (metric) {
        .distance => "array_distance",
        .inner_product => "array_inner_product",
        .negative_inner_product => "array_negative_inner_product",
        .cosine_similarity => "array_cosine_similarity",
        .cosine_distance => "array_cosine_distance",
    };
    for (0..rows.count) |ii| {
        const i: u32 = @intCast(ii);
        const x = a.get(i);
        const y = b.get(i);
        if (x == .null or y == .null) continue;
        if (x.list.len != y.list.len) return ctx.d.fail(.execution, "function {s} needs arrays of one size, not {d} and {d} elements", .{ name, x.list.len, y.list.len });
        const s = try vectorSums(ctx, name, x.list, y.list);
        const r: f64 = switch (metric) {
            .distance => @sqrt(s.dd),
            .inner_product => s.xy,
            .negative_inner_product => -s.xy,
            .cosine_similarity => s.xy / @sqrt(s.xx * s.yy),
            .cosine_distance => 1.0 - s.xy / @sqrt(s.xx * s.yy),
        };
        try out.set(ctx.arena, i, .{ .double = r });
    }
}

const VectorSums = struct { xy: f64 = 0, xx: f64 = 0, yy: f64 = 0, dd: f64 = 0 };

/// The sums of products and squared differences of two arrays: straight
/// from the child vectors' `f32`/`f64` storage when the values point
/// into list vectors, else element by element.
fn vectorSums(ctx: *const Context, name: []const u8, x: types.value.ListRef, y: types.value.ListRef) Error!VectorSums {
    const cx = vector.listChild(x);
    const cy = vector.listChild(y);
    if (cx != null and cy != null and !cx.?.constant and !cy.?.constant) {
        try checkNoNulls(ctx, name, cx.?, x.offset, x.len);
        try checkNoNulls(ctx, name, cy.?, y.offset, y.len);
        switch (cx.?.data) {
            .f32 => |dx| switch (cy.?.data) {
                .f32 => |dy| return sumsOf(f32, dx[x.offset..][0..x.len], dy[y.offset..][0..y.len]),
                else => {},
            },
            .f64 => |dx| switch (cy.?.data) {
                .f64 => |dy| return sumsOf(f64, dx[x.offset..][0..x.len], dy[y.offset..][0..y.len]),
                else => {},
            },
            else => {},
        }
    }
    var s: VectorSums = .{};
    for (0..x.len) |k| {
        const p = x.element(@intCast(k));
        const q = y.element(@intCast(k));
        if (p == .null or q == .null) return nullElement(ctx, name);
        s.xy += p.double * q.double;
        s.xx += p.double * p.double;
        s.yy += q.double * q.double;
        s.dd += (p.double - q.double) * (p.double - q.double);
    }
    return s;
}

fn checkNoNulls(ctx: *const Context, name: []const u8, v: *const Vector, offset: u32, len: u32) Error!void {
    for (offset..offset + len) |k| if (!v.isValid(@intCast(k))) return nullElement(ctx, name);
}

fn nullElement(ctx: *const Context, name: []const u8) Error {
    return ctx.d.fail(.execution, "function {s} cannot take an array with NULL elements", .{name});
}

/// `VectorSums` over two slices of equal length, eight elements at a
/// time, in `f64`.
fn sumsOf(comptime T: type, x: []const T, y: []const T) VectorSums {
    const lanes = 8;
    const V = @Vector(lanes, f64);
    var xy: V = @splat(0);
    var xx: V = @splat(0);
    var yy: V = @splat(0);
    var dd: V = @splat(0);
    var k: usize = 0;
    while (k + lanes <= x.len) : (k += lanes) {
        const xs: @Vector(lanes, T) = x[k..][0..lanes].*;
        const ys: @Vector(lanes, T) = y[k..][0..lanes].*;
        const p: V = if (T == f64) xs else @floatCast(xs);
        const q: V = if (T == f64) ys else @floatCast(ys);
        xy += p * q;
        xx += p * p;
        yy += q * q;
        dd += (p - q) * (p - q);
    }
    var s: VectorSums = .{ .xy = @reduce(.Add, xy), .xx = @reduce(.Add, xx), .yy = @reduce(.Add, yy), .dd = @reduce(.Add, dd) };
    while (k < x.len) : (k += 1) {
        const p: f64 = x[k];
        const q: f64 = y[k];
        s.xy += p * q;
        s.xx += p * p;
        s.yy += q * q;
        s.dd += (p - q) * (p - q);
    }
    return s;
}

/// A map of type `t` from its keys and values (equally many), in their
/// order: a NULL or repeated key is an `execution` error (design D3 of
/// maps).
fn buildMap(ctx: *const Context, t: SqlType, keys: []const Value, values: []const Value) Error!Value {
    const m = t.map;
    const n: u32 = @intCast(keys.len);
    for (keys) |k| if (k == .null) return ctx.d.fail(.execution, "map keys cannot be NULL", .{});
    if (n > 1) {
        const idx = try ctx.arena.alloc(u32, n);
        for (idx, 0..) |*x, k| x.* = @intCast(k);
        const Sort = struct {
            t: SqlType,
            v: []const Value,
            fn less(c: @This(), x: u32, y: u32) bool {
                return types.value.order(c.t, c.v[x], c.v[y]) == .lt;
            }
        };
        std.mem.sort(u32, idx, Sort{ .t = m.key, .v = keys }, Sort.less);
        for (idx[1..], idx[0 .. n - 1]) |x, y| {
            if (types.value.order(m.key, keys[x], keys[y]) == .eq) {
                const shown = try types.value.toText(ctx.arena, keys[x], m.key, ctx.tz.zone);
                return ctx.d.fail(.execution, "map keys must be unique: {s} appears twice", .{shown});
            }
        }
    }
    const child = try ctx.arena.create(Vector);
    child.* = try Vector.init(ctx.arena, m.entry, n);
    const fields = child.data.@"struct";
    for (keys, values, 0..) |k, v, j| {
        const at: u32 = @intCast(j);
        child.setValid(at, true);
        try fields[0].set(ctx.arena, at, k);
        try fields[1].set(ctx.arena, at, v);
    }
    return vector.listValue(child, 0, n);
}

/// The entry of `key` (non-NULL, of the map's key type) in the map `l`.
fn mapFind(t: *const types.sql_type.MapType, l: types.value.ListRef, key: Value) ?types.value.StructRef {
    for (0..l.len) |k| {
        const entry = l.element(@intCast(k)).@"struct";
        if (types.value.order(t.key, entry.field(0), key) == .eq) return entry;
    }
    return null;
}

/// The map functions (design D3 and D5 of maps), row by row.
fn mapCall(ctx: *const Context, e: *const bound.Expr, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const a = ctx.arena;
    const n = rows.count;
    const vs = try a.alloc(Vector, args.len);
    for (vs, args) |*v, arg| v.* = try eval(ctx, arg, input, rows);
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        switch (f) {
            .map_value => {
                if (vs.len == 0) {
                    try out.set(a, i, try buildMap(ctx, e.type, &.{}, &.{}));
                    continue;
                }
                const k = vs[0].get(i);
                const v = vs[1].get(i);
                if (k == .null or v == .null) continue;
                if (k.list.len != v.list.len) {
                    return ctx.d.fail(.execution, "function map needs as many keys as values, not {d} keys and {d} values", .{ k.list.len, v.list.len });
                }
                try out.set(a, i, try buildMap(ctx, e.type, try elementsOf(a, k.list), try elementsOf(a, v.list)));
            },
            .map_from_entries => {
                const l = vs[0].get(i);
                if (l == .null) continue;
                const keys = try a.alloc(Value, l.list.len);
                const values = try a.alloc(Value, l.list.len);
                for (keys, values, 0..) |*k, *v, j| {
                    const entry = l.list.element(@intCast(j));
                    if (entry == .null) return ctx.d.fail(.execution, "map entries cannot be NULL", .{});
                    k.* = entry.@"struct".field(0);
                    v.* = entry.@"struct".field(1);
                }
                try out.set(a, i, try buildMap(ctx, e.type, keys, values));
            },
            .map_extract_value, .map_contains => {
                const l = vs[0].get(i);
                const key = vs[1].get(i);
                if (l == .null or key == .null) continue;
                const found = mapFind(args[0].type.map, l.list, key);
                if (f == .map_contains) {
                    try out.set(a, i, .{ .boolean = found != null });
                } else if (found) |entry| try out.set(a, i, entry.field(1));
            },
            .map_keys, .map_values => {
                const l = vs[0].get(i);
                if (l == .null) continue;
                const field: u32 = if (f == .map_keys) 0 else 1;
                const values = try a.alloc(Value, l.list.len);
                for (values, 0..) |*v, j| v.* = l.list.element(@intCast(j)).@"struct".field(field);
                try vector.setListValues(out, a, i, values);
            },
            .map_entries => try out.set(a, i, vs[0].get(i)),
            else => return ctx.d.fail(.internal, "{s} is no map function", .{@tagName(f)}),
        }
    }
}

/// A map (of another map type) or map text as a map of type `to`: keys
/// and values converted, the map built again (design D5 of maps).
fn convertToMap(ctx: *const Context, x: Value, from: SqlType, to: SqlType) Error!Value {
    const m = to.map;
    if (from == .varchar) {
        const entries = types.value.mapTexts(ctx.arena, x.varchar, m, ctx.tz) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => castError(ctx, error.InvalidText, x, from, to),
        };
        const keys = try ctx.arena.alloc(Value, entries.len);
        const values = try ctx.arena.alloc(Value, entries.len);
        for (entries, keys, values) |entry, *k, *v| {
            k.* = switch (entry.key) {
                .null => .null,
                .text => |t| try convertValue(ctx, .{ .varchar = t }, .varchar, m.key),
            };
            v.* = switch (entry.value) {
                .null => .null,
                .text => |t| try convertValue(ctx, .{ .varchar = t }, .varchar, m.value),
            };
        }
        return buildMap(ctx, to, keys, values);
    }
    if (from != .map) return castError(ctx, error.InvalidText, x, from, to);
    const source = from.map;
    const l = x.list;
    const keys = try ctx.arena.alloc(Value, l.len);
    const values = try ctx.arena.alloc(Value, l.len);
    for (keys, values, 0..) |*k, *v, j| {
        const entry = l.element(@intCast(j)).@"struct";
        const kx = entry.field(0);
        const vx = entry.field(1);
        k.* = if (kx == .null) .null else try convertValue(ctx, kx, source.key, m.key);
        v.* = if (vx == .null) .null else try convertValue(ctx, vx, source.value, m.value);
    }
    return buildMap(ctx, to, keys, values);
}

/// A 1-based position, negative from the end, as an index into a list of
/// `len` elements; null when outside it (design D5 of list-values).
fn listIndex(position: i64, len: u32) ?u32 {
    const p: i128 = if (position < 0) @as(i128, len) + position else @as(i128, position) - 1;
    if (p < 0 or p >= len) return null;
    return @intCast(p);
}

/// The list functions (design D1, D5, D6 of list-values).
fn listCall(ctx: *const Context, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const n = rows.count;
    const vs = try ctx.arena.alloc(Vector, args.len);
    for (vs, args) |*v, a| v.* = try eval(ctx, a, input, rows);
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        if (f == .list_value) {
            try vector.setListOf(out, ctx.arena, i, vs, i);
            continue;
        }
        const lv = vs[0].get(i);
        if (lv == .null) continue;
        const l = lv.list;
        switch (f) {
            .list_extract => {
                const p = vs[1].get(i);
                if (p == .null) continue;
                const k = listIndex(p.int, l.len) orelse continue;
                try out.set(ctx.arena, i, l.element(k));
            },
            .list_slice => {
                const a = vs[1].get(i);
                const b = vs[2].get(i);
                if (a == .null or b == .null) continue;
                // 1-based and inclusive; negative bounds from the end.
                const len: i128 = l.len;
                const from: i128 = if (a.int < 0) len + a.int + 1 else a.int;
                const to: i128 = if (b.int < 0) len + b.int + 1 else b.int;
                const start = @max(from, 1);
                const end = @min(to, len);
                var part = l;
                part.offset = l.offset + @as(u32, @intCast(@min(start - 1, len)));
                part.len = if (start > end) 0 else @intCast(end - start + 1);
                try out.set(ctx.arena, i, .{ .list = part });
            },
            .list_length => {
                if (vs.len > 1) {
                    const d = vs[1].get(i);
                    if (d == .null or d.int != 1) continue;
                }
                try out.set(ctx.arena, i, .{ .int = l.len });
            },
            else => return ctx.d.fail(.internal, "{s} is no list function", .{@tagName(f)}),
        }
    }
}

/// Elements of a list value.
fn elementsOf(a: std.mem.Allocator, l: types.value.ListRef) error{OutOfMemory}![]Value {
    const out = try a.alloc(Value, l.len);
    for (out, 0..) |*o, k| o.* = l.element(@intCast(k));
    return out;
}

/// Whether two element values are not distinct (NULL equals NULL).
fn sameElement(t: SqlType, x: Value, y: Value) bool {
    if (x == .null or y == .null) return x == .null and y == .null;
    return types.value.order(t, x, y) == .eq;
}

/// `types.value.order` with NULL after every value.
fn orderNullsLast(t: SqlType, x: Value, y: Value) std.math.Order {
    if (x == .null or y == .null) {
        if (x == .null and y == .null) return .eq;
        return if (x == .null) .gt else .lt;
    }
    return types.value.order(t, x, y);
}

/// For each element, whether it is the first of its value (NULLs are
/// never marked): sorted positions, then equal runs (design D3 of
/// list-functions).
fn firstOccurrences(a: std.mem.Allocator, t: SqlType, values: []const Value) error{OutOfMemory}![]bool {
    const idx = try a.alloc(u32, values.len);
    for (idx, 0..) |*x, k| x.* = @intCast(k);
    const Ctx = struct {
        t: SqlType,
        v: []const Value,
        fn less(c: @This(), x: u32, y: u32) bool {
            const o = orderNullsLast(c.t, c.v[x], c.v[y]);
            return o == .lt or (o == .eq and x < y);
        }
    };
    std.mem.sort(u32, idx, Ctx{ .t = t, .v = values }, Ctx.less);
    const first = try a.alloc(bool, values.len);
    @memset(first, false);
    for (idx, 0..) |k, j| {
        if (values[k] == .null) continue;
        if (j == 0 or !sameElement(t, values[idx[j - 1]], values[k])) first[k] = true;
    }
    return first;
}

/// The list functions of design D1 to D3 of list-functions, row by row.
fn listFunction(ctx: *const Context, e: *const bound.Expr, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const a = ctx.arena;
    const n = rows.count;
    const vs = try a.alloc(Vector, args.len);
    for (vs, args) |*v, arg| v.* = try eval(ctx, arg, input, rows);
    const option = e.kind.call.option;
    var buf: std.ArrayList(Value) = .empty;
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        buf.clearRetainingCapacity();
        switch (f) {
            .list_concat => {
                const strict = option == 1;
                var any = false;
                const all = for (vs) |*v| {
                    const x = v.get(i);
                    if (x == .null) {
                        if (strict) break false;
                        continue;
                    }
                    any = true;
                    for (0..x.list.len) |k| try buf.append(a, x.list.element(@intCast(k)));
                } else true;
                if (!all or !any) continue;
                try vector.setListValues(out, a, i, buf.items);
            },
            .list_append, .list_prepend => {
                // A NULL list is an empty one (PostgreSQL and DuckDB).
                const li: usize = if (f == .list_prepend) 1 else 0;
                const l = vs[li].get(i);
                const x = vs[1 - li].get(i);
                if (f == .list_prepend) try buf.append(a, x);
                if (l == .list) for (0..l.list.len) |k| try buf.append(a, l.list.element(@intCast(k)));
                if (f == .list_append) try buf.append(a, x);
                try vector.setListValues(out, a, i, buf.items);
            },
            .list_contains, .list_position => {
                const l = vs[0].get(i);
                const x = vs[1].get(i);
                if (l == .null) continue;
                const t = args[0].type.list.*;
                if (f == .list_contains) {
                    if (x == .null) continue;
                    const found = for (0..l.list.len) |k| {
                        const y = l.list.element(@intCast(k));
                        if (y != .null and sameElement(t, x, y)) break true;
                    } else false;
                    try out.set(a, i, .{ .boolean = found });
                } else {
                    // NULL finds a NULL element (DuckDB).
                    for (0..l.list.len) |k| {
                        if (sameElement(t, x, l.list.element(@intCast(k)))) {
                            try out.set(a, i, .{ .int = @intCast(k + 1) });
                            break;
                        }
                    }
                }
            },
            .list_has_any, .list_has_all => {
                const l = vs[0].get(i);
                const r = vs[1].get(i);
                if (l == .null or r == .null) continue;
                const t = args[0].type.list.*;
                const any = f == .list_has_any;
                var result = !any;
                for (0..r.list.len) |k| {
                    const y = r.list.element(@intCast(k));
                    if (y == .null) continue;
                    const found = for (0..l.list.len) |m| {
                        const x = l.list.element(@intCast(m));
                        if (x != .null and sameElement(t, x, y)) break true;
                    } else false;
                    if (any and found) {
                        result = true;
                        break;
                    }
                    if (!any and !found) {
                        result = false;
                        break;
                    }
                }
                try out.set(a, i, .{ .boolean = result });
            },
            .list_distinct, .list_unique => {
                const l = vs[0].get(i);
                if (l == .null) continue;
                const values = try elementsOf(a, l.list);
                const first = try firstOccurrences(a, args[0].type.list.*, values);
                for (values, first) |x, keep| if (keep) try buf.append(a, x);
                if (f == .list_unique) {
                    try out.set(a, i, .{ .int = @intCast(buf.items.len) });
                } else try vector.setListValues(out, a, i, buf.items);
            },
            .list_sort => {
                const l = vs[0].get(i);
                if (l == .null) continue;
                const values = try elementsOf(a, l.list);
                const Ctx = struct {
                    t: SqlType,
                    descending: bool,
                    nulls_first: bool,
                    fn less(c: @This(), x: Value, y: Value) bool {
                        if (x == .null or y == .null) {
                            if (x == .null and y == .null) return false;
                            return (x == .null) == c.nulls_first;
                        }
                        const o = types.value.order(c.t, x, y);
                        return if (c.descending) o == .gt else o == .lt;
                    }
                };
                std.mem.sort(Value, values, Ctx{ .t = args[0].type.list.*, .descending = option & 1 != 0, .nulls_first = option & 2 != 0 }, Ctx.less);
                try vector.setListValues(out, a, i, values);
            },
            .list_reverse => {
                const l = vs[0].get(i);
                if (l == .null) continue;
                const values = try elementsOf(a, l.list);
                std.mem.reverse(Value, values);
                try vector.setListValues(out, a, i, values);
            },
            .flatten => {
                const l = vs[0].get(i);
                if (l == .null) continue;
                for (0..l.list.len) |k| {
                    const inner = l.list.element(@intCast(k));
                    if (inner != .list) continue;
                    for (0..inner.list.len) |m| try buf.append(a, inner.list.element(@intCast(m)));
                }
                try vector.setListValues(out, a, i, buf.items);
            },
            .array_to_string => {
                const l = vs[0].get(i);
                const sep = vs[1].get(i);
                if (l == .null or sep == .null) continue;
                const null_text: ?[]const u8 = if (vs.len > 2) switch (vs[2].get(i)) {
                    .varchar => |t| t,
                    else => null,
                } else null;
                var text: std.ArrayList(u8) = .empty;
                var first = true;
                const t = args[0].type.list.*;
                for (0..l.list.len) |k| {
                    const x = l.list.element(@intCast(k));
                    const part = if (x == .null) (null_text orelse continue) else try types.value.toText(a, x, t, ctx.tz.zone);
                    if (!first) try text.appendSlice(a, sep.varchar);
                    first = false;
                    try text.appendSlice(a, part);
                    if (text.items.len > types.utf8.max_len) return ctx.d.fail(.execution, "the result of array_to_string is too long", .{});
                }
                try out.set(a, i, .{ .varchar = text.items });
            },
            .string_to_array => {
                const str = vs[0].get(i);
                const sep = vs[1].get(i);
                if (str == .null or sep == .null) continue;
                const s = str.varchar;
                if (sep.varchar.len == 0) {
                    // Every character on its own (DuckDB).
                    var k: usize = 0;
                    while (k < s.len) {
                        const c = types.utf8.next(s, k);
                        try buf.append(a, .{ .varchar = s[k .. k + c.len] });
                        k += c.len;
                    }
                } else {
                    var it = std.mem.splitSequence(u8, s, sep.varchar);
                    while (it.next()) |part| try buf.append(a, .{ .varchar = part });
                }
                try vector.setListValues(out, a, i, buf.items);
            },
            else => return ctx.d.fail(.internal, "{s} is no list function", .{@tagName(f)}),
        }
    }
}

/// `list_sum` and the other list aggregates (design D4 of
/// list-functions): every element goes to its row's group of an
/// aggregate state, so the results are the aggregate's.
fn listAggregate(ctx: *const Context, e: *const bound.Expr, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const aggregate = @import("aggregate.zig");
    const a = ctx.arena;
    const n = rows.count;
    const lists = try eval(ctx, args[0], input, rows);
    const elem = args[0].type.list.*;
    var total: usize = 0;
    for (0..n) |ii| {
        const v = lists.get(@intCast(ii));
        if (v == .list) total += v.list.len;
    }
    var values = try Vector.init(a, elem, @intCast(total));
    const ids = try a.alloc(u32, total);
    var pos: u32 = 0;
    for (0..n) |ii| {
        const v = lists.get(@intCast(ii));
        if (v != .list) continue;
        for (0..v.list.len) |k| {
            try values.set(a, pos, v.list.element(@intCast(k)));
            ids[pos] = @intCast(ii);
            pos += 1;
        }
    }
    const tag: std.meta.Tag(bound.AggregateFunction) = @fromBackingInt(@intCast(e.kind.call.option));
    const function: bound.AggregateFunction = switch (tag) {
        .sum => .sum,
        .avg => .avg,
        .min => .min,
        .max => .max,
        else => .count,
    };
    const column = try a.create(bound.Expr);
    column.* = .{ .type = elem, .span = e.span, .kind = .{ .column = 0 } };
    const call_args = try a.alloc(*const bound.Expr, 1);
    call_args[0] = column;
    // Lists of lists order through the kept rows, as `min(l)` does.
    const order: []const bound.AggregateOrder = if (elem.isNested() and (function == .min or function == .max))
        try a.dupe(bound.AggregateOrder, &.{.{ .arg = 0, .descending = function == .max, .nulls_first = false }})
    else
        &.{};
    const calls = try a.alloc(bound.AggregateCall, 1);
    calls[0] = .{ .function = function, .args = call_args, .distinct = false, .type = e.type, .span = e.span, .order_by = order };
    var states = try aggregate.States.init(a, calls, ctx.text, ctx.d);
    defer states.deinit();
    try states.grow(a, n);
    if (total > 0) try states.update(a, 0, &.{values}, ids);
    const results = try states.finalize(a, 0, 0, n);
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        if (lists.get(i) == .null) continue;
        try out.set(a, i, results.get(i));
    }
}

fn castInZone(ctx: *const Context, e: *const bound.Expr, from: SqlType, v: *const Vector, n: u32) Error!Vector {
    const dt = types.datetime;
    var out = try Vector.init(ctx.arena, e.type, n);
    var cursor: types.timezone.Cursor = .{ .zone = ctx.tz.zone };
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        const x = v.get(i);
        if (x == .null) continue;
        const result: i64 = switch (from) {
            .date, .timestamp => blk: {
                const local = if (from == .date) dt.dateToTimestamp(@intCast(x.int)) else x.int;
                const utc = cursor.toUtc(local);
                if (!dt.timestampInRange(utc)) return castOutOfRange(ctx, e, x, from);
                break :blk utc;
            },
            else => blk: {
                const local = cursor.toLocal(x.int);
                break :blk switch (e.type) {
                    .time => dt.timestampTime(local),
                    else => {
                        if (!dt.timestampInRange(local)) return castOutOfRange(ctx, e, x, from);
                        break :blk if (e.type == .date) dt.timestampDate(local) else local;
                    },
                };
            },
        };
        try out.set(ctx.arena, i, .{ .int = result });
    }
    return out;
}

fn castOutOfRange(ctx: *const Context, e: *const bound.Expr, x: Value, from: SqlType) Error {
    const shown = try types.value.toText(ctx.arena, x, from, ctx.tz.zone);
    return ctx.d.fail(.type, "{s} is out of range for {f}", .{ shown, e.type });
}

/// The zones a batch names, each looked up once (design D9 of time-zones).
const ZoneMap = struct {
    map: std.StringHashMapUnmanaged(types.Zone) = .empty,

    fn get(m: *ZoneMap, ctx: *const Context, name: []const u8) Error!types.Zone {
        if (m.map.get(name)) |z| return z;
        const z = ctx.tz.lookup(name) catch |err| {
            if (ctx.tz.zones) |zones| return zones.fail(ctx.d, .execution, err, name);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return ctx.d.fail(.execution, "time zone \"{s}\" is not known", .{name});
        };
        try m.map.put(ctx.arena, name, z);
        return z;
    }
};

/// `x AT TIME ZONE zone` (query-execution spec, "AT TIME ZONE"): a
/// `TIMESTAMP` becomes the instant of that local time in the zone, a
/// `TIMESTAMP WITH TIME ZONE` its local time there.
fn atTimeZone(ctx: *const Context, e: *const bound.Expr, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const dt = types.datetime;
    const n = rows.count;
    const x = try eval(ctx, args[0], input, rows);
    const fixed = e.kind.call.zone;
    const zones = if (fixed == null) try eval(ctx, args[1], input, rows) else null;
    var map: ZoneMap = .{};
    var cursor: types.timezone.Cursor = .{ .zone = fixed orelse .utc };
    const to_instant = args[0].type == .timestamp;
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        const v = x.get(i);
        if (v == .null) continue;
        if (zones) |*zv| {
            const name = zv.get(i);
            if (name == .null) continue;
            const z = try map.get(ctx, name.varchar);
            if (!z.eql(cursor.zone)) cursor = .{ .zone = z };
        }
        const result = if (to_instant) cursor.toUtc(v.int) else cursor.toLocal(v.int);
        if (!dt.timestampInRange(result)) return ctx.outOfRange(e);
        try out.set(ctx.arena, i, .{ .int = result });
    }
}

/// The operators on dates, times and intervals (design D7 of
/// dates-and-times): one loop over the rows, NULL where an operand is.
fn temporal(ctx: *const Context, e: *const bound.Expr, op: bound.TemporalOp, l: *const Vector, r: *const Vector, n: u32) Error!Vector {
    const dt = types.datetime;
    const iv = types.interval;
    var out = try Vector.init(ctx.arena, e.type, n);
    // `ts ± INTERVAL '...'` without months: one offset for every row.
    if ((op == .ts_add or op == .ts_sub) and r.constant) {
        const c = r.get(0);
        if (c == .null) return out;
        if (c.interval.months == 0) {
            var offset: i128 = @as(i128, c.interval.days) * dt.day_us + c.interval.micros;
            if (op == .ts_sub) offset = -offset;
            const src = l.data.i64;
            for (0..n) |ii| {
                const i: u32 = @intCast(ii);
                if (!l.isValid(i)) continue;
                const t = @as(i128, src[if (l.constant) 0 else i]) + offset;
                if (t < dt.min_timestamp or t > dt.max_timestamp) return ctx.outOfRange(e);
                out.data.i64[i] = @intCast(t);
                out.setValid(i, true);
            }
            return out;
        }
    }
    var cursor: types.timezone.Cursor = .{ .zone = ctx.tz.zone };
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        const lv = l.get(i);
        const rv = r.get(i);
        if (lv == .null or rv == .null) continue;
        const result: Value = switch (op) {
            .date_add_days, .date_sub_days => blk: {
                const days = if (op == .date_add_days) std.math.add(i64, lv.int, rv.int) else std.math.sub(i64, lv.int, rv.int);
                const d = days catch return ctx.outOfRange(e);
                if (!dt.dateInRange(d)) return ctx.outOfRange(e);
                break :blk .{ .int = d };
            },
            .date_diff => .{ .int = lv.int - rv.int },
            .ts_add => .{ .int = dt.addInterval(lv.int, rv.interval) catch return ctx.outOfRange(e) },
            .ts_sub => blk: {
                const neg = iv.negate(rv.interval) catch return ctx.outOfRange(e);
                break :blk .{ .int = dt.addInterval(lv.int, neg) catch return ctx.outOfRange(e) };
            },
            .ts_diff => .{ .interval = dt.subtractTimestamps(lv.int, rv.int) },
            .tstz_add, .tstz_sub => blk: {
                const amount = if (op == .tstz_add) rv.interval else iv.negate(rv.interval) catch return ctx.outOfRange(e);
                break :blk .{ .int = types.timezone.addInterval(&cursor, lv.int, amount) catch return ctx.outOfRange(e) };
            },
            .date_add_time => blk: {
                const t = dt.dateToTimestamp(@intCast(lv.int)) + rv.int;
                if (!dt.timestampInRange(t)) return ctx.outOfRange(e);
                break :blk .{ .int = t };
            },
            .time_add, .time_sub => blk: {
                const m = rv.interval.micros;
                if (m == 0) break :blk lv;
                const shifted = if (op == .time_add) @as(i128, lv.int) + m else @as(i128, lv.int) - m;
                break :blk .{ .int = @intCast(@mod(shifted, dt.day_us)) };
            },
            .time_diff => .{ .interval = .{ .micros = lv.int - rv.int } },
            .interval_add => .{ .interval = iv.add(lv.interval, rv.interval) catch return ctx.overflow(e) },
            .interval_sub => .{ .interval = iv.sub(lv.interval, rv.interval) catch return ctx.overflow(e) },
            .interval_mul => .{ .interval = switch (rv) {
                .int => |k| iv.mulInt(lv.interval, k),
                else => iv.mulFloat(lv.interval, rv.double),
            } catch return ctx.overflow(e) },
            .interval_div => blk: {
                const divisor: f64 = switch (rv) {
                    .int => |k| @floatFromInt(k),
                    else => rv.double,
                };
                break :blk .{ .interval = iv.divFloat(lv.interval, divisor) catch |err| switch (err) {
                    error.DivisionByZero => {
                        const t = e.kind.temporal;
                        return ctx.d.failHint(.execution, "division by zero in {s}", .{ctx.exprText(e)}, "to get NULL instead, write {s} / NULLIF({s}, 0)", .{ ctx.exprText(t.left), ctx.exprText(t.right) });
                    },
                    error.Overflow => return ctx.overflow(e),
                } };
            },
        };
        try out.set(ctx.arena, i, result);
    }
    return out;
}

/// Microseconds of a `make_time`/`make_timestamp` second argument
/// (`BIGINT`, `DECIMAL` or `DOUBLE`), rounded half away from zero; null
/// when out of `[0, 60)` seconds.
fn secondMicros(v: Value, t: SqlType) ?i64 {
    const us: i128 = switch (v) {
        .int => |s| @as(i128, s) * types.datetime.second_us,
        .decimal => |d| blk: {
            const scale = t.base().decimal.scale;
            if (scale <= 6) break :blk d * std.math.pow(i128, 10, 6 - scale);
            const div = std.math.pow(i128, 10, scale - 6);
            const q = @divTrunc(d, div);
            const rem = @rem(d, div);
            break :blk if (2 * @abs(rem) >= div) (if (d < 0) q - 1 else q + 1) else q;
        },
        .double => |x| blk: {
            if (!(x >= 0 and x < 60)) return null;
            break :blk @intFromFloat(@round(x * 1e6));
        },
        else => return null,
    };
    if (us < 0 or us >= 60 * types.datetime.second_us) return null;
    return @intCast(us);
}

/// The time of day of `make_time` parts, or null if it does not exist.
fn makeTime(h: i64, m: i64, sec: Value, sec_type: SqlType) ?i64 {
    if (h < 0 or h > 24 or m < 0 or m > 59) return null;
    const us = secondMicros(sec, sec_type) orelse return null;
    const t = h * types.datetime.hour_us + m * types.datetime.minute_us + us;
    if (t > types.datetime.max_time) return null;
    return t;
}

/// `date_part`, `date_trunc` and the `make_*` functions (design D7 of
/// dates-and-times).
fn dateTimeCall(ctx: *const Context, e: *const bound.Expr, f: bound.Function, args: []const *const bound.Expr, input: *const Batch, rows: Rows, out: *Vector) Error!void {
    const dt = types.datetime;
    const n = rows.count;
    const vs = try ctx.arena.alloc(Vector, args.len);
    for (vs, args) |*v, a| v.* = try eval(ctx, a, input, rows);
    const option = e.kind.call.option;
    var cursor: types.timezone.Cursor = .{ .zone = e.kind.call.zone orelse ctx.tz.zone };
    var map: ZoneMap = .{};
    for (0..n) |ii| {
        const i: u32 = @intCast(ii);
        var vals: [7]Value = undefined;
        var any_null = false;
        for (vs, 0..) |*v, k| {
            vals[k] = v.get(i);
            if (vals[k] == .null) any_null = true;
        }
        if (any_null) continue;
        const result: Value = switch (f) {
            .date_part => blk: {
                const field: dt.Field = @fromBackingInt(@intCast(option));
                const x = switch (args[0].type) {
                    .time => dt.fieldOfTime(vals[0].int, field),
                    .interval => dt.fieldOfInterval(vals[0].interval, field),
                    // The fields of the local time in the statement's zone,
                    // but the epoch and the zone's offset.
                    .timestamptz => if (field.ofZone())
                        dt.fieldOfOffset(cursor.offsetAt(vals[0].int), field)
                    else if (field == .epoch)
                        dt.fieldOfTimestamp(vals[0].int, field)
                    else
                        dt.fieldOfTimestamp(cursor.toLocal(vals[0].int), field),
                    else => dt.fieldOfTimestamp(vals[0].int, field),
                };
                break :blk if (e.type == .bigint) .{ .int = @intCast(x) } else .{ .decimal = x };
            },
            .date_trunc => if (args[0].type == .timestamptz) blk: {
                // Truncated as a local time, made an instant again.
                const local = dt.truncate(cursor.toLocal(vals[0].int), @fromBackingInt(@intCast(option))) catch return ctx.outOfRange(e);
                const utc = cursor.toUtc(local);
                if (!dt.timestampInRange(utc)) return ctx.outOfRange(e);
                break :blk .{ .int = utc };
            } else .{ .int = dt.truncate(vals[0].int, @fromBackingInt(@intCast(option))) catch return ctx.outOfRange(e) },
            .make_date => .{ .int = dt.dateFromCivil(vals[0].int, vals[1].int, vals[2].int) catch
                return ctx.d.fail(.execution, "make_date: {d}-{d}-{d} is not a date from the years 1 to 9999", .{ vals[0].int, vals[1].int, vals[2].int }) },
            .make_time => .{ .int = makeTime(vals[0].int, vals[1].int, vals[2], args[2].type) orelse
                return ctx.d.fail(.execution, "make_time: {s} is not a time of day", .{ctx.exprText(e)}) },
            .make_timestamp, .make_timestamptz => blk: {
                const d = dt.dateFromCivil(vals[0].int, vals[1].int, vals[2].int) catch null;
                const t = makeTime(vals[3].int, vals[4].int, vals[5], args[5].type);
                const ts = if (d != null and t != null) dt.dateToTimestamp(d.?) + t.? else 0;
                const name = @tagName(f);
                if (d == null or t == null or !dt.timestampInRange(ts)) {
                    return ctx.d.fail(.execution, "{s}: {s} is not a timestamp from the years 1 to 9999", .{ name, ctx.exprText(e) });
                }
                if (f == .make_timestamp) break :blk .{ .int = ts };
                // In the zone argument's zone (per row unless constant), else
                // the statement's.
                if (e.kind.call.zone == null) {
                    const z = try map.get(ctx, vals[6].varchar);
                    if (!z.eql(cursor.zone)) cursor = .{ .zone = z };
                }
                const utc = cursor.toUtc(ts);
                if (!dt.timestampInRange(utc)) {
                    return ctx.d.fail(.execution, "{s}: {s} is not an instant from the years 1 to 9999", .{ name, ctx.exprText(e) });
                }
                break :blk .{ .int = utc };
            },
            .date_diff, .age => blk: {
                // Local times for TIMESTAMP WITH TIME ZONE (design D1, D2 of
                // date-time-library).
                var a = vals[0].int;
                var b = vals[1].int;
                if (args[0].type == .timestamptz) {
                    a = cursor.toLocal(a);
                    b = cursor.toLocal(b);
                }
                if (f == .age) break :blk .{ .interval = dt.age(a, b) };
                break :blk .{ .int = @intCast(dt.unitDifference(a, b, @fromBackingInt(@intCast(option)))) };
            },
            .last_day => .{ .int = dt.lastDayOfMonth(@intCast(vals[0].int)) },
            .dayname => .{ .varchar = dt.day_names[@intCast(dt.dayOfWeek(vals[0].int))] },
            .monthname => .{ .varchar = dt.month_names[dt.civilFromDays(vals[0].int).month - 1] },
            .to_timestamp => blk: {
                const us = vals[0].decimal;
                if (us < dt.min_timestamp or us > dt.max_timestamp) {
                    return ctx.d.fail(.execution, "to_timestamp: {s} is not an instant from the years 1 to 9999", .{ctx.exprText(e)});
                }
                break :blk .{ .int = @intCast(us) };
            },
            else => unreachable, // only the date and time functions come here
        };
        try out.set(ctx.arena, i, result);
    }
}

// Tests: bind real SQL over a one-row input and evaluate the first column.

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("../plan/binder.zig");

const Evaluated = struct {
    arena: std.heap.ArenaAllocator,
    d: Diagnostic,
    result: ?[]Value,

    fn deinit(self: *Evaluated) void {
        self.arena.deinit();
        testing.allocator.destroy(self);
    }
};

/// Evaluates the projections of a `SELECT` without `FROM`, or of `SELECT ...
/// FROM (VALUES ...)`, row by row, returning the first column's values.
fn evalSql(sql: []const u8) !*Evaluated {
    const r = try testing.allocator.create(Evaluated);
    r.* = .{ .arena = .init(testing.allocator), .d = undefined, .result = null };
    const a = r.arena.allocator();
    r.d = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, &r.d);
    const q = plan.query;
    // Build the input batch from VALUES rows (constants), or one empty row.
    var input: Batch = .{ .len = 1, .columns = &.{} };
    const empty: Batch = .{ .len = 1, .columns = &.{} };
    const ctx: Context = .{ .arena = a, .d = &r.d, .text = sql };
    if (q.source == .values) {
        const vrows = q.source.values;
        input.len = @intCast(vrows.len);
        input.columns = try a.alloc(Vector, q.source_types.len);
        for (input.columns, q.source_types, 0..) |*col, t, c| {
            col.* = try Vector.init(a, t, input.len);
            for (vrows, 0..) |row, ri| {
                const v = eval(&ctx, row[c], &empty, .{ .count = 1 }) catch |err| {
                    if (err == error.Sql) return r;
                    return err;
                };
                try col.set(a, @intCast(ri), v.get(0));
            }
        }
    }
    const out = eval(&ctx, q.projections[0], &input, .{ .count = input.len }) catch |err| {
        if (err == error.Sql) return r;
        return err;
    };
    const values = try a.alloc(Value, input.len);
    for (values, 0..) |*v, i| v.* = out.get(@intCast(i));
    r.result = values;
    return r;
}

fn expectValues(sql: []const u8, expected: []const []const u8) !void {
    const r = try evalSql(sql);
    defer r.deinit();
    const values = r.result orelse {
        std.debug.print("{s}: {s}\n", .{ sql, r.d.message });
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(expected.len, values.len);
    var failure: parser.Failure = .{};
    const a = r.arena.allocator();
    const statement = try parser.parse(a, sql, &failure);
    var d: Diagnostic = .{ .arena = a };
    const plan = try binder.bind(a, .{ .io = testing.io }, sql, statement, &d);
    const t = plan.query.columns[0].type;
    for (expected, values) |want, got| {
        const text = if (got == .null) "NULL" else try types.value.toText(a, got, t, .utc);
        try testing.expectEqualStrings(want, text);
    }
}

fn expectFailure(sql: []const u8, category: types.Category, fragment: []const u8) !void {
    const r = try evalSql(sql);
    defer r.deinit();
    if (r.result != null) return error.TestExpectedError;
    try testing.expectEqual(category, r.d.category);
    const full = try std.mem.concat(r.arena.allocator(), u8, &.{ r.d.message, " ", r.d.hint orelse "" });
    if (std.mem.indexOf(u8, full, fragment) == null) {
        std.debug.print("'{s}' not in '{s}'\n", .{ fragment, full });
        return error.TestUnexpectedResult;
    }
}

test "arithmetic kernels" {
    try expectValues("SELECT 1 + 2 * 3", &.{"7"});
    try expectValues("SELECT 7 / 2", &.{"3.500000"});
    try expectValues("SELECT 7.0 / 2", &.{"3.5000000"});
    try expectValues("SELECT 1.0 / 3", &.{"0.3333333"});
    try expectValues("SELECT 7 // 2", &.{"3"});
    try expectValues("SELECT -7 // 2", &.{"-3"});
    try expectValues("SELECT -7 % 2", &.{"-1"});
    try expectValues("SELECT 7.5 % 2", &.{"1.5"});
    try expectValues("SELECT 1.5 * 2.25", &.{"3.375"});
    try expectValues("SELECT 1.50 + 1", &.{"2.50"});
    try expectValues("SELECT CAST(2147483647 AS INTEGER) + CAST(1 AS INTEGER)", &.{"2147483648"});
    try expectValues("SELECT CAST(1 AS DOUBLE) / 4", &.{"0.25"});
    try expectValues("SELECT 1 + NULL", &.{"NULL"});
    try expectValues("SELECT x * 2 FROM (VALUES (1), (NULL), (3)) AS t(x)", &.{ "2", "NULL", "6" });
    try expectValues("SELECT -x FROM (VALUES (1.5), (-2)) AS t(x)", &.{ "-1.5", "2.0" });
}

test "arithmetic errors name the expression" {
    try expectFailure("SELECT x / 0 FROM (VALUES (1)) AS t(x)", .execution, "division by zero in x / 0");
    try expectFailure("SELECT x / 0 FROM (VALUES (1)) AS t(x)", .execution, "x / NULLIF(0, 0)");
    try expectFailure("SELECT 5 % y FROM (VALUES (0)) AS t(y)", .execution, "5 % NULLIF(y, 0)");
    try expectFailure("SELECT 5 % 0", .execution, "division by zero");
    try expectFailure("SELECT 5 // 0", .execution, "division by zero");
    try expectFailure("SELECT CAST(1 AS DOUBLE) / 0", .execution, "division by zero");
    try expectFailure("SELECT 9223372036854775807 + 1", .execution, "overflow in 9223372036854775807 + 1");
    try expectFailure("SELECT 9223372036854775807 + 1", .execution, "CAST");
    try expectFailure("SELECT -x FROM (VALUES (-9223372036854775807 - 1)) AS t(x)", .execution, "overflow");
    try expectFailure("SELECT CAST(1e300 AS DOUBLE) * 1e300", .execution, "overflow");
    try expectFailure("SELECT 99999999999999999999999999999999999999 + 1", .execution, "overflow");
}

test "comparison and three-valued logic" {
    try expectValues("SELECT NULL = NULL", &.{"NULL"});
    try expectValues("SELECT 1.50 = 1.5", &.{"true"});
    try expectValues("SELECT 2 < 2.5", &.{"true"});
    try expectValues("SELECT 'B' < 'a'", &.{"true"});
    try expectValues("SELECT 'ab' < 'abc'", &.{"true"});
    try expectValues("SELECT 'a long string here' = 'a long string here'", &.{"true"});
    try expectValues("SELECT NULL AND false", &.{"false"});
    try expectValues("SELECT NULL AND true", &.{"NULL"});
    try expectValues("SELECT NULL OR true", &.{"true"});
    try expectValues("SELECT NULL OR false", &.{"NULL"});
    try expectValues("SELECT NOT CAST(NULL AS BOOLEAN)", &.{"NULL"});
    try expectValues("SELECT x IS NULL FROM (VALUES (1), (NULL)) AS t(x)", &.{ "false", "true" });
    try expectValues("SELECT x IS NOT NULL FROM (VALUES (1), (NULL)) AS t(x)", &.{ "true", "false" });
}

test "comparing NaN: equal to itself, above every number" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const ctx: Context = .{ .arena = a, .d = &d, .text = "" };
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const left = [_]f64{ nan, nan, nan, 1, -inf, -0.0 };
    const right = [_]f64{ nan, inf, -1, nan, nan, 0.0 };
    var l = try Vector.init(a, .double, left.len);
    var r = try Vector.init(a, .double, right.len);
    for (left, right, 0..) |x, y, i| {
        try l.set(a, @intCast(i), .{ .double = x });
        try r.set(a, @intCast(i), .{ .double = y });
    }
    const n: u32 = left.len;
    const Case = struct { op: bound.CompareOp, want: [left.len]bool };
    const cases = [_]Case{
        .{ .op = .eq, .want = .{ true, false, false, false, false, true } },
        .{ .op = .neq, .want = .{ false, true, true, true, true, false } },
        .{ .op = .lt, .want = .{ false, false, false, true, true, false } },
        .{ .op = .le, .want = .{ true, false, false, true, true, true } },
        .{ .op = .gt, .want = .{ false, true, true, false, false, false } },
        .{ .op = .ge, .want = .{ true, true, true, false, false, true } },
    };
    for (cases) |c| {
        const out = try compare(&ctx, c.op, &l, &r, n);
        for (c.want, 0..) |want, i| try testing.expectEqual(Value{ .boolean = want }, out.get(@intCast(i)));
    }
}

test "comparing REAL, TINYINT and SMALLINT" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const ctx: Context = .{ .arena = a, .d = &d, .text = "" };
    const nan = std.math.nan(f32);
    const left = [_]f32{ nan, nan, 1, -0.0, 1.5 };
    const right = [_]f32{ nan, 1, nan, 0.0, 2.5 };
    var l = try Vector.init(a, .real, left.len);
    var r = try Vector.init(a, .real, right.len);
    for (left, right, 0..) |x, y, i| {
        try l.set(a, @intCast(i), .{ .double = x });
        try r.set(a, @intCast(i), .{ .double = y });
    }
    const eq = try compare(&ctx, .eq, &l, &r, left.len);
    const lt = try compare(&ctx, .lt, &l, &r, left.len);
    for ([_]bool{ true, false, false, true, false }, [_]bool{ false, false, true, false, true }, 0..) |want_eq, want_lt, i| {
        try testing.expectEqual(Value{ .boolean = want_eq }, eq.get(@intCast(i)));
        try testing.expectEqual(Value{ .boolean = want_lt }, lt.get(@intCast(i)));
    }
    inline for (.{ SqlType.tinyint, SqlType.smallint }) |t| {
        var x = try Vector.init(a, t, 3);
        var y = try Vector.init(a, t, 3);
        for ([_]i64{ -128, 5, 127 }, [_]i64{ 127, 5, -128 }, 0..) |p, q, i| {
            try x.set(a, @intCast(i), .{ .int = p });
            try y.set(a, @intCast(i), .{ .int = q });
        }
        const out = try compare(&ctx, .lt, &x, &y, 3);
        try testing.expectEqual(Value{ .boolean = true }, out.get(0));
        try testing.expectEqual(Value{ .boolean = false }, out.get(1));
        try testing.expectEqual(Value{ .boolean = false }, out.get(2));
        const kept = try gather(a, &x, .{ .count = 2, .sel = &.{ 2, 0 } });
        try testing.expectEqual(Value{ .int = 127 }, kept.get(0));
        try testing.expectEqual(Value{ .int = -128 }, kept.get(1));
    }
}

test "IN lists: three-valued logic on both paths" {
    try expectValues("SELECT x IN (1, NULL) FROM (VALUES (1), (2), (NULL)) AS t(x)", &.{ "true", "NULL", "NULL" });
    try expectValues("SELECT x NOT IN (1, NULL) FROM (VALUES (1), (2), (NULL)) AS t(x)", &.{ "false", "NULL", "NULL" });
    try expectValues("SELECT x IN (1, 3) FROM (VALUES (1), (2), (NULL)) AS t(x)", &.{ "true", "false", "NULL" });
    try expectValues("SELECT x IN (y, 3) FROM (VALUES (1, 1), (2, NULL), (3, 0)) AS t(x, y)", &.{ "true", "NULL", "true" });
    // More than 16 constant items: the hash-set path.
    const long = "1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17";
    try expectValues("SELECT x IN (" ++ long ++ ") FROM (VALUES (1), (17), (18), (NULL)) AS t(x)", &.{ "true", "true", "false", "NULL" });
    try expectValues("SELECT x NOT IN (" ++ long ++ ") FROM (VALUES (1), (18), (NULL)) AS t(x)", &.{ "false", "true", "NULL" });
    try expectValues("SELECT x IN (" ++ long ++ ", NULL) FROM (VALUES (1), (18)) AS t(x)", &.{ "true", "NULL" });
    try expectValues("SELECT x NOT IN (" ++ long ++ ", NULL) FROM (VALUES (1), (18)) AS t(x)", &.{ "false", "NULL" });
    const strings = "'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'a string longer than twelve'";
    try expectValues("SELECT s IN (" ++ strings ++ ") FROM (VALUES ('p'), ('a string longer than twelve'), ('z')) AS t(s)", &.{ "true", "true", "false" });
    // Decimals of different scales compare in one type.
    try expectValues("SELECT x IN (1.5, 2.25, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17) FROM (VALUES (1.50), (2.2)) AS t(x)", &.{ "true", "false" });
}

test "IN lists over doubles: NaN and signed zeros on the hash path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const ctx: Context = .{ .arena = a, .d = &d, .text = "" };
    const nan = std.math.nan(f64);
    var x = try Vector.init(a, .double, 3);
    try x.set(a, 0, .{ .double = nan });
    try x.set(a, 1, .{ .double = -0.0 });
    try x.set(a, 2, .{ .double = 99 });
    var items: [17]*const bound.Expr = undefined;
    var storage: [17]bound.Expr = undefined;
    for (&storage, &items, 0..) |*e, *p, i| {
        const v: f64 = if (i == 0) nan else if (i == 1) 0.0 else @floatFromInt(i);
        e.* = .{ .type = .double, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .{ .double = v } } };
        p.* = e;
    }
    var out = try Vector.init(a, .boolean, 3);
    try inHashSet(&ctx, &x, &items, &out, 3);
    try testing.expectEqual(Value{ .boolean = true }, out.get(0));
    try testing.expectEqual(Value{ .boolean = true }, out.get(1));
    try testing.expectEqual(Value{ .boolean = false }, out.get(2));
}

test "strings, casts, functions" {
    try expectValues("SELECT 'a' || 'b'", &.{"ab"});
    try expectValues("SELECT 'v' || 1.50", &.{"v1.50"});
    try expectValues("SELECT 'is ' || false", &.{"is false"});
    try expectValues("SELECT NULL || 'x'", &.{"NULL"});
    try expectValues("SELECT upper('aBc')", &.{"ABC"});
    try expectValues("SELECT lower('aBc')", &.{"abc"});
    try expectValues("SELECT upper('é')", &.{"É"});
    try expectValues("SELECT length('héllo')", &.{"5"});
    try expectValues("SELECT CAST(x AS INTEGER) FROM (VALUES (2.5), (-2.5)) AS t(x)", &.{ "3", "-3" });
    try expectValues("SELECT CAST(x AS VARCHAR) FROM (VALUES (CAST(3 AS DOUBLE))) AS t(x)", &.{"3.0"});
    try expectValues("SELECT coalesce(NULL, NULL, 3)", &.{"3"});
    try expectValues("SELECT nullif(1, 1)", &.{"NULL"});
    try expectValues("SELECT nullif(1, 2)", &.{"1"});
    try expectValues("SELECT typeof(7 / 2)", &.{"DECIMAL(25,6)"});
    try expectFailure("SELECT CAST(x AS INTEGER) FROM (VALUES ('abc')) AS t(x)", .type, "'abc' is not a valid INTEGER");
    try expectFailure("SELECT CAST(x AS INTEGER) FROM (VALUES (3000000000)) AS t(x)", .type, "3000000000 is out of range");
}

test "CASE and coalesce evaluate branches only where needed" {
    try expectValues("SELECT CASE WHEN x > 1 THEN 'big' ELSE 'small' END FROM (VALUES (1), (2)) AS t(x)", &.{ "small", "big" });
    try expectValues("SELECT CASE x WHEN 1 THEN 'one' END FROM (VALUES (1), (2)) AS t(x)", &.{ "one", "NULL" });
    try expectValues("SELECT CASE WHEN y = 0 THEN NULL ELSE x / y END FROM (VALUES (1, 0), (4, 2)) AS t(x, y)", &.{ "NULL", "2.000000" });
    try expectValues("SELECT coalesce(x, 10 // y) FROM (VALUES (1, 0), (NULL, 5)) AS t(x, y)", &.{ "1", "2" });
    try expectValues("SELECT CASE WHEN true THEN 1 ELSE 2.5 END", &.{"1.0"});
}

/// A set of BIGINT values (null: a NULL row), built as the runner builds it.
fn testSet(a: std.mem.Allocator, values: []const ?i64) !*SubquerySet {
    const set = try a.create(SubquerySet);
    set.* = .{ .values = .init(a, &.{.bigint}), .has_null = false, .rows = values.len, .bounds = try Vector.init(a, .bigint, 2) };
    var column = try Vector.init(a, .bigint, @intCast(values.len));
    for (values, 0..) |v, i| try column.set(a, @intCast(i), if (v) |x| .{ .int = x } else .null);
    var sel: std.ArrayList(u16) = .empty;
    const cols = (&column)[0..1];
    for (values, 0..) |v, ii| {
        const i: u32 = @intCast(ii);
        if (v == null) {
            set.has_null = true;
            continue;
        }
        if ((try set.values.findOrInsert(cols, i)).new) try sel.append(a, @intCast(i));
        if (!set.bounds.isValid(0) or sort.orderAt(&column, i, &set.bounds, 0) == .lt) try set.bounds.set(a, 0, column.get(i));
        if (!set.bounds.isValid(1) or sort.orderAt(&column, i, &set.bounds, 1) == .gt) try set.bounds.set(a, 1, column.get(i));
    }
    try set.values.commit(cols, sel.items);
    return set;
}

/// `x op ANY|ALL (values)` by definition: the comparisons with each row,
/// combined with three-valued OR (ANY) or AND (ALL).
fn reference(op: bound.CompareOp, all: bool, x: ?i64, values: []const ?i64) Value {
    var unknown = false;
    for (values) |v| {
        if (x == null or v == null) {
            unknown = true;
            continue;
        }
        const holds = orderHolds(op, std.math.order(x.?, v.?));
        if (holds != all) return .{ .boolean = !all };
    }
    return if (unknown) .null else .{ .boolean = all };
}

/// `decide` over an uncorrelated set (tests).
fn decideSet(kind: @FieldType(bound.Subquery, "kind"), set: *const SubquerySet, x: *const Vector, i: u32) Value {
    const summary = setSummary(set, kind, x, i);
    return decide(kind, &summary, x, i);
}

test "IN, NOT IN, ANY and ALL: every form against its definition, with NULLs and empty sets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sets = [_][]const ?i64{ &.{}, &.{null}, &.{ null, null }, &.{2}, &.{ 2, 2 }, &.{ 2, null }, &.{ 1, 3 }, &.{ 3, 1, null }, &.{ 1, 2, 3, 2 } };
    const xs = [_]?i64{ null, 0, 1, 2, 3, 4 };
    var x = try Vector.init(a, .bigint, xs.len);
    for (xs, 0..) |v, i| try x.set(a, @intCast(i), if (v) |n| .{ .int = n } else .null);
    const ops = [_]bound.CompareOp{ .eq, .neq, .lt, .le, .gt, .ge };
    var checked: usize = 0;
    for (sets) |values| {
        const set = try testSet(a, values);
        for (ops) |op| for ([_]bool{ false, true }) |all| {
            const kind: @FieldType(bound.Subquery, "kind") = .{ .quantified = .{ .op = op, .all = all } };
            for (xs, 0..) |xv, i| {
                const want = reference(op, all, xv, values);
                const got = decideSet(kind, set, &x, @intCast(i));
                if (!std.meta.eql(want, got)) {
                    std.debug.print("{?d} {s} {s} {any}: want {any}, got {any}\n", .{ xv, @tagName(op), if (all) "ALL" else "ANY", values, want, got });
                    return error.TestUnexpectedResult;
                }
                checked += 1;
            }
        };
        // IN is = ANY, NOT IN is <> ALL.
        for (xs, 0..) |xv, i| {
            try testing.expectEqual(reference(.eq, false, xv, values), decideSet(.{ .in = .{ .negated = false } }, set, &x, @intCast(i)));
            try testing.expectEqual(reference(.neq, true, xv, values), decideSet(.{ .in = .{ .negated = true } }, set, &x, @intCast(i)));
        }
    }
    try testing.expectEqual(sets.len * ops.len * 2 * xs.len, checked);
    // A constant operand vector probes like a flat one.
    const set = try testSet(a, &.{ 5, null });
    const five = try Vector.initConstant(a, .bigint, .{ .int = 5 }, 3);
    try testing.expectEqual(Value{ .boolean = true }, decideSet(.{ .in = .{ .negated = false } }, set, &five, 2));
    try testing.expectEqual(Value.null, decideSet(.{ .quantified = .{ .op = .lt, .all = false } }, set, &five, 1));
}

test "roundDouble: half away from zero, negative places, no digits to round (design D1 of math-functions)" {
    try testing.expectEqual(@as(f64, 3), roundDouble(2.5, 0, .half_away));
    try testing.expectEqual(@as(f64, -3), roundDouble(-2.5, 0, .half_away));
    try testing.expectEqual(@as(f64, 1.3), roundDouble(1.25, 1, .half_away));
    try testing.expectEqual(@as(f64, -5.6), roundDouble(-5.678, 1, .toward_zero));
    try testing.expectEqual(@as(f64, 1300), roundDouble(1250, -2, .half_away));
    try testing.expectEqual(@as(f64, 2), roundDouble(1.5, 0, .up));
    try testing.expectEqual(@as(f64, -2), roundDouble(-1.5, 0, .down));
    try testing.expectEqual(@as(f64, 1e300), roundDouble(1e300, 10, .half_away));
    try testing.expectEqual(@as(f64, 1.5), roundDouble(1.5, std.math.maxInt(i64), .half_away));
    try testing.expectEqual(@as(f64, 0), roundDouble(123, std.math.minInt(i64), .half_away));
    try testing.expect(std.math.isNan(roundDouble(std.math.nan(f64), 2, .half_away)));
}

test "math functions name themselves as written in their errors (design D4 of math-functions)" {
    try expectFailure("SELECT sqrt(x) FROM (VALUES (-1)) AS t(x)", .execution, "sqrt: cannot take the square root of a negative number");
    try expectFailure("SELECT log(x) FROM (VALUES (0)) AS t(x)", .execution, "log: cannot take the logarithm of zero");
    try expectFailure("SELECT pow(0, x) FROM (VALUES (-1)) AS t(x)", .execution, "pow: zero raised");
    try expectFailure("SELECT exp(x) FROM (VALUES (1000)) AS t(x)", .execution, "exp: the result of exp(x) does not fit DOUBLE");
    try expectFailure("SELECT abs(x) FROM (VALUES (-9223372036854775807 - 1)) AS t(x)", .execution, "overflow in abs(x)");
}

test "vector sums: lanes and the rest agree with a plain loop" {
    // Design D6 of fixed-size-arrays.
    var x: [19]f32 = undefined;
    var y: [19]f32 = undefined;
    for (&x, &y, 0..) |*p, *q, k| {
        p.* = @as(f32, @floatFromInt(k)) * 0.5 - 3;
        q.* = 7 - @as(f32, @floatFromInt(k * k)) * 0.25;
    }
    var want: VectorSums = .{};
    for (x, y) |p32, q32| {
        const p: f64 = p32;
        const q: f64 = q32;
        want.xy += p * q;
        want.xx += p * p;
        want.yy += q * q;
        want.dd += (p - q) * (p - q);
    }
    const got = sumsOf(f32, &x, &y);
    try std.testing.expectApproxEqRel(want.xy, got.xy, 1e-12);
    try std.testing.expectApproxEqRel(want.xx, got.xx, 1e-12);
    try std.testing.expectApproxEqRel(want.yy, got.yy, 1e-12);
    try std.testing.expectApproxEqRel(want.dd, got.dd, 1e-12);
    const d = [_]f64{ 1, 2, 3 };
    const e = [_]f64{ 1, 2, 4 };
    const s = sumsOf(f64, &d, &e);
    try std.testing.expectEqual(@as(f64, 17), s.xy);
    try std.testing.expectEqual(@as(f64, 1), s.dd);
}
