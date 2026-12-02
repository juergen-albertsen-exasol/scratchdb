## Why

Queries can filter and project, but not sort, page or remove duplicates,
and the two most common list predicates, `BETWEEN` and `IN (...)`, do not
exist. These are the first operators every analytical query reaches for,
and `ORDER BY` is what makes results deterministic for tests and users.
This is roadmap step Z3a, the first of the five sub-steps of Z3 (decided
2026-12-02). It also brings the first pipeline breaker (the sort) and early
termination (`LIMIT`), which the later Z3 steps build on.

## What Changes

- **`BETWEEN`**: `x [NOT] BETWEEN a AND b`, meaning `x >= a AND x <= b`.
  No `SYMMETRIC` (recommended; PostgreSQL has it, DuckDB does not).
- **`IN` lists**: `x [NOT] IN (e1, e2, ...)`, meaning `x = e1 OR x = e2 ...`
  with SQL's NULL semantics. An empty list is a syntax error. (Subqueries
  in `IN` come with Z3d.)
- **Pruning**: `BETWEEN` and `IN` with constants skip Parquet row groups
  and, on partition columns and `filename`, whole files.
- **`ORDER BY`**: keys are output-column ordinals, output-column names, or
  expressions over input columns and select-list aliases (a bare name
  means the output column; inside an expression an input column wins over
  an alias of the same name, as in DuckDB and SQLite); `ASC`/`DESC`, `NULLS
  FIRST`/`NULLS LAST`. **NULLs sort last by default in both directions**
  (DuckDB, ClickHouse; deviates from PostgreSQL for `DESC`). Strings sort by
  code point, as they compare today.
- **`LIMIT`/`OFFSET`**: `LIMIT n`, `LIMIT ALL`, `LIMIT NULL`, `OFFSET m`
  (also without `LIMIT`), and the standard `OFFSET m ROW[S] FETCH
  FIRST|NEXT [n] ROW[S] ONLY`; `n` and `m` are constant expressions
  converted to `BIGINT`; negatives fail. `LIMIT m, n` is a syntax error
  with a hint; no `LIMIT n%`. A `LIMIT` stops reading the source once
  enough rows have passed.
- **`SELECT DISTINCT`** (and `SELECT ALL`): duplicates removed with NULLs
  equal to each other. With `DISTINCT`, `ORDER BY` may only use the
  select list; anything else is a binding error (PostgreSQL; DuckDB
  accepts it and sorts by an arbitrary row's value).
- `ORDER BY`, `LIMIT` and `OFFSET` apply to `SELECT` and `VALUES`, at the
  top level and in derived tables.

SQL surface: the clauses and operators above; no new statements,
functions, settings or system tables. SLT labels `order_by` and `limit`
become supported.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: "Comparison, boolean logic and NULL semantics" (the
  precedence list gains `BETWEEN` and `IN`); "Execute SQL queries without
  tables" (the clauses a `SELECT` consists of). Added: "BETWEEN and IN
  lists", "ORDER BY", "LIMIT and OFFSET", "SELECT DISTINCT".
- `parquet-reader`: "Row-group pruning" and "Skipping files by partition
  value" gain the `BETWEEN` and `IN` forms. Added: "LIMIT stops reading".

## Non-goals

- `IN (subquery)`, `EXISTS` (Z3d); `DISTINCT ON` (Z4b); aggregates and
  `GROUP BY` (Z3b).
- `BETWEEN SYMMETRIC`; `FETCH ... WITH TIES`; `LIMIT n%`; MySQL's `LIMIT
  m, n`.
- Collations (`COLLATE`, case-insensitive or locale order).
- Spilling sorts to disk (Z8); parallel sorting (morsel-driven parallelism
  is a later step).
- Pruning on `NOT BETWEEN` and `NOT IN`.

## Impact

- Code: `src/sql/` (tokens, AST and parser for the new clauses and
  operators), `src/plan/binder.zig` and `bound.zig` (order keys, limit
  values, `IN` lists, `DISTINCT`), `src/exec/pipeline.zig` (sort,
  distinct, limit stages; a stop signal through sinks), new
  `src/exec/sort.zig` and `src/exec/distinct.zig`, `src/exec/eval.zig`
  (`IN` lists), `src/exec/prune.zig` (`IN` and `BETWEEN`),
  `src/exec/scan.zig` (stopping early).
- Tests: new `.slt` files under `tests/slt/query-execution/` and
  `tests/slt/parquet-reader/`, the `onlyif order_by` and `onlyif limit`
  records enabled where nothing else is missing, unit tests for sorting
  across batches and for the stop signal, parser fuzz seeds.
- Dependencies: none.
- Docs: `README.md`, `AGENTS.md` (engine notes, labels), `ROADMAP.md`.
