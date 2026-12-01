# table-storage Specification

## Purpose
Tables held in memory: creating them (with enforced NOT NULL, PRIMARY KEY and
UNIQUE constraints and DEFAULT values), filling them with atomic inserts,
reading consistent snapshots, and dropping them.

## Requirements
### Requirement: Create a table
The system SHALL create an empty table with `CREATE TABLE <name> (<column>
<type> [NOT NULL] [DEFAULT <expr>] [PRIMARY KEY] [UNIQUE], ... [, PRIMARY KEY
(<columns>)] [, UNIQUE (<columns>)])`, accepting the SQL types of the
`sql-types` capability. Creating a table whose name exists SHALL fail with
category `binding` unless `IF NOT EXISTS` (no-op) or `OR REPLACE` (replaces it)
is given.

#### Scenario: Columns, types and nullability
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2) DEFAULT 0)` and then `DESCRIBE items` are executed
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('price', 'DECIMAL(10,2)', 'YES')`

#### Scenario: Name already exists
- **WHEN** `CREATE TABLE items (id INTEGER)` is executed twice
- **THEN** the second statement fails with category `binding` and a message containing `items`

#### Scenario: IF NOT EXISTS and OR REPLACE
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CREATE TABLE IF NOT EXISTS t (b VARCHAR)` and `SELECT * FROM t` are executed
- **THEN** the result has column `a` and row `(1)`; and after `CREATE OR REPLACE TABLE t (b VARCHAR)`, `SELECT * FROM t` has column `b` and no rows

#### Scenario: Unknown type
- **WHEN** `CREATE TABLE t (a FOOBAR)` is executed
- **THEN** an error with category `binding` is returned and its message contains `FOOBAR` (case-insensitive)

### Requirement: Insert rows
`INSERT INTO <table> [(<columns>)] VALUES ... | <query>` SHALL append rows and
return one row with a single column `count` holding the number of rows
inserted. Columns not listed SHALL receive their `DEFAULT` value, or NULL if
none is declared. Values SHALL be cast to the column types.

#### Scenario: Insert values with defaults
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2) DEFAULT 0)`, `INSERT INTO items (id) VALUES (1), (2)` and `SELECT id, name, price FROM items ORDER BY id` are executed
- **THEN** the insert returns `count = 2` and the rows are `(1, NULL, 0.00)`, `(2, NULL, 0.00)`

#### Scenario: Insert from a query
- **WHEN** `CREATE TABLE people (id INTEGER, name VARCHAR, age INTEGER)` and `INSERT INTO people SELECT * FROM 'testdata/people.parquet'` are executed
- **THEN** the insert returns `count = 3` and `SELECT count(*) FROM people` returns `3`

#### Scenario: Unknown table
- **WHEN** `INSERT INTO nowhere VALUES (1)` is executed
- **THEN** an error with category `binding` is returned and its message contains `nowhere`

### Requirement: Constraints are enforced
Inserts SHALL fail with category `constraint`, and insert no rows, when they
would store NULL in a `NOT NULL` or `PRIMARY KEY` column, or create a duplicate
`PRIMARY KEY` or `UNIQUE` key (compared over all key columns). Duplicates are
checked against existing rows and within the inserted rows. `UNIQUE` keys
containing NULL never conflict. The message SHALL name the column(s).

#### Scenario: NOT NULL
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL, v VARCHAR)` and `INSERT INTO t (v) VALUES ('x')` are executed
- **THEN** the insert fails with category `constraint`, the message contains `id`, and `t` has no rows

#### Scenario: Duplicate primary key against existing rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a')` and `INSERT INTO t VALUES (2, 'b'), (1, 'c')` are executed
- **THEN** the second insert fails with category `constraint`, the message contains `id`, and `t` holds only `(1, 'a')`

#### Scenario: Duplicate key within one insert
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` and `INSERT INTO t VALUES (1), (1)` are executed
- **THEN** the insert fails with category `constraint` and `t` has no rows

#### Scenario: Primary key implies NOT NULL
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` and `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint`

#### Scenario: Composite unique key with NULLs
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER, UNIQUE (a, b))`, `INSERT INTO t VALUES (1, NULL), (1, NULL), (1, 2)` and `INSERT INTO t VALUES (1, 2)` are executed
- **THEN** the first insert succeeds with `count = 3` and the second fails with category `constraint` and a message containing `a` and `b`

### Requirement: Atomic statements
Each `INSERT` and `CREATE TABLE ... AS` SHALL take effect completely or not at
all: if any row fails (constraint, cast or evaluation error), no row of the
statement SHALL become visible.

#### Scenario: Evaluation error inserts nothing
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t SELECT 10 / (x - 3) FROM (VALUES (1), (2), (3)) AS v(x)` are executed
- **THEN** the insert fails with category `execution` and `SELECT count(*) FROM t` returns `0`

#### Scenario: Concurrent inserts lose nothing
- **WHEN** 10 sessions of one database each insert 100 rows into the same table concurrently
- **THEN** `SELECT count(*)` on that table returns `1000`

### Requirement: Snapshot reads
A query SHALL read each table as it was when the query started; rows inserted
by statements that complete while the query runs SHALL NOT be visible to it.

#### Scenario: Insert during a scan
- **WHEN** a scan of table `t` (holding 3 rows) has been planned, then another session inserts 2 rows into `t`, and then the scan is executed
- **THEN** the scan returns 3 rows, and a new query on `t` returns 5

### Requirement: Create a table from a query
`CREATE [OR REPLACE] TABLE [IF NOT EXISTS] <name> AS <query>` SHALL create a
table with the query's column names and types and fill it with its rows.

#### Scenario: Table from a Parquet file
- **WHEN** `CREATE TABLE people AS SELECT * FROM 'testdata/people.parquet'` and `DESCRIBE people` are executed
- **THEN** the create returns `count = 3` and the described column names and types are `('id', 'INTEGER')`, `('name', 'VARCHAR')`, `('age', 'INTEGER')`

#### Scenario: Expression column names carry over
- **WHEN** `CREATE TABLE t AS SELECT 1 + 1, upper('a')` and `SELECT "1 + 1", "upper('a')" FROM t` are executed
- **THEN** the result is `(2, 'A')`

### Requirement: Drop a table
`DROP TABLE [IF EXISTS] <name>` SHALL remove the table and its data. Dropping
an unknown table SHALL fail with category `binding` unless `IF EXISTS` is given.

#### Scenario: Drop and re-query
- **WHEN** `CREATE TABLE t (a INTEGER)`, `DROP TABLE t` and `SELECT * FROM t` are executed
- **THEN** the select fails with category `binding` and a message containing `t`

#### Scenario: Drop unknown table
- **WHEN** `DROP TABLE nope` and `DROP TABLE IF EXISTS nope` are executed
- **THEN** the first fails with category `binding` and a message containing `nope`; the second succeeds

