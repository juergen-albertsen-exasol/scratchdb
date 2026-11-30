## Context

Step 3c (`openspec/changes/archive/2026-11-30-flight-sql/`) built the Flight
SQL server in `crates/flight`. It is a thin transport over
`scratchdb_core::Session`: bearer tokens are sessions, and statements go
through `prepare`/`execute_prepared(_stream)`. Every metadata command and
`CommandStatementIngest` answers `UNIMPLEMENTED` (3c design D10).

This change implements them, as decided in exploration and recorded in
`ROADMAP.md` ("Decided, not yet in a change", step 3d). Those decisions are
captured here (D1–D9); the roadmap rows are removed when this change is
proposed.

Current state relevant here:
- `ScratchCatalog` (`database.rs`) lists user schemas plus `pg_catalog`. The
  session's `SessionContext` wraps it with DataFusion's `information_schema`,
  so `ctx.catalog("scratchdb")` sees all three kinds of schema.
- `ScratchTable` keeps the declared schema (NOT NULL, primary key columns
  non-nullable) separately from the all-nullable scan schema
  (`table::declared_schema`). Constraints are DataFusion `Constraints`, and
  `TableInner::append(batches, overwrite)` validates and publishes
  atomically, reserving memory in the shared pool.
- `ddl::create_table` creates a `ScratchTable` and registers it, replacing
  an existing one with deregister plus register.
- `info_schema::ColumnsFunction` already walks the catalog synchronously
  (`now`) to build `information_schema.columns`.
- arrow-flight 60.2 has builders for `GetCatalogs`, `GetDbSchemas`,
  `GetTables` (including the IPC-encoded table schema), `GetTableTypes` and
  `GetXdbcTypeInfo` (`arrow_flight::sql::metadata`). It has none for
  primary, exported or imported keys or the cross reference.

## Goals / Non-Goals

**Goals:**
- ADBC `adbc_get_objects`, `adbc_get_table_schema` and `adbc_get_table_types`,
  and JDBC `DatabaseMetaData`, see exactly what SQL sees.
- `adbc_ingest` in all four modes, atomic and memory-limited, with the same
  constraint, cast and error behavior as `INSERT`.
- Keep the Flight crate a transport: catalog walking and ingest live in core.

**Non-Goals:** see the proposal. In short: no foreign keys, no temporary
tables, no transactions, no streaming publish, no Flight SQL column metadata,
no Parquet paths in listings.

## Decisions

### D1. Catalog listing in core (`crates/core/src/catalog_info.rs`)

A new core module gives the transport a plain-Rust view of the catalog:

```rust
pub enum ObjectKind { Table, View, System }
pub struct CatalogObject {
    pub schema: String,
    pub name: String,
    pub kind: ObjectKind,
}
impl Session {
    pub fn schema_names(&self) -> Result<Vec<String>>;      // sorted
    pub async fn catalog_objects(&self) -> Result<Vec<CatalogObject>>; // sorted by (schema, name)
    pub async fn object_schema(&self, schema: &str, name: &str) -> Result<Option<SchemaRef>>;
    pub async fn primary_key(&self, schema: &str, name: &str) -> Result<Option<Vec<String>>>;
}
```

All four read `ctx.catalog(CATALOG)` from the session's `SessionContext`.

Found in implementation: `ctx.catalog()` returns the registered
`ScratchCatalog` without `information_schema`. DataFusion adds that schema
only while it resolves names in a query. So the listing adds the name itself
and serves it with DataFusion's `InformationSchemaProvider` over the
session's catalog list, which is the provider SQL uses. Classification:
- every object in `information_schema` or `pg_catalog` is `System`;
- otherwise `TableProvider::table_type()`: `View` is `View`, everything else
  (`Base`, `Temporary`) is `Table`.

`object_schema` is the declared schema (`table::declared_schema`). For
views and system tables it is the provider's schema. `primary_key` maps
`Constraint::PrimaryKey(indices)` through the declared schema to column
names, in key order.

`ColumnsFunction` keeps its own walk: it must stay synchronous and skips
`pg_catalog`, while the listing is async. Both use `declared_schema`, so
they cannot disagree on types or nullability.

*Alternative:* answer the metadata calls by running SQL over
`information_schema` from the Flight crate. Rejected: `information_schema`
reports SQL type names, but `GetTables` needs Arrow schemas. It also has no
primary keys, and its `table_type` values (`BASE TABLE`) would need
translating anyway.

### D2. Metadata calls in the Flight crate (`crates/flight/src/metadata.rs`)

Each command follows the `GetSqlInfo` pattern from 3c (D9). `GetFlightInfo`
returns the builder's schema and one endpoint whose ticket is the command
itself (`command.as_any()`). `DoGet` decodes the command, reads the catalog
and builds the batch. Metadata is therefore read when the ticket is redeemed,
as for queries, and needs no server state. Tickets are validated only by the
bearer token, like `GetSqlInfo`.

Per command:
- `GetCatalogs`: `GetCatalogsBuilder` with `scratchdb`.
- `GetDbSchemas`: `GetDbSchemasBuilder` with the catalog filter and pattern.
- `GetTables`: `GetTablesBuilder` with the filters and `include_schema`.
  - Rows are `catalog_objects()` with type `TABLE`/`VIEW`/`SYSTEM TABLE`.
  - The schema is `wire_schema(object_schema)` (3c D7: `Utf8View` → `Utf8`),
    so it equals the `FlightInfo` schema of `SELECT *`.
  - Table schemas are fetched only when `include_schema` is set.
- `GetTableTypes`: the three types, sorted.
- `GetXdbcTypeInfo`: D3.
- `GetPrimaryKeys`: a hand-built batch with the protocol's schema
  (`catalog_name`, `db_schema_name` nullable Utf8; `table_name`,
  `column_name` Utf8; `key_name` nullable Utf8; `key_sequence` Int32).
  Without a schema, it searches every schema in name order.
- `GetExportedKeys`, `GetImportedKeys`, `GetCrossReference`: an empty batch
  with the 13-column foreign-key schema from `FlightSql.proto`, defined once.

Pattern matching:
- The arrow-flight builders apply the SQL `LIKE` patterns themselves: they
  build a filter over the collected rows with arrow's `like` kernel.
  - That kernel honors `\` escapes and is case-sensitive (task 1.1).
  - The builders sort by catalog, schema, table name and table type in byte
    order, which is the spec's order.
- The catalog is filtered by the Flight crate, not by the builders.
  - The builders compare the catalog for equality, so `""` would match
    nothing (found in task 1.1).
  - Instead, a catalog other than absent, `""` or `scratchdb` appends no rows,
    and the builder gets `None`.

Empty strings: Flight SQL treats an empty catalog as "objects without a
catalog". The spec makes empty and absent both match `scratchdb`, because
every object has that catalog, and JDBC tools pass `""` freely.

### D3. Type information

`XdbcTypeInfoDataBuilder` builds a static table once (as `SQL_INFO` in 3c),
with one `XdbcTypeInfo` per spec row:
- XDBC codes: `BOOLEAN` → `XDBC_BIT` (Flight SQL has no BOOLEAN code; the
  JDBC driver maps BIT to boolean), `BYTEA` → `XDBC_VARBINARY`, both
  timestamp types → `XDBC_TIMESTAMP`;
- `column_size`: integer precision in decimal digits (3, 5, 10, 19), `REAL`
  24 and `DOUBLE` 53 (binary digits, with `num_prec_radix` 2), `DECIMAL`
  38, `DATE` 10, `TIME` 18, `TIMESTAMP` 29, `TIMESTAMP WITH TIME ZONE` 35;
  NULL for `VARCHAR`, `BYTEA`, `INTERVAL`, `BOOLEAN`;
- `literal_prefix`/`suffix`: `'` for `VARCHAR`; the typed-literal forms for
  dates and times (`DATE '` … `'`);
- `searchable` `FULL` (3), except `BYTEA` (`NONE`);
- `unsigned_attribute` false for numeric types, NULL otherwise;
- `fixed_prec_scale` true only for `DECIMAL`;
- `sql_data_type` equal to `data_type`, with `datetime_subcode` set for the
  date and time types;
- `local_type_name` equal to `type_name`.

The builder sorts by `data_type`, then `type_name` (task 1.1), and
`XdbcTypeInfoData::record_batch` filters by code.

The list is the scalar types of the `sql-types` spec that `CREATE TABLE`
accepts. Unsigned types and lists are left out: XDBC has no codes for them,
and JDBC tools only use this table to offer types for DDL.

### D4. Ingest API in core (`crates/core/src/ingest.rs`)

```rust
pub enum IfMissing { Create, Fail }
pub enum IfExists { Fail, Append, Replace }
pub struct IngestTarget { pub schema: Option<String>, pub table: String }
impl Session {
    pub async fn ingest(
        &self,
        target: IngestTarget,
        if_missing: IfMissing,
        if_exists: IfExists,
        schema: SchemaRef,
        batches: impl Stream<Item = Result<RecordBatch>> + Send,
    ) -> Result<u64>;
}
```

The Flight crate checks what is protocol-only: catalog, `temporary`,
transaction id, unspecified options. Everything else is in core, so a future
SQL bulk path (`COPY ... FROM STDIN`) can reuse it.

Steps:
1. **Resolve the target.**
   - The schema (default `public`) must be a user schema. `information_schema`
     and `pg_catalog` give `binding` "schema 'x' is read-only"; a missing one
     gives "schema 'x' does not exist".
   - Look up the table. If the name is a view, fail with `binding` "'x' is a
     view".
   - Apply `IfMissing`/`IfExists`: `binding` "table 's.t' does not exist" /
     "table 's.t' already exists".
   - Fail before reading the stream, so a doomed load does not buffer data.
2. **Plan the columns.**
   - Create or replace: map the Arrow schema (D5) and build the new, empty
     `ScratchTable` (not registered yet).
   - Append: build the projection (D6) against the existing table.
3. **Buffer.** Read the stream into a `Vec<RecordBatch>`. A
   `MemoryReservation` named `ingest` grows by `get_array_memory_size` per
   batch through `try_grow`, so the limit is checked batch by batch and
   reported as `resources` (memory-limit design D7).
4. **Convert.** Run the batches through the projection or cast, as one
   DataFusion plan over an in-memory source (D6), and collect.
5. **Publish.**
   - Append: `ScratchTable::append(converted, false)`. This is the method an
     `INSERT` sink calls, so NOT NULL, keys and the table's own memory
     reservation are checked exactly as for `INSERT`.
   - Create or replace: `append` into the new table, then register it. For
     replace, deregister the old table and register the new one, as
     `ddl::create_table` does for `CREATE OR REPLACE`.
6. **Release.** Drop the ingest reservation. The table's reservation now
   holds the data.

Atomicity:
- every step before publish leaves the catalog untouched;
- `append` is atomic (in-memory-tables design);
- for create and replace, the new table is registered only after its
  `append` succeeded, so a failed load leaves no table, or the old one.

Concurrency:
- two appends to one table are serialized by its writer lock;
- a table created or dropped by another session between steps 1 and 5 is
  checked again at publish. Create rechecks that the table is still missing,
  and replace or append recheck that it is still the same table (same `Arc`).
  If not, the load fails with `binding`. There is no lock across steps, just
  as two concurrent `CREATE TABLE`s race today.

*Alternative:* plan ingest as SQL (`INSERT INTO t SELECT ... FROM <batches>`)
through a temporary registration of the batches. Rejected: registering in
the shared catalog makes the buffer visible to other sessions. Building the
same projection with the `DataFrame` API (D6) gives the same casts without
that.

*Alternative:* stream batches into the table as they arrive. Rejected by the
all-or-nothing decision: a failure halfway through would leave half the rows.

### D5. Arrow schema → table columns (create, replace)

Each field's type becomes the Arrow type that `CREATE TABLE` gives the
field's SQL type name:
1. check the Arrow type against an allow-list of types a column can hold
   (`ingest::storable`: the scalar types of the sql-types spec, and lists,
   dictionaries and run-end encodings of them). Anything else (structs,
   maps, unions, durations, `Float16`, `Null`) fails with `type` "column 'x'
   has type <arrow type>, which a table cannot store";
2. take `sql_type_name(field.data_type())` (sql-types spec);
3. convert the name the way `CREATE TABLE` does, by planning `SELECT
   CAST(NULL AS <name>)` and reading the result type. DataFusion's
   `convert_data_type_to_field` is `pub(crate)`. The `CAST` path uses the
   same conversion, as task 1.2 checked against `CREATE TABLE`. The
   allow-list guarantees that only scratchdb's own type names reach the
   parser, never an Arrow fallback name.

So `Utf8`/`LargeUtf8` become `VARCHAR` (`Utf8View`), `Date64` becomes
`DATE` (`Date32`), `Timestamp(µs)` becomes `TIMESTAMP` (DataFusion's unit)
and `Decimal32/64` become `DECIMAL(p,s)`. Reusing the SQL path means
`DESCRIBE`, `information_schema` and later `INSERT`s treat an ingested table
exactly like one created with SQL.

Found in task 1.2 (DataFusion 56):
- `VARCHAR[]` → `List(Utf8View)`, `TIME` → `Time64(ns)`, `INTERVAL` →
  `Interval(MonthDayNano)`, `BYTEA` → `Binary`, `DECIMAL(50,2)` →
  `Decimal256`, `TIMESTAMP` → `Timestamp(ns)`, and the `UNSIGNED` names → the
  `UInt` types.
- `NULL`, `Float16` and `Duration(...)` fail with "Unsupported SQL type".
  Struct and map names (`Struct(...)`, `Map(...)`) fail to parse. Both are
  turned into the `type` error above.
- `TIMESTAMP WITH TIME ZONE` converts to `Timestamp(ns)` *without* a zone
  unless the session sets `datafusion.execution.time_zone`. A tz-aware
  field would silently lose its zone, so it is the one exception: it becomes
  `Timestamp(ns, <the field's zone>)` (spec "Bulk ingest").
- `PRIMARY KEY (a, b)` keeps key order in `Constraint::PrimaryKey`, since
  `get_constraint_column_indices` maps the listed columns in order.
  `primary_key` (D1) can use the indices directly.

The batches are then cast to the table's types (D6). Values out of the
target type's range (for example timestamps beyond the nanosecond range)
fail with `type`.

Non-nullable fields become `NOT NULL` columns: the declared schema keeps
the field's nullability, and `ScratchTable::try_new` already derives NOT NULL
from it. There are no other constraints or defaults.

*Alternative:* store the Arrow types unchanged. Rejected: a `LargeUtf8` or
microsecond-timestamp column would differ from every SQL-created column, and
`sql_type_name` would hide the difference from users, while casts and
comparisons would still see it.

### D6. Conversion: projection over the buffered batches

The buffered batches are wrapped in a `MemTable` (not registered) and read
with `ctx.read_table`. They become a `DataFrame` with one `select`
expression per table column, in table order:
- a column present in the stream (matched by exact name):
  `cast(col(name), declared type)`;
- for append, a column absent from the stream: the table's default
  (`get_column_default`), cast to the type, or else a typed NULL literal.

For create and replace every column is present. Collecting this `DataFrame`
casts with the same `CAST` semantics and error categorization (`type`) as an
`INSERT ... SELECT`. Before planning, any stream field that is not a table
column fails with `binding` "column 'x' does not exist in table 's.t'".

Field names are compared exactly. Quoting them as identifiers in `col()`
(`Column::new_unqualified`) prevents case folding.

Memory: the converted batches are a second copy while they are being
collected. Casts that change nothing (for example `Int64` to `BIGINT`) share
buffers. The ingest reservation covers the buffered copy. The converted
copy is reserved by the table's `append`, so the limit sees both copies
while both exist. The ingest reservation is released after publish.

### D7. Flight `DoPut` for `CommandStatementIngest`

`do_put_statement_ingest`:
1. **Session.** Look up the bearer session.
2. **Protocol checks.**
   - `table_definition_options` must be present and neither option
     `UNSPECIFIED`, else `INVALID_ARGUMENT`.
   - `catalog` must be absent, empty or `scratchdb`, else `binding`.
   - `temporary` → `UNIMPLEMENTED` "temporary tables are not supported".
   - A transaction id → `UNIMPLEMENTED` "transactions are not supported".
   - Backend-specific `options` are ignored.
3. **Decode.** Read the stream with `FlightRecordBatchStream`, skipping the
   descriptor-only first message as `parameter_rows` does (3c D4). The schema
   comes from the stream's schema message, which ADBC sends even for an empty
   table. If the stream has no schema at all, fail with `INVALID_ARGUMENT`
   "the ingest stream has no schema".
4. **Ingest.** Call `Session::ingest` and return its row count as the
   record count. Errors map through `status()` (3c D8).

Message size: tonic's default limit for a decoded message is 4 MiB, and ADBC
sends a pyarrow batch as one message. `serve` therefore sets
`max_decoding_message_size` on `FlightServiceServer` to 256 MiB. A single
batch larger than that fails with `RESOURCE_EXHAUSTED` from tonic; clients
chunk anyway. `memory_limit` still bounds the total.

### D8. Unsupported commands after this change

The overrides for the metadata commands and ingest in `service.rs` are
replaced by the implementations above. Substrait, the transaction and
savepoint actions, and `CancelQuery`/`CancelFlightInfo` keep their
`UNIMPLEMENTED` overrides. The spec's "Metadata call" scenario becomes
"Substrait plan". `GetSqlInfo` stays as it is. ADBC derives its ingest
support from the server's answer to the ingest call itself, not from SqlInfo.
Task 1.3 confirms this.

### D9. Compatibility tests

`tests/compat/adbc_test.py` gains:
- metadata: `adbc_get_objects(depth="all", ...)`, `adbc_get_table_schema`,
  `adbc_get_table_types`;
- ingest: the four modes on pyarrow tables, checked with `SELECT count(*)`,
  plus a failing `create`.

`tests/compat/FlightJdbcTest.java` gains `DatabaseMetaData`: `getCatalogs`,
`getSchemas`, `getTables`, `getColumns`, `getPrimaryKeys`.

Found in `just compat`: the Flight SQL JDBC driver (20.0.0) does not call
`GetXdbcTypeInfo`.
- `ArrowDatabaseMetadata` does not override `getTypeInfo`, so Avatica's
  default answers it with no rows, whatever the server offers.
- The JDBC scenario therefore no longer checks `getTypeInfo()`.
- `GetXdbcTypeInfo` stays (D3) for clients that ask for it, and the
  integration tests cover it.
The Flight SQL JDBC driver has no ingest API. Both run against the existing
`serve --listen pg=off,flight=0` sections of `scripts/compat.sh`.

## Risks / Trade-offs

- **[ADBC's Flight SQL driver may not use `CommandStatementIngest`]** →
  Checked in task 1.3. `adbc-driver-flightsql` 1.13.0 sends
  `CommandStatementIngest` for all four modes (`FlightSQL.BulkIngest.Execute`).
  `adbc_get_objects` starts with `GetDbSchemas`, and `adbc_get_table_types`
  calls `GetTableTypes`. `scripts/compat.sh` pins `>=1.13`, the version
  tested.
- **[Builder filtering or sorting differs from the spec]** → Task 1.1. The
  fallback is our own filter (D2).
- **[DataFusion's primary key indices may lose key order]** → If `Constraint::PrimaryKey`
  stores indices sorted by column position, `PRIMARY KEY (a, b)` on columns
  `(b, a)` reports the wrong `key_sequence`. Task 1.2 checks this. If needed,
  `ScratchTable` keeps the declared key order itself.
- **[Ingest holds two copies at peak]** → Documented in D6. It is bounded by
  `memory_limit`. A streaming, convert-as-you-go buffer could halve it later
  without changing behavior.
- **[`GetTables` with `include_schema` over `pg_catalog`]** → It builds
  schemas for dozens of `datafusion-pg-catalog` tables. They are cheap, and
  the schemas come from providers without scanning.
- **[256 MiB message limit]** → A single message that large is still
  accepted into memory before `memory_limit` sees it. Acceptable while the
  listener is localhost-only. Step 4 revisits limits when non-localhost
  listening arrives.

## Migration Plan

Nothing breaks. Calls that answered `UNIMPLEMENTED` now succeed, and no
setting, flag or SQL changes. After archiving:
- the `flight-sql` Purpose loses "Catalog metadata calls … not supported yet
  (step 3d)";
- `ROADMAP.md` marks 3d done and step 4 next.

## Open Questions

None blocking. Spike tasks 1.1–1.3 confirm builder filtering and sorting,
the SQL type conversion and key order, and ADBC's ingest path. Deviations
are recorded here before implementation continues.
