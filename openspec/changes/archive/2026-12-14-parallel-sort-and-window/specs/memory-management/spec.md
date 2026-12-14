## MODIFIED Requirements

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
