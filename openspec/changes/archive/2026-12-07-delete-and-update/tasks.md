## 1. Tests first

- [x] 1.1 `tests/slt/table-storage/delete.slt`: every scenario of "Delete rows"
- [x] 1.2 `tests/slt/table-storage/update.slt`: every scenario of "Update rows"
- [x] 1.3 `tests/slt/table-storage/constraints.slt`, `atomic_statements.slt`, `snapshot_reads.slt`: the new scenarios of "Constraints are enforced", "Atomic statements" and "Snapshot reads"
- [x] 1.4 `tests/slt/transactions/deletes_and_updates.slt` (named sessions): every scenario of "Deletes and updates under concurrency"; `conflicts.slt`: "Two transactions update one table", "Drop a table others updated meanwhile"
- [x] 1.5 `tests/slt/persistence/durable_commits.slt` ("Deletes and updates survive a restart", with `load`/`restart` and a database closed without checkpoint) and `checkpoints.slt` ("Checkpoints after deletes and updates", "Checkpoint of a table emptied by DELETE": rows and order through SQL); session tests in `src/session/session.zig` for the Iceberg snapshots' operations and kept files of those two scenarios
- [x] 1.6 Unit tests in `src/exec/table.zig`: `unchangedPrefix` and `appended` (shared segments, refilled last segment, compacted segment, empty versions); `Rewrite` (shared whole segments, packed partial ranges)
- [x] 1.7 Unit tests in `src/exec/catalog.zig`: merge of a rewrite onto rows appended meanwhile; conflict of two rewrites; an append merged onto a rewrite
- [x] 1.8 Unit tests in `src/storage/changes.zig`: the runs of a rewrite (delete in the middle, update in place, refilled last segment, delete then insert) and that pure appends stay `insert`; replay of a `rewrite` record in `src/storage/replay.zig` (runs outside the old version are damage)
- [x] 1.9 Parser tests (`src/sql/parser.zig`): `DELETE` and `UPDATE` with and without alias, `USING`, `FROM`, `WHERE`, `DEFAULT`; `SET t.a = 1` is a syntax error; `delete` and `update` stay names (`SELECT 1 AS update`)
- [x] 1.10 `scripts/conformance.py` `iceberg` suite: the checkpoint case updates and deletes rows and checkpoints again before pyiceberg and DuckDB read the table

## 2. Parser and binder

- [x] 2.1 `ast.Delete`, `ast.Update`; parse them (D1); remove `update` and `delete` from `later_statements`
- [x] 2.2 `bound.Source.table` with `positions`; the scan pushes a `BIGINT` position column when asked (D2)
- [x] 2.3 `binder.bindDelete` and `bindUpdate`: target lookup (no view), target scope with the nameless virtual position column, `USING`/`FROM` items, `WHERE` with join pushdown, `SET` checks, conversions and defaults (D2)

## 3. Execution

- [x] 3.1 Segment lineage, `unchangedPrefix`, `appended`, `Rewrite` (`exec/table.zig`, D4)
- [x] 3.2 `exec/dml.zig`: the sink (positions, updated rows, `NOT NULL`, rows matched twice), sorting, the next version (D3)
- [x] 3.3 `table.buildKeys`: key indexes of a version, failing on a duplicate (D5)
- [x] 3.4 `catalog.merge`/`validate`: appended versus rewritten tables (D7)

## 4. Session and transactions

- [x] 4.1 `PrivateKeys` modes `added` and `full`; `Insert.begin` without the committed check for `full`; handing rebuilt indexes over after a successful statement (D6)
- [x] 4.2 `Transaction.commit`: rows others appended checked against `full` indexes and added; index swap undone by `Commit.undo` (D6)
- [x] 4.3 `session.zig`: run `DELETE` and `UPDATE`, return `count`, leave the version unchanged when nothing matched

## 5. Storage

- [x] 5.1 `changes.zig`: `rewrite` (tag 7) with runs from segment identity; `insert` for appends only (D8)
- [x] 5.2 `replay.zig`: apply `rewrite` with `table.Rewrite`, rebuild keys (D8)
- [x] 5.3 `Stored` layout; `checkpoint.write`/`tables.write`: unchanged prefix, kept files, one new file, `overwrite`/`delete` snapshot; layout set at opening (D10)

## 6. Docs

- [x] 6.1 `AGENTS.md` engine notes (statement flow for `DELETE`/`UPDATE`, lineage, log change, checkpoint rewrite), `ARCHITECTURE.md` (statement kinds, `exec/dml.zig`, data directory), `README.md` (usage), `ROADMAP.md` (status, decisions captured), `tests/conformance/sqlite/known-failures.txt` (counts of files with `DELETE`/`UPDATE` that improve)

## 7. Verification

- [x] 7.1 `zig build check` passes
- [x] 7.2 `openspec validate delete-and-update --strict` passes
- [x] 7.3 `zig build conformance -- iceberg` passes
