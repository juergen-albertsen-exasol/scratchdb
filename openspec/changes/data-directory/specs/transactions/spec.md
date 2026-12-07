## MODIFIED Requirements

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
