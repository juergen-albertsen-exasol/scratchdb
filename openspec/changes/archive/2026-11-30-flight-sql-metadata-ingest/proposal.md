## Why

Step 3c made Flight SQL usable for statements, but two things ADBC and JDBC
users expect are still `UNIMPLEMENTED`:
- catalog browsing: ADBC `adbc_get_objects` and `adbc_get_table_schema`, JDBC
  `DatabaseMetaData`, which BI tools and agents use to discover tables;
- bulk loading: ADBC `adbc_ingest`. Today the only way to load an Arrow table
  over Flight is one `INSERT` per row through a prepared statement.

This change is step 3d of `ROADMAP.md` and picks up the decisions recorded
there for it.

## What Changes

- **Metadata calls** (all read the shared catalog, so they agree with
  `information_schema`):
  - `GetCatalogs`: the one catalog `scratchdb`.
  - `GetDbSchemas`: every schema SQL can query, including `information_schema`
    and `pg_catalog`, filtered by catalog and a schema name pattern.
  - `GetTables`: tables and views with `table_type` `TABLE`, `VIEW` or
    `SYSTEM TABLE` (objects in `information_schema` and `pg_catalog`),
    filtered by catalog, schema pattern, table name pattern and table types,
    optionally with each table's Arrow schema.
  - `GetTableTypes`: `SYSTEM TABLE`, `TABLE`, `VIEW`.
  - `GetXdbcTypeInfo`: scratchdb's SQL types with their XDBC type codes (for
    clients that ask for type information; the Arrow Flight SQL JDBC driver
    does not).
  - `GetPrimaryKeys`: the declared primary key of a table.
  - `GetExportedKeys`, `GetImportedKeys`, `GetCrossReference`: empty results
    (scratchdb has no foreign keys).
- **Bulk ingest** (`CommandStatementIngest`, ADBC `adbc_ingest`):
  - all four ADBC modes: `create`, `append`, `replace`, `create_append`;
  - all-or-nothing like `INSERT`: a failure leaves the table as it was, with
    `replace` the old table stays;
  - buffered data counts against `memory_limit`;
  - appends match columns by name, fill missing ones with DEFAULT or NULL,
    cast as `INSERT` does and enforce NOT NULL, PRIMARY KEY and UNIQUE;
  - created tables take their columns from the Arrow schema (non-nullable
    fields become `NOT NULL`); Arrow types without a scratchdb SQL type fail
    before anything is created;
  - `temporary` tables and transactions fail with `UNIMPLEMENTED`.
- **Unsupported commands** shrink to Substrait plans, transactions and
  cancellation.
- **Compatibility**: `just compat` adds ADBC `adbc_get_objects`,
  `adbc_get_table_schema` and `adbc_ingest`, and JDBC `DatabaseMetaData`.

No new SQL surface. Metadata calls are the Flight SQL form of what
`information_schema`, `pg_catalog` and `DESCRIBE` already expose through SQL.
Ingest is the Flight SQL bulk form of `CREATE TABLE` plus `INSERT`. Its
effect is visible to SQL at once, and it creates no state that only Flight can
reach. A SQL bulk load from a client stream (`COPY ... FROM STDIN`) is a
separate future feature.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `flight-sql`: adds the requirements "Catalog metadata", "Type information",
  "Keys" and "Bulk ingest"; modifies "Unsupported commands" (metadata and
  ingest removed from the list) and "Client compatibility" (ADBC metadata and
  ingest, JDBC `DatabaseMetaData`).

## Non-goals

- Foreign keys: exported/imported keys and cross reference stay empty.
- Temporary tables, and ingest inside Flight SQL transactions.
- Substrait, transactions, `CancelQuery`/`CancelFlightInfo` (stay
  `UNIMPLEMENTED`).
- Streaming ingest that publishes rows before the load finishes. Ingest is
  buffered so it stays atomic.
- Flight SQL column metadata (`ARROW:FLIGHT:SQL:*` field metadata) in result
  and table schemas.
- Listing Parquet files as tables. They are queried by path and are not catalog
  objects.
- Ingest over the Postgres wire (`COPY FROM STDIN`) or the CLI.

## Impact

- `crates/core`:
  - a catalog listing API for the metadata calls (schemas, tables with kind,
    declared schema and primary key);
  - `Session::ingest` (buffering with a memory reservation, create, append or
    replace, atomic publish), reusing `ScratchTable` and the `CREATE TABLE`
    path in `ddl.rs`.
- `crates/flight`: the metadata `GetFlightInfo`/`DoGet` pairs, `DoPut`
  `CommandStatementIngest`, and a larger maximum gRPC message size for ingest
  batches.
- `tests/compat/adbc_test.py`, `tests/compat/FlightJdbcTest.java`.
- No new crate dependencies. The arrow-flight metadata builders are already in
  `arrow-flight` 60.2.
- Nothing breaking. Calls that failed with `UNIMPLEMENTED` now succeed.
