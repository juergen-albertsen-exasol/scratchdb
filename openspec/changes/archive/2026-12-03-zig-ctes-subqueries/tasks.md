## 1. SQL logic tests (first, failing)

- [x] 1.1 `tests/slt/query-execution/common_table_expressions.slt`: every scenario of "Common table expressions"
- [x] 1.2 `tests/slt/query-execution/scalar_subqueries.slt`: every scenario of "Scalar subqueries"
- [x] 1.3 `tests/slt/query-execution/in_and_exists_subqueries.slt`: every scenario of "IN and EXISTS subqueries"
- [x] 1.4 `tests/slt/query-execution/quantified_comparisons.slt`: every scenario of "Quantified comparisons"
- [x] 1.5 `tests/slt/query-execution/uncorrelated_subqueries_only.slt`: the scenario of "Uncorrelated subqueries only"
- [x] 1.6 `queries_without_tables.slt`: the scenario "A common table expression as table reference"

## 2. Parsing (`src/sql/`)

- [x] 2.1 `ast.Cte`, `Query.with` and the expression kinds `subquery`, `exists`, `in_subquery`, `quantified` (design D1)
- [x] 2.2 Parse `WITH` (column lists, `[NOT] MATERIALIZED`, several CTEs) before any query, also in derived tables and subqueries; `WITH RECURSIVE` error; remove `with` from the "not supported yet" statements; unit tests
- [x] 2.3 Parse scalar subqueries, `EXISTS`, `[NOT] IN (query)`, `op ANY|SOME|ALL (query)` with their syntax errors; remove the "subqueries ... are not supported yet" errors; unit tests for each form and precedence
- [x] 2.4 Parser fuzz seeds with `WITH`, nested subqueries and quantified comparisons

## 3. Binding (`src/plan/`)

- [x] 3.1 `bound.Subquery`, `bound.Cte`, the expression node `subquery`, `Source.cte`, the plan's lists (design D2); the expression walkers (`sameExpr`, `grouped`, `hasAggregate`, `markColumns`, `joins.zig`) handle the node
- [x] 3.2 CTE scopes (design D3): binding in order, lookup by name, column lists, uses and `materialize`, the duplicate and later-CTE errors, unused CTEs bound; unit tests over the bound plans (inlined vs materialized, hints)
- [x] 3.3 Subqueries: one-column check, `IN`/quantified typing with the cast wrapper, `= ANY`/`<> ALL` as `IN`, subqueries in every clause (also `LIMIT`/`OFFSET` and `VALUES`); unit tests for types and errors
- [x] 3.4 Outer references: `Binder.outer_scopes` and the "correlated subqueries are not supported yet" error; unit test

## 4. Execution (`src/exec/`)

- [x] 4.1 `subquery.zig`: the per-statement runner, lazy result slots, the scalar, `exists` and set collectors; `eval.Context.subqueries` passed through every `Context` (stage, aggregate, join, `countValue`, `pushValues`)
- [x] 4.2 `eval` of the subquery node: no run for zero rows, the decision table of design D4 for `IN`, `NOT IN`, `ANY` and `ALL`; unit tests for every row of the table with NULLs and empty sets
- [x] 4.3 Materialized CTE buffers and the `.cte` source in `pipeline.zig` (fill once, push with `stop`); a unit test that a CTE used twice runs once
- [x] 4.4 Leak checks with `std.testing.allocator`: errors inside a subquery (more than one row, division by zero), errors after a set was built, and an out-of-memory loop over a query with a CTE, a scalar and an `IN` subquery
- [x] 4.5 `zig build slt -- query-execution` passes 1.1–1.6

## 5. Ported tests

- [x] 5.1 `tests/slt/query-execution/ported_subqueries.slt` (design D6): uncorrelated cases of PostgreSQL's `subselect.sql` and `with.sql` and DuckDB's `test/sql/subquery/scalar` and `test/sql/cte`, each record with its source; cases that need tables or correlation left out

## 6. Labels

- [x] 6.1 Add `cte` to `SessionEngine.supported` (`src/slt.zig`); remove its `onlyif cte` line (the record keeps `onlyif window`); the label list under "Building and testing" names step 4.4a
- [x] 6.2 `zig build slt` passes with no record failing

## 7. Docs

- [x] 7.1 `AGENTS.md`: engine notes (CTE scopes and subqueries in the binder, the per-statement runner and lazy evaluation, CTE buffers), label list
- [x] 7.2 `README.md`: `WITH` and subqueries in the SQL section, with the deviation (subqueries run when first needed)
- [x] 7.3 `ROADMAP.md`: step 4.4a in progress when proposing; when archiving, step 4.4a done and step 4.4b next
- [x] 7.4 Record in `design.md` anything implementation changed

## 8. Verification

- [x] 8.1 `zig build check` passes
- [x] 8.2 `openspec validate zig-ctes-subqueries --strict` passes
