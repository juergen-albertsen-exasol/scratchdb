## 1. Spike (confirm what the design relies on)

- [ ] 1.1 arrow-flight 60.2 metadata builders: check that `GetDbSchemasBuilder`/`GetTablesBuilder` filter the catalog and `LIKE` patterns as the spec requires (`%`, `_`, `\` escape, case-sensitive) and sort by schema, then table name; check that `XdbcTypeInfoDataBuilder` sorts ties by `type_name`. Record the outcome in D2/D3 (own filter if they differ)
- [ ] 1.2 DataFusion 56: for every `sql_type_name` arm, check whether parsing and converting the name gives a `CREATE TABLE` type (D5), including `VARCHAR[]`, `TIME`, `INTERVAL`, `TIMESTAMP WITH TIME ZONE`, and which names fail (struct, map, `Float16`, `Null`, duration). Check that `PRIMARY KEY (a, b)` on columns `(b, a)` keeps the key order in `Constraint::PrimaryKey`. Record both in D5 and Risks
- [ ] 1.3 Run `adbc_ingest` (via `uv`, latest `adbc-driver-flightsql`) against a stub `do_put_statement_ingest` that logs the command: confirm the driver sends `CommandStatementIngest` with the table definition options per mode, a schema message for an empty table, and which driver version is the minimum. Run `adbc_get_objects(depth="all")` and JDBC `getTables`/`getColumns`/`getPrimaryKeys`/`getTypeInfo` and list the RPCs and filters they send. Update spec and design first if anything differs (D7–D9)

## 2. Tests from spec scenarios (expected to fail first)

- [ ] 2.1 `crates/flight/tests/metadata.rs` — Catalog metadata: catalogs, schemas, schema pattern, user tables and views, system tables, table name pattern, table schemas, unknown table, metadata follows DDL, table types
- [ ] 2.2 `crates/flight/tests/metadata.rs` — Type information (all types, one type code); Keys (single-column primary key, composite primary key without a schema, no primary key, foreign keys)
- [ ] 2.3 `crates/flight/tests/ingest.rs` (client helper `ingest(target, options, schema, batches)` in `tests/common`) — Bulk ingest: create a table from an Arrow schema, create fails when the table exists, append by name, append fails when the table is missing, unknown column on append, failed cast on append
- [ ] 2.4 `crates/flight/tests/ingest.rs` — constraint violation leaves the table unchanged, NULL into a NOT NULL column, replace a table, replace creates a missing table, failed replace keeps the old table, create or append, empty stream, large ingest
- [ ] 2.5 `crates/flight/tests/ingest.rs` — ingest into another schema, unsupported Arrow type, ingest into a system schema, other catalog, temporary table, unspecified table definition options
- [ ] 2.6 `crates/flight/tests/errors.rs` — Unsupported commands: replace the "Metadata call" test with "Substrait plan"; transactions unchanged
- [ ] 2.7 `crates/core/tests/ingest.rs` — `Session::ingest` directly: the D5 type mapping per Arrow type (including `LargeUtf8`, `Date64`, `Decimal64`, `Timestamp(µs)` → the `CREATE TABLE` types), a view as target, a concurrently dropped table between resolve and publish (D4 recheck), and that the ingest reservation is released after success and failure (`scratchdb_memory()`)
- [ ] 2.8 `crates/core/tests/catalog_info.rs` — `schema_names`, `catalog_objects` kinds (table, view, system), `object_schema` nullability, `primary_key` order

## 3. Core

- [ ] 3.1 `catalog_info.rs`: `ObjectKind`, `CatalogObject`, `Session::schema_names`, `catalog_objects`, `object_schema`, `primary_key` (D1); 2.8 passes
- [ ] 3.2 `ingest.rs`: target resolution and mode checks, the D5 Arrow → table type mapping, the D6 projection, buffering under an `ingest` memory reservation, atomic publish with recheck (D4); 2.7 passes
- [ ] 3.3 Export the new API from `lib.rs`; crate doc comment mentions catalog listing and ingest

## 4. Flight

- [ ] 4.1 `metadata.rs`: `GetCatalogs`, `GetDbSchemas`, `GetTables` (with `include_schema` via `wire_schema`), `GetTableTypes` (D2); 2.1 passes
- [ ] 4.2 `GetXdbcTypeInfo` from a static `XdbcTypeInfoData` (D3); `GetPrimaryKeys`, and empty `GetExportedKeys`/`GetImportedKeys`/`GetCrossReference` with the protocol's schemas (D2); 2.2 passes
- [ ] 4.3 `do_put_statement_ingest`: protocol checks, stream decoding with schema, `Session::ingest`, record count (D7); `max_decoding_message_size` of 256 MiB in `serve`; 2.3–2.5 pass
- [ ] 4.4 Remove the `UNIMPLEMENTED` overrides that are now implemented (D8); 2.6 passes

## 5. Client compatibility (`just compat`)

- [ ] 5.1 `tests/compat/adbc_test.py`: ADBC metadata and ADBC ingest scenarios; pin the minimum `adbc-driver-flightsql` version from 1.3 in `scripts/compat.sh` (D9)
- [ ] 5.2 `tests/compat/FlightJdbcTest.java`: JDBC DatabaseMetaData scenario (D9)
- [ ] 5.3 `just compat` passes for all clients (psql, psycopg, pgjdbc, ADBC, Flight SQL JDBC); fix what they reveal (spec first if the spec was wrong)

## 6. Docs and verification

- [ ] 6.1 `AGENTS.md`: core's description in "Repository layout" (catalog listing, ingest); "DataFusion integration notes" (Flight metadata reads the session catalog; ingest path and its memory accounting; pitfalls found, such as tonic's message size)
- [ ] 6.2 `README.md`: Flight SQL section mentions metadata and `adbc_ingest`
- [ ] 6.3 Record any design changes forced by implementation in `design.md`
- [ ] 6.4 `just check` passes and `openspec validate flight-sql-metadata-ingest --strict` passes
