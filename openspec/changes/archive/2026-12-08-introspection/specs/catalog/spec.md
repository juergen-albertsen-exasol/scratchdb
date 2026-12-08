## ADDED Requirements

### Requirement: Tables, views and columns in information_schema
Every table and view SHALL be listed in `information_schema.tables` with
its catalog, schema, name and `table_type` (`'BASE TABLE'` or
`'VIEW'`), and its columns in `information_schema.columns` with
`ordinal_position`, `data_type` (the SQL type names of the `sql-types`
capability) and `is_nullable` (`'NO'` for a `NOT NULL` table column,
otherwise `'YES'`; view columns are `'YES'`). Views SHALL be describable
with `DESCRIBE` (capability `sql-admin`).

#### Scenario: Listed in information_schema.tables
- **WHEN** `CREATE TABLE t (a INTEGER)` and `SELECT table_catalog, table_schema, table_name, table_type FROM information_schema.tables WHERE table_name = 't'` are executed
- **THEN** the result is `('scratchdb', 'public', 't', 'BASE TABLE')`

#### Scenario: View metadata
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a, a * 2 FROM t`, `DESCRIBE v` and `SELECT table_type FROM information_schema.tables WHERE table_name = 'v'` are executed
- **THEN** `DESCRIBE v` returns `('a', 'INTEGER', 'YES')` and `('a * 2', 'BIGINT', 'YES')`, and the table type is `'VIEW'`

#### Scenario: Columns of a table
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2))` and `SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name = 'items' ORDER BY ordinal_position` are executed
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('price', 'DECIMAL(10,2)', 'YES')`

#### Scenario: Columns of a view and defaults
- **WHEN** `CREATE TABLE d (a INTEGER DEFAULT 1 + 1, b VARCHAR)`, `CREATE VIEW w AS SELECT b, a FROM d` and `SELECT table_name, column_name, ordinal_position, column_default, data_type FROM information_schema.columns WHERE table_name IN ('d', 'w') ORDER BY table_name, ordinal_position` are executed
- **THEN** the rows are `('d', 'a', 1, '1 + 1', 'INTEGER')`, `('d', 'b', 2, NULL, 'VARCHAR')`, `('w', 'b', 1, NULL, 'VARCHAR')`, `('w', 'a', 2, NULL, 'INTEGER')`

#### Scenario: A broken view has no columns
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a FROM t`, `DROP TABLE t` and `SELECT count(*) FROM information_schema.columns WHERE table_name = 'v'` are executed
- **THEN** the count is 0, and `SELECT table_name FROM information_schema.tables WHERE table_name = 'v'` still returns `('v')`
