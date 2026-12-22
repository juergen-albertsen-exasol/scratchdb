# sql-admin Specification

## Purpose
Administration and introspection through SQL: the settings of a session
and of a database, and the statements that read and change them (`SET`,
`SHOW`, `RESET`, `current_setting`); the read-only schema
`information_schema` with the catalogs, schemas, tables, columns, views
and functions; the listing statements `SHOW TABLES`, `SHOW SCHEMAS` and
`SHOW DATABASES`; `DESCRIBE`; and `version()`. Settings have a scope
(session, global, bootstrap) and are changed with `SET`, `SET GLOBAL`,
`RESET` and `RESET GLOBAL`, listed by `SHOW ALL` and
`information_schema.settings` with each value's source (step 12.2).
A TOML config file sets bootstrap values and defaults (step 12.3).
Today the settings are `TimeZone`, `checkpoint_threshold`,
`memory_limit` (capability `memory-management`), `data_dir` and
`config_file`; later steps add the other settings of the reference
capability `openspec/reference/sql-admin/`.
## Requirements
### Requirement: Session time zone
Every session SHALL have a time zone, the setting `TimeZone`, which decides
how `TIMESTAMP WITH TIME ZONE` values are read, shown, cast and taken apart
(see the `sql-types` spec, "Timestamps with time zone"). It is a session
setting (see "Setting scopes"): `SET GLOBAL TimeZone` sets the
database-wide zone that sessions use until they set their own. The setting's name SHALL match case-insensitively
(`TimeZone`, `timezone`, `TIMEZONE`) and is shown as `TimeZone`.

Statements (decided 2026-12-04; PostgreSQL and DuckDB 2.0.1 spell the
setting `TimeZone`, tested; MySQL has `SET time_zone` and Snowflake `ALTER
SESSION SET TIMEZONE`, from documentation):
- `SET TimeZone = '<zone>'` and `SET TimeZone TO '<zone>'`, and the SQL
  standard's `SET TIME ZONE '<zone>'`, SHALL set the session's zone to a
  zone named as in the `sql-types` spec, "Time zone names"; the value is a
  string literal;
- `SET TimeZone = DEFAULT`, `SET TimeZone TO DEFAULT`, `SET TIME ZONE
  DEFAULT`, `SET TIME ZONE LOCAL` and `RESET TimeZone` SHALL drop the
  session's own zone, so that the database-wide zone applies again;
- `SHOW TimeZone` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('TimeZone', <zone>)`, the zone as "Time zone names" shows
  it. PostgreSQL and DuckDB 2.0.1 (tested) return one column named
  `TimeZone`; scratchdb returns the `name`/`value` row every setting will
  have (the reference spec's form, so step 12's `SHOW ALL` lists the same
  columns);
- `current_setting('<name>')` SHALL return the setting's value in the
  setting's type (see "Typed setting values"); `current_setting('TimeZone')`
  SHALL return the zone as `VARCHAR`, as PostgreSQL and DuckDB (tested).
  The name SHALL be a constant, otherwise the call fails with category
  `binding` and a message containing `current_setting` and `constant`.
`SET` and `RESET` SHALL return a result without columns and rows. A new
value applies from the next statement on; within one statement the zone
does not change.

The database-wide zone is the one `SET GLOBAL TimeZone` set, else the
database's default zone, which is given when the database is opened. The binary SHALL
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
`SET`, `RESET`, `SHOW` or `current_setting` of a name that is no
setting (see "Setting scopes") SHALL fail with category `binding` and a
message containing the name.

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
- **WHEN** `SET TimeZone = 'Mars/Olympus'`, `SET TimeZone = 2`, `SET nope = 1`, `SHOW nope`, `RESET nope`, `SELECT current_setting('nope')` and `SELECT current_setting(x) FROM (VALUES ('TimeZone')) AS t(x)` are executed in a session whose time zone is `UTC`, followed by `SHOW TimeZone`
- **THEN** the first fails with category `binding` and a message containing `Mars/Olympus` and `time zone`; the second with category `binding` and a message containing `TimeZone`; the next four with category `binding` and messages containing `nope`; the last with category `binding` and a message containing `current_setting` and `constant`; and `SHOW TimeZone` returns `('TimeZone', 'UTC')`

#### Scenario: A database-wide zone
- **WHEN** in a database whose default zone is `UTC`, session A executes `SET TimeZone = 'Asia/Tokyo'`, session B executes `SET GLOBAL TimeZone = 'Europe/Berlin'`, then sessions A, B and a new session C execute `SHOW TimeZone`, then A executes `RESET TimeZone` and `SHOW TimeZone`, and B executes `RESET GLOBAL TimeZone` and `SHOW TimeZone`
- **THEN** A shows `Asia/Tokyo`, B and C show `Europe/Berlin`; after `RESET`, A shows `Europe/Berlin`; after `RESET GLOBAL`, B shows `UTC`

### Requirement: Data directory setting
The read-only setting `data_dir` SHALL hold the absolute path of the
database's data directory, or SQL `NULL` for a database in memory (see the
`persistence` spec). It is process bootstrap (the `--data-dir` option,
the variable `SCRATCHDB_DATA_DIR`, or the key `data_dir` of a config file
named by `--config` or `SCRATCHDB_CONFIG`; see "Config file"), readable
through SQL as the reference `sql-admin` spec makes bootstrap settings
readable. PostgreSQL shows `data_directory` (from documentation)
and MySQL `@@datadir` (from documentation); DuckDB lists database paths in
`duckdb_databases()` (from documentation). The name follows the option, as
the config file key `data_dir` does (see "Config file"). The name SHALL match case-insensitively.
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
- `schemata`: `catalog_name`, `schema_name`, `schema_owner` (the user
  who created the schema, NULL without one), one row per schema,
  `information_schema` included;
- `tables`: `table_catalog`, `table_schema`, `table_name`, `table_type`
  (`'BASE TABLE'` for a table, `'VIEW'` for a view and for
  `information_schema`'s own tables), `table_owner` (the user who
  created the table or view, NULL without one);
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
  aliases included;
- `settings`: one row per setting, as "Listing settings" describes.
- `prepared_statements`: `name`, `statement` (the prepared statement's
  text, without `PREPARE name AS`), one row per prepared statement of the
  statement's session, in the order they were prepared;
- `prepared_statement_parameters`: `statement_name`, `ordinal_position`
  (from 1), `parameter_name` (`$1`, `$2`, ...), `data_type` (the SQL type
  name, as in `columns`), one row per parameter of every prepared
  statement of the statement's session;
- `table_constraints`: `constraint_catalog`, `constraint_schema`,
  `constraint_name`, `table_catalog`, `table_schema`, `table_name`,
  `constraint_type` (`'PRIMARY KEY'` or `'UNIQUE'`), one row per key of
  every table, its primary key first, then its `UNIQUE` keys in the order
  the table declares them;
- `key_column_usage`: `constraint_catalog`, `constraint_schema`,
  `constraint_name`, `table_catalog`, `table_schema`, `table_name`,
  `column_name`, `ordinal_position` (the column's position in the key,
  from 1), one row per column of every key;
- `users`: `user_name`, `is_admin`, one row per user of the database,
  ordered by name (see the `users` spec, "Listing users");
- `roles`, `role_members`, `grants`, `table_privileges`: see the
  `privileges` spec, "Listing grants and roles".
- `sessions`, `queries`: the database's sessions and running statements,
  see "Sessions and running statements".

A key's name is generated, as DuckDB generates it: the table's name and
the key's columns in key order, joined by `_`, then `_pkey` for a primary
key or `_key` for a `UNIQUE` key (`orders_id_pkey`, `k_a_b_pkey`,
`u_x_key`). A key's catalog and schema are its table's. `NOT NULL` is no
row of `table_constraints`.

The prepared statements are the session's own and the users, roles,
memberships, sessions and running statements the database's, whichever catalog's `information_schema` is named. The other listings SHALL cover every catalog, whichever catalog's
`information_schema` is named, and SHALL show the catalog as the
statement sees it: its own transaction's changes included. For a user who is not an admin,
the listings of schemas, tables, views, columns, keys and grants hold only
what the `privileges` spec, "What a user sees", allows. The schema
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

#### Scenario: Prepared statements are listed
- **WHEN** `PREPARE by_id AS SELECT $1 + 1 AS a`, `SELECT name, statement FROM information_schema.prepared_statements` and `SELECT statement_name, ordinal_position, parameter_name, data_type FROM information_schema.prepared_statement_parameters` are executed
- **THEN** the first result is `('by_id', 'SELECT $1 + 1 AS a')` and the second `('by_id', 1, '$1', 'BIGINT')`

#### Scenario: Keys are listed
- **WHEN** `CREATE TABLE k (b INTEGER, a INTEGER, c VARCHAR UNIQUE, PRIMARY KEY (a, b))`, `SELECT constraint_name, table_name, constraint_type FROM information_schema.table_constraints` and `SELECT constraint_name, column_name, ordinal_position FROM information_schema.key_column_usage` are executed
- **THEN** the first result is `('k_a_b_pkey', 'k', 'PRIMARY KEY')`, `('k_c_key', 'k', 'UNIQUE')` and the second `('k_a_b_pkey', 'a', 1)`, `('k_a_b_pkey', 'b', 2)`, `('k_c_key', 'c', 1)`

#### Scenario: A table without keys
- **WHEN** `CREATE TABLE n (x INTEGER NOT NULL)` and `SELECT count(*) FROM information_schema.table_constraints WHERE table_name = 'n'` are executed
- **THEN** the count is `0`

#### Scenario: Users are listed in every catalog
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `ATTACH '<dir>' AS att`, `SELECT user_name FROM information_schema.users` and `SELECT user_name FROM att.information_schema.users` are executed
- **THEN** both return the single row `('alice')`

#### Scenario: Owners are listed
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `GRANT CREATE ON CATALOG scratchdb TO alice`, and a session signed in as `alice` executes `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)`, `SELECT schema_owner FROM information_schema.schemata WHERE schema_name = 's'` and `SELECT table_owner FROM information_schema.tables WHERE table_name = 't'`
- **THEN** both queries return `alice`

### Requirement: Listing statements
`SHOW TABLES` SHALL return the columns `table_catalog`, `table_schema`,
`table_name` and `table_type` with one row per table and view of every
catalog (not those of `information_schema`), ordered by catalog,
schema and name. `SHOW SCHEMAS` SHALL return `catalog_name` and
`schema_name` per schema (not `information_schema`), ordered by both.
`SHOW DATABASES` SHALL return `database_name` and `data_dir` per
catalog, in the order of `information_schema.catalogs`. Each SHALL take
nothing after its keyword (else category `syntax`). `SHOW ROLES` and
`SHOW GRANTS [FOR <name>]` are specified in the `privileges` spec,
"Listing grants and roles"; all of them list only what the session's user
sees.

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

#### Scenario: SHOW ROLES
- **WHEN** `CREATE ROLE writer`, `CREATE ROLE analyst` and `SHOW ROLES` are executed
- **THEN** the column is `role_name` and the rows are `analyst`, `writer`

### Requirement: Describe
The system SHALL accept `DESCRIBE` followed by a table or view name
(optionally qualified), a quoted Parquet path, a table function call
such as `read_parquet(...)`, or a query, and return one row per output column in order, with the
`VARCHAR` columns `column_name`, `data_type` (the SQL type name of the
`sql-types` capability), `is_nullable`, `key` and `default`. `is_nullable` SHALL be
`'NO'` for a `NOT NULL` column of a table and for a Parquet column that
is required in every file read, and `'YES'` otherwise (view columns,
expressions, partition columns). `key` SHALL be `'PRI'` for a column of a
table's primary key, `'UNI'` for a column of one of its `UNIQUE` keys
(and of no primary key), and NULL otherwise; `default` SHALL be the SQL
text of a table column's default as written, and NULL otherwise (decided
2026-12-22, the columns DuckDB and MySQL show, tested for DuckDB). An unknown name SHALL fail with category
`binding` and a message containing the name; a missing file with
category `io` and a message containing the path.

#### Scenario: Describe a file
- **WHEN** `DESCRIBE 'testdata/people.parquet'` is executed (`id` is required, `name` and `age` optional)
- **THEN** the rows are `('id', 'INTEGER', 'NO', NULL, NULL)`, `('name', 'VARCHAR', 'YES', NULL, NULL)`, `('age', 'INTEGER', 'YES', NULL, NULL)` in that order

#### Scenario: Describe a glob
- **WHEN** `DESCRIBE read_parquet('testdata/sales/*.parquet')` is executed
- **THEN** the `column_name`/`data_type` pairs are `('region', 'VARCHAR')`, `('amount', 'INTEGER')` in that order

#### Scenario: Describe a missing file
- **WHEN** `DESCRIBE 'testdata/does_not_exist.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `does_not_exist.parquet`

#### Scenario: Describe a table
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2) DEFAULT 0)` and then `DESCRIBE items` are executed
- **THEN** the rows are `('id', 'INTEGER', 'NO', NULL, NULL)`, `('name', 'VARCHAR', 'YES', NULL, NULL)`, `('price', 'DECIMAL(10,2)', 'YES', NULL, '0')`

#### Scenario: Describe keys and defaults
- **WHEN** `CREATE TABLE k (a INTEGER, b INTEGER, c VARCHAR UNIQUE DEFAULT 'x' || 'y', PRIMARY KEY (a, b))` and `DESCRIBE k` are executed
- **THEN** the rows are `('a', 'INTEGER', 'NO', 'PRI', NULL)`, `('b', 'INTEGER', 'NO', 'PRI', NULL)`, `('c', 'VARCHAR', 'YES', 'UNI', '''x'' || ''y''')`, the last default being the text `'x' || 'y'`

#### Scenario: Describe a table made from a query
- **WHEN** `CREATE TABLE people AS SELECT * FROM 'testdata/people.parquet'` and `DESCRIBE people` are executed
- **THEN** the `column_name`/`data_type` pairs are `('id', 'INTEGER')`, `('name', 'VARCHAR')`, `('age', 'INTEGER')`

#### Scenario: Describe an information_schema table
- **WHEN** `DESCRIBE information_schema.tables` is executed
- **THEN** the rows are `('table_catalog', 'VARCHAR', 'YES', NULL, NULL)`, `('table_schema', 'VARCHAR', 'YES', NULL, NULL)`, `('table_name', 'VARCHAR', 'YES', NULL, NULL)`, `('table_type', 'VARCHAR', 'YES', NULL, NULL)`

#### Scenario: Describe a query
- **WHEN** `DESCRIBE SELECT 1 AS x, 'a' || 'b' AS y` is executed
- **THEN** the rows are `('x', 'BIGINT', 'YES', NULL, NULL)`, `('y', 'VARCHAR', 'YES', NULL, NULL)` (integer literals are `BIGINT`)

#### Scenario: Describe an unknown table
- **WHEN** `DESCRIBE no_such_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `no_such_table`

### Requirement: Version through SQL
`version()` SHALL return a `VARCHAR`: `scratchdb `, followed by the same
version that `scratchdb --version` prints.

#### Scenario: Version function
- **WHEN** `SELECT version() AS v` is executed
- **THEN** `v` is `scratchdb ` followed by the version `scratchdb --version` prints

### Requirement: Setting scopes
Every setting SHALL have one of three scopes:

- **session** (`TimeZone`): `SET <name> = <value>` sets the session's own
  value; `SET GLOBAL <name> = <value>` sets the database-wide value,
  which every session of the database without its own value uses from
  its next statement on, sessions already open included. `RESET <name>`
  (or `SET <name> = DEFAULT`) drops the session's own value; `RESET
  GLOBAL <name>` (or `SET GLOBAL <name> = DEFAULT`) drops the
  database-wide value, so that the default applies.
- **global** (`checkpoint_threshold`): one value for the database, set
  with `SET GLOBAL` and returned to its default with `RESET GLOBAL` (or
  `SET GLOBAL <name> = DEFAULT`). `SET` and `RESET` without `GLOBAL`
  SHALL fail with category `binding` and a message containing `SET
  GLOBAL` or `RESET GLOBAL`, leaving the value unchanged.
- **bootstrap** (`data_dir`): set when the process starts and read-only.
  `SET`, `SET GLOBAL`, `RESET` and `RESET GLOBAL` SHALL fail with
  category `binding` and a message containing the name and `read-only`.

Names SHALL match ASCII case-insensitively, and `SET GLOBAL ... TO` is
accepted like `SET ... TO`. A name that is no setting SHALL fail with
category `binding` and a message containing the name, for `SET`, `SET
GLOBAL`, `RESET`, `RESET GLOBAL`, `SHOW` and `current_setting`. A failed
statement SHALL leave every value unchanged. `SHOW <name>` and
`current_setting(<name>)` SHALL return the value the session uses. The
global values belong to one database: another database in the same
process does not see them. `SET`, `SET GLOBAL`, `RESET` and `RESET
GLOBAL` SHALL return no columns and no rows and are not part of
transactions (`ROLLBACK` does not undo them).

#### Scenario: A global setting
- **WHEN** session A executes `SET GLOBAL checkpoint_threshold = '64MiB'`, and a second session B of the same database executes `SHOW checkpoint_threshold`
- **THEN** B's result is `('checkpoint_threshold', '64.0 MiB')`

#### Scenario: A global setting without GLOBAL
- **WHEN** `SET checkpoint_threshold = '1MiB'` and `RESET checkpoint_threshold` are executed, then `SHOW checkpoint_threshold`
- **THEN** the first fails with category `binding` and a message containing `SET GLOBAL`, the second with category `binding` and a message containing `RESET GLOBAL`, and `SHOW` returns `('checkpoint_threshold', '16.0 MiB')`

#### Scenario: Back to the default
- **WHEN** `SET GLOBAL checkpoint_threshold = '1GB'`, `SHOW checkpoint_threshold`, `RESET GLOBAL checkpoint_threshold` and `SHOW checkpoint_threshold` are executed
- **THEN** the shows return `('checkpoint_threshold', '953.6 MiB')` and `('checkpoint_threshold', '16.0 MiB')`

#### Scenario: Unknown and read-only settings
- **WHEN** `SET GLOBAL nope.missing = 1`, `RESET GLOBAL nope`, `SET GLOBAL data_dir = '/x'` and `RESET GLOBAL data_dir` are executed
- **THEN** the first two fail with category `binding` and messages containing `nope`, the last two with category `binding` and messages containing `data_dir` and `read-only`

#### Scenario: Global values are per database
- **WHEN** a session of one database executes `SET GLOBAL checkpoint_threshold = '1MiB'` and a session of a second database in the same process executes `SHOW checkpoint_threshold`
- **THEN** the second value is `16.0 MiB`

### Requirement: Listing settings
`information_schema` SHALL also have the table `settings`, one row per
setting with the `VARCHAR` columns `name` (as the setting writes it),
`value` (as `SHOW` returns it), `scope` (`'session'`, `'global'` or
`'bootstrap'`), `source`, `source_file` and `description`. `source`
SHALL be `'default'`; `'SET'` for a session's own value; `'SET GLOBAL'`
for a database-wide value, also one saved in a data directory; `'config
file'` for a value the config file gave (see "Config file"); or, for a
bootstrap setting given when the process starts, `'command line'`,
`'environment'` or `'config file'` (`flight_port` and `listen` take the
source of the listener list; without a list, `'default'`; `tls_cert`,
`tls_key` and `allow_plaintext` take their own sources). `source_file` SHALL be the absolute path of the config
file when the source is `'config file'`, else NULL. The rows SHALL
reflect the session that reads them.

`SHOW ALL` SHALL return the columns `name`, `value` and `source`, one row
per setting, ordered by name ignoring case.

#### Scenario: SHOW ALL
- **WHEN** `SET GLOBAL memory_limit = '1GiB'`, `SET GLOBAL temp_directory = '/var/tmp/spill'`, `SET TimeZone = 'Asia/Tokyo'`, `SET threads = 4` and `SHOW ALL` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the columns are `name`, `value`, `source` and the rows `('allow_plaintext', NULL, 'default')`, `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('file_read_directories', '[]', 'default')`, `('file_write_directories', '[]', 'default')`, `('flight_port', NULL, 'default')`, `('idle_session_timeout', '1h', 'default')`, `('listen', NULL, 'default')`, `('max_sessions', '100', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('statement_timeout', '0', 'default')`, `('stream_timeout', '5min', 'default')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('ticket_timeout', '5min', 'default')`, `('TimeZone', 'Asia/Tokyo', 'SET')`, `('tls_cert', NULL, 'default')`, `('tls_key', NULL, 'default')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('allow_plaintext', NULL, 'bootstrap', 'default')`, `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('file_read_directories', '[]', 'global', 'default')`, `('file_write_directories', '[]', 'global', 'default')`, `('flight_port', NULL, 'bootstrap', 'default')`, `('idle_session_timeout', '1h', 'global', 'default')`, `('listen', NULL, 'bootstrap', 'default')`, `('max_sessions', '100', 'global', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('statement_timeout', '0', 'session', 'default')`, `('stream_timeout', '5min', 'global', 'default')`, `('ticket_timeout', '5min', 'global', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`, `('tls_cert', NULL, 'bootstrap', 'default')`, `('tls_key', NULL, 'bootstrap', 'default')`

#### Scenario: The memory limit's row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'memory_limit'` is executed in a new database held in memory
- **THEN** the row is `('global', 'default')`

#### Scenario: The temporary directory's row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'temp_directory'` is executed in a new database held in memory
- **THEN** the row is `('global', 'default')`

#### Scenario: The threads row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'threads'` is executed in a new database held in memory
- **THEN** the row is `('session', 'default')`

#### Scenario: Described
- **WHEN** `SELECT count(*) FROM information_schema.settings WHERE description IS NULL OR description = ''` is executed
- **THEN** the count is 0

### Requirement: Checkpoint threshold setting
The global setting `checkpoint_threshold` SHALL hold the size of the
write-ahead log at which a commit is followed by a checkpoint (see the
`persistence` spec, "Checkpoints"); its default is 16 MiB, and 0 means a
checkpoint after every commit. A value SHALL be a string literal of a
number (fractions allowed) with an optional unit, case-insensitive, an
optional space between: `B`, `KB`, `MB`, `GB`, `TB` (powers of 1000) or
`KiB`, `MiB`, `GiB`, `TiB` (powers of 1024); or an integer literal, a
number of bytes. Fractions of a byte are dropped. The value SHALL be
shown below 1 KiB as `<n> bytes`, else with one decimal in the largest
binary unit that keeps the number at least 1 (`16.0 MiB`). A negative
value, an unknown unit, text that is no number or a size beyond the
`BIGINT` range SHALL fail with category `type` and a message containing
`checkpoint_threshold`, leaving the value unchanged.

#### Scenario: Sizes
- **WHEN** `SET GLOBAL checkpoint_threshold = X` and `SHOW checkpoint_threshold` are executed for X = `'64MiB'`, `'1.5 gib'`, `'10KB'`, `'512'`, `0` and `2048`
- **THEN** the values are `64.0 MiB`, `1.5 GiB`, `9.7 KiB`, `512 bytes`, `0 bytes` and `2.0 KiB`

#### Scenario: Invalid sizes
- **WHEN** `SET GLOBAL checkpoint_threshold = '-1MiB'`, `SET GLOBAL checkpoint_threshold = '1 parsec'`, `SET GLOBAL checkpoint_threshold = 'lots'` and `SET GLOBAL checkpoint_threshold = '99999999 TiB'` are executed, then `SHOW checkpoint_threshold`
- **THEN** each fails with category `type` and a message containing `checkpoint_threshold`, and the value is still `16.0 MiB`

### Requirement: Config file
A database SHALL take bootstrap values and defaults of settings from a
config file when one is read (which file: see the `cli-shell` spec,
"Config file option"). The file is TOML (`ROADMAP.md`, decided
2026-12-02). Each key's full dotted path is a setting's name, matched
ASCII case-insensitively: `checkpoint_threshold = "64MiB"` at the top
level, or `a = ...` under `[s]` for a setting `s.a`. A value SHALL be
accepted where `SET` accepts it: a string as the setting's text, an
integer as a number of bytes for a size, and for a list setting (see
"List settings") an array of strings, or a string as a list of one; a
relative path in a list setting SHALL be taken relative to the file's
directory. The file SHALL be read once, at
start.

Values SHALL apply in this order:
- a bootstrap setting (`data_dir`): the command-line option, else the
  environment variable, else the file, else the default; a relative
  `data_dir` in the file SHALL be taken relative to the file's directory,
  except `:memory:`, which SHALL be kept as it is and means a database
  held in memory (see the `cli-shell` spec, "Data directory option");
- any other setting: a session's own value (`SET`), else a database-wide
  value (`SET GLOBAL`, also one saved in a data directory), else the
  file's, else the default. `RESET GLOBAL` SHALL make the file's value
  apply again.

The parser SHALL read comments, bare and quoted keys, dotted keys,
tables (`[name]`), basic and literal strings, integers (decimal, `0x`,
`0o`, `0b`, with `_` between digits), floats, booleans and arrays of
these, as TOML 1.0 defines them; an array MAY span lines, with comments
and newlines between its values and a comma after the last one.
Multi-line strings, inline tables, arrays of tables, arrays inside arrays
and date-time values SHALL be refused with category `syntax` and a
message containing `not supported in a config file`; an array that is
not closed SHALL fail with category `syntax`.

Any problem SHALL stop startup before the data directory is opened, with
a message that starts with the file's path and the line, `<path>:<line>:`:
- invalid TOML (also a key or table defined twice), category `syntax`;
- a key that names no setting, category `binding` and a message
  containing `unknown setting` and the key, with the hint `did you mean
  "<name>"?` when a setting's name is at most two edits away (ignoring
  case);
- two keys that name one setting, category `binding`, a message
  containing the setting and both lines;
- `config_file` as a key, category `binding`;
- a value the setting does not accept, the category and message `SET`
  gives for it; an array for a setting that takes no list, category
  `binding` and a message containing the setting.

PostgreSQL reads `postgresql.conf` and refuses unknown names; MySQL
reads `my.cnf`; DuckDB has no server config file (from documentation).

#### Scenario: Defaults from the file
- **WHEN** a database is started with a config file `<tmp>/a.toml` holding `# defaults`, `checkpoint_threshold = "64MiB"` and `TimeZone = 'Asia/Tokyo'`, and `SELECT name, value, source, source_file FROM information_schema.settings WHERE name IN ('checkpoint_threshold', 'TimeZone') ORDER BY lower(name)` is executed
- **THEN** the rows are `('checkpoint_threshold', '64.0 MiB', 'config file', <abs>)` and `('TimeZone', 'Asia/Tokyo', 'config file', <abs>)`, `<abs>` the absolute path of `<tmp>/a.toml`

#### Scenario: SET GLOBAL overrides the file, RESET GLOBAL returns to it
- **WHEN** with that file, `SET GLOBAL checkpoint_threshold = '1MiB'`, `SHOW checkpoint_threshold`, `RESET GLOBAL checkpoint_threshold` and `SHOW checkpoint_threshold` are executed
- **THEN** the shows return `('checkpoint_threshold', '1.0 MiB')` and `('checkpoint_threshold', '64.0 MiB')`

#### Scenario: A saved value overrides the file after a restart
- **WHEN** a database with a data directory and that file executes `SET GLOBAL checkpoint_threshold = '1MiB'`, is closed and started again with the same file, and `SELECT value, source FROM information_schema.settings WHERE name = 'checkpoint_threshold'` is executed
- **THEN** the row is `('1.0 MiB', 'SET GLOBAL')`

#### Scenario: Tables and dotted keys name settings
- **WHEN** a database is started with a file holding `[checkpoint]` and `threshold = 2048`, and another with a file holding `checkpoint . threshold = "2KiB"`
- **THEN** both fail with category `binding` and a message containing `unknown setting` and `checkpoint.threshold`, with the hint `did you mean "checkpoint_threshold"?`

#### Scenario: Unknown key
- **WHEN** a database is started with a file `<tmp>/b.toml` whose third line is `checkpoint_treshold = "1MiB"`
- **THEN** startup fails with category `binding` and a message containing `<tmp>/b.toml:3:`, `unknown setting` and `checkpoint_treshold`, with the hint `did you mean "checkpoint_threshold"?`, and the data directory is not created

#### Scenario: Invalid values and syntax
- **WHEN** a database is started with a file holding, in turn, `TimeZone = "Mars/Olympus"`, `TimeZone = 3`, `checkpoint_threshold = "lots"`, `checkpoint_threshold = -1`, `checkpoint_threshold = true`, `checkpoint_threshold = [1]`, `TimeZone = """UTC"""`, `x = 1 2`, `TimeZone = "UTC"` followed by `timezone = "UTC"`, and `config_file = "x.toml"`
- **THEN** each fails with a message containing the file's path and the line: the first two with category `binding` (the first containing `time zone`), the next two with category `type` and `checkpoint_threshold`, the fifth and sixth with category `binding` (the sixth containing `checkpoint_threshold`), the next two with category `syntax` (the seventh containing `not supported in a config file`), and the last two with category `binding` (the ninth containing `TimeZone` and the lines 1 and 2)

#### Scenario: data_dir ":memory:" is not a path
- **WHEN** a database is started with a config file `<tmp>/m.toml` holding `data_dir = ":memory:"` and `checkpoint_threshold = "8MiB"`, and `SELECT current_setting('data_dir') IS NULL AS mem, current_setting('checkpoint_threshold') AS t` is executed
- **THEN** the row is `(true, 8388608)`, and `<tmp>` holds only `m.toml`

#### Scenario: Arrays
- **WHEN** a database is started with a config file `<tmp>/c.toml` whose lines are `file_read_directories = [`, `  "/data",   # comment`, `  'in',`, `]` and `file_write_directories = "/exports"`, and `SELECT name, value, source FROM information_schema.settings WHERE name LIKE 'file%' ORDER BY name` is executed
- **THEN** the rows are `('file_read_directories', ['/data', '<tmp>/in'] as list text, 'config file')` and `('file_write_directories', ['/exports'] as list text, 'config file')`

#### Scenario: Arrays the parser refuses
- **WHEN** a database is started with a file holding, in turn, `file_read_directories = [["/a"]]`, `file_read_directories = ["/a"` (not closed), `file_read_directories = [1]` and `file_read_directories = ["/a", ""]`
- **THEN** the first two fail with category `syntax` (the first containing `not supported in a config file`), the third with category `binding` and a message containing `file_read_directories`, and the fourth with category `type` and a message containing `file_read_directories` and `empty`

### Requirement: Config file setting
The read-only bootstrap setting `config_file` SHALL hold the absolute
path of the config file that was read, or SQL `NULL` when none was. Its
source SHALL be `'command line'` (`--config`), `'environment'`
(`SCRATCHDB_CONFIG`) or `'default'` (the data directory's
`scratchdb.toml`). `SET config_file = ...`, `SET GLOBAL config_file =
...`, `RESET config_file` and `RESET GLOBAL config_file` SHALL fail with
category `binding` and a message containing `config_file`, `read-only`
and `--config`. PostgreSQL's `config_file` setting shows the same (from
documentation).

#### Scenario: Without a file
- **WHEN** `SHOW config_file` and `SET GLOBAL config_file = 'x.toml'` are executed in a database held in memory
- **THEN** the first returns `('config_file', NULL)`, and the second fails with category `binding` and a message containing `config_file`, `read-only` and `--config`

### Requirement: Threads setting
The session setting `threads` (see "Setting scopes") SHALL hold the most
threads one query of the session uses (see the `query-execution` spec,
"Parallel execution"). Its default SHALL be the number of cores the
process may use (1 when that is unknown). A value SHALL be an integer
from 1 to 1024, given as an integer literal or a string literal of one
(spaces around it allowed), and SHALL be shown as the number. Any other
value SHALL fail with category `type` and a message containing
`threads`, leaving the value unchanged. The config file key `threads`
takes the same values (see "Config file").

#### Scenario: Default
- **WHEN** `SELECT CAST(current_setting('threads') AS INTEGER) >= 1` is executed in a new database
- **THEN** the result is `true`

#### Scenario: Set for the session and globally
- **WHEN** session A executes `SET GLOBAL threads = 3` and `SET threads = '2'`, and a second session B of the same database executes `SHOW threads`, then A executes `SHOW threads`, `RESET threads` and `SHOW threads`
- **THEN** B's result is `('threads', '3')`, A's results are `('threads', '2')` and then `('threads', '3')`

#### Scenario: Invalid values
- **WHEN** `SET threads = 0`, `SET threads = 1025`, `SET threads = 'many'`, `SET threads = '2.5'` and `SET threads = -1` are executed, then `SET threads = 4` and `SHOW threads`
- **THEN** each of the first five fails with category `type` and a message containing `threads`, and `SHOW threads` returns `('threads', '4')`

#### Scenario: From the config file
- **WHEN** a database is opened with a config file holding `threads = 2` and `SELECT value, source FROM information_schema.settings WHERE name = 'threads'` is executed
- **THEN** the row is `('2', 'config file')`

### Requirement: Bootstrap settings
The values `scratchdb serve` starts with SHALL be readable through SQL as
read-only bootstrap settings (scope `bootstrap`, see "Setting scopes"):
- `flight_port`: the port the first Flight SQL listener is bound to;
  when `--listen` gave port `0`, the port the operating system chose;
- `listen`: the listener list in normal form: one entry per listener
  in the order given, `flight=<address>:<port>` with the address in its
  normal form (see the `server` spec, "Listen addresses"; `127.0.0.1`
  when the entry names none) and the port as given or the default (`0`
  stays `0`; `flight_port` holds the bound port), joined by `,`;
- `tls_cert` and `tls_key`: the absolute paths of the certificate and
  private key files the server speaks TLS with (see the `server` spec,
  "TLS"), never their contents;
- `allow_plaintext`: whether plaintext beyond localhost was allowed
  (`--allow-plaintext`, `SCRATCHDB_ALLOW_PLAINTEXT` or the config key
  `allow_plaintext`; see the `server` spec, "TLS beyond localhost"),
  `true` or `false`, also when it changed nothing.

All five SHALL be SQL `NULL` when the process runs no server (shell, `-c`,
stdin); `tls_cert` and `tls_key` also when the server speaks plaintext. The Postgres wire protocol's `pg_port` of the reference does not
exist. For each of them:
- `SHOW <name>` SHALL return one row with the columns `name` and `value`;
- `current_setting(<name>)` SHALL return the value as `BIGINT` for
  `flight_port`, as `BOOLEAN` for `allow_plaintext` and as `VARCHAR` for
  the others (see "Typed setting
  values"), and `SHOW` as text;
- `SHOW ALL` and `information_schema.settings` SHALL contain a row for it;
- `SET <name> = ...`, `SET GLOBAL <name> = ...`, `RESET <name>` and
  `RESET GLOBAL <name>` SHALL fail with category `binding` and a message
  containing the name, `read-only` and its option (`--listen` for
  `flight_port` and `listen`, `--tls-cert` for `tls_cert`, `--tls-key`
  for `tls_key`, `--allow-plaintext` for `allow_plaintext`), and SHALL
  leave the value unchanged.

`listen`, `tls_cert`, `tls_key` and `allow_plaintext` are also config
file keys of
`scratchdb serve` (see the `server` spec, "Listener selection" and
"TLS").

#### Scenario: No listener
- **WHEN** `SHOW flight_port`, `SHOW listen`, `SHOW tls_cert`, `SHOW tls_key`, `SHOW allow_plaintext` and `SELECT current_setting('flight_port') IS NULL AS a, current_setting('allow_plaintext') IS NULL AS b` are executed in a session of a database that runs no server
- **THEN** the results are the single rows `('flight_port', NULL)`, `('listen', NULL)`, `('tls_cert', NULL)`, `('tls_key', NULL)`, `('allow_plaintext', NULL)` and `(true, true)`

#### Scenario: Ports of the running server
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`, and a Flight SQL client executes `SHOW flight_port` and `SHOW listen`
- **THEN** the results are the single rows `('flight_port', '<f>')` and `('listen', 'flight=127.0.0.1:0')`

#### Scenario: The default port
- **WHEN** `scratchdb serve --memory` listens on port 50051, and a Flight SQL client executes `SELECT current_setting('flight_port') AS p, current_setting('listen') AS l`
- **THEN** the result is the single row `(50051, 'flight=127.0.0.1:50051')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SELECT name FROM information_schema.settings WHERE name IN ('allow_plaintext', 'flight_port', 'listen', 'tls_cert', 'tls_key') ORDER BY name` is executed
- **THEN** the result is the rows `allow_plaintext`, `flight_port`, `listen`, `tls_cert` and `tls_key`

#### Scenario: Read-only
- **WHEN** `SET flight_port = 6000`, `SET GLOBAL flight_port = 6000`, `RESET listen`, `SET GLOBAL listen = 'flight=0'`, `SET tls_cert = 'c.pem'`, `RESET GLOBAL tls_key` and `SET GLOBAL allow_plaintext = 'true'` are executed
- **THEN** all fail with category `binding` and a message containing the setting's name and `read-only`, the first four also `--listen`, the fifth `--tls-cert`, the sixth `--tls-key` and the seventh `--allow-plaintext`, and `SHOW flight_port` and `SHOW tls_cert` still return `NULL`

#### Scenario: Paths of a TLS server
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started in the repository root `<root>`, and a TLS client executes `SELECT current_setting('tls_cert') AS c, current_setting('tls_key') AS k` and `SELECT source FROM information_schema.settings WHERE name = 'tls_cert'`
- **THEN** the results are the single rows `('<root>/testdata/tls/server-ec.pem', '<root>/testdata/tls/server-ec.key')` and `('command line')`

#### Scenario: A plaintext server
- **WHEN** `scratchdb serve --memory --listen flight=0` runs and a client executes `SHOW tls_cert`
- **THEN** the result is the single row `('tls_cert', NULL)`

#### Scenario: Several listeners and plaintext
- **WHEN** `scratchdb serve --memory --listen flight=0.0.0.0:0,flight=[::1]:6000 --allow-plaintext` listens on port `f` for its first listener, and a Flight SQL client executes `SELECT current_setting('listen') AS l, current_setting('flight_port') = <f> AS p, current_setting('allow_plaintext') AS a, typeof(current_setting('allow_plaintext')) AS t` and `SELECT source FROM information_schema.settings WHERE name = 'allow_plaintext'`
- **THEN** the results are the single rows `('flight=0.0.0.0:0,flight=[::1]:6000', true, true, 'BOOLEAN')` and `('command line')`

#### Scenario: Plaintext not allowed
- **WHEN** `scratchdb serve --memory --listen flight=localhost:0` runs and a client executes `SELECT current_setting('allow_plaintext') AS a, current_setting('listen') AS l`
- **THEN** the result is the single row `(false, 'flight=127.0.0.1:0')`

### Requirement: List settings
A list setting SHALL hold a list of directories: `file_read_directories`
and `file_write_directories` (see the `privileges` spec, "File access
directories"). `SET GLOBAL <name> = <value>` SHALL take a list literal of
string literals (`['/data', '/exports']`, also `ARRAY['/data']`), the
empty list `[]`, or a single string literal, which SHALL mean a list of
that one path. Each path SHALL be made absolute when it is set: a
relative path against the working directory of the process (against the
config file's directory for a value from the file), `.` and `..`
resolved without touching the file system; the path need not exist.
Paths SHALL keep their order; a repeated path SHALL be kept.

The value SHALL fail, leaving the setting unchanged:
- a value that is neither a string literal nor a list literal of string
  literals (`1`, `[1]`, `[NULL]`, `[['/a']]`, `['/a' || 'b']`): category
  `binding`, a message containing the setting's name and `list`, with a
  hint showing a list literal;
- an empty path (`''`, `['/a', '']`): category `type`, a message
  containing the setting's name and `empty`.

`SHOW` and `information_schema.settings` SHALL give the value as list
text, as `SELECT` prints a `VARCHAR[]` (`['/data', '/exports']`, `[]` for
the empty list); `current_setting(<name>)` SHALL return it as a
`VARCHAR[]` (see "Typed setting values"), the empty list when it is
empty, and `current_setting(<name>)::VARCHAR[]` is the same list. `RESET GLOBAL <name>`
SHALL return to the config file's value or the empty list. A value set
with `SET GLOBAL` in a database with a data directory SHALL be saved and
read back when the database opens again. `SET` without `GLOBAL` SHALL
fail as for every global setting (see "Setting scopes").

DuckDB 2.0.1 (tested) takes `allowed_directories` as a list literal,
refuses a plain string ("can't be cast to the destination type
VARCHAR[]") and shows `[/a/, '/b, c/']`; PostgreSQL (from documentation)
writes list settings without brackets, `SET search_path = a, b`, and as
one quoted string in `postgresql.conf`.

#### Scenario: Setting a list
- **WHEN** `SET GLOBAL file_read_directories = ['/data', '/exports']`, `SHOW file_read_directories`, `SELECT current_setting('file_read_directories') AS l` and `SELECT value, source FROM information_schema.settings WHERE name = 'file_read_directories'` are executed
- **THEN** the results are `('file_read_directories', '[''/data'', ''/exports'']')`, the list `['/data', '/exports']` and `('[''/data'', ''/exports'']', 'SET GLOBAL')`

#### Scenario: Empty, one string, and back to the default
- **WHEN** `SHOW file_write_directories`, `SET GLOBAL file_write_directories = '/out'`, `SHOW file_write_directories`, `SET GLOBAL file_write_directories = []`, `SHOW file_write_directories`, `SET GLOBAL file_write_directories = ARRAY['/a']`, `RESET GLOBAL file_write_directories` and `SHOW file_write_directories` are executed
- **THEN** the shows return the values `[]`, `['/out']`, `[]` and `[]`

#### Scenario: Paths are made absolute
- **WHEN** `SET GLOBAL file_read_directories = ['testdata', '/a/./b/../c', 'x, y']` and `SHOW file_read_directories` are executed with the repository root `<root>` as working directory
- **THEN** the value is `['<root>/testdata', '/a/c', '<root>/x, y']`

#### Scenario: Values a list setting refuses
- **WHEN** `SET GLOBAL file_read_directories = 1`, `SET GLOBAL file_read_directories = [1]`, `SET GLOBAL file_read_directories = [NULL]`, `SET GLOBAL file_read_directories = ['/a' || 'b']`, `SET GLOBAL file_read_directories = ['/a', '']`, `SET file_read_directories = ['/a']` and `SHOW file_read_directories` are executed
- **THEN** the first four fail with category `binding` and a message containing `file_read_directories` and `list`, the fifth with category `type` and a message containing `empty`, the sixth with category `binding` and a message containing `SET GLOBAL`, and the value is `[]`

#### Scenario: Lists are saved
- **WHEN** a database with a data directory executes `SET GLOBAL file_read_directories = ['/data', '/it''s']`, is closed and opened again, and `SELECT current_setting('file_read_directories')::VARCHAR[] AS l, source FROM information_schema.settings WHERE name = 'file_read_directories'` is executed
- **THEN** the row is the list `['/data', '/it''s']` and `'SET GLOBAL'`

### Requirement: Typed setting values
`current_setting(<name>)` SHALL return the value of the setting `<name>`
the session uses, typed by the setting (decided 2026-12-22):

| Setting | Type | Value |
|---|---|---|
| `checkpoint_threshold`, `memory_limit` | `BIGINT` | the number of bytes |
| `threads` | `BIGINT` | the number of threads |
| `statement_timeout`, `ticket_timeout`, `stream_timeout`, `idle_session_timeout` | `BIGINT` | the number of milliseconds, `0` when off |
| `max_sessions` | `BIGINT` | the number of sessions |
| `flight_port` | `BIGINT` | the bound port, NULL without a server |
| `allow_plaintext` | `BOOLEAN` | whether plaintext beyond localhost was allowed, NULL without a server |
| `file_read_directories`, `file_write_directories` | `VARCHAR[]` | the paths in order, `[]` when there are none |
| `max_temp_directory_size` | `VARCHAR` | the text `SHOW` gives (`'90% of available disk space'`, `'2.0 GiB'`) |
| `TimeZone`, `data_dir`, `config_file`, `temp_directory`, `listen`, `tls_cert`, `tls_key` | `VARCHAR` | the text `SHOW` gives |

A setting without a value SHALL give SQL `NULL` of its type. `SHOW
<name>`, `SHOW ALL` and `information_schema.settings` SHALL keep giving
every value as text. The type SHALL be known when the statement is bound,
so `typeof(current_setting(<name>))` is the type in the table even when
the value is `NULL`, and the value is a constant of the statement as
before.

DuckDB 2.0.1 (tested) returns each setting in its input type (`threads`
`BIGINT`, `allowed_directories` `VARCHAR[]`, booleans `BOOLEAN`) but
sizes as text (`memory_limit` → `'38.3 GiB'`); PostgreSQL returns text
for every setting (from documentation). scratchdb returns sizes as
numbers of bytes, so they compare and compute without parsing; `SHOW`
keeps the readable form.

#### Scenario: Sizes as bytes
- **WHEN** `SET GLOBAL checkpoint_threshold = '64MiB'`, then `SELECT current_setting('checkpoint_threshold') AS c, typeof(current_setting('checkpoint_threshold')) AS t` and `SHOW checkpoint_threshold` are executed
- **THEN** the results are `(67108864, 'BIGINT')` and `('checkpoint_threshold', '64.0 MiB')`

#### Scenario: Memory limit as bytes
- **WHEN** `SET GLOBAL memory_limit = '1gb'` and `SELECT current_setting('memory_limit') AS m, current_setting('memory_limit') = (SELECT memory_limit FROM scratchdb_memory()) AS same` are executed
- **THEN** the row is `(1000000000, true)`

#### Scenario: Threads as a number
- **WHEN** `SET threads = 3` and `SELECT current_setting('threads') * 2 AS d, typeof(current_setting('threads')) AS t` are executed
- **THEN** the row is `(6, 'BIGINT')`

#### Scenario: A list without a cast
- **WHEN** `SET GLOBAL file_read_directories = ['/data', '/exports']`, then `SELECT typeof(current_setting('file_read_directories')) AS t, list_contains(current_setting('file_read_directories'), '/data') AS has, len(current_setting('file_read_directories')) AS n` are executed
- **THEN** the row is `('VARCHAR[]', true, 2)`

#### Scenario: An empty list is no NULL
- **WHEN** `SELECT current_setting('file_write_directories') IS NULL AS n, len(current_setting('file_write_directories')) AS l` is executed in a new database
- **THEN** the row is `(false, 0)`

#### Scenario: Text settings
- **WHEN** `SET TimeZone = 'Asia/Tokyo'` and `SELECT typeof(current_setting('TimeZone')) AS z, typeof(current_setting('max_temp_directory_size')) AS m, current_setting('max_temp_directory_size') AS v, typeof(current_setting('temp_directory')) AS d` are executed in a new database
- **THEN** the row is `('VARCHAR', 'VARCHAR', '90% of available disk space', 'VARCHAR')`

#### Scenario: NULL of the setting's type
- **WHEN** `SELECT current_setting('flight_port') IS NULL AS p, typeof(current_setting('flight_port')) AS t, typeof(current_setting('data_dir')) AS d` is executed in a database held in memory that runs no server
- **THEN** the row is `(true, 'BIGINT', 'VARCHAR')`

#### Scenario: Old casts keep working
- **WHEN** `SELECT CAST(current_setting('threads') AS INTEGER) >= 1 AS a, current_setting('file_read_directories')::VARCHAR[] = [] AS b` is executed in a new database
- **THEN** the row is `(true, true)`

#### Scenario: A size compared with text
- **WHEN** `SELECT current_setting('checkpoint_threshold') = '16.0 MiB'` is executed
- **THEN** it fails with category `type`, as any `BIGINT` compared with text that is no number does

#### Scenario: SHOW and information_schema stay text
- **WHEN** `SET GLOBAL memory_limit = '2GiB'`, `SHOW memory_limit` and `SELECT value, typeof(value) AS t FROM information_schema.settings WHERE name = 'threads'` are executed
- **THEN** the results are `('memory_limit', '2.0 GiB')` and a row whose `t` is `'VARCHAR'`

#### Scenario: A boolean setting
- **WHEN** `SELECT typeof(current_setting('allow_plaintext')) AS t, current_setting('allow_plaintext') IS NULL AS n` is executed in a database that runs no server
- **THEN** the row is `('BOOLEAN', true)`

### Requirement: Statement timeout setting
The session setting `statement_timeout` (see "Setting scopes") SHALL
hold the longest time a statement may run before it is cancelled (see
the `query-execution` spec, "Cancelling statements"); `0`, the default,
means no limit. A value SHALL be an integer literal, a number of
milliseconds, or a string literal of a number (fractions allowed) with
an optional unit, case-insensitive, an optional space between: `ms`,
`s`, `min`, `h` or `d`; without a unit, milliseconds. A value SHALL be
rounded to whole milliseconds and SHALL be at most 2147483647
milliseconds (about 24.8 days, as in PostgreSQL). The value SHALL be
shown as `0` when off, else in the largest of the units `d`, `h`, `min`,
`s`, `ms` that divides it without remainder, the number directly before
the unit (`30s`, `1500ms`, `5min`). A negative value, an unknown unit,
text that is no number or a value beyond the maximum SHALL fail with
category `type` and a message containing `statement_timeout`, leaving
the value unchanged. The config file key `statement_timeout` takes the
same values (see "Config file").

A statement's time SHALL count from the moment its session starts it,
time spent waiting for other sessions' statements (the database lock)
included. It covers statements that run in a transaction (queries,
`SHOW` lists, `DESCRIBE`, DML, `COPY`, DDL); `SET`, `RESET`, `SHOW`,
`LOAD`, `CHECKPOINT`, `ATTACH`, `DETACH`, transaction statements and the
statements of users, roles and grants are never cancelled by it. A
statement that sets `statement_timeout` is not limited by the value it
sets; the next statement is.

PostgreSQL's `statement_timeout` takes the same units and shows its value
the same way (`30s`, `5min`); MySQL's `max_execution_time` is in
milliseconds and limits `SELECT` only; ClickHouse's `max_execution_time`
is in seconds (all from documentation). DuckDB has no such setting
(tested, 2.0.1).

#### Scenario: Values and how they are shown
- **WHEN** `SET statement_timeout = X` and `SHOW statement_timeout` are executed for X = `'30s'`, `1500`, `'1.5s'`, `'5 MIN'`, `'90s'`, `60000`, `'2h'`, `'1d'`, `'250'`, `0`
- **THEN** the values are `30s`, `1500ms`, `1500ms`, `5min`, `90s`, `1min`, `2h`, `1d`, `250ms` and `0`

#### Scenario: Invalid values
- **WHEN** `SET statement_timeout = -1`, `SET statement_timeout = 'lots'`, `SET statement_timeout = '5 parsecs'`, `SET statement_timeout = '25d'` and `SET statement_timeout = '-5s'` are executed, then `SHOW statement_timeout`
- **THEN** each fails with category `type` and a message containing `statement_timeout`, and `SHOW` returns `('statement_timeout', '0')`

#### Scenario: Session and global values
- **WHEN** session A executes `SET GLOBAL statement_timeout = '1min'` and `SET statement_timeout = '10s'`, a second session B of the same database executes `SHOW statement_timeout`, then A executes `SHOW statement_timeout`, `RESET statement_timeout` and `SHOW statement_timeout`
- **THEN** B's result is `('statement_timeout', '1min')`, A's results are `('statement_timeout', '10s')` and then `('statement_timeout', '1min')`

#### Scenario: Milliseconds in current_setting
- **WHEN** `SET statement_timeout = '30s'` and `SELECT current_setting('statement_timeout') AS t, typeof(current_setting('statement_timeout')) AS k` are executed
- **THEN** the row is `(30000, 'BIGINT')`

#### Scenario: From the config file
- **WHEN** a database is opened with a config file holding `statement_timeout = "2min"` and `SELECT value, scope, source FROM information_schema.settings WHERE name = 'statement_timeout'` is executed
- **THEN** the row is `('2min', 'session', 'config file')`

#### Scenario: A fast statement is not affected
- **WHEN** `SET statement_timeout = '10s'` and `SELECT 42 AS a` are executed
- **THEN** the result is the single row `42`

#### Scenario: Setting statements are not cancelled
- **WHEN** `SET statement_timeout = '1ms'`, `SHOW statement_timeout` and `RESET statement_timeout` are executed
- **THEN** each succeeds and `SHOW` returns `('statement_timeout', '1ms')`

### Requirement: Sessions and running statements
`information_schema.sessions` SHALL have one row per open session of the
database, ordered by `session_id`, with the columns:

- `session_id` (`BIGINT`): the session's id;
- `user_name` (`VARCHAR`): the user it signed in as, NULL for the local
  CLI's session (signed in as no one);
- `client_address` (`VARCHAR`): the client's address and port for a
  Flight SQL session (`127.0.0.1:52144`, `[::1]:52144`), NULL for the
  local CLI's;
- `protocol` (`VARCHAR`): `local` for the local CLI's session, `flight`
  for a Flight SQL session;
- `started_at` (`TIMESTAMP WITH TIME ZONE`): when the session began;
- `state` (`VARCHAR`): `active` while one of its statements is listed in
  `queries`, else `idle in transaction` inside `BEGIN`, else `idle`.

`information_schema.queries` SHALL have one row per running statement,
ordered by `query_id`: a statement from the moment its session starts it
(waiting for another session's write included) until it ends, and a
Flight SQL query until its client has read its last result or dropped
it. The statement that reads `queries` is one of them. Columns:

- `query_id` (`BIGINT`): the statement's id;
- `session_id` (`BIGINT`): its session's id;
- `user_name` (`VARCHAR`): its session's user, NULL for the local CLI;
- `started_at` (`TIMESTAMP WITH TIME ZONE`): when its session started it;
- `state` (`VARCHAR`): `waiting for client` for a Flight SQL query whose
  client has not asked for its results yet, or has stopped reading them
  while they wait for room; else `running`;
- `statement` (`VARCHAR`): its text as the session received it (an
  `EXECUTE` shows its own text, a Flight SQL prepared statement the
  prepared text,
  a bulk ingest `bulk ingest into <table>`);
- `rows` (`BIGINT`): rows it has produced so far: sent towards its
  client, or for `INSERT`, `UPDATE`, `DELETE`, `MERGE`, `COPY` and
  `CREATE TABLE ... AS` passed to their writing;
- `memory` (`BIGINT`): bytes the statement holds now, as far as its own
  threads allocated them (0 when it freed more than it allocated, as a
  `DROP TABLE` does).

Ids SHALL be counted up per database from 1, one sequence for sessions
and one for statements, and never reused while the database is open.
For a user who is not an admin, both tables SHALL hold only the rows of
sessions signed in as that user; admins and the local CLI see every row.
Both tables are the same in every catalog's `information_schema`.

PostgreSQL lists sessions and their current statement in
`pg_stat_activity`, every row to everyone but other users' text hidden;
ClickHouse lists running queries in `system.processes`; MySQL in
`SHOW PROCESSLIST` with small connection ids; DuckDB has only
`current_connection_id()` (from documentation, DuckDB tested).

#### Scenario: The local session and its statement
- **WHEN** the local CLI executes `SELECT session_id, user_name, client_address, protocol, state FROM information_schema.sessions` and `SELECT session_id, state, statement, rows FROM information_schema.queries` on a new database
- **THEN** the first result is `(1, NULL, NULL, 'local', 'active')`, and the second `(1, 'running', 'SELECT session_id, state, statement, rows FROM information_schema.queries', 0)`

#### Scenario: Idle sessions
- **WHEN** session B executes `BEGIN`, session C executes `SELECT 1`, and session A then executes `SELECT session_id, state FROM information_schema.sessions ORDER BY session_id`
- **THEN** the rows are `(1, 'active')` for A, `(2, 'idle in transaction')` for B and `(3, 'idle')` for C

#### Scenario: Start times
- **WHEN** `SELECT count(*) FROM information_schema.sessions AS s JOIN information_schema.queries AS q USING (session_id) WHERE q.started_at >= s.started_at AND q.started_at <= now()` is executed
- **THEN** the count is `1`

#### Scenario: Rows and memory of a running statement
- **WHEN** session A runs `SELECT x FROM range(1000000) AS t(x) ORDER BY x DESC` as a streamed query whose client reads nothing, and session B then executes `SELECT state, rows > 0, memory > 1000000 FROM information_schema.queries WHERE statement LIKE '%ORDER BY x DESC'`
- **THEN** the row is `('waiting for client', true, true)`

#### Scenario: What a user sees
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, sessions signed in as `alice` and as `bob` each execute `SELECT 1`, and then the session of `alice` executes `SELECT user_name FROM information_schema.sessions` and the local CLI `SELECT count(*) FROM information_schema.sessions`
- **THEN** `alice` sees only `('alice')`, and the local CLI counts 3

### Requirement: Stopping statements and sessions
`KILL QUERY <id>` SHALL stop the running statement with that `query_id`:
it fails with category `cancelled` and a message containing `the
statement was cancelled by KILL` (`query-execution`, "Cancelling
statements"); a Flight SQL query not yet read fails when its client asks
for its results. `KILL SESSION <id>` SHALL end the session with that
`session_id`: its running statements stop as by `KILL QUERY`, its open
transaction is rolled back, it leaves `sessions` at once, and every later
statement of it fails with category `cancelled` and a message containing
`the session was ended by KILL` (for Flight SQL, see the `flight-sql`
spec, "Sessions ended by KILL"). Both SHALL return no rows and return as
soon as the stop is requested, without waiting for the statement to end.

The id SHALL be an integer literal. An id of no running statement (or no
open session), or of one the user may not see (see "Sessions and running
statements"), SHALL fail with category `execution` and a message
containing `no running statement has id <id>` (or `no open session has
id <id>`). `KILL SESSION` of the session's own id SHALL fail with
category `execution` and a message containing `cannot end the session it
runs in`. So admins and the local CLI may stop every statement and
session, other users only their own. `KILL` is a statement's first word
only and runs outside transactions (inside `BEGIN` too, which it leaves
open). `KILL` without `QUERY` or `SESSION`, or without an integer, SHALL
fail with category `syntax`.

MySQL has `KILL [QUERY | CONNECTION] <id>`, PostgreSQL the functions
`pg_cancel_backend(pid)` and `pg_terminate_backend(pid)` (both allow
admins everything and users their own sessions), ClickHouse `KILL QUERY
WHERE <condition>`; DuckDB has none (from documentation).

#### Scenario: Stopping a running statement
- **WHEN** session A runs `SELECT count(*) FROM range(10000000000)`, and session B executes `KILL QUERY` with that statement's `query_id`
- **THEN** `KILL QUERY` returns no rows, A's statement fails with category `cancelled` and a message containing `the statement was cancelled by KILL`, and A's next `SELECT 1` returns 1

#### Scenario: Ending a session
- **WHEN** session B executes `BEGIN` and `CREATE TABLE t (a INTEGER)`, session A executes `KILL SESSION 2` (B's id) and `SELECT count(*) FROM information_schema.sessions WHERE session_id = 2`, then B executes `SELECT 1`, and A `SELECT count(*) FROM information_schema.tables WHERE table_name = 't'`
- **THEN** A counts 0 sessions, B's `SELECT 1` fails with category `cancelled` and a message containing `the session was ended by KILL`, and A counts 0 tables

#### Scenario: Unknown ids
- **WHEN** `KILL QUERY 999` and `KILL SESSION 999` are executed
- **THEN** they fail with category `execution` and messages containing `no running statement has id 999` and `no open session has id 999`

#### Scenario: The own session
- **WHEN** the local CLI executes `KILL SESSION 1`, its own id
- **THEN** it fails with category `execution` and a message containing `cannot end the session it runs in`, and `SELECT 1` then returns 1

#### Scenario: Other users' sessions
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'` and `CREATE USER bob PASSWORD 'b'`, a session signed in as `bob` executes `SELECT 1`, and a session signed in as `alice` executes `KILL SESSION` with bob's id, then the local CLI does the same
- **THEN** alice's `KILL` fails with category `execution` and a message containing `no open session has id`, and the local CLI's succeeds

#### Scenario: Syntax
- **WHEN** `KILL 5`, `KILL QUERY` and `KILL QUERY 'x'` are executed
- **THEN** each fails with category `syntax`

#### Scenario: Inside a transaction
- **WHEN** `BEGIN`, `CREATE TABLE t (a INTEGER)`, `KILL QUERY 999`, `INSERT INTO t VALUES (1)`, `COMMIT` and `SELECT count(*) FROM t` are executed
- **THEN** `KILL QUERY 999` fails with category `execution`, the transaction stays open, and the count is 1

### Requirement: Flight SQL limit settings
The database SHALL hold the Flight SQL server's limits as global
settings (see "Setting scopes"; `flight-sql`, "Expiring tickets,
streams and sessions" and "Sign-in limits"), saved in a data directory like other global
settings and accepted as config file keys:

| Setting | Default | Meaning |
|---|---|---|
| `ticket_timeout` | `5min` | how long a ticket waits for its `DoGet` |
| `stream_timeout` | `5min` | how long a response waits for a client that reads nothing |
| `idle_session_timeout` | `1h` | how long a Flight SQL session lives without a call |
| `max_sessions` | `100` | the most Flight SQL sessions at once |

The three timeouts SHALL take, show and refuse values as
`statement_timeout` does (see "Statement timeout setting"), with their
own names in messages; `0` turns one off. `max_sessions` SHALL be an
integer literal or a string literal of an integer from 1 to 1000000; any
other value SHALL fail with category `type` and a message containing
`max_sessions`, leaving the value unchanged. A changed value SHALL apply
from the next check on, to sessions and tickets that exist already. The
settings have no effect without a server.

PostgreSQL's `idle_session_timeout` (off by default) and
`max_connections` (100 by default) correspond to two of them (from
documentation); scratchdb turns its timeouts on by default, since a
server may listen beyond localhost.

#### Scenario: Defaults
- **WHEN** `SHOW ticket_timeout`, `SHOW stream_timeout`, `SHOW idle_session_timeout` and `SHOW max_sessions` are executed in a new database
- **THEN** the results are `('ticket_timeout', '5min')`, `('stream_timeout', '5min')`, `('idle_session_timeout', '1h')` and `('max_sessions', '100')`

#### Scenario: Changed and reset
- **WHEN** `SET GLOBAL ticket_timeout = '30s'`, `SET GLOBAL idle_session_timeout = 0`, `SET GLOBAL max_sessions = 5`, the three `SHOW`s, `RESET GLOBAL max_sessions` and `SHOW max_sessions` are executed
- **THEN** the shows return `('ticket_timeout', '30s')`, `('idle_session_timeout', '0')`, `('max_sessions', '5')` and `('max_sessions', '100')`

#### Scenario: Global only
- **WHEN** `SET stream_timeout = '1min'` is executed
- **THEN** it fails with category `binding` and a message containing `SET GLOBAL`

#### Scenario: Invalid values
- **WHEN** `SET GLOBAL max_sessions = 0`, `SET GLOBAL max_sessions = 'many'`, `SET GLOBAL max_sessions = 2000000` and `SET GLOBAL stream_timeout = '5 parsecs'` are executed, then `SHOW max_sessions` and `SHOW stream_timeout`
- **THEN** the first three fail with category `type` and a message containing `max_sessions`, the fourth with category `type` and a message containing `stream_timeout`, and the shows return `('max_sessions', '100')` and `('stream_timeout', '5min')`

#### Scenario: As numbers
- **WHEN** `SET GLOBAL stream_timeout = '2min'` and `SELECT current_setting('stream_timeout') AS s, current_setting('max_sessions') AS m, typeof(current_setting('ticket_timeout')) AS t` are executed
- **THEN** the row is `(120000, 100, 'BIGINT')`

#### Scenario: From the config file
- **WHEN** a database is opened with a config file holding `max_sessions = 20` and `idle_session_timeout = "10min"`, and `SELECT name, value, source FROM information_schema.settings WHERE name IN ('max_sessions', 'idle_session_timeout') ORDER BY name` is executed
- **THEN** the rows are `('idle_session_timeout', '10min', 'config file')` and `('max_sessions', '20', 'config file')`

### Requirement: Show a definition as SQL
`SHOW CREATE TABLE <name>` and `SHOW CREATE VIEW <name>` SHALL return one
row with one `VARCHAR` column `sql` holding a statement that creates the
object as it is now (decided 2026-12-22; the column name of DuckDB's
`duckdb_tables().sql` and SQLite's `sqlite_master.sql`, tested; MySQL's
`SHOW CREATE TABLE` returns two columns, from documentation). For a table:
`CREATE TABLE <name> (<column> <type>[ NOT NULL][ DEFAULT <expr>], ...[,
PRIMARY KEY (<columns>)][, UNIQUE (<columns>)]...)`, keys in the table's
order, types by their SQL names, defaults as written. For a view:
`CREATE VIEW <name>[ (<columns>)] AS <query>`, the query as stored. The
name SHALL be qualified by its schema unless that is `public`; names that
need quotes SHALL be quoted. `SHOW CREATE TABLE` of a view SHALL show the
view; `SHOW CREATE VIEW` of a table SHALL fail with category `binding` and
a message containing `is a table`. An unknown name SHALL fail with
category `binding` and a message containing the name. A user who is no
admin SHALL need a privilege on the object (as for reading it).

#### Scenario: Show a table
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY, "Mixed Case" VARCHAR NOT NULL DEFAULT 'x', d DECIMAL(10,2), UNIQUE (d))` and `SHOW CREATE TABLE t` are executed
- **THEN** the result is the column `sql` and the row `('CREATE TABLE t (a INTEGER NOT NULL, "Mixed Case" VARCHAR NOT NULL DEFAULT ''x'', d DECIMAL(10,2), PRIMARY KEY (a), UNIQUE (d))')`

#### Scenario: Show an altered table in a schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)`, `ALTER TABLE s.t ADD COLUMN b VARCHAR[], RENAME COLUMN a TO id` and `SHOW CREATE TABLE s.t` are executed
- **THEN** the row is `('CREATE TABLE s.t (id INTEGER, b VARCHAR[])')`

#### Scenario: Show a view
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v (x) AS SELECT a FROM t`, `SHOW CREATE VIEW v` and `SHOW CREATE TABLE v` are executed
- **THEN** both return the row `('CREATE VIEW v (x) AS SELECT a FROM t')`

#### Scenario: The statement recreates the table
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR DEFAULT 'x')`, the result of `SHOW CREATE TABLE t` with `t` replaced by `u` is executed, `INSERT INTO u (a) VALUES (1)`, `INSERT INTO u (a) VALUES (1)` and `SELECT * FROM u` are executed
- **THEN** the second insert fails with category `constraint` and the select returns `(1, 'x')`

#### Scenario: Wrong kind and unknown names
- **WHEN** `CREATE TABLE t (a INTEGER)`, `SHOW CREATE VIEW t` and `SHOW CREATE TABLE nope` are executed
- **THEN** the first show fails with category `binding` and a message containing `is a table`, the second with category `binding` and a message containing `nope`

