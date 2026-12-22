## ADDED Requirements

### Requirement: Alter a table
The system SHALL change a table's definition with `ALTER TABLE [IF EXISTS]
<name> <action> [, <action> ...]` and return no columns and no rows. The
actions SHALL be applied in the order written, each to the definition the
actions before it left, and SHALL take effect together or not at all
(decided 2026-12-22, as PostgreSQL and MySQL; DuckDB takes one action per
statement, tested). The name may be qualified (`s.t`, `c.s.t`, capability
`catalog`). An unknown table SHALL fail with category `binding` and a
message containing the name and `does not exist`, unless `IF EXISTS` is
given (then the statement does nothing); a view SHALL fail with category
`binding` and a message containing the name and `is a view`; a table of
`information_schema` with category `binding` and a message containing
`read-only`. The actions are those of the following requirements. The
expressions of `DEFAULT` and `USING` SHALL read the table as it was before
the statement. The table's rows SHALL keep their order.

#### Scenario: Several actions at once
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t VALUES (1, 'x'), (2, 'y')`, `ALTER TABLE t ADD COLUMN c INTEGER DEFAULT 7, RENAME COLUMN b TO name, ALTER COLUMN c SET NOT NULL` and `SELECT * FROM t` are executed
- **THEN** the select returns the columns `a`, `name`, `c` and the rows `(1, 'x', 7)`, `(2, 'y', 7)` in that order

#### Scenario: All or nothing
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `ALTER TABLE t ADD COLUMN b INTEGER, DROP COLUMN nope` and `SELECT * FROM t` are executed
- **THEN** the alter fails with category `binding` and a message containing `nope`, and the select returns the column `a` only, with the row `(1)`

#### Scenario: Unknown table, IF EXISTS, a view
- **WHEN** `ALTER TABLE nope ADD COLUMN a INTEGER`, `ALTER TABLE IF EXISTS nope ADD COLUMN a INTEGER`, `CREATE VIEW v AS SELECT 1 AS a` and `ALTER TABLE v ADD COLUMN b INTEGER` are executed
- **THEN** the first fails with category `binding` and a message containing `nope`, the second succeeds, and the last fails with category `binding` and a message containing `is a view`

#### Scenario: A table in a schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)`, `ALTER TABLE s.t ADD COLUMN b INTEGER` and `SELECT * FROM s.t` are executed
- **THEN** the select returns the columns `a`, `b`

#### Scenario: Inside a transaction
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `BEGIN`, `ALTER TABLE t ADD COLUMN b INTEGER DEFAULT 2`, `INSERT INTO t VALUES (3, 4)`, `SELECT * FROM t ORDER BY a`, `ROLLBACK` and `SELECT * FROM t` are executed
- **THEN** the first select returns `(1, 2)`, `(3, 4)`; the last returns the column `a` and the row `(1)`

### Requirement: Add a column
`ADD [COLUMN] [IF NOT EXISTS] <column definition>` SHALL add a column at
the end, its definition as in `CREATE TABLE` (type, `NOT NULL`, `NULL`,
`DEFAULT`, `PRIMARY KEY`, `UNIQUE`). The rows already in the table SHALL
get the column's default, evaluated once for the statement, or NULL
without one (as PostgreSQL and DuckDB, tested). A name the table has
(compared case-insensitively) SHALL fail with category `binding` and a
message containing the name and `already exists`, unless `IF NOT EXISTS`
is given (then the action does nothing). A `NOT NULL` column without a
default SHALL fail with category `constraint` and a message containing the
column's name when the table has rows. An inline key SHALL be checked as
in `ADD PRIMARY KEY`/`ADD UNIQUE`.

#### Scenario: Existing rows get the default
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)`, `ALTER TABLE t ADD COLUMN b VARCHAR DEFAULT 'n'`, `ALTER TABLE t ADD c INTEGER`, `INSERT INTO t (a) VALUES (3)` and `SELECT a, b, c FROM t ORDER BY a` are executed
- **THEN** the rows are `(1, 'n', NULL)`, `(2, 'n', NULL)`, `(3, 'n', NULL)`

#### Scenario: Name taken
- **WHEN** `CREATE TABLE t (a INTEGER)`, `ALTER TABLE t ADD COLUMN A VARCHAR` and `ALTER TABLE t ADD COLUMN IF NOT EXISTS a VARCHAR` are executed
- **THEN** the first alter fails with category `binding` and a message containing `already exists`; the second succeeds and `a` stays `INTEGER`

#### Scenario: NOT NULL without a default
- **WHEN** `CREATE TABLE t (a INTEGER)`, `ALTER TABLE t ADD COLUMN b INTEGER NOT NULL` (the table is empty), `INSERT INTO t VALUES (1, 2)`, `ALTER TABLE t ADD COLUMN c INTEGER NOT NULL` and `ALTER TABLE t ADD COLUMN d INTEGER NOT NULL DEFAULT 0` are executed
- **THEN** the first alter succeeds, the second fails with category `constraint` and a message containing `c`, and the third succeeds

#### Scenario: A default that does not fit the type
- **WHEN** `CREATE TABLE t (a INTEGER)` and `ALTER TABLE t ADD COLUMN b INTEGER DEFAULT 'x'` are executed
- **THEN** the alter fails with category `type`

### Requirement: Drop a column
`DROP [COLUMN] [IF EXISTS] <column>` SHALL remove a column and its values.
An unknown column SHALL fail with category `binding` and a message
containing the name and `does not exist`, unless `IF EXISTS` is given.
Dropping a table's only column SHALL fail with category `binding` and a
message containing `only column` (as DuckDB, tested; PostgreSQL allows
tables without columns). A column of a `PRIMARY KEY` or `UNIQUE` key SHALL
fail with category `binding`, a message containing the column's and the
key's names, and a hint naming `DROP CONSTRAINT` (as DuckDB, tested;
PostgreSQL drops the key along, from documentation).

#### Scenario: Drop a column
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR, c INTEGER)`, `INSERT INTO t VALUES (1, 'x', 3)`, `ALTER TABLE t DROP COLUMN b` and `SELECT * FROM t` are executed
- **THEN** the select returns the columns `a`, `c` and the row `(1, 3)`

#### Scenario: Unknown and only columns
- **WHEN** `CREATE TABLE t (a INTEGER)`, `ALTER TABLE t DROP COLUMN b`, `ALTER TABLE t DROP COLUMN IF EXISTS b` and `ALTER TABLE t DROP COLUMN a` are executed
- **THEN** the first alter fails with category `binding` and a message containing `does not exist`, the second succeeds, and the third fails with category `binding` and a message containing `only column`

#### Scenario: A key column
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY, b INTEGER)` and `ALTER TABLE t DROP COLUMN a` are executed
- **THEN** the alter fails with category `binding`, a message containing `a` and `t_a_pkey`, and a hint containing `DROP CONSTRAINT`

### Requirement: Rename a column or the table
`RENAME [COLUMN] <column> TO <name>` SHALL rename a column and `RENAME TO
<name>` the table, keeping its schema, rows, keys, defaults, owner and
grants. An unknown column SHALL fail with category `binding` and a message
containing `does not exist`; a column name the table has, or a table or
view name its schema has, SHALL fail with category `binding` and a message
containing the name and `already exists`. A qualified new table name
SHALL fail with category `syntax`. Keys keep their columns, and their
names (`information_schema.table_constraints`) follow the new names.

#### Scenario: Rename a column
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY, b VARCHAR)`, `INSERT INTO t VALUES (1, 'x')`, `ALTER TABLE t RENAME COLUMN a TO id`, `INSERT INTO t VALUES (1, 'y')` and `SELECT id, b FROM t` are executed
- **THEN** the insert fails with category `constraint` and the select returns `(1, 'x')`

#### Scenario: Rename the table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `ALTER TABLE t RENAME TO u`, `SELECT * FROM u` and `SELECT * FROM t` are executed
- **THEN** the first select returns `(1)` and the second fails with category `binding`

#### Scenario: Names taken
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `CREATE TABLE u (x INTEGER)`, `ALTER TABLE t RENAME COLUMN a TO B`, `ALTER TABLE t RENAME COLUMN z TO y`, `ALTER TABLE t RENAME TO U` and `ALTER TABLE t RENAME TO s.v` are executed
- **THEN** the first and third fail with category `binding` and messages containing `already exists`, the second with category `binding` and a message containing `does not exist`, and the fourth with category `syntax`

#### Scenario: Key names follow
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY)`, `ALTER TABLE t RENAME COLUMN a TO id, RENAME TO items` and `SELECT constraint_name FROM information_schema.table_constraints WHERE table_name = 'items'` are executed
- **THEN** the result is `('items_id_pkey')`

### Requirement: Change a column's type
`ALTER [COLUMN] <column> [SET DATA] TYPE <type> [USING <expr>]` SHALL
convert every value of the column to the type with the rules of an
explicit `CAST` (decided 2026-12-22, as DuckDB, tested; PostgreSQL uses
assignment rules and asks for `USING` otherwise, from documentation), or
SHALL set it to `CAST(<expr> AS <type>)` of each row when `USING` is
given, where `<expr>` may use every column of the row. A value that does
not convert SHALL fail as that `CAST` fails (category `type`), with a
message that also contains the column's name; the table stays as it was. An unknown type SHALL fail
with category `binding`. `NOT NULL`, keys and the default stay; a default
SHALL still convert to the new type (assignment rules), or the action fails
with category `type`.

#### Scenario: Text to integer
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t VALUES (1, '10'), (2, NULL)`, `ALTER TABLE t ALTER COLUMN b SET DATA TYPE INTEGER` and `SELECT a, b + 1, typeof(b) FROM t ORDER BY a` are executed
- **THEN** the rows are `(1, 11, 'INTEGER')`, `(2, NULL, 'INTEGER')`

#### Scenario: A value that does not convert
- **WHEN** `CREATE TABLE t (b VARCHAR)`, `INSERT INTO t VALUES ('1'), ('x')`, `ALTER TABLE t ALTER b TYPE INTEGER` and `SELECT typeof(b), count(*) FROM t GROUP BY 1` are executed
- **THEN** the alter fails with category `type` and a message containing `b` and `'x'`, and the select returns `('VARCHAR', 2)`

#### Scenario: USING
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t VALUES (1, '7')`, `ALTER TABLE t ALTER b TYPE BIGINT USING b::INTEGER * 10 + a` and `SELECT b, typeof(b) FROM t` are executed
- **THEN** the result is `(71, 'BIGINT')`

### Requirement: Change a default or NOT NULL
`ALTER [COLUMN] <column> SET DEFAULT <expr>` SHALL set a column's default
for later inserts (checked as in `CREATE TABLE`), `DROP DEFAULT` SHALL
remove it; neither changes rows. `DROP NOT NULL` SHALL allow NULL in the
column; `SET NOT NULL` SHALL forbid it and fail with category `constraint`
and a message containing the column's name when a row holds NULL there
(as PostgreSQL and DuckDB, tested). `DROP NOT NULL` of a primary key's
column SHALL fail with category `binding` and a message containing
`primary key`.

#### Scenario: Defaults
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER DEFAULT 1)`, `INSERT INTO t (a) VALUES (1)`, `ALTER TABLE t ALTER COLUMN b SET DEFAULT 2`, `INSERT INTO t (a) VALUES (2)`, `ALTER TABLE t ALTER b DROP DEFAULT`, `INSERT INTO t (a) VALUES (3)` and `SELECT a, b FROM t ORDER BY a` are executed
- **THEN** the rows are `(1, 1)`, `(2, 2)`, `(3, NULL)`

#### Scenario: NOT NULL
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER NOT NULL)`, `INSERT INTO t VALUES (NULL, 1)`, `ALTER TABLE t ALTER a SET NOT NULL`, `DELETE FROM t`, `ALTER TABLE t ALTER a SET NOT NULL, ALTER b DROP NOT NULL`, `INSERT INTO t VALUES (1, NULL)` and `INSERT INTO t VALUES (NULL, 1)` are executed
- **THEN** the first alter fails with category `constraint` and a message containing `a`; the second alter and the first insert succeed; the last insert fails with category `constraint`

#### Scenario: A primary key column stays NOT NULL
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY)` and `ALTER TABLE t ALTER a DROP NOT NULL` are executed
- **THEN** the alter fails with category `binding` and a message containing `primary key`

### Requirement: Add and drop keys
`ADD PRIMARY KEY (<columns>)` and `ADD UNIQUE (<columns>)` SHALL add a key
(decided 2026-12-22; DuckDB has `ADD PRIMARY KEY`, tested; PostgreSQL both,
from documentation). The table's rows SHALL already satisfy it, or the
action fails with category `constraint` and the message an `INSERT` of a
duplicate gets (`duplicate key (<columns>) = (<values>)`) naming one
duplicate; `UNIQUE` SHALL ignore rows with a NULL in a key column. A
primary key's columns SHALL become `NOT NULL`, and a NULL in them SHALL
fail as `SET NOT NULL` does. A second primary key SHALL fail with category
`binding` and a message containing `already has a primary key`; an unknown
column with category `binding`. `DROP CONSTRAINT [IF EXISTS] <name>` SHALL
remove the key of that name, as `information_schema.table_constraints`
names it (`<table>_<columns>_pkey` or `_key`, compared
case-insensitively); its columns keep `NOT NULL`. An unknown name SHALL
fail with category `binding` and a message containing the name and `does
not exist`, unless `IF EXISTS` is given.

#### Scenario: Add a primary key after loading
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t VALUES (1, 'x'), (2, 'y')`, `ALTER TABLE t ADD PRIMARY KEY (a)`, `INSERT INTO t VALUES (2, 'z')` and `SELECT is_nullable FROM information_schema.columns WHERE table_name = 't' AND column_name = 'a'` are executed
- **THEN** the insert fails with category `constraint` and a message containing `duplicate key (a) = (2)`, and the select returns `('NO')`

#### Scenario: Rows that break the key
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (1), (NULL)`, `ALTER TABLE t ADD UNIQUE (a)`, `CREATE TABLE u (a INTEGER)`, `INSERT INTO u VALUES (1), (NULL), (NULL)`, `ALTER TABLE u ADD UNIQUE (a)` and `ALTER TABLE u ADD PRIMARY KEY (a)` are executed
- **THEN** the alter of `t` fails with category `constraint` and a message containing `duplicate key (a) = (1)`; `ADD UNIQUE` on `u` succeeds; `ADD PRIMARY KEY` on `u` fails with category `constraint` and a message containing `NULL`

#### Scenario: Drop a key
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY, b INTEGER UNIQUE)`, `ALTER TABLE t DROP CONSTRAINT t_b_key`, `INSERT INTO t VALUES (1, 5), (2, 5)`, `ALTER TABLE t DROP CONSTRAINT nope`, `ALTER TABLE t DROP CONSTRAINT IF EXISTS nope`, `ALTER TABLE t ADD PRIMARY KEY (b)` are executed
- **THEN** the insert succeeds; the first `nope` fails with category `binding` and a message containing `does not exist`, the second succeeds; the last fails with category `binding` and a message containing `already has a primary key`

### Requirement: Who may alter a table
Only the table's owner, the owner of its schema or an admin SHALL alter a
table; others SHALL fail with category `permission` and a message
containing `must be the owner of table`. A renamed table SHALL keep its
owner and every grant on it.

#### Scenario: Only the owner alters
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, `GRANT CREATE ON SCHEMA public TO alice`; `alice` executes `CREATE TABLE mine (a INTEGER)` and `GRANT SELECT ON mine TO bob`; `bob` executes `ALTER TABLE mine ADD COLUMN b INTEGER`; `alice` executes `ALTER TABLE mine RENAME TO ours`; `bob` executes `SELECT count(*) FROM ours`; and the local CLI executes `SELECT table_owner FROM information_schema.tables WHERE table_name = 'ours'`
- **THEN** `bob`'s alter fails with category `permission` and a message containing `must be the owner of table "mine"`; `bob`'s select returns `0`; the owner is `alice`
