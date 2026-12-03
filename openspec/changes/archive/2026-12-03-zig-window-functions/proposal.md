## Why

Today `SELECT x, sum(x) OVER (ORDER BY x) FROM t` is a syntax error.
Window functions are how analytical SQL says "compared with the other
rows": running totals, ranks within a group, the previous row's value, a
row's share of its group's total. TPC-DS uses them in a dozen of its
queries (ranks, `sum(sum(x)) OVER (...)` over grouped rows), and the
"top n per group" idiom (`row_number() OVER (PARTITION BY ...)` in a
derived table) is everyday SQL.

This is roadmap step 4.5.1, the first half of step 4.5 (split on
2026-12-03). It adds the window operator, the last new operator of step
4. Frames (`ROWS`/`RANGE`/`GROUPS BETWEEN`) and the remaining window
functions follow in step 4.5.2.

## What Changes

- **`OVER (...)` after a function call.** `f(args) OVER ([PARTITION BY
  expr, ...] [ORDER BY key [ASC | DESC] [NULLS FIRST | NULLS LAST], ...])`
  computes `f` for every row over its partition: the rows with the same
  `PARTITION BY` values (NULL equals NULL). `OVER ()` makes all rows one
  partition. The window's `ORDER BY` orders the rows within the
  partition, with the same rules as the query's `ORDER BY`. NULLs come
  last in both directions, as in DuckDB. PostgreSQL puts them first for
  `DESC`.
- **Ranking functions:** `row_number()`, `rank()` and `dense_rank()`, all
  `BIGINT`. Rows with equal `ORDER BY` values are peers. They share a
  `rank` and a `dense_rank`, while `row_number` numbers them in an
  unspecified order.
- **Offset functions:** `lag(x [, offset [, default]])` and `lead(...)`.
  They return `x` from the row `offset` rows before (or after) the current
  row in the partition, or `default` (NULL if not given) where that row
  does not exist. The offset may be any integer expression and is
  evaluated per row. A negative offset looks the other way, and a NULL
  offset gives NULL. The result is typed like `coalesce(x, default)`
  (decided 2026-12-03): `lag(int_col, 1, 1.5)` gives `1.5`, as in
  PostgreSQL. DuckDB gives `2`.
- **Aggregates as window functions.** `count`, `sum`, `avg`, `min`, `max`
  and extension aggregates, also with `DISTINCT`. Without a window
  `ORDER BY`, an aggregate covers the whole partition. With one, it uses
  the default frame: from the partition's first row through the current
  row's last peer, so peers share a value (decided 2026-12-03, as in
  PostgreSQL and DuckDB). `DISTINCT` works over both, as in DuckDB.
  PostgreSQL refuses it (decided 2026-12-03). Result types, NULL rules and
  overflow errors are those of the aggregate functions.
- **Where they may appear.** Window functions are allowed only in the
  select list and the query's `ORDER BY`, and they are evaluated after
  `WHERE`, `GROUP BY` and `HAVING`. So in a grouped query they work over
  the groups: `rank() OVER (ORDER BY sum(x) DESC)` and `sum(sum(x)) OVER
  ()` are allowed. `SELECT DISTINCT`, `ORDER BY` and `LIMIT` apply to the
  rows the window functions computed.
  - Window functions in `WHERE`, `GROUP BY`, `HAVING`, `JOIN` conditions,
    `VALUES`, `LIMIT`/`OFFSET`, an aggregate's argument, or another window
    function (its arguments or its `OVER`) fail with category `binding`,
    as in PostgreSQL and DuckDB (tested).
  - An aggregate with `OVER` is a window function, so it does not make the
    query grouped.
- **Aliases in `OVER`** (decided with the owner on 2026-12-03). A bare
  name in `PARTITION BY` or the window's `ORDER BY` is the input column of
  that name if there is one, and otherwise a select-list alias. This is
  our `GROUP BY` rule, and DuckDB 2.0.1 does the same (tested).
  PostgreSQL 18.7 refuses aliases there. An alias of an expression that
  contains a window function is the "nested" error. An integer in the
  window's `ORDER BY` is a constant, not a position, as in PostgreSQL and
  DuckDB (tested).
- **Subqueries.** Window functions work in derived tables, CTEs and
  subqueries, including correlated subqueries and `LATERAL`. There they
  are computed separately for each outer row. An aggregate with `OVER`
  over only outer columns is a window function of the subquery's own
  level, not an outer aggregate, as in PostgreSQL and DuckDB (tested).
- **BREAKING: `OVER` becomes a reserved word.** It can no longer be a bare alias
  (`SELECT 1 over`), as in PostgreSQL and DuckDB (tested). `AS "over"`
  and quoted names keep working.
- **Not yet supported (step 4.5.2):**
  - A frame clause (`ROWS`, `RANGE`, `GROUPS`), a named window (`OVER w`)
    and the `WINDOW` clause fail with category `syntax` and "not
    supported yet".
  - `first_value`, `last_value`, `nth_value`, `ntile`, `percent_rank` and
    `cume_dist` fail with category `binding` and "not supported yet".
- **Extension aggregates as window functions.** The aggregate ABI states
  that `finalize` must not change a state, as PostgreSQL's `finalfunc`
  must not (decided 2026-12-03). With a window `ORDER BY`, the host calls
  `finalize` after each group of peers.

SQL surface:
- `OVER (...)` after calls of aggregate and window functions.
- The window functions `row_number`, `rank`, `dense_rank`, `lag` and
  `lead`. Their names, and those of the step 4.5.2 window functions,
  become built-in names that extensions cannot register.
- The SLT label `window` becomes supported.
- No new statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - Added:
    - "Window functions": `OVER`, partitions and order, evaluation order,
      aliases, results and errors.
    - "Ranking window functions".
    - "lag and lead".
    - "Aggregate window functions".
    - "Window functions in grouped queries".
    - "Misplaced window functions".
  - Modified: "Grouped queries". An aggregate call with `OVER` does not
    make a query grouped, and window functions over ungrouped columns are
    errors.
- `extensions`:
  - Modified: "Aggregate functions from extensions". Extension aggregates
    work as window functions, and `finalize` must leave the state
    unchanged.

## Non-goals

- Frames (`ROWS`/`RANGE`/`GROUPS BETWEEN ... [EXCLUDE ...]`), named
  windows and the `WINDOW` clause (step 4.5.2).
- `first_value`, `last_value`, `nth_value`, `ntile`, `percent_rank`,
  `cume_dist` (step 4.5.2).
- `IGNORE NULLS` / `RESPECT NULLS` (an open question for step 4.5.2).
- `QUALIFY` and aggregate `FILTER (WHERE ...)` (step 9).
- Window functions from extensions (only extension *aggregates* get
  `OVER`), and a `combine` callback in the aggregate ABI (sliding frames,
  step 4.5.2).
- Spilling: the window operator holds its input in memory (step 12).
- Sharing one sort between a window and the query's `ORDER BY`. Windows
  with the same `PARTITION BY` and `ORDER BY` do share their sort.

## Impact

- Code:
  - `src/sql/`: `OVER (...)` on calls, `OVER` reserved, "not supported
    yet" errors for frames and named windows.
  - `src/plan/`:
    - Window calls are bound to placeholders in the level's list, like
      aggregates, and the clauses that refuse them are enforced.
    - Aliases in `OVER`.
    - Grouped levels rewrite window arguments and keys onto the grouped
      row.
    - Decorrelation adds the domain columns to every window's partition.
    - `bound.Window` in the bound plan.
    - Window names are built-in names.
  - `src/exec/`:
    - A new `window.zig`, the window operator (a breaker after
      aggregation and `HAVING`, before the projection).
    - `aggregate.zig` exposes its per-group states so window aggregates
      reuse them.
    - `pipeline.zig` wires the stage in.
  - `src/extension/`: the `finalize` contract in `abi.zig` and the
    wrapper docs.
- Tests:
  - New `.slt` files under `tests/slt/query-execution/` and
    `tests/slt/extensions/`.
  - `onlyif window` removed from `queries_without_tables.slt`.
  - Unit tests for the binder, the operator and leaks under
    out-of-memory.
  - Parser fuzz seeds with `OVER`.
  - Window cases ported from PostgreSQL's `window.sql` and DuckDB's
    `test/sql/window`.
- Dependencies: none.
- Docs: `README.md` (SQL section), `AGENTS.md` (engine notes, repository
  layout), `ARCHITECTURE.md` (the new operator), `ROADMAP.md`.
