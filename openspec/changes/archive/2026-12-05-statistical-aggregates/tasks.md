## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/statistical_aggregates.slt` (query-execution "Statistical aggregates"). Scenarios: "Sample and population statistics", "Few values", "Per group, with DISTINCT and FILTER", "As window aggregates", "Invalid arguments and overflow". Also a sliding frame over more rows than a batch (`testdata/many_rows.parquet`), checked against the same aggregate over the whole partition, and large values with a small spread.
- [x] 1.2 `tests/slt/query-execution/boolean_aggregates.slt` (query-execution "Boolean aggregates"). Scenarios: "All and any", "Over a condition and as a window aggregate", "Not a boolean". Also `DISTINCT`, `FILTER` and a sliding frame.
- [x] 1.3 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Binder

- [x] 2.1 `bound.AggregateFunction` members, `functions.aggregate_names` with the aliases, `builtinAggregate` through a name table (design D3).
- [x] 2.2 `aggregateSignature`: numeric arguments cast to `DOUBLE` for the statistics, `BOOLEAN` for `bool_and`/`bool_or` (D1, D2).

## 3. Execution

- [x] 3.1 `exec/aggregate.zig`: the `moments` state with `update`, `combine` and `finalize` (D1); `bool_and`/`bool_or` on `min_max_int` (D2).
- [x] 3.2 Unit tests: `combine` of moments (in the style of `expectCombine`) and an update/combine agreement test.

## 4. Docs and gate

- [x] 4.1 AGENTS.md engine notes, README aggregate list.
- [x] 4.2 `zig build check`.
