## MODIFIED Requirements

### Requirement: Parallel execution
A query SHALL use up to as many threads as the session's setting
`threads` says (see the `sql-admin` spec, "Threads setting") to read
Parquet files and tables, to filter and project their rows (also through
derived tables, CTEs and views between the source and the query level
that reads them), for grouped aggregation, and for joins: building a
join's hash table from its right input and probing it with the rows of
its left input, also through several joins in a row. Its results SHALL
NOT depend on the number of threads:

- Without `ORDER BY`, rows SHALL come in the same order as with one
  thread: the order of the source (files in order, row groups in order;
  a table's rows in their order), filtered and projected. `LIMIT` and
  `OFFSET` without `ORDER BY` SHALL return the same rows.
- A join that does not spill to temporary files SHALL return its rows in
  the same order as with one thread: in the order of its left input,
  each left row's matches in the order of the right input, the unmatched
  right rows of a `RIGHT` or `FULL` join after all other rows, in the
  order of the right input. The rows of a join that spills (see the
  `memory-management` spec) SHALL come in an unspecified order, as with
  one thread.
- Grouped aggregation without `ORDER BY` SHALL return its groups in the
  order in which each group's first row appears in the source, unless the
  aggregation spills to temporary files (see the `memory-management`
  spec), when the order of groups is unspecified as with one thread.
- Aggregate results SHALL be the same, except that `sum`, `avg` and the
  variances and standard deviations of `REAL` and `DOUBLE` values may
  differ in their last digits, since floating-point addition depends on
  its order.
- When rows in several parts of the source would fail, the error SHALL be
  the one a single thread reports: that of the first failing row in source
  order, with its category and message.

In the join scenarios of this requirement, `t` is the table of "Rows
keep their order", `d` is `CREATE TABLE d AS SELECT generate_series AS
k, 'v' || generate_series AS name FROM generate_series(1, 1000)`, `m` is
`CREATE TABLE m AS SELECT generate_series % 3 AS k, generate_series AS
seq FROM generate_series(1, 9000)`, `e` is `CREATE TABLE e AS SELECT
generate_series * 2 AS k FROM generate_series(100000, 200000)` and `n`
is `CREATE TABLE n AS SELECT CASE WHEN generate_series % 2 = 0 THEN NULL
ELSE generate_series END AS k FROM generate_series(1, 10000)`.

#### Scenario: Rows keep their order
- **WHEN** `CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 300000)` is executed, then for `threads` 1 and 4, `SET threads = <n>` and `SELECT x FROM t WHERE x % 50000 = 7` and `SELECT x FROM t WHERE x % 3 = 0 LIMIT 3 OFFSET 50000`
- **THEN** at both values the first query returns `7`, `50007`, `100007`, `150007`, `200007`, `250007` in this order, and the second `150003`, `150006`, `150009`

#### Scenario: Groups in order of first appearance
- **WHEN** the table `t` of "Rows keep their order" exists, and for `threads` 1 and 4, `SET threads = <n>` and `SELECT x % 5 AS k, count(*), sum(x), min(x), max(x) FROM t GROUP BY k` are executed
- **THEN** at both values the rows are `(1, 60000, 8999910000, 1, 299996)`, `(2, 60000, 8999970000, 2, 299997)`, `(3, 60000, 9000030000, 3, 299998)`, `(4, 60000, 9000090000, 4, 299999)`, `(0, 60000, 9000150000, 5, 300000)` in this order

#### Scenario: Aggregates over a whole table
- **WHEN** the table `t` of "Rows keep their order" exists, `SET threads = 4` and `SELECT count(*), count(DISTINCT x % 7), sum(x), string_agg(CAST(x AS VARCHAR), ',') FILTER (WHERE x <= 3 OR x > 299998) FROM t` are executed
- **THEN** the row is `(300000, 7, 45000150000, '1,2,3,299999,300000')`

#### Scenario: Parallel reads of Parquet files
- **WHEN** `SET threads = 4` and `SELECT count(*), sum(n), count(s) FROM 'testdata/many_rows.parquet'` and `SELECT n FROM 'testdata/many_rows.parquet' WHERE n % 1000 = 999` are executed (two row groups)
- **THEN** the first returns `(5000, 12497500, 4285)`, the second `999`, `1999`, `2999`, `3999`, `4999` in this order

#### Scenario: Through views and derived tables
- **WHEN** the table `t` of "Rows keep their order" exists, `SET threads = 4`, `CREATE VIEW v AS SELECT x, x % 10 AS d FROM t WHERE x > 100` and `SELECT d, count(*) FROM (SELECT d FROM v WHERE d < 3) AS s GROUP BY d` are executed
- **THEN** the rows are `(1, 29990)`, `(2, 29990)`, `(0, 29990)` in this order

#### Scenario: The error of the first failing row
- **WHEN** `SET threads = 4` and `SELECT CASE WHEN n < 3000 THEN 1 / (n - 5) ELSE CAST(s AS INTEGER) END FROM 'testdata/many_rows.parquet'` are executed, where the first row group (`n` below 3000) divides by zero at `n = 5` and the second fails to cast `s`
- **THEN** the query fails with category `execution` and a message containing `division by zero`, as with one thread

#### Scenario: Floating-point sums
- **WHEN** the table `t` of "Rows keep their order" exists, and for `threads` 1 and 4, `SET threads = <n>` and `SELECT round(sum(x / 7.0::DOUBLE), 3), round(avg(x * 0.5::DOUBLE), 3) FROM t` are executed
- **THEN** at both values the row is `(6428592857.143, 75000.25)`

#### Scenario: Spilling aggregation on several threads
- **WHEN** `CREATE TABLE u AS SELECT generate_series AS x FROM generate_series(1, 200000)`, `SET GLOBAL memory_limit = '24MiB'`, `SET threads = 4` and `SELECT count(*), sum(c), min(c), max(c) FROM (SELECT x, count(*) AS c FROM u GROUP BY x) AS g` are executed
- **THEN** the row is `(200000, 200000, 1, 1)`

#### Scenario: Joins keep their order
- **WHEN** for `threads` 1 and 4, `SET threads = <n>`, `SELECT t.x, d.name FROM t JOIN d ON t.x % 1000 = d.k WHERE t.x % 37000 = 1` and `SELECT t.x FROM t JOIN d ON t.x % 1000 = d.k LIMIT 3 OFFSET 100000` are executed
- **THEN** at both values the first query returns `(1, 'v1')`, `(37001, 'v1')`, `(74001, 'v1')`, `(111001, 'v1')`, `(148001, 'v1')`, `(185001, 'v1')`, `(222001, 'v1')`, `(259001, 'v1')`, `(296001, 'v1')` in this order, and the second `100101`, `100102`, `100103`

#### Scenario: Matches in the order of the right input
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x, string_agg(CAST(seq AS VARCHAR), ',') FILTER (WHERE seq < 20) FROM t JOIN m ON t.x = m.k GROUP BY x` are executed
- **THEN** at both values the rows are `(1, '1,4,7,10,13,16,19')` and `(2, '2,5,8,11,14,17')` in this order

#### Scenario: Several joins with aggregation
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT d.k % 3 AS g, count(*), sum(t.x), sum(m.seq) FROM t JOIN d ON t.x % 1000 = d.k JOIN m ON d.k = m.k GROUP BY g` are executed
- **THEN** at both values the rows are `(1, 900000, 134550900000, 4049550000)` and `(2, 900000, 134551800000, 4050450000)` in this order

#### Scenario: Outer joins and NULL keys
- **WHEN** `SET threads = 4` and `SELECT count(*), count(e.k), count(t.x) FROM t FULL JOIN e ON t.x = e.k`, `SELECT count(*), count(e.k) FROM t LEFT JOIN e ON t.x = e.k`, `SELECT count(*), count(t.x) FROM t RIGHT JOIN e ON t.x = e.k`, `SELECT count(*), count(n.k) FROM t LEFT JOIN n ON t.x = n.k` and `SELECT count(*), count(n.k), count(t.x) FROM t FULL JOIN n ON t.x = n.k` are executed
- **THEN** the results are `(350000, 100001, 300000)`, `(300000, 50001)`, `(100001, 50001)`, `(300000, 5000)` and `(305000, 5000, 300000)`

#### Scenario: Unmatched right rows come last
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT t.x, e.k FROM t RIGHT JOIN e ON t.x = e.k WHERE t.x IS NULL LIMIT 3` are executed
- **THEN** at both values the rows are `(NULL, 300002)`, `(NULL, 300004)`, `(NULL, 300006)` in this order

#### Scenario: An empty right input
- **WHEN** `SET threads = 4` and `SELECT count(*) FROM t JOIN (SELECT k FROM d WHERE k < 0) AS z ON t.x = z.k` and `SELECT count(*), count(z.k) FROM t LEFT JOIN (SELECT k FROM d WHERE k < 0) AS z ON t.x = z.k` are executed
- **THEN** the results are `0` and `(300000, 0)`

#### Scenario: The error of the first failing row in a join
- **WHEN** `SET threads = 4` and `SELECT CASE WHEN t.x < 200000 THEN 1 / (t.x - 100001) ELSE CAST(d.name AS INTEGER) END FROM t JOIN d ON t.x % 1000 = d.k` are executed, where rows below 200000 divide by zero at `x = 100001` and every later row fails to cast `'v…'`
- **THEN** the query fails with category `execution` and a message containing `division by zero`, as with one thread
