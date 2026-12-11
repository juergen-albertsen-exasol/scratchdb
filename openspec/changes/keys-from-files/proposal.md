## Why

Since step 14.1 a table's checkpointed rows live in its Parquet data
files, not in memory, but its `PRIMARY KEY` and `UNIQUE` indexes still
hold a copy of every key: opening a data directory reads every key
column into hash tables, a `DELETE` (or an `UPDATE` of a key column)
rebuilds them by reading all key columns again, and a large load into a
table with keys keeps all its keys in the committed index. A table of a
billion rows with a `BIGINT` key needs well over 16 GB for its index
alone, which defeats tables larger than memory. Step 14.5.2 of
`ROADMAP.md` ("Key indexes larger than memory").

Decided 2026-12-11 (the owner asked to go ahead with the recommendation):
no key index of our own on disk. The in-memory index holds only the keys
of rows held in memory; keys of stored rows are checked by reading the
key columns of the data files, skipping row groups whose statistics rule
the new keys out. PostgreSQL enforces keys with a B-tree on disk; DuckDB
with an ART index in its database file, which its documentation has
said must fit in memory; Snowflake, BigQuery, Redshift and Databricks
declare keys without enforcing them; ClickHouse has no unique keys;
Exasol enforces a primary key only when it is enabled, off by default
(all from documentation).

## What Changes

- A table's committed key index holds the keys of the rows held in
  memory (rows since the last checkpoint), and may still hold keys of
  rows stored since; a checkpoint shrinks it to the held rows, and
  opening a data directory reads no key columns.
- An `INSERT` (and `CREATE TABLE ... AS` into nothing, `ON CONFLICT DO
  UPDATE` and `MERGE` inserts) checks its new keys against the stored
  rows of the version it inserts into once, at the end of the statement:
  it reads the key columns of row groups whose minimum and maximum
  overlap the range of the new keys, through the table byte cache.
  `ON CONFLICT DO NOTHING` checks each batch of rows the same way, since
  it must decide per row.
- `DELETE` no longer rebuilds key indexes from all key columns: only the
  held rows are indexed again. An `UPDATE` of a key column, `ON CONFLICT
  DO UPDATE` and `MERGE` index the held rows and check them against the
  stored rows.
- Commits check a transaction's new keys against the stored rows others
  committed since it began (loads, or rows a checkpoint stored in the
  meantime).
- After a commit that loaded rows into a table, its committed index no
  longer holds the loaded keys.

Constraint behavior is unchanged: the same statements succeed and fail
with the same messages. SQL surface: none new; observable through
`scratchdb_memory()` (`used_by_tables` stays small for tables with keys
after a checkpoint and after reopening).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `persistence`: "Tables read from their files" (opening reads no key
  columns; keys of stored rows are checked from the files).
- `memory-management`: "Table data counts against the limit" (key
  indexes count only for rows held in memory).

## Non-goals

- The keys a single statement or transaction adds are still held in
  memory until it commits (a load of a billion rows into a table with a
  key holds a billion keys while it runs); checking them by spilling is
  left for later.
- Bloom filters or page indexes for key checks: random keys (UUIDs)
  make every insert statement read the key columns of every row group.
- A key index of our own on disk (sorted key files, LSM).
- Point lookups by key for `UPDATE`, `DELETE` and `MERGE`.

## Impact

- `src/exec/keycheck.zig` (new file in `exec`): checks keys against
  stored rows.
- `src/exec/stored.zig`: `Reading.ranges` skips row groups by key range.
- `src/exec/table.zig`: `buildKeys` indexes held rows only; `indexHeld`.
- `src/exec/insert.zig`: the end-of-statement check and the per-batch
  check of `ON CONFLICT DO NOTHING`.
- `src/session/session.zig`, `transaction.zig`: rewrites, commits.
- `src/storage/checkpoint.zig`, `tables.zig`, `replay.zig`: shrinking
  indexes at checkpoints, no key columns read at opening or replay.
- No new dependency.
