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
snapshot with one data file, unless "Compaction of table files" merges
it with the table's newest small files.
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

## ADDED Requirements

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
checkpoint that writes rows after `DELETE` or `UPDATE` SHALL replace
files as "Tables as Iceberg tables" says. An Iceberg snapshot written by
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
