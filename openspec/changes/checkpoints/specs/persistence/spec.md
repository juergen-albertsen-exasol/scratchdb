## MODIFIED Requirements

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

## ADDED Requirements

### Requirement: Checkpoints
With a data directory, a checkpoint SHALL write every table changed since
the last checkpoint into its Iceberg table (see "Tables as Iceberg
tables"), write the catalog (schemas, views, and each table's definition
and location) into the file `scratchdb.catalog`, and then truncate the
write-ahead log. Opening the directory SHALL load the tables of the last
checkpoint and replay the log's commits after it, so that every committed
change is restored as before (see "Durable commits").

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

### Requirement: Tables as Iceberg tables
A checkpoint SHALL store each table as an Iceberg table (format version 2)
in the directory `tables/<schema>/<table>-<id>/` of the data directory
(decided 2026-12-07): `<id>` a number that no other table of the data
directory had, so a table dropped and created again, or replaced, gets a
new directory; `<schema>` and `<table>` the names, with every byte other
than ASCII letters, digits, `_` and `-` written as `%` and two hex digits.
The tables SHALL be unpartitioned, their data files Parquet with
Iceberg field ids, compressed with Snappy (decided 2026-12-07; DuckDB
writes Snappy by default, from documentation). Each checkpoint of a table
that gained rows SHALL add one `append` snapshot.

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
