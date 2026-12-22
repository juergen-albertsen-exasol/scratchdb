//! Bound plans: what the binder hands to execution. Every expression has its
//! final type; implicit conversions are explicit `cast` nodes; names are
//! resolved to column indexes.
const std = @import("std");
const types = @import("../types.zig");
const ast = @import("../sql/ast.zig");
const parquet = @import("../parquet.zig");
const functions = @import("functions.zig");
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

/// The metric of a `vector_distance` call, in its `option` (design D6
/// of fixed-size-arrays).
pub const VectorMetric = enum(u8) {
    distance,
    inner_product,
    negative_inner_product,
    cosine_similarity,
    cosine_distance,
};

pub const Function = enum {
    /// `[a, b]`, `list_value`, `make_array`: the arguments as a list, all of
    /// the element type (design D1 of list-values).
    list_value,
    /// `l[i]`: a list and a `BIGINT` position (design D5 of list-values).
    list_extract,
    /// `l[a:b]`: a list and two `BIGINT` bounds.
    list_slice,
    /// `len`, `cardinality`, `array_length`: a list, and for
    /// `array_length` optionally a `BIGINT` dimension (design D6).
    list_length,
    /// List functions (design D1 of list-functions). `list_concat`'s
    /// `option` 1: NULL when any argument is NULL (`||`); `list_sort`'s
    /// bit 0 descending, bit 1 NULLs first; `list_aggregate`'s the tag of
    /// its `AggregateFunction`.
    list_concat,
    list_append,
    list_prepend,
    list_contains,
    list_position,
    list_has_any,
    list_has_all,
    list_distinct,
    list_unique,
    list_sort,
    list_reverse,
    flatten,
    array_to_string,
    string_to_array,
    list_aggregate,
    /// `{'a': x, ...}`, `struct_pack`, `ROW(...)`: a struct of the
    /// arguments (design D4 of structs).
    struct_pack,
    /// A struct's field: `args` are the struct and the field's index as a
    /// `BIGINT` constant.
    struct_extract,
    /// `map(keys, values)`, `MAP {...}`, `map()` (no arguments): a map of
    /// the lists' elements (design D3 of maps).
    map_value,
    /// `map_from_entries(list of two-field structs)`.
    map_from_entries,
    /// `m[k]`, `map_extract_value(m, k)`: `k` typed as the keys compare
    /// with it, which may be wider than the key type (design D4 of maps).
    map_extract_value,
    map_contains,
    map_keys,
    map_values,
    map_entries,
    /// The distance functions of arrays (design D6 of fixed-size-arrays);
    /// `option` says which (`VectorMetric`).
    vector_distance,
    /// `unnest(l)` in a select list: only until the binder replaces it
    /// by a column of the expanded row (`option` is its index); never
    /// evaluated (design D3 of unnest-and-series).
    unnest,
    upper,
    lower,
    length,
    coalesce,
    nullif,
    /// One argument (`TIMESTAMP`, `TIME` or `INTERVAL`; a `DATE` is cast
    /// to `TIMESTAMP`); the field is the call's `option`
    /// (`types.datetime.Field`).
    date_part,
    /// One argument (`TIMESTAMP`); the unit is the call's `option`.
    date_trunc,
    /// `BIGINT` arguments.
    make_date,
    /// `BIGINT` hour and minute; the second is `BIGINT`, `DECIMAL` or
    /// `DOUBLE`.
    make_time,
    make_timestamp,
    /// `x AT TIME ZONE zone`, `timezone(zone, x)`: arguments `x` (a
    /// `TIMESTAMP` or `TIMESTAMP WITH TIME ZONE`) and the zone (`VARCHAR`);
    /// a constant zone is resolved into the call's `zone`, and then the
    /// second argument is unused.
    at_time_zone,
    /// `make_timestamp`'s arguments, then optionally the zone (`VARCHAR`,
    /// or resolved into `zone` when constant); without one, the
    /// statement's zone.
    make_timestamptz,
    /// `s LIKE p ESCAPE e` and `ILIKE`: three `VARCHAR` arguments (the
    /// escape is `'\\'` without an `ESCAPE` clause); `NOT LIKE` is `NOT`
    /// around it (design D2 of like-and-string-functions).
    like,
    ilike,
    /// `VARCHAR` or `BYTEA`: bytes as `BIGINT`.
    octet_length,
    // String functions (query-execution spec): `VARCHAR` text arguments
    // and `BIGINT` counts, as the binder's signature table says.
    substring,
    left,
    right,
    overlay,
    split_part,
    strpos,
    starts_with,
    ends_with,
    contains,
    btrim,
    ltrim,
    rtrim,
    lpad,
    rpad,
    repeat,
    /// Arguments of any type but lists, written as value text.
    concat,
    concat_ws,
    replace,
    translate,
    reverse,
    initcap,
    ascii,
    chr,
    // Math functions (query-execution spec; design of math-functions).
    /// One numeric argument; the result type is the argument's
    /// (`BIGINT`, `DOUBLE` or the decimal).
    abs,
    /// One numeric argument: `BIGINT` -1, 0 or 1, or `DOUBLE` for a
    /// `DOUBLE` argument.
    sign,
    /// The argument (`BIGINT`, `DOUBLE` or `DECIMAL`), then optionally the
    /// decimal places (`BIGINT`); the result type is chosen by the binder
    /// (design D2 of math-functions).
    round,
    trunc,
    /// One argument; decimals give scale 0.
    ceil,
    floor,
    // `DOUBLE` arguments and result (design D3 of math-functions).
    sqrt,
    cbrt,
    power,
    exp,
    ln,
    log10,
    log2,
    /// `log(base, x)`.
    log,
    degrees,
    radians,
    sin,
    cos,
    tan,
    cot,
    asin,
    acos,
    atan,
    atan2,
    /// Arguments of one common type, NULLs ignored.
    greatest,
    least,
    // Date functions (design of date-time-library).
    /// `date_diff(unit, a, b)`: `a` and `b` of one type (`TIMESTAMP` or
    /// `TIMESTAMP WITH TIME ZONE`); the unit is the call's `option`.
    date_diff,
    /// `age(end, start)`: as `date_diff`'s arguments.
    age,
    /// One `DATE` argument.
    last_day,
    dayname,
    monthname,
    /// `DECIMAL(38,6)` seconds: `TIMESTAMP WITH TIME ZONE`.
    to_timestamp,
    /// Up to six `BIGINT` arguments, then `DECIMAL(38,6)` seconds.
    make_interval,
    // Regular expressions (design of regular-expressions): `VARCHAR`
    // arguments, `BIGINT` positions; optional ones as written.
    /// `(s, p [, flags])`.
    regexp_like,
    /// `(s, p, replacement [, flags])`.
    regexp_replace,
    /// `(s, p [, start [, flags]])`.
    regexp_count,
    /// `(s, p [, start [, n [, flags [, group]]]])`.
    regexp_substr,
    /// `(s, p [, group [, flags]])`.
    regexp_extract,
    /// `(s, pattern, escape)`: `SIMILAR TO`.
    similar_to,
};

/// The operators on dates, times and intervals (design D6 of
/// dates-and-times), with the operand types each takes; the result type is
/// the expression's.
pub const TemporalOp = enum {
    /// `DATE + BIGINT`, `DATE - BIGINT`: `DATE`.
    date_add_days,
    date_sub_days,
    /// `DATE - DATE`: `BIGINT` days.
    date_diff,
    /// `TIMESTAMP ± INTERVAL`: `TIMESTAMP`.
    ts_add,
    ts_sub,
    /// `TIMESTAMP - TIMESTAMP`, `TIMESTAMPTZ - TIMESTAMPTZ`: `INTERVAL`
    /// (elapsed time).
    ts_diff,
    /// `TIMESTAMP WITH TIME ZONE ± INTERVAL`: months and days on the local
    /// calendar of the statement's zone, then the microseconds.
    tstz_add,
    tstz_sub,
    /// `DATE + TIME`: `TIMESTAMP`.
    date_add_time,
    /// `TIME ± INTERVAL`: `TIME`, wrapping around midnight.
    time_add,
    time_sub,
    /// `TIME - TIME`: `INTERVAL`.
    time_diff,
    /// `INTERVAL ± INTERVAL`.
    interval_add,
    interval_sub,
    /// `INTERVAL * BIGINT` (exact) or `INTERVAL * DOUBLE`.
    interval_mul,
    /// `INTERVAL / BIGINT` or `INTERVAL / DOUBLE`.
    interval_div,

    pub fn symbol(op: TemporalOp) []const u8 {
        return switch (op) {
            .date_add_days, .ts_add, .tstz_add, .date_add_time, .time_add, .interval_add => "+",
            .date_sub_days, .date_diff, .ts_sub, .tstz_sub, .ts_diff, .time_sub, .time_diff, .interval_sub => "-",
            .interval_mul => "*",
            .interval_div => "/",
        };
    }
};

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
    /// A parameter `$n` while its statement is prepared (design D5 of
    /// statement-parameters): set on the untyped placeholder of a
    /// parameter whose type its context has not fixed yet; 0 otherwise.
    parameter: u16 = 0,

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
        /// `option`: the field or unit of `date_part` and `date_trunc`.
        /// `zone`: a zone resolved at bind time (`at_time_zone`,
        /// `make_timestamptz`).
        call: struct { function: Function, args: []const *const Expr, option: u8 = 0, zone: ?types.Zone = null },
        /// An operator on dates, times or intervals; operands of the types
        /// `op` names.
        temporal: struct { op: TemporalOp, left: *const Expr, right: *const Expr },
        /// A function of a loaded extension; arguments have its argument types.
        external_call: struct { function: *const functions.ExternalFunction, args: []const *const Expr },
        /// `operand [NOT] IN (items)`: the operand and every item have the
        /// same type, the one `=` compares them in.
        in_list: struct { operand: *const Expr, items: []const *const Expr, negated: bool },
        /// A subquery: `index` into the plan's `subqueries`. `operand` (for
        /// `IN` and quantified comparisons) has the type of the subquery's
        /// one column. `params` are the outer values a correlated subquery
        /// uses, over the row of the level that evaluates it (design D2 of
        /// zig-correlated-subqueries); without operand and params the node
        /// references no column.
        subquery: struct { index: u32, operand: ?*const Expr, params: []const *const Expr = &.{} },
        /// A parameter of the subquery or LATERAL input being bound: an
        /// outer value, index into its `params`. Binder only: decorrelation
        /// (`plan/decorrelate.zig`) replaces it by a domain column.
        param: u32,
        /// An aggregate call: index into the level's `Aggregation.aggregates`.
        /// Binder only: finished plans have `column` nodes over the grouped
        /// row instead (design D2 of zig-aggregation).
        aggregate: u32,
        /// A window function call: index into the level's window calls.
        /// Binder only: finished plans have `column` nodes over the
        /// window's output row instead (design D2 of zig-window-functions).
        window: u32,
    };
};

/// A subquery of a statement (design D2 of zig-ctes-subqueries). An
/// uncorrelated one runs at most once per statement, when the first row
/// needs its result; a correlated one runs for the new parameter tuples of
/// the rows that reach it (design D6 of zig-correlated-subqueries).
pub const Subquery = struct {
    kind: union(enum) {
        /// The value of its one column in its only row (NULL for no row).
        scalar,
        /// Whether it returns a row.
        exists,
        /// `IN` and `= ANY` (negated: `NOT IN` and `<> ALL`).
        in: struct { negated: bool },
        /// The other quantified comparisons: `operand op ANY|ALL (query)`.
        quantified: struct { op: CompareOp, all: bool },
    },
    /// For `in` and `quantified`: one column, already of the type the
    /// operand is compared in. For a correlated subquery, the decorrelated
    /// query: its first `params.len` columns are the domain values.
    query: *const Query,
    span: Span,
    /// The types of its parameters; empty for an uncorrelated subquery.
    params: []const SqlType = &.{},
    /// The domain slot its decorrelated query reads.
    domain: u32 = 0,

    /// The subquery's own first column (after the domain columns).
    pub fn column(s: *const Subquery) Column {
        return s.query.columns[s.params.len];
    }
};

/// A common table expression (design D2 of zig-ctes-subqueries).
pub const Cte = struct {
    query: *const Query,
    /// Index into the statement's CTE buffers.
    slot: u32,
    /// Run once and keep the rows for every reference; otherwise every
    /// reference runs the query.
    materialize: bool,
    /// Its name (EXPLAIN, design D2 of explain).
    name: []const u8 = "",
};

/// An aggregate function (design D1 of zig-aggregation).
pub const AggregateFunction = union(enum) {
    count_star,
    count,
    sum,
    avg,
    min,
    max,
    /// Statistics over `DOUBLE` arguments, `DOUBLE` results (design D1 of
    /// statistical-aggregates); `stddev` and `variance` bind to the
    /// sample forms.
    stddev_samp,
    stddev_pop,
    var_samp,
    var_pop,
    /// Over `BOOLEAN`: the minimum and maximum (design D2 of
    /// statistical-aggregates).
    bool_and,
    bool_or,
    /// `string_agg(value, separator)`: the value cast to `VARCHAR`, the
    /// separator a `VARCHAR` constant (design D2 of ordered-aggregates).
    string_agg,
    /// `percentile_cont(f) WITHIN GROUP (ORDER BY x)`: `args` are `x`
    /// (`DOUBLE`) and `f` (a `DOUBLE` constant), ordered by `x` (design D3
    /// and D4 of ordered-aggregates).
    percentile_cont,
    /// As `percentile_cont`, `x` of any orderable type.
    percentile_disc,
    /// `median(x)`: `args` are `x` (`DOUBLE`) and the constant 0.5, as
    /// `percentile_cont`.
    median,
    /// `grouping(key, ...)`: no state; its `args` are `GROUP BY` keys, and
    /// its value per grouping set is a constant bit mask (design D3 of
    /// grouping-extensions).
    grouping,
    /// `array_agg(x [ORDER BY ...])`, `list(x)`: every value, NULLs
    /// included (design D8 of list-values).
    array_agg,
    /// An aggregate of a loaded extension.
    external: *const functions.ExternalFunction,

    pub fn name(f: AggregateFunction) []const u8 {
        return switch (f) {
            .count_star => "count",
            .external => |e| e.name,
            else => @tagName(f),
        };
    }

    pub fn eql(x: AggregateFunction, y: AggregateFunction) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .external => |e| e == y.external,
            else => true,
        };
    }
};

/// One key of an aggregate's order: an argument and its direction.
pub const AggregateOrder = struct {
    arg: u32,
    descending: bool,
    nulls_first: bool,
};

pub const AggregateCall = struct {
    function: AggregateFunction,
    /// Over the source's columns; none for `count(*)`.
    args: []const *const Expr,
    /// `DISTINCT` before the argument.
    distinct: bool,
    /// `FILTER (WHERE condition)`, a `BOOLEAN` over the source's columns:
    /// only rows where it is true reach the aggregate. Whoever evaluates
    /// the arguments appends its vector after them (design D5 of
    /// grouping-extensions).
    filter: ?*const Expr = null,
    /// The result type.
    type: SqlType,
    /// The call's text (messages).
    span: Span,
    /// `ORDER BY` inside the call or `WITHIN GROUP`, for the functions
    /// whose result depends on it: keys as indexes into `args` (design D1
    /// of ordered-aggregates).
    order_by: []const AggregateOrder = &.{},
    /// The leading arguments whose NULL drops a row; null: all of them
    /// (a NULL `ORDER BY` key must not drop its row).
    required: ?u32 = null,

    /// Whether two calls are the same call: function, `DISTINCT`,
    /// arguments, filter and order.
    pub fn same(x: AggregateCall, y: AggregateCall) bool {
        if (!x.function.eql(y.function) or x.distinct != y.distinct or x.args.len != y.args.len) return false;
        if (x.order_by.len != y.order_by.len) return false;
        for (x.order_by, y.order_by) |p, q| {
            if (p.arg != q.arg or p.descending != q.descending or p.nulls_first != q.nulls_first) return false;
        }
        for (x.args, y.args) |p, q| {
            if (!sameExpr(p, q)) return false;
        }
        if ((x.filter == null) != (y.filter == null)) return false;
        if (x.filter) |f| if (!sameExpr(f, y.filter.?)) return false;
        return true;
    }
};

/// The grouping of a query level (design D1 of zig-aggregation).
pub const Aggregation = struct {
    /// `GROUP BY` keys over the source's columns; empty for one group.
    keys: []const *const Expr,
    aggregates: []const AggregateCall,
    /// Grouping sets as sorted indexes into `keys`, in order (duplicates
    /// kept); empty means one set of all keys: a plain `GROUP BY`, also
    /// one without keys (design D2 of grouping-extensions). In a set's
    /// rows, the keys outside it are NULL.
    sets: []const []const u32 = &.{},
    /// A source column whose NULL rows only form their group and update no
    /// aggregate: the NULL-extended rows of a domain's left join (design D5
    /// of zig-correlated-subqueries). In a grouping set with keys beyond
    /// the first `mask_keys` (the domain keys), such rows are skipped
    /// (design D7 of grouping-extensions).
    mask: ?u32 = null,
    mask_keys: u32 = 0,

    /// Whether the level has a set without keys (beyond the first
    /// `domain` ones): it returns a row also over no input.
    pub fn hasEmptySet(g: Aggregation, domain: usize) bool {
        if (g.sets.len == 0) return g.keys.len <= domain;
        for (g.sets) |set| {
            if (set.len <= domain) return true;
        }
        return false;
    }
};

/// A window function (design D2 of zig-window-functions).
pub const WindowFunction = union(enum) {
    row_number,
    rank,
    dense_rank,
    /// Arguments: the value, the offset (an integer type), and optionally
    /// the default (of the result type, like the value).
    lag,
    lead,
    /// Over the frame (design D8 of window-frames). Arguments: the value;
    /// for `nth_value` also the position (an integer type).
    first_value,
    last_value,
    nth_value,
    /// Argument: the number of buckets (an integer type).
    ntile,
    percent_rank,
    cume_dist,
    /// An aggregate over the window frame; its `args` are those of the
    /// window call.
    aggregate: AggregateCall,

    /// Whether the function computes over the frame (the others ignore it).
    pub fn usesFrame(f: WindowFunction) bool {
        return switch (f) {
            .first_value, .last_value, .nth_value, .aggregate => true,
            else => false,
        };
    }

    pub fn name(f: WindowFunction) []const u8 {
        return switch (f) {
            .aggregate => |a| a.function.name(),
            else => @tagName(f),
        };
    }
};

/// One bound of a window frame; `offset` (for `preceding` and
/// `following`) is a constant expression without columns, evaluated once
/// when the window starts (design D5 of window-frames).
pub const FrameBound = struct {
    kind: ast.BoundKind,
    offset: ?*const Expr = null,
};

/// The frame of a window call (design D2 of window-frames).
pub const Frame = struct {
    units: ast.FrameUnits,
    start: FrameBound,
    end: FrameBound,
    exclude: ast.FrameExclude = .no_others,
    /// `RANGE` with an offset: the type the order key and the offsets are
    /// compared in (`DOUBLE` or `DECIMAL(38,s)`); offsets have it. For a
    /// `DATE`, `TIMESTAMP`, `TIME` or `INTERVAL` key it is the key's type
    /// and the offsets are `INTERVAL`s (design D9 of dates-and-times).
    range_type: SqlType = .null,

    /// `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`: the frame
    /// without a frame clause (the whole partition without a window order).
    pub const default: Frame = .{ .units = .range, .start = .{ .kind = .unbounded_preceding }, .end = .{ .kind = .current_row } };
};

/// One window function call of a query level. All indexes are columns of
/// the window's input row (`Window.inputs`).
pub const WindowCall = struct {
    function: WindowFunction,
    /// `.column` references into the input row.
    args: []const *const Expr,
    /// `PARTITION BY`: rows with equal (not distinct) values form a
    /// partition.
    partition: []const u32,
    /// The window's `ORDER BY`; rows equal in every key are peers.
    order: []const SortKey,
    /// Always set; functions that ignore frames have the default.
    frame: Frame = .default,
    /// `IGNORE NULLS` (only `lag`, `lead` and the value functions).
    ignore_nulls: bool = false,
    /// The result type.
    type: SqlType,
    span: Span,
};

/// The window functions of a query level (design D2, D4 of
/// zig-window-functions). The level projects `inputs` (over its row: the
/// source row, or the grouped row) and the window operator appends one
/// result column per call; the level's projections are over that row.
pub const Window = struct {
    inputs: []const *const Expr,
    calls: []const WindowCall,
};

pub const Column = struct {
    name: []const u8,
    type: SqlType,
};

/// A table's rows as of binding.
pub const TableScan = struct {
    /// An `exec.table.Version`, held for the statement by whoever bound it.
    version: *anyopaque,
    /// Whether each row is followed by its position in the version, a
    /// `BIGINT` from 0 (design D2 of delete-and-update).
    positions: bool = false,
    /// Per table column: whether the query uses it (empty: all). Stored
    /// rows are read only for these columns; the others are NULL (design
    /// D3 of tables-from-files).
    read: []const bool = &.{},
    /// Per table column: whether it is `NOT NULL` (`DESCRIBE`, design D6
    /// of introspection).
    not_null: []const bool = &.{},
    /// Per table column: its default's text (`DESCRIBE`, design D10 of
    /// alter-table).
    defaults: []const ?[]const u8 = &.{},
    /// Per table column: whether a key holds it (`DESCRIBE`).
    keys: []const KeyMark = &.{},
    /// The table's name as EXPLAIN shows it (`schema.name`, with the
    /// catalog outside the main one) and its columns' names (design D2 of
    /// explain).
    name: []const u8 = "",
    names: []const []const u8 = &.{},
};

/// `PRI` for a column of the primary key, else `UNI` for a column of a
/// unique key (`DESCRIBE`, design D10 of alter-table).
pub const KeyMark = enum { none, primary, unique };

pub const Source = union(enum) {
    /// One row without columns (`SELECT` without `FROM`).
    one_row,
    /// Rows of constant-only expressions, already of the column types.
    values: []const []const *const Expr,
    /// The output of another query.
    query: *const Query,
    /// Parquet files read as one table (design D2 of zig-parquet-file-sets).
    parquet: Parquet,
    /// A table's rows as of binding (design D3 of in-memory-tables).
    table: TableScan,
    /// Two inputs joined (design D2 of zig-joins).
    join: *Join,
    /// A common table expression's rows.
    cte: *const Cte,
    /// The current domain rows of a correlated subquery or LATERAL input
    /// (slot index): one row per distinct tuple of outer values (design
    /// D5 of zig-correlated-subqueries).
    domain: u32,
    /// The rows of two queries combined (design D3 of set-operations).
    set_operation: *const SetOperation,
    /// A recursive CTE's rows (design D2 of recursive-ctes): the source of
    /// the level that is the CTE's query.
    recursive: *const Recursive,
    /// The rows the previous run of a recursive CTE added (its CTE slot):
    /// a reference to the CTE inside its recursive part.
    working: u32,
    /// A table function generating rows: `unnest`, `generate_series`,
    /// `range` (design D1 of unnest-and-series).
    generate: *const Generate,
};

/// A table function in `FROM` (design D1 of unnest-and-series). Its row
/// is the domain row (when `domain` is set), then the generated columns
/// (one per `unnest` argument, one for a series), then the ordinality.
pub const Generate = struct {
    kind: Kind,
    /// Over the domain row with `domain`, else over no columns
    /// (constants, uncorrelated subqueries). For a series: start, stop,
    /// step, all of the series' type, the step an `INTERVAL` for
    /// timestamps.
    args: []const *const Expr,
    /// `WITH ORDINALITY`: a `BIGINT` column counting the rows from 1, per
    /// domain row.
    ordinality: bool = false,
    /// A decorrelated table function (it referenced the items before
    /// it): runs once per row of this domain slot.
    domain: ?u32 = null,

    pub const Kind = enum {
        unnest,
        generate_series,
        range,

        pub fn name(k: Kind) []const u8 {
            return @tagName(k);
        }
    };
};

/// The select-list `unnest` calls of a query level (design D3 of
/// unnest-and-series): the level projects `inputs` over its row, each
/// row is repeated as often as its longest list among the first `lists`
/// inputs (whose columns then hold the elements, NULL past a list's end;
/// no row for NULL or empty lists only), and the projections are
/// evaluated over that row.
pub const Unnest = struct {
    inputs: []const *const Expr,
    lists: u32,
};

/// `starting part UNION [ALL] recursive part` of a recursive CTE (design
/// D2 of recursive-ctes). Both parts' projections are of the CTE's
/// column types.
pub const Recursive = struct {
    /// The CTE's name, for messages.
    name: []const u8,
    /// The starting part, run once.
    anchor: *const Query,
    /// The recursive part, run until a run adds no rows; its `.working`
    /// sources of `slot` read the previous run's rows.
    step: *const Query,
    /// `UNION ALL`; otherwise a row equal to one already added is dropped.
    all: bool,
    /// The CTE's slot: the index of its working table in the runner.
    slot: u32,
    /// `[first, end)` of the CTE slots and of the kept build sides bound
    /// inside `step`, reset before each run.
    cte_slots: [2]u32,
    kept_builds: [2]u32,
};

/// `UNION ALL`, `INTERSECT [ALL]` or `EXCEPT [ALL]` of two queries with
/// the same number of columns and the same column types (the source's).
/// `UNION` without `ALL`, and the forms without `ALL` in general, are this
/// plus the level's `distinct`.
pub const SetOp = ast.SetOp;

pub const SetOperation = struct {
    op: SetOp,
    all: bool,
    left: *const Query,
    right: *const Query,
};

/// A join of two inputs. Its output row is the left input's columns, then
/// the right input's columns, then the merged `USING` columns; the "pair
/// row" is the same without the merged columns.
pub const Join = struct {
    kind: ast.JoinKind,
    /// The inputs, each a full query level whose projections are the
    /// identity over its source: its `filter` holds the conjuncts pushed
    /// into it, and a Parquet input prunes with it (design D4).
    left: *Query,
    right: *Query,
    /// Hash-join keys: `left_keys[i]` (over the left input's columns)
    /// equals `right_keys[i]` (over the right input's columns); pairwise
    /// of one type. Empty for a nested-loop join.
    left_keys: []const *const Expr = &.{},
    right_keys: []const *const Expr = &.{},
    /// The rest of the condition, over the pair row; null when the keys
    /// are the whole condition.
    residual: ?*const Expr = null,
    /// The merged columns of `USING`/`NATURAL`, over the pair row.
    merged: []const *const Expr = &.{},
    /// Binder only: the condition's conjuncts before they are split into
    /// keys and residual (`plan/joins.zig`).
    pending: std.ArrayList(*const Expr) = .empty,
    /// The first `null_safe` key pairs match NULL with NULL (domain
    /// columns, design D5 of zig-correlated-subqueries).
    null_safe: u32 = 0,
    /// Keep the build side across runs of the query this join is in, in
    /// this runner slot: its right input is uncorrelated (design D8).
    keep_build: ?u32 = null,
    /// A LATERAL join (design D7): the right input is decorrelated over
    /// this domain slot, whose tuples are the first `null_safe` left keys
    /// (the parameters, over the left input's columns); it runs again for
    /// every batch of the left input.
    lateral: ?u32 = null,

    /// Number of columns of the left and right inputs.
    pub fn leftWidth(j: *const Join) u32 {
        return @intCast(j.left.columns.len);
    }

    pub fn rightWidth(j: *const Join) u32 {
        return @intCast(j.right.columns.len);
    }
};

pub const Parquet = struct {
    /// In read order.
    files: []const ParquetFile,
    /// Per source column: whether the query uses it (the others are never
    /// read and come out as NULL).
    read: []const bool,
    /// The source column that is the virtual `filename` column, if any
    /// (naming only: its values are in each file's `columns`).
    filename: ?u32,
    /// Per source column: its name (EXPLAIN, design D2 of explain).
    names: []const []const u8 = &.{},
};

/// Where a source column's values come from in one file.
pub const Fill = union(enum) {
    /// The file's column with this index. Its type is the source column's
    /// type or one that widens to it losslessly.
    file: u32,
    /// The same value in every row, of the source column's type: NULL for a
    /// column the file lacks, the path for `filename`, the partition value
    /// for a partition column.
    constant: Value,
};

pub const ParquetFile = struct {
    /// The path as matched, as written (`filename`, messages).
    path: []const u8,
    /// The footer, read at bind time.
    file: *const parquet.File,
    /// Per source column: where its values come from in this file.
    columns: []const Fill,
};

/// One key of `ORDER BY`, over the projected columns.
pub const SortKey = struct {
    column: u32,
    descending: bool,
    nulls_first: bool,
};

pub const Query = struct {
    source: Source,
    /// Types of the source's columns, which `column` expressions index.
    source_types: []const SqlType,
    /// Over the source's columns.
    filter: ?*const Expr,
    /// Set for a grouped level. Then `having` and `projections` are over the
    /// grouped row: the keys at columns `0..k-1`, then the aggregate
    /// results at `k..k+m-1`.
    aggregation: ?*const Aggregation = null,
    /// `HAVING`, over the grouped row.
    having: ?*const Expr = null,
    /// `QUALIFY`, over the same row as `projections`: rows pass to the
    /// projections only where it is true. Set only with `window`.
    qualify: ?*const Expr = null,
    /// Set for a level with window functions. Then `projections` are over
    /// the window's row: its `inputs`, then one column per call.
    window: ?*const Window = null,
    /// Set for a level with `unnest` in its select list (design D3 of
    /// unnest-and-series). Then `projections` are over the expanded row:
    /// `unnest.inputs` with the first `unnest.lists` replaced by their
    /// elements.
    unnest: ?*const Unnest = null,
    /// One expression per output column, over the source's columns (or the
    /// grouped row, or the window's row), followed by `hidden` sort keys that are not output
    /// columns.
    projections: []const *const Expr,
    /// The output columns (without the hidden keys).
    columns: []const Column,
    /// `SELECT DISTINCT`, or a set operation without `ALL`: duplicates
    /// are removed by the output columns only; hidden keys (only on a set
    /// operation's level) come from the first row of each group.
    distinct: bool = false,
    /// `SELECT DISTINCT ON`: indexes into `projections` (visible or
    /// hidden) of the keys; one row per distinct tuple of them, the first
    /// in `ORDER BY` order. Empty for none.
    distinct_on: []const u32 = &.{},
    /// `ORDER BY`, empty for none.
    order: []const SortKey = &.{},
    /// Number of trailing projections that are only sort or `DISTINCT ON`
    /// keys.
    hidden: u32 = 0,
    /// `LIMIT` and `OFFSET`: constant `BIGINT` expressions without
    /// columns, evaluated once before the query runs (NULL means no limit,
    /// or offset 0). Null when not written.
    limit: ?*const Expr = null,
    offset: ?*const Expr = null,
    /// `LIMIT` and `OFFSET` apply per group of the first `limit_groups`
    /// `ORDER BY` keys (the domain columns, design D5 of
    /// zig-correlated-subqueries); the sort then keeps every row.
    limit_groups: u32 = 0,
};

/// The types of a grouped level's row: the keys, then the aggregates.
pub fn groupedTypes(a: std.mem.Allocator, g: *const Aggregation) error{OutOfMemory}![]SqlType {
    const out = try a.alloc(SqlType, g.keys.len + g.aggregates.len);
    for (g.keys, out[0..g.keys.len]) |k, *t| t.* = k.type;
    for (g.aggregates, out[g.keys.len..]) |agg, *t| t.* = agg.type;
    return out;
}

pub const Plan = struct {
    query: Query,
    /// Every subquery of the statement, nested ones included.
    subqueries: []const Subquery = &.{},
    /// Number of CTE slots (`Cte.slot` is below it).
    ctes: u32 = 0,
    /// Number of domain slots (`Source.domain`, `Subquery.domain`,
    /// `Join.lateral`) and of kept build sides (`Join.keep_build`).
    domains: u32 = 0,
    kept_builds: u32 = 0,
    /// The statement's SQL text; spans point into it.
    text: []const u8,
};

/// Whether two bound expressions compute the same thing (spans aside).
pub fn sameExpr(x: *const Expr, y: *const Expr) bool {
    if (!x.type.eql(y.type)) return false;
    if (std.meta.activeTag(x.kind) != std.meta.activeTag(y.kind)) return false;
    return switch (x.kind) {
        .constant => |v| sameValue(v, y.kind.constant),
        .column => |i| i == y.kind.column,
        .neg => |o| sameExpr(o, y.kind.neg),
        .not => |o| sameExpr(o, y.kind.not),
        .cast => |o| sameExpr(o, y.kind.cast),
        .arith => |a| a.op == y.kind.arith.op and sameExpr(a.left, y.kind.arith.left) and sameExpr(a.right, y.kind.arith.right),
        .temporal => |a| a.op == y.kind.temporal.op and sameExpr(a.left, y.kind.temporal.left) and sameExpr(a.right, y.kind.temporal.right),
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
        .call => |c| c.function == y.kind.call.function and c.option == y.kind.call.option and sameExprs(c.args, y.kind.call.args),
        .external_call => |c| c.function == y.kind.external_call.function and sameExprs(c.args, y.kind.external_call.args),
        .in_list => |l| l.negated == y.kind.in_list.negated and sameExpr(l.operand, y.kind.in_list.operand) and sameExprs(l.items, y.kind.in_list.items),
        .aggregate => |j| j == y.kind.aggregate,
        .window => |j| j == y.kind.window,
        .param => |j| j == y.kind.param,
        .subquery => |q| blk: {
            const o = y.kind.subquery;
            if (q.index != o.index or !sameExprs(q.params, o.params)) break :blk false;
            if (q.operand == null or o.operand == null) break :blk q.operand == null and o.operand == null;
            break :blk sameExpr(q.operand.?, o.operand.?);
        },
    };
}

pub fn sameExprs(xs: []const *const Expr, ys: []const *const Expr) bool {
    if (xs.len != ys.len) return false;
    for (xs, ys) |x, y| {
        if (!sameExpr(x, y)) return false;
    }
    return true;
}

pub fn sameValue(x: Value, y: Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .boolean => |v| v == y.boolean,
        .int => |v| v == y.int,
        .decimal => |v| v == y.decimal,
        .double => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(y.double)),
        .varchar => |v| std.mem.eql(u8, v, y.varchar),
        .interval => |v| v.eqlParts(y.interval),
        // Lists and structs are never compared as constants.
        .list, .@"struct" => false,
    };
}
