## Why

Since step 14.1, queries read a table's checkpointed rows from its
Parquet data files, and only rows committed since the last checkpoint are
held in memory. A large `INSERT` or `CREATE TABLE ... AS` still holds all
of its rows in memory until the statement ends, writes them all into the
write-ahead log at commit, and holds them until a checkpoint writes them
again. So a load larger than `memory_limit` fails with `resources` even
with a data directory, and every loaded row is written to disk twice.
Step 14.4 of `ROADMAP.md` ("Streaming loads") lets such statements write
Parquet files directly and commit them atomically.

## What Changes

- With a data directory, an `INSERT` or `CREATE TABLE ... AS` whose new
  rows reach one row group of a table file (122,880 rows) writes its rows
  into a *load file*, a Parquet file in the data directory's new
  subdirectory `loads/`, encoded as table files are, while the statement
  runs. Its rows are checked (`NOT NULL`, keys) as before; once written,
  they are no longer held in memory but read from the file, as stored rows
  are. Smaller statements, and databases in memory, work as before.
- A commit writes a reference to each load file (its name, the rows used
  and the file's column statistics) into the log instead of its rows; the
  file is synced before the log record. Replay opens the files again.
- A checkpoint adds a load file to its table's Iceberg table as a data
  file as it is (a hard link into the table's `data/` directory; a copy of
  its rows where the file system refuses links), so loaded rows are
  written once. An `append` snapshot may therefore list several data
  files.
- Load files are deleted when nothing needs them any more: a failed
  statement or a rollback deletes its file at once; a committed one goes
  after a checkpoint has taken its rows, once no open transaction reads
  it; opening a data directory deletes every file in `loads/` the log does
  not reference (left by a crash).
- A commit that is rebased onto rows others committed meanwhile shares
  its loaded rows instead of copying them into memory.

SQL surface: none new. Observable through `memory_limit` (a load larger
than memory succeeds with a data directory), `scratchdb_memory()` (loaded
rows do not count as `used_by_tables`), the size of `scratchdb.wal`, the
files under `loads/` and the data files of a table's Iceberg snapshots.
A setting for the threshold is left for step 19 (write settings).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `persistence`: new requirement "Streaming loads"; "Tables as Iceberg
  tables" (an `append` snapshot may list several data files, load files
  added as they are) and "Tables read from their files" (loaded rows are
  read from their load file before any checkpoint) modified.
- `memory-management`: "Table data counts against the limit" (loaded rows
  do not count).

## Non-goals

- `INSERT ... ON CONFLICT DO UPDATE`, `MERGE`, `UPDATE` and `DELETE` keep
  building their new rows in memory (step 14.5).
- Key indexes stay in memory (step 14.5): a load into a table with keys
  still holds every key.
- Sorting or clustering loaded rows, other row-group sizes, a setting for
  the threshold (step 19).
- Several load files per statement, or files of a fixed size: a statement
  writes one file, whatever its size.
- Writing loads to object storage (step 24).

## Impact

- `src/exec/insert.zig`: the insert sink hands rows to a `Loader` once
  they reach the threshold and builds stored segments over the finished
  file.
- `src/exec/stored.zig`: a `File` knows when it is a load file (the
  writer's column summaries) and deletes itself when its last reference
  goes.
- `src/exec/table.zig`: `rebase` shares stored segments.
- `src/storage/loads.zig` (new file in `storage`): the writer of load
  files; `storage/changes.zig`, `log.zig`, `replay.zig`: the `load`
  change and load runs of rewrites; `storage/directory.zig`: references
  to logged load files, cleanup of `loads/` at opening;
  `storage/tables.zig`, `checkpoint.zig`: several new data files per
  append, load files linked.
- `src/session/session.zig`: inserts into a catalog with a data directory
  get a loader.
- No new dependency.
