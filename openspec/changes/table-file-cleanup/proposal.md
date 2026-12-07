## Why

Step 10.2.2.2 writes tables as Iceberg tables at every checkpoint, but
nothing is ever removed from `tables/`: every checkpoint adds a metadata
file and a manifest list and keeps every snapshot, the directories of
dropped and replaced tables stay, and checkpoints that fail or are cut
off by a crash leave data files and manifests that no version lists
(findings 1 and 3 of the step 10.1 spike). Long-running use grows the
data directory without bound. Step 10.2.2.3 (`ROADMAP.md`) removes what
no kept version needs.

## What Changes

- **Snapshot expiry**: each checkpoint commit keeps the table's newest
  two snapshots (the new one and its parent) in its metadata and drops
  the older ones; metadata files older than the previous version are
  deleted. Two, not one, so that another tool that has just read the
  previous version's metadata can still finish reading it.
- **Removal of unreferenced files**: after a checkpoint, for every table
  it wrote, every file in the table's `metadata/` and `data/` that the
  two kept versions do not reference is deleted (metadata files, manifest
  lists, manifests, data files). The same runs for every table when a
  data directory opens, after interrupted checkpoints are rolled back,
  and after a failed checkpoint removed its versions.
- **Dropped and replaced tables**: their directories are deleted once a
  checkpoint's catalog file no longer lists them; until then a crash
  still needs them. At opening, every directory under `tables/` that the
  catalog file does not list is deleted (left by a crash), and so are
  schema directories left empty.
- No new SQL: `CHECKPOINT`, the automatic checkpoints and opening do the
  cleanup.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `persistence`: a requirement on what a data directory's `tables/` holds
  after a checkpoint and after opening.

## Non-goals

- Time travel and a setting for how many snapshots to keep (step 12 may
  add one; nothing reads old snapshots today).
- Compaction: merging small data files and manifests of many
  checkpoints into fewer (open question in `ROADMAP.md`).
- Removing files of other tools' versions: a table another tool wrote to
  is refused (step 10.2.2.2) and left as it is.

## Impact

- `src/iceberg/table.zig`: a commit can keep only the newest snapshots.
- `src/storage/tables.zig`: removing unreferenced files of a table.
- `src/storage/checkpoint.zig`: cleanup after a checkpoint, after a
  rollback and at opening; removing directories of dropped tables.
