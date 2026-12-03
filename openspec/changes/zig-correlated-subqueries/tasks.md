## 1. SQL logic tests (first, failing)

- [ ] 1.1 `tests/slt/query-execution/correlated_subqueries.slt`: every scenario of "Correlated subqueries"
- [ ] 1.2 `tests/slt/query-execution/outer_aggregates.slt`: every scenario of "Outer aggregates"
- [ ] 1.3 `tests/slt/query-execution/lateral_derived_tables.slt`: every scenario of "LATERAL derived tables"
- [ ] 1.4 `scalar_subqueries.slt`: the record that expected the "correlated" error now expects a result (`(SELECT x)` over `o(x)` returns `1`); the scenarios of the modified "Scalar subqueries" still pass
- [ ] 1.5 Delete `tests/slt/query-execution/uncorrelated_subqueries_only.slt` (requirement removed); its outer-reference queries move into `correlated_subqueries.slt` with their results (PostgreSQL 18.7 / DuckDB 2.0.1)

## 2. Parsing (`src/sql/`)

- [ ] 2.1 `ast.TableRef.lateral`; `LATERAL (` at the start of a `FROM` item (design D1), the "LATERAL needs a subquery" syntax error, `lateral` still a name elsewhere; unit tests
- [ ] 2.2 Parser fuzz seeds with `LATERAL` and nested correlated subqueries

## 3. Binding outer references (`src/plan/`)

- [ ] 3.1 Bound plan additions of design D2 (`param` node, subquery `params`, `Subquery.params`/`domain`, `Source.domain`, `Join.null_safe`/`keep_build`/`lateral`, `Aggregation.mask`, `Query.limit_groups`, plan counts); walkers (`eachChild`, `rewrite`, `sameExpr`, `grouped`, `markColumns`) visit `params`; `addSubquery`'s key includes params
- [ ] 3.2 Frames on `Binder.outer_scopes` and parameter chains through every level (design D3); remove the "not supported yet" error; unit tests over bound plans (one level, two levels, dedup of params, inner names win)
- [ ] 3.3 Grouped outer levels: the "ungrouped" error from `grouped()` for params; outer references in `LIMIT`/`OFFSET` refused; unit tests
- [ ] 3.4 Outer aggregates (design D4): `aggregateLevel`, binding into the outer frame's aggregate state, the clause error; unit tests (outer, mixed, `count(*)`, in `WHERE`)

## 4. Decorrelation (`src/plan/decorrelate.zig`)

- [ ] 4.1 New module with its `//!` doc: domain join for uncorrelated sources with `WHERE` pushed through `joins.zig`, `.one_row` as the domain, expression rewriting (params → domain columns, column shifts, nested subquery params), domain columns prepended to the output (design D5 steps 1–3)
- [ ] 4.2 Aggregations: domain keys; ungrouped aggregation as a left join with `WHERE` as `ON`, marker column and `mask` (step 4)
- [ ] 4.3 Recursive sources: derived tables, correlated CTE bodies inlined, joins (inner/cross per input, outer joins on both inputs with null-safe domain keys, `coalesce` for full joins), correlated `VALUES` (step 1)
- [ ] 4.4 `ORDER BY` with `LIMIT`/`OFFSET` as `limit_groups`, `ORDER BY` without a limit dropped (step 5)
- [ ] 4.5 Unit tests: the shape of the decorrelated plan for each rule above (keys found, join kinds, mask, limit groups), and that no `.param` remains

## 5. Execution (`src/exec/`)

- [ ] 5.1 `join.zig`: split `Join.Build`; `keep_build` slots in the runner; null-safe key pairs; unit tests (a kept build probed twice, NULL keys matching only when null-safe)
- [ ] 5.2 `aggregate.zig`: `mask`; `pipeline.zig`: `Limit` per group with `limit_groups` (full sort); unit tests including extension aggregates under a mask
- [ ] 5.3 `.domain` source and domain slots; `Runner.correlated` with the tuple table, entries and collectors (scalar with the per-entry "more than one row" error, `exists`, sets per entry) and `eval` of nodes with params (design D6); unit tests: runs only for rows that reach the node, a repeated tuple in a later batch runs nothing (run counter, as `expectRuns`), NULL tuples
- [ ] 5.4 The dependent join for `LATERAL` (design D7): per-batch domain and build, residual, `left` NULL extension; the binding of `LATERAL` frames and its two errors; unit tests
- [ ] 5.5 Leak checks with `std.testing.allocator`: errors inside a correlated subquery in a later batch, the "more than one row" error, and an out-of-memory loop over a query with correlated scalar, `IN` and `EXISTS` subqueries and a `LATERAL` join
- [ ] 5.6 `zig build slt -- query-execution` passes 1.1–1.5

## 6. Ported tests

- [ ] 6.1 `tests/slt/query-execution/ported_correlated_subqueries.slt` (design D10): correlated cases of PostgreSQL's `subselect.sql`, `LATERAL` cases of `join.sql`, and DuckDB's `test/sql/subquery/{scalar,exists,any_all,lateral}`, each record with its source; cases needing tables, window functions or `UNION` left out
- [ ] 6.2 `zig build slt` passes with no record failing

## 7. Docs

- [ ] 7.1 `AGENTS.md`: "Repository layout" (`plan/` mentions decorrelation), engine notes (parameters and frames in the binder, `decorrelate.zig`, domains, the runner's correlated entries, kept builds, the dependent join)
- [ ] 7.2 `README.md`: correlated subqueries, outer aggregates and `LATERAL` in the SQL section, with the deviations (evaluated only for rows that reach them; `LIMIT` cannot be correlated; `lateral` not reserved; comma items across `RIGHT`/`FULL` `LATERAL`)
- [ ] 7.3 `ROADMAP.md`: step 4.4.2 in progress when proposing (done); when archiving, step 4.4.2 done and step 4.5 next
- [ ] 7.4 Record in `design.md` anything implementation changed

## 8. Verification

- [ ] 8.1 `zig build check` passes
- [ ] 8.2 `openspec validate zig-correlated-subqueries --strict` passes
