## Context

Step 4.4a of `ROADMAP.md`. Step 4.4 was split on 2026-12-03 (decided with
the owner, see `ROADMAP.md`): 4.4a brings CTEs and subqueries that do not
reference the query around them, and 4.4b brings correlated subqueries,
decorrelated into semi, anti and mark joins.

Today:
- `ast.Query` has no `WITH`. The parser refuses `WITH` as a statement
  ("WITH statements are not supported yet"), and `(SELECT ...)` / `IN
  (SELECT ...)` in expressions ("subqueries ... are not supported yet").
- A bound expression has no way to refer to another query. A table
  reference by name (`ast.TableRef.kind.table`) is always "table does not
  exist".
- Execution creates an `eval.Context` per batch (`pipeline.zig`, the
  aggregate, the join) with no access to anything beyond the batch.

`openspec/reference/query-execution` asks only that result column names
follow the same rules in subqueries and CTEs, which they do once these
are queries like any other. Behavior is specified against PostgreSQL 18.7
and DuckDB 2.0.1, both tested locally on 2026-12-03 (PostgreSQL in a
scratch cluster), and SQLite.

## Goals / Non-Goals

**Goals:**
- Non-recursive `WITH` everywhere a query stands, with the `MATERIALIZED`
  hints honored.
- Scalar, `IN`, `EXISTS` and `ANY`/`SOME`/`ALL` subqueries that run at
  most once per statement, when first needed.
- A clear error for outer references, which step 4.4b replaces with
  decorrelation.

**Non-Goals:** correlated subqueries, `WITH RECURSIVE`, row-valued
subqueries, `ANY` over lists, pruning Parquet row groups with a
subquery's value, pushing outer filters into an inlined CTE.

## Decisions

Dialect decisions, made with the owner on 2026-12-03, one at a time:

1. **Split step 4.4** into 4.4a (this change) and 4.4b (correlated
   subqueries). Rejected: one change for all of 4.4; three sub-steps.
2. **A scalar subquery with more than one row is an `execution` error**,
   with a hint to add `LIMIT 1` or an aggregate. PostgreSQL 18 ("more than
   one row returned by a subquery used as an expression") and DuckDB 2.0.1
   (an error unless `scalar_subquery_error_on_multiple_rows` is off) do
   this (tested), as MySQL and Snowflake do (documentation). Rejected: the
   first row, as SQLite returns (tested), because it hides mistakes. With
   no row the value is NULL everywhere (tested).
3. **Quantified comparisons (`ANY`, `SOME`, `ALL`) are in 4.4a.**
   PostgreSQL 18 and DuckDB 2.0.1 give identical results, including the
   NULL cases (tested: `5 > ANY {1, 9}` true, `5 > ALL {1, 9}` false, `5 >
   ALL {1, NULL}` NULL, `5 < SOME {1, NULL}` NULL, `5 = ALL {}` true, `5 =
   ANY {}` false). SQLite has no such syntax (tested). Rejected: deferring
   them to step 9.
4. **`MATERIALIZED` hints are accepted and honored.** PostgreSQL 18,
   DuckDB 2.0.1 and SQLite accept both forms (tested). By default a CTE
   used once is inlined and one used more than once runs once, as
   PostgreSQL and DuckDB do by default (documentation). Rejected: parsing
   the hints but always inlining; refusing them.
5. **Subqueries run when first needed**: at most once per statement, when
   the first row reaches them, so a `CASE` branch that no row takes never
   runs its subquery. This is consistent with how `CASE` and `coalesce`
   already skip work for rows that do not reach a branch. PostgreSQL 18 and
   DuckDB 2.0.1 fail on `SELECT CASE WHEN x > 5 THEN (SELECT CAST(y AS INT)
   FROM (VALUES ('x')) AS u(y)) ELSE 0 END FROM (VALUES (1), (2)) AS t(x)`
   (tested). PostgreSQL simplifies constant subqueries while planning, and
   DuckDB plans every uncorrelated subquery as a join that always runs.
   Rejected: running every subquery before the query.

Decided without a separate question, because the compared databases
agree:

6. **CTE names** (PostgreSQL 18 and DuckDB 2.0.1, tested): the same name
   twice in one `WITH` is an error; a CTE sees only the CTEs before it; an
   inner `WITH` hides an outer CTE; names match case-insensitively; a CTE
   may be referenced several times.
7. **Unused CTEs are bound, but not run.** PostgreSQL 18 reports a binding
   error in an unused CTE (tested); DuckDB 2.0.1 ignores the CTE. We follow
   PostgreSQL, as `openspec/config.yaml` asks where engines differ.
8. **`NOT IN` with a NULL in the set is never true**, as the standard,
   PostgreSQL 18 and DuckDB 2.0.1 say (tested). It is a famous trap, but
   changing three-valued logic is not ease of use.
9. **A subquery's columns** must be exactly one for scalar, `IN` and
   quantified forms. PostgreSQL ("subquery has too many columns") and
   DuckDB ("Subquery returns 2 columns - expected 1") both refuse more
   (tested). We use category `binding`.

### D1. Syntax tree and parser

```zig
pub const Cte = struct {
    name: Name,
    columns: []const Name,
    /// `MATERIALIZED` (true), `NOT MATERIALIZED` (false), or not written.
    materialized: ?bool,
    query: *const Query,
    span: Span,
};
// ast.Query gains:
with: []const Cte = &.{},
// ast.Expr.Kind gains:
subquery: *const Query,                    // (SELECT ...) as a value
exists: *const Query,
in_subquery: struct { operand: *const Expr, query: *const Query, negated: bool },
quantified: struct { operand: *const Expr, op: BinaryOp, all: bool, query: *const Query },
```

- `query()` reads an optional `WITH` first. `WITH RECURSIVE` is a
  `syntax` error, "WITH RECURSIVE is not supported yet"; `with` leaves the
  "not supported yet" statement list.
- In expressions, `(` followed by `SELECT`, `VALUES` or `WITH` is a
  scalar subquery. `EXISTS (` starts an `exists`, and `IN (` followed by
  one of those words an `in_subquery`.
- After a comparison operator, `ANY`, `SOME` or `ALL` followed by `(` is
  a quantified comparison. Anything but a query inside the parentheses is
  a `syntax` error ("ANY needs a subquery in parentheses"). `ANY` and
  `SOME` stay unreserved, so they remain usable as column names.
- In `FROM`, `(` followed by `WITH` is a derived table, like `(SELECT`.

### D2. Bound plan

```zig
pub const Subquery = struct {
    kind: union(enum) {
        scalar,
        exists,
        /// `IN`, `= ANY` (negated: `NOT IN`, `<> ALL`).
        in: struct { negated: bool },
        /// The other quantified comparisons.
        quantified: struct { op: CompareOp, all: bool },
    },
    /// For `in` and `quantified`: one column, already of the comparison type.
    query: *const Query,
    span: Span,
};
// bound.Expr.Kind gains:
subquery: struct { index: u32, operand: ?*const Expr },

pub const Cte = struct {
    query: *const Query,
    /// Index into the statement's CTE buffers.
    slot: u32,
    /// Run once and keep the rows (else run for each reference).
    materialize: bool,
};
// bound.Source gains:
cte: *const Cte,
// bound.Plan gains:
subqueries: []const Subquery,
ctes: u32, // number of CTE slots
```

- All subqueries of a statement, nested ones included, are in one list
  of the plan. `index` points into it.
- `x = ANY` binds as `in`, and `x <> ALL` as negated `in`, so their
  semantics are those of `IN` by construction.
- For `in` and `quantified`, the binder compares the operand with the
  subquery's column as `compare` would (`=` type rules and casts, and
  the same `type` errors). It wraps the subquery in a level that casts
  the column to the comparison type, so execution compares values of one
  type.
- The expression walkers handle the new node: `sameExpr`, `grouped`,
  `hasAggregate`, `markColumns`, and `joins.zig`'s `eachChild`/`rewrite`
  only see its `operand`. Without an operand the node references no
  column, so it is constant for pushdown and `GROUP BY` rewriting. The
  pruner does not know the node and never skips on it.

### D3. Binding CTEs and subqueries

- `Binder.ctes` is a stack of entries `{ name, columns, bound: *bound.Cte,
  uses, hint }`. For a query with `WITH`, each CTE is bound in order,
  while only the entries before it are visible, then pushed. The body and
  the CTEs after it are bound with the stack as it is then; the stack is
  popped back when the query is done.
- Errors:
  - A duplicate name in one `WITH` is a `binding` error.
  - A name that is a later CTE of the same `WITH` gets "table "b" does
    not exist", with the hint that a CTE can use only the CTEs before it.
- A table reference by name looks the stack up top-down
  (case-insensitively). A match becomes a `.cte` source with the CTE's
  columns (renamed by its column list, then by the reference's). The
  default alias is the CTE's name. `uses` is counted.
- When the query's binding ends, each CTE's `materialize` is set: the
  hint if one was written, otherwise `uses > 1`. A CTE with no use is
  bound (decision 7) but never runs.
- A subquery binds as a query of its own: `select()` saves and restores
  the binder state it touches (`agg`, `from_aliases`, `outer`,
  `join_condition`). It is appended to the plan's list.
- Outer references: while a subquery is bound, the scopes of the queries
  around it are on `Binder.outer_scopes`. They are consulted only when a
  name is not found. A match there is the `binding` error "correlated
  subqueries are not supported yet: o.x refers to a column of the query
  around the subquery". This is the point where step 4.4b will decorrelate
  instead.

### D4. Execution: `exec/subquery.zig`

- A per-statement `Runner`, created by `pipeline.run` and freed when the
  statement ends (also after errors), holds one result slot per subquery
  and one buffer per materialized CTE. Both are filled lazily, from the
  allocator given to `run` (the session's accounting allocator).
- `eval.Context` gains `subqueries: ?Access`, a pointer and a function
  that returns the result of subquery `i`, running it if needed. Every
  place that builds a `Context` (the stage, the aggregate, the join,
  `countValue`, `pushValues`) passes it on. `eval` cannot import the
  pipeline, so this is a function pointer rather than an import.
- `eval` of a subquery node:
  - With `rows.count == 0` it returns an empty or constant vector without
    asking for the result (decision 5). `CASE` and `coalesce` already
    evaluate a branch only on the rows that reach it.
  - Scalar: a constant vector of the value.
  - `exists`: a constant boolean.
  - `in` / `quantified`: the operand is evaluated, then each row is
    decided against the set (below).
- Running a subquery is `runQuery` over its plan into a collecting sink.
  This is a nested pipeline inside the outer one's push, with its own
  stages, so nothing is shared but the runner.
  - Scalar: the sink keeps the first row's value (strings copied) and
    stops at a second row: the `execution` error (decision 2).
  - `exists`: stops at the first row.
  - `in` / `quantified`: every row.
- A set result is a `hash.GroupTable` over the one column (non-NULL values
  only), plus whether any row was NULL, the row count, and the minimum and
  maximum non-NULL values (order of `sort.orderAt`, which is that of
  `<`).
- Per operand value `x` (`v` ranges over the set), with `empty` meaning
  no row:

| Form | Result |
|---|---|
| `IN` | `empty` → false; `x` NULL → NULL; `x` in the table → true; NULL row → NULL; else false |
| `NOT IN` | negation of `IN` (NULL stays NULL) |
| `< ANY`, `<= ANY` | `empty` → false; `x` NULL → NULL; `x op max` → true; NULL row → NULL; else false |
| `> ANY`, `>= ANY` | as above with `min` |
| `< ALL`, `<= ALL` | `empty` → true; `x` NULL → NULL; not `x op min` → false; NULL row → NULL; else true |
| `> ALL`, `>= ALL` | as above with `max` |
| `= ALL` | `empty` → true; `x` NULL → NULL; 2+ distinct values, or 1 not equal to `x` → false; NULL row (or only NULLs) → NULL; else true |
| `<> ANY` | `empty` → false; `x` NULL → NULL; 2+ distinct values, or 1 not equal to `x` → true; NULL row (or only NULLs) → NULL; else false |

- Materialized CTEs: a `.cte` source that is not materialized runs
  `runQuery(cte.query)` at each reference. A materialized one fills its
  buffer on first use: each batch is copied with `sort.copyRows` into
  chunks of at most `batch_size` rows. It then pushes the chunks,
  honoring `stop`. The fill itself ignores `stop` and always runs to the
  end, because another reference may need every row.

Memory:
- Results and buffers live in the runner, accounted as above and freed
  with it.
- A scalar result is one value; `exists` one flag.
- A set is O(distinct values). A CTE buffer is O(its rows).

Complexity:
- `IN` and `= ANY`: build O(m), then O(1) expected per probe row.
- `<`/`>` forms: O(1) per row after the run.
- Each subquery and each materialized CTE runs at most once per
  statement, however many batches and references reach it.

Rejected:
- Rewriting uncorrelated `IN`/`EXISTS` into semi and anti joins now. That
  is step 4.4b's machinery, and the set probe is as fast for uncorrelated
  subqueries.
- Running every subquery before the query (decision 5).
- Inlining every CTE: a CTE used several times would run several times.

### D5. Errors

| Case | Category | Message fragment |
|---|---|---|
| same CTE name twice in one `WITH` | binding | the name, `more than once` |
| reference to a later CTE | binding | the name (hint: only earlier CTEs) |
| CTE column list too long | binding | the reference's alias (as for derived tables) |
| `WITH RECURSIVE` | syntax | `RECURSIVE` |
| scalar, `IN` or quantified subquery with 2+ columns | binding | `one column` |
| scalar subquery returns 2+ rows | execution | `more than one row`, hint `LIMIT 1` |
| `IN`/quantified operand and column not comparable | type | both type names (as `=`) |
| `ANY`/`ALL` without a subquery | syntax | `ANY` or `ALL` |
| outer reference | binding | `correlated`, the column as written |

### D6. Ported tests

`ROADMAP.md` asks step-4 changes to port cases from PostgreSQL's
regression tests and DuckDB's `test/sql`. This change ports, into
`tests/slt/query-execution/ported_subqueries.slt`:
- the uncorrelated cases of PostgreSQL's `subselect.sql` and `with.sql`
  (`REL_18_STABLE`);
- DuckDB's `test/sql/subquery/scalar` and `test/sql/cte` (`v2.0.1`)
  that need no stored table, or whose tables are small enough to write as
  `VALUES`.

Each record notes its source file. Expected results come from those
files (or from running the source database, where a file has none).
Cases that need tables (step 6) or correlation (step 4.4b) are left out.

### D7. What implementation added or changed

- **Identical subqueries are one** (not in the plan above). A subquery with
  the same text, kind, column type and CTEs in scope as an earlier one
  reuses its entry in `Plan.subqueries` (`Binder.addSubquery`, key
  `SubqueryKey`). Uncorrelated subqueries depend on nothing else, so the
  result is the same; the gain is that `SELECT x % (SELECT 2) ... GROUP BY
  x % (SELECT 2)` matches the key (`sameExpr` compares indexes), as in
  PostgreSQL, and the subquery runs once.
- **`ANY` and `SOME` are quantifiers only before `(`**; `ALL` (reserved)
  always is. So `x < some` compares with a column `some`, and `x = ANY 1`
  stays a syntax error at `1`.
- **Execution plumbing:** `pipeline.Exec` (allocator, environment, text,
  diagnostic, runner) replaces the parameters that `runQuery` and its
  helpers passed one by one, and `Exec.context` builds every
  `eval.Context`. The result types (`SubqueryResult`, `SubquerySet`) and
  the access (`Subqueries`: the plan's list, a context and a function)
  live in `eval.zig`, which applies the table of D4 in `eval.decide`;
  `exec/subquery.zig` holds the `Runner` and its collectors.
  `Aggregate.init` and `Join.init` take the access.
- **`AND` evaluates both sides** for every row that reaches it, so in
  `WHERE x > 1 AND x IN (SELECT ...)` the subquery runs when a row
  reaches the filter, even if `x > 1` is false for it. "Only when a row
  needs it" means a row reaching the expression, as for `CASE` branches.
- **CTE buffers** keep each pushed batch as one chunk (at most
  `batch_size` rows; small batches stay small) rather than repacking.
- **A CTE reference's default alias** is the name as written in the
  reference, and `defaultAlias` now returns a table name, so `FROM t, t`
  is the "used more than once in FROM" error.
- **Lateral rebinding** (design D6 of zig-joins) binds a comma item twice;
  a CTE referenced in it is then counted twice, which can only turn
  inlining into materialization (results are the same).
- **A pre-existing double free in `Aggregate.init`** (when `grow(1)` of a
  keyless aggregation ran out of memory, `errdefer a.deinit()` and the
  outer `errdefer`s both freed `states` and `key_types`) surfaced in the
  out-of-memory test of task 4.4 and is fixed.
- **Messages:** "common table expression "t" is defined more than once in
  WITH"; "table "b" does not exist" with the hint that a CTE can use only
  those before it; "a scalar subquery must return one column, not 2";
  "more than one row returned by the subquery (...), which is used as a
  value" with the hint "add LIMIT 1, or use an aggregate such as max(...)
  to get one value"; "correlated subqueries are not supported yet: o.x
  refers to a column of the query around the subquery" with the hint
  "rewrite the subquery as a join"; "ANY needs a subquery in parentheses,
  e.g. x = ANY (SELECT ...)".
- **Ported tests** (D6): 76 records in `ported_subqueries.slt`. PostgreSQL's
  `with.sql` is almost all recursive or `UNION`; few of its cases apply.
  DuckDB's `lazy_cte_bind.test` is ported as an expected error, the
  deliberate difference of decision 7.

## Risks / Trade-offs

- [Lazy runs inside a push] A subquery's pipeline runs inside the outer
  pipeline's push → its memory adds to the outer's at that moment. It is
  bounded by the subquery's own operators and accounted like any other
  memory.
- [A materialized CTE under `LIMIT` runs to the end] It costs time when
  only a few rows are needed. Without the hint, a CTE used once is inlined
  and stops early.
- [Runtime errors depend on laziness] (decision 5) A query that fails in
  PostgreSQL may succeed here. The spec states it, and the scenario "A
  subquery runs only when a row needs it" pins it.

## Migration Plan

None: new SQL only. The "not supported yet" errors for `WITH` and
subqueries turn into working queries.

## Open Questions

None.
