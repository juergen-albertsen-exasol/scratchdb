## ADDED Requirements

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
