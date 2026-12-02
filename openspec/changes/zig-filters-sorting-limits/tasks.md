## 1. SQL logic tests (first, failing)

- [ ] 1.1 `tests/slt/query-execution/between_and_in.slt`: every scenario of "BETWEEN and IN lists", and "Precedence of BETWEEN and IN" in `comparison_and_null_semantics.slt`
- [ ] 1.2 `tests/slt/query-execution/order_by.slt`: every scenario of "ORDER BY" except the full sort over several batches (unit test 4.3)
- [ ] 1.3 `tests/slt/query-execution/limit_and_offset.slt`: every scenario of "LIMIT and OFFSET" (the syntax-error hint checked in a parser unit test, 2.3)
- [ ] 1.4 `tests/slt/query-execution/select_distinct.slt`: every scenario of "SELECT DISTINCT" except NaN (unit test 5.2)
- [ ] 1.5 `tests/slt/parquet-reader/pruning.slt` and `partition_pruning.slt`: the new scenarios of "Row-group pruning" and "Skipping files by partition value"
- [ ] 1.6 `tests/slt/parquet-reader/limit_stops_reading.slt`: every scenario of "LIMIT stops reading"
- [ ] 1.7 `queries_without_tables.slt`: a record for "Execute SQL queries without tables" with `DISTINCT`, `ORDER BY` and `LIMIT` on a derived table

## 2. Parsing (`src/sql/`)

- [ ] 2.1 AST (design D1): `ast.Query` with `body`, `order_by`, `limit`, `offset`, `limit_all`; `Select.distinct`; `between` and `in_list` expressions; adapt the binder and existing tests to the new `Query` shape (no behavior change)
- [ ] 2.2 `BETWEEN`/`IN` at their precedence level with `NOT` forms; `IN ()` and `SYMMETRIC` syntax errors; unit tests for precedence (`x BETWEEN 1 AND 2 AND y`, `NOT x IN (...)`, `a || b IN (...)`)
- [ ] 2.3 `ORDER BY` items (`ASC`/`DESC`, `NULLS FIRST|LAST`), `LIMIT`/`OFFSET` in either order, `OFFSET ... FETCH FIRST|NEXT [n] ROW|ROWS ONLY`, `SELECT DISTINCT|ALL`; syntax errors for `LIMIT m, n` (hint containing `OFFSET`), `LIMIT n%`, `WITH TIES`, `LIMIT` with `FETCH`, repeated clauses; context keywords still usable as column names (`SELECT 1 AS first, 2 AS rows`); unit tests
- [ ] 2.4 Fuzz seeds for the parser with the new clauses and operators

## 3. Binding (`src/plan/`)

- [ ] 3.1 `BETWEEN` as `>=`/`<=` (design D2); `IN` as `in_list` with one comparison type, `OR`-chain fallback; tests for coercion and literal adaptation
- [ ] 3.2 `ORDER BY` key resolution: ordinal, output name (ambiguity), expression over input columns with aliases as fallback, hidden key columns, non-integer constant error; unit tests
- [ ] 3.3 `DISTINCT` with `ORDER BY`: keys must be outputs or structurally equal select-list expressions
- [ ] 3.4 `LIMIT`/`OFFSET` constant evaluation and conversion, NULL/`ALL`, negative and column errors
- [ ] 3.5 `bound.Query` fields (`distinct`, `order`, `hidden`, `limit`, `offset`)

## 4. Pipeline, sort and limit (`src/exec/`)

- [ ] 4.1 `Sink.push` returns `Flow` (design D3); `VALUES`, scan, stage and session sink honor `stop`; scan stops before the next row group or file; unit test with a counting sink that stops after the first batch, checking that later row groups are not read
- [ ] 4.2 Offset/limit stage: cuts batches with a selection, returns `stop`; `LIMIT 0`
- [ ] 4.3 `sort.zig` (design D4): materialization with string copies, comparator per type with NULL placement and NaN/-0.0 rules, `finish` emitting `batch_size` batches and dropping hidden columns; unit tests: full sort over several batches (more than `batch_size` rows, every type, both directions, NULLS FIRST/LAST), leak check with `std.testing.allocator`
- [ ] 4.4 Top-N heap for `ORDER BY ... LIMIT`, with compaction; unit test that results equal the full sort's first rows, with offset, ties and NULLs
- [ ] 4.5 Wire sort and limit into `runQuery`, including derived tables; `zig build slt -- query-execution` passes 1.2, 1.3

## 5. Distinct and IN (`src/exec/`)

- [ ] 5.1 `hash.zig`: per-type hashing and "not distinct" equality (NULL, NaN, -0.0); unit tests
- [ ] 5.2 `distinct.zig` (design D5): streaming hash set, growth, first row kept; unit tests incl. NaN rows (from a Parquet fixture or a vector built in the test) and more than one batch
- [ ] 5.3 `in_list` in `eval.zig` with three-valued logic; hash-set path for more than 16 constant items; unit tests on both paths
- [ ] 5.4 `prune.zig`: `in_list` with constants (design D6); unit tests; 1.5 passes

## 6. Labels and pending records

- [ ] 6.1 Add `order_by` and `limit` to `SessionEngine.supported` (`src/slt.zig`); remove `onlyif order_by`/`onlyif limit` lines from records that need nothing else; records that also need a missing feature keep their other labels (e.g. add `onlyif types` where `typeof` is missing)
- [ ] 6.2 `zig build slt` passes with no record failing; the runner's report of waiting labels no longer lists `order_by` or `limit`

## 7. Docs

- [ ] 7.1 `AGENTS.md`: engine notes (query level shape with distinct, sort, limit; the stop signal; sort memory), label list
- [ ] 7.2 `README.md`: `ORDER BY`, `LIMIT`, `DISTINCT`, `BETWEEN`, `IN` in the SQL section
- [ ] 7.3 `ROADMAP.md` (when archiving): Z3a done, Z3b next
- [ ] 7.4 Record in `design.md` anything implementation changed

## 8. Verification

- [ ] 8.1 `zig build check` passes
- [ ] 8.2 `openspec validate zig-filters-sorting-limits --strict` passes
