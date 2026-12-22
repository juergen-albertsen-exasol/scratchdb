## MODIFIED Requirements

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

## ADDED Requirements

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
