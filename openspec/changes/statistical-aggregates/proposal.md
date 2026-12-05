## Why

Spread and all-or-any questions are everyday analytics: "how much do
weekly sales vary per store", "did every order ship". TPC-DS queries 17,
29 and 39 use `stddev_samp`. Today `stddev`, `variance`, `bool_and` and
`bool_or` fail with `function "..." does not exist`. This is step 6.7.2.

## What Changes

- **Sample and population statistics:** `stddev_samp(x)` (also `stddev`),
  `stddev_pop(x)`, `var_samp(x)` (also `variance`) and `var_pop(x)`, as
  aggregates and as window aggregates (every frame, `FILTER`,
  `DISTINCT`).
  - Numeric arguments compute in `DOUBLE` and give `DOUBLE`, as in
    DuckDB 2.0.1 (tested). PostgreSQL 18 gives `NUMERIC` for integer and
    `NUMERIC` arguments (tested).
  - NULLs are skipped. The sample forms need two values (NULL with fewer),
    the population forms one; `var_pop` of one value is 0. Both databases
    agree (tested).
  - A result too large for `DOUBLE` fails with `execution`, as `sum` over
    `DOUBLE` does and as PostgreSQL does (tested); DuckDB returns `inf`.
- **Boolean aggregates:** `bool_and(x)` is true when every non-NULL value
  is true, `bool_or(x)` when any is; NULL without values. Arguments must
  be `BOOLEAN` (category `type` otherwise), as in PostgreSQL and DuckDB
  (tested). PostgreSQL's `every` (the SQL standard's name for `bool_and`)
  is left out: DuckDB 2.0.1 does not have it (tested).

## Capabilities

### New Capabilities

### Modified Capabilities

- `query-execution`: new requirements "Statistical aggregates" and
  "Boolean aggregates".

## Impact

- `src/plan/bound.zig` (`AggregateFunction` members),
  `src/plan/functions.zig` (names), `src/plan/binder.zig` (aliases,
  signatures), `src/exec/aggregate.zig` (a moments state per group with
  `update`, `combine` and `finalize`; `bool_and`/`bool_or` as the minimum
  and maximum of booleans).
- New SQL logic tests; no new dependency.
