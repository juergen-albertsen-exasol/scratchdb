## 1. SQL logic tests (first, failing)

- [ ] 1.1 `tests/slt/query-execution/window_functions.slt`: every scenario of "Window functions"
- [ ] 1.2 `tests/slt/query-execution/ranking_window_functions.slt`: every scenario of "Ranking window functions"
- [ ] 1.3 `tests/slt/query-execution/lag_and_lead.slt`: every scenario of "lag and lead"
- [ ] 1.4 `tests/slt/query-execution/aggregate_window_functions.slt`: every scenario of "Aggregate window functions"
- [ ] 1.5 `tests/slt/query-execution/window_functions_in_grouped_queries.slt`: every scenario of "Window functions in grouped queries"
- [ ] 1.6 `tests/slt/query-execution/window_functions_in_subqueries.slt`: every scenario of "Window functions in subqueries"
- [ ] 1.7 `tests/slt/query-execution/misplaced_window_functions.slt`: every scenario of "Misplaced window functions"
- [ ] 1.8 `grouped_queries.slt`: the new scenario "Aggregates with OVER do not group"; the others still pass
- [ ] 1.9 `tests/slt/extensions/aggregate_functions_from_extensions.slt`: the scenarios "Extension aggregates as window functions" and "Extension scalar functions are not window functions"
- [ ] 1.10 `queries_without_tables.slt`: remove `onlyif window` from "CTE with window function"; add `window` to `SessionEngine.supported` (`src/slt.zig`); check that the runner's own unit test (`src/slt/runner.zig`) still uses a label that is not supported, and switch it to another one if it does not

## 2. Parsing (`src/sql/`)

- [ ] 2.1 `ast.Over` and `call.over`; `OVER (` after a call with `PARTITION BY` and `ORDER BY` (the query's order-item parser), the call span covering `OVER (...)`; `over` in `reserved` (design D1); unit tests including spans
- [ ] 2.2 The "not supported yet" syntax errors for `OVER w` and for `ROWS`/`RANGE`/`GROUPS`; unit tests
- [ ] 2.3 Parser fuzz seeds with `OVER`, partitions, order keys and frames

## 3. Binding (`src/plan/`)

- [ ] 3.1 Bound plan additions of design D2 (`Expr.Kind.window`, `WindowFunction`, `WindowCall`, `Window`, `Query.window`); walkers (`sameExpr`, `hasAggregate`, `markColumns`, `eachChild`, `rewrite`) handle `.window`; `eval` returns an `internal` error for a stray `.window`
- [ ] 3.2 `functions.window_names` in `builtin_names`, the step-4.5.2 names in `later_names` with the window message; `Binder.win` with its states and clause names (design D3); the placement errors; unit tests (each clause, inside aggregates, nested)
- [ ] 3.3 Window calls in `call()`: the five functions (argument counts, `lag`/`lead` offset and default typing), aggregates through `aggregateSignature` without collecting and without `aggregateLevel`, the "OVER cannot follow" and "needs an OVER clause" errors; `PARTITION BY`/`ORDER BY` with the alias rule and constants; dedup of identical calls; unit tests over bound plans
- [ ] 3.4 Level assembly (design D4): `grouped()` over window calls, `inputs` and `windowed()`, hidden `ORDER BY` columns, Parquet read flags; unit tests (inputs shared between calls, grouped levels, ungrouped column errors)
- [ ] 3.5 Decorrelation (design D7): domain columns as window inputs and leading partition keys; a unit test of the rewritten plan

## 4. Execution (`src/exec/`)

- [ ] 4.1 Split `aggregate.States` out of `Aggregate` (design D6) with hash aggregation unchanged; `zig build unit` and `zig build slt -- aggregate` still pass
- [ ] 4.2 `exec/window.zig` with its `//!` doc: sink (chunks and refs), specifications, the sort of positions, partition and peer boundaries, output in batches with `stop` (design D5); unit tests over several batches
- [ ] 4.3 `row_number`, `rank`, `dense_rank`, `lag`, `lead` (checked offsets, defaults, NULL offsets); unit tests
- [ ] 4.4 Aggregates over whole partitions and the default frame through `States`, `DISTINCT` included; unit tests, including an extension aggregate whose `finalize` counts its calls (once per peer group) and checks that its states are unchanged
- [ ] 4.5 `pipeline.runQuery`: the two stages and the window between them; the `resources` error past `2^32 - 1` rows
- [ ] 4.6 Leak checks with `std.testing.allocator`: errors in a window argument in a later batch, overflow in a running `sum`, and an out-of-memory loop over a query with partitions, two specifications, `lag` over strings, a `DISTINCT` window aggregate and an extension aggregate
- [ ] 4.7 `src/extension/abi.zig` and `wrapper.zig`: the `finalize` contract (design D8)
- [ ] 4.8 `zig build slt -- query-execution` and `zig build slt -- extensions` pass 1.1–1.10

## 5. Ported tests

- [ ] 5.1 `tests/slt/query-execution/ported_window_functions.slt` (design D10): cases of PostgreSQL's `window.sql` over `VALUES` CTEs and DuckDB's `test/sql/window`, each record with its source; cases needing frames, named windows, other window functions, tables, `UNION` or step-5 types left out
- [ ] 5.2 `zig build slt` passes with no record failing

## 6. Docs

- [ ] 6.1 `AGENTS.md`: "Repository layout" (`exec/` mentions the window operator), engine notes (window placeholders and `Binder.win`, `Window.inputs` and the rewrite, the two stages and `exec/window.zig`, `aggregate.States`, decorrelated windows), the label list (`window` supported)
- [ ] 6.2 `ARCHITECTURE.md`: the window operator in the pipeline diagrams and the module table; step 4.5.1 under "Where the planned parts attach"
- [ ] 6.3 `README.md`: window functions in the SQL section, with the deviations (NULLs last for `DESC`, `DISTINCT` allowed, `lag` default typing, aliases in `OVER`, `over` reserved)
- [ ] 6.4 `ROADMAP.md`: step 4.5.1 in progress when proposing; when archiving, step 4.5.1 done, step 4.5.2 next, the captured part of the "Window functions" decision removed from "Decided" (the 4.5.2 parts stay)
- [ ] 6.5 Record in `design.md` anything implementation changed

## 7. Verification

- [ ] 7.1 `zig build check` passes
- [ ] 7.2 `openspec validate zig-window-functions --strict` passes
