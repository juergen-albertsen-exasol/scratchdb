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

/// A table or view name with up to two qualifiers: `name`, `schema.name`
/// or `catalog.schema.name` (design D2 of schemas-and-views).
pub const QualifiedName = struct {
    catalog: ?Name = null,
    schema: ?Name = null,
    name: Name,
    span: Span,
};

/// A column reference: the column's name, optionally qualified by a table
/// (or alias), and then by a schema and a catalog (`t.a`, `s.t.a`,
/// `c.s.t.a`). `schema` and `catalog` are set only with `qualifier`.
pub const ColumnRef = struct {
    catalog: ?Name = null,
    schema: ?Name = null,
    qualifier: ?Name,
    name: Name,
};

pub const UnaryOp = enum { neg, plus, not };

/// What an `ast.like` node matches with.
pub const LikeKind = enum {
    like,
    ilike,
    similar,
    /// `~`: a regular expression.
    regex,
    /// `~*`: a regular expression, ignoring case.
    iregex,

    /// The operator as written (without `NOT` or `!`).
    pub fn word(k: LikeKind) []const u8 {
        return switch (k) {
            .like => "LIKE",
            .ilike => "ILIKE",
            .similar => "SIMILAR TO",
            .regex => "~",
            .iregex => "~*",
        };
    }
};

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
    /// The `[]` (null) and `[n]` suffixes after the name, innermost
    /// first: list and array types (design D3 of list-values, D2 of
    /// fixed-size-arrays).
    suffixes: []const ?u32 = &.{},
    /// `STRUCT(name type, ...)`: the fields (design D4 of structs).
    fields: []const TypeField = &.{},
    /// `MAP(K, V)`: the key and value types (design D1 of maps).
    map_types: ?*const [2]TypeName = null,
};

pub const TypeField = struct {
    name: Name,
    type: TypeName,
};

pub const When = struct {
    condition: *const Expr,
    result: *const Expr,
};

pub const Expr = struct {
    span: Span,
    kind: Kind,

    /// The word after `IS [NOT]`.
    pub const IsTest = enum {
        null,
        true,
        false,
        unknown,

        /// The word as SQL spells it, upper case.
        pub fn word(t: IsTest) []const u8 {
            return switch (t) {
                .null => "NULL",
                .true => "TRUE",
                .false => "FALSE",
                .unknown => "UNKNOWN",
            };
        }
    };

    pub const Kind = union(enum) {
        /// Literal digits; typed by the binder.
        integer: []const u8,
        decimal: []const u8,
        float: []const u8,
        /// The string's value (quotes removed).
        string: []const u8,
        /// `X'...'`: the bytes its digits give.
        bytes: []const u8,
        boolean: bool,
        null,
        /// `$n`, or `?` numbered from left to right: a parameter of a
        /// prepared statement, from 1 (design D1 of statement-parameters).
        parameter: u16,
        column: ColumnRef,
        unary: struct { op: UnaryOp, operand: *const Expr },
        binary: struct { op: BinaryOp, left: *const Expr, right: *const Expr },
        /// `operand IS [NOT] NULL`, and the boolean tests `IS [NOT]
        /// TRUE/FALSE/UNKNOWN` (`test`).
        is_null: struct { operand: *const Expr, negated: bool, @"test": IsTest = .null },
        case: struct { operand: ?*const Expr, whens: []const When, else_result: ?*const Expr },
        /// `CAST(operand AS type)`, `operand::type`, and a typed literal
        /// `DATE '...'`, `TIME '...'`, `TIMESTAMP '...'` (a string
        /// operand and the keyword as the type name).
        cast: struct { operand: *const Expr, type_name: TypeName },
        /// `operand AT TIME ZONE zone`; `AT LOCAL` without a zone.
        at_time_zone: struct { operand: *const Expr, zone: ?*const Expr },
        /// `INTERVAL 'text'`, `INTERVAL 'number' unit`, `INTERVAL number
        /// unit` or `INTERVAL (expr) unit`. `quoted` is set when the
        /// operand was written as a string right after `INTERVAL`.
        interval: struct { operand: *const Expr, unit: ?Name, quoted: bool },
        /// `name(args)`, `name(*)`, or with `DISTINCT`/`ALL` before the
        /// first argument (`count(DISTINCT x)`); `over` is the window of
        /// `name(args) OVER ...` (the span then covers it). `nulls` is
        /// `IGNORE NULLS`/`RESPECT NULLS`, written after the last argument
        /// or after the closing parenthesis. `filter` is the condition of
        /// `FILTER (WHERE condition)` after the closing parenthesis (and
        /// before `OVER`); the span then reaches its closing parenthesis.
        /// `order_by`: `ORDER BY` after the last argument, inside the
        /// parentheses; `within_group`: `WITHIN GROUP (ORDER BY ...)` after
        /// them (design D5 of ordered-aggregates).
        /// `arg_names`: the names of `name := value` arguments, one per
        /// argument, or empty when none is named (design D4 of structs).
        call: struct { name: Name, args: []const *const Expr, star: bool, distinct: bool = false, all: bool = false, over: ?*const Over = null, nulls: Nulls = .default, filter: ?*const Expr = null, order_by: []const OrderItem = &.{}, within_group: []const OrderItem = &.{}, arg_names: []const Name = &.{} },
        /// `operand.name`: a struct's field, after an operand that is not
        /// a column reference, or after a column reference's fourth part
        /// (design D4 of structs).
        field: struct { operand: *const Expr, name: Name },
        /// `operand [NOT] BETWEEN low AND high`.
        between: struct { operand: *const Expr, low: *const Expr, high: *const Expr, negated: bool },
        /// `operand [NOT] LIKE|ILIKE pattern [ESCAPE escape]`.
        /// `operand [NOT] LIKE|ILIKE|SIMILAR TO pattern [ESCAPE escape]`, and
        /// `operand ~|~*|!~|!~* pattern` (no escape).
        like: struct { operand: *const Expr, pattern: *const Expr, escape: ?*const Expr, negated: bool, kind: LikeKind },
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

/// `IGNORE NULLS` or `RESPECT NULLS` of a call, or neither.
pub const Nulls = enum { default, respect, ignore };

pub const SelectItem = union(enum) {
    expr: struct { expr: *const Expr, alias: ?Name },
    /// `*` with its modifiers; `span` covers only the `*`.
    star: Star,
    /// `t.*` (also `s.t.*`, `c.s.t.*`) with its modifiers; `span` covers
    /// only `t.*`.
    qualified_star: struct { catalog: ?Name = null, schema: ?Name = null, qualifier: Name, span: Span, modifiers: StarModifiers = .{} },

    pub const Star = struct { span: Span, modifiers: StarModifiers = .{} };
};

/// `EXCLUDE (name, ...)` and `REPLACE (expr AS name, ...)` after a star;
/// both empty when not written.
pub const StarModifiers = struct {
    exclude: []const ColumnName = &.{},
    replace: []const Replacement = &.{},
};

/// A column name in `EXCLUDE`, optionally qualified (`t.x`).
pub const ColumnName = struct {
    qualifier: ?Name,
    name: Name,
    span: Span,
};

/// `expr AS name` in `REPLACE`: the expression that takes the place of the
/// star's column `name`.
pub const Replacement = struct {
    expr: *const Expr,
    name: ColumnName,
    span: Span,
};

pub const Values = struct {
    rows: []const []const *const Expr,
    span: Span,
};

pub const TableRef = struct {
    kind: union(enum) {
        values: Values,
        subquery: *const Query,
        /// A name: a common table expression (only unqualified), a table
        /// or a view.
        table: QualifiedName,
        /// `name(args)` in FROM; `WITH ORDINALITY` after it adds a row
        /// number (design D1 of unnest-and-series).
        function: struct { name: Name, args: []const *const Expr, ordinality: bool = false },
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
    /// `SELECT DISTINCT`; `SELECT ALL` is the default. False under
    /// `DISTINCT ON`.
    distinct: bool = false,
    /// The keys of `SELECT DISTINCT ON (key, ...)`; empty without `ON`.
    distinct_on: []const *const Expr = &.{},
    items: []const SelectItem,
    /// The comma-separated items of `FROM`; empty without `FROM`.
    from: []const FromItem = &.{},
    where: ?*const Expr,
    /// `GROUP BY`: none, `ALL`, or its comma-separated elements.
    group_by: GroupBy = .none,
    having: ?*const Expr = null,
    /// The definitions of `WINDOW name AS (...), ...`, in order.
    windows: []const WindowDef = &.{},
    /// `QUALIFY condition`, after `WINDOW`.
    qualify: ?*const Expr = null,
    span: Span,
};

/// One element of `GROUP BY` (design D1 of grouping-extensions).
pub const GroupingElement = union(enum) {
    /// A key.
    expr: *const Expr,
    /// `()` (empty) or `(a, b)`: keys kept together.
    list: []const *const Expr,
    /// `ROLLUP (...)`; its items are `.expr` or `.list`.
    rollup: []const GroupingElement,
    /// `CUBE (...)`; its items are `.expr` or `.list`.
    cube: []const GroupingElement,
    /// `GROUPING SETS (...)`; any element, nested.
    sets: []const GroupingElement,
};

/// The `GROUP BY` clause of a `SELECT`.
pub const GroupBy = union(enum) {
    none,
    /// `GROUP BY ALL`: the span of `ALL`.
    all: Span,
    elements: []const GroupingElement,
};

/// `name AS (window)` of a `WINDOW` clause.
pub const WindowDef = struct {
    name: Name,
    over: *const Over,
};

/// `UNION`, `INTERSECT` or `EXCEPT`.
pub const SetOp = enum {
    @"union",
    intersect,
    except,

    /// The operator as written in SQL, for messages.
    pub fn keyword(op: SetOp) []const u8 {
        return switch (op) {
            .@"union" => "UNION",
            .intersect => "INTERSECT",
            .except => "EXCEPT",
        };
    }
};

/// `left op [ALL | DISTINCT] [BY NAME] right` (design D1 of
/// set-operations). An operand without parentheses is a query with only a
/// body; one in parentheses keeps its own `WITH`, `ORDER BY` and `LIMIT`.
pub const SetOperation = struct {
    op: SetOp,
    /// `ALL`; `DISTINCT` and nothing are false.
    all: bool,
    /// `UNION [ALL] BY NAME`.
    by_name: bool,
    left: *const Query,
    right: *const Query,
    /// The operator's words, for messages.
    span: Span,
};

pub const Body = union(enum) {
    select: Select,
    values: Values,
    set_operation: *const SetOperation,
    /// A query in parentheses, `(SELECT ... LIMIT 3)`, under clauses of
    /// the query around it (otherwise the parser returns the inner query
    /// itself).
    query: *const Query,
};

/// One key of `ORDER BY`.
pub const OrderItem = struct {
    expr: *const Expr,
    descending: bool,
    /// `NULLS FIRST` (true), `NULLS LAST` (false), or not written.
    nulls_first: ?bool,
    span: Span,
};

/// `ORDER BY ALL` with its direction and NULL placement.
pub const OrderAll = struct {
    descending: bool,
    nulls_first: ?bool,
    span: Span,
};

/// The window of `f(args) OVER name` or `f(args) OVER ([name]
/// [PARTITION BY ...] [ORDER BY ...] [frame])`, or of a `WINDOW`
/// definition (design D1 of window-frames).
pub const Over = struct {
    /// The named window it uses or builds on.
    base: ?Name = null,
    /// `OVER name`, without parentheses: the named window as it is.
    named_only: bool = false,
    /// `PARTITION BY` expressions; empty without.
    partition: []const *const Expr = &.{},
    /// The window's `ORDER BY` keys; empty without.
    order: []const OrderItem = &.{},
    frame: ?Frame = null,
    /// From `OVER` through the closing parenthesis or the name (for a
    /// `WINDOW` definition: the parentheses).
    span: Span,
};

pub const FrameUnits = enum { rows, range, groups };

pub const FrameExclude = enum { no_others, current_row, group, ties };

/// `{ROWS | RANGE | GROUPS} {start | BETWEEN start AND end} [EXCLUDE ...]`;
/// the short form has `end` `CURRENT ROW`.
pub const Frame = struct {
    units: FrameUnits,
    start: Bound,
    end: Bound,
    exclude: FrameExclude = .no_others,
    span: Span,
};

pub const BoundKind = enum { unbounded_preceding, preceding, current_row, following, unbounded_following };

/// One frame bound; `offset` for `n PRECEDING` and `n FOLLOWING`.
pub const Bound = struct {
    kind: BoundKind,
    offset: ?*const Expr = null,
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

/// A `SELECT`, `VALUES`, set operation or parenthesized query with the
/// `WITH` before it and the clauses that may follow it.
pub const Query = struct {
    /// The CTEs of `WITH`, in order; empty without `WITH`.
    with: []const Cte = &.{},
    /// `WITH RECURSIVE`: covers every CTE of `with`.
    recursive: bool = false,
    body: Body,
    order_by: []const OrderItem = &.{},
    /// `ORDER BY ALL [ASC | DESC] [NULLS FIRST | LAST]`; exclusive with
    /// `order_by`.
    order_all: ?OrderAll = null,
    /// `LIMIT n`, or the count of `FETCH FIRST n ROWS ONLY` (a literal 1
    /// when the count is left out). Null for no limit.
    limit: ?*const Expr = null,
    offset: ?*const Expr = null,
    /// `LIMIT ALL` was written (no limit).
    limit_all: bool = false,
    /// `limit` was written as `FETCH FIRST ... ONLY` (for messages).
    fetch: bool = false,
};

/// `LOAD '<path>'`: loads an extension file (extensions spec).
/// `CHECKPOINT [name]`: without a name every catalog.
pub const Checkpoint = struct {
    name: ?Name,
    span: Span,
};

/// `ATTACH [DATABASE] [IF NOT EXISTS] 'path' [AS name]` (design D1 of
/// attach).
pub const Attach = struct {
    /// The path as written (quotes removed).
    path: []const u8,
    name: ?Name,
    if_not_exists: bool,
    span: Span,
};

/// `DETACH [DATABASE] [IF EXISTS] name`.
pub const Detach = struct {
    name: Name,
    if_exists: bool,
    span: Span,
};

pub const Load = struct {
    /// The path as written (quotes removed).
    path: []const u8,
    span: Span,
};

/// `SET [GLOBAL] name {= | TO} {value | DEFAULT}`, and `SET TIME ZONE
/// {value | LOCAL | DEFAULT}` (name `TimeZone`).
pub const Set = struct {
    /// As written; dotted parts joined with `.`.
    name: []const u8,
    value: Value,
    global: bool,
    span: Span,

    pub const Value = union(enum) {
        expr: *const Expr,
        default,
        /// `SET TIME ZONE LOCAL`.
        local,
    };
};

/// `SHOW name` and `RESET [GLOBAL] name`.
pub const SettingName = struct {
    name: []const u8,
    span: Span,
    /// `RESET GLOBAL` (design D1 of settings).
    global: bool = false,
};

/// `SHOW TABLES`, `SHOW SCHEMAS`, `SHOW DATABASES` (design D5 of
/// introspection), `SHOW ALL` (design D3 of settings) and `SHOW USERS`
/// (design D10 of users-and-sign-in): run as queries over
/// `information_schema`.
pub const ShowList = struct {
    kind: Kind,
    span: Span,

    pub const Kind = enum { tables, schemas, databases, all, users, roles };
};

/// `DESCRIBE <from item | query>` (design D6 of introspection): a `FROM`
/// item is parsed as the query `SELECT * FROM <item>`.
pub const Describe = struct {
    query: *const Query,
    span: Span,
};

/// One column of `CREATE TABLE name (...)` (design D1 of in-memory-tables).
pub const ColumnDef = struct {
    name: Name,
    type_name: TypeName,
    not_null: bool = false,
    /// `DEFAULT expr`; its span is the text a later `INSERT` binds again.
    default: ?*const Expr = null,
    primary_key: bool = false,
    unique: bool = false,
    span: Span,
};

/// `PRIMARY KEY (cols)` or `UNIQUE (cols)` after the columns.
pub const TableKey = struct {
    primary: bool,
    columns: []const Name,
    span: Span,
};

/// `CREATE [OR REPLACE] TABLE [IF NOT EXISTS] name (columns, keys)` or
/// `... AS query`.
pub const CreateTable = struct {
    name: QualifiedName,
    or_replace: bool,
    if_not_exists: bool,
    /// Empty with `query`.
    columns: []const ColumnDef = &.{},
    keys: []const TableKey = &.{},
    query: ?*const Query = null,
    span: Span,
};

/// `INSERT INTO name [(columns)] {VALUES ... | query | DEFAULT VALUES}`.
pub const Insert = struct {
    table: QualifiedName,
    /// `AS alias` after the name (change upserts).
    alias: ?Name = null,
    /// Empty: every column of the table, in order.
    columns: []const Name,
    source: Source,
    /// `INSERT OR IGNORE` / `INSERT OR REPLACE` (design D1, D7 of upserts).
    or_action: ?OrAction = null,
    on_conflict: ?OnConflict = null,
    span: Span,

    pub const OrAction = enum { ignore, replace };

    /// `ON CONFLICT [(columns)] DO NOTHING | DO UPDATE SET ... [WHERE ...]`
    /// (design D1 of upserts).
    pub const OnConflict = struct {
        /// Empty: no conflict target.
        target: []const Name,
        action: Action,
        span: Span,

        pub const Action = union(enum) {
            nothing,
            update: struct { set: []const Update.Assignment, where: ?*const Expr },
        };
    };

    pub const Source = union(enum) {
        /// Rows of items; `null` is `DEFAULT`. All rows have one length.
        values: struct { rows: []const []const ?*const Expr, span: Span },
        query: *const Query,
        default_values,
    };
};

/// `DELETE FROM name [[AS] alias] [USING items] [WHERE condition]`
/// (design D1 of delete-and-update).
pub const Delete = struct {
    table: QualifiedName,
    alias: ?Name,
    using: []const FromItem,
    where: ?*const Expr,
    span: Span,
};

/// `UPDATE name [[AS] alias] SET column = {expr | DEFAULT}, ... [FROM
/// items] [WHERE condition]` (design D1 of delete-and-update).
pub const Update = struct {
    table: QualifiedName,
    alias: ?Name,
    set: []const Assignment,
    from: []const FromItem,
    where: ?*const Expr,
    span: Span,

    /// `column = value`; a null value is `DEFAULT`.
    pub const Assignment = struct {
        column: Name,
        value: ?*const Expr,
    };
};

/// `MERGE INTO name [[AS] alias] USING source ON condition when...`
/// (design D1 of merge).
pub const Merge = struct {
    table: QualifiedName,
    alias: ?Name,
    /// One table reference: a table, view, path, function, `VALUES` or
    /// subquery, with its alias.
    source: TableRef,
    condition: *const Expr,
    /// At least one, in order.
    clauses: []const Clause,
    span: Span,

    pub const Kind = enum {
        matched,
        /// `NOT MATCHED [BY TARGET]`: a source row without a target row.
        not_matched,
        /// `NOT MATCHED BY SOURCE`: a target row without a source row.
        not_matched_by_source,
    };

    /// `WHEN kind [AND condition] THEN action`.
    pub const Clause = struct {
        kind: Kind,
        condition: ?*const Expr,
        action: Action,
        span: Span,
    };

    pub const Action = union(enum) {
        update: []const Update.Assignment,
        delete,
        /// `INSERT [(columns)] VALUES (items)`; a null item is `DEFAULT`.
        /// `INSERT DEFAULT VALUES` has no columns and no items.
        insert: struct { columns: []const Name, values: ?[]const ?*const Expr, span: Span },
        nothing,
    };
};

/// `DROP TABLE [IF EXISTS] name`.
pub const DropTable = struct {
    name: QualifiedName,
    if_exists: bool,
    span: Span,
};

/// `CREATE SCHEMA [IF NOT EXISTS] [catalog.]name` (design D2 of
/// schemas-and-views).
pub const CreateSchema = struct {
    catalog: ?Name,
    name: Name,
    if_not_exists: bool,
    span: Span,
};

/// `DROP SCHEMA [IF EXISTS] [catalog.]name [CASCADE | RESTRICT]`.
pub const DropSchema = struct {
    catalog: ?Name,
    name: Name,
    if_exists: bool,
    /// `CASCADE`; `RESTRICT` and nothing are false.
    cascade: bool,
    span: Span,
};

/// `CREATE [OR REPLACE] VIEW [IF NOT EXISTS] name [(columns)] AS query`.
pub const CreateView = struct {
    name: QualifiedName,
    /// The column list; empty without one.
    columns: []const Name,
    or_replace: bool,
    if_not_exists: bool,
    query: *const Query,
    /// The query's text: from the first token after `AS` to the last one.
    query_span: Span,
    span: Span,
};

/// `DROP VIEW [IF EXISTS] name`.
pub const DropView = struct {
    name: QualifiedName,
    if_exists: bool,
    span: Span,
};

pub const Statement = union(enum) {
    query: Query,
    load: Load,
    /// `CHECKPOINT [name]` (design D11 of checkpoints, D8 of attach).
    checkpoint: Checkpoint,
    attach: Attach,
    detach: Detach,
    set: Set,
    show: SettingName,
    show_list: ShowList,
    describe: Describe,
    reset: SettingName,
    create_table: CreateTable,
    insert: Insert,
    delete: Delete,
    update: Update,
    merge: Merge,
    drop_table: DropTable,
    create_schema: CreateSchema,
    drop_schema: DropSchema,
    create_view: CreateView,
    drop_view: DropView,
    transaction: Transaction,
    copy: Copy,
    prepare: Prepare,
    execute: Execute,
    deallocate: Deallocate,
    create_user: CreateUser,
    alter_user: AlterUser,
    drop_user: DropUser,
    create_role: CreateRole,
    drop_role: DropRole,
    grant: Grant,
    show_grants: ShowGrants,
    kill: Kill,
    alter_table: AlterTable,
    show_create: ShowCreate,
    explain: Explain,
};

/// `EXPLAIN [ANALYZE] statement` or `EXPLAIN (option [value], ...)
/// statement` (design D1 of explain). Any statement parses after it;
/// the session refuses those without a plan.
pub const Explain = struct {
    analyze: bool,
    /// `TIMING`; null when not written (then times are shown).
    timing: ?bool,
    format: Format,
    statement: *const Statement,
    span: Span,

    pub const Format = enum { text, json };
};

/// `ALTER TABLE [IF EXISTS] name action, ...` (change alter-table).
pub const AlterTable = struct {
    name: QualifiedName,
    if_exists: bool,
    /// At least one, applied in order.
    actions: []const AlterAction,
    span: Span,
};

/// One action of `ALTER TABLE`.
pub const AlterAction = union(enum) {
    /// `ADD [COLUMN] [IF NOT EXISTS] column definition`.
    add_column: struct { column: ColumnDef, if_not_exists: bool },
    /// `DROP [COLUMN] [IF EXISTS] name`.
    drop_column: struct { name: Name, if_exists: bool },
    /// `RENAME [COLUMN] name TO name`.
    rename_column: struct { name: Name, to: Name },
    /// `RENAME TO name`.
    rename_table: Name,
    /// `ALTER [COLUMN] name [SET DATA] TYPE type [USING expr]`.
    set_type: struct { name: Name, type_name: TypeName, using: ?*const Expr },
    /// `ALTER [COLUMN] name SET DEFAULT expr`.
    set_default: struct { name: Name, default: *const Expr },
    /// `ALTER [COLUMN] name DROP DEFAULT`.
    drop_default: Name,
    /// `ALTER [COLUMN] name SET NOT NULL`.
    set_not_null: Name,
    /// `ALTER [COLUMN] name DROP NOT NULL`.
    drop_not_null: Name,
    /// `ADD PRIMARY KEY (columns)` or `ADD UNIQUE (columns)`.
    add_key: TableKey,
    /// `DROP CONSTRAINT [IF EXISTS] name`.
    drop_constraint: struct { name: Name, if_exists: bool },
};

/// `SHOW CREATE TABLE name` or `SHOW CREATE VIEW name` (change
/// alter-table).
pub const ShowCreate = struct {
    kind: Kind,
    name: QualifiedName,
    span: Span,

    pub const Kind = enum { table, view };
};

/// `KILL QUERY id` or `KILL SESSION id` (design D5 of sessions-and-kill).
pub const Kill = struct {
    target: Target,
    id: u64,
    span: Span,

    pub const Target = enum { query, session };
};

/// `CREATE USER [IF NOT EXISTS] name [WITH] PASSWORD 'pw'` (design D1 of
/// users-and-sign-in).
pub const CreateUser = struct {
    name: Name,
    /// The string literal's value (quotes removed).
    password: []const u8,
    /// `ADMIN`/`SUPERUSER` (true), `NOADMIN`/`NOSUPERUSER` (false), or
    /// neither (design D5 of privileges-and-roles).
    admin: ?bool = null,
    if_not_exists: bool,
    span: Span,
};

/// `ALTER USER name [WITH] <options>`: at least one of a password and an
/// admin option.
pub const AlterUser = struct {
    name: Name,
    password: ?[]const u8,
    admin: ?bool = null,
    span: Span,
};

/// `CREATE ROLE [IF NOT EXISTS] name` (design D8 of privileges-and-roles).
pub const CreateRole = struct {
    name: Name,
    if_not_exists: bool,
    span: Span,
};

/// `DROP ROLE [IF EXISTS] name`.
pub const DropRole = struct {
    name: Name,
    if_exists: bool,
    span: Span,
};

/// A privilege of `GRANT` and `REVOKE` (design D1 of
/// privileges-and-roles).
pub const Privilege = enum { select, insert, update, delete, create };

/// What `GRANT ... ON` names.
pub const GrantObject = union(enum) {
    /// `[TABLE] name`: a table or a view.
    table: QualifiedName,
    /// `SCHEMA [catalog.]name`.
    schema: struct { catalog: ?Name, name: Name },
    /// `CATALOG name` or `DATABASE name`.
    catalog: Name,
};

/// `GRANT <privileges> ON <objects> TO <grantees>`, `GRANT <roles> TO
/// <grantees>`, and the same with `REVOKE ... FROM` (design D4, D8 of
/// privileges-and-roles).
pub const Grant = struct {
    revoke: bool,
    /// The privileges named; empty for a role grant or `ALL`.
    privileges: []const Privilege = &.{},
    /// `ALL [PRIVILEGES]`.
    all: bool = false,
    /// Empty for a role grant.
    objects: []const GrantObject = &.{},
    /// The roles of a role grant; empty otherwise.
    roles: []const Name = &.{},
    /// Users and roles; the unquoted or quoted name `public` is everyone.
    grantees: []const Name,
    span: Span,
};

/// `SHOW GRANTS [FOR name]` (design D13 of privileges-and-roles).
pub const ShowGrants = struct {
    name: ?Name,
    span: Span,
};

/// `DROP USER [IF EXISTS] name`.
pub const DropUser = struct {
    name: Name,
    if_exists: bool,
    span: Span,
};

/// `PREPARE name [(type, ...)] AS statement` (design D3 of
/// statement-parameters).
pub const Prepare = struct {
    name: Name,
    types: []const TypeName,
    statement: *const Statement,
    /// The prepared statement's text, which the session keeps.
    statement_span: Span,
    /// Its number of parameters: its highest number, or the number of
    /// types when that is larger.
    parameters: u16,
};

/// `EXECUTE name [(value, ...)]`.
pub const Execute = struct {
    name: Name,
    values: []const *const Expr,
};

/// `DEALLOCATE [PREPARE] {name | ALL}`; `name` is null for `ALL`.
pub const Deallocate = struct {
    name: ?Name,
};

/// `COPY { name | (query) } TO 'path' [[WITH] (option, ...)]` (design D1
/// of copy-to). `COPY name` is parsed as the query `SELECT * FROM name`.
pub const Copy = struct {
    query: *const Query,
    /// The target as written (quotes removed).
    path: []const u8,
    path_span: Span,
    options: []const CopyOption,
    span: Span,
};

/// One option of `COPY`: a name and, unless left out, a value.
pub const CopyOption = struct {
    name: Name,
    value: ?OptionValue,
};

pub const OptionValue = struct {
    /// A word or number as written, or a string's text without quotes.
    text: []const u8,
    kind: enum { word, string, number },
    span: Span,
};

/// `BEGIN`, `START TRANSACTION`, `COMMIT`, `END`, `ROLLBACK`, `ABORT` (each
/// with an optional `TRANSACTION`/`WORK`, design D8 of transactions), and
/// the forms that are rejected: transaction options and savepoints.
pub const Transaction = struct {
    kind: Kind,
    /// For `unsupported`: what was named, as the message names it
    /// (`transaction options`, `SAVEPOINT`, ...).
    what: []const u8 = "",

    pub const Kind = enum { begin, commit, rollback, unsupported };
};
