## ADDED Requirements

### Requirement: Insert or skip on conflict
The system SHALL accept `INSERT INTO <table> [AS <alias>] [(<columns>)]
<source> ON CONFLICT [(<column>, ...)] DO NOTHING`, where `<source>` is
`VALUES`, a query or `DEFAULT VALUES` as in a plain `INSERT`. A row whose
values for a key's columns equal those of a row of the table, or of a row
inserted earlier by the same statement, SHALL be skipped; a key with a
NULL value SHALL never conflict. With a conflict target, only the key whose
columns are exactly the listed ones (in any order) SHALL decide; a
conflict on any other key SHALL fail as in a plain `INSERT` (category
`constraint`). Without a target, every key of the table SHALL decide. The
statement SHALL return `count`, the number of rows inserted.

A conflict target that names no key's columns SHALL fail with category
`binding` and a message containing `ON CONFLICT` and the column names; a
column that does not exist SHALL fail with category `binding`. The
target's checks SHALL apply to tables without keys too: `ON CONFLICT DO
NOTHING` on a table without keys SHALL insert every row.

#### Scenario: Skip rows whose key exists
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `INSERT INTO t VALUES (2, 'x'), (3, 'c') ON CONFLICT DO NOTHING` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 1` and the rows are `(1, 'a')`, `(2, 'b')`, `(3, 'c')`

#### Scenario: Repeated keys among the new rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'x'), (1, 'y'), (2, 'z') ON CONFLICT (id) DO NOTHING` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 2` and the rows are `(1, 'x')`, `(2, 'z')`

#### Scenario: Any key, or the target's key only
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a')`, `INSERT INTO t VALUES (2, 'a') ON CONFLICT DO NOTHING`, `INSERT INTO t VALUES (2, 'a') ON CONFLICT (id) DO NOTHING` and `SELECT count(*) FROM t` are executed
- **THEN** the first upsert returns `count = 0`, the second fails with category `constraint` and a message containing `code`, and the count is `1`

#### Scenario: NULL keys never conflict
- **WHEN** `CREATE TABLE t (id INTEGER, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, NULL)`, `INSERT INTO t VALUES (2, NULL), (3, NULL) ON CONFLICT DO NOTHING` and `SELECT count(*) FROM t` are executed
- **THEN** the upsert returns `count = 2` and the count is `3`

#### Scenario: A target that is no key
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT (v) DO NOTHING` and `INSERT INTO t VALUES (1, 'a') ON CONFLICT (nope) DO NOTHING` are executed
- **THEN** the first fails with category `binding` and a message containing `ON CONFLICT` and `v`, and the second with category `binding` and a message containing `nope`

#### Scenario: A query as the source, over many segments
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY)`, `INSERT INTO t SELECT i * 2 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 3000) SELECT i FROM r)`, `INSERT INTO t SELECT i FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 6000) SELECT i FROM r) ON CONFLICT DO NOTHING` and `SELECT count(*), sum(id) FROM t` are executed
- **THEN** the upsert returns `count = 3000` and the result is `(6000, 18003000)`

### Requirement: Insert or update on conflict
The system SHALL accept `INSERT INTO <table> [AS <alias>] [(<columns>)]
<source> ON CONFLICT [(<column>, ...)] DO UPDATE SET <column> = {<expr> |
DEFAULT} [, ...] [WHERE <condition>]`. For each new row (its values after
conversions and defaults, as a plain `INSERT` computes them) whose key
equals that of a row of the table, that row SHALL be updated instead: the
`SET` expressions and the condition see the existing row through the
table's name (or the alias) and the new row through the name `excluded`,
and are evaluated as in `UPDATE`; when the condition is not true the row
SHALL stay unchanged and the new row SHALL be dropped. New rows without
such a row SHALL be inserted. The key SHALL be the conflict target's (a
key whose columns are exactly the listed ones); without a target the
table's only key; a table with several keys and no target SHALL fail with
category `binding` and a message containing `ON CONFLICT`, as SHALL a
table without keys. The statement SHALL return `count`, the number of rows
inserted plus the number of rows updated.

A row of the table that two new rows would update, and two new rows with
one key that both would be inserted, SHALL make the statement fail with
category `execution` and a message containing `second time` (as
PostgreSQL), changing nothing. Keys and `NOT NULL` SHALL be checked on the
statement's result as for `UPDATE` and `INSERT` (category `constraint`).
`SET` columns SHALL follow the rules of `UPDATE` (no table name before a
column, each column once, a known column); `excluded` columns SHALL be the
table's columns; aggregates and window functions in `SET` and `WHERE`
SHALL fail with category `binding`.

#### Scenario: Update the row whose key exists
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR, n INTEGER DEFAULT 0)`, `INSERT INTO t VALUES (1, 'a', 1), (2, 'b', 1)`, `INSERT INTO t (id, v) VALUES (2, 'x'), (3, 'c') ON CONFLICT (id) DO UPDATE SET v = excluded.v, n = t.n + 1` and `SELECT id, v, n FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 2` and the rows are `(1, 'a', 1)`, `(2, 'x', 2)`, `(3, 'c', 0)`

#### Scenario: The only key without a target, an alias, a condition
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `INSERT INTO t AS old VALUES (1, 'x'), (2, 'y') ON CONFLICT DO UPDATE SET v = old.v || excluded.v WHERE old.id = 2` and `SELECT id, v FROM t ORDER BY id` are executed
- **THEN** the upsert returns `count = 1` and the rows are `(1, 'a')`, `(2, 'by')`

#### Scenario: A row changed a second time
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a')`, `INSERT INTO t VALUES (1, 'x'), (1, 'y') ON CONFLICT (id) DO UPDATE SET v = excluded.v`, `INSERT INTO t VALUES (5, 'x'), (5, 'y') ON CONFLICT (id) DO UPDATE SET v = excluded.v` and `SELECT id, v FROM t` are executed
- **THEN** both upserts fail with category `execution` and a message containing `second time`, and the select returns `(1, 'a')`

#### Scenario: Several keys need a target
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT DO UPDATE SET code = excluded.code`, `CREATE TABLE u (a INTEGER)` and `INSERT INTO u VALUES (1) ON CONFLICT DO UPDATE SET a = 2` are executed
- **THEN** both upserts fail with category `binding` and a message containing `ON CONFLICT`

#### Scenario: Keys checked on the result
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `INSERT INTO t VALUES (1, 'z') ON CONFLICT (id) DO UPDATE SET code = 'b'`, `INSERT INTO t VALUES (1, 'z') ON CONFLICT (id) DO UPDATE SET id = 3`, `INSERT INTO t VALUES (3, 'q') ON CONFLICT (id) DO UPDATE SET code = excluded.code` and `SELECT id, code FROM t ORDER BY id` are executed
- **THEN** the first upsert fails with category `constraint` and a message containing `code`; the second returns `count = 1`; the third returns `count = 1`; and the rows are `(2, 'b')`, `(3, 'q')`

#### Scenario: DEFAULT and NOT NULL in SET
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR NOT NULL DEFAULT 'd')`, `INSERT INTO t VALUES (1, 'a')`, `INSERT INTO t VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = DEFAULT`, `INSERT INTO t VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = NULL` and `SELECT v FROM t` are executed
- **THEN** the first upsert returns `count = 1`, the second fails with category `constraint`, and the select returns `d`

#### Scenario: Upserts over many rows
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)`, `INSERT INTO t SELECT i, 0 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r)`, `INSERT INTO t SELECT i * 2, 1 FROM (WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 5000) SELECT i FROM r) ON CONFLICT (id) DO UPDATE SET n = t.n + excluded.n + 10` and `SELECT count(*), sum(n), max(id) FROM t` are executed
- **THEN** the upsert returns `count = 5000` and the result is `(7500, 30000, 10000)`

#### Scenario: Wrong SET lists
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR)`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET nope = 1`, `INSERT INTO t VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET v = excluded.nope` and `INSERT INTO t VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET v = count(*)` are executed
- **THEN** all three fail with category `binding`, the first with a message containing `nope`, the second with a message containing `nope`

### Requirement: INSERT OR IGNORE and INSERT OR REPLACE
The system SHALL accept `INSERT OR IGNORE INTO ...` as `INSERT INTO ...
ON CONFLICT DO NOTHING`, and `INSERT OR REPLACE INTO ...` as `INSERT INTO
... ON CONFLICT DO UPDATE SET <c> = excluded.<c>` for every column `<c>`
that is not one of the table's only key (DuckDB's shorthands). `INSERT OR
REPLACE` into a table with several keys or none SHALL fail with category
`binding` and a message containing `OR REPLACE`. Neither form SHALL take
an `ON CONFLICT` clause (category `syntax`).

#### Scenario: Insert or ignore, insert or replace
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, v VARCHAR, n INTEGER)`, `INSERT INTO t VALUES (1, 'a', 1)`, `INSERT OR IGNORE INTO t VALUES (1, 'x', 2), (2, 'b', 2)`, `INSERT OR REPLACE INTO t VALUES (1, 'y', 3), (3, 'c', 3)` and `SELECT id, v, n FROM t ORDER BY id` are executed
- **THEN** the first returns `count = 1`, the second `count = 2`, and the rows are `(1, 'y', 3)`, `(2, 'b', 2)`, `(3, 'c', 3)`

#### Scenario: Replace needs one key
- **WHEN** `CREATE TABLE t (id INTEGER PRIMARY KEY, code VARCHAR UNIQUE)`, `INSERT OR REPLACE INTO t VALUES (1, 'a')` and `INSERT OR IGNORE INTO t VALUES (1, 'a') ON CONFLICT DO NOTHING` are executed
- **THEN** the first fails with category `binding` and a message containing `OR REPLACE`, the second with category `syntax`
