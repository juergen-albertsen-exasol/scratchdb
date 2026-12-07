## ADDED Requirements

### Requirement: Merge rows
The system SHALL accept `MERGE INTO <table> [[AS] <alias>] USING
<source> [[AS] <alias>] ON <condition> <when clause> [<when clause> ...]`
and return one row with a single `BIGINT` column `count` holding the
number of rows inserted, updated and deleted. `<source>` SHALL be a table,
view, Parquet path, table function, `VALUES` list or subquery (no join
tree). Each when clause is one of:
- `WHEN MATCHED [AND <condition>] THEN {UPDATE SET <column> = {<expr> |
  DEFAULT}, ... | DELETE | DO NOTHING}`;
- `WHEN NOT MATCHED [BY TARGET] [AND <condition>] THEN {INSERT
  [(<columns>)] VALUES (<expr or DEFAULT>, ...) | INSERT DEFAULT VALUES |
  DO NOTHING}`;
- `WHEN NOT MATCHED BY SOURCE [AND <condition>] THEN {UPDATE SET ... |
  DELETE | DO NOTHING}`.

A target row and a source row for which the `ON` condition is true are
matched; a source row matched by no target row is not matched (by
target); a target row matched by no source row is not matched by source.
For each such row the first when clause of its kind whose condition is
true SHALL apply; with none, nothing happens to it. `UPDATE` SHALL work as
in `UPDATE` (expressions see the target row and, for matched rows, the
source row); `DELETE` SHALL remove the target row; `INSERT` SHALL insert a
row as `INSERT` does (values converted, omitted columns their defaults),
its expressions seeing the source row. In `NOT MATCHED BY SOURCE` clauses
the source's columns are NULL, in `NOT MATCHED` clauses the target's.

A target row that more than one source row would update or delete SHALL
make the statement fail with category `execution` and a message
containing `second time`, changing nothing (PostgreSQL; DuckDB picks one
source row). Keys and `NOT NULL` SHALL be checked on the statement's
result (category `constraint`). The remaining rows SHALL keep their order;
inserted rows SHALL follow them.

The following SHALL fail: a target that is a view or does not exist
(category `binding`); `INSERT` in a `MATCHED` or `BY SOURCE` clause and
`UPDATE` or `DELETE` in a `NOT MATCHED [BY TARGET]` clause (category
`syntax`); a join tree as the source (category `syntax`); a `MERGE` without
when clauses (category `syntax`); a condition that is not `BOOLEAN`
(category `type`); aggregates and window functions in conditions and
values (category `binding`); `SET` and `INSERT` column errors as in
`UPDATE` and `INSERT` (category `binding`).

#### Scenario: Update, delete and insert in one statement
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c')`, `CREATE TABLE s (id INTEGER, v VARCHAR)`, `INSERT INTO s VALUES (2, 'B'), (3, NULL), (4, 'D')`, `MERGE INTO t USING s ON t.id = s.id WHEN MATCHED AND s.v IS NULL THEN DELETE WHEN MATCHED THEN UPDATE SET v = s.v WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.v)` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the merge returns `count = 3` and the rows are `(1, 'a')`, `(2, 'B')`, `(4, 'D')`

#### Scenario: Rows the source no longer has
- **WHEN** the tables of the previous scenario are created and filled again, `MERGE INTO t USING s ON t.id = s.id WHEN MATCHED AND s.v IS NULL THEN DELETE WHEN MATCHED THEN UPDATE SET v = s.v WHEN NOT MATCHED BY TARGET THEN INSERT VALUES (s.id, s.v) WHEN NOT MATCHED BY SOURCE THEN UPDATE SET v = 'gone'` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the merge returns `count = 4` and the rows are `(1, 'gone')`, `(2, 'B')`, `(4, 'D')`

#### Scenario: The first fitting clause, or none
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `MERGE INTO t AS x USING (VALUES (1, 'p'), (2, 'q'), (5, 'r')) AS src(id, v) ON x.id = src.id WHEN MATCHED AND x.v = 'a' THEN DO NOTHING WHEN MATCHED THEN UPDATE SET v = x.v || src.v WHEN NOT MATCHED AND src.id > 10 THEN INSERT VALUES (src.id, src.v)` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the merge returns `count = 1` and the rows are `(1, 'a')`, `(2, 'bq')`

#### Scenario: Inserts with columns, defaults and DEFAULT VALUES
- **WHEN** `CREATE TABLE k (id INTEGER, v VARCHAR DEFAULT 'd')`, `INSERT INTO k VALUES (1, 'a')`, `MERGE INTO k USING (VALUES (2), (3)) AS s(id) ON k.id = s.id WHEN NOT MATCHED AND s.id = 2 THEN INSERT (id) VALUES (s.id) WHEN NOT MATCHED THEN INSERT DEFAULT VALUES` and `SELECT id, v FROM k ORDER BY id NULLS LAST` are executed
- **THEN** the merge returns `count = 2` and the rows are `(1, 'a')`, `(2, 'd')`, `(NULL, 'd')`

#### Scenario: A target row matched twice
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a')`, `MERGE INTO t USING (VALUES (1, 'x'), (1, 'y')) AS s(id, v) ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = s.v`, `MERGE INTO t USING (VALUES (1, 'x'), (1, 'y')) AS s(id, v) ON t.id = s.id WHEN MATCHED THEN DO NOTHING` and `SELECT v FROM t` are executed
- **THEN** the first merge fails with category `execution` and a message containing `second time`, the second returns `count = 0`, and the select returns `a`

#### Scenario: Keys checked on the result
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `MERGE INTO t USING (VALUES (1, 2), (2, 1)) AS s(old, new) ON t.id = s.old WHEN MATCHED THEN UPDATE SET id = s.new`, `MERGE INTO t USING (VALUES (7), (7)) AS s(id) ON t.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, 'n')` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the first merge returns `count = 2`; the second fails with category `constraint`; and the rows are `(1, 'b')`, `(2, 'a')`

#### Scenario: Merges over many rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)`, `INSERT INTO t SELECT i, 0 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)`, `MERGE INTO t USING (SELECT i * 2 AS id, 1 AS n FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)) AS s ON t.id = s.id WHEN MATCHED THEN UPDATE SET n = t.n + s.n + 10 WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.n) WHEN NOT MATCHED BY SOURCE THEN DELETE` and `SELECT count(*), sum(n), min(id), max(id) FROM t` are executed
- **THEN** the merge returns `count = 7500` and the result is `(5000, 30000, 2, 10000)`

#### Scenario: Wrong merges
- **WHEN** `CREATE TABLE t (id INTEGER, v VARCHAR)`, `CREATE VIEW w AS SELECT 1 AS id`, and then `MERGE INTO w USING t ON w.id = t.id WHEN MATCHED THEN DELETE`, `MERGE INTO t USING t AS s ON t.id = s.id WHEN MATCHED THEN INSERT VALUES (1, 'x')`, `MERGE INTO t USING t AS s ON t.id = s.id WHEN NOT MATCHED THEN DELETE`, `MERGE INTO t USING t AS s ON t.id = s.id`, `MERGE INTO t USING t AS s ON t.id WHEN MATCHED THEN DELETE` and `MERGE INTO t USING t AS s ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = v` are executed
- **THEN** the first fails with category `binding` and a message containing `view`; the second, third and fourth with category `syntax`; the fifth with category `type`; and the sixth with category `binding` and a message containing `ambiguous`
