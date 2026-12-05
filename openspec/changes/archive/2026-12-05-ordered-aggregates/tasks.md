## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/order_by_in_aggregates.slt` (query-execution "ORDER BY inside aggregate calls"). Scenarios: "Ordering the values of string_agg", "Ignored by aggregates that do not depend on order", "Invalid ORDER BY inside a call".
- [x] 1.2 `tests/slt/query-execution/string_agg.slt` (query-execution "string_agg"). Scenarios: "Concatenating per group", "Values of other types and a NULL separator", "As a window aggregate", "Invalid string_agg calls". Also `DISTINCT`, `FILTER`, a list value (`type`), more rows than a batch over `testdata/many_rows.parquet`, and a sliding frame with `EXCLUDE CURRENT ROW`.
- [x] 1.3 `tests/slt/query-execution/percentiles_and_median.slt` (query-execution "Percentiles and median"). Scenarios: "Continuous and discrete percentiles", "Per group, with strings and FILTER", "Fractions that are NULL or out of range", "Invalid percentile calls". Also decimals and doubles, a single value, and many groups over `testdata/many_rows.parquet`.
- [x] 1.4 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Parser

- [x] 2.1 `ast` call: `order_by` and `within_group` (design D5); parse both; `within` stays a name.
- [x] 2.2 Parser unit tests (spans, `within` as an alias) and fuzz seeds.

## 3. Binder

- [x] 3.1 `bound.AggregateCall.order_by` and `required`; `same` compares them; new functions `string_agg`, `percentile_cont`, `percentile_disc`, `median` and their names (D1).
- [x] 3.2 `aggregateSignature`: keys bound and appended or dropped (D1); the `DISTINCT` rule; `string_agg` (D2); fractions (D4); `WITHIN GROUP` checks. Refusals in `call` (non-aggregates), `windowCall` (keys, ordered-set aggregates and `median`) and extension aggregates.
- [x] 3.3 Binder unit tests: keys appended or matched to arguments, `required`, `same` with different directions.

## 4. Execution

- [x] 4.1 `exec/aggregate.zig`: `required` in `update`; the `Concat` state (D2) and the `Ordered` state (D3); unit tests for both.
- [x] 4.2 `exec/window.zig`: `string_agg` over sliding frames on the per-row path (D2).

## 5. Docs and gate

- [x] 5.1 AGENTS.md engine notes, README aggregate list.
- [x] 5.2 `zig build check`.
