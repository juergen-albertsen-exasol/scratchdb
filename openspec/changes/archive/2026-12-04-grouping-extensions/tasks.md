## 1. Tests from the spec scenarios

- [x] 1.1 `tests/slt/query-execution/group_by.slt`: add "The empty grouping set over no rows" and the two new cases of "Invalid keys" (query-execution "GROUP BY")
- [x] 1.2 `tests/slt/query-execution/grouping_sets.slt`: "Grouping sets with the empty set", "A key and a grouping element combine by cross product", "Duplicate sets repeat their groups", "Nested sets and expressions over missing keys", "Columns outside every set", "Too many grouping sets", "The words stay names" (query-execution "Grouping sets"); also grouping sets over `testdata/many_rows.parquet` with more groups than a batch, and NULL keys in the data next to subtotal NULLs
- [x] 1.3 `tests/slt/query-execution/rollup_and_cube.slt`: "ROLLUP gives subtotals and a grand total", "CUBE gives every combination", "Composite items and expressions" (query-execution "ROLLUP and CUBE")
- [x] 1.4 `tests/slt/query-execution/grouping_function.slt`: "Subtotals tell their NULL apart", "Several arguments form a bit mask", "grouping() in HAVING, ORDER BY and window functions", "grouping() under a plain GROUP BY", "Misplaced grouping()" (query-execution "grouping()")
- [x] 1.5 `tests/slt/query-execution/aggregate_filter.slt`: "Conditional aggregates over one group", "FILTER per group and with DISTINCT", "FILTER in window functions", "Column names and the word filter", "Invalid FILTER" (query-execution "Aggregate FILTER"); also `FILTER` with grouping sets, and a window aggregate with `FILTER` and `DISTINCT` over a sliding frame
- [x] 1.6 `tests/slt/extensions/aggregate_filter_from_extensions.slt`: "FILTER on aggregates from extensions" (query-execution "Aggregate FILTER"), with `LOAD '__EXTENSION_DIR__/hello.sdbx'`
- [x] 1.7 `tests/slt/query-execution/group_by_all.slt`: "Keys from the select list", "No keys", "Columns only HAVING uses", "GROUP BY ALL stands alone" (query-execution "GROUP BY ALL")
- [x] 1.8 `tests/slt/query-execution/order_by_all.slt`: "All columns from left to right", "VALUES, set operations and grouped queries", "ORDER BY ALL stands alone" (query-execution "ORDER BY ALL")
- [x] 1.9 `tests/slt/query-execution/grouping_extensions_in_subqueries.slt`: "ROLLUP in a LATERAL input", "FILTER in a correlated subquery and in an outer aggregate", "Grouping sets in a scalar subquery and a CTE" (query-execution "Grouping extensions in subqueries")
- [x] 1.10 Port cases without tables (or with `VALUES` tables) from PostgreSQL's `src/test/regress/sql/groupingsets.sql` and the `FILTER` cases of `aggregates.sql` into `tests/slt/query-execution/ported_grouping_sets.slt`. Check each against PostgreSQL 18 and DuckDB 2.0.1 locally, put its source in a comment, and adapt it to the decided deviations (NULLs last for `DESC`)
- [x] 1.11 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing

## 2. Parser

- [x] 2.1 `ast.zig`: `GroupingElement`, `GroupBy` (`none`, `all`, `elements`), `Query.order_all`, and the `filter` of `call` (design D1)
- [x] 2.2 `parser.zig`: grouping elements with the `(`-list rule, `ROLLUP`/`CUBE`/`GROUPING SETS` only before `(`, `GROUP BY ALL` and `ORDER BY ALL` standing alone, and `FILTER (WHERE ...)` before `OVER` (design D1)
- [x] 2.3 Parser unit tests: element trees (nesting, `()`, `(a)`, `(a + b) * 2`, composite lists), the words as column names, the `ALL` errors, `FILTER` placement and spans, `count(*) filter` as an alias. Add the new forms to the parser fuzz seeds

## 3. Binder

- [x] 3.1 `bound.zig`: `Aggregation.sets`, `AggregateFunction.grouping`, `AggregateCall.filter`. Every walker over aggregate arguments also covers the filter (`markColumns`, `decorrelate`'s `mapAll`/`usedParams`/`correlated`/`remap`) (design D2, D3, D5)
- [x] 3.2 `Binder.groupBy`: bind and deduplicate keys, expand the elements into sets (cross product, ROLLUP, CUBE order), apply the 4096 limit before allocating, and leave `sets` empty for a plain `GROUP BY`. `keep_untyped` checks `group_by != .none`. Unit tests of the expansion order and of the limit (design D2)
- [x] 3.3 `grouping()`: bound through `aggregateCall`, with the key check, the "needs GROUP BY" error, the 31-argument limit, and refusal with `OVER`, `FILTER` and `DISTINCT` (design D3)
- [x] 3.4 `FILTER`: bound with `FILTER` as the forbidden clause, must be `BOOLEAN`, counts in `aggregateLevel`, is part of call identity, and is refused on non-aggregates in `Binder.call` and `windowCall`. Window aggregates take the filter as an input and as their last argument (design D5)
- [x] 3.5 `GROUP BY ALL` key selection and the "no keys" case; `ORDER BY ALL` in `orderBy` and in the set-operation and parenthesized-query paths (design D6)

## 4. Execution

- [x] 4.1 `exec/aggregate.zig`: `States.update` drops rows by a trailing filter vector, and `States.init` gives `grouping` no state. Unit tests: filter with `DISTINCT`, with an extension aggregate with `receive_nulls`, and with `combine` (design D3, D5)
- [x] 4.2 `exec/aggregate.zig`: one `SetState` per grouping set, filled on one pass; `finish` emits NULL keys and the `grouping` constants per set; `deinit` destroys every set's states. Unit tests over more groups than `batch_size`, the empty set over no rows, and a `stop` during `finish` (design D4)
- [x] 4.3 `exec/window.zig`: check that `gatherArgs` brings the filter column to every path (whole partition, growing frame, segment tree, `DISTINCT` frames); covered by the window records of 1.5 (design D5)
- [x] 4.4 `plan/decorrelate.zig`: domain keys in every set, the masked left join for levels with an empty set, and per-set mask handling in the executor (design D7)

## 5. Docs

- [x] 5.1 `AGENTS.md` "Engine notes": grouping elements and their parsing, `Aggregation.sets`, `grouping` as a stateless aggregate, `FILTER` as a trailing argument in `States.update`, `GROUP BY ALL`/`ORDER BY ALL` expansion, and the mask per set in decorrelation
- [x] 5.2 `ARCHITECTURE.md`: hash aggregation with one table per grouping set; how a statement runs
- [x] 5.3 `README.md`: grouping sets, `ROLLUP`, `CUBE`, `grouping()`, `FILTER`, `GROUP BY ALL`, `ORDER BY ALL`
- [x] 5.4 `ROADMAP.md`: step 6.4 is `in progress` with a link to this change (done at proposal). Record whatever the implementation changed or revealed (spec corrections, pitfalls) in this change's `design.md`

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate grouping-extensions --strict` passes
