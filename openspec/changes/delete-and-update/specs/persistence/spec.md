## MODIFIED Requirements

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
that only gained rows SHALL add one `append` snapshot with one data file.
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
