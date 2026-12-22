# catalog Specification

## Purpose
The database's catalogs as SQL sees them: the main catalog `scratchdb`
and the data directories `ATTACH` adds (step 10.2.3), shared by all
sessions of a database, each with the default schema `public` and the
schemas `CREATE SCHEMA` adds; qualified names for tables, views and
columns; transactions that read every catalog and write one; and views,
which store a query's text and bind it again at every use. Tables
themselves are specified in `table-storage`. Every table and view, with
its columns, is listed in `information_schema` (capability `sql-admin`
specifies the schema, `DESCRIBE` and the listing statements).
## Requirements
### Requirement: Shared database
All sessions of one database SHALL share its catalog: tables, views and
schemas created in any session SHALL be visible to every session of that
database as soon as the statement creating them commits (at once outside a
transaction, at `COMMIT` inside one; capability `transactions`). Settings changed with `SET` SHALL remain per session.

#### Scenario: Table visible in another session
- **WHEN** session A executes `CREATE TABLE shared (a INTEGER)` and `INSERT INTO shared VALUES (1)`, and session B of the same database executes `SELECT a FROM shared`
- **THEN** session B gets the row `(1)`

#### Scenario: Schemas and views visible in another session
- **WHEN** session A executes `CREATE SCHEMA s` and `CREATE VIEW s.v AS SELECT 1 AS one`, and session B of the same database executes `SELECT one FROM s.v`
- **THEN** session B gets the row `(1)`

#### Scenario: Settings stay per session
- **WHEN** session A executes `SET TimeZone = 'UTC'` and session B of the same database executes `SET TimeZone = 'Europe/Berlin'`, then session A executes `SHOW TimeZone`
- **THEN** session A gets the value `UTC`

### Requirement: Default catalog and schema
The database SHALL have a main catalog named `scratchdb` with a default
schema `public`, and the catalogs that `ATTACH` adds (see "Attaching data
directories"). Wherever a table or view is named (a table reference in
`FROM`, `CREATE TABLE`, `INSERT INTO`, `DROP TABLE`, `CREATE VIEW`, `DROP
VIEW`, `COPY`), the name MAY be qualified as `schema.name` or
`catalog.schema.name`. An unqualified name SHALL resolve in schema `public`
of the default catalog: `scratchdb`, and inside a view's query the view's
own catalog. A two-part name `x.name` SHALL resolve in schema `x` of the
default catalog if that schema exists, else in schema `public` of the
catalog `x` if that catalog exists; when both exist it SHALL fail with
category `binding` and a message containing `x` and `ambiguous` (as in
DuckDB 2.0.1, tested).
Catalog and schema names SHALL match case-insensitively, quoted or not, as
table names do, and SHALL keep the spelling they were created with. A
qualified name whose schema does not exist SHALL fail with category
`binding` and a message containing the schema's name and `does not exist`;
a catalog that is neither `scratchdb` nor attached SHALL fail with category
`binding` and a message containing the catalog's name and `does not
exist`. More than three
parts SHALL fail with category `syntax`. A qualified name SHALL never refer
to a common table expression: only an unqualified name does.

A table reference without an alias SHALL be exposed under its unqualified
name, as before (`FROM public.t` gives columns `t.a`). Column references
and qualified stars MAY additionally carry the schema, or the catalog and
schema, of such a reference (`public.t.a`, `scratchdb.public.t.a`,
`public.t.*`); they SHALL match only a table reference without an alias
whose table or view is in that schema (and catalog), and otherwise fail with category
`binding` and a message containing the qualified name.

#### Scenario: Qualified and unqualified names
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO public.t VALUES (1)` and `SELECT a FROM scratchdb.public.t` are executed
- **THEN** the select returns `(1)`

#### Scenario: Case-insensitive qualifiers
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `SELECT a FROM "SCRATCHDB".Public.T` are executed
- **THEN** the select returns `(1)`

#### Scenario: Qualified column references
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `SELECT t.a, public.t.a, scratchdb.public.t.a FROM public.t` are executed
- **THEN** the select returns `(1, 1, 1)`

#### Scenario: Qualified column reference under an alias
- **WHEN** `CREATE TABLE t (a INTEGER)` and `SELECT public.t.a FROM t AS x` are executed
- **THEN** the select fails with category `binding` and a message containing `public.t`

#### Scenario: Unknown schema or catalog
- **WHEN** `SELECT * FROM nowhere.t`, `CREATE TABLE nowhere.t (a INTEGER)` and `SELECT * FROM other.public.t` are executed
- **THEN** the first two fail with category `binding` and a message containing `nowhere` and `does not exist`; the third fails with category `binding` and a message containing `other` and `does not exist`

#### Scenario: Too many parts
- **WHEN** `SELECT * FROM a.b.c.d` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: A qualified name skips common table expressions
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `WITH t AS (SELECT 2 AS a) SELECT x.a, y.a FROM t AS x, public.t AS y` are executed
- **THEN** the select returns `(2, 1)`

#### Scenario: Two-part names reach attached catalogs
- **WHEN** `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t (a INTEGER)`, `INSERT INTO o.t VALUES (1)` and `SELECT a FROM o.t` are executed
- **THEN** the select returns `(1)`, and `SELECT a FROM o.public.t` returns `(1)`

#### Scenario: An ambiguous two-part name
- **WHEN** `ATTACH '<dir>/o' AS o`, `CREATE SCHEMA o` and `SELECT * FROM o.t` are executed
- **THEN** the select fails with category `binding` and a message containing `o` and `ambiguous`

#### Scenario: Names inside a view of an attached catalog
- **WHEN** `CREATE TABLE t AS SELECT 'main' AS w`, `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t AS SELECT 'o' AS w`, `CREATE VIEW o.v AS SELECT w FROM t` and `SELECT w FROM o.v` are executed
- **THEN** the select returns `('o')`

### Requirement: Schemas
`CREATE SCHEMA [IF NOT EXISTS] <name>` SHALL create an empty schema in
`scratchdb` and return no columns and no rows; a schema of that name
existing already SHALL fail with category `binding` and a message containing
the name and `already exists`, unless `IF NOT EXISTS` is given (then the
statement does nothing). `CREATE SCHEMA scratchdb.<name>` SHALL be accepted
too. `DROP SCHEMA [IF EXISTS] <name> [CASCADE | RESTRICT]` SHALL remove an
empty schema; for a schema holding tables or views it SHALL fail with
category `binding` and a message containing the schema's name, unless
`CASCADE` is given, which SHALL drop its tables and views with it.
`RESTRICT` SHALL be the default. Dropping an unknown schema SHALL fail with
category `binding` and a message containing the name and `does not exist`,
unless `IF EXISTS` is given. The default schema `public` SHALL NOT be
dropped: `DROP SCHEMA public`, with or without `CASCADE`, SHALL fail with
category `binding` and a message containing `public` (decided 2026-12-06;
DuckDB refuses dropping its default schema too, PostgreSQL allows it).

#### Scenario: Table in a new schema
- **WHEN** `CREATE SCHEMA sales`, `CREATE TABLE sales.orders (id INTEGER)`, `INSERT INTO sales.orders VALUES (7)` and `SELECT id FROM sales.orders` are executed
- **THEN** the select returns `(7)`

#### Scenario: Same name in two schemas
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE t (a INTEGER)`, `CREATE TABLE s.t (b VARCHAR)`, `INSERT INTO t VALUES (1)`, `INSERT INTO s.t VALUES ('x')` and `SELECT * FROM t, s.t` are executed
- **THEN** the result has columns `a` and `b` and the row `(1, 'x')`

#### Scenario: Schema already exists
- **WHEN** `CREATE SCHEMA s`, `CREATE SCHEMA S` and `CREATE SCHEMA IF NOT EXISTS s` are executed
- **THEN** the second fails with category `binding` and a message containing `already exists`; the third succeeds

#### Scenario: Dropping a non-empty schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)` and `DROP SCHEMA s` are executed
- **THEN** the drop fails with category `binding` and a message containing `s`; `DROP SCHEMA s CASCADE` then succeeds and `SELECT * FROM s.t` fails with category `binding`

#### Scenario: CASCADE drops views too
- **WHEN** `CREATE SCHEMA s`, `CREATE VIEW s.v AS SELECT 1 AS one`, `DROP SCHEMA s RESTRICT` and `DROP SCHEMA s CASCADE` are executed
- **THEN** the first drop fails with category `binding`; the second succeeds, and `SELECT * FROM s.v` then fails with category `binding` and a message containing `s`

#### Scenario: Dropping an empty or unknown schema
- **WHEN** `CREATE SCHEMA s`, `DROP SCHEMA s`, `DROP SCHEMA s` and `DROP SCHEMA IF EXISTS s` are executed
- **THEN** the first drop succeeds; the second fails with category `binding` and a message containing `s` and `does not exist`; the third succeeds

#### Scenario: The default schema stays
- **WHEN** `DROP SCHEMA public CASCADE` is executed, then `CREATE TABLE t (a INTEGER)`
- **THEN** the drop fails with category `binding` and a message containing `public`, and the create succeeds

#### Scenario: Schema names keep their spelling
- **WHEN** `CREATE SCHEMA Sales`, `CREATE TABLE SALES.t (a INTEGER)` and `DROP SCHEMA "sales"` are executed
- **THEN** the drop fails with category `binding` and a message containing `Sales`

### Requirement: Views
The system SHALL store a query's text under a name with `CREATE [OR
REPLACE] VIEW [IF NOT EXISTS] <name> [(<columns>)] AS <query>`, which
returns no columns and no rows. A view SHALL be usable as a table reference wherever a table is, with
an optional alias and column list. Selecting from a view SHALL bind its
stored query again at that moment and run it against the current data
(decided 2026-12-06, as DuckDB and SQLite; PostgreSQL binds once at
creation): `*` SHALL expand to the columns its tables have then, and the
view's columns are those of that binding. The stored query SHALL be bound
on its own: common table expressions and columns of the statement that
reads the view SHALL NOT be visible inside it, and its unqualified names
resolve in `public`.

`CREATE VIEW` SHALL bind the query once and fail as that binding fails (an
unknown table, column or function), creating nothing. The column list SHALL
rename the query's leading columns; naming more columns than the query has
SHALL fail with category `binding` and a message containing the view's
name. Two columns of the same name (compared case-insensitively) SHALL fail
with category `binding` and a message containing the name; the column list
may give them different names. A view whose query, directly or through
other views, refers to the view itself SHALL fail with category `binding`
and a message containing the view's name and `itself`.

A name that exists already (a table or a view) SHALL fail with category
`binding` and a message containing the name and `already exists`, unless
`IF NOT EXISTS` is given (then the statement does nothing) or `OR REPLACE`
is given and the name is a view (then the view is replaced). Giving both
SHALL fail with category `syntax`. When reading a view fails because
something it reads is gone or changed, the error SHALL be category
`binding` and its message SHALL name the view and what is missing.
`DROP VIEW [IF EXISTS] <name>` SHALL remove the view and return no columns
and no rows; an unknown view SHALL fail with category `binding` and a
message containing the name and `does not exist`, unless `IF EXISTS` is
given. Tables the view reads SHALL NOT be affected by dropping it, and
dropping a table a view reads SHALL be allowed.

#### Scenario: View reflects later inserts
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW big AS SELECT a FROM t WHERE a > 10`, `INSERT INTO t VALUES (5), (50)` and `SELECT a FROM big` are executed
- **THEN** the select returns `(50)`

#### Scenario: Column names, types and column list
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (3)`, `CREATE VIEW v AS SELECT a, a * 2 FROM t`, `CREATE VIEW w (x, y) AS SELECT a, a * 2 FROM t` and `SELECT "a * 2", typeof("a * 2"), y FROM v, w` are executed
- **THEN** the select returns `(6, 'BIGINT', 6)`

#### Scenario: Alias, join and filter over a view
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2), (3)`, `CREATE VIEW v AS SELECT a, a * 10 AS b FROM t` and `SELECT p.a, q.b FROM v AS p JOIN v AS q ON q.a = p.a + 1 WHERE p.a > 1` are executed
- **THEN** the only row is `(2, 30)`

#### Scenario: Star expands at each use
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT * FROM t`, `CREATE OR REPLACE TABLE t (a INTEGER, b VARCHAR)`, `INSERT INTO t VALUES (1, 'x')` and `SELECT * FROM v` are executed
- **THEN** the result has columns `a` and `b` and the row `(1, 'x')`

#### Scenario: A dropped table breaks the view
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a FROM t`, `DROP TABLE t` and `SELECT * FROM v` are executed
- **THEN** the drop succeeds; the select fails with category `binding` and a message containing `"v"` and `"t"`; after `CREATE TABLE t (a VARCHAR)` and `INSERT INTO t VALUES ('back')`, `SELECT * FROM v` returns `('back')`

#### Scenario: Errors at creation
- **WHEN** `CREATE VIEW v AS SELECT * FROM nowhere`, `CREATE VIEW v AS SELECT nope` and `SELECT * FROM v` are executed
- **THEN** the first fails with category `binding` and a message containing `nowhere`, the second with category `binding` and a message containing `nope`, and the select fails with category `binding` and a message containing `v` and `does not exist`

#### Scenario: Column list and duplicate names
- **WHEN** `CREATE VIEW v (x, y) AS SELECT 1 AS a`, `CREATE VIEW v AS SELECT 1 AS a, 2 AS A` and `CREATE VIEW v (a, b) AS SELECT 1 AS a, 2 AS A` are executed
- **THEN** the first fails with category `binding` and a message containing `v`, the second with category `binding` and a message containing `A`, and the third succeeds

#### Scenario: A view is bound on its own
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `CREATE VIEW v AS SELECT a FROM t` and `WITH t AS (SELECT 2 AS a) SELECT a FROM v` are executed
- **THEN** the select returns `(1)`

#### Scenario: A CTE hides a view
- **WHEN** `CREATE VIEW v AS SELECT 1 AS a` and `WITH v AS (SELECT 2 AS a) SELECT a FROM v` are executed
- **THEN** the select returns `(2)`

#### Scenario: View over a Parquet file
- **WHEN** `CREATE VIEW people AS SELECT id, name FROM 'testdata/people.parquet' WHERE age IS NOT NULL` and `SELECT name FROM people ORDER BY id` are executed
- **THEN** the rows are `('alice')`, `('carol')`

#### Scenario: Views over views
- **WHEN** `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (20)`, `CREATE VIEW v1 AS SELECT a FROM t WHERE a > 10`, `CREATE VIEW v2 AS SELECT count(*) AS n FROM v1` and `SELECT n FROM v2` are executed
- **THEN** the select returns `(1)`

#### Scenario: A view that refers to itself
- **WHEN** `CREATE VIEW v1 AS SELECT 1 AS a`, `CREATE VIEW v2 AS SELECT a FROM v1`, `CREATE OR REPLACE VIEW v1 AS SELECT a FROM v2` and `CREATE VIEW v3 AS SELECT * FROM v3` are executed
- **THEN** the third fails with category `binding` and a message containing `v1` and `itself`, the fourth fails with category `binding` and a message containing `v3`, and `SELECT a FROM v2` still returns `(1)`

#### Scenario: OR REPLACE and IF NOT EXISTS
- **WHEN** `CREATE VIEW v AS SELECT 1 AS a`, `CREATE VIEW v AS SELECT 2 AS b`, `CREATE VIEW IF NOT EXISTS v AS SELECT 3 AS c`, `SELECT * FROM v`, `CREATE OR REPLACE VIEW v AS SELECT 4 AS d` and `SELECT * FROM v` are executed
- **THEN** the second create fails with category `binding` and a message containing `already exists`; the first select returns column `a` and row `(1)`, the second column `d` and row `(4)`

#### Scenario: Both OR REPLACE and IF NOT EXISTS
- **WHEN** `CREATE OR REPLACE VIEW IF NOT EXISTS v AS SELECT 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Drop a view
- **WHEN** `CREATE VIEW v2 AS SELECT 1 AS one`, `DROP VIEW v2` and `SELECT * FROM v2` are executed
- **THEN** the select fails with category `binding` and a message containing `v2`

#### Scenario: Drop an unknown view
- **WHEN** `DROP VIEW nope` and `DROP VIEW IF EXISTS nope` are executed
- **THEN** the first fails with category `binding` and a message containing `nope` and `does not exist`; the second succeeds

#### Scenario: A view in another schema
- **WHEN** `CREATE SCHEMA s`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (5)`, `CREATE VIEW s.v AS SELECT a FROM t` and `SELECT a FROM s.v` are executed
- **THEN** the select returns `(5)`, read from `public.t`; and `SELECT * FROM v` fails with category `binding`

### Requirement: Tables and views share a namespace
Tables and views of one schema SHALL share one namespace. A statement that
names an object of the other kind SHALL fail with category `binding` and a
message containing the name and the object's kind: `DROP TABLE` of a view
(`is a view`) and `DROP VIEW` of a table (`is a table`), also with `IF
EXISTS`, which skips only names that do not exist; `INSERT INTO` a view
(`is a view`); `CREATE OR REPLACE VIEW` over a table (`is a table`) and
`CREATE OR REPLACE TABLE` over a view (`is a view`). Plain `CREATE VIEW`
over a table and `CREATE TABLE` over a view SHALL fail with `already exists`,
and `IF NOT EXISTS` SHALL do nothing when an object of either kind has the
name.

#### Scenario: Dropping the wrong kind
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT 1 AS a`, `DROP TABLE v`, `DROP VIEW t`, `DROP TABLE IF EXISTS v` and `DROP VIEW IF EXISTS t` are executed
- **THEN** the drops of `v` fail with category `binding` and a message containing `v` and `is a view`, the drops of `t` with category `binding` and a message containing `t` and `is a table`; `SELECT * FROM t, v` still succeeds

#### Scenario: No inserts into a view
- **WHEN** `CREATE VIEW v AS SELECT 1 AS a` and `INSERT INTO v VALUES (2)` are executed
- **THEN** the insert fails with category `binding` and a message containing `v` and `is a view`

#### Scenario: Creating over the other kind
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT 1 AS a`, `CREATE VIEW t AS SELECT 1`, `CREATE OR REPLACE VIEW t AS SELECT 1`, `CREATE TABLE v (a INTEGER)`, `CREATE OR REPLACE TABLE v (a INTEGER)`, `CREATE VIEW IF NOT EXISTS t AS SELECT 1` and `CREATE TABLE IF NOT EXISTS v (b INTEGER)` are executed
- **THEN** `CREATE VIEW t` and `CREATE TABLE v` fail with category `binding` and a message containing `already exists`; `CREATE OR REPLACE VIEW t` fails with category `binding` and a message containing `is a table`; `CREATE OR REPLACE TABLE v` fails with category `binding` and a message containing `is a view`; the last two succeed, and `t` is still a table with column `a`, `v` still a view with column `a`

### Requirement: Attaching data directories
`ATTACH [DATABASE] [IF NOT EXISTS] '<dir>' [AS name]` SHALL open the data
directory `<dir>` as a further catalog named `name`, or, without `AS`,
named after the last component of the path. The directory SHALL be
opened as `--data-dir` opens one: created if missing, refused when it is
neither empty nor a data directory, locked, and its tables loaded, with
the same errors. The catalog SHALL be shared by every session of the
database, have its own schemas (starting with `public`), and keep its
changes durable in its own directory. It SHALL NOT be remembered: after
the database is opened again, it is attached only when `ATTACH` runs
again (as in DuckDB and SQLite). `ATTACH` SHALL not be part of a
transaction and SHALL return no columns and no rows.

A name that is `scratchdb` or already attached (case-insensitively)
SHALL fail with category `binding` and a message containing the name and
`already exists`, unless `IF NOT EXISTS` is given, which then does
nothing. A directory attached already, or the database's own data
directory, SHALL fail with category `io` and a message containing
`already attached` or `data directory`.

`CHECKPOINT` SHALL checkpoint every catalog with a data directory, the
attached ones included; `CHECKPOINT name` SHALL checkpoint only the
catalog `name` (an unknown name: category `binding`, `does not exist`).
Each attached directory SHALL be checkpointed automatically after a
commit that leaves its log at the threshold, and when the database
closes. DuckDB's `CHECKPOINT` without a name checkpoints only the
default database (from documentation); scratchdb checkpoints all, so
that one statement persists everything.

#### Scenario: Attach and use a data directory
- **WHEN** `ATTACH '<dir>/sales' AS sales`, `CREATE TABLE sales.public.orders (id INTEGER)`, `INSERT INTO sales.public.orders VALUES (1), (2)` and `SELECT count(*) FROM sales.public.orders` are executed
- **THEN** each succeeds and the count is `2`

#### Scenario: The name defaults to the directory's name
- **WHEN** `ATTACH '<dir>/archive/'` and `CREATE TABLE archive.t (a INTEGER)` are executed
- **THEN** both succeed

#### Scenario: Joining catalogs and copying between them
- **WHEN** `CREATE TABLE t (id INTEGER, n VARCHAR)`, `INSERT INTO t VALUES (1, 'a'), (2, 'b')`, `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t AS SELECT * FROM t WHERE id = 2` and `SELECT t.n, x.id FROM t JOIN o.t AS x ON t.id = x.id` are executed
- **THEN** the select returns `('b', 2)`

#### Scenario: Attached tables survive detaching and restarting
- **WHEN** `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t (a INTEGER)`, `INSERT INTO o.t VALUES (1)` are executed, the database is closed and opened again, `SELECT * FROM o.t` is executed, then `ATTACH '<dir>/o' AS o` and `SELECT a FROM o.t`
- **THEN** the first select fails with category `binding` and a message containing `o` and `does not exist`, and the second returns `(1)`

#### Scenario: Name taken
- **WHEN** `ATTACH '<dir>/a' AS x`, `ATTACH '<dir>/b' AS X`, `ATTACH IF NOT EXISTS '<dir>/b' AS x` and `ATTACH '<dir>/c' AS scratchdb` are executed
- **THEN** the second and the fourth fail with category `binding` and a message containing `already exists`; the third does nothing

#### Scenario: The same directory twice
- **WHEN** `ATTACH '<dir>/a' AS x` and `ATTACH '<dir>/a' AS y` are executed
- **THEN** the second fails with category `io` and a message containing `already attached`

#### Scenario: Not a data directory
- **WHEN** `ATTACH 'testdata' AS t` is executed
- **THEN** it fails with category `io` and a message containing `not a scratchdb data directory`

#### Scenario: CHECKPOINT with a name
- **WHEN** `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t (a INTEGER)`, `INSERT INTO o.t VALUES (1)`, `CHECKPOINT o` and `CHECKPOINT nowhere` are executed
- **THEN** `CHECKPOINT o` succeeds and the directory `<dir>/o` holds `scratchdb.catalog`; `CHECKPOINT nowhere` fails with category `binding` and a message containing `nowhere` and `does not exist`

### Requirement: Detaching data directories
`DETACH [DATABASE] [IF EXISTS] name` SHALL checkpoint the attached
catalog `name`, close its data directory (releasing its lock) and remove
the name; it SHALL return no columns and no rows and SHALL not be part
of a transaction (as in DuckDB 2.0.1, tested). An unknown name SHALL fail
with category `binding` and a message containing the name and `does not
exist`, unless `IF EXISTS` is given. `DETACH scratchdb` SHALL fail with
category `binding` and a message containing `scratchdb`.

#### Scenario: Detach and attach again
- **WHEN** `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t (a INTEGER)`, `INSERT INTO o.t VALUES (7)`, `DETACH o`, `SELECT * FROM o.t`, `ATTACH '<dir>/o' AS o` and `SELECT a FROM o.t` are executed
- **THEN** the first select fails with category `binding`, the second returns `(7)`

#### Scenario: Detach errors
- **WHEN** `DETACH nowhere`, `DETACH IF EXISTS nowhere` and `DETACH scratchdb` are executed
- **THEN** the first and third fail with category `binding`; the second does nothing

### Requirement: Transactions across catalogs
A transaction SHALL read every catalog, each as of the transaction's
first use of it, and SHALL write to at most one catalog. A statement
that would write to a second catalog SHALL fail with category
`execution` and a message containing `one catalog` (as in DuckDB 2.0.1,
tested); as any failed statement, it changes nothing. A transaction
whose writes went to a catalog detached since SHALL fail at `COMMIT`
with category `conflict` and a message containing the catalog's name
and `detached`.

#### Scenario: Writing two catalogs in one transaction
- **WHEN** `CREATE TABLE t (a INTEGER)`, `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t (a INTEGER)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `INSERT INTO o.t VALUES (1)`, `COMMIT`, `SELECT count(*) FROM t` and `SELECT count(*) FROM o.t` are executed
- **THEN** the second insert fails with category `execution` and a message containing `one catalog`, the commit succeeds, and the counts are `1` and `0`

#### Scenario: Reading two catalogs in one statement
- **WHEN** `CREATE TABLE t (a INTEGER)`, `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.u (a INTEGER)`, `INSERT INTO o.u VALUES (5)` and `INSERT INTO t SELECT a FROM o.u` are executed, and `SELECT a FROM t`
- **THEN** the select returns `(5)`

#### Scenario: A catalog detached under a transaction
- **WHEN** `ATTACH '<dir>/o' AS o`, `CREATE TABLE o.t (a INTEGER)`, in session A `BEGIN` and `INSERT INTO o.t VALUES (1)`, in session B `DETACH o`, and in session A `COMMIT` are executed
- **THEN** the commit fails with category `conflict` and a message containing `o` and `detached`

### Requirement: Tables, views and columns in information_schema
Every table and view SHALL be listed in `information_schema.tables` with
its catalog, schema, name and `table_type` (`'BASE TABLE'` or
`'VIEW'`), and its columns in `information_schema.columns` with
`ordinal_position`, `data_type` (the SQL type names of the `sql-types`
capability) and `is_nullable` (`'NO'` for a `NOT NULL` table column,
otherwise `'YES'`; view columns are `'YES'`). Views SHALL be describable
with `DESCRIBE` (capability `sql-admin`).

#### Scenario: Listed in information_schema.tables
- **WHEN** `CREATE TABLE t (a INTEGER)` and `SELECT table_catalog, table_schema, table_name, table_type FROM information_schema.tables WHERE table_name = 't'` are executed
- **THEN** the result is `('scratchdb', 'public', 't', 'BASE TABLE')`

#### Scenario: View metadata
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a, a * 2 FROM t`, `DESCRIBE v` and `SELECT table_type FROM information_schema.tables WHERE table_name = 'v'` are executed
- **THEN** `DESCRIBE v` returns `('a', 'INTEGER', 'YES')` and `('a * 2', 'BIGINT', 'YES')`, and the table type is `'VIEW'`

#### Scenario: Columns of a table
- **WHEN** `CREATE TABLE items (id INTEGER NOT NULL, name VARCHAR, price DECIMAL(10,2))` and `SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name = 'items' ORDER BY ordinal_position` are executed
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('price', 'DECIMAL(10,2)', 'YES')`

#### Scenario: Columns of a view and defaults
- **WHEN** `CREATE TABLE d (a INTEGER DEFAULT 1 + 1, b VARCHAR)`, `CREATE VIEW w AS SELECT b, a FROM d` and `SELECT table_name, column_name, ordinal_position, column_default, data_type FROM information_schema.columns WHERE table_name IN ('d', 'w') ORDER BY table_name, ordinal_position` are executed
- **THEN** the rows are `('d', 'a', 1, '1 + 1', 'INTEGER')`, `('d', 'b', 2, NULL, 'VARCHAR')`, `('w', 'b', 1, NULL, 'VARCHAR')`, `('w', 'a', 2, NULL, 'INTEGER')`

#### Scenario: A broken view has no columns
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT a FROM t`, `DROP TABLE t` and `SELECT count(*) FROM information_schema.columns WHERE table_name = 'v'` are executed
- **THEN** the count is 0, and `SELECT table_name FROM information_schema.tables WHERE table_name = 'v'` still returns `('v')`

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

