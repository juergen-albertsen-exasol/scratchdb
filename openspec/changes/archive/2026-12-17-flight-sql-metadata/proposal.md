## Why

Flight SQL clients discover what a database holds through metadata calls:
ADBC's `adbc_get_objects`, `adbc_get_table_schema` and
`adbc_get_table_types`, and JDBC's `DatabaseMetaData` (`getCatalogs`,
`getSchemas`, `getTables`, `getColumns`, `getPrimaryKeys`). BI tools and
SQL editors call them before they run a single query. Today every
metadata command is `UNIMPLEMENTED`. This change (step 16.4) answers
them.

## What Changes

- `GetFlightInfo` and `DoGet` of `CommandGetCatalogs`,
  `CommandGetDbSchemas`, `CommandGetTables` (with `include_schema`),
  `CommandGetTableTypes`, `CommandGetXdbcTypeInfo`,
  `CommandGetPrimaryKeys`, `CommandGetExportedKeys`,
  `CommandGetImportedKeys` and `CommandGetCrossReference`, each with the
  result schema the Flight SQL protocol fixes. The ticket is the command
  itself, as for `GetSqlInfo`.
- Catalogs, schemas, tables and keys are read through SQL from
  `information_schema` in the token's session, so they show what SQL
  shows: attached catalogs, `information_schema` itself (as `SYSTEM
  TABLE`), and the session's own uncommitted DDL.
- Patterns (`%`, `_`, `\`) filter schema and table names, case
  sensitively; an absent filter matches everything, and the catalog `""`
  matches nothing, as the protocol defines.
- `GetXdbcTypeInfo` lists the 16 scalar types a column can be declared
  with (the reference's 15 plus `UUID`).
- `information_schema` gains `table_constraints` and `key_column_usage`,
  which list primary keys and `UNIQUE` keys with generated names
  (`<table>_<columns>_pkey`, `<table>_<columns>_key`, as DuckDB names
  them), so keys are reachable through SQL first.
- `zig build compat` runs the prepared metadata scenarios of ADBC and of
  the Flight SQL JDBC driver.

SQL surface: the system tables `information_schema.table_constraints`
and `information_schema.key_column_usage`. The Flight SQL calls are a
transport over `information_schema`.

## Capabilities

### New Capabilities
None.

### Modified Capabilities
- `flight-sql`: new requirements "Catalog metadata", "Type information"
  and "Keys" (from the reference, adapted: no `pg_catalog`, attached
  catalogs listed, `UUID` among the types, key names generated);
  "Unsupported commands" no longer lists the metadata commands; "Client
  compatibility" adds the ADBC and JDBC metadata scenarios.
- `sql-admin`: "information_schema" adds `table_constraints` and
  `key_column_usage`.

## Non-goals

- `pg_catalog` (dropped from the reference: no Postgres catalog
  emulation).
- Nested and extension types in `GetXdbcTypeInfo` (XDBC has no codes for
  them).
- Foreign keys: the key commands other than `GetPrimaryKeys` answer no
  rows.
- Arrow field metadata of Flight SQL (`ARROW:FLIGHT:SQL:TYPE_NAME`, ...)
  in result and table schemas.
- More `GetSqlInfo` values (SQL keywords, supported grammar, ...).
- Bulk ingest: step 16.5.

## Impact

- `src/wire/flight.zig`: the metadata commands (decode and encode).
- `src/server/metadata.zig` (new): result schemas, the queries behind
  each command, the type info table, building the Arrow arrays.
- `src/server/flight_sql.zig`: dispatch of the commands in
  `GetFlightInfo` and `DoGet`.
- `src/session/introspection.zig`: the two new tables.
- `tests/compat/`: the metadata scenarios are called.
- No new dependency.
