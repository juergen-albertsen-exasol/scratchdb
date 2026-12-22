## ADDED Requirements

### Requirement: Cancelling statements
A statement SHALL be stoppable while it runs. Execution SHALL check for a
cancellation at least once per batch of every query level (also each
level of a subquery, a CTE and a parallel region's threads), before each
batch reaches the statement's result or its writing sink, before each
run of a recursive CTE's recursive part, and while a query whose results
are streamed waits for its consumer to take them. A cancelled statement
SHALL fail with category `cancelled` and a message that says why: the
statement timeout (`sql-admin`, "Statement timeout setting") gives a
message containing `statement timeout` and the timeout as `SHOW` shows
it. Work that passes no batches (one sort or window computation of rows
in memory, the key checks and index rebuilds of a write) SHALL end
before the next check, so a cancellation takes effect after it.

A cancelled statement SHALL be undone like any failed statement: it
returns no partial result, changes nothing, and inside a transaction
(`BEGIN`) the transaction stays open with the changes of its earlier
statements (capability `transactions`). Once a statement's commit has
begun, it SHALL NOT be stopped. The session SHALL stay usable: its next
statement runs as usual.

PostgreSQL stops a statement at its next interrupt check (SQLSTATE
57014) and aborts the whole transaction, as on any error; scratchdb
keeps the transaction open, as on any failed statement (from
documentation).

#### Scenario: A query stopped by the timeout
- **WHEN** `SET statement_timeout = '50ms'`, `SELECT count(*) FROM range(10000000000)` and `SELECT 1 AS a` are executed
- **THEN** the query fails with category `cancelled` and a message containing `statement timeout` and `50ms`, and `SELECT 1 AS a` returns the single row `1`

#### Scenario: A recursive CTE without end
- **WHEN** `SET statement_timeout = '50ms'` and `WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT count(*) FROM r` are executed
- **THEN** the query fails with category `cancelled`, not with the recursion limit's `execution` error

#### Scenario: Parallel threads stop too
- **WHEN** `SET threads = 4`, `CREATE TABLE big AS SELECT range AS x FROM range(1000000)`, `SET statement_timeout = '50ms'` and `SELECT count(*) FROM big a, big b WHERE a.x + b.x < 0` are executed
- **THEN** the query fails with category `cancelled`

#### Scenario: A write stopped by the timeout changes nothing
- **WHEN** `CREATE TABLE t (a BIGINT)`, `SET statement_timeout = '50ms'`, `INSERT INTO t SELECT range FROM range(10000000000)`, `RESET statement_timeout` and `SELECT count(*) FROM t` are executed
- **THEN** the insert fails with category `cancelled` and the count is 0

#### Scenario: The transaction stays open
- **WHEN** `CREATE TABLE t (a BIGINT)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `SET statement_timeout = '50ms'`, `INSERT INTO t SELECT range FROM range(10000000000)`, `RESET statement_timeout`, `INSERT INTO t VALUES (2)`, `COMMIT` and `SELECT a FROM t ORDER BY a` are executed
- **THEN** the second insert fails with category `cancelled`, the others succeed, and the rows are `1` and `2`

#### Scenario: Waiting for the lock counts
- **WHEN** session B sets `statement_timeout` to `'50ms'` and executes `SELECT 1` while another holder keeps the database lock for 300 milliseconds
- **THEN** B's statement fails with category `cancelled` once it gets the lock

## MODIFIED Requirements

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `conflict`,
`permission`, `cancelled`, `resources`, `internal`, and a message, and MAY carry a hint that says how to avoid the
error. Messages that concern a named object (table, column, function, type)
SHALL contain that name. A failed statement SHALL NOT
return a partial result. Running out of memory, and reaching the memory limit (capability
`memory-management`), SHALL fail with category `resources`; a defect in scratchdb itself SHALL be reported with category
`internal` rather than ending the process where it can be caught. A
transaction that cannot commit because of a concurrent transaction's change
SHALL fail with category `conflict` (capability `transactions`), which means
that retrying the transaction may succeed. A statement that needs a
privilege, ownership or the admin attribute the session's user lacks
SHALL fail with category `permission` (capability `privileges`). A
statement stopped while it runs (see "Cancelling statements") SHALL
fail with category `cancelled`.

#### Scenario: Syntax error
- **WHEN** the statement `SELEC 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unterminated string
- **WHEN** the statement `SELECT 'abc` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown column
- **WHEN** the query `SELECT foo` is executed
- **THEN** an error with category `binding` is returned and its message contains `foo`

#### Scenario: Unknown table
- **WHEN** the query `SELECT * FROM missing_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `missing_table`

#### Scenario: No partial result
- **WHEN** `SELECT 10 / x AS q FROM (VALUES (5), (0), (2)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and no rows are returned

#### Scenario: Constraint violation
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL)` and `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint` and a message containing `id`

#### Scenario: Conflict
- **WHEN** session A executes `BEGIN` and `CREATE TABLE c (a INTEGER)`, session B executes `CREATE TABLE c (b INTEGER)`, and session A executes `COMMIT`
- **THEN** the commit fails with category `conflict` and a message containing `c`

#### Scenario: Memory limit exceeded
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Permission
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `CREATE TABLE t (a INTEGER)`, and a session signed in as `alice` executes `SELECT * FROM t`
- **THEN** it fails with category `permission` and a message containing `t`

#### Scenario: Cancelled
- **WHEN** `SET statement_timeout = '50ms'` and `SELECT count(*) FROM range(10000000000)` are executed
- **THEN** the query fails with category `cancelled` and a message containing `statement timeout`

