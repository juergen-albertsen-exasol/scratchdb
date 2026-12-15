## ADDED Requirements

### Requirement: Queries of several sessions run at the same time
Queries of different sessions of one database SHALL run at the same
time: `SELECT`, `VALUES`, `WITH`, set operations, `SHOW TABLES`, `SHOW
SCHEMAS`, `SHOW DATABASES`, `SHOW ALL` and `COPY ... TO`. While a
query runs, statements of other sessions SHALL NOT wait for it: other
queries, and statements that write (`INSERT`, `UPDATE`, `DELETE`,
`MERGE`, `CREATE`, `DROP`), `SET`, `BEGIN`, `COMMIT` and `ROLLBACK`.
Statements that write SHALL run one at a time, and a query SHALL wait to
start while one of them runs. `CHECKPOINT` and `DETACH` wait for running
queries (see persistence, "Checkpoints").

A query SHALL read the data as of its start (its transaction's snapshot,
see transactions, "Snapshot isolation"): changes committed while it runs
SHALL NOT change its result. Results, errors and their categories SHALL
be the same as when the statements run one after another; a query that
reaches `memory_limit` SHALL fail with `memory limit exceeded` also while
other sessions' statements run. Each query uses its session's `threads`.

PostgreSQL and DuckDB run queries and writes of several connections at
the same time (from documentation); SQLite in WAL mode runs readers at
the same time as one writer, as scratchdb does.

#### Scenario: Other sessions' statements do not wait for a running query
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1), (2), (3)` are executed, session A executes `SELECT sum(a) FROM t`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (4)`, `SELECT sum(a) FROM t`, `CREATE TABLE u (b INTEGER)`, `SET threads = 2`, `BEGIN` and `COMMIT`
- **THEN** each of B's statements returns while A's query runs, B's query returns `10`, and A's query then returns `6`

#### Scenario: Two queries run together
- **WHEN** sessions A and B each execute `SELECT count(*) FROM generate_series(1, 1000)`, each held running by a test hook until the other one runs
- **THEN** both run at the same time, and both return `1000`

#### Scenario: A query sees its own transaction's changes
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed, session A executes `BEGIN` and `INSERT INTO t VALUES (2)` and then `SELECT sum(a) FROM t`, held running by a test hook, and meanwhile session B executes `SELECT sum(a) FROM t`
- **THEN** B's query returns `1` while A's runs, and A's query returns `3`

#### Scenario: A failing query
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed, session A executes `SELECT 1 / (a - a) FROM t`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (2)`
- **THEN** B's insert returns while A's query runs, A's query fails with category `execution` and a message containing `division by zero`, and `SELECT count(*) FROM t` then returns `2`

#### Scenario: COPY TO runs at the same time
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1), (2)` are executed, session A executes `COPY t TO '<dir>/t.csv'`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (3)`
- **THEN** B's insert returns while A's copy runs, the copy returns the count `2`, and the file holds the rows `1` and `2`

#### Scenario: The memory limit with other sessions
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SET GLOBAL temp_directory = ''` are executed, session A executes `SELECT list(x) FROM generate_series(1, 5000000) AS s(x)`, and meanwhile session B executes `SELECT 1` repeatedly
- **THEN** A's query fails with category `resources` and the message `memory limit exceeded` (not `out of memory`), and each of B's queries returns `1` or, when A has used up the limit, fails with `memory limit exceeded` too
