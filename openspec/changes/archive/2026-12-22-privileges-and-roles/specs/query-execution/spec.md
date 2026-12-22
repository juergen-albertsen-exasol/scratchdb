## MODIFIED Requirements

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `conflict`,
`permission`, `resources`, `internal`, and a message, and MAY carry a hint that says how to avoid the
error. Messages that concern a named object (table, column, function, type)
SHALL contain that name. A failed statement SHALL NOT
return a partial result. Running out of memory, and reaching the memory limit (capability
`memory-management`), SHALL fail with category `resources`; a defect in scratchdb itself SHALL be reported with category
`internal` rather than ending the process where it can be caught. A
transaction that cannot commit because of a concurrent transaction's change
SHALL fail with category `conflict` (capability `transactions`), which means
that retrying the transaction may succeed. A statement that needs a
privilege, ownership or the admin attribute the session's user lacks
SHALL fail with category `permission` (capability `privileges`).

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
