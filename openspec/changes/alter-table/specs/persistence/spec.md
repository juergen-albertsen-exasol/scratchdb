## ADDED Requirements

### Requirement: Altered tables are durable
With a data directory, an `ALTER TABLE` SHALL be durable when its commit
returns, like any commit (see "Durable commits"): after a restart, with or
without a checkpoint in between and also after a crash, the table SHALL
have its new name, columns, types, defaults, `NOT NULL` and keys, and its
rows SHALL be as the statement left them. A change of only names,
defaults, `NOT NULL` or keys SHALL NOT rewrite the table's rows; adding,
dropping and retyping columns SHALL rebuild them.

A checkpoint SHALL store an altered table as a new version of its Iceberg
table whose schema has the new columns (schema evolution): a column SHALL
keep its Iceberg field id for as long as it exists, under any name; an
added column SHALL get a field id the table never had; a column whose type
changed SHALL get a new field id. The table SHALL keep its directory
(`tables/<schema>/<table>-<id>/` as named at its first checkpoint) after
`RENAME TO`. The property `scratchdb.sql-types` SHALL list the new
declared types. Other tools SHALL read the altered table as scratchdb
does.

#### Scenario: An altered table after a restart
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR, c INTEGER)`, `INSERT INTO t VALUES (1, '10', 3), (2, '20', 4)`, `CHECKPOINT`, `ALTER TABLE t DROP COLUMN c, ALTER b TYPE INTEGER, ADD COLUMN d VARCHAR DEFAULT 'n'`, `ALTER TABLE t RENAME COLUMN a TO id, RENAME TO items` are executed, the process stops without a checkpoint, the database is opened again, and `SELECT * FROM items ORDER BY id` and `INSERT INTO items (id, b) VALUES (2, 0)` are executed; then `CHECKPOINT` is executed, the database is opened again, and the select is executed again
- **THEN** both selects return the columns `id`, `b`, `d` and the rows `(1, 10, 'n')`, `(2, 20, 'n')`, `typeof(b)` is `INTEGER`, and the insert fails with category `constraint`

#### Scenario: Field ids after a checkpoint
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER, b INTEGER, c INTEGER)`, `INSERT INTO t VALUES (1, 2, 3)`, `CHECKPOINT`, `ALTER TABLE t DROP COLUMN b, ALTER c TYPE BIGINT, ADD COLUMN d INTEGER, RENAME COLUMN a TO x` and `CHECKPOINT` are executed
- **THEN** the table's current Iceberg schema lists `x` with field id 1, `c` with field id 4 (a new one, taken by the second action) and `d` with field id 5, its `last-column-id` is 5, and its directory is the one of the first checkpoint

#### Scenario: Renames keep the data files
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CHECKPOINT`, `ALTER TABLE t RENAME COLUMN a TO b, ALTER b SET DEFAULT 5` and `CHECKPOINT` are executed
- **THEN** the second checkpoint's Iceberg metadata has a new schema with the column `b` of field id 1 and the same current snapshot and data file as before

#### Scenario: Other tools read an altered table
- **WHEN** with a data directory, a table is created, filled and checkpointed, then a column is renamed, one dropped, one added with a default and one retyped, and it is checkpointed again, and pyiceberg and DuckDB read its table directory
- **THEN** both read the same column names and rows as `SELECT * FROM` the table in scratchdb (checked by `zig build conformance -- iceberg`)
