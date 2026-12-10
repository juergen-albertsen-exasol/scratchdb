## Context

Since step 14.1 (design D3 of tables-from-files), `stored.push` reads a
run of a table's checkpointed rows row group by row group: per row group
it opens the data file, reads the byte range of each used column chunk
into a buffer from the session's accounting allocator, builds one
`parquet.ColumnReader` over each buffer, pushes batches, and frees the
buffers after the row group. Nothing is kept between queries. Decided
for step 14 in `ROADMAP.md`: the cache holds Parquet bytes per column
chunk (compressed, as on disk), counted against `memory_limit`; eviction
resists large one-off scans (SLRU or 2Q); system tables show contents
and hit rates; metadata (footers) stays in memory anyway
(`stored.File`, counted as table data since step 14.1).

The owner asked for this step to be explored and implemented on the
recommendations below without further questions (2026-12-10). Each
decision lists the alternatives with how other databases do it.

## Goals / Non-Goals

**Goals:** a column chunk a query read from a table's data file is not
read from disk again while it stays cached; the cache uses the memory
`memory_limit` leaves and gives it back before any statement would fail
or spill for it; a one-off scan does not evict repeatedly read chunks;
contents and hit rates through SQL.

**Non-Goals:** see the proposal (path-queried Parquet files, a decoded
tier, settings, DML and checkpoint reads, a disk tier, parallel access).

## Decisions

### D1: The cache's size is what the limit leaves

Cached chunks are allocated through the database's accounting allocator,
so they count in `used`. There is no size of its own: the cache grows on
every miss and shrinks on demand. `AccountingAllocator` gets a
`Reclaimer` (context and function): when an allocation would exceed the
limit, `reserve` first asks it to free at least the missing bytes, then
tries again; only then is the allocation refused (and `exceeded` set).
The cache frees unpinned entries in eviction order (D2). So a statement
never fails, and an operator never spills, for memory the cache holds;
the spill gauge (`Database.available`, which sizes spill budgets) counts
the evictable cache bytes as available. Lowering `memory_limit` trims
the cache at once; table data still bounds it from below as before.

Without a memory limit (the total memory cannot be found) nothing is
cached: there is nothing that would ever evict.

Alternatives:
- *A fixed share of `memory_limit`* (e.g. 25%), as PostgreSQL's
  `shared_buffers` is a fixed size (default 128 MB) and ClickHouse's
  caches have their own sizes (`uncompressed_cache_size`,
  `filesystem_cache` `max_size`): predictable, but memory is either idle
  or too small depending on the workload, and it is one more setting.
  Rejected.
- *DuckDB* keeps persistent table blocks in its buffer manager under the
  one `memory_limit` and evicts them when queries need memory (from
  documentation); SQL Server's buffer pool also grows and shrinks with
  memory pressure (from documentation). D1 is this model.

### D2: Segmented LRU, 80% protected

Two lists, most recently used first. A new entry goes to the head of
the probationary segment. A hit in the probationary segment moves it to
the head of the protected segment; a hit there moves it to the head.
After a promotion, while the protected segment holds more than 80% of
the cache's bytes, its tail moves to the head of the probationary
segment. Eviction takes the probationary tail first, then the protected
tail, skipping pinned entries (D4). A one-off scan only ever fills the
probationary segment and evicts its own chunks; chunks read twice stay
in the protected segment until it is all that is left.

Alternatives:
- *Plain LRU*: one large scan flushes everything. Rejected (decided).
- *2Q* (Johnson and Shasha): a FIFO for new entries plus a "ghost" list
  of recently evicted keys, promoting on a hit in the ghost list; it
  needs two size parameters and the ghost list's memory, and behaves
  like SLRU for scans. Rejected as more parts for the same effect.
- ClickHouse offers SLRU for its caches (`cache_policy = 'SLRU'`,
  `slru_size_ratio` default 0.5; from documentation); Caffeine's
  W-TinyLFU main space is an SLRU with 80% protected (from
  documentation), the split taken here; PostgreSQL uses clock sweep plus
  small ring buffers for large sequential scans (from documentation);
  DuckDB evicts least recently used blocks (from documentation).

### D3: Only query scans use the cache

`stored.push` (every query's table source, DML scans with row positions
included) reads through the cache. `stored.Cursor` (DML rewrites, key
index builds, the key merge of commits, checkpoint writes) reads
without it: those walk whole tables once, and filling the cache with
them would only evict chunks queries use.

### D4: Entries, keys, pinning, invalidation

An entry is one column chunk of one row group of one data file:
key (`stored.File.id`, row group, column index of the file), the bytes,
hits, its segment, list links and a pin count. `File.id` comes from a
process-wide counter, so a file opened again (after a restart, or a new
`stored.File` for the same path) is a different key, and no entry can
outlive the bytes it describes: data files are immutable once written
(Iceberg), and a file name is never reused.

A scan's `Group.open` looks each used chunk up: a hit pins the entry and
uses its bytes; a miss opens the file (once per row group), reads the
range into a fresh buffer and offers it to the cache, which takes it
over as a pinned probationary entry (or, if it cannot allocate the
entry, leaves the buffer to the scan, which frees it as before).
`Group.deinit` unpins. Pinned entries are never evicted: column readers
and the strings of pushed batches point into their bytes.

When a `stored.File` is freed (its table dropped, its rows rewritten,
the database closed), it drops its entries (`Cache.dropFile`); a pinned
one is freed at its last unpin. Each file remembers the cache it used.

### D5: SQL surface

- `scratchdb_memory()` gets `used_by_cache` (`BIGINT`, the bytes of
  cached chunks, included in `used`), after `used_by_tables`.
- `scratchdb_cache()`: one row per entry, ordered by file and row group
  and column: `catalog_name`, `schema_name`, `table_name`,
  `column_name` (`VARCHAR`; NULL when the file belongs to no table of a
  current snapshot, e.g. one an open transaction still reads),
  `file` (`VARCHAR`, the absolute path), `row_group` (`BIGINT`, from
  0), `bytes`, `hits` (`BIGINT`, reads after the first), `segment`
  (`'probationary'` or `'protected'`).
- `scratchdb_cache_stats()`: one row of `BIGINT`s: `entries`, `bytes`,
  `hits`, `misses`, `evictions` (since the database was opened; drops of
  a released file are no evictions). A hit rate is `hits / (hits +
  misses)`.

Table functions, like `scratchdb_memory()`, not `information_schema`
tables (which follow the standard). DuckDB has
`duckdb_external_file_cache()` (one row per cached range of an external
file) and `duckdb_memory()`; ClickHouse `system.filesystem_cache` and
the `CachedReadBufferReadFromCache*` events; PostgreSQL the
`pg_buffercache` extension and `pg_statio_*` hit counts (all from
documentation).

No setting: `memory_limit` sizes the cache (D1). A cap or an off switch
can come with the step 18 benchmark if it shows a need (DuckDB has
`enable_external_file_cache`; ClickHouse sizes each cache).

### D6: Files queried by path are not cached

A Parquet file in `FROM` can be rewritten by another program between
queries; caching it needs validation (size and modification time, or an
ETag on object storage), which DuckDB's external file cache does (from
documentation). Table files are immutable and their lifetime is known.
Path-queried files come with step 24, where remote reads make caching
pay.

### D7: Locking

The cache has its own `std.Io.Mutex`. Statements run one at a time today
(design D6 of transactions), but the reclaimer is called from inside any
allocation, also one the cache makes itself under its lock: `reclaim`
uses `tryLock` and frees nothing if the lock is taken, so it cannot
deadlock or change the lists while the cache is changing them. Chunk
buffers are allocated outside the lock, so a miss's own allocation can
reclaim. Counters are read under the lock.

## Risks / Trade-offs

- [Every allocation near the limit may call the reclaimer] → it frees at
  least what is missing, LRU entries first; with nothing evictable it
  returns at once.
- [`used` now includes the cache, so it reads high after scans] →
  `used_by_cache` shows how much of it is cache; `available` stays
  `memory_limit - used` as specified, and the spill gauge counts what is
  evictable.
- [An allocation of the cache's own entry fails under its lock] → the
  chunk stays uncached, the query is unaffected.
- [Entries of a file kept only by an open transaction show without
  names] → NULL names, by D5.

- [Measured at implementation (2026-12-10, Apple Silicon, release
  build, 20,000,000 rows of two `BIGINT` columns, Snappy `PLAIN` table
  files): a query over cached chunks took as long as the first one
  (about 0.35 s each), since decoding dominates and the operating
  system's page cache already held the file] → the cache pays off where
  reads are slow (cold disks, object storage in step 24), not on a warm
  local file system; whether a decoded tier or cheaper table-file
  encodings (step 14.3) should follow is for the step 18 benchmark.

## Migration Plan

None: nothing on disk changes.
