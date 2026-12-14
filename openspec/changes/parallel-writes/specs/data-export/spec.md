## ADDED Requirements

### Requirement: Writing on several threads
`COPY ... TO` SHALL encode its rows on up to as many threads as the
session's setting `threads` says (see the `sql-admin` spec, "Threads
setting"), for every format. The file written SHALL NOT depend on the
number of threads: it SHALL hold the same rows in the same order, a
Parquet file the same row groups (at most 122,880 rows each, in order),
and the same bytes as a file written with `threads = 1`. When values of
several rows cannot be written (an `INTERVAL` that Parquet cannot
hold), the `COPY` SHALL fail with the error of the first such row in
the order of the query's result, and no file SHALL be created. Under a
memory limit, a `COPY` that succeeds with one thread SHALL succeed with
several.

In the scenarios of this requirement, `D` is a writable directory and
`q` is the query `SELECT x, x % 7 AS k, 'v' || (x % 1000) AS s FROM
generate_series(1, 300000) AS g(x)`.

#### Scenario: The same Parquet file at any number of threads
- **WHEN** `SET threads = 1`, `COPY (q) TO 'D/p1.parquet'`, `SET threads = 4` and `COPY (q) TO 'D/p4.parquet'` are executed
- **THEN** both return `count = 300000`; the two files have the same bytes; `SELECT x FROM 'D/p4.parquet' WHERE x % 50000 = 7` returns `7`, `50007`, `100007`, `150007`, `200007`, `250007` in this order, and `SELECT count(*), sum(x), sum(k), count(DISTINCT s) FROM 'D/p4.parquet'` returns `(300000, 45000150000, 899998, 1000)`

#### Scenario: The same CSV and JSON files at any number of threads
- **WHEN** `COPY (q) TO 'D/c<n>.csv'` and `COPY (q) TO 'D/j<n>.json'` are executed with `threads` 1 and with 4
- **THEN** the files written at both values have the same bytes; `D/c4.csv` has 300,001 lines, the first two `x,k,s` and `1,1,v1`, the last `300000,1,v0`; `D/j4.json` has 300,000 lines, the last `{"x":300000,"k":1,"s":"v0"}`

#### Scenario: The first failing row's error
- **WHEN** `SET threads = 4` and `COPY (SELECT x, CASE x WHEN 130000 THEN INTERVAL '-1 day' WHEN 250000 THEN INTERVAL '-2 days' ELSE INTERVAL '1 day' END AS i FROM generate_series(1, 300000) AS g(x)) TO 'D/bad.parquet'` are executed
- **THEN** it fails with category `execution` and a message containing `INTERVAL '-1 day'`, and no file `D/bad.parquet` exists

#### Scenario: Writing under a memory limit
- **WHEN** `SET GLOBAL memory_limit = '16MiB'`, `SET threads = 4` and `COPY (SELECT x, x * 2 AS y FROM generate_series(1, 4000000) AS g(x)) TO 'D/big.parquet'` are executed
- **THEN** it returns `count = 4000000`, and `SELECT count(*), sum(y) FROM 'D/big.parquet'` returns `(4000000, 16000004000000)`
