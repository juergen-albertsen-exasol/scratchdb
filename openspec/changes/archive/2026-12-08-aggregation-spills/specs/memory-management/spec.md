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
and set operations spill to temporary files"); joins and windows do not
spill yet: at the limit they fail like any other statement.

#### Scenario: Query that needs too much memory fails
- **WHEN** `SET GLOBAL memory_limit = '16MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Recovery after a failed query
- **WHEN** the query in "Query that needs too much memory fails" has failed, and then `CREATE TABLE r AS SELECT generate_series FROM generate_series(1, 100000)` and `SELECT used - used_by_tables < 1048576 FROM scratchdb_memory()` are executed under the same limit
- **THEN** the create succeeds and the result is `true` (no memory is left held by the failed query)

## ADDED Requirements

### Requirement: Aggregation, DISTINCT and set operations spill to temporary files
The system SHALL NOT fail grouped aggregation (`GROUP BY`, also with
`GROUPING SETS`, `ROLLUP` and `CUBE`), `SELECT DISTINCT`, `UNION`,
`DISTINCT ON` without `ORDER BY`, `INTERSECT` and `EXCEPT` (with and
without `ALL`) at the memory limit because of the number of groups or
distinct rows they see:
they SHALL write the rows they cannot keep to temporary files in
`temp_directory` and finish them after their input has ended, returning
the same rows as without the limit, for every aggregate function,
`FILTER` and `DISTINCT` aggregates included. The rows MAY come in a
different order (no order is promised without `ORDER BY`); `DISTINCT
ON` and `DISTINCT` SHALL still keep the first row of each group in input
order. A single group whose aggregates need more memory than the limit
leaves (an `array_agg` over every row) SHALL still fail as "Queries at
the limit" says. The temporary files SHALL be gone when the statement
ends, as for sorts. Without spilling (`temp_directory = ''`), these
operators SHALL fail at the limit as "Queries at the limit" says.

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
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL temp_directory = ''` and the queries of "Grouped aggregation spills under a small limit", "SELECT DISTINCT spills" and the `EXCEPT` of "INTERSECT and EXCEPT spill" are executed
- **THEN** each fails with category `resources` and a message containing `memory limit`
