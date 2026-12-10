//! Where join conditions run (design D4 of zig-joins): `WHERE` and `ON`
//! conjuncts are distributed over a join tree, pushed into the inputs they
//! filter where that changes no result, and each join's condition is split
//! into hash-join keys and a residual. Also marks which columns of Parquet
//! inputs are read.
const std = @import("std");
const bound = @import("bound.zig");
const Expr = bound.Expr;
const Join = bound.Join;

pub const Error = error{OutOfMemory};

// Expressions ------------------------------------------------------------

/// Calls `f(ctx, child)` for each direct child of `e`.
pub fn eachChild(e: *const Expr, ctx: anytype, comptime f: anytype) void {
    switch (e.kind) {
        .constant, .column, .aggregate, .window, .param => {},
        .neg, .not, .cast => |o| f(ctx, o),
        .arith => |x| {
            f(ctx, x.left);
            f(ctx, x.right);
        },
        .temporal => |x| {
            f(ctx, x.left);
            f(ctx, x.right);
        },
        .compare => |x| {
            f(ctx, x.left);
            f(ctx, x.right);
        },
        .logic => |x| {
            f(ctx, x.left);
            f(ctx, x.right);
        },
        .concat => |x| {
            f(ctx, x.left);
            f(ctx, x.right);
        },
        .is_null => |x| f(ctx, x.operand),
        .case => |x| {
            for (x.whens) |w| {
                f(ctx, w.condition);
                f(ctx, w.result);
            }
            if (x.else_result) |r| f(ctx, r);
        },
        .call => |x| for (x.args) |arg| f(ctx, arg),
        .external_call => |x| for (x.args) |arg| f(ctx, arg),
        .in_list => |x| {
            f(ctx, x.operand);
            for (x.items) |item| f(ctx, item);
        },
        // Only the operand and the parameters reference the query's
        // columns: the subquery is a query of its own.
        .subquery => |x| {
            if (x.operand) |o| f(ctx, o);
            for (x.params) |p| f(ctx, p);
        },
    }
}

/// Marks the columns `e` references in `used` (indexes past its end are
/// ignored).
pub fn markColumns(e: *const Expr, used: []bool) void {
    mark(used, e);
}

fn mark(used: []bool, e: *const Expr) void {
    switch (e.kind) {
        .column => |i| if (i < used.len) {
            used[i] = true;
        },
        else => eachChild(e, used, mark),
    }
}

/// The range of columns an expression references.
const Refs = struct {
    min: u32 = std.math.maxInt(u32),
    max: u32 = 0,

    fn any(r: Refs) bool {
        return r.min != std.math.maxInt(u32);
    }

    fn add(r: *Refs, e: *const Expr) void {
        switch (e.kind) {
            .column => |i| {
                r.min = @min(r.min, i);
                r.max = @max(r.max, i);
            },
            else => eachChild(e, r, add),
        }
    }
};

fn refs(e: *const Expr) Refs {
    var r: Refs = .{};
    r.add(e);
    return r;
}

/// A copy of `e` with every column reference replaced by `ctx.column(i)`
/// (subtrees without columns are shared).
fn rewrite(a: std.mem.Allocator, e: *const Expr, ctx: anytype) Error!*const Expr {
    if (!refs(e).any()) return e;
    var out = e.*;
    switch (e.kind) {
        .constant, .aggregate, .window, .param => return e,
        .column => |i| return ctx.column(a, e, i),
        .neg => |o| out.kind = .{ .neg = try rewrite(a, o, ctx) },
        .not => |o| out.kind = .{ .not = try rewrite(a, o, ctx) },
        .cast => |o| out.kind = .{ .cast = try rewrite(a, o, ctx) },
        .arith => |x| out.kind = .{ .arith = .{ .op = x.op, .left = try rewrite(a, x.left, ctx), .right = try rewrite(a, x.right, ctx) } },
        .temporal => |x| out.kind = .{ .temporal = .{ .op = x.op, .left = try rewrite(a, x.left, ctx), .right = try rewrite(a, x.right, ctx) } },
        .compare => |x| out.kind = .{ .compare = .{ .op = x.op, .left = try rewrite(a, x.left, ctx), .right = try rewrite(a, x.right, ctx) } },
        .logic => |x| out.kind = .{ .logic = .{ .is_and = x.is_and, .left = try rewrite(a, x.left, ctx), .right = try rewrite(a, x.right, ctx) } },
        .concat => |x| out.kind = .{ .concat = .{ .left = try rewrite(a, x.left, ctx), .right = try rewrite(a, x.right, ctx) } },
        .is_null => |x| out.kind = .{ .is_null = .{ .operand = try rewrite(a, x.operand, ctx), .negated = x.negated } },
        .case => |x| {
            const whens = try a.alloc(bound.When, x.whens.len);
            for (whens, x.whens) |*w, old| w.* = .{ .condition = try rewrite(a, old.condition, ctx), .result = try rewrite(a, old.result, ctx) };
            out.kind = .{ .case = .{ .whens = whens, .else_result = if (x.else_result) |r| try rewrite(a, r, ctx) else null } };
        },
        .call => |x| out.kind = .{ .call = .{ .function = x.function, .args = try rewriteAll(a, x.args, ctx), .option = x.option } },
        .external_call => |x| out.kind = .{ .external_call = .{ .function = x.function, .args = try rewriteAll(a, x.args, ctx) } },
        .in_list => |x| out.kind = .{ .in_list = .{ .operand = try rewrite(a, x.operand, ctx), .items = try rewriteAll(a, x.items, ctx), .negated = x.negated } },
        .subquery => |x| out.kind = .{ .subquery = .{
            .index = x.index,
            .operand = if (x.operand) |o| try rewrite(a, o, ctx) else null,
            .params = try rewriteAll(a, x.params, ctx),
        } },
    }
    const p = try a.create(Expr);
    p.* = out;
    return p;
}

fn rewriteAll(a: std.mem.Allocator, exprs: []const *const Expr, ctx: anytype) Error![]const *const Expr {
    const out = try a.alloc(*const Expr, exprs.len);
    for (exprs, out) |e, *o| o.* = try rewrite(a, e, ctx);
    return out;
}

/// `e` with every column index lowered by `delta`.
pub fn shift(a: std.mem.Allocator, e: *const Expr, delta: u32) Error!*const Expr {
    if (delta == 0) return e;
    const Ctx = struct {
        delta: u32,
        fn column(c: @This(), al: std.mem.Allocator, col: *const Expr, i: u32) Error!*const Expr {
            const p = try al.create(Expr);
            p.* = col.*;
            p.kind = .{ .column = i - c.delta };
            return p;
        }
    };
    return rewrite(a, e, Ctx{ .delta = delta });
}

/// `e` (over `j`'s output row) with its merged columns replaced by their
/// expressions, so that it is over the pair row.
fn substituteMerged(a: std.mem.Allocator, j: *const Join, e: *const Expr) Error!*const Expr {
    const pair = j.leftWidth() + j.rightWidth();
    if (j.merged.len == 0 or refs(e).max < pair) return e;
    const Ctx = struct {
        j: *const Join,
        pair: u32,
        fn column(c: @This(), _: std.mem.Allocator, col: *const Expr, i: u32) Error!*const Expr {
            if (i < c.pair) return col;
            return c.j.merged[i - c.pair];
        }
    };
    return rewrite(a, e, Ctx{ .j = j, .pair = pair });
}

/// Appends the `AND` operands of `e` to `out`.
pub fn conjuncts(a: std.mem.Allocator, e: *const Expr, out: *std.ArrayList(*const Expr)) Error!void {
    switch (e.kind) {
        .logic => |l| if (l.is_and) {
            try conjuncts(a, l.left, out);
            try conjuncts(a, l.right, out);
            return;
        },
        else => {},
    }
    try out.append(a, e);
}

/// `x AND y`, where either may be absent.
pub fn andOf(a: std.mem.Allocator, x: ?*const Expr, y: *const Expr) Error!*const Expr {
    const left = x orelse return y;
    const p = try a.create(Expr);
    p.* = .{ .type = .boolean, .span = left.span.join(y.span), .kind = .{ .logic = .{ .is_and = true, .left = left, .right = y } } };
    return p;
}

/// `x OR y`, where either may be absent.
pub fn orOf(a: std.mem.Allocator, x: ?*const Expr, y: *const Expr) Error!*const Expr {
    const left = x orelse return y;
    const p = try a.create(Expr);
    p.* = .{ .type = .boolean, .span = left.span.join(y.span), .kind = .{ .logic = .{ .is_and = false, .left = left, .right = y } } };
    return p;
}

fn isOr(e: *const Expr) bool {
    return e.kind == .logic and !e.kind.logic.is_and;
}

/// Appends the `OR` operands of `e` to `out` (nested `OR`s flattened).
fn disjuncts(a: std.mem.Allocator, e: *const Expr, out: *std.ArrayList(*const Expr)) Error!void {
    if (isOr(e)) {
        try disjuncts(a, e.kind.logic.left, out);
        try disjuncts(a, e.kind.logic.right, out);
        return;
    }
    try out.append(a, e);
}

fn isTrue(e: *const Expr) bool {
    return switch (e.kind) {
        .constant => |v| v == .boolean and v.boolean,
        else => false,
    };
}

// Distribution -----------------------------------------------------------

const Side = enum { none, left, right, both };

fn side(e: *const Expr, left_width: u32) Side {
    const r = refs(e);
    if (!r.any()) return .none;
    if (r.max < left_width) return .left;
    if (r.min >= left_width) return .right;
    return .both;
}

/// Filters the rows of input `q` with `c` (over `q`'s source row) before
/// they leave it.
fn filterInput(a: std.mem.Allocator, q: *bound.Query, c: *const Expr) Error!void {
    switch (q.source) {
        .join => |j| if (try pushWhere(a, j, c)) |stays| {
            q.filter = try andOf(a, q.filter, stays);
        },
        else => q.filter = try andOf(a, q.filter, c),
    }
}

/// A two-sided `OR` conjunct taken apart (design D2, D3 of or-join-keys).
pub const OrSplit = struct {
    /// Conjuncts of every branch, taken out of the `OR`.
    common: []const *const Expr,
    /// The `OR` of what the branches have left; null when a branch had
    /// nothing left (absorption: `a OR (a AND c)` is `a`).
    remainder: ?*const Expr,
    /// Filters implied by a two-sided remainder for the rows of each
    /// input (over the pair row): the `OR` over the branches of the `AND`
    /// of each branch's conjuncts over that input only; null when a
    /// branch has none.
    left: ?*const Expr = null,
    right: ?*const Expr = null,
};

/// Takes the `OR` `c` (over a pair row whose left input is `lw` columns
/// wide) apart into the conditions common to every branch, the rest, and
/// the filters the rest implies for each input. Exact under three-valued
/// logic: `(a AND b) OR (a AND c)` = `a AND (b OR c)`, `a OR (a AND c)` = `a`.
pub fn splitOr(a: std.mem.Allocator, c: *const Expr, lw: u32) Error!OrSplit {
    var tops: std.ArrayList(*const Expr) = .empty;
    try disjuncts(a, c, &tops);
    const branches = try a.alloc(std.ArrayList(*const Expr), tops.items.len);
    for (branches, tops.items) |*b, t| {
        b.* = .empty;
        try conjuncts(a, t, b);
    }
    // A conjunct of the first branch is common when every other branch
    // has an equal one; it is removed once from each.
    var common: std.ArrayList(*const Expr) = .empty;
    const found = try a.alloc(usize, branches.len);
    var i: usize = 0;
    outer: while (i < branches[0].items.len) {
        const x = branches[0].items[i];
        for (branches[1..], found[1..]) |b, *f| {
            f.* = for (b.items, 0..) |y, k| {
                if (bound.sameExpr(x, y)) break k;
            } else {
                i += 1;
                continue :outer;
            };
        }
        for (branches[1..], found[1..]) |*b, f| _ = b.orderedRemove(f);
        _ = branches[0].orderedRemove(i);
        try common.append(a, x);
    }
    if (common.items.len == 0) return .{ .common = &.{}, .remainder = c, .left = try derived(a, branches, lw, .left), .right = try derived(a, branches, lw, .right) };
    var remainder: ?*const Expr = null;
    for (branches) |b| {
        if (b.items.len == 0) return .{ .common = common.items, .remainder = null };
        var branch: ?*const Expr = null;
        for (b.items) |x| branch = try andOf(a, branch, x);
        remainder = try orOf(a, remainder, branch.?);
    }
    const r = remainder.?;
    if (side(r, lw) != .both) return .{ .common = common.items, .remainder = r };
    return .{ .common = common.items, .remainder = r, .left = try derived(a, branches, lw, .left), .right = try derived(a, branches, lw, .right) };
}

/// The filter that `OR` branches (as conjunct lists) imply for the rows
/// of input `s`, or null if some branch has no conjunct over it alone.
fn derived(a: std.mem.Allocator, branches: []const std.ArrayList(*const Expr), lw: u32, s: Side) Error!?*const Expr {
    var filter: ?*const Expr = null;
    for (branches) |b| {
        var branch: ?*const Expr = null;
        for (b.items) |x| {
            if (side(x, lw) == s) branch = try andOf(a, branch, x);
        }
        filter = try orOf(a, filter, branch orelse return null);
    }
    return filter;
}

/// Pushes a `WHERE` conjunct over input `s` of `j` (over the pair row)
/// into that input if that changes no result; returns whether it did.
fn whereOneSided(a: std.mem.Allocator, j: *Join, c: *const Expr, s: Side) Error!bool {
    const inner = j.kind == .inner or j.kind == .cross;
    switch (s) {
        .left => if (inner or j.kind == .left) {
            try filterInput(a, j.left, c);
            return true;
        },
        .right => if (inner or j.kind == .right) {
            try filterInput(a, j.right, try shift(a, c, j.leftWidth()));
            return true;
        },
        .none, .both => {},
    }
    return false;
}

/// Pushes a conjunct of `j`'s `ON` over input `s` (over the pair row)
/// into that input if it cannot remove that input's rows from the result;
/// returns whether it did.
fn onOneSided(a: std.mem.Allocator, j: *Join, c: *const Expr, s: Side) Error!bool {
    switch (s) {
        .left => if (j.kind == .inner or j.kind == .cross or j.kind == .right) {
            try filterInput(a, j.left, c);
            return true;
        },
        .right => if (j.kind == .inner or j.kind == .cross or j.kind == .left) {
            try filterInput(a, j.right, try shift(a, c, j.leftWidth()));
            return true;
        },
        .none, .both => {},
    }
    return false;
}

/// Distributes a `WHERE` conjunct over `j`'s output row (design D4):
/// pushes it into an input, or into the condition of an inner or cross
/// join, where that changes no result. Returns it if it must stay above
/// the join. A two-sided `OR` is taken apart first (`splitOr`): its
/// common conditions and the rest are distributed on their own, and the
/// filters the rest implies are pushed where a one-sided conjunct could
/// be (dropped elsewhere: the rest still decides).
pub fn pushWhere(a: std.mem.Allocator, j: *Join, c_in: *const Expr) Error!?*const Expr {
    const c = try substituteMerged(a, j, c_in);
    const lw = j.leftWidth();
    switch (side(c, lw)) {
        .none => return c_in,
        .left, .right => |s| if (try whereOneSided(a, j, c, s)) return null,
        .both => {
            if (isOr(c)) return pushWhereOr(a, j, c);
            if (j.kind == .inner or j.kind == .cross) {
                try j.pending.append(a, c);
                return null;
            }
        },
    }
    return c_in;
}

/// `pushWhere` of a two-sided `OR` `c` (over the pair row).
fn pushWhereOr(a: std.mem.Allocator, j: *Join, c: *const Expr) Error!?*const Expr {
    const lw = j.leftWidth();
    const split = try splitOr(a, c, lw);
    var stays: ?*const Expr = null;
    for (split.common) |x| {
        if (try pushWhere(a, j, x)) |st| stays = try andOf(a, stays, st);
    }
    const rest = split.remainder orelse return stays;
    if (side(rest, lw) != .both) {
        if (try pushWhere(a, j, rest)) |st| stays = try andOf(a, stays, st);
        return stays;
    }
    if (split.left) |f| _ = try whereOneSided(a, j, f, .left);
    if (split.right) |f| _ = try whereOneSided(a, j, f, .right);
    if (j.kind == .inner or j.kind == .cross) {
        try j.pending.append(a, rest);
        return stays;
    }
    return try andOf(a, stays, rest);
}

/// Adds a conjunct of `j`'s own `ON` condition (over the pair row): a
/// one-sided conjunct filters the input whose rows it cannot remove from
/// the result; everything else stays in the condition. A two-sided `OR`
/// is taken apart as in `pushWhere`.
pub fn addOn(a: std.mem.Allocator, j: *Join, c: *const Expr) Error!void {
    if (isTrue(c)) return;
    const lw = j.leftWidth();
    switch (side(c, lw)) {
        .left, .right => |s| if (try onOneSided(a, j, c, s)) return,
        .both => if (isOr(c)) {
            const split = try splitOr(a, c, lw);
            for (split.common) |x| try addOn(a, j, x);
            const rest = split.remainder orelse return;
            if (side(rest, lw) != .both) return addOn(a, j, rest);
            if (split.left) |f| _ = try onOneSided(a, j, f, .left);
            if (split.right) |f| _ = try onOneSided(a, j, f, .right);
            return j.pending.append(a, rest);
        },
        .none => {},
    }
    try j.pending.append(a, c);
}

/// Splits the conditions of `j` and the joins below it into keys and
/// residuals: an equality between an expression over the left columns
/// only and one over the right columns only is a key pair. Keys and
/// residual already there are kept (the new keys follow them), so it can
/// run again after more conjuncts were pushed.
pub fn finish(a: std.mem.Allocator, j: *Join) Error!void {
    if (j.left.source == .join) try finish(a, j.left.source.join);
    if (j.right.source == .join) try finish(a, j.right.source.join);
    if (j.pending.items.len == 0) return;
    const lw = j.leftWidth();
    var left_keys: std.ArrayList(*const Expr) = .empty;
    var right_keys: std.ArrayList(*const Expr) = .empty;
    try left_keys.appendSlice(a, j.left_keys);
    try right_keys.appendSlice(a, j.right_keys);
    var residual: ?*const Expr = j.residual;
    for (j.pending.items) |c| {
        if (isTrue(c)) continue;
        if (c.kind == .compare and c.kind.compare.op == .eq) {
            const x = c.kind.compare.left;
            const y = c.kind.compare.right;
            const sx = side(x, lw);
            const sy = side(y, lw);
            if ((sx == .left and sy == .right) or (sx == .right and sy == .left)) {
                const l = if (sx == .left) x else y;
                const r = if (sx == .left) y else x;
                try left_keys.append(a, l);
                try right_keys.append(a, try shift(a, r, lw));
                continue;
            }
        }
        residual = try andOf(a, residual, c);
    }
    j.left_keys = left_keys.items;
    j.right_keys = right_keys.items;
    j.residual = residual;
    j.pending = .empty;
}

/// Sets the `read` flags of the Parquet sources in and under `source`,
/// given which of its columns the query uses (design D4, last paragraph).
pub fn markRead(a: std.mem.Allocator, source: *bound.Source, used: []const bool) Error!void {
    switch (source.*) {
        .parquet => |*p| p.read = used,
        // `used` may count a position column after the table's.
        .table => |*t| t.read = used,
        .join => |j| {
            const lw = j.leftWidth();
            const rw = j.rightWidth();
            const pair = try a.alloc(bool, lw + rw);
            @memcpy(pair, used[0 .. lw + rw]);
            for (j.merged, used[lw + rw ..]) |m, u| {
                if (u) markColumns(m, pair);
            }
            if (j.residual) |r| markColumns(r, pair);
            for (j.left_keys) |k| markColumns(k, pair[0..lw]);
            for (j.right_keys) |k| markColumns(k, pair[lw..]);
            try markInput(a, j.left, pair[0..lw]);
            try markInput(a, j.right, pair[lw..]);
        },
        .one_row, .values, .query, .cte, .domain, .set_operation, .recursive, .working, .generate => {},
    }
}

fn markInput(a: std.mem.Allocator, q: *bound.Query, used_in: []const bool) Error!void {
    const used = try a.dupe(bool, used_in);
    if (q.filter) |f| markColumns(f, used);
    try markRead(a, &q.source, used);
}

// Tests ------------------------------------------------------------------

const testing = std.testing;

const T = struct {
    arena: std.heap.ArenaAllocator,

    fn a(t: *T) std.mem.Allocator {
        return t.arena.allocator();
    }

    fn col(t: *T, i: u32) *const Expr {
        const p = t.a().create(Expr) catch unreachable;
        p.* = .{ .type = .bigint, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = i } };
        return p;
    }

    fn eq(t: *T, x: *const Expr, y: *const Expr) *const Expr {
        const p = t.a().create(Expr) catch unreachable;
        p.* = .{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .compare = .{ .op = .eq, .left = x, .right = y } } };
        return p;
    }

    fn input(t: *T, width: usize) *bound.Query {
        const q = t.a().create(bound.Query) catch unreachable;
        const columns = t.a().alloc(bound.Column, width) catch unreachable;
        for (columns) |*c| c.* = .{ .name = "c", .type = .bigint };
        q.* = .{ .source = .{ .values = &.{} }, .source_types = &.{}, .filter = null, .projections = &.{}, .columns = columns };
        return q;
    }

    fn join(t: *T, kind: @import("../sql/ast.zig").JoinKind, lw: usize, rw: usize) *Join {
        const j = t.a().create(Join) catch unreachable;
        j.* = .{ .kind = kind, .left = t.input(lw), .right = t.input(rw) };
        return j;
    }
};

test "WHERE pushdown follows the table of design D4 for every join kind" {
    var t: T = .{ .arena = .init(testing.allocator) };
    defer t.arena.deinit();
    const Case = struct { kind: @import("../sql/ast.zig").JoinKind, left: bool, right: bool, both: bool };
    // Whether a left-only, right-only and two-sided conjunct leaves the level.
    for ([_]Case{
        .{ .kind = .inner, .left = true, .right = true, .both = true },
        .{ .kind = .cross, .left = true, .right = true, .both = true },
        .{ .kind = .left, .left = true, .right = false, .both = false },
        .{ .kind = .right, .left = false, .right = true, .both = false },
        .{ .kind = .full, .left = false, .right = false, .both = false },
    }) |case| {
        const j = t.join(case.kind, 2, 2);
        const l = t.eq(t.col(0), t.col(1));
        const r = t.eq(t.col(2), t.col(3));
        const b = t.eq(t.col(1), t.col(2));
        try testing.expectEqual(case.left, try pushWhere(t.a(), j, l) == null);
        try testing.expectEqual(case.right, try pushWhere(t.a(), j, r) == null);
        try testing.expectEqual(case.both, try pushWhere(t.a(), j, b) == null);
        // Nothing is pushed into a NULL-supplying side.
        try testing.expectEqual(case.left, j.left.filter != null);
        try testing.expectEqual(case.right, j.right.filter != null);
        // Pushed into the right input: its own column indexes.
        if (j.right.filter) |f| try testing.expectEqual(0, f.kind.compare.left.kind.column);
        // A constant conjunct stays above.
        const k = try t.a().create(Expr);
        k.* = .{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .{ .boolean = false } } };
        try testing.expect(try pushWhere(t.a(), j, k) != null);
    }
}

test "ON pushdown: only into an input whose rows the conjunct cannot remove" {
    var t: T = .{ .arena = .init(testing.allocator) };
    defer t.arena.deinit();
    const Case = struct { kind: @import("../sql/ast.zig").JoinKind, left: bool, right: bool };
    for ([_]Case{
        .{ .kind = .inner, .left = true, .right = true },
        .{ .kind = .left, .left = false, .right = true },
        .{ .kind = .right, .left = true, .right = false },
        .{ .kind = .full, .left = false, .right = false },
    }) |case| {
        const j = t.join(case.kind, 1, 1);
        try addOn(t.a(), j, t.eq(t.col(0), t.col(0)));
        try addOn(t.a(), j, t.eq(t.col(1), t.col(1)));
        try testing.expectEqual(case.left, j.left.filter != null);
        try testing.expectEqual(case.right, j.right.filter != null);
        try testing.expectEqual(@as(usize, @intFromBool(!case.left)) + @intFromBool(!case.right), j.pending.items.len);
    }
}

test "condition split: keys with shifted indexes, residual for the rest; nested pushdown" {
    var t: T = .{ .arena = .init(testing.allocator) };
    defer t.arena.deinit();
    // (L(2) JOIN R(2)) as the left input of an outer inner join with S(1).
    const inner = t.join(.inner, 2, 2);
    const outer = t.join(.inner, 4, 1);
    outer.left.source = .{ .join = inner };
    // WHERE c1 = c2 (both sides of the inner join), c3 = c4 (a key of the
    // outer join, reversed), c0 < c4 (a residual of the outer join).
    const lt = try t.a().create(Expr);
    lt.* = .{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .compare = .{ .op = .lt, .left = t.col(0), .right = t.col(4) } } };
    for ([_]*const Expr{ t.eq(t.col(1), t.col(2)), t.eq(t.col(4), t.col(3)), lt }) |c| {
        try testing.expect(try pushWhere(t.a(), outer, c) == null);
    }
    try finish(t.a(), outer);
    try testing.expectEqual(1, inner.left_keys.len);
    try testing.expectEqual(1, inner.left_keys[0].kind.column);
    try testing.expectEqual(0, inner.right_keys[0].kind.column);
    try testing.expect(inner.residual == null);
    try testing.expectEqual(3, outer.left_keys[0].kind.column);
    try testing.expectEqual(0, outer.right_keys[0].kind.column);
    try testing.expect(outer.residual.?.kind.compare.op == .lt);
    // Without an equality: no keys (nested loop).
    const nl = t.join(.left, 1, 1);
    try addOn(t.a(), nl, lt);
    try finish(t.a(), nl);
    try testing.expectEqual(0, nl.left_keys.len);
    try testing.expect(nl.residual != null);
}

fn logicOf(t: *T, is_and: bool, x: *const Expr, y: *const Expr) *const Expr {
    return (if (is_and) andOf(t.a(), x, y) else orOf(t.a(), x, y)) catch unreachable;
}

fn constTrue(t: *T) *const Expr {
    const p = t.a().create(Expr) catch unreachable;
    p.* = .{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .{ .boolean = true } } };
    return p;
}

test "splitOr: common conjuncts, nested ORs, duplicates, absorption" {
    var t: T = .{ .arena = .init(testing.allocator) };
    defer t.arena.deinit();
    // Pair row: left c0, c1; right c2, c3.
    const key = t.eq(t.col(0), t.col(2));
    const l1 = t.eq(t.col(1), t.col(1));
    const r1 = t.eq(t.col(3), t.col(3));
    const r2 = t.eq(t.col(2), t.col(3));

    // (key AND l1) OR ((key AND r1) OR (r2 AND key)): nested ORs flattened,
    // the common key found at any position; equal by tree, not by pointer.
    const c = logicOf(&t, false, logicOf(&t, true, key, l1), logicOf(&t, false, logicOf(&t, true, t.eq(t.col(0), t.col(2)), r1), logicOf(&t, true, r2, key)));
    const s = try splitOr(t.a(), c, 2);
    try testing.expectEqual(1, s.common.len);
    try testing.expect(bound.sameExpr(key, s.common[0]));
    // The rest: l1 OR r1 OR r2, which is two-sided; its first branch has
    // no right conjunct and its others no left one: no derived filters.
    try testing.expect(bound.sameExpr(logicOf(&t, false, logicOf(&t, false, l1, r1), r2), s.remainder.?));
    try testing.expect(s.left == null and s.right == null);

    // A conjunct twice in one branch: taken out once, the other copy stays.
    const d = logicOf(&t, false, logicOf(&t, true, key, logicOf(&t, true, key, l1)), logicOf(&t, true, key, r1));
    const sd = try splitOr(t.a(), d, 2);
    try testing.expectEqual(1, sd.common.len);
    try testing.expect(bound.sameExpr(logicOf(&t, false, logicOf(&t, true, key, l1), r1), sd.remainder.?));

    // Absorption: key OR (key AND l1) is key.
    const ab = try splitOr(t.a(), logicOf(&t, false, key, logicOf(&t, true, key, l1)), 2);
    try testing.expectEqual(1, ab.common.len);
    try testing.expect(ab.remainder == null);

    // Nothing in common: the OR itself is the rest.
    const n = logicOf(&t, false, l1, r1);
    const sn = try splitOr(t.a(), n, 2);
    try testing.expectEqual(0, sn.common.len);
    try testing.expectEqual(n, sn.remainder.?);
}

test "splitOr: derived filters for each side" {
    var t: T = .{ .arena = .init(testing.allocator) };
    defer t.arena.deinit();
    const l1 = t.eq(t.col(0), t.col(0));
    const l2 = t.eq(t.col(1), t.col(1));
    const r1 = t.eq(t.col(2), t.col(2));
    const r2 = t.eq(t.col(3), t.col(3));
    const both = t.eq(t.col(1), t.col(3));
    // (l1 AND r1 AND l2) OR (both AND r2 AND TRUE): left needs a conjunct
    // in every branch (the second has none: only a two-sided one and a
    // constant, which counts for no side); right is r1 OR r2.
    const c = logicOf(&t, false, logicOf(&t, true, logicOf(&t, true, l1, r1), l2), logicOf(&t, true, logicOf(&t, true, both, r2), constTrue(&t)));
    const s = try splitOr(t.a(), c, 2);
    try testing.expect(s.left == null);
    try testing.expect(bound.sameExpr(logicOf(&t, false, r1, r2), s.right.?));
    // (l1 AND l2 AND r1) OR (l3 AND r2): left is (l1 AND l2) OR l3.
    const l3 = t.eq(t.col(0), t.col(1));
    const e = logicOf(&t, false, logicOf(&t, true, logicOf(&t, true, l1, l2), r1), logicOf(&t, true, l3, r2));
    const se = try splitOr(t.a(), e, 2);
    try testing.expectEqual(0, se.common.len);
    try testing.expect(bound.sameExpr(logicOf(&t, false, logicOf(&t, true, l1, l2), l3), se.left.?));
    try testing.expect(bound.sameExpr(logicOf(&t, false, r1, r2), se.right.?));
    // After a common conjunct: (both AND l1 AND r1) OR (both AND l2 AND r2)
    // keeps both as common, and derives l1 OR l2 and r1 OR r2.
    const f = logicOf(&t, false, logicOf(&t, true, logicOf(&t, true, both, l1), r1), logicOf(&t, true, logicOf(&t, true, both, l2), r2));
    const sf = try splitOr(t.a(), f, 2);
    try testing.expectEqual(1, sf.common.len);
    try testing.expect(bound.sameExpr(logicOf(&t, false, l1, l2), sf.left.?));
    try testing.expect(bound.sameExpr(logicOf(&t, false, r1, r2), sf.right.?));
    // A one-sided rest derives nothing (it is pushed as a whole).
    const g = logicOf(&t, false, logicOf(&t, true, both, l1), logicOf(&t, true, both, l2));
    const sg = try splitOr(t.a(), g, 2);
    try testing.expect(sg.left == null and sg.right == null);
    try testing.expect(bound.sameExpr(logicOf(&t, false, l1, l2), sg.remainder.?));
}

test "OR conjuncts: derived filters follow the pushdown tables" {
    var t: T = .{ .arena = .init(testing.allocator) };
    defer t.arena.deinit();
    // (l1 AND r1) OR (l2 AND r2) derives l1 OR l2 for the left and r1 OR
    // r2 for the right; the OR itself stays in the condition or above.
    const Case = struct { kind: @import("../sql/ast.zig").JoinKind, where_left: bool, where_right: bool, on_left: bool, on_right: bool };
    for ([_]Case{
        .{ .kind = .inner, .where_left = true, .where_right = true, .on_left = true, .on_right = true },
        .{ .kind = .cross, .where_left = true, .where_right = true, .on_left = true, .on_right = true },
        .{ .kind = .left, .where_left = true, .where_right = false, .on_left = false, .on_right = true },
        .{ .kind = .right, .where_left = false, .where_right = true, .on_left = true, .on_right = false },
        .{ .kind = .full, .where_left = false, .where_right = false, .on_left = false, .on_right = false },
    }) |case| {
        const c = logicOf(&t, false, logicOf(&t, true, t.eq(t.col(0), t.col(0)), t.eq(t.col(2), t.col(2))), logicOf(&t, true, t.eq(t.col(1), t.col(1)), t.eq(t.col(3), t.col(3))));
        const w = t.join(case.kind, 2, 2);
        const stays = try pushWhere(t.a(), w, c);
        try testing.expectEqual(case.where_left, w.left.filter != null);
        try testing.expectEqual(case.where_right, w.right.filter != null);
        const inner = case.kind == .inner or case.kind == .cross;
        try testing.expectEqual(inner, stays == null);
        try testing.expectEqual(@as(usize, @intFromBool(inner)), w.pending.items.len);
        // Pushed into the right input: its own column indexes.
        if (w.right.filter) |f| try testing.expectEqual(0, f.kind.logic.left.kind.compare.left.kind.column);

        const o = t.join(case.kind, 2, 2);
        try addOn(t.a(), o, c);
        try testing.expectEqual(case.on_left, o.left.filter != null);
        try testing.expectEqual(case.on_right, o.right.filter != null);
        try testing.expectEqual(1, o.pending.items.len);
    }
    // A common condition over the NULL-supplying side stays above.
    const lj = t.join(.left, 1, 1);
    const k = t.eq(t.col(1), t.col(1));
    const stays = try pushWhere(t.a(), lj, logicOf(&t, false, logicOf(&t, true, t.eq(t.col(0), t.col(0)), k), logicOf(&t, true, t.eq(t.col(0), t.col(1)), k)));
    try testing.expect(lj.right.filter == null);
    try testing.expect(lj.left.filter == null);
    try testing.expect(stays.?.kind == .logic and stays.?.kind.logic.is_and);
}
