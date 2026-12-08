# sql-admin Specification

## Purpose
Administration and introspection through SQL: the settings of a session
and of a database, and the statements that read and change them (`SET`,
`SHOW`, `RESET`, `current_setting`); the read-only schema
`information_schema` with the catalogs, schemas, tables, columns, views
and functions; the listing statements `SHOW TABLES`, `SHOW SCHEMAS` and
`SHOW DATABASES`; `DESCRIBE`; and `version()`. Today the settings are the
session's time zone (`TimeZone`) and `data_dir`; step 12.2 adds the
other settings, `SET GLOBAL` and `SHOW ALL`, from the reference
capability `openspec/reference/sql-admin/`.
## Requirements
### Requirement: Session time zone
Every session SHALL have a time zone, the setting `TimeZone`, which decides
how `TIMESTAMP WITH TIME ZONE` values are read, shown, cast and taken apart
(see the `sql-types` spec, "Timestamps with time zone"). It is the first
setting; step 12 brings the others, `SET GLOBAL` and `SHOW ALL` (decided
2026-12-04). The setting's name SHALL match case-insensitively
(`TimeZone`, `timezone`, `TIMEZONE`) and is shown as `TimeZone`.

Statements (decided 2026-12-04; PostgreSQL and DuckDB 2.0.1 spell the
setting `TimeZone`, tested; MySQL has `SET time_zone` and Snowflake `ALTER
SESSION SET TIMEZONE`, from documentation):
- `SET TimeZone = '<zone>'` and `SET TimeZone TO '<zone>'`, and the SQL
  standard's `SET TIME ZONE '<zone>'`, SHALL set the session's zone to a
  zone named as in the `sql-types` spec, "Time zone names"; the value is a
  string literal;
- `SET TimeZone = DEFAULT`, `SET TimeZone TO DEFAULT`, `SET TIME ZONE
  DEFAULT`, `SET TIME ZONE LOCAL` and `RESET TimeZone` SHALL set it back
  to the database's default;
- `SHOW TimeZone` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('TimeZone', <zone>)`, the zone as "Time zone names" shows
  it. PostgreSQL and DuckDB 2.0.1 (tested) return one column named
  `TimeZone`; scratchdb returns the `name`/`value` row every setting will
  have (the reference spec's form, so step 12's `SHOW ALL` lists the same
  columns);
- `current_setting('<name>')` SHALL return the setting's value as
  `VARCHAR`, as PostgreSQL and DuckDB (tested); the name SHALL be a
  constant, otherwise the call fails with category `binding` and a
  message containing `current_setting` and `constant`.
`SET` and `RESET` SHALL return a result without columns and rows. A new
value applies from the next statement on; within one statement the zone
does not change.

The database's default zone is given when it is opened. The binary SHALL
open it with the operating system's zone (decided 2026-12-04, as DuckDB
2.0.1, tested; PostgreSQL's `initdb` writes the system's zone into its
configuration, and ClickHouse uses the server's system zone, from
documentation): the environment variable `TZ` if it names a zone (a
leading `:` ignored; an absolute path inside the zoneinfo directory names
the zone of that path), otherwise the zone that `/etc/localtime` links to
(the part of the link's target after its last `zoneinfo/`), otherwise the
name in `/etc/timezone`, otherwise `UTC`. A value that names no zone
SHALL fall back to the next source without an error. The SQL logic test
runner opens its databases with `UTC`. A server (step 16) shows its host's
zone unless a client sets one.

A value that names no zone SHALL fail with category `binding` and a
message containing the value and `time zone`, and leave the setting
unchanged. A value that is not a string literal (`SET TimeZone = 2`)
SHALL fail with category `binding` and a message containing `TimeZone`.
`SET`, `RESET`, `SHOW` or `current_setting` of a name other than
`TimeZone` and `data_dir` (see "Data directory setting") SHALL fail with
category `binding` and a message containing the name. `SET GLOBAL
TimeZone = ...` SHALL fail with category `binding` and a message containing
`TimeZone` and `not a global setting`. Other statements beginning with
`SET`, `SHOW` or `RESET` (`SET GLOBAL memory_limit = ...`, `SHOW ALL`)
SHALL fail with category `syntax` and a message containing
`not supported yet`, as statements of later steps do.

#### Scenario: Set and show the time zone
- **WHEN** `SET TimeZone = 'America/New_York'`, then `SHOW TimeZone`, `SELECT current_setting('timezone') AS z, typeof(current_setting('TimeZone')) AS t` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00'` are executed in one session
- **THEN** `SET` returns no columns and no rows, `SHOW` returns the columns `name` and `value` and the single row `('TimeZone', 'America/New_York')`, the first query `('America/New_York', 'VARCHAR')` and the second `('2024-07-01 08:00:00-04')`

#### Scenario: Other spellings
- **WHEN** `SET TIME ZONE 'Asia/Tokyo'` and `SELECT current_setting('TimeZone')`, then `SET timezone TO '+05:30'` and `SELECT current_setting('TimeZone')`, then `SET TIMEZONE = 'z'` and `SELECT current_setting('TimeZone')` are executed
- **THEN** the three queries return `('Asia/Tokyo')`, `('+05:30')` and `('UTC')`

#### Scenario: Back to the default
- **WHEN** a session of a database opened with the default zone `UTC` executes `SET TimeZone = 'Asia/Tokyo'`, `RESET TimeZone`, `SHOW TimeZone`, `SET TIME ZONE 'Asia/Tokyo'`, `SET TIME ZONE LOCAL`, `SHOW TimeZone`, `SET TimeZone = 'Asia/Tokyo'`, `SET TimeZone TO DEFAULT` and `SHOW TimeZone`
- **THEN** each `SHOW` returns `('TimeZone', 'UTC')`

#### Scenario: Settings are per session
- **WHEN** one session of a database executes `SET TimeZone = 'Asia/Tokyo'` and a second session of the same database executes `SHOW TimeZone`
- **THEN** the second session's value is the database's default

#### Scenario: Default from the operating system
- **WHEN** the binary runs `scratchdb -c "SELECT current_setting('TimeZone')" --format csv` with the environment variable `TZ` set to `Asia/Tokyo`, to `:Asia/Tokyo`, to `/usr/share/zoneinfo/Asia/Tokyo`, and to `Nowhere/City` while `/etc/localtime` does not name a zone
- **THEN** the first three print the value `Asia/Tokyo`, and the last `UTC`

#### Scenario: Setting errors
- **WHEN** `SET TimeZone = 'Mars/Olympus'`, `SET TimeZone = 2`, `SET nope = 1`, `SHOW nope`, `RESET nope`, `SELECT current_setting('nope')`, `SET GLOBAL TimeZone = 'UTC'`, `SELECT current_setting(x) FROM (VALUES ('TimeZone')) AS t(x)` and `SHOW ALL` are executed in a session whose time zone is `UTC`, followed by `SHOW TimeZone`
- **THEN** the first fails with category `binding` and a message containing `Mars/Olympus` and `time zone`; the second with category `binding` and a message containing `TimeZone`; the next four with category `binding` and messages containing `nope`; the seventh with category `binding` and a message containing `TimeZone` and `not a global setting`; the eighth with category `binding` and a message containing `current_setting` and `constant`; the ninth with category `syntax` and a message containing `not supported yet`; and `SHOW TimeZone` returns `('TimeZone', 'UTC')`

### Requirement: Data directory setting
The read-only setting `data_dir` SHALL hold the absolute path of the
database's data directory, or SQL `NULL` for a database in memory (see the
`persistence` spec). It is process bootstrap (the `--data-dir` option),
readable through SQL as the reference `sql-admin` spec makes bootstrap
settings readable. PostgreSQL shows `data_directory` (from documentation)
and MySQL `@@datadir` (from documentation); DuckDB lists database paths in
`duckdb_databases()` (from documentation). The name follows the option, as
the config file key `data_dir` does (`ROADMAP.md`, "Config file for
bootstrap settings"). The name SHALL match case-insensitively.
- `SHOW data_dir` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('data_dir', <path>)`;
- `current_setting('data_dir')` SHALL return the path as `VARCHAR`;
- `SET data_dir = ...`, `SET GLOBAL data_dir = ...` and `RESET data_dir`
  SHALL fail with category `binding` and a message containing `data_dir`,
  `read-only` and `--data-dir`, and SHALL leave the value unchanged.

#### Scenario: In memory
- **WHEN** `SHOW data_dir` and `SELECT current_setting('DATA_DIR') IS NULL AS mem, typeof(current_setting('data_dir')) AS t` are executed in a database without a data directory
- **THEN** the results are `('data_dir', NULL)` and `(true, 'VARCHAR')`

#### Scenario: With a data directory
- **WHEN** a database is opened with the relative data directory `<rel>/db` and `SELECT current_setting('data_dir')` is executed
- **THEN** the result is the absolute path of `<rel>/db`: it starts with `/` and ends with `/db`

#### Scenario: Read-only
- **WHEN** `SET data_dir = '/tmp/x'`, `SET GLOBAL data_dir = '/tmp/x'` and `RESET data_dir` are executed in a database without a data directory, followed by `SHOW data_dir`
- **THEN** the three fail with category `binding` and messages containing `data_dir`, `read-only` and `--data-dir`, and `SHOW data_dir` returns `('data_dir', NULL)`

### Requirement: information_schema
Every catalog SHALL have the read-only schema `information_schema` with
these tables, whose columns are `VARCHAR` except `ordinal_position`
(`INTEGER`):

- `catalogs`: `catalog_name`, `data_dir` (the catalog's data directory,
  NULL for one held in memory), one row per catalog, the main catalog
  `scratchdb` first, then the attached ones in the order they were
  attached;
- `schemata`: `catalog_name`, `schema_name`, one row per schema,
  `information_schema` included;
- `tables`: `table_catalog`, `table_schema`, `table_name`, `table_type`
  (`'BASE TABLE'` for a table, `'VIEW'` for a view and for
  `information_schema`'s own tables);
- `columns`: `table_catalog`, `table_schema`, `table_name`,
  `column_name`, `ordinal_position` (from 1), `column_default` (the
  default's SQL text, else NULL), `is_nullable` (`'YES'` or `'NO'`),
  `data_type` (the SQL type name of the `sql-types` capability), one row
  per column of every table and view; a view whose query no longer
  binds has no rows;
- `views`: `table_catalog`, `table_schema`, `table_name`,
  `view_definition` (the view's query text);
- `routines`: `routine_name`, `routine_type` (`'FUNCTION'`),
  `function_type` (`'scalar'`, `'aggregate'`, `'window'` or `'table'`),
  `extension` (the path a loaded extension's function came from, NULL
  for a built-in function), one row per function name and kind,
  aliases included.

The listings SHALL cover every catalog, whichever catalog's
`information_schema` is named, and SHALL show the catalog as the
statement sees it: its own transaction's changes included. The schema
name is matched case-insensitively. `information_schema.<name>` refers
to the default catalog's schema and `<catalog>.information_schema.<name>`
to that catalog's. An unknown table name in it SHALL fail with category
`binding` and a message containing the name.

The schema SHALL be read-only and its name reserved. `INSERT`, `UPDATE`,
`DELETE`, `MERGE`, `CREATE TABLE`, `CREATE VIEW`, `DROP TABLE` and `DROP
VIEW` on it SHALL fail with category `binding` and a message containing
`information_schema is read-only`. `CREATE SCHEMA information_schema`,
`DROP SCHEMA information_schema` and `ATTACH ... AS information_schema`
SHALL fail with category `binding` and a message containing
`information_schema is reserved`.

#### Scenario: information_schema lists its own tables
- **WHEN** `SELECT table_name FROM information_schema.tables WHERE table_schema = 'information_schema' AND table_name IN ('tables', 'columns') ORDER BY table_name` is executed
- **THEN** the rows are `('columns')`, `('tables')`

#### Scenario: Functions are discoverable
- **WHEN** `SELECT DISTINCT routine_name, function_type FROM information_schema.routines WHERE routine_name IN ('upper', 'sum', 'row_number', 'unnest') ORDER BY routine_name` is executed
- **THEN** the rows are `('row_number', 'window')`, `('sum', 'aggregate')`, `('unnest', 'table')`, `('upper', 'scalar')`

#### Scenario: Schemata and catalogs
- **WHEN** `CREATE SCHEMA sales` and `SELECT catalog_name, schema_name FROM information_schema.schemata ORDER BY schema_name` are executed in a database held in memory, then `SELECT catalog_name, data_dir FROM information_schema.catalogs`
- **THEN** the first result is `('scratchdb', 'information_schema')`, `('scratchdb', 'public')`, `('scratchdb', 'sales')`, and the second `('scratchdb', NULL)`

#### Scenario: Attached catalogs are listed
- **WHEN** a directory is attached with `ATTACH '<dir>' AS att`, `CREATE TABLE att.t (a INTEGER)` is executed, then `SELECT table_catalog, table_name FROM att.information_schema.tables WHERE table_schema = 'public'` and `SELECT catalog_name FROM information_schema.catalogs`
- **THEN** the first result is `('att', 't')`, and the second `('scratchdb')`, `('att')` in that order

#### Scenario: Uncommitted changes of the own transaction
- **WHEN** session A executes `BEGIN` and `CREATE TABLE t (a INTEGER)`, then sessions A and B both execute `SELECT count(*) FROM information_schema.tables WHERE table_name = 't'`
- **THEN** session A counts 1 and session B counts 0

#### Scenario: Views and their definitions
- **WHEN** `CREATE VIEW v AS SELECT 1 AS one` and `SELECT table_name, view_definition FROM information_schema.views` are executed
- **THEN** the result is `('v', 'SELECT 1 AS one')`

#### Scenario: Read-only and reserved
- **WHEN** `INSERT INTO information_schema.tables VALUES ('a', 'b', 'c', 'd')`, `DELETE FROM information_schema.tables`, `CREATE TABLE information_schema.x (a INTEGER)` and `CREATE SCHEMA information_schema` are executed
- **THEN** the first three fail with category `binding` and a message containing `information_schema is read-only`, and the last with category `binding` and a message containing `information_schema is reserved`

#### Scenario: Unknown information_schema table
- **WHEN** `SELECT * FROM information_schema.nope` is executed
- **THEN** it fails with category `binding` and a message containing `nope`

#### Scenario: Queries over information_schema
- **WHEN** `CREATE TABLE a (x INTEGER, y INTEGER)`, `CREATE TABLE b (x INTEGER)` and `SELECT t.table_name, count(*) FROM information_schema.tables AS t JOIN information_schema.columns AS c ON c.table_name = t.table_name AND c.table_schema = t.table_schema WHERE t.table_schema = 'public' GROUP BY t.table_name ORDER BY 1` are executed
- **THEN** the rows are `('a', 2)`, `('b', 1)`

### Requirement: Listing statements
`SHOW TABLES` SHALL return the columns `table_catalog`, `table_schema`,
`table_name` and `table_type` with one row per table and view of every
catalog (not those of `information_schema`), ordered by catalog,
schema and name. `SHOW SCHEMAS` SHALL return `catalog_name` and
`schema_name` per schema (not `information_schema`), ordered by both.
`SHOW DATABASES` SHALL return `database_name` and `data_dir` per
catalog, in the order of `information_schema.catalogs`. Each SHALL take
nothing after its keyword (else category `syntax`).

#### Scenario: SHOW TABLES
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.b (x INTEGER)`, `CREATE TABLE a (x INTEGER)`, `CREATE VIEW v AS SELECT 1 AS one` and `SHOW TABLES` are executed
- **THEN** the columns are `table_catalog`, `table_schema`, `table_name`, `table_type` and the rows `('scratchdb', 'public', 'a', 'BASE TABLE')`, `('scratchdb', 'public', 'v', 'VIEW')`, `('scratchdb', 's', 'b', 'BASE TABLE')`

#### Scenario: SHOW TABLES of an empty database
- **WHEN** `SHOW TABLES` is executed in a new database
- **THEN** the result has no rows

#### Scenario: SHOW SCHEMAS and SHOW DATABASES
- **WHEN** `CREATE SCHEMA s`, `SHOW SCHEMAS` and `SHOW DATABASES` are executed in a database held in memory
- **THEN** `SHOW SCHEMAS` returns `('scratchdb', 'public')`, `('scratchdb', 's')`, and `SHOW DATABASES` returns the columns `database_name`, `data_dir` and the row `('scratchdb', NULL)`

#### Scenario: Trailing words
- **WHEN** `SHOW TABLES x` is executed
- **THEN** it fails with category `syntax`

### Requirement: Describe
The system SHALL accept `DESCRIBE` followed by a table or view name
(optionally qualified), a quoted Parquet path, a table function call
such as `read_parquet(...)`, or a query, and return one row per output column in order, with the
`VARCHAR` columns `column_name`, `data_type` (the SQL type name of the
`sql-types` capability) and `is_nullable`. `is_nullable` SHALL be
`'NO'` for a `NOT NULL` column of a table and for a Parquet column that
is required in every file read, and `'YES'` otherwise (view columns,
expressions, partition columns). An unknown name SHALL fail with category
`binding` and a message containing the name; a missing file with
category `io` and a message containing the path.

#### Scenario: Describe a file
- **WHEN** `DESCRIBE 'testdata/people.parquet'` is executed (`id` is required, `name` and `age` optional)
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('age', 'INTEGER', 'YES')` in that order

#### Scenario: Describe a glob
- **WHEN** `DESCRIBE read_parquet('testdata/sales/*.parquet')` is executed
- **THEN** the `column_name`/`data_type` pairs are `('region', 'VARCHAR')`, `('amount', 'INTEGER')` in that order

#### Scenario: Describe a missing file
- **WHEN** `DESCRIBE 'testdata/does_not_exist.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `does_not_exist.parquet`

#### Scenario: Describe a table
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2) DEFAULT 0)` and then `DESCRIBE items` are executed
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('price', 'DECIMAL(10,2)', 'YES')`

#### Scenario: Describe a table made from a query
- **WHEN** `CREATE TABLE people AS SELECT * FROM 'testdata/people.parquet'` and `DESCRIBE people` are executed
- **THEN** the `column_name`/`data_type` pairs are `('id', 'INTEGER')`, `('name', 'VARCHAR')`, `('age', 'INTEGER')`

#### Scenario: Describe an information_schema table
- **WHEN** `DESCRIBE information_schema.tables` is executed
- **THEN** the rows are `('table_catalog', 'VARCHAR', 'YES')`, `('table_schema', 'VARCHAR', 'YES')`, `('table_name', 'VARCHAR', 'YES')`, `('table_type', 'VARCHAR', 'YES')`

#### Scenario: Describe a query
- **WHEN** `DESCRIBE SELECT 1 AS x, 'a' || 'b' AS y` is executed
- **THEN** the rows are `('x', 'BIGINT', 'YES')`, `('y', 'VARCHAR', 'YES')` (integer literals are `BIGINT`)

#### Scenario: Describe an unknown table
- **WHEN** `DESCRIBE no_such_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `no_such_table`

### Requirement: Version through SQL
`version()` SHALL return a `VARCHAR`: `scratchdb `, followed by the same
version that `scratchdb --version` prints.

#### Scenario: Version function
- **WHEN** `SELECT version() AS v` is executed
- **THEN** `v` is `scratchdb ` followed by the version `scratchdb --version` prints

