## ADDED Requirements

### Requirement: Table byte cache
With a data directory, the system SHALL keep the column chunks that
queries read from tables' data files (see the `persistence` spec,
"Tables read from their files") in memory, as the bytes stored in the
file, and SHALL reuse them for later reads of the same chunk by any
session of the database instead of reading the file. Cached chunks SHALL
count against `memory_limit`. The cache SHALL have no size of its own:
when an allocation would exceed the limit, the system SHALL first drop
cached chunks that no running statement reads, least valuable first, and
a statement SHALL NOT fail or spill to temporary files for memory that
cached chunks hold. Lowering `memory_limit` SHALL drop cached chunks
until the memory in use fits, as far as possible. Without a memory limit
nothing SHALL be cached.

Eviction SHALL resist one-off scans (segmented LRU): a chunk enters the
`probationary` segment; a read of a chunk in that segment moves it to
the `protected` segment, which holds at most 80% of the cache's bytes
(beyond that, its least recently used chunks move back); chunks SHALL be
dropped from the probationary segment, least recently used first, before
any protected chunk is.

Only reads of queries (including the scans of `DELETE`, `UPDATE`,
`MERGE` and upserts) SHALL use the cache; Parquet files queried by path
(`FROM 'file.parquet'`, `read_parquet`), tables held in memory, and the
reads of checkpoints and of rebuilding key indexes SHALL NOT. A dropped
or rewritten table's cached chunks SHALL be released at the latest by
the next checkpoint after no statement reads them; a database opened
again starts with an empty cache.

DuckDB keeps table blocks in its buffer manager under `memory_limit` and
evicts them when queries need memory; PostgreSQL's `shared_buffers` is a
fixed size with ring buffers for large scans; ClickHouse sizes each cache
and offers SLRU eviction (from documentation).

#### Scenario: A repeated query reads from the cache
- **WHEN** with a data directory, `CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 1000000)` and `CHECKPOINT` are executed, then `SELECT sum(x) FROM t` twice, reading `SELECT misses, hits FROM scratchdb_cache_stats()` after each
- **THEN** both sums are `500000500000`, and the stats are `(9, 0)` after the first query and `(9, 9)` after the second (the file has nine row groups of one column)

#### Scenario: Cached bytes count as memory
- **WHEN** after that, `SELECT used_by_cache > 0, used >= used_by_tables + used_by_cache FROM scratchdb_memory()` is executed
- **THEN** the result is `(true, true)`

#### Scenario: Statements get memory from the cache
- **WHEN** after that (about 5 MB of chunks cached), `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 200000)` (which needs more than the 3 MiB the cache leaves, and fails alone under a limit of `3MiB`) are executed, then `SELECT evictions > 0 FROM scratchdb_cache_stats()`
- **THEN** the query returns `200000` and the result is `true`

#### Scenario: Lowering the limit trims the cache
- **WHEN** after the table's chunks are cached, `SET GLOBAL memory_limit = '2MiB'` and `SELECT used <= 2097152 FROM scratchdb_memory()` are executed, then `SELECT sum(x) FROM t`
- **THEN** the set succeeds, the result is `true`, and the sum is `500000500000`

#### Scenario: A one-off scan does not evict chunks read again
- **WHEN** with a data directory, `CREATE TABLE hot AS SELECT generate_series AS h FROM generate_series(1, 1000)` and `CREATE TABLE big AS SELECT generate_series AS b FROM generate_series(1, 3000000)` are checkpointed, `SET GLOBAL memory_limit = '8MiB'` is executed, `SELECT sum(h) FROM hot` is executed twice, then `SELECT sum(b) FROM big`, then `SELECT segment, hits FROM scratchdb_cache() WHERE table_name = 'hot'`
- **THEN** `big`'s sum is `4500001500000`, evictions were counted, and the row is `('protected', 1)`

#### Scenario: Not for files queried by path or tables in memory
- **WHEN** a database in memory executes `CREATE TABLE m AS SELECT 1 AS x`, `SELECT * FROM m`, `SELECT count(*) FROM 'testdata/people.parquet'` and `SELECT entries, bytes, hits, misses FROM scratchdb_cache_stats()`
- **THEN** the last result is `(0, 0, 0, 0)`

#### Scenario: Dropped tables leave the cache
- **WHEN** with a data directory, a checkpointed table `t` is read by `SELECT sum(x) FROM t`, then `DROP TABLE t` and `CHECKPOINT` are executed and `SELECT count(*) FROM scratchdb_cache()` and `SELECT used_by_cache FROM scratchdb_memory()`
- **THEN** both results are `0`

#### Scenario: Empty after opening
- **WHEN** with a data directory, a checkpointed table is read, then the database is closed and opened again, and `SELECT entries, hits, misses FROM scratchdb_cache_stats()` is executed
- **THEN** the result is `(0, 0, 0)`

### Requirement: Cache contents through SQL
The table function `scratchdb_cache()` SHALL return one row per cached
column chunk, ordered by file, row group and column, with the columns
`catalog_name`, `schema_name`, `table_name`, `column_name` (`VARCHAR`;
NULL when the chunk's file belongs to no table of a catalog's current
state), `file` (`VARCHAR`, the data file's absolute path), `row_group`
(`BIGINT`, numbered from 0 in the file), `bytes` (`BIGINT`), `hits`
(`BIGINT`, the reads of the chunk from the cache) and `segment`
(`VARCHAR`, `'probationary'` or `'protected'`). The table function
`scratchdb_cache_stats()` SHALL return exactly one row of `BIGINT`
columns: `entries` (cached chunks), `bytes` (their bytes, equal to
`used_by_cache` of `scratchdb_memory()`), `hits` (reads answered from
the cache), `misses` (reads that went to a file and were cached) and
`evictions` (chunks dropped to free memory), counted since the database
was opened. Calling either with arguments SHALL fail with category
`binding` and a message containing its name.

#### Scenario: Entries per column chunk
- **WHEN** with a data directory, `CREATE TABLE p (x BIGINT, y VARCHAR)`, `INSERT INTO p VALUES (1, 'a'), (2, 'b')`, `CHECKPOINT`, `SELECT sum(x) FROM p`, `SELECT x, y FROM p` and `SELECT catalog_name, schema_name, table_name, column_name, file LIKE '/%.parquet', row_group, bytes > 0, hits, segment FROM scratchdb_cache()` are executed
- **THEN** the rows are `('scratchdb', 'public', 'p', 'x', true, 0, true, 1, 'protected')` and `('scratchdb', 'public', 'p', 'y', true, 0, true, 0, 'probationary')`

#### Scenario: Stats agree with the entries
- **WHEN** after that, `SELECT s.entries = (SELECT count(*) FROM scratchdb_cache()), s.bytes = (SELECT sum(bytes) FROM scratchdb_cache()), s.bytes = m.used_by_cache, s.hits, s.misses, s.evictions FROM scratchdb_cache_stats() AS s, scratchdb_memory() AS m` is executed
- **THEN** the result is `(true, true, true, 1, 2, 0)`

#### Scenario: Types
- **WHEN** `SELECT typeof(entries), typeof(bytes), typeof(hits), typeof(misses), typeof(evictions) FROM scratchdb_cache_stats()` is executed
- **THEN** the result is `('BIGINT', 'BIGINT', 'BIGINT', 'BIGINT', 'BIGINT')`

#### Scenario: Arguments are rejected
- **WHEN** `SELECT * FROM scratchdb_cache(1)` and `SELECT * FROM scratchdb_cache_stats(1)` are executed
- **THEN** each fails with category `binding` and a message containing the function's name

## MODIFIED Requirements

### Requirement: Memory usage through SQL
The table function `scratchdb_memory()` SHALL return exactly one row with
the `BIGINT` columns `memory_limit` (the current limit; the largest
`BIGINT` without one), `used` (memory currently counted against the limit
by tables, the table byte cache, statements and results, the reading
statement included), `used_by_tables` (memory held by committed table
data), `used_by_cache` (the bytes of the column chunks in the table byte
cache, see "Table byte cache") and `available` (`memory_limit - used`,
at least 0), all in bytes. Calling it with arguments SHALL fail with
category `binding` and a message containing `scratchdb_memory`.

#### Scenario: Columns and consistency
- **WHEN** `SET GLOBAL memory_limit = '1GiB'` and `SELECT memory_limit, used >= used_by_tables, available = memory_limit - used, used_by_cache FROM scratchdb_memory()` are executed in a new database
- **THEN** the result is the single row `(1073741824, true, true, 0)`

#### Scenario: Types
- **WHEN** `SELECT typeof(memory_limit), typeof(used), typeof(used_by_tables), typeof(used_by_cache), typeof(available) FROM scratchdb_memory()` is executed
- **THEN** the result is `('BIGINT', 'BIGINT', 'BIGINT', 'BIGINT', 'BIGINT')`

#### Scenario: Arguments are rejected
- **WHEN** `SELECT * FROM scratchdb_memory(1)` is executed
- **THEN** it fails with category `binding` and a message containing `scratchdb_memory`
