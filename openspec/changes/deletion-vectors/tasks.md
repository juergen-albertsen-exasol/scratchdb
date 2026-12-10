## 1. Tests first

- [x] 1.1 Zig tests in `src/iceberg/dv.zig`: Roaring bitmaps round-trip (array and bitmap containers, positions beyond 65,535 and beyond 2^32), a bitmap with run containers written by hand reads back, a damaged blob (CRC, length, magic) is refused; a Puffin file of two blobs reads back by offset and size
- [x] 1.2 Zig tests in `src/iceberg/table.zig`: a commit with deletion vectors, then a commit that removes a data file and gives another a new vector, read back (`DataFile.dv`, one live vector per file, summary counts); a v2 table upgraded at its first commit (`format-version` 3, `next-row-id`, `first-row-id`)
- [x] 1.3 Zig tests in `src/exec/stored.zig`, `table.zig`: a masked run pushes only live rows with positions counted over visible rows; a cursor copies live rows; `Rewrite.keepRows` makes masked segments, shares whole ones, drops empty ones
- [x] 1.4 Zig tests in `src/storage/changes.zig`: `runsOf` of a masked segment gives `keep` runs; a new masked load segment gives `load` runs of its live ranges
- [x] 1.5 Session tests in `src/session/session.zig` (Iceberg snapshots): "Checkpoints after deletes and updates" (changed), "Deletion vectors", "An update after deletes", "A data file without rows left", "Many deleted rows rewrite the files", "A table of format version 2 is upgraded", "Deletes of checkpointed rows hold no rows" (log size)
- [x] 1.6 SQL logic tests: `tests/slt/persistence/deletion_vectors.slt` (results and order of the scenarios above before and after `restart`), changed order in `tables_from_files.slt` and `checkpoints.slt`; "Changes to checkpointed rows do not count" in `tests/slt/memory-management/`
- [x] 1.7 Conformance: "Other tools read deletion vectors" in the `iceberg` suite's checkpoint case

## 2. Implementation

- [x] 2.1 `src/iceberg/dv.zig`: Roaring portable 64-bit format, deletion-vector blobs, Puffin files (D6)
- [x] 2.2 `src/iceberg/manifest.zig`, `table.zig`: format version 3 (row lineage fields), delete manifests read and written, `DataFile.dv`, `Change.deletes`, summaries (D5, D6)
- [x] 2.3 `src/exec/stored.zig`, `table.zig`: `Place.span`/`deleted`, masked pushes and cursors, `createMasked`, `store` unmasks, `Rewrite.keepRows` (D2, D3)
- [x] 2.4 `src/exec/dml.zig`: stored rows masked, new versions of changed stored rows appended at the end (D3)
- [x] 2.5 `src/storage/changes.zig`, `replay.zig`: masked segments as `keep` and `load` runs (D4)
- [x] 2.6 `src/storage/tables.zig`, `checkpoint.zig`: the walk over stored files, deletion vectors or a rewrite, kept files by index, `storeSegments` from a row, masked segments at opening, Puffin files kept by `sweep` (D7)

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes: stored rows, DML, checkpoints; repository layout of `src/iceberg/`), `ARCHITECTURE.md`, `ROADMAP.md` (14.5 split into 14.5.1 and 14.5.2; 14.5.1 done, 14.5.2 next) — `ROADMAP.md` when archiving

## 4. Verification

- [x] 4.1 `zig build check` passes; `zig build conformance -- iceberg` passes
- [x] 4.2 `openspec validate deletion-vectors --strict` passes
