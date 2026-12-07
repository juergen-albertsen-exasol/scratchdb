## ADDED Requirements

### Requirement: Deletes and updates under concurrency
`DELETE` and `UPDATE` SHALL be part of the transaction they run in:
other sessions SHALL see their effect only after `COMMIT`, `ROLLBACK`
SHALL undo them, and later statements of the transaction SHALL see them.
Deletes and updates SHALL NOT conflict with inserts: when another
transaction inserted into the table in the meantime, its rows SHALL be
kept next to this transaction's changes; rows inserted by others after
this transaction began are not seen by its `DELETE` or `UPDATE` (snapshot
isolation). Keys SHALL be checked at `COMMIT` against the rows other
transactions inserted in the meantime, with category `constraint` as for
inserts; a key value this transaction deleted or changed SHALL be free
for its own later inserts.

#### Scenario: Delete and update are invisible until COMMIT
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)`, `BEGIN`, `DELETE FROM t WHERE a = 1`, `UPDATE t SET a = 20` and `SELECT a FROM t`; session B executes `SELECT a FROM t ORDER BY a`; session A executes `COMMIT`; session B executes `SELECT a FROM t`
- **THEN** session A's select returns `(20)`; session B's first select returns `1`, `2`; its second returns `(20)`

#### Scenario: ROLLBACK undoes deletes and updates
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `INSERT INTO t VALUES (1), (2)`, `BEGIN`, `DELETE FROM t WHERE id = 1`, `UPDATE t SET id = 3`, `ROLLBACK`, `SELECT id FROM t ORDER BY id` and `INSERT INTO t VALUES (1)` are executed
- **THEN** the select returns `1`, `2`, and the insert fails with category `constraint`

#### Scenario: Concurrent insert and delete both survive
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)` and `BEGIN`; session B executes `BEGIN`; session A executes `DELETE FROM t WHERE a > 0`; session B executes `INSERT INTO t VALUES (3)`; session B executes `COMMIT`; session A executes `COMMIT`; then `SELECT a FROM t` is executed
- **THEN** both commits succeed and the select returns `(3)`

#### Scenario: A deleted key is free within the transaction
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'old')`, `BEGIN`, `DELETE FROM t WHERE id = 1`, `INSERT INTO t VALUES (1, 'new')`, `COMMIT` and `SELECT id, v FROM t` are executed
- **THEN** every statement succeeds and the select returns `(1, 'new')`

#### Scenario: A changed key meets a concurrent insert
- **WHEN** session A executes `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `INSERT INTO t VALUES (1)` and `BEGIN`; session B executes `BEGIN`; session A executes `UPDATE t SET id = 5`; session B executes `INSERT INTO t VALUES (5)` and `COMMIT`; session A executes `COMMIT`; then `SELECT id FROM t ORDER BY id` is executed
- **THEN** session B's `COMMIT` succeeds; session A's fails with category `constraint` and a message containing `duplicate`; the rows are `1`, `5`

#### Scenario: A failed update inside a transaction keeps earlier changes
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `INSERT INTO t VALUES (1), (2)`, `BEGIN`, `DELETE FROM t WHERE id = 2`, `UPDATE t SET id = 1 / (id - 1)` (fails), `INSERT INTO t VALUES (2)`, `COMMIT` and `SELECT id FROM t ORDER BY id` are executed
- **THEN** the update fails with category `execution`, the other statements succeed, and the rows are `1`, `2`

## MODIFIED Requirements

### Requirement: Conflicts
A transaction's `COMMIT` SHALL fail with the category `conflict` when
another transaction committed, after this one began, a change it cannot
be combined with:
- this transaction created a table, view or schema whose name another
  transaction created in the meantime (tables and views of a schema share
  one namespace);
- this transaction inserted into, deleted from, updated, replaced or
  dropped a table that another transaction replaced or dropped in the
  meantime;
- this transaction replaced or dropped a table into which another
  transaction inserted, or from which it deleted or which it updated, in
  the meantime, or replaced or dropped a view that another transaction
  replaced or dropped;
- this transaction deleted or updated rows of a table of which another
  transaction deleted or updated rows in the meantime, whichever rows
  they were (conflicts are per table, decided 2026-12-07; PostgreSQL and
  DuckDB detect them per row);
- this transaction created, replaced or dropped an object in a schema
  that another transaction dropped in the meantime, or dropped a schema
  in which another transaction created or dropped an object.

The message SHALL contain the object's name and `concurrent`. The
transaction SHALL then be rolled back completely, and the session SHALL be
outside a transaction. A conflict SHALL be detected only at `COMMIT`,
never by waiting. Statements outside a transaction SHALL never conflict.

#### Scenario: Two transactions create the same table
- **WHEN** session A executes `BEGIN` and `CREATE TABLE t (a INTEGER)`; session B executes `BEGIN`, `CREATE TABLE t (b INTEGER)` and `INSERT INTO t VALUES (1)`; session A executes `COMMIT`; session B executes `COMMIT`; then `SELECT * FROM t` is executed
- **THEN** session B's `CREATE TABLE` succeeds; its `COMMIT` fails with category `conflict` and a message containing `t` and `concurrent`; the select returns column `a` and no rows

#### Scenario: Insert into a table dropped meanwhile
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN` and `INSERT INTO t VALUES (1)`; session B executes `DROP TABLE t`; session A executes `COMMIT` and then `SELECT * FROM t`
- **THEN** the `COMMIT` fails with category `conflict` and a message containing `t`; the select fails with category `binding`

#### Scenario: Insert into a table replaced meanwhile
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN` and `INSERT INTO t VALUES (1)`; session B executes `CREATE OR REPLACE TABLE t (a INTEGER)`; session A executes `COMMIT` and then `SELECT count(*) FROM t`
- **THEN** the `COMMIT` fails with category `conflict`; the count is `0`

#### Scenario: Drop a table others inserted into meanwhile
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN` and `DROP TABLE t`; session B executes `INSERT INTO t VALUES (1)`; session A executes `COMMIT` and then `SELECT count(*) FROM t`
- **THEN** the `COMMIT` fails with category `conflict`; the count is `1`

#### Scenario: Create in a schema dropped meanwhile
- **WHEN** session A executes `CREATE SCHEMA s`, `BEGIN` and `CREATE TABLE s.x (i INTEGER)`; session B executes `DROP SCHEMA s`; session A executes `COMMIT`
- **THEN** the `COMMIT` fails with category `conflict` and a message containing `s`

#### Scenario: Drop a schema others created in meanwhile
- **WHEN** session A executes `CREATE SCHEMA s`, `BEGIN` and `DROP SCHEMA s`; session B executes `CREATE TABLE s.x (i INTEGER)`; session A executes `COMMIT` and then `SELECT count(*) FROM s.x`
- **THEN** the `COMMIT` fails with category `conflict`; the count is `0`

#### Scenario: Unrelated changes do not conflict
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `CREATE TABLE u (a INTEGER)` and `BEGIN`; session B executes `BEGIN`, `DROP TABLE u`, `CREATE VIEW w AS SELECT 1 AS one`; session A executes `INSERT INTO t VALUES (1)` and `CREATE TABLE v (a INTEGER)`; session B executes `COMMIT`; session A executes `COMMIT`
- **THEN** both commits succeed

#### Scenario: Two transactions update one table
- **WHEN** session A executes `CREATE TABLE t (id INTEGER, v INTEGER)`, `INSERT INTO t VALUES (1, 0), (2, 0)` and `BEGIN`; session B executes `BEGIN`; session A executes `UPDATE t SET v = 1 WHERE id = 1`; session B executes `DELETE FROM t WHERE id = 2`; session A executes `COMMIT`; session B executes `COMMIT`; then `SELECT id, v FROM t ORDER BY id` is executed
- **THEN** session A's `COMMIT` succeeds; session B's fails with category `conflict` and a message containing `t` and `concurrent`; the rows are `(1, 1)`, `(2, 0)`

#### Scenario: Drop a table others updated meanwhile
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `BEGIN` and `DROP TABLE t`; session B executes `UPDATE t SET a = 2`; session A executes `COMMIT` and then `SELECT a FROM t`
- **THEN** the `COMMIT` fails with category `conflict`; the select returns `(2)`
