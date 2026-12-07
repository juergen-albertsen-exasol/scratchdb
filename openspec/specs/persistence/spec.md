# persistence Specification

## Purpose
Tables that survive restarts (step 10.2.2.1): a data directory, opened
with `--data-dir` or `SCRATCHDB_DATA_DIR`, set up safely and locked by one
process at a time; every commit appended to a write-ahead log and synced
before it returns; the log replayed into memory at startup, with a commit
cut off at the end dropped and damage elsewhere refused; failed log
writes that roll the transaction back. Settings and loaded extensions
are not kept. Checkpoints into Iceberg tables follow in step 10.2.2.2.

## Requirements
### Requirement: Opening a data directory
A database SHALL be opened either in memory or with a data directory. The
CLI's `--data-dir` option and the variable `SCRATCHDB_DATA_DIR` choose one
(see the `cli-shell` spec, "Data directory option"). Opening a data
directory SHALL:
- create the directory, with any missing parents, if it does not exist;
- set up an empty directory: write the marker file `scratchdb.format`,
  which holds the format version, and an empty write-ahead log
  `scratchdb.wal`;
- open a directory that holds `scratchdb.format` with a format version
  the binary knows, and restore its contents (see "Durable commits");
- refuse, with category `io`, an existing directory that is not empty and
  holds no `scratchdb.format`, with a message containing the path and `not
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
- **THEN** the result is `(true)`, and `<tmp>/a/b/db` contains `scratchdb.format` and `scratchdb.wal`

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

### Requirement: One process per data directory
While a database has a data directory open, it SHALL hold an exclusive lock
on the file `scratchdb.lock` in that directory, which holds the process id
of the holder. A second open of the same directory, by another process or
by the same one, SHALL fail with category `io` and a message containing the
path, `in use` and the holder's process id, and SHALL change nothing in the
directory. DuckDB 2.0.1 names the conflicting process id too (tested);
PostgreSQL names it from `postmaster.pid` (from documentation). The lock
SHALL be released when the database is closed and when the process ends in
any way, so a crash leaves no lock behind.

#### Scenario: A second open fails
- **WHEN** a database is open with the data directory `<tmp>/d` and a second database is opened with `<tmp>/d` in the same process
- **THEN** the second open fails with category `io` and a message containing `<tmp>/d`, `in use` and the process's id, and the first database still works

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
- rows inserted by `INSERT` and `CREATE TABLE ... AS`.

A commit is durable as a whole: after a crash, a database SHALL hold all of
a commit's changes or none of them. A transaction that rolls back, a
statement that fails, and an open transaction when the database closes or
the process ends SHALL leave nothing in the log. Opening the directory
again SHALL restore every committed change: schemas, tables (columns,
types, `NOT NULL`, defaults, `PRIMARY KEY` and `UNIQUE` keys, rows), and
views (query text and column list). Values of every type the `sql-types`
spec defines SHALL come back equal, NULLs included. Constraints SHALL
hold across the restart: a key inserted before it conflicts with the same
key after it.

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

