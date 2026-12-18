## Why

Loading data is the first thing a programmatic client does. ADBC's
`adbc_ingest` (and every tool built on it: pandas and Polars through
ADBC, dbt seeds, notebooks) sends an Arrow stream with Flight SQL's
`DoPut` of `CommandStatementIngest`. Today that call is `UNIMPLEMENTED`,
so a client can load data only row by row through prepared statements.
This change (step 16.5) implements bulk ingest.

## What Changes

- `DoPut` with `CommandStatementIngest` loads the Arrow record batches of
  its stream into a table and answers the number of rows loaded. The
  table definition options pick what happens to a missing table (create
  it or fail) and to an existing one (fail, append or replace), so all
  four ADBC modes (`create`, `append`, `replace`, `create_append`) work.
- A created table takes its columns from the Arrow schema: names, the
  SQL type scratchdb shows for each Arrow type, and `NOT NULL` for
  non-nullable fields. Nested Arrow types become the engine's nested
  types: `List` and `LargeList` lists, `FixedSizeList` arrays,
  `Struct` structs and `Map` maps (decided 2026-12-18, design D1).
  `LargeUtf8` and `LargeBinary` (Polars' default strings) are read too.
- Appending matches fields to columns by name and runs as `INSERT ...
  SELECT` would: defaults for missing columns, casts as `INSERT` makes
  them, `NOT NULL` and keys enforced, the same errors.
- An ingest is one statement: all of it or nothing, in the session's
  open transaction if there is one.
- The target may be any catalog SQL reaches: the main catalog
  `scratchdb` and attached catalogs (design D2).
- `GetSqlInfo` adds `FLIGHT_SQL_SERVER_BULK_INGESTION` (`true`) and
  `FLIGHT_SQL_SERVER_INGEST_TRANSACTIONS_SUPPORTED` (`false`).
- `zig build compat` runs the ADBC ingest scenario.

SQL surface: none of its own. Ingest is a transport for what `CREATE
TABLE`, `DROP TABLE` and `INSERT ... SELECT` already do; its rows are
visible to SQL like any other, and everything it creates or changes is
reachable through SQL. A SQL statement that reads an Arrow stream is
not planned (Arrow IPC files would come with a file reader, as Parquet
did).

## Capabilities

### New Capabilities
None.

### Modified Capabilities
- `flight-sql`: new requirement "Bulk ingest" (from the reference,
  adapted: nested types accepted, attached catalogs accepted, no
  `pg_catalog`, names matched as SQL matches quoted names, the session's
  open transaction); "Server information" adds the two ingest values;
  "Unsupported commands" no longer lists `CommandStatementIngest`;
  "Client compatibility" adds the scenario "ADBC ingest".

## Non-goals

- Streaming the request: the whole `DoPut` body is received before the
  stream is read, as for every `DoPut` (at most 256 MiB, the server's
  message limit). An ingest larger than that, or than `memory_limit`
  allows to hold, fails; reading the stream as it arrives is an open
  question in `ROADMAP.md`.
- Temporary tables (`temporary` set fails with `UNIMPLEMENTED`), Flight
  SQL transaction ids (`UNIMPLEMENTED`, as for every other command).
- Dictionary-encoded fields, view types (`Utf8View`, `ListView`),
  run-end encoding, `Date64`, `Duration`, other interval units,
  `Decimal256`, half floats, unions and the `Null` type: a `type` error.
- Backend-specific `options`: ignored.

## Dependencies

None.
