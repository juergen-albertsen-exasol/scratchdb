## Why

Reports list values per group ("the products of each order, comma
separated") and summarize distributions by their median or quartiles
rather than their mean. Today `string_agg`, `percentile_cont`,
`percentile_disc` and `median` do not exist, and an aggregate call cannot
take `ORDER BY`. This is step 6.7.3.

## What Changes

- **`ORDER BY` inside an aggregate call:** `agg(args ORDER BY key [ASC |
  DESC] [NULLS FIRST | LAST], ...)`, as in PostgreSQL and DuckDB
  (tested). It orders the values that `string_agg` concatenates. Other
  built-in aggregates accept it and ignore it, since their result does not
  depend on order (both databases accept it there too). With `DISTINCT`,
  every key must be an argument (PostgreSQL's rule, tested). Not with
  `OVER` (PostgreSQL refuses it there too, tested) and not for extension
  aggregates.
- **`string_agg(value, separator)`** concatenates the non-NULL values with
  the separator between them; NULL without values.
  - The separator must be a constant (DuckDB's rule; PostgreSQL also
    takes one per row). A NULL separator concatenates without one, as in
    PostgreSQL (DuckDB returns NULL; tested).
  - A value of any type but a list is written as its text, as by `CAST`
    to `VARCHAR` (DuckDB, tested); PostgreSQL takes only text and bytea.
  - Also as a window aggregate, where the values come in the window's
    order.
- **`percentile_cont(f) WITHIN GROUP (ORDER BY x)`** interpolates the
  value at fraction `f` of the sorted non-NULL values (numeric `x`,
  `DOUBLE` result); **`percentile_disc(f) WITHIN GROUP (ORDER BY x)`**
  returns the first value whose position reaches `f` (any orderable type,
  `x`'s type). `f` is a constant from 0 to 1 (`execution` error outside;
  PostgreSQL's message, tested), NULL gives NULL. `DESC` mirrors the
  fraction. PostgreSQL and DuckDB give the same results (tested).
- **`median(x)`** is `percentile_cont(0.5) WITHIN GROUP (ORDER BY x)` for
  numeric `x` (DuckDB, tested; PostgreSQL has no `median`).
- The ordered-set aggregates and `median` are not window functions yet
  (`binding` error with `OVER`); PostgreSQL refuses them with `OVER` too,
  DuckDB allows them (tested). Interpolating dates, timestamps and
  intervals in `percentile_cont`/`median` (both databases do) is left
  out.

## Capabilities

### New Capabilities

### Modified Capabilities

- `query-execution`: new requirements "ORDER BY inside aggregate calls",
  "string_agg" and "Percentiles and median" (with their refusals under
  `OVER`).

## Impact

- `src/sql/ast.zig`, `src/sql/parser.zig`: `ORDER BY` inside a call's
  parentheses and `WITHIN GROUP (ORDER BY ...)` after them.
- `src/plan/bound.zig` (`AggregateCall.order_by`, new functions),
  `src/plan/functions.zig`, `src/plan/binder.zig`.
- `src/exec/aggregate.zig` (a concatenation state, and an ordered state
  that keeps each group's rows and sorts them in `finalize`),
  `src/exec/window.zig` (`string_agg` over sliding frames takes the
  per-row path that keeps order).
- New SQL logic tests; no new dependency.
