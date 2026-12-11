## Why

scratchdb runs every query on one thread. Step 18 compares it with
DuckDB and ClickHouse, which use every core, so a single-threaded engine
would lose for reasons unrelated to the rest of its design; the server
(step 16) brings threads anyway. Step 15 of `ROADMAP.md` ("Parallel
execution", decided 2026-12-05: morsel-driven, results independent of
the number of threads) was split on 2026-12-11 into steps 15.1–15.4.
This change is step 15.1, "Parallel scans and aggregation": the
machinery every later sub-step uses (threads, morsels, ordered
hand-over, per-thread state, deterministic errors), and the two parts of
a query that dominate analytical workloads: reading and filtering a
source, and grouped aggregation. The owner asked to apply it with the
recommended options (2026-12-11).

## What Changes

- A session setting `threads` (`SET threads = 4`, `SET GLOBAL threads =
  4`, `RESET`, `SHOW threads`, the config file): the most threads one
  query uses; default the number of cores the process may use; an
  integer from 1 to 1024.
- A query level whose source is a Parquet scan or a table (also through
  derived tables, inlined CTEs and views that only filter and project)
  is cut into morsels: a Parquet row group, a run of a table's segments
  held in memory (about 122,880 rows), one row group of a table's data
  file. Threads take morsels in order and run the source, the filters
  and projections of those levels, and the first stage of the level
  (its filter and projection, or its window's inputs), each with its own
  state.
- Rows keep their order: a level's output without `ORDER BY` is the
  same, row for row, at any number of threads (as DuckDB's default
  `preserve_insertion_order`). Operators after the parallel part
  (`DISTINCT`, sort, window, `LIMIT`, joins, the result) receive the
  batches in morsel order, on one thread at a time.
- Grouped aggregation runs per thread: each thread aggregates its
  morsels into a table of its own; the tables are merged at the end in
  the order in which each group first appeared, so groups come out in the
  same order as with one thread. `DISTINCT` aggregates, aggregates that
  keep their rows (`string_agg`, `array_agg`, percentiles, `min`/`max`
  of lists and structs) and extension aggregates run on one thread
  behind the parallel scan. Under the memory limit, per-thread tables
  are merged early and the aggregation spills as before.
- Errors are the same at any number of threads: when rows of several
  morsels fail, the error of the first morsel in source order is
  reported.
- Shared state that worker threads touch is safe for threads: the
  Brotli dictionary is unpacked once; accounting, the byte cache and the
  zone cache already are.
- `zig build slt` runs the SQL logic tests twice: at 1 thread and at 4
  threads with morsels of one table segment (2,048 rows), so small test
  tables take the parallel paths.

Not part of this change (non-goals): parallel join build and probe,
`DISTINCT`, `INTERSECT`/`EXCEPT` (step 15.2); parallel sort and window
(step 15.3); parallel writes and checkpoints (step 15.4); a parallel
merge of aggregation tables (the merge runs on one thread); parallel
`VALUES`, `generate_series` and `unnest` sources; queries with
subqueries or extension functions in the parallel part, and DML
statements, which run on one thread; concurrent statements (sessions
still run one statement at a time per database: the server of step 16).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: a requirement "Parallel execution" (results,
  order and errors independent of the number of threads).
- `sql-admin`: a requirement "Threads setting"; "Listing settings"
  lists `threads`.

## SQL surface

The setting `threads` (`SET`, `SET GLOBAL`, `RESET`, `SHOW`,
`current_setting('threads')`, `information_schema.settings`, the config
file key `threads`). No new statements, functions or system tables.

## Dependencies

None. Threads come from Zig's standard library (`std.Io.Group` over the
database's `std.Io`).
