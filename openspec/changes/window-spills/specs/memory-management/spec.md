## MODIFIED Requirements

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

## ADDED Requirements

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
