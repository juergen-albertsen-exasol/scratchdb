## MODIFIED Requirements

### Requirement: Queries at the limit
The system SHALL fail a statement that needs more memory than the limit
leaves with category `resources`, the message `memory limit exceeded` and a hint
naming `SET GLOBAL memory_limit`; the failure SHALL NOT change any table,
and the memory the statement held SHALL be released before the failure
is returned, so that later statements can use it. The result of a query
counts until it is released. Sorts spill to temporary files instead of
failing (see "Sorts spill to temporary files"); grouped aggregation,
`DISTINCT`, set operations, joins and windows do not spill yet: at the
limit they fail like any other statement.

#### Scenario: Query that needs too much memory fails
- **WHEN** `SET GLOBAL memory_limit = '16MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Recovery after a failed query
- **WHEN** the query in "Query that needs too much memory fails" has failed, and then `CREATE TABLE r AS SELECT generate_series FROM generate_series(1, 100000)` and `SELECT used - used_by_tables < 1048576 FROM scratchdb_memory()` are executed under the same limit
- **THEN** the create succeeds and the result is `true` (no memory is left held by the failed query)

## ADDED Requirements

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
