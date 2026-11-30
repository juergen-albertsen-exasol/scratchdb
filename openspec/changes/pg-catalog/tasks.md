## 1. Dependency and type mapping

- [ ] 1.1 Add `datafusion-pg-catalog` to `[workspace.dependencies]` as a git dependency on `https://github.com/datafusion-contrib/datafusion-postgres` pinned to rev `9972f6ef7756e9d0662aa582a653bd332c79e1e5`, `default-features = false`; use it from `crates/core`; check `cargo tree -d` shows no second DataFusion/arrow/pgwire (design D1)
- [ ] 1.2 Move the Arrow → Postgres type mapping (`pg_type`, `scalar_type`, `array_of`) from `crates/pgwire/src/types.rs` to `crates/core/src/types.rs` as public API, add `pg_typmod(&DataType) -> i32` (`((p << 16) | s) + 4` for decimals, `-1` otherwise) with unit tests; make `crates/pgwire` use it; existing pgwire tests stay green (refactor, design D3)

## 2. Tests first (from the spec scenarios)

- [ ] 2.1 `tests/slt/pg-catalog/pg_catalog_schema.slt` — "The pg_catalog schema": Namespaces, Fixed namespace OIDs, Built-in types, Tables without scratchdb objects are empty, Listed in information_schema.tables, Not listed in information_schema.columns
- [ ] 2.2 `tests/slt/pg-catalog/read_only.slt` — "pg_catalog is read-only": Create a table in pg_catalog, Insert into a pg_catalog table, Drop a pg_catalog table, Create or drop the schema (also `CREATE VIEW pg_catalog.v AS SELECT 1` and `CREATE TABLE pg_catalog.x AS SELECT 1`)
- [ ] 2.3 `tests/slt/pg-catalog/pg_class.slt` — "Relations in pg_class": Tables and views, Empty database, Dropped table
- [ ] 2.4 `tests/slt/pg-catalog/stable_oids.slt` — "Stable OIDs": Distinct OIDs; plus `crates/core/tests/pg_catalog.rs` for Same OID across sessions (two sessions of one `Database`)
- [ ] 2.5 `tests/slt/pg-catalog/pg_attribute.slt` — "Columns in pg_attribute": Columns of a table, Type names, Primary key columns are not null, Columns of a view
- [ ] 2.6 `crates/pgwire/tests/catalog.rs` — Catalog type matches the wire type (tokio-postgres: column type OIDs of a prepared `SELECT i, v, d, ts FROM w` equal `pg_attribute.atttypid`: 23, 1043, 1700, 1114)
- [ ] 2.7 `tests/slt/pg-catalog/functions.slt` — "Session and catalog functions": Session information, Schemas on the search path, Visibility, Unknown OID and NULL arguments, Type names by OID, Privileges
- [ ] 2.8 `tests/slt/pg-catalog/postgres_syntax.slt` — "Postgres syntax in catalog statements": psql's name match, Unqualified catalog table and regclass, Qualified regclass and unknown names, Text literal compared with an OID, Other statements are unchanged
- [ ] 2.9 Record the queries `psql -E` (psql 18) sends for `\dt`, `\d t` and `\d nope` into `crates/pgwire/tests/data/psql_queries.sql` (one statement per entry, `<oid>` placeholder for the table OID); add a replay test in `crates/pgwire/tests/catalog.rs` that creates `t`, substitutes its OID and runs each over the simple protocol, failing on any error
- [ ] 2.10 Extend `scripts/compat.sh` psql section — "Client compatibility" scenarios psql lists tables, psql lists tables of an empty database, psql describes a table, psql describes an unknown table
- [ ] 2.11 Run the new tests and confirm they fail for the expected reason (`pg_catalog` not found, unknown functions)

## 3. The pg_catalog schema

- [ ] 3.1 `crates/core/src/pg_catalog.rs`: `Oids` (fixed `pg_catalog` = 11, `public` = 2200, counter from 16384, lookup by (kind, schema, name) and reverse by OID) owned by `Database` (design D3)
- [ ] 3.2 `ScratchCatalogInfo`: the crate's `CatalogInfo` over the database catalog, user schemas only (no `pg_catalog`, no `information_schema`), `declared_schema` for tables
- [ ] 3.3 `ScratchPgCatalog` schema provider: `pg_namespace`, `pg_class`, `pg_attribute` from scratchdb (schemas copied from the crate's; rows from the shared catalog, `declared_schema`, `types::pg_type`/`pg_typmod`, OIDs from `Oids`); every other name delegated to the crate's `PgCatalogSchemaProvider` built with `ScratchCatalogInfo`; tables wrapped in `ReadOnlyTable`; `register_table`/`deregister_table` fail with `pg_catalog is read-only` (design D2, D3)
- [ ] 3.4 `ScratchCatalog` in `database.rs`: serve `pg_catalog` from `schema()`/`schema_names()`, reject `register_schema`/`deregister_schema` for it with a message naming `pg_catalog`; confirm the errors surface as `binding` (DDL error mapping) and adjust where they do not
- [ ] 3.5 `info_schema.rs`: `ColumnsFunction` skips `pg_catalog` (design D2)
- [ ] 3.6 2.1–2.5 pass

## 4. Functions and catalog statements

- [ ] 4.1 Register the crate's UDFs, `pg_get_keywords`, the `PgOidTypePlanner` and `generate_series` widening in `Session::open`; add scratchdb's `session_user`, `pg_get_userbyid` and `pg_table_is_visible` (design D5); 2.7 passes except where it needs D4
- [ ] 4.2 `pg_catalog::is_catalog_statement(tokens)` with unit tests (positive: `pg_catalog.`, unqualified `pg_class`, `current_user`, `::regclass`; negative: `pg_stats_daily`, quoted `"pg_class"` as a column alias, plain queries)
- [ ] 4.3 `Session::plan`: catalog statements go through `PostgresCompatibilityParser`, then the `information_schema.columns` rewrite, without `naming.rs`; others unchanged (design D4); a parse error from the Postgres parser is category `syntax`
- [ ] 4.4 2.6–2.9 pass; run `just compat` (2.10) and fix what real psql needs beyond the replay; if the spec turns out wrong, fix the spec first and note it in `design.md`

## 5. Docs

- [ ] 5.1 `README.md`: psql `\dt` / `\d` work against `scratchdb serve`; `pg_catalog` exists for Postgres clients
- [ ] 5.2 `AGENTS.md`: capability `pg-catalog` in the capability list; "DataFusion integration notes": the catalog-statement path in `session.rs` and `pg_catalog` pitfalls found (shared provider, owned dynamic tables, type mapping in `types.rs`); `crates/core` line in "Repository layout" mentions `pg_catalog`
- [ ] 5.3 `openspec/config.yaml`: add `pg-catalog` to the capability naming rule

## 6. Verification

- [ ] 6.1 `just check` passes
- [ ] 6.2 `just compat` passes (psql, psycopg, pgjdbc)
- [ ] 6.3 `openspec validate pg-catalog --strict` passes
