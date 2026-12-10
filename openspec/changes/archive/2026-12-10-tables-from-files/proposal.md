## Why

With a data directory, every table is still held in memory as a whole:
opening the directory loads each checkpointed table back from its
Parquet files, and the rows count against `memory_limit`. A table larger
than memory cannot be opened, and a checkpoint frees nothing. Step 14
("table data lives in files and memory caches it") starts with step
14.1 of `ROADMAP.md`: the rows a checkpoint wrote stay in the table's
files and queries read them from there.

## What Changes

- With a data directory, the rows of a table that a checkpoint wrote are
  no longer held in memory: a checkpoint drops them from memory once its
  catalog file is written, and opening the directory reads only the
  catalog file, each data file's footer and the key columns (for the key
  indexes), not the rows.
- Queries read those rows from the table's Parquet files: the byte ranges
  of the column chunks they use, row group by row group, skipping row
  groups whose statistics rule out the query's filter, as for Parquet
  files named in `FROM`. Rows written since the last checkpoint stay in
  memory, as before, until the next checkpoint.
- `used_by_tables` of `scratchdb_memory()`, and the check of `SET GLOBAL
  memory_limit` against table data, count only what is held in memory:
  rows written since the last checkpoint, key indexes and the files'
  metadata. So `memory_limit` can be lower than a checkpointed table.
- `DELETE`, `UPDATE`, `MERGE`, upserts and key checks read the rows they
  need from the files while they run (step 14.5 makes them work without
  rewriting whole data files).
- A data file that an open transaction still reads is not deleted by
  the cleanup of table files until no transaction reads it any more.

SQL surface: none new. The change is observable through
`scratchdb_memory()`, `SET GLOBAL memory_limit` and what queries can read
under a limit; results do not change.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: "Table data counts against the limit" (only data
  held in memory counts; checkpointed rows are read from files).
- `persistence`: new requirement "Tables read from their files";
  "Checkpoints" (opening no longer loads rows); "Cleanup of table files"
  (files still read by an open transaction stay).

## Non-goals

- A cache of table bytes in memory (step 14.2): every query reads the
  byte ranges it needs from the file again; the operating system's page
  cache is the only cache.
- Changes to how table files are written (step 14.3: dictionary
  encoding, page index, row-group size, compaction).
- Streaming `INSERT` and `CREATE TABLE ... AS` straight into files (step
  14.4): new rows go through memory and the log until the next
  checkpoint.
- `DELETE`/`UPDATE`/`MERGE` without reading and rewriting from the first
  changed data file on, and key indexes for tables larger than memory
  (step 14.5): key indexes stay in memory.
- Tables held in memory without a data directory: unchanged.

## Impact

- `src/exec/stored.zig` (new file in `exec`): stored data files of a
  table (footer, column mapping, read types), reading row ranges of them
  with pruning, converting values to the declared types, and loading a
  stored segment's rows for code that copies or indexes them.
- `src/exec/table.zig`: a segment is held in memory or stored (a file and
  a first row); `bytesHeld` counts only what memory holds; `Built.room`
  does not refill a stored segment; `Rewrite` and `buildKeys` load stored
  rows.
- `src/exec/pipeline.zig`: the table source reads stored runs through
  `stored.zig`; `bound.TableScan` gets `read` flags (`plan/joins.zig`,
  `plan/binder.zig`).
- `src/exec/scan.zig`: the statistics helpers become public.
- `src/storage/`: `tables.zig` builds stored versions at opening instead
  of loading rows and writes rows of stored segments; `checkpoint.zig`
  stores the segments a checkpoint wrote and keeps files in use;
  `changes.zig`, `replay.zig` load stored rows they encode or rewrite.
- `src/session/`: key merges load stored rows.
- No new dependency.
