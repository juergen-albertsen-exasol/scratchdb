//! Abstract syntax tree of the SQL the parser accepts. Every node keeps the
//! byte span of its source text: column names and error messages quote it.
const std = @import("std");

pub const Span = struct {
    start: u32,
    end: u32,

    pub fn text(s: Span, source: []const u8) []const u8 {
        return source[s.start..s.end];
    }

    pub fn join(a: Span, b: Span) Span {
        return .{ .start = @min(a.start, b.start), .end = @max(a.end, b.end) };
    }
};

/// A name as written: `value` has quotes removed; `quoted` tells whether it
/// was written in double quotes.
pub const Name = struct {
    value: []const u8,
    quoted: bool,
    span: Span,
};

pub const UnaryOp = enum { neg, plus, not };

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    int_div,
    mod,
    concat,
    eq,
    neq,
    lt,
    le,
    gt,
    ge,
    @"and",
    @"or",

    /// The operator as written in SQL, for messages.
    pub fn symbol(op: BinaryOp) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .int_div => "//",
            .mod => "%",
            .concat => "||",
            .eq => "=",
            .neq => "<>",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .@"and" => "AND",
            .@"or" => "OR",
        };
    }
};

/// A type name as written in `CAST` or `::`; resolved by the binder.
pub const TypeName = struct {
    /// Upper-cased words, joined by one space: `DOUBLE PRECISION`.
    name: []const u8,
    params: []const u32,
    span: Span,
};

pub const When = struct {
    condition: *const Expr,
    result: *const Expr,
};

pub const Expr = struct {
    span: Span,
    kind: Kind,

    pub const Kind = union(enum) {
        /// Literal digits; typed by the binder.
        integer: []const u8,
        decimal: []const u8,
        float: []const u8,
        /// The string's value (quotes removed).
        string: []const u8,
        boolean: bool,
        null,
        column: struct { qualifier: ?Name, name: Name },
        unary: struct { op: UnaryOp, operand: *const Expr },
        binary: struct { op: BinaryOp, left: *const Expr, right: *const Expr },
        is_null: struct { operand: *const Expr, negated: bool },
        case: struct { operand: ?*const Expr, whens: []const When, else_result: ?*const Expr },
        cast: struct { operand: *const Expr, type_name: TypeName },
        /// `name(args)`, `name(*)`, or with `DISTINCT`/`ALL` before the
        /// first argument (`count(DISTINCT x)`); `over` is the window of
        /// `name(args) OVER (...)` (the span then covers it).
        call: struct { name: Name, args: []const *const Expr, star: bool, distinct: bool = false, all: bool = false, over: ?*const Over = null },
        /// `operand [NOT] BETWEEN low AND high`.
        between: struct { operand: *const Expr, low: *const Expr, high: *const Expr, negated: bool },
        /// `operand [NOT] IN (items)`; at least one item.
        in_list: struct { operand: *const Expr, items: []const *const Expr, negated: bool },
        /// `(SELECT ...)` as a value: a scalar subquery.
        subquery: *const Query,
        /// `EXISTS (query)`.
        exists: *const Query,
        /// `operand [NOT] IN (query)`.
        in_subquery: struct { operand: *const Expr, query: *const Query, negated: bool },
        /// `operand op ANY|SOME|ALL (query)`; `op` is a comparison.
        quantified: struct { operand: *const Expr, op: BinaryOp, all: bool, query: *const Query },
    };
};

pub const SelectItem = union(enum) {
    expr: struct { expr: *const Expr, alias: ?Name },
    star: Span,
    qualified_star: struct { qualifier: Name, span: Span },
};

pub const Values = struct {
    rows: []const []const *const Expr,
    span: Span,
};

pub const TableRef = struct {
    kind: union(enum) {
        values: Values,
        subquery: *const Query,
        /// A name: a common table expression (no stored tables exist yet).
        table: Name,
        /// `name(args)` in FROM.
        function: struct { name: Name, args: []const *const Expr },
        /// A quoted path in FROM: `'data.parquet'`.
        path: []const u8,
    },
    alias: ?Name,
    columns: []const Name,
    span: Span,
    /// `LATERAL (query)`: a derived table that may reference the `FROM`
    /// items before it (design D1 of zig-correlated-subqueries).
    lateral: bool = false,
};

/// One item of a `FROM` list: a table reference or a join tree.
pub const FromItem = union(enum) {
    table: TableRef,
    join: *const Join,
};

pub const JoinKind = enum {
    inner,
    left,
    right,
    full,
    cross,

    /// The join as written in SQL, for messages.
    pub fn keyword(k: JoinKind) []const u8 {
        return switch (k) {
            .inner => "JOIN",
            .left => "LEFT JOIN",
            .right => "RIGHT JOIN",
            .full => "FULL JOIN",
            .cross => "CROSS JOIN",
        };
    }
};

/// `left [NATURAL] <kind> JOIN right [ON ... | USING (...)]`.
pub const Join = struct {
    kind: JoinKind,
    left: FromItem,
    right: FromItem,
    condition: union(enum) { none, on: *const Expr, using: []const Name, natural },
    span: Span,
};

pub const Select = struct {
    /// `SELECT DISTINCT`; `SELECT ALL` is the default.
    distinct: bool = false,
    items: []const SelectItem,
    /// The comma-separated items of `FROM`; empty without `FROM`.
    from: []const FromItem = &.{},
    where: ?*const Expr,
    /// `GROUP BY` keys; empty without `GROUP BY`.
    group_by: []const *const Expr = &.{},
    having: ?*const Expr = null,
    span: Span,
};

pub const Body = union(enum) {
    select: Select,
    values: Values,
};

/// One key of `ORDER BY`.
pub const OrderItem = struct {
    expr: *const Expr,
    descending: bool,
    /// `NULLS FIRST` (true), `NULLS LAST` (false), or not written.
    nulls_first: ?bool,
    span: Span,
};

/// The window of `f(args) OVER ([PARTITION BY ...] [ORDER BY ...])`.
pub const Over = struct {
    /// `PARTITION BY` expressions; empty without.
    partition: []const *const Expr,
    /// The window's `ORDER BY` keys; empty without.
    order: []const OrderItem,
    /// From `OVER` through the closing parenthesis.
    span: Span,
};

/// One common table expression of a `WITH` clause.
pub const Cte = struct {
    name: Name,
    /// The column list after the name; empty without one.
    columns: []const Name,
    /// `MATERIALIZED` (true), `NOT MATERIALIZED` (false), or not written.
    materialized: ?bool,
    query: *const Query,
    span: Span,
};

/// A `SELECT` or `VALUES` with the `WITH` before it and the clauses that
/// may follow it.
pub const Query = struct {
    /// The CTEs of `WITH`, in order; empty without `WITH`.
    with: []const Cte = &.{},
    body: Body,
    order_by: []const OrderItem = &.{},
    /// `LIMIT n`, or the count of `FETCH FIRST n ROWS ONLY` (a literal 1
    /// when the count is left out). Null for no limit.
    limit: ?*const Expr = null,
    offset: ?*const Expr = null,
    /// `LIMIT ALL` was written (no limit).
    limit_all: bool = false,
};

/// `LOAD '<path>'`: loads an extension file (extensions spec).
pub const Load = struct {
    /// The path as written (quotes removed).
    path: []const u8,
    span: Span,
};

pub const Statement = union(enum) {
    query: Query,
    load: Load,
};
