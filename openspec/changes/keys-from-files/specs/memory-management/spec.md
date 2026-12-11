## MODIFIED Requirements

### Requirement: Table data counts against the limit
The memory held by the rows and key indexes of every table SHALL count
against the limit. With a data directory, the rows a checkpoint wrote,
and the rows of load files (see the `persistence` spec, "Streaming
loads"), are read from files (see the `persistence` spec, "Tables read
from their files") and SHALL NOT count; their files' metadata (Parquet
footers) and the masks of their deleted rows (a bit per row of a changed
part of a data file) SHALL count, and the key indexes only with the keys
of rows held in memory (see the `persistence` spec, "Keys of stored
rows"). `DELETE`, `UPDATE`,
`MERGE` and `INSERT ... ON CONFLICT DO UPDATE` on such rows SHALL NOT
bring the rows they keep into memory; the new rows they add count until a
checkpoint writes them. A statement that adds table
data (`INSERT`, `CREATE TABLE ... AS`, `UPDATE`, `MERGE`, `ATTACH`, ...)
and would exceed the limit SHALL fail with category `resources` and a
message containing `memory limit`, and SHALL change nothing: no row
becomes visible and `CREATE TABLE ... AS` creates no table. Dropping a
table (`DROP TABLE`, `DROP SCHEMA ... CASCADE`, `CREATE OR REPLACE
TABLE`) SHALL release the memory its rows held.

#### Scenario: Insert beyond the limit
- **WHEN** in a database without a data directory, `SET GLOBAL memory_limit = '8MiB'`, `CREATE TABLE t (x BIGINT)`, `INSERT INTO t SELECT generate_series FROM generate_series(1, 100000)` and `INSERT INTO t SELECT generate_series FROM generate_series(1, 2000000)` are executed
- **THEN** the first insert returns `count = 100000`; the second fails with category `resources` and a message containing `memory limit`; `SELECT count(*) FROM t` returns `100000`

#### Scenario: Create table as beyond the limit
- **WHEN** in a database without a data directory, `SET GLOBAL memory_limit = '8MiB'` and `CREATE TABLE big AS SELECT generate_series FROM generate_series(1, 2000000)` are executed
- **THEN** the create fails with category `resources` and a message containing `memory limit`, and `SELECT * FROM big` fails with category `binding`

#### Scenario: Dropping a table releases its memory
- **WHEN** `CREATE TABLE d AS SELECT generate_series FROM generate_series(1, 100000)` is executed, `SELECT used_by_tables FROM scratchdb_memory()` is read, then `DROP TABLE d` is executed and `used_by_tables` is read again
- **THEN** the first value is at least `800000` (100000 BIGINT values) and the second is `0`; the same holds for `DROP SCHEMA ... CASCADE` and `CREATE OR REPLACE TABLE` with an empty table

#### Scenario: Empty table holds no memory
- **WHEN** `CREATE TABLE e (x BIGINT)` and `SELECT used_by_tables FROM scratchdb_memory()` are executed in a new database
- **THEN** the value is `0`

#### Scenario: Checkpointed rows do not count
- **WHEN** with a data directory, `CREATE TABLE t (x BIGINT)` and ten statements `INSERT INTO t SELECT generate_series FROM generate_series(<100000 k + 1>, <100000 (k + 1)>)` (for k = 0 to 9, each below the threshold of streaming loads) are executed, `SELECT used_by_tables >= 8000000 FROM scratchdb_memory()` is read, then `CHECKPOINT` is executed and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` is read
- **THEN** both results are `true`, and then `SET GLOBAL memory_limit = '4MiB'` succeeds and `SELECT sum(x) FROM t WHERE x > 999000` returns `999500500`

#### Scenario: Loaded rows do not count
- **WHEN** with a data directory, `CREATE TABLE u AS SELECT generate_series AS x FROM generate_series(1, 1000000)` is executed and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` is read
- **THEN** the result is `true`

#### Scenario: Changes to checkpointed rows do not count
- **WHEN** with a data directory, `CREATE TABLE c AS SELECT generate_series AS x FROM generate_series(1, 1000000)`, `CHECKPOINT` and `DELETE FROM c WHERE x % 3 = 0` are executed and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` is read
- **THEN** the result is `true`
