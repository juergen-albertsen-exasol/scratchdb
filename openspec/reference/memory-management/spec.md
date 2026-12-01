# memory-management Specification

## Purpose
Bounding the memory scratchdb uses, through SQL: one limit for the whole
process (`SET GLOBAL memory_limit`, `SHOW memory_limit`) that covers table data
and running queries, how sizes are written, what happens to inserts and queries
at the limit (failure with category `resources`, or spilling to temporary
files), and current usage (`scratchdb_memory()`). The limit counts the memory
DataFusion tracks, not the process's total memory use.
## Requirements
### Requirement: Process-wide memory limit
The system SHALL enforce one memory limit for the whole process, shared by all
sessions, covering both table data and the memory used by running queries. The
setting `memory_limit` SHALL be changed only with `SET GLOBAL memory_limit =
<size>` and SHALL take effect for all sessions, including sessions that are
already open. Its default SHALL be 80% of the machine's total memory, or of the
process's container (cgroup) memory limit if that is lower. `SET
datafusion.runtime.memory_limit` SHALL fail with category `binding` and a
message containing `SET GLOBAL memory_limit`.

#### Scenario: Limit applies to all sessions
- **WHEN** one session executes `SET GLOBAL memory_limit = '2GiB'` and a second session of the same database, opened before that statement, executes `SHOW memory_limit`
- **THEN** the second session's result is the single row `('memory_limit', '2.0 GiB')`

#### Scenario: Default limit
- **WHEN** a new database's session executes `SELECT memory_limit FROM scratchdb_memory()`
- **THEN** the value is 80% of the total memory available to the process (in bytes, rounded down)

#### Scenario: DataFusion's runtime limit is rejected
- **WHEN** `SET datafusion.runtime.memory_limit = '1G'` is executed
- **THEN** it fails with category `binding` and a message containing `SET GLOBAL memory_limit`

### Requirement: Memory sizes
A size SHALL be a string or an integer literal. A string SHALL hold a number
(integer or decimal) followed by an optional unit: none or `B` (bytes), `KB`,
`MB`, `GB`, `TB` (powers of 1000), `KiB`, `MiB`, `GiB`, `TiB` (powers of 1024),
or `%` (percent of the total memory defined in "Process-wide memory limit",
greater than 0 and at most 100). Units SHALL be case-insensitive and MAY be
separated from the number by spaces. A percentage SHALL be converted to bytes
when it is set. The result SHALL be rounded down to whole bytes and SHALL be at
least 1 MiB. `SHOW memory_limit` SHALL return the value in the largest binary
unit (`B`, `KiB`, `MiB`, `GiB`, `TiB`) in which it is at least 1, with one
decimal place, in a form that `SET GLOBAL memory_limit` accepts. An invalid
size SHALL fail with category `type` and a message containing the given value,
and SHALL leave the limit unchanged.

#### Scenario: Binary units
- **WHEN** `SET GLOBAL memory_limit = '4GiB'` and `SHOW memory_limit` are executed
- **THEN** the result is the single row `('memory_limit', '4.0 GiB')`

#### Scenario: Decimal units
- **WHEN** `SET GLOBAL memory_limit = '1gb'` and `SELECT memory_limit FROM scratchdb_memory()` are executed
- **THEN** the value is `1000000000`, and `SHOW memory_limit` returns `('memory_limit', '953.7 MiB')`

#### Scenario: Bytes as an integer
- **WHEN** `SET GLOBAL memory_limit = 268435456` and `SHOW memory_limit` are executed
- **THEN** the result is the single row `('memory_limit', '256.0 MiB')`

#### Scenario: Decimal number with a unit
- **WHEN** `SET GLOBAL memory_limit = '1.5 GiB'` and `SELECT memory_limit FROM scratchdb_memory()` are executed
- **THEN** the value is `1610612736`

#### Scenario: Percentage
- **WHEN** `SET GLOBAL memory_limit = '50%'` and `SELECT memory_limit FROM scratchdb_memory()` are executed
- **THEN** the value is half of the total memory available to the process (in bytes, rounded down)

#### Scenario: SHOW output is accepted by SET
- **WHEN** `SET GLOBAL memory_limit = '1gb'`, then `SET GLOBAL memory_limit = '953.7 MiB'` and `SHOW memory_limit` are executed
- **THEN** the result is the single row `('memory_limit', '953.7 MiB')`

#### Scenario: Invalid sizes
- **WHEN** each of `SET GLOBAL memory_limit = 'lots'`, `SET GLOBAL memory_limit = '4XB'`, `SET GLOBAL memory_limit = '-1GB'`, `SET GLOBAL memory_limit = '0'`, `SET GLOBAL memory_limit = '512KiB'`, `SET GLOBAL memory_limit = '0%'`, `SET GLOBAL memory_limit = '101%'` and `SET GLOBAL memory_limit = NULL` is executed after `SET GLOBAL memory_limit = '2GiB'`
- **THEN** each fails with category `type` and a message containing the given value (`NULL` for the last), and `SHOW memory_limit` still returns `('memory_limit', '2.0 GiB')`

### Requirement: Show the memory limit
`SHOW memory_limit` SHALL return one row with columns `name` and `value`, and
`SHOW ALL` SHALL contain a row whose `name` is `memory_limit` with the same
value. DataFusion's `datafusion.runtime.memory_limit` SHALL NOT appear in `SHOW
ALL`, and `SHOW datafusion.runtime.memory_limit` SHALL fail with category
`binding` and a message containing `memory_limit`.

#### Scenario: SHOW ALL lists the limit
- **WHEN** `SET GLOBAL memory_limit = '3GiB'` and `SHOW ALL` are executed
- **THEN** the result contains the row `('memory_limit', '3.0 GiB')` and no row whose `name` is `datafusion.runtime.memory_limit`

#### Scenario: DataFusion's runtime limit is not shown
- **WHEN** `SHOW datafusion.runtime.memory_limit` is executed
- **THEN** it fails with category `binding` and a message containing `memory_limit`

### Requirement: Table data counts against the limit
The memory held by the rows of every table SHALL count against the limit.
`INSERT` and `CREATE TABLE ... AS` that would make table data exceed the limit
SHALL fail with category `resources` and a message containing `memory limit`,
and SHALL change nothing: no row becomes visible and `CREATE TABLE ... AS`
creates no table. Dropping a table (`DROP TABLE`, `DROP SCHEMA ... CASCADE`,
`CREATE OR REPLACE TABLE`) SHALL release the memory its rows held.

#### Scenario: Insert beyond the limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `CREATE TABLE t (x BIGINT)`, `INSERT INTO t SELECT value FROM generate_series(1, 100000)` and `INSERT INTO t SELECT value FROM generate_series(1, 2000000)` are executed
- **THEN** the first insert returns `count = 100000`; the second fails with category `resources` and a message containing `memory limit`; `SELECT count(*) FROM t` returns `100000`

#### Scenario: Create table as beyond the limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `CREATE TABLE big AS SELECT value FROM generate_series(1, 2000000)` are executed
- **THEN** the create fails with category `resources` and a message containing `memory limit`, and `SELECT * FROM big` fails with category `binding`

#### Scenario: Dropping a table releases its memory
- **WHEN** `CREATE TABLE t AS SELECT value FROM generate_series(1, 100000)` is executed, `SELECT used_by_tables FROM scratchdb_memory()` is read, then `DROP TABLE t` is executed and `used_by_tables` is read again
- **THEN** the first value is at least `800000` (100000 BIGINT values) and the second is `0`

#### Scenario: Empty table holds no memory
- **WHEN** `CREATE TABLE e (x BIGINT)` and `SELECT used_by_tables FROM scratchdb_memory()` are executed in a new database
- **THEN** the value is `0`

### Requirement: Queries at the limit
Queries SHALL use only the memory that table data does not hold. A query whose
operators can spill to temporary files (sorting, grouped aggregation, joins)
SHALL spill instead of failing when it reaches the limit. A query that needs
more memory than is available and cannot spill SHALL fail with category
`resources` and a message containing `memory limit`; the failure SHALL NOT
change any table, and the memory the query held SHALL be released once its
execution has wound down (asynchronously, after the error is returned), so
that later statements can use it.

#### Scenario: Grouped aggregation spills under a small limit
- **WHEN** `SET GLOBAL memory_limit = '16MiB'` and `SELECT count(*) FROM (SELECT value % 2500000 AS k, count(*) FROM generate_series(1, 5000000) GROUP BY k)` are executed
- **THEN** the result is `2500000`

#### Scenario: Sort spills under a small limit
- **WHEN** `SET GLOBAL memory_limit = '16MiB'` and `SELECT value FROM generate_series(1, 5000000) ORDER BY value DESC` are executed
- **THEN** the result has 5000000 rows, the first is `5000000` and the last is `1`

#### Scenario: Query that cannot spill fails
- **WHEN** `SET GLOBAL memory_limit = '16MiB'` and `SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Recovery after a failed query
- **WHEN** the query in "Query that cannot spill fails" has failed, and then the query in "Grouped aggregation spills under a small limit" is executed under the same limit
- **THEN** the second query returns `2500000`, and once no statement is running, `SELECT used = used_by_tables FROM scratchdb_memory()` returns `true` (no memory is left held by the failed query)

### Requirement: Lowering the limit
`SET GLOBAL memory_limit` to a value below the memory held by table data SHALL
fail with category `resources`, a message containing `memory limit` and the
memory held by tables, and SHALL leave the limit unchanged. Memory held by
running queries SHALL NOT be considered.

#### Scenario: Limit below table data
- **WHEN** `CREATE TABLE t AS SELECT value FROM generate_series(1, 1000000)` (about 8 MB), then `SET GLOBAL memory_limit = '2MiB'` are executed
- **THEN** the set fails with category `resources` and a message containing `memory limit`, and `SHOW memory_limit` returns the previous value

#### Scenario: Limit above table data
- **WHEN** `CREATE TABLE t AS SELECT value FROM generate_series(1, 1000000)`, then `SET GLOBAL memory_limit = '64MiB'` are executed
- **THEN** the set succeeds and `SHOW memory_limit` returns `('memory_limit', '64.0 MiB')`

### Requirement: Memory usage through SQL
The table function `scratchdb_memory()` SHALL return exactly one row with the
`BIGINT` columns `memory_limit` (the current limit), `used` (memory currently
counted against the limit by tables and queries), `used_by_tables` (memory held
by table data) and `available` (`memory_limit - used`, at least 0), all in
bytes. Calling it with arguments SHALL fail with category `binding` and a
message containing `scratchdb_memory`.

#### Scenario: Columns and consistency
- **WHEN** `SET GLOBAL memory_limit = '1GiB'` and `SELECT memory_limit, used >= used_by_tables, available = memory_limit - used FROM scratchdb_memory()` are executed in a new database
- **THEN** the result is the single row `(1073741824, true, true)`

#### Scenario: Types
- **WHEN** `SELECT typeof(memory_limit), typeof(used), typeof(used_by_tables), typeof(available) FROM scratchdb_memory()` is executed
- **THEN** the result is `('BIGINT', 'BIGINT', 'BIGINT', 'BIGINT')`

#### Scenario: Arguments are rejected
- **WHEN** `SELECT * FROM scratchdb_memory(1)` is executed
- **THEN** it fails with category `binding` and a message containing `scratchdb_memory`

