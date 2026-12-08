## Why

Users and agents cannot yet ask scratchdb what it holds: there is no way
to list tables, see a table's columns and types, or find a function,
except by trying queries. Everything is meant to be reachable through
SQL (AGENTS.md, "Everything through SQL"), and the pending test records of
the `introspection` label wait for it. Step 12.1 of `ROADMAP.md` adds
it.

## What Changes

- `information_schema` in every catalog, read-only: `catalogs`,
  `schemata`, `tables`, `columns`, `views` and `routines`. They list the
  objects of every catalog (main and attached), `information_schema`'s
  own tables included. Queries over them can do anything a query over a
  table can.
- `SHOW TABLES`, `SHOW SCHEMAS` and `SHOW DATABASES`: short forms of
  queries over `information_schema`.
- `DESCRIBE <table, view, Parquet path, read_parquet(...), table function
  or query>`: one row per column, giving `column_name`, `data_type` and
  `is_nullable`.
- `version()`: `scratchdb <version>`, the text `scratchdb --version`
  prints.
- `information_schema` is a reserved schema name: `CREATE SCHEMA`,
  `ATTACH ... AS`, `CREATE TABLE`/`VIEW` and every write into it fail
  with a `binding` error.
- The `introspection` label of the SQL logic tests is supported.

SQL surface: statements `SHOW TABLES`, `SHOW SCHEMAS`, `SHOW DATABASES`,
`DESCRIBE`; the function `version()`; the system tables
`information_schema.catalogs`, `schemata`, `tables`, `columns`, `views`,
`routines`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-admin`: new requirements "information_schema", "Listing
  statements", "Describe" and "Version through SQL".
- `catalog`: new requirement "Tables, views and columns in
  information_schema". This covers the last requirements of
  `openspec/reference/catalog` and the `DESCRIBE` scenarios of
  `openspec/reference/table-storage`. Both reference capabilities are
  deleted when this change is archived.

## Non-goals

- Settings: `SET GLOBAL`, `SHOW ALL` and a settings listing (step 12.2),
  and the config file (step 12.3).
- `SHOW TABLES FROM <schema>`, `SHOW COLUMNS`, `SHOW FUNCTIONS`, `SHOW
  CREATE`, `DESCRIBE` inside a query (`FROM (DESCRIBE t)`, as DuckDB
  allows). `information_schema` gives the same information with
  filters.
- `pg_catalog` or any other Postgres catalog emulation (dropped from the
  reference).
- Constraint and key views (`table_constraints`, `key_column_usage`),
  and `information_schema.routines` with parameters and result types.
- Flight SQL metadata calls (step 16 builds them on these tables).

## Impact

- `src/sql/`: `SHOW TABLES`/`SCHEMAS`/`DATABASES` and `DESCRIBE`
  statements.
- `src/plan/`: `version()`; `TableInfo.system` (writes refused);
  `bound.TableScan.not_null`.
- `src/session/`: `session/introspection.zig` (new) builds the
  `information_schema` tables; name resolution knows the schema; the
  listing statements run their queries; `DESCRIBE` binds `SELECT *`.
- Tests: `tests/slt/sql-admin/introspection.slt` and the pending
  `introspection` records, plus parser and session unit tests.
