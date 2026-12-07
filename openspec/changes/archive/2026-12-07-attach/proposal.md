## Why

Since step 10.2.2 a database keeps its tables in one data directory. A
user who has several such directories (one per project, a shared one and
a scratch one) can only use one at a time, and cannot copy a table from
one into another with SQL. DuckDB attaches further database files and
SQLite further `.db` files for exactly this. Step 10.2.3 (`ROADMAP.md`)
adds `ATTACH '<dir>' AS name`: further data directories as catalogs
beside `scratchdb`, read and written with three-part names
(`name.schema.table`). It is also the statement that step 23 opens to
catalogs from extensions (`ATTACH ... (TYPE x)`).

## What Changes

- **`ATTACH [DATABASE] [IF NOT EXISTS] '<dir>' [AS name]`**: opens a data
  directory as a further catalog of the database. As with `--data-dir`,
  it is created if missing, set up, locked and loaded (checkpoint, then
  log). Without `AS`, the name is the directory's last path component.
  The catalog is shared by every session of the database, like the main
  one. It is not remembered across restarts, as in DuckDB and SQLite.
- **`DETACH [DATABASE] [IF EXISTS] name`**: writes a checkpoint of the
  catalog, closes its directory and removes the name. The main catalog
  `scratchdb` cannot be detached.
- **Names**: `name.schema.table` reaches an attached catalog. `x.t`
  means schema `x` of `scratchdb` and, when no such schema exists,
  table `t` in schema `public` of catalog `x`. When both exist, the
  name is ambiguous, as in DuckDB. Names inside a view resolve in the
  view's own catalog. Every statement that names tables and views works
  in attached catalogs: queries, `CREATE`/`DROP` of schemas, tables and
  views, `INSERT`, `COPY`.
- **Transactions**: a transaction reads every catalog, each as of its
  first use in the transaction, but writes at most one, as in DuckDB.
  `ATTACH` and `DETACH` are not part of transactions. A transaction
  whose writes went to a catalog that was detached since fails at
  `COMMIT` with `conflict`.
- **Checkpoints**: each attached directory has its own log, threshold
  and checkpoints, and is checkpointed when it is detached and when the
  database closes. `CHECKPOINT` checkpoints every catalog;
  `CHECKPOINT name` only that one.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `catalog`: the "Default catalog and schema" requirement allows
  attached catalogs; new requirements for `ATTACH`, `DETACH`, names in
  attached catalogs and writes in transactions.

## Non-goals

- Listing the attached catalogs through SQL: `information_schema` and
  `SHOW DATABASES` come with step 12 (noted there).
- `USE name` to change the default catalog.
- `ATTACH ':memory:'`, `READ_ONLY` and other options; catalogs from
  extensions (`TYPE x`, step 23).
- Remembering attached directories across restarts.
- One transaction writing to several catalogs (it would need a commit
  across several write-ahead logs).

## Impact

- `src/sql/`: the `ATTACH` and `DETACH` statements, `CHECKPOINT name`.
- `src/plan/binder.zig`: catalog names in lookups and scopes, the
  default catalog of a view.
- `src/exec/catalog.zig`: resolving a schema without the catalog check.
- `src/session/`: a `Catalog` per data directory (snapshot, identities,
  directory). The `Database` holds the main catalog and the attached
  ones. Transactions get one part per catalog in use, and statements
  resolve names through them.
