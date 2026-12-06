## MODIFIED Requirements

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
