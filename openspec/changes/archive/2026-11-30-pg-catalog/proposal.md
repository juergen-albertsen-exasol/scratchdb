## Why

Since step 3a, psql can connect to `scratchdb serve` and run queries, but its
describe commands fail: `\dt` and `\d <table>` query Postgres's system catalog
(`pg_catalog.pg_class`, `pg_attribute`, ...), which scratchdb does not have
(`table 'scratchdb.pg_catalog.pg_class' not found`). Listing and describing
tables is the first thing a psql user does. This step adds the slice of
`pg_catalog` that psql needs and nothing more (ROADMAP step 3b, narrowed:
BI tools over the Postgres wire protocol wait until one is a real
requirement; Arrow Flight SQL, step 3c, is the main programmatic interface).

## What Changes

- A read-only schema `pg_catalog` in the `scratchdb` catalog, in every session
  on every interface (shell, `-c`, Postgres wire), with:
  - `pg_namespace`, `pg_class` and `pg_attribute` describing scratchdb's
    schemas, tables, views and columns, with OIDs that are stable for the
    lifetime of the process and Postgres types that match the types the
    Postgres wire protocol reports for the same columns;
  - the other `pg_catalog` tables psql reads (`pg_type`, `pg_am`,
    `pg_collation`, `pg_attrdef`, `pg_index`, `pg_constraint`, `pg_policy`,
    `pg_inherits`, `pg_statistic_ext`, `pg_publication*`, ...), with the
    static rows of a stock Postgres or no rows where scratchdb has no such
    objects.
- Postgres session and catalog functions: `current_database()`,
  `current_schema()`, `current_schemas(bool)`, `current_user`, `session_user`,
  `pg_get_userbyid(oid)`, `pg_table_is_visible(oid)`, `format_type(oid, int)`,
  `pg_get_expr(...)`, `has_table_privilege(...)` and the other helpers psql
  calls.
- Postgres syntax in statements that read `pg_catalog`: `OPERATOR(pg_catalog.~)`,
  `COLLATE pg_catalog.default`, `::regclass` / `::regtype` casts, functions
  qualified with `pg_catalog.`, and unqualified `pg_*` relation names.
- Writes to `pg_catalog` (`CREATE TABLE`, `DROP TABLE`, `INSERT`, `CREATE
  SCHEMA`, `DROP SCHEMA`) fail with category `binding`.
- `just compat` checks psql's `\dt` and `\d <table>` against a running server.

Not breaking: existing statements behave as before; `pg_catalog` tables now
appear in `information_schema.tables` and `SHOW TABLES`, as in Postgres.

### Non-goals

- BI tools over the Postgres wire protocol (Metabase, DBeaver, Tableau): each
  needs further Postgres emulation (`information_schema.table_constraints`,
  `SET SESSION CHARACTERISTICS`, a Postgres-shaped `SHOW`, ...).
- psql commands other than `\dt` and `\d <table>` (`\dn`, `\dv`, `\df`, `\l`,
  ...); they may work, but are not specified or tested.
- Column defaults, indexes, constraints and comments in `pg_catalog`
  (`\d` shows no `Default` values and no `Indexes:` section, although
  scratchdb tables can have `DEFAULT`, `PRIMARY KEY` and `UNIQUE`).
- A `search_path` setting; unqualified names resolve in `public` as before.
- `pg_catalog`'s own tables in `pg_class` and `information_schema.columns`.

## Capabilities

### New Capabilities

- `pg-catalog`: the `pg_catalog` schema (namespaces, relations, columns,
  static Postgres catalog data), Postgres session and catalog functions, and
  the Postgres syntax accepted in catalog queries.

### Modified Capabilities

- `pg-wire`: "Client compatibility" adds psql's `\dt` and `\d <table>`.

## SQL surface

- Schema `pg_catalog` with the tables listed above (read-only).
- Functions: `current_database()`, `current_schema()`, `current_schemas(bool)`,
  `current_user`, `session_user`, `pg_get_userbyid`, `pg_table_is_visible`,
  `format_type`, `pg_get_expr`, `pg_get_constraintdef`, `has_table_privilege`,
  `has_schema_privilege`, `has_database_privilege`,
  `has_any_column_privilege`, `quote_ident`, `pg_encoding_to_char`,
  `pg_relation_is_publishable`, `pg_get_statisticsobjdef_columns`,
  `array_upper`, `array_lower`.
- Casts to `regclass`, `regtype`, `regnamespace`, `regproc`; the
  `OPERATOR(pg_catalog.<op>)` form.

## Impact

- New dependency: `datafusion-pg-catalog` (Apache-2.0) as a git dependency
  pinned to rev `9972f6ef7756e9d0662aa582a653bd332c79e1e5` of
  `datafusion-contrib/datafusion-postgres` (the commit that moved it to
  DataFusion 56 / arrow 60; no crates.io release supports DataFusion 56 yet).
  It brings `arrow-pg` and `postgres-types`; `pgwire` 0.42 is already a
  dependency.
- `crates/core`: new `pg_catalog` module (schema provider, `pg_namespace`,
  `pg_class`, `pg_attribute`, functions, statement detection); `database.rs`
  serves the reserved schema and owns the OID map; `session.rs` registers the
  functions and parses catalog statements with the Postgres dialect;
  `types.rs` gains the Arrow → Postgres type mapping, moved from
  `crates/pgwire/src/types.rs` so the wire and the catalog cannot disagree.
- `scripts/compat.sh`: psql `\dt` and `\d` checks.
- Docs: `README.md` (psql describe commands), `AGENTS.md` (capability list,
  DataFusion integration notes), `openspec/config.yaml` (capability names).
