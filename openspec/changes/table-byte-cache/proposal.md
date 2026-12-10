## Why

Since step 14.1, a table's checkpointed rows are read from its Parquet
files by every query that uses them: each scan reads the column chunks'
byte ranges from disk again (the operating system's page cache helps,
but is outside `memory_limit` and knows nothing of scans). Step 14.2 of
`ROADMAP.md` keeps those bytes in memory, as decided in the "Hot and
cold data through caching" and "table data cache" rows: Parquet bytes
per column chunk, compressed as on disk, counted against `memory_limit`,
evicted so that one large scan does not push out the data that is used
again and again. The same layer later sits in front of object storage
(step 24).

## What Changes

- The column chunks that queries read from tables' data files are kept
  in memory and reused by later queries of any session. They count
  against `memory_limit` and use what tables, statements and results
  leave; when an allocation would exceed the limit, cached chunks no
  running scan uses are dropped first, so the cache never makes a query
  fail or spill.
- Eviction is segmented LRU: a chunk enters a probationary segment and
  moves to a protected one when it is read again; chunks leave from the
  probationary segment first, so a one-off scan does not evict chunks
  read repeatedly.
- `scratchdb_memory()` gains the column `used_by_cache`.
- New table function `scratchdb_cache()`: one row per cached column
  chunk (catalog, schema, table and column names, file, row group,
  bytes, hits, segment).
- New table function `scratchdb_cache_stats()`: one row with the
  cache's entries, bytes, hits, misses and evictions since the database
  was opened.

SQL surface: the column `used_by_cache` of `scratchdb_memory()`; the
table functions `scratchdb_cache()` and `scratchdb_cache_stats()`. No new
setting: `memory_limit` sizes the cache.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `memory-management`: new requirements "Table byte cache" and "Cache
  contents through SQL"; "Memory usage through SQL" gains
  `used_by_cache`.

## Non-goals

- Caching Parquet files queried by path (`FROM 'x.parquet'`,
  `read_parquet`): they can change underneath without the database
  knowing; with step 24's remote files (decided in design D6).
- A decoded (uncompressed or vector) tier: only if the step 18 benchmark
  shows decoding is the bottleneck (decided row "table data cache").
- A setting that caps or disables the cache, and a statement that
  empties it (design D5).
- Caching reads of DML rewrites, key index builds and checkpoints
  (design D3).
- A disk tier (step 24), thread-parallel access beyond a lock (step 15).

## Impact

- `src/exec/cache.zig` (new file in `exec`): the cache (SLRU lists,
  entries keyed by data file, row group and column, pinning, reclaim).
- `src/exec/stored.zig`: `File.id`, chunks of queries through the cache,
  a released file drops its entries.
- `src/exec/pipeline.zig`: `Env.cache`.
- `src/session/accounting.zig`: a reclaimer called before the limit
  refuses an allocation.
- `src/session/session.zig`: the cache in `Database`, the hook, the spill
  gauge counting evictable bytes, `scratchdb_memory()` and the new table
  functions (with `src/plan/binder.zig`).
- No new dependency.
