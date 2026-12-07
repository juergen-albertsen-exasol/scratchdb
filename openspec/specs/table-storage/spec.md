# table-storage Specification

## Purpose
Tables held in memory: `CREATE TABLE` with column types, `NOT NULL`,
`DEFAULT`, `PRIMARY KEY` and `UNIQUE`; table names (case-insensitive,
spelling kept, one namespace until schemas); `INSERT` from `VALUES`, a query
or `DEFAULT VALUES`, with assignment conversions to the column types and
defaults evaluated per insert; constraints checked on every insert;
statements that take effect completely or not at all and read every table
as of their start; `CREATE TABLE ... AS`; `DROP TABLE`. Tables last as long
as the process (storing them comes with step 10.2.1). Schemas and views are
in `catalog`, transactions in `transactions`; the `DESCRIBE` scenario of
"Create a table" is still in `openspec/reference/table-storage` (step
12).
## Requirements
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

### Requirement: Insert rows
The system SHALL append rows with `INSERT INTO <table> [(<columns>)]
{VALUES ... | <query> | DEFAULT VALUES}`, and return one row with a single `BIGINT` column `count`
holding the number of rows inserted (`0` for a query without rows). Without
a column list, the values SHALL fill the table's columns in order. With a
column list, the values fill the listed columns in the list's order, and
columns not listed SHALL receive their default value (see "Default
values"), or NULL if none is declared. The keyword `DEFAULT` in place of a
value in a `VALUES` row SHALL give that column its default value. `DEFAULT
VALUES` SHALL insert one row of default values. Values SHALL convert to the
column types as "Conversions on insert" describes. A query in `INSERT` MAY
have `WITH`, `ORDER BY` and `LIMIT`; an `ORDER BY` does not change which
rows are stored.

The following SHALL fail with category `binding`: an unknown table
(message containing the name and `does not exist`), a column list naming an
unknown column or a column twice (message containing the column), and rows
or query columns that are more or fewer than the target columns (message
containing the table's name and `values`).

#### Scenario: Insert values with defaults
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2) DEFAULT 0)`, `INSERT INTO items (id) VALUES (1), (2)` and `SELECT id, name, price FROM items ORDER BY id` are executed
- **THEN** the insert returns `count = 2` and the rows are `(1, NULL, 0.00)`, `(2, NULL, 0.00)`

#### Scenario: Column list in another order
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t (b, a) VALUES ('x', 1)` and `SELECT a, b FROM t` are executed
- **THEN** the row is `(1, 'x')`

#### Scenario: DEFAULT in VALUES and DEFAULT VALUES
- **WHEN** `CREATE TABLE t (a INTEGER DEFAULT 7, b VARCHAR)`, `INSERT INTO t VALUES (DEFAULT, 'x')`, `INSERT INTO t DEFAULT VALUES` and `SELECT a, b FROM t ORDER BY b` are executed
- **THEN** both inserts return `count = 1` and the rows are `(7, 'x')`, `(7, NULL)` (NULL sorts last)

#### Scenario: Insert from a query
- **WHEN** `CREATE TABLE people (id INTEGER, name VARCHAR, age INTEGER)` and `INSERT INTO people SELECT * FROM 'testdata/people.parquet'` are executed
- **THEN** the insert returns `count = 3` and `SELECT count(*) FROM people` returns `3`

#### Scenario: Query without rows
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t SELECT 1 WHERE false` are executed
- **THEN** the insert returns `count = 0` and `t` has no rows

#### Scenario: Unknown table
- **WHEN** `INSERT INTO nowhere VALUES (1)` is executed
- **THEN** an error with category `binding` is returned and its message contains `nowhere`

#### Scenario: Unknown or repeated column
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `INSERT INTO t (a, c) VALUES (1, 2)` and `INSERT INTO t (a, A) VALUES (1, 2)` are executed
- **THEN** both inserts fail with category `binding`, the first with a message containing `c`, the second with one containing `A`

#### Scenario: Wrong number of values
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `INSERT INTO t VALUES (1, 2, 3)`, `INSERT INTO t (a) VALUES (1, 2)` and `INSERT INTO t SELECT 1` are executed
- **THEN** each insert fails with category `binding` and a message containing `t` and `values`

### Requirement: Conversions on insert
A value inserted into a column, and a column's default value, SHALL convert
to the column's type as `CAST` does (same results, same errors, for
example rounding `3.7` to `4` and failing for `300` in a `TINYINT`), but
only for these conversions (assignment conversions, as PostgreSQL's
assignment casts): from the same type; from `NULL`; between any two numeric
types (`TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT`, `DECIMAL`, `REAL`,
`DOUBLE`); from any type to `VARCHAR` (the value's text); from `DATE` to
`TIMESTAMP` and `TIMESTAMP WITH TIME ZONE`; between `TIMESTAMP` and
`TIMESTAMP WITH TIME ZONE` (in the session's time zone); from `TIMESTAMP` and
`TIMESTAMP WITH TIME ZONE` to `DATE` and `TIME`; and from a quoted literal to
any type (capability `query-execution`, "Literals adapt to their context").
Any other conversion (a `VARCHAR` expression into a number or a date, a
`BOOLEAN` into an `INTEGER`, a `DATE` into an `INTEGER`) SHALL fail with
category `type`, a message containing both type names and the column, and a
hint to use `CAST`. In `INSERT ... VALUES`, each value SHALL convert to its
column's type on its own.

#### Scenario: Numbers convert in either direction
- **WHEN** `CREATE TABLE t (i INTEGER, d DECIMAL(5,2), f DOUBLE)`, `INSERT INTO t VALUES (3.7, 2, 1)` and `SELECT i, d, f, typeof(f) FROM t` are executed
- **THEN** the row is `(4, 2.00, 1.0, 'DOUBLE')`

#### Scenario: Out of range
- **WHEN** `CREATE TABLE t (ti TINYINT)` and `INSERT INTO t VALUES (300)` are executed
- **THEN** the insert fails with the category of `CAST(300 AS TINYINT)` (`type`), a message containing `TINYINT`, and `t` has no rows

#### Scenario: Anything into VARCHAR
- **WHEN** `CREATE TABLE t (v VARCHAR)`, `INSERT INTO t SELECT 42` and `INSERT INTO t SELECT DATE '2024-01-02'` are executed
- **THEN** `SELECT v FROM t ORDER BY v` returns `'2024-01-02'`, `'42'`

#### Scenario: Literals adapt, expressions do not
- **WHEN** `CREATE TABLE t (d DATE, n INTEGER)`, `INSERT INTO t VALUES ('2024-01-02', '5')` and `INSERT INTO t (n) SELECT CAST('5' AS VARCHAR)` are executed
- **THEN** the first insert stores `(2024-01-02, 5)`; the second fails with category `type`, a message containing `VARCHAR`, `INTEGER` and `n`, and a hint containing `CAST`

#### Scenario: Timestamps into dates
- **WHEN** `CREATE TABLE t (d DATE, ts TIMESTAMP)`, `INSERT INTO t SELECT TIMESTAMP '2024-01-02 10:00:00', DATE '2024-03-04'` and `SELECT d, ts FROM t` are executed
- **THEN** the row is `(2024-01-02, 2024-03-04 00:00:00)`

#### Scenario: Booleans and numbers do not mix
- **WHEN** `CREATE TABLE t (b BOOLEAN, i INTEGER)`, `INSERT INTO t (b) SELECT 1` and `INSERT INTO t (i) SELECT true` are executed
- **THEN** both inserts fail with category `type`

#### Scenario: Each VALUES row converts on its own
- **WHEN** `CREATE TABLE t (v VARCHAR)`, `INSERT INTO t VALUES (1), ('a')` and `SELECT v FROM t ORDER BY v` are executed
- **THEN** the insert returns `count = 2` and the rows are `'1'`, `'a'`

### Requirement: Default values
`DEFAULT <expr>` SHALL accept any expression without column references,
subqueries, aggregate calls or window calls; such an expression SHALL fail
at `CREATE TABLE` with category `binding`. The expression SHALL convert to
the column's type as an inserted value does (see "Conversions on insert"),
checked at `CREATE TABLE`, else that statement fails with category `type`.
The expression SHALL be evaluated by each `INSERT` that uses it, as part of
that statement: clock functions such as `now()` give the inserting
statement's start, and `current_setting` the setting when it runs. `DEFAULT
NULL` is the same as no default. The expression after `DEFAULT` SHALL end
before the next constraint, so `AND`, `OR`, `NOT`, `IS`, `LIKE`, `IN` and
`BETWEEN` in a default need parentheses (as PostgreSQL requires); arithmetic,
`||`, comparisons, casts and calls do not.

#### Scenario: Expressions as defaults
- **WHEN** `CREATE TABLE t (id INTEGER, a INTEGER DEFAULT 1 + 1, b VARCHAR DEFAULT upper('x'), c BIGINT DEFAULT NULL)`, `INSERT INTO t (id) VALUES (1)` and `SELECT a, b, c FROM t` are executed
- **THEN** the row is `(2, 'X', NULL)`

#### Scenario: Constraints after a default
- **WHEN** `CREATE TABLE t (id INTEGER, a INTEGER DEFAULT 1 + 1 NOT NULL, b BOOLEAN DEFAULT (1 < 2 AND true) UNIQUE)`, `INSERT INTO t (id) VALUES (1)` and `SELECT a, b FROM t` are executed
- **THEN** the row is `(2, true)`

#### Scenario: Evaluated at insert
- **WHEN** `CREATE TABLE t (id INTEGER, z VARCHAR DEFAULT current_setting('TimeZone'))`, `SET TimeZone = 'Asia/Tokyo'`, `INSERT INTO t (id) VALUES (1)` and `SELECT z FROM t` are executed
- **THEN** the result is `'Asia/Tokyo'`

#### Scenario: Clock defaults
- **WHEN** `CREATE TABLE t (id INTEGER, at TIMESTAMP WITH TIME ZONE DEFAULT now())`, `INSERT INTO t (id) VALUES (1)` and `SELECT at <= now(), at > TIMESTAMPTZ '2026-01-01 00:00:00+00' FROM t` are executed
- **THEN** the row is `(true, true)`

#### Scenario: Forbidden default expressions
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER DEFAULT a)`, `CREATE TABLE t (a INTEGER DEFAULT (SELECT 1))` and `CREATE TABLE t (a INTEGER DEFAULT count(*))` are executed
- **THEN** each fails with category `binding`, the first with a message containing `a`

#### Scenario: Default of the wrong type
- **WHEN** `CREATE TABLE t (a INTEGER DEFAULT true)` is executed
- **THEN** an error with category `type` is returned and its message contains `a`

### Requirement: Constraints are enforced
Inserts SHALL fail with category `constraint`, and insert no rows, when they
would store NULL in a `NOT NULL` or `PRIMARY KEY` column (message containing
the column and `NOT NULL`), or create a duplicate `PRIMARY KEY` or `UNIQUE`
key (message containing the key's columns and `duplicate`). Keys SHALL be
compared over all their columns, with values equal when `GROUP BY` would
put them in one group. Duplicates SHALL be checked against existing rows
and within the inserted rows. `UNIQUE` keys containing NULL SHALL never
conflict. A column-level `PRIMARY KEY` or `UNIQUE` is a key of that one
column.

#### Scenario: NOT NULL
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL, v VARCHAR)` and `INSERT INTO t (v) VALUES ('x')` are executed
- **THEN** the insert fails with category `constraint`, the message contains `id`, and `t` has no rows

#### Scenario: NOT NULL with a NULL default
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL DEFAULT NULL)` and `INSERT INTO t DEFAULT VALUES` are executed
- **THEN** the insert fails with category `constraint` and a message containing `id` and `NOT NULL`

#### Scenario: Duplicate primary key against existing rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a')` and `INSERT INTO t VALUES (2, 'b'), (1, 'c')` are executed
- **THEN** the second insert fails with category `constraint`, the message contains `id` and `duplicate`, and `t` holds only `(1, 'a')`

#### Scenario: Duplicate key within one insert
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` and `INSERT INTO t VALUES (1), (1)` are executed
- **THEN** the insert fails with category `constraint` and `t` has no rows

#### Scenario: Primary key implies NOT NULL
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` and `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint`

#### Scenario: Composite unique key with NULLs
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER, UNIQUE (a, b))`, `INSERT INTO t VALUES (1, NULL), (1, NULL), (1, 2)` and `INSERT INTO t VALUES (1, 2)` are executed
- **THEN** the first insert succeeds with `count = 3` and the second fails with category `constraint` and a message containing `a` and `b`

#### Scenario: Composite primary key
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR, PRIMARY KEY (a, b))`, `INSERT INTO t VALUES (1, 'x'), (1, 'y'), (2, 'x')` and `INSERT INTO t VALUES (1, 'y')` are executed
- **THEN** the first insert returns `count = 3` and the second fails with category `constraint`

#### Scenario: Keys compare as GROUP BY does
- **WHEN** `CREATE TABLE t (s VARCHAR UNIQUE, d DECIMAL(5,2) UNIQUE)`, `INSERT INTO t VALUES ('a', 1.5)` and `INSERT INTO t VALUES ('A', 1.50)` are executed
- **THEN** the second insert fails with category `constraint` and a message containing `d` (strings compare exactly, `1.5` and `1.50` are equal)

### Requirement: Atomic statements
Each `INSERT` and `CREATE TABLE ... AS` SHALL take effect completely or not at
all: if any row fails (constraint, conversion or evaluation error), no row of
the statement SHALL become visible, a `CREATE TABLE ... AS` SHALL leave no
table behind, and `CREATE OR REPLACE TABLE ... AS` SHALL leave the table it
would replace unchanged.

#### Scenario: Evaluation error inserts nothing
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t SELECT 10 / (x - 3) FROM (VALUES (1), (2), (3)) AS v(x)` are executed
- **THEN** the insert fails with category `execution` and `SELECT count(*) FROM t` returns `0`

#### Scenario: Failure in a later batch inserts nothing
- **WHEN** `CREATE TABLE t (a INTEGER NOT NULL)` and `INSERT INTO t SELECT CASE WHEN n = 2999 THEN NULL ELSE n END FROM 'testdata/dictionary_fallback.parquet'` (3,000 rows, `n` 0 to 2999) are executed
- **THEN** the insert fails with category `constraint` and `SELECT count(*) FROM t` returns `0`

#### Scenario: Failed CREATE TABLE AS leaves no table
- **WHEN** `CREATE TABLE t AS SELECT 10 / (x - 3) AS a FROM (VALUES (1), (2), (3)) AS v(x)` and `SELECT * FROM t` are executed
- **THEN** the create fails with category `execution` and the select fails with category `binding`

#### Scenario: Failed OR REPLACE keeps the old table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CREATE OR REPLACE TABLE t AS SELECT 1 / 0 AS b` and `SELECT * FROM t` are executed
- **THEN** the replace fails with category `execution` and the select returns column `a` and row `(1)`

#### Scenario: Concurrent inserts lose nothing
- **WHEN** a table `t (a INTEGER)` exists and 10 sessions of one database, each on its own thread, each insert 100 rows into `t` with 100 single-row `INSERT` statements at the same time
- **THEN** every insert succeeds and `SELECT count(*) FROM t` returns `1000`

### Requirement: Snapshot reads
A statement SHALL read each table as it was when the statement started;
rows the statement inserts SHALL NOT be visible to its own reads. Inside a
transaction, a statement SHALL read each table as it was when the
transaction began, together with the rows the transaction's earlier
statements inserted (capability `transactions`).

#### Scenario: Insert from the same table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)`, `INSERT INTO t SELECT a + 10 FROM t` and `SELECT a FROM t ORDER BY a` are executed
- **THEN** the second insert returns `count = 2` and the rows are `1`, `2`, `11`, `12`

#### Scenario: Insert during a scan
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `BEGIN` and `SELECT count(*) FROM t`; session B executes `INSERT INTO t VALUES (4), (5)`; session A executes `SELECT count(*) FROM t`, `COMMIT` and `SELECT count(*) FROM t`
- **THEN** session A gets `3`, `3`, then `5`

### Requirement: Create a table from a query
`CREATE [OR REPLACE] TABLE [IF NOT EXISTS] <name> AS <query>` SHALL create a
table with the query's column names and types and fill it with its rows,
returning one row with a single `BIGINT` column `count` holding the number
of rows (`0` when `IF NOT EXISTS` finds the table, which stays unchanged). A
column of type `NULL` (`SELECT NULL AS note`) SHALL become `VARCHAR`. List
columns SHALL be kept with their type. The new table has no constraints and
no defaults. Two columns of the same name (compared case-insensitively)
SHALL fail with category `binding` and a message containing the name.

#### Scenario: Table from a Parquet file
- **WHEN** `CREATE TABLE people AS SELECT * FROM 'testdata/people.parquet'` and `SELECT typeof(id), typeof(name), typeof(age), count(*) OVER () FROM people LIMIT 1` are executed
- **THEN** the create returns `count = 3` and the select returns `('INTEGER', 'VARCHAR', 'INTEGER', 3)`

#### Scenario: Expression column names carry over
- **WHEN** `CREATE TABLE t AS SELECT 1 + 1, upper('a')` and `SELECT "1 + 1", "upper('a')" FROM t` are executed
- **THEN** the result is `(2, 'A')`

#### Scenario: NULL columns become VARCHAR
- **WHEN** `CREATE TABLE t AS SELECT 1 AS id, NULL AS note`, `INSERT INTO t VALUES (2, 'x')` and `SELECT id, note, typeof(note) FROM t ORDER BY id` are executed
- **THEN** the rows are `(1, NULL, 'VARCHAR')`, `(2, 'x', 'VARCHAR')`

#### Scenario: List columns are copied
- **WHEN** `CREATE TABLE l AS SELECT n, i, nn FROM 'testdata/lists.parquet'` and `SELECT n, i, nn, typeof(i) FROM l WHERE n < 4 ORDER BY n` are executed
- **THEN** the rows are `(1, [1, 2, 3], [[1], [2, 3]], 'INTEGER[]')`, `(2, [], [], 'INTEGER[]')`, `(3, NULL, NULL, 'INTEGER[]')`

#### Scenario: Empty query
- **WHEN** `CREATE TABLE t AS SELECT 1 AS a WHERE false` and `SELECT * FROM t` are executed
- **THEN** the create returns `count = 0` and the select has column `a` and no rows

#### Scenario: Duplicate column names
- **WHEN** `CREATE TABLE t AS SELECT 1 AS a, 2 AS A` is executed
- **THEN** an error with category `binding` is returned and its message contains `A`

#### Scenario: IF NOT EXISTS keeps the table
- **WHEN** `CREATE TABLE t AS SELECT 1 AS a`, `CREATE TABLE IF NOT EXISTS t AS SELECT 2 AS b` and `SELECT * FROM t` are executed
- **THEN** the second create returns `count = 0` and the select returns column `a` and row `(1)`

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

### Requirement: No secondary indexes
scratchdb SHALL refuse `CREATE [OR REPLACE] [UNIQUE] INDEX` and `DROP INDEX`
statements, whatever follows the word `INDEX`, with category `syntax`, a
message containing `no secondary indexes`, and a hint naming `PRIMARY KEY`
and `UNIQUE`. Such a statement SHALL change nothing.

#### Scenario: CREATE INDEX is refused
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE INDEX i ON t (a)` and `SELECT count(*) FROM t` are executed
- **THEN** the second fails with category `syntax`, the message `CREATE INDEX: scratchdb has no secondary indexes` and a hint containing `PRIMARY KEY` and `UNIQUE`, and the third returns `0`

#### Scenario: Every form of index statement is refused
- **WHEN** `CREATE UNIQUE INDEX i ON t (a)`, `CREATE INDEX IF NOT EXISTS i ON t (a)`, `CREATE OR REPLACE INDEX i ON t (a)`, `CREATE INDEX i ON t USING hnsw (a)`, `CREATE INDEX`, `DROP INDEX i` and `DROP INDEX IF EXISTS i` are executed
- **THEN** each fails with category `syntax` and a message containing `no secondary indexes`

