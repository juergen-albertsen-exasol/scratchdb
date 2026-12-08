## ADDED Requirements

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
