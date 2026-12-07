## ADDED Requirements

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

## MODIFIED Requirements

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
