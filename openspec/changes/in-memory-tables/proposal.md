## Why

Every query so far reads literals, derived tables or Parquet files; nothing
can be stored. Tables are what users of an analytical database expect first,
and steps 8.2 (schemas and views), 8.3 (transactions), 9 (export) and 10.2
(persistence) all build on them. Step 8.1 brings tables held in memory, in
the layout decided on 2026-12-05 (immutable segments in the executor's
vector layout), and with them the SQLite sqllogictest corpus, which needs
`CREATE TABLE` and `INSERT`.

## What Changes

- `CREATE [OR REPLACE] TABLE [IF NOT EXISTS] name (column type [NOT NULL]
  [DEFAULT expr] [PRIMARY KEY] [UNIQUE], ... [, PRIMARY KEY (cols)] [,
  UNIQUE (cols)])`, in one default namespace (schemas come with step 8.2).
  Table names match case-insensitively and keep their spelling.
- `CREATE [OR REPLACE] TABLE [IF NOT EXISTS] name AS query`: column names and
  types from the query; a column of type `NULL` becomes `VARCHAR`; list
  columns are copied.
- `INSERT INTO name [(columns)] VALUES ... | query | DEFAULT VALUES`, also
  `DEFAULT` as a value in a `VALUES` row; returns one row with the column
  `count`. Values convert to the column types by assignment casts (decided
  2026-12-05, see design): numbers among each other, anything to `VARCHAR`,
  lossless temporal widenings, quoted literals; other conversions are `type`
  errors with a `CAST` hint.
- `DEFAULT` expressions without column references, subqueries, aggregates or
  window calls, checked at `CREATE TABLE`, evaluated at each `INSERT`.
- `NOT NULL`, `PRIMARY KEY` and `UNIQUE` enforced on every insert (category
  `constraint`, naming the columns); `UNIQUE` keys with a NULL never
  conflict.
- `DROP TABLE [IF EXISTS] name`.
- A table name in `FROM` (with alias and column list, joins, subqueries,
  CTEs); a CTE of the same name hides the table.
- Every `INSERT` and `CREATE TABLE AS` is atomic, and every statement reads
  each table as it was when the statement started (`INSERT INTO t SELECT *
  FROM t` doubles `t`). The multi-session scenarios of these reference
  requirements come with step 8.3.
- Test tooling: the `tables` label becomes supported; records that need
  schemas or views move to new labels `schemas` and `views` (step 8.2). A new
  `sqlite` suite in `zig build conformance` runs the SQLite sqllogictest
  corpus through `scratchdb-slt` in a compatibility mode, with known failures
  counted per file.

Non-goals: schemas, qualified names, views (8.2); `BEGIN`/`COMMIT`/`ROLLBACK`
and concurrent sessions (8.3); `UPDATE`, `DELETE`, `MERGE`, `INSERT ... ON
CONFLICT` and `RETURNING` (10.3); persistence (10.2); `DESCRIBE` and
`information_schema` (12); `CHECK` and `FOREIGN KEY` constraints, `CREATE
INDEX`, temporary tables, `ALTER TABLE`, `CREATE TABLE ... (cols) AS`,
`DROP TABLE a, b` (no step yet); declared list columns `T[]` (11); a memory
limit for table data (14).

## Capabilities

### New Capabilities
- `table-storage`: creating tables (constraints, defaults, `IF NOT EXISTS`,
  `OR REPLACE`, `AS query`), inserting rows with conversions and constraint
  checks, querying tables by name, atomic statements, snapshot reads within
  a statement, dropping tables. Taken from `openspec/reference/table-storage`
  without the scenarios that need several sessions (step 8.3) or `DESCRIBE`
  (step 12).

### Modified Capabilities
- `query-execution`: a table reference may now be a table's name
  ("Execute SQL queries without tables"), and "Categorized errors" gains the
  reference scenario for `constraint`.

## Impact

- `src/sql/`: parser and AST for `CREATE TABLE`, `INSERT`, `DROP TABLE`
  (statement kinds of their own).
- `src/plan/`: binder looks table names up in the catalog; binding of
  `INSERT` targets, defaults and assignment casts; a `.table` bound source.
- `src/exec/`: table scan pushing a snapshot's segments; the insert sink that
  builds segments and checks constraints (key index over `hash.GroupTable`).
- `src/session/`: the catalog of tables in `Database`; statement dispatch
  for the new statements; publishing an insert's segments at the end of the
  statement.
- `src/slt/`: `tables` supported, labels `schemas` and `views`, the SQLite
  compatibility mode (value-per-line results, MD5 hashing, `onlyif`/`skipif`
  over engine names).
- `scripts/conformance.py`, `tests/conformance/sqlite/`: the `sqlite` suite;
  it fetches the corpus from GitHub (network, like the `tpch` suite).
- No new dependency: MD5 is in Zig's std (`std.crypto.hash.Md5`); the corpus
  is test data (public domain), fetched, never committed or shipped.
