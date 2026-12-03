## Why

A query cannot name a part of itself or use the result of another query
inside an expression: `WITH` is a syntax error ("WITH statements are not
supported yet"), and `(SELECT ...)`, `IN (SELECT ...)` and `EXISTS` fail
with "subqueries ... are not supported yet". Analytical SQL uses both all
the time: CTEs to structure long queries, subqueries to filter by another
result (`WHERE id IN (SELECT ...)`) or compare with an aggregate (`WHERE
amount > (SELECT avg(amount) ...)`). TPC-H and TPC-DS, the checklists of
steps 9 and 17, need them.

This is roadmap step 4.4a. Step 4.4 was split on 2026-12-03 (decided with
the owner) into 4.4a, which covers CTEs and *uncorrelated* subqueries that
run once, and 4.4b, which covers correlated subqueries, decorrelated into
semi, anti and mark joins.

## What Changes

- **`WITH` (common table expressions), non-recursive:**
  - `WITH name [(c1, ...)] AS [[NOT] MATERIALIZED] (query) [, ...]` before
    any `SELECT` or `VALUES` query: a whole statement, a derived table or a
    subquery.
  - A CTE's name is usable as a table reference after it. A CTE sees the
    CTEs before it; an inner `WITH` hides an outer CTE of the same name.
    Names match case-insensitively. All of this was tested in PostgreSQL 18
    and DuckDB 2.0.1, with identical results.
  - Errors (`binding`): the same name twice in one `WITH`, a reference to a
    later CTE (it is not visible yet), and a column list longer than the
    CTE's columns.
  - `WITH RECURSIVE` is a `syntax` error, "not supported yet" (step 9).
  - Every CTE is bound, so an unused CTE with a binding error fails as in
    PostgreSQL 18 (tested; DuckDB 2.0.1 ignores it). An unused CTE never
    runs.
  - **`MATERIALIZED` hints are honored** (decided with the owner on
    2026-12-03). By default a CTE used once is inlined, and a CTE used more
    than once runs once, with its rows kept and read by every reference, as
    PostgreSQL and DuckDB do by default (documentation). `MATERIALIZED`
    and `NOT MATERIALIZED` override that. Results are the same either way.
- **Scalar subqueries:** `(SELECT ...)` or `(VALUES ...)` as an expression,
  anywhere an expression may stand.
  - It must return one column, otherwise a `binding` error. Its type is
    that column's type.
  - It is NULL when the subquery returns no row.
  - **More than one row is an `execution` error**, whose hint suggests
    `LIMIT 1` or an aggregate (decided with the owner on 2026-12-03). This
    is what PostgreSQL 18 and DuckDB 2.0.1 do (tested), and MySQL and
    Snowflake (documentation). SQLite returns the first row (tested), which
    we rejected.
- **`x [NOT] IN (subquery)`:** compares like `=`, with the standard NULL
  rules. `x NOT IN` a set that contains NULL is never true (PostgreSQL 18
  and DuckDB 2.0.1, tested).
- **`[NOT] EXISTS (subquery)`:** true when the subquery returns a row,
  whatever its columns.
- **Quantified comparisons:** `x op ANY | SOME | ALL (subquery)` for `=`,
  `<>`, `<`, `<=`, `>`, `>=`, with three-valued logic (decided with the
  owner on 2026-12-03). PostgreSQL 18 and DuckDB 2.0.1 give identical
  results (tested). SQLite has no such syntax.
- **Run once, when first needed** (decided with the owner on 2026-12-03):
  each subquery runs at most once per statement, the first time a row
  reaches it. A subquery in a `CASE` branch that no row takes never runs,
  just as `CASE` and `coalesce` already skip other expressions no row
  needs. This deliberately deviates from PostgreSQL 18 and DuckDB 2.0.1,
  which both fail on `SELECT CASE WHEN x > 5 THEN (SELECT CAST(y AS INT)
  FROM (VALUES ('x')) AS u(y)) ELSE 0 END FROM (VALUES (1), (2)) AS t(x)`
  (tested): they evaluate such subqueries before the query.
- **No correlation yet:** a subquery that references a column of the
  query around it fails with a `binding` error, "correlated subqueries are
  not supported yet", naming the column (step 4.4b).

SQL surface: `WITH` before queries; scalar, `IN`, `EXISTS`, `ANY`/`SOME`/
`ALL` subqueries in expressions. No new statements, functions, settings or
system tables. The SLT label `cte` becomes supported. Its one pending
record also needs `window`, so it stays pending.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - Modified: "Execute SQL queries without tables": a query may start with
    `WITH`, and a CTE's name is a table reference.
  - Added:
    - "Common table expressions".
    - "Scalar subqueries".
    - "IN and EXISTS subqueries".
    - "Quantified comparisons".
    - "Uncorrelated subqueries only": the temporary `binding` error for
      outer references, until step 4.4b.

## Non-goals

- Correlated subqueries and their decorrelation into semi, anti and mark
  joins (step 4.4b).
- `WITH RECURSIVE` (step 9), and `WITH` on data-changing statements
  (there are none yet).
- Row-valued subqueries: `(a, b) IN (SELECT x, y ...)` and `(a, b) =
  (SELECT ...)`.
- `ANY`/`ALL` over arrays or lists (`x = ANY(array)`): lists come with
  step 10.
- Pruning Parquet row groups with a subquery's value (`WHERE n > (SELECT
  ...)`). It runs as a filter, without pruning.
- Pushing filters of the outer query into an inlined CTE.

## Impact

- Code:
  - `src/sql/`: `WITH` clauses on queries, and subquery expressions:
    scalar, `IN`, `EXISTS` and quantified. The "not supported yet" errors
    for subqueries and `WITH` go.
  - `src/plan/`: CTE scopes in the binder, bound subquery expressions and
    the plan's list of subqueries and materialized CTEs, and the
    outer-reference error.
  - `src/exec/`: a new `subquery.zig` that runs subqueries lazily and
    caches their results (a value, a flag, or a hashed set with NULL, min
    and max for `IN`, `ANY` and `ALL`), and materialized CTE buffers.
    `eval.zig` evaluates the new nodes; `pipeline.zig` reads CTE buffers as
    a source.
- Tests:
  - New `.slt` files under `tests/slt/query-execution/`.
  - Unit tests for parsing, binding, the set semantics of `IN`/`ANY`/`ALL`
    with NULLs, laziness, and leaks.
  - Parser fuzz seeds.
  - Uncorrelated cases ported from PostgreSQL's regression tests
    (`subselect`, `with`) and DuckDB's `test/sql/subquery` and
    `test/sql/cte`, as `ROADMAP.md` asks of step-4 changes.
- Dependencies: none.
- Docs: `README.md` (SQL section), `AGENTS.md` (engine notes, labels),
  `ROADMAP.md`.
