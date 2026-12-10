## Context

A table's version is a list of segments of up to `batch_size` rows; a
segment is held (vectors in memory) or stored (a `stored.Place`: a data
file and its first row there, design D1 of tables-from-files). `Dml`
collects row positions and new rows and builds the next version with
`table.Rewrite`, which shares untouched segments and copies the rows of
touched ones (reading stored ones through a `stored.Cursor`), so every
touched stored segment becomes a held one. The log records a rewrite as
runs (`keep` ranges of old positions, new `rows`, `load` ranges), and a
checkpoint of a version that did not only grow (`tables.unchangedRows`)
replaces every data file from the first changed one on (design D10 of
delete-and-update). Iceberg tables are format version 2, and reading
refuses delete files.

## Goals / Non-Goals

**Goals:** a change to stored rows holds a bit per row instead of the
rows; the log records it without row data; a checkpoint writes deletion
vectors instead of rewriting files, unless most rows of the changed files
are dead; opening restores the masks without reading rows; pyiceberg and
DuckDB read the tables.

**Non-Goals:** key indexes for tables larger than memory (14.5.2),
compaction of files with deletion vectors in place, equality deletes and
other writers' position delete files.

## Decisions

### D1: Merge-on-read with Iceberg v3 deletion vectors

Decided 2026-12-10 (the owner left the recommendation to the agent).
Copy-on-write (today, at checkpoints) costs a whole file per changed row;
merge-on-read records deleted positions and filters them when reading.
Iceberg v2 has position delete files (Parquet of path and position), v3
deletion vectors (a Roaring bitmap per data file in a Puffin file, at
most one live per data file); Delta Lake has deletion vectors, DuckLake
delete files, ClickHouse lightweight deletes a mask column, Snowflake
rewrites micro-partitions, PostgreSQL marks heap tuples dead (all from
documentation). Deletion vectors are small, need no Parquet writer per
delete, and one bitmap per file maps directly onto a per-segment mask.
The pinned readers support them: pyiceberg 0.12 reads `deletion-vector-v1`
blobs from Puffin files (`pyiceberg/table/deletion_vector.py`), and
DuckDB 2.0.1's `iceberg` extension reads format version 3 and
`deletion-vector-v1` blobs (strings in the extension binary; confirmed by
the conformance suite). Rejected: v2 position delete files (the fallback
if a reader had lacked v3 support), copy-on-write.

### D2: A stored segment's mask

`stored.Place` gets `span` (rows of the file it covers from `row`) and
`deleted: ?[]const u64` (a bit per row of the span, set = deleted, in the
segment's arena). `Segment.len` stays the number of visible rows (`span`
minus the set bits), so positions, `Version.rows` and every walk by
`len` are unchanged. `Segment.createStored` makes an unmasked one
(`span = len`), `createMasked` a masked one, `Segment.store` makes a
segment unmasked at its new place (a checkpoint wrote its visible rows).

`stored.push` joins segments into runs by `row + span`; a run with masks
gets one bitset over its rows, and each batch read is gathered
(`eval.gather`) to its live rows; row positions count visible rows. A
batch whose rows are all deleted is not pushed. `Cursor.columns` copies
only live rows. Row-group pruning is unchanged (deleted rows cannot
make a group pass).

### D3: Changes to stored rows

`Rewrite.keepRows(seg, from, n)` keeps visible rows of a segment: held
ones are copied as before; for a stored one the rows accumulate into a
pending mask of that segment (consecutive calls for the same segment
add to it), and the pending segment is emitted (`createMasked`, a new
lineage) when anything else is added or at `finish`; a segment whose
rows are all kept is shared, one with none kept is left out. `keep`
(replay of `keep` runs) uses it, so replay builds masks without reading
rows.

`Dml.finish`: for a held segment as before (copies in place). For a
stored segment, the rows between changed positions are kept with
`keepRows`, and the new versions of changed rows (`UPDATE`, `MERGE`,
upserts) are collected and appended after the last segment, in position
order. So an updated stored row moves to the end of the table. Why not
in place: the checkpoint appends new rows as new data files, which come
after all older files in row order (by sequence number), so keeping the
row in place in memory would change the order at reopening; splitting
segments around each updated row would also cost a segment per row.
PostgreSQL also may move an updated row: an `UPDATE` writes a new heap
tuple, in the same page when there is room, else wherever there is
space, so a sequential scan can return it elsewhere (from
documentation). DuckDB and SQLite keep it in place (tested: after
`UPDATE t SET i = i + 100 WHERE i = 1` on the rows 0 to 4, both return
`0,101,2,3,4`).

### D4: The log

`runsOf` matches a masked segment of the new version to the old segment
with the same file and row (and span) and emits a `mask` run (new run
kind 3: the old segment's first position, its row count, and a bit per
row: kept or not). Replay keeps each range of kept rows with
`Rewrite.keep`, which masks stored segments. One `keep` run per kept
range would take 17 bytes per deleted row (a `DELETE` of every tenth row
of 1,000,000 rows: 1.7 MB); a bit per row takes 125 KB for the whole
table. A masked load segment that is new in the commit (a load and a
delete in one transaction) is written as `load` runs of its live ranges;
an `insert`'s `load` changes are split the same way. No new record kind.

### D5: Iceberg format version 3

Every commit writes format version 3: `next-row-id` in the metadata;
`first-row-id` and `added-rows` in each snapshot; `first_row_id` in the
manifest list for data manifests (`null` for delete manifests). A data
manifest whose `first_row_id` is null (new, rewritten, or carried over
from a v2 table) gets the table's `next-row-id`, which then grows by the
manifest's added and existing rows; `added-rows` is the total (the
spec's rule for assigning row ids). A v2 table's metadata gets
`next-row-id` 0 at its first v3 commit (the spec's upgrade). Data file
records get `first_row_id`, `referenced_data_file`, `content_offset` and
`content_size_in_bytes` (field ids 142 to 145), null for data files.
Opening accepts format versions 1 to 3.

### D6: Deletion vectors in Iceberg

A deletion vector is a manifest entry of content 1 (position deletes) in
a delete manifest: `file_format` `PUFFIN`, `file_path` the Puffin file,
`referenced_data_file` the data file's location, `content_offset` and
`content_size_in_bytes` the blob, `record_count` its cardinality. The
Puffin file (`dv.zig`): magic `PFA1`, the blobs, then the footer (magic,
JSON payload, its length as 4 bytes little-endian, 4 flag bytes, magic);
blob metadata `type` `deletion-vector-v1`, `fields` `[2147483645]` (the
row position column), `snapshot-id` and `sequence-number` -1,
properties `referenced-data-file` and `cardinality`. A blob is its length
(4 bytes big-endian, of magic and bitmap), the magic `D1 D3 39 64`, the
bitmap in Roaring's portable 64-bit format (8-byte count of 32-bit
bitmaps, each a 4-byte key and a 32-bit portable bitmap, written without
run containers, cookie 12346; read also with them, cookie 12347), and a
CRC-32 of magic and bitmap (big-endian).

`Table.load` reads delete manifests: an entry of content 1 in `PUFFIN`
format with a referenced data file is that file's deletion vector
(`DataFile.dv`: Puffin path, offset, size, cardinality); two for one file
are invalid; other delete files are refused as before. `Change.deletes`
adds deletion vectors; a commit marks deleted every live vector whose
data file it removes or gives a new vector (one live vector per file).
The summary counts delete files and position deletes
(`added-delete-files`, `removed-delete-files`, `added-dvs`,
`removed-dvs`, `added-position-deletes`, `removed-position-deletes`,
`total-delete-files`, `total-position-deletes`), as Iceberg's Java
library does. A commit that only adds vectors (and removes files) is a
`delete`, with added data files an `overwrite`.

### D7: Deletion vectors or a rewrite at a checkpoint

`tables.write` first compares the version with the table's stored files
(`Stored.files`, in row order): it walks the segments while they are
stored in those files, in file order and increasing rows (masks allowed;
whole segments may be gone), then requires that no later segment refers
to them. Each file's deleted rows are the rows no segment shows. A file
whose count of deleted rows differs from its current vector's is
changed (rows are never undeleted, so a count equal means the same set).
If the walk fails (a held segment among stored ones, possible only after
a load across files), the checkpoint falls back to the rewrite of design
D10 of delete-and-update, with row counts of files minus their deleted
rows.

From the first changed file on, if its files hold at least as many
deleted rows (old vectors included) as live ones, those files are
replaced by one new file of the version's rows from that file's first
live row on (copy-on-write, rows in order). Otherwise each changed file
gets a new vector, or is removed when no row of it is left, and the
version's rows after the stored ones are appended as before (load files
linked, other rows written). The compaction of small files at the end
(design D5 of table-file-layout) applies only when no file changed.
Either way the rows of the table in Iceberg order are the version's rows
in order, so reopening keeps the order.

`Written` names the stored files kept (indexes, possibly not a prefix)
and the first version row the new files hold; `storeSegments` re-points
only the segments from that row on, onto the new files. The catalog
file's `rows` is the version's rows (live rows); `tables.open` checks it
against the files' record counts minus their vectors' cardinalities,
reads each vector and makes masked segments (a segment whose rows are all
deleted is left out). `sweep` keeps the Puffin files the kept versions
reference.

### D8: Testing

Session tests (they inspect the Iceberg directory): the snapshots of
deletes, updates, a file emptied, the rewrite rule, the upgrade of a v2
table; SQL logic tests with `load`/`restart` for results and order;
unit tests for Roaring and Puffin round trips (also a bitmap with run
containers written by hand), masked pushes and cursors, `Rewrite` masks,
`runsOf` of masked segments; the `iceberg` conformance case checks that
pyiceberg and DuckDB read a table with deletion vectors as scratchdb does.

## Risks / Trade-offs

- [Row order changes for updated stored rows] → recorded as breaking in
  the spec; SQL gives no order without `ORDER BY`.
- [Dead rows stay in files below the rewrite threshold] → at most as many
  as live ones in the changed files; compaction in place is a later step.
- [A mask per segment costs 256 bytes] → a 1,000,000-row table with
  deletes in every segment holds about 125 KB of masks.
- [Readers that do not support v3] → older tools cannot read tables
  written after this change; pyiceberg 0.12 and DuckDB 2.0.1 can.
- [Keys] → a delete still rebuilds key indexes by reading key columns
  (14.5.2).
