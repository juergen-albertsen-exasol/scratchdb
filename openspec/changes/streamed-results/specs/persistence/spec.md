## MODIFIED Requirements

### Requirement: Checkpoints
With a data directory, a checkpoint SHALL write every table changed since
the last checkpoint into its Iceberg table (see "Tables as Iceberg
tables"), write the catalog (schemas, views, and each table's definition
and location) into the file `scratchdb.catalog`, and then truncate the
write-ahead log. Opening the directory SHALL restore the tables of the
last checkpoint, whose rows are then read from their files (see "Tables
read from their files"), and replay the log's commits after it, so that
every committed change is restored as before (see "Durable commits").

A checkpoint SHALL happen:
- when `CHECKPOINT` is executed. It is not part of a transaction: it may
  run inside an open transaction and writes what is committed, not the
  transaction's own changes. It returns no rows and no columns. In memory
  it does nothing and succeeds (as in DuckDB 2.0.1, tested; PostgreSQL's
  `CHECKPOINT` flushes its buffers and needs a privileged role, from
  documentation);
- after a commit that leaves the log at 16 MiB or more (DuckDB 2.0.1's
  default `checkpoint_threshold`, tested). The commit SHALL succeed even
  if that checkpoint fails, since it is durable in the log already;
- when a database with a data directory is closed cleanly. A failure
  there SHALL lose nothing: the log keeps the commits.

A checkpoint SHALL NOT change what queries running at the same time read
(see query-execution, "Queries of several sessions run at the same
time"): while queries of other sessions run, an automatic checkpoint
SHALL be put off (the commit succeeds, and a later commit that leaves the
log at the threshold or more checkpoints when no query runs), and
`CHECKPOINT` and `DETACH` SHALL wait until the queries running when they
started have ended; a query that starts while they wait SHALL wait for
them. A query whose rows a Flight SQL client reads as they are produced
(see flight-sql, "Streamed results") SHALL NOT hold them up when its
client stops reading: while `CHECKPOINT` or `DETACH` waits, such a query
SHALL keep running without waiting for its client, holding the rest of
its rows in memory for the client (counted against `memory_limit`).

A checkpoint SHALL write nothing when nothing was committed since the last
one. A failed `CHECKPOINT` SHALL fail with category `io`, keep every
commit (the log is not truncated), and leave the database working.

#### Scenario: CHECKPOINT in memory
- **WHEN** a database without a data directory executes `CHECKPOINT`
- **THEN** it succeeds with no columns and no rows

#### Scenario: Tables survive checkpoints and later commits
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR DEFAULT 'x')`, `INSERT INTO t (a) VALUES (1), (2)`, `CHECKPOINT`, `INSERT INTO t VALUES (3, 'y')`, `CHECKPOINT`, `INSERT INTO t (a) VALUES (4)` are executed, the process stops (no checkpoint at close), the database is opened again, and `SELECT a, b FROM t ORDER BY a` is executed
- **THEN** the rows are `(1, 'x')`, `(2, 'x')`, `(3, 'y')`, `(4, 'x')`; and `INSERT INTO t VALUES (2, 'z')` fails with category `constraint`

#### Scenario: CHECKPOINT inside a transaction
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `ROLLBACK` are executed, the database is closed and opened again, and `SELECT count(*) FROM t` is executed
- **THEN** `CHECKPOINT` succeeds and the count is `0`

#### Scenario: A checkpoint empties the log
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed and then `CHECKPOINT`
- **THEN** `scratchdb.wal` holds no commit, `scratchdb.catalog` exists, and the directory `tables/public/` holds one table directory whose name starts with `t-`

#### Scenario: Automatic checkpoints
- **WHEN** with a data directory whose database's checkpoint threshold is lowered to 1 KiB (a test hook standing in for 16 MiB of commits), `CREATE TABLE t (a INTEGER)` and `INSERT INTO t SELECT 1 FROM (VALUES (1), (2), (3)) AS v(x)` are executed, and then 1,000 rows of `VARCHAR` values of 10 bytes are inserted in one statement
- **THEN** after that statement returns, `scratchdb.wal` holds no commit and the table's Iceberg directory holds a data file

#### Scenario: Dropped and replaced tables after a checkpoint
- **WHEN** with a data directory, `CREATE TABLE a (x INTEGER)`, `INSERT INTO a VALUES (1)`, `CREATE VIEW v AS SELECT x FROM a`, `CHECKPOINT`, `CREATE OR REPLACE TABLE a (y VARCHAR)`, `INSERT INTO a VALUES ('n')`, `CHECKPOINT`, `DROP VIEW v`, `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT * FROM a` and `SELECT * FROM v` are executed
- **THEN** the first returns the column `y` and the single row `('n')`, and the second fails with category `binding`

#### Scenario: CHECKPOINT waits for a running query
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1), (2), (3)` are executed, session A executes `SELECT sum(a) FROM t`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (4)` and then `CHECKPOINT`
- **THEN** B's `INSERT` returns while A's query runs, B's `CHECKPOINT` returns only after A's query has ended, A's query returns `6`, and afterwards `scratchdb.wal` holds no commit

#### Scenario: Automatic checkpoint put off while a query runs
- **WHEN** with a data directory whose database's checkpoint threshold is lowered to 1 KiB, `CREATE TABLE t (a VARCHAR)` is executed, session A executes `SELECT count(*) FROM t`, held running by a test hook, and meanwhile session B inserts 1,000 rows of `VARCHAR` values of 10 bytes in one statement; after A's query has ended, B executes `INSERT INTO t VALUES ('x')`
- **THEN** after B's first insert returns, `scratchdb.wal` still holds its commit; after B's second insert, `scratchdb.wal` holds no commit, and `SELECT count(*) FROM t` returns `1001`

#### Scenario: CHECKPOINT while a Flight SQL client stops reading
- **WHEN** with a data directory, a Flight SQL client executes `SELECT generate_series AS v FROM generate_series(1, 3000000)` and stops reading after the first messages, and, while that query waits for its client, a second client executes `CREATE TABLE t AS SELECT 1 AS a`, `SELECT count(*) AS n FROM t` and `CHECKPOINT`
- **THEN** each of the second client's statements returns, `SELECT count(*)` returns `1`, and afterwards the first client reads 3000000 rows with the sum `4500001500000`
