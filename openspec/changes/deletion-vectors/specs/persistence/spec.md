## MODIFIED Requirements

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
