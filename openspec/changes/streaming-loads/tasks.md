## 1. Tests first

- [ ] 1.1 Session tests in `src/session/session.zig` (they look at `loads/`, `scratchdb.wal` and the Iceberg snapshots): every scenario of "Streaming loads" but the one of other tools ("A load larger than the memory limit", "The log holds a reference", "The threshold", "A failed statement and a rollback leave no file", "Keys of loaded rows across a restart", "Loaded rows keep their place among other rows", "A checkpoint takes a load file as it is", "A load committed after others", "Loaded rows changed in the same transaction", "Files a crash left behind")
- [ ] 1.2 Session tests: "Loaded rows do not count" and the changed "Checkpointed rows do not count" (memory-management); the existing tests of "Tables as Iceberg tables" and "Tables read from their files" still pass
- [ ] 1.3 Conformance: "Other tools read a loaded table" through the `iceberg` suite's checkpoint case (a table of 200,000 rows created from a query)
- [ ] 1.4 Zig tests: `storage/changes.zig` (an append split into `insert` and `load` changes; a rewrite with a load run), `exec/table.zig` (`rebase` shares stored segments)

## 2. Implementation

- [ ] 2.1 `exec/stored.zig`: `File.load` (summaries, `delete`), deletion at the last release (D3)
- [ ] 2.2 `exec/insert.zig`: `Loader`, the switch at the threshold, stored segments at `finish` (D1)
- [ ] 2.3 `exec/table.zig`: `rebase` shares stored segments; `Built.room` never appends to a stored segment (D6)
- [ ] 2.4 `storage/loads.zig`: the load file writer (D2); `session.zig` gives it to inserts into catalogs with a data directory
- [ ] 2.5 `storage/changes.zig`, `log.zig`: `load` changes and load runs; `Directory.commit` syncs `loads/` and holds the files (D3, D4)
- [ ] 2.6 `storage/replay.zig`, `directory.zig`: load records and runs replayed, keys rebuilt; unreferenced files in `loads/` deleted at opening; files released after checkpoints and at close (D3, D4)
- [ ] 2.7 `storage/tables.zig`, `checkpoint.zig`: pieces of an append, linked load files, several new files per snapshot (D5)

## 3. Docs

- [ ] 3.1 `AGENTS.md` (engine notes: inserts, the log, checkpoints; the data directory layout), `ARCHITECTURE.md`, `ROADMAP.md` (14.4 done, 14.5 next) — `ROADMAP.md` when archiving

## 4. Verification

- [ ] 4.1 `zig build check` passes; `zig build conformance -- iceberg` passes
- [ ] 4.2 `openspec validate streaming-loads --strict` passes
