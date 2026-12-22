## REMOVED Requirements

### Requirement: Files until file access
**Reason**: Replaced by the file-access policy of step 18.3 ("File access
directories", "Paths under an allowed directory", "Database files stay
protected").
**Migration**: An admin opens directories with `SET GLOBAL
file_read_directories = [...]` and `SET GLOBAL file_write_directories =
[...]`. With both at their default (the empty list) users who are not
admins are refused as before, with a different message (`outside the
directories users may read` or `write` instead of `needs an admin`).

## ADDED Requirements

### Requirement: File access directories
Users who are not admins SHALL reach files only under the directories of
the global settings `file_read_directories` and `file_write_directories`,
each a list of directories (see the `sql-admin` spec, "List
settings"); both SHALL default to the empty list. A user who is not an
admin SHALL read files (`FROM '<file>'`, `read_parquet(...)`, glob
patterns of either) only under a directory of `file_read_directories`,
and write files (`COPY ... TO '<file>'`) only under a directory of
`file_write_directories`; a directory SHALL contain every file below it,
at any depth. Anything else SHALL fail with category `permission`, a
message containing the path as the statement wrote it and `outside the
directories users may read` (or `write`), and a hint that names the
setting. The check SHALL come before the file is opened, so a refused
statement reveals nothing about the file, not even whether it exists, and
SHALL change nothing.

A session signed in as no one and an admin SHALL read and write any file
the process may, whatever the settings hold. A view SHALL read files with
its owner's rights (see "Views read with their owner's privileges"): a
view of an admin, or of no one, reads any file; a view of another user
reads only under `file_read_directories`, checked at every read.

`ATTACH` and `LOAD` SHALL stay admin-only (see "Admins"), whatever the
settings hold.

DuckDB 2.0.1 (tested) has one list, `allowed_directories`, for reading,
writing and `ATTACH`, effective once `enable_external_access` is off, and
everything allowed by default; PostgreSQL (from documentation) lets only
superusers and members of `pg_read_server_files` /
`pg_write_server_files` reach server files, any path.

#### Scenario: Nothing is open by default
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, and a session signed in as `alice` executes `SELECT count(*) FROM 'testdata/people.parquet'`, `SELECT count(*) FROM read_parquet('testdata/people.parquet')` and `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/x.csv'`
- **THEN** the first two fail with category `permission` and a message containing `testdata/people.parquet` and `outside the directories users may read`, the third with category `permission` and a message containing `outside the directories users may write`, and `$__TEST_DIR__/x.csv` does not exist

#### Scenario: An open directory
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['testdata']`, and `alice` executes `SELECT count(*) AS n FROM 'testdata/people.parquet'` and `SELECT count(*) AS n FROM read_parquet('testdata/people.parquet')`
- **THEN** both return `3`

#### Scenario: A directory contains its subdirectories, not its parent
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['testdata/writers']`, and `alice` executes `SELECT count(*) > 0 AS some FROM 'testdata/writers/duckdb_snappy.parquet'` and `SELECT count(*) FROM 'testdata/people.parquet'`
- **THEN** the first returns `true` and the second fails with category `permission` and a message containing `outside the directories users may read`

#### Scenario: Reading and writing are separate
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `SET GLOBAL file_read_directories = ['$__TEST_DIR__/in']` and `SET GLOBAL file_write_directories = ['$__TEST_DIR__/out']`, and `alice` executes `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/in/a.parquet'`, `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/out/b.parquet'` and `SELECT count(*) FROM '$__TEST_DIR__/out/b.parquet'`
- **THEN** the first fails with category `permission` and a message containing `outside the directories users may write`, the second returns the count `1`, and the third fails with category `permission` and a message containing `outside the directories users may read`

#### Scenario: Admins and the local CLI are not restricted
- **WHEN** the local CLI executes `CREATE USER root PASSWORD 'r' ADMIN` and `SELECT count(*) AS n FROM 'testdata/people.parquet'`, and `root` executes the same query and `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/r.csv'`, with both settings at their default
- **THEN** both queries return `3` and the `COPY` returns `1`

#### Scenario: A view of an admin over a file
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE USER root PASSWORD 'r' ADMIN` and `GRANT CREATE ON SCHEMA public TO alice`; `root` executes `CREATE VIEW people AS SELECT * FROM 'testdata/people.parquet'` and `GRANT SELECT ON people TO alice`; `alice` executes `SELECT count(*) AS n FROM people` and `CREATE VIEW mine AS SELECT * FROM 'testdata/people.parquet'`
- **THEN** the query returns `3`, and the view fails with category `permission` and a message containing `outside the directories users may read`

#### Scenario: A view of a user follows the settings
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE USER bob PASSWORD 'b'`, `GRANT CREATE ON SCHEMA public TO alice` and `SET GLOBAL file_read_directories = ['testdata']`; `alice` executes `CREATE VIEW mine AS SELECT * FROM 'testdata/people.parquet'` and `GRANT SELECT ON mine TO bob`; `bob` executes `SELECT count(*) AS n FROM mine`; the local CLI executes `RESET GLOBAL file_read_directories`; `bob` executes `SELECT count(*) AS n FROM mine`
- **THEN** the first query returns `3`, and the second fails with category `permission` and a message containing `view "mine": ` and `outside the directories users may read`

#### Scenario: ATTACH and LOAD stay admin-only
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['$__TEST_DIR__']` and `SET GLOBAL file_write_directories = ['$__TEST_DIR__']`, and `alice` executes `ATTACH '$__TEST_DIR__/db' AS x` and `LOAD '$__TEST_DIR__/x.sdbx'`
- **THEN** both fail with category `permission` and a message containing `needs an admin`

### Requirement: Paths under an allowed directory
A path SHALL be checked in its real form: relative paths taken against the
process's working directory, `.` and `..` resolved, and every symbolic link
followed; the directories of the settings SHALL be compared in their real
form too. A path SHALL be under a directory when the directory's
components are a prefix of the path's components, so `/data` does not
contain `/data2/x`. A path that is not under an allowed directory before
its symbolic links are followed SHALL be refused without touching the file
system; one that is SHALL be refused when its real form is not. A file
that does not exist under an allowed directory SHALL fail as it does today
(category `io`).

A glob pattern SHALL first be checked by the part before its first
wildcard, its fixed directory, as a path; then every file it matches SHALL
be checked, and one file outside SHALL fail the whole statement (no file
is skipped). The target of `COPY ... TO` SHALL be checked by its directory
when it does not exist yet, and as itself (its symbolic link followed)
when it does.

#### Scenario: `..` cannot climb out
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['testdata/writers']`, and `alice` executes `SELECT count(*) FROM 'testdata/writers/../people.parquet'`
- **THEN** it fails with category `permission` and a message containing `testdata/writers/../people.parquet` and `outside the directories users may read`

#### Scenario: A symbolic link out of a directory
- **WHEN** a directory `<tmp>/open` holds a symbolic link `l.parquet` to `testdata/people.parquet` and a symbolic link `in.parquet` to a copy of it under `<tmp>/open`, the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['<tmp>/open']`, and `alice` executes `SELECT count(*) FROM '<tmp>/open/l.parquet'` and `SELECT count(*) AS n FROM '<tmp>/open/in.parquet'`
- **THEN** the first fails with category `permission` and a message containing `outside the directories users may read`, the second returns `3`

#### Scenario: A symbolic link to an allowed directory
- **WHEN** `<tmp>/link` is a symbolic link to `<tmp>/real`, which holds a copy of `testdata/people.parquet` as `p.parquet`, the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['<tmp>/link']`, and `alice` executes `SELECT count(*) AS n FROM '<tmp>/real/p.parquet'` and `SELECT count(*) AS n FROM '<tmp>/link/p.parquet'`
- **THEN** both return `3`

#### Scenario: Whole components
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['testdata/writer']`, and `alice` executes `SELECT count(*) FROM 'testdata/writers/duckdb_snappy.parquet'`
- **THEN** it fails with category `permission` and a message containing `outside the directories users may read`

#### Scenario: A missing file inside and outside
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['testdata']`, and `alice` executes `SELECT * FROM 'testdata/missing.parquet'` and `SELECT * FROM '/nonexistent-dir/missing.parquet'`
- **THEN** the first fails with category `io`, the second with category `permission` and a message containing `outside the directories users may read`

#### Scenario: Globs
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_read_directories = ['testdata/writers']`, and `alice` executes `SELECT count(*) > 0 AS some FROM 'testdata/writers/duckdb_*.parquet'`, `SELECT count(*) FROM 'testdata/*.parquet'` and `SELECT count(*) FROM 'testdata/writers/../*.parquet'`
- **THEN** the first returns `true`, and the other two fail with category `permission` and a message containing `outside the directories users may read`

#### Scenario: A COPY target
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_write_directories = ['$__TEST_DIR__/out']`, and `alice` executes `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/out/new.csv'`, `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/out/new.csv' (OVERWRITE)` and `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/out/../escape.csv'`
- **THEN** the first two return the count `1`, the third fails with category `permission` and a message containing `outside the directories users may write`, and `$__TEST_DIR__/escape.csv` does not exist

#### Scenario: A COPY target that is a symbolic link out
- **WHEN** `<tmp>/out/l.csv` is a symbolic link to `<tmp>/elsewhere.csv`, the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `SET GLOBAL file_write_directories = ['<tmp>/out']`, and `alice` executes `COPY (SELECT 1 AS a) TO '<tmp>/out/l.csv' (OVERWRITE)`
- **THEN** it fails with category `permission` and a message containing `outside the directories users may write`, and `<tmp>/elsewhere.csv` is unchanged

### Requirement: Database files stay protected
A user who is not an admin SHALL NOT read or write files under the data
directory of the main catalog, the data directory of any attached catalog,
or the temporary directory (`temp_directory`), even when they lie under a
directory of `file_read_directories` or `file_write_directories`, compared
in real form as in "Paths under an allowed directory". Such a statement
SHALL fail with category `permission` and a message containing the path
and `belongs to the database`. Admins and the local CLI are not affected.
This keeps table files (which table privileges guard) out of reach of a
plain file read.

#### Scenario: Table files are not files to read
- **WHEN** a database with the data directory `$__TEST_DIR__/db` executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t AS SELECT 1 AS a`, `CHECKPOINT` and `SET GLOBAL file_read_directories = ['$__TEST_DIR__']`, and `alice` executes `SELECT count(*) FROM '$__TEST_DIR__/db/tables/**/*.parquet'`
- **THEN** it fails with category `permission` and a message containing `belongs to the database`

#### Scenario: The temporary directory
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `SET GLOBAL temp_directory = '$__TEST_DIR__/tmp'` and `SET GLOBAL file_write_directories = ['$__TEST_DIR__']`, and `alice` executes `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/tmp/x.csv'` and `COPY (SELECT 1 AS a) TO '$__TEST_DIR__/y.csv'`
- **THEN** the first fails with category `permission` and a message containing `belongs to the database`, the second returns `1`

#### Scenario: Admins read table files
- **WHEN** a database with the data directory `$__TEST_DIR__/db` executes `CREATE TABLE t AS SELECT 1 AS a` and `CHECKPOINT`, and the local CLI executes `SELECT count(*) AS n FROM '$__TEST_DIR__/db/tables/**/*.parquet'`
- **THEN** the count is `1`
