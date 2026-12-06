## Why

Step 8.1 put every table into one flat namespace, and a query that is used
again and again has to be repeated in full. Schemas group tables (`sales.orders`,
`staging.orders`), and views give a query a name, which users of an
analytical database expect next to tables. Step 8.2 brings both, with the
catalog structure (`scratchdb` catalog, `public` schema) that persistence
(step 10.2), `information_schema` (step 12) and Flight SQL metadata
(step 16) build on.

## What Changes

- One catalog `scratchdb` with the default schema `public`, shared by all
  sessions of a database. Unqualified names resolve in `public`; names may
  be qualified as `schema.name` or `scratchdb.schema.name` wherever a table
  or view is named (`FROM`, `CREATE TABLE`, `INSERT`, `DROP TABLE`, `CREATE
  VIEW`, `DROP VIEW`), and column references may carry the same qualifiers
  (`public.t.a`, `scratchdb.public.t.a`), as in PostgreSQL and DuckDB.
- `CREATE SCHEMA [IF NOT EXISTS] name`; `DROP SCHEMA [IF EXISTS] name
  [CASCADE | RESTRICT]`: a schema that still holds tables or views fails
  with `binding` unless `CASCADE` is given, which drops them too. `public`
  cannot be dropped (decided 2026-12-06, as DuckDB refuses dropping
  `main`).
- `CREATE [OR REPLACE] VIEW [IF NOT EXISTS] name [(columns)] AS query` and
  `DROP VIEW [IF EXISTS] name`. A view keeps its SQL text and is bound
  again at every use (decided 2026-12-06, as DuckDB and SQLite): `*` expands
  to the columns its tables have at that moment, and dropping a table that
  a view reads is allowed; reading the view then fails with `binding`.
  `CREATE VIEW` binds the query once to report errors right away.
- Tables and views share one namespace per schema: `DROP TABLE` of a view,
  `DROP VIEW` of a table, `INSERT` into a view and `CREATE [OR REPLACE] VIEW`
  over a table fail with `binding`, naming the object's kind.
- Test tooling: the labels `schemas` and `views` become supported; the
  records of `tests/slt/catalog/` that need `DESCRIBE` or
  `information_schema` keep the label `introspection` (step 12). The
  "Shared database" scenario needs two sessions, which the SQL logic test
  runner gets with step 8.3, so it is a unit test of the session layer.

Non-goals: `information_schema` and `DESCRIBE` (step 12); a search path,
`USE` or `SET schema` (unqualified names always resolve in `public`; no
step yet); other catalogs and `ATTACH` (step 10.2); persistence of schemas
and views (step 10.2); writes through views (updatable views), materialized
views, temporary views and recursive views (`CREATE RECURSIVE VIEW`); `ALTER
SCHEMA`, `ALTER VIEW`, renaming; `CREATE SCHEMA ... AUTHORIZATION` and
schema elements inside `CREATE SCHEMA`; dependency tracking between views
and tables; `DROP TABLE ... CASCADE`; dropping several objects in one
statement; transactions around DDL (step 8.3).

No new dependency.

## Capabilities

### New Capabilities
- `catalog`: the shared database, the `scratchdb` catalog with its default
  schema `public`, qualified names, `CREATE SCHEMA`/`DROP SCHEMA`, and
  views (`CREATE VIEW`, `DROP VIEW`, binding at each use). Taken from
  `openspec/reference/catalog` without the `information_schema` and
  `DESCRIBE` scenarios and the requirement "Column metadata with SQL type
  names" (step 12), which stay in the reference.

### Modified Capabilities
- `table-storage`: "Create a table" (tables live in schemas, not one
  namespace; a qualified name creates the table in that schema; a view of
  the same name counts as existing), "Table names" (qualified names; a view
  is a table reference too) and "Drop a table" (`DROP TABLE` of a view
  fails).

## Impact

- `src/sql/`: qualified names (`ast.QualifiedName`: up to three parts) in
  table references and the DDL and `INSERT` statements; column references
  with up to three qualifiers; new statements `CREATE SCHEMA`, `DROP
  SCHEMA`, `CREATE VIEW`, `DROP VIEW`.
- `src/exec/table.zig`: the catalog becomes a list of schemas, each holding
  tables and views.
- `src/plan/`: the binder resolves qualified names through `Env.tables`;
  view references are bound from their stored text (with a guard against
  views that refer to themselves); `CREATE VIEW` is bound for its errors
  and column names.
- `src/session/`: statement dispatch for the new statements; the catalog
  lookups resolve schemas.
- `src/slt/`: `schemas` and `views` supported.
- Docs: `ARCHITECTURE.md`, `AGENTS.md` engine notes, `ROADMAP.md`.
