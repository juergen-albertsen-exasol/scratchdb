# table-storage Specification

## Purpose
Tables held in memory: `CREATE TABLE` with column types, `NOT NULL`,
`DEFAULT`, `PRIMARY KEY` and `UNIQUE`; table names (case-insensitive,
spelling kept, one namespace until schemas); `INSERT` from `VALUES`, a query
or `DEFAULT VALUES`, with assignment conversions to the column types and
defaults evaluated per insert; constraints checked on every insert;
statements that take effect completely or not at all and read every table
as of their start; `CREATE TABLE ... AS`; `DROP TABLE`; `DELETE` and
`UPDATE`; upserts (`INSERT ... ON CONFLICT`, `INSERT OR IGNORE`/`OR
REPLACE`) and `MERGE`. Storing tables in a data directory is in
`persistence`. Schemas and views are
in `catalog`, transactions in `transactions`; `DESCRIBE` and
`information_schema` in `sql-admin`.
## Requirements
### Requirement: Create a table
The system SHALL create an empty table with `CREATE [OR REPLACE] TABLE [IF
NOT EXISTS] <name> (<column> <type> [<column constraint> ...], ... [,
PRIMARY KEY (<columns>)] [, UNIQUE (<columns>)] ...)`, where a column
constraint is `NOT NULL`, `NULL` (the column accepts NULL, the default),
`DEFAULT <expr>` (see "Default values"), `PRIMARY KEY` or `UNIQUE`, in any
order. A column's type SHALL be any type name `CAST` accepts (capability
`sql-types`), list types (`VARCHAR[]`, `INTEGER[][]`) included. The
statement SHALL return no columns and no rows.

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
- **WHEN** `CREATE TABLE t ()` and `CREATE TABLE t (a INTEGER CHECK (a > 0))` are executed
- **THEN** each fails with category `syntax`

#### Scenario: Table in a named schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.items (id INTEGER)`, `CREATE TABLE items (name VARCHAR)` and `SELECT * FROM s.items, items` are executed
- **THEN** the result has columns `id` and `name` and no rows

#### Scenario: List columns
- **WHEN** `CREATE TABLE l (id INTEGER, tags VARCHAR[], m BIGINT[][] DEFAULT [[1]])`, `INSERT INTO l (id, tags) VALUES (1, ['a', NULL]), (2, '[b, c]'), (3, NULL)` and `SELECT id, tags, m, typeof(tags) FROM l ORDER BY id` are executed
- **THEN** the rows are `(1, '[''a'', NULL]', '[[1]]', 'VARCHAR[]')`, `(2, '[''b'', ''c'']', '[[1]]', 'VARCHAR[]')`, `(3, NULL, '[[1]]', 'VARCHAR[]')` in that order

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
Inserts and updates SHALL fail with category `constraint`, and change no
rows, when they would store NULL in a `NOT NULL` or `PRIMARY KEY` column
(message containing the column and `NOT NULL`), or create a duplicate
`PRIMARY KEY` or `UNIQUE` key (message containing the key's columns and
`duplicate`). Keys SHALL be
compared over all their columns, with values equal when `GROUP BY` would
put them in one group. Duplicates SHALL be checked against existing rows
and within the inserted rows. An `UPDATE` SHALL be checked once all its
rows are updated, against the table as the statement leaves it, so keys
may pass through values other rows hold before the statement (as in
DuckDB and the SQL standard; PostgreSQL checks each row as it is
updated). A key value freed by `DELETE` or `UPDATE` SHALL be free for
later statements. `UNIQUE` keys containing NULL SHALL never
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

#### Scenario: Update shifts a key
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c')`, `UPDATE t SET id = id + 1` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the update returns `count = 3` and the rows are `(2, 'a')`, `(3, 'b')`, `(4, 'c')`

#### Scenario: Update makes a duplicate key
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `UPDATE t SET id = 1 WHERE id = 2` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the update fails with category `constraint` and a message containing `id` and `duplicate`, and the rows are `(1, 'a')`, `(2, 'b')`

#### Scenario: Update stores NULL in a NOT NULL column
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL, v INTEGER)`, `INSERT INTO t VALUES (1, 1)`, `UPDATE t SET id = NULL` and `SELECT id FROM t` are executed
- **THEN** the update fails with category `constraint` and a message containing `id` and `NOT NULL`, and the select returns `(1)`

#### Scenario: Deleted and changed keys are free again
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, u VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `DELETE FROM t WHERE id = 1`, `UPDATE t SET u = 'c' WHERE id = 2`, `INSERT INTO t VALUES (1, 'b')` and `SELECT id, u FROM t ORDER BY id` are executed
- **THEN** the insert succeeds and the rows are `(1, 'b')`, `(2, 'c')`

### Requirement: Atomic statements
Each `INSERT`, `UPDATE`, `DELETE` and `CREATE TABLE ... AS` SHALL take
effect completely or not at all: if any row fails (constraint, conversion or evaluation error), no row of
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

#### Scenario: Failed update changes nothing
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `INSERT INTO t VALUES (1, 3), (2, 2), (3, 1)`, `UPDATE t SET b = 10 / (b - 1)` and `SELECT a, b FROM t ORDER BY a` are executed
- **THEN** the update fails with category `execution` and the rows are `(1, 3)`, `(2, 2)`, `(3, 1)`

#### Scenario: Failed delete removes nothing
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `DELETE FROM t WHERE 10 / (a - 3) > 0` and `SELECT count(*) FROM t` are executed
- **THEN** the delete fails with category `execution` and the count is `3`

### Requirement: Snapshot reads
A statement SHALL read each table as it was when the statement started;
rows the statement inserts, deletes or updates SHALL NOT change what its
own reads see, also when it reads the table it changes. Inside a
transaction, a statement SHALL read each table as it was when the
transaction began, together with the changes of the transaction's earlier
statements (capability `transactions`).

#### Scenario: Insert from the same table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)`, `INSERT INTO t SELECT a + 10 FROM t` and `SELECT a FROM t ORDER BY a` are executed
- **THEN** the second insert returns `count = 2` and the rows are `1`, `2`, `11`, `12`

#### Scenario: Insert during a scan
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `BEGIN` and `SELECT count(*) FROM t`; session B executes `INSERT INTO t VALUES (4), (5)`; session A executes `SELECT count(*) FROM t`, `COMMIT` and `SELECT count(*) FROM t`
- **THEN** session A gets `3`, `3`, then `5`

#### Scenario: Update reads the table as of its start
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `UPDATE t SET a = a + (SELECT max(a) FROM t)` and `SELECT a FROM t ORDER BY a` are executed
- **THEN** the rows are `4`, `5`, `6`

#### Scenario: Delete reads the table as of its start
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `DELETE FROM t WHERE a < (SELECT max(a) FROM t)` and `SELECT a FROM t` are executed
- **THEN** the delete returns `count = 2` and the select returns `(3)`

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

### Requirement: Delete rows
The system SHALL remove rows from a table with `DELETE FROM <table> [[AS]
<alias>] [USING <from item>, ...] [WHERE <condition>]` and return one row
with a single `BIGINT` column `count` holding the number of rows removed.
Without `WHERE` every row SHALL be removed. With `WHERE`, the rows for
which the condition is true SHALL be removed; rows where it is false or
NULL SHALL stay. `USING` SHALL add from items (tables, Parquet files,
derived tables, joins) to the condition's scope, as further items of a
`FROM` list (PostgreSQL and DuckDB; SQLite has no `USING`); a row of the
table SHALL be removed once, however many combinations of the `USING`
items make the condition true. The condition MAY contain subqueries,
correlated ones included. The remaining rows SHALL keep their order.

An alias SHALL replace the table's name for qualified column references,
as in `FROM`. The following SHALL fail: a target that does not exist
(category `binding`, message containing the name and `does not exist`), a
target that is a view (category `binding`, message containing the name
and `view`), a condition that is not `BOOLEAN` (category `type`), and an
aggregate or window function in the condition (category `binding`,
message containing `WHERE`).

#### Scenario: Delete with a condition
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t VALUES (1, 'x'), (2, NULL), (3, 'z')`, `DELETE FROM t WHERE b <> 'x'` and `SELECT a, b FROM t ORDER BY a` are executed
- **THEN** the delete returns `count = 1` and the rows are `(1, 'x')`, `(2, NULL)`

#### Scenario: Delete every row
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)`, `DELETE FROM t`, `SELECT count(*) FROM t` and `DELETE FROM t` are executed
- **THEN** the first delete returns `count = 2`, the select `0`, and the second delete `count = 0`

#### Scenario: Delete keeps the order of the other rows
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t SELECT * FROM (VALUES (5), (3), (8), (1), (9)) AS v(x)`, `DELETE FROM t WHERE a = 8` and `SELECT a FROM t` are executed
- **THEN** the rows are `5`, `3`, `1`, `9` in this order

#### Scenario: Delete with USING
- **WHEN** `CREATE TABLE t (id INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `CREATE TABLE s (id INTEGER)`, `INSERT INTO s VALUES (1), (1), (3)`, `DELETE FROM t USING s WHERE t.id = s.id` and `SELECT id FROM t` are executed
- **THEN** the delete returns `count = 2` and the select returns `(2)`

#### Scenario: Delete with an alias and a subquery
- **WHEN** `CREATE TABLE t (id INTEGER, grp INTEGER)`, `INSERT INTO t VALUES (1, 1), (2, 1), (3, 2)`, `DELETE FROM t AS x WHERE x.id < (SELECT max(id) FROM t AS y WHERE y.grp = x.grp)` and `SELECT id FROM t ORDER BY id` are executed
- **THEN** the delete returns `count = 1` and the rows are `2`, `3`

#### Scenario: Delete across many segments
- **WHEN** `CREATE TABLE t AS WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 10000) SELECT i FROM r`, `DELETE FROM t WHERE i % 3 = 0` and `SELECT count(*), sum(i), min(i), max(i) FROM t` are executed
- **THEN** the delete returns `count = 3333` and the result is `(6667, 33336667, 1, 10000)`

#### Scenario: Delete from what is no table
- **WHEN** `DELETE FROM nowhere`, `CREATE VIEW v AS SELECT 1 AS one` and `DELETE FROM v` are executed
- **THEN** the first delete fails with category `binding` and a message containing `nowhere`; the second fails with category `binding` and a message containing `v` and `view`

#### Scenario: Wrong conditions
- **WHEN** `CREATE TABLE t (a INTEGER)`, `DELETE FROM t WHERE a` and `DELETE FROM t WHERE count(*) > 1` are executed
- **THEN** the first fails with category `type` and the second with category `binding` and a message containing `WHERE`

### Requirement: Update rows
The system SHALL change rows of a table with `UPDATE <table> [[AS]
<alias>] SET <column> = {<expr> | DEFAULT} [, ...] [FROM <from item>, ...]
[WHERE <condition>]` and return one row with a single `BIGINT` column
`count` holding the number of rows changed. Without `WHERE` every row
SHALL change; with `WHERE`, the rows for which the condition is true.
Each listed column SHALL get its expression's value, converted to the
column's type as "Conversions on insert" describes, or with `DEFAULT` the
column's default value (NULL if none is declared); the other columns keep
their values. Every expression SHALL see the row's values before the
update, so `SET a = b, b = a` swaps two columns. `FROM` SHALL add from
items to the scope of the expressions and the condition, as further items
of a `FROM` list (PostgreSQL, DuckDB and SQLite). A row whose values do
not change SHALL still count. Updated rows SHALL keep their place in the
table's order. Expressions and the condition MAY contain subqueries.

The following SHALL fail with category `binding`: a target that does not
exist or is a view (as for `DELETE`), a `SET` column the table does not
have (message containing the column), a column set twice (message
containing the column), and an aggregate or window function in `SET` or
`WHERE`. A qualified `SET` column (`SET t.a = 1`) SHALL fail with
category `syntax`. A row of the table that more than one combination of
the `FROM` items matches SHALL fail the update with category `execution`
and a message containing `more than one` (PostgreSQL, DuckDB and SQLite
pick one of the matches; which one is not defined).

#### Scenario: Update with a condition
- **WHEN** `CREATE TABLE t (id INTEGER, price DECIMAL(10,2), name VARCHAR)`, `INSERT INTO t VALUES (1, 10, 'a'), (2, 20, 'b'), (3, NULL, 'c')`, `UPDATE t SET price = price * 1.1, name = upper(name) WHERE price > 15` and `SELECT id, price, name FROM t ORDER BY id` are executed
- **THEN** the update returns `count = 1` and the rows are `(1, 10.00, 'a')`, `(2, 22.00, 'B')`, `(3, NULL, 'c')`

#### Scenario: Expressions see the old row
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `INSERT INTO t VALUES (1, 2)`, `UPDATE t SET a = b, b = a` and `SELECT a, b FROM t` are executed
- **THEN** the row is `(2, 1)`

#### Scenario: Update keeps the row order
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t SELECT * FROM (VALUES (5, 'p'), (3, 'q'), (8, 'r')) AS v(x, y)`, `UPDATE t SET b = 'changed' WHERE a = 3` and `SELECT a, b FROM t` are executed
- **THEN** the rows are `(5, 'p')`, `(3, 'changed')`, `(8, 'r')` in this order

#### Scenario: Conversions and defaults
- **WHEN** `CREATE TABLE t (a INTEGER, b VARCHAR DEFAULT 'none', c DOUBLE)`, `INSERT INTO t VALUES (1, 'x', 0)`, `UPDATE t SET a = '42', b = DEFAULT, c = 7` and `SELECT a, b, c FROM t` are executed
- **THEN** the row is `(42, 'none', 7.0)`; and `UPDATE t SET a = 'x'` fails with category `type`, as the insert of `'x'` into an `INTEGER` column does

#### Scenario: Update with FROM
- **WHEN** `CREATE TABLE stock (sku VARCHAR, qty INTEGER)`, `INSERT INTO stock VALUES ('a', 5), ('b', 2)`, `CREATE TABLE delivery (sku VARCHAR, qty INTEGER)`, `INSERT INTO delivery VALUES ('a', 3), ('c', 7)`, `UPDATE stock SET qty = stock.qty + d.qty FROM delivery AS d WHERE stock.sku = d.sku` and `SELECT sku, qty FROM stock ORDER BY sku` are executed
- **THEN** the update returns `count = 1` and the rows are `('a', 8)`, `('b', 2)`

#### Scenario: A row matched twice through FROM
- **WHEN** `CREATE TABLE t (id INTEGER, v INTEGER)`, `INSERT INTO t VALUES (1, 0)`, `CREATE TABLE s (id INTEGER, v INTEGER)`, `INSERT INTO s VALUES (1, 5), (1, 7)`, `UPDATE t SET v = s.v FROM s WHERE t.id = s.id` and `SELECT v FROM t` are executed
- **THEN** the update fails with category `execution` and a message containing `more than one`, and the select returns `(0)`

#### Scenario: Update without matching rows
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `UPDATE t SET a = 2 WHERE a > 5` are executed
- **THEN** the update returns `count = 0`

#### Scenario: Wrong SET lists
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, then `UPDATE t SET c = 1`, `UPDATE t SET a = 1, A = 2`, `UPDATE t SET t.a = 1`, `UPDATE t SET a = sum(b)` and `UPDATE v SET a = 1` are executed
- **THEN** the first fails with category `binding` and a message containing `c`; the second with category `binding` and a message containing `A`; the third with category `syntax`; the fourth with category `binding`; the fifth with category `binding` and a message containing `v`

### Requirement: Insert or skip on conflict
The system SHALL accept `INSERT INTO <table> [AS <alias>] [(<columns>)]
<source> ON CONFLICT [(<column>, ...)] DO NOTHING`, where `<source>` is
`VALUES`, a query or `DEFAULT VALUES` as in a plain `INSERT`. A row whose
values for a key's columns equal those of a row of the table, or of a row
inserted earlier by the same statement, SHALL be skipped; a key with a
NULL value SHALL never conflict. With a conflict target, only the key whose
columns are exactly the listed ones (in any order) SHALL decide; a
conflict on any other key SHALL fail as in a plain `INSERT` (category
`constraint`). Without a target, every key of the table SHALL decide. The
statement SHALL return `count`, the number of rows inserted.

A conflict target that names no key's columns SHALL fail with category
`binding` and a message containing `ON CONFLICT` and the column names; a
column that does not exist SHALL fail with category `binding`. The
target's checks SHALL apply to tables without keys too: `ON CONFLICT DO
NOTHING` on a table without keys SHALL insert every row.

#### Scenario: Skip rows whose key exists
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `INSERT INTO t VALUES (2, 'x'), (3, 'c') ON CONFLICT DO NOTHING` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 1` and the rows are `(1, 'a')`, `(2, 'b')`, `(3, 'c')`

#### Scenario: Repeated keys among the new rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'x'), (1, 'y'), (2, 'z') ON CONFLICT (id) DO NOTHING` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 2` and the rows are `(1, 'x')`, `(2, 'z')`

#### Scenario: Any key, or the target's key only
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a')`, `INSERT INTO t VALUES (2, 'a') ON CONFLICT DO NOTHING`, `INSERT INTO t VALUES (2, 'a') ON CONFLICT (id) DO NOTHING` and `SELECT count(*) FROM t` are executed
- **THEN** the first upsert returns `count = 0`, the second fails with category `constraint` and a message containing `code`, and the count is `1`

#### Scenario: NULL keys never conflict
- **WHEN** `CREATE TABLE t (id INTEGER, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, NULL)`, `INSERT INTO t VALUES (2, NULL), (3, NULL) ON CONFLICT DO NOTHING` and `SELECT count(*) FROM t` are executed
- **THEN** the upsert returns `count = 2` and the count is `3`

#### Scenario: A target that is no key
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT (v) DO NOTHING` and `INSERT INTO t VALUES (1, 'a') ON CONFLICT (nope) DO NOTHING` are executed
- **THEN** the first fails with category `binding` and a message containing `ON CONFLICT` and `v`, and the second with category `binding` and a message containing `nope`

#### Scenario: A query as the source, over many segments
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `INSERT INTO t SELECT i * 2 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 3000) SELECT i FROM r)`, `INSERT INTO t SELECT i FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 6000) SELECT i FROM r) ON CONFLICT DO NOTHING` and `SELECT count(*), sum(id) FROM t` are executed
- **THEN** the upsert returns `count = 3000` and the result is `(6000, 18003000)`

### Requirement: Insert or update on conflict
The system SHALL accept `INSERT INTO <table> [AS <alias>] [(<columns>)]
<source> ON CONFLICT [(<column>, ...)] DO UPDATE SET <column> = {<expr> |
DEFAULT} [, ...] [WHERE <condition>]`. For each new row (its values after
conversions and defaults, as a plain `INSERT` computes them) whose key
equals that of a row of the table, that row SHALL be updated instead: the
`SET` expressions and the condition see the existing row through the
table's name (or the alias) and the new row through the name `excluded`,
and are evaluated as in `UPDATE`; when the condition is not true the row
SHALL stay unchanged and the new row SHALL be dropped. New rows without
such a row SHALL be inserted. The key SHALL be the conflict target's (a
key whose columns are exactly the listed ones); without a target the
table's only key; a table with several keys and no target SHALL fail with
category `binding` and a message containing `ON CONFLICT`, as SHALL a
table without keys. The statement SHALL return `count`, the number of rows
inserted plus the number of rows updated.

A row of the table that two new rows would update, and two new rows with
one key that both would be inserted, SHALL make the statement fail with
category `execution` and a message containing `second time` (as
PostgreSQL), changing nothing. Keys and `NOT NULL` SHALL be checked on the
statement's result as for `UPDATE` and `INSERT` (category `constraint`).
`SET` columns SHALL follow the rules of `UPDATE` (no table name before a
column, each column once, a known column); `excluded` columns SHALL be the
table's columns; aggregates and window functions in `SET` and `WHERE`
SHALL fail with category `binding`.

#### Scenario: Update the row whose key exists
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR, n INTEGER DEFAULT 0)`, `INSERT INTO t VALUES (1, 'a', 1), (2, 'b', 1)`, `INSERT INTO t (id, v) VALUES (2, 'x'), (3, 'c') ON CONFLICT (id) DO UPDATE SET v = excluded.v, n = t.n + 1` and `SELECT id, v, n FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 2` and the rows are `(1, 'a', 1)`, `(2, 'x', 2)`, `(3, 'c', 0)`

#### Scenario: The only key without a target, an alias, a condition
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `INSERT INTO t AS old VALUES (1, 'x'), (2, 'y') ON CONFLICT DO UPDATE SET v = old.v || excluded.v WHERE old.id = 2` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 1` and the rows are `(1, 'a')`, `(2, 'by')`

#### Scenario: A row changed a second time
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a')`, `INSERT INTO t VALUES (1, 'x'), (1, 'y') ON CONFLICT (id) DO UPDATE SET v = excluded.v`, `INSERT INTO t VALUES (5, 'x'), (5, 'y') ON CONFLICT (id) DO UPDATE SET v = excluded.v` and `SELECT id, v FROM t` are executed
- **THEN** both upserts fail with category `execution` and a message containing `second time`, and the select returns `(1, 'a')`

#### Scenario: Several keys need a target
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT DO UPDATE SET code = excluded.code`, `CREATE TABLE u (a INTEGER)` and `INSERT INTO u VALUES (1) ON CONFLICT DO UPDATE SET a = 2` are executed
- **THEN** both upserts fail with category `binding` and a message containing `ON CONFLICT`

#### Scenario: Keys checked on the result
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `INSERT INTO t VALUES (1, 'z') ON CONFLICT (id) DO UPDATE SET code = 'b'`, `INSERT INTO t VALUES (1, 'z') ON CONFLICT (id) DO UPDATE SET id = 3`, `INSERT INTO t VALUES (3, 'q') ON CONFLICT (id) DO UPDATE SET code = excluded.code` and `SELECT id, code FROM t ORDER BY id` are executed
- **THEN** the first upsert fails with category `constraint` and a message containing `code`; the second returns `count = 1`; the third returns `count = 1`; and the rows are `(2, 'b')`, `(3, 'q')`

#### Scenario: DEFAULT and NOT NULL in SET
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR NOT NULL DEFAULT 'd')`, `INSERT INTO t VALUES (1, 'a')`, `INSERT INTO t VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = DEFAULT`, `INSERT INTO t VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = NULL` and `SELECT v FROM t` are executed
- **THEN** the first upsert returns `count = 1`, the second fails with category `constraint`, and the select returns `d`

#### Scenario: Upserts over many rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)`, `INSERT INTO t SELECT i, 0 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)`, `INSERT INTO t SELECT i * 2, 1 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r) ON CONFLICT (id) DO UPDATE SET n = t.n + excluded.n + 10` and `SELECT count(*), sum(n), max(id) FROM t` are executed
- **THEN** the upsert returns `count = 5000` and the result is `(7500, 30000, 10000)`

#### Scenario: Wrong SET lists
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET nope = 1`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET v = excluded.nope` and `INSERT INTO t VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET v = count(*)` are executed
- **THEN** all three fail with category `binding`, the first with a message containing `nope`, the second with a message containing `nope`

### Requirement: INSERT OR IGNORE and INSERT OR REPLACE
The system SHALL accept `INSERT OR IGNORE INTO ...` as `INSERT INTO ...
ON CONFLICT DO NOTHING`, and `INSERT OR REPLACE INTO ...` as `INSERT INTO
... ON CONFLICT DO UPDATE SET <c> = excluded.<c>` for every column `<c>`
that is not one of the table's only key (DuckDB's shorthands). `INSERT OR
REPLACE` into a table with several keys or none SHALL fail with category
`binding` and a message containing `OR REPLACE`. Neither form SHALL take
an `ON CONFLICT` clause (category `syntax`).

#### Scenario: Insert or ignore, insert or replace
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR, n INTEGER)`, `INSERT INTO t VALUES (1, 'a', 1)`, `INSERT OR IGNORE INTO t VALUES (1, 'x', 2), (2, 'b', 2)`, `INSERT OR REPLACE INTO t VALUES (1, 'y', 3), (3, 'c', 3)` and `SELECT id, v, n FROM t ORDER BY id` are executed
- **THEN** the first returns `count = 1`, the second `count = 2`, and the rows are `(1, 'y', 3)`, `(2, 'b', 2)`, `(3, 'c', 3)`

#### Scenario: Replace needs one key
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT OR REPLACE INTO t VALUES (1, 'a')` and `INSERT OR IGNORE INTO t VALUES (1, 'a') ON CONFLICT DO NOTHING` are executed
- **THEN** the first fails with category `binding` and a message containing `OR REPLACE`, the second with category `syntax`

### Requirement: Merge rows
The system SHALL accept `MERGE INTO <table> [[AS] <alias>] USING
<source> [[AS] <alias>] ON <condition> <when clause> [<when clause> ...]`
and return one row with a single `BIGINT` column `count` holding the
number of rows inserted, updated and deleted. `<source>` SHALL be a table,
view, Parquet path, table function, `VALUES` list or subquery (no join
tree). Each when clause is one of:
- `WHEN MATCHED [AND <condition>] THEN {UPDATE SET <column> = {<expr> |
  DEFAULT}, ... | DELETE | DO NOTHING}`;
- `WHEN NOT MATCHED [BY TARGET] [AND <condition>] THEN {INSERT
  [(<columns>)] VALUES (<expr or DEFAULT>, ...) | INSERT DEFAULT VALUES |
  DO NOTHING}`;
- `WHEN NOT MATCHED BY SOURCE [AND <condition>] THEN {UPDATE SET ... |
  DELETE | DO NOTHING}`.

A target row and a source row for which the `ON` condition is true are
matched; a source row matched by no target row is not matched (by
target); a target row matched by no source row is not matched by source.
For each such row the first when clause of its kind whose condition is
true SHALL apply; with none, nothing happens to it. `UPDATE` SHALL work as
in `UPDATE` (expressions see the target row and, for matched rows, the
source row); `DELETE` SHALL remove the target row; `INSERT` SHALL insert a
row as `INSERT` does (values converted, omitted columns their defaults),
its expressions seeing the source row. In `NOT MATCHED BY SOURCE` clauses
the source's columns are NULL, in `NOT MATCHED` clauses the target's.

A target row that more than one source row would update or delete SHALL
make the statement fail with category `execution` and a message
containing `second time`, changing nothing (PostgreSQL; DuckDB picks one
source row). Keys and `NOT NULL` SHALL be checked on the statement's
result (category `constraint`). The remaining rows SHALL keep their order;
inserted rows SHALL follow them.

The following SHALL fail: a target that is a view or does not exist
(category `binding`); `INSERT` in a `MATCHED` or `BY SOURCE` clause and
`UPDATE` or `DELETE` in a `NOT MATCHED [BY TARGET]` clause (category
`syntax`); a join tree as the source (category `syntax`); a `MERGE` without
when clauses (category `syntax`); a condition that is not `BOOLEAN`
(category `type`); aggregates and window functions in conditions and
values (category `binding`); `SET` and `INSERT` column errors as in
`UPDATE` and `INSERT` (category `binding`).

#### Scenario: Update, delete and insert in one statement
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c')`, `CREATE TABLE s (id INTEGER, v VARCHAR)`, `INSERT INTO s VALUES (2, 'B'), (3, NULL), (4, 'D')`, `MERGE INTO t USING s ON t.id = s.id WHEN MATCHED AND s.v IS NULL THEN DELETE WHEN MATCHED THEN UPDATE SET v = s.v WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.v)` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the merge returns `count = 3` and the rows are `(1, 'a')`, `(2, 'B')`, `(4, 'D')`

#### Scenario: Rows the source no longer has
- **WHEN** the tables of the previous scenario are created and filled again, `MERGE INTO t USING s ON t.id = s.id WHEN MATCHED AND s.v IS NULL THEN DELETE WHEN MATCHED THEN UPDATE SET v = s.v WHEN NOT MATCHED BY TARGET THEN INSERT VALUES (s.id, s.v) WHEN NOT MATCHED BY SOURCE THEN UPDATE SET v = 'gone'` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the merge returns `count = 4` and the rows are `(1, 'gone')`, `(2, 'B')`, `(4, 'D')`

#### Scenario: The first fitting clause, or none
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `MERGE INTO t AS x USING (VALUES (1, 'p'), (2, 'q'), (5, 'r')) AS src(id, v) ON x.id = src.id WHEN MATCHED AND x.v = 'a' THEN DO NOTHING WHEN MATCHED THEN UPDATE SET v = x.v || src.v WHEN NOT MATCHED AND src.id > 10 THEN INSERT VALUES (src.id, src.v)` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the merge returns `count = 1` and the rows are `(1, 'a')`, `(2, 'bq')`

#### Scenario: Inserts with columns, defaults and DEFAULT VALUES
- **WHEN** `CREATE TABLE k (id INTEGER, v VARCHAR DEFAULT 'd')`, `INSERT INTO k VALUES (1, 'a')`, `MERGE INTO k USING (VALUES (2), (3)) AS s(id) ON k.id = s.id WHEN NOT MATCHED AND s.id = 2 THEN INSERT (id) VALUES (s.id) WHEN NOT MATCHED THEN INSERT DEFAULT VALUES` and `SELECT id, v FROM k ORDER BY id NULLS LAST` are executed
- **THEN** the merge returns `count = 2` and the rows are `(1, 'a')`, `(2, 'd')`, `(NULL, 'd')`

#### Scenario: A target row matched twice
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a')`, `MERGE INTO t USING (VALUES (1, 'x'), (1, 'y')) AS s(id, v) ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = s.v`, `MERGE INTO t USING (VALUES (1, 'x'), (1, 'y')) AS s(id, v) ON t.id = s.id WHEN MATCHED THEN DO NOTHING` and `SELECT v FROM t` are executed
- **THEN** the first merge fails with category `execution` and a message containing `second time`, the second returns `count = 0`, and the select returns `a`

#### Scenario: Keys checked on the result
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `MERGE INTO t USING (VALUES (1, 2), (2, 1)) AS s(old, new) ON t.id = s.old WHEN MATCHED THEN UPDATE SET id = s.new`, `MERGE INTO t USING (VALUES (7), (7)) AS s(id) ON t.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, 'n')` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the first merge returns `count = 2`; the second fails with category `constraint`; and the rows are `(1, 'b')`, `(2, 'a')`

#### Scenario: Merges over many rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)`, `INSERT INTO t SELECT i, 0 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)`, `MERGE INTO t USING (SELECT i * 2 AS id, 1 AS n FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)) AS s ON t.id = s.id WHEN MATCHED THEN UPDATE SET n = t.n + s.n + 10 WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.n) WHEN NOT MATCHED BY SOURCE THEN DELETE` and `SELECT count(*), sum(n), min(id), max(id) FROM t` are executed
- **THEN** the merge returns `count = 7500` and the result is `(5000, 30000, 2, 10000)`

#### Scenario: Wrong merges
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)`, `CREATE VIEW w AS SELECT 1 AS id`, and then `MERGE INTO w USING t ON w.id = t.id WHEN MATCHED THEN DELETE`, `MERGE INTO t USING t AS s ON t.id = s.id WHEN MATCHED THEN INSERT VALUES (1, 'x')`, `MERGE INTO t USING t AS s ON t.id = s.id WHEN NOT MATCHED THEN DELETE`, `MERGE INTO t USING t AS s ON t.id = s.id`, `MERGE INTO t USING t AS s ON t.id WHEN MATCHED THEN DELETE` and `MERGE INTO t USING t AS s ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = v` are executed
- **THEN** the first fails with category `binding` and a message containing `view`; the second, third and fourth with category `syntax`; the fifth with category `type`; and the sixth with category `binding` and a message containing `ambiguous`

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

