# catalog Specification

## Purpose
The shared database every session works in: the `scratchdb` catalog and its
schemas, views, name resolution, and the `information_schema` listings of user
objects with SQL type names.

## Requirements
### Requirement: Shared database
All sessions of one scratchdb process SHALL share one database: tables, views
and schemas created in any session SHALL be visible to every session. Settings
changed with `SET` remain per session.

#### Scenario: Table visible in another session
- **WHEN** session A executes `CREATE TABLE shared (a INTEGER)` and `INSERT INTO shared VALUES (1)`, and session B of the same database executes `SELECT a FROM shared`
- **THEN** session B gets the row `(1)`

### Requirement: Default catalog and schema
The database SHALL have one catalog named `scratchdb` with a default schema
`public`. Unqualified names SHALL resolve in `public`; names MAY be qualified as
`schema.name` or `scratchdb.schema.name`.

#### Scenario: Qualified and unqualified names
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO public.t VALUES (1)` and `SELECT a FROM scratchdb.public.t` are executed
- **THEN** the select returns `(1)`

#### Scenario: Listed in information_schema.tables
- **WHEN** `CREATE TABLE t (a INTEGER)` and `SELECT table_catalog, table_schema, table_name, table_type FROM information_schema.tables WHERE table_name = 't'` are executed
- **THEN** the result is `('scratchdb', 'public', 't', 'BASE TABLE')`

### Requirement: Schemas
`CREATE SCHEMA [IF NOT EXISTS] <name>` SHALL create a schema in `scratchdb`;
`DROP SCHEMA [IF EXISTS] <name>` SHALL remove an empty schema and fail with
category `binding` for a non-empty one unless `CASCADE` is given, which also
drops its contents.

#### Scenario: Table in a new schema
- **WHEN** `CREATE SCHEMA sales`, `CREATE TABLE sales.orders (id INTEGER)`, `INSERT INTO sales.orders VALUES (7)` and `SELECT id FROM sales.orders` are executed
- **THEN** the select returns `(7)`

#### Scenario: Dropping a non-empty schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)` and `DROP SCHEMA s` are executed
- **THEN** the drop fails with category `binding` and a message containing `s`; `DROP SCHEMA s CASCADE` then succeeds and `SELECT * FROM s.t` fails with category `binding`

### Requirement: Views
`CREATE [OR REPLACE] VIEW <name> AS <query>` SHALL store the query; selecting
from the view SHALL run it against the current data. `DROP VIEW [IF EXISTS]`
SHALL remove it. Views SHALL be listed in `information_schema.tables` with
`table_type = 'VIEW'` and be describable with `DESCRIBE`.

#### Scenario: View reflects later inserts
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW big AS SELECT a FROM t WHERE a > 10`, `INSERT INTO t VALUES (5), (50)` and `SELECT a FROM big` are executed
- **THEN** the select returns `(50)`

#### Scenario: View metadata
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a, a * 2 FROM t`, `DESCRIBE v` and `SELECT table_type FROM information_schema.tables WHERE table_name = 'v'` are executed
- **THEN** `DESCRIBE v` lists `('a', 'INTEGER')` and `('a * 2', 'BIGINT')`, and the table type is `'VIEW'`

#### Scenario: Drop a view
- **WHEN** `CREATE VIEW v AS SELECT 1 AS one`, `DROP VIEW v` and `SELECT * FROM v` are executed
- **THEN** the select fails with category `binding` and a message containing `v`

### Requirement: Column metadata with SQL type names
`information_schema.columns` SHALL list the columns of all tables and views with
at least `table_catalog`, `table_schema`, `table_name`, `column_name`,
`ordinal_position`, `data_type` and `is_nullable`, where `data_type` uses the
SQL type names of the `sql-types` capability.

#### Scenario: Columns of a table
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2))` and `SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name = 'items' ORDER BY ordinal_position` are executed
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('price', 'DECIMAL(10,2)', 'YES')`

