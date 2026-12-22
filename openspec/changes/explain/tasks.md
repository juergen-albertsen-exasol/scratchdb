## 1. Tests first

- [ ] 1.1 `tests/slt/query-execution/explaining_statements.slt`: scenarios of "Explaining statements" (a query's plan, nothing runs, errors of the statement, statements without a plan, nothing to explain, privileges of the statement as `session @alice`)
- [ ] 1.2 `tests/slt/query-execution/plan_rows.slt`: scenarios of "Plan rows" (joins and filters, Parquet pruning, several threads, set operations and CTEs, subqueries, window functions)
- [ ] 1.3 `tests/slt/query-execution/explaining_writes.slt`: scenarios of "Explaining writes" (insert, delete, copy and create table)
- [ ] 1.4 `tests/slt/query-execution/explain_analyze.slt`: scenarios of "Explain analyze" with `TIMING false` (rows per operator, never executed, a write is performed, inside a transaction, a failing statement, threads as run)
- [ ] 1.5 `tests/slt/query-execution/explain_options.slt`: scenarios of "Explain options" (option list, a query in parentheses, JSON, JSON with analyze, wrong options)
- [ ] 1.6 Session unit tests (`src/session/session.zig`): "Times" (every row of `EXPLAIN ANALYZE SELECT 1` ends with `time: <n.nnn> ms]`) and "Spilled bytes" (a sort under a small `memory_limit` with a temporary directory shows `spilled: `)
- [ ] 1.7 Parser unit tests (`src/sql/parser.zig`): `EXPLAIN`, `EXPLAIN ANALYZE`, option lists, a parenthesized query, option errors; seed inputs for the parser fuzz test

## 2. Parsing

- [ ] 2.1 `ast.Explain` and `Statement.explain`; `Parser.explain` (D1); `explain` out of `later_statements`

## 3. Names in bound plans

- [ ] 3.1 `bound.Parquet.names`, `bound.TableScan.name` and `names`, `bound.Cte.name`, filled by the binder

## 4. Plan tree

- [ ] 4.1 `src/exec/explain.zig`: `build` (levels, sources, joins, set operations, CTEs, recursive CTEs, table functions, subqueries, the predicted threads) and `Top` for writes (D2)
- [ ] 4.2 Text and JSON rendering, actuals from a `Profile` (D2, D3)

## 5. Counters

- [ ] 5.1 `src/exec/profile.zig`: `Profile`, `Counter`, `Edge`, `timed` (D3)
- [ ] 5.2 Edges in `pipeline.runQuery`, `runJoin`, `runLateral`, `runSetOperation`, `runRecursive` and the CTE and subquery runs; `Profile.plan` in `pipeline.run`
- [ ] 5.3 Edges in parallel regions (`parallel.workOrFail`, `Top.downstream`, `runChain`'s joins), threads and morsels recorded per region
- [ ] 5.4 `spill.Spill.written` counted by `TempFile.grow` (D4)

## 6. Session

- [ ] 6.1 `EXPLAIN` in `runInTransaction`: plain (bind per statement kind) and `ANALYZE` (run, profile, total), the `binding` error for other statements; `returnsRows` (D5)

## 7. Docs

- [ ] 7.1 `ARCHITECTURE.md` (statement kind, `explain` and `profile` in `exec`), "Engine notes" item 50 in `AGENTS.md`, `README.md` usage, `ROADMAP.md` (step 21 done; decisions row removed)

## 8. Verification

- [ ] 8.1 `zig build fmt`, then `zig build check` passes
- [ ] 8.2 `openspec validate explain --strict` passes
