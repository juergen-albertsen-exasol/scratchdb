//! Decorrelation (design D5 of zig-correlated-subqueries): rewrites a
//! bound query whose expressions use parameters (`.param` nodes, the outer
//! values of a correlated subquery or LATERAL input) into a query over a
//! *domain*: the rows of distinct parameter tuples, read from a domain
//! slot (`Source.domain`). The result's first columns are the domain
//! columns, followed by the query's own; for every domain row `d`, the
//! rows that start with `d` (compared null-safely) are exactly the rows of
//! the query with its parameters set to `d`.
//!
//! Per query level that uses a parameter, in itself or in its source:
//! - an uncorrelated source becomes `domain ⋈ source` (its build side kept
//!   across runs), with `WHERE` pushed into that join, or the domain
//!   itself for a level without `FROM`;
//! - a correlated derived table, CTE body or `VALUES` list is rewritten
//!   recursively; a correlated join gets domain columns on the inputs that
//!   need them, joined null-safely;
//! - an ungrouped aggregation gets the domain as `GROUP BY` keys over
//!   `domain LEFT JOIN source`, with `WHERE` as the join condition and a
//!   mask column, so that a domain row without matches still has its row
//!   (`count(*)` = 0);
//! - `ORDER BY` with `LIMIT`/`OFFSET` sorts by the domain first and limits
//!   per domain row; `ORDER BY` without them is dropped.
//! Bound objects that are not rewritten are shared, never changed.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("bound.zig");
const joins = @import("joins.zig");
const SqlType = types.SqlType;
const Expr = bound.Expr;
const Query = bound.Query;

pub const Error = error{OutOfMemory};

const no_span: bound.Span = .{ .start = 0, .end = 0 };

pub const Context = struct {
    arena: std.mem.Allocator,
    /// The plan's counter of kept build sides.
    kept_builds: *u32,
    /// The domain slot the result reads.
    domain: u32,
    /// The parameters' types: the domain columns.
    params: []const SqlType,

    /// The decorrelated form of `q`.
    pub fn query(c: *Context, q: *const Query) Error!*const Query {
        return c.level(q);
    }

    fn width(c: *const Context) u32 {
        return @intCast(c.params.len);
    }

    // Construction ----------------------------------------------------------

    fn newExpr(c: *Context, e: Expr) Error!*const Expr {
        const p = try c.arena.create(Expr);
        p.* = e;
        return p;
    }

    fn column(c: *Context, t: SqlType, i: u32) Error!*const Expr {
        return c.newExpr(.{ .type = t, .span = no_span, .kind = .{ .column = i } });
    }

    fn identity(c: *Context, column_types: []const SqlType) Error![]const *const Expr {
        const out = try c.arena.alloc(*const Expr, column_types.len);
        for (out, column_types, 0..) |*o, t, i| o.* = try c.column(t, @intCast(i));
        return out;
    }

    fn unnamed(c: *Context, column_types: []const SqlType) Error![]const bound.Column {
        const out = try c.arena.alloc(bound.Column, column_types.len);
        for (out, column_types) |*o, t| o.* = .{ .name = "", .type = t };
        return out;
    }

    fn keep(c: *Context) u32 {
        const slot = c.kept_builds.*;
        c.kept_builds.* += 1;
        return slot;
    }

    /// The domain rows: one column per parameter.
    fn domainLevel(c: *Context) Error!*Query {
        const q = try c.arena.create(Query);
        q.* = .{
            .source = .{ .domain = c.domain },
            .source_types = c.params,
            .filter = null,
            .projections = try c.identity(c.params),
            .columns = try c.unnamed(c.params),
        };
        return q;
    }

    /// A level passing `source`'s rows on, optionally with a constant TRUE
    /// marker column after them. A join source gets a level of its own
    /// below, so that conjuncts pushed into the result never reach (and
    /// change) a join that is not ours.
    fn wrap(c: *Context, from: bound.Source, source_types: []const SqlType, marker: bool) Error!*Query {
        var src = from;
        if (from == .join) {
            const below = try c.arena.create(Query);
            below.* = .{ .source = from, .source_types = source_types, .filter = null, .projections = try c.identity(source_types), .columns = try c.unnamed(source_types) };
            src = .{ .query = below };
        }
        const out_types = try c.arena.alloc(SqlType, source_types.len + @intFromBool(marker));
        @memcpy(out_types[0..source_types.len], source_types);
        const projections = try c.arena.alloc(*const Expr, out_types.len);
        for (projections[0..source_types.len], source_types, 0..) |*o, t, i| o.* = try c.column(t, @intCast(i));
        if (marker) {
            out_types[source_types.len] = .boolean;
            projections[source_types.len] = try c.newExpr(.{ .type = .boolean, .span = no_span, .kind = .{ .constant = .{ .boolean = true } } });
        }
        const q = try c.arena.create(Query);
        q.* = .{ .source = src, .source_types = source_types, .filter = null, .projections = projections, .columns = try c.unnamed(out_types) };
        return q;
    }

    fn newJoin(c: *Context, kind: @import("../sql/ast.zig").JoinKind, left: *Query, right: *Query) Error!*bound.Join {
        const j = try c.arena.create(bound.Join);
        j.* = .{ .kind = kind, .left = left, .right = right };
        return j;
    }

    fn concatTypes(c: *Context, x: []const SqlType, y: []const SqlType) Error![]const SqlType {
        return std.mem.concat(c.arena, SqlType, &.{ x, y });
    }

    fn columnTypes(c: *Context, columns: []const bound.Column) Error![]const SqlType {
        const out = try c.arena.alloc(SqlType, columns.len);
        for (out, columns) |*t, col| t.* = col.type;
        return out;
    }

    /// `old i → offset + i` for `n` columns.
    fn offsetMap(c: *Context, n: usize, offset: u32) Error![]const u32 {
        const out = try c.arena.alloc(u32, n);
        for (out, 0..) |*o, i| o.* = offset + @as(u32, @intCast(i));
        return out;
    }

    // Levels ----------------------------------------------------------------

    /// The decorrelated form of one level (steps 2 to 5).
    fn level(c: *Context, q: *const Query) Error!*Query {
        const a = c.arena;
        const p = c.width();
        // A level with a set without keys returns its row also for a
        // domain row without matches (design D7 of grouping-extensions).
        const ungrouped = if (q.aggregation) |g| g.hasEmptySet(0) else false;
        const src = try c.source(q, ungrouped);
        const m: Map = .{ .columns = src.map, .domain = src.domain };
        var out = q.*;
        out.source = src.source;
        out.source_types = src.types;
        out.filter = if (src.where_done) src.filter else if (q.filter) |f| try mapExpr(a, f, &m) else null;

        // The map from the level's row (the source row, or the grouped
        // row) to the new one, and where the domain columns are in it.
        var row_map = m;
        var row_domain = src.domain;
        if (q.aggregation) |g| {
            const keys = try a.alloc(*const Expr, p + g.keys.len);
            for (keys[0..p], c.params, 0..) |*k, t, i| k.* = try c.column(t, src.domain + @as(u32, @intCast(i)));
            for (keys[p..], g.keys) |*k, old| k.* = try mapExpr(a, old, &m);
            const aggregates = try a.alloc(bound.AggregateCall, g.aggregates.len);
            for (aggregates, g.aggregates) |*n, old| {
                n.* = old;
                n.args = try mapAll(a, old.args, &m);
                n.filter = if (old.filter) |f| try mapExpr(a, f, &m) else null;
            }
            // Every grouping set groups per domain row.
            const sets = try a.alloc([]const u32, g.sets.len);
            for (sets, g.sets) |*o, old| {
                const set = try a.alloc(u32, p + old.len);
                for (set[0..p], 0..) |*k, i| k.* = @intCast(i);
                for (set[p..], old) |*k, i| k.* = i + p;
                o.* = set;
            }
            const ng = try a.create(bound.Aggregation);
            ng.* = .{ .keys = keys, .aggregates = aggregates, .sets = sets, .mask = src.mask, .mask_keys = p };
            out.aggregation = ng;
            // Over the grouped row, whose first columns are now the domain.
            row_map = .{ .columns = try c.offsetMap(g.keys.len + g.aggregates.len, p), .domain = 0 };
            row_domain = 0;
            out.having = if (q.having) |h| try mapExpr(a, h, &row_map) else null;
        }
        if (q.window) |w| {
            // Each domain row gets its own partitions (design D7 of
            // zig-window-functions): the domain columns are the first
            // inputs and the first partition keys.
            out.window = try c.window(w, &row_map, row_domain);
            row_map = .{ .columns = try c.offsetMap(w.inputs.len + w.calls.len, p), .domain = 0 };
            row_domain = 0;
        }
        out.qualify = if (q.qualify) |e| try mapExpr(a, e, &row_map) else null;
        if (q.unnest) |u| {
            // The domain columns pass through the expansion right after
            // the lists (design D3 of unnest-and-series).
            const k = u.lists;
            const inputs = try a.alloc(*const Expr, u.inputs.len + p);
            for (inputs[0..k], u.inputs[0..k]) |*in, old| in.* = try mapExpr(a, old, &row_map);
            for (inputs[k .. k + p], c.params, 0..) |*in, t, i| in.* = try c.column(t, row_domain + @as(u32, @intCast(i)));
            for (inputs[k + p ..], u.inputs[k..]) |*in, old| in.* = try mapExpr(a, old, &row_map);
            const nu = try a.create(bound.Unnest);
            nu.* = .{ .inputs = inputs, .lists = k };
            out.unnest = nu;
            const columns = try a.alloc(u32, u.inputs.len);
            for (columns, 0..) |*col, j| col.* = if (j < k) @intCast(j) else @intCast(j + p);
            row_map = .{ .columns = columns, .domain = k };
            row_domain = k;
        }
        // DISTINCT ON per domain row: the domain columns are its first keys
        // (design D6 of row-selection-conveniences).
        if (q.distinct_on.len > 0) {
            const keys = try a.alloc(u32, p + q.distinct_on.len);
            for (keys[0..p], 0..) |*k, i| k.* = @intCast(i);
            for (keys[p..], q.distinct_on) |*k, old| k.* = old + p;
            out.distinct_on = keys;
        }
        var projections: std.ArrayList(*const Expr) = .empty;
        for (c.params, 0..) |t, i| try projections.append(a, try c.column(t, row_domain + @as(u32, @intCast(i))));
        for (q.projections) |e| try projections.append(a, try mapExpr(a, e, &row_map));
        const columns = try a.alloc(bound.Column, p + q.columns.len);
        for (columns[0..p], c.params) |*col, t| col.* = .{ .name = "", .type = t };
        @memcpy(columns[p..], q.columns);
        out.columns = columns;

        const limited = q.limit != null or q.offset != null;
        if (limited or (q.distinct_on.len > 0 and q.order.len > 0)) {
            // Per domain row: sort by the domain first, limit per group.
            // DISTINCT ON keeps the first row per key in ORDER BY order.
            const order = try a.alloc(bound.SortKey, p + q.order.len);
            for (order[0..p], 0..) |*k, i| k.* = .{ .column = @intCast(i), .descending = false, .nulls_first = false };
            for (order[p..], q.order) |*k, old| k.* = .{ .column = old.column + p, .descending = old.descending, .nulls_first = old.nulls_first };
            out.order = order;
            out.limit_groups = if (limited) p else 0;
            out.projections = projections.items;
        } else if (q.distinct_on.len > 0) {
            // Its keys may be hidden projections.
            out.order = &.{};
            out.projections = projections.items;
        } else {
            // A subquery's row order is not observable.
            out.order = &.{};
            out.hidden = 0;
            out.projections = projections.items[0 .. p + q.columns.len];
        }
        const result = try a.create(Query);
        result.* = out;
        return result;
    }

    /// A level's window over the new level row (`m`, domain columns at
    /// `domain`): the domain columns first in its inputs and partitions.
    fn window(c: *Context, w: *const bound.Window, m: *const Map, domain: u32) Error!*const bound.Window {
        const a = c.arena;
        const p = c.width();
        const inputs = try a.alloc(*const Expr, p + w.inputs.len);
        for (inputs[0..p], c.params, 0..) |*in, t, i| in.* = try c.column(t, domain + @as(u32, @intCast(i)));
        for (inputs[p..], w.inputs) |*in, old| in.* = try mapExpr(a, old, m);
        const shift: Map = .{ .columns = try c.offsetMap(w.inputs.len, p), .domain = 0 };
        const calls = try a.alloc(bound.WindowCall, w.calls.len);
        for (calls, w.calls) |*n, old| {
            n.* = old;
            n.args = try mapAll(a, old.args, &shift);
            if (old.function == .aggregate) {
                var agg = old.function.aggregate;
                agg.args = n.args[0..agg.args.len];
                if (agg.filter != null) agg.filter = n.args[agg.args.len];
                n.function = .{ .aggregate = agg };
            }
            const partition = try a.alloc(u32, p + old.partition.len);
            for (partition[0..p], 0..) |*k, i| k.* = @intCast(i);
            for (partition[p..], old.partition) |*k, i| k.* = i + p;
            n.partition = partition;
            const order = try a.alloc(bound.SortKey, old.order.len);
            for (order, old.order) |*k, o| k.* = .{ .column = o.column + p, .descending = o.descending, .nulls_first = o.nulls_first };
            n.order = order;
        }
        const out = try a.create(bound.Window);
        out.* = .{ .inputs = inputs, .calls = calls };
        return out;
    }

    /// A rewritten source.
    const Source = struct {
        source: bound.Source,
        types: []const SqlType,
        /// Per old source column: its index in the new source row.
        map: []const u32,
        /// The first domain column in the new source row.
        domain: u32,
        /// When `WHERE` went into the source: what remains for the level.
        where_done: bool = false,
        filter: ?*const Expr = null,
        /// The mask column of an ungrouped aggregation's left join.
        mask: ?u32 = null,
    };

    /// Step 1: the level's source with domain columns.
    fn source(c: *Context, q: *const Query, ungrouped: bool) Error!Source {
        const a = c.arena;
        const p = c.width();
        if (!sourceCorrelated(q.source)) {
            if (ungrouped) {
                const right = try c.wrap(q.source, q.source_types, true);
                return c.leftDomain(right, null, true, q.filter, try c.offsetMap(q.source_types.len, 0));
            }
            if (q.source == .one_row) {
                return .{ .source = .{ .domain = c.domain }, .types = c.params, .map = &.{}, .domain = 0 };
            }
            // domain ⋈ source, with WHERE pushed into the join.
            const right = try c.wrap(q.source, q.source_types, false);
            const j = try c.newJoin(.inner, try c.domainLevel(), right);
            j.keep_build = c.keep();
            const map = try c.offsetMap(q.source_types.len, p);
            var stays: ?*const Expr = null;
            if (q.filter) |f| {
                const m: Map = .{ .columns = map, .domain = 0 };
                var list: std.ArrayList(*const Expr) = .empty;
                try joins.conjuncts(a, try mapExpr(a, f, &m), &list);
                for (list.items) |conjunct| {
                    if (try joins.pushWhere(a, j, conjunct)) |s| stays = try joins.andOf(a, stays, s);
                }
            }
            try joins.finish(a, j);
            return .{ .source = .{ .join = j }, .types = try c.concatTypes(c.params, q.source_types), .map = map, .domain = 0, .where_done = true, .filter = stays };
        }
        const inner: Source = switch (q.source) {
            .query => |d| try c.fromLevel(try c.level(d)),
            .cte => |cte| try c.fromLevel(try c.level(cte.query)),
            .values => |rows| try c.fromLevel(try c.valuesLevel(rows, q.source_types)),
            .join => |j| try c.joinSource(j),
            .set_operation => |so| try c.setOperationSource(so, q.source_types),
            .generate => |g| try c.generateSource(g, q.source_types),
            // Never correlated; a correlated recursive CTE fails binding
            // (design D6 of recursive-ctes).
            .one_row, .parquet, .table, .domain, .working, .recursive => unreachable,
        };
        if (!ungrouped) return inner;
        // domain LEFT JOIN source', null-safe on the domain (step 4).
        const right = try c.wrap(inner.source, inner.types, true);
        return c.leftDomain(right, inner.domain, false, q.filter, inner.map);
    }

    /// A correlated set operation (design D8 of set-operations): both
    /// operands over the domain (an uncorrelated one as `domain ×
    /// operand`), so rows compare with their domain columns and each
    /// domain row gets its own set operation.
    fn setOperationSource(c: *Context, so: *const bound.SetOperation, source_types: []const SqlType) Error!Source {
        const left = if (correlated(so.left)) try c.level(so.left) else try c.domainCross(so.left);
        const right = if (correlated(so.right)) try c.level(so.right) else try c.domainCross(so.right);
        const out = try c.arena.create(bound.SetOperation);
        out.* = .{ .op = so.op, .all = so.all, .left = left, .right = right };
        return .{ .source = .{ .set_operation = out }, .types = try c.concatTypes(c.params, source_types), .map = try c.offsetMap(source_types.len, c.width()), .domain = 0 };
    }

    /// A correlated table function (design D1 of unnest-and-series): it
    /// runs once per domain row, its rows starting with that row.
    fn generateSource(c: *Context, g: *const bound.Generate, source_types: []const SqlType) Error!Source {
        const m: Map = .{ .columns = &.{}, .domain = 0 };
        const out = try c.arena.create(bound.Generate);
        out.* = .{ .kind = g.kind, .args = try mapAll(c.arena, g.args, &m), .ordinality = g.ordinality, .domain = c.domain };
        return .{ .source = .{ .generate = out }, .types = try c.concatTypes(c.params, source_types), .map = try c.offsetMap(source_types.len, c.width()), .domain = 0 };
    }

    fn fromLevel(c: *Context, d: *Query) Error!Source {
        return .{ .source = .{ .query = d }, .types = try c.columnTypes(d.columns), .map = try c.offsetMap(d.columns.len - c.params.len, c.width()), .domain = 0 };
    }

    /// `domain LEFT JOIN right ON WHERE` for an ungrouped aggregation:
    /// `right` ends with a marker column; `right_domain` is where its
    /// domain columns are (none for an uncorrelated input, which is then
    /// kept across runs); `inner_map` maps the level's old source columns
    /// to `right`'s.
    fn leftDomain(c: *Context, right: *Query, right_domain: ?u32, kept: bool, filter: ?*const Expr, inner_map: []const u32) Error!Source {
        const a = c.arena;
        const p = c.width();
        const j = try c.newJoin(.left, try c.domainLevel(), right);
        if (kept) j.keep_build = c.keep();
        if (right_domain) |rd| {
            const lk = try a.alloc(*const Expr, p);
            const rk = try a.alloc(*const Expr, p);
            for (lk, rk, c.params, 0..) |*l, *r, t, i| {
                l.* = try c.column(t, @intCast(i));
                r.* = try c.column(t, rd + @as(u32, @intCast(i)));
            }
            j.left_keys = lk;
            j.right_keys = rk;
            j.null_safe = p;
        }
        const map = try a.alloc(u32, inner_map.len);
        for (map, inner_map) |*o, i| o.* = p + i;
        if (filter) |f| {
            const m: Map = .{ .columns = map, .domain = 0 };
            var list: std.ArrayList(*const Expr) = .empty;
            try joins.conjuncts(a, try mapExpr(a, f, &m), &list);
            for (list.items) |conjunct| try joins.addOn(a, j, conjunct);
        }
        try joins.finish(a, j);
        const right_types = try c.columnTypes(right.columns);
        return .{
            .source = .{ .join = j },
            .types = try c.concatTypes(c.params, right_types),
            .map = map,
            .domain = 0,
            .where_done = true,
            .mask = p + @as(u32, @intCast(right_types.len - 1)),
        };
    }

    /// An uncorrelated query `q` as `domain × q`: domain columns, then
    /// `q`'s; `q`'s rows are kept across runs.
    fn domainCross(c: *Context, q: *const Query) Error!*Query {
        const q_types = try c.columnTypes(q.columns);
        const right = try c.wrap(.{ .query = q }, q_types, false);
        const j = try c.newJoin(.cross, try c.domainLevel(), right);
        j.keep_build = c.keep();
        const all = try c.concatTypes(c.params, q_types);
        const columns = try c.arena.alloc(bound.Column, all.len);
        for (columns[0..c.params.len], c.params) |*col, t| col.* = .{ .name = "", .type = t };
        @memcpy(columns[c.params.len..], q.columns);
        const out = try c.arena.create(Query);
        out.* = .{ .source = .{ .join = j }, .source_types = all, .filter = null, .projections = try c.identity(all), .columns = columns };
        return out;
    }

    /// A correlated `VALUES` list of `k` rows: `domain × (VALUES (0), ...,
    /// (k-1))` under a level of the domain columns and, per column, `CASE
    /// idx WHEN i THEN row_i[column] END`.
    fn valuesLevel(c: *Context, rows: []const []const *const Expr, column_types: []const SqlType) Error!*Query {
        const a = c.arena;
        const p = c.width();
        const idx_rows = try a.alloc([]const *const Expr, rows.len);
        for (idx_rows, 0..) |*r, i| {
            const one = try a.alloc(*const Expr, 1);
            one[0] = try c.newExpr(.{ .type = .bigint, .span = no_span, .kind = .{ .constant = .{ .int = @intCast(i) } } });
            r.* = one;
        }
        const idx_types = try a.dupe(SqlType, &.{.bigint});
        const idx = try a.create(Query);
        idx.* = .{ .source = .{ .values = idx_rows }, .source_types = idx_types, .filter = null, .projections = try c.identity(idx_types), .columns = try c.unnamed(idx_types) };
        const j = try c.newJoin(.cross, try c.domainLevel(), idx);
        j.keep_build = c.keep();
        const m: Map = .{ .columns = &.{}, .domain = 0 };
        const index = try c.column(.bigint, p);
        const projections = try a.alloc(*const Expr, p + column_types.len);
        for (projections[0..p], c.params, 0..) |*o, t, i| o.* = try c.column(t, @intCast(i));
        for (projections[p..], column_types, 0..) |*o, t, col| {
            const whens = try a.alloc(bound.When, rows.len);
            for (whens, rows, 0..) |*w, row, i| {
                const k = try c.newExpr(.{ .type = .bigint, .span = no_span, .kind = .{ .constant = .{ .int = @intCast(i) } } });
                w.* = .{
                    .condition = try c.newExpr(.{ .type = .boolean, .span = no_span, .kind = .{ .compare = .{ .op = .eq, .left = index, .right = k } } }),
                    .result = try mapExpr(a, row[col], &m),
                };
            }
            o.* = try c.newExpr(.{ .type = t, .span = no_span, .kind = .{ .case = .{ .whens = whens, .else_result = null } } });
        }
        const columns = try a.alloc(bound.Column, p + column_types.len);
        for (columns[0..p], c.params) |*col, t| col.* = .{ .name = "", .type = t };
        for (columns[p..], column_types, 0..) |*col, t, i| col.* = .{ .name = try std.fmt.allocPrint(a, "column{d}", .{i + 1}), .type = t };
        const out = try a.create(Query);
        out.* = .{ .source = .{ .join = j }, .source_types = try c.concatTypes(c.params, idx_types), .filter = null, .projections = projections, .columns = columns };
        return out;
    }

    /// A correlated join: domain columns on the inputs that need them,
    /// joined null-safely when both have them.
    fn joinSource(c: *Context, j: *const bound.Join) Error!Source {
        const a = c.arena;
        const p = c.width();
        const lw = j.leftWidth();
        const rw = j.rightWidth();
        const mw: u32 = @intCast(j.merged.len);
        const corr_l = correlated(j.left);
        const corr_r = correlated(j.right);
        var need_l = corr_l or anyParam(j.left_keys);
        var need_r = corr_r or anyParam(j.right_keys);
        switch (j.kind) {
            .inner, .cross => if (!need_l and !need_r) {
                need_l = true;
            },
            .left => need_l = true,
            .right => need_r = true,
            .full => {
                need_l = true;
                need_r = true;
            },
        }
        const left = if (!need_l) j.left else if (corr_l) try c.level(j.left) else try c.domainCross(j.left);
        const right = if (!need_r) j.right else if (corr_r) try c.level(j.right) else try c.domainCross(j.right);
        const pl: u32 = if (need_l) p else 0;
        const pr: u32 = if (need_r) p else 0;
        const lw2 = lw + pl;
        const rw2 = rw + pr;
        const both = need_l and need_r;

        const nj = try a.create(bound.Join);
        nj.* = j.*;
        nj.left = left;
        nj.right = right;
        nj.pending = .empty;
        if (both and nj.kind == .cross) nj.kind = .inner;
        // Keys: the domain pairs first (null-safe), then the old ones.
        const lm: Map = .{ .columns = try c.offsetMap(lw, pl), .domain = 0 };
        const rm: Map = .{ .columns = try c.offsetMap(rw, pr), .domain = 0 };
        const extra: u32 = if (both) p else 0;
        const lk = try a.alloc(*const Expr, extra + j.left_keys.len);
        const rk = try a.alloc(*const Expr, extra + j.right_keys.len);
        for (0..extra) |i| {
            lk[i] = try c.column(c.params[i], @intCast(i));
            rk[i] = try c.column(c.params[i], @intCast(i));
        }
        for (lk[extra..], j.left_keys) |*o, e| o.* = try mapExpr(a, e, &lm);
        for (rk[extra..], j.right_keys) |*o, e| o.* = try mapExpr(a, e, &rm);
        nj.left_keys = lk;
        nj.right_keys = rk;
        nj.null_safe = extra + j.null_safe;
        // The pair row and the output row.
        const map = try a.alloc(u32, lw + rw + mw);
        for (map, 0..) |*o, ii| {
            const i: u32 = @intCast(ii);
            o.* = if (i < lw) pl + i else if (i < lw + rw) lw2 + pr + (i - lw) else lw2 + rw2 + (i - lw - rw);
        }
        const domain: u32 = if (j.kind == .full) lw2 + rw2 + mw else if (need_l) 0 else lw2;
        const pm: Map = .{ .columns = map, .domain = if (need_l) 0 else lw2 };
        nj.residual = if (j.residual) |r| try mapExpr(a, r, &pm) else null;
        const merged = try a.alloc(*const Expr, j.merged.len + if (j.kind == .full) p else 0);
        for (merged[0..j.merged.len], j.merged) |*o, e| o.* = try mapExpr(a, e, &pm);
        if (j.kind == .full) {
            for (merged[j.merged.len..], c.params, 0..) |*o, t, ii| {
                const i: u32 = @intCast(ii);
                const args = try a.dupe(*const Expr, &.{ try c.column(t, i), try c.column(t, lw2 + i) });
                o.* = try c.newExpr(.{ .type = t, .span = no_span, .kind = .{ .call = .{ .function = .coalesce, .args = args } } });
            }
        }
        nj.merged = merged;
        // An unchanged right input is uncorrelated: keep its build side.
        if (!need_r and j.lateral == null and j.keep_build == null and nj.kind != .right and nj.kind != .full) nj.keep_build = c.keep();

        const row_types = try a.alloc(SqlType, lw2 + rw2 + merged.len);
        for (row_types[0..lw2], left.columns) |*t, col| t.* = col.type;
        for (row_types[lw2..][0..rw2], right.columns) |*t, col| t.* = col.type;
        for (row_types[lw2 + rw2 ..], merged) |*t, e| t.* = e.type;
        return .{ .source = .{ .join = nj }, .types = row_types, .map = map, .domain = domain };
    }
};

// Correlation --------------------------------------------------------------

fn visitParam(found: *bool, e: *const Expr) void {
    if (e.kind == .param) {
        found.* = true;
        return;
    }
    joins.eachChild(e, found, visitParam);
}

/// Whether `e` uses a parameter (also as a nested subquery's parameter).
pub fn hasParam(e: *const Expr) bool {
    var found = false;
    visitParam(&found, e);
    return found;
}

fn anyParam(exprs: []const *const Expr) bool {
    for (exprs) |e| {
        if (hasParam(e)) return true;
    }
    return false;
}

fn optParam(e: ?*const Expr) bool {
    return if (e) |x| hasParam(x) else false;
}

/// Whether a parameter occurs in `q`'s expressions or, recursively, in its
/// source.
pub fn correlated(q: *const Query) bool {
    if (optParam(q.filter) or optParam(q.having) or optParam(q.qualify) or optParam(q.limit) or optParam(q.offset)) return true;
    if (anyParam(q.projections)) return true;
    if (q.aggregation) |g| {
        if (anyParam(g.keys)) return true;
        for (g.aggregates) |call| {
            if (anyParam(call.args) or optParam(call.filter)) return true;
        }
    }
    if (q.window) |w| {
        if (anyParam(w.inputs)) return true;
    }
    if (q.unnest) |u| {
        if (anyParam(u.inputs)) return true;
    }
    return sourceCorrelated(q.source);
}

fn sourceCorrelated(s: bound.Source) bool {
    return switch (s) {
        .one_row, .parquet, .table, .domain, .working => false,
        .values => |rows| for (rows) |row| {
            if (anyParam(row)) break true;
        } else false,
        .query => |q| correlated(q),
        .cte => |cte| correlated(cte.query),
        .join => |j| correlated(j.left) or correlated(j.right) or anyParam(j.left_keys) or
            anyParam(j.right_keys) or optParam(j.residual) or anyParam(j.merged),
        .set_operation => |so| correlated(so.left) or correlated(so.right),
        .recursive => |r| correlated(r.anchor) or correlated(r.step),
        .generate => |g| anyParam(g.args),
    };
}

// Expressions --------------------------------------------------------------

/// Where a level's old columns and its parameters are in the new row.
pub const Map = struct {
    /// Per old column: its new index.
    columns: []const u32,
    /// The index of the first domain column (parameter 0).
    domain: u32,
    /// Instead: parameters renumbered, columns unchanged (`remap`).
    params: ?[]const u32 = null,
    /// Parameters stay as they are (the binder's window rewrite).
    keep_params: bool = false,
    /// Window placeholder `j` becomes column `window_base + j` (the
    /// binder's window rewrite); without, placeholders stay.
    window_base: ?u32 = null,
    /// A select-list `unnest` call becomes the column its `option`
    /// names, its argument dropped (the binder's unnest rewrite, design
    /// D3 of unnest-and-series).
    unnest: bool = false,
};

/// A copy of `e` with columns moved and parameters replaced by domain
/// columns, also in nested subqueries' parameters.
pub fn mapExpr(a: std.mem.Allocator, e: *const Expr, m: *const Map) Error!*const Expr {
    var out = e.*;
    switch (e.kind) {
        .constant, .aggregate => return e,
        .window => |j| {
            const base = m.window_base orelse return e;
            out.kind = .{ .column = base + j };
        },
        .column => |i| out.kind = .{ .column = if (i < m.columns.len) m.columns[i] else i },
        .param => |i| {
            if (m.keep_params) return e;
            out.kind = if (m.params) |pm| .{ .param = pm[i] } else .{ .column = m.domain + i };
        },
        .neg => |o| out.kind = .{ .neg = try mapExpr(a, o, m) },
        .not => |o| out.kind = .{ .not = try mapExpr(a, o, m) },
        .cast => |o| out.kind = .{ .cast = try mapExpr(a, o, m) },
        .arith => |x| out.kind = .{ .arith = .{ .op = x.op, .left = try mapExpr(a, x.left, m), .right = try mapExpr(a, x.right, m) } },
        .temporal => |x| out.kind = .{ .temporal = .{ .op = x.op, .left = try mapExpr(a, x.left, m), .right = try mapExpr(a, x.right, m) } },
        .compare => |x| out.kind = .{ .compare = .{ .op = x.op, .left = try mapExpr(a, x.left, m), .right = try mapExpr(a, x.right, m) } },
        .logic => |x| out.kind = .{ .logic = .{ .is_and = x.is_and, .left = try mapExpr(a, x.left, m), .right = try mapExpr(a, x.right, m) } },
        .concat => |x| out.kind = .{ .concat = .{ .left = try mapExpr(a, x.left, m), .right = try mapExpr(a, x.right, m) } },
        .is_null => |x| out.kind = .{ .is_null = .{ .operand = try mapExpr(a, x.operand, m), .negated = x.negated } },
        .case => |x| {
            const whens = try a.alloc(bound.When, x.whens.len);
            for (whens, x.whens) |*w, old| w.* = .{ .condition = try mapExpr(a, old.condition, m), .result = try mapExpr(a, old.result, m) };
            out.kind = .{ .case = .{ .whens = whens, .else_result = if (x.else_result) |r| try mapExpr(a, r, m) else null } };
        },
        .call => |x| {
            if (m.unnest and x.function == .unnest) {
                out.kind = .{ .column = x.option };
            } else out.kind = .{ .call = .{ .function = x.function, .args = try mapAll(a, x.args, m), .option = x.option, .zone = x.zone } };
        },
        .external_call => |x| out.kind = .{ .external_call = .{ .function = x.function, .args = try mapAll(a, x.args, m) } },
        .in_list => |x| out.kind = .{ .in_list = .{ .operand = try mapExpr(a, x.operand, m), .items = try mapAll(a, x.items, m), .negated = x.negated } },
        .subquery => |x| out.kind = .{ .subquery = .{
            .index = x.index,
            .operand = if (x.operand) |o| try mapExpr(a, o, m) else null,
            .params = try mapAll(a, x.params, m),
        } },
    }
    const p = try a.create(Expr);
    p.* = out;
    return p;
}

pub fn mapAll(a: std.mem.Allocator, exprs: []const *const Expr, m: *const Map) Error![]const *const Expr {
    const out = try a.alloc(*const Expr, exprs.len);
    for (exprs, out) |e, *o| o.* = try mapExpr(a, e, m);
    return out;
}

// Parameters of CTE bodies -------------------------------------------------

fn markParam(used: []bool, e: *const Expr) void {
    if (e.kind == .param) {
        if (e.kind.param < used.len) used[e.kind.param] = true;
        return;
    }
    joins.eachChild(e, used, markParam);
}

fn markAll(used: []bool, exprs: []const *const Expr) void {
    for (exprs) |e| markParam(used, e);
}

/// Marks the parameters `q` uses (`used` has one flag per parameter).
pub fn usedParams(q: *const Query, used: []bool) void {
    if (q.filter) |f| markParam(used, f);
    if (q.having) |h| markParam(used, h);
    if (q.qualify) |e| markParam(used, e);
    markAll(used, q.projections);
    if (q.aggregation) |g| {
        markAll(used, g.keys);
        for (g.aggregates) |call| {
            markAll(used, call.args);
            if (call.filter) |f| markParam(used, f);
        }
    }
    if (q.window) |w| markAll(used, w.inputs);
    if (q.unnest) |u| markAll(used, u.inputs);
    switch (q.source) {
        .one_row, .parquet, .table, .domain, .working => {},
        .values => |rows| for (rows) |row| markAll(used, row),
        .query => |d| usedParams(d, used),
        .cte => |cte| usedParams(cte.query, used),
        .join => |j| {
            usedParams(j.left, used);
            usedParams(j.right, used);
            markAll(used, j.left_keys);
            markAll(used, j.right_keys);
            if (j.residual) |r| markParam(used, r);
            markAll(used, j.merged);
        },
        .set_operation => |so| {
            usedParams(so.left, used);
            usedParams(so.right, used);
        },
        .recursive => |r| {
            usedParams(r.anchor, used);
            usedParams(r.step, used);
        },
        .generate => |g| markAll(used, g.args),
    }
}

/// A copy of `q` whose parameter `i` is parameter `map[i]`: the body of a
/// correlated CTE referenced from a subquery inside the one that defines
/// it (decision 10). Parts without parameters are shared.
pub fn remap(a: std.mem.Allocator, q: *const Query, map: []const u32) Error!*Query {
    const m: Map = .{ .columns = &.{}, .domain = 0, .params = map };
    var out = q.*;
    out.filter = if (q.filter) |f| try mapExpr(a, f, &m) else null;
    out.having = if (q.having) |h| try mapExpr(a, h, &m) else null;
    out.qualify = if (q.qualify) |e| try mapExpr(a, e, &m) else null;
    out.projections = try mapAll(a, q.projections, &m);
    if (q.aggregation) |g| {
        const ng = try a.create(bound.Aggregation);
        ng.* = g.*;
        ng.keys = try mapAll(a, g.keys, &m);
        const aggregates = try a.alloc(bound.AggregateCall, g.aggregates.len);
        for (aggregates, g.aggregates) |*n, old| {
            n.* = old;
            n.args = try mapAll(a, old.args, &m);
            n.filter = if (old.filter) |f| try mapExpr(a, f, &m) else null;
        }
        ng.aggregates = aggregates;
        out.aggregation = ng;
    }
    if (q.window) |w| {
        const nw = try a.create(bound.Window);
        nw.* = .{ .inputs = try mapAll(a, w.inputs, &m), .calls = w.calls };
        out.window = nw;
    }
    if (q.unnest) |u| {
        const nu = try a.create(bound.Unnest);
        nu.* = .{ .inputs = try mapAll(a, u.inputs, &m), .lists = u.lists };
        out.unnest = nu;
    }
    out.source = switch (q.source) {
        // A recursive CTE is never correlated (design D6 of
        // recursive-ctes).
        .one_row, .parquet, .table, .domain, .working, .recursive => q.source,
        .values => |rows| blk: {
            const copy = try a.alloc([]const *const Expr, rows.len);
            for (copy, rows) |*o, row| o.* = try mapAll(a, row, &m);
            break :blk .{ .values = copy };
        },
        .query => |d| .{ .query = if (correlated(d)) try remap(a, d, map) else d },
        .cte => |cte| blk: {
            if (!correlated(cte.query)) break :blk q.source;
            const copy = try a.create(bound.Cte);
            copy.* = .{ .query = try remap(a, cte.query, map), .slot = cte.slot, .materialize = false, .name = cte.name };
            break :blk .{ .cte = copy };
        },
        .join => |j| blk: {
            const nj = try a.create(bound.Join);
            nj.* = j.*;
            nj.left = if (correlated(j.left)) try remap(a, j.left, map) else j.left;
            nj.right = if (correlated(j.right)) try remap(a, j.right, map) else j.right;
            nj.left_keys = try mapAll(a, j.left_keys, &m);
            nj.right_keys = try mapAll(a, j.right_keys, &m);
            nj.residual = if (j.residual) |r| try mapExpr(a, r, &m) else null;
            nj.merged = try mapAll(a, j.merged, &m);
            break :blk .{ .join = nj };
        },
        .set_operation => |so| blk: {
            const copy = try a.create(bound.SetOperation);
            copy.* = so.*;
            if (correlated(so.left)) copy.left = try remap(a, so.left, map);
            if (correlated(so.right)) copy.right = try remap(a, so.right, map);
            break :blk .{ .set_operation = copy };
        },
        .generate => |g| blk: {
            const copy = try a.create(bound.Generate);
            copy.* = g.*;
            copy.args = try mapAll(a, g.args, &m);
            break :blk .{ .generate = copy };
        },
    };
    const result = try a.create(Query);
    result.* = out;
    return result;
}

// Tests: bind real SQL and look at the decorrelated plan of its first
// subquery.

const testing = std.testing;
const parser = @import("../sql/parser.zig");
const binder = @import("binder.zig");

fn bindPlan(a: std.mem.Allocator, sql: []const u8) !bound.Plan {
    var d: types.Diagnostic = .{ .arena = a };
    var failure: parser.Failure = .{};
    const statement = try parser.parse(a, sql, &failure);
    return binder.bind(a, .{ .io = testing.io }, sql, statement, &d) catch |err| {
        std.debug.print("bind failed: {s}\n", .{d.message});
        return err;
    };
}

/// The plan of the first subquery, checked to have no parameter left.
fn decorrelated(a: std.mem.Allocator, sql: []const u8) !*const Query {
    const plan = try bindPlan(a, sql);
    for (plan.subqueries) |sub| {
        try testing.expect(!correlated(sub.query));
        const used = try a.alloc(bool, 16);
        @memset(used, false);
        usedParams(sub.query, used);
        for (used) |u| try testing.expect(!u);
    }
    return plan.subqueries[0].query;
}

test "equality correlation: domain ⋈ source on a key, build side kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const q = try decorrelated(arena.allocator(), "SELECT (SELECT y FROM (VALUES (1, 2)) AS i(k, y) WHERE i.k = o.x AND y > 0) FROM (VALUES (1)) AS o(x)");
    // Domain column, then the subquery's column.
    try testing.expectEqual(2, q.columns.len);
    try testing.expectEqual(0, q.projections[0].kind.column);
    const j = q.source.join;
    try testing.expectEqual(@import("../sql/ast.zig").JoinKind.inner, j.kind);
    try testing.expect(j.left.source == .domain);
    try testing.expect(j.keep_build != null);
    // i.k = o.x became a key pair; y > 0 filters the kept right input.
    try testing.expectEqual(1, j.left_keys.len);
    try testing.expectEqual(0, j.left_keys[0].kind.column);
    try testing.expectEqual(0, j.right_keys[0].kind.column);
    try testing.expect(j.right.filter != null);
    try testing.expect(j.residual == null and q.filter == null);
}

test "other correlation: a residual over the domain; no keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const q = try decorrelated(arena.allocator(), "SELECT (SELECT y FROM (VALUES (1)) AS i(y) WHERE y < o.x LIMIT 1) FROM (VALUES (1)) AS o(x)");
    const j = q.source.join;
    try testing.expectEqual(0, j.left_keys.len);
    try testing.expect(j.residual != null);
    // LIMIT per domain row: sorted by the domain first.
    try testing.expectEqual(1, q.limit_groups);
    try testing.expectEqual(0, q.order[0].column);
}

test "ungrouped aggregation: domain LEFT JOIN with WHERE as the condition, mask, domain keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const q = try decorrelated(arena.allocator(), "SELECT (SELECT count(*) FROM (VALUES (1)) AS i(k) WHERE k = o.x) FROM (VALUES (1)) AS o(x)");
    const g = q.aggregation.?;
    try testing.expectEqual(1, g.keys.len);
    try testing.expectEqual(0, g.keys[0].kind.column);
    const j = q.source.join;
    try testing.expectEqual(@import("../sql/ast.zig").JoinKind.left, j.kind);
    try testing.expect(j.keep_build != null);
    try testing.expectEqual(1, j.left_keys.len);
    try testing.expect(q.filter == null);
    // The mask is the right input's marker column: domain, k, marker.
    try testing.expectEqual(2, g.mask.?);
    // ORDER BY without LIMIT is dropped.
    const s = try decorrelated(arena.allocator(), "SELECT (SELECT max(k) FROM (VALUES (1)) AS i(k) WHERE k = o.x ORDER BY 1) FROM (VALUES (1)) AS o(x)");
    try testing.expectEqual(0, s.order.len);
}

/// The first level below `q` (or `q`) with grouping sets.
fn withSets(q: *const Query) ?*const Query {
    if (q.aggregation) |g| if (g.sets.len > 0) return q;
    return switch (q.source) {
        .query => |d| withSets(d),
        .cte => |c| withSets(c.query),
        .join => |j| withSets(j.left) orelse withSets(j.right),
        .set_operation => |so| withSets(so.left) orelse withSets(so.right),
        .recursive => |r| withSets(r.anchor) orelse withSets(r.step),
        else => null,
    };
}

test "grouping sets: domain keys in every set; an empty set gets the masked left join" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const q = try decorrelated(a, "SELECT (SELECT max(c) FROM (SELECT count(*) FILTER (WHERE i.k > o.x) AS c FROM (VALUES (1, 2)) AS i(k, m) WHERE i.k = o.x GROUP BY ROLLUP (k, m)) AS s) FROM (VALUES (1)) AS o(x)");
        // The rolled-up level, below the outer ungrouped max.
        const level = withSets(q).?;
        const g = level.aggregation.?;
        // Keys: the domain column, then k and m; every set starts with it.
        try testing.expectEqual(3, g.keys.len);
        try testing.expectEqual(3, g.sets.len);
        try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, g.sets[0]);
        try testing.expectEqualSlices(u32, &.{ 0, 1 }, g.sets[1]);
        try testing.expectEqualSlices(u32, &.{0}, g.sets[2]);
        // The empty set needs a row per domain row: masked left join.
        try testing.expect(g.mask != null);
        try testing.expectEqual(1, g.mask_keys);
        try testing.expect(level.source == .join);
        try testing.expectEqual(@import("../sql/ast.zig").JoinKind.left, level.source.join.kind);
        // The FILTER's outer reference became a domain column.
        try testing.expect(!hasParam(g.aggregates[0].filter.?));
    }
    {
        // Without an empty set: an inner join, no mask.
        const q = try decorrelated(a, "SELECT (SELECT max(c) FROM (SELECT count(*) AS c FROM (VALUES (1, 2)) AS i(k, m) WHERE i.k = o.x GROUP BY GROUPING SETS ((k), (m))) AS s) FROM (VALUES (1)) AS o(x)");
        const g = withSets(q).?.aggregation.?;
        try testing.expect(g.mask == null);
        try testing.expectEqualSlices(u32, &.{ 0, 1 }, g.sets[0]);
        try testing.expectEqualSlices(u32, &.{ 0, 2 }, g.sets[1]);
    }
}

test "correlated join inputs, derived tables and VALUES" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // Both inputs correlated: joined null-safely on the domain first.
        const q = try decorrelated(a, "SELECT (SELECT count(*) FROM (SELECT o.x AS v) AS l JOIN (SELECT o.x + 1 AS w) AS r ON l.v < r.w) FROM (VALUES (1)) AS o(x)");
        const outer = q.source.join;
        try testing.expectEqual(@import("../sql/ast.zig").JoinKind.left, outer.kind);
        const inner = outer.right.source.query.source.join;
        try testing.expectEqual(1, inner.null_safe);
        try testing.expectEqual(1, inner.left_keys.len);
    }
    {
        // One input correlated: the other is kept as it is, with its build.
        const q = try decorrelated(a, "SELECT (SELECT max(r.w) FROM (SELECT o.x AS v) AS l JOIN (VALUES (1)) AS r(w) ON l.v = r.w) FROM (VALUES (1)) AS o(x)");
        const inner = q.source.join.right.source.query.source.join;
        try testing.expectEqual(0, inner.null_safe);
        try testing.expect(inner.keep_build != null);
    }
    {
        // A correlated VALUES list: domain × the row numbers, CASE per column.
        const q = try decorrelated(a, "SELECT (SELECT max(v) FROM (VALUES (o.x), (o.x + 1)) AS t(v)) FROM (VALUES (1)) AS o(x)");
        const values = q.source.join.right.source.query;
        try testing.expect(values.source.join.keep_build != null);
        try testing.expect(values.projections[1].kind == .case);
    }
}

test "windows: the domain columns lead the inputs and every partition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // A correlated level with a window (design D7 of zig-window-functions).
        const q = try decorrelated(a, "SELECT (SELECT max(rn) FROM (SELECT row_number() OVER (PARTITION BY i.y % 2 ORDER BY i.y) AS rn FROM (VALUES (1), (2)) AS i(y) WHERE i.y >= o.x) AS s) FROM (VALUES (1)) AS o(x)");
        // The ungrouped max: domain LEFT JOIN (the windowed level + marker).
        const windowed = q.source.join.right.source.query;
        const w = windowed.window.?;
        // Inputs: the domain column (from the source row's domain ⋈ join), then the level's.
        try testing.expectEqual(0, w.inputs[0].kind.column);
        try testing.expectEqual(1, w.calls.len);
        try testing.expectEqualSlices(u32, &.{ 0, 1 }, w.calls[0].partition);
        try testing.expectEqual(2, w.calls[0].order[0].column);
        // Projections: the domain column, then the result (after the inputs).
        try testing.expectEqual(0, windowed.projections[0].kind.column);
        try testing.expectEqual(@as(u32, @intCast(w.inputs.len)), windowed.projections[1].kind.column);
    }
    {
        // Frames survive decorrelation (design D9 of window-frames): the
        // domain joins the partition, the frame and its offsets stay.
        const q = try decorrelated(a, "SELECT (SELECT max(v) FROM (SELECT sum(i.y) OVER (ORDER BY i.y ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE GROUP) AS v FROM (VALUES (1), (2)) AS i(y) WHERE i.y >= o.x) AS s) FROM (VALUES (1)) AS o(x)");
        const windowed = q.source.join.right.source.query;
        const call = windowed.window.?.calls[0];
        try testing.expectEqualSlices(u32, &.{0}, call.partition);
        try testing.expectEqual(.rows, call.frame.units);
        try testing.expectEqual(.group, call.frame.exclude);
        try testing.expectEqual(.preceding, call.frame.start.kind);
        try testing.expectEqual(1, call.frame.start.offset.?.kind.constant.int);
    }
    {
        // A window aggregate over an outer column: a domain input as argument.
        const q = try decorrelated(a, "SELECT (SELECT sum(o.x) OVER ()) FROM (VALUES (1)) AS o(x)");
        const w = q.window.?;
        try testing.expect(q.source == .domain);
        try testing.expectEqualSlices(u32, &.{0}, w.calls[0].partition);
        const arg = w.calls[0].function.aggregate.args[0];
        try testing.expect(w.inputs[arg.kind.column].kind == .column);
        try testing.expectEqual(0, w.inputs[arg.kind.column].kind.column);
    }
}

test "set operations: both operands over the domain (design D8 of set-operations)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // A correlated left operand and an uncorrelated right one: domain × right.
        const q = try decorrelated(a, "SELECT (SELECT count(*) FROM (SELECT y FROM (VALUES (1)) AS s(y) WHERE y >= o.x UNION SELECT 2) AS z) FROM (VALUES (1)) AS o(x)");
        const level = q.source.join.right.source.query;
        const so = level.source.set_operation;
        try testing.expectEqual(.@"union", so.op);
        // Both operands start with the domain column.
        try testing.expectEqual(2, so.left.columns.len);
        try testing.expectEqual(2, so.right.columns.len);
        const cross = so.right.source.join;
        try testing.expectEqual(@import("../sql/ast.zig").JoinKind.cross, cross.kind);
        try testing.expect(cross.left.source == .domain);
        try testing.expect(cross.keep_build != null);
        // The level removes duplicates over the domain column and its own.
        try testing.expect(level.distinct);
        try testing.expectEqual(2, level.columns.len);
    }
    {
        // Both operands correlated, INTERSECT ALL.
        const q = try decorrelated(a, "SELECT EXISTS (SELECT o.x INTERSECT ALL SELECT o.x + 0) FROM (VALUES (1)) AS o(x)");
        const so = q.source.set_operation;
        try testing.expectEqual(.intersect, so.op);
        try testing.expect(so.all);
        try testing.expect(so.left.source == .domain and so.right.source == .domain);
        try testing.expect(!q.distinct);
    }
}

test "DISTINCT ON and QUALIFY per domain row (design D6 of row-selection-conveniences)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // The domain column comes first in the keys and the sort; the
        // hidden key g stays.
        const q = try decorrelated(a, "SELECT (SELECT DISTINCT ON (g) x FROM (VALUES (1, 2)) AS i(g, x) WHERE i.x > o.k ORDER BY g, x DESC) FROM (VALUES (1)) AS o(k)");
        try testing.expectEqualSlices(u32, &.{ 0, 2 }, q.distinct_on);
        try testing.expectEqual(3, q.projections.len);
        try testing.expectEqual(2, q.columns.len);
        try testing.expectEqual(3, q.order.len);
        try testing.expectEqual(0, q.order[0].column);
        try testing.expectEqual(2, q.order[1].column);
        try testing.expectEqual(0, q.limit_groups);
    }
    {
        // Without ORDER BY the order is dropped, the keys kept.
        const q = try decorrelated(a, "SELECT (SELECT count(*) FROM (SELECT DISTINCT ON (g) x FROM (VALUES (1, 2)) AS i(g, x) WHERE i.x > o.k) AS s) FROM (VALUES (1)) AS o(k)");
        const inner = findLevel(q, hasDistinctOn).?;
        try testing.expectEqualSlices(u32, &.{ 0, 2 }, inner.distinct_on);
        try testing.expectEqual(0, inner.order.len);
    }
    {
        // QUALIFY with an outer reference: over the window's row, the
        // parameter gone.
        const q = try decorrelated(a, "SELECT (SELECT count(*) FROM (SELECT x FROM (VALUES (1, 2)) AS i(g, x) QUALIFY row_number() OVER (ORDER BY x) <= o.k) AS s) FROM (VALUES (1)) AS o(k)");
        const level = findLevel(q, hasQualify).?;
        const w = level.window.?;
        // The domain column is the first window input and partition key;
        // the condition compares the call's result with it.
        try testing.expectEqualSlices(u32, &.{0}, w.calls[0].partition);
        const cmp = level.qualify.?.kind.compare;
        try testing.expectEqual(w.inputs.len, cmp.left.kind.column);
        try testing.expectEqual(0, cmp.right.kind.column);
    }
}

fn hasDistinctOn(q: *const Query) bool {
    return q.distinct_on.len > 0;
}

fn hasQualify(q: *const Query) bool {
    return q.qualify != null;
}

/// The first level under `q` (itself included) for which `pred` holds.
fn findLevel(q: *const Query, pred: *const fn (*const Query) bool) ?*const Query {
    if (pred(q)) return q;
    return switch (q.source) {
        .query => |d| findLevel(d, pred),
        .cte => |c| findLevel(c.query, pred),
        .join => |j| findLevel(j.left, pred) orelse findLevel(j.right, pred),
        .set_operation => |so| findLevel(so.left, pred) orelse findLevel(so.right, pred),
        .recursive => |r| findLevel(r.anchor, pred) orelse findLevel(r.step, pred),
        else => null,
    };
}
