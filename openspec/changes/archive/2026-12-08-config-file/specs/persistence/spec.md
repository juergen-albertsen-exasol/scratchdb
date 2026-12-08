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
