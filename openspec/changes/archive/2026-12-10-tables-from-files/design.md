## Context

A table's rows are a `Version`: an immutable list of reference-counted
`Segment`s of up to `batch_size` rows, each with its vectors in its own
arena (design D2 of in-memory-tables). Snapshots, transactions and
statements share segments; `lineage` and `prefix` tell which rows two
versions share (design D4 of delete-and-update), which the log, commit
merges and checkpoints rely on. A checkpoint writes the rows a table
gained (or, after a rewrite, the rows from the first changed data file
on) into one Parquet data file of its Iceberg table; opening a data
directory loads every data file back into segments through the insert
sink. So all table data is in memory, twice in effect at a checkpoint.

## Goals / Non-Goals

**Goals:** rows a checkpoint wrote leave memory; queries read them from
the data files with the Parquet scan's byte ranges and row-group pruning;
everything that works on tables keeps working with the same results;
opening does not read rows (only footers and key columns).

**Non-Goals:** a byte cache (14.2), new write settings or compaction
(14.3), streaming loads (14.4), DML and keys without memory for the whole
table (14.5).

## Decisions

### D1: A segment is held in memory or stored

`Segment` gets `stored: ?Place` (`Place`: a `*stored.File` and the
segment's first row in that file). A stored segment has no vectors
(`columns` is empty and its arena holds nothing); `len`, `lineage` and
`prefix` stay. Being stored is a representation of the same immutable
rows, so a segment changes from held to stored *in place*: every version,
snapshot and transaction that lists it reads it from the file from then
on, and lineage logic (`unchangedPrefix`, `runsOf`, `Stored.layout`)
needs no change.

`stored.File` (new `exec/stored.zig`) describes one data file:
absolute path, the parsed footer, per table column the file column (by
field id) and the type it is read as (`tables.readType`), and the
declared types. It is reference counted by the segments that point to it
and by the data directory's list of the table's files (D5); its memory
(footer, names) comes from the database's accounting allocator and counts
as table data.

Alternatives considered:
- *A version as "stored prefix + segments"*: one object for the
  checkpointed rows, segments only after them. Rejected: a checkpoint
  would have to swap versions in the current snapshot, which every open
  transaction's base shares, and every lineage comparison
  (`appended`, commit merges, rewrites) would need a second kind of
  identity for the stored rows.
- *Row groups of 2,048 rows, one per segment*: makes a segment one row
  group, but small row groups compress badly and multiply footer and
  statistics size; row groups stay at the writer's 122,880 rows.

### D2: A checkpoint stores what it wrote, opening builds stored versions

After a checkpoint has written its catalog file, every table it wrote has
an ordered list of its data files with their row counts (the kept files,
then the new one). Its current version's segments are walked with their
first row: a segment whose rows lie within one data file becomes stored
at that file and row (a held segment frees its arena; a stored one is
re-pointed, since a rewrite may have replaced its file). A segment whose
rows span two files (a held last segment refilled after the previous
checkpoint, or rows across the boundary of a rewrite) stays held; at most
one per file boundary.

Opening a data directory no longer loads rows: per data file, in row
order, it reads the footer, checks the columns against the table, and
appends stored segments of `batch_size` rows (the last one of each file
possibly shorter). Key indexes are built by reading only the key columns
(D4); a duplicate key is damage as before. NOT NULL is no longer checked
at opening (the files mark such columns `required`); a value that cannot
be read back as its declared type fails the query that reads it, as
damage.

`Built.room` refills only a held last segment: after a stored last
segment, new rows start a new segment, so an insert never reads the
file. (Small inserts between checkpoints add one short segment per
checkpoint; compaction is step 14.3.)

### D3: Reading stored rows in a query

The table source (`pipeline`) walks the version's segments: a held one is
pushed as its batch, as before; consecutive stored segments of one file
whose rows follow each other form a run, which `stored.push` reads: per
row group overlapping the run, the byte ranges of the used columns'
chunks (`TableScan.read`, set by `joins.markRead` as for Parquet sources;
unused columns are constant NULL), one `ColumnReader` each, rows before
the run read and dropped, batches of at most `batch_size` rows converted
to the declared types (`TINYINT`/`SMALLINT` from `int`, `INTERVAL` from
its text, nested types from their encoding in `binary`, as loading did)
and pushed. With a filter and without row positions, a row group whose
statistics (`scan.rowGroupStats`, of the columns whose read type is the
declared type or an integer widening) show no row can pass is skipped;
DML scans (row positions) read every row. Memory: one row group's used
chunks and one decoded batch, as for Parquet files. A file opened per run
must still have the size its footer was read with, else `io` ("changed
while the query ran"); a missing file fails with `io` and its path.

Batches of a run do not align with segments; nothing downstream needs
that. Row positions (`pushWithPositions`) are the segment's first
position plus the row's offset in the run.

### D4: Code that copies or indexes rows loads them

`Rewrite.copyRows`/`keep` (DML rewrites, log replay), `buildKeys`, the
key merge of commits, the log encoding of new rows and the checkpoint
writer read segments' vectors. They go through `stored.Cursor`:
`columns(seg)` returns a held segment's vectors, or reads a stored
segment's rows into the cursor's own arena (valid until the next call),
keeping its column readers open while the next request continues where
the last one ended, and keeping the last segment it loaded (a rewrite
copies a segment's rows between changed ones in several calls), so
walking a version in order reads each row group once. A cursor can be limited to some columns (key columns for indexes).
Rows a transaction adds are always held (a segment is stored only after
a checkpoint of a snapshot that lists it), so `rebase` and the log's
`insert` records normally find held segments; the cursor covers them
anyway.

### D5: Files in use outlive cleanup

The directory keeps, per table, the list of its `stored.File`s
(`Stored.files`, holding a reference each). A file that leaves the list
(a rewrite replaced it, or its table was dropped) moves to the
directory's `retired` list with its table's location. Every call of
`Directory.checkpoint` (even with nothing to write) first releases
retired files that nothing else references any more, and sweeps their
tables; `tables.sweep` keeps every data file still on the retired list
(in use by an open transaction's snapshot). A dropped table's directory
is deleted only when no retired file of its location is left;
otherwise it is deleted by a later checkpoint, or at the next opening
(`removeUnlisted`). Without this, a transaction whose snapshot predates
two rewriting checkpoints would find its data file deleted.

Reference counts change only under the database lock (statements run one
at a time), as all catalog counts do.

### D6: Memory accounting

`Table.bytesHeld` counts held segments' arenas (as before), each stored
segment's struct, each distinct `stored.File`'s arena (footer) once per
run, and key indexes. So `used_by_tables` drops at a checkpoint, and
`SET GLOBAL memory_limit` may go below a checkpointed table's size.

## Risks / Trade-offs

- [Each query reads and decodes stored rows again] → step 14.2 adds the
  byte cache; the OS page cache helps meanwhile. A query over held rows
  is unchanged.
- [DML and key rebuilds of large stored tables read the whole table] →
  through a cursor, once, without holding it; step 14.5 makes them
  incremental.
- [Short segments after small inserts between checkpoints] → bounded by
  one per checkpoint per table; compaction in 14.3.
- [Unix deletion semantics are not relied on] → files are kept by the
  retired list, not by open handles, so the number of open files stays
  one per running scan.

## Migration Plan

None: the files and the catalog file are as before; only what memory
holds changes.
