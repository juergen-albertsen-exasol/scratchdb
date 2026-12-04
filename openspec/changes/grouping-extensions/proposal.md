## Why

Subtotals and grand totals (`ROLLUP`, `CUBE`, `GROUPING SETS`) and
conditional aggregates (`count(*) FILTER (WHERE ...)`) are everyday
analytical SQL, and TPC-DS uses `ROLLUP` in about ten queries (36, 70 and
86 also rank by `grouping()`). Today each of them is a syntax error
or an unknown function. `GROUP BY ALL` and `ORDER BY ALL` were decided on
2026-12-01 as dialect conveniences for this step. This is step 6.4.

## What Changes

- **Grouping sets:** `GROUP BY GROUPING SETS ((a, b), (a), ())`,
  `ROLLUP (a, b)` (the sets `(a, b)`, `(a)`, `()`), `CUBE (a, b)` (every
  subset), the empty set `()`, parenthesized composite items (`ROLLUP ((a,
  b), c)`) and nested `GROUPING SETS`. Several elements in one `GROUP BY`
  combine by cross product (`GROUP BY a, ROLLUP (b)` is the sets `(a, b)`,
  `(a)`). Each set returns its groups; a key that is not in a row's set is
  NULL there. Duplicate sets return their rows again. These rules follow the SQL standard;
  PostgreSQL 18 and DuckDB 2.0.1 return the same results (tested).
- **At most 4096 grouping sets** after expansion. More fails with a
  `binding` error, so `CUBE` takes at most 12 columns. This is PostgreSQL
  18's limit (tested); DuckDB 2.0.1 allows 65535 (tested). Decided
  2026-12-04.
- **`grouping(key, ...)`** returns an `INTEGER` bit mask: for each
  argument, from the most significant bit to the least, 1 when the key is
  not in the row's grouping set. It takes at most 31 arguments, and each
  argument must be a `GROUP BY` key. It is allowed where aggregates are
  allowed, and it returns 0 under a plain `GROUP BY`. The type follows
  PostgreSQL 18 and the SQL standard (tested). DuckDB 2.0.1 returns `BIGINT`
  and ClickHouse `UInt64` (both tested). Decided 2026-12-04.
- **Aggregate `FILTER (WHERE condition)`:** the aggregate sees only the
  rows for which the condition is `true`. It works with `DISTINCT`, with
  extension aggregates, and with aggregate window functions (`sum(x)
  FILTER (WHERE ...) OVER (...)`), as in PostgreSQL 18 and DuckDB 2.0.1
  (tested). The condition must be `BOOLEAN`, as `WHERE` must; DuckDB
  accepts `FILTER (WHERE 1)`, PostgreSQL 18 does not (tested). `FILTER` on
  a function that is no aggregate is a `binding` error.
- **`GROUP BY ALL`:** groups by every select-list item that references a
  column of the query's `FROM` and contains no aggregate, window function
  or `grouping()` (DuckDB's rule, tested). Without such an item the query
  is treated as if it had no `GROUP BY` (DuckDB and ClickHouse, tested).
  `HAVING` and `ORDER BY` see only those keys, so `HAVING y > 0` on a column
  outside the select list is the usual "must appear in GROUP BY" error.
  ClickHouse does the same; DuckDB 2.0.1 groups by `y` as well (both tested).
- **`ORDER BY ALL [ASC | DESC] [NULLS FIRST | LAST]`** sorts by every output
  column from left to right. It works after `SELECT`, `VALUES`, set
  operations and parenthesized queries, as in DuckDB 2.0.1 (tested).
  PostgreSQL 18 rejects both `ALL` forms with a syntax error (tested).
  `GROUP BY ALL` and `ORDER BY ALL` stand alone: `GROUP BY ALL, a` is a
  `syntax` error (DuckDB 2.0.1, tested), and so is PostgreSQL's
  `GROUP BY ALL a`, which in PostgreSQL means "keep duplicate grouping
  sets".
- Grouping sets, `grouping()` and `FILTER` work wherever a grouped query
  does: in derived tables, CTEs, subqueries (correlated ones included),
  `LATERAL` inputs, and under window functions.

SQL surface: the `GROUP BY` forms above, the function `grouping`, the
`FILTER (WHERE ...)` clause of aggregate calls, and `ORDER BY ALL`. No
statements, settings or system tables. No word becomes reserved: `rollup`,
`cube`, `grouping`, `sets` and `filter` stay names everywhere they cannot
start these forms, and `all` was reserved already.

## Non-goals

- `GROUP BY DISTINCT` and `GROUP BY ALL <elements>` (PostgreSQL's
  removal or retention of duplicate grouping sets).
- `grouping_id()` (DuckDB's alias of `grouping`), and `GROUPING SETS` in
  window `PARTITION BY` or `ORDER BY`.
- Computing coarser grouping sets from finer ones: each set is aggregated
  from the input, on the same pass.
- `FILTER` on ordered-set aggregates (`percentile_cont`, step 6.7) and the
  aggregate `ORDER BY` argument clause (`string_agg(x, ',' ORDER BY y)`,
  step 6.7).
- `ORDER BY ALL` inside a window's `OVER (...)` or an aggregate's arguments.
- `PIVOT` (open question in `ROADMAP.md`; `FILTER` covers static pivots).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirements "Grouping sets", "ROLLUP and CUBE",
  "grouping()", "Aggregate FILTER", "GROUP BY ALL", "ORDER BY ALL" and
  "Grouping extensions in subqueries". The requirement "GROUP BY" changes:
  a query with only empty grouping sets returns its row also over no
  input rows.

## Impact

- `src/sql/ast.zig`, `src/sql/parser.zig`: grouping elements (`ROLLUP`,
  `CUBE`, `GROUPING SETS`, `()`, composite lists), `GROUP BY ALL`, `ORDER BY
  ALL`, and the `FILTER` clause of calls.
- `src/plan/bound.zig`, `src/plan/binder.zig`: grouping sets expanded into
  key indexes; a `grouping` aggregate function; a `filter` per aggregate
  call; `GROUP BY ALL` and `ORDER BY ALL` expansion.
- `src/plan/decorrelate.zig`: domain keys in every grouping set; the
  masked left join when a level has an empty grouping set.
- `src/exec/aggregate.zig`: one group table and set of states per grouping
  set, filled on the same pass; `FILTER` rows dropped in `States.update`,
  so `src/exec/window.zig` gets it through the same path.
- Tests: new `.slt` files under `tests/slt/query-execution/`, parser and
  binder unit tests, cases ported from PostgreSQL's `groupingsets.sql`
  and `aggregates.sql` (`FILTER`).
- No dependencies, no new source directories.
