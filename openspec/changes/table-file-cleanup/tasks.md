## 1. Tests first

- [ ] 1.1 Session tests (`src/session/session.zig`): "Old versions are removed", "The directory of a dropped table", "The directory of a replaced table", "Files of an interrupted checkpoint", "Files of a failed checkpoint", "Leftovers at opening"
- [ ] 1.2 Unit test in `src/iceberg/table.zig`: a commit with `keep_snapshots = 2` keeps two snapshots, the snapshot log of those and one metadata-log entry
- [ ] 1.3 `scripts/conformance.py` `iceberg` suite: the checkpoint case checkpoints three times before pyiceberg and DuckDB read the table ("Other tools read a table after expiry")

## 2. Iceberg

- [ ] 2.1 `Change.keep_snapshots`: trim `snapshots`, `snapshot-log` and `metadata-log` (D2)

## 3. Storage

- [ ] 3.1 `tables.sweep`: the files the two newest versions reference; delete the others in `metadata/` and `data/` (D3)
- [ ] 3.2 `tables.write` commits with `keep_snapshots = 2`
- [ ] 3.3 `checkpoint.write`: sweep written tables after success, settled tables after a rollback; delete directories of tables no longer stored and empty schema directories (D4, D5); test hook `Stop.fail_after_tables`
- [ ] 3.4 `checkpoint.restore`: sweep each table after `settle`; delete entries under `tables/` that the catalog does not list (D5)

## 4. Docs

- [ ] 4.1 `AGENTS.md` (engine notes on checkpoints), `ARCHITECTURE.md` (data directory), `README.md` (old snapshots no longer kept), `ROADMAP.md` (status; compaction as an open question)

## 5. Verification

- [ ] 5.1 `zig build check` passes
- [ ] 5.2 `openspec validate table-file-cleanup --strict` passes
- [ ] 5.3 `zig build conformance -- iceberg` passes
