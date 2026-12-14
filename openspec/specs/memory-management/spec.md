# memory-management Specification

## Purpose
Bounding the memory a database holds, through SQL: one limit per
database (`SET GLOBAL memory_limit`, `SHOW memory_limit`, the config
file), how sizes are written, what happens to statements at the limit
(failure with category `resources`, nothing changed), table data under
the limit (with a data directory, checkpointed rows are read from their
files and do not count, step 14.1), lowering it, and current usage
(`scratchdb_memory()`). The
limit counts what scratchdb allocates for the database (tables,
statements, results), not the process's resident size. Sorts (step
13.2), grouped aggregation, `DISTINCT` and set operations (step 13.3;
the distinct values of `DISTINCT` aggregates of groups held in memory,
step 15.5) spill to temporary files in `temp_directory` instead of failing, as do
hash joins (step 13.4) and windows (step 13.5), capped by
`max_temp_directory_size` (step 13.6). With a data directory, the
column chunks queries read from tables' files are cached in the memory
the limit leaves, with scan-resistant eviction, and shown by
`scratchdb_cache()` and `scratchdb_cache_stats()` (step 14.2)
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

### Requirement: Queries at the limit
The system SHALL fail a statement that needs more memory than the limit
leaves with category `resources`, the message `memory limit exceeded` and a hint
naming `SET GLOBAL memory_limit`; the failure SHALL NOT change any table,
and the memory the statement held SHALL be released before the failure
is returned, so that later statements can use it. The result of a query
counts until it is released. Sorts spill to temporary files instead of
failing (see "Sorts spill to temporary files"), and so do grouped
aggregation, `DISTINCT` and set operations (see "Aggregation, DISTINCT
and set operations spill to temporary files"), hash joins (see "Hash
joins spill to temporary files") and windows (see "Windows spill to
temporary files").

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

### Requirement: Sorts spill to temporary files
The sort of `ORDER BY` SHALL NOT fail at the memory limit when its rows
do not fit: it SHALL write sorted runs of them to temporary files in
`temp_directory` (see "Temporary directory") and merge them, returning
the same rows in the same order as without the limit (rows equal in
every sort key in any order, as always). This SHALL hold for an `ORDER
BY` without `LIMIT`, with `LIMIT` and `OFFSET`, and before `DISTINCT
ON`, for every column type, NULLs placed as the sort key says. Memory
the query holds outside the sort (its result, aggregation, joins,
windows) SHALL still count against the limit. The temporary files of a
statement SHALL be gone when the statement ends, whether it succeeds or
fails, and SHALL NOT appear as files in `temp_directory` while it runs.
All of this SHALL hold at any number of threads (see the
`query-execution` spec, "Parallel execution"): rows equal in every
sort key SHALL then come in the same order as with one thread.
Without spilling (`temp_directory = ''`), a sort at the limit SHALL fail
as "Queries at the limit" says.

#### Scenario: Sort spills under a small limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT generate_series FROM generate_series(1, 2000000) ORDER BY generate_series DESC LIMIT 1 OFFSET 1999999` are executed
- **THEN** the result is the single row `1`

#### Scenario: Several columns, strings and NULLs
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT k, s FROM (SELECT CASE WHEN generate_series % 7 = 0 THEN NULL ELSE generate_series % 1000 END AS k, 'row ' || generate_series AS s FROM generate_series(1, 2000000)) ORDER BY k NULLS FIRST, s DESC LIMIT 2 OFFSET 285713` are executed
- **THEN** the rows are `(NULL, 'row 1000006')` and `(0, 'row 999000')`: the 285,714 rows with a NULL key come first, the last of them `'row 1000006'` (its strings in descending byte order), then the key `0` with its largest string

#### Scenario: Lists are sorted across runs
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT l FROM (SELECT [generate_series % 10, generate_series] AS l FROM generate_series(1, 1000000)) ORDER BY l LIMIT 1 OFFSET 100000` are executed
- **THEN** the result is the single row `[1, 1]`

#### Scenario: DISTINCT ON over a spilled sort
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT DISTINCT ON (k) k, v FROM (SELECT generate_series % 3 AS k, generate_series AS v FROM generate_series(1, 2000000)) ORDER BY k, v DESC` are executed
- **THEN** the rows are `(0, 1999998)`, `(1, 1999999)` and `(2, 2000000)`

#### Scenario: Export of a spilled sort
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `COPY (SELECT generate_series AS v FROM generate_series(1, 2000000) ORDER BY v DESC) TO '<dir>/sorted.parquet'` and `SELECT v FROM '<dir>/sorted.parquet' LIMIT 3` are executed
- **THEN** the copy returns `count = 2000000` and the rows are `2000000`, `1999999` and `1999998`

#### Scenario: An empty input does not spill
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT generate_series FROM generate_series(1, 0) ORDER BY generate_series` are executed
- **THEN** the result has no rows

#### Scenario: Spilling turned off
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = ''` and the query of "Sort spills under a small limit" are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: A failure while spilling leaves nothing behind
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = '<dir>'` and `SELECT generate_series, 1 / (generate_series - 1999999) FROM generate_series(1, 2000000) ORDER BY generate_series` are executed, and then the entries of `<dir>` are listed
- **THEN** the query fails with category `execution` (division by zero) and `<dir>` has no entries

#### Scenario: Other operators still count
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT generate_series FROM generate_series(1, 2000000) ORDER BY generate_series` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit` (the sort spills, but its 2,000,000-row result does not fit)

#### Scenario: Sort spills on several threads
- **WHEN** `CREATE TABLE u AS SELECT generate_series AS x FROM generate_series(1, 200000)`, `SET threads = 4`, `SET GLOBAL memory_limit = '24MiB'` and `SELECT x, length(p) FROM (SELECT x, repeat('p', 100) || x AS p FROM u) ORDER BY x % 1000, x DESC LIMIT 2 OFFSET 199` and `SELECT count(*), sum(x) FROM (SELECT x FROM (SELECT x, repeat('p', 100) || x AS p FROM u) ORDER BY p)` are executed
- **THEN** the first result is `(1000, 104)`, `(199001, 106)` in this order, and the second `(200000, 20000100000)`

### Requirement: Temporary directory
The global setting `temp_directory` SHALL name the directory that
temporary files go to. Its default SHALL be the subdirectory `tmp` of
the data directory for a database with one, else the operating
system's temporary directory: the environment variable `TMPDIR` when it
is set and not empty, else `/tmp`. It SHALL be changed with `SET GLOBAL
temp_directory = '<path>'` and `RESET GLOBAL temp_directory`, set in
the config file, and saved in a data directory like every global
setting. A relative path SHALL be resolved against the working
directory when set (against the config file's directory in a config
file), and `SHOW temp_directory` SHALL return the absolute path. The
empty string SHALL turn spilling off, and `SHOW` SHALL then return
`''`. A value that is not a string literal SHALL fail with category
`binding` and a message containing `temp_directory`. The directory
SHALL NOT be checked when set; it SHALL be created, with missing
parents, when a statement first needs it. When it cannot be created or
written, the statement SHALL fail with category `io` and a message
containing `temp_directory` and the path, and SHALL change nothing.

#### Scenario: Default in memory
- **WHEN** `SHOW temp_directory` is executed in a database held in memory while `TMPDIR` is `/var/tmp/x/`
- **THEN** the result is `('temp_directory', '/var/tmp/x')`

#### Scenario: Default with a data directory
- **WHEN** `SELECT current_setting('temp_directory') = current_setting('data_dir') || '/tmp'` is executed in a database with a data directory
- **THEN** the result is `true`

#### Scenario: Set, shown and reset
- **WHEN** `SET GLOBAL temp_directory = '/var/tmp/spill'`, `SHOW temp_directory`, `RESET GLOBAL temp_directory` and `SELECT current_setting('temp_directory') <> '/var/tmp/spill'` are executed
- **THEN** `SHOW` returns `('temp_directory', '/var/tmp/spill')` and the last result is `true`

#### Scenario: Turned off
- **WHEN** `SET GLOBAL temp_directory = ''` and `SHOW temp_directory` are executed
- **THEN** the result is `('temp_directory', '')`

#### Scenario: Not a string
- **WHEN** `SET GLOBAL temp_directory = 5` and `SET GLOBAL temp_directory = NULL` are executed
- **THEN** each fails with category `binding` and a message containing `temp_directory`

#### Scenario: Created when needed
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = '<dir>/a/b'` (not existing) and the query of "Sort spills under a small limit" are executed
- **THEN** the result is `1` and `<dir>/a/b` exists and is empty

#### Scenario: Unusable directory
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = '<file>/sub'` where `<file>` is a regular file, and the query of "Sort spills under a small limit" are executed
- **THEN** the query fails with category `io` and a message containing `temp_directory` and `<file>/sub`

### Requirement: Aggregation, DISTINCT and set operations spill to temporary files
The system SHALL NOT fail grouped aggregation (`GROUP BY`, also with
`GROUPING SETS`, `ROLLUP` and `CUBE`), `SELECT DISTINCT`, `UNION`,
`DISTINCT ON` without `ORDER BY`, `INTERSECT` and `EXCEPT` (with and
without `ALL`) at the memory limit because of the number of groups or
distinct rows they see, nor a `DISTINCT` aggregate (`count(DISTINCT x)`,
`sum(DISTINCT x)`, ...), with or without `GROUP BY`, because of the
number of distinct values it sees, also within one group:
they SHALL write the rows (or, for `DISTINCT` aggregates of groups kept
in memory, the group's distinct values) they cannot keep to temporary
files in `temp_directory` and finish them after their input has ended,
returning the same rows as without the limit, for every aggregate
function, `FILTER`, NULL arguments and `DISTINCT` aggregates included.
The rows MAY come in a different order (no order is promised without
`ORDER BY`); `DISTINCT ON` and `DISTINCT` SHALL still keep the first row
of each group in input order. A single group whose aggregates need more
memory than the limit leaves (an `array_agg` over every row) SHALL still
fail as "Queries at the limit" says. The temporary files SHALL be gone
when the statement ends, as for sorts. Without spilling (`temp_directory
= ''`), these operators SHALL fail at the limit as "Queries at the limit"
says. All of this SHALL hold at any number of threads (see the
`query-execution` spec, "Parallel execution").

#### Scenario: Grouped aggregation spills under a small limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(c) FROM (SELECT generate_series % 500000 AS k, count(*) AS c FROM generate_series(1, 2000000) GROUP BY k)` are executed
- **THEN** the result is `(500000, 2000000)`

#### Scenario: String keys and a NULL group
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*) AS groups, sum(n) AS rows, count(*) FILTER (WHERE k IS NULL) AS nulls, max(n) FILTER (WHERE k IS NULL) AS null_rows FROM (SELECT CASE WHEN generate_series % 7 = 0 THEN NULL ELSE 'key ' || (generate_series % 300000) END AS k, count(*) AS n FROM generate_series(1, 1000000) GROUP BY k)` are executed
- **THEN** the result is `(300001, 1000000, 1, 142857)`: one NULL group with every seventh row

#### Scenario: Aggregates that keep every row
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT k, s, t FROM (SELECT generate_series % 50000 AS k, string_agg(generate_series::VARCHAR, ',' ORDER BY generate_series DESC) AS s, string_agg(generate_series::VARCHAR, ',') AS t FROM generate_series(1, 300000) GROUP BY k) WHERE k = 4242`, and `SELECT count(*), sum(len(a)), sum(m) FROM (SELECT generate_series % 50000 AS k, array_agg(generate_series) AS a, median(generate_series) AS m FROM generate_series(1, 300000) GROUP BY k)` are executed
- **THEN** the first result is `(4242, '254242,204242,154242,104242,54242,4242', '4242,54242,104242,154242,204242,254242')` (input order kept without `ORDER BY`) and the second `(50000, 300000, 7500025000.0)`

#### Scenario: DISTINCT aggregates
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(d), sum(s) FROM (SELECT generate_series % 200000 AS k, count(DISTINCT generate_series % 3) AS d, sum(DISTINCT generate_series % 2) AS s FROM generate_series(1, 1000000) GROUP BY k)` are executed
- **THEN** the result is `(200000, 600000, 100000)`

#### Scenario: DISTINCT aggregates with many values in few groups
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(c), sum(s) FROM (SELECT generate_series % 1000 AS g, count(DISTINCT generate_series) AS c, sum(DISTINCT generate_series % 3) AS s FROM generate_series(1, 2000000) GROUP BY g)` are executed
- **THEN** the result is `(1000, 2000000, 3000)`: each group's 2,000 values counted once, and its remainders 0, 1 and 2 summed once

#### Scenario: DISTINCT aggregates without GROUP BY
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(DISTINCT generate_series), sum(DISTINCT generate_series % 1000), count(*) FROM generate_series(1, 2000000)` are executed
- **THEN** the result is `(2000000, 499500, 2000000)`

#### Scenario: DISTINCT aggregates with FILTER and NULLs
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(DISTINCT generate_series) FILTER (WHERE generate_series % 2 = 0), count(DISTINCT CASE WHEN generate_series % 3 = 0 THEN NULL ELSE generate_series END), sum(generate_series) FROM generate_series(1, 2000000)` are executed
- **THEN** the result is `(1000000, 1333334, 2000001000000)`: rows the `FILTER` drops and NULL values are not counted

#### Scenario: Grouping sets
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(n), sum(gr) FROM (SELECT a, b, count(*) AS n, grouping(a, b) AS gr FROM (SELECT generate_series % 1000 AS a, generate_series % 997 AS b FROM generate_series(1, 500000)) GROUP BY GROUPING SETS ((a, b), (a), ()))` are executed
- **THEN** the result is `(501001, 1500000, 1003)`

#### Scenario: SELECT DISTINCT spills
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*) FROM (SELECT DISTINCT generate_series % 600000 FROM generate_series(1, 2000000))` are executed
- **THEN** the result is `600000`

#### Scenario: DISTINCT ON without ORDER BY keeps the first row
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(v) FROM (SELECT DISTINCT ON (k) k, v FROM (SELECT generate_series % 500000 AS k, generate_series AS v FROM generate_series(1, 2000000)))` are executed
- **THEN** the result is `(500000, 125000250000)`: each key's first value (`k` for keys 1 to 499999, 500000 for key 0)

#### Scenario: UNION spills
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*) FROM (SELECT generate_series % 400000 FROM generate_series(1, 1000000) UNION SELECT generate_series FROM generate_series(300000, 700000))` are executed
- **THEN** the result is `700001`

#### Scenario: INTERSECT and EXCEPT spill
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and the counts of `SELECT generate_series FROM generate_series(1, 1000000)` `EXCEPT` and `INTERSECT` `SELECT generate_series * 2 FROM generate_series(1, 600000)`, and of `SELECT generate_series % 300000 FROM generate_series(1, 900000)` `EXCEPT ALL` and `INTERSECT ALL` `SELECT generate_series % 300000 FROM generate_series(1, 600000)` are executed
- **THEN** the counts are `500000`, `500000`, `300000` and `600000`

#### Scenario: A single group larger than the limit still fails
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Spilling turned off
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = ''` and the queries of "Grouped aggregation spills under a small limit", "SELECT DISTINCT spills", the `EXCEPT` of "INTERSECT and EXCEPT spill" and "DISTINCT aggregates without GROUP BY" are executed
- **THEN** each fails with category `resources` and a message containing `memory limit`

#### Scenario: DISTINCT, set operations and DISTINCT aggregates at the limit on several threads
- **WHEN** `CREATE TABLE u AS SELECT generate_series AS x FROM generate_series(1, 200000)`, `SET threads = 4`, `SET GLOBAL memory_limit = '24MiB'` and `SELECT count(*), sum(x) FROM (SELECT DISTINCT x FROM u)`, `SELECT count(DISTINCT x), count(DISTINCT x % 1000) FROM u`, `SELECT count(*) FROM (SELECT x FROM u EXCEPT SELECT x * 2 FROM u)` and `SELECT count(*) FROM (SELECT x % 50000 FROM u INTERSECT ALL SELECT x % 25000 FROM u)` are executed
- **THEN** the results are `(200000, 20000100000)`, `(200000, 1000)`, `100000` and `100000`

#### Scenario: Grouped DISTINCT aggregates of held groups on several threads
- **WHEN** the table `u` of the scenario above, `SET threads = 4`, `SET GLOBAL memory_limit = '24MiB'` and `SELECT count(*), sum(c), sum(s) FROM (SELECT x % 50000 AS g, count(DISTINCT x) AS c, sum(DISTINCT x % 3) AS s FROM u GROUP BY g)` are executed
- **THEN** the result is `(50000, 200000, 150000)`

### Requirement: Hash joins spill to temporary files
The system SHALL NOT fail a join with at least one equality between its
two sides (inner, `LEFT`, `RIGHT` or `FULL`, with `ON`, `USING` or
`NATURAL`) at the memory limit because its right input does not fit: it
SHALL write the rows of both inputs to temporary files in
`temp_directory`, partitioned by their join keys, and join the
partitions after the inputs have ended, returning the same rows as
without the limit, for keys of every type, NULL keys, further conditions
in `ON` and merged `USING` columns. The rows MAY come in a different
order (no order is promised without `ORDER BY`). Rows of one key that
together do not fit SHALL still fail as "Queries at the limit" says.
Joins without an equality between the sides SHALL fail at the limit as
"Queries at the limit" says. The temporary files SHALL be gone when the
statement ends, as for sorts. Without spilling (`temp_directory = ''`),
joins SHALL fail at the limit as "Queries at the limit" says. All of this
SHALL hold at any number of threads (see the `query-execution` spec,
"Parallel execution"): with several threads, each thread SHALL write the
rows it reads to temporary files of its own, and the partitions SHALL be
joined on several threads.

#### Scenario: Inner join spills under a small limit
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(b.v) FROM (SELECT generate_series AS k FROM generate_series(1, 1000000)) a JOIN (SELECT generate_series AS k, generate_series * 2 AS v FROM generate_series(1, 1000000)) b ON a.k = b.k` are executed
- **THEN** the result is `(1000000, 1000001000000)`

#### Scenario: Outer joins with unmatched rows and NULL keys
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and, with `a` = `(SELECT generate_series AS g, CASE WHEN generate_series % 10 = 0 THEN NULL ELSE generate_series END AS k FROM generate_series(1, 600000))` and `b` = `(SELECT generate_series AS g, CASE WHEN generate_series % 7 = 0 THEN NULL ELSE generate_series + 300000 END AS k FROM generate_series(1, 600000))`, `SELECT count(*), count(a.k), count(b.k), count(a.g), count(b.g) FROM a FULL JOIN b ON a.k = b.k`, `SELECT count(*), count(b.k) FROM a LEFT JOIN b ON a.k = b.k` and `SELECT count(*), count(a.k) FROM a RIGHT JOIN b ON a.k = b.k` are executed
- **THEN** the results are `(968572, 540000, 514286, 600000, 600000)`, `(600000, 231428)` and `(600000, 231428)`: 231,428 pairs, every other row once with NULLs on the other side

#### Scenario: Duplicate keys and a further condition
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(b.g - a.g) FROM (SELECT generate_series AS g, generate_series % 200000 AS k FROM generate_series(1, 400000)) a JOIN (SELECT generate_series AS g, generate_series % 200000 AS k FROM generate_series(1, 600000)) b ON a.k = b.k AND a.g < b.g` are executed
- **THEN** the result is `(600000, 160000000000)`

#### Scenario: String keys with USING
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), count(*) FILTER (WHERE length(k) = 10), min(k), max(x + y) FROM (SELECT 'key ' || generate_series AS k, generate_series AS x FROM generate_series(1, 500000)) a JOIN (SELECT 'key ' || (generate_series * 3) AS k, generate_series AS y FROM generate_series(1, 500000)) b USING (k)` are executed
- **THEN** the result is `(166666, 133333, 'key 100002', 666664)`

#### Scenario: One key with too many rows still fails
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*) FROM (SELECT 1 AS k) a JOIN (SELECT 1 AS k, generate_series AS v FROM generate_series(1, 2000000)) b ON a.k = b.k` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Spilling turned off
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = ''` and the query of "Inner join spills under a small limit" are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Joins spill on several threads
- **WHEN** `CREATE TABLE ja AS SELECT generate_series AS k FROM generate_series(1, 1000000)`, `CREATE TABLE jb AS SELECT generate_series AS k, generate_series * 2 AS v FROM generate_series(1, 1000000)`, `SET threads = 4`, `SET GLOBAL memory_limit = '64MiB'` and `SELECT count(*), sum(jb.v) FROM ja JOIN jb ON ja.k = jb.k` and `SELECT count(*), count(ja.k), count(jb.k) FROM (SELECT k FROM ja WHERE k % 4 <> 0) AS a FULL JOIN (SELECT k + 500000 AS k FROM jb) AS b ON a.k = b.k` are executed, and the first join's build side does not fit in the budget the limit leaves
- **THEN** the results are `(1000000, 1000001000000)` and `(1375000, 750000, 1000000)`

### Requirement: Windows spill to temporary files
The system SHALL NOT fail window functions with `PARTITION BY` at the
memory limit because all of their rows do not fit: it SHALL write the
rows to temporary files in `temp_directory`, partitioned by their
`PARTITION BY` values, and compute the window functions over groups of
whole partitions after the input has ended, returning the same rows as
without the limit, for every window function and frame, `QUALIFY`, and
several windows with different `PARTITION BY` in one query. The rows MAY
come in a different order (no order is promised without `ORDER BY`). A
window without `PARTITION BY`, or a single partition whose rows do not
fit, SHALL still fail as "Queries at the limit" says. The temporary
files SHALL be gone when the statement ends, as for sorts. Without
spilling (`temp_directory = ''`), windows SHALL fail at the limit as
"Queries at the limit" says.
All of this SHALL hold at any number of threads (see the `query-execution`
spec, "Parallel execution").

#### Scenario: Ranking and aggregates over many partitions
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(r), sum(s) FROM (SELECT row_number() OVER (PARTITION BY generate_series % 100000 ORDER BY generate_series) AS r, sum(generate_series) OVER (PARTITION BY generate_series % 100000) AS s FROM generate_series(1, 1000000))` are executed
- **THEN** the result is `(1000000, 5500000, 5000005000000)`

#### Scenario: The latest row per key with QUALIFY
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(g) FROM (SELECT generate_series AS g FROM generate_series(1, 1000000) QUALIFY row_number() OVER (PARTITION BY generate_series % 100000 ORDER BY generate_series DESC) = 1)` are executed
- **THEN** the result is `(100000, 95000050000)`

#### Scenario: Windows with different partitions
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(a), sum(b), sum(c) FROM (SELECT sum(generate_series) OVER (PARTITION BY generate_series % 1000) AS a, rank() OVER (PARTITION BY generate_series % 5000 ORDER BY generate_series DESC) AS b, lag(generate_series, 1, 0) OVER (PARTITION BY generate_series % 1000, generate_series % 3 ORDER BY generate_series) AS c FROM generate_series(1, 600000))` are executed
- **THEN** the result is `(600000, 108000180000000, 36300000, 178204798500)`

#### Scenario: Frames over strings
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT k, s FROM (SELECT generate_series % 50000 AS k, string_agg(generate_series::VARCHAR, ',') OVER (PARTITION BY generate_series % 50000 ORDER BY generate_series ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS s, generate_series AS g FROM generate_series(1, 300000)) WHERE g = 104242` are executed
- **THEN** the result is `(4242, '54242,104242,154242')`

#### Scenario: DISTINCT aggregates over partitions
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT count(*), sum(d) FROM (SELECT count(DISTINCT generate_series % 7) OVER (PARTITION BY generate_series % 100000) AS d FROM generate_series(1, 700000))` are executed
- **THEN** the result is `(700000, 4900000)`

#### Scenario: A window without PARTITION BY or one huge partition still fails
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT max(r) FROM (SELECT row_number() OVER (ORDER BY generate_series) AS r FROM generate_series(1, 2000000))` and `SELECT max(r) FROM (SELECT row_number() OVER (PARTITION BY generate_series % 2 ORDER BY generate_series) AS r FROM generate_series(1, 2000000))` are executed
- **THEN** each fails with category `resources` and a message containing `memory limit`

#### Scenario: Spilling turned off
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = ''` and the query of "Ranking and aggregates over many partitions" are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Windows spill on several threads
- **WHEN** the table `u` of "Sort spills on several threads" exists, `SET threads = 4`, `SET GLOBAL memory_limit = '24MiB'` and `SELECT count(*), sum(r), sum(s) FROM (SELECT row_number() OVER (PARTITION BY x % 10000 ORDER BY x) AS r, sum(x) OVER (PARTITION BY x % 10000) AS s FROM u)` are executed
- **THEN** the result is `(200000, 2100000, 400002000000)`

### Requirement: Cap on temporary files
The global setting `max_temp_directory_size` SHALL cap the bytes that
the temporary files of all statements of a database hold together. Its
value SHALL be a size as for `memory_limit` (a string such as `'1GiB'`
or an integer number of bytes; `0` allowed) or a percentage greater
than 0 and at most 100 (`'50%'`) of the disk space available to
temporary files: the free space of the file system of `temp_directory`
plus what the database's temporary files already hold. The default SHALL
be `90%`. `SHOW max_temp_directory_size` SHALL return a size as
`memory_limit` shows one and a percentage as `<n>% of available disk
space`. It SHALL be changed with `SET GLOBAL` and `RESET GLOBAL`, set in
the config file, and saved in a data directory like every global
setting; an invalid value SHALL fail with category `type` and a message
containing `max_temp_directory_size`. A statement whose temporary files
would make the total exceed the cap SHALL fail with category
`resources` and a message containing `max_temp_directory_size`; its
temporary files SHALL be gone when it ends, so that later statements
can use the space. The total MAY exceed the cap by what one write of a
spilling operator adds before the statement fails.

#### Scenario: Default
- **WHEN** `SHOW max_temp_directory_size` is executed in a new database
- **THEN** the result is `('max_temp_directory_size', '90% of available disk space')`

#### Scenario: Set, shown and reset
- **WHEN** `SET GLOBAL max_temp_directory_size = '1MiB'`, `SHOW max_temp_directory_size`, `SET GLOBAL max_temp_directory_size = 2097152`, `SELECT current_setting('max_temp_directory_size')`, `SET GLOBAL max_temp_directory_size = '50%'`, `SELECT current_setting('max_temp_directory_size')`, `RESET GLOBAL max_temp_directory_size` and `SELECT current_setting('max_temp_directory_size')` are executed
- **THEN** the results are `('max_temp_directory_size', '1.0 MiB')`, `'2.0 MiB'`, `'50% of available disk space'` and `'90% of available disk space'`

#### Scenario: Invalid values
- **WHEN** `SET GLOBAL max_temp_directory_size = 'lots'`, `SET GLOBAL max_temp_directory_size = '0%'`, `SET GLOBAL max_temp_directory_size = '101%'` and `SET GLOBAL max_temp_directory_size = -1` are executed
- **THEN** each fails with category `type` and a message containing `max_temp_directory_size`

#### Scenario: A spill beyond the cap fails
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL max_temp_directory_size = '1MiB'` and `SELECT generate_series FROM generate_series(1, 2000000) ORDER BY generate_series DESC LIMIT 1 OFFSET 1999999` and `SELECT count(*), sum(b.v) FROM (SELECT generate_series AS k FROM generate_series(1, 1000000)) a JOIN (SELECT generate_series AS k, generate_series * 2 AS v FROM generate_series(1, 1000000)) b ON a.k = b.k` are executed
- **THEN** each query fails with category `resources` and a message containing `max_temp_directory_size`

#### Scenario: The space is free again after a failure
- **WHEN** the queries of "A spill beyond the cap fails" have failed, and then `SET GLOBAL max_temp_directory_size = '1GiB'` and the sort query are executed
- **THEN** the result is the single row `1`

#### Scenario: A cap of zero
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL max_temp_directory_size = 0`, `SELECT count(*) FROM generate_series(1, 1000)` and the sort query of "A spill beyond the cap fails" are executed
- **THEN** the count is `1000` (nothing spills) and the sort fails with category `resources` and a message containing `max_temp_directory_size`

#### Scenario: A percentage
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL max_temp_directory_size = '50%'` and the sort query of "A spill beyond the cap fails" are executed on a disk with at least 100 MB free
- **THEN** the result is the single row `1`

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

