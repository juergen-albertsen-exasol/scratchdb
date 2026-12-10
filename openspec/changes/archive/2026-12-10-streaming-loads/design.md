## Context

An `INSERT` or `CREATE TABLE ... AS` runs its query into the insert sink
(`exec/insert.zig`), which checks each batch (`NOT NULL`, keys) and copies
it into private held segments; `finish` returns the next version. At
commit, `storage/changes.zig` computes what changed and the log encodes
every new row (`insert` records, `rows` runs of `rewrite` records); a
checkpoint writes the rows after the stored ones into one data file of
the table's Iceberg table and stores the segments (design D2 of
tables-from-files). Since step 14.1 a segment can be stored: no vectors,
its rows read from a `stored.File`.

The owner asked for this step to be proposed and implemented on the
recommendations below without further questions (2026-12-10).

## Goals / Non-Goals

**Goals:** a load larger than `memory_limit` succeeds with a data
directory; loaded rows are written to disk once (no rows in the log, no
second file at the checkpoint); the same results, order, constraints and
durability as before; nothing left behind by failures or crashes.

**Non-Goals:** see the proposal (DML and upserts, key indexes, write
settings, object storage).

## Decisions

### D1: When a statement loads: one row group of new rows

The insert sink starts as before. When the rows it has added reach
122,880 (`parquet.writer.row_group_rows`, a table file's row group) and
it was given a `Loader`, it switches: the new rows it holds are written
to the loader (not the rows of the table's partly filled last segment
that the first new segment copied), its segments are freed, and every
later batch goes to the loader after its checks. `finish` closes the
file and makes the new version: the old version's segments, unchanged
(the partly filled last one too), then stored segments of `batch_size`
rows over the load file.

DuckDB writes a row group of a large insert as soon as it is full
("optimistic writes"; from documentation), so its threshold is one row
group too. Rejected: every insert writes a file (one file per small
`INSERT`, many tiny files until compaction); a setting (step 19 decides
write settings together); several files per statement of a fixed size
(more references and links for nothing: a checkpoint keeps the file as
it is, and compaction handles small ones).

### D2: The loader is the storage layer's, behind an interface

`exec` cannot import `storage`, which knows the table file format (field
ids, Iceberg types, `INTERVAL` as text, nested values in the log's
encoding). So `exec.insert.Loader` is an interface (`ctx`, `write`,
`finish`), and `storage/loads.zig`'s `Writer` implements it with the
code checkpoints use (`tables.appendValue`, `table_file_options`, column
specs with field ids). The session gives one to the sink when the
target catalog has a data directory and is not detached.

The writer creates `<data dir>/loads/` if needed and the file
`<16 hex digits>.parquet` there through `fs.Output` (a temporary file
moved into place by `commit`, which syncs it), only at the first rows.
Constant vectors of nested types are flattened to one row before
encoding. `finish` writes the footer, commits the file, syncs the
directory `loads/`, and opens it as a `stored.File` (footer read back)
with the writer's column summaries (`parquet.writer.Summary`, bounds
copied into the file's arena). `deinit` aborts an unfinished file.

### D3: A load file deletes itself; the data directory holds the logged ones

`stored.File` gets `load: ?Load` (the summaries, and `delete`). When the
last reference to a load file goes and `delete` is set, `release`
deletes the file. So a failed statement (its version never made),
a rollback and a replaced or dropped table before commit delete the file
with the last segment that names it, without any list.

A commit that logs a reference to a load file makes the `Directory`
hold a reference (`Directory.loads`), so the file outlives every version
until a checkpoint no longer needs the log. After a checkpoint has
written its catalog file, the directory releases them all: the segments
were stored in the table's files (`storeSegments` re-points them), so
the load file goes as soon as no open transaction's older snapshot
lists one of its segments. `Directory.close` clears `delete` on the
files it holds before releasing them, since the log still names them.

Opening a data directory, after replay, deletes every entry of `loads/`
that no replayed record referenced: files of statements, rollbacks or
transactions a crash cut off, and temporary files of `fs.Output`.

### D4: The log references load files

A new change `load` (tag 9): table id, file reference, first row, row
count. A file reference is the file's name in `loads/` and per column
its summary (values, NULLs, size, whether bounds are known, the integer,
float and byte bounds). `changes.compute` splits the rows a table gained
into runs: held segments become `insert` changes (which now carry a row
range, `from` and `to`), stored segments of one load file whose rows
follow each other become one `load` change. A `rewrite` record gets a
third kind of run (2: a file reference, first row, count) for new rows in
a load file's segments, so `DELETE` or `UPDATE` after a load in the same
transaction copies only the segments it touches. Before the record is
written, `Directory.commit` syncs `loads/` (the files were synced when
written), so a durable record never names a file a crash could lose.

Replay opens each referenced file once per open (`State.loads`, by
name), appends stored segments of `batch_size` rows from its first row,
and rebuilds the table's key indexes over the new version
(`table.buildKeys`, reading the key columns; a duplicate is damage), as
a rewrite does. The opened files go to `Directory.loads`.

Rejected: logging the rows anyway and only skipping memory (the rows
would be written twice and a large load would fill the log); a
separate manifest of load files (a second file to keep consistent with
the log).

### D5: A checkpoint links load files into the Iceberg table

When a checkpoint appends to a table (no rewrite, no compaction), the
rows after the stored ones are split into pieces in row order: a run of
stored segments that covers a load file from its first to its last row
is a *linked* piece; the rows between such runs are *written* pieces,
each one data file as before (`writeDataFile` gets a row range). A
linked piece is hard-linked (`std.Io.Dir.hardLink`) from `loads/` to a
new data path of the table (`<location>/data/<uuid>.parquet`), and its
manifest entry takes the row count, the file size and the column
statistics from the file's summaries (`iceberg.schema.bounds`), as for a
written file. Where linking fails (a file system without hard links),
the piece's rows are written as a new file instead. All pieces are one
`append` snapshot, its files in row order; a table's data files of one
snapshot share their sequence number, so `inRowOrder` sorts stably and
the manifest keeps the order of `add`. When the checkpoint compacts or
rewrites, every row from the first replaced file on is written as one
file, load rows included (read through a cursor). On failure every file
the checkpoint created is deleted (links included).

`Written` returns the paths of all new files in row order, `newFiles`
opens each, and `storeSegments` re-points the load segments to the
linked file, which is the same inode. Iceberg readers see a data file
like any other; its `created_by` is scratchdb's.

Alternatives: rename instead of link (the log may still need the name
if the checkpoint fails before the catalog file); writing load files
straight into the table's `data/` directory (a table created in the
transaction has no location before its first checkpoint, and cleanup
deletes unreferenced files there).

### D6: Rebase shares stored segments

`table.rebase` (a commit's rows put after rows others committed
meanwhile) copied every row through a cursor. A whole stored segment is
now shared (retained) instead: the partly filled last held segment stays
partly filled, as after any stored segment (`Built.room` never refills a
stored one, and never appends to a stored last segment of its own list).
So a concurrent load stays on disk.

### D7: Accounting

Loaded rows are stored segments, so `Table.bytesHeld` counts only the
file's description (D6 of tables-from-files). The writer's buffers (one
row group of compressed pages per column, the dictionary) come from the
session's accounting allocator and count while the statement runs.

## Memory

The writer allocates through the session's `gpa` (accounting allocator):
the `fs.Output` buffer, the Parquet writer (per column a page, the
dictionary and the row group's compressed pages, freed per row group), a
scratch arena reset per batch. The opened `stored.File` belongs to the
segments (one reference each) and to `Directory.loads`.

## Risks / Trade-offs

- [A load of a table with keys still holds every key] → step 14.5.
- [A loaded row group of 122,880 rows is decoded again by each query]
  → as for checkpointed rows; the byte cache holds its chunks.
- [Several small load files until a checkpoint compacts] → bounded by
  the loads between two checkpoints; compaction merges small files at
  the table's end when the next checkpoint finds eight.
- [Hard links are not portable to every file system] → the copy
  fallback.

## Migration Plan

None: the log gains a tag and a run kind that older binaries refuse as
damage, as any newer record; a data directory without `loads/` is as
before.

## What implementation showed

- A load is not free of memory: the query that feeds it (here
  `generate_series`), the writer's row group of compressed pages per
  column, the dictionary, and the byte cache once queries read the file.
  Under a limit of 8 MiB a load of 2,000,000 `BIGINT` rows failed; the
  scenario therefore uses 16 MiB and 4,000,000 rows (32 MB of values,
  which fails without a data directory).
- `used_by_tables` counts every table of the database, so a scenario
  that checks it after a load needs a directory without other tables
  holding keys (the SLT file loads a second directory for it).
- Tests that relied on one large `CREATE TABLE ... AS` being held in
  memory (the memory-management test "Opening beyond the limit", the
  "Checkpointed rows do not count" scenario) now insert in steps of
  100,000 rows, below the threshold.
- `tables.write` keeps the rewrite and compaction paths as they were
  (one file from the first changed row on); only a plain append is split
  into pieces (`piecesOf`), so a load file is linked only when nothing
  before it in the append is rewritten.
