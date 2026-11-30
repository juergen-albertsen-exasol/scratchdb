## Context

Step 3a made scratchdb reachable over the Postgres wire protocol
(`crates/pgwire`, a thin transport over `Session`). psql queries work, but
its describe commands read Postgres's system catalog, which scratchdb lacks.
Captured with `psql -E` (psql 18 against `server_version` 16.0), `\dt`
sends one query over `pg_class`, `pg_namespace` and `pg_am` with
`pg_get_userbyid` and `pg_table_is_visible`; `\d t` first resolves the name
with `c.relname OPERATOR(pg_catalog.~) '^(t)$' COLLATE pg_catalog.default`,
then reads `pg_class` flags by `c.oid = '<oid>'`, the columns from
`pg_attribute` with `format_type`, `pg_attrdef`/`pg_get_expr`,
`pg_collation`, and then `pg_policy`, `pg_statistic_ext` (with `::regclass`,
`::regnamespace`, `= any(...)`), `pg_publication*` (with `array_upper`,
`generate_series`), `pg_inherits` and similar, expecting empty results.

ROADMAP decisions picked up here: 3b covers psql `\dt` and `\d <table>` only
(BI tools wait until one is a real requirement; Arrow Flight SQL, step 3c, is
the main programmatic interface); `datafusion-pg-catalog` is used as a git
dependency pinned to rev `9972f6ef7756e9d0662aa582a653bd332c79e1e5`, switched
to a crates.io release once one supports DataFusion 56.

## Goals / Non-Goals

**Goals:**
- psql `\dt` and `\d <table>` work and show scratchdb's SQL types under their
  Postgres names, consistent with the types the wire protocol reports.
- `pg_catalog` is ordinary SQL on every interface (shell, `-c`, wire), as
  every scratchdb capability is.
- Statements that do not touch the Postgres catalog behave exactly as before.

**Non-Goals:** see the proposal (BI tools, other psql commands, defaults,
indexes and constraints in `pg_catalog`, `search_path`).

## Decisions

### D1. `datafusion-pg-catalog` for the static catalog, functions and SQL rewrites

The crate (Apache-2.0, part of `datafusion-contrib/datafusion-postgres`,
active: commits weekly, DataFusion 56 support merged 2026-11-26) provides:
- `PgCatalogSchemaProvider`: a `SchemaProvider` for ~70 `pg_catalog` tables.
  Static ones (`pg_type`, `pg_proc`, `pg_am`, `pg_collation`, ...) are Arrow
  IPC exports of a stock Postgres compiled into the crate; dynamic ones
  (`pg_class`, `pg_attribute`, `pg_namespace`, `pg_tables`, `pg_views`,
  `pg_database`) read a `CatalogInfo` trait; the rest are empty.
- Scalar UDFs (`format_type`, `pg_get_expr`, `has_*_privilege`,
  `current_schema(s)`, `current_database`, `quote_ident`, `array_upper`, ...),
  a `TypePlanner` that accepts `regclass`-style type names, and
  `generate_series` argument widening.
- `PostgresCompatibilityParser`: parse with `PostgreSqlDialect`, a token-level
  blacklist of client queries DataFusion cannot plan, then AST rewrite rules
  (`OPERATOR(pg_catalog.~)` → `~`, strip `COLLATE`, qualified callables,
  `= ANY(array)`, unqualified `pg_*` tables → `pg_catalog.*`, `::regclass` →
  scalar subquery, `current_user` → `session_user()`, ...).

Dependency: `datafusion-pg-catalog = { git = ".../datafusion-postgres",
rev = "9972f6e…", default-features = false }` in `[workspace.dependencies]`,
used by `crates/core` only. It pulls `arrow-pg` (same repo) and
`postgres-types`; `pgwire` 0.42 is already in the tree. Its DataFusion and
arrow requirements (`56`, `60`) resolve to our pinned versions; check
`cargo tree -d` for duplicates when adding it.

`setup_pg_catalog()` is **not** called: it builds a new provider per
`SessionContext` (fresh OID counter per session, so OIDs would differ between
connections) and registers UDFs we override. `crates/core/src/pg_catalog.rs`
does the equivalent registration itself from the crate's public constructors
(all modules are `pub`).

Alternatives:
- Writing the whole catalog ourselves: the static Postgres data (types,
  procs, collations, access methods) alone is thousands of rows that
  `\d`'s joins need; the crate keeps them generated from real Postgres.
- `datafusion-postgres` (the whole server): rejected in 3a D1, still applies.

### D2. One shared `pg_catalog` per database, served by `ScratchCatalog`

`Database` owns one `ScratchPgCatalog` (a `SchemaProvider`), created with the
database. `ScratchCatalog::schema("pg_catalog")` returns it and
`schema_names()` includes it; it is not in the `schemas` map, so it cannot be
replaced or dropped:
- `register_schema("pg_catalog", _)` and `deregister_schema("pg_catalog", _)`
  return a plan error naming `pg_catalog` (mapped to `binding` by the DDL
  error mapping in `session.rs`).
- `ScratchPgCatalog::register_table` / `deregister_table` return
  `plan_err!("pg_catalog is read-only")`. Every table it returns is wrapped
  in a `ReadOnlyTable` that delegates `scan` and fails `insert_into` with the
  same message. `CREATE TABLE pg_catalog.x` goes through `ddl.rs`, which
  registers via the schema provider and so gets the same error.

Because the provider is shared, OIDs are stable across sessions. Postgres's
`information_schema` is DataFusion's own and unchanged; `pg_namespace` lists
it so psql's `n.nspname <> 'information_schema'` filters work.

`ColumnsFunction` (`information_schema.columns`) skips `pg_catalog`: its
lookups are synchronous (`info_schema::now`) and the crate's table builders
may await locks; Postgres would list them, scratchdb does not (spec states
it). DataFusion's `information_schema.tables` only calls `table_names()` and
`table_type()`, which are cheap.

### D3. scratchdb owns `pg_namespace`, `pg_class` and `pg_attribute`

`ScratchPgCatalog::table(name)` serves these three from scratchdb code and
delegates every other name to the crate's `PgCatalogSchemaProvider`. Reasons:
- **Types must match the wire.** The crate maps through `arrow-pg`, which
  sends strings as `text` and decimals as `numeric` without typmod; scratchdb
  sends `VARCHAR` as `varchar` (3a D7). psql would show `text` for `VARCHAR`
  columns while pgjdbc's `ResultSetMetaData` says `varchar`.
  The Arrow → Postgres type mapping moves from `crates/pgwire/src/types.rs`
  to `crates/core/src/types.rs` (`pg_type(&DataType) -> postgres_types::Type`,
  plus `pg_typmod` for decimals), and both the wire encoder and
  `pg_attribute` call it, so they cannot disagree.
- **Nullability.** `ScratchTable` exposes an all-nullable schema (AGENTS.md
  pitfall); `attnotnull` must come from `table::declared_schema`.
- **OIDs.** The crate's OID cache is crate-private; owning the three dynamic
  tables lets `pg_table_is_visible` and `regclass` use the same OIDs.

The schemas of the three tables copy the crate's (same column names and
Arrow types, OID columns as the crate encodes them in `oid_field.rs`) so the
crate's static tables, UDFs and rewrite templates join against them
unchanged. Rows are built per scan from the shared catalog: iterate
`ScratchCatalog` schemas (excluding `pg_catalog`), table names, providers
(awaited: `PartitionStream`/`MemTable` scan is async), `declared_schema`.
Cost is O(tables + columns) per scan; psql runs a handful per command.

**OID map** (`pg_catalog::Oids`, in `Database`): `Mutex<HashMap<(kind,
schema, name), u32>>` plus a counter starting at 16384, with fixed entries
`pg_catalog` = 11, `public` = 2200. An object gets its OID on first sight in a
catalog scan and keeps it for the process lifetime; a table dropped and
re-created under the same name gets the same OID (Postgres would assign a new
one; harmless for psql, noted here). The map also answers OID → (schema,
relation) for `pg_table_is_visible`.

The crate's other dynamic tables (`pg_tables`, `pg_views`, `pg_database`)
stay the crate's, reading a `ScratchCatalogInfo` (our `CatalogInfo` impl over
the database catalog, user schemas only, declared schemas) so they list the
same objects; they carry no relation OIDs.

### D4. Postgres parsing only for catalog statements

`Session::plan` today parses with DataFusion's configured dialect, then runs
`naming.rs` (span-based column names) and the `information_schema.columns`
rewrite. New step before parsing: `pg_catalog::is_catalog_statement(tokens)`
is true when the significant tokens contain the word `pg_catalog`,
`current_user`, `session_user`, `regclass`, `regtype`, `regnamespace` or
`regproc`, or a word equal to a name in the crate's `PG_CATALOG_TABLES`
(case-insensitive, unquoted). For those statements:
`PostgresCompatibilityParser::parse` (Postgres dialect, blacklist, rewrite
rules) produces the `sqlparser` statement, which is wrapped as
`DFStatement::Statement`, gets the `information_schema.columns` rewrite, and
is planned. `naming.rs` is skipped: the blacklist path loses spans, and
psql and drivers read catalog results by position or alias.

Everything else takes the existing path unchanged; the spec scenario "Other
statements are unchanged" (a user table named `pg_stats_daily`) guards the
detector. A user table whose name equals a `pg_catalog` table resolves to
`pg_catalog` when unqualified, as in Postgres.

The prepared-statement path (`prepared.rs`) calls `Session::plan`, so the
extended protocol gets the same behavior.

Alternatives:
- Applying the crate's rewrites to every statement: rules such as
  `AliasDuplicatedProjectionRewrite`, `ResolveUnqualifiedIdentifier` and
  `FixVersionColumnName` change column names and resolution of ordinary
  queries, breaking "Result column names" in `query-execution`.
- Switching the session dialect to `postgres`: changes parsing of all
  statements (e.g. identifier case, `DESCRIBE`), a separate decision.

### D5. Functions

Registered per session in `Session::open` from the crate: `format_type`,
`pg_get_expr`, `has_table_privilege`, `has_schema_privilege`,
`has_database_privilege`, `has_any_column_privilege`, `current_schema`,
`current_schemas`, `current_database("scratchdb")`, `quote_ident`,
`parse_ident` (used by the `regclass` template), `pg_encoding_to_char`,
`pg_relation_is_publishable`, `pg_get_statisticsobjdef_columns`,
`pg_get_partkeydef`, `pg_backend_pid`, `pg_get_keywords`, `array_upper`,
`array_lower`; the `PgOidTypePlanner` and `generate_series` widening are
installed on the session state as `setup_pg_catalog` does.

scratchdb's own versions (the crate's return `postgres` or always `true`):
`session_user()` → `'scratchdb'` (the user of 3a; step 4 makes it the
session's user), `pg_get_userbyid(oid)` → `'scratchdb'` for 10, NULL for
NULL, `'unknown (OID=<n>)'` otherwise (as Postgres), and
`pg_table_is_visible(oid)` from the OID map (true iff the relation is in
`public`, the only schema unqualified names resolve in; NULL for unknown).
`version()` is not replaced.

### D6. Tests

- `tests/slt/pg-catalog/*.slt`, one file per requirement, run through
  `Session` like every SQL-visible behavior (they also prove `pg_catalog`
  works without the wire).
- `crates/pgwire/tests/catalog.rs`: "Catalog type matches the wire type"
  (tokio-postgres reads column type OIDs of a prepared statement), and a
  replay of the queries `psql -E` sends for `\dt` and `\d t` (recorded from
  psql 18 into `crates/pgwire/tests/data/psql_queries.sql`), each of which
  must succeed over the simple protocol; this catches regressions in
  `just check` without psql installed.
- `scripts/compat.sh`: real psql runs `\dt`, `\d t`, `\d nope` and an empty
  `\dt` against `scratchdb serve`.

## Found during implementation

- **Static tables are not empty.** The crate's `pg_index`, `pg_constraint`,
  ... hold stock Postgres's rows for its own system tables (`pg_index` has
  164). The spec first said such tables were empty; it now says they have no
  rows for scratchdb's objects, and the scenario joins on `pg_class`.
- **`current_user` and `session_user` collided.** The crate rewrites
  `current_user` to `session_user()`, so `SELECT current_user, session_user`
  had two columns with the same name. `pg_catalog::parse` first aliases
  unaliased `current_user`, `session_user`, `current_catalog` and `user` in
  select lists to their own name (as Postgres names them), re-serializes, then
  runs the crate's parser.
- **`current_schemas`** from the crate returns `[public, information_schema,
  pg_catalog]` and ignores NULL and all rows but the first; scratchdb has its
  own (`[pg_catalog, public]` / `[public]`, NULL for NULL, per row).
- **More crate functions than D5 listed:** psql's `\d` foreign-key query
  calls `pg_get_constraintdef`; `register` now installs every function
  `setup_pg_catalog` does (`pg_get_constraintdef`, `pg_partition_ancestors`,
  `pg_relation_size`, `pg_total_relation_size`, `pg_stat_get_numscans`
  included). `pg_get_constraintdef` was added to the spec's list.
- **Wire bug from 3a:** a column of Arrow type `Null` (`SELECT NULL`, or a
  scalar subquery over no rows, which `\d` uses for defaults and collations)
  was sent as the text `NULL`, because `NullArray` has no null buffer and
  `Array::is_null` is false. `column_values` now uses logical nulls (unit test
  `null_typed_column_is_null`).
- **psql 18** prints `Did not find any tables.` for an empty `\dt` (older
  versions: `relations.`); the spec and `compat.sh` accept both.
- **DataFusion 56** has no `as_any` on `SchemaProvider`, `TableProvider` or
  `ScalarUDFImpl`, and `TableProvider::scan` takes `Option<&[usize]>`.
- The recorded psql queries (`crates/pgwire/tests/data/psql_queries.sql`)
  are the 11 statements psql 18 sends for `\dt`, `\d t` and `\d nope`.

## Risks / Trade-offs

- [Git dependency on an unreleased commit] → pinned by rev, so builds are
  reproducible; ROADMAP records switching to crates.io. If upstream changes
  the public API in the release, adapting is local to `pg_catalog.rs`.
- [Other psql versions send different catalog queries] → we test psql 18
  against `server_version` 16.0; psql adapts its queries to the server
  version, and the crate's tests cover several psql versions. Failures are
  fixed per query as they are reported.
- [The crate's blacklist rewrites whole client queries by token pattern] →
  only applies to catalog statements; the replay test pins what psql needs.
- [Name heuristic in D4 misses a catalog statement] → it fails as before
  (unknown function/table); adding a word to the detector is cheap.
- [`pg_class` is rebuilt per scan] → fine for psql-sized catalogs; cache by a
  catalog version if a client scans it in a loop.
- [`\d` shows no defaults, indexes or constraints] → spec non-goal; add
  `pg_attrdef`, `pg_index`, `pg_constraint` rows when a client needs them.
- [Session type planner and `generate_series` widening apply to all
  statements] → they only accept more (`regclass` type names, int4 bounds
  for `generate_series`); the SQL logic tests are the regression net.
