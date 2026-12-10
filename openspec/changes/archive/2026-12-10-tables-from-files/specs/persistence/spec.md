## ADDED Requirements

### Requirement: Tables read from their files
With a data directory, the rows of a table that a checkpoint wrote SHALL
NOT be held in memory once the checkpoint has written its catalog file:
queries SHALL read them from the table's Parquet data files, reading only
the column chunks they use and skipping row groups whose statistics show
that no row can pass the query's filter. Opening a data directory SHALL
read each data file's footer and the key columns of tables with keys
(the key indexes stay in memory), but not the other columns. Rows
committed since the last checkpoint SHALL be held in memory until the
next checkpoint writes them. Query results, row order, declared types
and constraints SHALL be the same as for rows held in memory, before and
after reopening. `DELETE`, `UPDATE`, `MERGE` and `INSERT ... ON
CONFLICT` SHALL work on such rows as on any other, reading what they
need from the files.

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
- **THEN** the last insert fails with category `constraint`, and `SELECT id, v FROM k` returns `(2, 'B')`, `(3, 'C')`, `(4, 'd')` in this order, before and after the database is closed and opened again

#### Scenario: A transaction keeps its snapshot across checkpoints
- **WHEN** with a data directory, `CREATE TABLE s AS SELECT generate_series AS x FROM generate_series(1, 3)` and `CHECKPOINT` are executed, session `a` executes `BEGIN` and `SELECT sum(x) FROM s`, session `b` executes `DELETE FROM s WHERE x = 1`, `CHECKPOINT`, `INSERT INTO s VALUES (10)`, `CHECKPOINT`, `DELETE FROM s WHERE x = 2` and `CHECKPOINT`, and session `a` executes `SELECT sum(x) FROM s`
- **THEN** both of session `a`'s results are `6`, and `SELECT sum(x) FROM s` in session `b` returns `13`

#### Scenario: A data file missing under a running database
- **WHEN** with a data directory, `CREATE TABLE m AS SELECT 1 AS x` and `CHECKPOINT` are executed, the table's data file is deleted by another process, and `SELECT x FROM m` is executed
- **THEN** the query fails with category `io` and a message containing the data file's path, and `SELECT 1` succeeds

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
