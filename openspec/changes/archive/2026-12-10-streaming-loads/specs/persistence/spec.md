## ADDED Requirements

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

## MODIFIED Requirements

### Requirement: Tables as Iceberg tables
A checkpoint SHALL store each table as an Iceberg table (format version 2)
in the directory `tables/<schema>/<table>-<id>/` of the data directory
(decided 2026-12-07): `<id>` a number that no other table of the data
directory had, so a table dropped and created again, or replaced, gets a
new directory; `<schema>` and `<table>` the names, with every byte other
than ASCII letters, digits, `_` and `-` written as `%` and two hex digits.
The tables SHALL be unpartitioned, their data files Parquet with
Iceberg field ids, encoded as "Table file encoding" says. Each
checkpoint of a table that only gained rows SHALL add one `append`
snapshot, unless "Compaction of table files" merges the new rows with
the table's newest small files. The snapshot SHALL list, in the order of
the rows, every load file whose rows were added as a whole (see
"Streaming loads"), as it is, and one new data file for each run of the
other new rows between them.
A checkpoint of a table that lost or changed rows (`DELETE`, `UPDATE`)
SHALL keep the data files before the first one that holds such a row,
and replace that file and every later one with one new data file holding
the rows from that file's first row on, in one snapshot: `overwrite`, or
`delete` when no rows are left to write (copy-on-write, decided
2026-12-02; no Iceberg delete files). The rows SHALL keep their order.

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
- **THEN** the rows are `(2, 'b')`, `(3, 'C')`, `(4, 'd')` in this order; the third checkpoint's Iceberg snapshot is an `overwrite` that keeps the first data file, and the fourth an `overwrite` that keeps none

#### Scenario: Checkpoint of a table emptied by DELETE
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `DELETE FROM t` and `CHECKPOINT` are executed, the database is closed and opened again, and `SELECT count(*) FROM t` is executed
- **THEN** the count is `0` and the table's last Iceberg snapshot is a `delete` that lists no data files

#### Scenario: Other tools read a table after deletes and updates
- **WHEN** with a data directory, a table is created, filled, checkpointed, then changed by `UPDATE` and `DELETE`, and checkpointed again, and pyiceberg and DuckDB read its table directory
- **THEN** both read the same rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)


### Requirement: Tables read from their files
With a data directory, the rows of a table that a checkpoint wrote SHALL
NOT be held in memory once the checkpoint has written its catalog file:
queries SHALL read them from the table's Parquet data files, reading only
the column chunks they use and skipping row groups whose statistics show
that no row can pass the query's filter. The rows of a load file (see
"Streaming loads") SHALL be read in the same way from the moment its
statement has written it. Opening a data directory SHALL read each data
file's footer and the key columns of tables with keys (the key indexes
stay in memory), but not the other columns. Other rows committed since
the last checkpoint SHALL be held in memory until the next checkpoint
writes them. Query results, row order, declared types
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

