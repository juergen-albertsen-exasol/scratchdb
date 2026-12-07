## ADDED Requirements

### Requirement: Cleanup of table files
A data directory's `tables/` SHALL hold only what the catalog file and
the two newest versions of each table need. After a checkpoint, each
table it wrote SHALL keep two snapshots in its newest metadata (the new
one and its parent) and only the files these two versions reference:
their metadata files, manifest lists, manifests and data files, plus
`version-hint.text`. Older metadata files and every other file in the
table's `metadata/` and `data/` SHALL be deleted. The directory of a
dropped or replaced table SHALL be deleted by the first checkpoint whose
catalog file no longer lists it, and its schema's directory too if it is
left empty.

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
