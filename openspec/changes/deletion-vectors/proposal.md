## Why

Since step 14.1, queries read a table's checkpointed rows from its
Parquet data files instead of holding them in memory. `DELETE`, `UPDATE`,
`MERGE` and `INSERT ... ON CONFLICT DO UPDATE` already work on such rows,
but they copy every segment they touch (up to 2,048 rows each) back into
memory, write those rows into the write-ahead log, and the next
checkpoint rewrites every data file from the first changed one on. A
`DELETE` of a few scattered rows in a large table therefore loads most of
the table into memory and rewrites it on disk. Step 14.5.1 of
`ROADMAP.md` ("Changes to stored tables", split on 2026-12-10 into
14.5.1, DML, and 14.5.2, key indexes) changes stored rows without
loading or rewriting them: merge-on-read with Iceberg v3 deletion vectors
(decided 2026-12-10).

## What Changes

- A stored segment can carry a deletion mask: one bit per row of its
  range of the data file. `DELETE` (and the delete half of every other
  change) of stored rows only marks them; the rest of the segment stays in
  its file. The scan and every reader of stored rows skip marked rows.
- `UPDATE`, `MERGE` and `ON CONFLICT DO UPDATE` delete the old version of
  a stored row and append the new one at the end of the table, held in
  memory until the next checkpoint. **Breaking (row order):** a changed
  row a checkpoint wrote moves after the table's other rows, before and
  after reopening, as in PostgreSQL (an `UPDATE` writes a new tuple
  version) and Iceberg engines that merge on read. Rows held in memory
  keep their place as before.
- The write-ahead log records such changes as kept ranges of old rows
  (the existing `rewrite` runs); replay rebuilds the masks without
  reading rows.
- A checkpoint writes a table whose stored rows were only deleted (and
  that may have gained rows) with deletion vectors: one Puffin file per
  checkpoint and table, a `deletion-vector-v1` blob per changed data file
  (the positions of its deleted rows as a 64-bit Roaring bitmap), in a
  `delete` snapshot (or `overwrite` when rows are added too). A data file
  whose rows are all deleted is removed. When the changed files hold at
  least as many deleted rows as live ones, the checkpoint rewrites them as
  before (copy-on-write from the first changed file on), so tables do not
  fill up with dead rows.
- Tables are written as Iceberg format version 3 (deletion vectors need
  it), with the row lineage fields v3 requires; tables a checkpoint wrote
  as version 2 are upgraded by their next checkpoint.
- Opening a data directory reads each table's deletion vectors and builds
  masked stored segments; reading Iceberg tables accepts deletion vectors
  (other delete files stay refused).

SQL surface: none new. Observable through row order (above),
`scratchdb_memory()` (`used_by_tables` stays small after changes to
stored rows), the size of `scratchdb.wal`, and the files and snapshot
summaries of a table's Iceberg directory.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `persistence`: "Tables as Iceberg tables" (format version 3, deletion
  vectors, when files are rewritten, row order), "Tables read from their
  files" (changes to stored rows mark them, updated rows move to the end),
  "Compaction of table files" (refers to the new rule for deletes).
- `memory-management`: "Table data counts against the limit" (changes to
  stored rows hold one bit per row, not the rows).

## Non-goals

- Key indexes larger than memory (step 14.5.2): a table with keys still
  holds every key, and a change that removes rows or assigns a key column
  still rebuilds its indexes by reading the key columns.
- Compacting files with many deleted rows in place (keeping their order)
  beyond the rewrite rule above; files with fewer deleted than live rows
  keep their deletion vectors.
- Equality deletes and position delete files of other writers: tables
  written by other tools with those stay unreadable.
- Row lineage as a feature (`_row_id` columns): only the fields v3
  requires are written.
- Keeping an updated stored row in its place.

## Impact

- `src/exec/stored.zig`: `Place` gets its range length and deletion mask;
  `push` and `Cursor` skip deleted rows.
- `src/exec/table.zig`: `Rewrite` keeps parts of stored segments as
  masked segments; `src/exec/dml.zig`: changed stored rows are masked,
  their new versions appended at the end.
- `src/iceberg/`: format version 3, deletion vectors (Puffin files,
  Roaring bitmaps: new file `dv.zig`), delete manifests, reading them.
- `src/storage/changes.zig`, `replay.zig`: masked segments as kept runs
  and load runs; `tables.zig`, `checkpoint.zig`: the choice between
  deletion vectors and rewriting, files removed from the middle,
  restoring masks.
- No new dependency.
