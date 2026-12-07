## MODIFIED Requirements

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

## ADDED Requirements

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
