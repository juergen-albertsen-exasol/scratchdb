## MODIFIED Requirements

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
