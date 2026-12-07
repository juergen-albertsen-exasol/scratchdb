## ADDED Requirements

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
