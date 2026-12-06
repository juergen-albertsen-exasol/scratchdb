## MODIFIED Requirements

### Requirement: Create a table
The system SHALL create an empty table with `CREATE [OR REPLACE] TABLE [IF
NOT EXISTS] <name> (<column> <type> [<column constraint> ...], ... [,
PRIMARY KEY (<columns>)] [, UNIQUE (<columns>)] ...)`, where a column
constraint is `NOT NULL`, `NULL` (the column accepts NULL, the default),
`DEFAULT <expr>` (see "Default values"), `PRIMARY KEY` or `UNIQUE`, in any
order. A column's type SHALL be any type name `CAST` accepts (capability
`sql-types`); a list type (`VARCHAR[]`) SHALL fail with category `syntax`
until list literals exist (step 11). The statement SHALL return no columns
and no rows.

Tables live in schemas (capability `catalog`), shared by all sessions of
the database; an unqualified name creates the table in `public`, a
qualified one (`s.t`, `scratchdb.s.t`) in that schema. Tables and views of
one schema share a namespace. Creating a table whose name exists in its
schema (as a table or a view) SHALL fail with category `binding` and a
message containing the name and `already exists`, unless `IF NOT EXISTS` is
given (then the statement does nothing) or `OR REPLACE` is given and the
name is a table (then the table is replaced, its rows dropped; over a view
it fails, see "Tables and views share a namespace" in `catalog`).
Giving both SHALL fail with category `syntax`. The following SHALL fail
with category `binding` and a message containing the name in question: the
same column name twice (compared case-insensitively), a `PRIMARY KEY` or
`UNIQUE` list naming a column the table does not have, more than one
`PRIMARY KEY`, an unknown type name. A table without columns (`CREATE TABLE
t ()`) SHALL fail with category `syntax`. `CHECK`, `REFERENCES` and
`FOREIGN KEY` SHALL fail with category `syntax`.

#### Scenario: Columns and types
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2) DEFAULT 0)`, `INSERT INTO items VALUES (1, 'pen', 1.5)` and `SELECT typeof(id), typeof(name), typeof(price), price FROM items` are executed
- **THEN** the create returns no rows and the select returns `('INTEGER', 'VARCHAR', 'DECIMAL(10,2)', 1.50)`

#### Scenario: Empty table
- **WHEN** `CREATE TABLE e (a INTEGER, b VARCHAR)` and `SELECT * FROM e` are executed
- **THEN** the result has columns `a` and `b` and no rows

#### Scenario: Name already exists
- **WHEN** `CREATE TABLE items (id INTEGER)` is executed twice
- **THEN** the second statement fails with category `binding` and a message containing `items` and `already exists`

#### Scenario: IF NOT EXISTS and OR REPLACE
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CREATE TABLE IF NOT EXISTS t (b VARCHAR)` and `SELECT * FROM t` are executed
- **THEN** the result has column `a` and row `(1)`; and after `CREATE OR REPLACE TABLE t (b VARCHAR)`, `SELECT * FROM t` has column `b` and no rows

#### Scenario: Both IF NOT EXISTS and OR REPLACE
- **WHEN** `CREATE OR REPLACE TABLE IF NOT EXISTS t (a INTEGER)` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown type
- **WHEN** `CREATE TABLE t (a FOOBAR)` is executed
- **THEN** an error with category `binding` is returned and its message contains `FOOBAR` (case-insensitive)

#### Scenario: Column named twice
- **WHEN** `CREATE TABLE t (a INTEGER, A VARCHAR)` is executed
- **THEN** an error with category `binding` is returned and its message contains `A`

#### Scenario: Key over an unknown column
- **WHEN** `CREATE TABLE t (a INTEGER, PRIMARY KEY (b))` is executed
- **THEN** an error with category `binding` is returned and its message contains `b`

#### Scenario: Two primary keys
- **WHEN** `CREATE TABLE t (a INTEGER PRIMARY KEY, b INTEGER PRIMARY KEY)` is executed
- **THEN** an error with category `binding` is returned and its message contains `PRIMARY KEY`

#### Scenario: Unsupported column definitions
- **WHEN** `CREATE TABLE t ()`, `CREATE TABLE t (a INTEGER CHECK (a > 0))` and `CREATE TABLE t (tags VARCHAR[])` are executed
- **THEN** each fails with category `syntax`

#### Scenario: Table in a named schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.items (id INTEGER)`, `CREATE TABLE items (name VARCHAR)` and `SELECT * FROM s.items, items` are executed
- **THEN** the result has columns `id` and `name` and no rows

### Requirement: Table names
Table names SHALL match case-insensitively, quoted or not, and SHALL keep
the spelling they were created with. A table name, unqualified or qualified
by its schema (capability `catalog`), SHALL be usable as a table reference
in `FROM` wherever a common table expression's name is (capability
`query-execution`), with an optional alias and column list; an unqualified
name SHALL mean, in this order, a common table expression in scope, then a
table or view in `public`, so a common table expression of the same name
SHALL hide the table within its query. A name that is none of these SHALL
fail with category `binding` and a message containing the name and `does
not exist`.

#### Scenario: Case-insensitive names keep their spelling
- **WHEN** `CREATE TABLE Items (Id INTEGER)`, `INSERT INTO ITEMS VALUES (1)` and `SELECT * FROM "items"` are executed
- **THEN** the result has the column `Id` and the row `(1)`; and `CREATE TABLE "ITEMS" (x INTEGER)` fails with category `binding` and a message containing `already exists`

#### Scenario: Alias, column list and joins
- **WHEN** `CREATE TABLE a (x INTEGER, y VARCHAR)`, `INSERT INTO a VALUES (1, 'one'), (2, 'two')` and `SELECT p.k, q.y FROM a AS p(k) JOIN a AS q ON p.k = q.x + 1` are executed
- **THEN** the only row is `(2, 'one')`

#### Scenario: A CTE hides a table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `WITH t AS (SELECT 2 AS a) SELECT a FROM t` are executed
- **THEN** the result is the single row `(2)`

#### Scenario: Unknown table
- **WHEN** `SELECT * FROM nowhere` is executed
- **THEN** an error with category `binding` is returned and its message contains `nowhere` and `does not exist`

### Requirement: Drop a table
`DROP TABLE [IF EXISTS] <name>` SHALL remove the table and its data and
return no columns and no rows; the name may be qualified by its schema
(capability `catalog`). Dropping an unknown table SHALL fail with category
`binding` and a message containing the name, unless `IF EXISTS` is given.
Views reading the table SHALL stay; reading them fails until a table of
that name exists again. `DROP TABLE` of a view SHALL fail (see "Tables and
views share a namespace" in `catalog`).

#### Scenario: Drop and re-query
- **WHEN** `CREATE TABLE t (a INTEGER)`, `DROP TABLE t` and `SELECT * FROM t` are executed
- **THEN** the select fails with category `binding` and a message containing `t`

#### Scenario: Drop unknown table
- **WHEN** `DROP TABLE nope` and `DROP TABLE IF EXISTS nope` are executed
- **THEN** the first fails with category `binding` and a message containing `nope`; the second succeeds

#### Scenario: Name free again
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `DROP TABLE T`, `CREATE TABLE t (b VARCHAR)` and `SELECT * FROM t` are executed
- **THEN** the result has column `b` and no rows

#### Scenario: Drop a table in a named schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)`, `CREATE TABLE t (b INTEGER)`, `DROP TABLE s.t` and `SELECT * FROM t` are executed
- **THEN** the select has column `b` and no rows, and `SELECT * FROM s.t` fails with category `binding`
