## Context

Today every `Session` owns a private DataFusion `SessionContext` with
DataFusion's default catalog (`datafusion.public`); `CREATE TABLE` would create
a DataFusion `MemTable` that only that session sees and that enforces neither
keys nor atomic multi-statement visibility guarantees we specify. Decisions
from the step-2 exploration (see `ROADMAP.md`) and this proposal: shared
database, own table type, atomic statements with snapshot reads, enforced
`NOT NULL`/`PRIMARY KEY`/`UNIQUE`, SQL type names in `information_schema`.

## Goals / Non-Goals

**Goals:** shared catalog across sessions; scratchdb-owned table storage with
enforced constraints, atomic inserts and snapshot reads; DDL with
binding-category errors; `information_schema.columns` with SQL type names.

**Non-Goals:** export, UPDATE/DELETE, transactions, persistence, memory
limits, statistics, indexes for query speed.

## Decisions

**D1. `Database` owns the catalog; sessions borrow it.**
`Database::new()` creates a `MemoryCatalogProvider` named `scratchdb` with a
`MemorySchemaProvider` `public`. `Database::session()` builds a
`SessionContext` configured with default catalog/schema `scratchdb`/`public`,
`create_default_catalog_and_schema(false)` and `information_schema(true)`, and
registers the shared catalog (an `Arc`), then wraps the catalog list in the
existing Parquet `DynamicFileCatalog`. `Database` is cheap to clone (`Arc`).
`Session::new()` is removed; tests use `Database::new().session()`. The CLI
opens one `Database`. DataFusion's own DDL for views, schemas and `DROP` then
acts on the shared catalog unchanged.
- Found during implementation: DataFusion's `MemoryCatalogProvider` cannot drop
  schemas, and its `DynamicFileCatalog` (used for Parquet paths) does not
  forward `DROP SCHEMA`. So the catalog is scratchdb's own `ScratchCatalog`
  (schemas in a map, `DROP SCHEMA [CASCADE]`), and it wraps each schema in
  DataFusion's `DynamicFileSchemaProvider` to resolve Parquet paths; the
  session no longer uses `DynamicFileCatalog`.
- Alternative: one `SessionContext` shared by all sessions. Rejected: settings
  would leak between sessions.

**D2. `ScratchTable`, a `TableProvider` with copy-on-write snapshots.**
State: schema, column defaults, key constraints, and
`RwLock<Arc<TableData>>` where `TableData` holds `Vec<RecordBatch>` plus one
hash set of encoded keys per `PRIMARY KEY`/`UNIQUE` constraint (Arrow
`RowConverter` rows).
- `scan`: clone the `Arc<TableData>` under a read lock (the snapshot) and return
  a `MemorySourceConfig` scan over its batches with the requested projection.
  The snapshot is taken when the scan is planned, i.e. at query start.
- `insert_into`: a `DataSinkExec` whose sink first collects the whole input
  stream (nothing is visible yet), then validates `NOT NULL` and key uniqueness
  within the new rows, then takes the write lock, checks keys against the
  current `TableData`, and publishes a new `Arc<TableData>` with the appended
  batches and keys. Validation against existing keys happens under the write
  lock, so concurrent inserts cannot both add the same key. Any error before
  publishing leaves the table untouched (atomicity).
- `get_column_default` serves `DEFAULT` values to DataFusion's insert planner.
- Found during implementation: DataFusion builds `INSERT ... VALUES` rows with
  the table's nullability and fails with a generic error (naming `column1`)
  before any sink runs. So the table reports, and stores, an all-nullable
  schema to DataFusion and enforces NOT NULL itself with a `constraint` error
  naming the column. The declared schema (NOT NULL and primary key columns
  non-nullable) is kept separately and used by `DESCRIBE` and
  `information_schema.columns`. Consequence: `CREATE TABLE ... AS` does not
  copy NOT NULL from its source, as in PostgreSQL.
- Cost: inserts are serialized per table during the final check-and-publish;
  key sets cost memory proportional to the key columns. Acceptable for an
  analytics workload with bulk inserts.
- Alternative: DataFusion `MemTable`. Rejected: no key enforcement, no hook for
  persistence or memory accounting (see `ROADMAP.md`).

**D3. DDL is intercepted after planning.** The session plans every statement
(as today) and inspects the `LogicalPlan`:
- `Ddl(CreateMemoryTable)` (both `CREATE TABLE` and `CREATE TABLE AS`) is
  executed by scratchdb: resolve the schema provider, apply `IF NOT EXISTS` /
  `OR REPLACE`, run the input plan for CTAS, build a `ScratchTable` with the
  plan's constraints and defaults (inserting CTAS rows through the same
  validation path), and register it. CTAS returns `count`.
- Other DDL (`DROP TABLE`, views, schemas) runs in DataFusion. DataFusion
  reports catalog conflicts and missing objects in DDL as execution errors; for
  DDL plans the session reports them as category `binding`.

**D4. Constraint errors.** Violations are raised as
`DataFusionError::External(ConstraintViolation)`; the error mapping (walking-
skeleton D3) maps that type to the new category `constraint`. Messages name the
table and column(s), e.g. `duplicate key (a, b) = (1, 2) violates UNIQUE
constraint on t`.

**D5. `information_schema.columns` with SQL type names.** DataFusion's
`information_schema` is hard-wired into name resolution and `SHOW` depends on
it, so it stays. In the same AST pass as column naming, references to
`information_schema.columns` (optionally catalog-qualified) are rewritten to a
scratchdb table function that builds the view from the shared catalog at call
time, using `sql_type_name` (step 2a). The relation keeps the alias `columns`
when none was given, so qualified column references still resolve.
- Alternative: replace DataFusion's `information_schema` entirely. Rejected for
  now: it also serves `SHOW`, `tables`, `views`, `routines` and settings.

## Risks / Trade-offs

- [Rewriting `information_schema.columns` by name is a special case] → a single
  rewrite rule with tests; revisit if more views need SQL type names.
- [Breaking: catalog name `datafusion` → `scratchdb`] → no release yet; specs
  and tests updated.
- [Snapshot taken at planning, not at execution start] → for a single
  statement these coincide closely; the spec scenario tests exactly this.
- [Per-table write serialization] → only the final check-and-publish is under
  the lock; reading and validating input happens before it.

## Open Questions

None.
