## ADDED Requirements

### Requirement: Transaction statements
The system SHALL accept the statements `BEGIN`, `BEGIN TRANSACTION`, `BEGIN WORK`, `START
TRANSACTION`, `COMMIT`, `COMMIT TRANSACTION`, `COMMIT WORK`, `END`,
`ROLLBACK`, `ROLLBACK TRANSACTION` and `ROLLBACK WORK` on every interface,
returning no result columns. scratchdb has no multi-statement
transactions: every statement takes effect when it completes, whether or not a
`BEGIN` preceded it, and `ROLLBACK` SHALL NOT undo anything. This deviates from
PostgreSQL and exists so that Postgres drivers, which send these statements by
default, work. Transaction options (isolation level, `READ ONLY`, savepoints,
`ROLLBACK TO SAVEPOINT`) SHALL fail with category `binding` and a message
containing `transaction`.

#### Scenario: Statements are accepted
- **WHEN** `BEGIN`, `COMMIT`, `START TRANSACTION`, `END`, `BEGIN WORK`, `ROLLBACK` are executed one by one
- **THEN** each succeeds and returns no result columns

#### Scenario: ROLLBACK undoes nothing
- **WHEN** `CREATE TABLE tx (id INTEGER)`, `BEGIN`, `INSERT INTO tx VALUES (1)`, `ROLLBACK` and `SELECT count(*) AS n FROM tx` are executed
- **THEN** the result is the single row `1`

#### Scenario: Transaction options are rejected
- **WHEN** `BEGIN ISOLATION LEVEL SERIALIZABLE` is executed, then `SAVEPOINT s`
- **THEN** both fail with category `binding` and a message containing `transaction`
