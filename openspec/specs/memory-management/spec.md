# memory-management Specification

## Purpose
Bounding the memory a database holds, through SQL: one limit per
database (`SET GLOBAL memory_limit`, `SHOW memory_limit`, the config
file), how sizes are written, what happens to statements at the limit
(failure with category `resources`, nothing changed), table data under
the limit, lowering it, and current usage (`scratchdb_memory()`). The
limit counts what scratchdb allocates for the database (tables,
statements, results), not the process's resident size. Spilling sorts,
aggregations and joins to temporary files comes with steps 13.2–13.4
(reference capability `openspec/reference/memory-management/`).
## Requirements
### Requirement: Memory limit
The system SHALL enforce one memory limit per database, shared by all its
sessions and attached catalogs, covering table data, running statements
and their results: the memory scratchdb allocates for the database, not
the process's resident size (fixed parts of the engine, such as the
time-zone cache, are not counted). The global setting `memory_limit`
SHALL be changed only with `SET GLOBAL memory_limit = <size>` and `RESET
GLOBAL memory_limit` (see the `sql-admin` spec, "Setting scopes"), and
SHALL take effect for all sessions of the database, including sessions
that are already open. It MAY be given in the config file and SHALL be
saved in a data directory like every global setting. Its default SHALL
be 80% of the total memory available to the process: the machine's
memory, or the container's (cgroup) memory limit if that is lower,
rounded down to whole bytes; where the total memory cannot be found, the
default is no limit. While a data directory is opened the limit SHALL
NOT be enforced, so a database whose tables exceed it still opens.

PostgreSQL has no overall limit (`work_mem` per operation); DuckDB's
`memory_limit` defaults to 80% of the machine's memory; ClickHouse's
server limit to 90% (from documentation).

#### Scenario: Limit applies to all sessions
- **WHEN** session A executes `SET GLOBAL memory_limit = '2GiB'` and a second session B of the same database, opened before that statement, executes `SHOW memory_limit`
- **THEN** B's result is the single row `('memory_limit', '2.0 GiB')`

#### Scenario: Default limit
- **WHEN** a new database's session executes `SELECT memory_limit FROM scratchdb_memory()`
- **THEN** the value is 80% of the total memory available to the process (in bytes, rounded down)

#### Scenario: Global only
- **WHEN** `SET GLOBAL memory_limit = '2GiB'`, `SET memory_limit = '1GiB'` and `SHOW memory_limit` are executed
- **THEN** the second statement fails with category `binding` and a message containing `SET GLOBAL`, and `SHOW` returns `('memory_limit', '2.0 GiB')`

#### Scenario: Saved and from the config file
- **WHEN** a database with a data directory and a config file holding `memory_limit = "3GiB"` executes `SHOW memory_limit`, then `SET GLOBAL memory_limit = '1GiB'`, is closed and opened again with the same file, and executes `SELECT value, source FROM information_schema.settings WHERE name = 'memory_limit'`
- **THEN** `SHOW` returns `('memory_limit', '3.0 GiB')` and the row is `('1.0 GiB', 'SET GLOBAL')`

#### Scenario: Opening beyond the limit
- **WHEN** a database with a data directory executes `CREATE TABLE t AS SELECT generate_series FROM generate_series(1, 1000000)`, is closed and opened again with a config file holding `memory_limit = "2MiB"`, and executes `SET GLOBAL memory_limit = '64MiB'` and `SELECT count(*) FROM t`
- **THEN** the database opens, the set succeeds and the count is `1000000`

### Requirement: Memory sizes
A size SHALL be a string or an integer literal. A string SHALL hold a
number (integer or decimal) followed by an optional unit: none or `B`
(bytes), `KB`, `MB`, `GB`, `TB` (powers of 1000), `KiB`, `MiB`, `GiB`,
`TiB` (powers of 1024), or `%` (percent of the total memory defined in
"Memory limit", greater than 0 and at most 100). Units SHALL be
case-insensitive and MAY be separated from the number by spaces. An
integer literal is a number of bytes. A percentage SHALL be converted to
bytes when it is set. The result SHALL be rounded down to whole bytes and
SHALL be at least 1 MiB. `SHOW memory_limit` SHALL return the value as
`checkpoint_threshold` does: one decimal, truncated, in the largest
binary unit in which it is at least 1 (as DuckDB shows it), in a form
that `SET GLOBAL memory_limit` accepts and that shows the same again. An
invalid size SHALL fail with category `type` and a message containing
`memory_limit` and the given text, and SHALL leave the limit unchanged;
a value that is no string or integer literal (`NULL`, an expression)
SHALL fail with category `binding` and a message containing `string
literal`, as for `checkpoint_threshold`.

#### Scenario: Binary units
- **WHEN** `SET GLOBAL memory_limit = '4GiB'` and `SHOW memory_limit` are executed
- **THEN** the result is the single row `('memory_limit', '4.0 GiB')`

#### Scenario: Decimal units
- **WHEN** `SET GLOBAL memory_limit = '1gb'` and `SELECT memory_limit FROM scratchdb_memory()` are executed
- **THEN** the value is `1000000000`, and `SHOW memory_limit` returns `('memory_limit', '953.6 MiB')`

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
- **WHEN** `SET GLOBAL memory_limit = '1gb'`, then `SET GLOBAL memory_limit = '953.6 MiB'` and `SHOW memory_limit` are executed
- **THEN** the result is the single row `('memory_limit', '953.6 MiB')`

#### Scenario: Invalid sizes
- **WHEN** each of `SET GLOBAL memory_limit = 'lots'`, `'4XB'`, `'-1GB'`, `'0'`, `'512KiB'`, `'0%'` and `'101%'` is executed after `SET GLOBAL memory_limit = '2GiB'`
- **THEN** each fails with category `type` and a message containing the given text, and `SHOW memory_limit` still returns `('memory_limit', '2.0 GiB')`

#### Scenario: Not a literal
- **WHEN** `SET GLOBAL memory_limit = NULL` is executed after `SET GLOBAL memory_limit = '2GiB'`
- **THEN** it fails with category `binding` and a message containing `string literal`, and `SHOW memory_limit` still returns `('memory_limit', '2.0 GiB')`

### Requirement: Show the memory limit
`SHOW memory_limit` SHALL return one row with columns `name` and `value`,
and `SHOW ALL` and `information_schema.settings` SHALL contain a row
whose `name` is `memory_limit` with the same value, scope `global`.

#### Scenario: SHOW ALL lists the limit
- **WHEN** `SET GLOBAL memory_limit = '3GiB'` and `SHOW ALL` are executed
- **THEN** the result contains the row `('memory_limit', '3.0 GiB', 'SET GLOBAL')`

### Requirement: Table data counts against the limit
The memory held by the rows and key indexes of every table SHALL count
against the limit. A statement that adds table data (`INSERT`, `CREATE
TABLE ... AS`, `UPDATE`, `MERGE`, `ATTACH`, ...) and would exceed the
limit SHALL fail with category `resources` and a message containing
`memory limit`, and SHALL change nothing: no row becomes visible and
`CREATE TABLE ... AS` creates no table. Dropping a table (`DROP TABLE`,
`DROP SCHEMA ... CASCADE`, `CREATE OR REPLACE TABLE`) SHALL release the
memory its rows held.

#### Scenario: Insert beyond the limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `CREATE TABLE t (x BIGINT)`, `INSERT INTO t SELECT generate_series FROM generate_series(1, 100000)` and `INSERT INTO t SELECT generate_series FROM generate_series(1, 2000000)` are executed
- **THEN** the first insert returns `count = 100000`; the second fails with category `resources` and a message containing `memory limit`; `SELECT count(*) FROM t` returns `100000`

#### Scenario: Create table as beyond the limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `CREATE TABLE big AS SELECT generate_series FROM generate_series(1, 2000000)` are executed
- **THEN** the create fails with category `resources` and a message containing `memory limit`, and `SELECT * FROM big` fails with category `binding`

#### Scenario: Dropping a table releases its memory
- **WHEN** `CREATE TABLE d AS SELECT generate_series FROM generate_series(1, 100000)` is executed, `SELECT used_by_tables FROM scratchdb_memory()` is read, then `DROP TABLE d` is executed and `used_by_tables` is read again
- **THEN** the first value is at least `800000` (100000 BIGINT values) and the second is `0`; the same holds for `DROP SCHEMA ... CASCADE` and `CREATE OR REPLACE TABLE` with an empty table

#### Scenario: Empty table holds no memory
- **WHEN** `CREATE TABLE e (x BIGINT)` and `SELECT used_by_tables FROM scratchdb_memory()` are executed in a new database
- **THEN** the value is `0`

### Requirement: Queries at the limit
The system SHALL fail a statement that needs more memory than the limit
leaves with category `resources`, the message `memory limit exceeded` and a hint
naming `SET GLOBAL memory_limit`; the failure SHALL NOT change any table,
and the memory the statement held SHALL be released before the failure
is returned, so that later statements can use it. The result of a query
counts until it is released. Sorting, grouped aggregation and joins do
not spill to temporary files yet: at the limit they fail like any other
statement.

#### Scenario: Query that needs too much memory fails
- **WHEN** `SET GLOBAL memory_limit = '16MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Recovery after a failed query
- **WHEN** the query in "Query that needs too much memory fails" has failed, and then `CREATE TABLE r AS SELECT generate_series FROM generate_series(1, 100000)` and `SELECT used - used_by_tables < 1048576 FROM scratchdb_memory()` are executed under the same limit
- **THEN** the create succeeds and the result is `true` (no memory is left held by the failed query)

### Requirement: Lowering the limit
The system SHALL refuse a `SET GLOBAL memory_limit` or `RESET GLOBAL
memory_limit` to a value below the memory held by table data with category
`resources`, a message containing `memory limit` and both sizes, and
SHALL leave the limit unchanged. Memory held by running statements and
results SHALL NOT be considered. Raising the limit SHALL succeed even
when no memory is left under the current one.

#### Scenario: Limit below table data
- **WHEN** `SET GLOBAL memory_limit = '1GiB'`, `CREATE TABLE t AS SELECT generate_series FROM generate_series(1, 1000000)` (about 8 MB), then `SET GLOBAL memory_limit = '2MiB'` are executed
- **THEN** the set fails with category `resources` and a message containing `memory limit`, and `SHOW memory_limit` returns `('memory_limit', '1.0 GiB')`

#### Scenario: Limit above table data
- **WHEN** after that, `SET GLOBAL memory_limit = '64MiB'` is executed
- **THEN** the set succeeds and `SHOW memory_limit` returns `('memory_limit', '64.0 MiB')`

### Requirement: Memory usage through SQL
The table function `scratchdb_memory()` SHALL return exactly one row with
the `BIGINT` columns `memory_limit` (the current limit; the largest
`BIGINT` without one), `used` (memory currently counted against the limit
by tables, statements and results, the reading statement included),
`used_by_tables` (memory held by committed table data) and `available`
(`memory_limit - used`, at least 0), all in bytes. Calling it with
arguments SHALL fail with category `binding` and a message containing
`scratchdb_memory`.

#### Scenario: Columns and consistency
- **WHEN** `SET GLOBAL memory_limit = '1GiB'` and `SELECT memory_limit, used >= used_by_tables, available = memory_limit - used FROM scratchdb_memory()` are executed in a new database
- **THEN** the result is the single row `(1073741824, true, true)`

#### Scenario: Types
- **WHEN** `SELECT typeof(memory_limit), typeof(used), typeof(used_by_tables), typeof(available) FROM scratchdb_memory()` is executed
- **THEN** the result is `('BIGINT', 'BIGINT', 'BIGINT', 'BIGINT')`

#### Scenario: Arguments are rejected
- **WHEN** `SELECT * FROM scratchdb_memory(1)` is executed
- **THEN** it fails with category `binding` and a message containing `scratchdb_memory`

