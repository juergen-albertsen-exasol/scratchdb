## 1. SQL logic tests (first, failing)

- [x] 1.1 `tests/slt/query-execution/aggregate_functions.slt`: every scenario of "Aggregate functions"
- [x] 1.2 `tests/slt/query-execution/group_by.slt`: every scenario of "GROUP BY"
- [x] 1.3 `tests/slt/query-execution/having.slt`: every scenario of "HAVING"
- [x] 1.4 `tests/slt/query-execution/grouped_queries.slt`: every scenario of "Grouped queries"
- [x] 1.5 `queries_without_tables.slt`: the scenario "All clauses together"
- [x] 1.6 `tests/slt/extensions/aggregate_functions_from_extensions.slt`: every scenario of "Aggregate functions from extensions" (with `__EXTENSION_DIR__`)

## 2. Parsing (`src/sql/`)

- [x] 2.1 `ast.Select` gains `group_by` and `having`; `ast.call` gains `distinct` and `all` (design D7); adapt the binder and existing tests (no behavior change yet)
- [x] 2.2 Parse `GROUP BY expr, ...` and `HAVING expr` after `WHERE`, and `DISTINCT`/`ALL` before the first argument of a call; `count(DISTINCT *)` and `count(ALL *)` are syntax errors; remove the "GROUP is not supported yet" error; unit tests, including repeated and misplaced clauses
- [x] 2.3 Parser fuzz seeds with the new clauses

## 3. Binding (`src/plan/`)

- [x] 3.1 `bound.zig`: `Aggregation`, `AggregateCall`, `Query.aggregation` and `Query.having`, and the placeholder kind `aggregate` (design D1)
- [x] 3.2 Aggregate calls: argument checks and result types (decisions 1, 2, 7, 8), `DISTINCT`/`ALL`, deduplication of identical calls, nesting error; aggregates forbidden in `WHERE`, `VALUES`, `LIMIT`/`OFFSET` and `GROUP BY`; `DISTINCT` in scalar calls (decision 9); unit tests for every result type and error message
- [x] 3.3 `GROUP BY` key resolution (design D2 step 2): positions, bare names (input column first, then alias), expressions without aliases (hint for an alias inside an expression); unit tests
- [x] 3.4 `HAVING` binding with aliases (input column first) and a `BOOLEAN` check
- [x] 3.5 Grouped detection and the rewrite onto the grouped row (D2 steps 4–5), with the ungrouped-column error; `ORDER BY` with aggregates, hidden keys and `DISTINCT` after the rewrite; Parquet `read` marking from keys and arguments; unit tests over the bound plans

## 4. Hash aggregation (`src/exec/`)

- [x] 4.1 Shared `GroupTable` (design D4), used by `distinct.zig`; the existing distinct tests still pass
- [x] 4.2 `aggregate.zig`: group ids per batch, the no-key path, key chunks with string copies, output batches from `finish`; unit tests with more groups than `batch_size`, string keys across batches, and a leak check with `std.testing.allocator`
- [x] 4.3 Built-in kernels per the state table in D4: `count`, `sum` (checked `i64`, `i128` with the 10^38 bound, `f64` with the infinity check), `avg`, `min`/`max` for numbers, `BOOLEAN` and `VARCHAR` (buffer reuse); unit tests for overflow at the boundaries, NaN, -0.0 and empty groups
- [x] 4.4 `DISTINCT` aggregates with a per-aggregate `GroupTable` on (group id, argument); unit test
- [x] 4.5 Pipeline (design D3): pre-stage and post-stage, `HAVING` selection, `finish` ordering with sort, distinct and limit, and a `stop` during `finish`; derived tables; `zig build slt -- query-execution` passes 1.1–1.5

## 5. Extension aggregates

- [x] 5.1 `abi.zig`: `AggregateFns` (with `flags`) and `HostApi.register_aggregate` (design D6); `functions.ExternalFunction` gains a scalar or aggregate kind; registration validation (formats, non-null callbacks, alignment, size, unknown flags, name conflicts) with unit tests
- [x] 5.2 `session/extensions.zig`: the host side of `register_aggregate`; `exec/external.zig`: `update` per batch with a state pointer per row, NULL rows dropped before `update` unless `receive_nulls`, `finalize` per output batch, `destroy` on every path (success, `update` error, `finalize` error, out of memory)
- [x] 5.3 `wrapper.zig`: `Loader.aggregate` with a comptime `State` and typed `update`/`finalize`/`deinit` and `receive_nulls`; unit tests of the C shims
- [x] 5.4 `tests/extensions/hello.zig`: `longest` (owned copy of the best string, `deinit` frees it, error for an empty string) and `null_count` (`receive_nulls`); a unit test that loads it with `std.testing.allocator` and checks for leaks after success and after an error; 1.6 passes

## 6. Labels and pending records

- [x] 6.1 Add `aggregates` to `SessionEngine.supported` (`src/slt.zig`); remove `onlyif aggregates` from records that need nothing else (`comparison_and_null_semantics.slt`, `result_column_names.slt`, `parquet-reader/read_parquet.slt`); records that also need a missing feature keep their other labels
- [x] 6.2 `zig build slt` passes with no record failing; the runner's report of waiting labels no longer lists `aggregates`

## 7. Docs

- [x] 7.1 `AGENTS.md`: engine notes (the grouped query level, the binder's rewrite, hash aggregation memory, extension aggregates in the `LOAD` note), label list
- [x] 7.2 `README.md`: `GROUP BY`, `HAVING` and aggregate functions in the SQL section; extension aggregates where extensions are described
- [ ] 7.3 `ROADMAP.md`: step 4.2 in progress when proposing; when archiving, step 4.2 done and step 4.3 next
- [x] 7.4 Record in `design.md` anything implementation changed

## 8. Verification

- [x] 8.1 `zig build check` passes
- [x] 8.2 `openspec validate zig-aggregation --strict` passes
