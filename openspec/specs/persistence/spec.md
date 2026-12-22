# persistence Specification

## Purpose
Tables that survive restarts (step 10.2.2.1): a data directory, opened
with `--data-dir` or `SCRATCHDB_DATA_DIR`, set up safely and locked by one
process at a time; every commit appended to a write-ahead log and synced
before it returns; the log replayed into memory at startup, with a commit
cut off at the end dropped and damage elsewhere refused; failed log
writes that roll the transaction back. Values set with `SET GLOBAL` are
saved too (step 12.2); loaded extensions are not kept. Checkpoints (step 10.2.2.2), by `CHECKPOINT`, above a
log size threshold and at close, write changed tables as Iceberg tables
under `tables/` and the catalog into `scratchdb.catalog`, then empty the
log; startup loads the checkpoint and replays the log after it, rolls
back interrupted checkpoints, and refuses versions written by other
tools. Cleanup (step 10.2.2.3) keeps each table's two newest versions
and deletes everything else under `tables/` that the catalog file does
not need. Since step 14.1, the rows a checkpoint wrote are no longer held
in memory: queries read them from the data files (used columns, row
groups not ruled out by the filter), opening reads only footers, and
data files open transactions still read outlive cleanup. Since step
14.5.2, key indexes hold only the keys of rows held in memory; keys of
stored rows are checked by reading the data files' key columns.
## Requirements
### Requirement: Opening a data directory
A database SHALL be opened either in memory or with a data directory. The
CLI's `--data-dir` option and the variable `SCRATCHDB_DATA_DIR` choose one
(see the `cli-shell` spec, "Data directory option"). Opening a data
directory SHALL:
- create the directory, with any missing parents, if it does not exist;
- set up an empty directory: write the marker file `scratchdb.format`,
  which holds the format version (2), and an empty write-ahead log
  `scratchdb.wal`;
- open a directory that holds `scratchdb.format` with a format version
  the binary knows, and restore its contents (see "Durable commits" and
  "Checkpoints");
- upgrade a directory of format version 1 (written by step 10.2.2.1,
  which had no checkpoints) to format version 2 by rewriting its marker,
  so that an older binary refuses it instead of missing checkpointed
  tables;
- set up an existing directory whose only entry is the config file
  `scratchdb.toml` (see the `cli-shell` spec, "Config file option") as
  an empty one, keeping the file;
- refuse, with category `io`, an existing directory that is not empty and
  holds no `scratchdb.format` (the config file aside), with a message containing the path and `not
  a scratchdb data directory`. Nothing SHALL be written into it (decided
  2026-12-07: PostgreSQL's `initdb` refuses a non-empty directory and
  `postgres -D` one without `PG_VERSION`, from documentation; DuckDB 2.0.1
  refuses a file that is not a DuckDB database, tested);
- refuse, with category `io`, a marker naming a newer format version than
  the binary knows, with a message containing the path and `newer`;
- refuse, with category `io`, a path that is a file, or a directory that
  cannot be created or written, with a message containing the path.

A database opened in memory SHALL write no files. Its contents SHALL last
as long as the process, as before.

#### Scenario: A new directory
- **WHEN** a database is opened with the data directory `<tmp>/a/b/db`, where `<tmp>/a` does not exist, and `SELECT current_setting('data_dir') LIKE '%/a/b/db' AS ok` is executed
- **THEN** the result is `(true)`, and `<tmp>/a/b/db` contains `scratchdb.format` (naming format 2) and `scratchdb.wal`

#### Scenario: An empty directory
- **WHEN** a database is opened with an existing empty directory `<tmp>/e`, `CREATE TABLE t (a INTEGER)` is executed, the database is closed and opened again with `<tmp>/e`, and `SELECT count(*) FROM t` is executed
- **THEN** the select returns `0`

#### Scenario: A directory that is not scratchdb's
- **WHEN** a database is opened with a directory `<tmp>/f` that contains only the file `notes.txt`
- **THEN** opening fails with category `io` and a message containing `<tmp>/f` and `not a scratchdb data directory`, and `<tmp>/f` still contains only `notes.txt`

#### Scenario: A newer format
- **WHEN** a database is opened with a directory whose `scratchdb.format` names format version 999
- **THEN** opening fails with category `io` and a message containing `newer`

#### Scenario: A file instead of a directory
- **WHEN** a database is opened with the path of an existing regular file
- **THEN** opening fails with category `io` and a message containing the path

#### Scenario: A format-1 directory is upgraded
- **WHEN** a directory holds `scratchdb.format` naming format 1 and a log with the commit of `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)`, a database is opened with it, and `SELECT a FROM t` is executed
- **THEN** the result is the single row `(1)`, and `scratchdb.format` names format 2

#### Scenario: A directory with only its config file
- **WHEN** a database is opened with an existing directory `<tmp>/c` whose only entry is `scratchdb.toml`
- **THEN** opening succeeds, and `<tmp>/c` contains `scratchdb.format`, `scratchdb.wal` and `scratchdb.toml`

### Requirement: One process per data directory
While a database has a data directory open, it SHALL hold an exclusive lock
on the file `scratchdb.lock` in that directory, which holds the process id
of the holder. A second open of the same directory, by another process or
by the same one, SHALL fail with category `io` and a message containing the
path, `in use` and the holder's process id, and SHALL change nothing in the
directory. Its hint SHALL say that only one process may open a data
directory and name `scratchdb --connect`, since the holder is often a
running `scratchdb serve` that the CLI can reach as a client (see the
`cli-shell` spec, "Client mode"). DuckDB 2.0.1 names the conflicting
process id too (tested); PostgreSQL names it from `postmaster.pid` (from
documentation). The lock SHALL be released when the database is closed and
when the process ends in any way, so a crash leaves no lock behind.

#### Scenario: A second open fails
- **WHEN** a database is open with the data directory `<tmp>/d` and a second database is opened with `<tmp>/d` in the same process
- **THEN** the second open fails with category `io`, a message containing `<tmp>/d`, `in use` and the process's id, and a hint containing `scratchdb --connect`, and the first database still works

#### Scenario: Open again after closing
- **WHEN** a database with the data directory `<tmp>/d` is closed and another is opened with `<tmp>/d`
- **THEN** the open succeeds

### Requirement: Durable commits
With a data directory, every commit that changes the catalog SHALL be
written to the write-ahead log and synced to disk before the statement that
commits returns. The commit may be an autocommitted statement or `COMMIT`.
The changes are:
- schemas, tables and views created, replaced (`CREATE OR REPLACE`) or
  dropped (`DROP ... CASCADE` included);
- rows inserted by `INSERT` and `CREATE TABLE ... AS`;
- rows deleted by `DELETE` and changed by `UPDATE`.

A commit is durable as a whole: after a crash, a database SHALL hold all of
a commit's changes or none of them. A transaction that rolls back, a
statement that fails, and an open transaction when the database closes or
the process ends SHALL leave nothing in the log. Opening the directory
again SHALL restore every committed change: schemas, tables (columns,
types, `NOT NULL`, defaults, `PRIMARY KEY` and `UNIQUE` keys, rows), and
views (query text and column list). Values of every type the `sql-types`
spec defines SHALL come back equal, NULLs included. Constraints SHALL
hold across the restart: a key inserted before it conflicts with the same
key after it, and a key deleted or changed before it is free after it.
Each table's rows SHALL come back in the order they had.

Syncing SHALL use the operating system's `fsync` (decided 2026-12-07, as
DuckDB 2.0.1 and SQLite with its default `fullfsync` off, tested at about
230 µs and 78 µs per one-row commit on macOS; PostgreSQL's default
`wal_sync_method` on macOS does not flush the drive's cache either, from
documentation). On Linux that survives power loss. On macOS it survives a
crash of scratchdb or of the operating system, but the drive's cache may
lose the last commits on power loss.

Not written to the log: settings (`SET`), loaded extensions (`LOAD`),
files written by `COPY ... TO`, and statements that change nothing.

#### Scenario: Tables survive a restart
- **WHEN** with a data directory, `CREATE TABLE items (id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, price DECIMAL(10,2) DEFAULT 0)` and `INSERT INTO items (id, name) VALUES (1, 'pen'), (2, 'ink')` are executed, the database is closed and opened again, and `SELECT id, name, price FROM items ORDER BY id` is executed
- **THEN** the rows are `(1, 'pen', 0.00)` and `(2, 'ink', 0.00)`; and afterwards `INSERT INTO items (id, name) VALUES (3, 'cap')` stores `price` `0.00`, `INSERT INTO items VALUES (1, 'dup', 1)` fails with category `constraint`, and `INSERT INTO items (id) VALUES (4)` fails with category `constraint`

#### Scenario: Schemas and views survive a restart
- **WHEN** with a data directory, `CREATE SCHEMA sales`, `CREATE TABLE sales.orders (id INTEGER, amount INTEGER)`, `INSERT INTO sales.orders VALUES (1, 10), (2, 20)` and `CREATE VIEW sales.big (order_id) AS SELECT id FROM sales.orders WHERE amount > 15` are executed, the database is closed and opened again, and `SELECT order_id FROM sales.big` is executed
- **THEN** the result is the single row `(2)`

#### Scenario: Drops and replacements survive a restart
- **WHEN** with a data directory, `CREATE TABLE a (x INTEGER)`, `CREATE TABLE b (x INTEGER)`, `INSERT INTO b VALUES (1)`, `CREATE OR REPLACE TABLE b (y VARCHAR)`, `DROP TABLE a`, `CREATE SCHEMA s`, `CREATE VIEW s.v AS SELECT 1 AS one` and `DROP SCHEMA s CASCADE` are executed, the database is closed and opened again, and `SELECT * FROM b`, `SELECT * FROM a` and `SELECT * FROM s.v` are executed
- **THEN** the first returns the column `y` and no rows, the second fails with category `binding` and a message containing `a`, and the third fails with category `binding` and a message containing `s`

#### Scenario: Only committed changes survive
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER PRIMARY KEY)`, `INSERT INTO t VALUES (1)`, `BEGIN`, `INSERT INTO t VALUES (2)`, `ROLLBACK`, `INSERT INTO t VALUES (3), (1)` (fails with category `constraint`), and in session B `BEGIN`, `INSERT INTO t VALUES (4)` (left open) are executed, the database is closed and opened again, and `SELECT a FROM t ORDER BY a` is executed
- **THEN** the result is the single row `(1)`

#### Scenario: A transaction survives as a whole
- **WHEN** with a data directory, `BEGIN`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CREATE VIEW v AS SELECT a + 1 AS b FROM t` and `COMMIT` are executed, the database is closed and opened again, and `SELECT b FROM v` is executed
- **THEN** the result is the single row `(2)`

#### Scenario: Concurrent transactions survive merged
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` is executed; sessions A and B each execute `BEGIN`; A executes `INSERT INTO t VALUES (1)` and B `INSERT INTO t VALUES (2)`; A executes `COMMIT`, then B executes `COMMIT`; the database is closed and opened again, and `SELECT a FROM t ORDER BY a` is executed
- **THEN** the result is `1` and `2`

#### Scenario: Every type survives a restart
- **WHEN** with a data directory, `CREATE TABLE v AS SELECT true AS b, 1::TINYINT AS ti, 2::SMALLINT AS si, 3 AS i, 4::BIGINT AS bi, 1.5::REAL AS r, 2.25::DOUBLE AS d, 12345678901234567890.123::DECIMAL(38,3) AS dc, 'héllo' AS s, '\x00ff'::BYTEA AS bt, DATE '2024-02-29' AS dt, TIME '12:34:56.789' AS tm, TIMESTAMP '2024-02-29 12:00:00.5' AS ts, TIMESTAMPTZ '2024-02-29 12:00:00+00' AS tz, INTERVAL '1 month 2 days 3 seconds' AS iv, '0190a6f2-7e4b-7c3d-9a1e-123456789abc'::UUID AS u UNION ALL SELECT NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL` is executed, the database is closed and opened again, and `SELECT * FROM v` is executed in a session whose time zone is `UTC`
- **THEN** the result has the same column types as before and the rows `(true, 1, 2, 3, 4, 1.5, 2.25, 12345678901234567890.123, 'héllo', '\x00ff', 2024-02-29, 12:34:56.789, 2024-02-29 12:00:00.5, 2024-02-29 12:00:00+00, 1 month 2 days 00:00:03, 0190a6f2-7e4b-7c3d-9a1e-123456789abc)` and a row of 16 NULLs

#### Scenario: List columns survive a restart
- **WHEN** with a data directory, `CREATE TABLE l AS SELECT n, i, nn FROM 'testdata/lists.parquet'` is executed, the database is closed and opened again, and `SELECT n, i, nn FROM l ORDER BY n` is executed
- **THEN** the result equals `SELECT n, i, nn FROM 'testdata/lists.parquet' ORDER BY n`, NULL lists and NULL elements included

#### Scenario: Large inserts survive a restart
- **WHEN** with a data directory, `CREATE TABLE big AS WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i, 'row ' || i AS s FROM r` and `INSERT INTO big SELECT i + 5000, 'row ' || (i + 5000) FROM big` are executed, the database is closed and opened again, and `SELECT count(*), sum(i), max(s) FROM big` is executed
- **THEN** the result is `(10000, 50005000, 'row 9999')`

#### Scenario: Settings and extensions are not restored
- **WHEN** with a data directory, `SET TimeZone = 'Asia/Tokyo'` and `LOAD` of the test extension `hello` are executed, the database is closed and opened again, and `SHOW TimeZone` and `SELECT hello('x')` are executed
- **THEN** `SHOW TimeZone` returns the database's default zone, and the select fails with category `binding` and a message containing `hello`

#### Scenario: Deletes and updates survive a restart
- **WHEN** with a data directory, `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t SELECT i, 'v' || i FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)`, `DELETE FROM t WHERE id % 1000 = 0`, `UPDATE t SET v = 'changed' WHERE id IN (1, 2500, 4999)` and `DELETE FROM t WHERE id = 3` are executed, the process stops (no checkpoint at close), the database is opened again, and `SELECT count(*), sum(id) FROM t`, `SELECT id, v FROM t WHERE v = 'changed' ORDER BY id` and `SELECT id FROM t LIMIT 3` are executed
- **THEN** the results are `(4994, 12487497)`; `(1, 'changed')`, `(2500, 'changed')`, `(4999, 'changed')`; and `1`, `2`, `4` in this order; and afterwards `INSERT INTO t VALUES (1000, 'again')` succeeds and `INSERT INTO t VALUES (1, 'dup')` fails with category `constraint`

### Requirement: Recovery after a crash
Opening a data directory SHALL replay its write-ahead log. A commit whose
record is incomplete at the end of the log was cut off by a crash before
the commit returned. That record SHALL be dropped and the log truncated
after the last complete record, so the open succeeds with every commit
before it. A record before the end that is damaged (its checksum does not
match, or it cannot be decoded) SHALL fail the open with category `io` and
a message containing `scratchdb.wal` and `damaged`, and SHALL leave the log
unchanged, so no committed data is skipped silently.

#### Scenario: A commit cut off at the end
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `INSERT INTO t VALUES (2)` are executed, the database is closed, the last 5 bytes of `scratchdb.wal` are removed, the database is opened again, and `SELECT a FROM t` is executed
- **THEN** the result is the single row `(1)`; and after `INSERT INTO t VALUES (3)`, closing and opening again, `SELECT a FROM t ORDER BY a` returns `1` and `3`

#### Scenario: A damaged record
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed, the database is closed, one byte inside the first record of `scratchdb.wal` is changed, and the database is opened again
- **THEN** opening fails with category `io` and a message containing `scratchdb.wal` and `damaged`, and `scratchdb.wal` is unchanged

### Requirement: Failed log writes
A commit whose log write or sync fails (a full disk, an I/O error) SHALL
fail with category `io` and a message containing `scratchdb.wal`. Nothing
of the transaction SHALL become visible, and the session SHALL be outside a
transaction afterwards, as after a failed `COMMIT`. The log SHALL be cut
back to its length before the commit, so later commits and the next open
see none of it. If cutting it back fails too, every later commit of the
database SHALL fail with category `io` and a message containing
`scratchdb.wal` until the database is opened again. Statements that only
read keep working.

#### Scenario: A failed write is not committed
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` is executed, the next log write is made to fail, `INSERT INTO t VALUES (1)` is executed, and then `SELECT count(*) FROM t` and `INSERT INTO t VALUES (2)` are executed; the database is closed and opened again, and `SELECT a FROM t` is executed
- **THEN** the first insert fails with category `io` and a message containing `scratchdb.wal`; the count is `0`; the second insert succeeds; and the last select returns the single row `(2)`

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

### Requirement: Tables as Iceberg tables
A checkpoint SHALL store each table as an Iceberg table (format version 3,
decided 2026-12-10 for deletion vectors; tables written as version 2
before are upgraded by their next checkpoint) in the directory
`tables/<schema>/<table>-<id>/` of the data directory (decided
2026-12-07): `<id>` a number that no other table of the data directory
had, so a table dropped and created again, or replaced, gets a new
directory; `<schema>` and `<table>` the names, with every byte other than
ASCII letters, digits, `_` and `-` written as `%` and two hex digits. The
tables SHALL be unpartitioned, their data files Parquet with Iceberg
field ids, encoded as "Table file encoding" says. Each checkpoint of a
table that only gained rows SHALL add one `append` snapshot, unless
"Compaction of table files" merges the new rows with the table's newest
small files. The snapshot SHALL list, in the order of the rows, every
load file whose rows were added as a whole (see "Streaming loads"), as it
is, and one new data file for each run of the other new rows between
them.

A checkpoint of a table that lost rows a checkpoint wrote (`DELETE`, and
the old versions of rows `UPDATE`, `MERGE` and `INSERT ... ON CONFLICT DO
UPDATE` changed) SHALL record them with deletion vectors (merge-on-read,
decided 2026-12-10; it replaces copy-on-write, decided 2026-12-02, as
the rule): each data file that lost rows since the last checkpoint SHALL
get a new deletion vector holding the positions of all its deleted rows
(a `deletion-vector-v1` blob in a Puffin file written by the checkpoint,
which also removes the file's previous vector), and a data file with no
rows left SHALL be removed. The rows the table gained SHALL be added as
for a table that only gained rows. The snapshot SHALL be a `delete`, or an
`overwrite` when it adds data files. Except: when, from the first data
file that lost rows on, the data files hold at least as many deleted rows
(counting earlier deletion vectors) as rows left, the checkpoint SHALL
keep the data files before that file (with their deletion vectors) and
replace that file and every later one with one new data file holding the
table's rows from that file's first remaining row on, in an `overwrite`
snapshot, or a `delete` when no rows are left to write. Either way the
rows SHALL keep their order: the order of the table's rows is the order
of the data files (as their snapshots added them) and, within a file, of
its rows that no deletion vector deletes. Iceberg's Java library and
Spark write deletion vectors for v3 tables in merge-on-read mode, Delta
Lake has deletion vectors, DuckLake delete files (all from
documentation).

Columns SHALL be stored as the nearest Iceberg type: `TINYINT`,
`SMALLINT` and `INTEGER` as `int`, `BIGINT` as `long`, `REAL` as
`float`, `DOUBLE` as `double`, `DECIMAL(p,s)` as `decimal(p, s)`,
`VARCHAR` as `string`, `BYTEA` as `binary`, `DATE`, `TIME`, `TIMESTAMP`,
`TIMESTAMP WITH TIME ZONE` and `UUID` as `date`, `time`, `timestamp`,
`timestamptz` and `uuid`; `INTERVAL` as `string` in scratchdb's interval
text (decided 2026-12-07); list columns as `binary` in scratchdb's own
encoding until step 11 brings Iceberg lists. `NOT NULL` columns SHALL be
`required`. The table property `scratchdb.sql-types` SHALL list the
declared SQL types, and scratchdb SHALL read every column back as its
declared type (DuckLake keeps declared types in its catalog too, tested).

Other tools (pyiceberg, DuckDB's `iceberg_scan`, Spark) SHALL be able to
read the tables as of the last checkpoint; they SHALL NOT write them
(see "Changes by other tools").

#### Scenario: Declared types after a checkpoint
- **WHEN** with a data directory, `CREATE TABLE v AS SELECT true AS b, 1::TINYINT AS ti, 2::SMALLINT AS si, 3 AS i, 4::BIGINT AS bi, 1.5::REAL AS r, 2.25::DOUBLE AS d, 12345678901234567890.123::DECIMAL(38,3) AS dc, 'héllo' AS s, '\x00ff'::BYTEA AS bt, DATE '2024-02-29' AS dt, TIME '12:34:56.789' AS tm, TIMESTAMP '2024-02-29 12:00:00.5' AS ts, TIMESTAMPTZ '2024-02-29 12:00:00+00' AS tz, INTERVAL '-1 month 2 days -3.5 seconds' AS iv, '0190a6f2-7e4b-7c3d-9a1e-123456789abc'::UUID AS u UNION ALL SELECT NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT typeof(ti), typeof(si), typeof(iv), * FROM v` is executed in a session whose time zone is `UTC`
- **THEN** the types are `TINYINT`, `SMALLINT` and `INTERVAL`, and the rows equal those before the checkpoint, the row of NULLs included

#### Scenario: List columns after a checkpoint
- **WHEN** with a data directory, `CREATE TABLE l AS SELECT n, i, nn FROM 'testdata/lists.parquet'` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT n, i, nn FROM l ORDER BY n` is executed
- **THEN** the result equals `SELECT n, i, nn FROM 'testdata/lists.parquet' ORDER BY n`

#### Scenario: Other tools read a checkpointed table
- **WHEN** with a data directory, a table with a column of every type but lists and `INTERVAL` is created and filled, `CHECKPOINT` is executed, and pyiceberg (`StaticTable.from_metadata`) and DuckDB (`iceberg_scan('<data-dir>/tables/public/<table>-<id>')`) read the table directory
- **THEN** both read the same rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)

#### Scenario: Names that are no safe file names
- **WHEN** with a data directory, `CREATE SCHEMA "a/b"`, `CREATE TABLE "a/b"."x:y" (n INTEGER)`, `INSERT INTO "a/b"."x:y" VALUES (1)` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT n FROM "a/b"."x:y"` is executed
- **THEN** the table's directory is `tables/a%2Fb/x%3Ay-<id>`, and the result is the single row `(1)`

#### Scenario: Checkpoints after deletes and updates
- **WHEN** with a data directory, `CREATE TABLE t (id INTEGER, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `CHECKPOINT`, `INSERT INTO t VALUES (3, 'c'), (4, 'd')`, `CHECKPOINT`, `UPDATE t SET v = 'C' WHERE id = 3`, `CHECKPOINT`, `DELETE FROM t WHERE id = 1`, `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT id, v FROM t` is executed
- **THEN** the rows are `(2, 'b')`, `(4, 'd')`, `(3, 'C')` in this order; the third checkpoint's Iceberg snapshot is an `overwrite` that keeps the first data file and replaces the second (it holds one deleted and one remaining row), and the fourth a `delete` that adds a deletion vector for the first data file (one deleted row against three remaining in the files from it on) and keeps both data files

#### Scenario: Deletion vectors
- **WHEN** with a data directory, `CREATE TABLE d AS SELECT i AS id FROM range(10) AS r(i)`, `CHECKPOINT`, `DELETE FROM d WHERE id IN (2, 5)` and `CHECKPOINT` are executed
- **THEN** the table's snapshot is a `delete` that adds one delete file and no data file, with 1 data file, 1 delete file and 2 position deletes in total; the delete file is a Puffin file in the table's `data/` directory

#### Scenario: An update after deletes
- **WHEN** after that, `UPDATE d SET id = id + 100 WHERE id = 7` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT string_agg(id::VARCHAR, ',') FROM d` is executed
- **THEN** the snapshot is an `overwrite` that adds 1 data file and 1 delete file and removes 1 delete file, with 2 data files, 1 delete file and 3 position deletes in total, and the result is `'0,1,3,4,6,8,9,107'`

#### Scenario: A data file without rows left
- **WHEN** with a data directory, `CREATE TABLE f (a INTEGER)`, `INSERT INTO f SELECT i FROM range(10) AS r(i)`, `CHECKPOINT`, `INSERT INTO f SELECT i FROM range(10, 13) AS r(i)`, `CHECKPOINT`, `DELETE FROM f WHERE a IN (1, 10, 11, 12)` and `CHECKPOINT` are executed
- **THEN** the snapshot is a `delete` that removes 1 data file and adds 1 delete file, with 1 data file in total, and `SELECT count(*), sum(a) FROM f` returns `(9, 44)` before and after the database is closed and opened again

#### Scenario: Many deleted rows rewrite the files
- **WHEN** with a data directory, `CREATE TABLE h AS SELECT i AS a FROM range(10) AS r(i)`, `CHECKPOINT`, `DELETE FROM h WHERE a < 3`, `CHECKPOINT`, `DELETE FROM h WHERE a < 5` and `CHECKPOINT` are executed
- **THEN** the second checkpoint's snapshot is a `delete` with 1 delete file and 3 position deletes in total; the third one's is an `overwrite` that adds 1 data file and removes 1, with no delete file in total; and `SELECT string_agg(a::VARCHAR, ',') FROM h` returns `'5,6,7,8,9'` before and after the database is closed and opened again

#### Scenario: A table of format version 2 is upgraded
- **WHEN** a data directory holds a table whose Iceberg metadata has format version 2, and the database opens it and executes `DELETE` of one of its rows and `CHECKPOINT`
- **THEN** the table's new metadata has format version 3 and a `next-row-id`, and the deleted row stays deleted after the database is closed and opened again

#### Scenario: Other tools read a table after deletes and updates
- **WHEN** with a data directory, a table is created, filled, checkpointed, then changed by `UPDATE` and `DELETE`, and checkpointed again, and pyiceberg and DuckDB read its table directory
- **THEN** both read the same rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)

#### Scenario: Other tools read deletion vectors
- **WHEN** with a data directory, a table of 300,000 rows is created and checkpointed, then a tenth of its rows, spread over all its row groups, are deleted, a few are updated, and it is checkpointed again, and pyiceberg and DuckDB read its table directory
- **THEN** the table has a deletion vector, and both read the same rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)

### Requirement: Interrupted and failed checkpoints
A checkpoint cut off by a crash SHALL lose nothing: opening the directory
SHALL remove the Iceberg table versions that the unfinished checkpoint
wrote (recognized by the snapshot summary property `scratchdb.commit`,
which names a commit after the catalog file's) and replay the log, which
still holds its commits. A crash after the catalog file was written but
before the log was truncated SHALL not apply a commit twice: replay SHALL
skip the commits the catalog file holds. A checkpoint that fails while
running SHALL remove what it wrote in the same way and fail with category
`io`.

A damaged `scratchdb.catalog` SHALL fail the open with category `io` and
a message containing `scratchdb.catalog`.

#### Scenario: A checkpoint cut off after writing a table
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `INSERT INTO t VALUES (2)` are executed, the process stops after the next checkpoint wrote the table's new Iceberg version but before it wrote `scratchdb.catalog`, the database is opened again, and `SELECT a FROM t ORDER BY a` is executed
- **THEN** the result is `1` and `2`, and the table's newest Iceberg version is the one of the first checkpoint

#### Scenario: A checkpoint cut off before truncating the log
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed, the process stops after a checkpoint wrote `scratchdb.catalog` but before it truncated `scratchdb.wal`, the database is opened again, and `SELECT count(*) FROM t` is executed
- **THEN** the count is `1`

#### Scenario: A damaged catalog file
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` and `CHECKPOINT` are executed, the database is closed, `scratchdb.catalog` is replaced by `{`, and the database is opened again
- **THEN** opening fails with category `io` and a message containing `scratchdb.catalog`

### Requirement: Changes by other tools
scratchdb's Iceberg tables SHALL be written only by scratchdb (decided
2026-12-07). A table version that scratchdb did not write (its snapshot
has no `scratchdb.commit` property, or one not after the catalog file's)
SHALL be an error naming the table, with category `io`:
- at a checkpoint, when the next version already exists: the checkpoint
  fails and removes what it wrote; the log keeps every commit;
- at opening, when a version newer than the catalog file's exists: the
  open fails, and nothing is removed.

Snowflake-managed Iceberg tables likewise take writes only from
Snowflake, and PostgreSQL and DuckDB own their files (from documentation).

#### Scenario: A version written by another tool, found at opening
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `CHECKPOINT` are executed, the database is closed, another tool commits a new version to the table's Iceberg directory, and the database is opened again
- **THEN** opening fails with category `io` and a message containing `public.t` and `another tool`, and the other tool's version is still there

#### Scenario: A version written by another tool, found at a checkpoint
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `CHECKPOINT` are executed, another tool commits a new version to the table's Iceberg directory, `INSERT INTO t VALUES (2)` and `CHECKPOINT` are executed
- **THEN** the second `CHECKPOINT` fails with category `io` and a message containing `public.t` and `another tool`, and `SELECT count(*) FROM t` returns `2`

### Requirement: Cleanup of table files
A data directory's `tables/` SHALL hold only what the catalog file and
the two newest versions of each table need, and the data files that an
open transaction still reads. After a checkpoint, each table it wrote
SHALL keep two snapshots in its newest metadata (the new one and its
parent) and only the files these two versions reference: their metadata
files, manifest lists, manifests and data files, plus
`version-hint.text`. Older metadata files and every other file in the
table's `metadata/` and `data/` SHALL be deleted, except data files that
an open transaction still reads (see "Tables read from their files"):
those SHALL be deleted by the first checkpoint after no transaction reads
them any more, or at the next opening. The directory of a dropped or
replaced table SHALL be deleted by the first checkpoint whose catalog
file no longer lists it and after which no open transaction reads its
files, and its schema's directory too if it is left empty.

A failed checkpoint SHALL leave the tables it wrote as they were before
it. Opening a data directory SHALL do the same cleanup for every table,
after removing the versions of interrupted checkpoints, and SHALL delete
every entry under `tables/` that is no table of the catalog file, as
well as schema directories left empty. Cleanup SHALL NOT fail a
checkpoint or an opening: a file that cannot be deleted stays until the
next one. A table another tool wrote to SHALL be left as it is (the open
or the checkpoint fails as before).

Iceberg keeps snapshots for 5 days and removes orphan files older than 3
days, because other writers may be committing; Delta Lake's `VACUUM`
keeps 7 days; DuckLake cleans up on request (all from documentation).
scratchdb has no other writers and no time travel, so it keeps only the
previous version, for readers in flight.

#### Scenario: Old versions are removed
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, then three times an `INSERT INTO t VALUES (...)` followed by `CHECKPOINT`, are executed
- **THEN** the table's `metadata/` holds two metadata files, the newest two, whose newest lists two snapshots; its `data/` holds three data files; and after the database is opened again `SELECT a FROM t ORDER BY a` returns the three rows

#### Scenario: Other tools read a table after expiry
- **WHEN** a data directory's table was checkpointed three times
- **THEN** pyiceberg and DuckDB's `iceberg_scan` read the same rows as scratchdb

#### Scenario: The directory of a dropped table
- **WHEN** with a data directory, `CREATE SCHEMA s`, `CREATE TABLE s.a (x INTEGER)`, `CHECKPOINT` and `DROP TABLE s.a` are executed
- **THEN** `tables/s/a-<id>/` still exists; after a further `CHECKPOINT`, neither it nor `tables/s/` exists

#### Scenario: The directory of a replaced table
- **WHEN** with a data directory, `CREATE TABLE a (x INTEGER)`, `CHECKPOINT`, `CREATE OR REPLACE TABLE a (y VARCHAR)` and `CHECKPOINT` are executed
- **THEN** `tables/public/` holds one directory, that of the new table

#### Scenario: Files of an interrupted checkpoint
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `INSERT INTO t VALUES (2)` are executed, the process stops after the next checkpoint wrote the table's new version but before it wrote `scratchdb.catalog`, and the database is opened again
- **THEN** the table's `data/` holds one data file, and `SELECT a FROM t ORDER BY a` returns `1` and `2`

#### Scenario: Files of a failed checkpoint
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `INSERT INTO t VALUES (2)` are executed, and the next checkpoint fails after writing the table's new version
- **THEN** the table's directory holds the same files as after the first `CHECKPOINT`

#### Scenario: Leftovers at opening
- **WHEN** a data directory with the checkpointed table `t` is closed, a file `stray.parquet` is put into the table's `data/`, a file `stray.avro` into its `metadata/`, a directory `tables/public/z-99/` and a directory `tables/gone/` are created, and the database is opened again
- **THEN** none of them exists any more, and `SELECT count(*) FROM t` returns the table's rows

#### Scenario: A data file a transaction still reads
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `CHECKPOINT` are executed, session `a` executes `BEGIN` and `SELECT a FROM t`, and session `b` executes `DELETE FROM t`, `CHECKPOINT`, `INSERT INTO t VALUES (2)`, `CHECKPOINT`, `INSERT INTO t VALUES (3)` and `CHECKPOINT`
- **THEN** the first checkpoint's data file still exists and session `a`'s `SELECT a FROM t` returns `1`; after session `a` executes `COMMIT` and session `b` executes `INSERT INTO t VALUES (4)` and `CHECKPOINT`, that data file no longer exists

#### Scenario: The directory of a dropped table a transaction still reads
- **WHEN** with a data directory, `CREATE TABLE d (a INTEGER)`, `INSERT INTO d VALUES (1)` and `CHECKPOINT` are executed, session `a` executes `BEGIN` and `SELECT a FROM d`, and session `b` executes `DROP TABLE d` and `CHECKPOINT`
- **THEN** the table's directory still exists and session `a`'s `SELECT a FROM d` returns `1`; after session `a` executes `COMMIT` and session `b` executes `CHECKPOINT` once more, the directory no longer exists

### Requirement: Saved settings
With a data directory, `SET GLOBAL` and `RESET GLOBAL` SHALL be saved in
the data directory before they take effect, so that after the database
is opened again every database-wide value is as it was. Saving goes
through the write-ahead log and checkpoints (it survives a stop without
a checkpoint, and checkpoints keep it). If saving fails, the statement
SHALL fail with category `io` and the value stay unchanged. A saved
value that no longer reads as a valid value of its setting (a time
zone this system does not have) SHALL be ignored when the database is
opened: the setting keeps its default. Attached catalogs keep no
settings. Without a data directory, database-wide values last until the
database is closed.

#### Scenario: A saved setting survives a restart
- **WHEN** with a data directory, `SET GLOBAL TimeZone = 'Asia/Tokyo'` and `SET GLOBAL checkpoint_threshold = '1MiB'` are executed, the process stops without a checkpoint, the database is opened again, and `SHOW TimeZone`, `SHOW checkpoint_threshold` and `SELECT source FROM information_schema.settings WHERE name = 'checkpoint_threshold'` are executed
- **THEN** the results are `('TimeZone', 'Asia/Tokyo')`, `('checkpoint_threshold', '1.0 MiB')` and `('SET GLOBAL')`

#### Scenario: Checkpoints keep saved settings, RESET GLOBAL drops them
- **WHEN** with a data directory, `SET GLOBAL checkpoint_threshold = '1MiB'`, `SET GLOBAL TimeZone = 'Asia/Tokyo'`, `CHECKPOINT` and `RESET GLOBAL TimeZone` are executed, the database is closed and opened again, and `SHOW checkpoint_threshold` and `SHOW TimeZone` are executed
- **THEN** the results are `('checkpoint_threshold', '1.0 MiB')` and the database's default zone

#### Scenario: The threshold starts checkpoints
- **WHEN** with a data directory, `SET GLOBAL checkpoint_threshold = '1KiB'`, `CREATE TABLE t (a VARCHAR)` and an insert of 1,000 rows of 10-byte values are executed
- **THEN** after the insert returns, `scratchdb.wal` holds no commit and the table's Iceberg directory holds a data file

### Requirement: Tables read from their files
With a data directory, the rows of a table that a checkpoint wrote SHALL
NOT be held in memory once the checkpoint has written its catalog file:
queries SHALL read them from the table's Parquet data files, reading only
the column chunks they use and skipping row groups whose statistics show
that no row can pass the query's filter. The rows of a load file (see
"Streaming loads") SHALL be read in the same way from the moment its
statement has written it. Opening a data directory SHALL read each data
file's footer, but none of its columns, key columns included (see "Keys
of stored rows"). Other rows committed since
the last checkpoint SHALL be held in memory until the next checkpoint
writes them. Query results, declared types and constraints
SHALL be the same as for rows held in memory, and row order SHALL be the
same before and after reopening. `DELETE`, `UPDATE`, `MERGE` and `INSERT ... ON
CONFLICT` SHALL work on such rows as on any other, reading what they
need from the files, without holding the rows they keep: a deleted row is
marked deleted (one bit per row of the changed part of a data file), and
the new version of a changed row is a new row. A row of a data file that
`UPDATE`, `MERGE` or `INSERT ... ON CONFLICT DO UPDATE` changes SHALL
move after the table's other rows (decided 2026-12-10: a checkpoint adds
new rows after the rows of the table's data files; PostgreSQL also may
move an updated row, as its `UPDATE` writes a new tuple wherever there is
room, from documentation; DuckDB and SQLite keep it in place, tested);
rows held in memory keep their place. The write-ahead log SHALL record
such a change without the rows it keeps.

A transaction SHALL keep reading the rows of its snapshot even when
later checkpoints rewrote or dropped the files that hold them (see
"Cleanup of table files"). A data file that is missing or cannot be read
when a query needs it SHALL fail the query with category `io` and a
message containing the file's path; the database keeps working.

DuckDB reads its tables from its database file through a buffer manager,
and an Iceberg reader (pyiceberg, Spark) reads data files per query
(from documentation); PostgreSQL reads tables through its shared buffers.

#### Scenario: Checkpointed rows are read from the files
- **WHEN** with a data directory, `CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 1000000)` and `CHECKPOINT` are executed, and `SELECT count(*), sum(x), min(x), max(x) FROM t` and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` are executed
- **THEN** the results are `(1000000, 500000500000, 1, 1000000)` and `true`

#### Scenario: Opening reads no rows
- **WHEN** after that, the database is closed and opened again, and the same two queries are executed
- **THEN** the results are the same

#### Scenario: Rows since the last checkpoint
- **WHEN** after that, `INSERT INTO t SELECT generate_series FROM generate_series(1000001, 1000100)` and `SELECT x FROM t LIMIT 3 OFFSET 999998` are executed
- **THEN** the rows are `999999`, `1000000`, `1000001` in this order, and `SELECT count(*) FROM t` returns `1000100`

#### Scenario: Declared types without reopening
- **WHEN** with a data directory, the table `v` of "Declared types after a checkpoint" is created and `CHECKPOINT` is executed, and `SELECT typeof(ti), typeof(si), typeof(iv), * FROM v` is executed in a session whose time zone is `UTC` without reopening
- **THEN** the types are `TINYINT`, `SMALLINT` and `INTERVAL`, and the rows equal those before the checkpoint, the row of NULLs included

#### Scenario: Changes to checkpointed rows
- **WHEN** with a data directory, `CREATE TABLE k (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO k VALUES (1, 'a'), (2, 'b'), (3, 'c')` and `CHECKPOINT` are executed, then `UPDATE k SET v = 'B' WHERE id = 2`, `DELETE FROM k WHERE id = 1`, `INSERT INTO k VALUES (4, 'd') ON CONFLICT (id) DO UPDATE SET v = 'D'`, `INSERT INTO k VALUES (3, 'x') ON CONFLICT (id) DO UPDATE SET v = 'C'` and `INSERT INTO k VALUES (2, 'y')` are executed
- **THEN** the last insert fails with category `constraint`, and `SELECT id, v FROM k` returns `(2, 'B')`, `(4, 'd')`, `(3, 'C')` in this order, before and after the database is closed and opened again

#### Scenario: Deletes of checkpointed rows hold no rows
- **WHEN** with a data directory, `CREATE TABLE z AS SELECT generate_series AS x FROM generate_series(1, 1000000)` and `CHECKPOINT` are executed, then `DELETE FROM z WHERE x % 10 = 0` and `UPDATE z SET x = -x WHERE x <= 3`, and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()`, `SELECT count(*), sum(x) FROM z` and `SELECT x FROM z LIMIT 2 OFFSET 899998` are executed
- **THEN** the results are `true`, `(900000, 449999999988)` and the rows `-2`, `-3` in this order; the size of `scratchdb.wal` stays below 1 MiB; and after a `CHECKPOINT`, the database is closed and opened again, the same queries return the same results

#### Scenario: A transaction keeps its snapshot across checkpoints
- **WHEN** with a data directory, `CREATE TABLE s AS SELECT generate_series AS x FROM generate_series(1, 3)` and `CHECKPOINT` are executed, session `a` executes `BEGIN` and `SELECT sum(x) FROM s`, session `b` executes `DELETE FROM s WHERE x = 1`, `CHECKPOINT`, `INSERT INTO s VALUES (10)`, `CHECKPOINT`, `DELETE FROM s WHERE x = 2` and `CHECKPOINT`, and session `a` executes `SELECT sum(x) FROM s`
- **THEN** both of session `a`'s results are `6`, and `SELECT sum(x) FROM s` in session `b` returns `13`

#### Scenario: A data file missing under a running database
- **WHEN** with a data directory, `CREATE TABLE m AS SELECT 1 AS x` and `CHECKPOINT` are executed, the table's data file is deleted by another process, and `SELECT x FROM m` is executed
- **THEN** the query fails with category `io` and a message containing the data file's path, and `SELECT 1` succeeds

### Requirement: Table file encoding
The data files a checkpoint writes SHALL be compressed with `LZ4_RAW`
(decided 2026-12-10; DuckDB and Spark write Snappy by default, Iceberg
and Polars ZSTD, ClickHouse compresses its own parts with LZ4, all from
documentation). Every column chunk of a column that is not `BOOLEAN`
SHALL start dictionary encoded: a `PLAIN` dictionary page, then data
pages of `RLE_DICTIONARY` values. When a chunk's dictionary would hold
more than 1 MiB, the rest of the chunk SHALL be written in `PLAIN` data
pages; when the chunk's first data page, dictionary encoded, together
with its dictionary would take no fewer bytes than the page's values in
`PLAIN` form, the whole chunk SHALL be written in `PLAIN` data pages
without a dictionary (as parquet-mr and Arrow fall back, from
documentation). `BOOLEAN` columns SHALL be written in `PLAIN` data
pages. Row groups SHALL hold at most 122,880 rows. Data files written
before this requirement (Snappy, `PLAIN`) SHALL be read as before.

#### Scenario: A column of few distinct values is dictionary encoded
- **WHEN** with a data directory, `CREATE TABLE t AS SELECT i AS id, 'status ' || (i % 4) AS s, i % 3 AS k, i % 2 = 0 AS b FROM range(10000) AS r(i)` and `CHECKPOINT` are executed
- **THEN** the table's one data file has one row group whose column chunks are all compressed with `LZ4_RAW`; the chunks of `s` and `k` have a dictionary page of 4 and 3 values and list the encoding `RLE_DICTIONARY`; the chunk of `id` has no dictionary page (unique values); the chunk of `b` has none either

#### Scenario: Rows read back from dictionary-encoded files
- **WHEN** the database of the previous scenario is closed and opened again, and `SELECT count(*), count(DISTINCT s), sum(k), sum(id), count(*) FILTER (WHERE b) FROM t` is executed
- **THEN** the result is `(10000, 4, 9999, 49995000, 5000)`

#### Scenario: A dictionary that grows beyond 1 MiB
- **WHEN** with a data directory, `CREATE TABLE w AS SELECT i, repeat('x', 50) || (i - i % 2) AS s FROM range(50000) AS r(i)` (every value twice in a row, 25,000 values of 51 to 55 bytes) and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT count(*), count(DISTINCT s), min(s), max(length(s)) FROM w` is executed
- **THEN** the column chunk of `s` has a dictionary page and also data pages in `PLAIN` encoding, and the result is `(50000, 25000, 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx0', 55)`

#### Scenario: NULLs and a column without values
- **WHEN** with a data directory, `CREATE TABLE n (a INTEGER, s VARCHAR)`, `INSERT INTO n SELECT CASE WHEN i % 3 = 0 THEN NULL ELSE i % 5 END, NULL FROM range(1000) AS r(i)` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT count(a), count(DISTINCT a), count(s), sum(a) FROM n` is executed
- **THEN** the result is `(666, 5, 0, 1332)`

#### Scenario: Other tools read the encoded files
- **WHEN** with a data directory, a table with a column of every type but lists and `INTERVAL` is created and filled with repeated values, `CHECKPOINT` is executed, and pyiceberg and DuckDB read the table directory
- **THEN** both read the same rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)

### Requirement: Compaction of table files
A data file of a table SHALL count as small when it holds fewer than
983,040 rows (eight row groups). When a checkpoint writes rows a table
gained, and the table's newest data files (in the order of their rows)
are seven or more small files in a row, the checkpoint SHALL write the
rows of those files and the new rows as one data file in an `overwrite`
snapshot that removes them, instead of an `append` snapshot (decided
2026-12-10; Iceberg compacts with its `rewrite_data_files` action, Delta
Lake with `OPTIMIZE`, DuckLake with `ducklake_merge_adjacent_files`, all
on request, from documentation). Files that are not small, and the files
before them, SHALL be kept. The rows SHALL keep their order. A
checkpoint of a table that lost rows SHALL not merge small files: it
writes deletion vectors or replaces files as "Tables as Iceberg tables"
says. An Iceberg snapshot written by
a checkpoint SHALL NOT list manifests whose entries are all deleted.

#### Scenario: The eighth small file merges the run
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)` is executed, then eight times `INSERT INTO t VALUES (<n>)` (for n = 1 to 8) followed by `CHECKPOINT`
- **THEN** after the seventh checkpoint the table's snapshot is an `append` with 7 data files; after the eighth it is an `overwrite` that adds 1 data file and deletes 7, with 1 data file in total; its manifest list names no manifest whose entries are all deleted after a ninth insert and checkpoint; and after the database is closed and opened again, `SELECT string_agg(a::VARCHAR, ',') FROM t` returns `'1,2,3,4,5,6,7,8'`

#### Scenario: Large files are kept
- **WHEN** with a data directory, `CREATE TABLE t AS SELECT i AS a FROM range(1000000) AS r(i)` and `CHECKPOINT` are executed, then eight times `INSERT INTO t VALUES (-1)` followed by `CHECKPOINT`
- **THEN** after the last checkpoint the table has 2 data files: the first one of 1,000,000 rows, unchanged, and one of 8 rows; `SELECT count(*), sum(a) FROM t` returns `(1000008, 499999499992)`

#### Scenario: Fewer than seven small files stay
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `INSERT INTO t VALUES (2)` and `CHECKPOINT` are executed
- **THEN** the table's snapshot is an `append` with 2 data files

### Requirement: Streaming loads
A statement SHALL write its new rows into a load file when, with a data
directory, the rows that one `INSERT` or `CREATE TABLE ... AS` statement
adds to a table reach 122,880 (one row group of a table file): a new Parquet file,
a *load file*, in the subdirectory `loads/` of the data directory while
it runs, encoded as "Table file encoding" says, instead of holding them
in memory (decided 2026-12-10: DuckDB writes the row groups of large
inserts into its database file while the transaction runs and logs only
where they are, PostgreSQL skips its WAL for a table created in the same
transaction under `wal_level=minimal`, Iceberg writers always write data
files before they commit, all from documentation). Rows SHALL be checked
as before (`NOT NULL`, keys, `ON CONFLICT DO NOTHING`); a statement SHALL
write at most one load file, whatever its size. Once the statement has
written its file, its rows SHALL be read from the file, as "Tables read
from their files" says, and SHALL NOT be held in memory. Smaller
statements, other statements (`UPDATE`, `DELETE`, `MERGE`, `INSERT ...
ON CONFLICT DO UPDATE`) and databases without a data directory SHALL
hold their rows in memory as before.

A commit SHALL write a reference to each load file it makes visible (the
file's name and the rows it uses) to the write-ahead log instead of the
rows, after the file is synced to disk; the commit is durable as "Durable
commits" says. Opening the data directory SHALL read the referenced
files' rows again; a referenced file that is missing or damaged SHALL
fail the open with category `io`. A checkpoint SHALL add each load file
whose rows the table only gained to its Iceberg table as a data file as
it is, without writing its rows again (a hard link; a copy of its rows
where the file system refuses links), see "Tables as Iceberg tables".

A load file SHALL be deleted when nothing needs it any more: when its
statement fails or its transaction rolls back; after a checkpoint has
written its rows into the table's Iceberg table, once no open
transaction reads it; and at opening, every file in `loads/` that the
write-ahead log does not reference (left by a crash) SHALL be deleted.

#### Scenario: A load larger than the memory limit
- **WHEN** with a data directory, `SET GLOBAL memory_limit = '16MiB'`, `CREATE TABLE big (x BIGINT)` and `INSERT INTO big SELECT generate_series FROM generate_series(1, 4000000)` are executed, and then `SELECT count(*), sum(x) FROM big` and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()`
- **THEN** the insert returns `count = 4000000` (without a data directory it fails with category `resources`: its rows take 32 MB), and the results are `(4000000, 8000002000000)` and `true`

#### Scenario: The log holds a reference
- **WHEN** after that, the size of `scratchdb.wal` and the files in `loads/` are looked at, the process stops (no checkpoint at close), the database is opened again, and `SELECT count(*), sum(x) FROM big` is executed
- **THEN** `scratchdb.wal` is smaller than 64 KiB, `loads/` holds one file, and the result is `(4000000, 8000002000000)`

#### Scenario: The threshold
- **WHEN** with a data directory, `CREATE TABLE s AS SELECT generate_series AS x FROM generate_series(1, 122879)` and then `CREATE TABLE l AS SELECT generate_series AS x FROM generate_series(1, 122880)` are executed
- **THEN** after the first statement `loads/` holds no file, after the second one file, and `SELECT count(*) FROM s` and `SELECT count(*) FROM l` return `122879` and `122880`

#### Scenario: A failed statement and a rollback leave no file
- **WHEN** with a data directory, `CREATE TABLE k (id BIGINT PRIMARY KEY)`, `INSERT INTO k SELECT generate_series FROM generate_series(1, 200000) UNION ALL SELECT 5`, `BEGIN`, `INSERT INTO k SELECT generate_series FROM generate_series(1, 200000)` and `ROLLBACK` are executed
- **THEN** the first insert fails with category `constraint`, `SELECT count(*) FROM k` returns `0`, and `loads/` holds no file

#### Scenario: Keys of loaded rows across a restart
- **WHEN** with a data directory, `CREATE TABLE k (id BIGINT PRIMARY KEY)` and `INSERT INTO k SELECT generate_series FROM generate_series(1, 200000)` are executed, the process stops (no checkpoint at close), the database is opened again, and `INSERT INTO k VALUES (7)` and `INSERT INTO k VALUES (200001)` are executed
- **THEN** the first insert fails with category `constraint`, the second succeeds, and `SELECT count(*) FROM k` returns `200001`

#### Scenario: Loaded rows keep their place among other rows
- **WHEN** with a data directory, `CREATE TABLE o (x BIGINT)`, `BEGIN`, `INSERT INTO o VALUES (-2), (-1)`, `INSERT INTO o SELECT generate_series FROM generate_series(1, 150000)`, `INSERT INTO o VALUES (-3)` and `COMMIT` are executed, and `SELECT x FROM o LIMIT 3` and `SELECT x FROM o LIMIT 2 OFFSET 150001` are executed before and after the process stops and the database is opened again, and again after `CHECKPOINT` and opening again
- **THEN** the results are `-2`, `-1`, `1` and `150000`, `-3` every time, and the table's last Iceberg snapshot is an `append` that lists three data files of 2, 150,000 and 1 rows

#### Scenario: A checkpoint takes a load file as it is
- **WHEN** with a data directory, `CREATE TABLE c AS SELECT generate_series AS x FROM generate_series(1, 200000)` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT count(*), sum(x) FROM c` is executed
- **THEN** the table's last Iceberg snapshot is an `append` that lists one data file of 200,000 rows, which is the load file (the same file on disk), `loads/` holds no file, and the result is `(200000, 20000100000)`

#### Scenario: A load committed after others
- **WHEN** with a data directory, `CREATE TABLE m (x BIGINT)` is executed, session `a` executes `BEGIN` and `INSERT INTO m SELECT generate_series FROM generate_series(1, 200000)`, session `b` executes `INSERT INTO m VALUES (0)`, and session `a` executes `COMMIT`
- **THEN** `SELECT count(*), sum(x), min(x) FROM m` returns `(200001, 20000100000, 0)` and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` returns `true`, before and after the database is closed and opened again

#### Scenario: Loaded rows changed in the same transaction
- **WHEN** with a data directory, `BEGIN`, `CREATE TABLE r AS SELECT generate_series AS x FROM generate_series(1, 200000)`, `DELETE FROM r WHERE x <= 10`, `UPDATE r SET x = -x WHERE x = 199999` and `COMMIT` are executed, the process stops (no checkpoint at close), the database is opened again, and `SELECT count(*), sum(x), min(x) FROM r` is executed
- **THEN** the result is `(199990, 19999699947, -199999)`

#### Scenario: Files a crash left behind
- **WHEN** with a data directory, a file `loads/stray.parquet` that the log does not reference is put there while the database is closed, and the database is opened
- **THEN** `loads/` holds no file

#### Scenario: Other tools read a loaded table
- **WHEN** with a data directory, a table is created from a query of 200,000 rows, `CHECKPOINT` is executed, and pyiceberg and DuckDB read its table directory
- **THEN** both read the same rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)

### Requirement: Keys of stored rows
With a data directory, `PRIMARY KEY` and `UNIQUE` keys SHALL be enforced
as for rows held in memory (same statements refused, category
`constraint`, a message containing `duplicate key`), but the keys of rows
read from data files (rows a checkpoint wrote, rows of load files) SHALL
NOT be held in memory: a statement that adds keys SHALL check them
against those rows by reading the key columns of the data files, skipping
row groups whose statistics show that none of the new keys can be there.
Only the keys of rows held in memory, and the keys a transaction adds
until it commits, SHALL be held. A checkpoint SHALL release the keys of
the rows it wrote, and opening a data directory SHALL hold no keys of
stored rows. A `DELETE` SHALL NOT read key columns. A commit SHALL also
check the transaction's new keys against rows other transactions
committed after it began, also when a checkpoint stored them since.
Decided 2026-12-11 for step 14.5.2: no key index on disk; PostgreSQL
keeps a B-tree on disk, DuckDB an ART index in its database file,
Snowflake and BigQuery do not enforce keys (from documentation).

#### Scenario: A checkpointed key is refused
- **WHEN** with a data directory, `CREATE TABLE k (id BIGINT PRIMARY KEY, v VARCHAR)`, `INSERT INTO k SELECT generate_series, 'v' FROM generate_series(1, 100000)` and `CHECKPOINT` are executed, and `INSERT INTO k VALUES (500, 'x')` and `INSERT INTO k VALUES (100001, 'y'), (100002, 'z')` are executed
- **THEN** the first insert fails with category `constraint` and a message containing `duplicate key`, the second returns `count = 2`, and `SELECT count(*) FROM k` returns `100002`, before and after the database is closed and opened again

#### Scenario: Keys of checkpointed rows hold no memory
- **WHEN** with a data directory, `CREATE TABLE p (id BIGINT PRIMARY KEY)` and ten statements `INSERT INTO p SELECT generate_series FROM generate_series(<100000 k + 1>, <100000 (k + 1)>)` (for k = 0 to 9) are executed, `SELECT used_by_tables >= 8000000 FROM scratchdb_memory()` is read, then `CHECKPOINT` is executed and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` is read
- **THEN** both results are `true`, also the second after the database is closed and opened again, and `INSERT INTO p VALUES (999999)` then fails with category `constraint`

#### Scenario: Deleted and changed stored keys are free
- **WHEN** with a data directory, `CREATE TABLE d (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO d VALUES (1, 'a'), (2, 'b'), (3, 'c')` and `CHECKPOINT` are executed, then `DELETE FROM d WHERE id = 1`, `UPDATE d SET id = 20 WHERE id = 2`, `INSERT INTO d VALUES (1, 'A'), (2, 'B')` and `UPDATE d SET id = 3 WHERE id = 20` are executed
- **THEN** the inserts return `count = 2`, the last update fails with category `constraint`, and `SELECT id, v FROM d ORDER BY id` returns `(1, 'A')`, `(2, 'B')`, `(3, 'c')`, `(20, 'b')`

#### Scenario: Upserts and MERGE against stored keys
- **WHEN** with a data directory, `CREATE TABLE u (id INTEGER PRIMARY KEY, n INTEGER UNIQUE)`, `INSERT INTO u VALUES (1, 10), (2, 20)` and `CHECKPOINT` are executed, then `INSERT INTO u VALUES (2, 99), (3, 30) ON CONFLICT DO NOTHING`, `INSERT INTO u VALUES (4, 10) ON CONFLICT (id) DO UPDATE SET n = 0` and `MERGE INTO u USING (SELECT 5 AS id, 20 AS n) s ON u.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.n)` are executed
- **THEN** the first returns `count = 1`, the second and the `MERGE` fail with category `constraint`, and `SELECT id, n FROM u ORDER BY id` returns `(1, 10)`, `(2, 20)`, `(3, 30)`

#### Scenario: NULLs in stored UNIQUE keys
- **WHEN** with a data directory, `CREATE TABLE n (a INTEGER, b INTEGER, UNIQUE (a, b))`, `INSERT INTO n VALUES (1, NULL), (1, 2)` and `CHECKPOINT` are executed, then `INSERT INTO n VALUES (1, NULL)` and `INSERT INTO n VALUES (1, 2)` are executed
- **THEN** the first returns `count = 1`, the second fails with category `constraint`

#### Scenario: Loads into a table with a key
- **WHEN** with a data directory, `CREATE TABLE l (id BIGINT PRIMARY KEY)`, `INSERT INTO l SELECT generate_series FROM generate_series(1, 200000)` (a load) are executed, then `INSERT INTO l VALUES (150000)`, `INSERT INTO l SELECT generate_series FROM generate_series(199990, 400000)` and `INSERT INTO l SELECT generate_series FROM generate_series(200001, 400000)` are executed
- **THEN** the first two fail with category `constraint`, the third returns `count = 200000`, `SELECT count(*), sum(id) FROM l` returns `(400000, 80000200000)`, and `SELECT used_by_tables < 1048576 FROM scratchdb_memory()` returns `true`

#### Scenario: A concurrent commit stored by a checkpoint
- **WHEN** with a data directory, `CREATE TABLE c (id INTEGER PRIMARY KEY)` is executed, session `a` executes `BEGIN` and `INSERT INTO c VALUES (1)`, session `b` executes `INSERT INTO c VALUES (1)` and `CHECKPOINT`, and session `a` executes `COMMIT`
- **THEN** the commit fails with category `constraint`, and `SELECT count(*) FROM c` returns `1`

#### Scenario: A concurrent commit against a transaction's load
- **WHEN** with a data directory, `CREATE TABLE cl (id BIGINT PRIMARY KEY)` is executed, session `a` executes `BEGIN`, `INSERT INTO cl SELECT generate_series FROM generate_series(1, 200000)` (a load) and `DELETE FROM cl WHERE id = 1`, session `b` executes `INSERT INTO cl VALUES (150000)`, and session `a` executes `COMMIT`
- **THEN** the commit fails with category `constraint`, and `SELECT count(*) FROM cl` returns `1`

#### Scenario: Inserts read only the row groups of their keys
- **WHEN** with a data directory, `CREATE TABLE r (id BIGINT PRIMARY KEY)`, `INSERT INTO r SELECT generate_series FROM generate_series(0, 299999)` (three row groups) and `CHECKPOINT` are executed, and `INSERT INTO r VALUES (300000)` and `INSERT INTO r VALUES (5)` are executed
- **THEN** the first insert succeeds without reading a row group of the table's data file; the second fails with category `constraint` after reading one

### Requirement: Table files written on several threads
Load files SHALL be encoded on up to as many threads as the session's
setting `threads` says (the files of `INSERT` and `CREATE TABLE ... AS`
in "Streaming loads"), and the data files a checkpoint writes on up to
as many as the database-wide value of `threads` says (`SET GLOBAL
threads`, else the config file, else the default; a session's own `SET
threads` does not apply to checkpoints, which also run after commits
and at close). A table's rows, their order and its files' row groups
SHALL NOT depend on the number of threads. Under a memory limit, a load
or checkpoint that succeeds with one thread SHALL succeed with several.

#### Scenario: A load and a checkpoint on several threads
- **WHEN** a database with a data directory executes `SET GLOBAL threads = 4`, `CREATE TABLE t AS SELECT x, 'v' || (x % 1000) AS s FROM generate_series(1, 300000) AS g(x)`, `CHECKPOINT`, is opened again, and `SELECT x FROM t WHERE x % 50000 = 7` and `SELECT count(*), sum(x), count(DISTINCT s) FROM t` are executed
- **THEN** the first query returns `7`, `50007`, `100007`, `150007`, `200007`, `250007` in this order and the second `(300000, 45000150000, 1000)`

#### Scenario: The same table files at any number of threads
- **WHEN** two databases with data directories execute `CREATE TABLE t AS SELECT x, 'v' || (x % 1000) AS s FROM generate_series(1, 300000) AS g(x)`, `CREATE TABLE h AS SELECT x FROM generate_series(1, 100000) AS g(x)`, `INSERT INTO h SELECT x FROM generate_series(100001, 200000) AS g(x)` and `CHECKPOINT`, one with `SET GLOBAL threads = 1` and one with `SET GLOBAL threads = 4` before
- **THEN** the load files of `t` the two databases wrote have the same bytes, and so do the data files of `t` and of `h` (whose rows were held in memory until the checkpoint)

#### Scenario: A load on several threads under a memory limit
- **WHEN** a database with a data directory executes `SET GLOBAL memory_limit = '16MiB'`, `SET threads = 4`, `CREATE TABLE big (x BIGINT)` and `INSERT INTO big SELECT generate_series FROM generate_series(1, 4000000)`
- **THEN** the insert returns `4000000`, and `SELECT count(*), sum(x) FROM big` returns `(4000000, 8000002000000)`

### Requirement: Altered tables are durable
With a data directory, an `ALTER TABLE` SHALL be durable when its commit
returns, like any commit (see "Durable commits"): after a restart, with or
without a checkpoint in between and also after a crash, the table SHALL
have its new name, columns, types, defaults, `NOT NULL` and keys, and its
rows SHALL be as the statement left them. A change of only names,
defaults, `NOT NULL` or keys SHALL NOT rewrite the table's rows; adding,
dropping and retyping columns SHALL rebuild them.

A checkpoint SHALL store an altered table as a new version of its Iceberg
table whose schema has the new columns (schema evolution): a column SHALL
keep its Iceberg field id for as long as it exists, under any name; an
added column SHALL get a field id the table never had; a column whose type
changed SHALL get a new field id. The table SHALL keep its directory
(`tables/<schema>/<table>-<id>/` as named at its first checkpoint) after
`RENAME TO`. The property `scratchdb.sql-types` SHALL list the new
declared types. Other tools SHALL read the altered table as scratchdb
does.

#### Scenario: An altered table after a restart
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR, c INTEGER)`, `INSERT INTO t VALUES (1, '10', 3), (2, '20', 4)`, `CHECKPOINT`, `ALTER TABLE t DROP COLUMN c, ALTER b TYPE INTEGER, ADD COLUMN d VARCHAR DEFAULT 'n'`, `ALTER TABLE t RENAME COLUMN a TO id, RENAME TO items` are executed, the process stops without a checkpoint, the database is opened again, and `SELECT * FROM items ORDER BY id` and `INSERT INTO items (id, b) VALUES (2, 0)` are executed; then `CHECKPOINT` is executed, the database is opened again, and the select is executed again
- **THEN** both selects return the columns `id`, `b`, `d` and the rows `(1, 10, 'n')`, `(2, 20, 'n')`, `typeof(b)` is `INTEGER`, and the insert fails with category `constraint`

#### Scenario: Field ids after a checkpoint
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER, b INTEGER, c INTEGER)`, `INSERT INTO t VALUES (1, 2, 3)`, `CHECKPOINT`, `ALTER TABLE t DROP COLUMN b, ALTER c TYPE BIGINT, ADD COLUMN d INTEGER, RENAME COLUMN a TO x` and `CHECKPOINT` are executed
- **THEN** the table's current Iceberg schema lists `x` with field id 1, `c` with field id 4 (a new one, taken by the second action) and `d` with field id 5, its `last-column-id` is 5, and its directory is the one of the first checkpoint

#### Scenario: Renames keep the data files
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `ALTER TABLE t RENAME COLUMN a TO b, ALTER b SET DEFAULT 5` and `CHECKPOINT` are executed
- **THEN** the second checkpoint's Iceberg metadata has a new schema with the column `b` of field id 1 and the same current snapshot and data file as before

#### Scenario: Other tools read an altered table
- **WHEN** with a data directory, a table is created, filled and checkpointed, then a column is renamed, one dropped, one added with a default and one retyped, and it is checkpointed again, and pyiceberg and DuckDB read its table directory
- **THEN** both read the same column names and rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)

