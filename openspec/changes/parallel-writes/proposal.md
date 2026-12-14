## Why

Steps 15.1 to 15.3 made queries use every core, but writing still runs
on one thread: `COPY ... TO`, the load files of large `INSERT` and
`CREATE TABLE ... AS` statements, and the data files of checkpoints
encode every value, build dictionaries and statistics, and compress
every page on the thread that receives the rows. On a 12-core Mac a
query over 10 million rows of a Parquet file takes 0.06 s at 12
threads, but `COPY` of the same rows to Parquet takes 0.63 s and to CSV
0.90 s: the encoding is nearly all of it. Step 15.4 encodes on several
threads.

## What Changes

- **`COPY ... TO`** (Parquet, CSV, JSON): the rows reaching the sink are
  cut into blocks (a Parquet row group of 122,880 rows, or 32,768 CSV
  or JSON lines); each full block is encoded and compressed by a task
  of its own while the next block fills, and blocks are written in
  order. Up to `threads` blocks are encoded at once.
- **Load files** of `INSERT` and `CREATE TABLE ... AS` (streaming loads)
  and **data files of checkpoints**: their row groups are encoded the
  same way. Checkpoints use the database-wide value of `threads` (`SET
  GLOBAL`, config file, default), since they also run after commits and
  at close, not for one session.
- **Files do not depend on the number of threads**: row groups keep
  their boundaries and order, so a file written at any number of
  threads holds the same bytes as one written at one thread.
- **Errors**: when rows cannot be written (an `INTERVAL` Parquet cannot
  hold), the error is that of the first such row, as with one thread.
- **Memory**: under a memory limit, a block starts while others are in
  flight only when the limit leaves room for it (from the largest block
  encoded so far), so writes that succeed on one thread do not fail at
  the limit on several.
- **Parquet writer**: split into an encoder of one row group and the
  file that appends encoded row groups in order.

Not part of this change (non-goals): writing several files or tables of
one checkpoint at once (tables are written one after another; each
file's row groups use every thread, which is where the time goes);
one file per thread (DuckDB's `PER_THREAD_OUTPUT`) or `COPY` to several
files; inserts into tables held in memory (they copy rows, which the
parallel query already feeds; no encoding to spread); parallel writes of
the write-ahead log.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `data-export`: "Writing on several threads" (added).
- `persistence`: "Table files written on several threads" (added).

## SQL surface

None new: the existing `threads` setting (sessions: `COPY` and loads;
`SET GLOBAL threads`: checkpoints) now also applies to writes.

## Dependencies

None.
