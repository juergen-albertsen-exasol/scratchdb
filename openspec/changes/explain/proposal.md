## Why

Nothing shows how scratchdb runs a statement: which files and row groups
a scan reads, in which order tables are joined and on which keys, where
filters went, which parts ran on several threads, and where the time went.
Join order (step 23) cannot be checked without it, and the testing round
(step 25) needs it to see what a query did. Step 21 of `ROADMAP.md`; its
four decisions of 2026-12-22 are in the "Decided" table there.

## What Changes

- `EXPLAIN <statement>` returns the plan as rows of one `VARCHAR` column
  `plan`: one row per operator, an indented tree (two spaces per level),
  each row `<operator>  <detail>; <detail>; ...`. Operators: the sources
  (Parquet scan with files, row groups after pruning and columns read,
  table scan, `VALUES`, CTEs, set operations, recursive CTEs, table
  functions), hash and nested-loop joins with their keys and conditions,
  and per query level the projection with its filter, aggregation, window,
  `unnest`, `DISTINCT`, sort and limit; subqueries follow as trees of
  their own. A Parquet or table scan that runs on several threads shows
  its threads and morsels.
- Accepted statements: queries, `INSERT` (with `ON CONFLICT`), `UPDATE`,
  `DELETE`, `MERGE`, `CREATE TABLE ... AS` and `COPY ... TO`; a write's
  first row names it and its target. Plain `EXPLAIN` binds the statement
  and never runs or writes anything.
- `EXPLAIN ANALYZE <statement>` runs the statement for real, in its
  transaction (a write writes), and appends to each row what the operator
  did: `[rows: N; time: X ms]` (rows it put out, its own time summed over
  threads) or `[never executed]`, then a last row `total` with the
  statement's rows and time and, when it spilled, the bytes it wrote to
  temporary files.
- PostgreSQL's option list: `EXPLAIN (ANALYZE [bool], TIMING [bool],
  FORMAT TEXT|JSON) <statement>`. `TIMING false` leaves times out;
  `FORMAT JSON` returns one row whose `plan` is a JSON array of the same
  trees.
- Errors: `EXPLAIN` of a statement without a plan (`SET`, `CREATE TABLE`
  without `AS`, `DROP`, `EXPLAIN` itself, ...) is a `binding` error;
  unknown or repeated options and `TIMING` without `ANALYZE` are `syntax`
  errors.

SQL surface: the statement `EXPLAIN` with the options `ANALYZE`, `TIMING`
and `FORMAT`. No settings, functions or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirements "Explaining statements", "Plan
  rows", "Explaining writes", "Explain analyze" and "Explain options".

## Impact

- `src/sql/`: `ast.Explain` and its parsing (`EXPLAIN` leaves the list of
  statements "not supported yet").
- `src/plan/`: names a plan needs for display (Parquet source columns, a
  table's name and columns, a CTE's name) added to `bound`.
- `src/exec/`: `explain.zig` (the plan tree, text and JSON), `profile.zig`
  (counters and the sinks that feed them); hooks in `pipeline.zig`,
  `parallel.zig`, `subquery.zig` and the spill gauge.
- `src/session/`: running `EXPLAIN` in `runInTransaction`; Flight SQL
  sees its rows like `DESCRIBE`'s.
- No new dependency.

Non-goals: estimated rows and costs (step 23, the first step with
estimates); per-operator memory and spilled bytes (the statement's total
only); `EXPLAIN` of `ALTER TABLE` and of statements without a plan; a
system table of past plans or profiles; `FORMAT` values other than
`TEXT` and `JSON`; `VERBOSE` and the other PostgreSQL options.
