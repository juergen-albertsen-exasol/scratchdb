## Why

A subquery cannot use a value of the row it is evaluated for: `WHERE
EXISTS (SELECT 1 FROM orders o WHERE o.customer = c.id)` fails with
"correlated subqueries are not supported yet". Correlated subqueries are
how analytical SQL says "per row": the latest order per customer, rows
above their group's average, customers without orders. TPC-H needs them
in 6 of its 22 queries (Q2, Q4, Q17, Q20, Q21, Q22), and TPC-DS in many
more. `LATERAL` derived tables are the same idea in
`FROM`.

This is roadmap step 4.4.2, the second half of step 4.4 (split on
2026-12-03). The roadmap fixes the approach: correlated subqueries are
decorrelated into joins, as DuckDB and HyPer/Umbra do, rather than run
again per row.

## What Changes

- **Correlated subqueries.** A scalar, `IN`, `EXISTS` or `ANY`/`SOME`/`ALL`
  subquery may reference columns of the queries around it: in any clause,
  across any number of levels, also from a CTE body or derived table
  inside the subquery. The result for a row is the subquery's result with
  those columns replaced by the row's values. NULL rules, the "more than
  one row" error and the "one column" rule stay as they are for
  uncorrelated subqueries. A `count(*)` over no matching rows is `0`, not
  NULL (the "count bug"). PostgreSQL 18.7 and DuckDB 2.0.1 agree on all of
  this (tested).
- **Decorrelated, for the rows that reach the subquery** (decided with
  the owner on 2026-12-03). The subquery is rewritten into joins and
  aggregations over the distinct outer values. It is never re-run per
  row. It is evaluated only for the outer values of the rows that reach
  it, as 4.4.1 decided for uncorrelated subqueries. So `CASE WHEN x <> 'a'
  THEN (SELECT CAST(o.x AS INT)) END` over `'a'` and `'2'` returns NULL
  and `2`, as in PostgreSQL 18.7. DuckDB 2.0.1 fails there (tested),
  because it decorrelates over all outer values first. Equality
  correlation (`WHERE i.k = o.x`) reads the inner side once per statement.
  Other correlation is evaluated once per batch of outer rows.
- **Outer aggregates** (decided with the owner on 2026-12-03). An
  aggregate in a subquery whose arguments reference only columns of an
  outer query belongs to that outer query, as the standard, PostgreSQL
  18.7 and DuckDB 2.0.1 say (tested). So `SELECT (SELECT sum(o.x)) FROM
  (VALUES (10), (20)) AS o(x)` returns one row, `30`.
- **Grouped outer queries.** In a grouped query, a subquery may reference
  the outer query's `GROUP BY` keys and its aggregates, nothing else. An
  ungrouped column is a `binding` error, as in PostgreSQL ("subquery uses
  ungrouped column") and DuckDB (tested).
- **`LATERAL` derived tables** (decided with the owner on 2026-12-03).
  `LATERAL (query) [AS] alias` in `FROM` may reference the `FROM` items
  before it: after a comma, in `[INNER] JOIN`, `CROSS JOIN` and `LEFT
  JOIN`. The keyword is required, as in PostgreSQL, MySQL 8 and Snowflake.
  DuckDB also accepts it without the keyword. A derived table without
  `LATERAL` that references an earlier item fails with category
  `binding`, with a hint to add `LATERAL`. A `LATERAL` derived table that
  is the right side of a `RIGHT` or `FULL` join may reference nothing: a
  `binding` error. PostgreSQL 18.7 and DuckDB 2.0.1 also refuse references
  to that join's left side (tested), but accept references to items before
  a comma. We refuse those too, as "Comma joins" already does for the
  conditions of `RIGHT` and `FULL` joins.
- **No outer references in `LIMIT`/`OFFSET`** (decided with the owner on
  2026-12-03). `LIMIT o.x` inside a subquery fails with category
  `binding`, as in DuckDB 2.0.1 (tested). PostgreSQL 18.7 accepts it.
  `ORDER BY ... LIMIT 1` with a constant limit works per outer row.
- **Removed:** the "correlated subqueries are not supported yet" error.

SQL surface: outer references in subqueries; `LATERAL` before a derived
table in `FROM`. `LATERAL` is a keyword only at the start of a `FROM`
item before `(`, so names called `lateral` keep working (in PostgreSQL
and DuckDB it is reserved). No new statements, functions, settings or system
tables, and no SLT label.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - Modified: "Scalar subqueries". The run-once rule now covers
    uncorrelated subqueries only. Correlated ones are evaluated for the
    outer values of the rows that reach them.
  - Added:
    - "Correlated subqueries".
    - "Outer aggregates".
    - "LATERAL derived tables".
  - Removed: "Uncorrelated subqueries only".

## Non-goals

- Outer references in `LIMIT`/`OFFSET` (refused, see above).
- `LATERAL` before anything but a parenthesized query (`LATERAL
  read_parquet(...)`, table functions): that is a `syntax` error.
- Implicit `LATERAL` (DuckDB's behavior without the keyword).
- Row-valued subqueries (`(a, b) IN (SELECT ...)`), as in 4.4.1.
- `WITH RECURSIVE` (step 9).
- Window functions (step 4.5). Per-outer-row `ORDER BY ... LIMIT` is
  done by this change's own per-group limit, not by `row_number()`.
- Pruning Parquet row groups with correlated values.

## Impact

- Code:
  - `src/sql/`: the `LATERAL` keyword on derived tables.
  - `src/plan/`:
    - Outer references become parameters of the subquery that needs
      them, passed level by level.
    - Outer aggregates move to their level.
    - A new `decorrelate.zig` rewrites a correlated subquery or `LATERAL`
      input over a domain of outer values.
    - Bound plans gain the domain source, null-safe join keys, a build
      side kept across runs, a group mask for aggregations and a
      per-group limit.
  - `src/exec/`:
    - The subquery runner caches results per parameter tuple and runs
      the decorrelated plan for the new tuples of each batch.
    - A dependent join for `LATERAL`.
    - Joins can keep their build side across runs and compare keys
      null-safely.
    - Aggregations can mask rows.
    - Sort and limit work per group.
- Tests:
  - New `.slt` files under `tests/slt/query-execution/`.
  - The records that expected the "correlated" error change.
  - Unit tests for binding parameters, decorrelation and leaks.
  - Parser fuzz seeds for `LATERAL`.
  - Correlated cases ported from PostgreSQL's regression tests
    (`subselect`, `join` for `LATERAL`) and DuckDB's `test/sql/subquery`,
    as `ROADMAP.md` asks of step-4 changes.
- Dependencies: none.
- Docs: `README.md` (SQL section), `AGENTS.md` (engine notes), `ROADMAP.md`.
