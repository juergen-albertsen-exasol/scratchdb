## ADDED Requirements

### Requirement: Views under ALTER TABLE
Views SHALL keep working when a table they read is altered (decided
2026-12-22; SQLite rewrites views on `RENAME COLUMN`, tested, and
PostgreSQL's views follow renames and keep their column names, from
documentation; DuckDB's views fail at their next use, tested):

- When `ALTER TABLE` renames a column or the table, every view of the
  table's catalog SHALL be changed so that it reads the renamed column or
  table, and its output columns SHALL keep their names: a column the
  view's select list names without an alias keeps its old name as the
  output name. `SHOW CREATE VIEW` shows the changed text.
- When an `ALTER TABLE` would make a view of the table's catalog fail
  that worked before it (a dropped column it reads, a type its query
  cannot take), the statement SHALL fail with category `binding`, a
  message containing the view's name, and a hint containing `drop`, and
  SHALL change nothing (as PostgreSQL and SQLite, tested for SQLite).
- `*` in a view SHALL expand to the table's columns at each use, as
  before: an added column appears in it, a dropped one disappears
  (decided 2026-12-22, as DuckDB, tested; PostgreSQL expands `*` once
  at `CREATE VIEW`).

Views in other catalogs SHALL NOT be checked or changed; they fail at their
next use, as after `DROP TABLE`.

#### Scenario: A renamed column
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `INSERT INTO t VALUES (1, 2)`, `CREATE VIEW v AS SELECT b, t.b + 1 AS c FROM t WHERE b > 0`, `ALTER TABLE t RENAME COLUMN b TO x` and `SELECT * FROM v` are executed
- **THEN** the select returns the columns `b`, `c` and the row `(2, 3)`

#### Scenario: A renamed table
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (5)`, `CREATE VIEW v AS SELECT t.a FROM t`, `ALTER TABLE t RENAME TO u` and `SELECT a FROM v` are executed
- **THEN** the select returns `(5)`

#### Scenario: A dropped column a view reads
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `CREATE VIEW v AS SELECT a, b FROM t`, `ALTER TABLE t DROP COLUMN b` and `SELECT * FROM t` are executed
- **THEN** the alter fails with category `binding`, a message containing `v` and a hint containing `drop`, and the select returns the columns `a`, `b`

#### Scenario: A star view and an unrelated drop
- **WHEN** `CREATE TABLE t (a INTEGER, b INTEGER)`, `CREATE VIEW v AS SELECT * FROM t`, `ALTER TABLE t DROP COLUMN b`, `ALTER TABLE t ADD COLUMN c INTEGER` and `SELECT * FROM v` are executed
- **THEN** both alters succeed and the select returns the columns `a`, `c`

#### Scenario: A type the view cannot take
- **WHEN** `CREATE TABLE t (a VARCHAR)`, `CREATE VIEW v AS SELECT upper(a) AS u FROM t`, `ALTER TABLE t ALTER a TYPE INTEGER USING length(a)` is executed
- **THEN** the alter fails with category `binding` and a message containing `v`

#### Scenario: A view that was broken already
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE TABLE w (x INTEGER)`, `CREATE VIEW broken AS SELECT x FROM w`, `DROP TABLE w`, `ALTER TABLE t ADD COLUMN b INTEGER` are executed
- **THEN** the alter succeeds
