## 1. Tests first

- [x] 1.1 `tests/slt/table-storage/merge.slt`: every scenario of "Merge rows"
- [x] 1.2 `tests/slt/transactions/merges.slt` (named sessions): every scenario of "Merges under concurrency"
- [x] 1.3 `tests/slt/persistence/durable_commits.slt`: a merge (updating, deleting and inserting) survives a restart, with and without a checkpoint (test only: the log and checkpoint rules are step 10.3.1's)
- [x] 1.4 Parser tests (`src/sql/parser.zig`): every clause kind and action, `BY TARGET`/`BY SOURCE`, aliases (with and without `AS`, source column lists), a subquery and `VALUES` source, `INSERT DEFAULT VALUES`; a wrong action for a clause, a join source and no `WHEN` are syntax errors; `merge` and `matched` stay names

## 2. Parser and binder

- [x] 2.1 `ast.Merge` (target, aliases, source item, condition, clauses); parse it (D1)
- [x] 2.2 `binder.bindMerge`: target with positions joined with the source by the clauses' kinds, the source marker, action and value `CASE`s, the filter (D2)

## 3. Execution

- [x] 3.1 `Dml` kind `merge`: updates, deletes and new rows by action; repeated positions fail (D3, D4)

## 4. Session

- [x] 4.1 Run `MERGE` through the DML sink, then the insert path or rewrite + appended rows + rebuilt keys (D4)

## 5. Docs

- [x] 5.1 `AGENTS.md` engine notes, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate merge --strict` passes
