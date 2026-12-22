# transactions Specification

## Purpose
Transactions in memory (step 8.3): `BEGIN`/`START TRANSACTION`,
`COMMIT`/`END`, `ROLLBACK`/`ABORT`, and autocommit outside them; snapshot
isolation over tables, views and schemas, with the snapshot taken at
`BEGIN`; inserts that never conflict except on a duplicate key, checked
again at `COMMIT`; transactional DDL; conflicts that fail `COMMIT` with the
category `conflict`; failed statements that undo only themselves;
wrong-state errors; rollback when a session ends; rejected transaction
options and savepoints; `SET` and `LOAD` outside transactions; sessions of
one database on several threads, one statement at a time. Commits live in
memory until step 10.2.2 makes them durable; `DELETE`/`UPDATE` (step
10.3.1) and upserts (step 10.3.2) conflict per table when two transactions
rewrite one; Flight SQL transactions come with step 16.
## Requirements
### Requirement: Transaction statements
The system SHALL accept these statements on every interface. Each SHALL
return no columns and no rows, and keywords SHALL match case-insensitively:
- `BEGIN [TRANSACTION | WORK]` and `START TRANSACTION` open a transaction;
- `COMMIT [TRANSACTION | WORK]` and `END [TRANSACTION | WORK]` commit it;
- `ROLLBACK [TRANSACTION | WORK]` and `ABORT [TRANSACTION | WORK]` roll it
  back.

Outside a transaction every statement SHALL be a transaction of its own
(autocommit): it takes effect completely when it succeeds, and not at all
when it fails. Within a transaction, statements SHALL take effect for
other sessions only at `COMMIT`. This deviates from the reference
specification, where these statements were no-ops (decided 2026-12-02).

#### Scenario: Statements are accepted
- **WHEN** `BEGIN`, `COMMIT`, `START TRANSACTION`, `END`, `BEGIN WORK`, `ROLLBACK`, `begin transaction`, `commit work`, `BEGIN`, `END TRANSACTION`, `BEGIN`, `ROLLBACK TRANSACTION`, `BEGIN`, `ROLLBACK WORK`, `BEGIN`, `ABORT`, `BEGIN`, `COMMIT TRANSACTION` are executed one by one
- **THEN** each succeeds and returns no result columns

#### Scenario: Autocommit outside a transaction
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)`, and session B of the same database then executes `SELECT a FROM t`
- **THEN** session B gets the row `(1)`

### Requirement: Commit and rollback
`COMMIT` SHALL make every change of the transaction visible to other
sessions at once: rows inserted, and tables, views and schemas created,
replaced or dropped. `ROLLBACK` SHALL discard every change of the
transaction. After either, the session SHALL be outside a transaction. A
transaction without changes SHALL commit and roll back successfully.
With a data directory, `COMMIT` and an autocommitted statement SHALL
return only after the commit is durable (see the `persistence` spec,
"Durable commits"); a commit whose write-ahead log write fails SHALL fail
with category `io`, make none of the transaction's changes visible, and
end the transaction, as a commit that fails with `conflict` does.

#### Scenario: ROLLBACK undoes inserts
- **WHEN** `CREATE TABLE tx (id INTEGER)`, `INSERT INTO tx VALUES (1)`, `BEGIN`, `INSERT INTO tx VALUES (2)`, `INSERT INTO tx SELECT id + 10 FROM tx`, `ROLLBACK` and `SELECT id FROM tx` are executed
- **THEN** the select returns the single row `(1)`

#### Scenario: COMMIT keeps inserts
- **WHEN** `CREATE TABLE tx (id INTEGER)`, `BEGIN`, `INSERT INTO tx VALUES (1)`, `INSERT INTO tx VALUES (2)`, `COMMIT` and `SELECT id FROM tx ORDER BY id` are executed
- **THEN** the select returns `1` and `2`

#### Scenario: Changes appear at once
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `INSERT INTO t VALUES (2)`; session B executes `SELECT count(*) FROM t`; session A executes `COMMIT`; session B executes `SELECT count(*) FROM t` again
- **THEN** session B first gets `0`, then `2`

#### Scenario: Empty transactions
- **WHEN** `BEGIN`, `COMMIT`, `BEGIN`, `ROLLBACK` and `SELECT 1` are executed
- **THEN** each succeeds and the select returns `(1)`

#### Scenario: A failed log write rolls back
- **WHEN** with a data directory, `CREATE TABLE t (a INTEGER)`, `BEGIN` and `INSERT INTO t VALUES (1)` are executed, the next log write is made to fail, and `COMMIT`, `SELECT count(*) FROM t` and `COMMIT` are executed
- **THEN** the first `COMMIT` fails with category `io`, the count is `0`, and the second `COMMIT` fails with category `execution` and a message containing `no transaction`

### Requirement: Snapshot isolation
A transaction SHALL read every table, view and schema as it was when the
transaction began (its snapshot), together with its own changes: rows it
inserted, and objects it created, replaced or dropped. Changes that other
sessions commit after the transaction began SHALL NOT be visible to it,
including tables, views and schemas they create or drop. A statement
outside a transaction reads as of its own start. Parquet and other files
named in a query are not part of the snapshot: they are read when the
statement runs.

#### Scenario: Own inserts are visible
- **WHEN** `CREATE TABLE t (a INTEGER)`, `BEGIN`, `INSERT INTO t VALUES (1), (2)` and `SELECT count(*) FROM t` are executed
- **THEN** the select returns `2`

#### Scenario: Later commits of others are invisible
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)` and `BEGIN`; session B executes `INSERT INTO t VALUES (4), (5)`; session A executes `SELECT count(*) FROM t`, `COMMIT` and `SELECT count(*) FROM t`
- **THEN** session A gets `3`, then `5`

#### Scenario: Tables created by others after BEGIN are invisible
- **WHEN** session A executes `BEGIN`; session B executes `CREATE TABLE late (a INTEGER)`; session A executes `SELECT * FROM late`, `ROLLBACK` and `SELECT count(*) FROM late`
- **THEN** the first select fails with category `binding` and a message containing `late`; the second returns `0`

#### Scenario: Tables dropped by others stay readable
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `BEGIN`; session B executes `DROP TABLE t`; session A executes `SELECT a FROM t`
- **THEN** session A gets the row `(1)`

#### Scenario: The snapshot is taken at BEGIN
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)` and `BEGIN`; session B executes `INSERT INTO t VALUES (1)`; session A executes `SELECT count(*) FROM t`
- **THEN** session A gets `0`

### Requirement: Inserts and keys under concurrency
Inserts SHALL NOT conflict with each other: transactions that insert into
the same table SHALL all commit, and every row SHALL be kept. A key
(`PRIMARY KEY` or `UNIQUE`) SHALL be checked against the rows committed
when the `INSERT` runs and against the transaction's own rows, and again
at `COMMIT` against the rows other transactions committed in between. A
value committed by another transaction before the `INSERT` SHALL fail the
`INSERT` with category `constraint`. A value that another transaction
inserted but had not committed SHALL fail this transaction's `COMMIT`
with category `constraint` if that transaction commits first, with a
message containing `duplicate key` and the key's columns; the transaction
SHALL then be rolled back completely. Rows of another transaction that
are not yet committed SHALL never fail an `INSERT`.

#### Scenario: Concurrent inserts into one table
- **WHEN** session A executes `CREATE TABLE t (id INTEGER PRIMARY KEY)` and `BEGIN`; session B executes `BEGIN`; session A executes `INSERT INTO t VALUES (1)`; session B executes `INSERT INTO t VALUES (2)`; session A executes `COMMIT`; session B executes `COMMIT`; then `SELECT id FROM t ORDER BY id` is executed
- **THEN** both commits succeed and the rows are `1` and `2`

#### Scenario: Same key in two open transactions
- **WHEN** session A executes `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)` and `BEGIN`; session B executes `BEGIN`; session A executes `INSERT INTO t VALUES (3, 'a')`; session B executes `INSERT INTO t VALUES (4, 'x')` and `INSERT INTO t VALUES (3, 'b')`; session A executes `COMMIT`; session B executes `COMMIT`, then `COMMIT` again; then `SELECT id, v FROM t ORDER BY id` is executed
- **THEN** session B's inserts succeed; its first `COMMIT` fails with category `constraint` and a message containing `duplicate key` and `id`; its second `COMMIT` fails with category `execution` (no transaction is open); and the rows are `(3, 'a')` only

#### Scenario: Key committed before the insert
- **WHEN** session A executes `CREATE TABLE t (id INTEGER UNIQUE)` and `BEGIN`; session B executes `INSERT INTO t VALUES (7)`; session A executes `INSERT INTO t VALUES (7)`
- **THEN** session A's insert fails with category `constraint` and a message containing `id`, and session A's transaction stays open

#### Scenario: Own duplicate within a transaction
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `BEGIN`, `INSERT INTO t VALUES (1)` and `INSERT INTO t VALUES (1)` are executed
- **THEN** the second insert fails with category `constraint`

#### Scenario: A rolled-back key is free again
- **WHEN** session A executes `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `BEGIN`, `INSERT INTO t VALUES (1)` and `ROLLBACK`; session B executes `INSERT INTO t VALUES (1)` and `SELECT count(*) FROM t`
- **THEN** session B's insert succeeds and the count is `1`

#### Scenario: NULL keys never clash
- **WHEN** session A executes `CREATE TABLE t (u INTEGER UNIQUE)` and `BEGIN`; session B executes `BEGIN`; both insert `(NULL)`; session A executes `COMMIT`; session B executes `COMMIT`; then `SELECT count(*) FROM t` is executed
- **THEN** both commits succeed and the count is `2`

### Requirement: Transactional DDL
DDL inside a transaction SHALL be part of it: `CREATE TABLE` (also `...
AS` and `OR REPLACE`), `DROP TABLE`, `CREATE VIEW`, `DROP VIEW`, `CREATE
SCHEMA` and `DROP SCHEMA`; other sessions SHALL see their effect only after
`COMMIT`, and `ROLLBACK` SHALL undo them, restoring dropped or replaced
tables with all their rows. Name checks (`already exists`, `does not
exist`, a non-empty schema) SHALL use the transaction's own view of the
catalog.

#### Scenario: ROLLBACK undoes CREATE
- **WHEN** `BEGIN`, `CREATE SCHEMA s`, `CREATE TABLE s.x (i INTEGER)`, `CREATE VIEW v AS SELECT 1 AS one`, `INSERT INTO s.x VALUES (1)`, `SELECT i FROM s.x`, `ROLLBACK`, then `SELECT * FROM s.x` and `SELECT * FROM v` are executed
- **THEN** the select inside the transaction returns `(1)`; after `ROLLBACK` both selects fail with category `binding`, the first with a message containing `s`, the second containing `v`

#### Scenario: ROLLBACK undoes DROP and REPLACE
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CREATE TABLE u (b INTEGER)`, `BEGIN`, `DROP TABLE t`, `CREATE OR REPLACE TABLE u AS SELECT 'x' AS c`, `ROLLBACK`, `SELECT a FROM t` and `SELECT * FROM u` are executed
- **THEN** the first select returns `(1)`; the second returns column `b` and no rows

#### Scenario: Uncommitted DDL is invisible to others
- **WHEN** session A executes `BEGIN` and `CREATE TABLE fresh (a INTEGER)`; session B executes `SELECT * FROM fresh`; session A executes `COMMIT`; session B executes `SELECT count(*) FROM fresh`
- **THEN** session B's first select fails with category `binding` and a message containing `fresh`; the second returns `0`

#### Scenario: Name checks see the transaction's own catalog
- **WHEN** `BEGIN`, `CREATE TABLE t (a INTEGER)`, `CREATE TABLE t (b INTEGER)`, `DROP TABLE t`, `CREATE TABLE t (c INTEGER)`, `CREATE SCHEMA s`, `CREATE TABLE s.y (i INTEGER)`, `DROP SCHEMA s`, `COMMIT` and `SELECT * FROM t` are executed
- **THEN** the second `CREATE TABLE` fails with category `binding` and a message containing `already exists`; `DROP SCHEMA s` fails with category `binding` (the schema is not empty); the rest succeed and the select returns column `c` and no rows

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

### Requirement: Failed statements in a transaction
A statement that fails inside a transaction SHALL undo only its own
effects; the transaction SHALL stay open, and its earlier changes SHALL be
kept and committed by a later `COMMIT` (decided 2026-12-06, as SQLite,
Oracle, MySQL and SQL Server; PostgreSQL and DuckDB abort the whole
transaction). A `COMMIT` that fails (category `constraint` or `conflict`)
SHALL roll back the whole transaction.

#### Scenario: Earlier changes survive a failed statement
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `INSERT INTO t VALUES (2), (1)`, `SELECT 1 / 0`, `CREATE TABLE t (b INTEGER)`, `INSERT INTO t VALUES (3)`, `COMMIT` and `SELECT id FROM t ORDER BY id` are executed
- **THEN** the second insert fails with category `constraint`, the division with `execution`, the create with `binding`; the commit succeeds and the rows are `1` and `3`

#### Scenario: Failed CREATE TABLE AS inside a transaction
- **WHEN** `BEGIN`, `CREATE TABLE a (i INTEGER)`, `CREATE TABLE b AS SELECT 1 / 0 AS x`, `COMMIT`, `SELECT count(*) FROM a` and `SELECT * FROM b` are executed
- **THEN** the second create fails with category `execution`; the count is `0`; the last select fails with category `binding`

### Requirement: Transaction state errors
`BEGIN` or `START TRANSACTION` while a transaction is open SHALL fail with
category `execution` and a message containing `already`; the open
transaction SHALL stay open with its changes. `COMMIT`, `END`, `ROLLBACK`
or `ABORT` while no transaction is open SHALL fail with category
`execution` and a message containing `no transaction` (decided 2026-12-06,
as DuckDB and SQLite; PostgreSQL warns and succeeds).

#### Scenario: BEGIN twice
- **WHEN** `CREATE TABLE t (a INTEGER)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `BEGIN`, `COMMIT` and `SELECT count(*) FROM t` are executed
- **THEN** the second `BEGIN` fails with category `execution` and a message containing `already`; the commit succeeds and the count is `1`

#### Scenario: COMMIT and ROLLBACK without a transaction
- **WHEN** `COMMIT`, `END`, `ROLLBACK` and `ABORT` are executed in a new session
- **THEN** each fails with category `execution` and a message containing `no transaction`

### Requirement: Session end rolls back
When a session ends with a transaction open, the transaction SHALL be
rolled back. In the CLI, a session ends when a `-c` script or standard
input has been run, and when the interactive shell exits.

#### Scenario: Ending a session discards its transaction
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN` and `INSERT INTO t VALUES (1)` and ends; session B of the same database executes `SELECT count(*) FROM t`
- **THEN** session B gets `0`

#### Scenario: A CLI script without COMMIT
- **WHEN** `scratchdb -c "BEGIN; CREATE TABLE t (a INTEGER); SELECT 1 AS one"` is run
- **THEN** it exits with status 0 and prints the result `one` / `1`

### Requirement: Transaction options are rejected
The system SHALL reject transaction options (`ISOLATION LEVEL ...`, `READ ONLY`, `READ WRITE`,
`[NOT] DEFERRABLE`) after `BEGIN` or `START TRANSACTION`, and the savepoint
statements `SAVEPOINT`, `RELEASE [SAVEPOINT]` and `ROLLBACK TO
[SAVEPOINT]`: they SHALL fail with category `binding` and a message containing
`transaction`, and SHALL leave the session's transaction state unchanged.
Every transaction runs with snapshot isolation.

#### Scenario: Options and savepoints
- **WHEN** `BEGIN ISOLATION LEVEL SERIALIZABLE`, `START TRANSACTION READ ONLY`, `SAVEPOINT s`, `RELEASE SAVEPOINT s`, `ROLLBACK TO SAVEPOINT s` and `COMMIT` are executed in a new session
- **THEN** the first five fail with category `binding` and a message containing `transaction`; `COMMIT` fails with category `execution` (no transaction was opened)

### Requirement: Settings and extensions are not transactional
`SET`, `RESET` and `LOAD` inside a transaction SHALL take effect at once
and SHALL NOT be undone by `ROLLBACK`, as in DuckDB; PostgreSQL rolls back
`SET`. Settings are per session and extensions per process, so neither
belongs to the data a transaction changes.

#### Scenario: SET survives ROLLBACK
- **WHEN** `SET TimeZone = 'UTC'`, `BEGIN`, `SET TimeZone = 'Asia/Tokyo'`, `ROLLBACK` and `SHOW TimeZone` are executed
- **THEN** the value is `Asia/Tokyo`

### Requirement: Sessions on several threads
Sessions of one database SHALL be usable from different threads at the
same time. Their statements SHALL behave as if run one after another in
some order, and every committed change SHALL be kept.

#### Scenario: Concurrent transactions lose nothing
- **WHEN** a table `t (id INTEGER PRIMARY KEY, n INTEGER)` exists and 8 sessions on 8 threads each run 50 transactions of `BEGIN`, two inserts of fresh ids, and `COMMIT`
- **THEN** every statement succeeds and `SELECT count(*), count(DISTINCT id) FROM t` returns `(800, 800)`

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

### Requirement: Upserts under concurrency
An `INSERT ... ON CONFLICT` (or `INSERT OR IGNORE`/`OR REPLACE`) SHALL
decide conflicts against the rows its transaction reads, plus rows other
transactions committed before the statement ran where a plain `INSERT`
would see them (the committed keys). An upsert that updated rows SHALL
count as an `UPDATE` of its table for conflicts between transactions; one
that only inserted rows SHALL count as an `INSERT`. A key that another
transaction committed after the upsert ran and that the upsert inserted
too SHALL make the later `COMMIT` fail with category `constraint`, as for
plain inserts (PostgreSQL would wait for the other transaction and then
update or skip; scratchdb does not wait).

#### Scenario: Two transactions upsert one table
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)` and `INSERT INTO t VALUES (1, 'a')` are executed; sessions A and B each execute `BEGIN`; A executes `INSERT INTO t VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = excluded.v` and B `INSERT INTO t VALUES (1, 'y') ON CONFLICT (id) DO UPDATE SET v = excluded.v`; A executes `COMMIT`, then B executes `COMMIT`; and `SELECT v FROM t` is executed
- **THEN** A's commit succeeds, B's fails with category `conflict`, and the select returns `x`

#### Scenario: An upsert that only inserts combines with others
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)` is executed; sessions A and B each execute `BEGIN`; A executes `INSERT INTO t VALUES (1, 'a') ON CONFLICT DO NOTHING` and B `INSERT INTO t VALUES (2, 'b') ON CONFLICT (id) DO UPDATE SET v = excluded.v`; both execute `COMMIT`; and `SELECT id FROM t ORDER BY id` is executed
- **THEN** both commits succeed and the rows are `1`, `2`

#### Scenario: The same new key in two transactions
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` is executed; sessions A and B each execute `BEGIN`; A executes `INSERT INTO t VALUES (7) ON CONFLICT DO NOTHING` and B `INSERT INTO t VALUES (7) ON CONFLICT DO NOTHING`; A executes `COMMIT`, then B executes `COMMIT`
- **THEN** A's commit succeeds and B's fails with category `constraint`

#### Scenario: Skipping a key committed meanwhile
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)` is executed; session A executes `BEGIN` and `SELECT count(*) FROM t`; session B executes `INSERT INTO t VALUES (7)`; A executes `INSERT INTO t VALUES (7), (8) ON CONFLICT DO NOTHING` and `COMMIT`; and `SELECT id FROM t ORDER BY id` is executed
- **THEN** A's upsert returns `count = 1`, its commit succeeds, and the rows are `7`, `8`

### Requirement: Merges under concurrency
A `MERGE` that updated or deleted rows SHALL count as an `UPDATE` of its
target for conflicts between transactions; one that only inserted rows
SHALL count as an `INSERT`. It SHALL read the target and the source as of
its transaction's snapshot.

#### Scenario: Two transactions merge into one table
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)` and `INSERT INTO t VALUES (1, 'a')` are executed; sessions A and B each execute `BEGIN`; A executes `MERGE INTO t USING (VALUES (1)) AS s(id) ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = 'x'` and B `MERGE INTO t USING (VALUES (1)) AS s(id) ON t.id = s.id WHEN MATCHED THEN DELETE`; A executes `COMMIT`, then B executes `COMMIT`; and `SELECT id, v FROM t` is executed
- **THEN** A's commit succeeds, B's fails with category `conflict`, and the select returns `(1, 'x')`

#### Scenario: A merge that only inserts combines with others
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)` and `INSERT INTO t VALUES (1, 'a')` are executed; sessions A and B each execute `BEGIN`; A executes `MERGE INTO t USING (VALUES (2)) AS s(id) ON t.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, 'new')` and B `UPDATE t SET v = 'b'`; both execute `COMMIT`; and `SELECT id, v FROM t ORDER BY id` is executed
- **THEN** both commits succeed and the rows are `(1, 'b')`, `(2, 'new')`

### Requirement: Conflicts of ALTER TABLE
`ALTER TABLE` SHALL be transactional DDL: inside a transaction its change
is seen by that transaction only, and `ROLLBACK` undoes it. A transaction
that altered a table SHALL fail at `COMMIT` with category `conflict`
(message containing the table's name and `concurrent`) when another
transaction committed any change of that table after it began (rows
inserted, deleted or updated, the table altered, replaced or dropped);
and a transaction that changed a table SHALL fail likewise when another
transaction altered it meanwhile (decided 2026-12-22: the first to commit
wins; PostgreSQL makes the second writer wait for a lock, from
documentation). A renamed table's new name SHALL count as created: a
concurrent creation of that name conflicts.

#### Scenario: Insert while another transaction alters
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN` and `ALTER TABLE t ADD COLUMN b INTEGER`; session B executes `INSERT INTO t VALUES (1)`; session A executes `COMMIT`; then `SELECT * FROM t` is executed
- **THEN** A's `COMMIT` fails with category `conflict` and a message containing `t` and `concurrent`, and the select returns the column `a` and the row `(1)`

#### Scenario: Alter while another transaction inserts
- **WHEN** session A executes `CREATE TABLE t (a INTEGER)`, `BEGIN` and `INSERT INTO t VALUES (1)`; session B executes `ALTER TABLE t RENAME COLUMN a TO x`; session A executes `COMMIT`; then `SELECT * FROM t` is executed
- **THEN** A's `COMMIT` fails with category `conflict`, and the select returns the column `x` and no rows

