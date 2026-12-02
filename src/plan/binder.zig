//! Binds a parsed statement into a typed plan (design D7): resolves names
//! case-insensitively with exact-spelling preference, types every expression,
//! adapts quoted literals to their context, inserts implicit conversions and
//! names the output columns. Errors fill the diagnostic and return
//! `error.Sql` (categories `binding` and `type`).
const std = @import("std");
const types = @import("../types.zig");
const ast = @import("../sql/ast.zig");
const bound = @import("bound.zig");
const partition = @import("partition.zig");
const functions = @import("functions.zig");
const parquet = @import("../parquet.zig");
const fs = @import("../fs.zig");
const SqlType = types.SqlType;
const Value = types.Value;
const Diagnostic = types.Diagnostic;
const decimal = types.decimal;

pub const Error = error{ Sql, OutOfMemory };

/// What binding needs from outside: file access for Parquet paths, and the
/// functions of loaded extensions.
pub const Env = struct {
    io: std.Io,
    functions: ?*const functions.Registry = null,
};

/// Binds a query. Other statements are run by the session without binding.
pub fn bind(arena: std.mem.Allocator, env: Env, text: []const u8, statement: ast.Statement, d: *Diagnostic) Error!bound.Plan {
    var b: Binder = .{ .arena = arena, .env = env, .text = text, .d = d };
    return switch (statement) {
        .query => |q| .{ .query = try b.query(q), .text = text },
        .load => d.fail(.internal, "LOAD is not a query", .{}),
    };
}

const ScopeColumn = struct {
    name: []const u8,
    qualifier: ?[]const u8,
    type: SqlType,
    /// For a Parquet column of a type scratchdb cannot read: the Parquet
    /// type. Using the column is an error.
    unsupported: ?[]const u8 = null,
    /// Not part of `*` (the `filename` column of Parquet files).
    virtual: bool = false,
};

const Scope = struct {
    columns: []const ScopeColumn,
    has_from: bool,
    /// Select-list aliases usable in `ORDER BY` expressions, for names no
    /// column of `columns` has (design D2).
    aliases: []const Alias = &.{},
};

const Alias = struct {
    name: []const u8,
    expr: *const bound.Expr,
};

/// Marks the source columns `e` references.
fn markColumns(e: *const bound.Expr, read: []bool) void {
    switch (e.kind) {
        .constant => {},
        .column => |i| read[i] = true,
        .neg, .not, .cast => |o| markColumns(o, read),
        .arith => |x| {
            markColumns(x.left, read);
            markColumns(x.right, read);
        },
        .compare => |x| {
            markColumns(x.left, read);
            markColumns(x.right, read);
        },
        .logic => |x| {
            markColumns(x.left, read);
            markColumns(x.right, read);
        },
        .concat => |x| {
            markColumns(x.left, read);
            markColumns(x.right, read);
        },
        .is_null => |x| markColumns(x.operand, read),
        .case => |x| {
            for (x.whens) |w| {
                markColumns(w.condition, read);
                markColumns(w.result, read);
            }
            if (x.else_result) |r| markColumns(r, read);
        },
        .call => |x| for (x.args) |arg| markColumns(arg, read),
        .external_call => |x| for (x.args) |arg| markColumns(arg, read),
        .in_list => |x| {
            markColumns(x.operand, read);
            for (x.items) |item| markColumns(item, read);
        },
    }
}

/// The first column reference in `e`, if any.
fn firstColumn(e: *const ast.Expr) ?*const ast.Expr {
    return switch (e.kind) {
        .integer, .decimal, .float, .string, .boolean, .null => null,
        .column => e,
        .unary => |u| firstColumn(u.operand),
        .binary => |x| firstColumn(x.left) orelse firstColumn(x.right),
        .is_null => |x| firstColumn(x.operand),
        .cast => |x| firstColumn(x.operand),
        .case => |x| blk: {
            if (x.operand) |o| if (firstColumn(o)) |c| break :blk c;
            for (x.whens) |w| {
                if (firstColumn(w.condition) orelse firstColumn(w.result)) |c| break :blk c;
            }
            break :blk if (x.else_result) |r| firstColumn(r) else null;
        },
        .call => |x| firstOf(x.args),
        .between => |x| firstColumn(x.operand) orelse firstColumn(x.low) orelse firstColumn(x.high),
        .in_list => |x| firstColumn(x.operand) orelse firstOf(x.items),
    };
}

fn firstOf(exprs: []const *const ast.Expr) ?*const ast.Expr {
    for (exprs) |e| {
        if (firstColumn(e)) |c| return c;
    }
    return null;
}

/// Whether two bound expressions compute the same thing (spans aside).
fn sameExpr(x: *const bound.Expr, y: *const bound.Expr) bool {
    if (!x.type.eql(y.type)) return false;
    if (std.meta.activeTag(x.kind) != std.meta.activeTag(y.kind)) return false;
    return switch (x.kind) {
        .constant => |v| sameValue(v, y.kind.constant),
        .column => |i| i == y.kind.column,
        .neg => |o| sameExpr(o, y.kind.neg),
        .not => |o| sameExpr(o, y.kind.not),
        .cast => |o| sameExpr(o, y.kind.cast),
        .arith => |a| a.op == y.kind.arith.op and sameExpr(a.left, y.kind.arith.left) and sameExpr(a.right, y.kind.arith.right),
        .compare => |c| c.op == y.kind.compare.op and sameExpr(c.left, y.kind.compare.left) and sameExpr(c.right, y.kind.compare.right),
        .logic => |l| l.is_and == y.kind.logic.is_and and sameExpr(l.left, y.kind.logic.left) and sameExpr(l.right, y.kind.logic.right),
        .concat => |c| sameExpr(c.left, y.kind.concat.left) and sameExpr(c.right, y.kind.concat.right),
        .is_null => |n| n.negated == y.kind.is_null.negated and sameExpr(n.operand, y.kind.is_null.operand),
        .case => |c| blk: {
            const o = y.kind.case;
            if (c.whens.len != o.whens.len) break :blk false;
            for (c.whens, o.whens) |a, b| {
                if (!sameExpr(a.condition, b.condition) or !sameExpr(a.result, b.result)) break :blk false;
            }
            if (c.else_result == null or o.else_result == null) break :blk c.else_result == null and o.else_result == null;
            break :blk sameExpr(c.else_result.?, o.else_result.?);
        },
        .call => |c| c.function == y.kind.call.function and sameExprs(c.args, y.kind.call.args),
        .external_call => |c| c.function == y.kind.external_call.function and sameExprs(c.args, y.kind.external_call.args),
        .in_list => |l| l.negated == y.kind.in_list.negated and sameExpr(l.operand, y.kind.in_list.operand) and sameExprs(l.items, y.kind.in_list.items),
    };
}

fn sameExprs(xs: []const *const bound.Expr, ys: []const *const bound.Expr) bool {
    if (xs.len != ys.len) return false;
    for (xs, ys) |x, y| {
        if (!sameExpr(x, y)) return false;
    }
    return true;
}

fn sameValue(x: Value, y: Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .boolean => |v| v == y.boolean,
        .int => |v| v == y.int,
        .decimal => |v| v == y.decimal,
        .double => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(y.double)),
        .varchar => |v| std.mem.eql(u8, v, y.varchar),
    };
}

/// A column of a table read from Parquet files.
const TableColumn = struct {
    name: []const u8,
    /// `.null` for an unsupported type.
    type: SqlType,
    /// The Parquet type of a column scratchdb cannot read.
    unsupported: ?[]const u8,
    /// The file the column first occurs in, and the one that gave it its
    /// current type (messages).
    first_file: usize,
    type_file: usize,
};

/// The combined schema of a set of files (design D5 of
/// zig-parquet-file-sets): columns matched by name, types widened only
/// losslessly. File columns named like a partition key (case-insensitively)
/// are left out (design D3 of zig-hive-partitions).
const Schema = struct {
    b: *Binder,
    /// Partition keys, which hide file columns of the same name.
    hidden: []const []const u8 = &.{},
    columns: std.ArrayList(TableColumn) = .empty,
    /// Per file: per file column, its table column, or null if hidden.
    maps: std.ArrayList([]const ?u32) = .empty,

    fn add(s: *Schema, files: []const bound.ParquetFile, fi: usize) Error!void {
        const b = s.b;
        const file = files[fi].file;
        const before = s.columns.items.len;
        const map = try b.arena.alloc(?u32, file.columns.len);
        const taken = try b.arena.alloc(bool, before);
        @memset(taken, false);
        columns: for (file.columns, map) |c, *m| {
            for (s.hidden) |key| {
                if (std.ascii.eqlIgnoreCase(key, c.name)) {
                    m.* = null;
                    continue :columns;
                }
            }
            const t = try s.match(files, fi, c.name, before);
            if (t) |ti| {
                if (taken[ti]) {
                    return b.d.fail(.binding, "column \"{s}\" of \"{s}\" matches column \"{s}\" (from \"{s}\") that another of its columns matches already", .{ c.name, files[fi].path, s.columns.items[ti].name, files[s.columns.items[ti].first_file].path });
                }
                taken[ti] = true;
                try s.combine(files, fi, ti, c);
                m.* = @intCast(ti);
            } else {
                m.* = @intCast(s.columns.items.len);
                try s.columns.append(b.arena, .{
                    .name = c.name,
                    .type = switch (c.kind) {
                        .supported => |x| x.type,
                        .unsupported => .null,
                    },
                    .unsupported = switch (c.kind) {
                        .supported => null,
                        .unsupported => |u| u,
                    },
                    .first_file = fi,
                    .type_file = fi,
                });
            }
        }
        try s.maps.append(b.arena, map);
    }

    /// The table column (among the first `before`, those of earlier
    /// files) a file column matches: the same name, else the one that
    /// equals it case-insensitively.
    fn match(s: *Schema, files: []const bound.ParquetFile, fi: usize, name: []const u8, before: usize) Error!?usize {
        const columns = s.columns.items[0..before];
        for (columns, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, name)) return i;
        }
        var found: ?usize = null;
        for (columns, 0..) |c, i| {
            if (!std.ascii.eqlIgnoreCase(c.name, name)) continue;
            if (found) |first| {
                const b = s.b;
                const x = columns[first];
                return b.d.failHint(.binding, "columns \"{s}\" (from \"{s}\") and \"{s}\" (from \"{s}\") both match column \"{s}\" of \"{s}\"", .{
                    x.name, files[x.first_file].path, c.name, files[c.first_file].path, name, files[fi].path,
                }, "read the files separately, or rename the columns so their names differ in more than letter case", .{});
            }
            found = i;
        }
        return found;
    }

    fn combine(s: *Schema, files: []const bound.ParquetFile, fi: usize, ti: usize, c: parquet.Column) Error!void {
        const b = s.b;
        const t = &s.columns.items[ti];
        const old_desc = try describe(b.arena, t.type, t.unsupported);
        switch (c.kind) {
            .unsupported => |u| {
                if (t.unsupported) |tu| if (std.mem.eql(u8, tu, u)) return;
                return s.clash(files, fi, t, old_desc, u);
            },
            .supported => |x| {
                if (t.unsupported != null) return s.clash(files, fi, t, old_desc, try describe(b.arena, x.type, null));
                if (t.type.eql(x.type)) return;
                if (t.type.isInteger() and x.type.isInteger()) {
                    t.type = .bigint;
                    t.type_file = fi;
                    return;
                }
                if (t.type == .decimal and x.type == .decimal) {
                    const p = t.type.decimal;
                    const q = x.type.decimal;
                    const scale = @max(p.scale, q.scale);
                    const digits = @as(u16, @max(p.integerDigits(), q.integerDigits())) + scale;
                    if (digits > types.sql_type.max_decimal_precision) {
                        return b.d.fail(.binding, "column \"{s}\" cannot hold both {f} of \"{s}\" and {f} of \"{s}\": that needs {d} digits, more than 38", .{
                            t.name, t.type, files[t.type_file].path, x.type, files[fi].path, digits,
                        });
                    }
                    t.type = types.sql_type.decimal(@intCast(digits), scale);
                    t.type_file = fi;
                    return;
                }
                return s.clash(files, fi, t, old_desc, try describe(b.arena, x.type, null));
            },
        }
    }

    fn clash(s: *Schema, files: []const bound.ParquetFile, fi: usize, t: *const TableColumn, old: []const u8, new: []const u8) Error {
        return s.b.d.failHint(.binding, "column \"{s}\" has type {s} in \"{s}\" but {s} in \"{s}\"", .{
            t.name, old, files[t.type_file].path, new, files[fi].path,
        }, "read the files separately, or convert them to one type", .{});
    }

    fn describe(a: std.mem.Allocator, t: SqlType, unsupported: ?[]const u8) error{OutOfMemory}![]const u8 {
        if (unsupported) |u| return u;
        return std.fmt.allocPrint(a, "{f}", .{t});
    }
};

const Binder = struct {
    arena: std.mem.Allocator,
    env: Env,
    text: []const u8,
    d: *Diagnostic,
    /// The columns of the last table bound by `parquetFiles`.
    table_columns: std.ArrayList(TableColumn) = .empty,

    fn newExpr(b: *Binder, e: bound.Expr) Error!*const bound.Expr {
        const p = try b.arena.create(bound.Expr);
        p.* = e;
        return p;
    }

    fn spanText(b: *const Binder, span: ast.Span) []const u8 {
        return span.text(b.text);
    }

    // Queries -----------------------------------------------------------

    fn query(b: *Binder, q: ast.Query) Error!bound.Query {
        var result = switch (q.body) {
            .select => |s| try b.select(s, q.order_by),
            .values => |v| try b.valuesQuery(v, q.order_by),
        };
        if (q.limit) |e| result.limit = try b.limitValue(e, "LIMIT");
        if (q.offset) |e| result.offset = try b.limitValue(e, "OFFSET");
        return result;
    }

    /// A `LIMIT` or `OFFSET` value: a constant expression without columns,
    /// converted as by `CAST(... AS BIGINT)` (design D2). The executor
    /// evaluates it once and checks its sign.
    fn limitValue(b: *Binder, e: *const ast.Expr, clause: []const u8) Error!*const bound.Expr {
        if (firstColumn(e)) |c| {
            return b.d.fail(.binding, "{s} must be a constant, but {s} is a column reference", .{ clause, b.spanText(c.span) });
        }
        const empty: Scope = .{ .columns = &.{}, .has_from = false };
        const v = try b.expr(e, empty);
        switch (v.type) {
            .null, .integer, .bigint, .decimal, .double, .varchar => {},
            else => return b.d.fail(.type, "{s} must be a number, not {f}", .{ clause, v.type }),
        }
        return b.explicitCast(v, .bigint, e.span);
    }

    const BoundValues = struct {
        rows: []const []const *const bound.Expr,
        types: []const SqlType,
    };

    fn values(b: *Binder, v: ast.Values) Error!BoundValues {
        const empty: Scope = .{ .columns = &.{}, .has_from = false };
        const width = v.rows[0].len;
        const rows = try b.arena.alloc([]*const bound.Expr, v.rows.len);
        for (v.rows, rows) |row, *out| {
            out.* = try b.arena.alloc(*const bound.Expr, width);
            for (row, out.*) |e, *o| o.* = try b.expr(e, empty);
        }
        const column_types = try b.arena.alloc(SqlType, width);
        const column = try b.arena.alloc(*const bound.Expr, rows.len);
        for (0..width) |c| {
            for (rows, column) |row, *e| e.* = row[c];
            column_types[c] = try b.unify(column, "VALUES column");
            for (rows) |row| row[c] = try b.coerce(row[c], column_types[c]);
        }
        return .{ .rows = @ptrCast(rows), .types = column_types };
    }

    fn valuesQuery(b: *Binder, v: ast.Values, order_by: []const ast.OrderItem) Error!bound.Query {
        const bv = try b.values(v);
        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var columns: std.ArrayList(bound.Column) = .empty;
        const scope_columns = try b.arena.alloc(ScopeColumn, bv.types.len);
        for (bv.types, scope_columns, 0..) |t, *sc, i| {
            try projections.append(b.arena, try b.newExpr(.{ .type = t, .span = v.span, .kind = .{ .column = @intCast(i) } }));
            const name = try std.fmt.allocPrint(b.arena, "column{d}", .{i + 1});
            try columns.append(b.arena, .{ .name = name, .type = t });
            sc.* = .{ .name = name, .qualifier = null, .type = t };
        }
        const visible = columns.items.len;
        const order = try b.orderBy(order_by, .{ .columns = scope_columns, .has_from = true }, &projections, columns.items, false);
        return .{
            .source = .{ .values = bv.rows },
            .source_types = bv.types,
            .filter = null,
            .projections = projections.items,
            .columns = columns.items,
            .order = order,
            .hidden = @intCast(projections.items.len - visible),
        };
    }

    /// Resolves the `ORDER BY` keys of a query level (design D2): an
    /// integer literal is a position, a bare name an output column,
    /// anything else an expression over the input columns with the
    /// select list's aliases as a fallback. Keys that are not output
    /// columns are appended to `projections` as hidden columns.
    fn orderBy(b: *Binder, items: []const ast.OrderItem, scope: Scope, projections: *std.ArrayList(*const bound.Expr), columns: []const bound.Column, distinct: bool) Error![]const bound.SortKey {
        if (items.len == 0) return &.{};
        const visible = columns.len;
        const keys = try b.arena.alloc(bound.SortKey, items.len);
        for (items, keys) |item, *key| {
            key.* = .{ .column = undefined, .descending = item.descending, .nulls_first = item.nulls_first orelse false };
            const e = item.expr;
            switch (e.kind) {
                .integer => |digits| {
                    const position = std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64);
                    if (position < 1 or position > visible) {
                        return b.d.fail(.binding, "ORDER BY position {s} is not in the select list, which has {d} column{s}", .{ digits, visible, if (visible == 1) "" else "s" });
                    }
                    key.column = @intCast(position - 1);
                    continue;
                },
                .decimal, .float, .string, .boolean, .null => return b.d.failHint(.binding, "non-integer constant {s} in ORDER BY", .{b.spanText(e.span)}, "write a column position, such as ORDER BY 1, or an expression", .{}),
                .column => |c| if (c.qualifier == null) {
                    if (try b.outputColumn(c.name, projections.items[0..visible], columns)) |i| {
                        key.column = i;
                        continue;
                    }
                },
                else => {},
            }
            var bound_key = try b.expr(e, scope);
            if (bound_key.untyped) bound_key = try b.coerce(bound_key, .varchar);
            for (projections.items, 0..) |p, i| {
                if (sameExpr(p, bound_key)) {
                    key.column = @intCast(i);
                    break;
                }
            } else {
                if (distinct) {
                    return b.d.failHint(.binding, "for SELECT DISTINCT, ORDER BY expressions must appear in the select list: {s}", .{b.spanText(e.span)}, "add {s} to the select list", .{b.spanText(e.span)});
                }
                key.column = @intCast(projections.items.len);
                try projections.append(b.arena, bound_key);
            }
        }
        return keys;
    }

    /// The output column a bare name in `ORDER BY` names, as in "Name
    /// matching": the same spelling first, else case-insensitively. Several
    /// matches are fine when they are the same expression.
    fn outputColumn(b: *Binder, name: ast.Name, projections: []const *const bound.Expr, columns: []const bound.Column) Error!?u32 {
        var exact: ?u32 = null;
        var any: ?u32 = null;
        var exact_ambiguous = false;
        var any_ambiguous = false;
        for (columns, 0..) |c, ii| {
            const i: u32 = @intCast(ii);
            if (!std.ascii.eqlIgnoreCase(c.name, name.value)) continue;
            if (std.mem.eql(u8, c.name, name.value)) {
                if (exact) |first| {
                    if (!sameExpr(projections[first], projections[i])) exact_ambiguous = true;
                } else exact = i;
            }
            if (any) |first| {
                if (!sameExpr(projections[first], projections[i])) any_ambiguous = true;
            } else any = i;
        }
        if (exact) |i| {
            if (exact_ambiguous) return b.d.fail(.binding, "ORDER BY \"{s}\" is ambiguous: several output columns have that name", .{name.value});
            return i;
        }
        if (any_ambiguous) return b.d.failHint(.binding, "ORDER BY \"{s}\" is ambiguous: several output columns match it", .{name.value}, "write the name with its exact spelling in double quotes", .{});
        return any;
    }

    fn select(b: *Binder, s: ast.Select, order_by: []const ast.OrderItem) Error!bound.Query {
        var source: bound.Source = .one_row;
        var scope: Scope = .{ .columns = &.{}, .has_from = false };
        if (s.from) |from| {
            const derived = try b.tableRef(from);
            source = derived.source;
            scope = .{ .columns = derived.columns, .has_from = true };
        }
        const source_types = try b.arena.alloc(SqlType, scope.columns.len);
        for (scope.columns, source_types) |c, *t| t.* = c.type;

        var filter: ?*const bound.Expr = null;
        if (s.where) |w| {
            const condition = try b.booleanOperand(try b.expr(w, scope));
            if (condition.type != .boolean) {
                return b.d.fail(.type, "WHERE condition must be BOOLEAN, not {f}", .{condition.type});
            }
            filter = condition;
        }

        var projections: std.ArrayList(*const bound.Expr) = .empty;
        var columns: std.ArrayList(bound.Column) = .empty;
        var aliases: std.ArrayList(Alias) = .empty;
        for (s.items) |item| switch (item) {
            .star => |span| {
                if (!scope.has_from) return b.d.fail(.binding, "SELECT * needs a FROM clause", .{});
                for (scope.columns, 0..) |c, i| {
                    if (!c.virtual) try b.addColumnRef(&projections, &columns, c, i, span);
                }
            },
            .qualified_star => |qs| {
                var any = false;
                for (scope.columns, 0..) |c, i| {
                    if (c.virtual) continue;
                    if (c.qualifier) |q| if (std.ascii.eqlIgnoreCase(q, qs.qualifier.value)) {
                        try b.addColumnRef(&projections, &columns, c, i, qs.span);
                        any = true;
                    };
                }
                if (!any) return b.d.fail(.binding, "table \"{s}\" is not in FROM", .{qs.qualifier.value});
            },
            .expr => |e| {
                var bound_expr = try b.expr(e.expr, scope);
                if (bound_expr.untyped) bound_expr = try b.coerce(bound_expr, .varchar);
                const name = if (e.alias) |alias|
                    alias.value
                else if (e.expr.kind == .column)
                    scope.columns[bound_expr.kind.column].name
                else
                    try b.expressionName(e.expr.span, columns.items);
                try projections.append(b.arena, bound_expr);
                try columns.append(b.arena, .{ .name = name, .type = bound_expr.type });
                if (e.alias) |alias| try aliases.append(b.arena, .{ .name = alias.value, .expr = bound_expr });
            },
        };
        const visible = columns.items.len;
        var order_scope = scope;
        order_scope.aliases = aliases.items;
        const order = try b.orderBy(order_by, order_scope, &projections, columns.items, s.distinct);
        if (source == .parquet) {
            // Only the columns the query uses are read.
            const read = try b.arena.alloc(bool, scope.columns.len);
            @memset(read, false);
            if (filter) |f| markColumns(f, read);
            for (projections.items) |p| markColumns(p, read);
            source.parquet.read = read;
        }
        return .{
            .source = source,
            .source_types = source_types,
            .filter = filter,
            .projections = projections.items,
            .columns = columns.items,
            .distinct = s.distinct,
            .order = order,
            .hidden = @intCast(projections.items.len - visible),
        };
    }

    fn addColumnRef(b: *Binder, projections: *std.ArrayList(*const bound.Expr), columns: *std.ArrayList(bound.Column), c: ScopeColumn, i: usize, span: ast.Span) Error!void {
        try b.checkSupported(c);
        try projections.append(b.arena, try b.newExpr(.{ .type = c.type, .span = span, .kind = .{ .column = @intCast(i) } }));
        try columns.append(b.arena, .{ .name = c.name, .type = c.type });
    }

    /// The expression's text as written, whitespace runs collapsed to one
    /// space; `_1`, `_2`, ... when it repeats an earlier output name.
    fn expressionName(b: *Binder, span: ast.Span, earlier: []const bound.Column) Error![]const u8 {
        var name: std.ArrayList(u8) = .empty;
        var in_space = false;
        for (b.spanText(span)) |c| {
            if (std.ascii.isWhitespace(c)) {
                in_space = true;
                continue;
            }
            if (in_space and name.items.len > 0) try name.append(b.arena, ' ');
            in_space = false;
            try name.append(b.arena, c);
        }
        var candidate: []const u8 = name.items;
        var suffix: usize = 0;
        while (taken(earlier, candidate)) {
            suffix += 1;
            candidate = try std.fmt.allocPrint(b.arena, "{s}_{d}", .{ name.items, suffix });
        }
        return candidate;
    }

    fn taken(columns: []const bound.Column, name: []const u8) bool {
        for (columns) |c| {
            if (std.mem.eql(u8, c.name, name)) return true;
        }
        return false;
    }

    const Derived = struct {
        source: bound.Source,
        columns: []const ScopeColumn,
    };

    fn tableRef(b: *Binder, ref: ast.TableRef) Error!Derived {
        var source: bound.Source = undefined;
        var names: std.ArrayList([]const u8) = .empty;
        var column_types: std.ArrayList(SqlType) = .empty;
        var unsupported: std.ArrayList(struct { index: usize, type: []const u8 }) = .empty;
        var default_alias: ?[]const u8 = null;
        var virtual: ?usize = null;
        switch (ref.kind) {
            .values => |v| {
                const bv = try b.values(v);
                source = .{ .values = bv.rows };
                for (bv.types, 0..) |t, i| {
                    try names.append(b.arena, try std.fmt.allocPrint(b.arena, "column{d}", .{i + 1}));
                    try column_types.append(b.arena, t);
                }
            },
            .subquery => |q| {
                const inner = try b.arena.create(bound.Query);
                inner.* = try b.query(q.*);
                source = .{ .query = inner };
                for (inner.columns) |c| {
                    try names.append(b.arena, c.name);
                    try column_types.append(b.arena, c.type);
                }
            },
            .table => |n| return b.d.fail(.binding, "table \"{s}\" does not exist", .{n.value}),
            .function => |f| {
                if (!std.ascii.eqlIgnoreCase(f.name.value, "read_parquet")) {
                    return b.d.fail(.binding, "table function \"{s}\" does not exist", .{f.name.value});
                }
                if (f.args.len != 1) {
                    return b.d.fail(.binding, "read_parquet takes one argument, a file path or a glob pattern, not {d}", .{f.args.len});
                }
                const path = switch (f.args[0].kind) {
                    .string => |v| v,
                    else => return b.d.fail(.binding, "read_parquet needs a string literal path, not {s}", .{b.spanText(f.args[0].span)}),
                };
                default_alias = "read_parquet";
                source = .{ .parquet = try b.parquetFiles(path) };
            },
            .path => |p| {
                if (!std.ascii.endsWithIgnoreCase(p, ".parquet")) {
                    return b.d.failHint(.binding, "cannot read \"{s}\": only .parquet files can be queried by path", .{p}, "read_parquet('{s}') reads a Parquet file of any name", .{p});
                }
                default_alias = if (fs.glob.isPattern(p)) p else std.fs.path.stem(p);
                source = .{ .parquet = try b.parquetFiles(p) };
            },
        }
        if (source == .parquet) {
            for (b.table_columns.items, 0..) |c, i| {
                try names.append(b.arena, c.name);
                try column_types.append(b.arena, c.type);
                if (c.unsupported) |u| try unsupported.append(b.arena, .{ .index = i, .type = u });
            }
            if (source.parquet.filename) |i| {
                try names.append(b.arena, "filename");
                try column_types.append(b.arena, .varchar);
                virtual = i;
            }
        }
        const alias: ?[]const u8 = if (ref.alias) |a| a.value else default_alias;
        // The virtual column is not renamed by a column list.
        const nameable = names.items.len - @intFromBool(virtual != null);
        if (ref.columns.len > nameable) {
            return b.d.fail(.binding, "table \"{s}\" has {d} column{s} but {d} names were given", .{
                alias orelse "",
                nameable,
                if (nameable == 1) "" else "s",
                ref.columns.len,
            });
        }
        for (ref.columns, 0..) |c, i| names.items[i] = c.value;
        const columns = try b.arena.alloc(ScopeColumn, names.items.len);
        for (columns, names.items, column_types.items) |*c, n, t| c.* = .{ .name = n, .qualifier = alias, .type = t };
        for (unsupported.items) |u| columns[u.index].unsupported = u.type;
        if (virtual) |i| columns[i].virtual = true;
        return .{ .source = source, .columns = columns };
    }

    /// The files a path or glob pattern names, their footers and the table
    /// they form (design D2, D5, D6 of zig-parquet-file-sets); the table's
    /// columns are left in `table_columns`.
    fn parquetFiles(b: *Binder, path: []const u8) Error!bound.Parquet {
        const paths: []const []const u8 = if (fs.glob.isPattern(path))
            try fs.glob.expand(b.arena, b.env.io, path, b.d)
        else
            &.{path};
        const files = try b.arena.alloc(bound.ParquetFile, paths.len);
        const keys = try b.partitionKeys(paths);
        var schema: Schema = .{ .b = b, .hidden = keys.names };
        for (paths, files, 0..) |p, *f, i| {
            const file = try b.readFooter(p);
            f.* = .{ .path = p, .file = file, .columns = &.{} };
            try schema.add(files, i);
        }
        // Partition columns follow the file columns.
        const file_width = schema.columns.items.len;
        const key_types = try b.arena.alloc(SqlType, keys.names.len);
        const column_values = try b.arena.alloc(?[]const u8, paths.len);
        for (keys.names, key_types, 0..) |name, *t, k| {
            for (column_values, keys.values) |*v, file_values| v.* = file_values[k];
            t.* = partition.inferType(column_values);
            try schema.columns.append(b.arena, .{ .name = name, .type = t.*, .unsupported = null, .first_file = keys.first_file[k], .type_file = keys.first_file[k] });
        }
        const width = schema.columns.items.len;
        var filename: ?u32 = @intCast(width);
        for (schema.columns.items) |c| {
            if (std.ascii.eqlIgnoreCase(c.name, "filename")) filename = null;
        }
        // Each file's map from source columns (partition columns and
        // `filename` included, never in a file) to its columns or
        // constants.
        for (files, schema.maps.items, keys.values) |*f, map, file_values| {
            const columns = try b.arena.alloc(bound.Fill, width + @intFromBool(filename != null));
            @memset(columns, .{ .constant = .null });
            for (map, 0..) |t, c| if (t) |ti| {
                columns[ti] = .{ .file = @intCast(c) };
            };
            for (file_values, key_types, columns[file_width..width]) |v, t, *fill| {
                fill.* = .{ .constant = try b.partitionValue(f.path, v, t) };
            }
            if (filename) |i| columns[i] = .{ .constant = .{ .varchar = f.path } };
            f.columns = columns;
        }
        b.table_columns = schema.columns;
        return .{ .files = files, .read = &.{}, .filename = filename };
    }

    const PartitionKeys = struct {
        /// Spelled as first seen.
        names: []const []const u8,
        /// Per key: the file it first occurs in.
        first_file: []const usize,
        /// Per file, per key: its value; null when the file's path lacks the
        /// key or holds the NULL marker.
        values: []const []const ?[]const u8,
    };

    /// The partition keys of a set of paths (design D3 of
    /// zig-hive-partitions): files in read order, keys in directory order,
    /// matched case-insensitively.
    fn partitionKeys(b: *Binder, paths: []const []const u8) Error!PartitionKeys {
        const per_file = try b.arena.alloc([]const partition.Pair, paths.len);
        var names: std.ArrayList([]const u8) = .empty;
        var first_file: std.ArrayList(usize) = .empty;
        for (paths, per_file, 0..) |p, *pairs, fi| {
            pairs.* = try partition.parse(b.arena, p);
            for (pairs.*) |pair| {
                if (keyIndex(names.items, pair.key) == null) {
                    try names.append(b.arena, pair.key);
                    try first_file.append(b.arena, fi);
                }
            }
        }
        const file_values = try b.arena.alloc([]const ?[]const u8, paths.len);
        for (file_values, per_file) |*v, pairs| {
            const row = try b.arena.alloc(?[]const u8, names.items.len);
            @memset(row, null);
            for (pairs) |pair| {
                // Every key of the file was added above.
                if (keyIndex(names.items, pair.key)) |k| row[k] = pair.value;
            }
            v.* = row;
        }
        return .{ .names = names.items, .first_file = first_file.items, .values = file_values };
    }

    fn keyIndex(names: []const []const u8, key: []const u8) ?usize {
        for (names, 0..) |n, i| {
            if (std.ascii.eqlIgnoreCase(n, key)) return i;
        }
        return null;
    }

    /// A partition value as a value of its column's type.
    fn partitionValue(b: *Binder, path: []const u8, text: ?[]const u8, t: SqlType) Error!Value {
        const v = text orelse return .null;
        return switch (t) {
            .bigint => .{ .int = partition.parseInteger(v) orelse
                return b.d.fail(.internal, "partition value \"{s}\" of \"{s}\" is not a BIGINT", .{ v, path }) },
            .varchar => .{ .varchar = v },
            else => b.d.fail(.internal, "partition column of type {f}", .{t}),
        };
    }

    /// Opens a file and decodes its footer (design D3 of
    /// zig-parquet-file-sets): one read of the file's last bytes, a second
    /// one if the footer is longer.
    fn readFooter(b: *Binder, path: []const u8) Error!*const parquet.File {
        var f = try fs.File.open(b.env.io, path, b.d);
        defer f.close();
        var tail = try b.arena.alloc(u8, @intCast(@min(f.size, parquet.file.tail_size)));
        try f.readAtOrFail(tail, f.size - tail.len, b.d);
        const need = try parquet.File.footerSize(path, tail, f.size, b.d);
        if (need > tail.len) {
            tail = try b.arena.alloc(u8, @intCast(need));
            try f.readAtOrFail(tail, f.size - tail.len, b.d);
        }
        const file = try b.arena.create(parquet.File);
        file.* = try parquet.File.open(b.arena, path, tail, f.size, b.d);
        return file;
    }

    fn checkSupported(b: *Binder, c: ScopeColumn) Error!void {
        if (c.unsupported) |t| {
            return b.d.fail(.binding, "column \"{s}\" has Parquet type {s}, which is not supported yet", .{ c.name, t });
        }
    }

    // Names -------------------------------------------------------------

    fn resolveColumn(b: *Binder, qualifier: ?ast.Name, name: ast.Name, scope: Scope) Error!u32 {
        var candidates: std.ArrayList(u32) = .empty;
        var qualifier_known = qualifier == null;
        for (scope.columns, 0..) |c, i| {
            if (qualifier) |q| {
                const cq = c.qualifier orelse continue;
                if (!std.ascii.eqlIgnoreCase(cq, q.value)) continue;
                qualifier_known = true;
            }
            if (std.ascii.eqlIgnoreCase(c.name, name.value)) try candidates.append(b.arena, @intCast(i));
        }
        if (!qualifier_known) return b.d.fail(.binding, "table \"{s}\" is not in FROM", .{qualifier.?.value});
        var exact: ?u32 = null;
        var exact_count: usize = 0;
        for (candidates.items) |i| {
            if (std.mem.eql(u8, scope.columns[i].name, name.value)) {
                exact = i;
                exact_count += 1;
            }
        }
        if (exact_count == 1) return exact.?;
        if (exact_count > 1) return b.d.fail(.binding, "column reference \"{s}\" is ambiguous", .{name.value});
        if (candidates.items.len == 1) return candidates.items[0];
        if (candidates.items.len > 1) {
            var list: std.ArrayList(u8) = .empty;
            for (candidates.items, 0..) |i, n| {
                try list.print(b.arena, "{s}\"{s}\"", .{ if (n == 0) "" else ", ", scope.columns[i].name });
            }
            return b.d.failHint(.binding, "column reference \"{s}\" matches {s}", .{ name.value, list.items }, "write the name with its exact spelling in double quotes", .{});
        }
        return b.d.fail(.binding, "column \"{s}\" does not exist", .{name.value});
    }

    // Expressions -------------------------------------------------------

    fn expr(b: *Binder, e: *const ast.Expr, scope: Scope) Error!*const bound.Expr {
        const span = e.span;
        switch (e.kind) {
            .integer => |digits| return b.integerLiteral(digits, span),
            .decimal => |digits| return b.decimalLiteral(digits, span),
            .float => |digits| {
                const v = types.cast.parseDouble(digits) catch
                    return b.d.fail(.type, "literal {s} is out of range for DOUBLE", .{digits});
                return b.constant(.double, .{ .double = v }, span);
            },
            .string => |s| return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .constant = .{ .varchar = s } }, .untyped = true }),
            .boolean => |v| return b.constant(.boolean, .{ .boolean = v }, span),
            .null => return b.constant(.null, .null, span),
            .column => |c| {
                if (c.qualifier == null and !hasColumn(scope, c.name.value)) {
                    if (try b.resolveAlias(c.name, scope.aliases)) |alias| return alias;
                }
                const i = try b.resolveColumn(c.qualifier, c.name, scope);
                try b.checkSupported(scope.columns[i]);
                return b.newExpr(.{ .type = scope.columns[i].type, .span = span, .kind = .{ .column = i } });
            },
            .unary => |u| {
                const operand = try b.expr(u.operand, scope);
                switch (u.op) {
                    .not => {
                        const o = try b.booleanOperand(operand);
                        if (o.type != .boolean) return b.d.fail(.type, "NOT needs a BOOLEAN operand, not {f}", .{o.type});
                        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = o } });
                    },
                    .neg, .plus => {
                        var o = operand;
                        if (o.type == .null) o = try b.coerce(o, .bigint);
                        if (o.type.family() != .numeric) {
                            return b.d.fail(.type, "operator {s} cannot be applied to {f}", .{ if (u.op == .neg) "-" else "+", o.type });
                        }
                        if (o.type == .integer) o = try b.coerce(o, .bigint);
                        if (u.op == .plus) return o;
                        return b.newExpr(.{ .type = o.type, .span = span, .kind = .{ .neg = o } });
                    },
                }
            },
            .binary => |bin| {
                const left = try b.expr(bin.left, scope);
                const right = try b.expr(bin.right, scope);
                return switch (bin.op) {
                    .add => b.arith(.add, left, right, span),
                    .sub => b.arith(.sub, left, right, span),
                    .mul => b.arith(.mul, left, right, span),
                    .div => b.arith(.div, left, right, span),
                    .int_div => b.arith(.int_div, left, right, span),
                    .mod => b.arith(.mod, left, right, span),
                    .eq => b.compare(.eq, left, right, span),
                    .neq => b.compare(.neq, left, right, span),
                    .lt => b.compare(.lt, left, right, span),
                    .le => b.compare(.le, left, right, span),
                    .gt => b.compare(.gt, left, right, span),
                    .ge => b.compare(.ge, left, right, span),
                    .@"and", .@"or" => b.logic(bin.op == .@"and", left, right, span),
                    .concat => b.concat(left, right, span),
                };
            },
            .is_null => |n| {
                const operand = try b.expr(n.operand, scope);
                return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .is_null = .{ .operand = operand, .negated = n.negated } } });
            },
            .case => |c| return b.caseExpr(c.operand, c.whens, c.else_result, scope, span),
            .cast => |c| {
                const target = try b.resolveType(c.type_name);
                return b.explicitCast(try b.expr(c.operand, scope), target, span);
            },
            .call => |c| return b.call(c.name, c.args, c.star, scope, span),
            .between => |x| {
                // x >= low AND x <= high (design D2).
                const operand = try b.expr(x.operand, scope);
                const low = try b.compare(.ge, operand, try b.expr(x.low, scope), span);
                const high = try b.compare(.le, operand, try b.expr(x.high, scope), span);
                const both = try b.logic(true, low, high, span);
                if (!x.negated) return both;
                return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = both } });
            },
            .in_list => |x| return b.inList(x.operand, x.items, x.negated, scope, span),
        }
    }

    /// The select-list alias a name means (as in "Name matching": the same
    /// spelling first, else case-insensitively; several are fine when they
    /// stand for the same expression).
    fn resolveAlias(b: *Binder, name: ast.Name, aliases: []const Alias) Error!?*const bound.Expr {
        for ([_]bool{ true, false }) |exact| {
            var found: ?*const bound.Expr = null;
            for (aliases) |alias| {
                const match = if (exact) std.mem.eql(u8, alias.name, name.value) else std.ascii.eqlIgnoreCase(alias.name, name.value);
                if (!match) continue;
                if (found) |f| {
                    if (!sameExpr(f, alias.expr)) return b.d.fail(.binding, "\"{s}\" in ORDER BY is ambiguous: several select-list aliases have that name", .{name.value});
                } else found = alias.expr;
            }
            if (found) |f| return f;
        }
        return null;
    }

    fn hasColumn(scope: Scope, name: []const u8) bool {
        for (scope.columns) |c| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) return true;
        }
        return false;
    }

    /// `x IN (items)`: each item is compared as `x = item` would be; with
    /// one comparison type for all, an `in_list`, otherwise an `OR` chain
    /// of `=` (design D2).
    fn inList(b: *Binder, operand_ast: *const ast.Expr, items_ast: []const *const ast.Expr, negated: bool, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const operand = try b.expr(operand_ast, scope);
        const comparisons = try b.arena.alloc(*const bound.Expr, items_ast.len);
        var one_type = true;
        for (items_ast, comparisons) |item, *c| {
            c.* = try b.compare(.eq, operand, try b.expr(item, scope), item.span);
            if (!c.*.kind.compare.left.type.eql(comparisons[0].kind.compare.left.type)) one_type = false;
        }
        var result: *const bound.Expr = undefined;
        if (one_type) {
            const items = try b.arena.alloc(*const bound.Expr, comparisons.len);
            for (comparisons, items) |c, *item| item.* = c.kind.compare.right;
            return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .in_list = .{
                .operand = comparisons[0].kind.compare.left,
                .items = items,
                .negated = negated,
            } } });
        }
        result = comparisons[0];
        for (comparisons[1..]) |c| result = try b.logic(false, result, c, span);
        if (!negated) return result;
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .not = result } });
    }

    fn constant(b: *Binder, t: SqlType, v: Value, span: ast.Span) Error!*const bound.Expr {
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .constant = v } });
    }

    fn integerLiteral(b: *Binder, digits: []const u8, span: ast.Span) Error!*const bound.Expr {
        if (types.cast.parseInt(i64, digits)) |v| {
            return b.constant(.bigint, .{ .int = v }, span);
        } else |_| {}
        return b.decimalLiteral(digits, span);
    }

    fn decimalLiteral(b: *Binder, digits: []const u8, span: ast.Span) Error!*const bound.Expr {
        const parsed = types.cast.parseDecimal(digits) catch
            return b.d.fail(.type, "literal {s} has more than 38 digits", .{digits});
        return b.constant(.{ .decimal = parsed.type }, .{ .decimal = parsed.value }, span);
    }

    /// Fixes the type of an untyped literal next to a value of type `other`:
    /// it is read as a literal of `other`'s kind (a decimal keeps the digits
    /// it has). Other expressions are returned unchanged.
    fn adaptTo(b: *Binder, e: *const bound.Expr, other: SqlType) Error!*const bound.Expr {
        if (!e.untyped) return e;
        const s = e.kind.constant.varchar;
        return switch (other) {
            .null, .varchar => b.coerce(e, .varchar),
            .decimal => blk: {
                const parsed = types.cast.parseDecimal(s) catch |err| break :blk b.literalError(s, other, err);
                break :blk b.constant(.{ .decimal = parsed.type }, .{ .decimal = parsed.value }, e.span);
            },
            else => b.coerce(e, other),
        };
    }

    fn literalError(b: *Binder, s: []const u8, t: SqlType, err: anyerror) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.OutOfRange => b.d.fail(.type, "'{s}' is out of range for {f}", .{ s, t }),
            else => b.d.fail(.type, "'{s}' is not a valid {f}", .{ s, t }),
        };
    }

    /// Converts `e` to `target`: adapts untyped literals and NULL, inserts a
    /// cast node for numeric widening. Callers ensure the families fit.
    fn coerce(b: *Binder, e: *const bound.Expr, target: SqlType) Error!*const bound.Expr {
        if (e.type.eql(target) and !e.untyped) return e;
        if (e.untyped or e.kind == .constant) {
            const v = types.value.convert(b.arena, e.kind.constant, e.type, target) catch |err|
                return b.literalError(e.kind.constant.varchar, target, err);
            return b.constant(target, v, e.span);
        }
        return b.newExpr(.{ .type = target, .span = e.span, .kind = .{ .cast = e } });
    }

    /// The common type of several values; untyped literals adapt to the
    /// typed ones, and a group of only literals is `VARCHAR`.
    fn unify(b: *Binder, exprs: []*const bound.Expr, what: []const u8) Error!SqlType {
        var common: SqlType = .null;
        var any_untyped = false;
        for (exprs) |e| {
            if (e.untyped) {
                any_untyped = true;
                continue;
            }
            common = types.sql_type.commonType(common, e.type) orelse
                return b.d.failHint(.type, "{s} has values of types {f} and {f}", .{ what, common, e.type }, "convert them to one type with CAST", .{});
        }
        if (any_untyped) {
            if (common == .null) common = .varchar;
            for (exprs) |*e| {
                if (!e.*.untyped) continue;
                e.* = try b.adaptTo(e.*, common);
                common = types.sql_type.commonType(common, e.*.type).?;
            }
        }
        return common;
    }

    fn booleanOperand(b: *Binder, e: *const bound.Expr) Error!*const bound.Expr {
        if (e.untyped or e.type == .null) return b.coerce(e, .boolean);
        return e;
    }

    fn arith(b: *Binder, op: bound.ArithOp, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        var left = try b.adaptTo(left_in, if (right_in.untyped) .varchar else right_in.type);
        var right = try b.adaptTo(right_in, left.type);
        if (left.type == .null and right.type == .null) {
            left = try b.coerce(left, .bigint);
            right = try b.coerce(right, .bigint);
        } else if (left.type == .null) {
            left = try b.coerce(left, right.type);
        } else if (right.type == .null) {
            right = try b.coerce(right, left.type);
        }
        if (left.type.family() != .numeric or right.type.family() != .numeric) {
            return b.d.fail(.type, "operator {s} cannot be applied to {f} and {f}", .{ op.symbol(), left.type, right.type });
        }
        var result: SqlType = undefined;
        if (op == .int_div) {
            if (!left.type.isInteger() or !right.type.isInteger()) {
                return b.d.fail(.type, "operator // needs integer operands, not {f} and {f}", .{ left.type, right.type });
            }
            result = .bigint;
        } else if (left.type == .double or right.type == .double) {
            result = .double;
        } else if (op == .div or left.type == .decimal or right.type == .decimal) {
            const ld = left.type.asDecimal().?;
            const rd = right.type.asDecimal().?;
            const rt = switch (op) {
                .add, .sub => decimal.addType(ld, rd),
                .mul => decimal.mulType(ld, rd) catch
                    return b.d.fail(.type, "the result of {s} would have more than 38 decimal places", .{b.spanText(span)}),
                .div => decimal.divType(ld, rd),
                .mod => decimal.modType(ld, rd),
                .int_div => unreachable,
            };
            left = try b.coerce(left, .{ .decimal = ld });
            right = try b.coerce(right, .{ .decimal = rd });
            return b.newExpr(.{ .type = .{ .decimal = rt }, .span = span, .kind = .{ .arith = .{ .op = op, .left = left, .right = right } } });
        } else {
            result = .bigint;
        }
        left = try b.coerce(left, result);
        right = try b.coerce(right, result);
        return b.newExpr(.{ .type = result, .span = span, .kind = .{ .arith = .{ .op = op, .left = left, .right = right } } });
    }

    fn compare(b: *Binder, op: bound.CompareOp, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        var left = try b.adaptTo(left_in, if (right_in.untyped) .varchar else right_in.type);
        var right = try b.adaptTo(right_in, left.type);
        const common = types.sql_type.commonType(left.type, right.type) orelse
            return b.d.failHint(.type, "cannot compare {f} and {f}", .{ left.type, right.type }, "convert one side with CAST, e.g. CAST({s} AS {f})", .{ b.spanText(right.span), left.type });
        const t: SqlType = if (common == .null) .boolean else common;
        left = try b.coerce(left, t);
        right = try b.coerce(right, t);
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .compare = .{ .op = op, .left = left, .right = right } } });
    }

    fn logic(b: *Binder, is_and: bool, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        const left = try b.booleanOperand(left_in);
        const right = try b.booleanOperand(right_in);
        if (left.type != .boolean or right.type != .boolean) {
            return b.d.fail(.type, "{s} needs BOOLEAN operands, not {f} and {f}", .{ if (is_and) "AND" else "OR", left.type, right.type });
        }
        return b.newExpr(.{ .type = .boolean, .span = span, .kind = .{ .logic = .{ .is_and = is_and, .left = left, .right = right } } });
    }

    fn concat(b: *Binder, left_in: *const bound.Expr, right_in: *const bound.Expr, span: ast.Span) Error!*const bound.Expr {
        if (left_in.type != .varchar and right_in.type != .varchar) {
            return b.d.fail(.type, "operator || needs a VARCHAR operand, not {f} and {f}", .{ left_in.type, right_in.type });
        }
        const left = try b.toVarchar(left_in);
        const right = try b.toVarchar(right_in);
        return b.newExpr(.{ .type = .varchar, .span = span, .kind = .{ .concat = .{ .left = left, .right = right } } });
    }

    /// Any value as `VARCHAR` (its value text), for `||`.
    fn toVarchar(b: *Binder, e: *const bound.Expr) Error!*const bound.Expr {
        if (e.untyped or e.type == .null or e.kind == .constant) return b.coerce(e, .varchar);
        if (e.type == .varchar) return e;
        return b.newExpr(.{ .type = .varchar, .span = e.span, .kind = .{ .cast = e } });
    }

    fn caseExpr(b: *Binder, operand: ?*const ast.Expr, whens: []const ast.When, else_ast: ?*const ast.Expr, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const bound_operand = if (operand) |o| try b.expr(o, scope) else null;
        const results = try b.arena.alloc(*const bound.Expr, whens.len + @intFromBool(else_ast != null));
        const conditions = try b.arena.alloc(*const bound.Expr, whens.len);
        for (whens, 0..) |w, i| {
            const c = try b.expr(w.condition, scope);
            if (bound_operand) |o| {
                conditions[i] = try b.compare(.eq, o, c, w.condition.span);
            } else {
                conditions[i] = try b.booleanOperand(c);
                if (conditions[i].type != .boolean) {
                    return b.d.fail(.type, "CASE WHEN condition must be BOOLEAN, not {f}", .{conditions[i].type});
                }
            }
            results[i] = try b.expr(w.result, scope);
        }
        if (else_ast) |e| results[whens.len] = try b.expr(e, scope);
        const t = try b.unify(results, "CASE");
        const out = try b.arena.alloc(bound.When, whens.len);
        for (out, conditions, 0..) |*w, c, i| w.* = .{ .condition = c, .result = try b.coerce(results[i], t) };
        const else_result = if (else_ast != null) try b.coerce(results[whens.len], t) else null;
        return b.newExpr(.{ .type = t, .span = span, .kind = .{ .case = .{ .whens = out, .else_result = else_result } } });
    }

    fn resolveType(b: *Binder, tn: ast.TypeName) Error!SqlType {
        const n = tn.name;
        const eq = std.mem.eql;
        const simple: ?SqlType = if (eq(u8, n, "BOOLEAN") or eq(u8, n, "BOOL"))
            .boolean
        else if (eq(u8, n, "INTEGER") or eq(u8, n, "INT") or eq(u8, n, "INT4"))
            .integer
        else if (eq(u8, n, "BIGINT") or eq(u8, n, "INT8"))
            .bigint
        else if (eq(u8, n, "DOUBLE") or eq(u8, n, "DOUBLE PRECISION") or eq(u8, n, "FLOAT8") or eq(u8, n, "FLOAT"))
            .double
        else if (eq(u8, n, "VARCHAR") or eq(u8, n, "TEXT") or eq(u8, n, "STRING"))
            .varchar
        else
            null;
        if (simple) |t| {
            // A length on VARCHAR is accepted and ignored, as DuckDB does.
            if (tn.params.len > 0 and t != .varchar) return b.d.fail(.type, "type {s} takes no parameters", .{n});
            return t;
        }
        if (eq(u8, n, "DECIMAL") or eq(u8, n, "NUMERIC")) {
            const p: u32 = if (tn.params.len > 0) tn.params[0] else 18;
            const s: u32 = if (tn.params.len > 1) tn.params[1] else if (tn.params.len == 1) 0 else 3;
            if (tn.params.len > 2 or p < 1 or p > types.sql_type.max_decimal_precision or s > p) {
                return b.d.fail(.type, "{s} must have a precision from 1 to 38 and a scale from 0 to the precision", .{b.spanText(tn.span)});
            }
            return types.sql_type.decimal(@intCast(p), @intCast(s));
        }
        return b.d.fail(.binding, "type \"{s}\" does not exist", .{b.spanText(tn.span)});
    }

    fn explicitCast(b: *Binder, operand: *const bound.Expr, target: SqlType, span: ast.Span) Error!*const bound.Expr {
        if (operand.untyped or operand.type == .null) {
            const e = try b.coerce(operand, target);
            return b.newExpr(.{ .type = target, .span = span, .kind = e.kind });
        }
        if (operand.type.eql(target)) return operand;
        return b.newExpr(.{ .type = target, .span = span, .kind = .{ .cast = operand } });
    }

    fn call(b: *Binder, name: ast.Name, args_ast: []const *const ast.Expr, star: bool, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        const fname = name.value;
        for (functions.aggregate_names) |a| {
            if (std.ascii.eqlIgnoreCase(fname, a)) return b.d.fail(.binding, "aggregate function {s} is not supported yet", .{fname});
        }
        const Known = struct { name: []const u8, f: ?bound.Function, min: usize, max: usize };
        const known = [_]Known{
            .{ .name = "upper", .f = .upper, .min = 1, .max = 1 },
            .{ .name = "lower", .f = .lower, .min = 1, .max = 1 },
            .{ .name = "length", .f = .length, .min = 1, .max = 1 },
            .{ .name = "coalesce", .f = .coalesce, .min = 1, .max = std.math.maxInt(usize) },
            .{ .name = "nullif", .f = .nullif, .min = 2, .max = 2 },
            .{ .name = "typeof", .f = null, .min = 1, .max = 1 },
        };
        comptime {
            // One list of built-in names: extensions may not take them.
            std.debug.assert(known.len == functions.scalar_names.len);
            for (known, functions.scalar_names) |k, n| std.debug.assert(std.mem.eql(u8, k.name, n));
        }
        const k = for (known) |k| {
            if (std.ascii.eqlIgnoreCase(fname, k.name)) break k;
        } else {
            if (b.env.functions) |registry| {
                if (registry.lookup(fname)) |f| return b.externalCall(f, args_ast, star, scope, span);
            }
            return b.d.fail(.binding, "function \"{s}\" does not exist", .{fname});
        };
        if (star or args_ast.len < k.min or args_ast.len > k.max) {
            if (k.min == k.max) return b.d.fail(.binding, "function {s} takes {d} argument{s}", .{ k.name, k.min, if (k.min == 1) "" else "s" });
            return b.d.fail(.binding, "function {s} takes at least {d} argument", .{ k.name, k.min });
        }
        const args = try b.arena.alloc(*const bound.Expr, args_ast.len);
        for (args_ast, args) |a, *o| o.* = try b.expr(a, scope);

        const f = k.f orelse {
            // typeof: the argument's type name, known at bind time.
            const t: SqlType = if (args[0].untyped) .varchar else args[0].type;
            return b.constant(.varchar, .{ .varchar = try std.fmt.allocPrint(b.arena, "{f}", .{t}) }, span);
        };
        switch (f) {
            .upper, .lower, .length => {
                if (args[0].type != .varchar and args[0].type != .null) {
                    return b.d.fail(.type, "function {s} needs a VARCHAR argument, not {f}", .{ k.name, args[0].type });
                }
                args[0] = try b.coerce(args[0], .varchar);
                const result: SqlType = if (f == .length) .bigint else .varchar;
                return b.newExpr(.{ .type = result, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
            .coalesce, .nullif => {
                const t = try b.unify(args, k.name);
                for (args) |*a| a.* = try b.coerce(a.*, t);
                return b.newExpr(.{ .type = t, .span = span, .kind = .{ .call = .{ .function = f, .args = args } } });
            },
        }
    }

    /// A call of an extension's function: arguments are checked like those
    /// of `upper` (in this version every argument is `VARCHAR`).
    fn externalCall(b: *Binder, f: *const functions.ExternalFunction, args_ast: []const *const ast.Expr, star: bool, scope: Scope, span: ast.Span) Error!*const bound.Expr {
        if (star or args_ast.len != f.args.len) {
            return b.d.fail(.binding, "function {s} takes {d} argument{s}", .{ f.name, f.args.len, if (f.args.len == 1) "" else "s" });
        }
        const args = try b.arena.alloc(*const bound.Expr, args_ast.len);
        for (args_ast, args, f.args) |a, *o, t| {
            const arg = try b.expr(a, scope);
            if (!arg.untyped and !arg.type.eql(t) and arg.type != .null) {
                return b.d.fail(.type, "function {s} needs a {f} argument, not {f}", .{ f.name, t, arg.type });
            }
            o.* = try b.coerce(arg, t);
        }
        return b.newExpr(.{ .type = f.result, .span = span, .kind = .{ .external_call = .{ .function = f, .args = args } } });
    }
};

// Tests ------------------------------------------------------------------

const testing = std.testing;
const parser = @import("../sql/parser.zig");

const Bound = struct {
    arena: std.heap.ArenaAllocator,
    plan: ?bound.Plan,
    d: Diagnostic,

    fn deinit(self: *Bound) void {
        self.arena.deinit();
    }

    fn columnNames(self: *const Bound) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.plan.?.query.columns, 0..) |c, i| {
            if (i > 0) try out.appendSlice(self.arena.child_allocator, " | ");
            try out.appendSlice(self.arena.child_allocator, c.name);
        }
        return out.toOwnedSlice(self.arena.child_allocator);
    }
};

fn bindSql(sql: []const u8) !*Bound {
    const result = try testing.allocator.create(Bound);
    result.* = .{ .arena = .init(testing.allocator), .plan = null, .d = undefined };
    const arena = result.arena.allocator();
    result.d = .{ .arena = arena };
    var failure: parser.Failure = .{};
    const statement = parser.parse(arena, sql, &failure) catch |err| {
        std.debug.print("parse failed: {s}\n", .{failure.message});
        return err;
    };
    result.plan = bind(arena, .{ .io = testing.io }, sql, statement, &result.d) catch |err| switch (err) {
        error.Sql => null,
        else => |e| return e,
    };
    return result;
}

fn freeBound(r: *Bound) void {
    r.deinit();
    testing.allocator.destroy(r);
}

fn expectColumns(sql: []const u8, expected_names: []const u8, expected_types: []const u8) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    if (r.plan == null) {
        std.debug.print("bind failed: {s}\n", .{r.d.message});
        return error.TestUnexpectedResult;
    }
    const names = try r.columnNames();
    defer testing.allocator.free(names);
    try testing.expectEqualStrings(expected_names, names);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (r.plan.?.query.columns, 0..) |c, i| try w.print("{s}{f}", .{ if (i == 0) "" else " | ", c.type });
    try testing.expectEqualStrings(expected_types, w.buffered());
}

fn expectError(sql: []const u8, category: types.Category, fragments: []const []const u8) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    if (r.plan != null) {
        std.debug.print("expected an error for {s}\n", .{sql});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(category, r.d.category);
    for (fragments) |f| {
        const in_message = std.mem.indexOf(u8, r.d.message, f) != null;
        const in_hint = if (r.d.hint) |h| std.mem.indexOf(u8, h, f) != null else false;
        if (!in_message and !in_hint) {
            std.debug.print("'{s}' not in: {s} / {?s}\n", .{ f, r.d.message, r.d.hint });
            return error.TestUnexpectedResult;
        }
    }
}

test "output column names" {
    try expectColumns("SELECT 1 + 2, upper('a'), x * 2 FROM (VALUES (1)) AS t(x)", "1 + 2 | upper('a') | x * 2", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT UPPER(  'a'  ),  1\n+   2", "UPPER( 'a' ) | 1 + 2", "VARCHAR | BIGINT");
    try expectColumns("SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)", "x | y | z", "BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT 1 + 1, 1 + 1, 1 + 1", "1 + 1 | 1 + 1_1 | 1 + 1_2", "BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT \"x + 1\" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s", "x + 1", "BIGINT");
    try expectColumns("SELECT customerid, CUSTOMERID AS c FROM (SELECT 1 AS CustomerID) AS t", "CustomerID | c", "BIGINT | BIGINT");
    try expectColumns("VALUES (1, 'a'), (2, 'b')", "column1 | column2", "BIGINT | VARCHAR");
    try expectColumns("SELECT * FROM (VALUES (1, 'a')) AS t(x, y)", "x | y", "BIGINT | VARCHAR");
    try expectColumns("SELECT t.*, 0 AS z FROM (VALUES (1, 'a')) AS t(x, y)", "x | y | z", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT column2 FROM (VALUES (1, 'a')) t", "column2", "VARCHAR");
    try expectColumns("SELECT 1 AS x WHERE false", "x", "BIGINT");
    try expectColumns("SELECT 'a' AS s, NULL AS n", "s | n", "VARCHAR | NULL");
}

test "result types" {
    try expectColumns("SELECT 7 / 2 AS a, 7.0 / 2 AS b, 1.5 * 2.25 AS c, 1.50 + 1 AS d", "a | b | c | d", "DECIMAL(25,6) | DECIMAL(8,7) | DECIMAL(5,3) | DECIMAL(22,2)");
    try expectColumns("SELECT 7 // 2 AS a, 7.5 % 2 AS b, CAST(1 AS DOUBLE) / 4 AS c, CAST(1 AS INTEGER) * 2 AS d", "a | b | c | d", "BIGINT | DECIMAL(20,1) | DOUBLE | BIGINT");
    try expectColumns("SELECT 1 = '1' AS a, 1 + '5' AS b, 1.5 + '2.25' AS c, true = 'yes' AS d", "a | b | c | d", "BOOLEAN | BIGINT | DECIMAL(4,2) | BOOLEAN");
    try expectColumns("SELECT x + 1 AS y FROM (VALUES (1), ('2')) AS t(x)", "y", "BIGINT");
    try expectColumns("SELECT CASE WHEN true THEN 1 ELSE 2.5 END AS v", "v", "DECIMAL(20,1)");
    try expectColumns("SELECT coalesce(NULL, NULL, 3) AS a, coalesce(NULL, 'x') AS b, nullif(1, 2) AS c", "a | b | c", "BIGINT | VARCHAR | BIGINT");
    try expectColumns("SELECT 'a' || 1 AS a, length('x') AS b, -CAST(1 AS INTEGER) AS c, 1 + NULL AS d", "a | b | c | d", "VARCHAR | BIGINT | BIGINT | BIGINT");
    try expectColumns("SELECT typeof(1) AS a, CAST('2.50' AS DECIMAL(4,2)) AS b, CAST(1 AS DECIMAL) AS c", "a | b | c", "VARCHAR | DECIMAL(4,2) | DECIMAL(18,3)");
    try expectColumns("SELECT 9223372036854775808 AS a, 1e20 AS b", "a | b", "DECIMAL(19,0) | DOUBLE");
}

test "name resolution errors" {
    try expectError("SELECT foo", .binding, &.{"\"foo\""});
    try expectError("SELECT * FROM missing_table", .binding, &.{"missing_table"});
    try expectError("SELECT *", .binding, &.{"*"});
    try expectError("SELECT * FROM (VALUES (1)) AS t(x, y)", .binding, &.{"\"t\""});
    try expectError("SELECT aA FROM (SELECT 1 AS \"Aa\", 2 AS \"AA\") AS t", .binding, &.{ "\"Aa\"", "\"AA\"" });
    try expectError("SELECT x FROM (SELECT 1 AS x, 2 AS x) AS t", .binding, &.{"ambiguous"});
    try expectError("SELECT s.x FROM (VALUES (1)) AS t(x)", .binding, &.{"\"s\""});
    try expectError("SELECT nosuchfn(1)", .binding, &.{"nosuchfn"});
    try expectError("SELECT upper('a', 'b')", .binding, &.{"upper"});
    try expectError("SELECT typeof(1, 2)", .binding, &.{"typeof"});
    try expectError("SELECT CAST(1 AS WHATEVER)", .binding, &.{"WHATEVER"});
    try expectError("SELECT count(*) FROM (VALUES (1)) AS t(x)", .binding, &.{"count"});
}

test "exact spelling wins" {
    const r = try bindSql("SELECT a, \"A\" FROM (SELECT 1 AS a, 2 AS \"A\") AS t");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    try testing.expectEqual(0, p[0].kind.column);
    try testing.expectEqual(1, p[1].kind.column);
}

test "type errors" {
    try expectError("SELECT x + 1 FROM (VALUES ('a')) AS t(x)", .type, &.{ "+", "VARCHAR", "BIGINT" });
    try expectError("SELECT x = s FROM (VALUES (1, '1')) AS t(x, s)", .type, &.{ "BIGINT", "VARCHAR", "CAST" });
    try expectError("SELECT 1 = 'abc'", .type, &.{"abc"});
    try expectError("SELECT CAST('abc' AS INTEGER)", .type, &.{"abc"});
    try expectError("SELECT CAST('3000000000' AS INTEGER)", .type, &.{"3000000000"});
    try expectError("SELECT 1.5 // 0", .type, &.{"//"});
    try expectError("SELECT 1 WHERE 1", .type, &.{"WHERE"});
    try expectError("SELECT CASE WHEN true THEN 1 ELSE x END FROM (VALUES ('a')) AS t(x)", .type, &.{});
    try expectError("SELECT upper(1)", .type, &.{"upper"});
    try expectError("SELECT 123456789012345678901234567890123456789", .type, &.{"123456789012345678901234567890123456789"});
    try expectError("SELECT 1 || 2", .type, &.{"||"});
    try expectError("SELECT CAST(1 AS DECIMAL(39,0))", .type, &.{});
    try expectError("VALUES (1), (true)", .type, &.{ "BIGINT", "BOOLEAN" });
}

test "BETWEEN binds as >= AND <=; IN as one list or an OR chain" {
    const r = try bindSql("SELECT x BETWEEN 1 AND '3', x NOT BETWEEN 1 AND 2, x IN ('1', 2), 1 IN (1.0, 2), x IN (1.5, 2.25) FROM (VALUES (1)) AS t(x)");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    // BETWEEN: AND of >= and <=, the literal adapted to BIGINT.
    const between = p[0].kind.logic;
    try testing.expect(between.is_and);
    try testing.expectEqual(bound.CompareOp.ge, between.left.kind.compare.op);
    try testing.expectEqual(bound.CompareOp.le, between.right.kind.compare.op);
    try testing.expectEqual(Value{ .int = 3 }, between.right.kind.compare.right.kind.constant);
    try testing.expect(p[1].kind == .not);
    // IN with one comparison type: an in_list of BIGINT items.
    const list = p[2].kind.in_list;
    try testing.expect(!list.negated);
    try testing.expectEqual(2, list.items.len);
    try testing.expectEqual(SqlType.bigint, list.items[0].type);
    try testing.expectEqual(Value{ .int = 1 }, list.items[0].kind.constant);
    // Different comparison types (DECIMAL(20,1) and BIGINT): an OR chain.
    try testing.expect(p[3].kind == .logic and !p[3].kind.logic.is_and);
    // Decimals of different scales: also an OR chain, each compared as = would.
    try testing.expect(p[4].kind == .logic);
    try expectError("SELECT x IN (1, 'abc') FROM (VALUES (1)) AS t(x)", .type, &.{"abc"});
    try expectError("SELECT x BETWEEN 'a' AND 2 FROM (VALUES (1)) AS t(x)", .type, &.{"'a'"});
    try expectError("SELECT x IN (s) FROM (VALUES (1, 'a')) AS t(x, s)", .type, &.{ "BIGINT", "VARCHAR" });
}

fn expectOrder(sql: []const u8, expected: []const bound.SortKey, hidden: u32) !void {
    const r = try bindSql(sql);
    defer freeBound(r);
    const q = (r.plan orelse {
        std.debug.print("bind failed: {s}\n", .{r.d.message});
        return error.TestUnexpectedResult;
    }).query;
    try testing.expectEqualSlices(bound.SortKey, expected, q.order);
    try testing.expectEqual(hidden, q.hidden);
    try testing.expectEqual(q.columns.len + hidden, q.projections.len);
}

test "ORDER BY keys: positions, output names, expressions, hidden keys" {
    const asc: bound.SortKey = .{ .column = 0, .descending = false, .nulls_first = false };
    // Positions and output names, directions and NULL placement.
    try expectOrder("SELECT x AS k, y FROM (VALUES (1, 2)) AS t(x, y) ORDER BY 2 DESC, k NULLS FIRST", &.{
        .{ .column = 1, .descending = true, .nulls_first = false },
        .{ .column = 0, .descending = false, .nulls_first = true },
    }, 0);
    // A bare name is the output column, even when an input column has it.
    try expectOrder("SELECT -x AS x FROM (VALUES (1)) AS t(x) ORDER BY x", &.{asc}, 0);
    // Inside an expression the input column wins: a hidden key.
    try expectOrder("SELECT -x AS x FROM (VALUES (1)) AS t(x) ORDER BY x + 0", &.{.{ .column = 1, .descending = false, .nulls_first = false }}, 1);
    // An alias no input column has stands for its expression.
    try expectOrder("SELECT x * 10 AS r FROM (VALUES (1)) AS t(x) ORDER BY r % 3", &.{.{ .column = 1, .descending = false, .nulls_first = false }}, 1);
    // A key equal to a select-list expression reuses its column.
    try expectOrder("SELECT x + 1 AS a FROM (VALUES (1)) AS t(x) ORDER BY x + 1", &.{asc}, 0);
    // Input columns outside the select list; the same key twice is one column.
    try expectOrder("SELECT x FROM (VALUES (1, 'b')) AS t(x, y) ORDER BY y, y DESC", &.{
        .{ .column = 1, .descending = false, .nulls_first = false },
        .{ .column = 1, .descending = true, .nulls_first = false },
    }, 1);
    // Repeated output names of one expression; case-insensitive names.
    try expectOrder("SELECT x, x FROM (VALUES (1)) AS t(x) ORDER BY X", &.{asc}, 0);
    // VALUES: positions and column names.
    try expectOrder("VALUES (1, 2) ORDER BY column2, 1", &.{ .{ .column = 1, .descending = false, .nulls_first = false }, asc }, 0);
    // A constant expression that is not a literal sorts by a constant.
    try expectOrder("SELECT 1 AS a ORDER BY 1 + 0", &.{.{ .column = 1, .descending = false, .nulls_first = false }}, 1);

    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 3", .binding, &.{ "3", "1 column" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 0", .binding, &.{"0"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 99999999999999999999", .binding, &.{"99999999999999999999"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 'a'", .binding, &.{"ORDER BY"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY NULL", .binding, &.{"ORDER BY"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 1.5", .binding, &.{"ORDER BY"});
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) ORDER BY nope", .binding, &.{"nope"});
    try expectError("SELECT x AS a, y AS a FROM (VALUES (1, 2)) AS t(x, y) ORDER BY a", .binding, &.{"ambiguous"});
    try expectError("SELECT x AS a, y AS a FROM (VALUES (1, 2)) AS t(x, y) ORDER BY a + 0", .binding, &.{ "\"a\"", "ambiguous" });
    // Aliases follow name matching: the exact spelling wins.
    const r = try bindSql("SELECT x AS a, y AS A FROM (VALUES (1, 2)) AS t(x, y) ORDER BY \"A\" + 0, a + 0");
    defer freeBound(r);
    const p = r.plan.?.query.projections;
    try testing.expectEqual(1, p[2].kind.arith.left.kind.column);
    try testing.expectEqual(0, p[3].kind.arith.left.kind.column);
}

test "DISTINCT: ORDER BY keys must be in the select list" {
    try expectOrder("SELECT DISTINCT x + 1 AS a FROM (VALUES (1)) AS t(x) ORDER BY x + 1 DESC", &.{.{ .column = 0, .descending = true, .nulls_first = false }}, 0);
    try expectOrder("SELECT DISTINCT x, y FROM (VALUES (1, 2)) AS t(x, y) ORDER BY 2, x", &.{
        .{ .column = 1, .descending = false, .nulls_first = false },
        .{ .column = 0, .descending = false, .nulls_first = false },
    }, 0);
    try expectError("SELECT DISTINCT x FROM (VALUES (1, 3)) AS t(x, y) ORDER BY y", .binding, &.{"DISTINCT"});
    try expectError("SELECT DISTINCT x FROM (VALUES (1)) AS t(x) ORDER BY x + 1", .binding, &.{ "DISTINCT", "x + 1" });
    const r = try bindSql("SELECT DISTINCT x FROM (VALUES (1)) AS t(x)");
    defer freeBound(r);
    try testing.expect(r.plan.?.query.distinct);
}

test "LIMIT and OFFSET: constant BIGINT expressions" {
    const r = try bindSql("SELECT x FROM (VALUES (1)) AS t(x) LIMIT 2.5 OFFSET '1'");
    defer freeBound(r);
    const q = r.plan.?.query;
    try testing.expectEqual(SqlType.bigint, q.limit.?.type);
    try testing.expect(q.limit.?.kind == .cast);
    try testing.expectEqual(Value{ .int = 1 }, q.offset.?.kind.constant);
    const n = try bindSql("SELECT 1 LIMIT NULL");
    defer freeBound(n);
    try testing.expectEqual(Value.null, n.plan.?.query.limit.?.kind.constant);
    const all = try bindSql("SELECT 1 LIMIT ALL");
    defer freeBound(all);
    try testing.expect(all.plan.?.query.limit == null);
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) LIMIT x", .binding, &.{ "LIMIT", "x" });
    try expectError("SELECT x FROM (VALUES (1)) AS t(x) OFFSET 1 + x", .binding, &.{ "OFFSET", "x" });
    try expectError("SELECT 1 LIMIT 'abc'", .type, &.{"abc"});
    try expectError("SELECT 1 LIMIT true", .type, &.{ "LIMIT", "BOOLEAN" });
}

/// Combines the schemas of files given as column lists.
fn failingFn(_: ?*anyopaque, _: *functions.abi.Context, _: [*]const functions.abi.ArrowArray, _: u32, _: i64, _: *functions.abi.ArrowArray) callconv(.c) functions.abi.Status {
    return .failed;
}

test "calls of extension functions" {
    var registry: functions.Registry = .{};
    defer registry.deinit(testing.allocator);
    try registry.append(testing.allocator, try functions.create(testing.allocator, .{
        .name = "hello",
        .args = &.{.varchar},
        .result = .varchar,
        .f = failingFn,
        .data = null,
        .path = "hello.sdbx",
    }));
    const Case = struct { sql: []const u8, names: []const u8 = "", category: ?types.Category = null, fragments: []const []const u8 = &.{} };
    const cases = [_]Case{
        .{ .sql = "SELECT HELLO('x')", .names = "HELLO('x') VARCHAR" },
        .{ .sql = "SELECT hello(NULL) AS g, hello(x) FROM (VALUES ('a')) AS t(x)", .names = "g VARCHAR | hello(x) VARCHAR" },
        .{ .sql = "SELECT x FROM (VALUES ('a')) AS t(x) WHERE hello(x) = 'b'", .names = "x VARCHAR" },
        .{ .sql = "SELECT hello(1)", .category = .type, .fragments = &.{ "hello", "BIGINT" } },
        .{ .sql = "SELECT hello('a', 'b')", .category = .binding, .fragments = &.{ "hello", "1 argument" } },
        .{ .sql = "SELECT hello(*)", .category = .binding, .fragments = &.{"hello"} },
        .{ .sql = "SELECT goodbye('a')", .category = .binding, .fragments = &.{"goodbye"} },
    };
    for (cases) |c| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var d: Diagnostic = .{ .arena = arena };
        var failure: parser.Failure = .{};
        const statement = try parser.parse(arena, c.sql, &failure);
        const plan = bind(arena, .{ .io = testing.io, .functions = &registry }, c.sql, statement, &d) catch |err| {
            if (err != error.Sql) return err;
            try testing.expectEqual(c.category.?, d.category);
            for (c.fragments) |f| try testing.expect(std.mem.indexOf(u8, d.message, f) != null);
            continue;
        };
        try testing.expect(c.category == null);
        var out: std.ArrayList(u8) = .empty;
        for (plan.query.columns, 0..) |col, i| try out.print(arena, "{s}{s} {f}", .{ if (i == 0) "" else " | ", col.name, col.type });
        try testing.expectEqualStrings(c.names, out.items);
    }
    // Without the registry the function does not exist.
    try expectError("SELECT hello('x')", .binding, &.{"\"hello\" does not exist"});
}

fn combineSchemas(a: std.mem.Allocator, d: *Diagnostic, file_columns: []const []const parquet.Column) Error![]const TableColumn {
    return (try combineWithKeys(a, d, file_columns, &.{})).columns.items;
}

fn combineWithKeys(a: std.mem.Allocator, d: *Diagnostic, file_columns: []const []const parquet.Column, keys: []const []const u8) Error!Schema {
    const b = try a.create(Binder);
    b.* = .{ .arena = a, .env = .{ .io = testing.io }, .text = "", .d = d };
    const files = try a.alloc(bound.ParquetFile, file_columns.len);
    var schema: Schema = .{ .b = b, .hidden = keys };
    for (file_columns, files, 0..) |cols, *f, i| {
        const pf = try a.create(parquet.File);
        pf.* = .{ .path = try std.fmt.allocPrint(a, "f{d}.parquet", .{i}), .size = 0, .columns = cols, .row_groups = &.{} };
        f.* = .{ .path = pf.path, .file = pf, .columns = &.{} };
        try schema.add(files, i);
    }
    return schema;
}

test "combining schemas: file columns named like a partition key are hidden" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    // Types that would clash, and an unsupported one, never combine.
    const s = try combineWithKeys(a, &d, &.{
        &.{ pcol("id", .integer), pcol("YEAR", .integer) },
        &.{ pcol("year", .varchar), pcol("id", .integer), punsupported("Region", "INT16") },
    }, &.{ "year", "region" });
    try testing.expectEqual(1, s.columns.items.len);
    try testing.expectEqualStrings("id", s.columns.items[0].name);
    try testing.expectEqualSlices(?u32, &.{ 0, null }, s.maps.items[0]);
    try testing.expectEqualSlices(?u32, &.{ null, 0, null }, s.maps.items[1]);
}

test "partition keys: union in order of first occurrence" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    var b: Binder = .{ .arena = a, .env = .{ .io = testing.io }, .text = "", .d = &d };
    const keys = try b.partitionKeys(&.{ "m/other/c.parquet", "m/Region=us/year=2026/d.parquet", "m/year=2024/region=eu/a.parquet", "m/year=__HIVE_DEFAULT_PARTITION__/b.parquet" });
    try testing.expectEqual(2, keys.names.len);
    try testing.expectEqualStrings("Region", keys.names[0]);
    try testing.expectEqualStrings("year", keys.names[1]);
    try testing.expectEqualSlices(usize, &.{ 1, 1 }, keys.first_file);
    try testing.expectEqual(null, keys.values[0][0]);
    try testing.expectEqualStrings("us", keys.values[1][0].?);
    try testing.expectEqualStrings("2024", keys.values[2][1].?);
    try testing.expectEqualStrings("eu", keys.values[2][0].?);
    try testing.expectEqual(null, keys.values[3][0]);
    try testing.expectEqual(null, keys.values[3][1]);
    // Values convert to their column's type; a value that does not is an
    // internal error, not a panic.
    try testing.expectEqual(Value{ .int = -3 }, try b.partitionValue("p", "-3", .bigint));
    try testing.expectEqual(Value.null, try b.partitionValue("p", null, .bigint));
    try testing.expectError(error.Sql, b.partitionValue("p", "01", .bigint));
    try testing.expectEqual(types.Category.internal, d.category);
}

fn pcol(name: []const u8, t: SqlType) parquet.Column {
    return .{ .name = name, .kind = .{ .supported = .{ .type = t, .physical = .int32, .type_length = 0, .optional = true, .leaf = 0 } } };
}

fn punsupported(name: []const u8, t: []const u8) parquet.Column {
    return .{ .name = name, .kind = .{ .unsupported = t } };
}

test "combining schemas: names, order and widening" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    const dec = types.sql_type.decimal;
    const t = try combineSchemas(a, &d, &.{
        &.{ pcol("id", .integer), pcol("Region", .varchar), pcol("amount", dec(9, 2)) },
        &.{ pcol("currency", .varchar), pcol("region", .varchar), pcol("id", .bigint), pcol("amount", dec(18, 4)) },
        &.{ pcol("amount", dec(5, 5)), pcol("ts", .integer) },
    });
    try testing.expectEqual(5, t.len);
    // First spelling and position win; new columns are appended.
    try testing.expectEqualStrings("Region", t[1].name);
    try testing.expectEqualStrings("currency", t[3].name);
    try testing.expectEqualStrings("ts", t[4].name);
    try testing.expect(t[0].type == .bigint);
    // DECIMAL(9,2), DECIMAL(18,4), DECIMAL(5,5): 14 integer digits, scale 5.
    try testing.expect(t[2].type.eql(dec(19, 5)));
    // The same unsupported type stays a column that fails when used.
    const u = try combineSchemas(a, &d, &.{ &.{punsupported("ts", "TIMESTAMP(MICROS)")}, &.{punsupported("ts", "TIMESTAMP(MICROS)")} });
    try testing.expectEqualStrings("TIMESTAMP(MICROS)", u[0].unsupported.?);
    // Within one file, names differing in case stay separate.
    const sep = try combineSchemas(a, &d, &.{ &.{ pcol("a", .integer), pcol("A", .integer) }, &.{ pcol("A", .integer), pcol("a", .integer) } });
    try testing.expectEqual(2, sep.len);
}

fn expectCombineError(file_columns: []const []const parquet.Column, fragments: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{ .arena = a };
    try testing.expectError(error.Sql, combineSchemas(a, &d, file_columns));
    try testing.expectEqual(types.Category.binding, d.category);
    for (fragments) |f| {
        if (std.mem.indexOf(u8, d.message, f) == null) {
            std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ d.message, f });
            return error.TestUnexpectedResult;
        }
    }
}

test "combining schemas: incompatible types, ambiguity, too many digits" {
    const dec = types.sql_type.decimal;
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", .varchar)} }, &.{ "\"a\"", "INTEGER", "VARCHAR", "f0.parquet", "f1.parquet" });
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", .double)} }, &.{"DOUBLE"});
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", dec(10, 0))} }, &.{"DECIMAL(10,0)"});
    try expectCombineError(&.{ &.{pcol("a", .bigint)}, &.{punsupported("a", "INT16")} }, &.{ "BIGINT", "INT16" });
    try expectCombineError(&.{ &.{punsupported("a", "DATE")}, &.{punsupported("a", "INT16")} }, &.{ "DATE", "INT16" });
    // The type's file is the one that last widened it.
    try expectCombineError(&.{ &.{pcol("a", .integer)}, &.{pcol("a", .bigint)}, &.{pcol("a", .varchar)} }, &.{ "BIGINT in \"f1.parquet\"", "f2.parquet" });
    try expectCombineError(&.{ &.{ pcol("Amount", .integer), pcol("AMOUNT", .integer) }, &.{pcol("amount", .integer)} }, &.{ "\"Amount\"", "\"AMOUNT\"", "\"amount\"", "f0.parquet", "f1.parquet" });
    try expectCombineError(&.{ &.{pcol("x", dec(38, 0))}, &.{pcol("x", dec(38, 10))} }, &.{ "\"x\"", "f0.parquet", "f1.parquet", "48 digits" });
    // Two columns of one file matching one table column.
    try expectCombineError(&.{ &.{pcol("region", .varchar)}, &.{ pcol("region", .varchar), pcol("REGION", .varchar) } }, &.{ "\"REGION\"", "f1.parquet" });
}
