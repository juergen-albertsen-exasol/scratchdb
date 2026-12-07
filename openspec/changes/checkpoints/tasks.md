## 1. Tests first

- [ ] 1.1 `tests/slt/persistence/checkpoints.slt`: "CHECKPOINT in memory", "CHECKPOINT inside a transaction", "Dropped and replaced tables after a checkpoint", "Declared types after a checkpoint", "List columns after a checkpoint", "Names that are no safe file names" (the result; the directory name in a storage test), checkpoints between commits followed by `restart`
- [ ] 1.2 Session tests (`src/session/session.zig`): "Tables survive checkpoints and later commits" (stop without the checkpoint at close), "A checkpoint empties the log", "Automatic checkpoints" (threshold lowered), "A format-1 directory is upgraded", "A checkpoint cut off after writing a table", "A checkpoint cut off before truncating the log", "A damaged catalog file", "A version written by another tool, found at opening" and "... at a checkpoint", the directory name of "Names that are no safe file names"
- [ ] 1.3 Unit tests: catalog file round trip and type names (`storage/catalog_file.zig`), name escaping, replay skipping commits up to the catalog's

## 2. Iceberg and Parquet

- [ ] 2.1 `parquet.Column.field_id` from the schema element
- [ ] 2.2 `iceberg.Table.create` with table properties; `Change.summary` (extra summary fields) and `Change.retry`; summary of a version readable for the rollback check

## 3. Storage

- [ ] 3.1 `storage/catalog_file.zig`: write and parse `scratchdb.catalog`, type names, name escaping
- [ ] 3.2 `storage/checkpoint.zig`: write a table's new rows as a Parquet data file (D5 conversions), create or append to its Iceberg table, roll back (D7)
- [ ] 3.3 `storage/load.zig`: load a table from its Iceberg version by field id with conversions; check outside versions and roll back interrupted ones (D8)
- [ ] 3.4 `replay.zig` starts from a loaded snapshot and skips commits up to the catalog's (D10)
- [ ] 3.5 `directory.zig`: format 2, upgrade of format 1, `checkpoint` (D6), `stored`, log truncation, test hooks (stop after a step)

## 4. SQL and session

- [ ] 4.1 Parser: `CHECKPOINT` statement
- [ ] 4.2 Session: run `CHECKPOINT`; automatic checkpoint after a commit at `checkpoint_threshold`; checkpoint at `Database.deinit`

## 5. Conformance and docs

- [ ] 5.1 `scripts/conformance.py` `iceberg` suite: a checkpointed data directory read by pyiceberg and DuckDB
- [ ] 5.2 `AGENTS.md` (layout, imports, engine notes), `ARCHITECTURE.md`, `README.md`, `ROADMAP.md` (status, zstd question, `checkpoint_threshold` to step 12)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate checkpoints --strict` passes
- [ ] 6.3 `zig build conformance -- iceberg` passes
