//! `EXPLAIN` (design D2 of explain): a bound plan as a tree of operators,
//! written as indented text rows or as JSON, with what `EXPLAIN ANALYZE`
//! counted (`profile.zig`) when given.
//!
//! The tree follows `pipeline.runQuery`: per query level, from the top,
//! limit, sort (and `DISTINCT ON` after it), distinct, the stages of
//! `unnest` and the window, the first stage (filter and projections),
//! aggregation, then the source. Expressions print as their spans: the
//! text the statement (or a view) wrote.
const std = @import("std");
const types = @import("../types.zig");
const bound = @import("../plan/bound.zig");
const scan = @import("scan.zig");
const stored = @import("stored.zig");
const table_mod = @import("table.zig");
const profile = @import("profile.zig");

pub const Error = error{ Sql, OutOfMemory };

/// One detail of an operator: `key: value`, a single word (`value` null),
/// or a value written without its key in text (`bare`).
pub const Detail = struct {
    key: []const u8,
    value: ?[]const u8 = null,
    bare: bool = false,
};

pub const Node = struct {
    name: []const u8,
    details: []const Detail = &.{},
    children: []const *const Node = &.{},
    /// Where `EXPLAIN ANALYZE` finds what it did; null: nothing.
    at: ?*const anyopaque = null,
    op: profile.Op = .scan,
    /// Rows to show instead of the counter's (a write's count).
    rows: ?u64 = null,
    /// Threads and morsels from the counter, shown for scans.
    scan: bool = false,
};

/// What `build` needs besides the plan.
pub const How = struct {
    gpa: std.mem.Allocator,
    threads: u32 = 1,
    morsel_rows: u32,
    tz: types.timezone.Context = .{},
    /// With `EXPLAIN ANALYZE`: what ran (threads of scans come from it).
    profile: ?*const profile.Profile = null,
};

/// The row a write starts with (design D5).
pub const Top = struct {
    name: []const u8,
    details: []const Detail,
    /// The write's count, under `EXPLAIN ANALYZE`.
    rows: ?u64 = null,
};

/// The roots of the plan of `plan`: the statement's tree (under `top` for
/// a write), then one per subquery.
pub fn build(a: std.mem.Allocator, plan: *const bound.Plan, how: How, top: ?Top) Error![]const *const Node {
    var b: Builder = .{ .a = a, .plan = plan, .how = how };
    var roots: std.ArrayList(*const Node) = .empty;
    const main = try b.level(&plan.query);
    if (top) |t| {
        try roots.append(a, try b.node(.{ .name = t.name, .details = t.details, .children = try b.one(main), .op = .write, .rows = t.rows }));
    } else {
        try roots.append(a, main);
    }
    for (plan.subqueries) |*sub| {
        var details: std.ArrayList(Detail) = .empty;
        try details.append(a, .{ .key = try subqueryKind(a, sub) });
        if (sub.params.len > 0) try details.append(a, .{ .key = "correlated" });
        try details.append(a, .{ .key = "sql", .value = b.text(sub.span) });
        try roots.append(a, try b.node(.{ .name = "subquery", .details = details.items, .children = try b.one(try b.level(sub.query)), .at = sub, .op = .subquery }));
    }
    return roots.items;
}

fn subqueryKind(a: std.mem.Allocator, sub: *const bound.Subquery) error{OutOfMemory}![]const u8 {
    return switch (sub.kind) {
        .scalar => "scalar",
        .exists => "exists",
        .in => |i| if (i.negated) "not in" else "in",
        .quantified => |qf| try std.fmt.allocPrint(a, "{s} {s}", .{ compareSymbol(qf.op), if (qf.all) "all" else "any" }),
    };
}

fn compareSymbol(op: bound.CompareOp) []const u8 {
    return switch (op) {
        .eq => "=",
        .neq => "<>",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
    };
}

const Builder = struct {
    a: std.mem.Allocator,
    plan: *const bound.Plan,
    how: How,
    /// CTEs shown already: later references say so.
    seen: std.AutoHashMapUnmanaged(*const bound.Cte, void) = .empty,
    /// Inside a recursive part, which runs on one thread.
    in_recursive: bool = false,

    fn node(b: *Builder, n: Node) error{OutOfMemory}!*const Node {
        const p = try b.a.create(Node);
        p.* = n;
        // The top query's counters are keyed by the plan that ran.
        if (n.at == @as(?*const anyopaque, &b.plan.query)) {
            if (b.how.profile) |pr| if (pr.root) |r| {
                p.at = r;
            };
        }
        return p;
    }

    fn one(b: *Builder, child: *const Node) error{OutOfMemory}![]const *const Node {
        const out = try b.a.alloc(*const Node, 1);
        out[0] = child;
        return out;
    }

    fn text(b: *const Builder, span: bound.Span) []const u8 {
        const t = b.plan.text;
        if (span.end <= span.start or span.end > t.len) return "?";
        return std.mem.trim(u8, t[span.start..span.end], " \t\r\n");
    }

    /// An expression as written. Expressions the binder made have no text
    /// of their own (decorrelation's domain columns, `MERGE`'s actions, a
    /// default step): a column shows as `#<index>`, a constant as its value,
    /// anything else as `(generated)`.
    fn exprText(b: *const Builder, e: *const bound.Expr) []const u8 {
        return b.exprIn(e, null);
    }

    /// As `exprText`, a column without text of its own named after the
    /// column of `input` it reads.
    fn exprIn(b: *const Builder, e: *const bound.Expr, input: ?*const bound.Query) []const u8 {
        const t = b.text(e.span);
        const written = t.len > 0 and !std.mem.eql(u8, t, "?");
        switch (e.kind) {
            // A column reference is one word; a longer text is the
            // statement's that the binder built it for (an upsert's key).
            .column => |i| if (!written or std.mem.indexOfAny(u8, t, " \t\n") != null) {
                if (input) |q| if (i < q.columns.len and q.columns[i].name.len > 0) return q.columns[i].name;
                return std.fmt.allocPrint(b.a, "#{d}", .{i}) catch "?";
            },
            .constant => |v| if (!written or std.ascii.isAlphabetic(t[0]) and std.mem.indexOfAny(u8, t, "('") == null and !std.ascii.eqlIgnoreCase(t, "null") and !std.ascii.eqlIgnoreCase(t, "true") and !std.ascii.eqlIgnoreCase(t, "false")) {
                return types.value.toText(b.a, v, e.type, .utc) catch "?";
            },
            else => if (!written) return "(generated)",
        }
        return t;
    }

    fn exprList(b: *Builder, es: []const *const bound.Expr) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (es, 0..) |e, i| {
            if (i > 0) try out.appendSlice(b.a, ", ");
            try out.appendSlice(b.a, b.exprText(e));
        }
        return out.items;
    }

    fn names(b: *Builder, list: []const []const u8) error{OutOfMemory}![]const u8 {
        if (list.len == 0) return "none";
        return std.mem.join(b.a, ", ", list);
    }

    /// The top operator of query level `q`, its operators and source below.
    fn level(b: *Builder, q: *const bound.Query) Error!*const Node {
        const a = b.a;
        var cur = try b.source(q);
        if (q.aggregation) |g| {
            var details: std.ArrayList(Detail) = .empty;
            if (g.keys.len > 0) try details.append(a, .{ .key = "keys", .value = try b.exprList(g.keys) });
            if (g.aggregates.len > 0) {
                var out: std.ArrayList(u8) = .empty;
                for (g.aggregates, 0..) |call, i| {
                    if (i > 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, b.text(call.span));
                }
                try details.append(a, .{ .key = "aggregates", .value = out.items });
            }
            if (g.sets.len > 0) try details.append(a, .{ .key = "sets", .value = try std.fmt.allocPrint(a, "{d}", .{g.sets.len}) });
            if (q.filter) |f| try details.append(a, .{ .key = "where", .value = b.exprText(f) });
            cur = try b.node(.{ .name = "aggregate", .details = details.items, .children = try b.one(cur), .at = q, .op = .aggregate });
        }
        // The first stage: filter and the window's inputs, the unnest's
        // inputs or the projections.
        const stage_filter: ?*const bound.Expr = if (q.aggregation != null) q.having else q.filter;
        const filter_key: []const u8 = if (q.aggregation != null) "having" else "where";
        const width: usize = if (q.aggregation) |g| g.keys.len + g.aggregates.len else q.source_types.len;
        if (q.window) |w| {
            cur = try b.stage(q, .stage, stage_filter, filter_key, w.inputs, false, width, cur);
            var calls: std.ArrayList(u8) = .empty;
            for (w.calls, 0..) |call, i| {
                if (i > 0) try calls.appendSlice(a, ", ");
                try calls.appendSlice(a, b.text(call.span));
            }
            const details = try a.alloc(Detail, 1);
            details[0] = .{ .key = "calls", .value = calls.items };
            cur = try b.node(.{ .name = "window", .details = details, .children = try b.one(cur), .at = q, .op = .window });
            const post_projections = if (q.unnest) |u| u.inputs else q.projections;
            cur = try b.stage(q, .post, q.qualify, "qualify", post_projections, q.unnest == null, w.inputs.len + w.calls.len, cur);
        } else {
            const projections = if (q.unnest) |u| u.inputs else q.projections;
            cur = try b.stage(q, .stage, stage_filter, filter_key, projections, q.unnest == null, width, cur);
        }
        if (q.unnest) |u| {
            cur = try b.node(.{ .name = "unnest", .children = try b.one(cur), .at = q, .op = .expand });
            cur = try b.stage(q, .final, null, "where", q.projections, true, u.inputs.len, cur);
        }
        if (q.distinct) cur = try b.node(.{ .name = "distinct", .children = try b.one(cur), .at = q, .op = .distinct });
        if (q.distinct_on.len > 0 and q.order.len == 0) cur = try b.distinctOn(q, cur);
        if (q.order.len > 0) {
            var keys: std.ArrayList(u8) = .empty;
            for (q.order, 0..) |k, i| {
                if (i > 0) try keys.appendSlice(a, ", ");
                try keys.appendSlice(a, b.projectionName(q, k.column));
                if (k.descending) try keys.appendSlice(a, " DESC");
                if (k.nulls_first) try keys.appendSlice(a, " NULLS FIRST");
            }
            var details: std.ArrayList(Detail) = .empty;
            try details.append(a, .{ .key = "keys", .value = keys.items });
            if (q.limit_groups == 0 and q.distinct_on.len == 0) if (constantCount(q.limit)) |n| {
                const offset = constantCount(q.offset) orelse 0;
                try details.append(a, .{ .key = "top", .value = try std.fmt.allocPrint(a, "{d}", .{n +| offset}) });
            };
            cur = try b.node(.{ .name = "sort", .details = details.items, .children = try b.one(cur), .at = q, .op = .sort });
            if (q.distinct_on.len > 0) cur = try b.distinctOn(q, cur);
        }
        if (q.limit != null or q.offset != null) {
            var details: std.ArrayList(Detail) = .empty;
            if (q.limit) |l| try details.append(a, .{ .key = "limit", .value = b.exprText(l) });
            if (q.offset) |o| try details.append(a, .{ .key = "offset", .value = b.exprText(o) });
            cur = try b.node(.{ .name = "limit", .details = details.items, .children = try b.one(cur), .at = q, .op = .limit });
        }
        return cur;
    }

    fn distinctOn(b: *Builder, q: *const bound.Query, below: *const Node) Error!*const Node {
        var keys: std.ArrayList(u8) = .empty;
        for (q.distinct_on, 0..) |k, i| {
            if (i > 0) try keys.appendSlice(b.a, ", ");
            try keys.appendSlice(b.a, b.projectionName(q, k));
        }
        const details = try b.a.alloc(Detail, 1);
        details[0] = .{ .key = "keys", .value = keys.items };
        return b.node(.{ .name = "distinct on", .details = details, .children = try b.one(below), .at = q, .op = .distinct_on });
    }

    /// A projection of `q` by index: an output column's name, else (a
    /// hidden key) its text.
    fn projectionName(b: *const Builder, q: *const bound.Query, i: usize) []const u8 {
        if (i < q.columns.len) return q.columns[i].name;
        if (i < q.projections.len) return b.exprText(q.projections[i]);
        return "?";
    }

    /// A stage: nothing when it neither filters nor computes (its
    /// projections are its input's columns in order), `filter` when it
    /// only filters, else `project`. `visible` says the projections are the
    /// level's (named by its columns, hidden keys left out).
    fn stage(b: *Builder, q: *const bound.Query, op: profile.Op, filter: ?*const bound.Expr, filter_key: []const u8, projections: []const *const bound.Expr, visible: bool, width: usize, below: *const Node) Error!*const Node {
        const a = b.a;
        const shown = if (visible) projections[0..@min(q.columns.len, projections.len)] else projections;
        var identity = shown.len == width and (!visible or q.hidden == 0);
        if (identity) for (shown, 0..) |p, i| {
            if (p.kind != .column or p.kind.column != i) {
                identity = false;
                break;
            }
        };
        if (identity and filter == null) return below;
        var details: std.ArrayList(Detail) = .empty;
        if (identity) {
            try details.append(a, .{ .key = filter_key, .value = b.exprText(filter.?), .bare = true });
            return b.node(.{ .name = "filter", .details = details.items, .children = try b.one(below), .at = q, .op = op });
        }
        if (filter) |f| try details.append(a, .{ .key = filter_key, .value = b.exprText(f) });
        var cols: std.ArrayList(u8) = .empty;
        for (shown, 0..) |p, i| {
            if (i > 0) try cols.appendSlice(a, ", ");
            const name = if (visible and q.columns[i].name.len > 0 and (p.kind == .column or b.text(p.span).len == 0)) q.columns[i].name else b.exprText(p);
            try cols.appendSlice(a, name);
        }
        try details.append(a, .{ .key = "columns", .value = cols.items });
        return b.node(.{ .name = "project", .details = details.items, .children = try b.one(below), .at = q, .op = op });
    }

    fn source(b: *Builder, q: *const bound.Query) Error!*const Node {
        const a = b.a;
        switch (q.source) {
            .one_row => return b.node(.{ .name = "one row", .at = q, .op = .scan }),
            .values => |rows| {
                const details = try a.alloc(Detail, 1);
                details[0] = .{ .key = "rows", .value = try std.fmt.allocPrint(a, "{d}", .{rows.len}) };
                return b.node(.{ .name = "values", .details = details, .at = q, .op = .scan });
            },
            .query => |inner| return b.level(inner),
            .parquet => |p| return b.parquetScan(q, p),
            .table => |t| return b.tableScan(q, t),
            .join => |j| {
                var details: std.ArrayList(Detail) = .empty;
                try details.append(a, .{ .key = @tagName(j.kind) });
                if (j.lateral != null) try details.append(a, .{ .key = "lateral" });
                if (j.left_keys.len > 0) {
                    var keys: std.ArrayList(u8) = .empty;
                    for (j.left_keys, j.right_keys, 0..) |l, r, i| {
                        if (i > 0) try keys.appendSlice(a, ", ");
                        try keys.print(a, "{s} = {s}", .{ b.exprIn(l, j.left), b.exprIn(r, j.right) });
                    }
                    try details.append(a, .{ .key = "keys", .value = keys.items });
                }
                if (j.residual) |r| try details.append(a, .{ .key = "condition", .value = b.exprText(r) });
                const children = try a.alloc(*const Node, 2);
                children[0] = try b.level(j.left);
                children[1] = try b.level(j.right);
                return b.node(.{ .name = if (j.left_keys.len > 0) "hash join" else "nested loop join", .details = details.items, .children = children, .at = j, .op = .join });
            },
            .domain => return b.node(.{ .name = "domain", .at = q, .op = .scan }),
            .cte => |c| {
                var details: std.ArrayList(Detail) = .empty;
                try details.append(a, .{ .key = "name", .value = c.name });
                if (c.materialize) try details.append(a, .{ .key = "materialized" });
                const shown = b.seen.contains(c);
                if (shown) {
                    try details.append(a, .{ .key = "shown above" });
                    return b.node(.{ .name = "cte", .details = details.items, .at = c, .op = .cte });
                }
                try b.seen.put(a, c, {});
                return b.node(.{ .name = "cte", .details = details.items, .children = try b.one(try b.level(c.query)), .at = c, .op = .cte });
            },
            .set_operation => |so| {
                const name = switch (so.op) {
                    .@"union" => "union all",
                    .intersect => if (so.all) "intersect all" else "intersect",
                    .except => if (so.all) "except all" else "except",
                };
                const children = try a.alloc(*const Node, 2);
                children[0] = try b.level(so.left);
                children[1] = try b.level(so.right);
                return b.node(.{ .name = name, .children = children, .at = so, .op = .setop });
            },
            .recursive => |r| {
                var details: std.ArrayList(Detail) = .empty;
                try details.append(a, .{ .key = "name", .value = r.name });
                if (r.all) try details.append(a, .{ .key = "all" });
                const children = try a.alloc(*const Node, 2);
                children[0] = try b.level(r.anchor);
                const was = b.in_recursive;
                b.in_recursive = true;
                defer b.in_recursive = was;
                children[1] = try b.level(r.step);
                return b.node(.{ .name = "recursive union", .details = details.items, .children = children, .at = r, .op = .recursive });
            },
            .working => return b.node(.{ .name = "working table", .at = q, .op = .scan }),
            .generate => |g| {
                var details: std.ArrayList(Detail) = .empty;
                if (g.args.len > 0) try details.append(a, .{ .key = "arguments", .value = try b.exprList(g.args) });
                if (g.ordinality) try details.append(a, .{ .key = "ordinality" });
                return b.node(.{ .name = g.kind.name(), .details = details.items, .at = q, .op = .scan });
            },
        }
    }

    fn readNames(b: *Builder, all: []const []const u8, read: []const bool) error{OutOfMemory}![]const u8 {
        if (read.len == 0) return b.names(all);
        var list: std.ArrayList([]const u8) = .empty;
        for (all, 0..) |n, i| {
            if (i < read.len and read[i]) try list.append(b.a, n);
        }
        return b.names(list.items);
    }

    fn parquetScan(b: *Builder, q: *const bound.Query, p: bound.Parquet) Error!*const Node {
        const a = b.a;
        var details: std.ArrayList(Detail) = .empty;
        if (p.files.len == 1) {
            try details.append(a, .{ .key = "file", .value = p.files[0].path });
        } else {
            try details.append(a, .{ .key = "files", .value = try std.fmt.allocPrint(a, "{d}", .{p.files.len}) });
        }
        var total: usize = 0;
        for (p.files) |f| total += f.file.row_groups.len;
        const kept = try scan.morsels(b.how.gpa, p, q.source_types, q.filter, b.how.tz);
        defer b.how.gpa.free(kept);
        try details.append(a, .{ .key = "row groups", .value = try std.fmt.allocPrint(a, "{d} of {d}", .{ kept.len, total }) });
        try details.append(a, .{ .key = "columns", .value = try b.readNames(p.names, p.read) });
        try b.threads(&details, q, kept.len, false);
        return b.node(.{ .name = "parquet scan", .details = details.items, .at = q, .op = .scan, .scan = true });
    }

    fn tableScan(b: *Builder, q: *const bound.Query, t: bound.TableScan) Error!*const Node {
        const a = b.a;
        var details: std.ArrayList(Detail) = .empty;
        try details.append(a, .{ .key = "table", .value = t.name });
        try details.append(a, .{ .key = "columns", .value = try b.readNames(t.names, t.read) });
        if (t.positions) try details.append(a, .{ .key = "positions" });
        var count: usize = 0;
        if (!t.positions and b.how.threads > 1 and b.how.profile == null) {
            const version: *const table_mod.Version = @ptrCast(@alignCast(t.version));
            var m = try stored.morsels(b.how.gpa, version, b.how.morsel_rows);
            defer m.deinit(b.how.gpa);
            count = m.list.len;
        }
        try b.threads(&details, q, count, t.positions);
        return b.node(.{ .name = "table scan", .details = details.items, .at = q, .op = .scan, .scan = true });
    }

    /// `threads:` and `morsels:` of a scan: what ran under `EXPLAIN
    /// ANALYZE`, else what would (design D2).
    fn threads(b: *Builder, details: *std.ArrayList(Detail), q: *const bound.Query, morsels: usize, positions: bool) error{OutOfMemory}!void {
        var n: usize = 0;
        var m: usize = 0;
        if (b.how.profile) |pr| {
            const key: *const anyopaque = if (q == &b.plan.query) pr.root orelse q else q;
            if (pr.find(key, .scan)) |c| {
                n = c.threads.load(.monotonic);
                m = c.morsels.load(.monotonic);
            }
        } else if (!positions and !b.in_recursive and b.how.threads > 1 and morsels >= 2) {
            n = @min(b.how.threads, morsels);
            m = morsels;
        }
        if (n < 2) return;
        try details.append(b.a, .{ .key = "threads", .value = try std.fmt.allocPrint(b.a, "{d}", .{n}) });
        try details.append(b.a, .{ .key = "morsels", .value = try std.fmt.allocPrint(b.a, "{d}", .{m}) });
    }
};

/// A constant `LIMIT` or `OFFSET` count; null for anything else.
fn constantCount(e: ?*const bound.Expr) ?u64 {
    const x = e orelse return null;
    return switch (x.kind) {
        .constant => |v| switch (v) {
            .int => |i| if (i >= 0) @intCast(i) else null,
            else => null,
        },
        else => null,
    };
}

/// What `EXPLAIN ANALYZE` adds (design D3).
pub const Analyze = struct {
    profile: *const profile.Profile,
    timing: bool,
    /// The `total` row: the statement's rows, time and spilled bytes.
    rows: u64,
    ns: u64,
    spilled: u64,
};

/// The `total` row of `EXPLAIN ANALYZE`.
fn totalNode(a: std.mem.Allocator, an: Analyze) error{OutOfMemory}!*const Node {
    const n = try a.create(Node);
    var details: std.ArrayList(Detail) = .empty;
    if (an.spilled > 0) try details.append(a, .{ .key = "spilled", .value = try formatSize(a, an.spilled) });
    n.* = .{ .name = "total", .details = details.items, .rows = an.rows };
    return n;
}

/// As `memory_limit` shows sizes (`settings.formatSize`; `exec` cannot
/// import `session`).
fn formatSize(a: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} bytes", .{bytes});
    const units = [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
    var unit: usize = 0;
    var value: f64 = @as(f64, @floatFromInt(bytes)) / 1024;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.allocPrint(a, "{d:.1} {s}", .{ value, units[unit] });
}

/// What an operator did: never ran, or its rows and own time.
const Actual = union(enum) {
    never,
    ran: struct { rows: u64, ns: ?u64 },
};

fn actualOf(n: *const Node, an: Analyze) Actual {
    if (std.mem.eql(u8, n.name, "total") and n.at == null) return .{ .ran = .{ .rows = an.rows, .ns = if (an.timing) an.ns else null } };
    if (n.op == .write) {
        // A write's own time: the statement's, less what its input took.
        var below: u64 = 0;
        for (n.children) |c| {
            const at = c.at orelse continue;
            if (an.profile.find(at, c.op)) |k| below += k.incl_ns.load(.monotonic);
        }
        return .{ .ran = .{ .rows = n.rows orelse 0, .ns = if (an.timing) an.ns -| below else null } };
    }
    const at = n.at orelse return .never;
    const c = an.profile.find(at, n.op) orelse return .never;
    return .{ .ran = .{ .rows = n.rows orelse c.rows.load(.monotonic), .ns = if (an.timing) c.ownNs() else null } };
}

fn writeMillis(w: *std.Io.Writer, ns: u64) std.Io.Writer.Error!void {
    const us = (ns + 500) / 1000;
    try w.print("{d}.{d:0>3}", .{ us / 1000, us % 1000 });
}

/// The rows of the text format (design D2): one per operator.
pub fn text(a: std.mem.Allocator, roots: []const *const Node, analyze: ?Analyze) error{OutOfMemory}![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (roots) |r| try textNode(a, &lines, r, 0, analyze);
    if (analyze) |an| try textNode(a, &lines, try totalNode(a, an), 0, an);
    return lines.items;
}

fn textNode(a: std.mem.Allocator, lines: *std.ArrayList([]const u8), n: *const Node, depth: usize, analyze: ?Analyze) error{OutOfMemory}!void {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.splatByteAll(' ', depth * 2) catch return error.OutOfMemory;
    w.writeAll(n.name) catch return error.OutOfMemory;
    for (n.details, 0..) |d, i| {
        w.writeAll(if (i == 0) "  " else "; ") catch return error.OutOfMemory;
        if (d.value) |v| {
            if (d.bare) w.writeAll(v) catch return error.OutOfMemory else w.print("{s}: {s}", .{ d.key, v }) catch return error.OutOfMemory;
        } else w.writeAll(d.key) catch return error.OutOfMemory;
    }
    if (analyze) |an| {
        switch (actualOf(n, an)) {
            .never => w.writeAll("  [never executed]") catch return error.OutOfMemory,
            .ran => |r| {
                w.print("  [rows: {d}", .{r.rows}) catch return error.OutOfMemory;
                if (r.ns) |ns| {
                    w.writeAll("; time: ") catch return error.OutOfMemory;
                    writeMillis(w, ns) catch return error.OutOfMemory;
                    w.writeAll(" ms") catch return error.OutOfMemory;
                }
                w.writeAll("]") catch return error.OutOfMemory;
            },
        }
    }
    try lines.append(a, out.written());
    for (n.children) |c| try textNode(a, lines, c, depth + 1, analyze);
}

/// The JSON format (design D2): one array of the roots.
pub fn json(a: std.mem.Allocator, roots: []const *const Node, analyze: ?Analyze) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    writeJson(w, roots, analyze, if (analyze) |an| try totalNode(a, an) else null) catch return error.OutOfMemory;
    return out.written();
}

fn writeJson(w: *std.Io.Writer, roots: []const *const Node, analyze: ?Analyze, total: ?*const Node) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (roots, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try jsonNode(w, r, analyze);
    }
    if (total) |t| {
        if (roots.len > 0) try w.writeByte(',');
        try jsonNode(w, t, analyze);
    }
    try w.writeByte(']');
}

fn jsonNode(w: *std.Io.Writer, n: *const Node, analyze: ?Analyze) std.Io.Writer.Error!void {
    const writeString = types.text_formats.writeJsonString;
    try w.writeAll("{\"operator\":");
    try writeString(w, n.name);
    try w.writeAll(",\"details\":{");
    for (n.details, 0..) |d, i| {
        if (i > 0) try w.writeByte(',');
        try writeString(w, d.key);
        try w.writeByte(':');
        if (d.value) |v| try writeString(w, v) else try w.writeAll("true");
    }
    try w.writeByte('}');
    if (analyze) |an| switch (actualOf(n, an)) {
        .never => try w.writeAll(",\"executed\":false"),
        .ran => |r| {
            try w.print(",\"executed\":true,\"rows\":{d}", .{r.rows});
            if (r.ns) |ns| {
                try w.writeAll(",\"time_ms\":");
                try writeMillis(w, ns);
            }
        },
    };
    try w.writeAll(",\"children\":[");
    for (n.children, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try jsonNode(w, c, analyze);
    }
    try w.writeAll("]}");
}

test "text rows and JSON of a small tree" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const leaf: Node = .{ .name = "one row" };
    const details = [_]Detail{ .{ .key = "columns", .value = "1" }, .{ .key = "where", .value = "x > 1", .bare = true }, .{ .key = "lateral" } };
    const children = [_]*const Node{&leaf};
    const root: Node = .{ .name = "project", .details = &details, .children = &children };
    const roots = [_]*const Node{&root};
    const lines = try text(a, &roots, null);
    try testing.expectEqual(2, lines.len);
    try testing.expectEqualStrings("project  columns: 1; x > 1; lateral", lines[0]);
    try testing.expectEqualStrings("  one row", lines[1]);
    try testing.expectEqualStrings(
        \\[{"operator":"project","details":{"columns":"1","where":"x > 1","lateral":true},"children":[{"operator":"one row","details":{},"children":[]}]}]
    , try json(a, &roots, null));
    try testing.expectEqualStrings("1.5 KiB", try formatSize(a, 1536));
}
