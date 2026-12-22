## ADDED Requirements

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
