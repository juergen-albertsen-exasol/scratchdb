## Context

Step 10.2.2.2 (archive `2026-12-07-checkpoints`) writes each table of a
data directory as an Iceberg table in `tables/<schema>/<table>-<id>/`
(`metadata/`, `data/`) and the catalog into `scratchdb.catalog`. Every
checkpoint that changes a table commits one new version: a data file
with the new rows, a manifest for it, a manifest list that carries the
earlier manifests over, and `v<N>.metadata.json`, whose `snapshots`,
`snapshot-log` and `metadata-log` grow by one entry. Nothing is ever
deleted except:
- versions an interrupted or failed checkpoint wrote (`tables.settle`
  removes their metadata files but not their manifests, manifest lists
  or data files);
- the directory of a table a failed checkpoint created.

Tables only gain rows so far (no `UPDATE`/`DELETE` before step 10.3), so
a data file, once committed, stays live while its table exists. What
piles up is metadata, files of failed commits, and dropped tables.

One process owns a data directory (the lock of step 10.2.2.1), and other
tools may only read its tables (decided 2026-12-07); a version of
another tool fails the open or the checkpoint before anything is
removed.

## Goals / Non-Goals

**Goals:**
- A table's directory holds what its two newest versions need, after
  each checkpoint and after each opening.
- No directory of a dropped or replaced table outlives the checkpoint
  that no longer lists it.
- Files of interrupted and failed checkpoints are removed.

**Non-Goals:**
- Time travel or a retention setting.
- Compaction of data files and manifests.
- Cleanup inside tables another tool wrote to.

## Decisions

### D1. Keep two versions

Each checkpoint commit keeps two snapshots in its metadata: the new one
and its parent. Metadata files older than the previous version are
deleted. Nothing in scratchdb reads an old snapshot. The parent stays
so that another tool that read `version-hint.text` (or the previous
metadata file) just before the checkpoint can still finish its read.
Two checkpoints during one read can still break it, which is the same
risk Iceberg takes when it deletes metadata after a commit.

Other systems:
- Iceberg's `expireSnapshots` keeps snapshots younger than
  `history.expire.max-snapshot-age-ms` (5 days) and at least
  `min-snapshots-to-keep` (1). It deletes old metadata files only when
  `write.metadata.delete-after-commit.enabled` is set, keeping
  `previous-versions-max` (100). Its `remove_orphan_files` deletes only
  files older than 3 days, because other writers may be in the middle of
  a commit (from documentation).
- Delta Lake's `VACUUM` keeps 7 days.
- DuckLake expires snapshots and cleans up files only when
  `ducklake_expire_snapshots` and `ducklake_cleanup_old_files` are called
  (from documentation).
- DuckDB frees the blocks of old versions at its checkpoint and reuses
  them.
- PostgreSQL's `VACUUM` removes row versions that no running
  transaction needs (from documentation).

scratchdb has neither time travel nor other writers, so it keeps only
what a reader in flight needs, and it needs no age threshold.

Rejected:
- Time-based retention: the directory grows with the checkpoint rate,
  and the tests would depend on the clock.
- Keeping one version: a reader in flight loses its metadata file.
- A setting now: nothing uses old snapshots. Step 12 can add one.

### D2. Expiry inside the checkpoint's commit

`iceberg.Change.keep_snapshots` (null: keep all, as the spike tool
does) trims the metadata that `build` writes:
- `snapshots`: the newest `keep_snapshots` by sequence number,
- `snapshot-log`: the entries of those snapshots,
- `metadata-log`: the newest `keep_snapshots - 1` entries.

The expiry costs no extra version, unlike Iceberg's separate
`expireSnapshots` commit.

### D3. Removing unreferenced files

`tables.sweep(location, version)` opens the table's version `N` and
`N - 1`, when it exists. It collects the file names they reference:
- the two metadata files,
- their current snapshots' manifest lists,
- the manifests in those lists,
- the data files those manifests list as added or existing.

Then it deletes every other file in `metadata/` and `data/` except
`version-hint.text`. Names are compared without directories: every
file name is unique (version numbers, UUIDs), and a moved data directory
still matches.

`v<N-1>.metadata.json` still lists snapshot `N-2` in its history, whose
manifest list is deleted. Readers of an old metadata file read its
current snapshot only.

A sweep never fails what it follows. A file that cannot be deleted
stays, and the next opening tries again.

### D4. When sweeps run

- After a successful checkpoint, for each table it wrote.
- After a failed checkpoint, for each table whose versions it removed
  again. This does not apply when `settle` found another tool's
  version: then nothing is removed.
- At opening, for every table, after `settle` and before loading.

### D5. Directories of dropped tables

A dropped or replaced table's directory is needed until the catalog
file no longer lists it: a crash before that restores it from there.
So after a checkpoint has written `scratchdb.catalog`:
- every table id in the previous `stored` map that the new one lacks
  has its directory deleted (`deleteTree`);
- its schema directory is deleted if it is now empty.

At opening, after the tables are restored, every entry under
`tables/<schema>/` that is no table location of the catalog file is
deleted. This covers directories that a crash left behind: a table a
failed rollback created, or a drop cut off between the catalog file
and the `deleteTree`. Any other entry directly under `tables/` that is
not a directory is deleted too, and so are schema directories left
empty. Everything under `tables/` is scratchdb's: a data directory
holds only what scratchdb wrote, since step 10.2.2.1 refuses a
non-empty directory that is not one.

### D6. Tests

- Session tests (`src/session/session.zig`), listing the directory:
  - three checkpoints leave the two newest metadata files and two
    snapshots in the newest one, and all three data files;
  - the directory of a dropped table and of a replaced table, before
    and after the next checkpoint;
  - an interrupted checkpoint's data file and manifests, gone after
    opening;
  - stray files and directories, gone after opening;
  - a failed checkpoint (test hook `Stop.fail_after_tables`: an error
    with rollback), whose files are gone right after it.
- A unit test of `keep_snapshots` in `src/iceberg/table.zig`.
- Conformance: the `iceberg` suite's checkpoint case checkpoints three
  times, so pyiceberg and DuckDB read a table whose old snapshots have
  expired.

### D7. What implementation revealed

- Without a catalog file (no checkpoint finished yet), opening also
  deletes everything under `tables/`: a first checkpoint cut off before
  its catalog file leaves directories that nothing lists.
- `tables.sweep` stops without deleting anything when the newest
  version cannot be read, or when the older one exists but cannot be
  read, so a damaged table is never emptied.

## Risks / Trade-offs

- **A reader in flight across two checkpoints**: another tool reading
  while two checkpoints run may find a metadata file or a manifest list
  missing, and its read fails. With 16 MiB of log per automatic
  checkpoint this is rare, and the read can be retried.
- **Many small data files and manifests**: one per checkpoint per table
  stays, because appends never remove files. Compaction is an open
  question (`ROADMAP.md`).

## Migration Plan

No format change. The first checkpoint or opening cleans up directories
of format 2.

## Open Questions

None.
