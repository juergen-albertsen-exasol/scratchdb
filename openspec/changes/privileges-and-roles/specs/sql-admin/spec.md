## MODIFIED Requirements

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

A key's name is generated, as DuckDB generates it: the table's name and
the key's columns in key order, joined by `_`, then `_pkey` for a primary
key or `_key` for a `UNIQUE` key (`orders_id_pkey`, `k_a_b_pkey`,
`u_x_key`). A key's catalog and schema are its table's. `NOT NULL` is no
row of `table_constraints`.

The prepared statements are the session's own and the users, roles and
memberships the database's, whichever catalog's `information_schema` is named. The other listings SHALL cover every catalog, whichever catalog's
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
