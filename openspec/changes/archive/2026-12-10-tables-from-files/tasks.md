## 1. Tests first

- [x] 1.1 SLT `tests/slt/persistence/tables_from_files.slt`: "Checkpointed rows are read from the files", "Opening reads no rows", "Rows since the last checkpoint", "Declared types without reopening", "Changes to checkpointed rows", "A transaction keeps its snapshot across checkpoints"
- [x] 1.2 SLT `tests/slt/memory-management/checkpointed_rows.slt`: "Checkpointed rows do not count"
- [x] 1.3 Session tests (`src/session/session.zig`): "A data file missing under a running database", "A data file a transaction still reads", "The directory of a dropped table a transaction still reads"
- [x] 1.4 Zig test (`src/session/session.zig`, "Stored rows: row groups pruned by a filter, read once by a rewrite"): a filter skips row groups (counted by `stored.test_groups_read`); a rewrite's cursor reads each row group once

## 2. Implementation

- [x] 2.1 `exec/stored.zig`: `File`, value conversion, `push` of runs with pruning and positions, `Cursor` (D1, D3, D4)
- [x] 2.2 `exec/table.zig`: stored segments, `store`, `bytesHeld`, `Built.room`, `Rewrite` and `buildKeys` through a cursor (D1, D2, D4, D6)
- [x] 2.3 `plan`: `TableScan.read` set by `markRead`; `pipeline.zig` table source through `stored.push` (D3)
- [x] 2.4 `storage/tables.zig`, `checkpoint.zig`, `directory.zig`: stored versions at opening, keys from key columns, storing after a checkpoint, `Stored.files`, retired files and sweeps (D2, D5)
- [x] 2.5 Loads in `changes.zig`, `replay.zig`, `dml.zig`, `transaction.zig`, `session.zig` (D4)

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes, layout of `src/exec/`), `ARCHITECTURE.md` (tables, memory, storage), `README.md` if usage changes, `ROADMAP.md` (14.1 done) when archiving

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate tables-from-files --strict` passes
