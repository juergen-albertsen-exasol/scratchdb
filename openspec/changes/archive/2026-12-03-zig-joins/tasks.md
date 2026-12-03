## 1. SQL logic tests (first, failing)

- [x] 1.1 `tests/slt/query-execution/joins.slt`: every scenario of "Joins"
- [x] 1.2 `tests/slt/query-execution/using_and_natural_joins.slt`: every scenario of "USING and NATURAL joins"
- [x] 1.3 `tests/slt/query-execution/comma_joins.slt`: every scenario of "Comma joins"
- [x] 1.4 `tests/slt/query-execution/names_in_joins.slt`: every scenario of "Names in joins"
- [x] 1.5 `tests/slt/query-execution/join_pushdown.slt`: every scenario of "Join pushdown"
- [x] 1.6 `queries_without_tables.slt`: the scenario "Several items in FROM"

## 2. Parsing (`src/sql/`)

- [x] 2.1 `ast.FromItem`, `ast.Join`, `ast.JoinKind` (design D1); `Select.from` becomes `[]const FromItem`; adapt the binder to one table reference (no behavior change yet)
- [x] 2.2 Parse comma lists, `[NATURAL] [INNER | LEFT [OUTER] | RIGHT [OUTER] | FULL [OUTER]] JOIN ... ON | USING (...)`, `CROSS JOIN` and parenthesized joins; syntax errors for a missing condition, a condition after `CROSS`/`NATURAL`, and an alias after a parenthesized join; remove "JOIN is not supported yet"; unit tests for each form, associativity and every error
- [x] 2.3 Parser fuzz seeds with joins, `USING`, `NATURAL`, comma lists and parentheses

## 3. Binding (`src/plan/`)

- [x] 3.1 `bound.Join` and `Source.join` (design D2); `ScopeColumn` gains `index`, `table` and `merged_away` (D3); existing single-reference binding uses them unchanged
- [x] 3.2 FROM-list binding (D3 steps 1–4): duplicate aliases (with the Parquet default alias), join scopes, `ON` checks (`BOOLEAN`, no aggregates), visibility errors for tables not yet joined; unit tests for the error messages
- [x] 3.3 `USING` and `NATURAL` (D3 step 2): resolution and its errors, equality conjuncts with `=`'s casts, merged expressions per join kind, `*`/`t.*` order; unit tests over the bound plans
- [x] 3.4 `plan/joins.zig`: merged-column substitution, conjunct classification and the pushdown table of D4 for `WHERE` and `ON`, key extraction with index shifting, residuals; unit tests per join kind, including that no conjunct is pushed into a NULL-supplying side
- [x] 3.5 Comma items referenced from a later `ON` (D6): rebinding with the earlier items on the leftmost table reference, the inner/left path check and its error; unit tests
- [x] 3.6 Parquet `read` marking through join inputs (D4, last paragraph); a unit test that an unused column of a joined Parquet input is not read

## 4. Join operator (`src/exec/`)

- [x] 4.1 `join.zig` build side (design D5): copied chunks, key columns, `GroupTable` with `heads`/`next` chains, NULL keys left out of the table, `matched` bits for right/full; unit test with duplicate keys spread over several batches
- [x] 4.2 Probe: lookup, candidate pairs in buffers of `batch_size`, pair batches, residual selection, merged columns, unmatched probe rows for left/full; nested loop when there are no keys; unit tests for output longer than one batch and for every join kind with `std.testing.allocator` (no leaks)
  (the operator tests run SQL through `src/exec/pipeline.zig` with the testing allocator; see design.md, "Implementation notes")
- [x] 4.3 `finish` for right/full (unmatched build rows); `stop` from downstream during probe and finish; skipping the probe side when an inner, right or cross build side is empty; leak check after an error in the residual (e.g. division by zero)
- [x] 4.4 `pipeline.zig`: run `.join` sources (build input, probe input, finish), nested joins, joins inside derived tables and under grouped levels; `zig build slt -- query-execution` passes 1.1–1.6

## 5. Labels

- [x] 5.1 Add `joins` to `SessionEngine.supported` (`src/slt.zig`); confirm no record carries `onlyif joins` (none did when proposing)
- [x] 5.2 `zig build slt` passes with no record failing; the runner's report of waiting labels no longer lists `joins`

## 6. Docs

- [x] 6.1 `AGENTS.md`: engine notes (FROM lists and join scopes in the binder, pushdown, the join operator and its memory, the pipeline running the build side first), label list
- [x] 6.2 `README.md`: joins, `USING`/`NATURAL` and comma lists in the SQL section, with the deviations (NATURAL without shared columns, lenient comma scope)
- [x] 6.3 `ROADMAP.md`: step 4.3 in progress when proposing; when archiving, step 4.3 done and step 4.4 next
- [x] 6.4 Record in `design.md` anything implementation changed

## 7. Verification

- [x] 7.1 `zig build check` passes
- [x] 7.2 `openspec validate zig-joins --strict` passes
