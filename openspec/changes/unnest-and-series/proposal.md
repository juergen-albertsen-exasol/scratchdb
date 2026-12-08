## Why

Step 11.1 made lists ordinary values, but a list cannot yet be taken
apart into rows, and SQL has no way to make a series of numbers or
timestamps. Both are everyday analytics tools (exploding tags, filling
date gaps, test data). Step 11.2 of `ROADMAP.md` adds them; the pending
test records of the `types` label wait on `generate_series`.

## What Changes

- Table functions in `FROM`: `unnest(l1, ..., ln)` (lists side by side,
  padded with NULL), `generate_series(start, stop [, step])` (inclusive)
  and `range(start, stop [, step])` (exclusive) over `BIGINT`,
  `TIMESTAMP` and `TIMESTAMP WITH TIME ZONE` (`DATE` as `TIMESTAMP`;
  timestamps step by an `INTERVAL`); one-argument forms start at 0.
- `WITH ORDINALITY` after a table function adds a row number column.
- Table functions are implicitly `LATERAL`: their arguments may reference
  the `FROM` items before them (`FROM t, unnest(t.tags) AS u(tag)`);
  `LATERAL unnest(l)` is accepted too.
- `unnest(l)` in a select list repeats each row once per element (several
  calls side by side, padded with NULL), after grouping and window
  functions, before `DISTINCT`, `ORDER BY` and `LIMIT`.
- Fix: a `LATERAL` derived table that is the first `FROM` item of a
  subquery and references the outer query failed with an `internal`
  error; it now works like a derived table without `LATERAL`.
- Hash joins return the build rows of a key in their input order, so a
  lateral `unnest` keeps element order.
- The `types` label of the SQL logic tests is supported; its records now
  wait only on `memory_limit`.

SQL surface: table functions `unnest`, `generate_series`, `range`;
`WITH ORDINALITY`; `LATERAL` before a function call; `unnest` in a select
list. No statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirements "Table functions" and "unnest in the
  select list"; "LATERAL derived tables" modified (first item, before a
  function call).

## Non-goals

- `generate_series`/`range` as scalar functions returning lists (DuckDB),
  and the list functions in general (step 11.3).
- `unnest(l, recursive := true)`, `unnest` of structs (step 11.4),
  `max_depth`.
- Set-returning functions other than `unnest` in a select list (PostgreSQL
  allows `generate_series` there).
- `ROWS FROM (...)`, `ARRAY(subquery)`, `generate_series` over decimals or
  doubles.

## Impact

- `src/sql/`: `WITH ORDINALITY` after a function in `FROM`; `LATERAL`
  before a function call.
- `src/plan/`: `bound.Source.generate` (`bound.Generate`) and
  `bound.Query.unnest` (`bound.Unnest`); binder: table functions as
  implicitly lateral levels, select-list `unnest` collected and rewritten;
  decorrelation of both.
- `src/exec/generate.zig` (new file): the table functions and the
  expansion; `pipeline.zig` runs them; `join.zig` keeps build order per key.
- Tests: `tests/slt/query-execution/table_functions.slt`,
  `tests/slt/query-execution/unnest_select_list.slt`, LATERAL records,
  pending `types` records, parser and binder unit tests.
