## Why

scratchdb can only query files. To be a database it must hold data: tables
that users and agents create, fill and query, shared by every session in the
process. This is step 2b of `ROADMAP.md`; the decisions it implements were made
in the step-2 exploration and are listed there.

## What Changes

- A shared `Database` per process owns the catalog; sessions are opened from
  it and see the same tables. Catalog `scratchdb`, default schema `public`.
- `CREATE TABLE` with SQL types, `NOT NULL`, `DEFAULT`, `PRIMARY KEY` and
  `UNIQUE` (enforced), `IF NOT EXISTS`, `OR REPLACE`; `CREATE TABLE ... AS`.
- `INSERT INTO ... VALUES | SELECT`, with column lists and defaults; each
  statement is atomic and returns the number of rows inserted.
- `DROP TABLE [IF EXISTS]`, `CREATE [OR REPLACE] VIEW`, `DROP VIEW`,
  `CREATE SCHEMA`, `DROP SCHEMA [CASCADE]`.
- Queries read a snapshot of each table as of their start.
- `information_schema.tables` and `information_schema.columns` list user tables
  and views; `columns.data_type` uses SQL type names.
- New error category `constraint` for `NOT NULL`, `PRIMARY KEY` and `UNIQUE`
  violations.
- **BREAKING** the default catalog is named `scratchdb` instead of `datafusion`.

Non-goals:
- `COPY ... TO` export (split into its own roadmap step).
- `UPDATE`, `DELETE`, `MERGE`, transactions, persistence (step 6).
- Memory limits (own roadmap step).
- Foreign keys, `CHECK` constraints, `ALTER TABLE`, temporary tables.

## Capabilities

### New Capabilities
- `table-storage`: creating, filling and dropping tables: column types,
  constraints, defaults, atomic inserts, snapshot reads.
- `catalog`: the shared database, schemas, views, name resolution, and
  `information_schema` listings of user objects.

### Modified Capabilities
- `query-execution`: adds the `constraint` error category.

## Impact

- SQL surface: the statements above; `information_schema.columns` type names.
- Code: `scratchdb-core` gains `Database`, a table type implementing DataFusion's
  `TableProvider` (scan + insert), DDL handling in the session layer, and an
  `information_schema.columns` replacement. `Session::new()` becomes
  `Database::session()`; the CLI opens one `Database`.
- No new dependencies.
- `ROADMAP.md`: 2b in progress; export becomes its own step.
