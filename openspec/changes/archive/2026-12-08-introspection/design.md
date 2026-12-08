## Context

Catalogs are immutable snapshots (`exec/catalog.zig`). A statement's
`Held.find` callback (`session.zig`) resolves table and view names for
the binder, and a table found there is scanned from its `Version`. `SHOW
<setting>` builds its result directly in the session. The name tables
of the built-in functions are in `plan/functions.zig`.

Decisions taken 2026-12-08 with the recommended options: the owner
asked for steps 12.1 to 12.3 "using your recommendations" without
being asked. DuckDB 2.0.1 was tested locally; PostgreSQL behaviour is
taken from its documentation.

## Goals / Non-Goals

**Goals:** `information_schema`, `SHOW TABLES`/`SCHEMAS`/`DATABASES`,
`DESCRIBE`, `version()`.

**Non-Goals:** see the proposal.

## Decisions

### D1. information_schema tables are built for each statement as in-memory tables

When a statement names `information_schema.<t>`, `Held.find` builds
`<t>`'s rows from the transaction's working snapshots of every catalog
(`session/introspection.zig`). It puts them into segments of a fresh
`exec.table.Version` and returns them to the binder as an ordinary
`TableInfo`, with `system` set. The version is held like any table's
and released when the statement ends. So filters, joins, aggregates,
`DESCRIBE` and views over `information_schema` need nothing new, and
each statement sees the catalog as of its own snapshot, its own
transaction's changes included. A table is built once per statement
(`Held` keeps the built versions by name), so a self-join reads one
listing.

Cost: proportional to the number of objects (and, for `columns`, to
binding each view; see D3) at every reference. That is fine for a
catalog of thousands of objects. Rejected:
- Views over table functions (`scratchdb_tables()`), as DuckDB does
  (`duckdb_tables()`). This needs a new source kind for the same rows.
- Tables kept up to date at every commit. This costs on every commit
  and fits transactions badly.

### D2. Which tables and columns

All columns are `VARCHAR` except `ordinal_position` (`INTEGER`, as in
DuckDB).

| Table | Columns |
|---|---|
| `catalogs` | `catalog_name`, `data_dir` (NULL in memory) |
| `schemata` | `catalog_name`, `schema_name` |
| `tables` | `table_catalog`, `table_schema`, `table_name`, `table_type` (`BASE TABLE`, `VIEW`) |
| `columns` | `table_catalog`, `table_schema`, `table_name`, `column_name`, `ordinal_position`, `column_default`, `is_nullable` (`YES`/`NO`), `data_type` |
| `views` | `table_catalog`, `table_schema`, `table_name`, `view_definition` |
| `routines` | `routine_name`, `routine_type` (`FUNCTION`), `function_type` (`scalar`, `aggregate`, `window`, `table`), `extension` (the path an extension was loaded from, NULL for built-in functions) |

- **Column names** are the SQL standard's (PostgreSQL and DuckDB use
  them too), limited to the ones we can fill. We leave out the standard
  columns that are always NULL for us (character sets, `schema_owner`,
  `sql_path`), which PostgreSQL and DuckDB fill with NULL or constants.
- **`catalogs`** is our own table, since the standard has no list of
  catalogs. Snowflake has `information_schema.databases`; DuckDB has
  `duckdb_databases()`. It holds the path that `SHOW DATABASES` shows.
- **`routines`** lists one row per name and kind, aliases included, so
  `upper` and every `array_*` alias can be found by name. `routine_type`
  keeps the standard value `FUNCTION`; `function_type` tells the kinds
  apart. Built-in functions belong to no catalog or schema, so we leave
  out `routine_catalog`/`routine_schema` (PostgreSQL puts them in
  `pg_catalog`; DuckDB has no `routines`).
- **Row order** is fixed: catalogs as in `SHOW DATABASES` (main first,
  then in `ATTACH` order); schemas in snapshot order, with
  `information_schema` last; objects by name; columns by position.
  `SHOW` statements still sort explicitly.
- **`information_schema` lists itself.** It is a schema of every
  catalog (in `schemata`), and its tables are listed in `tables`
  (`VIEW`, as in PostgreSQL) and `columns`. DuckDB hides them; the
  reference scenario expects them.
- **One listing for every catalog.** `information_schema.tables` and
  `att.information_schema.tables` return the same rows: every catalog's
  objects, with `table_catalog` telling them apart. This is DuckDB's
  behaviour. In PostgreSQL a database only sees itself, but our
  catalogs are attached to one database.

### D3. Columns of views are found by binding them

A view stores only its text. `columns` binds `SELECT * FROM
"<catalog>"."<schema>"."<view>"` for each view, with the statement's
binder environment, to get its column names and types. A view that no
longer binds (its table was dropped, which the `catalog` spec allows)
contributes no rows; its error is not reported. View columns are
nullable (`YES`), as in PostgreSQL. `column_default` is the default's
SQL text as stored, as in PostgreSQL and DuckDB.

### D4. Name resolution and read-only enforcement

`resolveName` recognizes the schema name `information_schema`
(ASCII case-insensitive) before looking at user schemas:
`information_schema.t` refers to the default catalog's
`information_schema`, `c.information_schema.t` to catalog `c`'s, and the
result is `Resolution.system`. `Held.find` builds the table, or returns
`missing` for an unknown name. Writes are refused with `binding`:
- `targetOf` (`CREATE TABLE`, `CREATE VIEW`, `DROP TABLE`/`VIEW`) fails
  with "information_schema is read-only".
- The binder refuses a `system` table as the target of `INSERT`,
  `UPDATE`, `DELETE` and `MERGE` with the same message.
- `CREATE SCHEMA information_schema`, `DROP SCHEMA information_schema`
  and `ATTACH ... AS information_schema` fail with "information_schema
  is reserved".

A data directory written before this change may hold a user schema
named `information_schema`. It stays stored but becomes unreachable;
renaming it is not possible (no `ALTER SCHEMA` yet). This is accepted:
such a directory is unlikely.

### D5. SHOW statements are queries over information_schema

The parser reads `SHOW TABLES`, `SHOW SCHEMAS` and `SHOW DATABASES`
(each with nothing after it) as `ast.Statement.show_list`. The session
runs a fixed query text in their place, parsed and bound like any
statement, so results come from one implementation:

- `SHOW TABLES`: `SELECT table_catalog, table_schema, table_name,
  table_type FROM information_schema.tables WHERE table_schema <>
  'information_schema' ORDER BY 1, 2, 3`. The columns are the
  reference's. DuckDB's `SHOW TABLES` gives only names in the current
  schema, and `SHOW ALL TABLES` gives more columns.
- `SHOW SCHEMAS`: `SELECT catalog_name, schema_name FROM
  information_schema.schemata WHERE schema_name <> 'information_schema'
  ORDER BY 1, 2`.
- `SHOW DATABASES`: `SELECT catalog_name AS database_name, data_dir
  FROM information_schema.catalogs`, in catalog order. DuckDB shows only
  `database_name`.

The other words after `SHOW` that are reserved for later (`ALL`,
`COLUMNS`, `FUNCTIONS`, `VIEWS`, `CREATE`) stay "not supported yet";
`SHOW ALL` comes with step 12.2.

### D6. DESCRIBE binds SELECT * and reads the plan's columns

The parser reads `DESCRIBE` followed by either a query (it starts with
`SELECT`, `VALUES`, `WITH` or `(`) or a `FROM` item (a name, a quoted
path, a table function such as `read_parquet(...)`). It builds
`ast.Describe` with the query, a `FROM` item becoming `SELECT * FROM
<item>`, as `COPY name TO` does. The session binds the query and returns
one row per output column:
- `column_name`: the column's name;
- `data_type`: the type's SQL name (`SqlType.format`);
- `is_nullable`: `NO` only where the column is certain to be non-NULL,
  which is the case for a `NOT NULL` table column, and for a Parquet
  column that is required in every file of the set (no partition or
  missing-column fill). Everything else is `YES`.

To know this, `bound.TableScan` gains `not_null` (per table column,
filled by the binder from `TableInfo`). For a level whose source is a
table scan or Parquet set and whose projection is a plain source column,
the session looks that column up; any other expression is `YES`. An
unknown name fails as in `SELECT * FROM`, with `binding`; a missing file
fails with `io`.

The result columns are the reference's `column_name`, `data_type`,
`is_nullable`, the names `information_schema.columns` uses. DuckDB
returns `column_name`, `column_type`, `null`, `key`, `default`, `extra`,
and PostgreSQL has no `DESCRIBE` (psql's `\d`). We deviate from DuckDB so
that the names match `information_schema`. Two pending records that
used DuckDB's form (`column_type`, `FROM (DESCRIBE ...)`) are rewritten.

### D7. version()

`version()` is a built-in scalar function without arguments. It folds
to the constant `scratchdb <version>` at bind time, with the version
reaching the binder through `Env.version` (the `build_options` version
that `scratchdb --version` prints). PostgreSQL returns `PostgreSQL 18.1
on ...`; DuckDB returns `v2.0.1`. The reference's mention of DataFusion
belongs to the earlier implementation and is dropped.

## Risks / Trade-offs

- Binding every view for `columns` can be slow with very many views.
  Only statements that read `columns` pay it.
- The listing statements' query texts are fixed strings parsed at run
  time. They are covered by tests, so a typo fails the suite.
