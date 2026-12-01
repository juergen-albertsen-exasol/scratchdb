//! Bound plans: what the binder hands to execution. Every expression has its
//! final type; implicit conversions are explicit `cast` nodes; names are
//! resolved to column indexes.
const std = @import("std");
const types = @import("../types.zig");
const ast = @import("../sql/ast.zig");
const parquet = @import("../parquet.zig");
const SqlType = types.SqlType;
const Value = types.Value;

pub const Span = ast.Span;

pub const ArithOp = enum {
    add,
    sub,
    mul,
    div,
    int_div,
    mod,

    pub fn symbol(op: ArithOp) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .int_div => "//",
            .mod => "%",
        };
    }
};

pub const CompareOp = enum { eq, neq, lt, le, gt, ge };

pub const Function = enum { upper, lower, length, coalesce, nullif };

pub const When = struct {
    condition: *const Expr,
    result: *const Expr,
};

pub const Expr = struct {
    type: SqlType,
    /// Source text of the expression, for messages.
    span: Span,
    kind: Kind,
    /// A quoted string literal whose type its context has not fixed yet
    /// (binder only; always false in finished plans' casts and operators).
    untyped: bool = false,

    pub const Kind = union(enum) {
        constant: Value,
        /// Index of an input column of the query's source.
        column: u32,
        neg: *const Expr,
        not: *const Expr,
        /// Operands have the types the operator computes in: both `BIGINT`,
        /// both `DOUBLE`, or both `DECIMAL` (any precision and scale).
        arith: struct { op: ArithOp, left: *const Expr, right: *const Expr },
        /// Operands have the same type.
        compare: struct { op: CompareOp, left: *const Expr, right: *const Expr },
        logic: struct { is_and: bool, left: *const Expr, right: *const Expr },
        is_null: struct { operand: *const Expr, negated: bool },
        /// Operands are `VARCHAR`.
        concat: struct { left: *const Expr, right: *const Expr },
        case: struct { whens: []const When, else_result: ?*const Expr },
        /// Converts the operand to this expression's type.
        cast: *const Expr,
        call: struct { function: Function, args: []const *const Expr },
    };
};

pub const Column = struct {
    name: []const u8,
    type: SqlType,
};

pub const Source = union(enum) {
    /// One row without columns (`SELECT` without `FROM`).
    one_row,
    /// Rows of constant-only expressions, already of the column types.
    values: []const []const *const Expr,
    /// The output of another query.
    query: *const Query,
    /// A Parquet file's columns; `read` marks those the query uses (the
    /// others are never read and come out as NULL).
    parquet: struct { file: *const parquet.File, read: []const bool },
};

pub const Query = struct {
    source: Source,
    /// Types of the source's columns, which `column` expressions index.
    source_types: []const SqlType,
    filter: ?*const Expr,
    /// One expression per output column, over the source's columns.
    projections: []const *const Expr,
    columns: []const Column,
};

pub const Plan = struct {
    query: Query,
    /// The statement's SQL text; spans point into it.
    text: []const u8,
};
